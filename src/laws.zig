const std = @import("std");
const assert = std.debug.assert;

const arrow = @import("arrow.zig");
const ArrowArray = arrow.ArrowArray;
const ArrowSchema = arrow.ArrowSchema;
const types = @import("types.zig");

pub const arrow_column_len_max: usize = 256;

const poison_string = "POISON_NULL_SLOT";
const utf8_slot_bytes_max: usize = poison_string.len;

const sample_strings = [_][]const u8{
    "",
    "a",
    "ab",
    "algecat",
    "monoid",
    "hello",
    "world",
};

const interesting_lengths = [_]usize{
    0,  1,  2,  7,  8,  9,  15,  16,  17,
    31, 32, 33, 63, 64, 65, 127, 128, 129,
};

const interesting_offsets = [_]usize{
    0, 1, 2, 7, 8, 9, 15, 16, 31, 32, 63, 64, 65,
};

pub const ValuePolicy = enum {
    full_range,
    bounded_sum,
};

pub const NullPattern = enum {
    all_valid,
    all_null,
    random_25_null,
    random_50_null,
    random_75_null,
    sparse_null,
    sparse_valid,
    alternating_even,
    alternating_odd,
    first_half_null,
    second_half_null,
};

pub const ValidityEncoding = enum {
    bitmap_unknown_null_count,
    bitmap_exact_null_count,
    omitted_null_count_zero,
    omitted_null_count_unknown,
};

pub const FillArrowOptions = struct {
    offset: usize,
    len: usize,
    null_pattern: NullPattern,
    validity_encoding: ValidityEncoding,
    null_data_buffers_when_empty: bool = false,
};

pub fn valuePolicyForOp(comptime op: anytype) ValuePolicy {
    return switch (op) {
        .sum, .average => .bounded_sum,
        else => .full_range,
    };
}

/// Draws bytes from either `std.Random` (property tests) or `*std.testing.Smith` (fuzz tests).
pub fn drawBytes(source: anytype, out: []u8) void {
    switch (@TypeOf(source)) {
        std.Random => source.bytes(out),
        *std.testing.Smith => source.bytes(out),
        else => @compileError(
            "expected std.Random or *std.testing.Smith, got " ++ @typeName(@TypeOf(source)),
        ),
    }
}

/// Draws one byte from either `std.Random` (property tests) or `*std.testing.Smith` (fuzz tests).
pub fn drawByte(source: anytype) u8 {
    var buf: [1]u8 = undefined;
    drawBytes(source, &buf);
    return buf[0];
}

fn drawRawInt(comptime Int: type, source: anytype) Int {
    var buf: [@sizeOf(Int)]u8 = undefined;
    drawBytes(source, &buf);
    return std.mem.readInt(Int, &buf, .little);
}

fn drawEnum(comptime E: type, source: anytype) E {
    const values = std.enums.values(E);
    return values[drawByte(source) % values.len];
}

/// Tracks running sum bounds so long columns never overflow `T` on summing ops
/// (especially `i8`/`u8`).
pub fn ValueDrawer(comptime T: type, comptime policy: ValuePolicy) type {
    return struct {
        const Self = @This();

        element_count_max: usize,
        sum_limit_divisor: i128 = 1,
        running_sum: i128 = 0,

        pub fn init(element_count_max: usize) Self {
            return initWithDivisor(element_count_max, 1);
        }

        pub fn initWithDivisor(element_count_max: usize, sum_limit_divisor: i128) Self {
            assert(element_count_max > 0);
            assert(sum_limit_divisor >= 1);
            return .{
                .element_count_max = element_count_max,
                .sum_limit_divisor = sum_limit_divisor,
                .running_sum = 0,
            };
        }

        pub fn draw(self: *Self, source: anytype) T {
            if (T == bool) {
                return (drawByte(source) & 1) == 1;
            }
            if (T == []const u8) {
                return sample_strings[drawByte(source) % sample_strings.len];
            }

            return switch (@typeInfo(T)) {
                .int => self.drawIntValue(source),
                .float => drawFloatValue(T, policy, source),
                else => @compileError("no generator defined for type " ++ @typeName(T)),
            };
        }

        fn drawIntValue(self: *Self, source: anytype) T {
            const info = @typeInfo(T).int;
            if (comptime policy == .full_range) {
                return drawFullRangeInt(T, source);
            }

            const max_val: i128 = @divFloor(
                @as(i128, std.math.maxInt(T)),
                self.sum_limit_divisor,
            );
            const min_val: i128 = @divTrunc(
                @as(i128, std.math.minInt(T)),
                self.sum_limit_divisor,
            );
            const count_i128: i128 = @intCast(self.element_count_max);
            const per_element_limit_raw: i128 = @divFloor(max_val, count_i128);

            if (per_element_limit_raw >= 1) {
                const limit: T = @intCast(per_element_limit_raw);
                const val = drawBoundedInt(T, limit, source);
                self.running_sum += val;
                return val;
            }

            // Narrow types (e.g. i8/u8) with len > maxInt(T): emit {-1, 0, 1} / {0, 1}
            // guarded against running_sum overflow so long SIMD columns stay overflow-free.
            const raw = drawByte(source);
            if (info.signedness == .signed) {
                var step: i128 = @as(i128, @intCast(raw % 3)) - 1;
                if (self.running_sum + step > max_val or self.running_sum + step < min_val) {
                    step = -step;
                }
                if (self.running_sum + step > max_val or self.running_sum + step < min_val) {
                    step = 0;
                }
                self.running_sum += step;
                return @intCast(step);
            } else {
                var step: i128 = @intCast(raw & 1);
                if (self.running_sum + step > max_val) {
                    step = 0;
                }
                self.running_sum += step;
                return @intCast(step);
            }
        }
    };
}

