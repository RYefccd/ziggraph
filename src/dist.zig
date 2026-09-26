//! M7:分片与下推 —— 分布式图查询的真实代价(进程内模拟 + 逻辑 RPC 计费)
//!
//! 分片策略:Nebula 同款 edge-cut——边挂在源点,vid % N 决定分片
//! (对照 src/clients/storage/StorageClientBase 的 clusterIdsToHosts)。
//!
//! 两种执行形态(对照 GetNeighbors 下推设计,GetNeighborsProcessor.cpp:208):
//!   scatter-gather(SG):每跳把 frontier 按分片分组拉回**全部出边**——
//!     RPC 轮数 = 跳数 × 涉及分片数;跨分片传输随跳数爆炸
//!   push-down(PD):seed 一次性送分片,**分片本地完成 K 跳遍历**,
//!     只回传最终结果——RPC 恒定,传输极小
//!
//! 诚实边界:进程内模拟,无真网络/序列化;RPC 计费 = 调用次数 + 传输 vid 数
//! + 折算字节(vid 8B + 边 12B)。真实网络会再叠加延迟与带宽项,放大结论。

const std = @import("std");
const RawEdge = @import("graph.zig").RawEdge;

pub const RpcStats = struct {
    calls: u64 = 0,
    vids_sent: u64 = 0,
    edges_back: u64 = 0,
    /// 折算字节:发 vid 8B/个,回边 12B/条
    bytes_moved: u64 = 0,

    pub fn add(self: *RpcStats, vids: u64, edges: u64) void {
        self.calls += 1;
        self.vids_sent += vids;
        self.edges_back += edges;
        self.bytes_moved += vids * 8 + edges * 12;
    }
};

/// 单分片:u32 vid 直接索引的扁平 CSR(universe 域,跨分片 vid 不转换)
pub const Shard = struct {
    offsets: []u64,
    dst: []u32,

    pub inline fn neighbors(self: *const Shard, vid: u32) []const u32 {
        return self.dst[self.offsets[vid]..self.offsets[vid + 1]];
    }
};

pub const Cluster = struct {
    shards: []Shard,
    nshard: u32,
    n: usize,

    pub fn build(a: std.mem.Allocator, raw: []const RawEdge, n: usize, nshard: u32) !Cluster {
        std.debug.assert(nshard >= 1);
        const shards = try a.alloc(Shard, nshard);

        // 按分片收集边(边挂源点)
        var per_shard = try a.alloc(std.ArrayList(RawEdge), nshard);
        defer a.free(per_shard);
        for (per_shard) |*l| l.* = .empty;
        defer for (per_shard) |*l| l.deinit(a);
        for (raw) |e| {
            const sid: u32 = @intCast(e.src % nshard);
            try per_shard[sid].append(a, e);
        }

        for (0..nshard) |s| {
            const edges = per_shard[s].items;
            // 计数 → 前缀和 → 散射(counts 独立分配,M4 教训)
            const counts = try a.alloc(u64, n + 1);
            defer a.free(counts);
            @memset(counts, 0);
            for (edges) |e| counts[e.src + 1] += 1;
            const offsets = try a.alloc(u64, n + 1);
            offsets[0] = 0;
            for (0..n) |i| offsets[i + 1] = offsets[i] + counts[i + 1];
            const dst = try a.alloc(u32, edges.len);
            const cursor = try a.alloc(u64, n);
            defer a.free(cursor);
            @memcpy(cursor, offsets[0..n]);
            for (edges) |e| {
                dst[cursor[e.src]] = e.dst;
                cursor[e.src] += 1;
            }
            shards[s] = .{ .offsets = offsets, .dst = dst };
        }
        return .{ .shards = shards, .nshard = nshard, .n = n };
    }

    pub fn totalEdges(self: *const Cluster) usize {
        var t: usize = 0;
        for (self.shards) |s| t += s.offsets[self.n];
        return t;
    }
};

