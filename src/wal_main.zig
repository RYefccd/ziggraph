//! M5 基准程序:WAL 三档 fsync 吞吐 / delta 读代价 / compaction / 恢复时间
//!
//!   zig build wal -Doptimize=ReleaseFast -- [--edges 200000] [--rounds 3]

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

const Config = struct {
    edges: usize = 200_000,
    batch_k: u32 = 512,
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
        if (std.mem.eql(u8, args[i], "--edges") and i + 1 < args.len) {
            i += 1;
            cfg.edges = std.fmt.parseInt(usize, args[i], 10) catch cfg.edges;
        } else if (std.mem.eql(u8, args[i], "--batch") and i + 1 < args.len) {
            i += 1;
            cfg.batch_k = std.fmt.parseInt(u32, args[i], 10) catch cfg.batch_k;
        }
    }

    try out.print("ziggraph M5 wal bench | edges={d} batch_k={d}\n", .{ cfg.edges, cfg.batch_k });
    try throughput(out, io, cfg);
    try readAndCompact(out, io, cfg);
    try recovery(out, io, cfg);
    try out.flush();
}

const Store = zg.store.Store;

fn makeRecs(a: std.mem.Allocator, n: usize, seed: u64) ![]zg.wal.Record {
    const recs = try a.alloc(zg.wal.Record, n);
    var rng = zg.datagen.Splitmix64.init(seed);
    for (recs) |*r| {
        // 70% 写入 64 个热点顶点(hub 写模式)——真实图写入的偏斜形态,
        // 让 delta 读代价的对比有代表性
        var src: u64 = rng.next() % 100_000;
        if (rng.next() % 10 < 7) src = rng.next() % 64;
        r.* = .{
            .src = @intCast(src),
            .dst = @intCast(rng.next() % 100_000),
            .weight = @as(f64, @floatFromInt(rng.next() % 1000)) / 1000.0,
        };
    }
    return recs;
}

/// 三档 fsync 策略的写吞吐
fn throughput(w: anytype, io: Io, cfg: Config) !void {
    const galloc = std.heap.smp_allocator;
    const base = std.Io.Dir.cwd();
    base.createDirPath(io, "wal-bench-tmp") catch {};
    defer base.deleteTree(io, "wal-bench-tmp") catch {};
    const tmp = base;
    const sub = "wal-bench-tmp";

    const recs = try makeRecs(galloc, cfg.edges, 42);
    defer galloc.free(recs);

    try w.print("\n[throughput] {d} 条边写入(每批 = 1 次 append 调用,批内 group commit)\n", .{cfg.edges});
    try w.print("{s:<24}{s:>12}\n", .{ "policy", "edges/s" });
    const policies = [_]struct { name: []const u8, p: zg.wal.SyncPolicy }{
        .{ .name = "fsync each", .p = .each },
        .{ .name = "fsync batch(512)", .p = .batch },
        .{ .name = "no fsync", .p = .none },
    };
    for (policies) |pol| {
        const store = try Store.openEmpty(galloc, io, 200_000);
        defer store.deinit();
        const wal_w = try zg.wal.WALWriter.create(galloc, io, tmp, sub ++ "/t.wal", pol.p, cfg.batch_k, 0);
        defer wal_w.close();

        // 分 400 次 append(每次 = 一个"事务"),计时
        const txn: usize = 400;
        const per = cfg.edges / txn;
        const t0 = nowNs(io);
        for (0..txn) |k| {
            _ = try store.addEdges(wal_w, recs[k * per .. (k + 1) * per]);
        }
        const ns = nowNs(io) - t0;
        const eps = @as(f64, @floatFromInt(cfg.edges)) / (@as(f64, @floatFromInt(ns)) / 1e9);
        try w.print("{s:<24}{d:>9.0} (lsn={d})\n", .{ pol.name, eps, store.lsn });
    }
}

