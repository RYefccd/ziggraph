//! M2.2:v2 向量化执行 —— 对照 X100 / DuckDB(ROADMAP M2.2)
//!
//! 与 v1 的差异(每行 → 每批):
//! - 算子间交换 DataBatch(SoA 列,容量 1024),谓词走 colexpr(@Vector 比较);
//! - Expand 两阶段物化:输入批 → 每行度数 → 逐行物化进输出批;
//!   单行(超级节点)可跨多个输出批分段 flush(状态机持有 row_off/row_rem);
//! - OOM 一律 @panic(不静默);执行稳态零分配(缓冲预分配,见 D1)。
//!
//! 批 schema 约定(与 volcano 的行 schema 对齐):
//!   Q1: [u32 id, i64 age];边阶段: [u32 dst/id, f64 weight](Expand 用 col0 作输入)

const std = @import("std");
const expr = @import("../expr.zig");
const Storage = @import("mod.zig").Storage;
const batch_mod = @import("batch.zig");
const DataBatch = batch_mod.DataBatch;
const colexpr = @import("colexpr.zig");
const VidIndex = @import("../graph.zig").VidIndex;
const ref = @import("ref.zig");

pub const q1_schema = [_]batch_mod.ColumnKind{ .u32vid, .i64 };
pub const edge_schema = [_]batch_mod.ColumnKind{ .u32vid, .f64 };
const q1_names = [_][]const u8{ "id", "age" };
const edge_names = [_][]const u8{ "dst", "weight" };

pub const Operator = struct {
    ctx: *anyopaque,
    nextFn: *const fn (*anyopaque, *DataBatch) usize,

    /// 返回本批行数;0 = 流结束
    pub inline fn nextBatch(self: Operator, out: *DataBatch) usize {
        return self.nextFn(self.ctx, out);
    }
};

// ---------------------------------------------------------------------------
// 叶子算子
// ---------------------------------------------------------------------------

const ScanAgeOp = struct {
    st: Storage,
    n: usize,
    cur: usize = 0,

    fn next(ctx: *anyopaque, out: *DataBatch) usize {
        const self: *ScanAgeOp = @ptrCast(@alignCast(ctx));
        if (self.cur >= self.n) return 0;
        const take = @min(out.capacity, self.n - self.cur);
        const ids = out.cols[0].u32s;
        const ages = out.cols[1].i64s;
        for (0..take) |i| {
            const id: u32 = @intCast(self.cur + i);
            ids[i] = id;
            ages[i] = self.st.vertexAge(id);
        }
        self.cur += take;
        out.len = take;
        out.cols[0].len = take;
        out.cols[1].len = take;
        return take;
    }
};

pub fn scanAgeOp(a: std.mem.Allocator, st: Storage) !Operator {
    const impl = try a.create(ScanAgeOp);
    impl.* = .{ .st = st, .n = st.numVertices() };
    return .{ .ctx = impl, .nextFn = ScanAgeOp.next };
}

pub const SeedsOp = struct {
    st: Storage,
    seeds: []const u32,
    /// 发射区间 [lo, hi)(parallel 复用管线时改写;默认全区间)
    lo: usize = 0,
    hi: usize = 0,
    cur: usize = 0,

    fn next(ctx: *anyopaque, out: *DataBatch) usize {
        const self: *SeedsOp = @ptrCast(@alignCast(ctx));
        if (self.hi == 0) self.hi = self.seeds.len; // 惰性默认全区间
        var k: usize = 0;
        const ids = out.cols[0].u32s;
        while (k < out.capacity) {
            if (self.cur >= self.hi) break;
            const vid = self.seeds[self.cur];
            self.cur += 1;
            if (self.st.indexOfVid(vid)) |id| {
                ids[k] = id;
                k += 1;
            }
        }
        out.len = k;
        out.cols[0].len = k;
        out.cols[1].len = k;
        return k; // 全部种子发完且 k==0 → EOS
    }
};

pub fn seedsOp(a: std.mem.Allocator, st: Storage, seeds: []const u32) !Operator {
    const impl = try a.create(SeedsOp);
    impl.* = .{ .st = st, .seeds = seeds, .hi = seeds.len };
    return .{ .ctx = impl, .nextFn = SeedsOp.next };
}

