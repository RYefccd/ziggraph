//! M0:Value 的二进制编解码 —— 对照 nebula/src/codec/RowWriterV2.h
//!
//! 设计要点(也是 M1 行编解码的原型):
//! - 编码走"两遍法":先 encodedSize 算准长度,再写入调用方给的缓冲,全程零动态缓冲;
//! - 解码零拷贝:string 直接借用输入缓冲区的切片(path.steps 除外,需要分配);
//! - 越界一律 error.Malformed,长度字段做上限校验,防止畸形输入触发超大分配。

const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Step = value_mod.Step;

const Tag = enum(u8) {
    null = 0,
    boolean = 1,
    integer = 2,
    float = 3,
    string = 4,
    vertex = 5,
    edge = 6,
    path = 7,
};

const step_size = @sizeOf(u64) + @sizeOf(i32) + @sizeOf(i64); // dst + edge_type + rank
const edge_size = @sizeOf(u64) * 2 + @sizeOf(i32) + @sizeOf(i64); // src + dst + edge_type + rank

pub fn encodedSize(v: Value) usize {
    return 1 + switch (v) {
        .null => 0,
        .boolean => 1,
        .integer => @sizeOf(i64),
        .float => @sizeOf(f64),
        .string => |s| @sizeOf(u32) + s.len,
        .vertex => @sizeOf(u64),
        .edge => edge_size,
        .path => |p| @sizeOf(u64) + @sizeOf(u32) + p.steps.len * step_size,
    };
}

/// 按标签 + 小端字段逐段写入。调用方保证 out.len == encodedSize(v)
pub fn encode(v: Value, out: []u8) void {
    var pos: usize = 0;
    encodeInto(v, out, &pos);
    std.debug.assert(pos == out.len);
}

pub fn encodeAlloc(v: Value, a: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    const buf = try a.alloc(u8, encodedSize(v));
    encode(v, buf);
    return buf;
}

pub const DecodeError = error{ Malformed, OutOfMemory };

/// 解码。string 借用 data(生存期随 data);path.steps 从 a 分配(通常传查询 arena)
pub fn decode(data: []const u8, a: std.mem.Allocator) DecodeError!Value {
    var cur = Cursor{ .data = data };
    const tag: Tag = switch ((try cur.take(1))[0]) {
        0 => .null,
        1 => .boolean,
        2 => .integer,
        3 => .float,
        4 => .string,
        5 => .vertex,
        6 => .edge,
        7 => .path,
        else => return error.Malformed,
    };
    return switch (tag) {
        .null => Value.null,
        .boolean => Value{ .boolean = (try cur.take(1))[0] != 0 },
        .integer => Value{ .integer = try cur.readInt(i64) },
        .float => Value{ .float = @as(f64, @bitCast(try cur.readInt(u64))) },
        .string => blk: {
            const len = try cur.readInt(u32);
            break :blk Value{ .string = try cur.take(len) };
        },
        .vertex => Value{ .vertex = .{ .vid = try cur.readInt(u64) } },
        .edge => Value{ .edge = .{
            .src = try cur.readInt(u64),
            .dst = try cur.readInt(u64),
            .edge_type = try cur.readInt(i32),
            .rank = try cur.readInt(i64),
        } },
        .path => blk: {
            const start = try cur.readInt(u64);
            const n = try cur.readInt(u32);
            if (n > (cur.data.len - cur.pos) / step_size) return error.Malformed;
            const steps = try a.alloc(Step, n);
            for (steps) |*s| {
                s.* = .{
                    .dst = try cur.readInt(u64),
                    .edge_type = try cur.readInt(i32),
                    .rank = try cur.readInt(i64),
                };
            }
            break :blk Value{ .path = .{ .start = start, .steps = steps } };
        },
    };
}

// ---------------------------------------------------------------------------
// 内部实现
// ---------------------------------------------------------------------------

fn tagOf(v: Value) Tag {
    return switch (v) {
        .null => .null,
        .boolean => .boolean,
        .integer => .integer,
        .float => .float,
        .string => .string,
        .vertex => .vertex,
        .edge => .edge,
        .path => .path,
    };
}

