//! M6.1:自写 DAG 调度器 —— 复刻 Nebula AsyncMsgNotifyBasedScheduler 的语义
//! (对照 src/graph/scheduler/AsyncMsgNotifyBasedScheduler.cpp)
//!
//! 三条语义(与 Nebula 一致):
//!   1. 依赖就绪触发:节点在其全部依赖完成后执行(in-degree 原子计数减到 0)
//!   2. 失败广播:任一节点失败 → 整个查询失败,所有未执行节点标记 cancelled
//!      (Nebula 的 notifyError 向全树广播快速终止)
//!   3. 全程 worker 线程执行,主线程只等待终结态
//!
//! 实现说明:ready 队列用小锁保护(Mutex + ArrayList)——学习重点是 DAG 语义
//! 而非无锁队列;等待用退避自旋(M4 同款)。

const std = @import("std");

pub const State = enum(u8) { pending = 0, running = 1, done = 2, failed = 3, cancelled = 4 };

pub const RunFn = *const fn (ctx: *anyopaque, node_id: u32) anyerror!void;

pub const NodeSpec = struct {
    run: RunFn,
    ctx: *anyopaque,
    deps: []const u32 = &.{},
};

pub const Node = struct {
    run: RunFn,
    ctx: *anyopaque,
    deps: []const u32,
    dependents: []const u32,
    indegree: std.atomic.Value(u32),
    state: std.atomic.Value(u8),
};

