const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("../arrow.zig").ArrowArray;
const laned = @import("../kernels/laned.zig");
const laws = @import("../laws.zig");
const op_mod = @import("../op.zig");
const BaseOp = op_mod.BaseOp;
const Op = op_mod.Op;
const simple = @import("simple.zig");
const types = @import("../types.zig");

fn filterByKernel(
    comptime base_ops: []const BaseOp,
    comptime kind: op_mod.KernelKind,
) []const BaseOp {
    comptime {
        var filtered: [base_ops.len]BaseOp = undefined;
        var count: usize = 0;
        for (base_ops) |base| {
            if (base.kernel() == kind) {
                filtered[count] = base;
                count += 1;
            }
        }
        const final = filtered[0..count].*;
        return &final;
    }
}

fn lanedSpec(comptime base: BaseOp) type {
    return switch (base) {
        .sum => laned.Sum,
        .min => laned.Min,
        .max => laned.Max,
        else => @compileError("BaseOp." ++ @tagName(base) ++ " is not laned_fold"),
    };
}

fn lanedSpecs(comptime laned_ops: []const BaseOp) []const type {
    comptime {
        var specs: [laned_ops.len]type = undefined;
        for (laned_ops, 0..) |base, i| {
            specs[i] = lanedSpec(base);
        }
        const final = specs;
        return &final;
    }
}

fn mergeLanedResult(
    comptime base: BaseOp,
    comptime T: type,
    state: *base.Combinator(T),
    value: anytype,
) void {
    switch (base) {
        .sum => state.state = if (comptime types.isInt(T))
            state.state +% value
        else
            state.state + value,
        .min, .max => if (value) |v| state.update(v),
        else => @compileError("BaseOp." ++ @tagName(base) ++ " is not laned_fold"),
    }
}

fn validateBaseOps(comptime T: type, comptime base_ops: []const BaseOp) void {
    if (base_ops.len == 0) {
        @compileError("Fused requires at least one Op");
    }
    for (base_ops) |base| {
        var supported = false;
        for (base.supportedTypes()) |Allowed| {
            if (T == Allowed) {
                supported = true;
                break;
            }
        }
        if (!supported) {
            @compileError("BaseOp." ++ @tagName(base) ++ " does not support type " ++ @typeName(T));
        }
    }
}

fn StateStruct(comptime T: type, comptime base_ops: []const BaseOp) type {
    comptime {
        var names: [base_ops.len][]const u8 = undefined;
        var field_types: [base_ops.len]type = undefined;
        for (base_ops, 0..) |base, i| {
            names[i] = @tagName(base);
            field_types[i] = base.Combinator(T);
        }
        const final_names = names;
        const final_types = field_types;
        return @Struct(.auto, null, &final_names, &final_types, &@splat(.{}));
    }
}

fn OutputStruct(comptime T: type, comptime base_ops: []const BaseOp) type {
    comptime {
        var names: [base_ops.len][]const u8 = undefined;
        var field_types: [base_ops.len]type = undefined;
        for (base_ops, 0..) |base, i| {
            names[i] = @tagName(base);
            const C = base.Combinator(T);
            field_types[i] = @typeInfo(@TypeOf(C.finalize)).@"fn".return_type.?;
        }
        const final_names = names;
        const final_types = field_types;
        return @Struct(.auto, null, &final_names, &final_types, &@splat(.{}));
    }
}

