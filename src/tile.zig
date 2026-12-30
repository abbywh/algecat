const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("arrow.zig").ArrowArray;
const defaults = @import("combinators/defaults.zig");
const ValidityBitmap = @import("validity_bitmap.zig").ValidityBitmap;

const simd_slice_threshold: usize = 8;
const inline_ring_buckets_max: usize = 64;

pub const TileSpec = struct {
    bucket_len: i64,
    allowed_lateness: i64,
    ts_sorted: bool = false,

    pub fn maxOpenBuckets(comptime self: TileSpec) usize {
        comptime {
            assert(self.bucket_len > 0);
            assert(self.allowed_lateness >= 0);
            const span: i128 = @divFloor(
                @as(i128, self.allowed_lateness),
                @as(i128, self.bucket_len),
            );
            return @intCast(span + 2);
        }
    }
};

fn bucketIndex(timestamp: i64, bucket_len: i64) i128 {
    assert(bucket_len > 0);
    return @divFloor(@as(i128, timestamp), @as(i128, bucket_len));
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
    const bucket_end: i128 = @as(i128, target_bucket) + @as(i128, bucket_len);
    var low = start;
    var high = timestamps.len;
    while (low < high) {
        const mid = low + ((high - low) / 2);
        if (@as(i128, timestamps[mid]) < bucket_end) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return low;
}

fn isBucketClosed(bucket_start: i128, bucket_len: i64, max_seen_ts: i64, lateness: i64) bool {
    const bucket_end: i128 = bucket_start + @as(i128, bucket_len);
    const watermark: i128 = @as(i128, max_seen_ts) - @as(i128, lateness);
    return bucket_end <= watermark;
}

fn ValueSlice(comptime T: type) type {
    return if (T != bool and T != []const u8) []const T else void;
}

fn updateState(
    comptime T: type,
    comptime Accumulator: type,
    comptime val_nullable: bool,
    state: *Accumulator,
    val_array: *const ArrowArray,
    val_values: ValueSlice(T),
    val_bitmap: ?ValidityBitmap,
    start: usize,
    len: usize,
) void {
    assert(len > 0);
    if (comptime T != bool and T != []const u8) {
        if (len < simd_slice_threshold) {
            for (start..start + len) |i| {
                if (comptime val_nullable) {
                    if (val_bitmap) |bitmap| {
                        if (!bitmap.isValid(i)) continue;
                    }
                }
                state.update(val_values[i]);
            }
            return;
        }
    }

    const view = val_array.slice(start, len);
    state.updateFromArrow(val_nullable, &view);
}

fn RingStore(comptime Value: type, comptime Accumulator: type, comptime spec: TileSpec) type {
    const capacity = comptime spec.maxOpenBuckets();
    const inline_storage = capacity <= inline_ring_buckets_max;
    const Slot = struct {
        occupied: bool = false,
        acc: Accumulator = Accumulator.init(),
    };
    const Slots = if (inline_storage) [capacity]Slot else []Slot;

    return struct {
        const Self = @This();

        slots: Slots = if (inline_storage) @splat(.{}) else &.{},
        head: usize = 0,
        head_index: i128 = 0,
        initialized: bool = false,
        max_seen_ts: i64 = std.math.minInt(i64),

        fn init() Self {
            return .{};
        }

        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            if (comptime !inline_storage) {
                if (self.slots.len > 0) {
                    gpa.free(self.slots);
                    self.slots = &.{};
                }
            }
            self.initialized = false;
        }

        fn ensureSlots(self: *Self, gpa: std.mem.Allocator) !void {
            if (comptime !inline_storage) {
                if (self.slots.len == 0) {
                    self.slots = try gpa.alloc(Slot, capacity);
                    @memset(self.slots, .{});
                }
            }
        }

        fn evictOldest(self: *Self, out: anytype, gpa: std.mem.Allocator) !void {
            const slot = &self.slots[self.head];
            if (slot.occupied) {
                try out.append(gpa, .{
                    .bucket_start = @intCast(self.head_index * @as(i128, spec.bucket_len)),
                    .state = slot.acc,
                });
                slot.* = .{};
            }
            self.head = (self.head + 1) % capacity;
            self.head_index += 1;
        }

        fn evictAll(self: *Self, out: anytype, gpa: std.mem.Allocator) !void {
            if (!self.initialized) return;
            for (0..capacity) |_| {
                try self.evictOldest(out, gpa);
            }
            self.head = 0;
            self.initialized = false;
        }

        fn updateBucket(
            self: *Self,
            comptime val_nullable: bool,
            bucket: i64,
            val_array: *const ArrowArray,
            val_values: ValueSlice(Value),
            val_bitmap: ?ValidityBitmap,
            start: usize,
            len: usize,
            out: anytype,
            gpa: std.mem.Allocator,
        ) !void {
            try self.ensureSlots(gpa);

            const idx = bucketIndex(bucket, spec.bucket_len);
            if (!self.initialized) {
                self.head = 0;
                self.head_index = idx;
                self.initialized = true;
            }

            if (idx < self.head_index) {
                var late_acc = Accumulator.init();
                updateState(
                    Value,
                    Accumulator,
                    val_nullable,
                    &late_acc,
                    val_array,
                    val_values,
                    val_bitmap,
                    start,
                    len,
                );
                try out.append(gpa, .{ .bucket_start = bucket, .state = late_acc });
                return;
            }

            const cap_i128: i128 = @intCast(capacity);
            const offset = idx - self.head_index;
            if (offset >= cap_i128) {
                if (offset >= cap_i128 * 2) {
                    try self.evictAll(out, gpa);
                    self.head = 0;
                    self.head_index = idx;
                    self.initialized = true;
                } else {
                    while (idx >= self.head_index + cap_i128) {
                        try self.evictOldest(out, gpa);
                    }
                }
            }

            const pos = (self.head + @as(usize, @intCast(idx - self.head_index))) % capacity;
            const slot = &self.slots[pos];
            if (!slot.occupied) {
                slot.* = .{ .occupied = true, .acc = Accumulator.init() };
            }
            updateState(
                Value,
                Accumulator,
                val_nullable,
                &slot.acc,
                val_array,
                val_values,
                val_bitmap,
                start,
                len,
            );
        }

        fn recordMaxTimestamp(self: *Self, ts: i64) void {
            self.max_seen_ts = @max(self.max_seen_ts, ts);
        }

        fn evictExpired(self: *Self, out: anytype, gpa: std.mem.Allocator) !void {
            if (!self.initialized) return;
            var evicted: usize = 0;
            for (0..capacity) |_| {
                const head_start: i128 = self.head_index * @as(i128, spec.bucket_len);
                if (!isBucketClosed(
                    head_start,
                    spec.bucket_len,
                    self.max_seen_ts,
                    spec.allowed_lateness,
                )) {
                    break;
                }
                try self.evictOldest(out, gpa);
                evicted += 1;
            }
            if (evicted == capacity) {
                self.head = 0;
                self.initialized = false;
            }
        }

        fn flush(self: *Self, out: anytype, gpa: std.mem.Allocator) !void {
            try self.evictAll(out, gpa);
        }
    };
}

