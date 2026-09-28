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

fn handGraph(a: std.mem.Allocator) !struct { pg: *Graph.PropertyGraph, csr: Graph.Csr, rev: Graph.ReverseCsr, rw: ReverseWeighted } {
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
    const rw = try ReverseWeighted.build(a, pg);
    return .{ .pg = pg, .csr = csr, .rev = rev, .rw = rw };
}

test "dijkstra:手算对照" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try handGraph(a);

    var dist: [5]f64 = undefined;
    try dijkstra(a, g.pg, 0, &dist);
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

// ---------------------------------------------------------------------------
// M8:双向 Dijkstra + 向量化松弛实验
// ---------------------------------------------------------------------------

/// 反向带权 CSR(入边 + 权重,dst 聚集)—— 双向 Dijkstra 的回侧
pub const ReverseWeighted = struct {
    offsets: []u64,
    src: []u32,
    weight: []f64,
    n: usize,

    pub fn build(a: std.mem.Allocator, pg: *const Graph.PropertyGraph) !ReverseWeighted {
        const n = pg.csr.numVertices();
        const dense = try pg.csr.denseEdgeList(a);
        // w 对位 dense(同序散射,直接读 edge_weight 的 CSR 区间)
        const w = try a.alloc(f64, dense.src.len);
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            const lo = pg.csr.offsets[idx];
            const cnt: usize = @intCast(pg.csr.offsets[idx + 1] - lo);
            for (0..cnt) |j| w[lo + j] = pg.edge_weight[lo + j];
        }
        // counts 独立分配(M4 教训)
        const counts = try a.alloc(u64, n + 1);
        defer a.free(counts);
        @memset(counts, 0);
        for (dense.dst) |d| counts[d + 1] += 1;
        const offsets = try a.alloc(u64, n + 1);
        offsets[0] = 0;
        for (0..n) |i| offsets[i + 1] = offsets[i] + counts[i + 1];
        const srcs = try a.alloc(u32, dense.src.len);
        const rw = try a.alloc(f64, dense.src.len);
        const cursor = try a.alloc(u64, n);
        defer a.free(cursor);
        @memcpy(cursor, offsets[0..n]);
        for (dense.dst, dense.src, 0..) |d, s, ei| {
            srcs[cursor[d]] = s;
            rw[cursor[d]] = w[ei];
            cursor[d] += 1;
        }
        return .{ .offsets = offsets, .src = srcs, .weight = rw, .n = n };
    }

    pub inline fn inNeighbors(self: *const ReverseWeighted, vid: u32) []const u32 {
        return self.src[self.offsets[vid]..self.offsets[vid + 1]];
    }

    /// 入边权重区间(与 inNeighbors 同序)
    pub inline fn inWeightSlice(self: *const ReverseWeighted, vid: u32) []const f64 {
        return self.weight[self.offsets[vid]..self.offsets[vid + 1]];
    }
};

pub const BiDijkResult = struct {
    dist: f64, // 不可达 = inf
    settled_f: u64,
    settled_b: u64,
    settled_total: u64,
};

/// 双向 Dijkstra:交替扩展较小堆;标准终止条件 top_f + top_b ≥ mu。
/// 相遇更新:松弛时若对侧已 settled(u),mu = min(mu, nd + dist_other[u]);
/// settle 时若本点对侧已 settled,mu = min(mu, d + dist_other[v])
pub fn bidirectionalDijkstra(
    a: std.mem.Allocator,
    pg: *const Graph.PropertyGraph,
    rw: *const ReverseWeighted,
    src: u32,
    dst: u32,
) !BiDijkResult {
    const n = pg.csr.numVertices();
    var dist_f = try a.alloc(f64, n);
    defer a.free(dist_f);
    var dist_b = try a.alloc(f64, n);
    defer a.free(dist_b);
    const settled_f = try a.alloc(bool, n);
    defer a.free(settled_f);
    const settled_b = try a.alloc(bool, n);
    defer a.free(settled_b);
    @memset(dist_f, inf);
    @memset(dist_b, inf);
    @memset(settled_f, false);
    @memset(settled_b, false);

    if (src == dst) return .{ .dist = 0, .settled_f = 1, .settled_b = 1, .settled_total = 2 };

    var hf = MinHeap{ .a = a };
    defer hf.items.deinit(a);
    var hb = MinHeap{ .a = a };
    defer hb.items.deinit(a);
    dist_f[src] = 0;
    dist_b[dst] = 0;
    try hf.push(.{ .d = 0, .v = src });
    try hb.push(.{ .d = 0, .v = dst });

    var mu = inf;

    while (true) {
        // 终止:两侧最小 key 之和 ≥ 当前最优相遇 → 不可能再改进
        const top_f = if (hf.items.items.len > 0) hf.items.items[0].d else inf;
        const top_b = if (hb.items.items.len > 0) hb.items.items[0].d else inf;
        if (top_f + top_b >= mu) break;

        // 扩展较小堆的一侧
        const go_fwd = hf.items.items.len <= hb.items.items.len;
        const h = if (go_fwd) &hf else &hb;
        const it = h.popMin() orelse break;
        const d = it.d;
        const v = it.v;

        if (go_fwd) {
            if (settled_f[v]) continue;
            settled_f[v] = true;
            if (settled_b[v]) mu = @min(mu, d + dist_b[v]);
            const nb = pg.csr.neighbors(v);
            const lo = pg.csr.offsets[v];
            for (nb, 0..) |e, i| {
                const nd = d + pg.edge_weight[lo + i];
                if (nd < dist_f[e.dst]) {
                    dist_f[e.dst] = nd;
                    try h.push(.{ .d = nd, .v = e.dst });
                }
                if (settled_b[e.dst]) mu = @min(mu, nd + dist_b[e.dst]);
            }
        } else {
            if (settled_b[v]) continue;
            settled_b[v] = true;
            if (settled_f[v]) mu = @min(mu, d + dist_f[v]);
            const nb = rw.inNeighbors(v);
            const ws = rw.inWeightSlice(v);
            for (nb, 0..) |u, i| {
                const nd = d + ws[i];
                if (nd < dist_b[u]) {
                    dist_b[u] = nd;
                    try h.push(.{ .d = nd, .v = u });
                }
                if (settled_f[u]) mu = @min(mu, nd + dist_f[u]);
            }
        }
    }

    var sf: u64 = 0;
    var sb: u64 = 0;
    for (settled_f) |x| {
        if (x) sf += 1;
    }
    for (settled_b) |x| {
        if (x) sb += 1;
    }
    return .{ .dist = mu, .settled_f = sf, .settled_b = sb, .settled_total = sf + sb };
}

