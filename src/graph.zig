//! M1:内存 CSR 图 —— 对照 nebula 的 KV 布局(src/common/utils/NebulaKeyUtils.h)
//!
//! CSR(compressed sparse row)是读优化的图布局:
//!   offsets[i] .. offsets[i+1) 是顶点 i 的全部出边,在 edges 数组里连续存放;
//!   每条边 8 字节(dst 稠密索引 + 边类型),一次 cache line 装 8 条边。
//! Nebula 的 KV 布局则把出边挂在 key 前缀 (type,part,src) 下——同为"按源点聚集",
//! 但每条边是 ~32B 的 key。两者的遍历差距是 M1 要量化的核心。
//!
//! 注意:dst 存稠密索引(u32)而非原始 VID,这样"dst → 它的 offsets 槽位"
//! 是一次直接寻址,没有哈希——这是 CSR 跳到下一跳快的关键。

const std = @import("std");

/// 原始边:生成器与 KV 存储用原始 VID(u32 域)
pub const RawEdge = struct { src: u32, dst: u32 };

/// CSR 里的压缩边:8 字节
pub const CompactEdge = struct { dst: u32, etype: u32 };

/// VID(u32)→ 稠密索引(u32) 开放寻址哈希,线性探测,负载 < 0.5。
/// 只在 CSR 的边界(建图/外部按 VID 查询)使用;遍历内部不经过它。
pub const VidIndex = struct {
    keys: []u64,
    vals: []u32,
    mask: usize,
    count: u32,

    const EMPTY = std.math.maxInt(u64);

    pub fn init(a: std.mem.Allocator, expected: usize) !VidIndex {
        const cap = std.math.ceilPowerOfTwo(usize, @max(16, expected * 2)) catch
            return error.OutOfMemory;
        const keys = try a.alloc(u64, cap);
        const vals = try a.alloc(u32, cap);
        @memset(keys, EMPTY);
        return .{ .keys = keys, .vals = vals, .mask = cap - 1, .count = 0 };
    }

    inline fn slot(self: *const VidIndex, vid: u64) usize {
        const m = vid *% 0x9E3779B97F4A7C15;
        return @as(usize, @intCast((m >> 40) & self.mask));
    }

    /// 存在则返回已有索引;不存在则分配下一个稠密索引并插入
    pub fn put(self: *VidIndex, vid: u64) !u32 {
        var i = self.slot(vid);
        while (true) {
            if (self.keys[i] == vid) return self.vals[i];
            if (self.keys[i] == EMPTY) {
                if (self.count == self.mask) return error.OutOfMemory; // 满了(构造保证不触发)
                self.keys[i] = vid;
                const idx = self.count;
                self.vals[i] = idx;
                self.count += 1;
                return idx;
            }
            i = (i + 1) & self.mask;
        }
    }

    pub fn get(self: *const VidIndex, vid: u64) ?u32 {
        var i = self.slot(vid);
        while (true) {
            if (self.keys[i] == vid) return self.vals[i];
            if (self.keys[i] == EMPTY) return null;
            i = (i + 1) & self.mask;
        }
    }
};

