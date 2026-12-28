//! Aggregation strategies over `Op` combinators.
//!
//! Strategies own how combinator states are indexed and folded (starting with
//! global; grouped/windowed later) while keeping combinators pure value types.
//! Scalar loops only for now; vectorized `@Vector` batch fusion comes later.
const std = @import("std");

const Op = @import("op.zig").Op;
const ValidityBitmap = @import("validity_bitmap.zig").ValidityBitmap;
const laws = @import("laws.zig");
const types = @import("types.zig");

fn OutputOf(comptime C: type) type {
    return @typeInfo(@TypeOf(C.finalize)).@"fn".return_type.?;
}

/// Global (unkeyed) strategy: folds an entire column into one combinator state.
/// Mostly a test only strategy
pub fn Global(comptime op: Op, comptime T: type) type {
    const C = comptime op.Combinator(T);
    const Output = comptime OutputOf(C);

    return struct {
        const Self = @This();

        state: C,

        pub fn init() Self {
            return .{ .state = C.init() };
        }

        pub fn update(self: *Self, value: T) void {
            self.state.update(value);
        }

        pub fn updateColumn(self: *Self, values: []const T) void {
            self.updateSlice(false, values, {});
        }

        pub fn updateColumnNullable(
            self: *Self,
            values: []const T,
            validity: ValidityBitmap,
        ) void {
            self.updateSlice(true, values, validity);
        }

        // if we know input is non null no reason to bother with bitmaps
        fn updateSlice(
            self: *Self,
            comptime nullable: bool,
            values: []const T,
            validity: if (nullable) ValidityBitmap else void,
        ) void {
            if (comptime nullable) {
                for (values, 0..) |value, index| {
                    if (validity.isValid(index)) {
                        self.state.update(value);
                    }
                }
            } else {
                for (values) |value| {
                    self.state.update(value);
                }
            }
        }

        pub fn merge(self: *Self, other: *const Self) void {
            self.state.merge(&other.state);
        }

        pub fn finalize(self: *const Self) Output {
            return self.state.finalize();
        }
    };
}

test "Global strategy satisfies combinator contract and monoid laws (property)" {
    @setEvalBranchQuota(10_000);
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();

    inline for (std.enums.values(Op)) |op| {
        inline for (comptime op.supportedTypes()) |T| {
            const G = comptime Global(op, T);
            comptime types.assertCombinator(G);
            for (0..64) |_| {
                try laws.expectMonoidLaws(G, T, comptime op.isCommutative(), random);
            }
        }
    }
}

test "Global strategy satisfies combinator contract and monoid laws (fuzz)" {
    try std.testing.fuzz({}, fuzzGlobalMonoidLaws, .{});
}

fn fuzzGlobalMonoidLaws(_: void, smith: *std.testing.Smith) !void {
    @setEvalBranchQuota(10_000);
    inline for (std.enums.values(Op)) |op| {
        inline for (comptime op.supportedTypes()) |T| {
            const G = comptime Global(op, T);
            comptime types.assertCombinator(G);
            try laws.expectMonoidLaws(G, T, comptime op.isCommutative(), smith);
        }
    }
}

test "Global strategy matches raw combinator output (property)" {
    @setEvalBranchQuota(10_000);
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();

    for (0..64) |_| {
        try checkGlobalMatchesRaw(random);
    }
}

test "Global strategy matches raw combinator output (fuzz)" {
    try std.testing.fuzz({}, fuzzGlobalMatchesRaw, .{});
}

fn fuzzGlobalMatchesRaw(_: void, smith: *std.testing.Smith) !void {
    try checkGlobalMatchesRaw(smith);
}

fn checkGlobalMatchesRaw(source: anytype) !void {
    @setEvalBranchQuota(10_000);
    inline for (std.enums.values(Op)) |op| {
        inline for (comptime op.supportedTypes()) |T| {
            const C = comptime op.Combinator(T);
            const G = comptime Global(op, T);

            var values: [8]T = undefined;
            for (&values) |*slot| {
                slot.* = laws.drawValue(T, source);
            }
            const bitmap_bytes = [_]u8{laws.drawByte(source)};
            const validity: ValidityBitmap = .{ .bytes = &bitmap_bytes };

            // Non-null: raw combinator vs. Global.updateColumn.
            var raw_all = C.init();
            for (values) |value| {
                raw_all.update(value);
            }
            var global_all = G.init();
            global_all.updateColumn(&values);
            try laws.expectOutputsEqual(global_all.finalize(), raw_all.finalize());

            // Nullable: raw combinator skipping nulls vs. Global.updateColumnNullable.
            var raw_null = C.init();
            for (values, 0..) |value, index| {
                if (validity.isValid(index)) {
                    raw_null.update(value);
                }
            }
            var global_null = G.init();
            global_null.updateColumnNullable(&values, validity);
            try laws.expectOutputsEqual(global_null.finalize(), raw_null.finalize());
        }
    }
}
