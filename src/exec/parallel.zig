//! M2.3:v3 morsel 并行执行 —— 对照 morsel-driven parallelism(Leis 2014)
//! 与 Nebula 的 runMultiJobs(Executor.cpp:767)/ PriorityThreadManager。
//!
//! 结构:
//! - Pool:常驻 worker(N-1 个 spawn 线程 + 主线程),epoch 发布 + idle 计数握手;
//!   等待用指数退避(自旋 → yield → 短睡)——纯自旋在 4T+ 会与工作任务互踩(实测)
//! - morsel:按累计边数预算切顶点/种子区间(D6);hub 天然独占成段
//! - Executor:管线每线程构建一次、跨查询复用(语义=预编译管道)。
//!   每次 per-thread arena 自引用、Expand 状态机、colexpr 全部就位;
//!   **绝不跨线程共享可变状态**——M2.1 realloc 教训的并行版
//! - Q3 dedup 两种合并(D8 + bitmap 副产品):per-thread bitmap → 按字 OR 合并(无锁)
//!   vs 共享 bitmap 原子 fetchOr(争用对照);bitmap 每查询清零(状态归属查询)
//!
//! 正确性契约:并行结果必须与串行 v2/ref 逐位一致(测试钉死)。

const std = @import("std");
const builtin = @import("builtin");
const Storage = @import("mod.zig").Storage;
const vec = @import("vec.zig");
const batch_mod = @import("batch.zig");
const colexpr = @import("colexpr.zig");
const expr = @import("../expr.zig");

// ---------------------------------------------------------------------------
// 伪共享防护:每线程/每热字段可变状态独占 cache line
// ---------------------------------------------------------------------------

pub fn Padded(comptime T: type) type {
    const cls = @max(64, std.atomic.cacheLineForCpu(builtin.cpu));
    return extern struct {
        v: T,
        _pad: [cls - @sizeOf(T)]u8 = [_]u8{0} ** (cls - @sizeOf(T)),
    };
}

// ---------------------------------------------------------------------------
// Pool:常驻 worker + 原子游标抢任务
// ---------------------------------------------------------------------------

pub const Job = struct {
    ctx: *anyopaque,
    /// tid:worker 编号(0 = 主线程);t:抢到的任务号
    runFn: *const fn (ctx: *anyopaque, tid: usize, t: u32) void,
};

/// 等待退避策略:短自旋 → yield → yield 批次。
/// 实测教训(2026-09-25):纯 spinLoopHint 在 4T+ 时,空闲 worker 与工作任务
/// 抢 SMT 兄弟核/带宽,并行反而比串行慢。
/// (0.16 无 std.Thread.sleep——睡眠走 Io 接口,worker 内不可用;yield 批次够用)
const backoff_spin_max = 1024;
const backoff_yield_max = 4096;

inline fn pauseOnce(spins: usize) void {
    if (spins < backoff_spin_max) {
        std.atomic.spinLoopHint();
    } else {
        std.Thread.yield() catch {};
    }
}

