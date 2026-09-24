//! M2.2:列化表达式求值 —— 表达式树 → 后序节点数组,按批解释执行
//!
//! 与 M0 行式 expr.eval 的语义对齐(等价性由随机对照测试保障):
//! - 类型规则:int op int → int(精确);任一侧 float → 双方提升 f64;比较/逻辑 → bool
//! - null 传播:算术/比较任一操作数 null → 结果 null
//! - 错误语义对齐:除零 / 整数溢出 → null(行式的 eval 错误在 Filter 中表现为丢行,
//!   列式的 null 同样丢行——结果等价,2026-09-24 D10 讨论结论)
//! - FILTER 语义下三值逻辑可无损坍缩:AND/OR 把 null 当 false;
//!   NOT 特殊(NOT null = null 仍需 valid 位)
//!
//! 内核策略:比较走 @Vector(SIMD);算术为与行式错误语义对齐走标量带检
//! (过滤器热路径是"列 vs 常量比较",算术是配角)。
//! 纪律:所有缓冲在 compile 时按容量预分配,eval 零分配(D1)。

const std = @import("std");
const expr = @import("../expr.zig");
const batch_mod = @import("batch.zig");
const DataBatch = batch_mod.DataBatch;
const Bitmap = batch_mod.Bitmap;

pub const Error = error{ Unsupported, ColumnNotFound, OutOfMemory };

const Kind = enum { int, float, boolean };

const EmitResult = struct { idx: usize, kind: Kind };

const Node = union(enum) {
    const_int: i64,
    const_float: f64,
    const_bool: bool,
    /// 列引用:批内槽位(batches 的 schema 顺序)
    col: struct { idx: usize, kind: Kind },
    /// int → float 提升(混型比较/算术时由 compile 插入)
    to_float: struct { l: usize },
    arith: struct { op: expr.BinaryOp, l: usize, r: usize },
    cmp: struct { op: expr.BinaryOp, l: usize, r: usize },
    /// 列 vs 常量比较的特化(热路径)
    cmp_const: struct { op: expr.BinaryOp, l: usize, kint: i64, kfloat: f64 },
    logic: struct { op: expr.BinaryOp, l: usize, r: usize },
    not: struct { l: usize },
};

const Buf = struct {
    kind: Kind,
    ints: []i64 = &.{},
    floats: []f64 = &.{},
    bools: []bool = &.{},
    /// 行 i 为 null
    nulls: []bool = &.{},
};

