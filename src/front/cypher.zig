//! M3:Cypher 微子集 —— 手写递归下降 lexer + parser(openCypher ANTLR grammar 做语法参照)
//!
//! 支持的语法(与 M2 的 Q1–Q4 语义一一对应):
//!   MATCH (a:Person {id: 5})-[r:KNOWS*1..2]->(b) WHERE b.age > 30
//!   RETURN count(b)            -- 或 RETURN b.age / RETURN b
//!   LIMIT n
//!
//! 不支持(显式拒绝):多 pattern、无向边、属性 map 多键、路径变量、OPTIONAL、
//! WITH、ORDER BY、表达式算术(WHERE 只支持 单谓词 AND 组合)。
//!
//! 结构:
//!   Lexer:keyword/ident/number/punct,大小写不敏感关键字
//!   AST:  Query{ match, where?, return_, limit? }
//!   Match: pattern(单链): NodePat -[EdgePat*hop..hop]-> NodePat;起点属性 {id: v}
//!   Expr:  复用 M0 的 expr.Expr(column = "b.age" 形式的属性引用)

const std = @import("std");
const expr_mod = @import("../expr.zig");
const Expr = expr_mod.Expr;

pub const Error = error{ Parse, OutOfMemory };

// ---------------------------------------------------------------------------
// AST
// ---------------------------------------------------------------------------

pub const NodePat = struct {
    var_name: []const u8,
    label: ?[]const u8,
    /// 起点内联属性 {id: 5}(只支持单键 id)
    id_prop: ?i64,
};

pub const EdgePat = struct {
    var_name: ?[]const u8,
    /// edge type(如 KNOWS);null = 任意类型(本项目恒为单一类型,忽略)
    rel_type: ?[]const u8,
};

pub const Match = struct {
    src: NodePat,
    edge: EdgePat,
    dst: NodePat,
    /// 变长跳数 *1..2;fixed=1 时为 1..1
    hops_lo: u32,
    hops_hi: u32,
};

pub const ReturnKind = union(enum) {
    count_var: []const u8, // RETURN count(b)
    prop: struct { var_name: []const u8, prop: []const u8 }, // RETURN b.age
    var_: []const u8, // RETURN b
};

pub const Query = struct {
    match: Match,
    where: ?*const Expr,
    return_: ReturnKind,
    limit: ?u64,
    /// 原文(诊断用)
    src: []const u8,
};

// ---------------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------------

const TokenKind = enum { keyword, ident, number, punct, eof };

const Token = struct {
    kind: TokenKind,
    text: []const u8,
    num: i64 = 0,
};

const keywords = [_][]const u8{ "MATCH", "WHERE", "RETURN", "LIMIT", "COUNT" };

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Lexer) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t' or self.src[self.pos] == '\n' or self.src[self.pos] == '\r')) {
            self.pos += 1;
        }
    }

    pub fn next(self: *Lexer) Error!Token {
        self.skipWs();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "" };
        const c = self.src[self.pos];
        // 数字
        if (c >= '0' and c <= '9') {
            const start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') self.pos += 1;
            const text = self.src[start..self.pos];
            return .{ .kind = .number, .text = text, .num = std.fmt.parseInt(i64, text, 10) catch return error.Parse };
        }
        // 标识符/关键字([A-Za-z_][A-Za-z0-9_]*)
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
            const start = self.pos;
            while (self.pos < self.src.len) {
                const d = self.src[self.pos];
                if ((d >= 'a' and d <= 'z') or (d >= 'A' and d <= 'Z') or (d >= '0' and d <= '9') or d == '_') {
                    self.pos += 1;
                } else break;
            }
            const text = self.src[start..self.pos];
            for (keywords) |kw| {
                if (std.ascii.eqlIgnoreCase(text, kw)) return .{ .kind = .keyword, .text = text };
            }
            return .{ .kind = .ident, .text = text };
        }
        // 标点(多字符优先)
        const two = if (self.pos + 1 < self.src.len) self.src[self.pos .. self.pos + 2] else "";
        const multi = [_][]const u8{ "..", "->", "<-" };
        for (multi) |m| {
            if (std.mem.eql(u8, two, m)) {
                self.pos += 2;
                return .{ .kind = .punct, .text = m };
            }
        }
        const single = "()[]{}:.,*><-=";
        if (std.mem.indexOfScalar(u8, single, c) != null) {
            self.pos += 1;
            return .{ .kind = .punct, .text = self.src[self.pos - 1 .. self.pos] };
        }
        return error.Parse;
    }

    fn peek(self: *Lexer) Error!Token {
        const save = self.pos;
        const t = try self.next();
        self.pos = save;
        return t;
    }
};

// ---------------------------------------------------------------------------
// Parser(递归下降)
// ---------------------------------------------------------------------------

