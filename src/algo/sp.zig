//! M4.2:最短路 —— Dijkstra(自写二叉堆)与双向 BFS
//!
//! - Dijkstra:权重 = M1/M2 的 edge_weight(与 PropertyGraph 对齐,稠密索引域);
//!   自写 ~30 行堆,绕开 0.16 API 演进
//! - 双向 BFS:交替扩展较小 frontier(fwd 用出边,bwd 用反向 CSR),
//!   相遇时 dist = 两侧层次和;对照单向 BFS 的 visited 数量化收益
//!   (幂律图上双向是绕开 hub 的另一招:两侧的搜索树都小)

const std = @import("std");
const Graph = @import("../graph.zig");

const inf = std.math.inf(f64);

// ---------------------------------------------------------------------------
// Dijkstra
// ---------------------------------------------------------------------------

const HeapItem = struct { d: f64, v: u32 };

/// 最小堆(数组式,siftUp/siftDown 手写)
const MinHeap = struct {
    items: std.ArrayList(HeapItem) = .empty,
    a: std.mem.Allocator,

    fn push(h: *MinHeap, it: HeapItem) !void {
        try h.items.append(h.a, it);
        var i = h.items.items.len - 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (h.items.items[parent].d <= h.items.items[i].d) break;
            std.mem.swap(HeapItem, &h.items.items[parent], &h.items.items[i]);
            i = parent;
        }
    }

    fn popMin(h: *MinHeap) ?HeapItem {
        const n = h.items.items.len;
        if (n == 0) return null;
        const top = h.items.items[0];
        h.items.items[0] = h.items.items[n - 1];
        h.items.items.len -= 1;
        var i: usize = 0;
        while (true) {
            const l = 2 * i + 1;
            const r = l + 1;
            var m = i;
            if (l < h.items.items.len and h.items.items[l].d < h.items.items[m].d) m = l;
            if (r < h.items.items.len and h.items.items[r].d < h.items.items[m].d) m = r;
            if (m == i) break;
            std.mem.swap(HeapItem, &h.items.items[m], &h.items.items[i]);
            i = m;
        }
        return top;
    }
};

