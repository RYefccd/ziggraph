# ziggraph

学习型高性能图查询引擎,用 Zig 0.16 实现。路线图与进度见 [ROADMAP.md](ROADMAP.md)。

参照系是本机的 NebulaGraph 源码(`../nebula`),每个模块都有对应的 Nebula 实现可对照阅读:

| ziggraph 模块 | 内容 | 对照 Nebula |
|---|---|---|
| `src/value.zig` | Value tagged union、null/类型语义 | `src/common/datatypes/Value.h` |
| `src/codec.zig` | 二进制编解码(零拷贝解码) | `src/codec/RowWriterV2.h` |
| `src/expr.zig` | 标量表达式树、三值逻辑 | `src/common/expression/` |
| `src/query.zig` | 查询级 arena + 分配统计 | `src/common/base/ObjectPool.h` + `src/graph/gc/` |
| `src/datagen.zig` | Kronecker(幂律)/均匀图生成器 | graph500 风格 |
| `src/graph.zig` | 内存 CSR 图 + VID 开放寻址哈希 | `src/common/utils/NebulaKeyUtils.h`(对照方) |
| `src/kvstore.zig` | Nebula edge key 布局(32B)的排序 KV | `src/kvstore/RocksEngine.h`(对照方) |
| `src/rowcodec.zig` | comptime schema 行编解码 | `src/codec/RowWriterV2.h` |
| `src/bench.zig` | 基准框架(min/median/p99) | — |

## 快速开始

```bash
zig build test    # 运行全部单元测试(28 个)
zig build run     # M0 demo
zig build bench -Doptimize=ReleaseFast -- [--scale 20 --kind both]   # M1 布局基准
```

Zig 版本:**0.16.0**(钉住,见 ROADMAP)。

## 当前状态:M3 ✅(2026-09-25,下一步 M4 图算法算子)

M0–M3 交付:Value/arena → 存储布局 → 三版执行引擎 → **前端**(手写 Cypher 子集
递归下降解析器 + 逻辑计划 + 3 条 RBO 规则 + 绑定 + 物化复用 vec 算子)。

```bash
# M3 能力一览(测试覆盖):
# MATCH (a:Person {id: 5})-[r:KNOWS*1..2]->(b) WHERE b.age > 30 RETURN count(b) LIMIT 10
```

**M2 总矩阵**(scale 20 幂律图,median ns/row):

| query | v1 | v2 | v2+par(8T) | 全链路 |
|---|---:|---:|---:|---:|
| Q1 扫顶点+过滤 | 82 | 18 | 0.45 | **182×** |
| Q2 1跳+过滤+聚合 | 114 | 28 | 4.9 | 23× |
| Q3 2跳+dedup | 73 | 5.2 | 1.4 | 52× |
| Q4 3跳+计数 | 33 | 2.9 | 2.1* | 16× |

行式→列式 4–11×(行开销随算子链放大)→ bitmap dedup 再 3.7×(hub 邻居集中)→
并行再 3–7×(访存延迟被掩盖,均匀图 Q4 超线性 9.6× 是直接证据)。

M3 新增:语义对齐 openCypher 的变长 WHERE(过滤绑定终点,
不截断中间路径)、count(b)=路径绑定数、RBO 规则触发可观测。

下一步:**M4 图算法物理算子**(变长 BFS/dijkstra/双向、@prefetch bitmap frontier;
业界方向优化 BFS 实验也在此)。
