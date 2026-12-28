const std = @import("std");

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

        pub fn merge(self: *Self, other: *const Self) void {
            self.state += other.state;
        }

        pub fn finalize(self: *const Self) u64 {
            return self.state;
        }
    };
}
