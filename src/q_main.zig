//! M6:查询客户端
//!
//!   zig build q -- [--port 8100] 'MATCH (a {id: 0})-[:KNOWS*1..1]->(b) RETURN count(b)'
//!   zig build q -- --file query.cql

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var port: u16 = 8100;
    var query: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch port;
        } else if (args[i].len > 0 and args[i][0] != '-') {
            query = args[i];
        }
    }
    const q = query orelse {
        try out.print("用法: ziggraph-q [--port 8100] '<cypher>'\n", .{});
        try out.flush();
        return;
    };

    // 连接
    var addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    // 发请求
    const frame = try zg.protocol.encodeRequest(arena, q);
    {
        var wbuf: [4096]u8 = undefined;
        var wtr = stream.writer(io, &wbuf);
        try wtr.interface.writeAll(frame);
        try wtr.interface.flush();
    }

    // 读响应
    var rbuf: [4096]u8 = undefined;
    var rdr = stream.reader(io, &rbuf);
    const r = &rdr.interface;
    var hdr: [zg.protocol.resp_header_len]u8 = undefined;
    try r.readSliceAll(&hdr);
    const rh = try zg.protocol.decodeResponseHeader(&hdr);
    const result = try arena.alloc(u8, rh.len);
    try r.readSliceAll(result);

    try out.print("{s}{s}\n", .{ if (rh.ok) "" else "ERROR: ", result });
    try out.flush();
}

test {
    _ = zg;
}
