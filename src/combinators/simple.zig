const std = @import("std");

const ArrowArray = @import("../arrow.zig").ArrowArray;
const defaults = @import("defaults.zig");
const types = @import("../types.zig");

pub fn Sum(comptime T: type) type {
    types.assertNumeric(T);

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
            const len: usize = @intCast(array.length);
            if (!nullable) {
                std.debug.assert(array.null_count == 0);
                self.state += len;
                return;
            }
            if (array.null_count == 0) {
                self.state += len;
                return;
            }
            if (array.null_count > 0) {
                const nulls: usize = @intCast(array.null_count);
                std.debug.assert(nulls <= len);
                self.state += len - nulls;
                return;
            }
            const bitmap = defaults.validityFromArrow(array) orelse {
                self.state += len;
                return;
            };
            var valid_count: u64 = 0;
            for (0..len) |index| {
                if (bitmap.isValid(index)) {
                    valid_count += 1;
                }
            }
            self.state += valid_count;
        }

        pub fn merge(self: *Self, other: *const Self) void {
            self.state += other.state;
        }

        pub fn finalize(self: *const Self) u64 {
            return self.state;
        }
    };
}

pub fn Min(comptime T: type) type {
    types.assertNumeric(T);

    return struct {
        const Self = @This();

        state: ?T,

        pub fn init() Self {
            return .{ .state = null };
        }

        pub fn update(self: *Self, value: T) void {
            if (self.state) |current| {
                self.state = @min(current, value);
            } else {
                self.state = value;
            }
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
            if (other.state) |other_value| {
                self.update(other_value);
            }
        }

        pub fn finalize(self: *const Self) ?T {
            return self.state;
        }
    };
}

pub fn Max(comptime T: type) type {
    types.assertNumeric(T);

    return struct {
        const Self = @This();

        state: ?T,

        pub fn init() Self {
            return .{ .state = null };
        }

        pub fn update(self: *Self, value: T) void {
            if (self.state) |current| {
                self.state = @max(current, value);
            } else {
                self.state = value;
            }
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
            if (other.state) |other_value| {
                self.update(other_value);
            }
        }

        pub fn finalize(self: *const Self) ?T {
            return self.state;
        }
    };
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
