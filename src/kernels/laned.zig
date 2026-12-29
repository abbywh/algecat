const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("../arrow.zig").ArrowArray;
const defaults = @import("../combinators/defaults.zig");
const types = @import("../types.zig");

pub const lanes: usize = 8;

comptime {
    // Matches `ValidityBitmap.Chunk.mask: u8` 1-to-1 so each chunk maps to one SIMD vector.
    assert(lanes == 8);
}

const MaskVec = @Vector(lanes, bool);

fn decodeMask(mask: u8) MaskVec {
    const bit_indices: @Vector(lanes, u3) = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const ones: @Vector(lanes, u8) = @splat(1);
    const zeros: @Vector(lanes, u8) = @splat(0);
    const broadcast: @Vector(lanes, u8) = @splat(mask);
    return ((broadcast >> bit_indices) & ones) != zeros;
}

pub const Sum = struct {
    pub const needs_valid_flag = false;

    pub fn identity(comptime T: type) T {
        return 0;
    }

    pub fn combineVec(
        comptime T: type,
        acc: @Vector(lanes, T),
        vec: @Vector(lanes, T),
    ) @Vector(lanes, T) {
        return if (comptime types.isInt(T)) acc +% vec else acc + vec;
    }

    pub fn combineScalar(comptime T: type, acc: T, value: T) T {
        return if (comptime types.isInt(T)) acc +% value else acc + value;
    }

    pub fn reduceVec(comptime T: type, vec: @Vector(lanes, T)) T {
        if (comptime types.isInt(T)) {
            var total: T = 0;
            inline for (0..lanes) |lane| {
                total +%= vec[lane];
            }
            return total;
        } else {
            return @reduce(.Add, vec);
        }
    }
};

const Extremum = enum { min, max };

pub fn ExtremumSpec(comptime kind: Extremum) type {
    return struct {
        pub const needs_valid_flag = true;

        pub fn identity(comptime T: type) T {
            return switch (@typeInfo(T)) {
                .int => if (kind == .min) std.math.maxInt(T) else std.math.minInt(T),
                .float => if (kind == .min) std.math.inf(T) else -std.math.inf(T),
                else => @compileError("expected numeric type, got " ++ @typeName(T)),
            };
        }

        pub fn combineVec(
            comptime T: type,
            acc: @Vector(lanes, T),
            vec: @Vector(lanes, T),
        ) @Vector(lanes, T) {
            return if (kind == .min) @min(acc, vec) else @max(acc, vec);
        }

        pub fn combineScalar(comptime T: type, acc: T, value: T) T {
            return if (kind == .min) @min(acc, value) else @max(acc, value);
        }

        pub fn reduceVec(comptime T: type, vec: @Vector(lanes, T)) T {
            return @reduce(if (kind == .min) .Min else .Max, vec);
        }
    };
}

pub const Min = ExtremumSpec(.min);
pub const Max = ExtremumSpec(.max);

pub fn ResultTuple(comptime T: type, comptime specs: []const type) type {
    comptime {
        var field_types: [specs.len]type = undefined;
        for (specs, 0..) |Spec, i| {
            field_types[i] = if (Spec.needs_valid_flag) ?T else T;
        }
        const final_types = field_types;
        return @Tuple(&final_types);
    }
}

pub fn ArrowResult(comptime T: type, comptime specs: []const type) type {
    return struct {
        values: ResultTuple(T, specs),
        count: u64,
    };
}

pub fn foldSlice(
    comptime T: type,
    comptime specs: []const type,
    values: []const T,
) ResultTuple(T, specs) {
    types.assertNumeric(T);
    const Results = ResultTuple(T, specs);
    var out: Results = undefined;

    if (values.len == 0) {
        inline for (specs, 0..) |Spec, i| {
            out[i] = if (Spec.needs_valid_flag) null else Spec.identity(T);
        }
        return out;
    }

    const Vec = @Vector(lanes, T);
    var vecs: [specs.len]Vec = undefined;
    inline for (specs, 0..) |Spec, i| {
        vecs[i] = @splat(comptime Spec.identity(T));
    }

    var index: usize = 0;
    for (0..values.len / lanes) |_| {
        const ptr: *align(1) const [lanes]T = @ptrCast(values[index..].ptr);
        const vec: Vec = ptr.*;
        inline for (specs, 0..) |Spec, i| {
            vecs[i] = Spec.combineVec(T, vecs[i], vec);
        }
        index += lanes;
    }

    var tails: [specs.len]T = undefined;
    inline for (specs, 0..) |Spec, i| {
        tails[i] = Spec.reduceVec(T, vecs[i]);
    }

    for (values[index..]) |value| {
        inline for (specs, 0..) |Spec, i| {
            tails[i] = Spec.combineScalar(T, tails[i], value);
        }
    }

    inline for (specs, 0..) |_, i| {
        out[i] = tails[i];
    }
    return out;
}

