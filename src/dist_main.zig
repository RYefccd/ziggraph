//! M7 基准:分片 × 跳数 × 执行形态 的交叉矩阵
//!
//!   zig build dist -Doptimize=ReleaseFast -- [--scale 20] [--kinds kronecker|uniform|both]
//!
//! 对照结论预期(即 Nebula GetNeighbors 下推的存在理由):
//!   SG(拉边):跨分片传输随跳数爆炸;PD(下推):RPC/传输恒定

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

const dist = zg.dist;
const Config = struct {
    scale: u6 = 20,
    seed: u64 = 42,
    seeds_n: usize = 256,
    hops: u32 = 3,
    kind: enum { kronecker, uniform, both } = .kronecker,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var cfg = Config{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--scale") and i + 1 < args.len) {
            i += 1;
            cfg.scale = std.fmt.parseInt(u6, args[i], 10) catch cfg.scale;
        } else if (std.mem.eql(u8, args[i], "--seeds") and i + 1 < args.len) {
            i += 1;
            cfg.seeds_n = std.fmt.parseInt(usize, args[i], 10) catch cfg.seeds_n;
        } else if (std.mem.eql(u8, args[i], "--hops") and i + 1 < args.len) {
            i += 1;
            cfg.hops = std.fmt.parseInt(u32, args[i], 10) catch cfg.hops;
        } else if (std.mem.eql(u8, args[i], "--kind") and i + 1 < args.len) {
            i += 1;
            cfg.kind = if (std.mem.eql(u8, args[i], "uniform")) .uniform else if (std.mem.eql(u8, args[i], "both")) .both else .kronecker;
        }
    }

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

fn nowNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

fn runKind(w: anytype, io: Io, cfg: Config, kind: []const u8) !void {
    const galloc = std.heap.smp_allocator;
    const n: usize = @as(usize, 1) << cfg.scale;

    var arena = std.heap.ArenaAllocator.init(galloc);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = if (std.mem.eql(u8, kind, "uniform"))
        try zg.datagen.uniform(a, @intCast(n), 16, cfg.seed)
    else
        try zg.datagen.kronecker(a, cfg.scale, 16, cfg.seed);

    const st = try zg.datagen.degreeStats(a, raw, n);
    try w.print("\n===== {s}: n={d} m={d} max_deg={d} | hops={d} seeds={d} =====\n", .{ kind, n, raw.len, st.max_degree, cfg.hops, cfg.seeds_n });

    var rng = zg.datagen.Splitmix64.init(cfg.seed +% 3);
    const seeds = try a.alloc(u32, cfg.seeds_n);
    for (seeds) |*s| s.* = @intCast(rng.next() % n);

    // 单机对照
    const single = try dist.Cluster.build(a, raw, n, 1);
    var t0 = nowNs(io);
    const d_single = try dist.countDistinctSingle(a, &single.shards[0], seeds, cfg.hops, n);
    const single_ns = nowNs(io) - t0;
    try w.print("single-machine: distinct={d} ({d:.2} ms)\n", .{ d_single, @as(f64, @floatFromInt(single_ns)) / 1e6 });

    try w.print("\n{s:>6} | {s:<28} | {s:>10} | {s:>12} | {s:>10}\n", .{ "shards", "mode", "RPC calls", "vids sent", "MB moved" });
    for ([_]u32{ 2, 4, 8 }) |nshard| {
        // 每个分片集群独立子 arena:Cluster ~O(m) 驻留,不释放会三份叠加 OOM
        var sa = std.heap.ArenaAllocator.init(galloc);
        defer sa.deinit();
        const sa_a = sa.allocator();

        const cl = try dist.Cluster.build(sa_a, raw, n, nshard);

        // scatter-gather(每跳去重 frontier 走访,对照传输放大)
        var st_sg: dist.RpcStats = .{};
        t0 = nowNs(io);
        _ = try dist.walkSG(sa_a, &cl, seeds, cfg.hops, &st_sg);
        const sg_ns = nowNs(io) - t0;

        // push-down(distinct 口径,与单机对齐)
        var st_pd: dist.RpcStats = .{};
        t0 = nowNs(io);
        const d_pd = try dist.countDistinctPD(sa_a, &cl, seeds, cfg.hops, &st_pd);
        const pd_ns = nowNs(io) - t0;

        try w.print("{d:>6} | {s:<28} | {d:>10} | {d:>12} | {d:>10.2}\n", .{ nshard, "SG walk(拉边)", st_sg.calls, st_sg.vids_sent, @as(f64, @floatFromInt(st_sg.bytes_moved)) / 1e6 });
        try w.print("{d:>6} | {s:<28} | {d:>10} | {d:>12} | {d:>10.2}\n", .{ nshard, "PD distinct(下推)", st_pd.calls, st_pd.vids_sent, @as(f64, @floatFromInt(st_pd.bytes_moved)) / 1e6 });

        // 正确性:PD distinct == 单机
        if (d_pd != d_single) {
            std.debug.print("FATAL: PD distinct {d} != single {d}\n", .{ d_pd, d_single });
            return error.Mismatch;
        }
        _ = sg_ns;
        _ = pd_ns;
    }
    try w.print("(PD distinct 已对单机校验;SG walk 为每跳去重 frontier 之和)\n", .{});
}

test {
    _ = zg;
}