/// Time-bucketing tile combinator; selects inline vs heap ring storage from `spec` at comptime.
pub fn Tile(comptime AggNode: type, comptime TsCol: type, comptime spec: TileSpec) type {
    if (AggNode.node_kind != .agg) {
        @compileError("Tile expects an Agg node");
    }
    if (TsCol.node_kind != .col) {
        @compileError("Tile expects a Col node for timestamps");
    }
    if (TsCol.Value != i64) {
        @compileError("Tile timestamp column must be i64");
    }

    const Accumulator = AggNode.Combinator;
    const Value = AggNode.Value;
    const Store = RingStore(Value, Accumulator, spec);

    return struct {
        const Self = @This();

        pub const node_kind = @import("graph.zig").NodeKind.tile;
        pub const Aggregator = AggNode;
        pub const TimestampCol = TsCol;
        pub const Combinator = Accumulator;
        pub const tile_spec = spec;
        pub const EmittedTile = struct {
            bucket_start: i64,
            state: Accumulator,
        };

        store: Store,

        pub fn init() Self {
            return .{ .store = Store.init() };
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
            const is_fixed_width = Value != bool and Value != []const u8;
            const val_values: ValueSlice(Value) = if (comptime is_fixed_width)
                defaults.fixedValuesFromArrow(Value, val_array)
            else {};
            const ts_bitmap = if (comptime ts_nullable)
                defaults.validityFromArrow(ts_array)
            else
                null;
            const val_bitmap = if (comptime val_nullable)
                defaults.validityFromArrow(val_array)
            else
                null;

            if (comptime spec.ts_sorted) {
                if (ts_bitmap == null) {
                    try self.processSortedBatch(
                        val_nullable,
                        timestamps,
                        val_array,
                        val_values,
                        val_bitmap,
                        out,
                        gpa,
                    );
                    try self.store.evictExpired(out, gpa);
                    return;
                }
            }

            try self.processUnsortedBatch(
                ts_nullable,
                val_nullable,
                timestamps,
                ts_bitmap,
                val_array,
                val_values,
                val_bitmap,
                out,
                gpa,
            );
            try self.store.evictExpired(out, gpa);
        }

        pub fn flush(
            self: *Self,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            try self.store.flush(out, gpa);
        }

        fn processSortedBatch(
            self: *Self,
            comptime val_nullable: bool,
            timestamps: []const i64,
            val_array: *const ArrowArray,
            val_values: ValueSlice(Value),
            val_bitmap: ?ValidityBitmap,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            assert(timestamps.len > 0);
            assert(timestamps[timestamps.len - 1] >= timestamps[0]);
            self.store.recordMaxTimestamp(timestamps[timestamps.len - 1]);

            const first_bucket = bucketStart(timestamps[0], spec.bucket_len);
            const last_bucket = bucketStart(timestamps[timestamps.len - 1], spec.bucket_len);
            if (first_bucket == last_bucket) {
                try self.store.updateBucket(
                    val_nullable,
                    first_bucket,
                    val_array,
                    val_values,
                    val_bitmap,
                    0,
                    timestamps.len,
                    out,
                    gpa,
                );
                return;
            }

            var run_start: usize = 0;
            var prev_bucket: i64 = std.math.minInt(i64);
            while (run_start < timestamps.len) {
                const bucket = bucketStart(timestamps[run_start], spec.bucket_len);
                assert(bucket >= prev_bucket);
                const run_end = upperBoundBucket(timestamps, run_start, bucket, spec.bucket_len);
                try self.store.updateBucket(
                    val_nullable,
                    bucket,
                    val_array,
                    val_values,
                    val_bitmap,
                    run_start,
                    run_end - run_start,
                    out,
                    gpa,
                );
                prev_bucket = bucket;
                run_start = run_end;
            }
        }

        fn processUnsortedBatch(
            self: *Self,
            comptime ts_nullable: bool,
            comptime val_nullable: bool,
            timestamps: []const i64,
            ts_bitmap: ?ValidityBitmap,
            val_array: *const ArrowArray,
            val_values: ValueSlice(Value),
            val_bitmap: ?ValidityBitmap,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            var run_start: usize = 0;
            var run_len: usize = 0;
            var run_bucket: i64 = 0;
            var prev_ts: i64 = std.math.minInt(i64);

            for (timestamps, 0..) |ts, i| {
                if (comptime ts_nullable) {
                    if (ts_bitmap) |bitmap| {
                        if (!bitmap.isValid(i)) {
                            if (run_len > 0) {
                                try self.store.updateBucket(
                                    val_nullable,
                                    run_bucket,
                                    val_array,
                                    val_values,
                                    val_bitmap,
                                    run_start,
                                    run_len,
                                    out,
                                    gpa,
                                );
                                run_len = 0;
                            }
                            continue;
                        }
                    }
                }

                if (comptime spec.ts_sorted) {
                    assert(ts >= prev_ts);
                    prev_ts = ts;
                }

                self.store.recordMaxTimestamp(ts);
                const bucket = bucketStart(ts, spec.bucket_len);
                if (run_len == 0) {
                    run_start = i;
                    run_len = 1;
                    run_bucket = bucket;
                } else if (bucket == run_bucket) {
                    run_len += 1;
                } else {
                    try self.store.updateBucket(
                        val_nullable,
                        run_bucket,
                        val_array,
                        val_values,
                        val_bitmap,
                        run_start,
                        run_len,
                        out,
                        gpa,
                    );
                    run_start = i;
                    run_len = 1;
                    run_bucket = bucket;
                }
            }

            if (run_len > 0) {
                try self.store.updateBucket(
                    val_nullable,
                    run_bucket,
                    val_array,
                    val_values,
                    val_bitmap,
                    run_start,
                    run_len,
                    out,
                    gpa,
                );
            }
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
    const SortedTile = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 0,
        .ts_sorted = true,
    });

    var tiler = SortedTile.init();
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

test "Tile matches bucket oracle on unsorted nullable streams" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count, .min, .max });
    const UnsortedTile = Tile(Stats, Ts, .{ .bucket_len = 10, .allowed_lateness = 0 });

    var tiler = UnsortedTile.init();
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
    const WatermarkTile = Tile(Stats, Ts, .{ .bucket_len = 10, .allowed_lateness = 5 });

    var tiler = WatermarkTile.init();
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
    const SortedTile = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 0,
        .ts_sorted = true,
    });

    var tiler = SortedTile.init();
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

