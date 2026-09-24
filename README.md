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

## 当前状态:M2 🔨(M2.0/M2.1/M2.2 ✅ 2026-09-24)

M0/M1:见上文;M1 结论 = KV 布局 1 跳慢 CSR 12–40 倍。

M2 已交付:DECISIONS 台账(过审中)、Storage trait 双后端、Q1–Q4 参照 oracle、
**v1 Volcano 行式引擎**、**v2 向量化引擎**(列化表达式编译器 + 两阶段 Expand 物化 +
@Vector 过滤 + bitmap/hash dedup)。

**v2 vs v1 实测**(scale 20,median ns/row,幂律图 / 均匀图):

| query | v1 | v2 | 加速 |
|---|---:|---:|---:|
| Q1 扫顶点+过滤 | 82 / 99 | 18 / 23 | 4.4–4.5× |
| Q2 1跳+过滤+聚合 | 114 / 214 | 28 / 37 | 4.1–5.8× |
| Q3 2跳+dedup(hash) | 73 / 327 | 19 / 176 | 1.9–3.8× |
| Q3 2跳+dedup(bitmap) | — | **5.2 / 126** | **2.6–14.0×** |
| Q4 3跳+计数 | 33 / 77 | **2.9 / 9.2** | 8.4–11.5× |

核心认知:行式→列式的收益随算子链加深而放大(Q4 11.5×);**bitmap dedup 全面胜出哈希**(D7 定案);
均匀图 Q3 只有 1.9×——瓶颈是随机访存延迟而非计算,这是 M2.3 morsel 并行的核心动机。
框架税 ≈ 11%(Q4 对照 M1 直达扫描)。完整分析见 ROADMAP M2.2。

下一步:**M2.3 morsel 并行**(自写 worker pool,1/2/4/8 线程扩展曲线)。
