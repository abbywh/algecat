//! Arrow does not work with null, so we must bitmap to check what is valid
const std = @import("std");
const assert = std.debug.assert;

const popcount_vec_width: usize = 16;
const PopcountVec = @Vector(popcount_vec_width, u8);
// Each byte holds at most 8 set bits, so 31 vectors fit safely in a u8 lane (31 * 8 = 248).
const popcount_block_iters_max: usize = 31;

comptime {
    assert(popcount_vec_width == 16);
    assert(popcount_block_iters_max * 8 <= std.math.maxInt(u8));
}

pub const ValidityBitmap = struct {
    bytes: [*]const u8,
    offset: usize = 0,

    pub fn isValid(self: ValidityBitmap, index: usize) bool {
        const bit_index = self.offset + index;
        const byte = self.bytes[bit_index >> 3];
        const shift: u3 = @intCast(bit_index & 7);
        return ((byte >> shift) & 1) == 1;
    }

    pub fn countValid(self: ValidityBitmap, len: usize) u64 {
        return countSetBits(self.bytes, self.offset, len);
    }
};

fn countSetBits(bytes: [*]const u8, bit_offset: usize, bit_len: usize) u64 {
    if (bit_len == 0) return 0;

    // 1. seek to the first byte by packing the bit offset into u8
    var ptr = bytes + (bit_offset >> 3);
    var remaining = bit_len;
    var total: u64 = 0;

    // mod 8 to get the head bits after offsetting
    // from the partial block
    const head_bit_offset: u3 = @intCast(bit_offset & 7);
    if (head_bit_offset != 0) {
        const head_bits_available: usize = 8 - @as(usize, head_bit_offset);
        const take = @min(remaining, head_bits_available);
        assert(take >= 1);
        assert(take <= 7);

        const shifted = ptr[0] >> head_bit_offset;
        const mask: u8 = (@as(u8, 1) << @intCast(take)) - 1;
        total += @popCount(shifted & mask);
        ptr += 1;
        remaining -= take;
        if (remaining == 0) return total;
    }

    // break into chunks to vectorized count
    var full_bytes = remaining >> 3;
    const tail_bits: u3 = @intCast(remaining & 7);

    const vec_chunks = full_bytes / popcount_vec_width;
    const full_blocks = vec_chunks / popcount_block_iters_max;
    for (0..full_blocks) |_| {
        total += sumPopcountBlock(ptr, popcount_block_iters_max);
        ptr += popcount_block_iters_max * popcount_vec_width;
    }

    const tail_vec_chunks = vec_chunks % popcount_block_iters_max;
    if (tail_vec_chunks > 0) {
        total += sumPopcountBlock(ptr, tail_vec_chunks);
        ptr += tail_vec_chunks * popcount_vec_width;
    }
    full_bytes -= vec_chunks * popcount_vec_width;

    const word_chunks = full_bytes / @sizeOf(u64);
    for (0..word_chunks) |_| {
        const word_ptr: *align(1) const u64 = @ptrCast(ptr);
        total += @popCount(word_ptr.*);
        ptr += @sizeOf(u64);
    }
    full_bytes -= word_chunks * @sizeOf(u64);

    for (0..full_bytes) |_| {
        total += @popCount(ptr[0]);
        ptr += 1;
    }

    if (tail_bits != 0) {
        const mask: u8 = (@as(u8, 1) << tail_bits) - 1;
        total += @popCount(ptr[0] & mask);
    }

    return total;
}

fn sumPopcountBlock(ptr: [*]const u8, chunk_count: usize) u64 {
    assert(chunk_count <= popcount_block_iters_max);

    var lane_sums: PopcountVec = @splat(0);
    var cursor = ptr;
    for (0..chunk_count) |_| {
        const chunk: *align(1) const [popcount_vec_width]u8 = @ptrCast(cursor);
        const bits: PopcountVec = chunk.*;
        // count the number of bits set in each lane
        lane_sums += @intCast(@popCount(bits));
        cursor += popcount_vec_width;
    }

    // 16 u8 lanes, for up to 31 iterations, fit in a u16.
    // 16 lanes * 31 iterations * 8 bits = 3968 max set bits (> u8 max 255, < u16 max 65535).
    const wide: @Vector(popcount_vec_width, u16) = @intCast(lane_sums);
    return @reduce(.Add, wide);
}

test "countValid matches isValid across offsets, vector blocks, and poisoned tails" {
    var bytes: [1088]u8 = undefined;
    var state: u64 = 0x9e3779b97f4a7c15;
    for (&bytes) |*byte| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        byte.* = @truncate(state);
    }

    const offsets = [_]usize{ 0, 1, 2, 3, 7, 8, 9, 15, 63, 64, 65 };
    const block_bits = popcount_block_iters_max * popcount_vec_width * 8;
    const lengths = [_]usize{
        0,   1,              2,          7,              8,    9,   15,  16,
        63,  64,             65,         127,            128,  129, 255, 256,
        257, block_bits - 1, block_bits, block_bits + 1, 8000,
    };

    for (offsets) |offset| {
        for (lengths) |len| {
            const bitmap: ValidityBitmap = .{ .bytes = &bytes, .offset = offset };
            var expected: u64 = 0;
            for (0..len) |index| {
                if (bitmap.isValid(index)) {
                    expected += 1;
                }
            }
            try std.testing.expectEqual(expected, bitmap.countValid(len));
        }
    }
}

test "countValid ignores poisoned bits outside slice bounds" {
    var all_ones: [16]u8 = @splat(0xFF);
    all_ones[1] = 0b0000_0000;
    const bitmap: ValidityBitmap = .{ .bytes = &all_ones, .offset = 8 };
    try std.testing.expectEqual(@as(u64, 0), bitmap.countValid(8));
    try std.testing.expectEqual(@as(u64, 0), bitmap.countValid(1));

    var single_byte: [1]u8 = .{0b1110_0111};
    const sub: ValidityBitmap = .{ .bytes = &single_byte, .offset = 3 };
    try std.testing.expectEqual(@as(u64, 0), sub.countValid(2));
}