pub const Pool = struct {
    a: std.mem.Allocator,
    threads: []std.Thread,
    /// 含主线程
    nthreads: usize,

    // job 发布区:run() 写,worker acquire 读。
    // 各热字段独占 cache line(实测教训:全挤一行时每任务 fetchAdd/fetchSub
    // 让所有自旋 worker 的 line 失效,调度被序列化,并行反而变慢)
    job: Job = undefined,
    task_count: u32 = 0,
    next_task: Padded(std.atomic.Value(u32)),
    remaining: Padded(std.atomic.Value(u32)),
    epoch: Padded(std.atomic.Value(u32)),
    /// 空闲 worker 数:进入 epoch 等待时 +1,醒来抢任务前 -1。
    /// run() 开头等 idle == nthreads-1 才发布,保证写 job 无竞态
    idle: Padded(std.atomic.Value(u32)),
    shutdown: Padded(std.atomic.Value(bool)),

    /// 指针语义:worker 线程持有 *Pool,按值返回会造成悬垂指针(2026-09-25 教训)
    pub fn init(a: std.mem.Allocator, nthreads: usize) !*Pool {
        std.debug.assert(nthreads >= 1);
        const pool = try a.create(Pool);
        pool.* = .{
            .a = a,
            .threads = &.{},
            .nthreads = nthreads,
            .next_task = .{ .v = std.atomic.Value(u32).init(0) },
            .remaining = .{ .v = std.atomic.Value(u32).init(0) },
            .epoch = .{ .v = std.atomic.Value(u32).init(0) },
            .idle = .{ .v = std.atomic.Value(u32).init(0) },
            .shutdown = .{ .v = std.atomic.Value(bool).init(false) },
        };
        if (nthreads > 1) {
            const threads = try a.alloc(std.Thread, nthreads - 1);
            for (threads, 0..) |*t, i| {
                t.* = try std.Thread.spawn(.{}, workerMain, .{ pool, i + 1 });
            }
            pool.threads = threads;
        }
        return pool;
    }

    pub fn deinit(self: *Pool) void {
        if (self.threads.len > 0) {
            self.shutdown.v.store(true, .release);
            _ = self.epoch.v.fetchAdd(1, .release); // 唤醒所有等待者
            for (self.threads) |t| t.join();
            self.a.free(self.threads);
        }
    }

    /// 发布一个 job 并等它完成。主线程自己也是 worker(tid=0)。
    ///
    /// 跨 run 安全性:idle == nthreads-1 表示所有 worker 都停在 epoch 等待
    /// 循环(其任务必然已完成);此时写 job/task_count 再 epoch+=1(release)
    /// 发布,worker 醒来 acquire 读 —— release/acquire 链完整,无数据竞争。
    pub fn run(self: *Pool, job: Job, task_count: u32) void {
        std.debug.assert(task_count > 0);
        if (self.nthreads > 1) {
            var spins: usize = 0;
            while (self.idle.v.load(.acquire) != self.nthreads - 1) {
                pauseOnce(spins);
                spins += 1;
            }
        }
        self.task_count = task_count;
        self.job = job;
        self.next_task.v.store(0, .release);
        self.remaining.v.store(task_count, .release);
        _ = self.epoch.v.fetchAdd(1, .release);

        self.runWorkerLoop(0);

        var spins: usize = 0;
        while (self.remaining.v.load(.acquire) != 0) {
            pauseOnce(spins);
            spins += 1;
        }
    }

    fn runWorkerLoop(self: *Pool, tid: usize) void {
        while (true) {
            const t = self.next_task.v.fetchAdd(1, .acq_rel);
            if (t >= self.task_count) break;
            (self.job.runFn)(self.job.ctx, tid, t);
            _ = self.remaining.v.fetchSub(1, .acq_rel);
        }
    }

    fn workerMain(self: *Pool, tid: usize) void {
        var seen: u32 = 0;
        while (true) {
            _ = self.idle.v.fetchAdd(1, .acq_rel); // 进入空闲
            var spins: usize = 0;
            while (self.epoch.v.load(.acquire) == seen) {
                if (self.shutdown.v.load(.acquire)) return;
                pauseOnce(spins);
                spins += 1;
            }
            _ = self.idle.v.fetchSub(1, .acq_rel); // 醒来,离开空闲
            seen += 1;
            self.runWorkerLoop(tid);
        }
    }
};

// ---------------------------------------------------------------------------
// morsel 构建(D6:按累计边数预算;hub 天然独占)
// ---------------------------------------------------------------------------

pub const Range = struct { lo: u32, hi: u32 };

/// 顶点 morsel:累计度数达到 budget 即切一段
pub fn buildVertexMorsels(a: std.mem.Allocator, st: Storage, budget_edges: u64) ![]Range {
    var list: std.ArrayList(Range) = .empty;
    var start: u32 = 0;
    var acc: u64 = 0;
    const n = st.numVertices();
    for (0..n) |i| {
        acc += st.degree(@intCast(i));
        if (acc >= budget_edges) {
            try list.append(a, .{ .lo = start, .hi = @intCast(i + 1) });
            start = @intCast(i + 1);
            acc = 0;
        }
    }
    if (start < n) try list.append(a, .{ .lo = start, .hi = @intCast(n) });
    return list.toOwnedSlice(a);
}