pub fn Fused(comptime T: type, comptime ops: []const Op) type {
    const base_ops = comptime op_mod.dedupeBaseOps(ops);
    comptime validateBaseOps(T, base_ops);

    const laned_ops = comptime filterByKernel(base_ops, .laned_fold);
    const mask_ops = comptime filterByKernel(base_ops, .mask_only);
    const stateful_ops = comptime filterByKernel(base_ops, .stateful);

    const States = comptime StateStruct(T, base_ops);
    const Output = comptime OutputStruct(T, base_ops);

    return struct {
        const Self = @This();

        pub const deps = base_ops;
        pub const OutputType = Output;

        states: States,

        pub fn init() Self {
            var states: States = undefined;
            inline for (base_ops) |base| {
                @field(states, @tagName(base)) = base.Combinator(T).init();
            }
            return .{ .states = states };
        }

        pub fn update(self: *Self, value: T) void {
            inline for (base_ops) |base| {
                @field(self.states, @tagName(base)).update(value);
            }
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            if (values.len == 0) return;

            if (comptime laned_ops.len > 0) {
                const specs = comptime lanedSpecs(laned_ops);
                const folded = laned.foldSlice(T, specs, values);
                inline for (laned_ops, 0..) |base, i| {
                    mergeLanedResult(base, T, &@field(self.states, @tagName(base)), folded[i]);
                }
            }
            inline for (mask_ops) |base| {
                @field(self.states, @tagName(base)).bulkMerge(values);
            }
            inline for (stateful_ops) |base| {
                @field(self.states, @tagName(base)).bulkMerge(values);
            }
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            assert(array.length >= 0);
            assert(array.offset >= 0);
            assert(array.buffers != null);
            if (!nullable) {
                assert(array.null_count == 0);
            }

            if (comptime laned_ops.len > 0) {
                const specs = comptime lanedSpecs(laned_ops);
                const track_count = comptime mask_ops.len > 0;
                const folded = laned.foldArrow(T, specs, nullable, array, track_count);
                inline for (laned_ops, 0..) |base, i| {
                    mergeLanedResult(
                        base,
                        T,
                        &@field(self.states, @tagName(base)),
                        folded.values[i],
                    );
                }
                if (comptime track_count) {
                    inline for (mask_ops) |base| {
                        @field(self.states, @tagName(base)).state += folded.count;
                    }
                }
            } else {
                inline for (mask_ops) |base| {
                    @field(self.states, @tagName(base)).updateFromArrow(nullable, array);
                }
            }

            inline for (stateful_ops) |base| {
                @field(self.states, @tagName(base)).updateFromArrow(nullable, array);
            }
        }

        pub fn merge(self: *Self, other: *const Self) void {
            inline for (base_ops) |base| {
                @field(self.states, @tagName(base)).merge(&@field(other.states, @tagName(base)));
            }
        }

        pub fn finalize(self: *const Self) Output {
            var result: Output = undefined;
            inline for (base_ops) |base| {
                @field(result, @tagName(base)) = @field(self.states, @tagName(base)).finalize();
            }
            return result;
        }
    };
}

/// Computes average on top of `Fused(T, &.{ .sum, .count })`.
pub fn Average(comptime T: type) type {
    types.assertNumeric(T);
    const Inner = Fused(T, &.{ .sum, .count });

    return struct {
        const Self = @This();

        inner: Inner,

        pub fn init() Self {
            return .{ .inner = Inner.init() };
        }

        pub fn update(self: *Self, value: T) void {
            self.inner.update(value);
        }

        pub fn bulkMerge(self: *Self, values: []const T) void {
            self.inner.bulkMerge(values);
        }

        pub fn updateFromArrow(
            self: *Self,
            comptime nullable: bool,
            array: *const ArrowArray,
        ) void {
            self.inner.updateFromArrow(nullable, array);
        }

        pub fn merge(self: *Self, other: *const Self) void {
            self.inner.merge(&other.inner);
        }

        pub fn finalize(self: *const Self) ?f64 {
            const out = self.inner.finalize();
            if (out.count == 0) return null;
            return types.toF64(T, out.sum) / @as(f64, @floatFromInt(out.count));
        }
    };
}

fn valuePolicyForOps(comptime ops: []const Op) laws.ValuePolicy {
    for (ops) |op| {
        if (laws.valuePolicyForOp(op) == .bounded_sum) {
            return .bounded_sum;
        }
    }
    return .full_range;
}

