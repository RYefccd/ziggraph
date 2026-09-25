//! M1/M2 基准程序
//!
//!   zig build bench -Doptimize=ReleaseFast -- [选项]
//!     --scale N --factor F --seed S --srcs N --rounds R
//!     --kind kronecker|uniform|both
//!     --exec none|volcano|vec|both     # M2 执行引擎(volcano=v1 行式,vec=v2 向量化)
//!
//! M1:存储布局对比(CSR vs 排序 KV)
//! M2:执行引擎对比(每步与 ref 对齐,失配即 panic);Q3 含 hash/bitmap dedup A/B

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

const Graph = zg.graph;
const RawEdge = Graph.RawEdge;

const Config = struct {
    scale: u6 = 20,
    factor: u32 = 16,
    seed: u64 = 42,
    srcs: usize = 4096,
    two_hop_srcs: usize = 1024,
    rounds: usize = 5,
    kind: enum { kronecker, uniform, both } = .kronecker,
    exec: enum { none, volcano, vec, both, par } = .none,
    /// par 模式线程数(0 = 物理核)
    threads: usize = 0,
    /// vec/par 的批容量(D9;0 = 默认 1024)
    batch: usize = 0,
    /// 存储后端(D11;vec/par 模式可切)
    storage: enum { csr, kv } = .csr,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cfg = parseArgs(args) orelse {
        try printUsage(out);
        try out.flush();
        return;
    };

    try out.print("ziggraph bench | scale={d} factor={d} seed={d} srcs={d} rounds={d}\n", .{ cfg.scale, cfg.factor, cfg.seed, cfg.srcs, cfg.rounds });

    switch (cfg.kind) {
        .kronecker => try runKind(out, io, cfg, "kronecker"),
        .uniform => try runKind(out, io, cfg, "uniform"),
        .both => {
            try runKind(out, io, cfg, "kronecker");
            try runKind(out, io, cfg, "uniform");
        },
    }
    try runRowBench(out, io, cfg);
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
        } else if (eql(a, "--factor") and i + 1 < args.len) {
            i += 1;
            cfg.factor = std.fmt.parseInt(u32, args[i], 10) catch return null;
        } else if (eql(a, "--seed") and i + 1 < args.len) {
            i += 1;
            cfg.seed = std.fmt.parseInt(u64, args[i], 10) catch return null;
        } else if (eql(a, "--srcs") and i + 1 < args.len) {
            i += 1;
            cfg.srcs = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--rounds") and i + 1 < args.len) {
            i += 1;
            cfg.rounds = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--kind") and i + 1 < args.len) {
            i += 1;
            if (eql(args[i], "kronecker")) {
                cfg.kind = .kronecker;
            } else if (eql(args[i], "uniform")) {
                cfg.kind = .uniform;
            } else if (eql(args[i], "both")) {
                cfg.kind = .both;
            } else return null;
        } else if (eql(a, "--exec") and i + 1 < args.len) {
            i += 1;
            if (eql(args[i], "volcano")) {
                cfg.exec = .volcano;
            } else if (eql(args[i], "vec")) {
                cfg.exec = .vec;
            } else if (eql(args[i], "both")) {
                cfg.exec = .both;
            } else if (eql(args[i], "par")) {
                cfg.exec = .par;
            } else if (eql(args[i], "none")) {
                cfg.exec = .none;
            } else return null;
        } else if (eql(a, "--threads") and i + 1 < args.len) {
            i += 1;
            cfg.threads = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--batch") and i + 1 < args.len) {
            i += 1;
            cfg.batch = std.fmt.parseInt(usize, args[i], 10) catch return null;
        } else if (eql(a, "--storage") and i + 1 < args.len) {
            i += 1;
            if (eql(args[i], "csr")) {
                cfg.storage = .csr;
            } else if (eql(args[i], "kv")) {
                cfg.storage = .kv;
            } else return null;
        } else if (eql(a, "--help")) {
            return null;
        } else return null;
    }
    if (cfg.rounds == 0 or cfg.rounds > zg.bench.max_rounds) return null;
    return cfg;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn printUsage(w: anytype) !void {
    try w.print(
        \\用法: ziggraph-bench [--scale 20] [--factor 16] [--seed 42]
        \\                    [--srcs 4096] [--rounds 5]
        \\                    [--kind kronecker|uniform|both]
        \\                    [--exec none|volcano|vec|both]
        \\scale=20 → 1M 顶点 / 16.7M 边;内存峰值约 1GB
        \\
    , .{});
}

// ---------------------------------------------------------------------------
// M1 布局基准:上下文与步骤
// ---------------------------------------------------------------------------

const Csr1Hop = struct {
    csr: *const Graph.Csr,
    srcs: []const u64,
    sink: u64 = 0,
    edges: u64 = 0,
};

