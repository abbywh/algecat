const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("arrow.zig").ArrowArray;
const defaults = @import("combinators/defaults.zig");
const ValidityBitmap = @import("validity_bitmap.zig").ValidityBitmap;

const simd_slice_threshold: usize = 8;

pub const TileSpec = struct {
    bucket_len: i64,
    allowed_lateness: ?i64 = null,
};

pub const BucketMode = enum {
    single_bucket,
    watermarked,
};

fn SingleBucket(comptime ValT: type, comptime Acc: type) type {
    return struct {
        const Self = @This();

        bucket: ?i64 = null,
        acc: Acc = Acc.init(),

        fn init(spec: TileSpec) Self {
            assert(spec.allowed_lateness == null);
            return .{};
        }

        fn deinit(_: *Self, _: std.mem.Allocator) void {}

        fn addRun(
            self: *Self,
            comptime val_nullable: bool,
            _: TileSpec,
            bucket: i64,
            val_array: *const ArrowArray,
            val_bitmap: ?ValidityBitmap,
            start: usize,
            len: usize,
            out: anytype,
            gpa: std.mem.Allocator,
        ) !void {
            if (self.bucket) |active| {
                if (active != bucket) {
                    try out.append(gpa, .{
                        .bucket_start = active,
                        .state = self.acc,
                    });
                    self.bucket = bucket;
                    self.acc = Acc.init();
                }
            } else {
                self.bucket = bucket;
            }
            feedRun(ValT, Acc, val_nullable, &self.acc, val_array, val_bitmap, start, len);
        }

        fn recordMaxTimestamp(_: *Self, _: i64) void {}

        fn closeExpired(_: *Self, _: TileSpec, _: anytype, _: std.mem.Allocator) !void {}

        fn flush(self: *Self, _: TileSpec, out: anytype, gpa: std.mem.Allocator) !void {
            if (self.bucket) |bucket| {
                try out.append(gpa, .{
                    .bucket_start = bucket,
                    .state = self.acc,
                });
                self.bucket = null;
                self.acc = Acc.init();
            }
        }
    };
}

fn MapBuckets(comptime ValT: type, comptime Acc: type) type {
    const BucketMap = std.AutoHashMapUnmanaged(i64, Acc);

    return struct {
        const Self = @This();

        open_buckets: BucketMap = .empty,
        max_seen_ts: ?i64 = null,

        fn init(spec: TileSpec) Self {
            assert(spec.allowed_lateness != null);
            assert(spec.allowed_lateness.? >= 0);
            return .{};
        }

        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.open_buckets.deinit(gpa);
            self.open_buckets = .empty;
        }

        fn addRun(
            self: *Self,
            comptime val_nullable: bool,
            _: TileSpec,
            bucket: i64,
            val_array: *const ArrowArray,
            val_bitmap: ?ValidityBitmap,
            start: usize,
            len: usize,
            _: anytype,
            gpa: std.mem.Allocator,
        ) !void {
            const gop = try self.open_buckets.getOrPut(gpa, bucket);
            if (!gop.found_existing) {
                gop.value_ptr.* = Acc.init();
            }
            feedRun(ValT, Acc, val_nullable, gop.value_ptr, val_array, val_bitmap, start, len);
        }

        fn recordMaxTimestamp(self: *Self, ts: i64) void {
            if (self.max_seen_ts) |current| {
                self.max_seen_ts = @max(current, ts);
            } else {
                self.max_seen_ts = ts;
            }
        }

        fn closeExpired(
            self: *Self,
            spec: TileSpec,
            out: anytype,
            gpa: std.mem.Allocator,
        ) !void {
            const lateness = spec.allowed_lateness.?;
            const max_ts = self.max_seen_ts orelse return;

            // Remove in fixed stack batches so closing buckets never allocates scratch memory.
            var closed_keys: [64]i64 = undefined;
            while (true) {
                var closed_count: usize = 0;
                var iter = self.open_buckets.iterator();
                while (iter.next()) |entry| {
                    if (isBucketClosed(entry.key_ptr.*, spec.bucket_len, max_ts, lateness)) {
                        try out.append(gpa, .{
                            .bucket_start = entry.key_ptr.*,
                            .state = entry.value_ptr.*,
                        });
                        closed_keys[closed_count] = entry.key_ptr.*;
                        closed_count += 1;
                        if (closed_count == closed_keys.len) break;
                    }
                }
                for (closed_keys[0..closed_count]) |key| {
                    const removed = self.open_buckets.remove(key);
                    assert(removed);
                }
                if (closed_count < closed_keys.len) break;
            }
        }

        fn flush(self: *Self, _: TileSpec, out: anytype, gpa: std.mem.Allocator) !void {
            var iter = self.open_buckets.iterator();
            while (iter.next()) |entry| {
                try out.append(gpa, .{
                    .bucket_start = entry.key_ptr.*,
                    .state = entry.value_ptr.*,
                });
            }
            self.open_buckets.clearRetainingCapacity();
        }
    };
}

