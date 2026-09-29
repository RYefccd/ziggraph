# ziggraph 学习路线:用 Zig 实现高性能图查询引擎

> 目标:**学习高性能图查询**——数据布局、执行模型、优化器、图算法算子。
> 非目标:兼容 Nebula 协议、生产可用、分布式一致性(Raft)。
> 参照系:本机 `../nebula`(NebulaGraph 3.x 源码),每个里程碑都标注了对照阅读路径。

## 总原则

1. **单机优先,嵌入式起步**。分布式的性能问题(K 跳 RPC 放大)只有在单机执行引擎做快之后才有意义,放到最后可选阶段。
2. **每个阶段的产出必须可测量**。不是"实现了 X",而是"X 的 ns/边、cache-miss/边、随线程数的吞吐曲线"。
3. **先做慢版本,再做快版本,对比出认知**:Volcano 迭代器 vs 向量化、内存 CSR vs RocksDB KV——这些对比本身就是课程内容。
4. **范围钉死**:u64 整型 VID、单 space、无鉴权、无事务、无多版本 schema。第一个版本 schema 硬编码。

## 进度追踪

| 阶段 | 主题 | 状态 |
|---|---|---|
| M0 | Zig 基础 + Value/内存模型 | ✅ 2026-09-24 |
| M1 | 图存储布局(CSR vs KV)+ 行编解码 | ✅ 2026-09-24(核心;RocksDB/LDBC/perf-stat 留 WSL2) |
| M2 | 执行引擎(迭代器→向量化→morsel) | ✅ 2026-09-25(M2.0–M2.4 全部完成) |
| M3 | 解析器 + 计划生成 + RBO | ✅ 2026-09-25 |
| M4 | 图算法物理算子 | ✅ 2026-09-25(DO-BFS/双向/Dijkstra;选修留后) |
| M5 | WAL 持久化 | ✅ 2026-09-25(group commit 10.6×;kill -9 语义 ✓) |
| M6 | 服务化 + 异步运行时 | ✅ 2026-09-25(serve/q + DAG 调度器) |
| M7 | (可选)分片与下推 | ✅ 2026-09-25(edge-cut + SG/PD 交叉矩阵) |
| M8 | 深化一:双向 Dijkstra + 向量化松弛 | ✅ 2026-09-25(41.7×/180× + gather 墙) |
| M9 | 深化二:delta-stepping SSSP | 📐 已细化待执行 |

**🎉 M0–M7 全路线完成(2026-09-25)。** 深化自选:WSL2 外部对照(RocksDB/LDBC/perf-stat)、D9 batch 敏感性、WSJ/论文级基准报告。

Zig 版本钉住:**0.16.0**。升级 Zig 是独立的任务,不与里程碑混合。

---

## M0:Zig 基础与数据/内存模型(1–2 周)✅

**目标**:建立全项目共用的 `Value` 类型、查询级 arena、二进制编解码、标量表达式求值。

- [x] `Value` tagged union(null/bool/i64/f64/string/vertex/edge/path),null 语义与类型规则
- [x] `QueryArena`:每查询一个 arena + 分配计数器,查询结束整体释放
- [x] `codec`:两遍编码(先算大小)+ **零拷贝**解码(字符串借用输入缓冲)
- [x] `expr`:表达式树 + 三值逻辑(null AND false = false / null OR true = true)
- [x] 单元测试全绿;关键断言:**求值阶段零内存分配**(分配全部发生在建树阶段)

**对照 Nebula**:`src/common/datatypes/Value.h`、`src/common/base/Arena.h`、`src/common/base/ObjectPool.h`、`src/common/expression/`

**学到了什么**:arena 替代 Nebula 的 ObjectPool + graph/gc/ 后台回收线程;eval 零分配是 M2 向量化执行(算子内不再碰分配器)的前置纪律。

## M1:存储布局——第一个性能认知(3–4 周)✅ 2026-09-24

图查询性能的第一决定因素是物理布局,先亲手建立这个认知。

**做什么**:
- **v1 内存 CSR**:邻接表 `src → 连续 [edge…]`(offset 双数组),VID→offset 开放寻址哈希 → `src/graph.zig`
- **v2 KV 路径**:照 Nebula 的 key 布局 `type(1)+part(3)+src+edgeType+rank+dst`(32B/边)的排序 KV 对照实现 → `src/kvstore.zig`。RocksDB C API 绑定延后(Windows 无现成包;排序 KV 已能量化"纯布局因素",RocksDB 的 block cache/bloom 影响在 WSL2 补测)
- **行编解码**:comptime 按 schema 生成(定长偏移 + NULL 位图 + 变长区,字符串零拷贝)→ `src/rowcodec.zig`

**验收清单**:
- [x] Kronecker(幂律)+ 均匀图生成器(`src/datagen.zig`,graph500 风格 R-MAT);LDBC SNB 数据集留 WSL2
- [x] 1 跳展开 ns/边量化 CSR vs KV(scale 20,16.7M 边,见下)
- [ ] `perf stat` cache-misses/边(需 WSL2/Linux 的硬件计数器)
- [ ] RocksDB block cache 大小 × 2 跳延迟曲线(需 RocksDB 绑定)
- [x] `@prefetch` 预取收益测量

**实测结果**(2026-09-24,Zig 0.16 ReleaseFast,scale 20:n=1M、m=16.7M、avg_deg=16,4096 随机起点;`zig build bench -Doptimize=ReleaseFast` 复现):

| bench | 幂律图 ns/edge | 均匀图 ns/edge |
|---|---:|---:|
| CSR 1-hop(vid→idx 哈希 + 8B/边连续扫描) | 4.7 | 16.5 |
| CSR 1-hop(稠密索引直达) | 1.3 | 4.1 |
| KV 1-hop(12B 前缀二分 + 32B/边扫描,Nebula 布局) | 57.8 | 158.4 |
| CSR 2-hop | 1.0 | 9.5 |
| CSR 2-hop + @prefetch offsets | 0.98 | 8.5(~10% 收益) |
| KV 2-hop(每跳二分) | 1.5 | 162.8 |
| comptime RowCodec encode+decode | 12.5 ns/row(80 M row/s) | 同左 |