// ---------------------------------------------------------------------------
// Expand:两阶段物化 + 分段 flush(核心算子)
// ---------------------------------------------------------------------------

pub const ExpandOp = struct {
    child: Operator,
    st: Storage,
    a: std.mem.Allocator,
    /// 输入批(子算子写入;容量与输出一致)
    in_batch: *DataBatch,
    in_ids: []u32 = &.{},
    scratch_d: []u32 = &.{},
    scratch_w: []f64 = &.{},
    in_len: usize = 0,
    in_cur: usize = 0,
    row_off: usize = 0,
    row_rem: usize = 0,
    done: bool = false,

    /// 任务间复用管线时重置流状态(parallel 调用;缓冲保留,M2.3)
    pub fn resetTask(self: *ExpandOp) void {
        self.in_len = 0;
        self.in_cur = 0;
        self.row_off = 0;
        self.row_rem = 0;
        self.done = false;
    }

    fn pullChild(self: *ExpandOp) void {
        const n = self.child.nextBatch(self.in_batch);
        self.in_cur = 0;
        self.row_rem = 0;
        self.row_off = 0;
        if (n == 0) {
            self.done = true;
            self.in_len = 0;
            return;
        }
        if (n > self.in_ids.len) {
            self.in_ids = self.a.realloc(self.in_ids, n) catch @panic("Expand: 输入缓冲 OOM");
        }
        @memcpy(self.in_ids[0..n], self.in_batch.cols[0].u32s[0..n]);
        self.in_len = n;
    }

    fn next(ctx: *anyopaque, out: *DataBatch) usize {
        const self: *ExpandOp = @ptrCast(@alignCast(ctx));
        const dsts = out.cols[0].u32s;
        const ws = out.cols[1].f64s;
        while (true) {
            var out_len: usize = 0;
            while (out_len < out.capacity) {
                if (self.row_rem == 0) {
                    if (self.in_cur >= self.in_len) break;
                    const id = self.in_ids[self.in_cur];
                    const deg = self.st.degree(id);
                    if (deg > self.scratch_d.len) {
                        self.scratch_d = self.a.realloc(self.scratch_d, deg) catch @panic("Expand: scratch OOM");
                        self.scratch_w = self.a.realloc(self.scratch_w, deg) catch @panic("Expand: scratch OOM");
                    }
                    if (deg > 0) self.st.expandInto(id, self.scratch_d.ptr, self.scratch_w.ptr);
                    self.row_off = 0;
                    self.row_rem = deg;
                    self.in_cur += 1;
                }
                const take = @min(out.capacity - out_len, self.row_rem);
                @memcpy(dsts[out_len..][0..take], self.scratch_d[self.row_off..][0..take]);
                @memcpy(ws[out_len..][0..take], self.scratch_w[self.row_off..][0..take]);
                out_len += take;
                self.row_off += take;
                self.row_rem -= take;
            }
            out.len = out_len;
            out.cols[0].len = out_len;
            out.cols[1].len = out_len;
            if (out_len > 0) return out_len;
            if (self.done) return 0;
            self.pullChild();
            if (self.in_len == 0 and self.done) return 0;
        }
    }
};

pub fn expandOp(a: std.mem.Allocator, st: Storage, child: Operator, cap: usize) !Operator {
    const in_b = try a.create(DataBatch);
    in_b.* = try DataBatch.init(a, &edge_schema, cap);
    const impl = try a.create(ExpandOp);
    impl.* = .{ .child = child, .st = st, .a = a, .in_batch = in_b };
    return .{ .ctx = impl, .nextFn = ExpandOp.next };
}

// ---------------------------------------------------------------------------
// Filter:colexpr 整批求值 → 原地压缩
// ---------------------------------------------------------------------------

