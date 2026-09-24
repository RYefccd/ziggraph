//! M0:查询级 arena 与分配统计
//! —— 对照 nebula 的 ObjectPool(src/common/base/ObjectPool.h)+
//! graph/gc/ 后台回收线程 + enable_lifetime_optimize 引用计数。
//!
//! Nebula 在 C++ 里要靠对象池、引用计数、专门 GC 线程来管理查询中间对象的
//! 生命周期;这里的答案是:一条查询一个 arena,查询结束整体释放,
//! 中间对象从不需要单独 free。
//!
//! 用法(QueryArena 初始化后不可移动,内部有自引用指针):
//!   var qa = QueryArena.init(gpa);
//!   defer qa.deinit();
//!   const a = qa.allocator();
//!   ... 整条查询的对象都从 a 分配 ...

const std = @import("std");
const expr = @import("expr.zig");
const Value = @import("value.zig").Value;

pub const Stats = struct {
    alloc_calls: usize = 0,
    /// 历史累计分配字节(arena 不会中途归还,故等于占用字节)
    total_bytes: usize = 0,
};

/// 包装任意分配器,统计分配次数与字节。arena 场景下 free 是 no-op,
/// 因此 total_bytes 就是本查询的内存占用水位
pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    stats: Stats = .{},

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.stats.alloc_calls += 1;
        self.stats.total_bytes += len;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (self.child.rawResize(buf, alignment, new_len, ret_addr)) {
            if (new_len > buf.len) self.stats.total_bytes += new_len - buf.len;
            return true;
        }
        return false;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (self.child.rawRemap(buf, alignment, new_len, ret_addr)) |p| {
            if (new_len > buf.len) self.stats.total_bytes += new_len - buf.len;
            return p;
        }
        return null;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(buf, alignment, ret_addr);
    }
};

/// 查询级 arena:计数器包住 ArenaAllocator。
/// deinit 时一次性把所有内存还给 child(通常是全局分配器)。
pub const QueryArena = struct {
    counter: CountingAllocator,
    arena: std.heap.ArenaAllocator,

    pub fn init(child: std.mem.Allocator) QueryArena {
        return .{
            .counter = .{ .child = undefined },
            .arena = std.heap.ArenaAllocator.init(child),
        };
    }

    /// 必须在 QueryArena 落位到最终地址之后调用
    pub fn allocator(self: *QueryArena) std.mem.Allocator {
        self.counter.child = self.arena.allocator();
        return self.counter.allocator();
    }

    pub fn deinit(self: *QueryArena) void {
        _ = self.arena.deinit();
    }

    /// 查询结束但上下文复用(如连接级 arena):归还内存、保留容量、清零统计
    pub fn reset(self: *QueryArena) void {
        _ = self.arena.reset(.retain_capacity);
        self.counter.stats = .{};
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "arena:计数正确、整体释放、child 零泄漏" {
    var qa = QueryArena.init(std.testing.allocator);
    defer qa.deinit();
    const a = qa.allocator();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const p = try a.alloc(u8, 16);
        p[0] = @intCast(i & 0xFF);
    }
    try std.testing.expectEqual(@as(usize, 100), qa.counter.stats.alloc_calls);
    try std.testing.expectEqual(@as(usize, 1600), qa.counter.stats.total_bytes);
}

test "arena:reset 后可复用,统计归零" {
    var qa = QueryArena.init(std.testing.allocator);
    defer qa.deinit();
    const a = qa.allocator();

    _ = try a.alloc(u64, 64);
    qa.reset();
    try std.testing.expectEqual(@as(usize, 0), qa.counter.stats.alloc_calls);

    const p = try a.alloc(u8, 4096);
    try std.testing.expect(p.len == 4096);
}

test "eval 零分配:表达式求值阶段不碰分配器" {
    // 这是 M2 向量化执行的前置纪律:算子执行期不分配。
    // 建树(arena 分配)与求值(纯计算)必须分离,由本测试断言。
    var qa = QueryArena.init(std.testing.allocator);
    defer qa.deinit();
    const a = qa.allocator();

    const row = expr.Row{
        .names = &.{ "age", "score", "city" },
        .values = &.{ .{ .integer = 30 }, .{ .float = 1.5 }, .null },
    };

    // (age > 25) AND (score * 2 >= 3.0)
    const lhs = try expr.makeBinary(a, .gt, .{ .column = "age" }, .{ .constant = .{ .integer = 25 } });
    const rhs = try expr.makeBinary(a, .ge, try expr.makeBinary(a, .mul, .{ .column = "score" }, .{ .constant = .{ .float = 2.0 } }), .{ .constant = .{ .float = 3.0 } });
    var root = try expr.makeBinary(a, .logic_and, lhs, rhs);

    // NOT (city = 'SZ')
    var not_city = try expr.makeUnary(a, .not, try expr.makeBinary(a, .eq, .{ .column = "city" }, .{ .constant = .{ .string = "SZ" } }));

    const before = qa.counter.stats;
    const r1 = try expr.eval(&root, row);
    const r2 = try expr.eval(&not_city, row);
    try std.testing.expectEqual(qa.counter.stats, before);

    try std.testing.expectEqual(Value{ .boolean = true }, r1);
    try std.testing.expectEqual(Value.null, r2);
}
