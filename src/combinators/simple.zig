const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("../arrow.zig").ArrowArray;
const defaults = @import("defaults.zig");
const types = @import("../types.zig");

pub fn Sum(comptime T: type) type {
    types.assertNumeric(T);
    const is_int = types.isInt(T);
    const lanes: usize = 8;
    const Vec = @Vector(lanes, T);

    return struct {
        const Self = @This();

        state: T,

        pub fn init() Self {
            return .{
                .state = 0,
            };
        }

        pub fn update(self: *Self, value: T) void {
            self.state += value;
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            if (values.len == 0) return;

            var acc: Vec = @splat(0);
            var index: usize = 0;
            for (0..values.len / lanes) |_| {
                const chunk: *align(1) const [lanes]T = @ptrCast(values[index..].ptr);
                acc = if (is_int) acc +% chunk.* else acc + chunk.*;
                index += lanes;
            }

            var total: T = if (is_int) 0 else @reduce(.Add, acc);
            if (is_int) {
                inline for (0..lanes) |lane| {
                    total +%= acc[lane];
                }
            }
            for (values[index..]) |value| {
                total = if (is_int) total +% value else total + value;
            }
            self.state = if (is_int) self.state +% total else self.state + total;
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            if (!nullable) assert(array.null_count == 0);
            const values = defaults.fixedValuesFromArrow(T, array);
            if (values.len == 0) return;

            if (!nullable) {
                self.bulkMerge(values);
                return;
            }
            const bitmap = defaults.validityFromArrow(array) orelse {
                self.bulkMerge(values);
                return;
            };

            var iter = bitmap.chunks(values.len);
            const bit_indices: @Vector(lanes, u3) = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const ones: @Vector(lanes, u8) = @splat(1);
            const zeros_u8: @Vector(lanes, u8) = @splat(0);
            const zero_vec: Vec = @splat(0);
            var acc: Vec = @splat(0);
            var total: T = 0;

            while (iter.next()) |chunk_info| {
                if (chunk_info.mask == 0x00) continue;
                if (chunk_info.len == lanes) {
                    const ptr: *align(1) const [lanes]T = @ptrCast(values[chunk_info.start..].ptr);
                    if (chunk_info.mask == 0xFF) {
                        acc = if (is_int) acc +% ptr.* else acc + ptr.*;
                    } else {
                        const broadcast: @Vector(lanes, u8) = @splat(chunk_info.mask);
                        const mask_vec = ((broadcast >> bit_indices) & ones) != zeros_u8;
                        // `@select` drops poisoned null lanes (e.g. NaN/Inf) before adding.
                        const lane_vals = @select(T, mask_vec, ptr.*, zero_vec);
                        acc = if (is_int) acc +% lane_vals else acc + lane_vals;
                    }
                } else {
                    for (0..chunk_info.len) |i| {
                        if (((chunk_info.mask >> @intCast(i)) & 1) == 1) {
                            const v = values[chunk_info.start + i];
                            total = if (is_int) total +% v else total + v;
                        }
                    }
                }
            }

            if (is_int) {
                inline for (0..lanes) |lane| {
                    total +%= acc[lane];
                }
            } else {
                total += @reduce(.Add, acc);
            }
            self.state = if (is_int) self.state +% total else self.state + total;
        }

        pub fn merge(self: *Self, other: *const Self) void {
            self.state += other.state;
        }

        pub fn finalize(self: *const Self) T {
            return self.state;
        }
    };
}

pub fn Average(comptime T: type) type {
    types.assertNumeric(T);

    return struct {
        const Self = @This();
        const AvgIR = struct {
            sum: T,
            count: u64,

            pub const empty: AvgIR = .{ .sum = 0, .count = 0 };
        };

        state: AvgIR,

        pub fn init() Self {
            return .{ .state = AvgIR.empty };
        }

        pub fn update(self: *Self, value: T) void {
            self.state.sum += value;
            self.state.count += 1;
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            var sum_acc = Sum(T){ .state = self.state.sum };
            sum_acc.bulkMerge(values);
            self.state.sum = sum_acc.state;
            self.state.count += values.len;
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            var sum_acc = Sum(T){ .state = self.state.sum };
            var count_acc = Count(T){ .state = self.state.count };
            sum_acc.updateFromArrow(nullable, array);
            count_acc.updateFromArrow(nullable, array);
            self.state.sum = sum_acc.state;
            self.state.count = count_acc.state;
        }

        pub fn merge(self: *Self, other: *const Self) void {
            self.state.sum += other.state.sum;
            self.state.count += other.state.count;
        }

        pub fn finalize(self: *const Self) ?f64 {
            if (self.state.count == 0) return null;
            return types.toF64(T, self.state.sum) / @as(f64, @floatFromInt(self.state.count));
        }
    };
}

pub fn Count(comptime T: type) type {
    return struct {
        const Self = @This();
        state: u64,

        pub fn init() Self {
            return .{ .state = 0 };
        }

        pub fn update(self: *Self, value: T) void {
            _ = value;
            self.state += 1;
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            self.state += values.len;
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            std.debug.assert(array.length >= 0);
            if (!nullable) std.debug.assert(array.null_count == 0);

            const len: usize = @intCast(array.length);

            // case 1: the null count is known to be 0
            if (!nullable or array.null_count == 0) {
                self.state += len;
                return;
            }

            // case 2: arrow has already counted nulls
            if (array.null_count > 0) {
                const nulls: usize = @intCast(array.null_count);
                std.debug.assert(nulls <= len);
                self.state += len - nulls;
                return;
            }

            // case 3: nulls have not yet been counted (-1)
            const bitmap = defaults.validityFromArrow(array) orelse {
                self.state += len;
                return;
            };
            self.state += bitmap.countValid(len);
        }

        pub fn merge(self: *Self, other: *const Self) void {
            self.state += other.state;
        }

        pub fn finalize(self: *const Self) u64 {
            return self.state;
        }
    };
}

