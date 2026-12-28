pub const std = @import("std.zig");
pub const types = @import("types.zig");
pub const simple = @import("combinators/simple.zig");

pub const Sum = simple.Sum;
pub const Average = simple.Average;
pub const assertCombinator = types.assertCombinator;

test {
    std.testing.refAllDecls(@This());
}
