//! M9.3:并行 delta-stepping —— 桶即工作列表,松弛按 morsel 并行
//!
//! 与串行版(algo/delta.zig sssp)1:1 同构,唯一差异是松弛并行化:
//! - 取空当前桶全部条目 → 切 morsel 喂 Pool:各 worker 以**原子位最小值**
//!   (`fetchMin`,非负 f64 位模式与浮点序单调)松弛出边,改进项按
//!   同桶回填(light)/ 晚桶(forward)分类进线程局部缓冲;
//! - 轮末主线合并:light 原样回插当前桶(继续回填循环),
//!   forward 插入目标桶;桶空后指针前进。
//! - 过期判定同为 `e.d > dist[v]`(位比较)。
//!
//! 结果与串行 sssp 一致(1e-9,测试钉死)。

const std = @import("std");
const Graph = @import("../graph.zig");
const parallel = @import("../exec/parallel.zig");

pub const Entry = struct { v: u32, d: f64 };

pub const ParStats = struct {
    expired: u64 = 0,
    processed: u64 = 0,
    buckets_walked: u64 = 0,
    bucket_count: usize = 0,
    passes: u64 = 0,
};

inline fn toBits(x: f64) u64 {
    return @bitCast(x);
}
inline fn fromBits(b: u64) f64 {
    return @bitCast(b);
}

pub const Options = struct {
    /// 每线程松弛缓冲 arena 预热容量
    buf_init: usize = 64 * 1024,
    /// 每个 morsel 的桶项数
    morsel: usize = 2048,
};

/// 每线程松弛缓冲:独立 arena(线程私有;桶遍间 reset,arena 拥有列表内存)
const ThreadBuf = struct {
    arena: std.heap.ArenaAllocator,
    light: std.ArrayList(Entry) = .empty,
    forward: std.ArrayList(Entry) = .empty,
    expired: parallel.Padded(u64) = .{ .v = 0 },
    processed: parallel.Padded(u64) = .{ .v = 0 },
};