const FilterOp = struct {
    child: Operator,
    pred: *const expr.Expr,
    names: []const []const u8,
    schema: []const batch_mod.ColumnKind,
    compiled: *colexpr.Compiled,

    fn next(ctx: *anyopaque, out: *DataBatch) usize {
        const self: *FilterOp = @ptrCast(@alignCast(ctx));
        while (true) {
            const n = self.child.nextBatch(out);
            if (n == 0) return 0;
            self.compiled.eval(out, n);
            const keep = self.compiled.keep;
            const c0 = out.cols[0];
            const c1 = out.cols[1];
            var k: usize = 0;
            for (0..n) |i| {
                if (!keep[i]) continue;
                switch (c0.kind) {
                    .u32vid => c0.u32s[k] = c0.u32s[i],
                    .i64 => c0.i64s[k] = c0.i64s[i],
                    .f64 => c0.f64s[k] = c0.f64s[i],
                    .boolean => c0.bools[k] = c0.bools[i],
                }
                switch (c1.kind) {
                    .u32vid => c1.u32s[k] = c1.u32s[i],
                    .i64 => c1.i64s[k] = c1.i64s[i],
                    .f64 => c1.f64s[k] = c1.f64s[i],
                    .boolean => c1.bools[k] = c1.bools[i],
                }
                k += 1;
            }
            out.len = k;
            out.cols[0].len = k;
            out.cols[1].len = k;
            if (k > 0) return k;
            // 整批被滤空 → 继续拉
        }
    }
};

pub fn filterOp(
    a: std.mem.Allocator,
    child: Operator,
    pred: *const expr.Expr,
    names: []const []const u8,
    schema: []const batch_mod.ColumnKind,
    cap: usize,
) !Operator {
    const compiled = try a.create(colexpr.Compiled);
    compiled.* = try colexpr.compile(a, pred, names, schema, cap);
    const impl = try a.create(FilterOp);
    impl.* = .{ .child = child, .pred = pred, .names = names, .schema = schema, .compiled = compiled };
    return .{ .ctx = impl, .nextFn = FilterOp.next };
}

// ---------------------------------------------------------------------------
// Dedup:hash(开放寻址)与 bitmap 两种后端(D7 A/B)
// ---------------------------------------------------------------------------

/// 稠密 u32 域的位图集合:一次 test-and-set 代替一次哈希探测
pub const BitmapSet = struct {
    bits: []u64,

    pub fn init(a: std.mem.Allocator, n_bits: usize) !BitmapSet {
        const bits = try a.alloc(u64, (n_bits + 63) / 64);
        @memset(bits, 0);
        return .{ .bits = bits };
    }

    /// 返回插入前是否已存在
    pub inline fn testAndSet(self: *BitmapSet, k: u32) bool {
        const w = k >> 6;
        const mask = @as(u64, 1) << @intCast(k & 63);
        const existed = (self.bits[w] & mask) != 0;
        self.bits[w] |= mask;
        return existed;
    }

    /// 原子变体(Q3 并行的争用对照;M2.3)
    pub inline fn setAtomic(self: *BitmapSet, k: u32) void {
        _ = @atomicRmw(u64, &self.bits[k >> 6], .Or, @as(u64, 1) << @intCast(k & 63), .acq_rel);
    }
};

pub const DedupMode = enum { hash, bitmap };

const DedupOp = struct {
    child: Operator,
    mode: DedupMode,
    set: *VidIndex,
    bitmap: *BitmapSet,

    fn next(ctx: *anyopaque, out: *DataBatch) usize {
        const self: *DedupOp = @ptrCast(@alignCast(ctx));
        while (true) {
            const n = self.child.nextBatch(out);
            if (n == 0) return 0;
            const dsts = out.cols[0].u32s;
            const ws = out.cols[1].f64s;
            var k: usize = 0;
            for (0..n) |i| {
                const dup = switch (self.mode) {
                    .hash => blk: {
                        const key = dsts[i];
                        if (self.set.get(key) != null) break :blk true;
                        _ = self.set.put(key) catch @panic("Dedup: 集合 OOM");
                        break :blk false;
                    },
                    .bitmap => self.bitmap.testAndSet(dsts[i]),
                };
                if (dup) continue;
                dsts[k] = dsts[i];
                ws[k] = ws[i];
                k += 1;
            }
            out.len = k;
            out.cols[0].len = k;
            out.cols[1].len = k;
            if (k > 0) return k;
        }
    }
};

