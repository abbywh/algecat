const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("arrow.zig").ArrowArray;
const fused = @import("combinators/fused.zig");
const Op = @import("op.zig").Op;
const tile = @import("tile.zig");
const types = @import("types.zig");

pub const NodeKind = enum {
    col,
    agg,
    tile,
};

pub const TileSpec = tile.TileSpec;
pub const Tile = tile.Tile;

fn isLegalInput(comptime T: type) bool {
    inline for (types.legal_input_types) |Allowed| {
        if (T == Allowed) return true;
    }
    return false;
}

/// Comptime column node referencing `arrays[index]` with element type `T`.
pub fn Col(comptime T: type, comptime index: usize) type {
    if (comptime !isLegalInput(T)) {
        @compileError("unsupported column type " ++ @typeName(T));
    }

    return struct {
        pub const node_kind: NodeKind = .col;
        pub const Value = T;
        pub const column_index: usize = index;

        pub fn select(arrays: []const *const ArrowArray) *const ArrowArray {
            assert(index < arrays.len);
            return arrays[index];
        }
    };
}

/// Comptime aggregate node lowering `ops` over `ColNode` to `fused.Fused`.
pub fn Agg(comptime ColNode: type, comptime ops: []const Op) type {
    if (ColNode.node_kind != .col) {
        @compileError("Agg expects a Col node");
    }

    const Comb = fused.Fused(ColNode.Value, ops);
    return struct {
        pub const node_kind: NodeKind = .agg;
        pub const Column = ColNode;
        pub const Value = ColNode.Value;
        pub const agg_ops = ops;
        pub const Combinator = Comb;
    };
}

test "Col exposes type metadata and selects matching Arrow array" {
    const Ts = Col(i64, 0);
    const Val = Col(f64, 1);

    try std.testing.expectEqual(NodeKind.col, Ts.node_kind);
    try std.testing.expectEqual(i64, Ts.Value);
    try std.testing.expectEqual(@as(usize, 0), Ts.column_index);
    try std.testing.expectEqual(f64, Val.Value);
    try std.testing.expectEqual(@as(usize, 1), Val.column_index);

    const ts_array: ArrowArray = .{
        .length = 4,
        .null_count = 0,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = null,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
    const val_array: ArrowArray = .{
        .length = 4,
        .null_count = 1,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = null,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
    const arrays = [_]*const ArrowArray{ &ts_array, &val_array };

    try std.testing.expectEqual(&ts_array, Ts.select(&arrays));
    try std.testing.expectEqual(&val_array, Val.select(&arrays));
}
