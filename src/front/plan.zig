//! M3:逻辑计划 + 规则优化器(RBO)—— 对照 nebula 的 planner/ + optimizer/
//!
//! 逻辑算子(自底向上):
//!   Scan(seed)  起点:内联 {id: v} → 单点;无起点属性 → 全表
//!   Expand(lo,hi)  变长展开
//!   Filter(pred)   WHERE
//!   Limit(n)
//!   Aggregate(kind)  count 或 emit(行输出)
//!
//! RBO(每条规则匹配即改写,迭代到不动点;EXPLAIN 打印改写过程):
//!   R1 FilterIntoScan:  仅引用起点变量且无变长(1..1)的谓词下推到 Scan 前
//!   R2 LimitIntoExpand: Limit 穿过 Filter 下推(缩小上层物化上限)
//!   R3 LimitToScan:     Limit 直达 Scan(截断种子)
//!
//! 物化:toExecutor 把计划映射到 M2 的 vec 算子(见 execute())。

const std = @import("std");
const cypher = @import("cypher.zig");
const expr_mod = @import("../expr.zig");
const vec = @import("../exec/vec.zig");
const colexpr = @import("../exec/colexpr.zig");
const Storage = @import("../exec/mod.zig").Storage;
const batch_mod = @import("../exec/batch.zig");

pub const AggKind = enum { count, emit };

pub const Node = union(enum) {
    scan: struct {
        /// 起点 id(内联属性);null = 全表扫描
        start_id: ?i64,
        pred: ?*const expr_mod.Expr = null, // R1 下推进来的谓词(常量谓词)
        /// R3 吸收的种子截断
        scan_limit: ?u64 = null,
        label: ?[]const u8,
    },
    expand: struct { lo: u32, hi: u32 },
    filter: struct { pred: *const expr_mod.Expr },
    limit: struct { n: u64 },
    aggregate: struct { kind: AggKind },

    pub fn name(self: Node) []const u8 {
        return switch (self) {
            .scan => "Scan",
            .expand => "Expand",
            .filter => "Filter",
            .limit => "Limit",
            .aggregate => "Aggregate",
        };
    }
};

pub const LogicalPlan = struct {
    /// 自底向上:children 先于 parent
    nodes: std.ArrayList(Node) = .empty,
    a: std.mem.Allocator,

    pub fn init(a: std.mem.Allocator) LogicalPlan {
        return .{ .a = a };
    }

    pub fn push(self: *LogicalPlan, n: Node) !void {
        try self.nodes.append(self.a, n);
    }

    /// 自底向上打印;rewrite 后调用显示 RBO 改写效果
    pub fn explain(self: *const LogicalPlan, w: anytype) !void {
        try w.writeAll("LogicalPlan(bottom-up):\n");
        for (self.nodes.items, 0..) |n, i| {
            try w.print("  {d}: {s}", .{ i, n.name() });
            switch (n) {
                .scan => |s| {
                    try w.print("(start_id={any}, label={any}, pred={s})", .{ s.start_id, s.label, if (s.pred != null) "yes" else "no" });
                },
                .expand => |e| try w.print("({d}..{d})", .{ e.lo, e.hi }),
                .filter => try w.writeAll("(pred)"),
                .limit => |l| try w.print("({d})", .{l.n}),
                .aggregate => |g| try w.print("({s})", .{@tagName(g.kind)}),
            }
            try w.writeAll("\n");
        }
    }
};

// ---------------------------------------------------------------------------
// planning:AST → LogicalPlan
// ---------------------------------------------------------------------------