pub fn dedupOp(a: std.mem.Allocator, child: Operator, mode: DedupMode, expected: usize, cap: usize) !Operator {
    _ = cap;
    const set = try a.create(VidIndex);
    set.* = try VidIndex.init(a, @max(16, expected));
    const bitmap = try a.create(BitmapSet);
    bitmap.* = try BitmapSet.init(a, @max(16, expected));
    const impl = try a.create(DedupOp);
    impl.* = .{ .child = child, .mode = mode, .set = set, .bitmap = bitmap };
    return .{ .ctx = impl, .nextFn = DedupOp.next };
}

// ---------------------------------------------------------------------------
// 终端汇聚
// ---------------------------------------------------------------------------

pub fn countBatches(op: Operator, b: *DataBatch) u64 {
    var c: u64 = 0;
    while (true) {
        const n = op.nextBatch(b);
        if (n == 0) break;
        c += n;
    }
    return c;
}

pub const CountSum = struct { count: u64, sum: f64 };

pub fn countSumBatches(op: Operator, b: *DataBatch, col: usize) CountSum {
    var c: u64 = 0;
    var s: f64 = 0;
    while (true) {
        const n = op.nextBatch(b);
        if (n == 0) break;
        c += n;
        const ws = b.cols[col].f64s;
        for (ws[0..n]) |w| s += w;
    }
    return .{ .count = c, .sum = s };
}

// ---------------------------------------------------------------------------
// Q1–Q4 组装
// ---------------------------------------------------------------------------

fn makePred(a: std.mem.Allocator, op: expr.BinaryOp, col: []const u8, v: @import("../value.zig").Value) !*expr.Expr {
    const p = try a.create(expr.Expr);
    p.* = try expr.makeBinary(a, op, .{ .column = col }, .{ .constant = v });
    return p;
}

pub fn q1(a: std.mem.Allocator, st: Storage, age_min: i64, cap: usize) !u64 {
    const b = try a.create(DataBatch);
    b.* = try DataBatch.init(a, &q1_schema, cap);
    const scan = try scanAgeOp(a, st);
    const pred = try makePred(a, .gt, "age", .{ .integer = age_min });
    const f = try filterOp(a, scan, pred, &q1_names, &q1_schema, cap);
    return countBatches(f, b);
}

pub fn q2(a: std.mem.Allocator, st: Storage, seeds: []const u32, w_min: f64, cap: usize) !CountSum {
    const b = try a.create(DataBatch);
    b.* = try DataBatch.init(a, &edge_schema, cap);
    const s = try seedsOp(a, st, seeds);
    const e = try expandOp(a, st, s, cap);
    const pred = try makePred(a, .gt, "weight", .{ .float = w_min });
    const f = try filterOp(a, e, pred, &edge_names, &edge_schema, cap);
    return countSumBatches(f, b, 1);
}

pub fn q3(a: std.mem.Allocator, st: Storage, seeds: []const u32, mode: DedupMode, cap: usize) !u64 {
    const b = try a.create(DataBatch);
    b.* = try DataBatch.init(a, &edge_schema, cap);
    const s = try seedsOp(a, st, seeds);
    const e1 = try expandOp(a, st, s, cap);
    const e2 = try expandOp(a, st, e1, cap);
    const d = try dedupOp(a, e2, mode, st.numVertices(), cap);
    return countBatches(d, b);
}

pub fn q4(a: std.mem.Allocator, st: Storage, seeds: []const u32, cap: usize) !u64 {
    const b = try a.create(DataBatch);
    b.* = try DataBatch.init(a, &edge_schema, cap);
    const s = try seedsOp(a, st, seeds);
    const e1 = try expandOp(a, st, s, cap);
    const e2 = try expandOp(a, st, e1, cap);
    const e3 = try expandOp(a, st, e2, cap);
    return countBatches(e3, b);
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "vec:Q1–Q4 与 ref/volcano 三方一致(手算图,cap=8 压分段路径)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("../graph.zig");
    const volcano = @import("volcano.zig");
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.1, 0.9, 0.5, 0.7, 0.2, 0.6 };
    var ages = [_]i64{ 60, 40, 55, 30, 70 };

    var pg = try graph.PropertyGraph.build(a, &raw, &weights, 1);
    pg.vertex_age = &ages;
    const st = Storage.fromPropertyGraph(&pg);

    const seeds = [_]u32{ 0, 1 };
    const expect = try ref.runAll(a, st, .{ .q2_seeds = &seeds, .q3_seeds = seeds[0..1], .q4_seeds = seeds[0..1] });

    // cap=8:小图也走多段路径,确保分段状态机正确
    try std.testing.expectEqual(expect.q1_count, try q1(a, st, 50, 8));
    const r2 = try q2(a, st, &seeds, 0.5, 8);
    try std.testing.expectEqual(expect.q2_count, r2.count);
    try std.testing.expectEqual(expect.q2_sum, r2.sum);
    try std.testing.expectEqual(expect.q3_distinct, try q3(a, st, seeds[0..1], .hash, 8));
    try std.testing.expectEqual(expect.q3_distinct, try q3(a, st, seeds[0..1], .bitmap, 8));
    try std.testing.expectEqual(expect.q4_paths, try q4(a, st, seeds[0..1], 8));

    // volcano 同图对照
    try std.testing.expectEqual(expect.q3_distinct, try volcano.q3(a, st, seeds[0..1]));
}

