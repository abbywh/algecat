//! Arrow C Data Interface ABI definitions.
//! Spec: https://arrow.apache.org/docs/format/CDataInterface.html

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
};
