//! M1:图数据生成 —— graph500 风格 Kronecker(幂律)+ 均匀随机图
//!
//! 学习目的:结论必须至少在"真实偏斜"与"均匀"两类图上成立。
//! Kronecker/R-MAT 概率:a=0.57(左上) b=0.19(右上) c=0.19(左下) d=0.05(右下),
//! 与 graph500 规范一致;保留重复边与自环(graph500 原始输出如此)。

const std = @import("std");
const RawEdge = @import("graph.zig").RawEdge;

/// splitmix64:小而好的 RNG,零标准库依赖,跨平台确定
pub const Splitmix64 = struct {
    state: u64,

    pub fn init(seed: u64) Splitmix64 {
        return .{ .state = seed };
    }

    pub fn next(self: *Splitmix64) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn float01(self: *Splitmix64) f64 {
        return @as(f64, @floatFromInt(self.next() >> 11)) * (1.0 / 9007199254740992.0);
    }
};

/// Kronecker/R-MAT 幂律图:n = 2^scale 个点,m = n * edge_factor 条边
pub fn kronecker(a: std.mem.Allocator, scale: u6, edge_factor: u32, seed: u64) ![]RawEdge {
    const n: u32 = @intCast(@as(u64, 1) << scale);
    const m: usize = @as(usize, n) * edge_factor;
    const edges = try a.alloc(RawEdge, m);
    var rng = Splitmix64.init(seed);
    // graph500 的做法:每条边在 (a,b,c,d) 上加噪声抖动;这里用固定概率,足够 skewed
    for (edges) |*e| {
        var u: u32 = 0;
        var v: u32 = 0;
        var bit: u6 = 0;
        while (bit < scale) : (bit += 1) {
            const r = rng.float01();
            // 概率区段(MSB 先行,等价于对 n×n 矩阵递归选象限):
            // 0.57 保持 (0,0) | +0.19 u+=1 | +0.19 v+=1 | +0.05 双移
            u <<= 1;
            v <<= 1;
            if (r >= 0.57 + 0.19 + 0.19) {
                u |= 1;
                v |= 1;
            } else if (r >= 0.57 + 0.19) {
                v |= 1;
            } else if (r >= 0.57) {
                u |= 1;
            }
        }
        e.* = .{ .src = u, .dst = v };
    }
    return edges;
}

/// Erdős–Rényi 均匀随机图(可能有重复边,无自环)
pub fn uniform(a: std.mem.Allocator, num_vertices: u32, edge_factor: u32, seed: u64) ![]RawEdge {
    const m: usize = @as(usize, num_vertices) * edge_factor;
    const edges = try a.alloc(RawEdge, m);
    var rng = Splitmix64.init(seed);
    for (edges) |*e| {
        const s: u32 = @intCast(rng.next() % num_vertices);
        var d: u32 = @intCast(rng.next() % num_vertices);
        if (d == s) d = (d + 1) % num_vertices;
        e.* = .{ .src = s, .dst = d };
    }
    return edges;
}

pub const DegreeStats = struct {
    num_vertices: usize,
    num_edges: usize,
    avg_degree: f64,
    max_degree: u64,
    /// 度数前千分之一顶点拥有的边占比(偏斜度指标)
    top01_share: f64,
};

/// 从边表统计度数分布(a 用于临时数组)
pub fn degreeStats(a: std.mem.Allocator, edges: []const RawEdge, num_vertices: usize) !DegreeStats {
    const deg = try a.alloc(u64, num_vertices);
    defer a.free(deg);
    @memset(deg, 0);
    for (edges) |e| deg[e.src] += 1;

    var max_deg: u64 = 0;
    var total: u64 = 0;
    for (deg) |d| {
        max_deg = @max(max_deg, d);
        total += d;
    }
    // 前千分之一顶点的份额
    const idx = try a.alloc(u32, num_vertices);
    defer a.free(idx);
    for (idx, 0..) |*x, i| x.* = @intCast(i);
    // 按度数降序排前 1/1000 即可:全排序足够快(仅统计用)
    std.sort.pdq(u32, idx, deg, struct {
        fn lt(d: []const u64, x: u32, y: u32) bool {
            return d[x] > d[y];
        }
    }.lt);
    const k = @max(1, num_vertices / 1000);
    var top_sum: u64 = 0;
    for (idx[0..k]) |i| top_sum += deg[i];

    return .{
        .num_vertices = num_vertices,
        .num_edges = edges.len,
        .avg_degree = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(@max(1, num_vertices))),
        .max_degree = max_deg,
        .top01_share = @as(f64, @floatFromInt(top_sum)) / @as(f64, @floatFromInt(@max(1, total))),
    };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "kronecker:边数正确且呈幂律偏斜" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const edges = try kronecker(a, 10, 8, 42);
    try std.testing.expectEqual(@as(usize, 1024 * 8), edges.len);

    const st = try degreeStats(a, edges, 1024);
    // 平均度 8,幂律下最大度应显著超过均值(宽松阈值防偶发)
    try std.testing.expect(@as(f64, @floatFromInt(st.max_degree)) > 8 * st.avg_degree);
    try std.testing.expect(st.top01_share > 0.05); // 前 0.1% 顶点至少占 5% 的边
}

test "uniform:边数正确且无自环" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const n: u32 = 500;
    const edges = try uniform(a, n, 10, 7);
    try std.testing.expectEqual(@as(usize, n * 10), edges.len);
    for (edges) |e| {
        try std.testing.expect(e.src != e.dst);
        try std.testing.expect(e.src < n and e.dst < n);
    }

    const st = try degreeStats(a, edges, n);
    try std.testing.expect(@as(f64, @floatFromInt(st.max_degree)) < 5 * st.avg_degree); // 均匀图不应有超级节点
}
