//! M2.0:列式向量批(SoA)+ NULL 位图 —— DECISIONS D2
//!
//! M2.2 的向量化算子在此之上工作;M2.1 的 Volcano 不用它(行式是 v1 的"特性")。
//! 纪律(D1):批与物化缓冲预分配于查询 arena,稳态零分配;增长性分配计入统计。

const std = @import("std");

/// DECISIONS D9:批大小为常量(后续可做敏感性实验)
pub const default_batch_size = 1024;

pub const ColumnKind = enum { u32vid, i64, f64, boolean };

pub const Column = struct {
    kind: ColumnKind,
    len: usize = 0,
    u32s: []u32 = &.{},
    i64s: []i64 = &.{},
    f64s: []f64 = &.{},
    bools: []bool = &.{},
    /// NULL 位图(bit=1 表示 NULL);非可空列不使用但保持分配,统一处理路径
    nulls: []u64 = &.{},

    pub fn init(a: std.mem.Allocator, kind: ColumnKind, capacity: usize) !Column {
        var c = Column{ .kind = kind };
        switch (kind) {
            .u32vid => c.u32s = try a.alloc(u32, capacity),
            .i64 => c.i64s = try a.alloc(i64, capacity),
            .f64 => c.f64s = try a.alloc(f64, capacity),
            .boolean => c.bools = try a.alloc(bool, capacity),
        }
        c.nulls = try a.alloc(u64, (capacity + 63) / 64);
        @memset(c.nulls, 0);
        return c;
    }
};

/// 定长批:schema 在管道构造时确定,容量预分配,reset 复用
pub const DataBatch = struct {
    cols: []Column,
    capacity: usize,
    len: usize = 0,

    pub fn init(a: std.mem.Allocator, schema: []const ColumnKind, capacity: usize) !DataBatch {
        const cols = try a.alloc(Column, schema.len);
        for (schema, cols) |k, *c| c.* = try Column.init(a, k, capacity);
        return .{ .cols = cols, .capacity = capacity };
    }

    pub fn reset(self: *DataBatch) void {
        self.len = 0;
        for (self.cols) |*c| c.len = 0;
    }
};

/// 位图工具(bit=1 表示 NULL)—— DuckDB validity mask 同构;
/// 按字 and/or/not + popcount,是 branchless null 处理的基础
pub const Bitmap = struct {
    pub inline fn get(w: []const u64, i: usize) bool {
        return (w[i >> 6] >> @intCast(i & 63)) & 1 != 0;
    }

    pub inline fn set(w: []u64, i: usize, v: bool) void {
        const mask = @as(u64, 1) << @intCast(i & 63);
        if (v) w[i >> 6] |= mask else w[i >> 6] &= ~mask;
    }

    pub fn setAll(w: []u64, v: bool) void {
        @memset(w, if (v) std.math.maxInt(u64) else 0);
    }

    pub fn andInto(dst: []u64, x: []const u64, y: []const u64) void {
        for (dst, x, y) |*d, p, q| d.* = p & q;
    }

    pub fn orInto(dst: []u64, x: []const u64, y: []const u64) void {
        for (dst, x, y) |*d, p, q| d.* = p | q;
    }

    pub fn notInto(dst: []u64, x: []const u64) void {
        for (dst, x) |*d, p| d.* = ~p;
    }

    /// 前 upto 位(钳位到位图长度)中 1 的个数
    pub fn countTrue(w: []const u64, upto: usize) usize {
        const total_bits = @min(upto, w.len * 64);
        const full = total_bits >> 6;
        var total: usize = 0;
        for (w[0..full]) |x| total += @popCount(x);
        const rem = total_bits & 63;
        if (rem > 0) {
            const mask = (@as(u64, 1) << @intCast(rem)) - 1;
            total += @popCount(w[full] & mask);
        }
        return total;
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "Bitmap:跨字边界与按字运算" {
    var w = [_]u64{ 0, 0, 0 };
    Bitmap.set(&w, 0, true);
    Bitmap.set(&w, 63, true);
    Bitmap.set(&w, 64, true);
    Bitmap.set(&w, 70, true);
    try std.testing.expect(Bitmap.get(&w, 0) and Bitmap.get(&w, 63));
    try std.testing.expect(Bitmap.get(&w, 64) and !Bitmap.get(&w, 65));
    try std.testing.expectEqual(@as(usize, 4), Bitmap.countTrue(&w, 200));
    Bitmap.set(&w, 70, false);
    try std.testing.expectEqual(@as(usize, 3), Bitmap.countTrue(&w, 200));

    var x = [_]u64{ 0b1011, 0 };
    var y = [_]u64{ 0b0111, 0 };
    var d = [_]u64{ 0, 0 };
    Bitmap.andInto(&d, &x, &y);
    try std.testing.expectEqual(@as(u64, 0b0011), d[0]);
    Bitmap.orInto(&d, &x, &y);
    try std.testing.expectEqual(@as(u64, 0b1111), d[0]);
    Bitmap.notInto(&d, &y);
    try std.testing.expectEqual(~@as(u64, 0b0111), d[0]);
}

test "DataBatch:init/reset 复用" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const schema = [_]ColumnKind{ .u32vid, .f64 };
    var b = try DataBatch.init(arena.allocator(), &schema, 64);
    try std.testing.expectEqual(@as(usize, 2), b.cols.len);
    b.cols[0].u32s[0] = 42;
    b.cols[0].len = 1;
    b.len = 1;
    b.reset();
    try std.testing.expectEqual(@as(usize, 0), b.len);
    try std.testing.expectEqual(@as(usize, 0), b.cols[0].len);
    // 容量仍在(复用,零分配)
    b.cols[0].u32s[63] = 7;
    try std.testing.expectEqual(@as(u32, 7), b.cols[0].u32s[63]);
}
