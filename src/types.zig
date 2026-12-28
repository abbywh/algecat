pub fn assertNumeric(comptime T: type) void {
    switch (T) {
        i8,
        i16,
        i32,
        i64,
        u8,
        u16,
        u32,
        u64,
        f32,
        f64,
        => {},
        else => @compileError("expected a supported numeric type, got " ++ @typeName(T)),
    }
}

pub fn toF64(comptime T: type, value: T) f64 {
    assertNumeric(T);
    return switch (@typeInfo(T)) {
        .float => @floatCast(value),
        .int => @floatFromInt(value),
        else => unreachable,
    };
}
