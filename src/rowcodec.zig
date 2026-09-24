//! M1:comptime 行编解码 —— 对照 nebula/src/codec/RowWriterV2.h
//!
//! Nebula 的 RowWriterV2 用运行时构建的"定长偏移表 + NULL 位图 + 变长区"。
//! Zig 里 schema 在 comptime 已知,偏移表、位图大小全部编译期算好,
//! encode/decode 展开成直接寻址的读写序列——这就是"comptime 特化"
//! 相对 C++ 泛型 + 运行时偏移表的收益(M2 向量化执行也会用同样手法)。
//!
//! 编码格式(对齐 RowWriterV2 的思想):
//!   [version:1][null 位图][定长区][变长区头 (off,len)×字符串字段][字符串内容]
//! 字符串解码零拷贝,借用输入缓冲。

const std = @import("std");

pub const Error = error{Malformed};

const Kind = enum { int, float, boolean, string };

fn classify(comptime T: type, comptime name: []const u8) Kind {
    return switch (T) {
        i64 => .int,
        f64 => .float,
        bool => .boolean,
        []const u8 => .string,
        ?i64, ?f64, ?bool, ?[]const u8 => classifyBase(T, name),
        else => @compileError("RowCodec: 字段 '" ++ name ++ "' 类型不支持(支持 i64/f64/bool/[]const u8 及其 optional)"),
    };
}

fn classifyBase(comptime T: type, comptime name: []const u8) Kind {
    const info = @typeInfo(T);
    const child = switch (info) {
        .optional => |o| o.child,
        else => T,
    };
    return switch (child) {
        i64 => .int,
        f64 => .float,
        bool => .boolean,
        []const u8 => .string,
        else => @compileError("RowCodec: 字段 '" ++ name ++ "' optional 内层类型不支持"),
    };
}

fn isNullable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => true,
        else => false,
    };
}

fn baseType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn fixedSize(comptime T: type) usize {
    return switch (T) {
        i64 => 8,
        f64 => 8,
        bool => 1,
        else => unreachable,
    };
}

