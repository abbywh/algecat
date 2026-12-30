const std = @import("std");
const assert = std.debug.assert;

const ArrowArray = @import("arrow.zig").ArrowArray;
const defaults = @import("combinators/defaults.zig");
const ValidityBitmap = @import("validity_bitmap.zig").ValidityBitmap;

const simd_slice_threshold: usize = 8;
const inline_ring_buckets_max: usize = 64;

fn isFixedWidth(comptime T: type) bool {
    return T != bool and T != []const u8;
}

fn ValueSlice(comptime T: type) type {
    return if (isFixedWidth(T)) []const T else void;
}

fn minAlignedTimestamp(bucket_len: i64) i128 {
    assert(bucket_len > 0);
    const len_i128: i128 = @intCast(bucket_len);
    return @divCeil(@as(i128, std.math.minInt(i64)), len_i128) * len_i128;
}

pub const TileSpec = struct {
    bucket_len: i64,
    allowed_lateness: i64,
    ts_sorted: bool = false,

    pub fn maxOpenBuckets(self: TileSpec) usize {
        assert(self.bucket_len > 0);
        assert(self.allowed_lateness >= 0);
        const span: i128 = @divCeil(
            @as(i128, self.allowed_lateness),
            @as(i128, self.bucket_len),
        );
        const capacity_i128 = span + 1;
        assert(capacity_i128 >= 1);
        assert(capacity_i128 <= std.math.maxInt(usize) / 2);
        return @intCast(capacity_i128);
    }
};

fn bucketIndex(timestamp: i64, bucket_len: i64) i64 {
    assert(bucket_len > 0);
    assert(@as(i128, timestamp) >= minAlignedTimestamp(bucket_len));
    return @divFloor(timestamp, bucket_len);
}

pub fn bucketStart(timestamp: i64, bucket_len: i64) i64 {
    return bucketIndex(timestamp, bucket_len) * bucket_len;
}

fn bucketMinTimestamp(bucket_idx: i64, bucket_len: i64) i64 {
    assert(bucket_len > 0);
    const min_ts: i128 = @as(i128, bucket_idx) * @as(i128, bucket_len);
    assert(min_ts >= std.math.minInt(i64));
    assert(min_ts <= std.math.maxInt(i64));
    return @intCast(min_ts);
}

fn bucketMaxTimestamp(bucket_idx: i64, bucket_len: i64) i64 {
    assert(bucket_len > 0);
    const bucket_end: i128 = (@as(i128, bucket_idx) + 1) * @as(i128, bucket_len);
    return @intCast(@min(bucket_end - 1, @as(i128, std.math.maxInt(i64))));
}

/// Smallest bucket index still open under `watermark = max_seen_ts - allowed_lateness`.
/// A bucket `idx` is open iff `(idx + 1) * bucket_len > watermark`, i.e. `idx >= floor(w / len)`.
fn openStartIndex(max_seen_ts: i64, bucket_len: i64, allowed_lateness: i64) i128 {
    assert(bucket_len > 0);
    assert(allowed_lateness >= 0);
    const watermark: i128 = @as(i128, max_seen_ts) - @as(i128, allowed_lateness);
    return @divFloor(watermark, @as(i128, bucket_len));
}