fn drawFullRangeInt(comptime T: type, source: anytype) T {
    const info = @typeInfo(T).int;
    const selector = drawByte(source) & 15;
    if (info.signedness == .signed) {
        return switch (selector) {
            0 => std.math.minInt(T),
            1 => std.math.maxInt(T),
            2 => 0,
            3 => 1,
            4 => -1,
            else => drawRawInt(T, source),
        };
    } else {
        const high_bit: T = (@as(T, 1) << (info.bits - 1));
        return switch (selector) {
            0 => 0,
            1 => 1,
            2 => std.math.maxInt(T),
            3 => high_bit,
            4 => high_bit - 1,
            else => drawRawInt(T, source),
        };
    }
}

fn drawBoundedInt(comptime T: type, limit: T, source: anytype) T {
    assert(limit >= 0);
    const info = @typeInfo(T).int;
    const Unsigned = @Int(.unsigned, info.bits);
    const selector = drawByte(source) & 7;

    if (info.signedness == .signed) {
        if (selector == 0) return limit;
        if (selector == 1) return -limit;
        if (selector == 2) return 0;

        const limit_u: Unsigned = @intCast(limit);
        const span: u128 = @as(u128, limit_u) * 2 + 1;
        const mag: u128 = @as(u128, drawRawInt(Unsigned, source)) % span;
        const signed_val: i128 = @as(i128, @intCast(mag)) - @as(i128, limit);
        return @intCast(signed_val);
    } else {
        if (selector == 0) return 0;
        if (selector == 1) return limit;
        if (limit == std.math.maxInt(T)) return drawRawInt(T, source);

        const span: u128 = @as(u128, limit) + 1;
        return @intCast(@as(u128, drawRawInt(T, source)) % span);
    }
}

fn drawFloatValue(comptime T: type, comptime policy: ValuePolicy, source: anytype) T {
    const selector = drawByte(source) & 15;
    const raw = drawByte(source);
    return switch (selector) {
        0 => 0.0,
        1 => -0.0,
        2 => 0.1,
        3 => -0.3,
        4 => @as(T, 1.0) / @as(T, 3.0),
        5 => -@as(T, 2.0) / @as(T, 7.0),
        6 => if (T == f32) 1e-3 else 1e-6,
        7 => if (T == f32) -1e-3 else -1e-6,
        8 => blk: {
            const scale: T = switch (policy) {
                .bounded_sum => if (T == f32) 1e1 else 1e4,
                .full_range => if (T == f32) 1e6 else 1e12,
            };
            const grid: i16 = @as(i16, raw % 21) - 10;
            break :blk @as(T, @floatFromInt(grid)) * scale;
        },
        9 => blk: {
            if (comptime policy == .full_range) {
                break :blk if ((raw & 1) == 0) std.math.floatMin(T) else -std.math.floatMin(T);
            }
            const grid: i16 = @as(i16, raw % 81) - 40;
            break :blk @as(T, @floatFromInt(grid)) / 4.0;
        },
        else => blk: {
            const grid: i16 = @as(i16, raw % 81) - 40;
            break :blk @as(T, @floatFromInt(grid)) / 4.0;
        },
    };
}