test "Tile heap ring handles large lateness, forward jump, and late rows" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count });
    // maxOpenBuckets() == 72 (> inline_ring_buckets_max == 64), selects heap RingStore.
    const HeapRingTile = Tile(Stats, Ts, .{ .bucket_len = 10, .allowed_lateness = 700 });

    var tiler = HeapRingTile.init();
    defer tiler.deinit(gpa);
    var emitted: std.ArrayList(HeapRingTile.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    const ts1 = [_]i64{ 2, 10_005 };
    const val1 = [_]i64{ 10, 20 };
    const ts1_bufs = [_]?*const anyopaque{ null, &ts1 };
    const val1_bufs = [_]?*const anyopaque{ null, &val1 };
    const ts1_arr = makeArrow(ts1.len, 0, &ts1_bufs);
    const val1_arr = makeArrow(val1.len, 0, &val1_bufs);
    try tiler.pushArrow(false, false, &.{ &ts1_arr, &val1_arr }, &emitted, gpa);

    try std.testing.expectEqual(@as(usize, 1), emitted.items.len);
    try std.testing.expectEqual(@as(i64, 0), emitted.items[0].bucket_start);
    try std.testing.expectEqual(@as(i64, 10), emitted.items[0].state.finalize().sum);

    const ts2 = [_]i64{3};
    const val2 = [_]i64{7};
    const ts2_bufs = [_]?*const anyopaque{ null, &ts2 };
    const val2_bufs = [_]?*const anyopaque{ null, &val2 };
    const ts2_arr = makeArrow(ts2.len, 0, &ts2_bufs);
    const val2_arr = makeArrow(val2.len, 0, &val2_bufs);
    try tiler.pushArrow(false, false, &.{ &ts2_arr, &val2_arr }, &emitted, gpa);

    try std.testing.expectEqual(@as(usize, 2), emitted.items.len);
    try std.testing.expectEqual(@as(i64, 0), emitted.items[1].bucket_start);
    try std.testing.expectEqual(@as(i64, 7), emitted.items[1].state.finalize().sum);

    try tiler.flush(&emitted, gpa);
    try std.testing.expectEqual(@as(usize, 3), emitted.items.len);
    try std.testing.expectEqual(@as(i64, 10_000), emitted.items[2].bucket_start);
    try std.testing.expectEqual(@as(i64, 20), emitted.items[2].state.finalize().sum);
}