pub fn bucketStart(timestamp: i64, bucket_len: i64) i64 {
    assert(bucket_len > 0);
    return @divFloor(timestamp, bucket_len) * bucket_len;
}

fn upperBoundBucket(
    timestamps: []const i64,
    start: usize,
    target_bucket: i64,
    bucket_len: i64,
) usize {
    var low = start;
    var high = timestamps.len;
    while (low < high) {
        const mid = low + ((high - low) / 2);
        if (bucketStart(timestamps[mid], bucket_len) == target_bucket) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return low;
}

fn isBucketClosed(bucket_start: i64, bucket_len: i64, max_seen_ts: i64, lateness: i64) bool {
    const bucket_end: i128 = @as(i128, bucket_start) + @as(i128, bucket_len);
    const watermark: i128 = @as(i128, max_seen_ts) - @as(i128, lateness);
    return bucket_end <= watermark;
}

fn feedRun(
    comptime T: type,
    comptime Acc: type,
    comptime val_nullable: bool,
    state: *Acc,
    val_array: *const ArrowArray,
    val_bitmap: ?ValidityBitmap,
    start: usize,
    len: usize,
) void {
    assert(len > 0);
    if (comptime T != bool and T != []const u8) {
        if (len < simd_slice_threshold) {
            const values = defaults.fixedValuesFromArrow(T, val_array);
            for (start..start + len) |i| {
                if (comptime val_nullable) {
                    if (val_bitmap) |bitmap| {
                        if (!bitmap.isValid(i)) continue;
                    }
                }
                state.update(values[i]);
            }
            return;
        }
    }

    const view = val_array.slice(start, len);
    state.updateFromArrow(val_nullable, &view);
}

/// Time-bucketing tile combinator over `(ts_array, val_array)` runs.
pub fn Tile(
    comptime AggNode: type,
    comptime TsCol: type,
    comptime ts_sorted: bool,
    comptime mode: BucketMode,
) type {
    if (AggNode.node_kind != .agg) {
        @compileError("Tile expects an Agg node");
    }
    if (TsCol.node_kind != .col) {
        @compileError("Tile expects a Col node for timestamps");
    }
    if (TsCol.Value != i64) {
        @compileError("Tile timestamp column must be i64");
    }

    const Acc = AggNode.Combinator;
    const ValT = AggNode.Value;
    const Store = switch (mode) {
        .single_bucket => SingleBucket(ValT, Acc),
        .watermarked => MapBuckets(ValT, Acc),
    };

    return struct {
        const Self = @This();

        pub const node_kind = @import("graph.zig").NodeKind.tile;
        pub const Aggregator = AggNode;
        pub const TimestampCol = TsCol;
        pub const Combinator = Acc;
        pub const bucket_mode = mode;
        pub const EmittedTile = struct {
            bucket_start: i64,
            state: Acc,
        };

        spec: TileSpec,
        store: Store,

        pub fn init(spec: TileSpec) Self {
            assert(spec.bucket_len > 0);
            return .{
                .spec = spec,
                .store = Store.init(spec),
            };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.store.deinit(gpa);
        }

        pub fn pushArrow(
            self: *Self,
            comptime ts_nullable: bool,
            comptime val_nullable: bool,
            arrays: []const *const ArrowArray,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            const ts_array = TsCol.select(arrays);
            const val_array = AggNode.Column.select(arrays);
            assert(ts_array.length >= 0);
            assert(ts_array.length == val_array.length);

            const len: usize = @intCast(ts_array.length);
            if (len == 0) return;

            const timestamps = defaults.fixedValuesFromArrow(i64, ts_array);
            const ts_bitmap = if (comptime ts_nullable)
                defaults.validityFromArrow(ts_array)
            else
                null;
            const val_bitmap = if (comptime val_nullable)
                defaults.validityFromArrow(val_array)
            else
                null;

            if (comptime ts_sorted) {
                if (ts_bitmap == null) {
                    try self.pushSortedDense(
                        val_nullable,
                        timestamps,
                        val_array,
                        val_bitmap,
                        out,
                        gpa,
                    );
                    try self.closeExpiredBuckets(out, gpa);
                    return;
                }
            }

            try self.pushScanned(
                ts_nullable,
                val_nullable,
                timestamps,
                ts_bitmap,
                val_array,
                val_bitmap,
                out,
                gpa,
            );
            try self.closeExpiredBuckets(out, gpa);
        }

        pub fn flush(
            self: *Self,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            try self.store.flush(self.spec, out, gpa);
        }

        fn pushSortedDense(
            self: *Self,
            comptime val_nullable: bool,
            timestamps: []const i64,
            val_array: *const ArrowArray,
            val_bitmap: ?ValidityBitmap,
            out: *std.ArrayList(EmittedTile),
            out_gpa: std.mem.Allocator,
        ) !void {
            assert(timestamps.len > 0);
            assert(timestamps[timestamps.len - 1] >= timestamps[0]);
            self.recordMaxTimestamp(timestamps[timestamps.len - 1]);

            const first_bucket = bucketStart(timestamps[0], self.spec.bucket_len);
            const last_bucket = bucketStart(
                timestamps[timestamps.len - 1],
                self.spec.bucket_len,
            );
            if (first_bucket == last_bucket) {
                try self.addRun(
                    val_nullable,
                    first_bucket,
                    val_array,
                    val_bitmap,
                    0,
                    timestamps.len,
                    out,
                    out_gpa,
                );
                return;
            }

            var run_start: usize = 0;
            var prev_bucket: ?i64 = null;
            while (run_start < timestamps.len) {
                const bucket = bucketStart(timestamps[run_start], self.spec.bucket_len);
                if (prev_bucket) |prev| {
                    assert(bucket >= prev);
                }
                const run_end = upperBoundBucket(
                    timestamps,
                    run_start,
                    bucket,
                    self.spec.bucket_len,
                );
                try self.addRun(
                    val_nullable,
                    bucket,
                    val_array,
                    val_bitmap,
                    run_start,
                    run_end - run_start,
                    out,
                    out_gpa,
                );
                prev_bucket = bucket;
                run_start = run_end;
            }
        }

        fn pushScanned(
            self: *Self,
            comptime ts_nullable: bool,
            comptime val_nullable: bool,
            timestamps: []const i64,
            ts_bitmap: ?ValidityBitmap,
            val_array: *const ArrowArray,
            val_bitmap: ?ValidityBitmap,
            out: *std.ArrayList(EmittedTile),
            out_gpa: std.mem.Allocator,
        ) !void {
            var run_start: usize = 0;
            var run_len: usize = 0;
            var run_bucket: i64 = 0;
            var prev_ts: ?i64 = null;

            for (timestamps, 0..) |ts, i| {
                if (comptime ts_nullable) {
                    if (ts_bitmap) |bitmap| {
                        if (!bitmap.isValid(i)) {
                            if (run_len > 0) {
                                try self.addRun(
                                    val_nullable,
                                    run_bucket,
                                    val_array,
                                    val_bitmap,
                                    run_start,
                                    run_len,
                                    out,
                                    out_gpa,
                                );
                                run_len = 0;
                            }
                            continue;
                        }
                    }
                }

                if (comptime ts_sorted) {
                    if (prev_ts) |prev| {
                        assert(ts >= prev);
                    }
                    prev_ts = ts;
                }

                self.recordMaxTimestamp(ts);
                const bucket = bucketStart(ts, self.spec.bucket_len);
                if (run_len == 0) {
                    run_start = i;
                    run_len = 1;
                    run_bucket = bucket;
                } else if (bucket == run_bucket) {
                    run_len += 1;
                } else {
                    try self.addRun(
                        val_nullable,
                        run_bucket,
                        val_array,
                        val_bitmap,
                        run_start,
                        run_len,
                        out,
                        out_gpa,
                    );
                    run_start = i;
                    run_len = 1;
                    run_bucket = bucket;
                }
            }

            if (run_len > 0) {
                try self.addRun(
                    val_nullable,
                    run_bucket,
                    val_array,
                    val_bitmap,
                    run_start,
                    run_len,
                    out,
                    out_gpa,
                );
            }
        }

        fn addRun(
            self: *Self,
            comptime val_nullable: bool,
            bucket: i64,
            val_array: *const ArrowArray,
            val_bitmap: ?ValidityBitmap,
            start: usize,
            len: usize,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            try self.store.addRun(
                val_nullable,
                self.spec,
                bucket,
                val_array,
                val_bitmap,
                start,
                len,
                out,
                gpa,
            );
        }

        fn recordMaxTimestamp(self: *Self, ts: i64) void {
            self.store.recordMaxTimestamp(ts);
        }

        fn closeExpiredBuckets(
            self: *Self,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            try self.store.closeExpired(self.spec, out, gpa);
        }
    };
}

fn makeArrow(len: usize, null_count: i64, buffers: ?[*]const ?*const anyopaque) ArrowArray {
    return .{
        .length = @intCast(len),
        .null_count = null_count,
        .offset = 0,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = buffers,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
}

test "Tile sorted fast path handles negative timestamps, cross-batch, and nulls" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count, .min, .max });
    const SortedTile = Tile(Stats, Ts, true, .single_bucket);

    var tiler = SortedTile.init(.{ .bucket_len = 10 });
    defer tiler.deinit(gpa);
    var emitted: std.ArrayList(SortedTile.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    const ts1 = [_]i64{ -5, -1, 0, 2, 3, 4, 5, 6, 7, 8 };
    const val1 = [_]i64{ 100, 9999, 1, 2, 3, 4, 5, 6, 7, 8 };
    const val1_bm = [_]u8{ 0b1111_1101, 0b0000_0011 };
    const ts1_bufs = [_]?*const anyopaque{ null, &ts1 };
    const val1_bufs = [_]?*const anyopaque{ &val1_bm, &val1 };
    const ts1_arr = makeArrow(ts1.len, 0, &ts1_bufs);
    const val1_arr = makeArrow(val1.len, 1, &val1_bufs);
    try tiler.pushArrow(false, true, &.{ &ts1_arr, &val1_arr }, &emitted, gpa);

    const ts2 = [_]i64{ 9, 9 };
    const val2 = [_]i64{ 10, 20 };
    const ts2_bufs = [_]?*const anyopaque{ null, &ts2 };
    const val2_bufs = [_]?*const anyopaque{ null, &val2 };
    const ts2_arr = makeArrow(ts2.len, 0, &ts2_bufs);
    const val2_arr = makeArrow(val2.len, 0, &val2_bufs);
    try tiler.pushArrow(false, true, &.{ &ts2_arr, &val2_arr }, &emitted, gpa);
    try tiler.flush(&emitted, gpa);

    try std.testing.expectEqual(@as(usize, 2), emitted.items.len);
    try std.testing.expectEqual(@as(i64, -10), emitted.items[0].bucket_start);
    try std.testing.expectEqual(@as(i64, 100), emitted.items[0].state.finalize().sum);
    try std.testing.expectEqual(@as(u64, 1), emitted.items[0].state.finalize().count);

    try std.testing.expectEqual(@as(i64, 0), emitted.items[1].bucket_start);
    try std.testing.expectEqual(@as(i64, 66), emitted.items[1].state.finalize().sum);
    try std.testing.expectEqual(@as(u64, 10), emitted.items[1].state.finalize().count);
    try std.testing.expectEqual(@as(?i64, 1), emitted.items[1].state.finalize().min);
    try std.testing.expectEqual(@as(?i64, 20), emitted.items[1].state.finalize().max);
}

