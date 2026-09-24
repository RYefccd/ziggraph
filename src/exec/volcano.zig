//! M2.1:v1 Volcano 行式迭代器 —— 慢基线(这是特性,不是 bug)
//!
//! 每行 = arena 分配的 []Value(M0 类型);Filter 逐行调 expr.eval(零分配);
//! Expand 每条边物化一行(2 次 Value 写 + 行分配)——"每行开销"就是要度量的东西。
//! 对照 Nebula:行式迭代器 ≈ src/graph/context/iterator/SequentialIter 的形态;
//! 对照 Nebula 每行物化 ≈ executor 间传 DataSet。
//!
//! 算子协议:next() 返回一行或 null(流结束);行内存由查询 arena 生命周期兜底。

const std = @import("std");
const Value = @import("../value.zig").Value;
const expr = @import("../expr.zig");
const Storage = @import("mod.zig").Storage;
const VidIndex = @import("../graph.zig").VidIndex;
const ref = @import("ref.zig");

pub const Operator = struct {
    ctx: *anyopaque,
    nextFn: *const fn (*anyopaque) ?[]const Value,

    pub inline fn next(self: Operator) ?[]const Value {
        return self.nextFn(self.ctx);
    }
};

// 列名约定(算子间 schema 契约)
const names_scan = [_][]const u8{ "id", "age" };
const names_expand = [_][]const u8{ "dst", "weight" };

// ---------------------------------------------------------------------------
// 叶子算子
// ---------------------------------------------------------------------------

const ScanAgeOp = struct {
    st: Storage,
    n: usize,
    cur: usize = 0,
    row: [2]Value = .{ .null, .null },

    fn next(ctx: *anyopaque) ?[]const Value {
        const self: *ScanAgeOp = @ptrCast(@alignCast(ctx));
        if (self.cur >= self.n) return null;
        const id: u32 = @intCast(self.cur);
        self.row[0] = .{ .integer = @intCast(id) };
        self.row[1] = .{ .integer = self.st.vertexAge(id) };
        self.cur += 1;
        return &self.row;
    }
};

pub fn scanAge(a: std.mem.Allocator, st: Storage) !Operator {
    const impl = try a.create(ScanAgeOp);
    impl.* = .{ .st = st, .n = st.numVertices() };
    return .{ .ctx = impl, .nextFn = ScanAgeOp.next };
}

const SeedsOp = struct {
    st: Storage,
    seeds: []const u32,
    cur: usize = 0,
    row: [1]Value = .{.null},

    fn next(ctx: *anyopaque) ?[]const Value {
        const self: *SeedsOp = @ptrCast(@alignCast(ctx));
        while (self.cur < self.seeds.len) {
            const vid = self.seeds[self.cur];
            self.cur += 1;
            if (self.st.indexOfVid(vid)) |id| {
                self.row[0] = .{ .integer = id };
                return &self.row;
            }
        }
        return null;
    }
};

pub fn seedsOp(a: std.mem.Allocator, st: Storage, seeds: []const u32) !Operator {
    const impl = try a.create(SeedsOp);
    impl.* = .{ .st = st, .seeds = seeds };
    return .{ .ctx = impl, .nextFn = SeedsOp.next };
}

// ---------------------------------------------------------------------------
// Expand:输入行 col0 = 待展开 id → 输出 [dst, weight](每边一行)
// ---------------------------------------------------------------------------