fn expectFusedMatchesIndependent(
    comptime T: type,
    comptime ops: []const Op,
    source: anytype,
) !void {
    const FusedC = Fused(T, ops);
    comptime types.assertCombinator(FusedC);
    const policy = comptime valuePolicyForOps(ops);

    var drawer = laws.ValueDrawer(T, policy).init(laws.arrow_column_len_max + 16);
    var drawn: laws.DrawnArrowColumn(T, laws.arrow_column_len_max) = undefined;

    const offsets = [_]usize{ 0, 1, 7, 8, 63, 64 };
    const lengths = [_]usize{ 0, 1, 7, 8, 9, 16, 17, 64, 65 };
    const patterns = std.enums.values(laws.NullPattern);
    const encodings = std.enums.values(laws.ValidityEncoding);

    const options: laws.FillArrowOptions = .{
        .offset = offsets[laws.drawByte(source) % offsets.len],
        .len = lengths[laws.drawByte(source) % lengths.len],
        .null_pattern = patterns[laws.drawByte(source) % patterns.len],
        .validity_encoding = encodings[laws.drawByte(source) % encodings.len],
        .null_data_buffers_when_empty = (laws.drawByte(source) & 1) == 1,
    };
    laws.fillArrowColumn(T, policy, laws.arrow_column_len_max, &drawn, options, &drawer, source);
    const array = drawn.array();

    const seed_count: usize = laws.drawByte(source) % 4;
    var seeds: [4]T = undefined;
    var fused_acc = FusedC.init();
    for (0..seed_count) |i| {
        seeds[i] = drawer.draw(source);
        fused_acc.update(seeds[i]);
    }

    const extra_count: usize = 1 + (laws.drawByte(source) % 4);
    var extras: [4]T = undefined;
    var fused_extra = FusedC.init();
    for (0..extra_count) |i| {
        extras[i] = drawer.draw(source);
        fused_extra.update(extras[i]);
    }

    fused_acc.updateFromArrow(true, &array);
    const after_batch = fused_acc.finalize();

    var fused_merged = fused_acc;
    fused_merged.merge(&fused_extra);
    const after_merge = fused_merged.finalize();

    inline for (FusedC.deps) |base| {
        const IndC = base.Combinator(T);
        var ind = IndC.init();
        for (seeds[0..seed_count]) |value| ind.update(value);
        ind.updateFromArrow(true, &array);
        try laws.expectOutputsEqualForInput(T, @field(after_batch, @tagName(base)), ind.finalize());

        var ind_extra = IndC.init();
        for (extras[0..extra_count]) |value| ind_extra.update(value);
        ind.merge(&ind_extra);
        try laws.expectOutputsEqualForInput(T, @field(after_merge, @tagName(base)), ind.finalize());
    }

    if (array.null_count == 0) {
        var non_null = FusedC.init();
        for (seeds[0..seed_count]) |value| non_null.update(value);
        non_null.updateFromArrow(false, &array);
        try laws.expectOutputsEqualForInput(T, non_null.finalize(), after_batch);
    }
}

fn checkSubset(comptime T: type, comptime ops: []const Op, source: anytype) !void {
    const FusedC = Fused(T, ops);
    const policy = comptime valuePolicyForOps(ops);
    try laws.expectMonoidLaws(FusedC, T, true, policy, source);
    try expectFusedMatchesIndependent(T, ops, source);
}

fn checkAllSubsets(source: anytype) !void {
    try checkSubset(i8, &.{ .sum, .count, .min, .max }, source);
    try checkSubset(i64, &.{ .sum, .count, .min, .max, .variance }, source);
    try checkSubset(f32, &.{ .sum, .min, .max, .variance }, source);
    try checkSubset(f64, &.{ .sum, .count, .min, .max, .variance }, source);
    try checkSubset(u32, &.{ .min, .max }, source);
    try checkSubset(i32, &.{ .sum, .sum }, source);
    try checkSubset(i64, &.{ .sum, .average }, source);
    try checkSubset(i32, &.{.count}, source);
    try checkSubset(bool, &.{.count}, source);
    try checkSubset([]const u8, &.{.count}, source);
}

test "Fused satisfies monoid laws and matches independent BaseOps (property)" {
    try laws.runProperty(64, checkAllSubsets);
}

test "Fused deduplicates duplicate ops to a single BaseOp state" {
    const TwoSums = Fused(i64, &.{ .sum, .sum });
    const OneSum = Fused(i64, &.{.sum});
    try std.testing.expectEqual(@as(usize, 1), TwoSums.deps.len);
    try std.testing.expectEqual(@sizeOf(OneSum), @sizeOf(TwoSums));
}

test "Fused deduplicates overlapping sum and average BaseOps" {
    const SumAndAvg = Fused(i64, &.{ .sum, .average });
    const SumAndCount = Fused(i64, &.{ .sum, .count });
    try std.testing.expectEqualSlices(BaseOp, &.{ .sum, .count }, SumAndAvg.deps);
    try std.testing.expectEqual(@sizeOf(SumAndCount), @sizeOf(SumAndAvg));
}