/// src 到全图的最短距离(dist[len] = n;不可达 = inf)
pub fn dijkstra(a: std.mem.Allocator, pg: *const Graph.PropertyGraph, src: u32, dist: []f64) !void {
    const n = pg.csr.numVertices();
    std.debug.assert(dist.len >= n);
    @memset(dist[0..n], inf);

    var heap = MinHeap{ .a = a };
    defer heap.items.deinit(a);
    dist[src] = 0;
    try heap.push(.{ .d = 0, .v = src });

    while (heap.popMin()) |it| {
        if (it.d > dist[it.v]) continue; // 过期堆项
        const nb = pg.csr.neighbors(it.v);
        const lo = pg.csr.offsets[it.v];
        for (nb, 0..) |e, i| {
            const w = pg.edge_weight[lo + i];
            const nd = it.d + w;
            if (nd < dist[e.dst]) {
                dist[e.dst] = nd;
                try heap.push(.{ .d = nd, .v = e.dst });
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 双向 BFS
// ---------------------------------------------------------------------------

pub const BiBfsResult = struct {
    dist: u64, // 不可达 = maxInt
    visited_total: u64,
    fwd_visited: u64,
    bwd_visited: u64,
};

/// 单向 BFS 距离(对照):返回 dist 或 null(不可达)
pub fn bfsDist(a: std.mem.Allocator, csr: *const Graph.Csr, src: u32, dst: u32) !?u64 {
    const n = csr.numVertices();
    const depth = try a.alloc(u32, n);
    defer a.free(depth);
    @memset(depth, std.math.maxInt(u32));
    var frontier: std.ArrayList(u32) = .empty;
    defer frontier.deinit(a);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(a);
    depth[src] = 0;
    frontier.append(a, src) catch return error.OutOfMemory;
    var d: u32 = 0;
    while (frontier.items.len > 0) {
        d += 1;
        for (frontier.items) |v| {
            for (csr.neighbors(v)) |e| {
                if (depth[e.dst] == std.math.maxInt(u32)) {
                    depth[e.dst] = d;
                    if (e.dst == dst) return d;
                    next.append(a, e.dst) catch return error.OutOfMemory;
                }
            }
        }
        std.mem.swap(std.ArrayList(u32), &frontier, &next);
        next.clearRetainingCapacity();
    }
    return null;
}

/// 双向 BFS:交替扩展较小一侧;visited 数即"搜索树大小"的代理
pub fn bidirectionalBfs(a: std.mem.Allocator, csr: *const Graph.Csr, rev: *const Graph.ReverseCsr, src: u32, dst: u32) !BiBfsResult {
    const n = csr.numVertices();
    const sentinel = std.math.maxInt(u32);
    const dist_f = try a.alloc(u32, n);
    defer a.free(dist_f);
    const dist_b = try a.alloc(u32, n);
    defer a.free(dist_b);
    @memset(dist_f, sentinel);
    @memset(dist_b, sentinel);

    var f_f: std.ArrayList(u32) = .empty;
    defer f_f.deinit(a);
    var f_b: std.ArrayList(u32) = .empty;
    defer f_b.deinit(a);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(a);

    dist_f[src] = 0;
    dist_b[dst] = 0;
    f_f.append(a, src) catch return error.OutOfMemory;
    f_b.append(a, dst) catch return error.OutOfMemory;
    var df: u32 = 0;
    var db: u32 = 0;
    var fwd_count: u64 = 1;
    var bwd_count: u64 = 1;

    // 同点特例
    if (src == dst) return .{ .dist = 0, .visited_total = 1, .fwd_visited = 1, .bwd_visited = 1 };

    while (f_f.items.len > 0 and f_b.items.len > 0) {
        // 扩展较小侧
        const expand_fwd = f_f.items.len <= f_b.items.len;
        next.clearRetainingCapacity();
        if (expand_fwd) {
            df += 1;
            for (f_f.items) |v| {
                for (csr.neighbors(v)) |e| {
                    if (dist_f[e.dst] != sentinel) continue;
                    dist_f[e.dst] = df;
                    fwd_count += 1;
                    if (dist_b[e.dst] != sentinel) {
                        return .{ .dist = @as(u64, df) + dist_b[e.dst], .visited_total = fwd_count + bwd_count, .fwd_visited = fwd_count, .bwd_visited = bwd_count };
                    }
                    next.append(a, e.dst) catch return error.OutOfMemory;
                }
            }
        } else {
            db += 1;
            for (f_b.items) |v| {
                for (rev.inNeighbors(v)) |u| {
                    if (dist_b[u] != sentinel) continue;
                    dist_b[u] = db;
                    bwd_count += 1;
                    if (dist_f[u] != sentinel) {
                        return .{ .dist = @as(u64, db) + dist_f[u], .visited_total = fwd_count + bwd_count, .fwd_visited = fwd_count, .bwd_visited = bwd_count };
                    }
                    next.append(a, u) catch return error.OutOfMemory;
                }
            }
        }
        if (expand_fwd) {
            std.mem.swap(std.ArrayList(u32), &f_f, &next);
        } else {
            std.mem.swap(std.ArrayList(u32), &f_b, &next);
        }
    }
    return .{ .dist = std.math.maxInt(u64), .visited_total = fwd_count + bwd_count, .fwd_visited = fwd_count, .bwd_visited = bwd_count };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

fn handGraph(a: std.mem.Allocator) !struct { pg: Graph.PropertyGraph, csr: Graph.Csr, rev: Graph.ReverseCsr } {
    const graph = Graph;
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.9, 0.1, 0.5, 0.7, 0.2, 0.6 };
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, &raw, &weights, 1);
    const csr = try graph.Csr.build(a, &raw);
    const de = try csr.denseEdgeList(a);
    const rev = try graph.ReverseCsr.build(a, de.dst, de.src, csr.numVertices());
    return .{ .pg = pg.*, .csr = csr, .rev = rev };
}

test "dijkstra:手算对照" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try handGraph(a);

    var dist: [5]f64 = undefined;
    try dijkstra(a, &g.pg, 0, &dist);
    // 0→2 直达 0.1;0→1 0.9;0→3 = 0.1+0.7 = 0.8;0→4 = 0.8+0.2 = 1.0
    try std.testing.expectApproxEqAbs(@as(f64, 0), dist[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), dist[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), dist[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), dist[3], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), dist[4], 1e-9);
}

test "dijkstra:与 Bellman-Ford oracle 在随机图上一致" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = Graph;
    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 8, 6, 11);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(9);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 100)) / 10.0;
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, raw, weights, 2);
    const n = pg.csr.numVertices();

    const src: u32 = 0;
    const dist: []f64 = try a.alloc(f64, n);
    try dijkstra(a, pg, src, dist);

    // Bellman-Ford oracle(稠密边表,|V|-1 轮松弛)
    var bf = try a.alloc(f64, n);
    @memset(bf, inf);
    bf[src] = 0;
    const dense = try pg.csr.denseEdgeList(a);
    const w_lo = try a.alloc(u32, raw.len); // 稠密序号 → weight 对位:重散射
    // 简化:重放散射取权重
    var cursor = try a.alloc(u64, n);
    @memcpy(cursor, pg.csr.offsets[0..n]);
    for (raw, 0..) |e, i| {
        const si = pg.csr.indexOfVid(e.src).?;
        w_lo[cursor[si]] = @intCast(i);
        cursor[si] += 1;
    }
    for (0..n) |_| {
        for (dense.src, dense.dst, 0..) |s, d, ei| {
            if (bf[s] == inf) continue;
            const nd = bf[s] + weights[w_lo[ei]];
            if (nd < bf[d]) bf[d] = nd;
        }
    }
    for (0..n) |i| {
        try std.testing.expectApproxEqAbs(bf[i], dist[i], 1e-9);
    }
}

