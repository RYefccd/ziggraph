//! M1:Nebula 风格 KV 布局的对照实现 —— 照抄 nebula/src/common/utils/NebulaKeyUtils.h
//! 的 edge key 布局,但后端用"排序数组"代替 RocksDB。
//!
//! key 布局(共 32 字节,全部大端以保字节序可比):
//!   [type:1][part:3][src:8][edge_type:4][rank:8][dst:8]
//!   Nebula 实际为 29 字节(part 3B 顶掉 type 的一部分),这里对齐到 32B 方便定长处理。
//!
//! 同一 src 的出边因 key 前缀 (type,part,src) 聚集而连续——这正是 Nebula
//! "出边挂源点前缀下"的设计。与 CSR 的差距剩下:
//!   (a) 定位起点要一次二分(O(log m) 次随机访存)而非一次直接寻址;
//!   (b) 每条边 32B 而非 8B,每条边摊到的 cache line 多 4 倍;
//!   (c) 取 dst 要做大端解码。
//! RocksDB 真实后端还会叠加:block 缓存未命中、bloom、memtable 间接层。
//! 这些留到接 C API 时量化;本实现给出的是"纯布局因素"的下界差距。

const std = @import("std");
const RawEdge = @import("graph.zig").RawEdge;

pub const key_len = 1 + 3 + 8 + 4 + 8 + 8; // 32
const prefix_len = 1 + 3 + 8; // (type, part, src) = 12
const type_byte: u8 = 0x70; // Nebula 的边 key 类型标记
const part_id: u24 = 1; // 单分区

pub const SortedEdgeKv = struct {
    records: [][key_len]u8,

    pub fn build(a: std.mem.Allocator, raw: []const RawEdge) !SortedEdgeKv {
        const records = try a.alloc([key_len]u8, raw.len);
        for (raw, records) |e, *r| fillKey(r, e.src, e.dst);
        std.sort.pdq([key_len]u8, records, {}, lessThan);
        return .{ .records = records };
    }

    pub const Range = struct { lo: usize, hi: usize };

    /// src 的全部出边所在区间:一次上界二分 + 一次下界二分
    pub fn scanSrc(self: *const SortedEdgeKv, src: u32) Range {
        var prefix: [prefix_len]u8 = undefined;
        prefix[0] = type_byte;
        std.mem.writeInt(u24, prefix[1..4], part_id, .big);
        std.mem.writeInt(u64, prefix[4..12], src, .big);
        return .{
            .lo = self.lowerBound(&prefix),
            .hi = self.upperBound(&prefix),
        };
    }

    /// 解出第 i 条记录的 dst(大端解码,模拟 KV 路径上"从 key 取出边端点"的代价)
    pub fn dstAt(self: *const SortedEdgeKv, i: usize) u32 {
        const v = std.mem.readInt(u64, self.records[i][24..32], .big);
        return @intCast(v);
    }

    pub fn numEdges(self: *const SortedEdgeKv) usize {
        return self.records.len;
    }

    // -------------------------------------------------------------------

    fn lessThan(_: void, a: [key_len]u8, b: [key_len]u8) bool {
        return std.mem.order(u8, &a, &b) == .lt;
    }

    pub fn fillKey(out: *[key_len]u8, src: u32, dst: u32) void {
        out[0] = type_byte;
        std.mem.writeInt(u24, out[1..4], part_id, .big);
        std.mem.writeInt(u64, out[4..12], src, .big);
        std.mem.writeInt(i32, out[12..16], 0, .big); // edge_type
        std.mem.writeInt(i64, out[16..24], 0, .big); // rank
        std.mem.writeInt(u64, out[24..32], dst, .big);
    }

    fn lowerBound(self: *const SortedEdgeKv, prefix: *const [prefix_len]u8) usize {
        var lo: usize = 0;
        var hi: usize = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid][0..prefix_len], prefix) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    fn upperBound(self: *const SortedEdgeKv, prefix: *const [prefix_len]u8) usize {
        var lo: usize = 0;
        var hi: usize = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid][0..prefix_len], prefix) != .gt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }
};

/// M2.0:带边属性(value)的排序 KV(DECISIONS D4)。
/// 真实 Nebula 把属性放 KV 的 value;这里 key 32B + f64 value 一起排序搬运,
/// 保留上方 32B 纯 key 版本不动——M1 的布局基线数字不因此失效。
pub const WeightedRecord = struct {
    key: [key_len]u8,
    weight: f64,
};

