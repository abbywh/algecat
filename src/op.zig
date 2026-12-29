const std = @import("std");
const assert = std.debug.assert;

const arrow = @import("arrow.zig");
const ArrowArray = arrow.ArrowArray;
const ArrowSchema = arrow.ArrowSchema;
const fused = @import("combinators/fused.zig");
const simple = @import("combinators/simple.zig");
const laws = @import("laws.zig");
const types = @import("types.zig");

pub const KernelKind = enum {
    laned_fold,
    mask_only,
    stateful,
};

pub const BaseOp = enum {
    sum,
    count,
    min,
    max,
    variance,

    pub const Spec = struct {
        input_types: []const type,
        impl: fn (comptime type) type,
        kernel: KernelKind,
        is_commutative: bool,
    };

    pub fn spec(comptime self: BaseOp) Spec {
        return switch (self) {
            .sum => .{
                .input_types = &types.numeric_types,
                .impl = simple.Sum,
                .kernel = .laned_fold,
                .is_commutative = true,
            },
            .count => .{
                .input_types = &types.legal_input_types,
                .impl = simple.Count,
                .kernel = .mask_only,
                .is_commutative = true,
            },
            .min => .{
                .input_types = &types.numeric_types,
                .impl = simple.Min,
                .kernel = .laned_fold,
                .is_commutative = true,
            },
            .max => .{
                .input_types = &types.numeric_types,
                .impl = simple.Max,
                .kernel = .laned_fold,
                .is_commutative = true,
            },
            .variance => .{
                .input_types = &types.numeric_types,
                .impl = simple.Variance,
                .kernel = .stateful,
                .is_commutative = true,
            },
        };
    }

    pub fn Combinator(comptime self: BaseOp, comptime T: type) type {
        const C = self.spec().impl(T);
        types.assertCombinator(C);
        return C;
    }

    pub fn supportedTypes(comptime self: BaseOp) []const type {
        return self.spec().input_types;
    }

    pub fn kernel(comptime self: BaseOp) KernelKind {
        return self.spec().kernel;
    }

    pub fn readsValues(comptime self: BaseOp) bool {
        return self.spec().kernel != .mask_only;
    }

    pub fn isCommutative(comptime self: BaseOp) bool {
        return self.spec().is_commutative;
    }
};

