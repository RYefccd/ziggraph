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

## 当前状态:M2 🔨(M2.0/M2.1 ✅ 2026-09-24)

M0/M1:见上文;M1 结论 = KV 布局 1 跳慢 CSR 12–40 倍。

M2 已交付:`DECISIONS.md`(10 项开放设计决策,待复核)、Storage trait 双后端(CSR/KV)、
comptime 列批 + NULL 位图、Q1–Q4 参照 oracle、**v1 Volcano 行式引擎**(与 oracle 全对齐):

| v1 volcano(scale 20,ns/row) | 幂律图 | 均匀图 |
|---|---:|---:|
| Q1 扫顶点+过滤 | 91.9 | 71.8 |
| Q2 1跳+过滤+聚合 | 181.9 | 138.9 |
| Q3 2跳+dedup | 171.7 | 297.2 |
| Q4 3跳+计数 | 48.4 | 57.3 |

行式基线 42–297 ns/row = M2.2 向量化的对照起点(目标 ≥5×)。
调试方法论:三方对照(实现/实现/朴素真值)+ 失配即 panic,已抓获两条真实 bug
(ref 的 use-after-realloc、volcano 的静默 OOM 截断),详见 ROADMAP M2.1。

下一步:**M2.2 向量化执行**(Expand 两阶段物化、@Vector 过滤、表达式列化)。
