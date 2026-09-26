//! M5.2:DeltaStore —— CSR 主干(读优)+ delta 区(写优)+ WAL 持久化 + 快照恢复
//!
//! 蓝图来自 ROADMAP《M1 延伸:CSR + KV 结合布局》:
//!   写:INSERT EDGE → WAL 顺序 append(按 SyncPolicy 落盘)→ 内存 delta 追加(O(1))
//!   读:neighbors(idx) = CSR 连续段 ++ delta 段(两段合并的语义视图)
//!   重整:delta 总量超阈值 → 全量重建 CSR(吸收 delta),delta 清零
//!   恢复:load snapshot(lsn 水位)→ 重放 WAL > 水位的记录进 delta
//!
//! 范围钉死:只有 insertEdge(src,dst,weight);顶点集 = 快照顶点 + WAL 新点
//! (VidIndex 按 universe 预留容量);删除/更新不做。
//!
//! 快照格式(全部 little-endian):
//!   [magic "ZGSN" u32][version u32][lsn u64][n u32][m u64]
//!   [vids n×u64][ages n×i64][offsets (n+1)×u64][dst m×u32][weight m×f64]

const std = @import("std");
const Io = std.Io;
const wal_mod = @import("wal.zig");
const graph_mod = @import("graph.zig");

pub const Rec = wal_mod.Record;

const magic: u32 = 0x4E53475A; // "ZGSN" little-endian
const snap_version: u32 = 1;

const DeltaEdge = struct { dst: u32, weight: f64 };