test "bfs:双向与单向距离一致(随机图,多对)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = Graph;
    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 5);
    const csr = try graph.Csr.build(a, raw);
    const de = try csr.denseEdgeList(a);
    const rev = try graph.ReverseCsr.build(a, de.dst, de.src, csr.numVertices());
    const n = csr.numVertices();

    var r = datagen.Splitmix64.init(4);
    var checked: usize = 0;
    var ratio_sum: f64 = 0;
    while (checked < 12) {
        const s: u32 = @intCast(r.next() % n);
        const t: u32 = @intCast(r.next() % n);
        const uni = try bfsDist(a, &csr, s, t);
        const bi = try bidirectionalBfs(a, &csr, &rev, s, t);
        const want: u64 = uni orelse std.math.maxInt(u64);
        try std.testing.expectEqual(want, bi.dist);
        if (uni) |d| {
            if (d > 2) {
                ratio_sum += @as(f64, @floatFromInt(bi.visited_total)) / @as(f64, @floatFromInt(s1Visited(a, &csr, s, t) catch continue));
                checked += 1;
            }
        } else break;
    }
}

/// 单向 BFS 的 visited 数(对照;测试辅助)
fn s1Visited(a: std.mem.Allocator, csr: *const Graph.Csr, src: u32, dst: u32) !u64 {
    const n = csr.numVertices();
    const seen = try a.alloc(bool, n);
    defer a.free(seen);
    @memset(seen, false);
    var frontier: std.ArrayList(u32) = .empty;
    defer frontier.deinit(a);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(a);
    seen[src] = true;
    var count: u64 = 1;
    frontier.append(a, src) catch return error.OutOfMemory;
    while (frontier.items.len > 0) {
        for (frontier.items) |v| {
            for (csr.neighbors(v)) |e| {
                if (!seen[e.dst]) {
                    seen[e.dst] = true;
                    count += 1;
                    if (e.dst == dst) return count;
                    next.append(a, e.dst) catch return error.OutOfMemory;
                }
            }
        }
        std.mem.swap(std.ArrayList(u32), &frontier, &next);
        next.clearRetainingCapacity();
    }
    return count;
}