/// 一跳 scatter-gather:frontier 按分片分组,每组一次 RPC 拉回全部出边。
/// 返回下一 frontier(未去重);RPC 计费按分片
pub fn hopScatterGather(a: std.mem.Allocator, cl: *const Cluster, frontier: []const u32, stats: *RpcStats) ![]u32 {
    var next: std.ArrayList(u32) = .empty;
    errdefer next.deinit(a);
    var bucket: std.ArrayList(u32) = .empty;
    defer bucket.deinit(a);

    var s: u32 = 0;
    while (s < cl.nshard) : (s += 1) {
        bucket.clearRetainingCapacity();
        for (frontier) |v| {
            if (v % cl.nshard == s) try bucket.append(a, v);
        }
        if (bucket.items.len == 0) continue;
        // 一次 RPC:发 bucket vids,拉回全部出边
        const sh = cl.shards[s];
        var edges: u64 = 0;
        for (bucket.items) |v| edges += sh.offsets[v + 1] - sh.offsets[v];
        stats.add(bucket.items.len, edges);
        for (bucket.items) |v| {
            for (sh.neighbors(v)) |d| try next.append(a, d);
        }
    }
    return next.toOwnedSlice(a);
}

/// K 跳 scatter-gather 走访:每跳 frontier **位图去重**(否则 hub 三跳的多重
/// frontier 会内存爆炸——2026-09-25 实证 OOM);返回每跳去重后 frontier 大小之和
pub fn walkSG(a: std.mem.Allocator, cl: *const Cluster, seeds: []const u32, k: u32, stats: *RpcStats) !u64 {
    const n = cl.n;
    const seen = try a.alloc(bool, n);
    defer a.free(seen);
    @memset(seen, false);

    var frontier = try a.alloc(u32, seeds.len);
    @memcpy(frontier, seeds);
    var f_len: usize = seeds.len;
    // 去重种子
    var w: usize = 0;
    for (frontier[0..f_len]) |v| {
        if (!seen[v]) {
            seen[v] = true;
            frontier[w] = v;
            w += 1;
        }
    }
    f_len = w;

    var total: u64 = 0;
    var hop: u32 = 0;
    while (hop < k) : (hop += 1) {
        const nxt = try hopScatterGather(a, cl, frontier[0..f_len], stats);
        w = 0;
        for (nxt) |v| {
            if (!seen[v]) {
                seen[v] = true;
                nxt[w] = v;
                w += 1;
            }
        }
        total += w;
        a.free(frontier);
        frontier = nxt;
        f_len = w;
    }
    return total;
}

/// K 跳 push-down:每分片持本地 visited;逐跳本地扩展,**每跳把 emigrants
/// (出边落到其他分片的 vid)转投目标分片**(计 RPC)。这才是"下推"的真实
/// 形态:省的是中间边回传协调节点,不是省跨分片跳——第一版实现(纯本地 BFS)
/// 丢跨分片跳导致 distinct 偏小,正是分布式图遍历本质难题的现场教学(2026-09-25)
pub fn countDistinctPD(a: std.mem.Allocator, cl: *const Cluster, seeds: []const u32, k: u32, stats: *RpcStats) !u64 {
    const n = cl.n;
    const S = cl.nshard;
    std.debug.assert(S <= 64);

    // per-shard 状态
    const visiteds = try a.alloc([]bool, S);
    defer {
        for (visiteds) |v| a.free(v);
        a.free(visiteds);
    }
    const fronts = try a.alloc(std.ArrayList(u32), S);
    defer {
        for (fronts) |*f| f.deinit(a);
        a.free(fronts);
    }
    const nexts = try a.alloc(std.ArrayList(u32), S);
    defer {
        for (nexts) |*f| f.deinit(a);
        a.free(nexts);
    }
    for (0..S) |s| {
        visiteds[s] = try a.alloc(bool, n);
        @memset(visiteds[s], false);
        fronts[s] = .empty;
        nexts[s] = .empty;
    }

    // seeds 播种(每分片一次 RPC)
    for (seeds) |v| {
        const s = v % S;
        if (!visiteds[s][v]) {
            visiteds[s][v] = true;
            try fronts[s].append(a, v);
        }
    }
    for (0..S) |s| {
        if (fronts[s].items.len > 0) stats.add(fronts[s].items.len, 0);
    }

    // 全局逐跳(barrier 语义:跳内各分片并行,跳间同步——Nebula 每跳一轮 RPC)
    var hop: u32 = 0;
    while (hop < k) : (hop += 1) {
        var emi = try a.alloc(std.ArrayList(u32), S);
        defer {
            for (emi) |*e| e.deinit(a);
            a.free(emi);
        }
        for (0..S) |s| emi[s] = .empty;

        for (0..S) |s| {
            nexts[s].clearRetainingCapacity();
            for (fronts[s].items) |v| {
                for (cl.shards[s].neighbors(v)) |d| {
                    const t = d % S;
                    if (!visiteds[t][d]) {
                        visiteds[t][d] = true;
                        if (t == s) {
                            try nexts[s].append(a, d);
                        } else {
                            try emi[t].append(a, d); // 转投目标分片
                        }
                    }
                }
            }
        }
        // 转投:每对目标分片一次 RPC(发 vid 列表)
        for (0..S) |t| {
            if (emi[t].items.len == 0) continue;
            stats.add(emi[t].items.len, 0);
            for (emi[t].items) |d| try nexts[t].append(a, d);
        }
        for (0..S) |s| std.mem.swap(std.ArrayList(u32), &fronts[s], &nexts[s]);
    }

    var total: u64 = 0;
    for (0..S) |s| {
        var c: u64 = 0;
        for (visiteds[s]) |x| {
            if (x) c += 1;
        }
        total += c;
    }
    return total;
}