pub fn ssspParallel(
    gpa: std.mem.Allocator,
    pool: *parallel.Pool,
    pg: *const Graph.PropertyGraph,
    src: u32,
    delta: f64,
    dist: []f64,
    opts: Options,
    stats_out: ?*ParStats,
) !void {
    std.debug.assert(delta > 0);
    const n = pg.csr.numVertices();
    std.debug.assert(dist.len >= n);

    // dist 的原子位视图(非负 f64:位序 = 值序,fetchMin 即原子 min)
    const bits = try gpa.alloc(std.atomic.Value(u64), n);
    defer gpa.free(bits);
    for (bits) |*b| b.* = std.atomic.Value(u64).init(toBits(std.math.inf(f64)));

    var buckets: std.ArrayList(std.ArrayList(Entry)) = .empty;
    defer {
        for (buckets.items) |*b| b.deinit(gpa);
        buckets.deinit(gpa);
    }
    var pending: usize = 0;
    var cur: usize = 0;
    var st = ParStats{};

    const nt = pool.nthreads;
    const tbufs = try gpa.alloc(ThreadBuf, nt);
    defer gpa.free(tbufs);
    defer for (tbufs) |*tb| tb.arena.deinit();
    for (tbufs) |*tb| {
        tb.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        try tb.light.ensureTotalCapacity(tb.arena.allocator(), opts.buf_init);
        try tb.forward.ensureTotalCapacity(tb.arena.allocator(), opts.buf_init);
    }

    const Ctx = struct {
        pg: *const Graph.PropertyGraph,
        cur: usize,
        delta: f64,
        work: []Entry,
        morsel: usize,
        bits: []std.atomic.Value(u64),
        tbufs: []ThreadBuf,

        fn task(c: *anyopaque, tid: usize, t: u32) void {
            const self: *@This() = @ptrCast(@alignCast(c));
            const lo = t * self.morsel;
            if (lo >= self.work.len) return;
            const hi = @min(lo + self.morsel, self.work.len);
            const csr = &self.pg.csr;
            const tb = &self.tbufs[tid];
            const al = tb.arena.allocator();
            for (self.work[lo..hi]) |e| {
                if (e.d > fromBits(self.bits[e.v].load(.acquire))) {
                    tb.expired.v += 1;
                    continue;
                }
                tb.processed.v += 1;
                const nb = csr.neighbors(e.v);
                const w_lo = csr.offsets[e.v];
                const ws = self.pg.edge_weight[w_lo..][0..nb.len];
                for (nb, 0..) |edge, ei| {
                    const nd = e.d + ws[ei];
                    const nb_bits = toBits(nd);
                    const old = self.bits[edge.dst].fetchMin(nb_bits, .acq_rel);
                    if (nb_bits < old) {
                        // 赢得改进 → 分类:同桶回填(light)/ 晚桶(forward)
                        const lim = @as(f64, @floatFromInt(self.cur + 1)) * self.delta;
                        const item = Entry{ .v = edge.dst, .d = nd };
                        if (nd < lim) {
                            tb.light.append(al, item) catch @panic("par-delta: light OOM");
                        } else {
                            tb.forward.append(al, item) catch @panic("par-delta: forward OOM");
                        }
                    }
                }
            }
        }
    };

    var work: std.ArrayList(Entry) = .empty;
    defer work.deinit(gpa);

    // 播种(桶项 + 位图都要:漏位图会让回边"改进"源点——实证 dist[0]=0.625)
    while (buckets.items.len < 1) try buckets.append(gpa, .empty);
    try buckets.items[0].append(gpa, .{ .v = src, .d = 0 });
    pending += 1;
    bits[src].store(toBits(0), .release);

    while (pending > 0) {
        if (cur >= buckets.items.len or buckets.items[cur].items.len == 0) {
            cur += 1;
            st.buckets_walked += 1;
            continue;
        }

        // 取空当前桶全部条目,并行松弛(桶即工作列表,与串行回填语义 1:1)
        work.clearRetainingCapacity();
        try work.appendSlice(gpa, buckets.items[cur].items);
        pending -= work.items.len;
        buckets.items[cur].clearRetainingCapacity();
        for (tbufs) |*tb| {
            tb.light = .empty;
            tb.forward = .empty;
            tb.expired.v = 0;
            tb.processed.v = 0;
            _ = tb.arena.reset(.retain_capacity);
            try tb.light.ensureTotalCapacity(tb.arena.allocator(), opts.buf_init);
            try tb.forward.ensureTotalCapacity(tb.arena.allocator(), opts.buf_init);
        }

        st.passes += 1;
        var dctx = .{
            .pg = pg,
            .cur = cur,
            .delta = delta,
            .work = work.items,
            .morsel = opts.morsel,
            .bits = bits,
            .tbufs = tbufs,
        };
        const nmorsels: u32 = @intCast((work.items.len + opts.morsel - 1) / opts.morsel);
        pool.run(
            .{ .ctx = &dctx, .runFn = Ctx.task },
            nmorsels,
        );

        // 轮末合并(主线,barrier 后):light 原样回插当前桶(继续回填循环),
        // forward 按目标桶插入
        for (0..nt) |t| {
            const tb = &tbufs[t];
            st.expired += tb.expired.v;
            st.processed += tb.processed.v;
            while (tb.light.pop()) |e| {
                if (buckets.items.len <= cur) try buckets.append(gpa, .empty);
                try buckets.items[cur].append(gpa, e);
                pending += 1;
            }
            while (tb.forward.pop()) |e| {
                var bi: usize = @intFromFloat(@max(e.d / delta, 0.0));
                if (bi <= cur) bi = cur + 1;
                while (buckets.items.len <= bi) try buckets.append(gpa, .empty);
                try buckets.items[bi].append(gpa, e);
                pending += 1;
            }
        }
    }

    // 位 → f64 输出
    for (0..n) |i| dist[i] = fromBits(bits[i].load(.acquire));
    st.bucket_count = buckets.items.len;
    if (stats_out) |s| s.* = st;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const sp_delta = @import("delta.zig");
const datagen = @import("../datagen.zig");

fn buildRandomGraph(a: std.mem.Allocator, seed: u64) !*Graph.PropertyGraph {
    const raw = try datagen.kronecker(a, 10, 8, seed);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(seed +% 1);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(Graph.PropertyGraph);
    pg.* = try Graph.PropertyGraph.build(a, raw, weights, seed +% 2);
    return pg;
}

test "par-delta:与串行结果完全一致(1/2/4 线程 × 手算图)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = Graph;
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.125, 0.5, 0.125, 0.0, 0.125, 0.25 };
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, &raw, &weights, 1);

    const expect = [_]f64{ 0, 0.125, 0.25, 0.25, 0.375 };

    for ([_]usize{ 1, 2, 4 }) |nt| {
        const pool = try parallel.Pool.init(a, nt);
        defer pool.deinit();
        var dist = [_]f64{ 99, 99, 99, 99, 99 };
        try ssspParallel(a, pool, pg, 0, 0.125, &dist, .{}, null);
        for (0..5) |i| {
            try std.testing.expectApproxEqAbs(expect[i], dist[i], 1e-9);
        }
    }
}

test "par-delta:随机图与串行逐点一致(多线程数)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pg = try buildRandomGraph(a, 61);
    const n = pg.csr.numVertices();
    const d_serial = try a.alloc(f64, n);
    try sp_delta.sssp(a, pg, 0, 0.125, d_serial, null);

    for ([_]usize{ 2, 4 }) |nt| {
        const pool = try parallel.Pool.init(a, nt);
        defer pool.deinit();
        const d_par = try a.alloc(f64, n);
        try ssspParallel(a, pool, pg, 0, 0.125, d_par, .{}, null);
        for (0..n) |i| {
            try std.testing.expectApproxEqAbs(d_serial[i], d_par[i], 1e-9);
        }
    }
}
