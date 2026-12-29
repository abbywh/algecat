const assert = @import("std").debug.assert;

const ArrowArray = @import("../arrow.zig").ArrowArray;
const defaults = @import("../combinators/defaults.zig");

pub fn countArrow(comptime nullable: bool, array: *const ArrowArray) u64 {
    assert(array.length >= 0);
    if (!nullable) assert(array.null_count == 0);

    const len: usize = @intCast(array.length);

    if (!nullable or array.null_count == 0) {
        return len;
    }

    if (array.null_count > 0) {
        const nulls: usize = @intCast(array.null_count);
        assert(nulls <= len);
        return len - nulls;
    }

    const bitmap = defaults.validityFromArrow(array) orelse return len;
    return bitmap.countValid(len);
}