/// Generates non-zero poison values for Arrow null slots and out-of-slice padding.
/// Any unmasked SIMD lane or out-of-bounds read immediately corrupts the result.
fn drawPoisonValue(comptime T: type, source: anytype) T {
    if (T == bool) {
        return (drawByte(source) & 1) == 1;
    }
    if (T == []const u8) {
        return poison_string;
    }
    return switch (@typeInfo(T)) {
        .int => |info| blk: {
            const selector = drawByte(source) & 3;
            if (info.signedness == .signed) {
                break :blk switch (selector) {
                    0 => std.math.maxInt(T),
                    1 => std.math.minInt(T),
                    else => drawRawInt(T, source) | 1,
                };
            } else {
                const high_bit: T = (@as(T, 1) << (info.bits - 1));
                break :blk switch (selector) {
                    0 => std.math.maxInt(T),
                    1 => high_bit,
                    else => drawRawInt(T, source) | 1,
                };
            }
        },
        .float => blk: {
            // Mix NaN/Inf with extreme finite values: NaN catches `val * mask` bugs,
            // while finite extremes catch unmasked min/max where NaN may be ignored.
            break :blk switch (drawByte(source) & 7) {
                0, 1 => std.math.nan(T),
                2 => std.math.inf(T),
                3 => -std.math.inf(T),
                4 => std.math.floatMax(T),
                5 => -std.math.floatMax(T),
                6 => 12345.5,
                else => -12345.5,
            };
        },
        else => @compileError("no poison generator defined for type " ++ @typeName(T)),
    };
}

pub fn drawValue(comptime T: type, source: anytype) T {
    var drawer = ValueDrawer(T, .bounded_sum).init(12);
    return drawer.draw(source);
}

fn fillAccumulatorWithLen(
    comptime C: type,
    comptime T: type,
    comptime policy: ValuePolicy,
    count: usize,
    sum_limit_divisor: i128,
    source: anytype,
) C {
    var drawer = ValueDrawer(T, policy).initWithDivisor(@max(count, 1), sum_limit_divisor);
    var acc = C.init();
    for (0..count) |_| {
        acc.update(drawer.draw(source));
    }
    return acc;
}

fn drawMonoidCount(source: anytype) usize {
    const mode = drawByte(source);
    if ((mode & 1) == 0) {
        const small_interesting = [_]usize{ 0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65 };
        return small_interesting[drawByte(source) % small_interesting.len];
    }
    return @as(usize, drawByte(source)) % 66;
}