fn csr1hopStep(ctx: *Csr1Hop) void {
    ctx.edges = 0;
    for (ctx.srcs) |vid| {
        const nb = ctx.csr.neighborsOfVid(vid);
        for (nb) |e| ctx.sink +%= e.dst +% e.etype;
        ctx.edges += nb.len;
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

const Csr1HopDense = struct {
    csr: *const Graph.Csr,
    idxs: []const u32,
    sink: u64 = 0,
    edges: u64 = 0,
};

fn csr1hopDenseStep(ctx: *Csr1HopDense) void {
    ctx.edges = 0;
    for (ctx.idxs) |idx| {
        const nb = ctx.csr.neighbors(idx);
        for (nb) |e| ctx.sink +%= e.dst;
        ctx.edges += nb.len;
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

const Kv1Hop = struct {
    kv: *const zg.kvstore.SortedEdgeKv,
    srcs: []const u32,
    sink: u64 = 0,
    edges: u64 = 0,
};

fn kv1hopStep(ctx: *Kv1Hop) void {
    ctx.edges = 0;
    for (ctx.srcs) |vid| {
        const r = ctx.kv.scanSrc(vid);
        var i = r.lo;
        while (i < r.hi) : (i += 1) ctx.sink +%= ctx.kv.dstAt(i);
        ctx.edges += r.hi - r.lo;
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

const Csr2Hop = struct {
    csr: *const Graph.Csr,
    idxs: []const u32,
    prefetch: bool,
    sink: u64 = 0,
    edges: u64 = 0,
};

fn csr2hopStep(ctx: *Csr2Hop) void {
    ctx.edges = 0;
    for (ctx.idxs) |idx| {
        const nb1 = ctx.csr.neighbors(idx);
        for (nb1, 0..) |e, i| {
            if (ctx.prefetch and i + 16 < nb1.len) {
                @prefetch(ctx.csr.offsets.ptr + nb1[i + 16].dst, .{ .rw = .read, .cache = .data, .locality = 3 });
            }
            // 真正消费每条 2 跳边(防止优化器把它折叠成 offsets 前缀和)
            const nb2 = ctx.csr.neighbors(e.dst);
            for (nb2) |e2| ctx.sink +%= e2.dst;
            ctx.edges += nb2.len;
        }
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

const Kv2Hop = struct {
    kv: *const zg.kvstore.SortedEdgeKv,
    srcs: []const u32,
    sink: u64 = 0,
    edges: u64 = 0,
};

fn kv2hopStep(ctx: *Kv2Hop) void {
    ctx.edges = 0;
    for (ctx.srcs) |vid| {
        const r1 = ctx.kv.scanSrc(vid);
        var i = r1.lo;
        while (i < r1.hi) : (i += 1) {
            const dst = ctx.kv.dstAt(i);
            const r2 = ctx.kv.scanSrc(dst);
            ctx.sink +%= r2.hi -% r2.lo;
            ctx.edges += r2.hi - r2.lo;
        }
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

const Row = struct {
    id: i64,
    age: ?i64,
    score: f64,
    ts: i64,
    name: []const u8,
};
const RC = zg.rowcodec.RowCodec(Row);

const RowBench = struct {
    rows: []const Row,
    buf: []u8,
    sink: u64 = 0,
    rows_done: u64 = 0,
};

fn rowStep(ctx: *RowBench) void {
    ctx.rows_done = 0;
    for (ctx.rows) |row| {
        const sz = RC.encodedSize(row);
        RC.encode(row, ctx.buf[0..sz]);
        const back = RC.decode(ctx.buf[0..sz]) catch unreachable;
        ctx.sink +%= @as(u64, @bitCast(back.id)) +% @as(u64, @bitCast(back.ts));
        ctx.sink +%= if (back.age) |x| @as(u64, @bitCast(x)) else 0;
        ctx.rows_done += 1;
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

// ---------------------------------------------------------------------------
// runKind:M1 布局基准 + M2 执行基准入口
// ---------------------------------------------------------------------------

fn nowNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

fn runKind(w: anytype, io: Io, cfg: Config, kind: []const u8) !void {
    const galloc = std.heap.smp_allocator;
    const n_universe: usize = @as(usize, 1) << cfg.scale;

    var raw_arena = std.heap.ArenaAllocator.init(galloc);
    defer raw_arena.deinit();
    var csr_arena = std.heap.ArenaAllocator.init(galloc);
    defer csr_arena.deinit();
    var kv_arena = std.heap.ArenaAllocator.init(galloc);
    defer kv_arena.deinit();
    var aux_arena = std.heap.ArenaAllocator.init(galloc);
    defer aux_arena.deinit();

    // --- 生成 ---
    var t0 = nowNs(io);
    const raw: []RawEdge = if (eql(kind, "kronecker"))
        try zg.datagen.kronecker(raw_arena.allocator(), cfg.scale, cfg.factor, cfg.seed)
    else
        try zg.datagen.uniform(raw_arena.allocator(), @intCast(n_universe), cfg.factor, cfg.seed);
    const gen_ns = nowNs(io) - t0;

    const st = try zg.datagen.degreeStats(aux_arena.allocator(), raw, n_universe);
    try w.print("\n===== {s}: n={d}(2^{d}) m={d} avg_deg={d:.1} max_deg={d} top0.1%_share={d:.1}% =====\n", .{ kind, n_universe, cfg.scale, raw.len, st.avg_degree, st.max_degree, st.top01_share * 100 });
    try w.print("[gen ] {d:>9.2} s({d:.0} ns/edge)\n", .{ @as(f64, @floatFromInt(gen_ns)) / 1e9, @as(f64, @floatFromInt(gen_ns)) / @as(f64, @floatFromInt(raw.len)) });

    // --- CSR 构建 ---
    t0 = nowNs(io);
    const csr = try Graph.Csr.build(csr_arena.allocator(), raw);
    const csr_build_ns = nowNs(io) - t0;
    try w.print("[CSR ] {d:>9.2} s build(vids={d}, {d:.0} ns/edge, 8B/edge + 8B/vertex)\n", .{ @as(f64, @floatFromInt(csr_build_ns)) / 1e9, csr.numVertices(), @as(f64, @floatFromInt(csr_build_ns)) / @as(f64, @floatFromInt(csr.numEdges())) });

    // --- 排序 KV 构建(含排序)---
    t0 = nowNs(io);
    const kv = try zg.kvstore.SortedEdgeKv.build(kv_arena.allocator(), raw);
    const kv_build_ns = nowNs(io) - t0;
    try w.print("[KV  ] {d:>9.2} s build+sort({d:.0} ns/edge, 32B/edge)\n", .{ @as(f64, @floatFromInt(kv_build_ns)) / 1e9, @as(f64, @floatFromInt(kv_build_ns)) / @as(f64, @floatFromInt(kv.numEdges())) });

    // --- 起点采样 ---
    const aux = aux_arena.allocator();
    var rng = zg.datagen.Splitmix64.init(cfg.seed +% 1);
    const srcs_vids = try aux.alloc(u64, cfg.srcs);
    const dense_idxs = try aux.alloc(u32, cfg.srcs);
    for (0..cfg.srcs) |i| {
        const idx: u32 = @intCast(rng.next() % csr.numVertices());
        dense_idxs[i] = idx;
        srcs_vids[i] = csr.vids[idx];
    }
    const kv_srcs = try aux.alloc(u32, cfg.srcs);
    for (srcs_vids, kv_srcs) |v, *k| k.* = @intCast(v & 0xFFFFFFFF);

    // --- 1 跳 ---
    try zg.bench.printHeader(w, "edge");
    var c_csr = Csr1Hop{ .csr = &csr, .srcs = srcs_vids };
    csr1hopStep(&c_csr);
    const t = try zg.bench.measure(io, Csr1Hop, &c_csr, csr1hopStep, 30, cfg.rounds);
    try zg.bench.printLine(w, "CSR 1-hop(哈希定位+扫描)", t, c_csr.edges, "edge");

    var c_dense = Csr1HopDense{ .csr = &csr, .idxs = dense_idxs };
    csr1hopDenseStep(&c_dense);
    const td = try zg.bench.measure(io, Csr1HopDense, &c_dense, csr1hopDenseStep, 30, cfg.rounds);
    try zg.bench.printLine(w, "CSR 1-hop(稠密索引直达)", td, c_dense.edges, "edge");

    var c_kv = Kv1Hop{ .kv = &kv, .srcs = kv_srcs };
    kv1hopStep(&c_kv);
    const tk = try zg.bench.measure(io, Kv1Hop, &c_kv, kv1hopStep, 10, cfg.rounds);
    try zg.bench.printLine(w, "KV  1-hop(二分定位+扫描)", tk, c_kv.edges, "edge");

    // --- 2 跳(随机采样起点,单 src 工作量上限 1M 边;同批起点反复访问=热缓存口径)---
    const hop2_idx = try selectTwoHopSrcs(aux, &csr, 1_000_000, cfg.two_hop_srcs, &rng);
    const hop2_vid = try aux.alloc(u32, hop2_idx.len);
    for (hop2_idx, hop2_vid) |idx, *v| v.* = @intCast(csr.vids[idx] & 0xFFFFFFFF);
    try w.print("[2hop] {d} 个随机起点(单 src 工作量上限 1M 边;同批起点反复访问=热缓存口径)\n", .{hop2_idx.len});

    var c2 = Csr2Hop{ .csr = &csr, .idxs = hop2_idx, .prefetch = false };
    csr2hopStep(&c2);
    const t2 = try zg.bench.measure(io, Csr2Hop, &c2, csr2hopStep, 10, cfg.rounds);
    try zg.bench.printLine(w, "CSR 2-hop", t2, c2.edges, "edge");

    var c2p = Csr2Hop{ .csr = &csr, .idxs = hop2_idx, .prefetch = true };
    csr2hopStep(&c2p);
    const t2p = try zg.bench.measure(io, Csr2Hop, &c2p, csr2hopStep, 10, cfg.rounds);
    try zg.bench.printLine(w, "CSR 2-hop(@prefetch offsets)", t2p, c2p.edges, "edge");

    var c2k = Kv2Hop{ .kv = &kv, .srcs = hop2_vid };
    kv2hopStep(&c2k);
    const t2k = try zg.bench.measure(io, Kv2Hop, &c2k, kv2hopStep, 3, @min(cfg.rounds, 3));
    try zg.bench.printLine(w, "KV  2-hop(每跳二分)", t2k, c2k.edges, "edge");

    if (cfg.exec != .none) try runExecBench(w, io, cfg, &csr, raw, kind, aux);
}

// ---------------------------------------------------------------------------
// M2 执行基准
// ---------------------------------------------------------------------------

fn runExecBench(w: anytype, io: Io, cfg: Config, csr: *const Graph.Csr, raw: []const RawEdge, kind: []const u8, aux: std.mem.Allocator) !void {
    const galloc = std.heap.smp_allocator;
    var ex_arena = std.heap.ArenaAllocator.init(galloc);
    defer ex_arena.deinit();
    const a = ex_arena.allocator();

    // 边权重(输入序)→ 属性图(D4:拓扑/属性分离)
    const weights = try a.alloc(f64, raw.len);
    var wr = zg.datagen.Splitmix64.init(cfg.seed +% 7);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try a.create(zg.graph.PropertyGraph);
    pg.* = try zg.graph.PropertyGraph.build(a, raw, weights, cfg.seed +% 8);

    // 存储后端(D11):CSR 直接用;KV 构建边 KV + vertex KV。
    // vertex KV 收录全部出现过的顶点,age 逐位取自 pg(两后端语义完全一致,
    // expect 共用,可交叉验证)
    var st: zg.exec.Storage = undefined;
    switch (cfg.storage) {
        .csr => st = zg.exec.Storage.fromPropertyGraph(pg),
        .kv => {
            const kvw = try a.create(zg.kvstore.SortedEdgeKvWeighted);
            kvw.* = try zg.kvstore.SortedEdgeKvWeighted.build(a, raw, weights);
            const vkv = try a.create(zg.kvstore.SortedVertexKv);
            const recs = try a.alloc(zg.kvstore.SortedVertexKv.Rec, pg.csr.numVertices());
            for (pg.csr.vids, pg.vertex_age, recs) |vid, age, *r| r.* = .{ .vid = vid, .age = age };
            vkv.* = try zg.kvstore.SortedVertexKv.build(a, recs);
            const kvs = try a.create(zg.exec.KvStorage);
            kvs.* = .{ .kv = kvw, .universe = pg.csr.numVertices(), .ages = &.{}, .vertex_kv = vkv };
            st = kvs.storage();
        },
    }

    // 起点集:Q2 随机(有出边);Q3/Q4 工作量受限采样(D10)
    var srng = zg.datagen.Splitmix64.init(cfg.seed +% 9);
    const q2_idx = try aux.alloc(u32, 1024);
    const q2_seeds = try aux.alloc(u32, 1024);
    {
        var got: usize = 0;
        while (got < q2_idx.len) {
            const idx: u32 = @intCast(srng.next() % csr.numVertices());
            if (csr.degree(idx) > 0) {
                q2_idx[got] = idx;
                q2_seeds[got] = @intCast(csr.vids[idx]);
                got += 1;
            }
        }
    }
    var r3 = zg.datagen.Splitmix64.init(cfg.seed +% 10);
    const idx3 = try selectTwoHopSrcs(aux, csr, 1_000_000, 256, &r3);
    const q3_seeds = try aux.alloc(u32, idx3.len);
    for (idx3, q3_seeds) |i, *s| s.* = @intCast(csr.vids[i]);
    var r4 = zg.datagen.Splitmix64.init(cfg.seed +% 11);
    // Q4 是行式模型的"本质局限"展品:每条路径物化一行(32B),scale 20 的
    // hub(69k 度)× 大工作量会需要几十 GB——口径压小,量级仍够对照
    const idx4 = try selectTwoHopSrcs(aux, csr, 5_000, 4, &r4);
    const q4_seeds = try aux.alloc(u32, idx4.len);
    for (idx4, q4_seeds) |i, *s| s.* = @intCast(csr.vids[i]);

    const expect = try zg.exec.ref.runAll(a, st, .{
        .q2_seeds = q2_seeds,
        .q3_seeds = q3_seeds,
        .q4_seeds = q4_seeds,
    });

    // 单位口径:Q1=顶点数;Q2=Σdeg(seeds);Q3=hop2 行数;Q4=路径数
    const u_q1: u64 = @intCast(st.numVertices());
    const u_q2 = hop1Edges(csr, q2_idx);
    const u_q3 = hop2Edges(csr, idx3);
    const u_q4 = expect.q4_paths;

    var qa = zg.query.QueryArena.init(galloc);
    defer qa.deinit();

    var v1med: [4]f64 = .{ 0, 0, 0, 0 };
    if (cfg.exec == .volcano or cfg.exec == .both) {
        try runVolcanoBench(w, io, cfg, st, q2_seeds, q3_seeds, q4_seeds, expect, &qa, &v1med, u_q1, u_q2, u_q3, u_q4, a, raw, kind);
    }
    if (cfg.exec == .vec or cfg.exec == .both) {
        try runVecBench(w, io, cfg, st, q2_seeds, q3_seeds, q4_seeds, expect, &qa, v1med, u_q1, u_q2, u_q3, u_q4, kind);
    }
    if (cfg.exec == .par) {
        try runParBench(w, io, cfg, st, csr, aux, q2_seeds, q3_seeds, expect, u_q1, u_q2, u_q3, kind);
    }

    try w.print("results: Q1={d} Q2={d}/{d:.3} Q3={d} Q4={d}  (all engines == ref)\n", .{ expect.q1_count, expect.q2_count, expect.q2_sum, expect.q3_distinct, expect.q4_paths });
}

fn runVolcanoBench(
    w: anytype,
    io: Io,
    cfg: Config,
    st: zg.exec.Storage,
    q2_seeds: []const u32,
    q3_seeds: []const u32,
    q4_seeds: []const u32,
    expect: zg.exec.ref.Result,
    qa: *zg.query.QueryArena,
    v1med: *[4]f64,
    u_q1: u64,
    u_q2: u64,
    u_q3: u64,
    u_q4: u64,
    aux_a: std.mem.Allocator,
    raw: []const RawEdge,
    kind: []const u8,
) !void {
    const Ctx = struct {
        qa: *zg.query.QueryArena,
        st: zg.exec.Storage,
        which: u8,
        q2_seeds: []const u32,
        q4_seeds: []const u32,
        expect: zg.exec.ref.Result,
        aux_a: std.mem.Allocator = undefined,
        raw: []const RawEdge = undefined,

        fn step(self: *@This()) void {
            self.qa.reset();
            const al = self.qa.allocator();
            switch (self.which) {
                1 => {
                    const c = zg.exec.volcano.q1(al, self.st, 50) catch @panic("q1");
                    if (c != self.expect.q1_count) @panic("Q1 与 ref 不一致");
                },
                2 => {
                    const r = zg.exec.volcano.q2(al, self.st, self.q2_seeds, 0.5) catch @panic("q2");
                    if (r.count != self.expect.q2_count or r.sum != self.expect.q2_sum) @panic("Q2 与 ref 不一致");
                },
                3 => {
                    const c = zg.exec.volcano.q3(al, self.st, self.q2_seeds) catch @panic("q3");
                    if (c != self.expect.q3_distinct) {
                        const truth = q3Naive(self.aux_a, self.raw, self.q2_seeds) catch 0;
                        std.debug.print("Q3 mismatch: volcano={d} ref={d} naive_truth={d} seeds={d}\n", .{ c, self.expect.q3_distinct, truth, self.q2_seeds.len });
                        @panic("Q3 与 ref 不一致");
                    }
                },
                else => {
                    const c = zg.exec.volcano.q4(al, self.st, self.q4_seeds) catch @panic("q4");
                    if (c != self.expect.q4_paths) {
                        const truth = q4Naive(self.aux_a, self.raw, self.q4_seeds) catch 0;
                        std.debug.print("Q4 mismatch: volcano={d} ref={d} naive_truth={d} seeds={d}\n", .{ c, self.expect.q4_paths, truth, self.q4_seeds.len });
                        @panic("Q4 与 ref 不一致");
                    }
                },
            }
        }
    };

    try w.print("\n[exec {s}] v1 volcano 行式(CSR 后端)——每步与 ref 对齐,失配即 panic\n", .{kind});
    try zg.bench.printHeader(w, "row");

    var c1 = Ctx{ .qa = qa, .st = st, .which = 1, .q2_seeds = q2_seeds, .q4_seeds = q4_seeds, .expect = expect };
    c1.step();
    const t1 = try zg.bench.measure(io, Ctx, &c1, Ctx.step, 10, cfg.rounds);
    try zg.bench.printLine(w, "Q1 volcano(扫顶点+过滤)", t1, u_q1, "row");

    var c2 = Ctx{ .qa = qa, .st = st, .which = 2, .q2_seeds = q2_seeds, .q4_seeds = q4_seeds, .expect = expect };
    c2.step();
    const t2 = try zg.bench.measure(io, Ctx, &c2, Ctx.step, 10, cfg.rounds);
    try zg.bench.printLine(w, "Q2 volcano(1跳+过滤+聚合)", t2, u_q2, "row");

    var c3 = Ctx{ .qa = qa, .st = st, .which = 3, .q2_seeds = q3_seeds, .q4_seeds = q4_seeds, .expect = expect, .aux_a = aux_a, .raw = raw };
    c3.step();
    const t3 = try zg.bench.measure(io, Ctx, &c3, Ctx.step, 5, cfg.rounds);
    try zg.bench.printLine(w, "Q3 volcano(2跳+dedup)", t3, u_q3, "row");

    var c4 = Ctx{ .qa = qa, .st = st, .which = 4, .q2_seeds = q3_seeds, .q4_seeds = q4_seeds, .expect = expect, .aux_a = aux_a, .raw = raw };
    c4.step();
    const t4 = try zg.bench.measure(io, Ctx, &c4, Ctx.step, 3, @min(cfg.rounds, 3));
    try zg.bench.printLine(w, "Q4 volcano(3跳+计数)", t4, u_q4, "row");

    v1med[0] = nsPerUnit(t1, u_q1);
    v1med[1] = nsPerUnit(t2, u_q2);
    v1med[2] = nsPerUnit(t3, u_q3);
    v1med[3] = nsPerUnit(t4, u_q4);
}

/// M2.3:并行基准 —— 各线程数跑 parallel.q1–q4(与 ref 硬对齐),Q4 用大口径。
/// 输出 ns/row 与相对 1 线程的加速比;Q3 额外测 atomic 合并对照(最大线程数时)
fn runParBench(
    w: anytype,
    io: Io,
    cfg: Config,
    st: zg.exec.Storage,
    csr: *const Graph.Csr,
    aux: std.mem.Allocator,
    q2_seeds: []const u32,
    q3_seeds: []const u32,
    expect: zg.exec.ref.Result,
    u_q1: u64,
    u_q2: u64,
    u_q3: u64,
    kind: []const u8,
) !void {
    const galloc = std.heap.smp_allocator;
    if (cfg.storage == .kv) {
        // par 的 Q3 bitmap dedup 依赖 CSR 稠密索引域;KV 稀疏 vid 不支持(D7)
        try w.print("\n[exec {s}] par 模式不支持 --storage kv(Q3 bitmap 依赖稠密索引;KV 实验聚焦 --exec vec 的 Q1 跨后端)\n", .{kind});
        return;
    }
    const ncpu = std.Thread.getCpuCount() catch 4;

    // Q4 大口径种子(32 个 × 200K 工作量上限;并行/vec 只计数,无 OOM 风险)
    var r4 = zg.datagen.Splitmix64.init(cfg.seed +% 11);
    const idx4p = try selectTwoHopSrcs(aux, csr, 200_000, 32, &r4);
    const q4p_seeds = try aux.alloc(u32, idx4p.len);
    for (idx4p, q4p_seeds) |i, *s| s.* = @intCast(csr.vids[i]);

    // Q4 的期望值(大口径,oracle 重算;其余用同 expect)
    var ar = std.heap.ArenaAllocator.init(galloc);
    defer ar.deinit();
    const expect_par = try zg.exec.ref.runAll(ar.allocator(), st, .{
        .q2_seeds = q4p_seeds,
        .q3_seeds = q4p_seeds,
        .q4_seeds = q4p_seeds,
    });
    const u_q4p = expect_par.q4_paths;

    const cap = if (cfg.batch > 0) cfg.batch else zg.exec.batch.default_batch_size;
    try w.print("\n[exec {s}] v3 morsel 并行(每步与 ref 硬对齐,失配即 panic;ncpu={d} cap={d} backend={s})\n", .{ kind, ncpu, cap, @tagName(cfg.storage) });
    try zg.bench.printHeader(w, "row");

    var base_ns = [4]f64{ 0, 0, 0, 0 };

    var thread_set: [4]usize = .{ 1, 2, 4, @min(8, ncpu) };
    var thread_count: usize = 4;
    if (cfg.threads > 0) {
        thread_set[0] = cfg.threads;
        thread_count = 1;
    }

    for (thread_set[0..thread_count]) |nt| {
        // Pool + Executor(常驻管线)每线程数构建一次;measure 只跑查询
        const pool = try zg.exec.parallel.Pool.init(galloc, nt);
        defer pool.deinit();
        const ex = try zg.exec.parallel.Executor.init(pool, st, galloc, q2_seeds, q3_seeds, q4p_seeds, cap);
        defer ex.deinit();

        const Ctx = struct {
            ex: *zg.exec.parallel.Executor,
            expect: zg.exec.ref.Result,
            expect_q4: u64,

            fn stepQ1(self: *@This()) void {
                const c = self.ex.q1(50, 64_000) catch @panic("pq1");
                if (c != self.expect.q1_count) @panic("par Q1 与 ref 不一致");
            }
            fn stepQ2(self: *@This()) void {
                const r = self.ex.q2(2_048) catch @panic("pq2");
                if (r.count != self.expect.q2_count) @panic("par Q2 与 ref 不一致");
            }
            fn stepQ3(self: *@This()) void {
                const c = self.ex.q3(.or_merge, 64_000) catch @panic("pq3");
                if (c != self.expect.q3_distinct) @panic("par Q3(or_merge) 与 ref 不一致");
            }
            fn stepQ4(self: *@This()) void {
                const c = self.ex.q4(1_000_000) catch @panic("pq4");
                if (c != self.expect_q4) @panic("par Q4 与 ref 不一致");
            }
        };

        var ctx = Ctx{ .ex = ex, .expect = expect, .expect_q4 = expect_par.q4_paths };

        const t1 = try zg.bench.measure(io, Ctx, &ctx, Ctx.stepQ1, 5, cfg.rounds);
        const t2 = try zg.bench.measure(io, Ctx, &ctx, Ctx.stepQ2, 10, cfg.rounds);
        const t3 = try zg.bench.measure(io, Ctx, &ctx, Ctx.stepQ3, 10, cfg.rounds);
        const t4 = try zg.bench.measure(io, Ctx, &ctx, Ctx.stepQ4, 3, @min(cfg.rounds, 3));

        var label_buf: [32]u8 = undefined;
        var name_buf: [48]u8 = undefined;
        const nt_str = std.fmt.bufPrint(&label_buf, "{d}T", .{nt}) catch "nT";
        try zg.bench.printLine(w, std.fmt.bufPrint(&name_buf, "Q1 par({s}) morsel", .{nt_str}) catch "Q1 par", t1, u_q1, "row");
        try zg.bench.printLine(w, std.fmt.bufPrint(&name_buf, "Q2 par({s})", .{nt_str}) catch "Q2 par", t2, u_q2, "row");
        try zg.bench.printLine(w, std.fmt.bufPrint(&name_buf, "Q3 par({s}) bitmap OR", .{nt_str}) catch "Q3 par", t3, u_q3, "row");
        try zg.bench.printLine(w, std.fmt.bufPrint(&name_buf, "Q4 par({s}) 大口径", .{nt_str}) catch "Q4 par", t4, u_q4p, "row");

        const ns1 = nsPerUnit(t1, u_q1);
        const ns2 = nsPerUnit(t2, u_q2);
        const ns3 = nsPerUnit(t3, u_q3);
        const ns4 = nsPerUnit(t4, u_q4p);
        if (nt == 1) {
            base_ns = .{ ns1, ns2, ns3, ns4 };
        } else if (base_ns[0] > 0) {
            try w.print("加速比 {d}T vs 1T: Q1={d:.1}x Q2={d:.1}x Q3={d:.1}x Q4={d:.1}x\n", .{
                nt, base_ns[0] / ns1, base_ns[1] / ns2, base_ns[2] / ns3, base_ns[3] / ns4,
            });
        }
    }
    // atomic 合并对照(最大线程数)
    if (cfg.threads == 0) {
        const pool = try zg.exec.parallel.Pool.init(galloc, thread_set[thread_count - 1]);
        defer pool.deinit();
        const ex = try zg.exec.parallel.Executor.init(pool, st, galloc, q3_seeds, q3_seeds, q3_seeds, cap);
        defer ex.deinit();
        const CtxA = struct {
            ex: *zg.exec.parallel.Executor,
            expect: zg.exec.ref.Result,
            fn step(self: *@This()) void {
                const c = self.ex.q3(.atomic, 64_000) catch @panic("pq3a");
                if (c != self.expect.q3_distinct) @panic("par Q3(atomic) 与 ref 不一致");
            }
        };
        var ctxa = CtxA{ .ex = ex, .expect = expect };
        ctxa.step();
        const ta = try zg.bench.measure(io, CtxA, &ctxa, CtxA.step, 10, cfg.rounds);
        try zg.bench.printLine(w, "Q3 par(共享 fetchOr 对照)", ta, u_q3, "row");
    }
}

fn nsPerUnit(t: zg.bench.Timings, units_per_call: u64) f64 {
    if (units_per_call == 0) return 0;
    const iters: f64 = @floatFromInt(t.iters_per_round);
    const units: f64 = @floatFromInt(units_per_call);
    return @as(f64, @floatFromInt(t.median_ns)) / iters / units;
}

fn runVecBench(
    w: anytype,
    io: Io,
    cfg: Config,
    st: zg.exec.Storage,
    q2_seeds: []const u32,
    q3_seeds: []const u32,
    q4_seeds: []const u32,
    expect: zg.exec.ref.Result,
    qa: *zg.query.QueryArena,
    v1med: [4]f64,
    u_q1: u64,
    u_q2: u64,
    u_q3: u64,
    u_q4: u64,
    kind: []const u8,
) !void {
    const cap = if (cfg.batch > 0) cfg.batch else zg.exec.batch.default_batch_size;
    // KV 后端的 dst 是原始 vid(稀疏域),bitmap dedup 会越界——
    // D7 定案的活例:"稠密 id 域首选位图;稀疏域仍需哈希"
    const is_kv = cfg.storage == .kv;

    const Ctx = struct {
        qa: *zg.query.QueryArena,
        st: zg.exec.Storage,
        which: u8, // 1/2/3/4;5 = Q3 bitmap dedup
        q2_seeds: []const u32,
        q4_seeds: []const u32,
        expect: zg.exec.ref.Result,
        cap: usize,

        fn step(self: *@This()) void {
            self.qa.reset();
            const al = self.qa.allocator();
            switch (self.which) {
                1 => {
                    const c = zg.exec.vec.q1(al, self.st, 50, self.cap) catch @panic("vq1");
                    if (c != self.expect.q1_count) @panic("vec Q1 与 ref 不一致");
                },
                2 => {
                    const r = zg.exec.vec.q2(al, self.st, self.q2_seeds, 0.5, self.cap) catch @panic("vq2");
                    if (r.count != self.expect.q2_count or r.sum != self.expect.q2_sum) @panic("vec Q2 与 ref 不一致");
                },
                3 => {
                    const c = zg.exec.vec.q3(al, self.st, self.q2_seeds, .hash, self.cap) catch @panic("vq3");
                    if (c != self.expect.q3_distinct) @panic("vec Q3(hash) 与 ref 不一致");
                },
                5 => {
                    const c = zg.exec.vec.q3(al, self.st, self.q2_seeds, .bitmap, self.cap) catch @panic("vq3b");
                    if (c != self.expect.q3_distinct) @panic("vec Q3(bitmap) 与 ref 不一致");
                },
                else => {
                    const c = zg.exec.vec.q4(al, self.st, self.q4_seeds, self.cap) catch @panic("vq4");
                    if (c != self.expect.q4_paths) @panic("vec Q4 与 ref 不一致");
                },
            }
        }
    };

    try w.print("\n[exec {s}] v2 vec 向量化(cap={d} backend={s})——每步与 ref 对齐,失配即 panic\n", .{ kind, cap, @tagName(cfg.storage) });
    try zg.bench.printHeader(w, "row");

    var med: [4]f64 = .{ 0, 0, 0, 0 };

    var c1 = Ctx{ .qa = qa, .st = st, .which = 1, .q2_seeds = q2_seeds, .q4_seeds = q4_seeds, .expect = expect, .cap = cap };
    c1.step();
    const t1 = try zg.bench.measure(io, Ctx, &c1, Ctx.step, 20, cfg.rounds);
    try zg.bench.printLine(w, "Q1 vec(扫顶点+过滤)", t1, u_q1, "row");
    med[0] = nsPerUnit(t1, u_q1);

    var c2 = Ctx{ .qa = qa, .st = st, .which = 2, .q2_seeds = q2_seeds, .q4_seeds = q4_seeds, .expect = expect, .cap = cap };
    c2.step();
    const t2 = try zg.bench.measure(io, Ctx, &c2, Ctx.step, 20, cfg.rounds);
    try zg.bench.printLine(w, "Q2 vec(1跳+过滤+聚合)", t2, u_q2, "row");
    med[1] = nsPerUnit(t2, u_q2);

    var c3 = Ctx{ .qa = qa, .st = st, .which = 3, .q2_seeds = q3_seeds, .q4_seeds = q4_seeds, .expect = expect, .cap = cap };
    c3.step();
    const t3 = try zg.bench.measure(io, Ctx, &c3, Ctx.step, 10, cfg.rounds);
    try zg.bench.printLine(w, "Q3 vec(2跳+dedup=hash)", t3, u_q3, "row");
    med[2] = nsPerUnit(t3, u_q3);

    var med3b: f64 = 0;
    if (!is_kv) {
        var c3b = Ctx{ .qa = qa, .st = st, .which = 5, .q2_seeds = q3_seeds, .q4_seeds = q4_seeds, .expect = expect, .cap = cap };
        c3b.step();
        const t3b = try zg.bench.measure(io, Ctx, &c3b, Ctx.step, 10, cfg.rounds);
        try zg.bench.printLine(w, "Q3 vec(2跳+dedup=bitmap)", t3b, u_q3, "row");
        med3b = nsPerUnit(t3b, u_q3);
    } else {
        try w.print("Q3 vec(2跳+dedup=bitmap)  skipped(KV 稀疏 vid 域,见 D7)\n", .{});
    }

    var c4 = Ctx{ .qa = qa, .st = st, .which = 4, .q2_seeds = q3_seeds, .q4_seeds = q4_seeds, .expect = expect, .cap = cap };
    c4.step();
    const t4 = try zg.bench.measure(io, Ctx, &c4, Ctx.step, 5, cfg.rounds);
    try zg.bench.printLine(w, "Q4 vec(3跳+计数)", t4, u_q4, "row");
    med[3] = nsPerUnit(t4, u_q4);

    // dedup A/B(D7)
    if (med[2] > 0 and med3b > 0) {
        try w.print("dedup A/B: hash={d:.2} bitmap={d:.2} ns/row(bitmap/hash={d:.2}x)\n", .{ med[2], med3b, med3b / med[2] });
    }
    // v1/v2 加速比(both 模式)
    if (v1med[0] > 0) {
        try w.print("v2/v1 加速比: Q1={d:.1}x Q2={d:.1}x Q3(hash)={d:.1}x Q4={d:.1}x\n", .{
            v1med[0] / med[0],
            v1med[1] / med[1],
            v1med[2] / med[2],
            v1med[3] / med[3],
        });
    }
}

// ---------------------------------------------------------------------------
// 辅助
// ---------------------------------------------------------------------------

/// 第三方真值:直接扫原始边表(诊断用)
fn q3Naive(a: std.mem.Allocator, raw: []const RawEdge, seeds: []const u32) !u64 {
    const VidIdx = zg.graph.VidIndex;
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

fn q4Naive(a: std.mem.Allocator, raw: []const RawEdge, seeds: []const u32) !u64 {
    var paths: u64 = 0;
    for (seeds) |vid| {
        var f1: std.ArrayList(u32) = .empty;
        defer f1.deinit(a);
        for (raw) |e| {
            if (e.src == vid) try f1.append(a, e.dst);
        }
        var f2: std.ArrayList(u32) = .empty;
        defer f2.deinit(a);
        for (f1.items) |v1| {
            for (raw) |e| {
                if (e.src == v1) try f2.append(a, e.dst);
            }
        }
        for (f2.items) |v2| {
            for (raw) |e| {
                if (e.src == v2) paths += 1;
            }
        }
    }
    return paths;
}

fn hop1Edges(csr: *const Graph.Csr, idxs: []const u32) u64 {
    var t: u64 = 0;
    for (idxs) |i| t += csr.degree(i);
    return t;
}

fn hop2Edges(csr: *const Graph.Csr, idxs: []const u32) u64 {
    var t: u64 = 0;
    for (idxs) |i| {
        for (csr.neighbors(i)) |e| t += csr.degree(e.dst);
    }
    return t;
}

/// 2 跳工作量 = Σ deg(邻居)。随机采样,收工作量在 (0, cap] 的 want 个稠密索引
fn selectTwoHopSrcs(a: std.mem.Allocator, csr: *const Graph.Csr, cap: u64, want: usize, rng: *zg.datagen.Splitmix64) ![]u32 {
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

fn runRowBench(w: anytype, io: Io, cfg: Config) !void {
    const galloc = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(galloc);
    defer arena.deinit();
    const a = arena.allocator();

    const n_rows: usize = 100_000;
    const rows = try a.alloc(Row, n_rows);
    const name_buf = try a.alloc(u8, n_rows * 12);
    var rng = zg.datagen.Splitmix64.init(cfg.seed +% 2);
    for (rows, 0..) |*r, i| {
        const nm = name_buf[i * 12 ..][0..12];
        _ = std.fmt.bufPrint(nm, "user{d:0>8}", .{i}) catch unreachable;
        r.* = .{
            .id = @intCast(i),
            .age = if (rng.next() % 4 == 0) null else @intCast(20 + rng.next() % 60),
            .score = @floatFromInt(rng.next() % 1000),
            .ts = @intCast(rng.next() >> 4),
            .name = nm,
        };
    }

    var ctx = RowBench{ .rows = rows, .buf = try a.alloc(u8, 256) };
    rowStep(&ctx);
    try zg.bench.printHeader(w, "row");
    const t = try zg.bench.measure(io, RowBench, &ctx, rowStep, 5, cfg.rounds);
    try zg.bench.printLine(w, "comptime RowCodec enc+dec", t, ctx.rows_done, "row");
}

test {
    _ = zg;
}
