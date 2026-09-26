//! M6.2:DeltaStore → Storage trait 适配器 —— 让执行引擎直接服务持久化存储

const std = @import("std");
const exec_mod = @import("exec/mod.zig");
const store_mod = @import("store.zig");

pub const StoreStorage = struct {
    store: *store_mod.Store,

    pub fn storage(self: *const StoreStorage) exec_mod.Storage {
        return .{
            .ctx = self,
            .numVerticesFn = numVertices,
            .degreeFn = degree,
            .expandIntoFn = expandInto,
            .indexOfVidFn = indexOfVid,
            .vertexAgeFn = vertexAge,
        };
    }

    fn numVertices(ctx: *const anyopaque) usize {
        const s: *const StoreStorage = @ptrCast(@alignCast(ctx));
        return s.store.numVertices();
    }

    fn degree(ctx: *const anyopaque, idx: u32) u64 {
        const s: *const StoreStorage = @ptrCast(@alignCast(ctx));
        return s.store.neighbors(idx).total();
    }

    fn expandInto(ctx: *const anyopaque, idx: u32, dsts: [*]u32, weights: [*]f64) void {
        const s: *const StoreStorage = @ptrCast(@alignCast(ctx));
        // CSR 段
        const lo = s.store.offsets[idx];
        const n_csr: usize = @intCast(s.store.offsets[idx + 1] - lo);
        for (0..n_csr) |j| {
            dsts[j] = s.store.dst[lo + j];
            weights[j] = s.store.weight[lo + j];
        }
        // delta 段
        const d = s.store.delta[idx].items;
        for (d, 0..) |de, j| {
            dsts[n_csr + j] = de.dst;
            weights[n_csr + j] = de.weight;
        }
    }

    fn indexOfVid(ctx: *const anyopaque, vid: u64) ?u32 {
        const s: *const StoreStorage = @ptrCast(@alignCast(ctx));
        return s.store.indexOfVid(vid);
    }

    fn vertexAge(ctx: *const anyopaque, idx: u32) i64 {
        const s: *const StoreStorage = @ptrCast(@alignCast(ctx));
        if (idx < s.store.ages.len) return s.store.ages[idx];
        return 0;
    }
};

test "StoreStorage:适配器与直接访问一致" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const store = try store_mod.Store.openEmpty(a, io, 32);
    defer store.deinit();
    _ = try store.addEdges(null, &.{
        .{ .src = 1, .dst = 2, .weight = 0.25 }, .{ .src = 1, .dst = 3, .weight = 0.75 },
    });
    const adapter = StoreStorage{ .store = store };
    const st = adapter.storage();

    const idx1 = st.indexOfVid(1).?;
    try std.testing.expectEqual(@as(u64, 2), st.degree(idx1));
    var dsts: [8]u32 = undefined;
    var ws: [8]f64 = undefined;
    st.expandInto(idx1, &dsts, &ws);
    try std.testing.expectEqual(@as(f64, 0.25), ws[0]);
    try std.testing.expectEqual(@as(f64, 0.75), ws[1]);
}
