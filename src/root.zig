//! ziggraph 模块根:学习型高性能图查询引擎(路线图见 ../ROADMAP.md)
//!
//! M0:Value / codec / expr / query(arena)

const std = @import("std");

pub const value = @import("value.zig");
pub const codec = @import("codec.zig");
pub const expr = @import("expr.zig");
pub const query = @import("query.zig");

test {
    std.testing.refAllDecls(@This());
    _ = value;
    _ = codec;
    _ = expr;
    _ = query;
}