test "vec:超级节点跨批分段(度 20,cap 8)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("../graph.zig");
    // 顶点 0 有 20 条出边(0→0..19,含自环),其余点各 1 条回边
    var raw = try a.alloc(graph.RawEdge, 20 + 19);
    var weights = try a.alloc(f64, 20 + 19);
    for (0..20) |i| {
        raw[i] = .{ .src = 0, .dst = @intCast(i) };
        weights[i] = @floatFromInt(i);
    }
    for (20..39) |i| {
        raw[i] = .{ .src = @intCast(i - 19), .dst = 0 };
        weights[i] = 0.5;
    }
    var pg = try graph.PropertyGraph.build(a, raw, weights, 3);
    const st = Storage.fromPropertyGraph(&pg);

    // 展开顶点 0:20 行,跨 3 个 8 容量批,顺序必须完整保留
    const seeds = [_]u32{0};
    const b = try a.create(DataBatch);
    b.* = try DataBatch.init(a, &edge_schema, 8);
    const s = try seedsOp(a, st, &seeds);
    const e = try expandOp(a, st, s, 8);

    var total: usize = 0;
    var sum_w: f64 = 0;
    var expected_next: f64 = 0;
    while (true) {
        const n = e.nextBatch(b);
        if (n == 0) break;
        for (b.cols[1].f64s[0..n]) |w| {
            try std.testing.expectEqual(expected_next, w);
            expected_next += 1;
            sum_w += w;
        }
        total += n;
    }
    try std.testing.expectEqual(@as(usize, 20), total);
    try std.testing.expectEqual(@as(f64, 190), sum_w); // Σ0..19
}

test "vec:随机图上与 ref 对齐(hash/bitmap 双 dedup,cap=13)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("../graph.zig");
    const datagen = @import("../datagen.zig");
    const raw = try datagen.kronecker(a, 8, 6, 99);
    const weights = try a.alloc(f64, raw.len);
    var wr = datagen.Splitmix64.init(5);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;

    var pg = try graph.PropertyGraph.build(a, raw, weights, 6);
    var seeds: [16]u32 = undefined;
    var got: usize = 0;
    outer: for (0..pg.csr.numVertices()) |i| {
        if (pg.csr.degree(@intCast(i)) > 0) {
            seeds[got] = @intCast(pg.csr.vids[i]);
            got += 1;
            if (got == seeds.len) break :outer;
        }
    }
    const st = Storage.fromPropertyGraph(&pg);
    const expect = try ref.runAll(a, st, .{ .q2_seeds = &seeds, .q3_seeds = &seeds, .q4_seeds = seeds[0..4] });

    // cap=13(非 4 倍数,压 SIMD 尾段)
    try std.testing.expectEqual(expect.q1_count, try q1(a, st, 50, 13));
    const r2 = try q2(a, st, &seeds, 0.5, 13);
    try std.testing.expectEqual(expect.q2_count, r2.count);
    try std.testing.expectEqual(expect.q2_sum, r2.sum);
    try std.testing.expectEqual(expect.q3_distinct, try q3(a, st, &seeds, .hash, 13));
    try std.testing.expectEqual(expect.q3_distinct, try q3(a, st, &seeds, .bitmap, 13));
    try std.testing.expectEqual(expect.q4_paths, try q4(a, st, seeds[0..4], 13));
}
