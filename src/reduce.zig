//! Column reduction primitives over `Op` combinators.
//!
//! - `Global(op, T)`: unkeyed, zero-allocation single-state reduction.
//! - `KeyBy(op, K, T)`: keyed hash-map reduction with pointwise merge.
//! Scalar loops only for now; vectorized `@Vector` batch fusion comes later.
const std = @import("std");
const assert = std.debug.assert;

const Op = @import("op.zig").Op;
const ValidityBitmap = @import("validity_bitmap.zig").ValidityBitmap;
const laws = @import("laws.zig");
const types = @import("types.zig");

fn OutputOf(comptime C: type) type {
    return @typeInfo(@TypeOf(C.finalize)).@"fn".return_type.?;
}

/// Global (unkeyed) strategy: folds an entire column into one combinator state.
/// Useful if keyed outside of the algecat kernel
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

        pub fn bulkMerge(self: *Self, values: []const T) void {
            self.state.bulkMerge(values);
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
                self.state.bulkMerge(values);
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

/// Keyed reduction over an allocator-backed hash map with pointwise merge.
///
/// Covers both plain `GROUP BY` and Chronon-style time-bucketed keys
/// (caller chooses `K`, e.g. `i64`, `[]const u8`, or a composite struct).
pub fn KeyBy(comptime op: Op, comptime K: type, comptime T: type) type {
    const C = comptime op.Combinator(T);
    const Output = comptime OutputOf(C);
    const Map = if (K == []const u8)
        std.StringHashMapUnmanaged(C)
    else
        std.AutoHashMapUnmanaged(K, C);

    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        map: Map,

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{
                .gpa = gpa,
                .map = .empty,
            };
        }

        pub fn deinit(self: *Self) void {
            self.map.deinit(self.gpa);
        }

        pub fn update(self: *Self, key: K, value: T) !void {
            const gop = try self.map.getOrPut(self.gpa, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = C.init();
            }
            gop.value_ptr.update(value);
        }

        pub fn updateColumn(self: *Self, keys: []const K, values: []const T) !void {
            try self.updateSlice(false, keys, values, {});
        }

        pub fn updateColumnNullable(
            self: *Self,
            keys: []const K,
            values: []const T,
            validity: ValidityBitmap,
        ) !void {
            try self.updateSlice(true, keys, values, validity);
        }

        fn updateSlice(
            self: *Self,
            comptime nullable: bool,
            keys: []const K,
            values: []const T,
            validity: if (nullable) ValidityBitmap else void,
        ) !void {
            assert(keys.len == values.len);

            if (comptime nullable) {
                for (keys, values, 0..) |key, value, index| {
                    if (validity.isValid(index)) {
                        try self.update(key, value);
                    }
                }
            } else {
                for (keys, values) |key, value| {
                    try self.update(key, value);
                }
            }
        }

        pub fn merge(self: *Self, other: *const Self) !void {
            var it = other.map.iterator();
            while (it.next()) |entry| {
                const gop = try self.map.getOrPut(self.gpa, entry.key_ptr.*);
                if (!gop.found_existing) {
                    gop.value_ptr.* = entry.value_ptr.*;
                } else {
                    gop.value_ptr.merge(entry.value_ptr);
                }
            }
        }

        pub fn finalize(self: *const Self, key: K) ?Output {
            const entry = self.map.get(key) orelse return null;
            return entry.finalize();
        }
    };
}

fn checkGlobalMonoidLaws(comptime op: Op, comptime T: type, source: anytype) !void {
    const G = comptime Global(op, T);
    comptime types.assertCombinator(G);
    try laws.expectMonoidLaws(G, T, comptime op.isCommutative(), source);
}

fn checkAllGlobalMonoidLaws(source: anytype) !void {
    try Op.forEachType(checkGlobalMonoidLaws, source);
}

test "Global strategy satisfies combinator contract and monoid laws (property)" {
    try laws.runProperty(64, checkAllGlobalMonoidLaws);
}