/// Drawn nullable column encoded into real Arrow C Data Interface buffers for any legal type `T`:
/// - Numeric `T`: 2 buffers (`[0]` optional validity bitmap, `[1]` contiguous `T` values).
/// - `bool`: 2 buffers (`[0]` optional validity bitmap, `[1]` LSB-first bit-packed values).
/// - `[]const u8`: 3 buffers (`[0]` optional validity bitmap, `[1]` `i32` offsets,
///   `[2]` UTF-8 bytes).
pub fn DrawnArrowColumn(comptime T: type, comptime total_len_max: usize) type {
    const bitmap_len = (total_len_max + 7) / 8;
    const is_numeric = T != []const u8 and T != bool;
    const utf8_bytes_max = total_len_max * utf8_slot_bytes_max;

    return struct {
        column: [total_len_max]?T,
        values: if (is_numeric) [total_len_max]T else void,
        bool_bits: if (T == bool) [bitmap_len]u8 else void,
        utf8_offsets: if (T == []const u8) [total_len_max + 1]i32 else void,
        utf8_bytes: if (T == []const u8) [utf8_bytes_max]u8 else void,
        bitmap_bytes: [bitmap_len]u8,
        buffers: [3]?*const anyopaque,
        n_buffers: i64,
        offset: usize,
        len: usize,
        null_count: i64,
        actual_null_count: usize,

        pub fn array(self: *const @This()) ArrowArray {
            return .{
                .length = @intCast(self.len),
                .null_count = self.null_count,
                .offset = @intCast(self.offset),
                .n_buffers = self.n_buffers,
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

fn decideIsNull(
    pattern: NullPattern,
    rel_index: usize,
    len: usize,
    special_index: usize,
    source: anytype,
) bool {
    return switch (pattern) {
        .all_valid => false,
        .all_null => true,
        .random_25_null => (drawByte(source) & 3) == 0,
        .random_50_null => (drawByte(source) & 1) == 0,
        .random_75_null => (drawByte(source) & 3) != 0,
        .sparse_null => rel_index == special_index,
        .sparse_valid => rel_index != special_index,
        .alternating_even => (rel_index & 1) == 0,
        .alternating_odd => (rel_index & 1) == 1,
        .first_half_null => rel_index < (len / 2),
        .second_half_null => rel_index >= (len / 2),
    };
}

/// Draws a nullable `?T` column in-place and encodes it into Arrow C Data Interface buffers.
/// Null slots, out-of-slice slots, and trailing bitmap bits are poisoned to catch masking bugs.
pub fn fillArrowColumn(
    comptime T: type,
    comptime policy: ValuePolicy,
    comptime total_len_max: usize,
    out: *DrawnArrowColumn(T, total_len_max),
    options: FillArrowOptions,
    drawer: *ValueDrawer(T, policy),
    source: anytype,
) void {
    assert(options.offset <= total_len_max);
    assert(options.len <= total_len_max - options.offset);

    const is_numeric = T != []const u8 and T != bool;

    // Initialize every bitmap bit to 1 so out-of-slice slots and trailing high bits in the
    // final byte are marked valid — catching missing offset handling or missing tail masks.
    out.bitmap_bytes = @splat(0xFF);
    out.offset = options.offset;
    out.len = options.len;
    out.actual_null_count = 0;

    if (comptime T == bool) {
        out.bool_bits = @splat(0xFF);
    } else if (comptime T == []const u8) {
        out.utf8_offsets[0] = 0;
    }

    const special_index: usize = if (options.len > 0)
        @as(usize, drawByte(source)) % options.len
    else
        0;

    var utf8_cursor: usize = 0;
    const total_populated = options.offset + options.len;
    // Populate one extra byte of trailing slots when space allows so out-of-bounds reads
    // immediately past `offset + len` hit valid-marked poison values.
    const fill_end = @min(total_len_max, total_populated + 8);

    for (0..fill_end) |index| {
        const in_slice = index >= options.offset and index < total_populated;
        const byte_index = index >> 3;
        const shift: u3 = @intCast(index & 7);
        const bit_mask = @as(u8, 1) << shift;

        var encoded_value: T = undefined;
        if (!in_slice) {
            out.column[index] = null;
            encoded_value = drawPoisonValue(T, source);
        } else {
            const rel_index = index - options.offset;
            const is_null = decideIsNull(
                options.null_pattern,
                rel_index,
                options.len,
                special_index,
                source,
            );
            if (is_null) {
                out.column[index] = null;
                out.actual_null_count += 1;
                out.bitmap_bytes[byte_index] &= ~bit_mask;
                encoded_value = drawPoisonValue(T, source);
            } else {
                const value = drawer.draw(source);
                out.column[index] = value;
                encoded_value = value;
            }
        }

        if (comptime is_numeric) {
            out.values[index] = encoded_value;
        } else if (comptime T == bool) {
            if (encoded_value) {
                out.bool_bits[byte_index] |= bit_mask;
            } else {
                out.bool_bits[byte_index] &= ~bit_mask;
            }
        } else if (comptime T == []const u8) {
            assert(utf8_cursor + encoded_value.len <= out.utf8_bytes.len);
            @memcpy(
                out.utf8_bytes[utf8_cursor .. utf8_cursor + encoded_value.len],
                encoded_value,
            );
            utf8_cursor += encoded_value.len;
            out.utf8_offsets[index + 1] = @intCast(utf8_cursor);
        }
    }

    const effective_encoding: ValidityEncoding = if (out.actual_null_count == 0)
        options.validity_encoding
    else switch (options.validity_encoding) {
        .bitmap_exact_null_count => .bitmap_exact_null_count,
        else => .bitmap_unknown_null_count,
    };

    const validity_buf: ?*const anyopaque = switch (effective_encoding) {
        .omitted_null_count_zero, .omitted_null_count_unknown => null,
        .bitmap_unknown_null_count, .bitmap_exact_null_count => @ptrCast(&out.bitmap_bytes),
    };

    out.null_count = switch (effective_encoding) {
        .omitted_null_count_zero => 0,
        .omitted_null_count_unknown, .bitmap_unknown_null_count => -1,
        .bitmap_exact_null_count => @intCast(out.actual_null_count),
    };

    const omit_data_buffers = options.len == 0 and options.null_data_buffers_when_empty;

    if (comptime T == []const u8) {
        out.n_buffers = 3;
        out.buffers = .{
            validity_buf,
            if (omit_data_buffers) null else @ptrCast(&out.utf8_offsets),
            if (omit_data_buffers) null else @ptrCast(&out.utf8_bytes),
        };
    } else if (comptime T == bool) {
        out.n_buffers = 2;
        out.buffers = .{
            validity_buf,
            if (omit_data_buffers) null else @ptrCast(&out.bool_bits),
            null,
        };
    } else {
        out.n_buffers = 2;
        out.buffers = .{
            validity_buf,
            if (omit_data_buffers) null else @ptrCast(&out.values),
            null,
        };
    }
}

fn drawArrowShape(source: anytype) struct { offset: usize, len: usize } {
    const mode = drawByte(source);
    const offset: usize = if ((mode & 1) == 0)
        interesting_offsets[drawByte(source) % interesting_offsets.len]
    else
        @as(usize, drawByte(source)) % 66;

    const remaining = arrow_column_len_max - offset;
    const len_raw: usize = if ((mode & 2) == 0)
        interesting_lengths[drawByte(source) % interesting_lengths.len]
    else
        @as(usize, drawByte(source)) % (remaining + 1);

    return .{
        .offset = offset,
        .len = @min(len_raw, remaining),
    };
}

fn runArrowBatchCheck(
    comptime op: anytype,
    comptime T: type,
    comptime policy: ValuePolicy,
    oracle: *op.Combinator(T),
    actual: *op.Combinator(T),
    options: FillArrowOptions,
    drawer: *ValueDrawer(T, policy),
    source: anytype,
) !void {
    var drawn: DrawnArrowColumn(T, arrow_column_len_max) = undefined;
    fillArrowColumn(T, policy, arrow_column_len_max, &drawn, options, drawer, source);
    const array = drawn.array();

    for (drawn.column[drawn.offset .. drawn.offset + drawn.len]) |maybe_value| {
        if (maybe_value) |value| {
            oracle.update(value);
        }
    }

    const base_schema: ArrowSchema = .{
        .format = null,
        .name = null,
        .metadata = null,
        .flags = 0,
        .n_children = 0,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };

    if (array.null_count == 0) {
        var actual_non_null = actual.*;
        op.updateFromArrow(T, false, &actual_non_null, &array);
        try expectOutputsEqualForInput(T, actual_non_null.finalize(), oracle.finalize());

        var actual_schema_non_null = actual.*;
        op.updateFromArrowWithSchema(T, &actual_schema_non_null, &base_schema, &array);
        try expectOutputsEqualForInput(T, actual_schema_non_null.finalize(), oracle.finalize());
    }

    var nullable_schema = base_schema;
    nullable_schema.flags = arrow.ARROW_FLAG_NULLABLE;
    var actual_schema_nullable = actual.*;
    op.updateFromArrowWithSchema(T, &actual_schema_nullable, &nullable_schema, &array);
    try expectOutputsEqualForInput(T, actual_schema_nullable.finalize(), oracle.finalize());

    op.updateFromArrow(T, true, actual, &array);
    try expectOutputsEqualForInput(T, actual.finalize(), oracle.finalize());
}

fn verifyPostMergeState(
    comptime C: type,
    comptime T: type,
    comptime policy: ValuePolicy,
    oracle: *C,
    actual: *C,
    drawer: *ValueDrawer(T, policy),
    source: anytype,
) !void {
    // Merging a fresh non-empty accumulator catches corrupt internal IR (e.g. wrong
    // sum/count ratio in Average or wrong m2/mean/count in Variance) that happens to
    // produce the same finalize() output before merging.
    const extra_count = 1 + (drawByte(source) % 4);
    var extra = C.init();
    for (0..extra_count) |_| {
        extra.update(drawer.draw(source));
    }
    oracle.merge(&extra);
    actual.merge(&extra);
    try expectOutputsEqualForInput(T, actual.finalize(), oracle.finalize());
}

/// Oracle test: draws pre-seed state, 1-2 nullable Arrow batches with varied shapes,
/// null patterns, and validity encodings, and checks both `finalize()` and post-merge IR
/// equivalence against the plain `update()` loop.
pub fn expectArrowOracle(comptime op: anytype, comptime T: type, source: anytype) !void {
    const C = comptime op.Combinator(T);
    const policy = comptime valuePolicyForOp(op);

    const pre_seed_count: usize = drawByte(source) % 5;
    const batch_count: usize = 1 + (drawByte(source) & 1);

    // Conservative upper bound across pre-seed + batches + post-merge extra.
    const max_total_updates = pre_seed_count + (batch_count * arrow_column_len_max) + 4;
    var drawer = ValueDrawer(T, policy).init(max_total_updates);

    var oracle = C.init();
    var actual = C.init();
    for (0..pre_seed_count) |_| {
        const value = drawer.draw(source);
        oracle.update(value);
        actual.update(value);
    }

    for (0..batch_count) |_| {
        const shape = drawArrowShape(source);
        const options: FillArrowOptions = .{
            .offset = shape.offset,
            .len = shape.len,
            .null_pattern = drawEnum(NullPattern, source),
            .validity_encoding = drawEnum(ValidityEncoding, source),
            .null_data_buffers_when_empty = (drawByte(source) & 1) == 1,
        };
        try runArrowBatchCheck(op, T, policy, &oracle, &actual, options, &drawer, source);
    }

    try verifyPostMergeState(C, T, policy, &oracle, &actual, &drawer, source);
}

/// Deterministic edge-case matrix for `Op.updateFromArrow`: guarantees coverage of SIMD
/// lane boundaries, 64-bit bitmap word boundaries, empty/single arrays, all Arrow validity
/// encodings, null patterns, and both fresh and pre-seeded accumulators on every test run.
pub fn expectArrowEdgeCases(comptime op: anytype, comptime T: type) !void {
    const C = comptime op.Combinator(T);
    const policy = comptime valuePolicyForOp(op);

    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();

    const edge_shapes = [_]struct { offset: usize, len: usize }{
        // Empty arrays at aligned, bit-unaligned, and word-aligned offsets.
        .{ .offset = 0, .len = 0 },
        .{ .offset = 1, .len = 0 },
        .{ .offset = 64, .len = 0 },
        // Single-element arrays across byte and 64-bit word boundaries.
        .{ .offset = 0, .len = 1 },
        .{ .offset = 1, .len = 1 },
        .{ .offset = 7, .len = 1 },
        .{ .offset = 8, .len = 1 },
        .{ .offset = 63, .len = 1 },
        .{ .offset = 64, .len = 1 },
        // SIMD and bitmap word boundaries with offset 0.
        .{ .offset = 0, .len = 7 },
        .{ .offset = 0, .len = 8 },
        .{ .offset = 0, .len = 9 },
        .{ .offset = 0, .len = 15 },
        .{ .offset = 0, .len = 16 },
        .{ .offset = 0, .len = 17 },
        .{ .offset = 0, .len = 31 },
        .{ .offset = 0, .len = 32 },
        .{ .offset = 0, .len = 33 },
        .{ .offset = 0, .len = 63 },
        .{ .offset = 0, .len = 64 },
        .{ .offset = 0, .len = 65 },
        .{ .offset = 0, .len = 128 },
        .{ .offset = 0, .len = 129 },
        // Unaligned and cross-word offsets.
        .{ .offset = 1, .len = 7 },
        .{ .offset = 1, .len = 16 },
        .{ .offset = 1, .len = 64 },
        .{ .offset = 1, .len = 129 },
        .{ .offset = 7, .len = 2 },
        .{ .offset = 7, .len = 65 },
        .{ .offset = 8, .len = 64 },
        .{ .offset = 63, .len = 2 },
        .{ .offset = 63, .len = 66 },
        .{ .offset = 64, .len = 65 },
    };

    const edge_modes = [_]struct {
        pattern: NullPattern,
        encoding: ValidityEncoding,
        pre_seed: usize,
        null_data_when_empty: bool,
    }{
        .{
            .pattern = .all_valid,
            .encoding = .omitted_null_count_zero,
            .pre_seed = 0,
            .null_data_when_empty = true,
        },
        .{
            .pattern = .all_valid,
            .encoding = .omitted_null_count_unknown,
            .pre_seed = 2,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .all_valid,
            .encoding = .bitmap_exact_null_count,
            .pre_seed = 0,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .all_valid,
            .encoding = .bitmap_unknown_null_count,
            .pre_seed = 3,
            .null_data_when_empty = true,
        },
        .{
            .pattern = .all_null,
            .encoding = .bitmap_exact_null_count,
            .pre_seed = 0,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .all_null,
            .encoding = .bitmap_unknown_null_count,
            .pre_seed = 2,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .alternating_even,
            .encoding = .bitmap_unknown_null_count,
            .pre_seed = 0,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .sparse_null,
            .encoding = .bitmap_exact_null_count,
            .pre_seed = 1,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .sparse_valid,
            .encoding = .bitmap_unknown_null_count,
            .pre_seed = 0,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .first_half_null,
            .encoding = .bitmap_exact_null_count,
            .pre_seed = 0,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .first_half_null,
            .encoding = .bitmap_unknown_null_count,
            .pre_seed = 1,
            .null_data_when_empty = false,
        },
        .{
            .pattern = .second_half_null,
            .encoding = .bitmap_unknown_null_count,
            .pre_seed = 2,
            .null_data_when_empty = false,
        },
    };

    for (edge_shapes) |shape| {
        for (edge_modes) |mode| {
            const total_max = mode.pre_seed + shape.len + 4;
            var drawer = ValueDrawer(T, policy).init(@max(total_max, 1));

            var oracle = C.init();
            var actual = C.init();
            for (0..mode.pre_seed) |_| {
                const value = drawer.draw(random);
                oracle.update(value);
                actual.update(value);
            }

            const options: FillArrowOptions = .{
                .offset = shape.offset,
                .len = shape.len,
                .null_pattern = mode.pattern,
                .validity_encoding = mode.encoding,
                .null_data_buffers_when_empty = mode.null_data_when_empty,
            };
            try runArrowBatchCheck(op, T, policy, &oracle, &actual, options, &drawer, random);
            try verifyPostMergeState(C, T, policy, &oracle, &actual, &drawer, random);
        }
    }
}

pub fn expectOutputsEqual(actual: anytype, expected: @TypeOf(actual)) !void {
    try expectOutputsEqualForInput(@TypeOf(actual), actual, expected);
}

pub fn expectOutputsEqualForInput(
    comptime InputT: type,
    actual: anytype,
    expected: @TypeOf(actual),
) !void {
    const Out = @TypeOf(actual);
    if (Out == []const u8) {
        try std.testing.expectEqualStrings(expected, actual);
        return;
    }
    switch (@typeInfo(Out)) {
        .float => {
            if (actual == expected) return;
            // Relative tolerance alone fails when expected is 0.0 and reordered float sums
            // or parallel Welford variance produce ~1e-16 rounding noise. Combinators like
            // Average(f32) return f64 but accumulate in f32, so scale tolerance by InputT.
            const is_f32_precision = Out == f32 or InputT == f32;
            const abs_tol: Out = if (is_f32_precision) 1e-4 else 1e-9;
            const rel_tol: Out = if (is_f32_precision) 1e-4 else 1e-6;
            if (@abs(actual - expected) <= abs_tol) return;
            try std.testing.expectApproxEqRel(expected, actual, rel_tol);
        },
        .optional => {
            if (actual == null or expected == null) {
                try std.testing.expectEqual(expected, actual);
                return;
            }
            try expectOutputsEqualForInput(InputT, actual.?, expected.?);
        },
        .@"struct" => |info| {
            inline for (info.field_names) |field_name| {
                try expectOutputsEqualForInput(
                    InputT,
                    @field(actual, field_name),
                    @field(expected, field_name),
                );
            }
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

fn runBulkMergeCheck(
    comptime C: type,
    comptime T: type,
    comptime policy: ValuePolicy,
    bulk: *C,
    sequential: *C,
    batch_len: usize,
    drawer: *ValueDrawer(T, policy),
    source: anytype,
) !void {
    assert(batch_len <= arrow_column_len_max);
    var batch_buf: [arrow_column_len_max]T = undefined;
    for (batch_buf[0..batch_len]) |*slot| {
        slot.* = drawer.draw(source);
    }
    const batch = batch_buf[0..batch_len];

    bulk.bulkMerge(batch);
    for (batch) |value| {
        sequential.update(value);
    }
    try expectOutputsEqualForInput(T, bulk.finalize(), sequential.finalize());
}

fn checkSplitHomomorphism(
    comptime C: type,
    comptime T: type,
    comptime policy: ValuePolicy,
    len_a: usize,
    len_b: usize,
    source: anytype,
) !void {
    const total = len_a + len_b;
    var drawer = ValueDrawer(T, policy).init(@max(total, 1));

    var left = C.init();
    var right = C.init();
    var combined_seq = C.init();

    for (0..len_a) |_| {
        const value = drawer.draw(source);
        left.update(value);
        combined_seq.update(value);
    }
    for (0..len_b) |_| {
        const value = drawer.draw(source);
        right.update(value);
        combined_seq.update(value);
    }

    var combined_merged = left;
    combined_merged.merge(&right);
    try expectOutputsEqualForInput(T, combined_merged.finalize(), combined_seq.finalize());
}

pub fn expectMonoidLaws(
    comptime C: type,
    comptime T: type,
    comptime is_commutative: bool,
    comptime policy: ValuePolicy,
    source: anytype,
) !void {
    comptime types.assertCombinator(C);

    const empty = C.init();

    // Empty identity: merge(empty, empty) == empty
    var empty_merged = empty;
    empty_merged.merge(&empty);
    try expectOutputsEqualForInput(T, empty_merged.finalize(), empty.finalize());

    // Divisor of 3 guarantees a + b + c and self-merge a + a stay within [minInt(T), maxInt(T)].
    const a = fillAccumulatorWithLen(C, T, policy, drawMonoidCount(source), 3, source);
    const b = fillAccumulatorWithLen(C, T, policy, drawMonoidCount(source), 3, source);
    const c = fillAccumulatorWithLen(C, T, policy, drawMonoidCount(source), 3, source);

    // Left identity: merge(empty, a) == a
    var left_id = C.init();
    left_id.merge(&a);
    try expectOutputsEqualForInput(T, left_id.finalize(), a.finalize());

    // Right identity: merge(a, empty) == a
    var right_id = a;
    right_id.merge(&empty);
    try expectOutputsEqualForInput(T, right_id.finalize(), a.finalize());

    // Associativity: merge(merge(a, b), c) == merge(a, merge(b, c))
    var lhs = a;
    lhs.merge(&b);
    lhs.merge(&c);

    var bc = b;
    bc.merge(&c);
    var rhs = a;
    rhs.merge(&bc);
    try expectOutputsEqualForInput(T, lhs.finalize(), rhs.finalize());

    if (is_commutative) {
        // Commutativity: merge(a, b) == merge(b, a)
        var ab = a;
        ab.merge(&b);
        var ba = b;
        ba.merge(&a);
        try expectOutputsEqualForInput(T, ab.finalize(), ba.finalize());
    }

    // Self-aliasing merge: a.merge(&a) must match merging two distinct copies of a.
    var self_aliased = a;
    self_aliased.merge(&self_aliased);
    var self_reference = a;
    self_reference.merge(&a);
    try expectOutputsEqualForInput(T, self_aliased.finalize(), self_reference.finalize());

    // Homomorphism / split equivalence: merge(from(xs), from(ys)) == from(xs ++ ys).
    const split_left = drawMonoidCount(source);
    const split_right = drawMonoidCount(source);
    try checkSplitHomomorphism(C, T, policy, split_left, split_right, source);

    // SIMD-scale bulkMerge equivalence with pre-seeding, multi-batch, and post-merge IR check.
    const pre_seed_count: usize = drawByte(source) % 5;
    const batch_count: usize = 1 + (drawByte(source) & 1);
    const max_bulk_updates = pre_seed_count + (batch_count * arrow_column_len_max) + 4;
    var bulk_drawer = ValueDrawer(T, policy).init(max_bulk_updates);

    var bulk = C.init();
    var sequential = C.init();
    for (0..pre_seed_count) |_| {
        const value = bulk_drawer.draw(source);
        bulk.update(value);
        sequential.update(value);
    }

    for (0..batch_count) |_| {
        const batch_len: usize = if ((drawByte(source) & 1) == 0)
            interesting_lengths[drawByte(source) % interesting_lengths.len]
        else
            @as(usize, drawByte(source)) % (arrow_column_len_max + 1);
        try runBulkMergeCheck(
            C,
            T,
            policy,
            &bulk,
            &sequential,
            batch_len,
            &bulk_drawer,
            source,
        );
    }

    try verifyPostMergeState(C, T, policy, &sequential, &bulk, &bulk_drawer, source);
}

/// Deterministic edge-case matrix for `bulkMerge` and `merge`: covers SIMD lane boundaries,
/// empty/single batches, fresh and pre-seeded accumulators, skewed split homomorphism,
/// and self-aliasing `merge(&self)`.
pub fn expectMonoidEdgeCases(comptime op: anytype, comptime T: type) !void {
    const C = comptime op.Combinator(T);
    const policy = comptime valuePolicyForOp(op);
    comptime types.assertCombinator(C);

    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();

    // Sweep SIMD boundary lengths for bulkMerge (both fresh and pre-seeded).
    for (interesting_lengths) |batch_len| {
        for ([_]usize{ 0, 3 }) |pre_seed_count| {
            const total_max = pre_seed_count + batch_len + 4;
            var drawer = ValueDrawer(T, policy).init(@max(total_max, 1));

            var bulk = C.init();
            var sequential = C.init();
            for (0..pre_seed_count) |_| {
                const value = drawer.draw(random);
                bulk.update(value);
                sequential.update(value);
            }

            try runBulkMergeCheck(
                C,
                T,
                policy,
                &bulk,
                &sequential,
                batch_len,
                &drawer,
                random,
            );
            try verifyPostMergeState(C, T, policy, &sequential, &bulk, &drawer, random);
        }
    }

    // Sweep skewed split sizes for merge homomorphism and self-aliasing.
    const skewed_splits = [_]struct { left: usize, right: usize }{
        .{ .left = 0, .right = 0 },
        .{ .left = 0, .right = 1 },
        .{ .left = 1, .right = 0 },
        .{ .left = 1, .right = 1 },
        .{ .left = 1, .right = 65 },
        .{ .left = 65, .right = 1 },
        .{ .left = 16, .right = 33 },
        .{ .left = 64, .right = 65 },
    };

    for (skewed_splits) |split| {
        try checkSplitHomomorphism(C, T, policy, split.left, split.right, random);

        const a = fillAccumulatorWithLen(C, T, policy, split.left, 2, random);
        var self_aliased = a;
        self_aliased.merge(&self_aliased);
        var self_reference = a;
        self_reference.merge(&a);
        try expectOutputsEqualForInput(T, self_aliased.finalize(), self_reference.finalize());
    }
}
