const std = @import("std");

pub const op = @import("op.zig");
pub const Op = op.Op;
pub const arrow = @import("arrow.zig");
pub const reduce = @import("reduce.zig");

test {
    std.testing.refAllDecls(@This());
}
