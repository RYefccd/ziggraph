//! M2:执行引擎公共层 —— 存储 trait(D3:运行时 vtable,见 DECISIONS.md)
//!
//! 统一两种后端(DECISIONS D5):
//!   CSR 后端:id 域 = 稠密索引;expandInto = 连续段拷贝
//!   KV  后端:id 域 = 原始 vid;expandInto = 二分定位 + 解码(代价计入布局)
//! 执行器只面向本接口,bench 用 --storage 运行时切换做"布局 × 执行"交叉实验。

pub const batch = @import("batch.zig");
pub const ref = @import("ref.zig");
pub const volcano = @import("volcano.zig");
pub const vec = @import("vec.zig");
pub const colexpr = @import("colexpr.zig");
pub const parallel = @import("parallel.zig");

test {
    // 显式引用子模块,确保它们的 test 块被发现(Zig 测试发现不随命名空间传递)
    _ = batch;
    _ = ref;
    _ = volcano;
    _ = vec;
    _ = colexpr;
    _ = parallel;
}

const std = @import("std");
const PropertyGraph = @import("../graph.zig").PropertyGraph;
const kvstore = @import("../kvstore.zig");

pub const Storage = struct {
    ctx: *const anyopaque,
    numVerticesFn: *const fn (*const anyopaque) usize,
    degreeFn: *const fn (*const anyopaque, u32) u64,
    expandIntoFn: *const fn (*const anyopaque, u32, [*]u32, [*]f64) void,
    indexOfVidFn: *const fn (*const anyopaque, u64) ?u32,
    vertexAgeFn: *const fn (*const anyopaque, u32) i64,

    pub inline fn numVertices(self: Storage) usize {
        return self.numVerticesFn(self.ctx);
    }
    pub inline fn degree(self: Storage, idx: u32) u64 {
        return self.degreeFn(self.ctx, idx);
    }
    pub inline fn expandInto(self: Storage, idx: u32, dsts: [*]u32, weights: [*]f64) void {
        self.expandIntoFn(self.ctx, idx, dsts, weights);
    }
    pub inline fn indexOfVid(self: Storage, vid: u64) ?u32 {
        return self.indexOfVidFn(self.ctx, vid);
    }
    pub inline fn vertexAge(self: Storage, id: u32) i64 {
        return self.vertexAgeFn(self.ctx, id);
    }

    /// CSR 后端(id = 稠密索引)
    pub fn fromPropertyGraph(pg: *const PropertyGraph) Storage {
        return .{
            .ctx = pg,
            .numVerticesFn = pgNumVertices,
            .degreeFn = pgDegree,
            .expandIntoFn = pgExpandInto,
            .indexOfVidFn = pgIndexOfVid,
            .vertexAgeFn = pgVertexAge,
        };
    }
};

// ---------------------------------------------------------------------------
// CSR 后端实现
// ---------------------------------------------------------------------------

fn pgNumVertices(ctx: *const anyopaque) usize {
    const pg: *const PropertyGraph = @ptrCast(@alignCast(ctx));
    return pg.csr.numVertices();
}

fn pgDegree(ctx: *const anyopaque, idx: u32) u64 {
    const pg: *const PropertyGraph = @ptrCast(@alignCast(ctx));
    return pg.csr.degree(idx);
}

fn pgExpandInto(ctx: *const anyopaque, idx: u32, dsts: [*]u32, weights: [*]f64) void {
    const pg: *const PropertyGraph = @ptrCast(@alignCast(ctx));
    const lo = pg.csr.offsets[idx];
    const n = pg.csr.offsets[idx + 1] - lo;
    const es = pg.csr.edges[lo..][0..n];
    for (es, 0..) |e, i| dsts[i] = e.dst;
    @memcpy(weights[0..n], pg.edge_weight[lo..][0..n]);
}

fn pgIndexOfVid(ctx: *const anyopaque, vid: u64) ?u32 {
    const pg: *const PropertyGraph = @ptrCast(@alignCast(ctx));
    return pg.csr.indexOfVid(vid);
}

fn pgVertexAge(ctx: *const anyopaque, idx: u32) i64 {
    const pg: *const PropertyGraph = @ptrCast(@alignCast(ctx));
    return pg.vertex_age[idx];
}

// ---------------------------------------------------------------------------
// KV 后端实现(id = 原始 vid)。
// D11 定案(2026-09-25):支持 vertex key 空间(SortedVertexKv)——顶点域 =
// vertex KV 全集(与 CSR 口径一致);未提供时退化为"有出边的顶点"近似
// ---------------------------------------------------------------------------