/// Public aggregate operations. Each op maps to one or more `BaseOp` dependencies so fused
/// execution can share state and pass over Arrow buffers once.
pub const Op = enum {
    sum,
    average,
    count,
    min,
    max,
    variance,

    const Spec = struct {
        input_types: []const type,
        deps: []const BaseOp,
        impl: fn (comptime type) type,
        is_commutative: bool,
    };

    // Builds the implementation and base-op dependencies per datatype.
    pub fn spec(comptime self: Op) Spec {
        return switch (self) {
            .sum => .{
                .input_types = &types.numeric_types,
                .deps = &.{.sum},
                .impl = simple.Sum,
                .is_commutative = true,
            },
            .average => .{
                .input_types = &types.numeric_types,
                .deps = &.{ .sum, .count },
                .impl = fused.Average,
                .is_commutative = true,
            },
            .count => .{
                .input_types = &types.legal_input_types,
                .deps = &.{.count},
                .impl = simple.Count,
                .is_commutative = true,
            },
            .min => .{
                .input_types = &types.numeric_types,
                .deps = &.{.min},
                .impl = simple.Min,
                .is_commutative = true,
            },
            .max => .{
                .input_types = &types.numeric_types,
                .deps = &.{.max},
                .impl = simple.Max,
                .is_commutative = true,
            },
            .variance => .{
                .input_types = &types.numeric_types,
                .deps = &.{.variance},
                .impl = simple.Variance,
                .is_commutative = true,
            },
        };
    }

    /// Returns the base-op dependencies for this op.
    pub fn deps(comptime self: Op) []const BaseOp {
        return self.spec().deps;
    }

    pub fn Combinator(comptime self: Op, comptime T: type) type {
        // dispatch down to the implemenation
        const C = self.spec().impl(T);
        types.assertCombinator(C);
        return C;
    }

    pub fn supportedTypes(comptime self: Op) []const type {
        return self.spec().input_types;
    }

    pub fn isCommutative(comptime self: Op) bool {
        return self.spec().is_commutative;
    }

    /// Dispatches a raw Arrow C Data Interface array directly to the combinator.
    pub fn updateFromArrow(
        comptime self: Op,
        comptime T: type,
        comptime nullable: bool,
        acc: *self.Combinator(T),
        array: *const ArrowArray,
    ) void {
        assert(array.length >= 0);
        assert(array.offset >= 0);
        assert(array.buffers != null);
        if (!nullable) {
            assert(array.null_count == 0);
        }
        acc.updateFromArrow(nullable, array);
    }

    /// Dispatches an Arrow array using the schema's `ARROW_FLAG_NULLABLE` flag
    /// to select the specialized comptime kernel.
    pub fn updateFromArrowWithSchema(
        comptime self: Op,
        comptime T: type,
        acc: *self.Combinator(T),
        schema: *const ArrowSchema,
        array: *const ArrowArray,
    ) void {
        if (schema.isNullable()) {
            self.updateFromArrow(T, true, acc, array);
        } else {
            self.updateFromArrow(T, false, acc, array);
        }
    }

    /// Invokes `check(op, T, source)` for every legal `(op, T)` pair at comptime.
    pub fn forEachType(comptime check: anytype, source: anytype) !void {
        @setEvalBranchQuota(10_000);
        inline for (std.enums.values(Op)) |op| {
            inline for (comptime op.supportedTypes()) |T| {
                try check(op, T, source);
            }
        }
    }

    /// Total number of legal `(op, T)` pairs across all ops.
    pub fn pairCount() comptime_int {
        comptime {
            @setEvalBranchQuota(10_000);
            var total: comptime_int = 0;
            for (std.enums.values(Op)) |op| {
                total += op.supportedTypes().len;
            }
            return total;
        }
    }

    /// Dispatches `check(op, T, source)` to a single legal `(op, T)` pair selected by `index`.
    /// Lets fuzzers focus all entropy on one `(op, T)` per iteration for better mutation/shrinking.
    pub fn forPairIndex(index: usize, comptime check: anytype, source: anytype) !void {
        @setEvalBranchQuota(10_000);
        const target = index % pairCount();
        comptime var current: usize = 0;
        inline for (std.enums.values(Op)) |op| {
            inline for (comptime op.supportedTypes()) |T| {
                if (target == current) {
                    return try check(op, T, source);
                }
                current += 1;
            }
        }
        unreachable;
    }
};

/// Expands all `op.deps()` and deduplicates shared `BaseOp`s, preserving first-seen order.
pub fn dedupeBaseOps(comptime ops: []const Op) []const BaseOp {
    comptime {
        var unique: [std.enums.values(BaseOp).len]BaseOp = undefined;
        var count: usize = 0;
        for (ops) |op| {
            for (op.deps()) |base| {
                var seen = false;
                for (unique[0..count]) |existing| {
                    if (existing == base) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) {
                    unique[count] = base;
                    count += 1;
                }
            }
        }
        const final = unique[0..count].*;
        return &final;
    }
}

fn checkOpMonoidLaws(comptime op: Op, comptime T: type, source: anytype) !void {
    const C = comptime op.Combinator(T);
    const policy = comptime laws.valuePolicyForOp(op);
    try laws.expectMonoidLaws(C, T, comptime op.isCommutative(), policy, source);
}

fn checkAllOpsMonoidLaws(source: anytype) !void {
    try Op.forEachType(checkOpMonoidLaws, source);
}

fn checkOpMonoidEdgeCases(comptime op: Op, comptime T: type, _: void) !void {
    try laws.expectMonoidEdgeCases(op, T);
}

fn checkUpdateFromArrowOracle(comptime op: Op, comptime T: type, source: anytype) !void {
    try laws.expectArrowOracle(op, T, source);
}

fn checkAllUpdateFromArrow(source: anytype) !void {
    try Op.forEachType(checkUpdateFromArrowOracle, source);
}