/// CSR 图。build 后不可移动(内部自引用无,但 slices 生命周期归 allocator)
pub const Csr = struct {
    index: VidIndex,
    /// 稠密索引 → 原始 VID
    vids: []u64,
    /// n+1,offsets[i]..offsets[i+1] 是顶点 i 的出边区间
    offsets: []u64,
    edges: []CompactEdge,

    pub fn build(a: std.mem.Allocator, raw: []const RawEdge) !Csr {
        // 先用临时索引数一遍顶点(拿不到精确 n,只能给上界:2m)
        var index = try VidIndex.init(a, raw.len * 2);
        errdefer a.free(index.keys);
        errdefer a.free(index.vals);

        for (raw) |e| {
            _ = try index.put(e.src);
            _ = try index.put(e.dst);
        }
        const n: usize = index.count;
        const m = raw.len;

        const vids = try a.alloc(u64, n);
        const offsets = try a.alloc(u64, n + 1);
        const edges = try a.alloc(CompactEdge, m);
        errdefer a.free(vids);
        errdefer a.free(offsets);

        // 从索引重建 vids 映射:重放插入顺序太麻烦,直接扫表(vals 即稠密索引)
        @memset(vids, 0);
        for (index.keys, index.vals) |k, v| {
            if (k != VidIndex.EMPTY) vids[v] = k;
        }

        // 计度数 → 前缀和
        @memset(offsets[0 .. n + 1], 0);
        for (raw) |e| offsets[index.get(e.src).?] += 1;
        var sum: u64 = 0;
        for (offsets[0..n], 0..) |*o, i| {
            const d = o.*;
            o.* = sum;
            _ = i;
            sum += d;
        }
        offsets[n] = sum;

        // 游标散射
        const cursor = try a.alloc(u64, n);
        defer a.free(cursor);
        @memcpy(cursor, offsets[0..n]);
        for (raw) |e| {
            const si = index.get(e.src).?;
            const di = index.get(e.dst).?;
            edges[cursor[si]] = .{ .dst = di, .etype = 0 };
            cursor[si] += 1;
        }

        return .{ .index = index, .vids = vids, .offsets = offsets, .edges = edges };
    }

    pub fn numVertices(self: *const Csr) usize {
        return self.vids.len;
    }

    pub fn numEdges(self: *const Csr) usize {
        return self.edges.len;
    }

    pub fn indexOfVid(self: *const Csr, vid: u64) ?u32 {
        return self.index.get(vid);
    }

    /// 按稠密索引取出边区间(遍历热路径,零哈希零分支)
    pub inline fn neighbors(self: *const Csr, idx: u32) []const CompactEdge {
        return self.edges[self.offsets[idx]..self.offsets[idx + 1]];
    }

    /// 按原始 VID 取出边(边界路径,含一次哈希探测)
    pub fn neighborsOfVid(self: *const Csr, vid: u64) []const CompactEdge {
        const idx = self.indexOfVid(vid) orelse return &.{};
        return self.neighbors(idx);
    }

    pub fn degree(self: *const Csr, idx: u32) u64 {
        return self.offsets[idx + 1] - self.offsets[idx];
    }

    /// 稠密边表(与 edges 同序):方向优化 BFS 的反向索引输入(M4)
    pub fn denseEdgeList(self: *const Csr, a: std.mem.Allocator) !struct { src: []u32, dst: []u32 } {
        const m = self.numEdges();
        const src = try a.alloc(u32, m);
        const dst = try a.alloc(u32, m);
        var k: usize = 0;
        for (0..self.numVertices()) |i| {
            const idx: u32 = @intCast(i);
            for (self.neighbors(idx)) |e| {
                src[k] = idx;
                dst[k] = e.dst;
                k += 1;
            }
        }
        return .{ .src = src, .dst = dst };
    }
};

/// M4:反向 CSR(入边索引,dst 聚集,稠密 u32 域)—— DO-BFS 的 pull 侧。
/// 与 Csr 平行:邻接语义反向,布局与代价结构完全一致(8B/边连续扫描)
pub const ReverseCsr = struct {
    offsets: []u64,
    srcs: []u32,
    n: usize,

    pub fn build(a: std.mem.Allocator, ddst: []const u32, dsrc: []const u32, n: usize) !ReverseCsr {
        // counts 独立数组(教训:counts 就地存 offsets[1..] 再做前缀和,
        // 偏移位错半格 → 散射留洞 → srcs 读到未初始化内存,2026-09-25 实证)
        const counts = try a.alloc(u64, n + 1);
        defer a.free(counts);
        @memset(counts, 0);
        for (ddst) |d| counts[d + 1] += 1;

        const offsets = try a.alloc(u64, n + 1);
        offsets[0] = 0;
        for (0..n) |i| offsets[i + 1] = offsets[i] + counts[i + 1];

        const srcs = try a.alloc(u32, dsrc.len);
        const cursor = try a.alloc(u64, n);
        defer a.free(cursor);
        @memcpy(cursor, offsets[0..n]);
        for (ddst, dsrc) |d, s| {
            srcs[cursor[d]] = s;
            cursor[d] += 1;
        }
        return .{ .offsets = offsets, .srcs = srcs, .n = n };
    }

    pub inline fn inNeighbors(self: *const ReverseCsr, idx: u32) []const u32 {
        return self.srcs[self.offsets[idx]..self.offsets[idx + 1]];
    }

    pub fn inDegree(self: *const ReverseCsr, idx: u32) u64 {
        return self.offsets[idx + 1] - self.offsets[idx];
    }
};

