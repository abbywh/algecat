//! Arrow C Data Interface ABI definitions.
//! Spec: https://arrow.apache.org/docs/format/CDataInterface.html
const std = @import("std");
const assert = std.debug.assert;

/// Arrow schema flag indicating that the array may contain null values.
/// Spec: https://arrow.apache.org/docs/format/CDataInterface.html#the-arrowschema-structure
pub const ARROW_FLAG_NULLABLE: i64 = 1 << 1;

/// Arrow C Data Interface schema descriptor.
/// https://arrow.apache.org/docs/format/CDataInterface.html#the-arrowschema-structure
pub const ArrowSchema = extern struct {
    /// Null-terminated format string describing the data type.
    format: ?[*:0]const u8,
    /// Optional null-terminated field name.
    name: ?[*:0]const u8,
    /// Optional key-value metadata encoded per the Arrow C Data Interface spec.
    metadata: ?[*]const u8,
    /// Bitfield of `ARROW_FLAG_*` flags (e.g. dictionary-ordered, nullable, map keys sorted).
    flags: i64,
    /// Number of child schemas.
    n_children: i64,
    /// Pointer to array of child schema pointers, length `n_children`.
    children: ?[*]?*ArrowSchema,
    /// Optional dictionary schema for dictionary-encoded arrays.
    dictionary: ?*ArrowSchema,
    /// Producer release callback. Set to `null` after releasing to mark as released.
    release: ?*const fn (*ArrowSchema) callconv(.c) void,
    /// Opaque producer-owned state used by `release`.
    private_data: ?*anyopaque,

    pub fn isNullable(self: *const ArrowSchema) bool {
        return (self.flags & ARROW_FLAG_NULLABLE) != 0;
    }
};

/// Arrow C Data Interface array descriptor.
/// https://arrow.apache.org/docs/format/CDataInterface.html#the-arrowarray-structure
pub const ArrowArray = extern struct {
    /// Logical element count.
    length: i64,
    /// Number of null elements, or `-1` if unknown.
    null_count: i64,
    /// Logical element offset into buffers.
    offset: i64,
    /// Number of buffers in `buffers`.
    n_buffers: i64,
    /// Number of child arrays.
    n_children: i64,
    /// Pointer to array of buffer pointers, length `n_buffers`.
    /// Columnar layout (unlike row-wise Spark `UnsafeRow`):
    /// - Fixed-width: `[0]` optional validity bitmap, `[1]` contiguous values.
    /// - Variable-width (UTF-8): `[0]` optional validity bitmap, `[1]` `i32` offsets, `[2]` bytes.
    buffers: ?[*]const ?*const anyopaque,
    /// Pointer to array of child array pointers, length `n_children`.
    children: ?[*]?*ArrowArray,
    /// Optional dictionary values array for dictionary-encoded arrays.
    dictionary: ?*ArrowArray,
    /// Producer release callback. Set to `null` after releasing to mark as released.
    release: ?*const fn (*ArrowArray) callconv(.c) void,
    /// Opaque producer-owned state used by `release`.
    private_data: ?*anyopaque,

    /// Zero-copy non-owning view of logical rows `[start, start + len)`.
    pub fn slice(self: *const ArrowArray, start: usize, len: usize) ArrowArray {
        assert(self.length >= 0);
        assert(self.offset >= 0);
        const parent_len: usize = @intCast(self.length);
        assert(start <= parent_len);
        assert(len <= parent_len - start);

        var view = self.*;
        view.offset = self.offset + @as(i64, @intCast(start));
        view.length = @intCast(len);
        // A parent's positive null_count does not apply to a sub-slice.
        view.null_count = if (len == 0 or self.null_count == 0) 0 else -1;
        view.release = null;
        view.private_data = null;
        return view;
    }
};

fn noopRelease(_: *ArrowArray) callconv(.c) void {}

test "ArrowArray.slice adjusts offset, resets null_count, and clears ownership" {
    const values = [_]i64{ 10, 20, 30, 40, 50, 60 };
    const bitmap = [_]u8{0b0010_1101};
    const buffers = [_]?*const anyopaque{ &bitmap, &values };
    var sentinel: u8 = 0;

    const parent: ArrowArray = .{
        .length = 4,
        .null_count = 1,
        .offset = 2,
        .n_buffers = 2,
        .n_children = 0,
        .buffers = &buffers,
        .children = null,
        .dictionary = null,
        .release = noopRelease,
        .private_data = &sentinel,
    };

    const sub = parent.slice(1, 2);
    try std.testing.expectEqual(@as(i64, 3), sub.offset);
    try std.testing.expectEqual(@as(i64, 2), sub.length);
    try std.testing.expectEqual(@as(i64, -1), sub.null_count);
    try std.testing.expectEqual(@as(?*const fn (*ArrowArray) callconv(.c) void, null), sub.release);
    try std.testing.expectEqual(@as(?*anyopaque, null), sub.private_data);
    try std.testing.expectEqual(parent.buffers, sub.buffers);

    const empty = parent.slice(4, 0);
    try std.testing.expectEqual(@as(i64, 6), empty.offset);
    try std.testing.expectEqual(@as(i64, 0), empty.length);
    try std.testing.expectEqual(@as(i64, 0), empty.null_count);

    var non_null = parent;
    non_null.null_count = 0;
    const non_null_sub = non_null.slice(1, 2);
    try std.testing.expectEqual(@as(i64, 0), non_null_sub.null_count);
}
