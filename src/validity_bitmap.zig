//! Arrow does not work with null, so we must bitmap to check what is valid
pub const ValidityBitmap = struct {
    bytes: [*]const u8,
    offset: usize = 0,

    pub fn isValid(self: ValidityBitmap, index: usize) bool {
        const bit_index = self.offset + index;
        const byte = self.bytes[bit_index >> 3];
        const shift: u3 = @intCast(bit_index & 7);
        return ((byte >> shift) & 1) == 1;
    }
};
