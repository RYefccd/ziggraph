//! M4.1:BFS 物理算子 —— 方向优化(Beamer 2012)的亲手实现与验证
//!
//! - top-down(push):frontier 逐点扫出边 → hub 的大度数变成海量边扫描
//! - bottom-up(pull):未访问点反查入边,命中 frontier 即停 → **完全跳过 hub**
//! - 切换启发(简化版 Beamer):frontier ≥ n/20 转 pull,< n/50 转 push
//!   (原论文用 frontier 边数与平均度数,此处用顶点数,结论同向)
//!
//! 工作量口径:edges_scanned(push 扫的出边数 / pull 试探的入边数)。
//! 幂律图上 DO-BFS 的收益主要来自 pull 跳过 hub——与 M1 的"hub 边连续"正交:
//! push 的 hub 扫描虽然缓存友好,但边数本身是天文数字。

const std = @import("std");
const Graph = @import("../graph.zig");

pub const Mode = enum { top_down, direction_optimizing };

pub const Stats = struct {
    visited: u64 = 0,
    edges_scanned: u64 = 0,
    levels: u32 = 0,
    topdown_steps: u32 = 0,
    bottomup_steps: u32 = 0,
};

const grow_threshold = 20; // frontier ≥ n/20 → pull
const shrink_threshold = 50; // frontier < n/50 → push

pub fn bfs(a: std.mem.Allocator, csr: *const Graph.Csr, rev: *const Graph.ReverseCsr, src: u32, mode: Mode) !Stats {
    const n = csr.numVertices();
    std.debug.assert(rev.n == n);
    if (src >= n) return .{};

    const visited = try a.alloc(bool, n);
    defer a.free(visited);
    @memset(visited, false);

    var frontier: std.ArrayList(u32) = .empty;
    errdefer frontier.deinit(a);
    var next: std.ArrayList(u32) = .empty;
    errdefer next.deinit(a);

    var frontier_bm: []bool = &.{};
    defer if (frontier_bm.len > 0) a.free(frontier_bm);
    if (mode == .direction_optimizing) {
        frontier_bm = try a.alloc(bool, n);
    }

    var st = Stats{};
    frontier.append(a, src) catch return error.OutOfMemory;
    visited[src] = true;
    st.visited = 1;

    var use_pull = false;

    while (frontier.items.len > 0) {
        st.levels += 1;
        next.clearRetainingCapacity();

        // 方向决策(DO 模式)。n 太小(< shrink*若干)时阈值退化为 0 会恒 pull,
        // 对小图毫无意义——小图恒 push
        if (mode == .direction_optimizing and n >= shrink_threshold * grow_threshold) {
            const growing = frontier.items.len >= n / grow_threshold;
            const shrinking = frontier.items.len < n / shrink_threshold;
            if (!use_pull and growing) use_pull = true;
            if (use_pull and shrinking) use_pull = false;
        }

        if (use_pull) {
            st.bottomup_steps += 1;
            // frontier 位图(pull 的成员测试)
            for (frontier.items) |v| frontier_bm[v] = true;
            for (0..n) |vi| {
                const v: u32 = @intCast(vi);
                if (visited[v]) continue;
                for (rev.inNeighbors(v)) |u| {
                    st.edges_scanned += 1;
                    if (frontier_bm[u]) {
                        visited[v] = true;
                        st.visited += 1;
                        next.append(a, v) catch return error.OutOfMemory;
                        break;
                    }
                }
            }
            for (frontier.items) |v| frontier_bm[v] = false;
        } else {
            st.topdown_steps += 1;
            for (frontier.items) |v| {
                for (csr.neighbors(v)) |e| {
                    st.edges_scanned += 1;
                    if (!visited[e.dst]) {
                        visited[e.dst] = true;
                        st.visited += 1;
                        next.append(a, e.dst) catch return error.OutOfMemory;
                    }
                }
            }
        }

        std.mem.swap(std.ArrayList(u32), &frontier, &next);
    }
    return st;
}

test "bfs:top-down 与 DO 结果一致(手算图)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = Graph;
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const csr = try graph.Csr.build(a, &raw);
    const de = try csr.denseEdgeList(a);
    const rev = try graph.ReverseCsr.build(a, de.dst, de.src, csr.numVertices());

    const s1 = try bfs(a, &csr, &rev, 0, .top_down);
    const s2 = try bfs(a, &csr, &rev, 0, .direction_optimizing);
    // 全图连通(环):visited = 5
    try std.testing.expectEqual(s1.visited, s2.visited);
    try std.testing.expectEqual(@as(u64, 5), s1.visited);
    try std.testing.expectEqual(@as(u32, 4), s1.levels);
    // 小图不触发 pull(n/20 = 0)
    try std.testing.expectEqual(@as(u32, 4), s2.topdown_steps);
    try std.testing.expectEqual(@as(u32, 0), s2.bottomup_steps);
}

test "bfs:随机图上 DO 与 top-down 逐位一致" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 7);
    const csr = try Graph.Csr.build(a, raw);
    const de = try csr.denseEdgeList(a);
    const rev = try Graph.ReverseCsr.build(a, de.dst, de.src, csr.numVertices());
    const n = csr.numVertices();

    // 多个种子(含 hub 与低度点)逐一对照
    var r = datagen.Splitmix64.init(3);
    for (0..8) |_| {
        const src: u32 = @intCast(r.next() % n);
        const s1 = try bfs(a, &csr, &rev, src, .top_down);
        const s2 = try bfs(a, &csr, &rev, src, .direction_optimizing);
        try std.testing.expectEqual(s1.visited, s2.visited);
        try std.testing.expectEqual(s1.levels, s2.levels);
        // DO 的工作量不应显著高于纯 push(幂律图上通常大幅更低)
        try std.testing.expect(s2.edges_scanned <= s1.edges_scanned + s1.edges_scanned / 10);
    }
}