test "Tile emit-on-run-change matches bucket oracle on unsorted nullable streams" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count, .min, .max });
    const UnsortedTile = Tile(Stats, Ts, false, .single_bucket);

    var tiler = UnsortedTile.init(.{ .bucket_len = 10 });
    defer tiler.deinit(gpa);
    var emitted: std.ArrayList(UnsortedTile.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    const ts = [_]i64{ 12, 999, 2, 15, 19, 3, 25, 1, 22, 11 };
    const val = [_]i64{ 10, 777, 5, 20, 999, 7, 100, 3, 50, 30 };
    const ts_bm = [_]u8{ 0b1111_1101, 0b0000_0011 };
    const val_bm = [_]u8{ 0b1110_1111, 0b0000_0011 };
    const ts_bufs = [_]?*const anyopaque{ &ts_bm, &ts };
    const val_bufs = [_]?*const anyopaque{ &val_bm, &val };
    const ts_arr = makeArrow(ts.len, 1, &ts_bufs);
    const val_arr = makeArrow(val.len, 1, &val_bufs);
    try tiler.pushArrow(true, true, &.{ &ts_arr, &val_arr }, &emitted, gpa);
    try tiler.flush(&emitted, gpa);

    var actual: std.AutoHashMapUnmanaged(i64, UnsortedTile.Combinator) = .empty;
    defer actual.deinit(gpa);
    for (emitted.items) |item| {
        const gop = try actual.getOrPut(gpa, item.bucket_start);
        if (!gop.found_existing) gop.value_ptr.* = item.state else gop.value_ptr.merge(&item.state);
    }

    var expected: std.AutoHashMapUnmanaged(i64, UnsortedTile.Combinator) = .empty;
    defer expected.deinit(gpa);
    const ts_v: ValidityBitmap = .{ .bytes = &ts_bm, .offset = 0 };
    const val_v: ValidityBitmap = .{ .bytes = &val_bm, .offset = 0 };
    for (ts, val, 0..) |t, v, i| {
        if (!ts_v.isValid(i)) continue;
        const gop = try expected.getOrPut(gpa, bucketStart(t, 10));
        if (!gop.found_existing) gop.value_ptr.* = UnsortedTile.Combinator.init();
        if (val_v.isValid(i)) gop.value_ptr.update(v);
    }

    try std.testing.expectEqual(expected.count(), actual.count());
    var iter = expected.iterator();
    while (iter.next()) |entry| {
        try std.testing.expectEqual(
            entry.value_ptr.finalize(),
            actual.get(entry.key_ptr.*).?.finalize(),
        );
    }
}

