const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("arrow.zig").ArrowArray;
const simple = @import("combinators/simple.zig");
const laws = @import("laws.zig");
const types = @import("types.zig");

pub const Op = enum {
    sum,
    average,
    count,
    min,
    max,
    variance,

    const Spec = struct {
        input_types: []const type,
        impl: fn (comptime type) type,
        is_commutative: bool,
    };

    //builds the implementation per datatype
    pub fn spec(comptime self: Op) Spec {
        return switch (self) {
            .sum => .{
                .input_types = &types.numeric_types,
                .impl = simple.Sum,
                .is_commutative = true,
            },
            .average => .{
                .input_types = &types.numeric_types,
                .impl = simple.Average,
                .is_commutative = true,
            },
            .count => .{
                .input_types = &types.legal_input_types,
                .impl = simple.Count,
                .is_commutative = true,
            },
            .min => .{
                .input_types = &types.numeric_types,
                .impl = simple.Min,
                .is_commutative = true,
            },
            .max => .{
                .input_types = &types.numeric_types,
                .impl = simple.Max,
                .is_commutative = true,
            },
            .variance => .{
                .input_types = &types.numeric_types,
                .impl = simple.Variance,
                .is_commutative = true,
            },
        };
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
        acc: *self.Combinator(T),
        array: *const ArrowArray,
    ) void {
        assert(array.length >= 0);
        assert(array.offset >= 0);
        assert(array.buffers != null);
        acc.updateFromArrow(array);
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

test "all ops fuzz (monoid laws)" {
    try std.testing.fuzz({}, fuzzMonoidLaws, .{});
}

test "all ops fuzz (Arrow oracle)" {
    try std.testing.fuzz({}, fuzzArrowOracle, .{});
}

fn fuzzMonoidLaws(_: void, smith: *std.testing.Smith) !void {
    const pair_index = laws.drawByte(smith);
    try Op.forPairIndex(pair_index, checkOpMonoidLaws, smith);
}

fn fuzzArrowOracle(_: void, smith: *std.testing.Smith) !void {
    const pair_index = laws.drawByte(smith);
    try Op.forPairIndex(pair_index, checkUpdateFromArrowOracle, smith);
}
