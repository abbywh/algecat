const std = @import("std");

pub const op = @import("op.zig");
pub const Op = op.Op;

test {
    std.testing.refAllDecls(@This());
}