test "Tile watermark closes buckets only after allowed_lateness passes" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count });
    const WatermarkTile = Tile(Stats, Ts, false, .watermarked);

    var tiler = WatermarkTile.init(.{ .bucket_len = 10, .allowed_lateness = 5 });
    defer tiler.deinit(gpa);
    var emitted: std.ArrayList(WatermarkTile.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    const ts1 = [_]i64{ 2, 15, 7 };
    const val1 = [_]i64{ 10, 50, 20 };
    const ts1_bufs = [_]?*const anyopaque{ null, &ts1 };
    const val1_bufs = [_]?*const anyopaque{ null, &val1 };
    const ts1_arr = makeArrow(ts1.len, 0, &ts1_bufs);
    const val1_arr = makeArrow(val1.len, 0, &val1_bufs);

    try tiler.pushArrow(false, false, &.{ &ts1_arr, &val1_arr }, &emitted, gpa);
    try std.testing.expectEqual(@as(usize, 1), emitted.items.len);
    try std.testing.expectEqual(@as(i64, 0), emitted.items[0].bucket_start);
    try std.testing.expectEqual(@as(i64, 30), emitted.items[0].state.finalize().sum);
    try std.testing.expectEqual(@as(u64, 2), emitted.items[0].state.finalize().count);

    try tiler.flush(&emitted, gpa);
    try std.testing.expectEqual(@as(usize, 2), emitted.items.len);
    try std.testing.expectEqual(@as(i64, 10), emitted.items[1].bucket_start);
    try std.testing.expectEqual(@as(i64, 50), emitted.items[1].state.finalize().sum);
}

test "Tile handles empty and all-null timestamp batches cleanly" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count });
    const SortedTile = Tile(Stats, Ts, true, .single_bucket);

    var tiler = SortedTile.init(.{ .bucket_len = 10 });
    defer tiler.deinit(gpa);
    var emitted: std.ArrayList(SortedTile.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    const empty_bufs = [_]?*const anyopaque{ null, null };
    const empty_arr = makeArrow(0, 0, &empty_bufs);
    try tiler.pushArrow(true, true, &.{ &empty_arr, &empty_arr }, &emitted, gpa);

    const ts = [_]i64{ 1, 2, 3 };
    const val = [_]i64{ 99, 99, 99 };
    const all_null_bm = [_]u8{0x00};
    const ts_bufs = [_]?*const anyopaque{ &all_null_bm, &ts };
    const val_bufs = [_]?*const anyopaque{ null, &val };
    const ts_arr = makeArrow(ts.len, 3, &ts_bufs);
    const val_arr = makeArrow(val.len, 0, &val_bufs);
    try tiler.pushArrow(true, false, &.{ &ts_arr, &val_arr }, &emitted, gpa);
    try tiler.flush(&emitted, gpa);
    try std.testing.expectEqual(@as(usize, 0), emitted.items.len);
}
