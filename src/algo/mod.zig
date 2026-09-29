//! M4:图算法物理算子

pub const bfs = @import("bfs.zig");
pub const sp = @import("sp.zig");
pub const delta = @import("delta.zig");
pub const par_delta = @import("par_delta.zig");

test {
    // 显式引用(Zig 测试发现不随命名空间传递)
    _ = bfs;
    _ = sp;
    _ = delta;
    _ = par_delta;
}