const ExpandOp = struct {
    child: Operator,
    st: Storage,
    a: std.mem.Allocator,
    dsts: []u32 = &.{},
    weights: []f64 = &.{},
    rem: usize = 0,
    i: usize = 0,

    fn next(ctx: *anyopaque) ?[]const Value {
        const self: *ExpandOp = @ptrCast(@alignCast(ctx));
        while (true) {
            if (self.i < self.rem) {
                // OOM 必须大声失败,绝不能当流结束静默截断(2026-09-24 实证教训)
                const row = self.a.alloc(Value, 2) catch @panic("ExpandOp: 行分配 OOM");
                row[0] = .{ .integer = self.dsts[self.i] };
                row[1] = .{ .float = self.weights[self.i] };
                self.i += 1;
                return row;
            }
            const in = self.child.next() orelse return null;
            const id: u32 = @intCast(in[0].integer);
            const deg = self.st.degree(id);
            if (deg > self.dsts.len) {
                self.dsts = self.a.realloc(self.dsts, deg) catch @panic("ExpandOp: scratch OOM");
                self.weights = self.a.realloc(self.weights, deg) catch @panic("ExpandOp: scratch OOM");
            }
            if (deg > 0) self.st.expandInto(id, self.dsts.ptr, self.weights.ptr);
            self.i = 0;
            self.rem = deg;
        }
    }
};

pub fn expandOp(a: std.mem.Allocator, st: Storage, child: Operator) !Operator {
    const impl = try a.create(ExpandOp);
    impl.* = .{ .child = child, .st = st, .a = a };
    return .{ .ctx = impl, .nextFn = ExpandOp.next };
}

// ---------------------------------------------------------------------------
// Filter:M0 表达式逐行求值(三值逻辑:非 true 即丢弃)
// ---------------------------------------------------------------------------

const FilterOp = struct {
    child: Operator,
    pred: *const expr.Expr,
    names: []const []const u8,

    fn next(ctx: *anyopaque) ?[]const Value {
        const self: *FilterOp = @ptrCast(@alignCast(ctx));
        while (true) {
            const row = self.child.next() orelse return null;
            const v = expr.eval(self.pred, .{ .names = self.names, .values = row }) catch continue;
            if (v == .boolean and v.boolean) return row;
        }
    }
};

pub fn filterOp(a: std.mem.Allocator, child: Operator, pred: *const expr.Expr, names: []const []const u8) !Operator {
    const impl = try a.create(FilterOp);
    impl.* = .{ .child = child, .pred = pred, .names = names };
    return .{ .ctx = impl, .nextFn = FilterOp.next };
}

// ---------------------------------------------------------------------------
// Dedup:按列值去重(开放寻址集合,D7)
// ---------------------------------------------------------------------------

const DedupOp = struct {
    child: Operator,
    set: *VidIndex,
    key_col: usize,

    fn next(ctx: *anyopaque) ?[]const Value {
        const self: *DedupOp = @ptrCast(@alignCast(ctx));
        while (true) {
            const row = self.child.next() orelse return null;
            const k: u64 = switch (row[self.key_col]) {
                .integer => |x| @bitCast(x),
                else => return null, // 类型约定外,流终止
            };
            if (self.set.get(k) == null) {
                _ = self.set.put(k) catch @panic("DedupOp: 集合 OOM");
                return row;
            }
        }
    }
};

pub fn dedupOp(a: std.mem.Allocator, child: Operator, key_col: usize, expected: usize) !Operator {
    const set = try a.create(VidIndex);
    set.* = try VidIndex.init(a, @max(16, expected));
    const impl = try a.create(DedupOp);
    impl.* = .{ .child = child, .set = set, .key_col = key_col };
    return .{ .ctx = impl, .nextFn = DedupOp.next };
}

// ---------------------------------------------------------------------------
// 终端汇聚(pull 循环)
// ---------------------------------------------------------------------------

pub fn count(child: Operator) u64 {
    var c: u64 = 0;
    while (child.next()) |_| c += 1;
    return c;
}

pub const CountSum = struct { count: u64, sum: f64 };

pub fn countSum(child: Operator, col: usize) CountSum {
    var c: u64 = 0;
    var s: f64 = 0;
    while (child.next()) |row| {
        c += 1;
        s += switch (row[col]) {
            .float => |x| x,
            .integer => |x| @floatFromInt(x),
            else => 0,
        };
    }
    return .{ .count = c, .sum = s };
}

// ---------------------------------------------------------------------------
// Q1–Q4 组装(M3 的 planner 到来前手工接线)
// ---------------------------------------------------------------------------