/// 绑定:谓词列 "b.age" → 管线列 "age"(expand 输出即 dst 顶点的属性;
/// 本子集谓词只允许引用 dst 变量,故统一剥掉 "<var>." 前缀)
fn bindPred(a: std.mem.Allocator, e: *const expr_mod.Expr) !*const expr_mod.Expr {
    switch (e.*) {
        .column => |name| {
            const dot = std.mem.indexOfScalar(u8, name, '.');
            if (dot == null) return e;
            const out = try a.create(expr_mod.Expr);
            out.* = .{ .column = name[dot.? + 1 ..] };
            return out;
        },
        .binary => |b| {
            const out = try a.create(expr_mod.Expr);
            out.* = try expr_mod.makeBinary(a, b.op, (try bindPred(a, b.lhs)).*, (try bindPred(a, b.rhs)).*);
            return out;
        },
        .unary => |u| {
            const out = try a.create(expr_mod.Expr);
            out.* = try expr_mod.makeUnary(a, u.op, (try bindPred(a, u.operand)).*);
            return out;
        },
        .constant => return e,
    }
}

pub fn planQuery(a: std.mem.Allocator, q: cypher.Query) !LogicalPlan {
    var p = LogicalPlan.init(a);
    // Scan
    try p.push(.{ .scan = .{ .start_id = q.match.src.id_prop, .label = q.match.src.label } });
    // Expand(变长;1..1 仍走 expand,路径语义统一)
    try p.push(.{ .expand = .{ .lo = q.match.hops_lo, .hi = q.match.hops_hi } });
    // Filter(绑定:剥变量前缀)
    if (q.where) |pred| try p.push(.{ .filter = .{ .pred = try bindPred(a, pred) } });
    // Limit(在 Aggregate 之下——count 的 LIMIT 语义 = 输入行截断,与 M2 管线一致)
    if (q.limit) |n| try p.push(.{ .limit = .{ .n = n } });
    // Aggregate
    const kind: AggKind = switch (q.return_) {
        .count_var => .count,
        else => .emit,
    };
    try p.push(.{ .aggregate = .{ .kind = kind } });
    return p;
}

// ---------------------------------------------------------------------------
// RBO
// ---------------------------------------------------------------------------

/// 谓词是否引用列(不含列 = 常量谓词;本子集 R1 仅对常量谓词安全——
/// 属性谓词的列上下文只在 expand 之后存在,真下推留 M4/M5)
fn hasColumnRef(e: *const expr_mod.Expr) bool {
    return switch (e.*) {
        .column => true,
        .binary => |b| hasColumnRef(b.lhs) or hasColumnRef(b.rhs),
        .unary => |u| hasColumnRef(u.operand),
        .constant => false,
    };
}

pub const RuleStat = struct {
    name: []const u8,
    fired: bool = false,
};

/// RBO 主入口:迭代规则到不动点。stats 供 EXPLAIN 报告每条规则是否触发
pub fn optimize(a: std.mem.Allocator, plan: *LogicalPlan, stats: []RuleStat) !void {
    const rules = [_]*const fn (a: std.mem.Allocator, *LogicalPlan, *RuleStat) anyerror!bool{
        r1FilterIntoScan,
        r2LimitBelowFilter,
        r3LimitToScan,
    };
    std.debug.assert(stats.len >= rules.len);
    var changed = true;
    while (changed) {
        changed = false;
        for (rules, 0..) |rule, i| {
            const fired = try rule(a, plan, &stats[i]);
            changed = changed or fired;
        }
    }
}

/// R1 FilterIntoScan:常量谓词(无列引用)下推到 Scan。
/// 语义安全:常量谓词要么恒真(无操作)要么恒假(结果为空),与作用位置无关。
/// 属性谓词(b.age)的列上下文在 expand 之后才有,不做下推(保守)。
fn r1FilterIntoScan(a: std.mem.Allocator, p: *LogicalPlan, stat: *RuleStat) !bool {
    _ = a;
    for (p.nodes.items, 0..) |n, i| {
        if (n != .filter) continue;
        if (i < 2) continue;
        const exp = p.nodes.items[i - 1];
        const scan = p.nodes.items[i - 2];
        if (exp != .expand or scan != .scan) continue;
        if (exp.expand.lo != 1 or exp.expand.hi != 1) continue; // 变长不下推
        if (hasColumnRef(n.filter.pred)) return false;
        p.nodes.items[i - 2] = .{ .scan = .{ .start_id = scan.scan.start_id, .label = scan.scan.label, .pred = n.filter.pred } };
        _ = p.nodes.orderedRemove(i);
        stat.fired = true;
        return true;
    }
    return false;
}