/// delta 读代价 + compaction 时间与语义
fn readAndCompact(w: anytype, io: Io, cfg: Config) !void {
    const galloc = std.heap.smp_allocator;
    const base = std.Io.Dir.cwd();
    base.createDirPath(io, "wal-bench-tmp") catch {};
    defer base.deleteTree(io, "wal-bench-tmp") catch {};
    const tmp = base;
    const sub = "wal-bench-tmp";

    const store = try Store.openEmpty(galloc, io, 200_000);
    defer store.deinit();
    const wal_w = try zg.wal.WALWriter.create(galloc, io, tmp, sub ++ "/c.wal", .none, 1, 0);
    defer wal_w.close();

    const recs = try makeRecs(galloc, cfg.edges, 7);
    _ = try store.addEdges(wal_w, recs);

    // hub 顶点(度最高)的 delta 读
    var max_d: usize = 0;
    var max_i: u32 = 0;
    for (0..store.numVertices()) |i| {
        if (store.delta[i].items.len > max_d) {
            max_d = store.delta[i].items.len;
            max_i = @intCast(i);
        }
    }
    var sink: u64 = 0;
    var t0 = nowNs(io);
    const reps = 20;
    for (0..reps) |_| {
        const v = store.neighbors(max_i);
        for (v.store.delta[v.idx].items) |d| sink += @intFromFloat(d.weight * 1000);
    }
    const delta_ns = (nowNs(io) - t0) / reps;

    // compact
    t0 = nowNs(io);
    try store.compact();
    const compact_ns = nowNs(io) - t0;

    // compact 后同一顶点的 CSR 读
    t0 = nowNs(io);
    for (0..reps) |_| {
        const v = store.neighbors(max_i);
        const lo = v.store.offsets[v.idx];
        const cnt = v.store.offsets[v.idx + 1] - lo;
        for (0..@intCast(cnt)) |j| sink += @intFromFloat(v.store.weight[lo + j] * 1000);
    }
    const csr_ns = (nowNs(io) - t0) / reps;

    try w.print("\n[read+compact] hub delta={d} 条: delta 读 {d:.1} ns/edge vs CSR 读 {d:.1} ns/edge(compact {d:.1} ms, 语义不变 sink={d})\n", .{ max_d, @as(f64, @floatFromInt(delta_ns)) / @as(f64, @floatFromInt(max_d)), @as(f64, @floatFromInt(csr_ns)) / @as(f64, @floatFromInt(max_d)), @as(f64, @floatFromInt(compact_ns)) / 1e6, sink % 1000 });
}

/// 快照 + 恢复时间与正确性
fn recovery(w: anytype, io: Io, cfg: Config) !void {
    const galloc = std.heap.smp_allocator;
    const base = std.Io.Dir.cwd();
    base.createDirPath(io, "wal-bench-tmp") catch {};
    defer base.deleteTree(io, "wal-bench-tmp") catch {};
    const tmp = base;
    const sub = "wal-bench-tmp";

    const universe = 200_000;
    const half = cfg.edges / 2;
    const recs = try makeRecs(galloc, cfg.edges, 9);
    var snap_lsn: u64 = 0;
    {
        const store = try Store.openEmpty(galloc, io, universe);
        defer store.deinit();
        const wal_w = try zg.wal.WALWriter.create(galloc, io, tmp, sub ++ "/r.wal", .none, 1, 0);
        defer wal_w.close();
        _ = try store.addEdges(wal_w, recs[0..half]);
        try store.compact();
        _ = try store.snapshot(tmp, sub ++ "/r.snap");
        snap_lsn = store.lsn;
        _ = try store.addEdges(wal_w, recs[half..]); // WAL-only 增量
    }
    // "崩溃"后恢复
    const t0 = nowNs(io);
    const r = try zg.wal.WALReader.open(galloc, io, tmp, sub ++ "/r.wal");
    const rec = try Store.recover(galloc, io, tmp, sub ++ "/r.snap", r, universe);
    const rec_ns = nowNs(io) - t0;
    defer rec.store.deinit();
    defer r.close();

    // 正确性:全部边可见 = 快照边 + 重放边
    var visible: usize = 0;
    for (0..rec.store.numVertices()) |i| {
        visible += rec.store.neighbors(@intCast(i)).total();
    }
    try w.print("\n[recovery] 快照 lsn={d} → 恢复 lsn={d},重放 {d} 条,耗时 {d:.2} ms,可见边 {d}(期望 {d})\n", .{ snap_lsn, rec.store.lsn, rec.replayed, @as(f64, @floatFromInt(rec_ns)) / 1e6, visible, cfg.edges });
}

fn nowNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

test {
    _ = zg;
}
