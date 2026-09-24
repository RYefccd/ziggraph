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
| M1 | 图存储布局(CSR vs KV)+ 行编解码 | ⬜ |
| M2 | 执行引擎(迭代器→向量化→morsel) | ⬜ |
| M3 | 解析器 + 计划生成 + RBO | ⬜ |
| M4 | 图算法物理算子 | ⬜ |
| M5 | WAL 持久化 | ⬜ |
| M6 | 服务化 + 异步运行时 | ⬜ |
| M7 | (可选)分片与下推 | ⬜ |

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

## M1:存储布局——第一个性能认知(3–4 周)

图查询性能的第一决定因素是物理布局,先亲手建立这个认知。

**做什么**:
- **v1 内存 CSR**:邻接表 `src → 连续 [edge…]`(offset 双数组),VID→offset 开放寻址哈希
- **v2 RocksDB KV 路径**:C API 绑定,照 Nebula 的 key 布局 `type(1)+part(3)+src+edgeType+rank+dst`,出边挂源点前缀,prefix bloom
- **行编解码**:comptime 按 schema 生成(定长偏移 + NULL 位图),对标 `RowWriterV2`

**验收清单**:
- [ ] LDBC SNB(真实偏斜)+ graph500 Kronecker(幂律)各造 1–2 千万边
- [ ] 1 跳展开:ns/边、`perf stat` cache-misses/边、L3 命中率——量化 CSR vs KV 差距及其来源
- [ ] RocksDB block cache 大小 × 2 跳延迟曲线
- [ ] `@prefetch` 预取下一跳 offset 的收益测量

**对照 Nebula**:`src/common/utils/NebulaKeyUtils.h:13`、`src/codec/RowWriterV2.h:25`、`src/kvstore/RocksEngine.h`、`src/kvstore/RocksEngineConfig.cpp`

## M2:执行引擎——路线核心(5–6 周)

三个递进版本,每一步都跑同一组基准:

1. **v1 Volcano 迭代器**(1 周):`Scan → Expand → Filter → Project → Aggregate`,open/next/close。慢,但是基线
2. **v2 向量化**(2–3 周):批 1024 列式批(SoA + NULL 位图),算子间传 batch;`@Vector` SIMD 过滤、branchless null-mask
3. **v3 morsel 并行**(1–2 周):`std.Thread.Pool` + WaitGroup,顶点 batch 切 morsel 分发,聚合 per-thread partial → merge;测吞吐随 1/2/4/8 线程扩展曲线

**固定基准查询集(全程使用)**:
- Q1 点查属性
- Q2 1 跳 + filter + count
- Q3 2 跳 + dedup
- Q4 3 跳扇出(考验 dedup 数据结构:哈希 vs bitmap)

**验收清单**:
- [ ] v1→v2 每行指令数下降(IPC / 每算子耗时对比)
- [ ] v3 线程扩展曲线 + 拐点解释(内存带宽?原子争用?)
- [ ] 与同机 Nebula、Kuzu 对比同构查询

**对照 Nebula**:`src/graph/executor/`(Executor.cpp:767 runMultiJobs 即 morsel 思想)、`src/graph/context/iterator/`、`src/storage/exec/EdgeNode.h`(下推算子、skipDecode_ 优化)

**阅读**:Volcano(Graefe 1994)、MonetDB/X100(Boncz 2005)、Morsel-Driven Parallelism(Leis 2014)

## M3:前端——解析、计划、规则优化(3–4 周)

- Cypher 微子集:`MATCH (a:Person {id:$v})-[:KNOWS*1..2]->(b) WHERE b.age > 30 RETURN count(b)`
- 手写递归下降解析器(不用生成器)→ AST → 逻辑计划 → 物理计划映射到 M2 算子
- RBO:filter/limit 下推、列裁剪;`EXPLAIN` 输出;测试断言"filter 确实推到了 Expand 之下"

**对照 Nebula**:`src/parser/parser.yy`(结构)、`src/graph/validator/Validator.cpp:53`、`src/graph/planner/`、`src/graph/optimizer/`(先做无 Memo 简化版,理解后可试 mini-Cascades)

**阅读**:Cascades(Graefe 1995)

## M4:图算法作为物理算子(3–4 周)

- 变长扩展 1..k:BFS frontier 逐层;visited 集合 bitmap vs 哈希对比
- 最短路:Dijkstra → 双向 BFS,幂律图上双向的收益
- 全路径枚举:内存水位控制(arena 设计的真正考验)
- 选修:triangle counting、worst-case optimal join

**验收**:Q4 上"逐层向量化 BFS" vs "朴素路径枚举";超级节点对 batch 切分与 dedup 的冲击。

**对照 Nebula**:`src/graph/executor/algo/`(ShortestPath/AllPaths/Subgraph——注意早停与内存控制)

## M5:持久化与 WAL(2–3 周)

- WAL + group commit + 可配 fsync 策略:三档写吞吐对比(每事务/每批/不 fsync)
- 快照 = 全量 dump CSR,mmap 加载(`std.posix.mmap`)
- 验收:`kill -9` 不丢已确认写入

**对照 Nebula**:`src/kvstore/wal/`(FileBasedWal、AtomicLogBuffer)、`src/kvstore/Part.cpp:215`(commitLogs 批量原子提交)

## M6:服务化 + 自建异步运行时(2–3 周)

- TCP 服务器 + 长度前缀二进制协议;每连接一线程或 libxev 事件循环
- 自写 ~500 行 future/executor,复刻 `AsyncMsgNotifyBasedScheduler` 语义:DAG in-degree 计数 + 完成回调 + 失败广播
- 至此闭环:客户端发 Cypher 子集 → 解析 → 优化 → 向量化并行执行 → 返回

**对照 Nebula**:`src/graph/scheduler/AsyncMsgNotifyBasedScheduler.cpp`、`src/graph/service/`

## M7(可选):分片与下推

不做 Raft。按 VID 哈希把 CSR 分片到 N 进程,协调节点 scatter-gather:
- 1 跳:VID→进程路由批量聚簇(对照 `StorageClientBase::clusterIdsToHosts`)
- 2–3 跳:观察 RPC 轮数与数据搬移量随跳数的放大(对照 `GetNeighborsProcessor.cpp:208` 的下推设计)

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
