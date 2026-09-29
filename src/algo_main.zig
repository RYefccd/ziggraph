//! M4 基准程序:图算法算子
//!
//!   zig build algo -Doptimize=ReleaseFast -- [--scale 20] [--kind kronecker|uniform|both]
//!                                    [--seed 42] [--rounds 5]
//!
//! 对比:
//!   BFS   top-down vs 方向优化(DO):ns / edges_scanned / pull 步数
//!         —— Beamer(2012)的 hub 处理方案亲手量化
//!   Dijkstra K 个随机源:ns/query(与 BF oracle 的正确性在单测)
//!   双向 BFS:visited 比(双向/单向),dist 一致性由单测保障

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

const Graph = zg.graph;

const Config = struct {
    scale: u6 = 20,
    seed: u64 = 42,
    rounds: usize = 5,
    srcs: usize = 8,
    pairs: usize = 32,
    kind: enum { kronecker, uniform, both } = .kronecker,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cfg = parseArgs(args) orelse {
        try out.print("用法: algo-bench [--scale 20] [--seed 42] [--rounds 5] [--srcs 8] [--pairs 32] [--kind kronecker|uniform|both]\n", .{});
        try out.flush();
        return;
    };

    switch (cfg.kind) {
        .kronecker => try runKind(out, io, cfg, "kronecker"),
        .uniform => try runKind(out, io, cfg, "uniform"),
        .both => {
            try runKind(out, io, cfg, "kronecker");
            try runKind(out, io, cfg, "uniform");
        },
    }
    try out.flush();
}

fn parseArgs(args: []const []const u8) ?Config {
    var cfg = Config{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "--scale") and i + 1 < args.len) {
            i += 1;
            cfg.scale = std.fmt.parseInt(u6, args[i], 10) catch return null;
        } else if (eql(a, "--seed") and i + 1 < args.len) {
            i += 1;
            cfg.seed = std.fmt.parseInt(u64, args[i], 10) catch return null;
        } else if (eql(a, "--rounds") and i + 1 < args.len) {
            i += 1;
            cfg.rounds = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--srcs") and i + 1 < args.len) {
            i += 1;
            cfg.srcs = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--pairs") and i + 1 < args.len) {
            i += 1;
            cfg.pairs = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--kind") and i + 1 < args.len) {
            i += 1;
            if (eql(args[i], "kronecker")) {
                cfg.kind = .kronecker;
            } else if (eql(args[i], "uniform")) {
                cfg.kind = .uniform;
            } else if (eql(args[i], "both")) {
                cfg.kind = .both;
            } else return null;
        } else return null;
    }
    if (cfg.rounds == 0 or cfg.rounds > zg.bench.max_rounds) return null;
    return cfg;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn nowNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

fn nsPerUnit(t: zg.bench.Timings, units_per_call: u64) f64 {
    if (units_per_call == 0) return 0;
    const iters: f64 = @floatFromInt(t.iters_per_round);
    const units: f64 = @floatFromInt(units_per_call);
    return @as(f64, @floatFromInt(t.median_ns)) / iters / units;
}