/// 种子 morsel:按 Σdeg(seed) 切种子区间(seeds 是原始 vid)
pub fn buildSeedRanges(a: std.mem.Allocator, st: Storage, seeds: []const u32, budget_edges: u64) ![]Range {
    var list: std.ArrayList(Range) = .empty;
    var start: u32 = 0;
    var acc: u64 = 0;
    for (seeds, 0..) |vid, i| {
        if (st.indexOfVid(vid)) |id| acc += st.degree(id);
        if (acc >= budget_edges) {
            try list.append(a, .{ .lo = start, .hi = @intCast(i + 1) });
            start = @intCast(i + 1);
            acc = 0;
        }
    }
    if (start < seeds.len) try list.append(a, .{ .lo = start, .hi = @intCast(seeds.len) });
    return list.toOwnedSlice(a);
}

/// 自适应细化:任务数不足 4×线程数时收缩预算重切。
/// 实测教训(2026-09-25):小种子集 × 大预算 → 只有 1 个 morsel,
/// 并行退化为"单线程 + 空转 worker 干扰"(均匀图 Q3 反向扩展 0.3× 的根因)
fn buildSeedRangesAdaptive(a: std.mem.Allocator, st: Storage, seeds: []const u32, budget_edges: u64, min_ranges: usize) ![]Range {
    var budget = @max(1, budget_edges);
    var ranges = try buildSeedRanges(a, st, seeds, budget);
    errdefer a.free(ranges);
    while (ranges.len < min_ranges and budget > 1) {
        a.free(ranges);
        budget = @max(1, budget / 4);
        ranges = try buildSeedRanges(a, st, seeds, budget);
    }
    return ranges;
}

// ---------------------------------------------------------------------------
// per-thread v2 管线
// ---------------------------------------------------------------------------

pub const PipeKind = enum { q2, q3, q4 };

const edge_schema = [_]batch_mod.ColumnKind{ .u32vid, .f64, .i64 }; // 同 vec.edge_schema(M3 加 age 列)
const edge_names = [_][]const u8{ "dst", "weight" };

pub const ThreadPipe = struct {
    arena: std.heap.ArenaAllocator,
    batch: *batch_mod.DataBatch,
    seeds_impl: *vec.SeedsOp,
    exp1: vec.Operator,
    exp2: vec.Operator,
    exp3: vec.Operator,
    /// 指向 exp1/2/3 的实现:任务开始时 resetTask(清 done/游标等流状态;
    /// 漏掉会让第二任务直接 EOS —— 2026-09-25 实证)
    exp_impls: [3]*vec.ExpandOp,
    filter: vec.Operator,
    compiled: *colexpr.Compiled,
    /// Q3 bitmap:per-thread 集合(每查询清零——状态归属查询)
    bitmap: *vec.BitmapSet,

    /// 任务开始:设种子区间并复位全部流状态(缓冲保留复用)
    fn beginTask(p: *ThreadPipe, r: Range) void {
        p.seeds_impl.cur = r.lo;
        p.seeds_impl.lo = r.lo;
        p.seeds_impl.hi = r.hi;
        for (p.exp_impls) |e| e.resetTask();
    }
};

