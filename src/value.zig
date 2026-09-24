//! M0 核心数据类型:Value —— 对照 nebula/src/common/datatypes/Value.h
//!
//! - tagged union 是 Zig 的原生形态(Nebula 在 C++ 里用 thrift union + boost 模拟);
//! - M0 范围钉死:u64 顶点 ID、i32 边类型;M1 引入 schema 后再考虑字符串 VID;
//! - null 语义对齐 SQL/nGQL:null 是一个值,参与比较时传播为 null(见 expr.zig)。

const std = @import("std");

/// 顶点。M0 只有 ID;M1 扩展 tag 属性集
pub const Vertex = struct {
    vid: u64,
};

/// 边:src/edge_type/rank/dst,与 nebula NebulaKeyUtils 的 edge key 字段一一对应
pub const Edge = struct {
    src: u64,
    dst: u64,
    edge_type: i32,
    rank: i64,
};

/// 路径中的一跳
pub const Step = struct {
    dst: u64,
    edge_type: i32,
    rank: i64,
};

/// 路径:起点 + 步序列
pub const Path = struct {
    start: u64,
    steps: []const Step,
};

pub const TypeError = error{TypeMismatch};

pub const Value = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    vertex: Vertex,
    edge: Edge,
    path: Path,

    pub fn isNull(self: Value) bool {
        return self == .null;
    }

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .null => "NULL",
            .boolean => "BOOL",
            .integer => "INT",
            .float => "FLOAT",
            .string => "STRING",
            .vertex => "VERTEX",
            .edge => "EDGE",
            .path => "PATH",
        };
    }

    /// null 安全的深度相等:
    /// - null 只与 null 相等(null == x 为 false,由表达式层翻译);
    /// - int 与 float 按数值比较(与 nGQL/SQL 一致);
    /// - string 逐字节;edge/path 逐字段。
    pub fn eql(a: Value, b: Value) bool {
        if (a.isNull() or b.isNull()) return a.isNull() and b.isNull();
        return switch (a) {
            .null => unreachable, // 上方已排除
            .boolean => |x| b == .boolean and x == b.boolean,
            .integer => |x| switch (b) {
                .integer => |y| x == y,
                .float => |y| @as(f64, @floatFromInt(x)) == y,
                else => false,
            },
            .float => |x| switch (b) {
                .float => |y| x == y,
                .integer => |y| x == @as(f64, @floatFromInt(y)),
                else => false,
            },
            .string => |x| b == .string and std.mem.eql(u8, x, b.string),
            .vertex => |x| b == .vertex and x.vid == b.vertex.vid,
            .edge => |x| b == .edge and std.meta.eql(x, b.edge),
            .path => |x| b == .path and blk: {
                if (x.start != b.path.start) break :blk false;
                if (x.steps.len != b.path.steps.len) break :blk false;
                for (x.steps, b.path.steps) |s1, s2| {
                    if (!std.meta.eql(s1, s2)) break :blk false;
                }
                break :blk true;
            },
        };
    }

    /// 全序比较,服务于 < <= > >=。规则:
    /// - 两边同为数值(int/float 可混)或同为 string/bool;
    /// - null 不参与排序(表达式层先把 null 翻译成 null 结果);
    /// - vertex/edge/path 不可排序;
    /// - 同为整数走精确比较;混比经 f64(超大 i64 有精度损失,M0 接受并记录)。
    pub fn order(a: Value, b: Value) TypeError!std.math.Order {
        if (a.isNull() or b.isNull()) return error.TypeMismatch;
        switch (a) {
            .boolean => |x| {
                if (b != .boolean) return error.TypeMismatch;
                return std.math.order(@intFromBool(x), @intFromBool(b.boolean));
            },
            .integer, .float => {
                if (b != .integer and b != .float) return error.TypeMismatch;
                if (a == .integer and b == .integer)
                    return std.math.order(a.integer, b.integer);
                return std.math.order(toF64(a), toF64(b));
            },
            .string => |x| {
                if (b != .string) return error.TypeMismatch;
                return std.mem.order(u8, x, b.string);
            },
            else => return error.TypeMismatch,
        }
    }

    fn toF64(v: Value) f64 {
        return switch (v) {
            .integer => |x| @floatFromInt(x),
            .float => |x| x,
            else => unreachable,
        };
    }

    /// 供 demo 打印;M3 做 CLI 时再换成正式的 Writer 格式化
    pub fn writeTo(self: Value, w: anytype) !void {
        switch (self) {
            .null => try w.writeAll("NULL"),
            .boolean => |x| try w.writeAll(if (x) "true" else "false"),
            .integer => |x| try w.print("{d}", .{x}),
            .float => |x| try w.print("{d}", .{x}),
            .string => |s| try w.print("'{s}'", .{s}),
            .vertex => |v| try w.print("({d})", .{v.vid}),
            .edge => |e| try w.print("({d})-[:{d},${d}]->({d})", .{ e.src, e.edge_type, e.rank, e.dst }),
            .path => |p| {
                try w.print("({d})", .{p.start});
                for (p.steps) |s| {
                    try w.print("-[:{d},${d}]->({d})", .{ s.edge_type, s.rank, s.dst });
                }
            },
        }
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "eql:null 语义" {
    const nul = Value.null;
    try std.testing.expect(Value.eql(nul, nul));
    try std.testing.expect(!Value.eql(nul, .{ .integer = 1 }));
    try std.testing.expect(!(Value.eql(.{ .integer = 1 }, nul)));
}

test "eql:int 与 float 按数值比较" {
    const one_i: Value = .{ .integer = 1 };
    const one_f: Value = .{ .float = 1.0 };
    try std.testing.expect(Value.eql(one_i, one_f));
    try std.testing.expect(Value.eql(one_f, one_i));
}

test "eql:string/edge/path 深比较" {
    const a: Value = .{ .string = "graph" };
    const b: Value = .{ .string = "graph" };
    const c: Value = .{ .string = "database" };
    try std.testing.expect(Value.eql(a, b));
    try std.testing.expect(!Value.eql(a, c));

    const e1: Value = .{ .edge = .{ .src = 1, .dst = 2, .edge_type = 3, .rank = 0 } };
    const e2: Value = .{ .edge = .{ .src = 1, .dst = 2, .edge_type = 3, .rank = 0 } };
    const e3: Value = .{ .edge = .{ .src = 1, .dst = 2, .edge_type = 3, .rank = 5 } };
    try std.testing.expect(Value.eql(e1, e2));
    try std.testing.expect(!Value.eql(e1, e3));

    const p1: Value = .{ .path = .{ .start = 1, .steps = &.{
        .{ .dst = 2, .edge_type = 3, .rank = 0 },
    } } };
    const p2: Value = .{ .path = .{ .start = 1, .steps = &.{
        .{ .dst = 2, .edge_type = 3, .rank = 0 },
    } } };
    try std.testing.expect(Value.eql(p1, p2));
}

test "order:数值与字符串" {
    const one: Value = .{ .integer = 1 };
    const two_f: Value = .{ .float = 2.0 };
    try std.testing.expectEqual(std.math.Order.lt, try Value.order(one, two_f));
    try std.testing.expectEqual(std.math.Order.gt, try Value.order(two_f, one));

    const s1: Value = .{ .string = "abc" };
    const s2: Value = .{ .string = "abd" };
    try std.testing.expectEqual(std.math.Order.lt, try Value.order(s1, s2));
}

test "order:null 与类型不匹配报错" {
    const one: Value = .{ .integer = 1 };
    try std.testing.expectError(error.TypeMismatch, Value.order(one, .null));
    try std.testing.expectError(error.TypeMismatch, Value.order(one, .{ .string = "x" }));
    try std.testing.expectError(error.TypeMismatch, Value.order(one, .{ .vertex = .{ .vid = 1 } }));
}