fn encodeInto(v: Value, out: []u8, pos: *usize) void {
    out[pos.*] = @intFromEnum(tagOf(v));
    pos.* += 1;
    switch (v) {
        .null => {},
        .boolean => |x| {
            out[pos.*] = if (x) 1 else 0;
            pos.* += 1;
        },
        .integer => |x| writeInt(i64, out, pos, @bitCast(x)),
        .float => |x| writeInt(u64, out, pos, @bitCast(x)),
        .string => |s| {
            writeInt(u32, out, pos, @intCast(s.len));
            @memcpy(out[pos.*..][0..s.len], s);
            pos.* += s.len;
        },
        .vertex => |x| writeInt(u64, out, pos, x.vid),
        .edge => |e| {
            writeInt(u64, out, pos, e.src);
            writeInt(u64, out, pos, e.dst);
            writeInt(i32, out, pos, @bitCast(e.edge_type));
            writeInt(i64, out, pos, @bitCast(e.rank));
        },
        .path => |p| {
            writeInt(u64, out, pos, p.start);
            writeInt(u32, out, pos, @intCast(p.steps.len));
            for (p.steps) |s| {
                writeInt(u64, out, pos, s.dst);
                writeInt(i32, out, pos, @bitCast(s.edge_type));
                writeInt(i64, out, pos, @bitCast(s.rank));
            }
        },
    }
}

fn writeInt(comptime T: type, out: []u8, pos: *usize, x: T) void {
    const n = @sizeOf(T);
    std.mem.writeInt(T, out[pos.*..][0..n], x, .little);
    pos.* += n;
}

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(self: *Cursor, n: usize) error{Malformed}![]const u8 {
        if (self.data.len - self.pos < n) return error.Malformed;
        const s = self.data[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *Cursor, comptime T: type) error{Malformed}!T {
        const n = @sizeOf(T);
        const bytes = try self.take(n);
        const fixed: *const [n]u8 = bytes[0..n];
        return std.mem.readInt(T, fixed, .little);
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

fn roundtrip(v: Value) !void {
    const gpa = std.testing.allocator;
    const buf = try encodeAlloc(v, gpa);
    defer gpa.free(buf);
    // encodedSize 必须精确:encode 断言 pos == out.len
    try std.testing.expectEqual(encodedSize(v), buf.len);
    const back = try decode(buf, gpa);
    defer switch (back) {
        .path => |p| std.testing.allocator.free(p.steps),
        else => {},
    };
    try std.testing.expect(Value.eql(v, back));
}

test "roundtrip:全部类型" {
    try roundtrip(.null);
    try roundtrip(.{ .boolean = true });
    try roundtrip(.{ .boolean = false });
    try roundtrip(.{ .integer = -42 });
    try roundtrip(.{ .integer = std.math.minInt(i64) });
    try roundtrip(.{ .float = 3.25 });
    try roundtrip(.{ .string = "hello graph" });
    try roundtrip(.{ .vertex = .{ .vid = 7 } });
    try roundtrip(.{ .edge = .{ .src = 1, .dst = 2, .edge_type = -3, .rank = 99 } });
    try roundtrip(.{ .path = .{ .start = 1, .steps = &.{
        .{ .dst = 2, .edge_type = 3, .rank = 0 },
        .{ .dst = 5, .edge_type = -3, .rank = 7 },
    } } });
}

test "解码零拷贝:string 借用编码缓冲区" {
    const gpa = std.testing.allocator;
    const orig = Value{ .string = "borrowed" };
    const buf = try encodeAlloc(orig, gpa);
    defer gpa.free(buf);
    const back = try decode(buf, gpa);
    // 切片指向 buf 内部,而非一次新的拷贝
    const p = @intFromPtr(back.string.ptr);
    const lo = @intFromPtr(buf.ptr);
    const hi = @intFromPtr(buf.ptr + buf.len);
    try std.testing.expect(p >= lo and p < hi);
    try std.testing.expect(back.string.len == orig.string.len);
}

test "畸形输入:截断与非法标签" {
    const gpa = std.testing.allocator;
    const buf = try encodeAlloc(.{ .string = "abcdef" }, gpa);
    defer gpa.free(buf);
    // 截断
    try std.testing.expectError(error.Malformed, decode(buf[0 .. buf.len - 2], gpa));
    // 非法标签字节
    var bad = [_]u8{0xFF} ++ [_]u8{0} ** 8;
    try std.testing.expectError(error.Malformed, decode(&bad, gpa));
    // path 步数声明超出剩余数据
    var evil = [_]u8{0} ** 20; // tag=path, start=0, len=0xFFFFFFFF
    evil[0] = 7;
    std.mem.writeInt(u32, evil[9..13], 0xFFFFFFFF, .little);
    try std.testing.expectError(error.Malformed, decode(&evil, gpa));
}