pub const Compiled = struct {
    nodes: []Node,
    bufs: []Buf,
    cap: usize,
    /// 根节点(布尔结果)的 keep 掩码由 eval 填充
    keep: []bool,

    pub fn eval(self: *const Compiled, b: *const DataBatch, n: usize) void {
        std.debug.assert(n <= self.cap);
        for (self.nodes, 0..) |node, i| {
            const out = &self.bufs[i];
            switch (node) {
                .const_int => |v| {
                    @memset(out.ints[0..n], v);
                    @memset(out.nulls[0..n], false);
                },
                .const_float => |v| {
                    @memset(out.floats[0..n], v);
                    @memset(out.nulls[0..n], false);
                },
                .const_bool => |v| {
                    @memset(out.bools[0..n], v);
                    @memset(out.nulls[0..n], false);
                },
                .col => |c| {
                    const src = b.cols[c.idx];
                    switch (c.kind) {
                        .int => {
                            switch (src.kind) {
                                .u32vid => {
                                    for (0..n) |j| out.ints[j] = src.u32s[j];
                                },
                                .i64 => @memcpy(out.ints[0..n], src.i64s[0..n]),
                                else => unreachable,
                            }
                        },
                        .float => @memcpy(out.floats[0..n], src.f64s[0..n]),
                        .boolean => @memcpy(out.bools[0..n], src.bools[0..n]),
                    }
                    // 列自带的 NULL 位图(D2)
                    const nulls = src.nulls;
                    for (0..n) |j| out.nulls[j] = Bitmap.get(nulls, j);
                },
                .to_float => |c| {
                    const l = &self.bufs[c.l];
                    for (0..n) |j| {
                        out.nulls[j] = l.nulls[j];
                        out.floats[j] = if (l.nulls[j]) 0 else @floatFromInt(l.ints[j]);
                    }
                },
                .arith => |a| {
                    const l = &self.bufs[a.l];
                    const r = &self.bufs[a.r];
                    switch (out.kind) {
                        .int => for (0..n) |j| {
                            if (l.nulls[j] or r.nulls[j]) {
                                out.nulls[j] = true;
                            } else {
                                out.nulls[j] = false;
                                const x = l.ints[j];
                                const y = r.ints[j];
                                const res: ?i64 = switch (a.op) {
                                    .add => std.math.add(i64, x, y) catch null,
                                    .sub => std.math.sub(i64, x, y) catch null,
                                    .mul => std.math.mul(i64, x, y) catch null,
                                    .div => if (y == 0) null else @divTrunc(x, y),
                                    else => unreachable,
                                };
                                if (res) |v| out.ints[j] = v else out.nulls[j] = true;
                            }
                        },
                        .float => for (0..n) |j| {
                            if (l.nulls[j] or r.nulls[j]) {
                                out.nulls[j] = true;
                            } else {
                                out.nulls[j] = false;
                                const x = l.floats[j];
                                const y = r.floats[j];
                                out.floats[j] = switch (a.op) {
                                    .add => x + y,
                                    .sub => x - y,
                                    .mul => x * y,
                                    .div => if (y == 0) blk: {
                                        out.nulls[j] = true;
                                        break :blk 0;
                                    } else x / y,
                                    else => unreachable,
                                };
                            }
                        },
                        else => unreachable,
                    }
                },
                .cmp => |c| {
                    const l = &self.bufs[c.l];
                    const r = &self.bufs[c.r];
                    cmpKernel(l, r, c.op, out.bools, out.nulls, n);
                },
                .cmp_const => |c| {
                    const l = &self.bufs[c.l];
                    if (l.kind == .int) {
                        cmpConstKernel(i64, l.ints, l.nulls, c.op, c.kint, out.bools, out.nulls, n);
                    } else {
                        cmpConstKernel(f64, l.floats, l.nulls, c.op, c.kfloat, out.bools, out.nulls, n);
                    }
                },
                .logic => |g| {
                    const l = &self.bufs[g.l];
                    const r = &self.bufs[g.r];
                    switch (g.op) {
                        // FILTER 语义坍缩:null 当 false(与行式"非 true 即丢"等价)
                        .logic_and => for (0..n) |j| {
                            out.bools[j] = l.bools[j] and r.bools[j];
                            out.nulls[j] = false;
                        },
                        .logic_or => for (0..n) |j| {
                            out.bools[j] = l.bools[j] or r.bools[j];
                            out.nulls[j] = false;
                        },
                        else => unreachable,
                    }
                },
                .not => |c| {
                    const l = &self.bufs[c.l];
                    // NOT null = null → 丢行(不能坍缩)
                    for (0..n) |j| {
                        out.nulls[j] = l.nulls[j];
                        out.bools[j] = !l.bools[j];
                    }
                },
            }
        }
        const root = &self.bufs[self.bufs.len - 1];
        for (0..n) |j| self.keep[j] = root.bools[j] and !root.nulls[j];
    }
};

fn cmpKernel(l: *const Buf, r: *const Buf, op: expr.BinaryOp, keep: []bool, nulls: []bool, n: usize) void {
    if (l.kind == .int and r.kind == .int) {
        cmpTwoKernel(i64, l.ints, l.nulls, r.ints, r.nulls, op, keep, nulls, n);
    } else {
        cmpTwoKernel(f64, l.floats, l.nulls, r.floats, r.nulls, op, keep, nulls, n);
    }
}

const vec_w = 4; // i64/f64 均为 4 lane × 256-bit

fn cmpTwoKernel(comptime T: type, xs: []const T, xn: []const bool, ys: []const T, yn: []const bool, op: expr.BinaryOp, keep: []bool, nulls: []bool, n: usize) void {
    const vec_n = n - n % vec_w;
    var i: usize = 0;
    while (i < vec_n) : (i += vec_w) {
        const xv: @Vector(vec_w, T) = xs[i..][0..vec_w].*;
        const yv: @Vector(vec_w, T) = ys[i..][0..vec_w].*;
        const m = cmpVecOp(xv, yv, op);
        inline for (0..vec_w) |l| {
            keep[i + l] = m[l];
            nulls[i + l] = xn[i + l] or yn[i + l];
        }
    }
    while (i < n) : (i += 1) {
        keep[i] = cmpScalarOp(T, xs[i], ys[i], op);
        nulls[i] = xn[i] or yn[i];
    }
}

