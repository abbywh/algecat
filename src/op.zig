const std = @import("std");

const simple = @import("combinators/simple.zig");
const laws = @import("laws.zig");
const types = @import("types.zig");

pub const Op = enum {
    sum,
    average,
    count,

    const Spec = struct {
        input_types: []const type,
        impl: fn (comptime type) type,
    };

    //builds the implementation per datatype
    pub fn spec(comptime self: Op) Spec {
        return switch (self) {
            .sum => .{
                .input_types = &types.numeric_types,
                .impl = simple.Sum,
            },
            .average => .{
                .input_types = &types.numeric_types,
                .impl = simple.Average,
            },
            .count => .{
                .input_types = &types.legal_input_types,
                .impl = simple.Count,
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
};

test "all ops obey monoid laws" {
    inline for (std.enums.values(Op)) |op| {
        // only draw for legal combos
        inline for (comptime op.supportedTypes()) |T| {
            const C = comptime op.Combinator(T);
            try laws.expectMonoidLaws(C, T);
        }
    }
}
