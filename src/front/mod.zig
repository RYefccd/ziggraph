//! M3:前端 —— Cypher 微子集解析器 + 逻辑计划 + RBO

pub const cypher = @import("cypher.zig");
pub const plan = @import("plan.zig");

test {
    // 显式引用(Zig 测试发现不随命名空间传递,M2.2 教训)
    _ = cypher;
    _ = plan;
}
