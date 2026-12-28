const std = @import("std");

const simple = @import("combinators/simple.zig");
const laws = @import("laws.zig");
const types = @import("types.zig");

pub const Op = enum {
    sum,
    average,
    count,
    min,
    max,
    first,
    last,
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
            .first => .{
                .input_types = &types.legal_input_types,
                .impl = simple.First,
                .is_commutative = false,
            },
            .last => .{
                .input_types = &types.legal_input_types,
                .impl = simple.Last,
                .is_commutative = false,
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
};

test "all ops obey monoid laws (property)" {
    @setEvalBranchQuota(10_000);
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();

    inline for (std.enums.values(Op)) |op| {
        inline for (comptime op.supportedTypes()) |T| {
            const C = comptime op.Combinator(T);
            for (0..64) |_| {
                try laws.expectMonoidLaws(C, T, comptime op.isCommutative(), random);
            }
        }
    }
}

test "all ops obey monoid laws (fuzz)" {
    try std.testing.fuzz({}, fuzzAllOpsMonoidLaws, .{});
}

fn fuzzAllOpsMonoidLaws(_: void, smith: *std.testing.Smith) !void {
    @setEvalBranchQuota(10_000);
    inline for (std.enums.values(Op)) |op| {
        inline for (comptime op.supportedTypes()) |T| {
            const C = comptime op.Combinator(T);
            try laws.expectMonoidLaws(C, T, comptime op.isCommutative(), smith);
        }
    }
}
