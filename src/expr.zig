//! M0:标量表达式树与求值 —— 对照 nebula/src/common/expression/
//!
//! 设计纪律(它决定了 M2 向量化执行的上限):
//! **求值阶段零内存分配**。所有分配发生在建树阶段(makeBinary/makeUnary,
//! 用查询 arena);eval 只做纯计算。这一性质由 query.zig 的测试断言保障。
//!
//! null 语义:算术/比较遇 null 传播 null;AND/OR 走 SQL 三值逻辑
//! (null AND false = false,null OR true = true)。

const std = @import("std");
const Value = @import("value.zig").Value;

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    logic_and,
    logic_or,
};

pub const UnaryOp = enum { negate, not };

pub const Expr = union(enum) {
    constant: Value,
    /// 按名字在 Row 中查找列
    column: []const u8,
    binary: struct { op: BinaryOp, lhs: *Expr, rhs: *Expr },
    unary: struct { op: UnaryOp, operand: *Expr },
};

pub const Row = struct {
    names: []const []const u8,
    values: []const Value,

    pub fn get(self: Row, name: []const u8) ?Value {
        for (self.names, self.values) |n, v| {
            if (std.mem.eql(u8, n, name)) return v;
        }
        return null;
    }
};

pub const EvalError = error{
    TypeMismatch,
    DivideByZero,
    Overflow,
    ColumnNotFound,
};

pub fn eval(e: *const Expr, row: Row) EvalError!Value {
    return switch (e.*) {
        .constant => |v| v,
        .column => |name| row.get(name) orelse error.ColumnNotFound,
        .unary => |u| switch (u.op) {
            .negate => negate(try eval(u.operand, row)),
            .not => not(try eval(u.operand, row)),
        },
        .binary => |b| blk: {
            const l = try eval(b.lhs, row);
            const r = try eval(b.rhs, row);
            break :blk switch (b.op) {
                .logic_and => logic(l, r, true),
                .logic_or => logic(l, r, false),
                .add, .sub, .mul, .div => arith(b.op, l, r),
                .eq, .ne, .lt, .le, .gt, .ge => compare(b.op, l, r),
            };
        },
    };
}

// ---------------------------------------------------------------------------
// 建树辅助(解析器到来前,手写测试/demo 用)
// ---------------------------------------------------------------------------

/// 子树通过指针挂在父节点上,因此必须分配在生命周期覆盖整次查询的 arena 里
pub fn makeBinary(a: std.mem.Allocator, op: BinaryOp, lhs: Expr, rhs: Expr) std.mem.Allocator.Error!Expr {
    const l = try a.create(Expr);
    const r = try a.create(Expr);
    l.* = lhs;
    r.* = rhs;
    return .{ .binary = .{ .op = op, .lhs = l, .rhs = r } };
}

pub fn makeUnary(a: std.mem.Allocator, op: UnaryOp, operand: Expr) std.mem.Allocator.Error!Expr {
    const o = try a.create(Expr);
    o.* = operand;
    return .{ .unary = .{ .op = op, .operand = o } };
}

// ---------------------------------------------------------------------------
// 语义实现
// ---------------------------------------------------------------------------

/// SQL 三值逻辑。操作数必须是 bool 或 null,否则 TypeMismatch
fn logic(l: Value, r: Value, is_and: bool) EvalError!Value {
    for ([2]Value{ l, r }) |v| {
        if (!v.isNull() and v != .boolean) return error.TypeMismatch;
    }
    if (is_and) {
        if (isFalse(l) or isFalse(r)) return Value{ .boolean = false };
        if (l.isNull() or r.isNull()) return Value.null;
        return Value{ .boolean = l.boolean and r.boolean };
    } else {
        if (isTrue(l) or isTrue(r)) return Value{ .boolean = true };
        if (l.isNull() or r.isNull()) return Value.null;
        return Value{ .boolean = l.boolean or r.boolean };
    }
}

fn isTrue(v: Value) bool {
    return v == .boolean and v.boolean;
}

fn isFalse(v: Value) bool {
    return v == .boolean and !v.boolean;
}

fn compare(op: BinaryOp, l: Value, r: Value) EvalError!Value {
    if (l.isNull() or r.isNull()) return Value.null;
    if (op == .eq) return Value{ .boolean = Value.eql(l, r) };
    if (op == .ne) return Value{ .boolean = !Value.eql(l, r) };
    const ord = try Value.order(l, r);
    return Value{ .boolean = switch (op) {
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        .ge => ord != .lt,
        else => unreachable,
    } };
}

fn arith(op: BinaryOp, l: Value, r: Value) EvalError!Value {
    if (l.isNull() or r.isNull()) return Value.null;
    // 整数 × 整数:留在整数域,带溢出检查(除法向零取整,与 C++/nGQL 一致)
    if (l == .integer and r == .integer) {
        const x = l.integer;
        const y = r.integer;
        return switch (op) {
            .add => Value{ .integer = try std.math.add(i64, x, y) },
            .sub => Value{ .integer = try std.math.sub(i64, x, y) },
            .mul => Value{ .integer = try std.math.mul(i64, x, y) },
            .div => if (y == 0) error.DivideByZero else Value{ .integer = @divTrunc(x, y) },
            else => unreachable,
        };
    }
    // 任一侧为 float:提升到 f64
    if (isNum(l) and isNum(r)) {
        const x = toF64(l);
        const y = toF64(r);
        return switch (op) {
            .add => Value{ .float = x + y },
            .sub => Value{ .float = x - y },
            .mul => Value{ .float = x * y },
            .div => if (y == 0) error.DivideByZero else Value{ .float = x / y },
            else => unreachable,
        };
    }
    return error.TypeMismatch;
}

