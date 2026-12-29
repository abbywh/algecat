const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("../arrow.zig").ArrowArray;
const count_kernel = @import("../kernels/count.zig");
const defaults = @import("defaults.zig");
const laned = @import("../kernels/laned.zig");
const types = @import("../types.zig");

pub fn Sum(comptime T: type) type {
    types.assertNumeric(T);
    const is_int = types.isInt(T);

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
            const total = laned.foldSlice(T, &.{laned.Sum}, values)[0];
            self.state = if (is_int) self.state +% total else self.state + total;
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            if (!nullable) assert(array.null_count == 0);
            const total = laned.foldArrow(T, &.{laned.Sum}, nullable, array, false).values[0];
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
            self.state += count_kernel.countArrow(nullable, array);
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
    const Spec = switch (kind) {
        .min => laned.Min,
        .max => laned.Max,
    };

    return struct {
        const Self = @This();

        state: ?T,

        pub fn init() Self {
            return .{ .state = null };
        }

        pub fn update(self: *Self, value: T) void {
            if (self.state) |current| {
                self.state = Spec.combineScalar(T, current, value);
            } else {
                self.state = value;
            }
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            if (values.len == 0) return;
            if (laned.foldSlice(T, &.{Spec}, values)[0]) |best| {
                self.update(best);
            }
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            if (!nullable) assert(array.null_count == 0);
            if (laned.foldArrow(T, &.{Spec}, nullable, array, false).values[0]) |best| {
                self.update(best);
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