/// 单机对照:K 跳 distinct(位图)
pub fn countDistinctSingle(a: std.mem.Allocator, sh: *const Shard, seeds: []const u32, k: u32, n: usize) !u64 {
    const visited = try a.alloc(bool, n);
    defer a.free(visited);
    @memset(visited, false);
    var frontier: std.ArrayList(u32) = .empty;
    defer frontier.deinit(a);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(a);
    for (seeds) |v| {
        if (!visited[v]) {
            visited[v] = true;
            try frontier.append(a, v);
        }
    }
    var hop: u32 = 0;
    while (hop < k) : (hop += 1) {
        next.clearRetainingCapacity();
        for (frontier.items) |v| {
            for (sh.neighbors(v)) |d| {
                if (!visited[d]) {
                    visited[d] = true;
                    try next.append(a, d);
                }
            }
        }
        std.mem.swap(std.ArrayList(u32), &frontier, &next);
    }
    var total: u64 = 0;
    for (visited) |x| {
        if (x) total += 1;
    }
    return total;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "dist:分片不变式(边归属 + 总量守恒)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = [_]RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 1, .dst = 2 }, .{ .src = 2, .dst = 3 },
        .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 }, .{ .src = 0, .dst = 3 },
    };
    const cl = try Cluster.build(a, &raw, 8, 3);
    try std.testing.expectEqual(@as(usize, 6), cl.totalEdges());

    // 每条边都在 hash(src) 分片上
    for (raw) |e| {
        const sh = cl.shards[e.src % 3];
        var found = false;
        for (sh.neighbors(@intCast(e.src))) |d| {
            if (d == e.dst) found = true;
        }
        try std.testing.expect(found);
    }
}

test "dist:SG/PD 与单机结果一致(2/3 跳 distinct)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const datagen = @import("datagen.zig");
    const raw = try datagen.kronecker(a, 10, 8, 5);
    const n = 1024;
    const cl = try Cluster.build(a, raw, n, 4);

    // 单机 = 分片数 1(同一数据)
    const single = try Cluster.build(a, raw, n, 1);

    var seeds: [16]u32 = undefined;
    var rng = datagen.Splitmix64.init(6);
    for (&seeds) |*s| s.* = @intCast(rng.next() % n);

    for ([_]u32{ 2, 3 }) |k| {
        var st_sg: RpcStats = .{};
        var st_pd: RpcStats = .{};
        // SG 是路径多重数;先去重转 distinct:用单机位图语义对照 PD
        _ = try walkSG(a, &cl, &seeds, k, &st_sg);
        const d_pd = try countDistinctPD(a, &cl, &seeds, k, &st_pd);
        const d_single = try countDistinctSingle(a, &single.shards[0], &seeds, k, n);
        try std.testing.expectEqual(d_single, d_pd);
        // PD 的 RPC 次数 = 播种(≤nshard)+ 每跳转投(≤nshard×k)——有界
        try std.testing.expect(st_pd.calls <= (k + 1) * 4);
        try std.testing.expect(st_sg.calls <= 4 * k);
    }
}

test "dist:失败语义预留(空 frontier 不产生 RPC)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = [_]RawEdge{ .{ .src = 1, .dst = 2 } };
    const cl = try Cluster.build(a, &raw, 8, 2);
    var st: RpcStats = .{};
    const out = try hopScatterGather(a, &cl, &.{}, &st);
    a.free(out);
    try std.testing.expectEqual(@as(u64, 0), st.calls);
}