const Extremum = enum { min, max };

fn ExtremumCombinator(comptime T: type, comptime kind: Extremum) type {
    types.assertNumeric(T);
    const lanes: usize = 8;
    const Vec = @Vector(lanes, T);
    const identity: T = switch (kind) {
        .min => if (types.isInt(T)) std.math.maxInt(T) else std.math.inf(T),
        .max => if (types.isInt(T)) std.math.minInt(T) else -std.math.inf(T),
    };
    const reduce_op = switch (kind) {
        .min => .Min,
        .max => .Max,
    };

    return struct {
        const Self = @This();

        state: ?T,

        pub fn init() Self {
            return .{ .state = null };
        }

        pub fn update(self: *Self, value: T) void {
            if (self.state) |current| {
                self.state = if (kind == .min) @min(current, value) else @max(current, value);
            } else {
                self.state = value;
            }
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            if (values.len == 0) return;

            var acc: Vec = @splat(identity);
            var index: usize = 0;
            for (0..values.len / lanes) |_| {
                const chunk: *align(1) const [lanes]T = @ptrCast(values[index..].ptr);
                const vec: Vec = chunk.*;
                acc = if (kind == .min) @min(acc, vec) else @max(acc, vec);
                index += lanes;
            }

            var best: T = @reduce(reduce_op, acc);
            for (values[index..]) |value| {
                best = if (kind == .min) @min(best, value) else @max(best, value);
            }
            self.update(best);
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            if (!nullable) assert(array.null_count == 0);
            const values = defaults.fixedValuesFromArrow(T, array);
            if (values.len == 0) return;

            if (!nullable) {
                self.bulkMerge(values);
                return;
            }
            const bitmap = defaults.validityFromArrow(array) orelse {
                self.bulkMerge(values);
                return;
            };

            var iter = bitmap.chunks(values.len);
            const bit_indices: @Vector(lanes, u3) = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const ones: @Vector(lanes, u8) = @splat(1);
            const zeros_u8: @Vector(lanes, u8) = @splat(0);
            const identity_vec: Vec = @splat(identity);
            var acc: Vec = identity_vec;
            var any_vec_valid = false;

            while (iter.next()) |chunk_info| {
                if (chunk_info.mask == 0x00) continue;
                if (chunk_info.len == lanes) {
                    const ptr: *align(1) const [lanes]T = @ptrCast(values[chunk_info.start..].ptr);
                    if (chunk_info.mask == 0xFF) {
                        const vec: Vec = ptr.*;
                        acc = if (kind == .min) @min(acc, vec) else @max(acc, vec);
                    } else {
                        const broadcast: @Vector(lanes, u8) = @splat(chunk_info.mask);
                        const mask_vec = ((broadcast >> bit_indices) & ones) != zeros_u8;
                        // `@select` drops poisoned null lanes (e.g. NaN) before comparing.
                        const lane_vals = @select(T, mask_vec, ptr.*, identity_vec);
                        acc = if (kind == .min) @min(acc, lane_vals) else @max(acc, lane_vals);
                    }
                    any_vec_valid = true;
                } else {
                    for (0..chunk_info.len) |i| {
                        if (((chunk_info.mask >> @intCast(i)) & 1) == 1) {
                            self.update(values[chunk_info.start + i]);
                        }
                    }
                }
            }

            if (any_vec_valid) {
                self.update(@reduce(reduce_op, acc));
            }
        }

        pub fn merge(self: *Self, other: *const Self) void {
            if (other.state) |other_value| {
                self.update(other_value);
            }
        }

        pub fn finalize(self: *const Self) ?T {
            return self.state;
        }
    };
}

pub fn Min(comptime T: type) type {
    return ExtremumCombinator(T, .min);
}

pub fn Max(comptime T: type) type {
    return ExtremumCombinator(T, .max);
}

pub fn Variance(comptime T: type) type {
    types.assertNumeric(T);

    return struct {
        const Self = @This();

        // Welford/Chan parallel variance state: (count, mean, sum of squared deviations).
        const VarianceIR = struct {
            count: u64,
            mean: f64,
            m2: f64,

            pub const empty: VarianceIR = .{ .count = 0, .mean = 0.0, .m2 = 0.0 };
        };

        state: VarianceIR,

        pub fn init() Self {
            return .{ .state = VarianceIR.empty };
        }

        pub fn update(self: *Self, value: T) void {
            const x = types.toF64(T, value);
            self.state.count += 1;
            const delta = x - self.state.mean;
            self.state.mean += delta / @as(f64, @floatFromInt(self.state.count));
            const delta2 = x - self.state.mean;
            self.state.m2 += delta * delta2;
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            defaults.bulkMerge(T, self, values);
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            defaults.updateFromArrow(T, nullable, self, array);
        }

        pub fn merge(self: *Self, other: *const Self) void {
            if (other.state.count == 0) return;
            if (self.state.count == 0) {
                self.state = other.state;
                return;
            }

            const n_a: f64 = @floatFromInt(self.state.count);
            const n_b: f64 = @floatFromInt(other.state.count);
            const n_total = self.state.count + other.state.count;
            const n_total_f: f64 = @floatFromInt(n_total);

            const delta = other.state.mean - self.state.mean;
            self.state.count = n_total;
            self.state.mean += delta * (n_b / n_total_f);
            self.state.m2 += other.state.m2 + delta * delta * (n_a * n_b / n_total_f);
        }

        pub fn finalize(self: *const Self) ?f64 {
            if (self.state.count == 0) return null;
            return self.state.m2 / @as(f64, @floatFromInt(self.state.count));
        }
    };
}