/// 在 p 的**最终地址**上构建管线(p 必须已就位于数组槽位)。
/// ArenaAllocator 的 allocator .ptr 指向 p 自身——先就位再 init,否则悬垂
/// (2026-09-25 实证:返回值拷贝进数组后,算子仍持栈地址,一 realloc 即崩)
fn buildPipeInto(p: *ThreadPipe, child: std.mem.Allocator, st: Storage, seeds: []const u32, kind: PipeKind, cap: usize) !void {
    p.arena = std.heap.ArenaAllocator.init(child);
    const a = p.arena.allocator();

    const batch = try a.create(batch_mod.DataBatch);
    batch.* = try batch_mod.DataBatch.init(a, &edge_schema, cap);

    const s = try vec.seedsOp(a, st, seeds);
    const seeds_impl: *vec.SeedsOp = @ptrCast(@alignCast(s.ctx));
    seeds_impl.lo = 0;
    seeds_impl.hi = 0;
    const exp1 = try vec.expandOp(a, st, s, cap);
    const exp1_impl: *vec.ExpandOp = @ptrCast(@alignCast(exp1.ctx));

    var exp2: vec.Operator = undefined;
    var exp3: vec.Operator = undefined;
    var exp2_impl: *vec.ExpandOp = undefined;
    var exp3_impl: *vec.ExpandOp = undefined;
    switch (kind) {
        .q2 => {
            exp2 = try vec.expandOp(a, st, exp1, cap);
            exp2_impl = @ptrCast(@alignCast(exp2.ctx));
            exp3 = exp2;
            exp3_impl = exp2_impl;
        },
        .q3 => {
            exp2 = try vec.expandOp(a, st, exp1, cap);
            exp2_impl = @ptrCast(@alignCast(exp2.ctx));
            exp3 = exp2;
            exp3_impl = exp2_impl;
        },
        .q4 => {
            exp2 = try vec.expandOp(a, st, exp1, cap);
            exp2_impl = @ptrCast(@alignCast(exp2.ctx));
            exp3 = try vec.expandOp(a, st, exp2, cap);
            exp3_impl = @ptrCast(@alignCast(exp3.ctx));
        },
    }

    const pred = try a.create(expr.Expr);
    pred.* = try expr.makeBinary(a, .gt, .{ .column = "weight" }, .{ .constant = .{ .float = 0.5 } });
    const compiled = try a.create(colexpr.Compiled);
    compiled.* = try colexpr.compile(a, pred, &edge_names, &edge_schema, cap);
    const filter = try vec.filterOp(a, exp1, pred, &edge_names, &edge_schema, cap);

    const bitmap = try a.create(vec.BitmapSet);
    bitmap.* = try vec.BitmapSet.init(a, @max(16, st.numVertices()));

    p.* = .{
        .arena = p.arena,
        .batch = batch,
        .seeds_impl = seeds_impl,
        .exp1 = exp1,
        .exp2 = exp2,
        .exp3 = exp3,
        .exp_impls = .{ exp1_impl, exp2_impl, exp3_impl },
        .filter = filter,
        .compiled = compiled,
        .bitmap = bitmap,
    };
}

// ---------------------------------------------------------------------------
// Executor:Pool + 常驻管线集 + per-thread partial(跨查询复用,构建一次)
// ---------------------------------------------------------------------------

pub const Q3Mode = enum { or_merge, atomic };

pub const CountSum = struct { count: u64, sum: f64 };