/// 向量化松弛实验(M8):内层比较走 @Vector(4,f64)。
/// dist[dst] 是随机索引 gather——Zig 无 portable gather,只能标量凑 lanes;
/// 实验目的:量化"gather 墙"(预期收益趋零,结果即教训)
pub fn dijkstraVec(a: std.mem.Allocator, pg: *const Graph.PropertyGraph, src: u32, dist: []f64) !void {
    const n = pg.csr.numVertices();
    std.debug.assert(dist.len >= n);
    @memset(dist[0..n], inf);

    var heap = MinHeap{ .a = a };
    defer heap.items.deinit(a);
    dist[src] = 0;
    try heap.push(.{ .d = 0, .v = src });

    const w4: @Vector(4, f64) = @splat(0.0);
    _ = w4;
    while (heap.popMin()) |it| {
        if (it.d > dist[it.v]) continue;
        const dv: @Vector(4, f64) = @splat(it.d);
        const nb = pg.csr.neighbors(it.v);
        const lo = pg.csr.offsets[it.v];
        const ws = pg.edge_weight[lo..][0..nb.len];
        var i: usize = 0;
        while (i + 4 <= nb.len) : (i += 4) {
            const wv: @Vector(4, f64) = ws[i..][0..4].*;
            const ndv = dv + wv;
            // gather:标量读 dist 凑 lanes(无 portable gather——墙在这里)
            var cur: [4]f64 = undefined;
            inline for (0..4) |l| cur[l] = dist[nb[i + l].dst];
            const curv: @Vector(4, f64) = cur;
            const better = ndv < curv;
            if (@reduce(.Or, better)) {
                // 命中 lanes 标量修正
                const nd = it.d;
                const dsts: [4]u32 = .{ nb[i].dst, nb[i + 1].dst, nb[i + 2].dst, nb[i + 3].dst };
                const nds: [4]f64 = .{ nd + ws[i], nd + ws[i + 1], nd + ws[i + 2], nd + ws[i + 3] };
                inline for (0..4) |l| {
                    if (nds[l] < dist[dsts[l]]) {
                        dist[dsts[l]] = nds[l];
                        heap.push(.{ .d = nds[l], .v = dsts[l] }) catch @panic("dijkstraVec: 堆 OOM");
                    }
                }
            }
        }
        // 尾段标量
        while (i < nb.len) : (i += 1) {
            const nd = it.d + ws[i];
            if (nd < dist[nb[i].dst]) {
                dist[nb[i].dst] = nd;
                try heap.push(.{ .d = nd, .v = nb[i].dst });
            }
        }
    }
}

test "M8:双向 Dijkstra 手算 + 与单向随机对照" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try handGraph(a);

    // 手算:d(0→4) = 0→2→3→4 = 0.1+0.7+0.2 = 1.0
    const bi = try bidirectionalDijkstra(a, g.pg, &g.rw, 0, 4);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), bi.dist, 1e-9);

    // 同点
    const bi0 = try bidirectionalDijkstra(a, g.pg, &g.rw, 3, 3);
    try std.testing.expectEqual(@as(f64, 0), bi0.dist);

    // 随机图:与单向 Dijkstra 全对一致(穷举部分点对)
    const graph = Graph;
    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 21);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(22);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, raw, weights, 23);
    const rw = try ReverseWeighted.build(a, pg);
    const n = pg.csr.numVertices();

    var rng = datagen.Splitmix64.init(24);
    var pairs: usize = 0;
    while (pairs < 20) : (pairs += 1) {
        const s: u32 = @intCast(rng.next() % n);
        const t: u32 = @intCast(rng.next() % n);
        const d_uni: []f64 = try a.alloc(f64, n);
        defer a.free(d_uni);
        try dijkstra(a, pg, s, d_uni);
        const d_bi = try bidirectionalDijkstra(a, pg, &rw, s, t);
        try std.testing.expectApproxEqAbs(d_uni[t], d_bi.dist, 1e-6);
    }
}

test "M8:向量化松弛与标量结果完全一致" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = Graph;
    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 31);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(32);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, raw, weights, 33);
    const n = pg.csr.numVertices();

    const d1 = try a.alloc(f64, n);
    const d2 = try a.alloc(f64, n);
    try dijkstra(a, pg, 0, d1);
    try dijkstraVec(a, pg, 0, d2);
    for (0..n) |i| {
        try std.testing.expectApproxEqAbs(d1[i], d2[i], 1e-9);
    }
}