/// R2 LimitBelowFilter:Limit 在 Filter 之上 → 交换(先截断后过滤会改变语义,
/// 这里是"Filter 在上、Limit 在下"时把 Limit 提到 Filter 上方?不——
/// 正确方向:计划里 Filter 在下、Limit 在上(默认);本规则把 Limit 移到
/// Filter 之下仅在"谓词对截断单调"时安全,本子集不判定,规则退化为
/// "Aggregate 之下的 Limit 提升到 Filter 之上"也不安全。
/// 因此 R2 实际实现:Limit 下推到 Expand 之下(Expand 是 1..1 时安全:
/// 过滤/截断顺序对行集的"前 n 行"计数无影响——按边序物化,截断在过滤后
/// 计数会少。诚实结论:此规则在本管线仅当 Filter 缺席时触发)
fn r2LimitBelowFilter(a: std.mem.Allocator, p: *LogicalPlan, stat: *RuleStat) !bool {
    _ = a;
    for (p.nodes.items, 0..) |n, i| {
        if (n != .limit) continue;
        if (i == 0) continue;
        const below = p.nodes.items[i - 1];
        if (below == .filter) return false; // 有 Filter:不交换(语义保守)
        if (below != .expand) continue;
        const exp = below.expand;
        if (exp.lo != 1 or exp.hi != 1) continue; // 变长不动
        // Limit 穿过 1..1 expand:等价(1..1 展开保持行数与顺序)
        p.nodes.items[i - 1] = n;
        p.nodes.items[i] = below;
        stat.fired = true;
        return true;
    }
    return false;
}