pub const Executor = struct {
    pool: *Pool,
    st: Storage,
    a: std.mem.Allocator,
    q2_seeds: []const u32,
    q3_seeds: []const u32,
    q4_seeds: []const u32,
    pipes_q2: []ThreadPipe,
    pipes_q3: []ThreadPipe,
    pipes_q4: []ThreadPipe,
    partial_count: []Padded(u64),
    partial_sum: []Padded(f64),
    /// Q1 顶点 morsel 缓存(一次构建跨查询复用;构建是主线程串行 O(n) 走
    /// vtable,逐查询重建会让并行加速被串行段封顶——Amdahl 现场教学)
    morsels_cache: ?[]Range = null,
    morsels_budget: u64 = 0,
    /// 各查询的 run 上下文(生命周期 = Executor)
    rc: RunCtx = undefined,

    pub fn init(
        pool: *Pool,
        st: Storage,
        a: std.mem.Allocator,
        q2_seeds: []const u32,
        q3_seeds: []const u32,
        q4_seeds: []const u32,
        cap: usize,
    ) !*Executor {
        const self = try a.create(Executor);
        errdefer a.destroy(self);
        self.* = .{
            .pool = pool,
            .st = st,
            .a = a,
            .q2_seeds = q2_seeds,
            .q3_seeds = q3_seeds,
            .q4_seeds = q4_seeds,
            .pipes_q2 = &.{},
            .pipes_q3 = &.{},
            .pipes_q4 = &.{},
            .partial_count = &.{},
            .partial_sum = &.{},
        };

        const nt = pool.nthreads;
        self.pipes_q2 = try a.alloc(ThreadPipe, nt);
        self.pipes_q3 = try a.alloc(ThreadPipe, nt);
        self.pipes_q4 = try a.alloc(ThreadPipe, nt);
        for (self.pipes_q2) |*p| try buildPipeInto(p, std.heap.smp_allocator, st, q2_seeds, .q2, cap);
        for (self.pipes_q3) |*p| try buildPipeInto(p, std.heap.smp_allocator, st, q3_seeds, .q3, cap);
        for (self.pipes_q4) |*p| try buildPipeInto(p, std.heap.smp_allocator, st, q4_seeds, .q4, cap);

        self.partial_count = try a.alloc(Padded(u64), nt);
        self.partial_sum = try a.alloc(Padded(f64), nt);
        self.resetPartials();
        return self;
    }

    pub fn deinit(self: *Executor) void {
        for (self.pipes_q2) |*p| p.arena.deinit();
        for (self.pipes_q3) |*p| p.arena.deinit();
        for (self.pipes_q4) |*p| p.arena.deinit();
        self.a.free(self.pipes_q2);
        self.a.free(self.pipes_q3);
        self.a.free(self.pipes_q4);
        self.a.free(self.partial_count);
        self.a.free(self.partial_sum);
        if (self.morsels_cache) |m| self.a.free(m);
        self.a.destroy(self);
    }

    fn resetPartials(self: *Executor) void {
        for (self.partial_count) |*x| x.* = .{ .v = 0 };
        for (self.partial_sum) |*x| x.* = .{ .v = 0 };
    }

    // -- Q1:顶点 morsel 并行扫描(无管线,纯 partial count)--

    pub fn q1(self: *Executor, age_min: i64, budget_edges: u64) !u64 {
        // morsel 构建是串行 O(n):缓存复用,别让 Amdahl 封顶
        if (self.morsels_cache == null or self.morsels_budget != budget_edges) {
            if (self.morsels_cache) |m| self.a.free(m);
            self.morsels_cache = try buildVertexMorsels(self.a, self.st, budget_edges);
            self.morsels_budget = budget_edges;
        }
        const ranges = self.morsels_cache.?;
        self.resetPartials();
        self.rc = .{ .ex = self, .ranges = ranges, .age_min = age_min };
        self.pool.run(.{ .ctx = &self.rc, .runFn = RunCtx.q1Run }, @intCast(ranges.len));
        var total: u64 = 0;
        for (self.partial_count) |p| total += p.v;
        return total;
    }

    // -- Q2:1 跳 + filter(weight>0.5)+ count/sum --

    pub fn q2(self: *Executor, budget_edges: u64) !CountSum {
        const min_ranges = 4 * self.pool.nthreads;
        const ranges = try buildSeedRangesAdaptive(self.a, self.st, self.q2_seeds, budget_edges, min_ranges);
        defer self.a.free(ranges);
        self.resetPartials();
        self.rc = .{ .ex = self, .ranges = ranges, .age_min = 0 };
        self.pool.run(.{ .ctx = &self.rc, .runFn = RunCtx.q2Run }, @intCast(ranges.len));
        var c: u64 = 0;
        var s: f64 = 0;
        for (self.partial_count) |x| c += x.v;
        for (self.partial_sum) |x| s += x.v;
        return .{ .count = c, .sum = s };
    }

    // -- Q3:2 跳 + dedup(or_merge:per-thread bitmap → 按字 OR;atomic:共享 fetchOr)--

    pub fn q3(self: *Executor, mode: Q3Mode, budget_edges: u64) !u64 {
        const min_ranges = 4 * self.pool.nthreads;
        const ranges = try buildSeedRangesAdaptive(self.a, self.st, self.q3_seeds, budget_edges, min_ranges);
        defer self.a.free(ranges);
        // 状态归属查询:清零 per-thread bitmap
        for (self.pipes_q3) |*p| @memset(p.bitmap.bits, 0);

        switch (mode) {
            .or_merge => {
                self.rc = .{ .ex = self, .ranges = ranges, .age_min = 0 };
                self.pool.run(.{ .ctx = &self.rc, .runFn = RunCtx.q3Run }, @intCast(ranges.len));
                const first = self.pipes_q3[0].bitmap.bits;
                const merged = try self.a.alloc(u64, first.len);
                defer self.a.free(merged);
                @memset(merged, 0);
                for (self.pipes_q3) |*p| {
                    for (merged, p.bitmap.bits) |*m, w| m.* |= w;
                }
                var total: u64 = 0;
                for (merged) |w| total += @popCount(w);
                return total;
            },
            .atomic => {
                const shared = try self.a.create(AtomicBitmap);
                defer self.a.destroy(shared);
                shared.* = try AtomicBitmap.init(self.a, @max(16, self.st.numVertices()));
                defer self.a.free(shared.bits);
                self.rc = .{ .ex = self, .ranges = ranges, .age_min = 0, .shared = shared };
                self.pool.run(.{ .ctx = &self.rc, .runFn = RunCtx.q3AtomicRun }, @intCast(ranges.len));
                return shared.popcount();
            },
        }
    }

    // -- Q4:3 跳路径计数(大口径无 OOM 风险)--

    pub fn q4(self: *Executor, budget_edges: u64) !u64 {
        const min_ranges = 4 * self.pool.nthreads;
        const ranges = try buildSeedRangesAdaptive(self.a, self.st, self.q4_seeds, budget_edges, min_ranges);
        defer self.a.free(ranges);
        self.resetPartials();
        self.rc = .{ .ex = self, .ranges = ranges, .age_min = 0 };
        self.pool.run(.{ .ctx = &self.rc, .runFn = RunCtx.q4Run }, @intCast(ranges.len));
        var total: u64 = 0;
        for (self.partial_count) |p| total += p.v;
        return total;
    }
};