fn checkUpdateFromArrowEdgeCases(comptime op: Op, comptime T: type, _: void) !void {
    try laws.expectArrowEdgeCases(op, T);
}

test "all ops monoid edge-case matrix" {
    try Op.forEachType(checkOpMonoidEdgeCases, {});
}

test "all ops obey monoid laws (property)" {
    try laws.runProperty(64, checkAllOpsMonoidLaws);
}

test "Op.updateFromArrow edge-case matrix" {
    try Op.forEachType(checkUpdateFromArrowEdgeCases, {});
}

test "Op.updateFromArrow matches oracle (property)" {
    try laws.runProperty(64, checkAllUpdateFromArrow);
}

test "all ops fuzz (monoid laws + Arrow oracle)" {
    try std.testing.fuzz({}, fuzzAllOps, .{});
}

fn fuzzAllOps(_: void, smith: *std.testing.Smith) !void {
    const mode = laws.drawByte(smith);
    const pair_index = laws.drawByte(smith);
    if ((mode & 1) == 0) {
        try Op.forPairIndex(pair_index, checkOpMonoidLaws, smith);
    } else {
        try Op.forPairIndex(pair_index, checkUpdateFromArrowOracle, smith);
    }
}

test "Op.updateFromArrowWithSchema dispatches on ARROW_FLAG_NULLABLE" {
    const values = [_]i32{ 1, 2, 3, 4 };
    const bitmap = [_]u8{0b0000_1011};
    const buffers_non_null = [_]?*const anyopaque{ null, &values };
    const buffers_nullable = [_]?*const anyopaque{ &bitmap, &values };

    const non_null_schema: ArrowSchema = .{
        .format = "i",
        .name = null,
        .metadata = null,
        .flags = 0,
        .n_children = 0,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
    const non_null_array: ArrowArray = .{
        .length = values.len,
        .null_count = 0,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = &buffers_non_null,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };

    var count_non_null = Op.count.Combinator(i32).init();
    Op.count.updateFromArrowWithSchema(i32, &count_non_null, &non_null_schema, &non_null_array);
    try std.testing.expectEqual(@as(u64, 4), count_non_null.finalize());

    var sum_non_null = Op.sum.Combinator(i32).init();
    Op.sum.updateFromArrowWithSchema(i32, &sum_non_null, &non_null_schema, &non_null_array);
    try std.testing.expectEqual(@as(i32, 10), sum_non_null.finalize());

    var nullable_schema = non_null_schema;
    nullable_schema.flags = arrow.ARROW_FLAG_NULLABLE;
    const nullable_array: ArrowArray = .{
        .length = values.len,
        .null_count = -1,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = &buffers_nullable,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };

    var count_nullable = Op.count.Combinator(i32).init();
    Op.count.updateFromArrowWithSchema(i32, &count_nullable, &nullable_schema, &nullable_array);
    try std.testing.expectEqual(@as(u64, 3), count_nullable.finalize());

    var sum_nullable = Op.sum.Combinator(i32).init();
    Op.sum.updateFromArrowWithSchema(i32, &sum_nullable, &nullable_schema, &nullable_array);
    try std.testing.expectEqual(@as(i32, 7), sum_nullable.finalize());
}

test "dedupeBaseOps removes duplicate and overlapping base ops" {
    try std.testing.expectEqualSlices(
        BaseOp,
        &.{.sum},
        comptime dedupeBaseOps(&.{ .sum, .sum }),
    );
    try std.testing.expectEqualSlices(
        BaseOp,
        &.{ .sum, .count, .min },
        comptime dedupeBaseOps(&.{ .sum, .count, .sum, .min, .count }),
    );
    try std.testing.expectEqualSlices(
        BaseOp,
        &.{ .sum, .count },
        comptime dedupeBaseOps(&.{ .sum, .average }),
    );
    try std.testing.expectEqualSlices(
        BaseOp,
        &.{ .sum, .count },
        comptime dedupeBaseOps(&.{ .average, .sum, .count }),
    );
}
