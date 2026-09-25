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

## 当前状态:M2 ✅(2026-09-25 收口,下一步 M3 前端)

M0–M2 全链路交付:Value/arena → 存储布局(CSR vs KV + vertex KV)→ **三版执行引擎**
(v1 Volcano 行式 → v2 向量化(列化表达式编译器 + 两阶段 Expand 物化 + @Vector 过滤)
→ v3 morsel 并行(自写 worker pool + 常驻 Executor 管线))。

**M2 总矩阵**(scale 20 幂律图,median ns/row):

| query | v1 | v2 | v2+par(8T) | 全链路 |
|---|---:|---:|---:|---:|
| Q1 扫顶点+过滤 | 82 | 18 | 0.45 | **182×** |
| Q2 1跳+过滤+聚合 | 114 | 28 | 4.9 | 23× |
| Q3 2跳+dedup | 73 | 5.2 | 1.4 | 52× |
| Q4 3跳+计数 | 33 | 2.9 | 2.1* | 16× |

行式→列式 4–11×(行开销随算子链放大)→ bitmap dedup 再 3.7×(hub 邻居集中)→
并行再 3–7×(访存延迟被掩盖,均匀图 Q4 超线性 9.6× 是直接证据)。
全部数字有实测归因;10 项设计决策全部定案(DECISIONS.md);并行七坑实录见 ROADMAP M2.3。

下一步:**M3 前端**(手写 Cypher 子集解析器 → 逻辑计划 → RBO,filter 下推等)。