fn makePred(a: std.mem.Allocator, op: expr.BinaryOp, col: []const u8, v: Value) !*expr.Expr {
    const p = try a.create(expr.Expr);
    p.* = try expr.makeBinary(a, op, .{ .column = col }, .{ .constant = v });
    return p;
}

pub fn q1(a: std.mem.Allocator, st: Storage, age_min: i64) !u64 {
    const scan = try scanAge(a, st);
    const pred = try makePred(a, .gt, "age", .{ .integer = age_min });
    return count(try filterOp(a, scan, pred, &names_scan));
}

pub fn q2(a: std.mem.Allocator, st: Storage, seeds: []const u32, w_min: f64) !CountSum {
    const s = try seedsOp(a, st, seeds);
    const e = try expandOp(a, st, s);
    const pred = try makePred(a, .gt, "weight", .{ .float = w_min });
    return countSum(try filterOp(a, e, pred, &names_expand), 1);
}

pub fn q3(a: std.mem.Allocator, st: Storage, seeds: []const u32) !u64 {
    const s = try seedsOp(a, st, seeds);
    const e1 = try expandOp(a, st, s);
    const e2 = try expandOp(a, st, e1);
    const d = try dedupOp(a, e2, 0, st.numVertices());
    return count(d);
}

pub fn q4(a: std.mem.Allocator, st: Storage, seeds: []const u32) !u64 {
    const s = try seedsOp(a, st, seeds);
    const e1 = try expandOp(a, st, s);
    const e2 = try expandOp(a, st, e1);
    const e3 = try expandOp(a, st, e2);
    return count(e3);
}

// ---------------------------------------------------------------------------
// 测试:与 ref 全面对齐(等价性测试 —— M2 最重要的测试模式)
// ---------------------------------------------------------------------------

test "volcano:Q1–Q4 与 ref 完全一致(手算图)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("../graph.zig");
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.1, 0.9, 0.5, 0.7, 0.2, 0.6 };
    var ages = [_]i64{ 60, 40, 55, 30, 70 };

    var pg = try graph.PropertyGraph.build(a, &raw, &weights, 1);
    pg.vertex_age = &ages;
    const st = Storage.fromPropertyGraph(&pg);

    const expect = try ref.runAll(a, st, .{ .q2_seeds = &.{ 0, 1 }, .q3_seeds = &.{0}, .q4_seeds = &.{0} });

    try std.testing.expectEqual(expect.q1_count, try q1(a, st, 50));
    const r2 = try q2(a, st, &.{ 0, 1 }, 0.5);
    try std.testing.expectEqual(expect.q2_count, r2.count);
    try std.testing.expectEqual(expect.q2_sum, r2.sum);
    try std.testing.expectEqual(expect.q3_distinct, try q3(a, st, &.{0}));
    try std.testing.expectEqual(expect.q4_paths, try q4(a, st, &.{0}));
}

test "volcano:随机图上与 ref 对齐(确定性种子)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("../graph.zig");
    const datagen = @import("../datagen.zig");

    // 小幂律图;顶点域取全集使全部 vid 可解析
    const raw = try datagen.kronecker(a, 8, 6, 99);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(5);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;

    var pg = try graph.PropertyGraph.build(a, raw, weights, 6);
    // 种子:从有出边的稠密索引取 16 个 vid
    var seeds: [16]u32 = undefined;
    var got: usize = 0;
    outer: for (0..pg.csr.numVertices()) |i| {
        if (pg.csr.degree(@intCast(i)) > 0) {
            seeds[got] = @intCast(pg.csr.vids[i]);
            got += 1;
            if (got == seeds.len) break :outer;
        }
    }
    const st = Storage.fromPropertyGraph(&pg);

    const expect = try ref.runAll(a, st, .{ .q2_seeds = &seeds, .q3_seeds = &seeds, .q4_seeds = seeds[0..4] });
    try std.testing.expectEqual(expect.q1_count, try q1(a, st, 50));
    const r2 = try q2(a, st, &seeds, 0.5);
    try std.testing.expectEqual(expect.q2_count, r2.count);
    try std.testing.expectEqual(expect.q2_sum, r2.sum);
    try std.testing.expectEqual(expect.q3_distinct, try q3(a, st, &seeds));
    try std.testing.expectEqual(expect.q4_paths, try q4(a, st, seeds[0..4]));
}

