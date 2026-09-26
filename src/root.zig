//! ziggraph 模块根:学习型高性能图查询引擎(路线图见 ../ROADMAP.md)
//!
//! M0:Value / codec / expr / query(arena)
//! M1:datagen / graph(CSR)/ kvstore(Nebula key 布局对照)/ rowcodec(comptime)

const std = @import("std");

pub const value = @import("value.zig");
pub const codec = @import("codec.zig");
pub const expr = @import("expr.zig");
pub const query = @import("query.zig");
pub const datagen = @import("datagen.zig");
pub const graph = @import("graph.zig");
pub const kvstore = @import("kvstore.zig");
pub const rowcodec = @import("rowcodec.zig");
pub const bench = @import("bench.zig");
pub const exec = @import("exec/mod.zig");
pub const front = @import("front/mod.zig");
pub const algo = @import("algo/mod.zig");
pub const wal = @import("wal.zig");
pub const store = @import("store.zig");
pub const store_storage = @import("store_storage.zig");
pub const dist = @import("dist.zig");
pub const protocol = @import("protocol.zig");
pub const async = @import("async/mod.zig");

test {
    std.testing.refAllDecls(@This());
    _ = value;
    _ = codec;
    _ = expr;
    _ = query;
    _ = datagen;
    _ = graph;
    _ = kvstore;
    _ = rowcodec;
    _ = bench;
    _ = exec;
    _ = front;
    _ = algo;
    _ = wal;
    _ = store;
    _ = store_storage;
    _ = dist;
    _ = protocol;
    _ = async;
}