pub fn foldArrow(
    comptime T: type,
    comptime specs: []const type,
    comptime nullable: bool,
    array: *const ArrowArray,
    comptime track_count: bool,
) ArrowResult(T, specs) {
    types.assertNumeric(T);
    if (!nullable) assert(array.null_count == 0);

    const Results = ResultTuple(T, specs);
    var out: Results = undefined;

    const values = defaults.fixedValuesFromArrow(T, array);
    if (values.len == 0) {
        inline for (specs, 0..) |Spec, i| {
            out[i] = if (Spec.needs_valid_flag) null else Spec.identity(T);
        }
        return .{ .values = out, .count = 0 };
    }

    if (!nullable) {
        return .{
            .values = foldSlice(T, specs, values),
            .count = if (track_count) values.len else 0,
        };
    }
    const bitmap = defaults.validityFromArrow(array) orelse {
        return .{
            .values = foldSlice(T, specs, values),
            .count = if (track_count) values.len else 0,
        };
    };

    const Vec = @Vector(lanes, T);
    var vecs: [specs.len]Vec = undefined;
    var tails: [specs.len]T = undefined;
    inline for (specs, 0..) |Spec, i| {
        const id = comptime Spec.identity(T);
        vecs[i] = @splat(id);
        tails[i] = id;
    }

    var any_vec_valid = false;
    var any_tail_valid = false;
    var count: u64 = 0;

    var iter = bitmap.chunks(values.len);
    while (iter.next()) |chunk| {
        if (chunk.mask == 0x00) continue;

        if (chunk.len == lanes) {
            const ptr: *align(1) const [lanes]T = @ptrCast(values[chunk.start..].ptr);
            const vec: Vec = ptr.*;
            if (chunk.mask == 0xFF) {
                inline for (specs, 0..) |Spec, i| {
                    vecs[i] = Spec.combineVec(T, vecs[i], vec);
                }
                if (comptime track_count) count += lanes;
            } else {
                const mask_vec = decodeMask(chunk.mask);
                inline for (specs, 0..) |Spec, i| {
                    const id_vec: Vec = @splat(comptime Spec.identity(T));
                    // `@select` drops poisoned null lanes (e.g. NaN) before combining.
                    const lane_vals = @select(T, mask_vec, vec, id_vec);
                    vecs[i] = Spec.combineVec(T, vecs[i], lane_vals);
                }
                if (comptime track_count) count += @popCount(chunk.mask);
            }
            any_vec_valid = true;
        } else {
            for (0..chunk.len) |j| {
                if (((chunk.mask >> @intCast(j)) & 1) == 1) {
                    const value = values[chunk.start + j];
                    inline for (specs, 0..) |Spec, i| {
                        if (comptime Spec.needs_valid_flag) {
                            if (!any_tail_valid) {
                                tails[i] = value;
                            } else {
                                tails[i] = Spec.combineScalar(T, tails[i], value);
                            }
                        } else {
                            tails[i] = Spec.combineScalar(T, tails[i], value);
                        }
                    }
                    any_tail_valid = true;
                    if (comptime track_count) count += 1;
                }
            }
        }
    }

    inline for (specs, 0..) |Spec, i| {
        if (comptime Spec.needs_valid_flag) {
            if (!any_vec_valid and !any_tail_valid) {
                out[i] = null;
            } else if (any_vec_valid and any_tail_valid) {
                out[i] = Spec.combineScalar(T, Spec.reduceVec(T, vecs[i]), tails[i]);
            } else if (any_vec_valid) {
                out[i] = Spec.reduceVec(T, vecs[i]);
            } else {
                out[i] = tails[i];
            }
        } else {
            out[i] = Spec.combineScalar(T, tails[i], Spec.reduceVec(T, vecs[i]));
        }
    }

    return .{ .values = out, .count = count };
}

test "multiplexed foldArrow matches single-op folds and tracks count" {
    const values = [_]f64{
        1.0,
        std.math.nan(f64),
        -3.0,
        4.0,
        5.0,
        std.math.inf(f64),
        7.0,
        8.0,
        9.0,
    };
    const bitmap = [_]u8{ 0b1101_1101, 0b0000_0001 };
    const buffers = [_]?*const anyopaque{ &bitmap, &values };
    const array: ArrowArray = .{
        .length = values.len,
        .null_count = -1,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = &buffers,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };

    const multi = foldArrow(f64, &.{ Sum, Min, Max }, true, &array, true);
    const sum_only = foldArrow(f64, &.{Sum}, true, &array, false);
    const min_only = foldArrow(f64, &.{Min}, true, &array, false);
    const max_only = foldArrow(f64, &.{Max}, true, &array, false);

    try std.testing.expectEqual(@as(u64, 7), multi.count);
    try std.testing.expectEqual(sum_only.values[0], multi.values[0]);
    try std.testing.expectEqual(min_only.values[0], multi.values[1]);
    try std.testing.expectEqual(max_only.values[0], multi.values[2]);
}