test "回归:scratch realloc 不再咬人(volcano/ref/naive 三方对齐)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("../graph.zig");
    const datagen = @import("../datagen.zig");

    const raw = try datagen.kronecker(a, 8, 16, 42);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(42 +% 7);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    var pg = try graph.PropertyGraph.build(a, raw, weights, 42 +% 8);
    const st = Storage.fromPropertyGraph(&pg);

    // 镜像 bench:双 CSR + work-cap 采样 + 独立 arena 的 volcano + 1024 随机 q2 种子先跑
    const csr = try graph.Csr.build(a, raw);
    var r2 = datagen.Splitmix64.init(42 +% 9);
    const q2_seeds = try a.alloc(u32, 1024);
    {
        var g2: usize = 0;
        while (g2 < q2_seeds.len) {
            const idx: u32 = @intCast(r2.next() % csr.numVertices());
            if (csr.degree(idx) > 0) {
                q2_seeds[g2] = @intCast(csr.vids[idx]);
                g2 += 1;
            }
        }
    }
    var r3 = datagen.Splitmix64.init(42 +% 10);
    const idx3 = try selectSrcs(a, &csr, 1_000_000, 256, &r3);
    const seeds = try a.alloc(u32, idx3.len);
    for (idx3, seeds) |i, *s| s.* = @intCast(csr.vids[i]);

    const expect = try ref.runAll(a, st, .{ .q2_seeds = q2_seeds, .q3_seeds = seeds, .q4_seeds = seeds[0..4] });
    var qa = @import("../query.zig").QueryArena.init(std.heap.smp_allocator);
    defer qa.deinit();
    const got_v = try q3(qa.allocator(), st, seeds);
    const truth = try q3Naive(a, raw, seeds);
    std.debug.print("\nq3 ref={d} volcano={d} naive_truth={d} seeds={d}\n", .{ expect.q3_distinct, got_v, truth, seeds.len });
    try std.testing.expectEqual(truth, got_v);
    try std.testing.expectEqual(truth, expect.q3_distinct);
}

/// 第三方真值:直接扫原始边表,零共享状态
fn q3Naive(a: std.mem.Allocator, raw: []const @import("../graph.zig").RawEdge, seeds: []const u32) !u64 {
    const VidIdx = @import("../graph.zig").VidIndex;
    var set = try VidIdx.init(a, 4096);
    for (seeds) |vid| {
        var f1: std.ArrayList(u32) = .empty;
        defer f1.deinit(a);
        for (raw) |e| {
            if (e.src == vid) try f1.append(a, e.dst);
        }
        for (f1.items) |v1| {
            var f2: std.ArrayList(u32) = .empty;
            defer f2.deinit(a);
            for (raw) |e| {
                if (e.src == v1) try f2.append(a, e.dst);
            }
            for (f2.items) |v2| {
                if (set.get(v2) == null) _ = try set.put(v2);
            }
        }
    }
    return set.count;
}

fn selectSrcs(a: std.mem.Allocator, csr: *const @import("../graph.zig").Csr, cap: u64, want: usize, rng: *@import("../datagen.zig").Splitmix64) ![]u32 {
    var list: std.ArrayList(u32) = .empty;
    var attempts: usize = 0;
    const n = csr.numVertices();
    while (list.items.len < want and attempts < want * 100) {
        attempts += 1;
        const idx: u32 = @intCast(rng.next() % n);
        var work: u64 = 0;
        var over = false;
        for (csr.neighbors(idx)) |e| {
            work += csr.degree(e.dst);
            if (work > cap) {
                over = true;
                break;
            }
        }
        if (!over and work > 0) try list.append(a, idx);
    }
    return list.toOwnedSlice(a);
}