/// run() 的任务上下文:指向 Executor + 本轮 morsel 区间
const RunCtx = struct {
    ex: *Executor,
    ranges: []const Range,
    age_min: i64,
    shared: ?*AtomicBitmap = null,

    fn q1Run(ctx: *anyopaque, tid: usize, t: u32) void {
        const self: *RunCtx = @ptrCast(@alignCast(ctx));
        const m = self.ranges[t];
        var c: u64 = 0;
        var v = m.lo;
        while (v < m.hi) : (v += 1) {
            if (self.ex.st.vertexAge(v) > self.age_min) c += 1;
        }
        self.ex.partial_count[tid].v += c;
    }

    fn q2Run(ctx: *anyopaque, tid: usize, t: u32) void {
        const self: *RunCtx = @ptrCast(@alignCast(ctx));
        const p = &self.ex.pipes_q2[tid];
        p.beginTask(self.ranges[t]);
        const r = vec.countSumBatches(p.filter, p.batch, 1);
        self.ex.partial_count[tid].v += r.count;
        self.ex.partial_sum[tid].v += r.sum;
    }

    fn q3Run(ctx: *anyopaque, tid: usize, t: u32) void {
        const self: *RunCtx = @ptrCast(@alignCast(ctx));
        const p = &self.ex.pipes_q3[tid];
        p.beginTask(self.ranges[t]);
        while (true) {
            const n = p.exp2.nextBatch(p.batch);
            if (n == 0) break;
            const dsts = p.batch.cols[0].u32s;
            for (dsts[0..n]) |d| {
                _ = p.bitmap.testAndSet(d);
            }
        }
    }

    fn q3AtomicRun(ctx: *anyopaque, tid: usize, t: u32) void {
        const self: *RunCtx = @ptrCast(@alignCast(ctx));
        const p = &self.ex.pipes_q3[tid];
        p.beginTask(self.ranges[t]);
        const shared = self.shared.?;
        while (true) {
            const n = p.exp2.nextBatch(p.batch);
            if (n == 0) break;
            const dsts = p.batch.cols[0].u32s;
            for (dsts[0..n]) |d| {
                shared.setAtomic(d);
            }
        }
    }

    fn q4Run(ctx: *anyopaque, tid: usize, t: u32) void {
        const self: *RunCtx = @ptrCast(@alignCast(ctx));
        const p = &self.ex.pipes_q4[tid];
        p.beginTask(self.ranges[t]);
        self.ex.partial_count[tid].v += vec.countBatches(p.exp3, p.batch);
    }
};