/// 按任意 schema struct 生成的行编解码器
pub fn RowCodec(comptime Schema: type) type {
    const info = @typeInfo(Schema);
    const fields = switch (info) {
        .@"struct" => |s| s.fields,
        else => @compileError("RowCodec: schema 必须是普通 struct"),
    };
    const n = fields.len;
    comptime if (n == 0) @compileError("RowCodec: schema 至少一个字段");

    // ---- comptime 分析:每个字段的类别/可空/定长偏移/变长序号/位图位 ----
    const kinds: [n]Kind = blk: {
        var ks: [n]Kind = undefined;
        inline for (fields, 0..) |f, i| ks[i] = classify(f.type, f.name);
        break :blk ks;
    };
    const nullable: [n]bool = blk: {
        var ns: [n]bool = undefined;
        inline for (fields, 0..) |f, i| ns[i] = isNullable(f.type);
        break :blk ns;
    };
    const fixed_offsets: [n]usize = blk: {
        var os: [n]usize = undefined;
        var cur: usize = 0;
        inline for (fields, 0..) |f, i| {
            if (kinds[i] != .string) {
                os[i] = cur;
                cur += fixedSize(baseType(f.type));
            } else {
                os[i] = 0;
            }
        }
        break :blk os;
    };
    const fixed_bytes = blk: {
        var cur: usize = 0;
        inline for (fields, 0..) |f, i| {
            if (kinds[i] != .string) cur += fixedSize(baseType(f.type));
        }
        break :blk cur;
    };
    const num_nullable = blk: {
        var c: usize = 0;
        inline for (nullable) |x| {
            if (x) c += 1;
        }
        break :blk c;
    };
    const bitmap_bytes = (num_nullable + 7) / 8;
    const header_bytes = 1 + bitmap_bytes;
    const str_fields = blk: {
        var c: usize = 0;
        inline for (kinds) |k| {
            if (k == .string) c += 1;
        }
        break :blk c;
    };
    const var_idx: [n]usize = blk: {
        var vs: [n]usize = undefined;
        var c: usize = 0;
        inline for (fields, 0..) |_, i| {
            vs[i] = 0;
            if (kinds[i] == .string) {
                vs[i] = c;
                c += 1;
            }
        }
        break :blk vs;
    };

    return struct {
        pub const bitmapBytes = bitmap_bytes;
        pub const fixedBytes = fixed_bytes;

        pub fn encodedSize(row: Schema) usize {
            var sz: usize = header_bytes + fixed_bytes + str_fields * 8;
            inline for (fields, 0..) |f, i| {
                if (kinds[i] == .string) {
                    const v = @field(row, f.name);
                    if (nullable[i]) {
                        if (v) |s| sz += s.len;
                    } else {
                        sz += v.len;
                    }
                }
            }
            return sz;
        }

        /// out.len 必须等于 encodedSize(row)(两遍法,零动态缓冲)
        pub fn encode(row: Schema, out: []u8) void {
            std.debug.assert(out.len == encodedSize(row));
            out[0] = 1; // version
            @memset(out[1..][0..bitmap_bytes], 0);

            const fixed_base: usize = header_bytes;
            inline for (fields, 0..) |f, i| {
                const v = @field(row, f.name);
                if (kinds[i] != .string) {
                    const p = fixed_base + fixed_offsets[i];
                    if (nullable[i]) {
                        if (v == null) {
                            setNullBit(out, i);
                        } else {
                            writeFixed(baseType(f.type), out[p..], v.?);
                        }
                    } else {
                        writeFixed(baseType(f.type), out[p..], v);
                    }
                }
            }

            // 变长区:[(off,len)×str_fields][内容]
            const var_base = header_bytes + fixed_bytes;
            var content_off: usize = 0;
            inline for (fields, 0..) |f, i| {
                if (kinds[i] == .string) {
                    const v = @field(row, f.name);
                    const s: ?[]const u8 = if (nullable[i]) v else v;
                    const hd = var_base + var_idx[i] * 8;
                    if (s) |str| {
                        std.mem.writeInt(u32, out[hd..][0..4], @intCast(content_off), .little);
                        std.mem.writeInt(u32, out[hd..][4..8], @intCast(str.len), .little);
                        @memcpy(out[var_base + str_fields * 8 + content_off ..][0..str.len], str);
                        content_off += str.len;
                    } else {
                        setNullBit(out, i);
                        std.mem.writeInt(u32, out[hd..][0..4], 0, .little);
                        std.mem.writeInt(u32, out[hd..][4..8], std.math.maxInt(u32), .little);
                    }
                }
            }
        }

        pub fn encodeAlloc(row: Schema, a: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
            const buf = try a.alloc(u8, encodedSize(row));
            encode(row, buf);
            return buf;
        }

        /// 字符串字段借用 data
        pub fn decode(data: []const u8) Error!Schema {
            if (data.len < header_bytes + fixed_bytes + str_fields * 8) return error.Malformed;
            const fixed_base: usize = header_bytes;
            const var_base = header_bytes + fixed_bytes;
            const content_base = var_base + str_fields * 8;
            const content = data[content_base..];

            var result: Schema = undefined;
            inline for (fields, 0..) |f, i| {
                if (kinds[i] != .string) {
                    if (nullable[i] and isNullBit(data, i)) {
                        @field(result, f.name) = null;
                    } else {
                        const p = fixed_base + fixed_offsets[i];
                        @field(result, f.name) = try readFixed(baseType(f.type), data[p..]);
                    }
                } else {
                    if (nullable[i] and isNullBit(data, i)) {
                        @field(result, f.name) = null;
                    } else {
                        const hd = var_base + var_idx[i] * 8;
                        const off = std.mem.readInt(u32, data[hd..][0..4], .little);
                        const len = std.mem.readInt(u32, data[hd..][4..8], .little);
                        if (len == std.math.maxInt(u32)) return error.Malformed;
                        if (off + len > content.len) return error.Malformed;
                        @field(result, f.name) = content[off..][0..len];
                    }
                }
            }
            return result;
        }

        // ---------------------------------------------------------------

        inline fn setNullBit(out: []u8, comptime i: usize) void {
            const byte = 1 + i / 8;
            out[byte] |= @as(u8, 1) << @intCast(i % 8);
        }

        inline fn isNullBit(data: []const u8, comptime i: usize) bool {
            return (data[1 + i / 8] >> @intCast(i % 8)) & 1 != 0;
        }

        fn writeFixed(comptime T: type, dst: []u8, v: T) void {
            switch (T) {
                i64 => std.mem.writeInt(i64, dst[0..8], v, .little),
                f64 => std.mem.writeInt(u64, dst[0..8], @bitCast(v), .little),
                bool => dst[0] = if (v) 1 else 0,
                else => unreachable,
            }
        }

        fn readFixed(comptime T: type, src: []const u8) Error!T {
            return switch (T) {
                i64 => std.mem.readInt(i64, src[0..8], .little),
                f64 => @as(f64, @bitCast(std.mem.readInt(u64, src[0..8], .little))),
                bool => src[0] != 0,
                else => unreachable,
            };
        }
    };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const Person = struct {
    id: i64,
    age: ?i64,
    score: f64,
    active: bool,
    name: []const u8,
    nickname: ?[]const u8,
};

const Codec = RowCodec(Person);

test "rowcodec:roundtrip 含 null 与变长字段" {
    const gpa = std.testing.allocator;
    const rows = [_]Person{
        .{ .id = 1, .age = 30, .score = 3.5, .active = true, .name = "Alice", .nickname = "Al" },
        .{ .id = 2, .age = null, .score = -0.25, .active = false, .name = "Bob", .nickname = null },
        .{ .id = 3, .age = null, .score = 0.0, .active = false, .name = "", .nickname = null },
    };
    for (rows) |row| {
        const buf = try Codec.encodeAlloc(row, gpa);
        defer gpa.free(buf);
        const back = try Codec.decode(buf);
        try std.testing.expectEqual(row.id, back.id);
        try std.testing.expectEqual(row.age, back.age);
        try std.testing.expectEqual(row.score, back.score);
        try std.testing.expectEqual(row.active, back.active);
        try std.testing.expectEqualStrings(row.name, back.name);
        if (row.nickname) |nn| {
            try std.testing.expectEqualStrings(nn, back.nickname.?);
        } else {
            try std.testing.expect(back.nickname == null);
        }
    }
}

test "rowcodec:字符串零拷贝借用编码缓冲" {
    const gpa = std.testing.allocator;
    const row = Person{ .id = 7, .age = null, .score = 1.0, .active = true, .name = "borrow-me", .nickname = "b" };
    const buf = try Codec.encodeAlloc(row, gpa);
    defer gpa.free(buf);
    const back = try Codec.decode(buf);
    const p = @intFromPtr(back.name.ptr);
    try std.testing.expect(p >= @intFromPtr(buf.ptr) and p < @intFromPtr(buf.ptr + buf.len));
}

test "rowcodec:comptime 常量正确(位图/定长区大小)" {
    // Person 有 2 个可空字段(age, nickname) → 位图 1 字节;
    // 定长区:id 8 + age 8 + score 8 + active 1 = 25 字节
    try std.testing.expectEqual(@as(usize, 1), Codec.bitmapBytes);
    try std.testing.expectEqual(@as(usize, 25), Codec.fixedBytes);
}

test "rowcodec:畸形输入报错" {
    const row = Person{ .id = 1, .age = null, .score = 1.0, .active = true, .name = "xx", .nickname = null };
    const buf = try Codec.encodeAlloc(row, std.testing.allocator);
    defer std.testing.allocator.free(buf);
    try std.testing.expectError(error.Malformed, Codec.decode(buf[0 .. buf.len - 1]));
}