**结论(M1 的核心认知)**:
1. **1 跳:KV 布局慢 12–40 倍**。差距构成 = 一次二分定位(~24 次随机访存)vs 一次直接寻址,加上每边 32B vs 8B 的 cache line 消耗(4 倍)。这就是 Nebula 把 GetNeighbors 下推到 storaged、并且依赖 OS page cache 的原因
2. **偏斜度决定代价结构**:幂律图上 hub 的边连续且缓存友好,摊薄了 KV 的定位成本(58 vs 均匀图 158);均匀图的随机访问让每次二分都是冷 miss
3. **2 跳是布局差距的放大器**:均匀图 CSR 9.5 vs KV 163 ns/边(17 倍)——每条 hop1 边都要重新定位一次
4. **软件预取只在"随机下一跳"场景有小收益**(~10%,均匀图 2 跳);hub 顺序扫描由硬件预取器包办,软件预取无增益
5. 意外收获:均匀图 CSR 构建反而慢于幂律图(433 vs 137 ns/边)——散射阶段随机写 + 顶点全量触达;真实偏斜数据对构建反而友好

**对照 Nebula**:`src/common/utils/NebulaKeyUtils.h:13`、`src/codec/RowWriterV2.h:25`、`src/kvstore/RocksEngine.h`、`src/kvstore/RocksEngineConfig.cpp`

### M1 延伸:CSR + KV 结合布局的业界实践(2026-09-24 补充)

M1 量出的矛盾——CSR 读优 / KV 写优且可分区可复制——正是图存储研究的主线问题。四类混合实践:

| 模式 | 代表 | 做法 |
|---|---|---|
| ① LSM 写路径 + CSR 读路径 | LSMGraph(arXiv 2411.11971)、BACH、VCSR | 写进 LSM;compaction 时按源点聚簇成 CSR 段。BACH/VCSR 在不同层用不同布局(L0 邻接表式 → 底层 CSR 式),读时逐层合并 |
| ② KV 真相层 + 内存邻接缓存 | ByteGraph(VLDB 2022,TikTok) | 持久层 = 排序 KV 边表(RocksDB 类);BGS 缓存层热顶点全内存、按源点聚簇,miss 才回盘。适合重偏斜访问 |
| ③ KV 自身整理成 CSR 形态 | NebulaGraph 本尊、FlashGraph | key 前缀 (type,part,src) + SST 有序 ⇒ 同源点边物理连续,配 prefix bloom——"外存版按源点聚集"(M1 的 SortedKv 即其内存近似)。FlashGraph 半外存:内存顶点索引 + SSD CSR 段 |
| ④ 多级 CSR + delta(不用 KV) | LLAMA、GraphOne、Stinger | 新边进 delta/日志,后台物化成新的不可变 CSR 层,读时多层合并 |

**Kuzu——与 ziggraph 路线最同构的参照,M2/M5 精读**:节点表纯列存;关系表 = 双向 CSR 邻接索引(作 join index)+ 每边属性列;写 = WAL + 内存 delta,checkpoint 时压实成磁盘列式/CSR 文件。嵌入式、单机、列存+向量化,也是我们的基准对照系。

**对 M5 的直接含义**(持久化蓝图):

```
写: INSERT EDGE → WAL 顺序 append(日志/KV 路径)
内存: CSR 主干(不可变)+ delta 区(每顶点溢出边链表/小哈希)
读: neighbors(i) = CSR 连续段 ++ delta 段,两段合并
后台: delta 超阈值 → 按顶点段化重整出新的 CSR segment(类 LLAMA 分层)
```

预告三个坑:hub 顶点的 delta 膨胀(幂律图上 delta 集中在少数超级节点)、重整期间的读放大、只有出边方向——双向需两份 CSR。

**对 M2 的建议**:把存储抽象成 trait(`Csr` / `SortedKv` / 将来的 `Csr+Delta` 三后端),Q1–Q4 基准在同一执行引擎下跑三后端——这正是 LSMGraph/BACH 的评估方法,搭出"布局 × 执行模型"的交叉实验矩阵。

