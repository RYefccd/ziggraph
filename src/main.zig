//! M0 demo:Value、零拷贝编解码、三值逻辑、查询 arena 与"求值零分配"

const std = @import("std");
const Io = std.Io;
const zg = @import("ziggraph");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    try out.print("== ziggraph M0 demo ==\n\n", .{});

    // 查询级 arena:child 用进程级 arena(demo 场景一条查询活整个 main)
    var qa = zg.query.QueryArena.init(init.arena.allocator());
    defer qa.deinit();
    const a = qa.allocator();

    const row = zg.expr.Row{
        .names = &.{ "name", "age", "score", "city" },
        .values = &.{
            .{ .string = "Alice" },
            .{ .integer = 30 },
            .{ .float = 1.5 },
            .null,
        },
    };

    // --- 表达式建树(分配发生在这一阶段)---
    const lhs = try zg.expr.makeBinary(a, .gt, .{ .column = "age" }, .{ .constant = .{ .integer = 25 } });
    const rhs = try zg.expr.makeBinary(a, .ge, try zg.expr.makeBinary(a, .mul, .{ .column = "score" }, .{ .constant = .{ .float = 2.0 } }), .{ .constant = .{ .float = 3.0 } });
    var e1 = try zg.expr.makeBinary(a, .logic_and, lhs, rhs);
    var e2 = try zg.expr.makeBinary(a, .eq, .{ .column = "city" }, .{ .constant = .{ .string = "Shenzhen" } });

    const build_stats = qa.counter.stats;
    try out.print("建树阶段: {d} 次分配, {d} 字节\n", .{ build_stats.alloc_calls, build_stats.total_bytes });

    // --- 求值(应当零分配)---
    const r1 = try zg.expr.eval(&e1, row);
    const r2 = try zg.expr.eval(&e2, row);

    try out.print("(age > 25) AND (score * 2 >= 3.0)  => ", .{});
    try r1.writeTo(out);
    try out.print("\ncity = 'Shenzhen'(city 为 NULL)    => ", .{});
    try r2.writeTo(out);
    try out.print("   <- null 传播,不是 false\n", .{});

    const eval_allocs = qa.counter.stats.alloc_calls - build_stats.alloc_calls;
    try out.print("求值阶段分配次数: {d}(必须为 0)\n\n", .{eval_allocs});

    // --- 编解码 roundtrip:一条路径 ---
    const path: zg.value.Value = .{ .path = .{ .start = 1, .steps = &.{
        .{ .dst = 5, .edge_type = 2, .rank = 0 },
        .{ .dst = 9, .edge_type = 2, .rank = 0 },
    } } };
    const buf = try zg.codec.encodeAlloc(path, a);
    const back = try zg.codec.decode(buf, a);
    try out.print("编码: {d} 字节 => ", .{buf.len});
    try path.writeTo(out);
    try out.print("\n解码(字符串零拷贝借用): ", .{});
    try back.writeTo(out);
    try out.print("\nroundtrip 相等: {}\n", .{zg.value.Value.eql(path, back)});

    try out.flush();
}

test {
    _ = zg;
}
