//! M6.3:线协议(长度前缀帧)与查询处理 —— serve/q 两端的共享层
//!
//! 请求帧:[magic 'Z''G' u16][payload_len u32][payload = 查询文本]
//! 响应帧:[status u8][result_len u32][result 文本]
//!
//! handleQuery 是纯函数(Storage + 文本 → 响应文本),协议编解码独立——
//! 两层都可单测;socket 只是字节搬运。

const std = @import("std");
const front = @import("front/mod.zig");
const exec_mod = @import("exec/mod.zig");

pub const magic0: u8 = 'Z';
pub const magic1: u8 = 'G';
pub const req_header_len = 6; // magic(2) + len(4)
pub const resp_header_len = 5; // status(1) + len(4)

pub const Error = error{ BadMagic, Truncated, TooLarge };

pub const max_payload: usize = 1 << 20; // 1MB

pub fn encodeRequest(a: std.mem.Allocator, query: []const u8) ![]u8 {
    const buf = try a.alloc(u8, req_header_len + query.len);
    buf[0] = magic0;
    buf[1] = magic1;
    std.mem.writeInt(u32, buf[2..6], @intCast(query.len), .little);
    @memcpy(buf[req_header_len..], query);
    return buf;
}

/// 就地解析请求头;返回 payload 长度(校验 magic 与上限)
pub fn decodeRequestHeader(hdr: []const u8) Error!usize {
    if (hdr.len < req_header_len) return error.Truncated;
    if (hdr[0] != magic0 or hdr[1] != magic1) return error.BadMagic;
    const len = std.mem.readInt(u32, hdr[2..6], .little);
    if (len > max_payload) return error.TooLarge;
    return len;
}

pub fn encodeResponse(a: std.mem.Allocator, ok: bool, result: []const u8) ![]u8 {
    const buf = try a.alloc(u8, resp_header_len + result.len);
    buf[0] = if (ok) 0 else 1;
    std.mem.writeInt(u32, buf[1..5], @intCast(result.len), .little);
    @memcpy(buf[resp_header_len..], result);
    return buf;
}

pub fn decodeResponseHeader(hdr: []const u8) Error!struct { ok: bool, len: usize } {
    if (hdr.len < resp_header_len) return error.Truncated;
    const len = std.mem.readInt(u32, hdr[1..5], .little);
    if (len > max_payload) return error.TooLarge;
    return .{ .ok = hdr[0] == 0, .len = len };
}

/// 查询处理:文本 → 执行 → 响应文本(纯函数;两端的实质)
pub fn handleQuery(a: std.mem.Allocator, st: exec_mod.Storage, query_text: []const u8) !struct { ok: bool, result: []const u8 } {
    const q = front.cypher.parse(a, query_text) catch |e| {
        return .{ .ok = false, .result = try std.fmt.allocPrint(a, "PARSE_ERROR: {any}", .{e}) };
    };
    var plan = front.plan.planQuery(a, q) catch |e| {
        return .{ .ok = false, .result = try std.fmt.allocPrint(a, "PLAN_ERROR: {any}", .{e}) };
    };
    var stats = [_]front.plan.RuleStat{
        .{ .name = "R1" },
        .{ .name = "R2" },
        .{ .name = "R3" },
    };
    try front.plan.optimize(a, &plan, &stats);
    const r = front.plan.execute(a, &plan, st) catch |e| {
        return .{ .ok = false, .result = try std.fmt.allocPrint(a, "EXEC_ERROR: {any}", .{e}) };
    };
    const result = switch (r) {
        .count => |c| try std.fmt.allocPrint(a, "COUNT={d}", .{c}),
        .rows => |n| try std.fmt.allocPrint(a, "ROWS={d}", .{n}),
    };
    return .{ .ok = true, .result = result };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "protocol:帧 roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const qtext = "MATCH (a)-[:K]->(b) RETURN count(b)";
    const req = try encodeRequest(a, qtext);
    try std.testing.expectEqual(req_header_len + qtext.len, req.len);
    const plen = try decodeRequestHeader(req);
    try std.testing.expectEqual(qtext.len, plen);
    try std.testing.expectEqualSlices(u8, qtext, req[req_header_len..]);

    const resp = try encodeResponse(a, true, "COUNT=42");
    const rh = try decodeResponseHeader(resp);
    try std.testing.expect(rh.ok);
    try std.testing.expectEqual("COUNT=42".len, rh.len);
}

test "protocol:坏 magic / 截断 / 超限" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var bad = try encodeRequest(a, "x");
    bad[0] = 'X';
    try std.testing.expectError(error.BadMagic, decodeRequestHeader(bad));
    try std.testing.expectError(error.Truncated, decodeRequestHeader(bad[0..3]));
    var big = try a.alloc(u8, req_header_len);
    big[0] = 'Z';
    big[1] = 'G';
    std.mem.writeInt(u32, big[2..6], max_payload + 1, .little);
    try std.testing.expectError(error.TooLarge, decodeRequestHeader(big));
}

test "protocol:handleQuery 端到端(手算图)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const graph = @import("graph.zig");
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.9, 0.1, 0.5, 0.7, 0.2, 0.6 };
    const ages = try a.alloc(i64, 5);
    ages[0] = 60;
    ages[1] = 40;
    ages[2] = 55;
    ages[3] = 30;
    ages[4] = 70;
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, &raw, &weights, 1);
    pg.vertex_age = ages;
    const st = exec_mod.Storage.fromPropertyGraph(pg);

    // 1..1 count = deg(0) = 2
    const r1 = try handleQuery(a, st, "MATCH (a {id: 0})-[:KNOWS*1..1]->(b) RETURN count(b)");
    try std.testing.expect(r1.ok);
    try std.testing.expectEqualStrings("COUNT=2", r1.result);

    // WHERE 过滤(age>30):*1..2 → 3(见 M3 手算)
    const r2 = try handleQuery(a, st, "MATCH (a {id: 0})-[:KNOWS*1..2]->(b) WHERE b.age > 30 RETURN count(b)");
    try std.testing.expectEqualStrings("COUNT=3", r2.result);

    // 解析错误 → ok=false
    const r3 = try handleQuery(a, st, "SELECT * FROM t");
    try std.testing.expect(!r3.ok);
}