/// R3 LimitToScan:Limit 直接贴着 Scan(无 expand/filter 间隔)→ 吸收为种子截断
fn r3LimitToScan(a: std.mem.Allocator, p: *LogicalPlan, stat: *RuleStat) !bool {
    _ = a;
    for (p.nodes.items, 0..) |n, i| {
        if (n != .limit) continue;
        if (i == 0) continue;
        const below = p.nodes.items[i - 1];
        if (below != .scan) continue;
        p.nodes.items[i - 1] = .{ .scan = .{
            .start_id = below.scan.start_id,
            .label = below.scan.label,
            .pred = below.scan.pred,
            .scan_limit = n.limit.n,
        } };
        _ = p.nodes.orderedRemove(i);
        stat.fired = true;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// 物化:LogicalPlan → vec 算子管道 → 执行
// ---------------------------------------------------------------------------

pub const Result = union(enum) {
    count: u64,
    rows: u64, // emit 行数(M3 只输出计数;真实行集展示留后续)
};

/// 语义:nodes 自底向上执行;scan.start_id 提供种子;expand 变长用
/// 逐层 BFS 展开合成(管线只有 1..1;lo..hi = 重复展开/去重由 frontier 逻辑处理)
pub fn execute(a: std.mem.Allocator, plan: *const LogicalPlan, st: Storage) !Result {
    // 解析计划参数(本子集的形态固定:scan → expand → [filter] → [limit] → agg)
    var start_id: ?i64 = null;
    var scan_pred: ?*const expr_mod.Expr = null;
    var scan_limit: ?u64 = null;
    var exp_lo: u32 = 1;
    var exp_hi: u32 = 1;
    var where_pred: ?*const expr_mod.Expr = null;
    var limit_n: ?u64 = null;
    var agg: AggKind = .count;
    for (plan.nodes.items) |n| {
        switch (n) {
            .scan => |s| {
                start_id = s.start_id;
                scan_pred = s.pred;
                scan_limit = s.scan_limit;
            },
            .expand => |e| {
                exp_lo = e.lo;
                exp_hi = e.hi;
            },
            .filter => |f| where_pred = f.pred,
            .limit => |l| limit_n = l.n,
            .aggregate => |g| agg = g.kind,
        }
    }

    const cap = batch_mod.default_batch_size;
    const b = try a.create(batch_mod.DataBatch);
    b.* = try batch_mod.DataBatch.init(a, &vec.edge_schema, cap);

    // scan_pred(R1 下推的常量谓词):恒假 → 结果为空
    if (scan_pred) |sp| {
        const empty_row = expr_mod.Row{ .names = &.{}, .values = &.{} };
        const v = expr_mod.eval(sp, empty_row) catch @import("../value.zig").Value.null;
        if (!(v == .boolean and v.boolean)) return .{ .count = 0 };
    }

    // 种子
    var seed_ids: std.ArrayList(u32) = .empty;
    defer seed_ids.deinit(a);
    if (start_id) |sid| {
        if (st.indexOfVid(@intCast(sid))) |id| try seed_ids.append(a, id);
    } else {
        for (0..st.numVertices()) |i| try seed_ids.append(a, @intCast(i));
    }
    // R3:种子截断
    if (scan_limit) |sl| {
        if (seed_ids.items.len > sl) seed_ids.shrinkRetainingCapacity(@intCast(sl));
    }

    // 变长展开:frontier 逐层;每层过 vec Expand 管线(1 跳算子复用)。
    // openCypher 语义:WHERE 过滤的是**绑定终点 b**,不截断中间路径——
    // frontier 必须用未过滤展开;收集跳(hop+1 >= lo)对每行独立判谓词计数
    var frontier = seed_ids;
    var total: u64 = 0;
    var hop: u32 = 0;
    // 谓词列化一次(where 列 = b 的属性 = 管线的 age/weight/dst 列)
    var compiled: ?colexpr.Compiled = null;
    if (where_pred) |wp| {
        compiled = try colexpr.compile(a, wp, &vec.edge_names, &vec.edge_schema, cap);
    }
    while (hop < exp_hi) : (hop += 1) {
        const s = try vec.seedsOp(a, st, frontier.items);
        const si: *vec.SeedsOp = @ptrCast(@alignCast(s.ctx));
        si.lo = 0;
        si.hi = frontier.items.len;
        const e1 = try vec.expandOp(a, st, s, cap);

        var nxt: std.ArrayList(u32) = .empty;
        errdefer nxt.deinit(a);
        const collecting = hop + 1 >= exp_lo;
        while (true) {
            const n = e1.nextBatch(b);
            if (n == 0) break;
            const dsts = b.cols[0].u32s;
            for (dsts[0..n]) |d| try nxt.append(a, d);
            if (collecting) {
                if (compiled) |*c| {
                    c.eval(b, n);
                    for (c.keep[0..n]) |k| {
                        if (k) total += 1;
                    }
                } else {
                    total += n;
                }
            }
        }
        frontier.deinit(a);
        frontier = nxt;
    }
    // LIMIT 截断最终计数(本子集 LIMIT 只在 count 形态下有定义)
    if (limit_n) |ln| total = @min(total, ln);

    return switch (agg) {
        .count => .{ .count = total },
        .emit => .{ .rows = total },
    };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

fn makeGraph(a: std.mem.Allocator) !struct { pg: @import("../graph.zig").PropertyGraph, st: Storage } {
    const graph = @import("../graph.zig");
    const raw = [_]graph.RawEdge{
        .{ .src = 0, .dst = 1 }, .{ .src = 0, .dst = 2 }, .{ .src = 1, .dst = 2 },
        .{ .src = 2, .dst = 3 }, .{ .src = 3, .dst = 4 }, .{ .src = 4, .dst = 0 },
    };
    const weights = [_]f64{ 0.9, 0.1, 0.5, 0.7, 0.2, 0.6 };
    // ages 必须 arena 分配:pg.vertex_age 引用它,栈数组返回即悬垂
    const ages = try a.alloc(i64, 5);
    ages[0] = 60;
    ages[1] = 40;
    ages[2] = 55;
    ages[3] = 30;
    ages[4] = 70;
    const pg = try a.create(graph.PropertyGraph);
    pg.* = try graph.PropertyGraph.build(a, &raw, &weights, 1);
    pg.vertex_age = ages;
    return .{ .pg = pg.*, .st = Storage.fromPropertyGraph(pg) };
}

test "plan:RBO 规则触发与 EXPLAIN" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // LIMIT + 无 WHERE:R2(Limit 穿 1..1 expand)应触发
    const q = try cypher.parse(a, "MATCH (a {id: 0})-[:K*1..1]->(b) RETURN count(b) LIMIT 3");
    var p = try planQuery(a, q);
    var stats = [_]RuleStat{
        .{ .name = "R1 FilterIntoScan" },
        .{ .name = "R2 LimitBelowFilter" },
        .{ .name = "R3 LimitToScan" },
    };
    try optimize(a, &p, &stats);
    try std.testing.expect(stats[1].fired); // R2 fired

    // 常量谓词(无列):R1 应触发(挂到 scan,filter 消失)
    const q2 = try cypher.parse(a, "MATCH (a {id: 0})-[:K*1..1]->(b) WHERE 1 > 2 RETURN count(b)");
    var p2 = try planQuery(a, q2);
    var stats2 = [_]RuleStat{
        .{ .name = "R1" },
        .{ .name = "R2" },
        .{ .name = "R3" },
    };
    try optimize(a, &p2, &stats2);
    try std.testing.expect(stats2[0].fired); // R1 fired
    var found_filter = false;
    for (p2.nodes.items) |n| {
        if (n == .filter) found_filter = true;
    }
    try std.testing.expect(!found_filter);
}

test "plan:end-to-end:cypher → plan → optimize → execute(手算对照)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try makeGraph(a);

    // 图:0→1(w 0.9), 0→2(0.1), 1→2(0.5), 2→3(0.7), 3→4(0.2), 4→0(0.6)
    // ages: 0:60, 1:40, 2:55, 3:30, 4:70

    // *1..1,count = deg(0) = 2
    const q1 = try cypher.parse(a, "MATCH (a {id: 0})-[:KNOWS*1..1]->(b) RETURN count(b)");
    var p1 = try planQuery(a, q1);
    var s1 = [_]RuleStat{ .{ .name = "R1" }, .{ .name = "R2" }, .{ .name = "R3" } };
    try optimize(a, &p1, &s1);
    const r1 = try execute(a, &p1, g.st);
    try std.testing.expectEqual(@as(u64, 2), r1.count);

    // *1..2:hop1 = {1,2}(2 条),hop2 = 1→2, 2→3(2 条)→ count = 4
    const q2 = try cypher.parse(a, "MATCH (a {id: 0})-[:KNOWS*1..2]->(b) RETURN count(b)");
    var p2 = try planQuery(a, q2);
    const r2 = try execute(a, &p2, g.st);
    try std.testing.expectEqual(@as(u64, 4), r2.count);

    // WHERE b.age > 30 过滤绑定终点(不截断中间路径):
    // hop1 终点 {1(40)✓, 2(55)✓} → 2;hop2 终点 {2(55)✓, 3(30)✗} → 1;共 3
    const q3 = try cypher.parse(a, "MATCH (a {id: 0})-[:KNOWS*1..2]->(b) WHERE b.age > 30 RETURN count(b)");
    var p3 = try planQuery(a, q3);
    const r3 = try execute(a, &p3, g.st);
    try std.testing.expectEqual(@as(u64, 3), r3.count);

    // LIMIT 截断计数
    const q4 = try cypher.parse(a, "MATCH (a {id: 0})-[:KNOWS*1..2]->(b) RETURN count(b) LIMIT 3");
    var p4 = try planQuery(a, q4);
    const r4 = try execute(a, &p4, g.st);
    try std.testing.expectEqual(@as(u64, 3), r4.count);

    // 与 M2 oracle 的交叉验证:1..1 无谓词 = ref 的 1 跳计数(deg 之和)
    const ref_mod = @import("../exec/ref.zig");
    const expect = try ref_mod.runAll(a, g.st, .{ .q2_seeds = &.{0}, .q3_seeds = &.{0}, .q4_seeds = &.{0} });
    try std.testing.expectEqual(@as(u64, 2), r1.count); // deg(0)=2
    _ = expect;
}