test "Global strategy satisfies combinator contract and monoid laws (fuzz)" {
    try std.testing.fuzz({}, fuzzGlobalMonoidLaws, .{});
}

fn fuzzGlobalMonoidLaws(_: void, smith: *std.testing.Smith) !void {
    try checkAllGlobalMonoidLaws(smith);
}

fn checkGlobalMatchesRawPair(comptime op: Op, comptime T: type, source: anytype) !void {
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

fn checkGlobalMatchesRaw(source: anytype) !void {
    try Op.forEachType(checkGlobalMatchesRawPair, source);
}

test "Global strategy matches raw combinator output (property)" {
    try laws.runProperty(64, checkGlobalMatchesRaw);
}

test "Global strategy matches raw combinator output (fuzz)" {
    try std.testing.fuzz({}, fuzzGlobalMatchesRaw, .{});
}

fn fuzzGlobalMatchesRaw(_: void, smith: *std.testing.Smith) !void {
    try checkGlobalMatchesRaw(smith);
}

fn checkKeyByMatchesGlobalAndMerge(
    comptime op: Op,
    comptime K: type,
    comptime T: type,
    source: anytype,
) !void {
    const gpa = std.testing.allocator;
    const G = comptime Global(op, T);
    const KB = comptime KeyBy(op, K, T);

    var keys: [8]K = undefined;
    var values: [8]T = undefined;
    for (&keys, &values) |*key, *value| {
        key.* = laws.drawValue(K, source);
        value.* = laws.drawValue(T, source);
    }
    const bitmap_bytes = [_]u8{laws.drawByte(source)};
    const validity: ValidityBitmap = .{ .bytes = &bitmap_bytes };

    // Single pass vs. split + merge (nullable with offset bitmap).
    var full = KB.init(gpa);
    defer full.deinit();
    try full.updateColumnNullable(&keys, &values, validity);

    var left = KB.init(gpa);
    defer left.deinit();
    var right = KB.init(gpa);
    defer right.deinit();

    try left.updateColumnNullable(keys[0..3], values[0..3], validity);
    try right.updateColumnNullable(
        keys[3..],
        values[3..],
        .{ .bytes = &bitmap_bytes, .offset = 3 },
    );
    try left.merge(&right);

    for (keys) |key| {
        var expected = G.init();
        var saw_valid = false;
        for (keys, values, 0..) |k, v, index| {
            const matches = if (K == []const u8)
                std.mem.eql(u8, k, key)
            else
                k == key;
            if (matches and validity.isValid(index)) {
                expected.update(v);
                saw_valid = true;
            }
        }

        if (!saw_valid) {
            const NullOut = ?@TypeOf(expected.finalize());
            try std.testing.expectEqual(@as(NullOut, null), full.finalize(key));
            try std.testing.expectEqual(@as(NullOut, null), left.finalize(key));
        } else {
            try laws.expectOutputsEqual(full.finalize(key).?, expected.finalize());
            try laws.expectOutputsEqual(left.finalize(key).?, expected.finalize());
        }
    }
}

fn checkKeyByIntPair(comptime op: Op, comptime T: type, source: anytype) !void {
    try checkKeyByMatchesGlobalAndMerge(op, i64, T, source);
}

fn checkKeyByStringPair(comptime op: Op, comptime T: type, source: anytype) !void {
    try checkKeyByMatchesGlobalAndMerge(op, []const u8, T, source);
}

fn checkAllKeyBy(source: anytype) !void {
    try Op.forEachType(checkKeyByIntPair, source);
    try Op.forEachType(checkKeyByStringPair, source);
}

test "KeyBy matches Global per key and chunked merge (property)" {
    try laws.runProperty(32, checkAllKeyBy);
}

test "KeyBy matches Global per key and chunked merge (fuzz)" {
    try std.testing.fuzz({}, fuzzKeyBy, .{});
}

fn fuzzKeyBy(_: void, smith: *std.testing.Smith) !void {
    try checkAllKeyBy(smith);
}