pub const SnapshotMeta = struct { lsn: u64, n: usize, m: usize };

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// 顶点身份:dense idx ↔ raw vid
    index: graph_mod.VidIndex,
    vids: []u64,
    ages: []i64,
    /// CSR 主干(重建时整体换新)
    offsets: []u64,
    dst: []u32,
    weight: []f64,
    /// delta 区(写路径;按 dense idx)
    delta: []std.ArrayList(DeltaEdge),
    delta_total: usize,
    /// 已应用的最后一个 WAL lsn
    lsn: u64,
    universe: usize,

    pub fn openEmpty(gpa: std.mem.Allocator, io: Io, universe: usize) !*Store {
        return openFromParts(gpa, io, universe, &.{}, &.{}, 0);
    }

    /// 从组件构建(snapshot 恢复的复用入口)
    pub fn openFromParts(
        gpa: std.mem.Allocator,
        io: Io,
        universe: usize,
        vids_in: []const u64,
        ages_in: []const i64,
        lsn: u64,
    ) !*Store {
        std.debug.assert(vids_in.len == ages_in.len);
        const self = try gpa.create(Store);
        errdefer gpa.destroy(self);
        const n = vids_in.len;

        var index = try graph_mod.VidIndex.init(gpa, @max(16, universe * 2));
        errdefer gpa.free(index.keys);
        errdefer gpa.free(index.vals);
        const vids = try gpa.alloc(u64, @max(universe, n));
        const ages = try gpa.alloc(i64, @max(universe, n));
        for (vids[n..]) |*v| v.* = 0;
        for (ages[n..]) |*x| x.* = 0;
        for (vids_in, 0..) |v, i| {
            vids[i] = v;
            _ = try index.put(v);
        }
        for (ages_in, 0..) |x, i| ages[i] = x;

        const offsets = try gpa.alloc(u64, universe + 1);
        @memset(offsets, 0);
        const dst: []u32 = &.{};
        const weight: []f64 = &.{};
        const delta = try gpa.alloc(std.ArrayList(DeltaEdge), @max(universe, n));
        for (delta) |*d| d.* = .empty;

        self.* = .{
            .gpa = gpa,
            .io = io,
            .index = index,
            .vids = vids,
            .ages = ages,
            .offsets = offsets,
            .dst = dst,
            .weight = weight,
            .delta = delta,
            .delta_total = 0,
            .lsn = lsn,
            .universe = universe,
        };
        return self;
    }

    pub fn deinit(self: *Store) void {
        const gpa = self.gpa;
        gpa.free(self.index.keys);
        gpa.free(self.index.vals);
        gpa.free(self.vids);
        gpa.free(self.ages);
        gpa.free(self.offsets);
        gpa.free(self.dst);
        gpa.free(self.weight);
        for (self.delta) |*d| d.deinit(gpa);
        gpa.free(self.delta);
        gpa.destroy(self);
    }

    pub fn numVertices(self: *const Store) usize {
        return self.index.count;
    }

    pub fn indexOfVid(self: *const Store, vid: u64) ?u32 {
        return self.index.get(vid);
    }

    /// CSR 段 + delta 段(合并的语义视图;walk 方式见 neighborsCount)
    pub const NeighborView = struct {
        store: *const Store,
        idx: u32,
        pub fn csrLen(v: NeighborView) usize {
            return @intCast(v.store.offsets[v.idx + 1] - v.store.offsets[v.idx]);
        }
        pub fn deltaLen(v: NeighborView) usize {
            return v.store.delta[v.idx].items.len;
        }
        pub fn total(v: NeighborView) usize {
            return v.csrLen() + v.deltaLen();
        }
    };

    pub fn neighbors(self: *const Store, idx: u32) NeighborView {
        return .{ .store = self, .idx = idx };
    }

    /// 写路径:WAL(按 policy)→ 内存 delta(O(1) 追加)。
    /// 返回结束 lsn。新顶点(未见过 vid)自动追加稠密索引(≤ universe)。
    /// lsn 以 WAL 为准(w= null 的重放路径按条数推进)
    pub fn addEdges(self: *Store, w: ?*wal_mod.WALWriter, recs: []const Rec) !u64 {
        if (w) |wr| try wr.append(recs);
        var next_idx = self.numVertices();
        for (recs) |r| {
            const si = try self.internVid(r.src, &next_idx);
            const di = try self.internVid(r.dst, &next_idx);
            try self.delta[si].append(self.gpa, .{ .dst = di, .weight = r.weight });
            self.delta_total += 1;
        }
        if (w) |wr| {
            self.lsn = wr.next_lsn - 1; // 与日志水位严格一致
        } else {
            self.lsn += recs.len;
        }
        return self.lsn;
    }

    fn internVid(self: *Store, vid: u64, next_idx: *usize) !u32 {
        if (self.index.get(vid)) |i| return i;
        const idx: u32 = @intCast(next_idx.*);
        next_idx.* += 1;
        self.vids[idx] = vid;
        _ = try self.index.put(vid);
        return idx;
    }

    /// 重整:CSR ++ delta 全量重建为新的 CSR(吸收 delta,delta 清零)。
    /// 结构不变式:重建后 neighbors 语义与重建前完全一致(测试钉死)
    pub fn compact(self: *Store) !void {
        if (self.delta_total == 0) return;
        const n = self.numVertices();
        const m_csr: usize = @intCast(self.offsets[n]);
        const m_new = m_csr + self.delta_total;

        // 合并边表(src,dst,weight)——CSR 段展开 + delta 段平铺
        const srcs = try self.gpa.alloc(u32, m_new);
        defer self.gpa.free(srcs);
        const dsts = try self.gpa.alloc(u32, m_new);
        defer self.gpa.free(dsts);
        const ws = try self.gpa.alloc(f64, m_new);
        defer self.gpa.free(ws);
        var k: usize = 0;
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            const lo = self.offsets[idx];
            const cnt = self.offsets[idx + 1] - lo;
            for (0..@intCast(cnt)) |j| {
                srcs[k] = idx;
                dsts[k] = self.dst[lo + j];
                ws[k] = self.weight[lo + j];
                k += 1;
            }
            for (self.delta[idx].items) |d| {
                srcs[k] = idx;
                dsts[k] = d.dst;
                ws[k] = d.weight;
                k += 1;
            }
        }
        std.debug.assert(k == m_new);

        // 计数 → 前缀和 → 散射(与 Csr.build 同法,counts 独立分配——M4 教训)
        const counts = try self.gpa.alloc(u64, self.universe + 1);
        defer self.gpa.free(counts);
        @memset(counts, 0);
        for (srcs) |s| counts[s + 1] += 1;
        const new_offsets = try self.gpa.alloc(u64, self.universe + 1);
        new_offsets[0] = 0;
        for (0..n) |i| new_offsets[i + 1] = new_offsets[i] + counts[i + 1];
        // n' 之后的槽全部 = m_new(空段:intern 新顶点时 CSR 段为零长度)
        for (n..self.universe) |i| new_offsets[i + 1] = new_offsets[n];
        const new_dst = try self.gpa.alloc(u32, m_new);
        const new_w = try self.gpa.alloc(f64, m_new);
        const cursor = try self.gpa.alloc(u64, n);
        defer self.gpa.free(cursor);
        @memcpy(cursor, new_offsets[0..n]);
        for (srcs, dsts, ws) |s, d, wv| {
            new_dst[cursor[s]] = d;
            new_w[cursor[s]] = wv;
            cursor[s] += 1;
        }

        self.gpa.free(self.offsets);
        self.gpa.free(self.dst);
        self.gpa.free(self.weight);
        self.offsets = new_offsets;
        self.dst = new_dst;
        self.weight = new_w;
        for (self.delta) |*d| d.clearRetainingCapacity();
        self.delta_total = 0;
    }

    // -----------------------------------------------------------------
    // 快照与恢复
    // -----------------------------------------------------------------

    pub fn snapshot(self: *Store, dir: Io.Dir, path: []const u8) !SnapshotMeta {
        const io = self.io;
        const n = self.numVertices();
        const m: usize = @intCast(self.offsets[n]);
        const f = try dir.createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        var wbuf: [64 * 1024]u8 = undefined;
        var fw = f.writer(io, &wbuf);
        const w = &fw.interface;

        var hdr: [28]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], magic, .little);
        std.mem.writeInt(u32, hdr[4..8], snap_version, .little);
        std.mem.writeInt(u64, hdr[8..16], self.lsn, .little);
        std.mem.writeInt(u32, hdr[16..20], @intCast(n), .little);
        std.mem.writeInt(u64, hdr[20..28], @intCast(m), .little);
        try w.writeAll(&hdr);
        try w.writeAll(std.mem.sliceAsBytes(self.vids[0..n]));
        try w.writeAll(std.mem.sliceAsBytes(self.ages[0..n]));
        try w.writeAll(std.mem.sliceAsBytes(self.offsets[0 .. n + 1]));
        try w.writeAll(std.mem.sliceAsBytes(self.dst[0..m]));
        try w.writeAll(std.mem.sliceAsBytes(self.weight[0..m]));
        try w.flush();
        try f.sync(io);
        return .{ .lsn = self.lsn, .n = n, .m = m };
    }

    /// 恢复:load 快照 → 重放 WAL 中 lsn > 水位的记录(进 delta)。
    /// 返回重放条数(0 = 快照即是最新)
    pub fn recover(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, snap_path: []const u8, wal: ?*wal_mod.WALReader, universe: usize) !struct { store: *Store, replayed: u64 } {
        const f = try dir.openFile(io, snap_path, .{});
        defer f.close(io);
        const flen = f.length(io) catch 0;
        var rbuf: [64 * 1024]u8 = undefined;
        var fr = f.reader(io, &rbuf);
        const r = &fr.interface;

        var hdr: [28]u8 = undefined;
        try r.readSliceAll(&hdr);
        if (std.mem.readInt(u32, hdr[0..4], .little) != magic) return error.BadSnapshot;
        const lsn = std.mem.readInt(u64, hdr[8..16], .little);
        const n: usize = @intCast(std.mem.readInt(u32, hdr[16..20], .little));
        const m: usize = @intCast(std.mem.readInt(u64, hdr[20..28], .little));
        _ = flen;

        const self = try Store.openFromParts(gpa, io, universe, &.{}, &.{}, lsn);
        errdefer self.deinit();
        // 恢复 vids/ages(顶点身份)
        try r.readSliceAll(std.mem.sliceAsBytes(self.vids[0..n]));
        try r.readSliceAll(std.mem.sliceAsBytes(self.ages[0..n]));
        for (self.vids[0..n]) |v| _ = try self.index.put(v);
        // CSR 主干
        try r.readSliceAll(std.mem.sliceAsBytes(self.offsets[0 .. n + 1]));
        // 尾部槽 = offsets[n](空段;重放 intern 的新顶点 CSR 段为零长度,
        // 漏填会在 neighbors 里 0 - offsets[n] 下溢——2026-09-25 实证)
        for (n..self.universe) |i| self.offsets[i + 1] = self.offsets[n];
        const dst = try gpa.alloc(u32, m);
        try r.readSliceAll(std.mem.sliceAsBytes(dst));
        const weight = try gpa.alloc(f64, m);
        try r.readSliceAll(std.mem.sliceAsBytes(weight));
        self.dst = dst;
        self.weight = weight;

        // 重放 WAL
        var replayed: u64 = 0;
        if (wal) |wr| {
            var batch: std.ArrayList(Rec) = .empty;
            defer batch.deinit(gpa);
            while (wr.next()) |rec| {
                if (rec.lsn <= lsn) continue; // 水位之前,快照已含
                try batch.append(gpa, rec);
                if (batch.items.len >= 4096) {
                    _ = try self.addEdges(null, batch.items);
                    replayed += batch.items.len;
                    batch.clearRetainingCapacity();
                }
            }
            if (batch.items.len > 0) {
                _ = try self.addEdges(null, batch.items);
                replayed += batch.items.len;
            }
        }
        return .{ .store = self, .replayed = replayed };
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "store:delta 可见 + compact 后语义不变" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const store = try Store.openEmpty(a, io, 64);
    defer store.deinit();
    const w = try wal_mod.WALWriter.create(a, io, tmp.dir, "t.wal", .none, 1, 0);
    defer w.close();

    _ = try store.addEdges(w, &.{
        .{ .src = 1, .dst = 2, .weight = 0.5 }, .{ .src = 1, .dst = 3, .weight = 1.5 },
    });
    const idx1 = store.indexOfVid(1).?;
    try std.testing.expectEqual(@as(usize, 2), store.neighbors(idx1).total());

    try store.compact();
    try std.testing.expectEqual(@as(usize, 0), store.delta_total);
    try std.testing.expectEqual(@as(usize, 2), store.neighbors(idx1).total());
    const v = store.neighbors(idx1);
    try std.testing.expectEqual(@as(f64, 0.5), v.store.weight[v.store.offsets[idx1]]);
}

