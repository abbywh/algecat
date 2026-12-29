const std = @import("std");

const ArrowArray = @import("arrow.zig").ArrowArray;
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

/// Draws one byte from either `std.Random` (property tests) or
/// `*std.testing.Smith` (fuzz tests)
pub fn drawByte(source: anytype) u8 {
    return switch (@TypeOf(source)) {
        std.Random => source.int(u8),
        *std.testing.Smith => blk: {
            var buf: [1]u8 = undefined;
            source.bytes(&buf);
            break :blk buf[0];
        },
        else => @compileError(
            "expected std.Random or *std.testing.Smith, got " ++ @typeName(@TypeOf(source)),
        ),
    };
}

pub fn drawValue(comptime T: type, source: anytype) T {
    const raw = drawByte(source);
    if (T == bool) {
        return (raw & 1) == 1;
    }
    if (T == []const u8) {
        return sample_strings[raw % sample_strings.len];
    }

    return switch (@typeInfo(T)) {
        .int => |info| switch (info.signedness) {
            .signed => @as(T, @intCast(@as(i16, raw % 21) - 10)),
            .unsigned => @as(T, @intCast(raw % 11)),
        },
        .float => blk: {
            // Draw from a small integer grid to avoid NaN/Inf and extreme precision drift.
            const grid: i16 = @as(i16, raw % 81) - 40;
            break :blk @as(T, @floatFromInt(grid)) / 4.0;
        },
        else => @compileError("no generator defined for type " ++ @typeName(T)),
    };
}

fn fillAccumulator(comptime C: type, comptime T: type, source: anytype) C {
    // Up to 4 updates per accumulator keeps a + b + c (<= 12 * 10 = 120) within i8 range.
    const count = drawByte(source) % 5;
    var acc = C.init();
    for (0..count) |_| {
        acc.update(drawValue(T, source));
    }
    return acc;
}

/// Drawn nullable column encoded for Arrow C Data Interface tests.
/// For `bool` and `[]const u8` (used with `.count`), only `bitmap_bytes` is read.
pub fn DrawnArrowColumn(comptime T: type, comptime total_len: usize) type {
    const bitmap_len = (total_len + 7) / 8;
    const is_value_buffer = T != []const u8 and T != bool;
    return struct {
        column: [total_len]?T,
        values: if (is_value_buffer) [total_len]T else void,
        bitmap_bytes: [bitmap_len]u8,
        buffers: [2]?*const anyopaque,
        offset: usize,
        len: usize,
        null_count: i64,

        pub fn array(self: *const @This()) ArrowArray {
            return .{
                .length = @intCast(self.len),
                .null_count = if (self.null_count == 0) 0 else -1,
                .offset = @intCast(self.offset),
                .n_buffers = 2,
                .n_children = 0,
                .buffers = @ptrCast(&self.buffers),
                .children = null,
                .dictionary = null,
                .release = null,
                .private_data = null,
            };
        }
    };
}

/// Draws a nullable `?T` column and encodes it into Arrow primitive + validity buffers.
pub fn fillArrowColumn(
    comptime T: type,
    comptime total_len: usize,
    out: *DrawnArrowColumn(T, total_len),
    offset: usize,
    len: usize,
    source: anytype,
) void {
    const is_value_buffer = T != []const u8 and T != bool;
    if (comptime is_value_buffer) {
        out.values = @splat(0);
    } else {
        out.values = {};
    }
    out.bitmap_bytes = @splat(0);
    out.offset = offset;
    out.len = len;
    out.null_count = 0;

    for (&out.column, 0..) |*slot, i| {
        const is_null = (drawByte(source) & 3) == 0;
        if (is_null) {
            slot.* = null;
            if (i >= offset and i < offset + len) {
                out.null_count += 1;
            }
        } else {
            const value = drawValue(T, source);
            slot.* = value;
            if (comptime is_value_buffer) {
                out.values[i] = value;
            }
            const shift: u3 = @intCast(i & 7);
            out.bitmap_bytes[i >> 3] |= @as(u8, 1) << shift;
        }
    }

    out.buffers = .{
        @ptrCast(&out.bitmap_bytes),
        if (comptime is_value_buffer) @ptrCast(&out.values) else null,
    };
}

/// Oracle test: draws a nullable `?T` column, runs the plain `update()` loop
/// as the oracle, and asserts `op.updateFromArrow` produces the same output.
pub fn expectArrowOracle(comptime op: anytype, comptime T: type, source: anytype) !void {
    const C = comptime op.Combinator(T);

    // Leading/trailing slots exercise non-zero Arrow `offset`.
    var drawn: DrawnArrowColumn(T, 10) = undefined;
    fillArrowColumn(T, 10, &drawn, 1, 8, source);
    const array = drawn.array();

    var oracle = C.init();
    for (drawn.column[drawn.offset .. drawn.offset + drawn.len]) |maybe_value| {
        if (maybe_value) |value| {
            oracle.update(value);
        }
    }

    var actual = C.init();
    op.updateFromArrow(T, &actual, &array);
    try expectOutputsEqual(actual.finalize(), oracle.finalize());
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

/// Runs `check(random)` for `iterations` using `std.testing.random_seed`.
pub fn runProperty(comptime iterations: usize, comptime check: anytype) !void {
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    for (0..iterations) |_| {
        try check(random);
    }
}

pub fn expectMonoidLaws(
    comptime C: type,
    comptime T: type,
    comptime is_commutative: bool,
    source: anytype,
) !void {
    comptime types.assertCombinator(C);

    const empty = C.init();

    // Empty identity: merge(empty, empty) == empty
    var empty_merged = empty;
    empty_merged.merge(&empty);
    try expectOutputsEqual(empty_merged.finalize(), empty.finalize());

    const a = fillAccumulator(C, T, source);
    const b = fillAccumulator(C, T, source);
    const c = fillAccumulator(C, T, source);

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

    // Bulk merge equivalence: bulkMerge(batch) == calling update() for each value.
    const batch_len = drawByte(source) % 5;
    var batch_buf: [4]T = undefined;
    for (batch_buf[0..batch_len]) |*slot| {
        slot.* = drawValue(T, source);
    }
    const batch = batch_buf[0..batch_len];

    var bulk = C.init();
    bulk.bulkMerge(batch);
    var sequential = C.init();
    for (batch) |value| {
        sequential.update(value);
    }
    try expectOutputsEqual(bulk.finalize(), sequential.finalize());
}
