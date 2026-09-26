//! M5.1:WAL —— 顺序追加日志 + 三档 fsync 策略 + 撕裂 tail 容忍
//!
//! 记录布局(每条 32B):
//!   [payload_len u32][crc32 u32][payload: lsn u64 + src u32 + dst u32 + weight f64]
//! - len 允许检测"截断 tail"(进程崩溃时最后一条可能只写了一半);
//! - crc32 校验 payload;不合法 → 视为日志终点(崩溃语义:半条丢弃);
//! - lsn 单调递增,snapshot 记录水位,recovery 只重放 > 水位的记录。
//!
//! fsync 三档(SyncPolicy):
//!   each  —— 每次 append 后 file.sync(最耐久,最慢)
//!   batch —— 每 k 次 append 一次 sync(group commit 的同步形态)
//!   none  —— 只 write 到 OS 页缓存(进程崩溃不丢,机器崩溃会丢)
//!
//! 结构纪律:堆分配 + 就地 init(Writer 持自身缓冲,与 QueryArena 同规则)

const std = @import("std");
const Io = std.Io;

pub const SyncPolicy = enum { each, batch, none };

pub const Record = struct {
    /// 由 WALWriter.append 填写(reader 读出);0 = 未关联日志
    lsn: u64 = 0,
    src: u32,
    dst: u32,
    weight: f64,
};

const header_len = 8; // [len u32][crc u32]
pub const payload_len = @sizeOf(u64) + @sizeOf(u32) + @sizeOf(u32) + @sizeOf(f64); // 24

pub const Error = error{ WriteFailed, SyncFailed, OutOfMemory };

pub const WALWriter = struct {
    file: Io.File,
    io: Io,
    w: Io.File.Writer,
    w_buf: []u8,
    gpa: std.mem.Allocator,
    policy: SyncPolicy,
    batch_k: u32,
    batch_count: u32 = 0,
    /// 下一条记录的 lsn(从 1 开始;0 保留给"无记录")
    next_lsn: u64,

    pub fn create(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, policy: SyncPolicy, batch_k: u32, start_lsn: u64) !*WALWriter {
        const file = try dir.createFile(io, path, .{ .truncate = true, .read = false });
        errdefer file.close(io);
        const self = try gpa.create(WALWriter);
        errdefer gpa.destroy(self);
        const w_buf = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(w_buf);
        self.* = .{
            .file = file,
            .io = io,
            .w = undefined,
            .w_buf = w_buf,
            .gpa = gpa,
            .policy = policy,
            .batch_k = @max(1, batch_k),
            .next_lsn = start_lsn + 1,
        };
        self.w = Io.File.Writer.init(file, io, w_buf);
        return self;
    }

    /// 批量追加:逐条编码,一次缓冲刷盘(group commit 的物理形态);
    /// sync 按 policy
    pub fn append(self: *WALWriter, recs: []const Record) Error!void {
        if (recs.len == 0) return;
        var buf: [header_len + payload_len]u8 = undefined;
        for (recs) |r| {
            const lsn = self.next_lsn;
            self.next_lsn += 1;
            var payload: [payload_len]u8 = undefined;
            std.mem.writeInt(u64, payload[0..8], lsn, .little);
            std.mem.writeInt(u32, payload[8..12], r.src, .little);
            std.mem.writeInt(u32, payload[12..16], r.dst, .little);
            std.mem.writeInt(u64, payload[16..24], @bitCast(r.weight), .little);
            std.mem.writeInt(u32, buf[0..4], payload_len, .little);
            std.mem.writeInt(u32, buf[4..8], std.hash.Crc32.hash(&payload), .little);
            @memcpy(buf[header_len..], &payload);
            self.w.interface.writeAll(&buf) catch return error.WriteFailed;
        }
        self.w.interface.flush() catch return error.WriteFailed; // 推到 OS 页缓存
        switch (self.policy) {
            .each => self.sync() catch return error.SyncFailed,
            .batch => {
                self.batch_count += 1;
                if (self.batch_count >= self.batch_k) {
                    self.sync() catch return error.SyncFailed;
                    self.batch_count = 0;
                }
            },
            .none => {},
        }
    }

    pub fn sync(self: *WALWriter) Error!void {
        self.file.sync(self.io) catch return error.SyncFailed;
    }

    pub fn close(self: *WALWriter) void {
        self.w.interface.flush() catch {};
        self.file.close(self.io);
        self.gpa.free(self.w_buf);
        self.gpa.destroy(self);
    }
};