pub const Dag = struct {
    nodes: []Node,
    gpa: std.mem.Allocator,

    lock: std.atomic.Mutex = .unlocked,
    ready: std.ArrayList(u32) = .empty,
    finished: std.atomic.Value(u32),
    failed_flag: std.atomic.Value(bool),
    first_error: ?anyerror = null,
    err_node: ?u32 = null,
    threads: []std.Thread = &.{},

    /// 自旋获取(0.16 的 atomic.Mutex 是纯自旋枚举锁,无阻塞 lock)
    fn lockSpin(self: *Dag) void {
        while (!self.lock.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    /// 由 spec 构建拓扑(节点数组与 dependents 反转表,arena 生命周期覆盖 run)
    pub fn build(gpa: std.mem.Allocator, specs: []const NodeSpec) !Dag {
        const n = specs.len;
        const nodes = try gpa.alloc(Node, n);
        errdefer gpa.free(nodes);

        // 反转依赖 → dependents(CSR 式:dep_start + dep_flat)
        var dep_counts = try gpa.alloc(usize, n + 1);
        defer gpa.free(dep_counts);
        @memset(dep_counts, 0);
        for (specs) |s| {
            for (s.deps) |d| dep_counts[d] += 1;
        }
        var dep_total: usize = 0;
        for (specs) |s| dep_total += s.deps.len;
        const dep_flat = try gpa.alloc(u32, dep_total);
        const dep_start = try gpa.alloc(usize, n + 1);
        defer gpa.free(dep_start);
        dep_start[0] = 0;
        for (0..n) |i| dep_start[i + 1] = dep_start[i] + dep_counts[i];
        const fill = try gpa.alloc(usize, n);
        defer gpa.free(fill);
        @memset(fill, 0);
        for (specs, 0..) |s, i| {
            for (s.deps) |d| {
                dep_flat[dep_start[d] + fill[d]] = @intCast(i);
                fill[d] += 1;
            }
        }

        for (specs, 0..) |s, i| {
            nodes[i] = .{
                .run = s.run,
                .ctx = s.ctx,
                .deps = s.deps,
                .dependents = dep_flat[dep_start[i]..][0..dep_counts[i]],
                .indegree = std.atomic.Value(u32).init(@intCast(s.deps.len)),
                .state = std.atomic.Value(u8).init(@intFromEnum(State.pending)),
            };
        }
        return .{
            .nodes = nodes,
            .gpa = gpa,
            .finished = std.atomic.Value(u32).init(0),
            .failed_flag = std.atomic.Value(bool).init(false),
        };
    }

    pub fn deinit(self: *Dag) void {
        self.gpa.free(self.nodes);
        self.ready.deinit(self.gpa);
    }

    /// 执行整个 DAG(阻塞至全部终结)。返回首个错误(无错则 null)
    pub fn run(self: *Dag, nthreads: usize) !?anyerror {
        std.debug.assert(self.threads.len == 0); // 不可重入

        {
            self.lockSpin();
            defer self.lock.unlock();
            for (self.nodes, 0..) |*nd, i| {
                if (nd.indegree.load(.acquire) == 0) {
                    self.ready.append(self.gpa, @intCast(i)) catch return error.OutOfMemory;
                }
            }
        }

        const threads = try self.gpa.alloc(std.Thread, nthreads);
        defer self.gpa.free(threads);
        for (threads, 0..) |*t, i| {
            t.* = try std.Thread.spawn(.{}, workerMain, .{ self, i });
        }

        // 等待全部终结(退避自旋)
        var spins: usize = 0;
        while (self.finished.load(.acquire) != self.nodes.len) {
            spins += 1;
            if (spins < 2048) {
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch {};
            }
        }
        for (threads) |t| t.join();
        if (self.failed_flag.load(.acquire)) return self.first_error;
        return null;
    }

    fn workerMain(self: *Dag, tid: usize) void {
        _ = tid;
        var spins: usize = 0;
        while (true) {
            var id: ?u32 = null;
            self.lockSpin();
            if (self.ready.items.len > 0) {
                id = self.ready.orderedRemove(self.ready.items.len - 1); // LIFO(缓存友好)
            }
            self.lock.unlock();

            if (id) |nid| {
                spins = 0;
                self.execNode(nid);
                continue;
            }
            if (self.finished.load(.acquire) == self.nodes.len) return;
            spins += 1;
            if (spins < 1024) {
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    fn execNode(self: *Dag, nid: u32) void {
        const nd = &self.nodes[nid];
        // 失败广播:pending → cancelled(不再执行)
        if (self.failed_flag.load(.acquire)) {
            nd.state.store(@intFromEnum(State.cancelled), .release);
            _ = self.finished.fetchAdd(1, .acq_rel);
            self.notifyDependents(nid);
            return;
        }
        nd.state.store(@intFromEnum(State.running), .release);
        if (nd.run(nd.ctx, nid)) |_| {
            nd.state.store(@intFromEnum(State.done), .release);
            _ = self.finished.fetchAdd(1, .acq_rel);
            self.notifyDependents(nid);
        } else |err| {
            nd.state.store(@intFromEnum(State.failed), .release);
            self.lockSpin();
            if (self.first_error == null) {
                self.first_error = err;
                self.err_node = nid;
            }
            self.lock.unlock();
            self.failed_flag.store(true, .release);
            _ = self.finished.fetchAdd(1, .acq_rel);
            // 失败也要通知 dependents(教训:失败不减 in-degree 会让下游
            // 永远不入队 → 无法被标记 cancelled → 主线程死等,2026-09-25 实证)
            self.notifyDependents(nid);
        }
    }

    /// 依赖就绪通知:dependents 的 in-degree 减到 0 → 入队
    /// (失败/取消后同样通知:入队的节点由 execNode 入口统一转 cancelled)
    fn notifyDependents(self: *Dag, nid: u32) void {
        for (self.nodes[nid].dependents) |d| {
            const left = self.nodes[d].indegree.fetchSub(1, .acq_rel);
            if (left == 1) {
                self.lockSpin();
                self.ready.append(self.gpa, d) catch {};
                self.lock.unlock();
            }
        }
    }

    pub fn stateOf(self: *const Dag, nid: u32) State {
        return @enumFromInt(self.nodes[nid].state.load(.acquire));
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "dag:菱形依赖执行序(依赖就绪触发)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Ctx = struct {
        a: std.mem.Allocator,
        order: std.ArrayList(u32) = .empty,
        lock: std.atomic.Mutex = .unlocked,
        fn run(ctx: *anyopaque, node_id: u32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            while (!self.lock.tryLock()) std.atomic.spinLoopHint();
            defer self.lock.unlock();
            try self.order.append(self.a, node_id);
        }
    };
    var ctx = Ctx{ .a = a };
    // a(0) → b(1), c(2) → d(3):d 依赖 b、c
    const specs = [_]NodeSpec{
        .{ .run = Ctx.run, .ctx = &ctx }, // 0 a
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{0} }, // 1 b
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{0} }, // 2 c
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{ 1, 2 } }, // 3 d
    };
    var dag = try Dag.build(a, &specs);
    defer dag.deinit();
    const err = try dag.run(4);
    try std.testing.expect(err == null);
    for (dag.nodes) |*nd| {
        try std.testing.expectEqual(@intFromEnum(State.done), nd.state.load(.acquire));
    }
    // 顺序约束:a 最先,d 最后;b/c 任意
    try std.testing.expectEqual(@as(u32, 0), ctx.order.items[0]);
    try std.testing.expectEqual(@as(u32, 3), ctx.order.items[3]);
}

test "dag:失败广播(下游全部 cancelled,不再执行)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Ctx = struct {
        hits: [5]u32 = .{0} ** 5,
        fn run(ctx: *anyopaque, node_id: u32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hits[node_id] += 1;
            if (node_id == 1) return error.Boom; // b 失败
        }
    };
    var ctx = Ctx{};
    const specs = [_]NodeSpec{
        .{ .run = Ctx.run, .ctx = &ctx }, // 0 a
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{0} }, // 1 b(失败)
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{0} }, // 2 c(可能已跑或被取消)
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{ 1, 2 } }, // 3 d
        .{ .run = Ctx.run, .ctx = &ctx, .deps = &.{3} }, // 4 e
    };
    var dag = try Dag.build(a, &specs);
    defer dag.deinit();
    const err = try dag.run(4);
    try std.testing.expect(err != null);
    try std.testing.expectEqual(@intFromEnum(State.done), dag.nodes[0].state.load(.acquire));
    try std.testing.expectEqual(@intFromEnum(State.failed), dag.nodes[1].state.load(.acquire));
    // d/e 必然被广播取消(e 从未执行)
    try std.testing.expectEqual(@intFromEnum(State.cancelled), dag.nodes[3].state.load(.acquire));
    try std.testing.expectEqual(@intFromEnum(State.cancelled), dag.nodes[4].state.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), ctx.hits[4]);
}