fn upperBoundBucket(
    timestamps: []const i64,
    start: usize,
    target_bucket_idx: i64,
    bucket_len: i64,
) usize {
    assert(bucket_len > 0);
    assert(start < timestamps.len);

    const bucket_end: i128 = (@as(i128, target_bucket_idx) + 1) * @as(i128, bucket_len);
    if (bucket_end > @as(i128, std.math.maxInt(i64))) {
        return timestamps.len;
    }
    const max_in_bucket: i64 = @intCast(bucket_end - 1);

    // Gallop forward first so short runs stay sequential while long runs finish in O(log N).
    var low = start + 1;
    var step: usize = 1;
    while (low < timestamps.len and timestamps[low] <= max_in_bucket) {
        const remaining = timestamps.len - low;
        const advance = @min(step, remaining);
        low += advance;
        step = if (advance <= (timestamps.len - low) / 2) advance * 2 else timestamps.len - low;
        if (step == 0) break;
    }
    var high = @min(low, timestamps.len);
    low = start + 1;
    while (low < high) {
        const mid = low + ((high - low) / 2);
        if (timestamps[mid] <= max_in_bucket) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return low;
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
    if (comptime isFixedWidth(T)) {
        if (len >= simd_slice_threshold) {
            if (!val_nullable or val_bitmap == null) {
                state.bulkMerge(val_values[start .. start + len]);
                return;
            }
        } else {
            if (comptime val_nullable) {
                if (val_bitmap) |bitmap| {
                    for (start..start + len) |i| {
                        if (bitmap.isValid(i)) {
                            state.update(val_values[i]);
                        }
                    }
                    return;
                }
            }
            for (val_values[start .. start + len]) |value| {
                state.update(value);
            }
            return;
        }
    }

    const view = val_array.slice(start, len);
    state.updateFromArrow(val_nullable, &view);
}

/// Watermark-indexed ring buffer: at most `capacity` consecutive buckets can be open at once,
/// so every open bucket maps directly to `@mod(bucket_idx, capacity)` with zero collisions.
fn RingStore(
    comptime Value: type,
    comptime Accumulator: type,
    comptime EmittedTile: type,
    comptime spec: TileSpec,
) type {
    const capacity = comptime spec.maxOpenBuckets();
    const capacity_i128: i128 = @intCast(capacity);
    const inline_storage = capacity <= inline_ring_buckets_max;
    const Slots = if (inline_storage) [capacity]Accumulator else []Accumulator;
    const Occupied = if (inline_storage) std.bit_set.Static(capacity) else std.bit_set.Dynamic;

    return struct {
        const Self = @This();

        slots: Slots = if (inline_storage) undefined else &.{},
        occupied: Occupied = if (inline_storage) .empty else .{},
        open_start_idx: i128 = 0,
        max_seen_ts: i64 = std.math.minInt(i64),
        initialized: bool = false,

        fn init() Self {
            return .{};
        }

        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            if (comptime !inline_storage) {
                if (self.slots.len > 0) {
                    gpa.free(self.slots);
                    self.slots = &.{};
                }
                self.occupied.deinit(gpa);
                self.occupied = .{};
            } else {
                self.occupied = .empty;
            }
            self.initialized = false;
        }

        fn ensureSlots(self: *Self, gpa: std.mem.Allocator) !void {
            if (comptime !inline_storage) {
                if (self.slots.len == 0) {
                    const slots = try gpa.alloc(Accumulator, capacity);
                    errdefer gpa.free(slots);
                    try self.occupied.resize(gpa, capacity, false);
                    self.slots = slots;
                }
            }
        }

        fn slotIndex(bucket_idx: i128) usize {
            return @intCast(@mod(bucket_idx, capacity_i128));
        }

        fn emitIfOccupied(
            self: *Self,
            bucket_idx: i128,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            const slot = slotIndex(bucket_idx);
            if (!self.occupied.isSet(slot)) return;

            const bucket_start_i128 = bucket_idx * @as(i128, spec.bucket_len);
            assert(bucket_start_i128 >= std.math.minInt(i64));
            assert(bucket_start_i128 <= std.math.maxInt(i64));
            try out.append(gpa, .{
                .bucket_start = @intCast(bucket_start_i128),
                .state = self.slots[slot],
            });
            self.occupied.unset(slot);
        }

        /// Advances the watermark to `ts` and evicts every bucket that closes as a result.
        fn advanceWatermark(
            self: *Self,
            ts: i64,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            if (!self.initialized) {
                self.max_seen_ts = ts;
                self.open_start_idx = openStartIndex(ts, spec.bucket_len, spec.allowed_lateness);
                self.initialized = true;
                return;
            }
            if (ts <= self.max_seen_ts) return;

            const next_open_idx = openStartIndex(ts, spec.bucket_len, spec.allowed_lateness);
            if (next_open_idx > self.open_start_idx) {
                const count_i128 = @min(next_open_idx - self.open_start_idx, capacity_i128);
                const count: usize = @intCast(count_i128);
                var idx = self.open_start_idx;
                for (0..count) |_| {
                    try self.emitIfOccupied(idx, out, gpa);
                    idx += 1;
                }
                self.open_start_idx = next_open_idx;
            }
            self.max_seen_ts = ts;
        }

        fn updateBucket(
            self: *Self,
            comptime val_nullable: bool,
            bucket_idx: i64,
            row_max_ts: i64,
            val_array: *const ArrowArray,
            val_values: ValueSlice(Value),
            val_bitmap: ?ValidityBitmap,
            start: usize,
            len: usize,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            try self.ensureSlots(gpa);
            try self.advanceWatermark(row_max_ts, out, gpa);

            const idx: i128 = @intCast(bucket_idx);
            if (idx < self.open_start_idx) {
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
                const bucket_start_i128 = idx * @as(i128, spec.bucket_len);
                try out.append(gpa, .{
                    .bucket_start = @intCast(bucket_start_i128),
                    .state = late_acc,
                });
                return;
            }

            const slot = slotIndex(idx);
            if (!self.occupied.isSet(slot)) {
                self.slots[slot] = Accumulator.init();
                self.occupied.set(slot);
            }
            updateState(
                Value,
                Accumulator,
                val_nullable,
                &self.slots[slot],
                val_array,
                val_values,
                val_bitmap,
                start,
                len,
            );
        }

        fn flush(
            self: *Self,
            out: *std.ArrayList(EmittedTile),
            gpa: std.mem.Allocator,
        ) !void {
            if (!self.initialized) return;
            var idx = self.open_start_idx;
            for (0..capacity) |_| {
                try self.emitIfOccupied(idx, out, gpa);
                idx += 1;
            }
            self.max_seen_ts = std.math.minInt(i64);
            self.initialized = false;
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
    const TileOutput = struct {
        bucket_start: i64,
        state: Accumulator,
    };
    const Store = RingStore(Value, Accumulator, TileOutput, spec);

    return struct {
        const Self = @This();

        pub const node_kind = @import("graph.zig").NodeKind.tile;
        pub const Aggregator = AggNode;
        pub const TimestampCol = TsCol;
        pub const Combinator = Accumulator;
        pub const tile_spec = spec;
        pub const EmittedTile = TileOutput;

        store: Store,

        pub fn init() Self {
            return .{ .store = Store.init() };
        }

        pub fn initInPlace(target: *Self) void {
            target.* = .{ .store = Store.init() };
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
            if (comptime !ts_nullable) assert(ts_array.null_count == 0);
            if (comptime !val_nullable) assert(val_array.null_count == 0);

            const len: usize = @intCast(ts_array.length);
            if (len == 0) return;

            const timestamps = defaults.fixedValuesFromArrow(i64, ts_array);
            const val_values: ValueSlice(Value) = if (comptime isFixedWidth(Value))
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
            const last_ts = timestamps[timestamps.len - 1];
            assert(last_ts >= timestamps[0]);

            const first_idx = bucketIndex(timestamps[0], spec.bucket_len);
            const last_idx = bucketIndex(last_ts, spec.bucket_len);
            if (first_idx == last_idx) {
                try self.store.updateBucket(
                    val_nullable,
                    first_idx,
                    last_ts,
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
            var prev_idx: i64 = 0;
            while (run_start < timestamps.len) {
                const idx = bucketIndex(timestamps[run_start], spec.bucket_len);
                if (run_start > 0) {
                    assert(idx > prev_idx);
                }
                const run_end = upperBoundBucket(timestamps, run_start, idx, spec.bucket_len);
                assert(run_end > run_start);
                try self.store.updateBucket(
                    val_nullable,
                    idx,
                    timestamps[run_end - 1],
                    val_array,
                    val_values,
                    val_bitmap,
                    run_start,
                    run_end - run_start,
                    out,
                    gpa,
                );
                prev_idx = idx;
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
            var run_idx: i64 = 0;
            var run_min_ts: i64 = 0;
            var run_max_ts: i64 = 0;
            var run_peak_ts: i64 = std.math.minInt(i64);
            var prev_ts: i64 = std.math.minInt(i64);
            var saw_valid_ts = false;

            for (timestamps, 0..) |ts, i| {
                if (comptime ts_nullable) {
                    if (ts_bitmap) |bitmap| {
                        if (!bitmap.isValid(i)) {
                            if (run_len > 0) {
                                try self.store.updateBucket(
                                    val_nullable,
                                    run_idx,
                                    run_peak_ts,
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
                    if (saw_valid_ts) {
                        assert(ts >= prev_ts);
                    }
                    prev_ts = ts;
                }
                saw_valid_ts = true;

                if (run_len > 0 and ts >= run_min_ts and ts <= run_max_ts) {
                    run_len += 1;
                    run_peak_ts = @max(run_peak_ts, ts);
                    continue;
                }

                const idx = bucketIndex(ts, spec.bucket_len);
                if (run_len > 0) {
                    try self.store.updateBucket(
                        val_nullable,
                        run_idx,
                        run_peak_ts,
                        val_array,
                        val_values,
                        val_bitmap,
                        run_start,
                        run_len,
                        out,
                        gpa,
                    );
                }
                run_start = i;
                run_len = 1;
                run_idx = idx;
                run_min_ts = bucketMinTimestamp(idx, spec.bucket_len);
                run_max_ts = bucketMaxTimestamp(idx, spec.bucket_len);
                run_peak_ts = ts;
            }

            if (run_len > 0) {
                try self.store.updateBucket(
                    val_nullable,
                    run_idx,
                    run_peak_ts,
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

fn makeArrow(
    len: usize,
    offset: usize,
    null_count: i64,
    buffers: ?[*]const ?*const anyopaque,
) ArrowArray {
    return .{
        .length = @intCast(len),
        .null_count = null_count,
        .offset = @intCast(offset),
        .n_buffers = 2,
        .n_children = 0,
        .buffers = buffers,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
}

fn runTileOracle(
    comptime TileType: type,
    comptime ts_nullable: bool,
    comptime val_nullable: bool,
    random: std.Random,
    gpa: std.mem.Allocator,
) !void {
    const spec = TileType.tile_spec;
    const Accumulator = TileType.Combinator;
    const batch_count: usize = 1 + (random.int(u8) % 4);

    var tiler: TileType = undefined;
    TileType.initInPlace(&tiler);
    defer tiler.deinit(gpa);

    var emitted: std.ArrayList(TileType.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    var expected: std.AutoHashMapUnmanaged(i64, Accumulator) = .empty;
    defer expected.deinit(gpa);

    var current_ts: i64 = -50 + @as(i64, random.int(u8) % 100);
    for (0..batch_count) |_| {
        const offset: usize = random.int(u8) % 16;
        const len: usize = random.int(u8) % 64;
        const total = offset + len;

        const ts_buf = try gpa.alloc(i64, @max(total, 1));
        defer gpa.free(ts_buf);
        const val_buf = try gpa.alloc(i64, @max(total, 1));
        defer gpa.free(val_buf);
        const bm_len = (@max(total, 1) + 7) / 8;
        const ts_bm = try gpa.alloc(u8, bm_len);
        defer gpa.free(ts_bm);
        const val_bm = try gpa.alloc(u8, bm_len);
        defer gpa.free(val_bm);
        @memset(ts_bm, 0xFF);
        @memset(val_bm, 0xFF);
        @memset(ts_buf, 123_456_789);
        @memset(val_buf, 987_654_321);

        var ts_nulls: i64 = 0;
        var val_nulls: i64 = 0;
        for (offset..total) |i| {
            const byte_idx = i >> 3;
            const bit: u8 = @as(u8, 1) << @intCast(i & 7);

            const ts_is_null = ts_nullable and (random.int(u8) % 5 == 0);
            const val_is_null = val_nullable and (random.int(u8) % 4 == 0);

            if (ts_is_null) {
                ts_bm[byte_idx] &= ~bit;
                ts_nulls += 1;
                ts_buf[i] = -999_999;
            } else if (spec.ts_sorted) {
                const step: i64 = @intCast(random.int(u8) % 8);
                const big_jump: i64 = if (random.int(u8) % 16 == 0) 500 else 0;
                current_ts += step + big_jump;
                ts_buf[i] = current_ts;
            } else {
                const delta: i64 = @as(i64, random.int(u8) % 80) - 40;
                const big_jump: i64 = if (random.int(u8) % 16 == 0) 1500 else 0;
                current_ts += delta + big_jump;
                ts_buf[i] = current_ts;
            }

            if (val_is_null) {
                val_bm[byte_idx] &= ~bit;
                val_nulls += 1;
                val_buf[i] = std.math.maxInt(i64);
            } else {
                val_buf[i] = @as(i64, random.int(u8)) - 128;
            }

            if (!ts_is_null) {
                const b = bucketStart(ts_buf[i], spec.bucket_len);
                const gop = try expected.getOrPut(gpa, b);
                if (!gop.found_existing) gop.value_ptr.* = Accumulator.init();
                if (!val_is_null) gop.value_ptr.update(val_buf[i]);
            }
        }

        const ts_bufs = [_]?*const anyopaque{ if (ts_nullable) ts_bm.ptr else null, ts_buf.ptr };
        const val_bufs = [_]?*const anyopaque{
            if (val_nullable) val_bm.ptr else null,
            val_buf.ptr,
        };
        const ts_arr = makeArrow(len, offset, ts_nulls, &ts_bufs);
        const val_arr = makeArrow(len, offset, val_nulls, &val_bufs);
        try tiler.pushArrow(ts_nullable, val_nullable, &.{ &ts_arr, &val_arr }, &emitted, gpa);
    }
    try tiler.flush(&emitted, gpa);

    var actual: std.AutoHashMapUnmanaged(i64, Accumulator) = .empty;
    defer actual.deinit(gpa);
    for (emitted.items) |item| {
        const gop = try actual.getOrPut(gpa, item.bucket_start);
        if (!gop.found_existing) {
            gop.value_ptr.* = item.state;
        } else {
            gop.value_ptr.merge(&item.state);
        }
    }

    try std.testing.expectEqual(expected.count(), actual.count());
    var iter = expected.iterator();
    while (iter.next()) |entry| {
        const got = actual.get(entry.key_ptr.*) orelse return error.MissingBucket;
        try std.testing.expectEqual(entry.value_ptr.finalize(), got.finalize());
    }
}

test "TileSpec.maxOpenBuckets is exact with @divCeil" {
    try std.testing.expectEqual(
        @as(usize, 1),
        (TileSpec{ .bucket_len = 10, .allowed_lateness = 0 }).maxOpenBuckets(),
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        (TileSpec{ .bucket_len = 10, .allowed_lateness = 5 }).maxOpenBuckets(),
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        (TileSpec{ .bucket_len = 10, .allowed_lateness = 10 }).maxOpenBuckets(),
    );
    try std.testing.expectEqual(
        @as(usize, 3),
        (TileSpec{ .bucket_len = 10, .allowed_lateness = 11 }).maxOpenBuckets(),
    );
    try std.testing.expectEqual(
        @as(usize, 71),
        (TileSpec{ .bucket_len = 10, .allowed_lateness = 700 }).maxOpenBuckets(),
    );
}

test "Tile buffers out-of-order rows within allowed_lateness into one tile" {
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

    const ts1 = [_]i64{ 14, 2, 7 };
    const val1 = [_]i64{ 50, 10, 20 };
    const ts1_bufs = [_]?*const anyopaque{ null, &ts1 };
    const val1_bufs = [_]?*const anyopaque{ null, &val1 };
    const ts1_arr = makeArrow(ts1.len, 0, 0, &ts1_bufs);
    const val1_arr = makeArrow(val1.len, 0, 0, &val1_bufs);
    try tiler.pushArrow(false, false, &.{ &ts1_arr, &val1_arr }, &emitted, gpa);
    try std.testing.expectEqual(@as(usize, 0), emitted.items.len);

    // Jump far ahead; bucket 9990 ([9990, 10000)) stays open under watermark 9999.
    const ts2 = [_]i64{ 10_004, 9_992, 9_997 };
    const val2 = [_]i64{ 100, 3, 4 };
    const ts2_bufs = [_]?*const anyopaque{ null, &ts2 };
    const val2_bufs = [_]?*const anyopaque{ null, &val2 };
    const ts2_arr = makeArrow(ts2.len, 0, 0, &ts2_bufs);
    const val2_arr = makeArrow(val2.len, 0, 0, &val2_bufs);
    try tiler.pushArrow(false, false, &.{ &ts2_arr, &val2_arr }, &emitted, gpa);
    try tiler.flush(&emitted, gpa);

    try std.testing.expectEqual(@as(usize, 4), emitted.items.len);
    try std.testing.expectEqual(@as(i64, 0), emitted.items[0].bucket_start);
    try std.testing.expectEqual(@as(i64, 30), emitted.items[0].state.finalize().sum);
    try std.testing.expectEqual(@as(u64, 2), emitted.items[0].state.finalize().count);
    try std.testing.expectEqual(@as(i64, 10), emitted.items[1].bucket_start);
    try std.testing.expectEqual(@as(i64, 50), emitted.items[1].state.finalize().sum);
    try std.testing.expectEqual(@as(i64, 9_990), emitted.items[2].bucket_start);
    try std.testing.expectEqual(@as(i64, 7), emitted.items[2].state.finalize().sum);
    try std.testing.expectEqual(@as(i64, 10_000), emitted.items[3].bucket_start);
    try std.testing.expectEqual(@as(i64, 100), emitted.items[3].state.finalize().sum);
}

test "Tile does not advance max_seen_ts when allocation fails" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count });
    const HeapTile = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 700,
        .ts_sorted = true,
    });

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var tiler = HeapTile.init();
    defer tiler.deinit(gpa);
    var emitted: std.ArrayList(HeapTile.EmittedTile) = .empty;
    defer emitted.deinit(gpa);

    const ts = [_]i64{ 100, 200 };
    const val = [_]i64{ 1, 2 };
    const ts_bufs = [_]?*const anyopaque{ null, &ts };
    const val_bufs = [_]?*const anyopaque{ null, &val };
    const ts_arr = makeArrow(ts.len, 0, 0, &ts_bufs);
    const val_arr = makeArrow(val.len, 0, 0, &val_bufs);

    const initial_max = tiler.store.max_seen_ts;
    try std.testing.expectError(
        error.OutOfMemory,
        tiler.pushArrow(false, false, &.{ &ts_arr, &val_arr }, &emitted, failing.allocator()),
    );
    try std.testing.expectEqual(initial_max, tiler.store.max_seen_ts);
    try std.testing.expect(!tiler.store.initialized);
}

test "Tile property oracle matches row-by-row bucket map across modes" {
    const graph = @import("graph.zig");
    const gpa = std.testing.allocator;
    const Ts = graph.Col(i64, 0);
    const Val = graph.Col(i64, 1);
    const Stats = graph.Agg(Val, &.{ .sum, .count, .min, .max });

    const SortedZero = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 0,
        .ts_sorted = true,
    });
    const SortedWindow = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 25,
        .ts_sorted = true,
    });
    const UnsortedZero = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 0,
    });
    const UnsortedWindow = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 15,
    });
    const HeapRing = Tile(Stats, Ts, .{
        .bucket_len = 10,
        .allowed_lateness = 700,
    });

    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    for (0..32) |_| {
        try runTileOracle(SortedZero, false, false, random, gpa);
        try runTileOracle(SortedZero, true, true, random, gpa);
        try runTileOracle(SortedWindow, false, true, random, gpa);
        try runTileOracle(UnsortedZero, true, true, random, gpa);
        try runTileOracle(UnsortedWindow, true, true, random, gpa);
        try runTileOracle(HeapRing, true, true, random, gpa);
    }
}

test "Tile handles empty, all-null timestamps, and min-aligned negative boundary" {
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
    const empty_arr = makeArrow(0, 0, 0, &empty_bufs);
    try tiler.pushArrow(true, true, &.{ &empty_arr, &empty_arr }, &emitted, gpa);

    const min_aligned: i64 = @intCast(minAlignedTimestamp(10));
    const ts = [_]i64{ min_aligned, min_aligned + 1, std.math.maxInt(i64) };
    const val = [_]i64{ 3, 4, 5 };
    const ts_bufs = [_]?*const anyopaque{ null, &ts };
    const val_bufs = [_]?*const anyopaque{ null, &val };
    const ts_arr = makeArrow(ts.len, 0, 0, &ts_bufs);
    const val_arr = makeArrow(val.len, 0, 0, &val_bufs);
    try tiler.pushArrow(false, false, &.{ &ts_arr, &val_arr }, &emitted, gpa);
    try tiler.flush(&emitted, gpa);

    try std.testing.expectEqual(@as(usize, 2), emitted.items.len);
    try std.testing.expectEqual(min_aligned, emitted.items[0].bucket_start);
    try std.testing.expectEqual(@as(i64, 7), emitted.items[0].state.finalize().sum);
    try std.testing.expectEqual(
        bucketStart(std.math.maxInt(i64), 10),
        emitted.items[1].bucket_start,
    );
    try std.testing.expectEqual(@as(i64, 5), emitted.items[1].state.finalize().sum);

    const all_null_bm = [_]u8{0x00};
    const null_ts_bufs = [_]?*const anyopaque{ &all_null_bm, &ts };
    const null_ts_arr = makeArrow(ts.len, 0, 3, &null_ts_bufs);
    try tiler.pushArrow(true, false, &.{ &null_ts_arr, &val_arr }, &emitted, gpa);
    try tiler.flush(&emitted, gpa);
    try std.testing.expectEqual(@as(usize, 2), emitted.items.len);
}
