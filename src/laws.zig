const types = @import("types.zig");

pub fn expectMonoidLaws(comptime C: type, comptime T: type) void {
    comptime types.assertCombinator(C);

    _ = T; //TODO

}