pub const WALReader = struct {
    file: Io.File,
    io: Io,
    r: Io.File.Reader,
    r_buf: []u8,
    gpa: std.mem.Allocator,
    file_len: u64,
    /// 已成功读出的记录数
    count: u64 = 0,

    pub fn open(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !*WALReader {
        const file = dir.openFile(io, path, .{}) catch |e| return e;
        errdefer file.close(io);
        const file_len = file.length(io) catch 0;
        const self = try gpa.create(WALReader);
        errdefer gpa.destroy(self);
        const r_buf = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(r_buf);
        self.* = .{
            .file = file,
            .io = io,
            .r = undefined,
            .r_buf = r_buf,
            .gpa = gpa,
            .file_len = file_len,
        };
        self.r = file.reader(io, r_buf);
        return self;
    }

    /// 迭代下一条;返回 null = 日志终点(EOF 或撕裂/坏记录——crash 语义:半条丢弃)
    pub fn next(self: *WALReader) ?Record {
        var hdr: [header_len]u8 = undefined;
        self.r.interface.readSliceAll(&hdr) catch return null;
        const plen = std.mem.readInt(u32, hdr[0..4], .little);
        const crc = std.mem.readInt(u32, hdr[4..8], .little);
        if (plen != payload_len) return null; // 不认识的记录宽 → 停
        var payload: [payload_len]u8 = undefined;
        self.r.interface.readSliceAll(&payload) catch return null; // 撕裂 tail
        if (std.hash.Crc32.hash(&payload) != crc) return null; // 坏块 → 停
        self.count += 1;
        return .{
            .lsn = std.mem.readInt(u64, payload[0..8], .little),
            .src = std.mem.readInt(u32, payload[8..12], .little),
            .dst = std.mem.readInt(u32, payload[12..16], .little),
            .weight = @bitCast(std.mem.readInt(u64, payload[16..24], .little)),
        };
    }

    /// 最近一条记录的 lsn(= 水位;无记录返回 0)。在 next() 耗尽后调用。
    pub fn lastLsn(self: *WALReader, start_lsn: u64) u64 {
        if (self.count == 0) return 0;
        return start_lsn + self.count - 1;
    }

    pub fn close(self: *WALReader) void {
        self.file.close(self.io);
        self.gpa.free(self.r_buf);
        self.gpa.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "wal:roundtrip + 坏 tail 容忍" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gpa = std.testing.allocator;
    {
        const w = try WALWriter.create(gpa, io, tmp.dir, "test.wal", .each, 1, 0);
        defer w.close();
        try w.append(&.{ .{ .src = 1, .dst = 2, .weight = 0.5 }, .{ .src = 3, .dst = 4, .weight = 1.5 } });
        try w.append(&.{.{ .src = 5, .dst = 6, .weight = 2.5 }});
    }
    {
        const r = try WALReader.open(gpa, io, tmp.dir, "test.wal");
        defer r.close();
        const r1 = r.next().?;
        try std.testing.expectEqual(@as(u32, 1), r1.src);
        const r2 = r.next().?;
        try std.testing.expectEqual(@as(f64, 1.5), r2.weight);
        const r3 = r.next().?;
        try std.testing.expectEqual(@as(u32, 5), r3.src);
        try std.testing.expect(r.next() == null); // EOF
        try std.testing.expectEqual(@as(u64, 3), r.lastLsn(1));
    }
    // 撕裂 tail:截掉最后 10 字节 → 只读出前 2 条
    {
        // 原样复制再截断(tmp dir 无法就地截断,重写一份)
        const r = try WALReader.open(gpa, io, tmp.dir, "test.wal");
        const whole = try r.r.interface.allocRemaining(gpa, .limited(1 << 20));
        r.close();
        defer gpa.free(whole);
        const f2 = try tmp.dir.createFile(io, "torn.wal", .{ .truncate = true });
        {
            var wbuf: [4096]u8 = undefined;
            var fw = f2.writer(io, &wbuf);
            try fw.interface.writeAll(whole[0 .. whole.len - 10]);
            try fw.interface.flush();
        }
        f2.close(io);

        const r2 = try WALReader.open(gpa, io, tmp.dir, "torn.wal");
        defer r2.close();
        try std.testing.expect(r2.next() != null);
        try std.testing.expect(r2.next() != null);
        try std.testing.expect(r2.next() == null); // 第 3 条撕裂 → 停
        try std.testing.expectEqual(@as(u64, 2), r2.lastLsn(1));
    }
}