fn negate(v: Value) EvalError!Value {
    return switch (v) {
        .null => Value.null,
        .integer => |x| if (x == std.math.minInt(i64))
            error.Overflow
        else
            Value{ .integer = -x },
        .float => |x| Value{ .float = -x },
        else => error.TypeMismatch,
    };
}

fn not(v: Value) EvalError!Value {
    return switch (v) {
        .null => Value.null,
        .boolean => |x| Value{ .boolean = !x },
        else => error.TypeMismatch,
    };
}

fn isNum(v: Value) bool {
    return v == .integer or v == .float;
}

fn toF64(v: Value) f64 {
    return switch (v) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "算术:整数精确、混合提升、溢出与除零" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two: Value = .{ .integer = 2 };
    const three: Value = .{ .integer = 3 };
    const half: Value = .{ .float = 0.5 };

    var e = try makeBinary(a, .mul, .{ .constant = two }, .{ .constant = three });
    try std.testing.expectEqual(Value{ .integer = 6 }, try eval(&e, .{ .names = &.{}, .values = &.{} }));

    e = try makeBinary(a, .add, .{ .constant = two }, .{ .constant = half });
    try std.testing.expectEqual(Value{ .float = 2.5 }, try eval(&e, .{ .names = &.{}, .values = &.{} }));

    e = try makeBinary(a, .mul, .{ .constant = .{ .integer = std.math.maxInt(i64) } }, .{ .constant = two });
    try std.testing.expectError(error.Overflow, eval(&e, .{ .names = &.{}, .values = &.{} }));

    e = try makeBinary(a, .div, .{ .constant = three }, .{ .constant = .{ .integer = 0 } });
    try std.testing.expectError(error.DivideByZero, eval(&e, .{ .names = &.{}, .values = &.{} }));

    // 向零取整:7 / 2 == 3, -7 / 2 == -3
    e = try makeBinary(a, .div, .{ .constant = .{ .integer = -7 } }, .{ .constant = two });
    try std.testing.expectEqual(Value{ .integer = -3 }, try eval(&e, .{ .names = &.{}, .values = &.{} }));
}

test "运算优先级由树结构决定:2 + 3 * 4 == 14" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mul = try makeBinary(a, .mul, .{ .constant = .{ .integer = 3 } }, .{ .constant = .{ .integer = 4 } });
    var root = try makeBinary(a, .add, .{ .constant = .{ .integer = 2 } }, mul);
    try std.testing.expectEqual(Value{ .integer = 14 }, try eval(&root, .{ .names = &.{}, .values = &.{} }));
}

test "三值逻辑真值表" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t: Value = .{ .boolean = true };
    const f: Value = .{ .boolean = false };
    const n = Value.null;
    const empty_row = Row{ .names = &.{}, .values = &.{} };

    const cases = .{
        .{ .op = BinaryOp.logic_and, .l = n, .r = f, .want = f },
        .{ .op = BinaryOp.logic_and, .l = n, .r = t, .want = n },
        .{ .op = BinaryOp.logic_and, .l = n, .r = n, .want = n },
        .{ .op = BinaryOp.logic_and, .l = t, .r = t, .want = t },
        .{ .op = BinaryOp.logic_or, .l = n, .r = t, .want = t },
        .{ .op = BinaryOp.logic_or, .l = n, .r = f, .want = n },
        .{ .op = BinaryOp.logic_or, .l = f, .r = f, .want = f },
    };
    inline for (cases) |c| {
        var e = try makeBinary(a, c.op, .{ .constant = c.l }, .{ .constant = c.r });
        try std.testing.expectEqual(c.want, try eval(&e, empty_row));
    }

    // 非布尔操作数
    var e = try makeBinary(a, .logic_and, .{ .constant = .{ .integer = 1 } }, .{ .constant = t });
    try std.testing.expectError(error.TypeMismatch, eval(&e, empty_row));
}

test "比较:null 传播;列引用查行" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const row = Row{
        .names = &.{ "name", "age", "city" },
        .values = &.{ .{ .string = "Alice" }, .{ .integer = 30 }, .null },
    };

    // city 为 null,city = 'SZ' → null(而非 false)
    var e = try makeBinary(a, .eq, .{ .column = "city" }, .{ .constant = .{ .string = "SZ" } });
    try std.testing.expectEqual(Value.null, try eval(&e, row));

    // age > 25 → true
    e = try makeBinary(a, .gt, .{ .column = "age" }, .{ .constant = .{ .integer = 25 } });
    try std.testing.expectEqual(Value{ .boolean = true }, try eval(&e, row));

    // 不存在的列
    e = .{ .column = "nope" };
    try std.testing.expectError(error.ColumnNotFound, eval(&e, row));
}