pub const SortedEdgeKvWeighted = struct {
    records: []WeightedRecord,

    pub fn build(a: std.mem.Allocator, raw: []const RawEdge, weights: []const f64) !SortedEdgeKvWeighted {
        std.debug.assert(raw.len == weights.len);
        const records = try a.alloc(WeightedRecord, raw.len);
        for (raw, weights, records) |e, w, *r| {
            SortedEdgeKv.fillKey(&r.key, e.src, e.dst);
            r.weight = w;
        }
        std.sort.pdq(WeightedRecord, records, {}, recLessThan);
        return .{ .records = records };
    }

    pub const Range = struct { lo: usize, hi: usize };

    pub fn scanSrc(self: *const SortedEdgeKvWeighted, src: u32) Range {
        var prefix: [prefix_len]u8 = undefined;
        prefix[0] = type_byte;
        std.mem.writeInt(u24, prefix[1..4], part_id, .big);
        std.mem.writeInt(u64, prefix[4..12], src, .big);
        return .{ .lo = self.lowerBound(&prefix), .hi = self.upperBound(&prefix) };
    }

    pub fn dstAt(self: *const SortedEdgeKvWeighted, i: usize) u32 {
        const v = std.mem.readInt(u64, self.records[i].key[24..32], .big);
        return @intCast(v);
    }

    pub fn weightAt(self: *const SortedEdgeKvWeighted, i: usize) f64 {
        return self.records[i].weight;
    }

    pub fn numEdges(self: *const SortedEdgeKvWeighted) usize {
        return self.records.len;
    }

    fn recLessThan(_: void, x: WeightedRecord, y: WeightedRecord) bool {
        return std.mem.order(u8, &x.key, &y.key) == .lt;
    }

    fn lowerBound(self: *const SortedEdgeKvWeighted, prefix: *const [prefix_len]u8) usize {
        var lo: usize = 0;
        var hi: usize = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid].key[0..prefix_len], prefix) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    fn upperBound(self: *const SortedEdgeKvWeighted, prefix: *const [prefix_len]u8) usize {
        var lo: usize = 0;
        var hi: usize = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid].key[0..prefix_len], prefix) != .gt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "排序 KV:前缀扫描与 CSR 邻居一致(多重集)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = [_]RawEdge{
        .{ .src = 5, .dst = 7 }, .{ .src = 9, .dst = 5 }, .{ .src = 5, .dst = 9 },
        .{ .src = 0, .dst = 5 }, .{ .src = 5, .dst = 7 },
    };
    const kv = try SortedEdgeKv.build(a, &raw);
    const csr = try @import("graph.zig").Csr.build(a, &raw);

    // key 有序
    var i: usize = 1;
    while (i < kv.records.len) : (i += 1) {
        try std.testing.expect(std.mem.order(u8, &kv.records[i - 1], &kv.records[i]) != .gt);
    }

    // 对每个 src:KV 前缀扫描解出的 dst 集合 == CSR 邻居集合
    for ([_]u32{ 0, 5, 7, 9, 123 }) |vid| {
        const r = kv.scanSrc(vid);
        const nb = csr.neighborsOfVid(vid);
        try std.testing.expectEqual(nb.len, r.hi - r.lo);

        var sum_kv: u64 = 0;
        var k = r.lo;
        while (k < r.hi) : (k += 1) sum_kv += kv.dstAt(k);
        var sum_csr: u64 = 0;
        for (nb) |e| sum_csr += csr.vids[e.dst];
        try std.testing.expectEqual(sum_csr, sum_kv);
    }
}

test "排序 KV:同一 src 的记录连续且可数" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const edges = try a.alloc(RawEdge, 1000);
    var rng = @import("datagen.zig").Splitmix64.init(1);
    for (edges) |*e| {
        e.* = .{ .src = @intCast(rng.next() % 10), .dst = @intCast(rng.next() % 100) };
    }
    const kv = try SortedEdgeKv.build(a, edges);
    try std.testing.expectEqual(@as(usize, 1000), kv.numEdges());

    var counted: usize = 0;
    for (0..10) |vid| {
        const r = kv.scanSrc(@intCast(vid));
        counted += r.hi - r.lo;
        // 区间内每条记录的 src 字段必须真的等于 vid(防止二分边界错位)
        for (kv.records[r.lo..r.hi]) |rec| {
            try std.testing.expectEqual(@as(u64, vid), std.mem.readInt(u64, rec[4..12], .big));
        }
    }
    try std.testing.expectEqual(@as(usize, 1000), counted);
}

/// M2.4(D11):vertex key 空间 —— Nebula 顶点也是 KV。
/// key 布局 type(1)+part(3)+vid(8) 与 edge key 同前缀族;value 携带 age(i64)。
/// 使 KV 后端的 Q1(全表顶点扫描)与 CSR 后端口径一致。
pub const SortedVertexKv = struct {
    pub const Rec = struct { vid: u64, age: i64 };

    records: []Rec, // 按 vid 升序

    pub fn build(a: std.mem.Allocator, recs: []const Rec) !SortedVertexKv {
        const records = try a.alloc(Rec, recs.len);
        @memcpy(records, recs);
        std.sort.pdq(Rec, records, {}, recLess);
        return .{ .records = records };
    }

    pub fn numVertices(self: *const SortedVertexKv) usize {
        return self.records.len;
    }

    /// 顶点 i(按 vid 序)的属性——Q1 全表扫描的列视图
    pub fn ageAt(self: *const SortedVertexKv, i: usize) i64 {
        return self.records[i].age;
    }

    pub fn vidAt(self: *const SortedVertexKv, i: usize) u64 {
        return self.records[i].vid;
    }

    /// 二分定位 vid
    pub fn find(self: *const SortedVertexKv, vid: u64) ?usize {
        var lo: usize = 0;
        var hi: usize = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.records[mid].vid < vid) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < self.records.len and self.records[lo].vid == vid) return lo;
        return null;
    }

    fn recLess(_: void, x: Rec, y: Rec) bool {
        return x.vid < y.vid;
    }
};

test "vertex KV:排序、二分、列扫描" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input = [_]SortedVertexKv.Rec{
        .{ .vid = 30, .age = 3 }, .{ .vid = 10, .age = 1 }, .{ .vid = 20, .age = 2 },
    };
    const vkv = try SortedVertexKv.build(a, &input);
    try std.testing.expectEqual(@as(usize, 3), vkv.numVertices());
    try std.testing.expectEqual(@as(u64, 10), vkv.vidAt(0));
    try std.testing.expectEqual(@as(i64, 2), vkv.ageAt(1));
    try std.testing.expectEqual(@as(?usize, 2), vkv.find(30));
    try std.testing.expectEqual(@as(?usize, null), vkv.find(25));
}
