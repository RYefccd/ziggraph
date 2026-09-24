# 设计决策记录(DECISIONS.md)

> 用途:**开放设计决策台账**。状态:✅ = 已定案;🕐 = 待复核(默认已采用,
> 等实验数据);🔁 = 已改方案。2026-09-24 与用户过审一轮:D3/D8 用户拍板,
> D1/D2/D6/D10 按推荐定案,D4/D5/D7/D9 挂起等 M2.4 数据,新增 D11。

| # | 决策 | 阶段 | 状态 |
|---|---|---|---|
| D1 | "执行零分配"纪律的边界(物化缓冲怎么办) | M2 全程 | ✅ 分阶段定案 |
| D2 | NULL 的向量化表示:`[]u64` 位图 vs `[]bool` | M2.2 | ✅ `[]u64` 位图 |
| D3 | Storage trait:运行时 vtable vs comptime 泛型 | M2.0 | ✅ vtable(用户拍板) |
| D4 | KV 后端的属性存储:value 平行列 vs 破坏 M1 基线 | M2.0 | 🕐 等 M2.4 |
| D5 | Expand 的消费接口:统一物化进调用方缓冲 vs 双表示视图 | M2.0 | 🕐 等 M2.4 |
| D6 | morsel 切分:按边数预算 vs 固定顶点数 | M2.3 | ✅ 边数预算+原子游标 |
| D7 | dedup/group-by 哈希:自写开放寻址 vs 更复杂方案 | M2.1+ | ✅ bitmap 定案(A/B 数据) |
| D8 | 聚合并行合并:per-thread partial vs 共享 striped hash | M2.3 | ✅ 简化:仅 partial(用户拍板) |
| D9 | batch size:1024 常量 vs 可配 + 敏感性实验 | M2.2 | 🕐 等 M2.4 |
| D10 | Q3/Q4 语义钉死(全局 distinct / 路径数;截断顺序约定) | M2.0 | ✅ 语义维持 |
| D11 | KV 后端顶点域(加 vertex key 空间?) | M2.4 | 🕐 推荐 (a) |

---

## D1:"执行零分配"的边界 ✅(分阶段)

M0 建立了"表达式求值零分配"纪律。M2 的 Expand 输出行数不可预测(变长),物化缓冲必须能增长。
**定案**:
- M2 阶段:batch 与物化缓冲预分配于 QueryArena,只允许**增长性分配**(计入 QueryArena 统计);执行稳态(无增长时)零分配仍是验收项。
- M4/M5 阶段:引入**显式查询内存预算**(类似 Nebula memory watermark + KILL QUERY),超限**硬失败**——不做静默降级(Q4 静默 OOM 截断的教训,2026-09-24 已付学费)。

## D2:NULL 位图表示 ✅

`[]u64` 位图(bit=1 为 NULL),配 and/or/not/popcount 工具——DuckDB/X100 同构,练 branchless 与按字运算。若学习坡度过陡可降级 `[]bool`(只动 batch.zig 一个文件),暂不需要。

## D3:Storage trait 形态 ✅(2026-09-24 用户拍板:vtable)

**定案**:运行时 vtable(`numVertices/degree/expandInto/indexOfVid/vertexAge`)。
理由:`--storage` 运行时切后端是"布局 × 执行"交叉实验的刚需;对照 Nebula 的 KVEngine 抽象;每顶点一次间接调用折算 <0.1 ns/边,可忽略。
comptime 的练习不缺:M2.2 的表达式列化与 `@Vector` 特化是主场。可选:M2.4 拿单个算子做 comptime 特化对照,量化间接调用税。

## D4:KV 后端的属性从哪来 🕐(等 M2.4)

真实 Nebula 把边属性放在 KV 的 value 里。M1 的 `SortedEdgeKv` 是纯 32B key(无 value)。
**当前默认**:新增 `SortedEdgeKvWeighted`(key 40B = 32B key + f64 value),**保留 M1 的 32B 基线不动**——M1 布局对比数字不因此失效。
**待定**:M2.4 交叉实验需要 40B 口径时,是否合并成一个带可选 value 的实现(需重测 M1 基线,约 5 分钟,但"已记录基线不悄悄失效"是纪律)。

## D5:Expand 的消费接口 🕐(等 M2.4)

**当前默认**:统一 `expandInto(idx, dsts_out, weights_out)`——两后端都物化进调用方缓冲。CSR 多付一次拷贝,计入"该后端的布局代价"(诚实定价)。
**待定**:M2.4 框架税数据出来后,若 CSR-only 的税显著,给 trait 加可选 `expandView`(返回切片视图)——纯增量方法,不动执行器。

## D6:morsel 切分策略 ✅

按**累计边数预算**切分(如 64K 边/morsel)+ 原子游标抢任务。幂律图下固定顶点数会让多数 morsel 空转、单线程被 hub 卡死(GAPBS 结论);无竞争方案。工作偷取(work stealing)仅在扩展曲线显示残余不均时再考虑。

## D7:dedup/group-by 的哈希结构 ✅(2026-09-24 A/B 实验定案)

**定案**:CSR 后端 dedup **默认 bitmap**(n bits test-and-set),hash(开放寻址)保留作对照。
**实验数据**(scale 20,ns/row):幂律图 bitmap 5.2 vs hash 19.1(3.7×);均匀图 126 vs 176(1.4×)。
幂律图 hop2 终点集中在低位 vid → 位图区热点缓存 + 免哈希计算。均匀图下两者都受 cache miss 支配,差距缩小——结论:稠密 id 域首选位图;稀疏域(KV 后端 vid)仍需哈希。

## D8:聚合并行合并 ✅(2026-09-24 用户拍板:简化)

**定案**:只实现 **per-thread partial → merge**(count/sum 零争用,几乎必赢);砍掉共享 striped hash——它只在"超大基数 group-by"场景有意义,M2 没有该场景。省下的时间投给 D7 的 bitmap A/B。

## D9:batch 大小 🕐(等 M2.4)

`comptime` 常量 1024(DuckDB STANDARD_VECTOR_SIZE 同量级)。M2.4 做 256/1024/4096 敏感性实验后定。

## D10:Q3/Q4 语义钉死 ✅

Q3 = 所有 seed 的 2 跳终点**全局去重**计数(顺序无关,等价性测试稳);Q4 = 从 seed 出发的**长度为 3 的路径数**(多重数计);起点集用带工作量上限的随机采样,上限写入 QueryParams——**不引入算子层截断**。衍生 D11。

## D11:KV 后端顶点域 🕐(2026-09-24 讨论新增)

**问题**:CSR 的 Q1 遍历全部顶点;KvStorage 只能表达"有出边的顶点"(没有 vertex KV)——M2.4 做 Q1 跨后端对比时口径不一致。
**推荐 (a)**:给 KV 后端加顶点 key 空间(模拟 Nebula 的 vertex KV,排序数组即可,工作量小,顺便完整复刻"顶点也是 KV"的设计)。
备选:(b) ref 的 Q1 改"有出边顶点"口径;(c) Q1 放弃跨后端对比。随 M2.4 交叉实验实施时定案。

---
*2026-09-24 建立;2026-09-24 首轮过审(D3/D8 用户拍板)。下轮复核点:M2.4 的 D4/D5/D9 + D11 定案。*
