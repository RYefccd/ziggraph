//! M6:图数据库服务端 —— TCP 监听 + 每连接一线程 + 长度前缀协议 + 全链路执行
//!
//!   zig build serve -Doptimize=ReleaseFast -- [--port 8100] [--scale 14] [--kind kronecker]
//!
//! 数据:--demo 在内存生成 Kronecker 图(默认);启动后打印端口,等待客户端。
//! (Store 持久化后端的接线示例见 store_storage.zig;serve 默认走内存图,重启
//!  即重建——持久化服务端形态在 M7 分片时合并)

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

const Config = struct {
    port: u16 = 8100,
    scale: u6 = 14,
    kind: []const u8 = "kronecker",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var cfg = Config{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            cfg.port = std.fmt.parseInt(u16, args[i], 10) catch cfg.port;
        } else if (std.mem.eql(u8, args[i], "--scale") and i + 1 < args.len) {
            i += 1;
            cfg.scale = std.fmt.parseInt(u6, args[i], 10) catch cfg.scale;
        } else if (std.mem.eql(u8, args[i], "--kind") and i + 1 < args.len) {
            i += 1;
            cfg.kind = args[i];
        }
    }

    // 内存图(Demo 模式;持久化版接 Store.recover + StoreStorage)
    const galloc = std.heap.smp_allocator;
    const raw = if (std.mem.eql(u8, cfg.kind, "uniform"))
        try zg.datagen.uniform(galloc, @intCast(@as(usize, 1) << cfg.scale), 16, 42)
    else
        try zg.datagen.kronecker(galloc, cfg.scale, 16, 42);
    const weights = try galloc.alloc(f64, raw.len);
    var wr = zg.datagen.Splitmix64.init(43);
    for (weights) |*x| x.* = @as(f64, @floatFromInt(wr.next() % 1000)) / 1000.0;
    const pg = try galloc.create(zg.graph.PropertyGraph);
    pg.* = try zg.graph.PropertyGraph.build(galloc, raw, weights, 44);
    const st = zg.exec.Storage.fromPropertyGraph(pg);
    const srv_ctx = try galloc.create(ServerCtx);
    srv_ctx.* = .{ .st = st, .gpa = galloc, .io = io };

    // 监听
    var addr = try Io.net.IpAddress.parse("127.0.0.1", cfg.port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    try out.print("ziggraph serve | port={d} n={d} m={d}\n", .{ cfg.port, pg.csr.numVertices(), pg.csr.numEdges() });
    try out.print("ready. 用 zig build q -- 'MATCH (a {{id: 0}})-[:KNOWS*1..1]->(b) RETURN count(b)' 查询\n", .{});
    try out.flush();

    while (true) {
        const conn = server.accept(io) catch |e| {
            try out.print("accept error: {any}\n", .{e});
            try out.flush();
            continue;
        };
        const t = std.Thread.spawn(.{}, handleConn, .{ srv_ctx, conn, io }) catch {
            conn.close(io);
            continue;
        };
        t.detach();
    }
}

const ServerCtx = struct {
    st: zg.exec.Storage,
    gpa: std.mem.Allocator,
    io: Io,
};

fn handleConn(ctx: *ServerCtx, stream: Io.net.Stream, io: Io) void {
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var rdr = stream.reader(io, &rbuf);
    var wtr = stream.writer(io, &wbuf);
    const r = &rdr.interface;
    const w = &wtr.interface;

    while (true) {
        // 请求头
        var hdr: [zg.protocol.req_header_len]u8 = undefined;
        r.readSliceAll(&hdr) catch return; // 连接关闭
        const plen = zg.protocol.decodeRequestHeader(&hdr) catch return;
        // payload
        const query = ctx.gpa.alloc(u8, plen) catch return;
        defer ctx.gpa.free(query);
        r.readSliceAll(query) catch return;

        // 执行(每请求独立 arena;查询处理纯函数)
        var qa = zg.query.QueryArena.init(ctx.gpa);
        defer qa.deinit();
        const resp = zg.protocol.handleQuery(qa.allocator(), ctx.st, query) catch {
            const err_resp = zg.protocol.encodeResponse(ctx.gpa, false, "INTERNAL") catch return;
            defer ctx.gpa.free(err_resp);
            w.writeAll(err_resp) catch return;
            w.flush() catch return;
            continue;
        };

        const frame = zg.protocol.encodeResponse(ctx.gpa, resp.ok, resp.result) catch return;
        defer ctx.gpa.free(frame);
        w.writeAll(frame) catch return;
        w.flush() catch return;
    }
}

test {
    _ = zg;
}
