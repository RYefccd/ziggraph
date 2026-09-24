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

## 当前状态:M1 ✅(2026-09-24)

M0:Value / codec / expr / QueryArena 就位;表达式求值零分配由测试保障。

M1:CSR vs Nebula 风格 KV 布局实测(scale 20,16.7M 边):

| bench(1 跳,ns/edge) | 幂律图 | 均匀图 |
|---|---:|---:|
| CSR(哈希定位 + 8B/边扫描) | 4.7 | 16.5 |
| KV(二分定位 + 32B/边扫描) | 57.8 | 158.4 |

**KV 布局慢 12–40 倍**;2 跳差距放大到 17 倍(均匀图)。完整数据与五条结论见 ROADMAP.md 的 M1 小节。遗留(需 WSL2):RocksDB C API 对照、LDBC SNB 数据集、perf-stat cache-miss 计数。

下一步:**M2 执行引擎**(Volcano → 向量化 → morsel 并行)。
