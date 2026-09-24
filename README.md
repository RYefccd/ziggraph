# ziggraph

学习型高性能图查询引擎,用 Zig 0.16 实现。路线图与进度见 [ROADMAP.md](ROADMAP.md)。

参照系是本机的 NebulaGraph 源码(`../nebula`),每个模块都有对应的 Nebula 实现可对照阅读:

| ziggraph 模块 | 内容 | 对照 Nebula |
|---|---|---|
| `src/value.zig` | Value tagged union、null/类型语义 | `src/common/datatypes/Value.h` |
| `src/codec.zig` | 二进制编解码(零拷贝解码) | `src/codec/RowWriterV2.h` |
| `src/expr.zig` | 标量表达式树、三值逻辑 | `src/common/expression/` |
| `src/query.zig` | 查询级 arena + 分配统计 | `src/common/base/ObjectPool.h` + `src/graph/gc/` |

## 快速开始

```bash
zig build test    # 运行全部单元测试
zig build run     # 运行 M0 demo
zig build run -Doptimize=ReleaseFast  # 性能模式
```

Zig 版本:**0.16.0**(钉住,见 ROADMAP)。

## 当前状态:M0 ✅

- Value / codec / expr / QueryArena 全部就位,测试全绿
- 关键纪律已建立并由测试保障:**表达式求值阶段零内存分配**
