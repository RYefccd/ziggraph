//! M1 基准程序:量化存储布局的代价
//!
//!   zig build bench -Doptimize=ReleaseFast -- [--scale 20] [--factor 16]
//!                                    [--seed 42] [--srcs 4096] [--kind kronecker|uniform|both]
//!
//! 对比对象(同图、同起点集合):
//!   CSR  1 跳:vid→idx 一次哈希 + offsets 直接寻址 + 8B/边连续扫描
//!   KV   1 跳:12B 前缀二分定位 + 32B/边连续扫描 + dst 大端解码(Nebula key 布局)
//!   CSR  2 跳:逐层展开;含 @prefetch 变体对照
//!   KV   2 跳:每跳二分 —— 展示 KV 布局在多跳上的放大效应
//!   行编解码:comptime RowCodec encode+decode 微基准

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

    try out.print("ziggraph M1 bench | scale={d} factor={d} seed={d} srcs={d} rounds={d}\n", .{ cfg.scale, cfg.factor, cfg.seed, cfg.srcs, cfg.rounds });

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
        \\                    [--srcs 4096] [--rounds 5] [--kind kronecker|uniform|both]
        \\scale=20 → 1M 顶点 / 16.7M 辤缘;内存峰值约 1GB
        \\
    , .{});
}

// ---------------------------------------------------------------------------
// 各基准上下文与步骤函数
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
        ctx.sink +%= if (back.age) |a| @as(u64, @bitCast(a)) else 0;
        ctx.rows_done += 1;
    }
    std.mem.doNotOptimizeAway(ctx.sink);
}

// ---------------------------------------------------------------------------
// 运行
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

    // 边表留在 raw_arena,函数结束时统一释放(arena 不能重复 deinit)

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

    // --- 2 跳(随机采样起点,单 src 工作量上限 1M 边,排除极端超级节点)---
    var sel_rng = zg.datagen.Splitmix64.init(cfg.seed +% 3);
    const hop2_idx = try selectTwoHopSrcs(aux, &csr, 1_000_000, cfg.two_hop_srcs, &sel_rng);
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