pub const KvStorage = struct {
    kv: *const kvstore.SortedEdgeKvWeighted,
    /// 无 vertex_kv 时的顶点域上界(vid < universe)
    universe: usize,
    /// 顶点属性(按 vid 索引;vertex_kv 为 null 时使用)
    ages: []const i64,
    /// vertex key 空间(D11):提供后顶点域/属性全部经它解析
    vertex_kv: ?*const kvstore.SortedVertexKv = null,

    pub fn storage(self: *const KvStorage) Storage {
        return .{
            .ctx = self,
            .numVerticesFn = kvNumVertices,
            .degreeFn = kvDegree,
            .expandIntoFn = kvExpandInto,
            .indexOfVidFn = kvIndexOfVid,
            .vertexAgeFn = kvVertexAge,
        };
    }
};

fn kvNumVertices(ctx: *const anyopaque) usize {
    const s: *const KvStorage = @ptrCast(@alignCast(ctx));
    if (s.vertex_kv) |vkv| return vkv.numVertices();
    return s.universe;
}

fn kvDegree(ctx: *const anyopaque, vid: u32) u64 {
    const s: *const KvStorage = @ptrCast(@alignCast(ctx));
    const r = s.kv.scanSrc(vid);
    return r.hi - r.lo;
}

fn kvExpandInto(ctx: *const anyopaque, vid: u32, dsts: [*]u32, weights: [*]f64) void {
    const s: *const KvStorage = @ptrCast(@alignCast(ctx));
    const r = s.kv.scanSrc(vid);
    var i = r.lo;
    var o: usize = 0;
    while (i < r.hi) : (i += 1) {
        dsts[o] = s.kv.dstAt(i);
        weights[o] = s.kv.weightAt(i);
        o += 1;
    }
}

fn kvIndexOfVid(ctx: *const anyopaque, vid: u64) ?u32 {
    const s: *const KvStorage = @ptrCast(@alignCast(ctx));
    if (s.vertex_kv) |vkv| {
        // vertex key 存在即顶点存在(与 CSR 口径一致;无边顶点展开为空)
        if (vkv.find(vid) != null and vid <= std.math.maxInt(u32)) return @intCast(vid);
        return null;
    }
    if (vid >= s.universe) return null;
    const r = s.kv.scanSrc(@intCast(vid));
    return if (r.hi > r.lo) @intCast(vid) else null;
}

fn kvVertexAge(ctx: *const anyopaque, vid: u32) i64 {
    const s: *const KvStorage = @ptrCast(@alignCast(ctx));
    if (s.vertex_kv) |vkv| {
        if (vkv.find(vid)) |i| return vkv.ageAt(i);
        return 0;
    }
    return s.ages[vid];
}

// ---------------------------------------------------------------------------
// 测试:双后端在"全连通小图"上行为等价(聚合标量口径,DECISIONS D10)
// ---------------------------------------------------------------------------

test "Storage trait:CSR 与 KV 双后端等价" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 5 顶点全部有出边(KV 后端可解析的前提)
    const raw = [_]@import("../graph.zig").RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.1, 0.9, 0.5, 0.7, 0.2, 0.6 };
    var ages = [_]i64{ 60, 40, 55, 30, 70 };

    var pg = try PropertyGraph.build(a, &raw, &weights, 1);
    pg.vertex_age = &ages;
    const st_csr = Storage.fromPropertyGraph(&pg);

    const kv = try kvstore.SortedEdgeKvWeighted.build(a, &raw, &weights);
    var kvs = KvStorage{ .kv = &kv, .universe = 5, .ages = &ages };
    const st_kv = kvs.storage();

    // 度数、边集(多重集之和)、属性一致
    try std.testing.expectEqual(st_csr.numVertices(), st_kv.numVertices());
    for (0..5) |vid| {
        const d_csr = st_csr.degree(st_csr.indexOfVid(vid).?);
        const d_kv = st_kv.degree(@intCast(vid));
        try std.testing.expectEqual(d_csr, d_kv);
        try std.testing.expectEqual(st_csr.vertexAge(st_csr.indexOfVid(vid).?), st_kv.vertexAge(@intCast(vid)));
    }
    // expandInto 输出的 (dst,weight) 之和一致(CSR 的 dst 是稠密索引,只比标量)
    var buf_a: [16]u32 = undefined;
    var buf_w: [16]f64 = undefined;
    var sum_csr: f64 = 0;
    var sum_kv: f64 = 0;
    for (0..5) |vid| {
        const idc = st_csr.indexOfVid(vid).?;
        st_csr.expandInto(idc, &buf_a, &buf_w);
        for (buf_w[0..st_csr.degree(idc)]) |x| sum_csr += x;
        st_kv.expandInto(@intCast(vid), &buf_a, &buf_w);
        for (buf_w[0..st_kv.degree(@intCast(vid))]) |x| sum_kv += x;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), sum_csr, 1e-9);
    try std.testing.expectEqual(sum_csr, sum_kv);
}
