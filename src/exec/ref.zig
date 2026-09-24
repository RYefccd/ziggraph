//! M2.0:Q1–Q4 的标量参照实现 —— 正确性 oracle(DuckDB 测试同款模式)
//!
//! 三版执行器(volcano/vec/par)都必须与这里的结果完全一致(DECISIONS D10 语义)。
//! Q3 = 所有 seed 的 2 跳终点全局去重计数;Q4 = 长度为 3 的路径数(多重数计,
//! = Σ_{v∈frontier2} deg(v),无需物化路径本身)。

const std = @import("std");
const Storage = @import("mod.zig").Storage;
const VidIndex = @import("../graph.zig").VidIndex;

pub const Result = struct {
    q1_count: u64 = 0,
    q2_count: u64 = 0,
    q2_sum: f64 = 0,
    q3_distinct: u64 = 0,
    q4_paths: u64 = 0,
};

pub const Params = struct {
    age_min: i64 = 50,
    weight_min: f64 = 0.5,
    /// 起点集为原始 vid;须选"有出边"的顶点(KV 后端可解析,DECISIONS D10)
    q2_seeds: []const u32,
    q3_seeds: []const u32,
    q4_seeds: []const u32,
};

/// 可增长的展开 scratch(D1:增长性分配,调用方 arena 买单)
const Scratch = struct {
    a: std.mem.Allocator,
    dsts: []u32 = &.{},
    weights: []f64 = &.{},

    fn expand(self: *Scratch, st: Storage, id: u32) usize {
        const deg = st.degree(id);
        if (deg > self.dsts.len) {
            // oracle 绝不能静默撒谎:OOM 必须大声失败
            self.dsts = self.a.realloc(self.dsts, deg) catch @panic("Scratch: OOM");
            self.weights = self.a.realloc(self.weights, deg) catch @panic("Scratch: OOM");
        }
        if (deg > 0) st.expandInto(id, self.dsts.ptr, self.weights.ptr);
        return deg;
    }
};

pub fn runAll(a: std.mem.Allocator, st: Storage, p: Params) !Result {
    var r = Result{};
    var sc = Scratch{ .a = a };

    // Q1:全表顶点属性过滤
    const n = st.numVertices();
    for (0..n) |i| {
        if (st.vertexAge(@intCast(i)) > p.age_min) r.q1_count += 1;
    }

    // Q2:seed 1 跳,weight 过滤,count + sum
    for (p.q2_seeds) |vid| {
        const id = st.indexOfVid(vid) orelse continue;
        const deg = sc.expand(st, id);
        for (sc.weights[0..deg]) |w| {
            if (w > p.weight_min) {
                r.q2_count += 1;
                r.q2_sum += w;
            }
        }
    }

    // Q3:seed 2 跳,全局去重。
    // 教训(2026-09-24 实证):sc.expand 会 realloc sc.dsts,按 Zig 语义旧切片随之
    // 失效——arena 在特定分配历史下会把回滚空间复用给新缓冲,导致外层迭代器
    // 读到被覆写的 hop1(bench 少计 2)。必须先复制到独立缓冲再迭代。
    var set = try VidIndex.init(a, @max(16, st.numVertices()));
    var f1: std.ArrayList(u32) = .empty;
    defer f1.deinit(a);
    for (p.q3_seeds) |vid| {
        const id = st.indexOfVid(vid) orelse continue;
        const d1 = sc.expand(st, id);
        f1.clearRetainingCapacity();
        try f1.appendSlice(a, sc.dsts[0..d1]);
        for (f1.items) |hop1| {
            const d2 = sc.expand(st, hop1);
            for (sc.dsts[0..d2]) |hop2| {
                if (set.get(hop2) == null) _ = try set.put(hop2);
            }
        }
    }
    r.q3_distinct = set.count;

    // Q4:长度 3 路径数 = Σ_{v∈frontier2} deg(v)(多重数,免物化)
    var f2: std.ArrayList(u32) = .empty;
    defer f2.deinit(a);
    for (p.q4_seeds) |vid| {
        const id = st.indexOfVid(vid) orelse continue;
        f1.clearRetainingCapacity();
        const d1 = sc.expand(st, id);
        try f1.appendSlice(a, sc.dsts[0..d1]);
        f2.clearRetainingCapacity();
        for (f1.items) |hop1| {
            const d2 = sc.expand(st, hop1);
            try f2.appendSlice(a, sc.dsts[0..d2]);
        }
        for (f2.items) |hop2| r.q4_paths += st.degree(hop2);
    }

    return r;
}

// ---------------------------------------------------------------------------
// 测试:手算对照(见 volcano.zig 的同一图;两处必须一致)
// ---------------------------------------------------------------------------

test "ref:手算对照" {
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
    const st = @import("mod.zig").Storage.fromPropertyGraph(&pg);

    const seeds3 = [_]u32{0};
    const seeds4 = [_]u32{0};
    const r = try runAll(a, st, .{ .q2_seeds = &.{ 0, 1 }, .q3_seeds = &seeds3, .q4_seeds = &seeds4 });

    // 手算:Q1 age>50 → {0,2,4} = 3
    try std.testing.expectEqual(@as(u64, 3), r.q1_count);
    // Q2:0 的边 w 0.1/0.9,1 的边 w 0.5(>0.5 不含)→ count=1 sum=0.9
    try std.testing.expectEqual(@as(u64, 1), r.q2_count);
    try std.testing.expectEqual(@as(f64, 0.9), r.q2_sum);
    // Q3:0 → {1,2};1→{2},2→{3} → distinct{2,3} = 2
    try std.testing.expectEqual(@as(u64, 2), r.q3_distinct);
    // Q4:f1={1,2},f2={2,3},paths=deg(2)+deg(3)=1+1=2
    try std.testing.expectEqual(@as(u64, 2), r.q4_paths);
}