test "store:snapshot + WAL 恢复(kill -9 语义)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const universe = 64;
    // 阶段 1:建 3 条边 → snapshot;再加 2 条(只进 delta+WAL)→"崩溃"(直接丢弃内存)
    const snap_meta: SnapshotMeta = blk: {
        const store = try Store.openEmpty(a, io, universe);
        defer store.deinit();
        const w = try wal_mod.WALWriter.create(a, io, tmp.dir, "r.wal", .each, 1, 0);
        defer w.close();
        _ = try store.addEdges(w, &.{
            .{ .src = 10, .dst = 20, .weight = 1.0 },
            .{ .src = 10, .dst = 30, .weight = 2.0 },
            .{ .src = 20, .dst = 30, .weight = 3.0 },
        });
        // checkpoint 流程:先 compact(把 delta 固化进 CSR)再 snapshot——
        // 快照只含主干;此后的增量靠 WAL 重放(2026-09-25 实证:漏 compact
        // 会让快照丢掉全部 delta,恢复后数据"消失")
        try store.compact();
        break :blk try store.snapshot(tmp.dir, "r.snap");
    };
    {
        const store = try Store.openEmpty(a, io, universe);
        defer store.deinit();
        const w = try wal_mod.WALWriter.create(a, io, tmp.dir, "r.wal", .each, 1, snap_meta.lsn);
        _ = try store.addEdges(w, &.{
            .{ .src = 30, .dst = 40, .weight = 4.0 },
            .{ .src = 40, .dst = 10, .weight = 5.0 },
        });
        w.close();
        try std.testing.expectEqual(snap_meta.lsn + 2, store.lsn);
    }
    // 阶段 2:恢复 = 快照 + 重放 2 条
    {
        const r = try wal_mod.WALReader.open(a, io, tmp.dir, "r.wal");
        defer r.close();
        const rec = try Store.recover(a, io, tmp.dir, "r.snap", r, universe);
        defer rec.store.deinit();
        try std.testing.expectEqual(@as(u64, 2), rec.replayed);
        const s = rec.store;
        // 5 个顶点全部可解析,边全部在(3 快照 + 2 重放)
        for ([_]u64{ 10, 20, 30, 40 }) |vid| {
            try std.testing.expect(s.indexOfVid(vid) != null);
        }
        const idx10 = s.indexOfVid(10).?;
        try std.testing.expectEqual(@as(usize, 2), s.neighbors(idx10).total());
        const idx30 = s.indexOfVid(30).?;
        try std.testing.expectEqual(@as(usize, 1), s.neighbors(idx30).total()); // 30→40(重放)
        const idx40 = s.indexOfVid(40).?;
        try std.testing.expectEqual(@as(usize, 1), s.neighbors(idx40).total()); // 40→10(重放)
    }
}