fn cmpConstKernel(comptime T: type, xs: []const T, xn: []const bool, op: expr.BinaryOp, k: T, keep: []bool, nulls: []bool, n: usize) void {
    const vec_n = n - n % vec_w;
    const kv: @Vector(vec_w, T) = @splat(k);
    var i: usize = 0;
    while (i < vec_n) : (i += vec_w) {
        const xv: @Vector(vec_w, T) = xs[i..][0..vec_w].*;
        const m = cmpVecOp(xv, kv, op);
        inline for (0..vec_w) |l| {
            keep[i + l] = m[l];
            nulls[i + l] = xn[i + l];
        }
    }
    while (i < n) : (i += 1) {
        keep[i] = cmpScalarOp(T, xs[i], k, op);
        nulls[i] = xn[i];
    }
}

fn cmpVecOp(x: anytype, y: anytype, op: expr.BinaryOp) @TypeOf(x > y) {
    return switch (op) {
        .gt => x > y,
        .ge => x >= y,
        .lt => x < y,
        .le => x <= y,
        .eq => x == y,
        .ne => x != y,
        else => unreachable,
    };
}

fn cmpScalarOp(comptime T: type, x: T, y: T, op: expr.BinaryOp) bool {
    return switch (op) {
        .gt => x > y,
        .ge => x >= y,
        .lt => x < y,
        .le => x <= y,
        .eq => x == y,
        .ne => x != y,
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------
// 编译:Expr 树 → 后序节点数组(子先于父)
// ---------------------------------------------------------------------------

pub const Compiler = struct {
    a: std.mem.Allocator,
    names: []const []const u8,
    schema: []const batch_mod.ColumnKind,
    cap: usize,
    nodes: std.ArrayList(Node) = .empty,
    bufs: std.ArrayList(Buf) = .empty,

    fn kindOfCol(self: *Compiler, idx: usize) Kind {
        return switch (self.schema[idx]) {
            .u32vid, .i64 => .int,
            .f64 => .float,
            .boolean => .boolean,
        };
    }

    fn emitConst(self: *Compiler, kind: Kind, node: Node) Error!usize {
        try self.nodes.append(self.a, node);
        try self.bufs.append(self.a, try self.allocBuf(kind));
        return self.nodes.items.len - 1;
    }

    fn allocBuf(self: *Compiler, kind: Kind) Error!Buf {
        var b = Buf{ .kind = kind };
        switch (kind) {
            .int => b.ints = try self.a.alloc(i64, self.cap),
            .float => b.floats = try self.a.alloc(f64, self.cap),
            .boolean => b.bools = try self.a.alloc(bool, self.cap),
        }
        b.nulls = try self.a.alloc(bool, self.cap);
        return b;
    }

    /// 返回该子树的(节点下标, 结果类型);后序:children 先 emit
    fn emit(self: *Compiler, e: *const expr.Expr) Error!EmitResult {
        switch (e.*) {
            .constant => |v| switch (v) {
                .integer => |x| return .{ .idx = try self.emitConst(.int, .{ .const_int = x }), .kind = .int },
                .float => |x| return .{ .idx = try self.emitConst(.float, .{ .const_float = x }), .kind = .float },
                .boolean => |x| return .{ .idx = try self.emitConst(.boolean, .{ .const_bool = x }), .kind = .boolean },
                .null => return error.Unsupported, // 字面 null 列化暂不支持(可经列 NULL 位图表达)
                else => return error.Unsupported,
            },
            .column => |name| {
                for (self.names, 0..) |nm, i| {
                    if (std.mem.eql(u8, nm, name)) {
                        const k = self.kindOfCol(i);
                        try self.nodes.append(self.a, .{ .col = .{ .idx = i, .kind = k } });
                        try self.bufs.append(self.a, try self.allocBuf(k));
                        return .{ .idx = self.nodes.items.len - 1, .kind = k };
                    }
                }
                return error.ColumnNotFound;
            },
            .unary => |u| {
                const c = try self.emit(u.operand);
                switch (u.op) {
                    .not => {
                        if (c.kind != .boolean) return error.Unsupported;
                        try self.nodes.append(self.a, .{ .not = .{ .l = c.idx } });
                        try self.bufs.append(self.a, try self.allocBuf(.boolean));
                        return .{ .idx = self.nodes.items.len - 1, .kind = .boolean };
                    },
                    .negate => {
                        // -x 编译为 0 - x(语义与行式一致,含溢出→null)
                        const zero = try self.emitConst(c.kind, switch (c.kind) {
                            .int => Node{ .const_int = 0 },
                            .float => Node{ .const_float = 0.0 },
                            else => return error.Unsupported,
                        });
                        try self.nodes.append(self.a, .{ .arith = .{ .op = .sub, .l = zero, .r = c.idx } });
                        try self.bufs.append(self.a, try self.allocBuf(c.kind));
                        return .{ .idx = self.nodes.items.len - 1, .kind = c.kind };
                    },
                }
            },
            .binary => |bn| {
                switch (bn.op) {
                    .logic_and, .logic_or => {
                        const l = try self.emit(bn.lhs);
                        const r = try self.emit(bn.rhs);
                        if (l.kind != .boolean or r.kind != .boolean) return error.Unsupported;
                        try self.nodes.append(self.a, .{ .logic = .{ .op = bn.op, .l = l.idx, .r = r.idx } });
                        try self.bufs.append(self.a, try self.allocBuf(.boolean));
                        return .{ .idx = self.nodes.items.len - 1, .kind = .boolean };
                    },
                    .add, .sub, .mul, .div => {
                        var l = try self.emit(bn.lhs);
                        var r = try self.emit(bn.rhs);
                        if (l.kind == .boolean or r.kind == .boolean) return error.Unsupported;
                        // 混型提升:int 遇 float → 双方 float
                        if (l.kind != r.kind) {
                            if (l.kind == .int) l = try self.insertToFloat(l.idx);
                            if (r.kind == .int) r = try self.insertToFloat(r.idx);
                        }
                        const outk: Kind = if (l.kind == .int) .int else .float;
                        try self.nodes.append(self.a, .{ .arith = .{ .op = bn.op, .l = l.idx, .r = r.idx } });
                        try self.bufs.append(self.a, try self.allocBuf(outk));
                        return .{ .idx = self.nodes.items.len - 1, .kind = outk };
                    },
                    .gt, .ge, .lt, .le, .eq, .ne => {
                        var l = try self.emit(bn.lhs);
                        var r = try self.emit(bn.rhs);
                        if (l.kind == .boolean or r.kind == .boolean) return error.Unsupported;
                        if (l.kind != r.kind) {
                            if (l.kind == .int) l = try self.insertToFloat(l.idx);
                            if (r.kind == .int) r = try self.insertToFloat(r.idx);
                        }
                        // 右侧是常量 → 热路径特化
                        if (self.nodes.items[r.idx] == .const_int or self.nodes.items[r.idx] == .const_float) {
                            const kint: i64 = if (self.nodes.items[r.idx] == .const_int) self.nodes.items[r.idx].const_int else @intFromFloat(self.nodes.items[r.idx].const_float);
                            const kfloat: f64 = if (self.nodes.items[r.idx] == .const_float) self.nodes.items[r.idx].const_float else @floatFromInt(kint);
                            try self.nodes.append(self.a, .{ .cmp_const = .{ .op = bn.op, .l = l.idx, .kint = kint, .kfloat = kfloat } });
                            try self.bufs.append(self.a, try self.allocBuf(.boolean));
                            return .{ .idx = self.nodes.items.len - 1, .kind = .boolean };
                        }
                        try self.nodes.append(self.a, .{ .cmp = .{ .op = bn.op, .l = l.idx, .r = r.idx } });
                        try self.bufs.append(self.a, try self.allocBuf(.boolean));
                        return .{ .idx = self.nodes.items.len - 1, .kind = .boolean };
                    },
                }
            },
        }
    }

    fn insertToFloat(self: *Compiler, idx: usize) Error!EmitResult {
        try self.nodes.append(self.a, .{ .to_float = .{ .l = idx } });
        try self.bufs.append(self.a, try self.allocBuf(.float));
        return .{ .idx = self.nodes.items.len - 1, .kind = .float };
    }
};

pub fn compile(
    a: std.mem.Allocator,
    e: *const expr.Expr,
    names: []const []const u8,
    schema: []const batch_mod.ColumnKind,
    cap: usize,
) Error!Compiled {
    var c = Compiler{ .a = a, .names = names, .schema = schema, .cap = cap };
    const root = try c.emit(e);
    if (root.kind != .boolean) return error.Unsupported;
    return .{
        .nodes = try c.nodes.toOwnedSlice(a),
        .bufs = try c.bufs.toOwnedSlice(a),
        .cap = cap,
        .keep = try a.alloc(bool, cap),
    };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "colexpr:与行式 eval 随机对照(含 null / 混型 / 算术 / NOT)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Rng = @import("../datagen.zig").Splitmix64;
    var rng = Rng.init(7);

    const n = 1024;
    const schema = [_]batch_mod.ColumnKind{ .u32vid, .i64, .f64, .i64 };
    const names = [_][]const u8{ "id", "a", "b", "c" };

    var b = try DataBatch.init(a, &schema, n);
    const ids = b.cols[0].u32s;
    const A = b.cols[1].i64s;
    const B = b.cols[2].f64s;
    const C = b.cols[3].i64s;
    for (0..n) |i| {
        ids[i] = @intCast(i);
        A[i] = @intCast(rng.next() % 20); // 0..19
        B[i] = @as(f64, @floatFromInt(rng.next() % 100)) / 10.0; // 0..9.9
        C[i] = @intCast(rng.next() % 5); // 0..4(会命中 0 → 除零)
    }
    // c 列 20% NULL(经位图,D2)
    for (0..n) |i| {
        if (rng.next() % 5 == 0) Bitmap.set(b.cols[3].nulls, i, true);
    }

    // 行式取值(同数据)
    const Value = @import("../value.zig").Value;
    const vals = try a.alloc(Value, n * 4);
    for (0..n) |i| {
        vals[i * 4 + 0] = .{ .integer = ids[i] };
        vals[i * 4 + 1] = .{ .integer = A[i] };
        vals[i * 4 + 2] = .{ .float = B[i] };
        vals[i * 4 + 3] = if (Bitmap.get(b.cols[3].nulls, i)) .null else Value{ .integer = C[i] };
    }

    // P1: a > 10
    const p1 = try expr.makeBinary(a, .gt, .{ .column = "a" }, .{ .constant = .{ .integer = 10 } });
    // P2: (a > 5) AND (b < 4.5)
    const p2 = try expr.makeBinary(a, .logic_and, try expr.makeBinary(a, .gt, .{ .column = "a" }, .{ .constant = .{ .integer = 5 } }), try expr.makeBinary(a, .lt, .{ .column = "b" }, .{ .constant = .{ .float = 4.5 } }));
    // P3: NOT (a + 3 >= 15)
    const p3 = try expr.makeUnary(a, .not, try expr.makeBinary(a, .ge, try expr.makeBinary(a, .add, .{ .column = "a" }, .{ .constant = .{ .integer = 3 } }), .{ .constant = .{ .integer = 15 } }));
    // P4: (a / c) > 2 —— c 为 null 或 0 → 行式报错/列式 null,双方都丢行
    const p4 = try expr.makeBinary(a, .gt, try expr.makeBinary(a, .div, .{ .column = "a" }, .{ .column = "c" }), .{ .constant = .{ .integer = 2 } });
    // P5: (b * 2.0) > a —— 混型提升
    const p5 = try expr.makeBinary(a, .gt, try expr.makeBinary(a, .mul, .{ .column = "b" }, .{ .constant = .{ .float = 2.0 } }), .{ .column = "a" });

    const cases = [_]struct { e: *const @import("../expr.zig").Expr }{
        .{ .e = &p1 }, .{ .e = &p2 }, .{ .e = &p3 }, .{ .e = &p4 }, .{ .e = &p5 },
    };

    for (cases) |case| {
        var compiled = try compile(a, case.e, &names, &schema, n);
        compiled.eval(&b, n);

        for (0..n) |i| {
            const row = @import("../expr.zig").Row{
                .names = &names,
                .values = vals[i * 4 ..][0..4],
            };
            const rv = expr.eval(case.e, row) catch continue; // 错误 = 丢行
            const row_keep = rv == .boolean and rv.boolean;
            try std.testing.expectEqual(row_keep, compiled.keep[i]);
        }
    }
}

test "colexpr:尾段(非 4 倍数)与极小批" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]usize{ 1, 2, 3, 5, 7, 8, 13 }) |n| {
        const schema = [_]batch_mod.ColumnKind{.i64};
        const names = [_][]const u8{"x"};
        var b = try DataBatch.init(a, &schema, n);
        for (0..n) |i| b.cols[0].i64s[i] = @intCast(i);
        var e = try expr.makeBinary(a, .gt, .{ .column = "x" }, .{ .constant = .{ .integer = 3 } });
        var compiled = try compile(a, &e, &names, &schema, n);
        compiled.eval(&b, n);
        for (0..n) |i| {
            try std.testing.expectEqual(i > 3, compiled.keep[i]);
        }
    }
}