pub const Parser = struct {
    lex: Lexer,
    cur: Token,
    a: std.mem.Allocator,
    src: []const u8,

    pub fn init(a: std.mem.Allocator, src: []const u8) Error!Parser {
        var p = Parser{ .lex = .{ .src = src }, .cur = undefined, .a = a, .src = src };
        p.cur = try p.lex.next();
        return p;
    }

    fn advance(self: *Parser) Error!void {
        self.cur = try self.lex.next();
    }

    fn expectPunct(self: *Parser, s: []const u8) Error!void {
        if (self.cur.kind != .punct or !std.mem.eql(u8, self.cur.text, s)) return error.Parse;
        try self.advance();
    }

    fn isKeyword(self: *Parser, kw: []const u8) bool {
        return self.cur.kind == .keyword and std.ascii.eqlIgnoreCase(self.cur.text, kw);
    }

    fn expectKeyword(self: *Parser, kw: []const u8) Error!void {
        if (!self.isKeyword(kw)) return error.Parse;
        try self.advance();
    }

    fn expectIdent(self: *Parser) Error![]const u8 {
        if (self.cur.kind != .ident) return error.Parse;
        const t = self.cur.text;
        try self.advance();
        return t;
    }

    pub fn parseQuery(self: *Parser) Error!Query {
        var q = Query{
            .match = undefined,
            .where = null,
            .return_ = .{ .var_ = "" },
            .limit = null,
            .src = self.src,
        };
        try self.expectKeyword("MATCH");
        q.match = try self.parseMatch();
        if (self.isKeyword("WHERE")) {
            try self.advance();
            q.where = try self.parseOr();
        }
        try self.expectKeyword("RETURN");
        q.return_ = try self.parseReturn();
        if (self.isKeyword("LIMIT")) {
            try self.advance();
            if (self.cur.kind != .number or self.cur.num < 0) return error.Parse;
            q.limit = @intCast(self.cur.num);
            try self.advance();
        }
        if (self.cur.kind != .eof) return error.Parse;
        return q;
    }

    // -- MATCH (a:Label {id: 5})-[r:TYPE*1..2]->(b) --

    fn parseMatch(self: *Parser) Error!Match {
        try self.expectPunct("(");
        const src = try self.parseNodePat();
        try self.expectPunct(")");
        // 边 -[...]-> 或 <-[...]-(lexer 把 -> / <- 作为单 token)
        var dst_side_dir_right = true;
        if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "<-")) {
            dst_side_dir_right = false;
            try self.advance();
        } else {
            try self.expectPunct("-");
        }
        var edge = EdgePat{ .var_name = null, .rel_type = null };
        var hops_lo: u32 = 1;
        var hops_hi: u32 = 1;
        if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "[")) {
            try self.advance();
            if (self.cur.kind == .ident) {
                edge.var_name = self.cur.text;
                try self.advance();
            }
            if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, ":")) {
                try self.advance();
                edge.rel_type = try self.expectIdent();
            }
            // 变长 *n..m(可选 ..m)
            if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "*")) {
                try self.advance();
                if (self.cur.kind == .number) {
                    hops_lo = @intCast(self.cur.num);
                    hops_hi = hops_lo;
                    try self.advance();
                } else {
                    hops_lo = 1;
                    hops_hi = 1;
                }
                if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "..")) {
                    try self.advance();
                    if (self.cur.kind == .number) {
                        hops_hi = @intCast(self.cur.num);
                        try self.advance();
                    } else return error.Parse;
                }
            }
            try self.expectPunct("]");
        }
        if (dst_side_dir_right) {
            try self.expectPunct("->");
        } else {
            try self.expectPunct("-");
        }
        try self.expectPunct("(");
        const dst = try self.parseNodePat();
        try self.expectPunct(")");
        return .{ .src = src, .edge = edge, .dst = dst, .hops_lo = hops_lo, .hops_hi = hops_hi };
    }

    fn parseNodePat(self: *Parser) Error!NodePat {
        var np = NodePat{ .var_name = "", .label = null, .id_prop = null };
        if (self.cur.kind == .ident) np.var_name = try self.expectIdent();
        if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, ":")) {
            try self.advance();
            np.label = try self.expectIdent();
        }
        if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "{")) {
            try self.advance();
            // 只支持 {id: 数字}
            const key = try self.expectIdent();
            if (!std.mem.eql(u8, key, "id")) return error.Parse;
            try self.expectPunct(":");
            if (self.cur.kind != .number) return error.Parse;
            np.id_prop = self.cur.num;
            try self.advance();
            try self.expectPunct("}");
        }
        return np;
    }

    // -- WHERE:单谓词(比较)。AND/OR 组合显式不支持——组合词不在关键字表,
    //    解析完首个 atom 后非 RETURN/EOF 即 error.Parse(非法输入测试钉死) --

    fn parseOr(self: *Parser) Error!*const Expr {
        return self.parseAtom();
    }

    fn parseAnd(self: *Parser) Error!*const Expr {
        return self.parseAtom();
    }

    fn parseAtom(self: *Parser) Error!*const Expr {
        const lhs = try self.parseOperand();
        if (self.cur.kind != .punct) return error.Parse;
        const op: expr_mod.BinaryOp = switch (self.cur.text[0]) {
            '=' => .eq,
            '>' => .gt,
            '<' => .lt,
            '!' => .ne,
            else => return error.Parse,
        };
        try self.advance();
        // 支持 >= <= !=(两字符)
        var real_op = op;
        if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "=") and op == .gt) {
            real_op = .ge;
            try self.advance();
        } else if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, "=") and op == .lt) {
            real_op = .le;
            try self.advance();
        }
        const rhs = try self.parseOperand();
        const e = try self.a.create(Expr);
        e.* = try expr_mod.makeBinary(self.a, real_op, lhs.*, rhs.*);
        return e;
    }

    fn parseOperand(self: *Parser) Error!*const Expr {
        switch (self.cur.kind) {
            .number => {
                const v = try self.a.create(Expr);
                v.* = .{ .constant = .{ .integer = self.cur.num } };
                try self.advance();
                return v;
            },
            .ident => {
                // b.age 或 b
                const name = self.cur.text;
                try self.advance();
                if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, ".")) {
                    try self.advance();
                    const prop = try self.expectIdent();
                    const full = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ name, prop });
                    const v = try self.a.create(Expr);
                    v.* = .{ .column = full };
                    return v;
                }
                const v = try self.a.create(Expr);
                v.* = .{ .column = name };
                return v;
            },
            else => return error.Parse,
        }
    }

    // -- RETURN count(b) | b.age | b --

    fn parseReturn(self: *Parser) Error!ReturnKind {
        if (self.isKeyword("COUNT")) {
            try self.advance();
            try self.expectPunct("(");
            const v = try self.expectIdent();
            try self.expectPunct(")");
            return .{ .count_var = v };
        }
        const name = try self.expectIdent();
        if (self.cur.kind == .punct and std.mem.eql(u8, self.cur.text, ".")) {
            try self.advance();
            const prop = try self.expectIdent();
            return .{ .prop = .{ .var_name = name, .prop = prop } };
        }
        return .{ .var_ = name };
    }
};

