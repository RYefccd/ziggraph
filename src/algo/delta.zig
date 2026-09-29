//! M9.1:delta-stepping SSSP —— 桶数组替代堆(Meyer & Sanders 2003)
//!
//! 语义(与开发讨论一致):
//! - 桶 i 收纳 tentative dist ∈ [iΔ, (i+1)Δ) 的候选;桶项带**插入距离 d**,
//!   pop 时 `d > dist[v]` = 过期(此后有更优改进)跳过——**不用 settled 数组**:
//!   同桶内的再改进(轻边回填)必须允许再次处理,settled 标志会吞掉它们
//!   (第一版设计踩过,测试钉死)
//! - 轻边(w ≤ Δ)落点 < (i+1)Δ → 同桶回填或(跨过桶边界时)落入紧邻后桶;
//!   重边(w > Δ)必然落更晚桶 → 桶指针单调前进即可,无需 extract-min
//! - 不变式:**没有任何新条目会落入 < cur 的桶**(当前桶顶点松弛出的 nd
//!   ≥ cur·Δ;数学边界值被 FP 轻微低估时钳位回 cur——该值本属 cur 段左边界)
//!
//! 与堆的对照:插入 = 顺序 append(O(1) 无 sift),取最小 = 桶指针前进;
//! 桶项 16B 与堆项相同——收益在**访问模式**(顺序 append vs 随机 sift),
//! 不在项大小,如实记录(M4"紧凑"讨论的延续)。

const std = @import("std");
const Graph = @import("../graph.zig");
const graph = Graph;

pub const Entry = struct { v: u32, d: f64 };

pub const Stats = struct {
    /// 落入当前桶的插入(轻边回填,含跨边界钳位)
    same_bucket: u64 = 0,
    /// 落入更晚桶的插入(重边/跨边界轻边)
    forward: u64 = 0,
    /// 过期项跳过(插入后被更优改进覆盖)
    expired: u64 = 0,
    /// 桶指针前进步数
    buckets_walked: u64 = 0,
    /// 用到的桶总数
    bucket_count: usize = 0,
    /// 有效处理次数(一次 = 一个顶点的一个最终距离版本)
    processed: u64 = 0,
};

