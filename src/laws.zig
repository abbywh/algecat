const std = @import("std");

const types = @import("types.zig");

const sample_strings = [_][]const u8{
    "",
    "a",
    "ab",
    "algecat",
    "monoid",
    "hello",
    "world",
};

pub fn drawValue(comptime T: type, random: std.Random) T {
    if (T == bool) {
        return random.boolean();
    }
    if (T == []const u8) {
        const index = random.uintLessThan(usize, sample_strings.len);
        return sample_strings[index];
    }

    return switch (@typeInfo(T)) {
        .int => |info| switch (info.signedness) {
            .signed => random.intRangeAtMost(T, -10, 10),
            .unsigned => random.intRangeAtMost(T, 0, 10),
        },
        .float => blk: {
            // Draw from a small integer grid to avoid NaN/Inf and extreme precision drift.
            const raw = random.intRangeAtMost(i16, -40, 40);
            break :blk @as(T, @floatFromInt(raw)) / 4.0;
        },
        else => @compileError("no generator defined for type " ++ @typeName(T)),
    };
}

pub fn expectOutputsEqual(actual: anytype, expected: @TypeOf(actual)) !void {
    const Out = @TypeOf(actual);
    if (Out == []const u8) {
        try std.testing.expectEqualStrings(expected, actual);
        return;
    }
    switch (@typeInfo(Out)) {
        .float => try std.testing.expectApproxEqRel(expected, actual, 1e-6),
        .optional => {
            if (actual == null or expected == null) {
                try std.testing.expectEqual(expected, actual);
                return;
            }
            try expectOutputsEqual(actual.?, expected.?);
        },
        else => try std.testing.expectEqual(expected, actual),
    }
}

pub fn expectMonoidLaws(
    comptime C: type,
    comptime T: type,
    comptime is_commutative: bool,
) !void {
    comptime types.assertCombinator(C);

    var prng = std.Random.DefaultPrng.init(0xdead_beef);
    const random = prng.random();

    const empty = C.init();

    // Empty identity: merge(empty, empty) == empty
    var empty_merged = empty;
    empty_merged.merge(&empty);
    try expectOutputsEqual(empty_merged.finalize(), empty.finalize());

    for (0..64) |_| {
        var a = C.init();
        var b = C.init();
        var c = C.init();

        a.update(drawValue(T, random));
        b.update(drawValue(T, random));
        c.update(drawValue(T, random));

        // Left identity: merge(empty, a) == a
        var left_id = C.init();
        left_id.merge(&a);
        try expectOutputsEqual(left_id.finalize(), a.finalize());

        // Right identity: merge(a, empty) == a
        var right_id = a;
        right_id.merge(&empty);
        try expectOutputsEqual(right_id.finalize(), a.finalize());

        // Associativity: merge(merge(a, b), c) == merge(a, merge(b, c))
        var lhs = a;
        lhs.merge(&b);
        lhs.merge(&c);

        var bc = b;
        bc.merge(&c);
        var rhs = a;
        rhs.merge(&bc);
        try expectOutputsEqual(lhs.finalize(), rhs.finalize());

        if (is_commutative) {
            // Commutativity: merge(a, b) == merge(b, a)
            var ab = a;
            ab.merge(&b);
            var ba = b;
            ba.merge(&a);
            try expectOutputsEqual(ab.finalize(), ba.finalize());
        }
    }
}