fn runKind(w: anytype, io: Io, cfg: Config, kind: []const u8) !void {
    const galloc = std.heap.smp_allocator;
    const n: usize = @as(usize, 1) << cfg.scale;

    var arena = std.heap.ArenaAllocator.init(galloc);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = if (eql(kind, "kronecker"))
        try zg.datagen.kronecker(a, cfg.scale, 16, cfg.seed)
    else
        try zg.datagen.uniform(a, @intCast(n), 16, cfg.seed);

    var t0 = nowNs(io);
    const csr = try Graph.Csr.build(a, raw);
    const de = try csr.denseEdgeList(a);
    const rev = try Graph.ReverseCsr.build(a, de.dst, de.src, csr.numVertices());
    const build_ns = nowNs(io) - t0;

    const weights = try a.alloc(f64, raw.len);
    var wr = zg.datagen.Splitmix64.init(cfg.seed +% 5);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(Graph.PropertyGraph);
    pg.* = try Graph.PropertyGraph.build(a, raw, weights, cfg.seed +% 6);

    const st_stats = try zg.datagen.degreeStats(a, raw, n);
    try w.print("\n===== {s}: n={d} m={d} max_deg={d}(构建 CSR+rev {d:.2} s)=====\n", .{ kind, csr.numVertices(), csr.numEdges(), st_stats.max_degree, @as(f64, @floatFromInt(build_ns)) / 1e9 });

    var rng = zg.datagen.Splitmix64.init(cfg.seed +% 7);
    const nverts = csr.numVertices();

    // --- BFS:top-down vs DO ---
    try w.print("\n[bfs] 全量遍历(到达整个连通分量)\n", .{});
    try w.print("{s:<30}{s:>12} {s:>14} {s:>10}\n", .{ "variant", "ms/visit", "edges(M)", "pull_steps" });
    var td_med: f64 = 0;
    var td_edges: f64 = 0;
    {
        const Ctx = struct {
            csr: *const Graph.Csr,
            rev: *const Graph.ReverseCsr,
            src: u32,
            mode: zg.algo.bfs.Mode,
            st: zg.algo.bfs.Stats = .{},

            fn step(self: *@This()) void {
                self.st = zg.algo.bfs.bfs(galloc, self.csr, self.rev, self.src, self.mode) catch @panic("bfs");
            }
        };
        const src: u32 = @intCast(rng.next() % nverts);
        var c1 = Ctx{ .csr = &csr, .rev = &rev, .src = src, .mode = .top_down };
        c1.step();
        const t1 = try zg.bench.measure(io, Ctx, &c1, Ctx.step, 2, @min(cfg.rounds, 5));
        var c2 = Ctx{ .csr = &csr, .rev = &rev, .src = src, .mode = .direction_optimizing };
        c2.step();
        const t2 = try zg.bench.measure(io, Ctx, &c2, Ctx.step, 2, @min(cfg.rounds, 5));

        td_med = nsPerUnit(t1, 1) / 1e6;
        td_edges = @floatFromInt(c1.st.edges_scanned);
        const do_med = nsPerUnit(t2, 1) / 1e6;
        const do_edges: f64 = @floatFromInt(c2.st.edges_scanned);
        try w.print("{s:<30}{d:>9.2} ms {d:>11.2}M {d:>7} steps\n", .{ "top-down(push)", td_med, td_edges / 1e6, c1.st.topdown_steps });
        try w.print("{s:<30}{d:>9.2} ms {d:>11.2}M {d:>7} steps(visited {d} vs {d})\n", .{ "direction-optimizing", do_med, do_edges / 1e6, c2.st.bottomup_steps, c2.st.visited, c1.st.visited });
        try w.print("DO 收益: 时间 {d:.2}x, 边扫描 {d:.2}x(1/x 越低越省)\n", .{ td_med / do_med, td_edges / do_edges });
    }

    // --- Dijkstra ---
    try w.print("\n[dijkstra] {d} 个随机源,全图单源最短路\n", .{cfg.srcs});
    {
        const dists = try a.alloc(f64, nverts);
        const Ctx = struct {
            pg: *const Graph.PropertyGraph,
            src: u32,
            dists: []f64,

            fn step(self: *@This()) void {
                zg.algo.sp.dijkstra(galloc, self.pg, self.src, self.dists) catch @panic("dijkstra");
            }
        };
        var total_ns: u64 = 0;
        var run: usize = 0;
        while (run < cfg.srcs) : (run += 1) {
            const src: u32 = @intCast(rng.next() % nverts);
            var c = Ctx{ .pg = pg, .src = src, .dists = dists };
            t0 = nowNs(io);
            c.step();
            total_ns += nowNs(io) - t0;
        }
        try w.print("avg {d:.2} ms/query({d:.1} Mpop/s 量级参考)\n", .{ @as(f64, @floatFromInt(total_ns)) / 1e6 / @as(f64, @floatFromInt(cfg.srcs)), 0.0 });
    }

    // --- M8:向量化松弛实验(gather 墙)---
    try w.print("\n[dijkstra-vec] 同源对照(gather 墙实验)\n", .{});
    {
        const d1 = try a.alloc(f64, nverts);
        const d2 = try a.alloc(f64, nverts);
        var total_scalar: u64 = 0;
        var total_vec: u64 = 0;
        var run: usize = 0;
        while (run < 2) : (run += 1) {
            const src: u32 = @intCast(rng.next() % nverts);
            t0 = nowNs(io);
            try zg.algo.sp.dijkstra(galloc, pg, src, d1);
            total_scalar += nowNs(io) - t0;
            t0 = nowNs(io);
            try zg.algo.sp.dijkstraVec(galloc, pg, src, d2);
            total_vec += nowNs(io) - t0;
            for (0..nverts) |i| {
                if (@abs(d1[i] - d2[i]) > 1e-6) @panic("dijkstraVec 结果不一致");
            }
        }
        try w.print("scalar {d:.0} ms vs vec {d:.0} ms(比值 {d:.2}x;~1.0 = gather 墙实锤)\n", .{ @as(f64, @floatFromInt(total_scalar)) / 2e6, @as(f64, @floatFromInt(total_vec)) / 2e6, @as(f64, @floatFromInt(total_scalar)) / @as(f64, @floatFromInt(total_vec)) });
    }

    // --- M8:双向 Dijkstra ---
    try w.print("\n[dijkstra-bi] {d} 个随机 (src,dst) 对:单向 vs 双向\n", .{cfg.pairs});
    {
        const rw = try zg.algo.sp.ReverseWeighted.build(a, pg);
        const d_full = try a.alloc(f64, nverts);
        var uni_total: u64 = 0;
        var bi_total: u64 = 0;
        var settled_sum: u64 = 0;
        var uni_settled_sum: u64 = 0;
        for (0..cfg.pairs) |_| {
            const s: u32 = @intCast(rng.next() % nverts);
            const t: u32 = @intCast(rng.next() % nverts);
            t0 = nowNs(io);
            try zg.algo.sp.dijkstra(galloc, pg, s, d_full);
            uni_total += nowNs(io) - t0;
            var uni_settled: u64 = 0;
            for (d_full) |x| {
                if (x != std.math.inf(f64)) uni_settled += 1;
            }
            uni_settled_sum += uni_settled;
            t0 = nowNs(io);
            const bi = try zg.algo.sp.bidirectionalDijkstra(galloc, pg, &rw, s, t);
            bi_total += nowNs(io) - t0;
            if (bi.dist != std.math.inf(f64)) {
                // 正确性硬校验:与单向逐对一致
                if (@abs(bi.dist - d_full[t]) > 1e-6) @panic("bi dijkstra 与单向不一致");
                settled_sum += bi.settled_total;
            }
        }
        try w.print("uni avg {d:.2} ms/pair, bi avg {d:.2} ms/pair(比值 {d:.2}x,越大越好)\n", .{
            @as(f64, @floatFromInt(uni_total)) / 1e6 / @as(f64, @floatFromInt(cfg.pairs)),
            @as(f64, @floatFromInt(bi_total)) / 1e6 / @as(f64, @floatFromInt(cfg.pairs)),
            @as(f64, @floatFromInt(uni_total)) / @as(f64, @floatFromInt(bi_total)),
        });
        if (uni_settled_sum > 0) {
            try w.print("settled 树占比(双向/单向)avg {d:.3}\n", .{ @as(f64, @floatFromInt(settled_sum)) / @as(f64, @floatFromInt(uni_settled_sum)) });
        }
    }

    // --- M9.2:delta-stepping Δ 扫描(U 形曲线)---
    try w.print("\n[delta-stepping] 全源 SSSP,Δ 扫描\n", .{});
    {
        // 粗 Δ(1/4、1/2)在 scale 20 会因同桶级联 OOM(109M 条 × 16B = 1.7GB,
        // v1/v2 两版都实测到)——扫描只到 1/8,右半 U 形以数字记录在 ROADMAP
        const deltas = [_]f64{ 1.0 / 64.0, 1.0 / 32.0, 1.0 / 16.0, 1.0 / 8.0 };
        const d_heap = try a.alloc(f64, nverts);
        const d_delta = try a.alloc(f64, nverts);
        const src: u32 = @intCast(rng.next() % nverts);
        // 堆基线(同源)
        t0 = nowNs(io);
        try zg.algo.sp.dijkstra(galloc, pg, src, d_heap);
        const heap_baseline_ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
        try w.print("堆基线:{d:.2} ms/源\n", .{heap_baseline_ms});

        try w.print("{s:>10} {s:>12} {s:>9} {s:>9} {s:>9} {s:>9} {s:>8}\n", .{ "delta", "ms/source", "vs heap", "same-bkt", "forward", "expired", "buckets" });
        for (deltas) |delta| {
            t0 = nowNs(io);
            try zg.algo.delta.sssp(galloc, pg, src, delta, d_delta, null);
            const ns = nowNs(io) - t0;
            // 正确性硬校验
            for (0..nverts) |i| {
                if (@abs(d_heap[i] - d_delta[i]) > 1e-6) @panic("delta-stepping 与堆版不一致");
            }
            var st: zg.algo.delta.Stats = .{};
            try zg.algo.delta.sssp(galloc, pg, src, delta, d_delta, &st);
            const ms = @as(f64, @floatFromInt(ns)) / 1e6;
            try w.print("{d:>10.5} {d:>12.2} {d:>8.2}x {d:>9} {d:>9} {d:>9} {d:>8}\n", .{ delta, ms, heap_baseline_ms / ms, st.same_bucket, st.forward, st.expired, st.bucket_count });
        }
    }

    // --- M9.3:并行 delta-stepping(Δ=1/32 谷底;堆基线见上节)---
    try w.print("\n[delta-par] 并行版(Δ=1/32)\n", .{});
    {
        const pool0 = try zg.exec.parallel.Pool.init(galloc, 1);
        defer pool0.deinit();
        // 串行口径对照(并行版 nt=1)
        t0 = nowNs(io);
        const d_par = try galloc.alloc(f64, nverts);
        try zg.algo.par_delta.ssspParallel(galloc, pool0, pg, 0, 1.0 / 32.0, d_par, .{}, null);
        const serial_ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
        try w.print("par-1T(串行口径) {d:.2} ms/源;正确性", .{serial_ms});
        const heap_ref = try galloc.alloc(f64, nverts);
        try zg.algo.sp.dijkstra(galloc, pg, 0, heap_ref);
        for (0..nverts) |i| {
            if (@abs(heap_ref[i] - d_par[i]) > 1e-6) @panic("par-delta 与堆版不一致");
        }
        try w.print(" OK\n", .{});

        for ([_]usize{ 2, 4, 8 }) |nth| {
            const pool = try zg.exec.parallel.Pool.init(galloc, nth);
            defer pool.deinit();
            t0 = nowNs(io);
            try zg.algo.par_delta.ssspParallel(galloc, pool, pg, 0, 1.0 / 32.0, d_par, .{}, null);
            const ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
            for (0..nverts) |i| {
                if (@abs(heap_ref[i] - d_par[i]) > 1e-6) @panic("par-delta 与堆版不一致");
            }
            try w.print("par-{d}T {d:.2} ms/源(vs 1T {d:.2}x)\n", .{ nth, ms, serial_ms / ms });
        }
    }

    // --- 双向 BFS ---
    try w.print("\n[bibfs] {d} 个随机 (src,dst) 对:visited 比与时间\n", .{cfg.pairs});
    {
        var ratio_sum: f64 = 0;
        var cnt: usize = 0;
        var uni_total_ns: u64 = 0;
        var bi_total_ns: u64 = 0;
        var max_dist: u64 = 0;
        for (0..cfg.pairs) |_| {
            const s: u32 = @intCast(rng.next() % nverts);
            const t: u32 = @intCast(rng.next() % nverts);
            t0 = nowNs(io);
            const uni_v = uniVisited(galloc, &csr, s, t) catch continue;
            uni_total_ns += nowNs(io) - t0;
            t0 = nowNs(io);
            const bi = zg.algo.sp.bidirectionalBfs(galloc, &csr, &rev, s, t) catch continue;
            bi_total_ns += nowNs(io) - t0;
            if (bi.dist != std.math.maxInt(u64) and uni_v.visited > 0) {
                ratio_sum += @as(f64, @floatFromInt(bi.visited_total)) / @as(f64, @floatFromInt(uni_v.visited));
                cnt += 1;
                if (bi.dist > max_dist) max_dist = bi.dist;
            }
        }
        if (cnt > 0) {
            try w.print("visited 比(双向/单向)avg={d:.3}(<{d:.2} = 双向省搜索树;max_dist={d})\n", .{ ratio_sum / @as(f64, @floatFromInt(cnt)), 1.0, max_dist });
        }
        try w.print("时间: uni {d:.2} us/pair, bi {d:.2} us/pair\n", .{
            @as(f64, @floatFromInt(uni_total_ns)) / 1e3 / @as(f64, @floatFromInt(cfg.pairs)),
            @as(f64, @floatFromInt(bi_total_ns)) / 1e3 / @as(f64, @floatFromInt(cfg.pairs)),
        });
    }
}

const UniInfo = struct { visited: u64, found: bool };

fn uniVisited(a: std.mem.Allocator, csr: *const Graph.Csr, src: u32, dst: u32) !UniInfo {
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
                    if (e.dst == dst) return .{ .visited = count, .found = true };
                    next.append(a, e.dst) catch return error.OutOfMemory;
                }
            }
        }
        std.mem.swap(std.ArrayList(u32), &frontier, &next);
        next.clearRetainingCapacity();
    }
    return .{ .visited = count, .found = seen[dst] };
}

test {
    _ = zg;
}