fn checkAverageOracleForType(comptime T: type, source: anytype) !void {
    const FusedAvg = Average(T);
    const RefAvg = simple.Average(T);

    var drawer = laws.ValueDrawer(T, .bounded_sum).init(laws.arrow_column_len_max + 8);
    var drawn: laws.DrawnArrowColumn(T, laws.arrow_column_len_max) = undefined;

    const offsets = [_]usize{ 0, 1, 7, 8, 63, 64 };
    const lengths = [_]usize{ 0, 1, 7, 8, 9, 16, 17, 64, 65 };
    const patterns = std.enums.values(laws.NullPattern);
    const encodings = std.enums.values(laws.ValidityEncoding);

    const options: laws.FillArrowOptions = .{
        .offset = offsets[laws.drawByte(source) % offsets.len],
        .len = lengths[laws.drawByte(source) % lengths.len],
        .null_pattern = patterns[laws.drawByte(source) % patterns.len],
        .validity_encoding = encodings[laws.drawByte(source) % encodings.len],
        .null_data_buffers_when_empty = (laws.drawByte(source) & 1) == 1,
    };
    laws.fillArrowColumn(
        T,
        .bounded_sum,
        laws.arrow_column_len_max,
        &drawn,
        options,
        &drawer,
        source,
    );
    const array = drawn.array();

    var fused_avg = FusedAvg.init();
    var ref_avg = RefAvg.init();
    fused_avg.updateFromArrow(true, &array);
    ref_avg.updateFromArrow(true, &array);
    try laws.expectOutputsEqualForInput(T, fused_avg.finalize(), ref_avg.finalize());

    var fused_extra = FusedAvg.init();
    var ref_extra = RefAvg.init();
    const extra_count: usize = 1 + (laws.drawByte(source) % 4);
    for (0..extra_count) |_| {
        const value = drawer.draw(source);
        fused_extra.update(value);
        ref_extra.update(value);
    }
    fused_avg.merge(&fused_extra);
    ref_avg.merge(&ref_extra);
    try laws.expectOutputsEqualForInput(T, fused_avg.finalize(), ref_avg.finalize());
}

fn checkAverageOracle(source: anytype) !void {
    inline for (types.numeric_types) |T| {
        try checkAverageOracleForType(T, source);
    }
}

test "fused.Average matches simple.Average oracle (property)" {
    try laws.runProperty(64, checkAverageOracle);
}

test "Fused count-only never dereferences value buffer" {
    const CountOnly = Fused(i64, &.{.count});
    const bitmap = [_]u8{0b0000_1011};
    const buffers = [_]?*const anyopaque{ &bitmap, null };
    const array: ArrowArray = .{
        .length = 4,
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

    var acc = CountOnly.init();
    acc.updateFromArrow(true, &array);
    try std.testing.expectEqual(@as(u64, 3), acc.finalize().count);
}

test "Fused all-null and empty poisoned batches preserve identities" {
    const FusedC = Fused(f64, &.{ .sum, .count, .min, .max, .variance });

    const empty_buffers = [_]?*const anyopaque{ null, null };
    const empty_array: ArrowArray = .{
        .length = 0,
        .null_count = 0,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = &empty_buffers,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };

    var empty_acc = FusedC.init();
    empty_acc.updateFromArrow(true, &empty_array);
    const empty_out = empty_acc.finalize();
    try std.testing.expectEqual(@as(f64, 0.0), empty_out.sum);
    try std.testing.expectEqual(@as(u64, 0), empty_out.count);
    try std.testing.expectEqual(@as(?f64, null), empty_out.min);
    try std.testing.expectEqual(@as(?f64, null), empty_out.max);
    try std.testing.expectEqual(@as(?f64, null), empty_out.variance);

    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const values = [_]f64{ nan, inf, -inf, 1e300, -1e300, nan, 42.0, -42.0, 99.0, -99.0 };
    const bitmap = [_]u8{ 0x00, 0x00 };
    const buffers = [_]?*const anyopaque{ &bitmap, &values };
    const all_null_array: ArrowArray = .{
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

    var null_acc = FusedC.init();
    null_acc.updateFromArrow(true, &all_null_array);
    const null_out = null_acc.finalize();
    try std.testing.expectEqual(@as(f64, 0.0), null_out.sum);
    try std.testing.expectEqual(@as(u64, 0), null_out.count);
    try std.testing.expectEqual(@as(?f64, null), null_out.min);
    try std.testing.expectEqual(@as(?f64, null), null_out.max);
    try std.testing.expectEqual(@as(?f64, null), null_out.variance);
}