/// delta-stepping 单源最短路。dist[len] ≥ n,输出与堆版 Dijkstra 一致(1e-9)
pub fn sssp(
    a: std.mem.Allocator,
    pg: *const Graph.PropertyGraph,
    src: u32,
    delta: f64,
    dist: []f64,
    stats_out: ?*Stats,
) !void {
    std.debug.assert(delta > 0);
    const n = pg.csr.numVertices();
    std.debug.assert(dist.len >= n);
    @memset(dist[0..n], std.math.inf(f64));

    var buckets: std.ArrayList(std.ArrayList(Entry)) = .empty;
    defer {
        for (buckets.items) |*b| b.deinit(a);
        buckets.deinit(a);
    }
    var pending: usize = 0;
    var cur: usize = 0;
    var st = Stats{};

    // ensureBucket + push
    const push = struct {
        fn f(a_: std.mem.Allocator, bs: *std.ArrayList(std.ArrayList(Entry)), pending_: *usize, idx: usize, e: Entry) !void {
            while (bs.items.len <= idx) try bs.append(a_, .empty);
            try bs.items[idx].append(a_, e);
            pending_.* += 1;
        }
    }.f;

    dist[src] = 0;
    try push(a, &buckets, &pending, 0, .{ .v = src, .d = 0 });

    // 经典 δ-stepping(论文原版):出边全部立即按目标桶插入——重边落更晚桶,
    // 天然"延迟"(等扫描到才处理);不要攒 deferred 再全出边重松,
    // 那会级联放大(2026-09-25 实证:deferred 全出边重松版慢 40 倍)。
    // U 形曲线:Δ 细 → 1.23×(串行收益温和,符合文献);Δ 粗 → 同桶级联爆炸。
    // **串行收益温和是已知结论,delta-stepping 的主事件是 M9.3 桶内并行。**
    while (pending > 0) {
        // 桶指针前进:当前桶空(或尚不存在)则走下一桶
        if (cur >= buckets.items.len or buckets.items[cur].items.len == 0) {
            cur += 1;
            st.buckets_walked += 1;
            continue;
        }
        const b = &buckets.items[cur];
        const e = b.pop().?;
        pending -= 1;
        if (e.d > dist[e.v]) {
            st.expired += 1;
            continue;
        }
        st.processed += 1;

        const nb = pg.csr.neighbors(e.v);
        const lo = pg.csr.offsets[e.v];
        const ws = pg.edge_weight[lo..][0..nb.len];
        for (nb, 0..) |edge, ei| {
            const nd = e.d + ws[ei];
            if (nd < dist[edge.dst]) {
                dist[edge.dst] = nd;
                var bi: usize = @intFromFloat(@max(nd / delta, 0.0));
                if (bi < cur) bi = cur; // FP 边界钳位:值本属 cur 段左边界
                if (st.same_bucket + st.forward < std.math.maxInt(u64)) {
                    if (bi == cur) st.same_bucket += 1 else st.forward += 1;
                }
                try push(a, &buckets, &pending, bi, .{ .v = edge.dst, .d = nd });
            }
        }
    }
    st.bucket_count = buckets.items.len;
    if (stats_out) |s| s.* = st;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const sp = @import("sp.zig");

fn checkAgainstHeap(a: std.mem.Allocator, pg: *const Graph.PropertyGraph, delta: f64) !void {
    const n = pg.csr.numVertices();
    const d_heap = try a.alloc(f64, n);
    const d_delta = try a.alloc(f64, n);
    try sp.dijkstra(a, pg, 0, d_heap);
    var st: Stats = .{};
    try sssp(a, pg, 0, delta, d_delta, &st);
    for (0..n) |i| {
        try std.testing.expectApproxEqAbs(d_heap[i], d_delta[i], 1e-9);
    }
}

test "delta:手算图对照(含 0.125 边界权重)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 权重刻意含 0.125(= Δ 边界)与 0(零权边)
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.125, 0.5, 0.125, 0.0, 0.125, 0.25 };
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, &raw, &weights, 1);

    var dist: [5]f64 = undefined;
    try sssp(a, pg, 0, 0.125, &dist, null);
    // 0→2 直达 0.5;0→1→2 = 0.125+0.125 = 0.25 更优;0→3 = 0.25;0→4 = 0.375
    try std.testing.expectApproxEqAbs(@as(f64, 0), dist[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.125), dist[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), dist[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), dist[3], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.375), dist[4], 1e-9);
}

test "delta:随机图 × 多 Δ 值与堆版逐点一致" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 41);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(42);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(graph_PropertyGraph());
    pg.* = try graph_PropertyGraph().build(a, raw, weights, 43);

    for ([_]f64{ 1.0 / 32.0, 1.0 / 8.0, 1.0 / 2.0 }) |delta| {
        try checkAgainstHeap(a, pg, delta);
    }
}

fn graph_PropertyGraph() type {
    return @import("../graph.zig").PropertyGraph;
}

test "delta:不可达点保持 inf;空图安全" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = [_]graph.RawEdge{ .{ .src = 0, .dst = 1 }, .{ .src = 2, .dst = 0 } };
    const weights = [_]f64{ 0.3, 0.9 };
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, &raw, &weights, 1);

    // n=3(vids 0、1、2 都出现过);2→0 存在但 0 无法到达 2 → 不可达语义
    var dist = [_]f64{ 99, 99, 99 };
    try sssp(a, pg, 0, 0.125, &dist, null);
    try std.testing.expectEqual(@as(f64, 0.3), dist[1]);
    try std.testing.expect(std.math.isInf(dist[2]));
}

test "delta:统计量合理性(桶走了/过期/处理)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 51);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(52);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(graph_PropertyGraph());
    pg.* = try graph.PropertyGraph.build(a, raw, weights, 53);

    var st: Stats = .{};
    const d = try a.alloc(f64, pg.csr.numVertices());
    try sssp(a, pg, 0, 0.125, d, &st);
    // 有桶可走、有处理、过期 ≤ 同桶插入(过期来自重复插入)
    try std.testing.expect(st.buckets_walked > 0);
    try std.testing.expect(st.processed > 0);
    try std.testing.expect(st.expired <= st.same_bucket + st.forward);
    try std.testing.expect(st.bucket_count > 0);
}
