const ArrowArray = @import("arrow.zig").ArrowArray;

// src/types.zig
pub const numeric_types = [_]type{
    i8,  i16, i32, i64,
    u8,  u16, u32, u64,
    f32, f64,
};

pub const legal_input_types = numeric_types ++ [_]type{
    bool,
    []const u8,
};

pub fn isNumeric(comptime T: type) bool {
    inline for (numeric_types) |Allowed| {
        if (T == Allowed) return true;
    }
    return false;
}

pub fn isInt(comptime T: type) bool {
    return @typeInfo(T) == .int;
}

pub fn assertNumeric(comptime T: type) void {
    if (comptime !isNumeric(T)) {
        @compileError("expected a supported numeric type, got " ++ @typeName(T));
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

pub fn assertCombinator(comptime C: type) void {
    if (!@hasDecl(C, "init") and !@hasDecl(C, "empty")) {
        @compileError(@typeName(C) ++ " must declare pub init or pub empty");
    }
    if (!@hasDecl(C, "update")) {
        @compileError(@typeName(C) ++ " must declare pub fn update(*Self, Input) void");
    }
    if (!@hasDecl(C, "bulkMerge")) {
        @compileError(@typeName(C) ++ " must declare pub fn bulkMerge(*Self, []const Input) void");
    }
    if (!@hasDecl(C, "updateFromArrow")) {
        @compileError(
            @typeName(C) ++
                " must declare pub fn updateFromArrow(*Self, comptime bool, " ++
                "*const ArrowArray) void",
        );
    }
    if (!@hasDecl(C, "merge")) {
        @compileError(@typeName(C) ++ " must declare pub fn merge(*Self, *const Self) void");
    }
    if (!@hasDecl(C, "finalize")) {
        @compileError(@typeName(C) ++ " must declare pub fn finalize(*const Self) Output");
    }

    const update_info = @typeInfo(@TypeOf(C.update));
    if (update_info != .@"fn" or update_info.@"fn".param_types.len != 2) {
        @compileError(@typeName(C) ++ ".update must take (*Self, Input)");
    }
    if (update_info.@"fn".param_types[0] != *C) {
        @compileError(@typeName(C) ++ ".update first parameter must be *Self");
    }
    if (update_info.@"fn".return_type != void) {
        @compileError(@typeName(C) ++ ".update must return void");
    }

    const input_type = update_info.@"fn".param_types[1] orelse {
        @compileError(@typeName(C) ++ ".update input parameter must have a concrete type");
    };
    const bulk_info = @typeInfo(@TypeOf(C.bulkMerge));
    if (bulk_info != .@"fn" or bulk_info.@"fn".param_types.len != 2) {
        @compileError(@typeName(C) ++ ".bulkMerge must take (*Self, []const Input)");
    }
    if (bulk_info.@"fn".param_types[0] != *C) {
        @compileError(@typeName(C) ++ ".bulkMerge first parameter must be *Self");
    }
    if (bulk_info.@"fn".param_types[1] != []const input_type) {
        @compileError(@typeName(C) ++ ".bulkMerge second parameter must be []const Input");
    }
    if (bulk_info.@"fn".return_type != void) {
        @compileError(@typeName(C) ++ ".bulkMerge must return void");
    }

    const arrow_info = @typeInfo(@TypeOf(C.updateFromArrow));
    if (arrow_info != .@"fn" or arrow_info.@"fn".param_types.len != 3) {
        @compileError(
            @typeName(C) ++
                ".updateFromArrow must take (*Self, comptime bool, *const ArrowArray)",
        );
    }
    if (arrow_info.@"fn".param_types[0] != *C or
        arrow_info.@"fn".param_types[1] != bool or
        arrow_info.@"fn".param_types[2] != *const ArrowArray)
    {
        @compileError(
            @typeName(C) ++
                ".updateFromArrow must take (*Self, comptime bool, *const ArrowArray)",
        );
    }
    if (arrow_info.@"fn".return_type != void) {
        @compileError(@typeName(C) ++ ".updateFromArrow must return void");
    }

    const merge_info = @typeInfo(@TypeOf(C.merge));
    if (merge_info != .@"fn" or merge_info.@"fn".param_types.len != 2) {
        @compileError(@typeName(C) ++ ".merge must take (*Self, *const Self)");
    }
    if (merge_info.@"fn".param_types[0] != *C or merge_info.@"fn".param_types[1] != *const C) {
        @compileError(@typeName(C) ++ ".merge must take (*Self, *const Self)");
    }
    if (merge_info.@"fn".return_type != void) {
        @compileError(@typeName(C) ++ ".merge must return void");
    }

    const finalize_info = @typeInfo(@TypeOf(C.finalize));
    if (finalize_info != .@"fn" or finalize_info.@"fn".param_types.len != 1) {
        @compileError(@typeName(C) ++ ".finalize must take (*const Self)");
    }
    if (finalize_info.@"fn".param_types[0] != *const C) {
        @compileError(@typeName(C) ++ ".finalize parameter must be *const Self");
    }
    if (finalize_info.@"fn".return_type == void) {
        @compileError(@typeName(C) ++ ".finalize must return a non-void value");
    }
}