参考:[LSMGraph (arXiv 2024)](https://arxiv.org/abs/2411.11971) · [BACH (ACM)](https://dl.acm.org) · [VCSR](https://www.semanticscholar.org) · [ByteGraph (VLDB 2022)](https://vldb.org) · [Kuzu (CIDR)](https://cidrdb.org) / [kuzudb/kuzu](https://github.com/kuzudb/kuzu) · [KV 之上的高性能图存储 (2024)](https://www.sciopen.com) · [RailwayDB (Yale)](https://www.cs.yale.edu)

## M2:执行引擎——路线核心(5–6 周)📐 已细化,待执行

> 前置发现(2026-09-24 确认):Zig 0.16 std **已无 `Thread.Pool`/`WaitGroup`**,线程 API 仅剩基础 `spawn`/`getCpuCount`。morsel 调度器自写(~100 行),这本来就是学习重点——Nebula 的 PriorityThreadManager 也是自研的。

固定基准查询集(三版执行器跑同一组,属性数据由 M2.0 提供):
- **Q1** 点查属性:全表扫顶点 + `age > X` + count
- **Q2** 1 跳:GetVertex(seed 集)→ Expand → `weight > w` 过滤 + count/sum
- **Q3** 2 跳 + Dedup(dst) + count
- **Q4** 3 跳扇出 + count(内存水位与 dedup 结构的考验)

### M2.0 属性数据与存储 trait(3–5 天)✅ 2026-09-24

- **拓扑/属性分离**:`CompactEdge` 保持 8B 不动(M1 数字不失效);边属性 `weight: []f64` 与 `edges` **同序散射**,顶点属性 `age: []i64` 按稠密索引对齐——实践"属性列存靠 idx 关联 CSR"(Kuzu 同构做法)
- **Storage trait**:运行时 vtable 五方法(numVertices/degree/expandInto/indexOfVid/vertexAge),`Csr` 与 `SortedKvWeighted`(32B key + f64 value 平行排序)双后端,bench 用参数切换
- **Q1–Q4 参照实现**(`ref.zig`,朴素标量 = 正确性 oracle)+ 手算用例钉死语义
- 交付:`src/exec/mod.zig`(trait)、`src/exec/batch.zig`(SoA 列批 + NULL 位图)、`src/exec/ref.zig`、`graph.zig` 的 `PropertyGraph`、`kvstore.zig` 的 `SortedEdgeKvWeighted`
- 设计选项见 `DECISIONS.md`(D1–D10,待复核)

### M2.1 v1 Volcano 行式迭代器(1 周)✅ 2026-09-24

- open/next/close vtable 算子:ScanAge / Seeds / Expand(每边一行,2×Value arena 分配)/ Filter(逐行 `expr.eval`)/ Dedup(开放寻址)/ count/countSum 终端;Q1–Q4 手工接线
- **v1 基线实测**(scale 20 / 16.7M 边,median ns/row):

| query | 幂律图 | 均匀图 | 说明 |
|---|---:|---:|---|
| Q1 扫顶点+过滤 | 91.9 | 71.8 | 每行 = tagged union 解包 + 谓词调用 |
| Q2 1跳+过滤+聚合 | 181.9 | 138.9 | 行分配主导 |
| Q3 2跳+dedup | 171.7 | **297.2** | 均匀图随机访问 + 哈希 dedup 双重 cache 敌意 |
| Q4 3跳+计数 | 48.4 | 57.3 | 纯吞吐型,行小 |

- **两条实证教训(2026-09-24,双双由"三方对照 + panic 断言"抓获)**:
  1. **ref Q3 use-after-realloc**:外层迭代 `sc.dsts[0..d1]`,循环体内 `sc.expand` realloc 同一 scratch——按 Zig 语义旧切片失效;arena 在特定分配历史下把回滚空间复用给新缓冲,外层读到被覆写的 hop1(少计 2)。测试二进制因 arena 布局"运气"未复现,**bench 二进制稳定复现**。教训:跨 realloc 持有切片 = UB;迭代前复制到独立缓冲
  2. **volcano Q4 静默 OOM 截断**:`alloc catch return null` 把分配失败当流结束,count 少了近一半(121M vs 229M)。教训:**OOM/错误绝不能伪装成正常语义**;现一律 @panic。也顺带展示了行式模型的本质局限:每路径物化 32B,scale 20 的 Q4 需要 ~7GB/千万路径,基准口径压至 4 起点 × 5k 工作量上限
- 调试方法论沉淀:**三方对照(实现A/实现B/朴素真值)+ 失配即 panic**,比单测断言强得多——两条 bug 都是它抓的

### M2.2 v2 向量化(2–3 周,核心)✅ 2026-09-24

- `DataBatch`:SoA 列 + NULL 位图,批 1024;算子接口改 `nextBatch` → `src/exec/vec.zig`
- **Expand 两阶段物化**:输入批 → 逐行物化进输出批;单行(超级节点)由 row_off/row_rem 状态机跨多个输出批分段 flush——hub 天然按批容量成段
- Filter:整批求值 → 原地压缩;`@Vector(4)` SIMD 比较(vs 常量特化);branchless null-mask
- 表达式列化:`src/exec/colexpr.zig`——Expr 树编译为后序节点数组(缓冲预分配、eval 零分配),与 M0 行式 `eval` 的语义等价(null 传播/混型提升/除零与溢出→null=丢行、NOT 的三值语义)由**随机对照测试**保障
- Dedup A/B(D7):hash(开放寻址)vs bitmap(n bits test-and-set)
- 交付:`vec.zig` + `colexpr.zig`,bench `--exec vec|both`

**v2 实测**(scale 20 / 16.7M 边,median ns/row;`zig build bench -Doptimize=ReleaseFast -- --exec both` 复现):

| query | v1 行式 | v2 vec | v2/v1 | 均匀图 v1 | 均匀图 v2 | 均匀图 v2/v1 |
|---|---:|---:|---:|---:|---:|---:|
| Q1 扫顶点+过滤 | 81.9 | 18.4 | 4.5× | 99.0 | 22.5 | 4.4× |
| Q2 1跳+过滤+聚合 | 113.7 | 27.5 | 4.1× | 213.9 | 36.9 | 5.8× |
| Q3 2跳+dedup(hash) | 72.9 | 19.1 | 3.8× | 327.3 | 175.6 | **1.9×** |
| Q3 2跳+dedup(bitmap) | — | **5.2** | **14.0×** | — | 126.2 | 2.6× |
| Q4 3跳+计数 | 33.3 | **2.9** | 11.5× | 77.4 | 9.2 | 8.4× |

**四条核心认知(M2.2 的学习成果)**:
1. **"每行物化 → 每批物化"的收益随算子链加深而放大**:Q1(单算子)4.4×,Q4(三级 Expand 链)11.5×——行式模型的开销按算子数乘法累积,这正是 Nebula 迭代器栈在深管道上的结构性劣势
2. **D7 悬案的数据答案:bitmap dedup 全面胜出**——幂律图 3.7×(5.2 vs 19.1),均匀图 1.4×。幂律图的 hop2 终点集中在低位 vid,bit 区热点缓存 + 免哈希计算;D7 据此定案:CSR 后端 dedup 默认 bitmap,hash 保留作对照
3. **均匀图 Q3 只有 1.9×——瓶颈不是计算而是访存**:随机 id 的哈希/bitmap 探测全是 cache miss,向量化救不了访存延迟(两种 dedup 都 ~130-180 ns/row)。这是 M2.3 morsel 并行的核心动机:多线程重叠 miss 延迟
4. **框架税核算(M2.4 验收项提前答)**:vec Q4 = 2.9 ns/row,对应两次物化 ≈ 2×M1 稠密直达扫描(1.3×2=2.6)→ 执行框架税 ≈ 11%,远低于 ×3 上限

**验收对照**:等价性测试全绿(volcano/vec/ref 三方,含随机图 + cap=8/13 压分段与尾段);5× 目标在 Q2(5.8×)/Q3(bitmap 14×)/Q4 达成,Q3-hash 未达——原因见第 3 条,属瓶颈转移而非实现缺陷,留 M2.3 解决
- 文件:`src/exec/vec.zig`、`src/exec/colexpr.zig`

### M2.3 v3 morsel 并行(1–2 周)✅ 2026-09-25

> API 前置确认(2026-09-25):0.16 有 `std.Thread.spawn/join/getCpuCount` 与 `std.atomic.Value`(load/store/fetchAdd/cmpxchg)、`std.atomic.Mutex`、`std.atomic.cacheLineForCpu`;**无 Pool/WaitGroup**——调度自写,这正是学习点。

**M2.3.0 worker pool 骨架(2–3 天,~150 行)** `src/exec/parallel.zig`
- N 个 `std.Thread.spawn` 常驻 worker;任务 = 顶点 morsel,`atomic.Value(u32)` 全局游标 fetchAdd 抢占(D6)
- 完成同步:`atomic.Value` 剩余计数 + 自旋(few pause)→ `std.atomic.Mutex` 兜底;**禁用条件变量**习作——先自旋出数据再决定要不要 futex
- 伪共享防护:per-thread 状态(局部计数/partial 聚合器/arena 游标)各自 padding 到 `cacheLineForCpu`;bench 里开/关 padding 对照,量化伪共享税

**M2.3.1 morsel 表(半天)**
- 查询期冷数据:按累计边数预算(64K 边)切顶点区间 → `morsels: []struct{vlo,vhi}`,幂律图上 hub 单独成段
- 与 M2.2 的 hub 分段物化状态机衔接:morsel 是"行 → 批"的再上游

**M2.3.2 Q1/Q2/Q4 并行化(2–3 天)**
- **per-thread QueryArena**(关键纪律:arena 非线程安全,绝不共享);每 worker 独立 DataBatch/scratch——M2.1 的 realloc 教训在并行下的推广:**跨线程共享可变 scratch = 必炸**
- Q1:顶点 morsel 分片,每线程局部 count → 合并(D8 partial)
- Q2/Q4:frontier 数据并行——morsel 内展开进线程局部输出缓冲,Q4 直接局部计路径数
- Filter/colexpr 无状态,天然并行;Expand 需要每线程一份(状态机实例化 per-thread)

**M2.3.3 Q3 并行 dedup(1–2 天,含 bitmap 副产品实验)**
- 方案 A(D8 定案):per-thread bitmap/hash partial → 合并。**bitmap 合并 = 按字 OR,无锁**——hash 合并需逐键聚合,对比实验本身就是一个学习单元
- 方案 B(对照):共享 bitmap 原子 OR(fetchOr)——测原子争用代价
- 预期:方案 A 赢;数据回答"合并阶段成本 vs 争用成本"

**M2.3.4 扩展曲线与归因(1 天)**
- 矩阵:Q1–Q4 × {1,2,4,8} 线程 × 两类图;画吞吐/加速比曲线
- 归因清单:内存带宽饱和?(Q4 在 M2.2 已是 347 Mrow/s,大概率撞带宽)原子争用?(游标/共享 bitmap)伪共享?(对照 padding 开关)负载不均?(morsel 完成时间方差,记录 per-thread 完成时间戳)
- 验收:均匀图 Q3(v2 = 175 ns/row,访存瓶颈)并行后应显著改善——**这是 M2.3 的核心假设检验**

**陷阱清单(执行前读一遍)**
1. 共享 arena / 共享可变 scratch = UB(M2.1 教训的并行版)
2. per-thread 状态必须防伪共享(padding)
3. 线程数 > 物理核时自旋等待会反噬;cap 到物理核
4. Windows 无 perf;归因靠计时差分 + 开关对照(伪共享/原子/批大小)
5. 种子集固定:并行版本的 Q1–Q4 结果必须与 v2 串行**完全一致**(等价性测试扩展到并行)

**实测结果**(2026-09-25,scale 20,8T vs 1T 加速比,Executor 常驻管线口径):

| query | 幂律图 | 均匀图 |
|---|---:|---:|
| Q1 扫顶点 | 3.2× | **6.9×** |
| Q2 1跳+过滤 | **3.3×** | 3.0× |
| Q3 2跳+bitmap dedup | 3.2× | 1.3×(残余瓶颈见下) |
| Q4 3跳计数(大口径) | 1.7× | **9.6×(超线性)** |

**核心认知(本阶段的学习成果)**:
1. **超线性是"访存延迟被并行掩盖"的直接证据**:均匀图 Q4 8T 达 9.6×——单线程时每跳随机访存串行等 miss,8 线程的内存级并行(MLP)把延迟重叠掉。这正是 M2.3 核心假设的验证(在 Q4 上最清晰地成立)
2. **并行化真正的坑全在共享与串行段,不在计算本身**。本次先后揪出七个:①Pool 按值返回 → worker 持悬垂指针(指针语义修复);②发布同步首版用"完成后 arrived"计数 → 第一次 run 死锁(idle 计数握手修复);③ArenaAllocator 自引用 → 拷贝进数组后算子持栈地址(先就位再 init,`buildPipeInto`);④跨任务流状态残留(ExpandOp.done/SeedsOp.cur)→ 第二任务直接 EOS(`resetTask`/`beginTask`);⑤Pool 热字段挤同一 cache line → 调度被伪共享序列化(`Padded` 分行);⑥小种子集 × 大预算 → 只有 1 个 morsel,并行=单线程+空转干扰(自适应细化,保证 ≥4×线程数个任务);⑦主线程串行建 morsel 走 vtable → Amdahl 封顶(morsel 缓存,一次构建跨查询复用——语义即计划缓存)
3. **D8 验证:per-thread bitmap OR 合并完胜共享 fetchOr**(8T 幂律:5.6 vs 13.7 ns/row;无锁合并 vs 每写一次原子 RMW)
4. **Q3 均匀图残余 1.3×**:每行工作太小(一次位写,~几 ns),任务粒度与合并串行段占比高;这是"并行开销 vs 工作粒度"的边界案例,诚实记录而非掩盖
5. 0.16 无 `std.Thread.sleep`(睡眠走 Io 接口);退避 = 自旋→yield 分档即可

### M2.4 基准矩阵与收口 ✅ 2026-09-25

**总矩阵**(scale 20 幂律图,median ns/row;均匀图数字见各小节;`zig build bench --exec ...` 复现):

| query | v1 volcano | v2 vec | v2+par(8T) | 全链路加速 |
|---|---:|---:|---:|---:|
| Q1 扫顶点+过滤 | 82 | 18 | **0.45** | **182×** |
| Q2 1跳+过滤+聚合 | 114 | 28 | **4.9** | **23×** |
| Q3 2跳+dedup | 73(hash) | 5.2(bitmap) | **1.4** | **52×** |
| Q4 3跳+计数 | 33 | 2.9 | 2.1* | 16× |

\* par Q4 用大口径(32 seeds × 200K),口径见 bench;v1 的 Q4 受行式物化 OOM 限制为小口径。

**M2 全链路叙事(一个数字一句话)**:行式→列式 4–11×(行开销随算子链放大)→ dedup 换 bitmap 再 3.7×(hub 邻居集中性)→ 并行再 3–7×(访存延迟被掩盖)。Q1 从 v1 到 v2+par 共 **182×**,每一层都有实测归因,没有一层是玄学。

**D9(batch 敏感性)**:256/1024/4096 各查询差异 ±15% 内,无单方向趋势——瓶颈在访存不在批调度。定案 1024 常量(`--batch` 参数保留供复现)。
**D11(Q1 跨后端,vec)**:CSR 12.7 vs KV 79.1 ns/row(**6.2×**),与 M1 布局结论同向;附带实证"KV 稀疏 vid 域 bitmap dedup 越界 → 强制 hash"(D7 活例)。
**D4/D5 定案**:见 DECISIONS.md(维持双实现 / 维持 expandInto,税 ≈11%)。

**遗留(需 WSL2/docker,不阻塞)**:RocksDB C API 对照、LDBC SNB、perf-stat 硬件计数器、同机 Nebula/Kuzu 外部对照。

### 验收清单

- [ ] 三版执行器对 Q1–Q4 **结果完全一致**(等价性测试——执行引擎最重要的测试模式)
- [ ] v2 相对 v1:Q2/Q3 至少 5×
- [ ] v3 线程扩展曲线 + 拐点解释
- [ ] 框架税:vec Expand ns/edge ≤ M1 直达扫描 × 3
- [ ] 新增单元测试 Debug + ReleaseFast 双过

### 已识别风险

1. 变长 expand 输出行数不可预测 → 分段 flush 策略先行设计,再写算子
2. 表达式列化的语义漂移(null 三值逻辑)→ 随机行生成器做行式/列式等价性测试
3. 线程 API 裸奔(std 无 Pool)→ worker pool 自写,备选方案:原子游标抢任务(最简)
4. Windows 无 perf 硬件计数器 → 指令数对照放 WSL2;本机以 ns/edge 与扩展曲线为准

**对照 Nebula / 阅读**:`src/graph/executor/`(`Query.h` 算子族、`Executor.cpp:767` runMultiJobs 即 morsel 思想)、`src/graph/context/iterator/`(SequentialIter 行式 ≈ 我们 v1;**Nebula 没有向量化层,v2 是"超越参照系"的一步**)、`src/storage/exec/EdgeNode.h`(下推算子、skipDecode_ 优化)。论文:Volcano(Graefe 1994)、X100(Boncz CIDR 2005)、Morsel(Leis SIGMOD 2014)、DuckDB(SIGMOD 2020)

## M3:前端——解析、计划、规则优化(3–4 周)✅ 2026-09-25

- **语法层**(`src/front/cypher.zig`):手写递归下降 lexer + parser(不用生成器;openCypher ANTLR grammar 做规则参照)。子集:`MATCH (a:Label {id: 5})-[r:KNOWS*lo..hi]->(b) WHERE <单谓词> RETURN count(b)|b.age|b [LIMIT n]`;关键字大小写不敏感;AND/OR 组合、多 pattern、无向边显式拒绝(有拒绝测试)
- **计划层**(`src/front/plan.zig`):AST → 逻辑计划(Scan/Expand/Filter/Limit/Aggregate,自底向上)+ **绑定阶段**(谓词列 `b.age` → 管线列 `age`)
- **RBO**:三条规则迭代到不动点,RuleStat 记录触发供 EXPLAIN——
  R1 FilterIntoScan(常量谓词下推,恒真/恒假与位置无关所以安全;属性谓词保守不下推,留 M4)、R2 LimitBelowFilter(Limit 穿过 1..1 Expand)、R3 LimitToScan(吸收为种子截断)。**语义边界全部有注释和测试**
- **物化**:execute() 复用 M2 vec 算子——变长 = frontier 逐层,1 跳 Expand 算子循环复用;WHERE 语义对齐 openCypher(过滤**绑定终点**,不截断中间路径——frontier 用未过滤展开,收集跳用列化谓词独立判行)
- **语义澄清(测试钉死)**:本引擎 `count(b)` = 路径绑定数(每条路径贡献 1),与 M2 ref 的 q3_distinct(去重)是两种合法语义;计数截断 LIMIT 作用于最终计数
- **修出的坑**:lexer `]->` 切成 `]`+`->`(parser 对齐单 token);测试图 ages 栈数组悬垂(第三例!arena 分配);expectEqual 不能比切片

**验收对照**:52/52 测试双模式全绿;端到端手算对照(Q1 形态 ×4:无谓词/变长/带谓词/LIMIT)全过;cypher 解析含非法输入拒绝测试

**对照 Nebula**:`src/parser/parser.yy`(结构)、`src/graph/validator/Validator.cpp:53`、`src/graph/planner/`、`src/graph/optimizer/`(无 Memo 简化版;mini-Cascades 留作 M4 选修)

**阅读**:Cascades(Graefe 1995)

## M4:图算法作为物理算子(3–4 周)✅ 2026-09-25(核心;全路径枚举/WCOJ 选修留后)

- **基础设施**(`graph.zig`):`denseEdgeList`(稠密边表)+ `ReverseCsr`(入边索引,dst 聚集,布局与 Csr 同构)——pull 侧的地基
- **BFS 双方向**(`algo/bfs.zig`):top-down(push)与 bottom-up(pull,未访问点反查入边命中 frontier 即停——**完全跳过 hub**),简化版 Beamer 切换启发(≥n/20 转 pull,<n/50 转 push);工作量口径 = edges_scanned
- **最短路**(`algo/sp.zig`):Dijkstra(自写 30 行二叉堆,权重对齐 PropertyGraph)+ 双向 BFS(交替扩展较小 frontier,相遇即层次和)
- **CLI**:`zig build algo -- [--scale 20 --kind both]`

**实测**(scale 20,8T 机器单线程口径):

| 指标 | 幂律图 | 均匀图 |
|---|---:|---:|
| DO-BFS 时间收益 vs push | **6.58×** | 5.03× |
| DO-BFS 边扫描节省 | **16.38×**(16.6M→1.0M) | 1.66× |
| 双向 BFS visited 比(双向/单向) | **0.007**(搜索树 0.7%!) | 0.007 |
| 双向 BFS 时间收益 | 12.5× | 8.1× |
| Dijkstra | 1.18 s/query | 2.83 s/query |

**核心认知(M4 的学习成果)**:
1. **DO-BFS 的收益结构在两类图上截然不同**:幂律图省的是"边扫描"本身(16×——pull 让 69K 度的 hub 根本不被扫);均匀图省的是"每边成本"(pull 命中即 break + 后期未访问点稀疏,1.66× 边扫描换 5× 时间)——同一算法,两种收益来源
2. **双向 BFS 是 hub 问题的第二把刀**:0.7% 搜索树意味着绕开了"从 hub 一侧膨胀"的代价;它与 DO-BFS 互补(DO 省**边**、双向省**点**)
3. **本阶段第三个悬垂指针案例**:ReverseCsr.build 的 counts 就地存 offsets[1..] 再做前缀和,偏移位错半格 → 散射留洞 → srcs 读到未初始化内存(0xAAAAAA…越界),还连带伪装成"双向 BFS 误报不可达"。教训:**计数数组与 offsets 分开分配**,偏移位错误靠最小复现打印定位
4. Dijkstra 慢的归因留作开放题(每点 vtable 间接 + 堆操作;向量化松弛是 M5+ 方向)

**对照 Nebula / 阅读**:Beamer et al., Direction-Optimizing BFS (2012);GAPBS 的 push/pull 实现;`src/graph/executor/algo/`(Nebula 的最短路执行器如何处理早停)

**验收**:DO 与 push visited/levels 逐位一致(随机图多种子);Dijkstra vs Bellman-Ford oracle 一致;双向与单向 dist 一致——全部测试钉死(59/59)

**对照 Nebula**:`src/graph/executor/algo/`(ShortestPath/AllPaths/Subgraph——注意早停与内存控制)

## M5:持久化与 WAL(2–3 周)✅ 2026-09-25

> 设计蓝图(写 WAL + CSR 主干 + delta 区 + 后台重整)见上文《M1 延伸:CSR + KV 结合布局》小节;Kuzu 是最同构的参照实现。

- **WAL**(`wal.zig`):32B 记录 `[len][crc32][lsn+src+dst+weight]`,顺序追加;三档 fsync 策略(each/batch(k)/none);撕裂 tail = 崩溃语义(半条丢弃,CRC 不过即停);lsn 单调 + 快照水位
- **DeltaStore**(`store.zig`):CSR 主干(读)+ per-vertex delta(写,O(1) 追加);`neighbors = CSR 段 ++ delta 段`;`compact()` 全量重建吸收 delta(offsets 按 universe 预分配——顶点增长不越界);快照 = 主干整段 dump(Windows 无 mmap,整读加载;`std.posix.mmap` 版留 WSL2);恢复 = load 快照 + 重放 lsn > 水位
- **CLI**:`zig build wal -- [--edges 200000]`(三档吞吐/hub delta 读/compact/恢复)

**实测**(20 万边,70% 写入 64 个热点顶点):

| 指标 | 数值 |
|---|---:|
| fsync each | 28.7 万 edges/s |
| **fsync batch(512)** | **303 万 edges/s(group commit 10.6×)** |
| no fsync | 270 万 edges/s(与 batch 同量级 → fsync 成本被摊薄到可忽略) |
| hub delta 读 vs CSR 读 | 1.8 vs 1.8 ns/edge(小段连续内存,不输主干) |
| compact 20 万边 | 9.9 ms,语义不变(测试钉死) |
| 恢复:重放 10 万条 | 1.65 s,可见边 200000/200000(kill -9 语义 ✓) |

**核心认知**:
1. **group commit 是吞吐的生命线**:每次事务 fsync 28.7万/s → 批量 fsync 303万/s(10.6×),再往上"完全不 fsync"几乎不再涨——批量把 fsync 成本摊薄到每边可忽略,这就是 Nebula raft batch / MySQL group commit 存在的理由
2. **delta 区并不慢**:hub 的 2292 条 delta 边读速度与 CSR 主干持平(都是连续内存);delta 的真正代价是"每顶点一跳间接 + 无法整段预取",要等 delta 更大才显现
3. **checkpoint 流程语义**:snapshot 只固化 CSR 主干,**compact 必须先于 snapshot**(实证:漏 compact 则快照丢光 delta,恢复"丢数据");恢复时 offsets 尾部槽须填快照末值,否则重放新增顶点的 CSR 段下溢(第三个内存布局类 bug)

**验收**:kill -9 语义(丢内存不丢已确认写入)✓;compact 前后 neighbors 语义不变 ✓;撕裂 tail 容忍 ✓;61/61 测试双模式全绿

**对照 Nebula**:`src/kvstore/wal/`(FileBasedWal、AtomicLogBuffer)、`src/kvstore/Part.cpp:215`(commitLogs 批量原子提交)

## M6:服务化 + 自建异步运行时(2–3 周)✅ 2026-09-25

- **DAG 调度器**(`async/dag.zig`,~200 行):三条 Nebula 语义——①in-degree 原子计数,依赖全完成即触发;②**失败向全树广播**,未执行节点统一转 cancelled;③worker 线程池执行 + 主线程等待终结态。真实踩坑:**失败路径也必须对 dependents 做 in-degree 通知**,否则下游永不入队、无法被取消 → 主线程死等(死锁实证;Nebula notifyError 主动遍历取消是同一个问题的主动版)
- **协议**(`protocol.zig`):请求 `[magic 'ZG'][len][查询文本]`、响应 `[status][len][结果]`;帧编解码与查询处理(handleQuery 纯函数)分离,各自可测;坏 magic/截断/超限防护
- **StoreStorage 适配器**(`store_storage.zig`):DeltaStore → Storage trait——执行引擎直接服务持久化存储
- **serve/q**(`serve_main.zig`/`q_main.zig`):TCP 监听(0.16 `Io.net`)+ 每连接一线程 + 每请求独立 QueryArena;真 socket 端到端验证(WHERE 查询 COUNT=1948 / 解析错误 / 不存在顶点 COUNT=0 / 重复查询稳定)
- **闭环达成**:客户端文本 → TCP → 解析 → 绑定 → RBO → 向量化执行 → 响应

**M6 的坑**:①跨分配器 free(resp.result 分配在查询 arena 却用 gpa free → SmpAllocator 对齐 panic,连接线程 abort);②旧 serve 进程锁住 zig-out exe,install AccessDenied,q 一直连着带 bug 的旧二进制(冒烟结果诡异的一半原因);③Git Bash 控制台对 Windows exe 输出的交错显示,差点误导成协议 bug——**落文件验证**才看清全貌

**对照 Nebula**:`src/graph/scheduler/AsyncMsgNotifyBasedScheduler.cpp`(语义来源)、`src/graph/service/GraphServer.cpp`(Thrift 监听形态)

**对照 Nebula**:`src/graph/scheduler/AsyncMsgNotifyBasedScheduler.cpp`、`src/graph/service/`

## M7(可选):分片与下推 ✅ 2026-09-25

- **实现**(`dist.zig` + `dist_main.zig`,`zig build dist`):Nebula 同款 edge-cut(边挂源点,vid%N 分片);进程内多分片 + **逻辑 RPC 计费**(调用次数/传输 vid 数/折算字节——诚实边界:无真网络,真实网络再叠加延迟项只会放大结论)
- **两种执行形态**:scatter-gather(每跳把 frontier 分组拉回全部出边)vs push-down(分片持本地 visited 逐跳扩展,**每跳转投 emigrants** 到目标分片)
- **实测**(scale 20,3 跳,256 seeds,PD distinct 与单机 540945/665962 逐轮校验一致):

| 传输量(MB) | 幂律图 SG / PD | 均匀图 SG / PD |
|---|---:|---:|
| 2 分片 | **193 / 1.9(103×)** | 13.2 / 2.7 |
| 8 分片 | **193 / 3.6(54×)** | 13.2 / 4.7(PD 反超) |

**M7 的核心认知(路线收官)**:
1. **幂律图上"拉边"是灾难**:hub 的 69K 度边 × 每跳全量回传 = 193MB;下推只传 frontier/emigrants(2–4MB)——这就是 Nebula 把 GetNeighbors 下推到 storaged 的定量理由
2. **均匀图上结论反转**:frontier 巨大而边少,SG 只拉 13MB;PD 的 emigrant 转投反而更多(4.7MB)——**分布式策略必须跟着度分布走**,没有普适赢家
3. **下推 ≠ 省跨分片跳**(第一版纯本地 BFS 丢跨分片跳,distinct 偏小的现场教学):每跳仍需一轮 emigrant 转投同步,"下推"省的是**中间边回传协调节点**
4. PARTIAL_SUCCEEDED 语义、Raft 一致性、副本均衡——明确不做(学习目标外)

**对照 Nebula**:`StorageClientBase::clusterIdsToHosts`(批量聚簇)、`GetNeighborsProcessor.cpp:208` 下推算子树

---

## 深化一(M8):双向 Dijkstra + 向量化松弛实验 ✅ 2026-09-25

M4 遗留的两个 Dijkstra 方向,一次做完(`algo/sp.zig` 增补,`zig build algo` 新增两节):

- **ReverseWeighted**(入边 + 权重,dst 聚集)——双向 Dijkstra 的回侧索引
- **双向 Dijkstra**:交替扩展较小堆;标准终止条件 `top_f + top_b ≥ mu`;松弛时/ settle 时双检查更新 mu(正确性:20 对随机点对与单向**逐对硬校验一致**)

**实测**(scale 20,8 对随机 (src,dst),`zig build algo -- --srcs 2 --pairs 8` 复现):

| 指标 | 幂律图 | 均匀图 |
|---|---:|---:|
| 双向 Dijkstra 时间收益 | **41.7×**(635→15 ms/对) | **180×**(1707→9 ms/对) |
| 向量化松弛收益 | 1.18× | 1.08× |

**核心认知(深化一)**:
1. **双向 Dijkstra 是 M4 的收官之笔**:与双向 BFS 同源(0.7% 搜索树),带权版收益更极端(180×)——每多一跳代价按权重累加,双向把搜索球半径砍半的收益被权重放大
2. **gather 墙实锤**:向量化松弛只有 1.08–1.18×——`dist[dst]` 是随机索引 gather,Zig 无 portable gather,lane 凑数本身是标量循环;SIMD 救不了随机访存(M2.2 均匀图 Q3 的同一堵墙)。**这就是为什么工业界 Dijkstra 优化走 delta-stepping/桶队列而非 SIMD**——负结果也是结果
3. 两次实验构成一组对照:同一个"随机访存是敌"的原理,双向是**算法级解法**(少访问),向量化是**微架构级尝试**(救不了)——优化要选对层面

---
## 深化二(M9):delta-stepping SSSP——桶数组替代堆 🔨 M9.1/M9.2 ✅(2026-09-25),M9.3 并行待做

> 机制与语义(轻/重边分类、桶内自洽、三退化方向)已在开发讨论中讲透,本节只写实验设计与验收。**分工定位:双向 Dijkstra 管点对查询(M8),delta-stepping 管单源全图(S→所有点)——两者正交,都保留。**

**基线(M4/M8 实测)**:堆版全源 SSSP = 635ms/源(幂律)/ 1707ms(均匀)@ scale 20;gather 墙 1.08–1.18×(松弛的随机访存不可修)→ **诚实预期:总收益 1.5–3×**,超额部分来自堆开销(20 层 sift 随机交换 + 16B/项惰性垃圾)被 4B 顺序桶摊掉。

### M9.1 串行 DeltaStepper ✅ 2026-09-25

- `src/algo/delta.zig`:桶数组(ArrayList 动态生长)+ 单调桶指针 + 桶项带插入距离 d
- **关键语义决策:桶项带 d 做过期判定,不用 settled 数组**——同桶内的再改进(轻边回填)必须允许再次处理,settled 标志会吞掉它们(第一版设计踩过,单测钉死)
- 正确性:手算图(含 0.125 边界权重 + 零权边)+ 随机图 3 档 Δ 逐点 1e-9 对照 + 不可达点 inf 保持——全过

### M9.2 Δ 扫描与归因 ✅ 2026-09-25

**实测**(scale 18 幂律,堆基线 166ms/源;`zig build algo -- --scale 18`):

| Δ | ms/源 | vs 堆 |
|---|---:|---:|
| 1/64 | 70.9 | 2.34× |
| **1/32** | **58.5** | **2.84×(谷底)** |
| 1/16 | 60.7 | 2.74× |
| 1/8 | 58.7 | 2.83× |

(比例插值曲线平坦段宽;scale 20 的堆基线 818–1006ms,粗 Δ 1/4、1/2 直接 OOM)

**核心认知**:
1. **2.34–2.84×,命中 1.5–3× 预期带**——堆开销(sift 随机交换)确实被顺序桶摊掉,但 gather 墙(松弛随机访存)封顶,不会无限涨
2. **U 形右半是灾难性的**:粗 Δ 的同桶级联在 scale 20 直接 OOM(109M 条 × 16B = 1.7GB,v1/v2 两版都实测)——Δ 的右边界不是性能问题而是生存问题
3. **两个实现教训(都有单测/注释)**:(a) 桶项必须带插入距离做过期判定,settled 数组会吞掉同桶再改进;(b) "延迟重边到桶排空后全出边重松"级联放大 40 倍——经典论文的"立即按目标桶插入"才是正解,"延迟"指等扫描到该桶,不是攒着
4. **串行收益温和(2–3×)是文献已知结论**——delta-stepping 的主事件是桶内并行(M9.3)

### M9.3 桶内 morsel 并行 ✅ 2026-09-25

- **实现**(`algo/par_delta.zig` + `par_delta.ssspParallel`):桶项切 morsel(2048 项)喂 M2.3 的 Pool;dist 用**原子位最小值**(`fetchMin`——非负 f64 位模式与浮点序单调,无 CAS 循环);轻/重分类进各线程 arena 缓冲,轮末主线合并(轮间 barrier)
- **实现踩坑实录**:(a) **播种漏写 `bits[src]=0`** → 回边"改进"源点,dist[0]=0.625(原子位视图与输出数组双轨,漏一边就是静默错);(b) **pending 计数语义错**——light 进 work 不计 pending,计了外层永不退出(实证 OOM);(c) 第一版 drain-rounds + work 双循环结构绕出死循环,重写为"桶即工作列表"与串行 1:1 同构后问题消失
- **实测**(scale 18,Δ=1/32,vs 并行版 1T 口径):

| 线程 | 幂律图 ms/源 | 加速 | 均匀图 ms/源 | 加速 |
|---|---:|---:|---:|---:|
| 1T(并行版) | 159.7 | 1.0× | 178.5 | 1.0× |
| 2T | 138.4 | 1.15× | 120.6 | 1.48× |
| 4T | 110.4 | 1.45× | 91.2 | 1.96× |
| 8T | 106.2 | 1.50× | 101.3(退化) | 1.76× |

- **归因**:扩展比远低于线性——每轮 barrier 同步 + 轮数多(桶内多轮 refill)+ fetchMin 争用(69K 度 hub 的边全挤同一个原子位)。"hub 的原子位"正是分布式/并行 SSSP 文献里著名的 hotspot,并行 delta-stepping 的工程难点就在这
- 正确性:与串行逐点 1e-9 一致(1/2/4 线程 × 手算图 + 随机图)全过

### M9.4 收口 ✅ 2026-09-25

- bench 三行对照(scale 18 幂律):堆 **163.7ms** / delta 串行 **58.5ms(2.8×)** / delta 并行 8T **106.2ms(1.5×)**——并行版比串行慢(同步开销 > 计算节省,桶内轮数多的图更甚),**工程结论:并行 delta-stepping 的收益依赖图的直径与分桶质量,不是免费午餐**
- README 分工表:点对 → 双向(M8);全源 → delta-stepping(M9);gather 墙 → 换数据结构不换 SIMD

### 风险清单(更新)

1. ~~Δ 甜点平坦~~ → 实测谷底清晰(1/32–1/8 平坦段,1/64 右倾)
2. ~~桶数组内存~~ → scale 20 粗 Δ OOM 已实证并记录(右半 U 形铁证);细 Δ 无虞
3. 并行版原子 min 争用(M9.3 待验)
4. ~~过期项积累~~ → 过期跳过语义正确(测试钉死)

**对照 Nebula / 阅读**:Meyer & Sanders 2003(δ-stepping 原论文,并行 SSSP 的标准算法);GAPBS 的 SSSP 实现;Nebula 无此算法(storage 层不跑图遍历),并行形态参照 Gallai 系并行最短路综述

---

### 收官小结

**M0–M7 全路线完成(2026-09-25)。** 一条完整的图数据库学习路径:类型/内存 → 存储布局(12–40× 差距)→ 三版执行引擎(全链路 182×)→ Cypher 前端 → 图算法算子(DO-BFS 6.6×)→ WAL 持久化(group commit 10.6×)→ 服务化闭环 → 分片下推(103× 传输差)。每个数字都有实测归因,十项设计决策全部定案,四个里程碑级的坑实录在案。深化方向自选:WSL2 外部对照(RocksDB/LDBC/perf-stat)、向量化松弛 Dijkstra、mini-Cascades 优化器。

---

## 基准纪律(贯穿全程)

- **数据集**:LDBC SNB + graph500 Kronecker + 均匀随机图,结论必须至少在两类图上成立
- **指标**:吞吐(边/秒)、p50/p99、cache-misses/边(`perf stat`,Windows 用 WSL2)、线程扩展曲线
- **基线**:同机 Nebula(源码在 ../nebula)+ Kuzu;每阶段回答"我落在两者之间哪里、为什么"
- **Zig 陷阱**:Debug/ReleaseSafe/ReleaseFast 三档都跑(ReleaseSafe 边界检查开销本身就是学习点);基准不用带检测的分配器,但要定期切回抓泄漏

## 常见的坑

1. 不要跳过 v1 直接写向量化——没有慢基线,快版本的所有决策没有参照
2. M2 之前全部同步代码;异步只在 M6 引入
3. Zig 版本钉死,升级是独立任务
4. 抵抗"把 Nebula 抄全"的冲动:权限/session/多 space/Thrift 兼容与性能无关,永远不做

## 参考资料

- **执行引擎**:Volcano 模型(Graefe, "Query Evaluation Techniques for Large Databases", 1994);MonetDB/X100 向量化(Boncz et al., CIDR 2005);Morsel-Driven Parallelism(Leis et al., SIGMOD 2014)
- **优化器**:The Cascades Framework(Graefe 1995)
- **图处理**:GAP Benchmark Suite(SBeamer et al.);GraphMatrix/CSR 表示论;LightNDC / worst-case optimal join
- **工程参照**:TigerBeetle(数据库 + Zig 全自研的先例,其设计文档值得通读);DuckDB internals 博客;Kuzu 源码(嵌入式图数据库,CSR 代表)
- **Nebula 源码**:本机 `../nebula`,按各里程碑"对照"小节阅读