/// 属性图(M2.0):CSR 拓扑 + 属性列存。
/// 拓扑保持 8B/边不变(M1 布局数字不失效);边属性与 csr.edges **同序散射**,
/// 顶点属性按稠密索引对齐——"属性列靠 idx 关联 CSR"(Kuzu 同构,见 DECISIONS D4/D5)。
pub const PropertyGraph = struct {
    csr: Csr,
    /// len == csr.edges.len,与 edges 同序(同一次游标散射对齐)
    edge_weight: []f64,
    /// len == numVertices,按稠密索引
    vertex_age: []i64,

    /// weights_in 为输入序权重(与 raw 一一对应);age 由 seed 派生(可覆写)
    pub fn build(a: std.mem.Allocator, raw: []const RawEdge, weights_in: []const f64, age_seed: u64) !PropertyGraph {
        std.debug.assert(weights_in.len == raw.len);
        const csr = try Csr.build(a, raw);

        // 与 Csr.build 的散射逻辑重放同一游标,保证 weight 与 edge 对位
        const n = csr.numVertices();
        const weights = try a.alloc(f64, raw.len);
        const cursor = try a.alloc(u64, n);
        defer a.free(cursor);
        @memcpy(cursor, csr.offsets[0..n]);
        for (raw, weights_in) |e, w| {
            const si = csr.index.get(e.src).?;
            weights[cursor[si]] = w;
            cursor[si] += 1;
        }

        const ages = try a.alloc(i64, n);
        var rng = @import("datagen.zig").Splitmix64.init(age_seed);
        for (ages) |*x| x.* = @intCast(rng.next() % 100);

        return .{ .csr = csr, .edge_weight = weights, .vertex_age = ages };
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "VidIndex:插入、去重、冲突探测" {
    var idx = try VidIndex.init(std.testing.allocator, 4);
    defer std.testing.allocator.free(idx.keys);
    defer std.testing.allocator.free(idx.vals);

    const a = try idx.put(100);
    const b = try idx.put(200);
    const a2 = try idx.put(100); // 重复 → 同一稠密索引
    try std.testing.expectEqual(a, a2);
    try std.testing.expect(a != b);
    try std.testing.expectEqual(a, idx.get(100).?);
    try std.testing.expectEqual(b, idx.get(200).?);
    try std.testing.expect(idx.get(999) == null);
    try std.testing.expectEqual(@as(u32, 2), idx.count);
}

test "CSR:邻居与输入边集一致(多重集)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = [_]RawEdge{
        .{ .src = 5, .dst = 7 }, .{ .src = 5, .dst = 9 }, .{ .src = 5, .dst = 7 },
        .{ .src = 9, .dst = 5 }, .{ .src = 0, .dst = 5 },
    };
    var csr = try Csr.build(a, &raw);
    try std.testing.expectEqual(@as(usize, 4), csr.numVertices());
    try std.testing.expectEqual(@as(usize, 5), csr.numEdges());

    // 顶点 5 的出边 = {7, 9, 7}(多重集)
    const nb = csr.neighborsOfVid(5);
    try std.testing.expectEqual(@as(usize, 3), nb.len);
    var seen7: usize = 0;
    var seen9: usize = 0;
    for (nb) |e| {
        const v = csr.vids[e.dst];
        if (v == 7) seen7 += 1;
        if (v == 9) seen9 += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), seen7);
    try std.testing.expectEqual(@as(usize, 1), seen9);

    // 度数总和 == 边数;offsets 是前缀和(稠密索引按插入顺序:5→0, 7→1, 9→2, 0→3)
    var total: u64 = 0;
    for (0..csr.numVertices()) |i| total += csr.degree(@intCast(i));
    try std.testing.expectEqual(@as(u64, 5), total);
    try std.testing.expectEqualSlices(u64, &[_]u64{ 0, 3, 3, 4, 5 }, csr.offsets[0..5]);

    // 不存在的顶点 → 空邻接
    try std.testing.expectEqual(@as(usize, 0), csr.neighborsOfVid(12345).len);
}

