//! M1:微型基准框架
//!
//! 方法:预热 iters 次 → 每轮跑 iters 次记 lap 时间 → 取 min/median/p99。
//! 单元耗时 = 轮耗时 / iters / (每次调用触达的单元数,如边数)。
//! 上报 min 和 median:min 代表稳态(排除调度噪声),median 代表典型情况。

const std = @import("std");
const Io = std.Io;

pub const max_rounds = 64;

pub const Timings = struct {
    rounds: usize,
    iters_per_round: usize,
    min_ns: u64,
    median_ns: u64,
    p99_ns: u64,
    max_ns: u64,
};

fn ascU64(_: void, a: u64, b: u64) bool {
    return a < b;
}

/// 0.16 的单调时钟走 Io 接口:Io.Clock.awake ≙ CLOCK_MONOTONIC
fn nowNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

/// step 的一次调用 = 一个"操作"(如:一批起点的完整 1 跳展开)
pub fn measure(
    io: Io,
    comptime Ctx: type,
    ctx: *Ctx,
    comptime step: fn (*Ctx) void,
    iters_per_round: usize,
    rounds: usize,
) !Timings {
    std.debug.assert(rounds > 0 and rounds <= max_rounds);
    var times: [max_rounds]u64 = undefined;

    for (0..iters_per_round) |_| step(ctx); // 预热

    for (0..rounds) |r| {
        const start = nowNs(io);
        for (0..iters_per_round) |_| step(ctx);
        times[r] = nowNs(io) - start;
    }
    const ts = times[0..rounds];
    std.sort.pdq(u64, ts, {}, ascU64);
    return .{
        .rounds = rounds,
        .iters_per_round = iters_per_round,
        .min_ns = ts[0],
        .median_ns = ts[ts.len / 2],
        .p99_ns = ts[@min(ts.len - 1, ts.len * 99 / 100)],
        .max_ns = ts[ts.len - 1],
    };
}

/// 打印一行结果:units_per_call = step 一次调用触达的单元数(边/行…)
pub fn printLine(
    w: anytype,
    name: []const u8,
    t: Timings,
    units_per_call: u64,
    comptime unit: []const u8,
) !void {
    var name_buf: [40]u8 = undefined;
    const label = padRight(&name_buf, name, 38);
    if (units_per_call == 0) {
        try w.print("{s}n/a(0 单元)\n", .{label});
        return;
    }
    const iters: f64 = @floatFromInt(t.iters_per_round);
    const units: f64 = @floatFromInt(units_per_call);
    const med = @as(f64, @floatFromInt(t.median_ns)) / iters / units;
    const min = @as(f64, @floatFromInt(t.min_ns)) / iters / units;
    const thru = if (med > 0) 1e9 / med else 0;
    const thru_unit: f64 = thru / 1e6; // M units/s
    try w.print("{s}{d:>9.3} {d:>9.3} {d:>10.2}  M{s}/s\n", .{ label, min, med, thru_unit, unit });
}

pub fn printHeader(w: anytype, comptime unit: []const u8) !void {
    try w.print("\n{s:<38}{s:>9} {s:>9} {s:>10}\n", .{ "bench(min/med)", "ns/" ++ unit, "ns/" ++ unit, "M" ++ unit });
    try w.print("{s:-<80}\n", .{""});
}

fn padRight(buf: []u8, s: []const u8, width: usize) []const u8 {
    if (s.len >= width) return s[0..width];
    @memset(buf[0..width], ' ');
    @memcpy(buf[0..s.len], s);
    return buf[0..width];
}

test "measure:可运行且输出递增时间" {
    const io = std.testing.io;
    const Ctx = struct { n: u64 = 0 };
    var ctx = Ctx{};
    const t = try measure(io, Ctx, &ctx, struct {
        fn step(c: *Ctx) void {
            var i: u64 = 0;
            while (i < 1000) : (i += 1) c.n +%= i;
        }
    }.step, 10, 3);
    try std.testing.expectEqual(@as(usize, 3), t.rounds);
    try std.testing.expect(t.median_ns > 0);
    try std.testing.expect(t.min_ns <= t.median_ns and t.median_ns <= t.max_ns);
}