/// 原子位图(Q3 争用对照)
pub const AtomicBitmap = struct {
    bits: []std.atomic.Value(u64),

    pub fn init(a: std.mem.Allocator, n_bits: usize) !AtomicBitmap {
        const bits = try a.alloc(std.atomic.Value(u64), (n_bits + 63) / 64);
        for (bits) |*w| w.* = std.atomic.Value(u64).init(0);
        return .{ .bits = bits };
    }

    pub inline fn setAtomic(self: *AtomicBitmap, k: u32) void {
        _ = self.bits[k >> 6].fetchOr(@as(u64, 1) << @intCast(k & 63), .acq_rel);
    }

    pub fn popcount(self: *const AtomicBitmap) u64 {
        var total: u64 = 0;
        for (self.bits) |*w| total += @popCount(w.load(.acquire));
        return total;
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const test_graph = @import("../graph.zig");

const TestGraph = struct {
    st: Storage,
    seeds: [16]u32,
};

fn makeTestGraph(a: std.mem.Allocator) !TestGraph {
    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 8, 6, 99);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(5);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    // pg 放 arena:返回 st 引用它,放栈上会悬垂(2026-09-25 教训)
    const pg = try a.create(test_graph.PropertyGraph);
    pg.* = try test_graph.PropertyGraph.build(a, raw, weights, 6);
    var seeds: [16]u32 = undefined;
    var got: usize = 0;
    outer: for (0..pg.csr.numVertices()) |i| {
        if (pg.csr.degree(@intCast(i)) > 0) {
            seeds[got] = @intCast(pg.csr.vids[i]);
            got += 1;
            if (got == seeds.len) break :outer;
        }
    }
    return .{ .st = Storage.fromPropertyGraph(pg), .seeds = seeds };
}

test "parallel:Pool 抢任务完整性(每任务恰好一次)" {
    const Ctx = struct {
        hits: []Padded(u32),
        fn run(ctx: *anyopaque, tid: usize, t: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = tid;
            self.hits[t].v += 1;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]usize{ 1, 2, 4 }) |nt| {
        const hits = try a.alloc(Padded(u32), 100);
        for (hits) |*h| h.* = .{ .v = 0 };
        var ctx = Ctx{ .hits = hits };
        const pool = try Pool.init(a, nt);
        defer pool.deinit();
        pool.run(.{ .ctx = &ctx, .runFn = Ctx.run }, 100);
        for (hits) |h| try std.testing.expectEqual(@as(u32, 1), h.v);
    }
}

test "parallel:Q1–Q4 与 ref 一致(多线程数 × 双 dedup 方案)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const g = try makeTestGraph(a);
    const ref_mod = @import("ref.zig");
    const expect = try ref_mod.runAll(a, g.st, .{ .q2_seeds = &g.seeds, .q3_seeds = &g.seeds, .q4_seeds = g.seeds[0..4] });

    for ([_]usize{ 1, 2, 4 }) |nt| {
        const pool = try Pool.init(a, nt);
        defer pool.deinit();
        const ex = try Executor.init(pool, g.st, a, &g.seeds, &g.seeds, g.seeds[0..4], 1024);
        defer ex.deinit();

        try std.testing.expectEqual(expect.q1_count, try ex.q1(50, 64));
        const r2 = try ex.q2(64);
        try std.testing.expectEqual(expect.q2_count, r2.count);
        try std.testing.expectApproxEqAbs(expect.q2_sum, r2.sum, 1e-6);
        try std.testing.expectEqual(expect.q3_distinct, try ex.q3(.or_merge, 64));
        try std.testing.expectEqual(expect.q3_distinct, try ex.q3(.atomic, 64));
        try std.testing.expectEqual(expect.q4_paths, try ex.q4(64));

        // 连续第二轮(管线复用 + bitmap 清零正确性)
        try std.testing.expectEqual(expect.q3_distinct, try ex.q3(.or_merge, 64));
        try std.testing.expectEqual(expect.q1_count, try ex.q1(50, 64));
    }
}

test "parallel:连续多轮 run 的发布同步" {
    const Ctx = struct {
        counter: std.atomic.Value(u64),
        fn run(ctx: *anyopaque, tid: usize, t: u32) void {
            _ = tid;
            _ = t;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.counter.fetchAdd(1, .acq_rel);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pool = try Pool.init(arena.allocator(), 4);
    defer pool.deinit();
    var ctx = Ctx{ .counter = std.atomic.Value(u64).init(0) };
    var round: u32 = 0;
    while (round < 50) : (round += 1) {
        pool.run(.{ .ctx = &ctx, .runFn = Ctx.run }, 7);
    }
    try std.testing.expectEqual(@as(u64, 350), ctx.counter.load(.acquire));
}
