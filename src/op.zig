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
};

fn checkOpMonoidLaws(comptime op: Op, comptime T: type, source: anytype) !void {
    const C = comptime op.Combinator(T);
    try laws.expectMonoidLaws(C, T, comptime op.isCommutative(), source);
}

fn checkAllOpsMonoidLaws(source: anytype) !void {
    try Op.forEachType(checkOpMonoidLaws, source);
}

fn checkUpdateFromArrowOracle(comptime op: Op, comptime T: type, source: anytype) !void {
    try laws.expectArrowOracle(op, T, source);
}

fn checkAllUpdateFromArrow(source: anytype) !void {
    try Op.forEachType(checkUpdateFromArrowOracle, source);
}

test "all ops obey monoid laws (property)" {
    try laws.runProperty(64, checkAllOpsMonoidLaws);
}

test "Op.updateFromArrow matches oracle (property)" {
    try laws.runProperty(64, checkAllUpdateFromArrow);
}

test "all ops fuzz (monoid laws + Arrow oracle)" {
    try std.testing.fuzz({}, fuzzAllOps, .{});
}

fn fuzzAllOps(_: void, smith: *std.testing.Smith) !void {
    try checkAllOpsMonoidLaws(smith);
    try checkAllUpdateFromArrow(smith);
}