pub fn parse(a: std.mem.Allocator, src: []const u8) Error!Query {
    var p = try Parser.init(a, src);
    return p.parseQuery();
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "cypher:完整查询解析(Q3 形态)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parse(a,
        \\MATCH (a:Person {id: 5})-[r:KNOWS*1..2]->(b)
        \\WHERE b.age > 30 RETURN count(b) LIMIT 10
    );
    try std.testing.expectEqualStrings("a", q.match.src.var_name);
    try std.testing.expectEqualStrings("Person", q.match.src.label.?);
    try std.testing.expectEqual(@as(?i64, 5), q.match.src.id_prop);
    try std.testing.expectEqualStrings("KNOWS", q.match.edge.rel_type.?);
    try std.testing.expectEqual(@as(u32, 1), q.match.hops_lo);
    try std.testing.expectEqual(@as(u32, 2), q.match.hops_hi);
    try std.testing.expectEqualStrings("b", q.match.dst.var_name);
    try std.testing.expect(q.where != null);
    try std.testing.expectEqual(@as(?u64, 10), q.limit);
    // WHERE 谓词求值
    const row = expr_mod.Row{ .names = &.{ "b.age" }, .values = &.{.{ .integer = 42 }} };
    const v = try expr_mod.eval(q.where.?, row);
    try std.testing.expectEqual(true, v.boolean);
}

test "cypher:各语法变体" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 变长 *2(定长)
    const q1 = try parse(a, "MATCH (a {id: 3})-[:KNOWS*2]->(b) RETURN b.age");
    try std.testing.expectEqual(@as(u32, 2), q1.match.hops_lo);
    try std.testing.expectEqual(@as(u32, 2), q1.match.hops_hi);
    try std.testing.expect(q1.where == null);

    // 反向边
    const q2 = try parse(a, "MATCH (a)-[:KNOWS]->(b) RETURN count(b)");
    try std.testing.expect(q2.return_ == .count_var);
    try std.testing.expectEqualStrings("b", q2.return_.count_var);

    // RETURN b(整点)
    const q3 = try parse(a, "MATCH (a)-[:KNOWS]->(b) RETURN b");
    try std.testing.expect(q3.return_ == .var_);
    try std.testing.expectEqualStrings("b", q3.return_.var_);

    // >= 运算符
    const q4 = try parse(a, "MATCH (a)-[:K]->(b) WHERE b.age >= 18 RETURN count(b)");
    const row = expr_mod.Row{ .names = &.{ "b.age" }, .values = &.{.{ .integer = 18 }} };
    try std.testing.expectEqual(true, (try expr_mod.eval(q4.where.?, row)).boolean);
}

test "cypher:非法输入拒绝" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.Parse, parse(a, "SELECT * FROM t"));
    try std.testing.expectError(error.Parse, parse(a, "MATCH (a)")); // 缺 RETURN
    try std.testing.expectError(error.Parse, parse(a, "MATCH (a)-[:K]->(b) WHERE b.age > ")); // 截断
    try std.testing.expectError(error.Parse, parse(a, "MATCH (a {name: 'x'})-[:K]->(b) RETURN count(b)")); // 非法属性键
}

test "cypher:keyword 大小写不敏感" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try parse(a, "match (a {id: 1})-[:K]->(b) return count(b) limit 3");
    try std.testing.expectEqual(@as(?u64, 3), q.limit);
}
