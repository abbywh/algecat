//! Default batch and Arrow C Data Interface implementations for combinators.
//!
//! Combinators can opt into these helpers in one line and override them later
//! with `@Vector` SIMD or validity-only fast paths without changing `Op`.
const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("../arrow.zig").ArrowArray;
const ValidityBitmap = @import("../validity_bitmap.zig").ValidityBitmap;

pub fn bulkMerge(comptime T: type, self: anytype, values: []const T) void {
    for (values) |value| {
        self.update(value);
    }
}

/// Slices fixed-width values from an Arrow array's data buffer (`buffers[1]`).
/// Returns an empty slice when `array.length == 0` without dereferencing `buffers[1]`.
pub fn fixedValuesFromArrow(comptime T: type, array: *const ArrowArray) []const T {
    assert(array.length >= 0);
    assert(array.offset >= 0);
    assert(array.buffers != null);
    assert(array.n_buffers >= 2);

    const len: usize = @intCast(array.length);
    if (len == 0) return &.{};

    const offset: usize = @intCast(array.offset);
    const data_ptr: [*]const T = @ptrCast(@alignCast(array.buffers.?[1].?));
    return data_ptr[offset .. offset + len];
}

/// Extracts an optional LSB-first validity bitmap from an Arrow array.
/// Returns `null` when `null_count == 0` or `buffers[0]` is null.
pub fn validityFromArrow(array: *const ArrowArray) ?ValidityBitmap {
    assert(array.offset >= 0);
    assert(array.n_buffers >= 1);
    assert(array.buffers != null);

    if (array.null_count == 0) return null;
    const bitmap_raw = array.buffers.?[0] orelse return null;
    return .{
        .bytes = @ptrCast(bitmap_raw),
        .offset = @intCast(array.offset),
    };
}

/// Default zero-copy Arrow ingestion for any combinator over input type `T`.
///
/// - Fixed-width numeric types: slices `buffers[1]` as `[]const T` and calls
///   `self.bulkMerge(values)` when non-null, or `self.update` per valid row.
/// - `bool`: unpacks LSB-first bits from `buffers[1]`.
/// - `[]const u8`: decodes `i32` offsets (`buffers[1]`) and bytes (`buffers[2]`).
pub fn updateFromArrow(
    comptime T: type,
    comptime nullable: bool,
    self: anytype,
    array: *const ArrowArray,
) void {
    assert(array.length >= 0);
    assert(array.offset >= 0);
    assert(array.buffers != null);
    if (!nullable) {
        assert(array.null_count == 0);
    }

    const len: usize = @intCast(array.length);
    const offset: usize = @intCast(array.offset);
    const buffers = array.buffers.?;
    const validity = if (nullable) validityFromArrow(array) else null;

    if (T == bool) {
        assert(array.n_buffers >= 2);
        if (len == 0) return;
        const bits: ValidityBitmap = .{
            .bytes = @ptrCast(buffers[1].?),
            .offset = offset,
        };
        if (validity) |bitmap| {
            for (0..len) |index| {
                if (bitmap.isValid(index)) {
                    self.update(bits.isValid(index));
                }
            }
        } else {
            for (0..len) |index| {
                self.update(bits.isValid(index));
            }
        }
        return;
    }

    if (T == []const u8) {
        assert(array.n_buffers >= 3);
        if (len == 0) return;
        const offsets_ptr: [*]const i32 = @ptrCast(@alignCast(buffers[1].?));
        const bytes_ptr: [*]const u8 = @ptrCast(buffers[2].?);
        if (validity) |bitmap| {
            for (0..len) |index| {
                if (bitmap.isValid(index)) {
                    const start: usize = @intCast(offsets_ptr[offset + index]);
                    const end: usize = @intCast(offsets_ptr[offset + index + 1]);
                    self.update(bytes_ptr[start..end]);
                }
            }
        } else {
            for (0..len) |index| {
                const start: usize = @intCast(offsets_ptr[offset + index]);
                const end: usize = @intCast(offsets_ptr[offset + index + 1]);
                self.update(bytes_ptr[start..end]);
            }
        }
        return;
    }

    const values = fixedValuesFromArrow(T, array);
    if (values.len == 0) return;

    if (validity) |bitmap| {
        for (values, 0..) |value, index| {
            if (bitmap.isValid(index)) {
                self.update(value);
            }
        }
    } else {
        self.bulkMerge(values);
    }
}
