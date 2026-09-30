# SIMD 只快了 1.18 倍,换算法快了 180 倍:优化要选对层面

> 同一条原则——"随机访存是敌"——在两个层面上的两种结局:
> 向量化 Dijkstra(微架构层)只快 1.08–1.18×,双向 Dijkstra(算法层)快 41.7–180×。
> 这篇文章讲清楚为什么,以及 Zig 在其中的位置。

## 两个实验

同一个图(百万边),两个 Dijkstra 优化实验:

| 实验 | 层面 | 幂律图 | 均匀图 |
|---|---|---:|---:|
| 向量化松弛(`@Vector(4, f64)`) | 微架构 | 1.18× | 1.08× |
| 双向 Dijkstra(两侧交替扩展) | 算法 | 41.7× | 180.2× |

向量化版唯一的收益来自比较指令的 SIMD 化;加载没有被向量化——**也没有办法被向量化**,原因见下。双向版的收益来自搜索树缩小(settled 顶点数只有单向的千分之一量级)。

## gather 是什么,墙在哪

SIMD 的强项是**一条指令处理一排连续内存**。但 Dijkstra 松弛需要的是:按四个**随机**顶点 id,从 `dist[]` 的四个任意位置取数做比较。

```zig
// 想要:一条指令完成
// curv = { dist[37102], dist[913], dist[882431], dist[55167] }
```

这种"按索引向量从任意位置取数进寄存器"的指令叫 **gather**。硬件上有(x86 AVX2/AVX-512 的 `vgatherdps`),但 Zig 截至 0.16 **没有可移植的抽象**——`@Vector` 只覆盖寄存器内逐元素运算和连续内存装载。

于是向量化松弛的内核只能这样写:

```zig
// gather:标量读 dist 凑 lanes(无 portable gather——墙在这里)
var cur: [4]f64 = undefined;
inline for (0..4) |l| cur[l] = dist[nb[i + l].dst];  // 4 次标量读
const curv: @Vector(4, f64) = cur;                    // 凑好之后比较才是 SIMD
const better = ndv < curv;
if (@reduce(.Or, better)) { /* 标量修正 + 入堆 */ }
```

三段里只有中间一段是 SIMD,而瓶颈恰恰在两头——4 次随机访存的延迟一次没省。对照 M2 的向量化过滤(连续列,一条对齐向量读 + SIMD 比较,大赢),结论:

> **连续访问喂得饱 SIMD,随机访问喂不饱。图算法的松弛恰恰全是随机访问。**

顺带一提语言演进:Zig 社区有 gather 提案(#9389 SIMD 总纲 RFC 被关闭,#12815 "Indexing arrays with vectors" 被 accepted 并挂 urgent milestone 但零实现)。核心难点是跨架构语义——gather 在 Haswell 上微码灾难、AVX-512 上才快、NEON 没有, portable 语义没法承诺性能。且即便落地,内存系统要碰的 cache line 一条不少——预期收益仍然有限。

## 算法层:双向 Dijkstra

同一个"随机访存是敌",算法层的解法是**少访问**:

- 单向 Dijkstra:从源点向外推,直到覆盖全图可达集(64.6 万点全 settle)→ 635ms/对;
- 双向:从 src 和 dst 两侧交替扩展较小的一侧,相遇即停 → settled 总数只有单向的千分之一量级 → 15ms/对(幂律)、9.5ms(均匀,180×)。

带权版的双向相遇判定比 BFS 精细(终止条件 `top_f + top_b ≥ mu`,松弛/settle 双检查更新 mu),但思想同源:**把搜索树半径砍半,球体积按立方缩小**。

## 归因与分工

两个实验拼出完整的决策树:

- 访存是**连续**的 → SIMD(向量化过滤,大赢);
- 访存是**随机**的 → 换算法减少访问(双向,大赢);换数据结构让访问变顺序(delta-stepping 的桶,串行 2.8×);
- 访存延迟本身 → 多线程掩盖(morsel 并行,均匀图 9.6× 超线性)。

**微架构手段(SIMD/预取)只在访问模式可预测时有意义;随机访存的解法在算法和数据结构层**。这不是新道理,但用自己的实测数字把三层各自封顶的值量出来,和"读过"是两回事。

---

*实现:`src/algo/sp.zig` 的 `dijkstraVec` 与 `bidirectionalDijkstra`;`src/exec/colexpr.zig` 的连续列 SIMD 对照。数据复现:`zig build algo -- --scale 20 --srcs 2 --pairs 8`。*
