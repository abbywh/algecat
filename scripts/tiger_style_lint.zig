//! Zero-dependency TigerStyle lint checker for Zig source files.
//!
//! Enforces mechanical TigerStyle rules across `src/` and `scripts/`:
//! - `line-length`: Hard 100-column limit per line.
//! - `no-tabs`: Spaces only (4-space indentation via `zig fmt`).
//! - `trailing-whitespace`: No trailing spaces or tabs.
//! - `no-empty-catch`: Disallow empty `catch {}` blocks.
//! - `no-empty-catch-discard`: Disallow empty `catch |_| {}` blocks.
//! - `no-catch-unreachable`: Disallow `catch unreachable`.
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const zig = std.zig;

const line_length_max: usize = 100;
const file_size_bytes_max: usize = 4 * 1024 * 1024;
const files_scanned_max: u32 = 4096;
const tokens_scanned_max: u32 = 1_000_000;

const scan_roots: []const []const u8 = &.{ "src", "scripts" };

comptime {
    assert(line_length_max == 100);
    assert(file_size_bytes_max > 0);
    assert(files_scanned_max > 0);
    assert(tokens_scanned_max > 0);
}

const Rule = enum {
    line_length,
    no_tabs,
    trailing_whitespace,
    no_empty_catch,
    no_empty_catch_discard,
    no_catch_unreachable,

    fn name(self: Rule) []const u8 {
        return switch (self) {
            .line_length => "line-length",
            .no_tabs => "no-tabs",
            .trailing_whitespace => "trailing-whitespace",
            .no_empty_catch => "no-empty-catch",
            .no_empty_catch_discard => "no-empty-catch-discard",
            .no_catch_unreachable => "no-catch-unreachable",
        };
    }
};

const Violation = struct {
    rule: Rule,
    line_number: u32,
    column_number: u32,
    message: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var violations_total: u64 = 0;
    var files_scanned: u32 = 0;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    for (scan_roots) |root_path| {
        const root_result = scanRoot(io, gpa, root_path, stderr, &files_scanned);
        violations_total += try root_result;
    }

    if (violations_total > 0) {
        try stderr.print(
            "tiger-style-lint: found {d} violation(s) across {d} file(s).\n",
            .{ violations_total, files_scanned },
        );
        try stderr.flush();
        std.process.exit(1);
    }

    try stderr.print("tiger-style-lint: ok ({d} file(s) checked).\n", .{files_scanned});
    try stderr.flush();
}

fn scanRoot(
    io: Io,
    gpa: mem.Allocator,
    root_path: []const u8,
    stderr: *Io.Writer,
    files_scanned: *u32,
) !u64 {
    assert(root_path.len > 0);

    var dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) {
            return 0;
        }
        return err;
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var violations_total: u64 = 0;

    for (0..files_scanned_max) |_| {
        const maybe_entry = try walker.next(io);
        const entry = maybe_entry orelse break;
        if (entry.kind != .file) {
            continue;
        }
        if (!mem.endsWith(u8, entry.path, ".zig")) {
            continue;
        }

        files_scanned.* += 1;
        assert(files_scanned.* <= files_scanned_max);

        const source_z = try dir.readFileAllocOptions(
            io,
            entry.path,
            gpa,
            .limited(file_size_bytes_max),
            .of(u8),
            0,
        );
        defer gpa.free(source_z);

        var violations: std.ArrayList(Violation) = .empty;
        defer violations.deinit(gpa);

        try lintSource(gpa, source_z, &violations);

        for (violations.items) |violation| {
            try stderr.print(
                "{s}/{s}:{d}:{d}: [{s}] {s}\n",
                .{
                    root_path,
                    entry.path,
                    violation.line_number,
                    violation.column_number,
                    violation.rule.name(),
                    violation.message,
                },
            );
        }
        violations_total += violations.items.len;
    }

    return violations_total;
}

fn lintSource(
    gpa: mem.Allocator,
    source: [:0]const u8,
    violations: *std.ArrayList(Violation),
) !void {
    try checkLines(gpa, source, violations);
    try checkTokens(gpa, source, violations);
}

fn checkLines(
    gpa: mem.Allocator,
    source: []const u8,
    violations: *std.ArrayList(Violation),
) !void {
    var line_number: u32 = 1;
    var start_index: usize = 0;

    while (start_index <= source.len) {
        const newline_offset = mem.indexOfScalarPos(u8, source, start_index, '\n');
        const end_index = newline_offset orelse source.len;
        const raw_line = source[start_index..end_index];
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;

        if (line.len > line_length_max) {
            try violations.append(gpa, .{
                .rule = .line_length,
                .line_number = line_number,
                .column_number = @intCast(line_length_max + 1),
                .message = "line exceeds 100 columns",
            });
        }

        if (mem.indexOfScalar(u8, line, '\t')) |tab_index| {
            try violations.append(gpa, .{
                .rule = .no_tabs,
                .line_number = line_number,
                .column_number = @intCast(tab_index + 1),
                .message = "tab character found; use 4 spaces",
            });
        }

        if (line.len > 0) {
            const last_byte = line[line.len - 1];
            if (last_byte == ' ' or last_byte == '\t') {
                try violations.append(gpa, .{
                    .rule = .trailing_whitespace,
                    .line_number = line_number,
                    .column_number = @intCast(line.len),
                    .message = "trailing whitespace",
                });
            }
        }

        if (newline_offset == null) {
            break;
        }
        start_index = end_index + 1;
        line_number += 1;
    }
}

fn checkTokens(
    gpa: mem.Allocator,
    source: [:0]const u8,
    violations: *std.ArrayList(Violation),
) !void {
    var tokenizer = zig.Tokenizer.init(source);
    var tokens: std.ArrayList(zig.Token) = .empty;
    defer tokens.deinit(gpa);

    for (0..tokens_scanned_max) |_| {
        const token = tokenizer.next();
        try tokens.append(gpa, token);
        if (token.tag == .eof) {
            break;
        }
    }

    const items = tokens.items;
    for (items, 0..) |token, index| {
        if (token.tag != .keyword_catch) {
            continue;
        }

        const next_1 = if (index + 1 < items.len) items[index + 1] else continue;
        if (next_1.tag == .keyword_unreachable) {
            const loc = lineColumn(source, token.loc.start);
            try violations.append(gpa, .{
                .rule = .no_catch_unreachable,
                .line_number = loc.line,
                .column_number = loc.column,
                .message = "avoid `catch unreachable`; handle the error explicitly",
            });
            continue;
        }

        if (next_1.tag == .l_brace) {
            const next_2 = if (index + 2 < items.len) items[index + 2] else continue;
            if (next_2.tag == .r_brace) {
                const loc = lineColumn(source, token.loc.start);
                try violations.append(gpa, .{
                    .rule = .no_empty_catch,
                    .line_number = loc.line,
                    .column_number = loc.column,
                    .message = "empty `catch {}` block swallows errors",
                });
            }
            continue;
        }

        // Match `catch |_| {}` which silently discards the captured error.
        if (next_1.tag == .pipe) {
            const next_2 = if (index + 2 < items.len) items[index + 2] else continue;
            const next_3 = if (index + 3 < items.len) items[index + 3] else continue;
            const next_4 = if (index + 4 < items.len) items[index + 4] else continue;
            const next_5 = if (index + 5 < items.len) items[index + 5] else continue;

            const is_discard = next_2.tag == .identifier and
                mem.eql(u8, tokenSlice(source, next_2), "_");
            if (is_discard and
                next_3.tag == .pipe and
                next_4.tag == .l_brace and
                next_5.tag == .r_brace)
            {
                const loc = lineColumn(source, token.loc.start);
                try violations.append(gpa, .{
                    .rule = .no_empty_catch_discard,
                    .line_number = loc.line,
                    .column_number = loc.column,
                    .message = "empty `catch |_| {}` block silently discards errors",
                });
            }
        }
    }
}

fn tokenSlice(source: [:0]const u8, token: zig.Token) []const u8 {
    return source[token.loc.start..token.loc.end];
}

const LineColumn = struct {
    line: u32,
    column: u32,
};

fn lineColumn(source: []const u8, byte_offset: usize) LineColumn {
    assert(byte_offset <= source.len);

    var line: u32 = 1;
    var column: u32 = 1;
    for (source[0..byte_offset]) |byte| {
        if (byte == '\n') {
            line += 1;
            column = 1;
        } else {
            column += 1;
        }
    }
    return .{ .line = line, .column = column };
}

test "flags line over 100 columns" {
    const gpa = std.testing.allocator;
    const long_line: [101]u8 = @splat('a');
    const source = try gpa.printSentinel("const x = \"{s}\";\n", .{&long_line}, 0);
    defer gpa.free(source);

    var violations: std.ArrayList(Violation) = .empty;
    defer violations.deinit(gpa);

    try lintSource(gpa, source, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqual(Rule.line_length, violations.items[0].rule);
}

test "flags catch violations in code but ignores comments and strings" {
    const gpa = std.testing.allocator;
    const source: [:0]const u8 =
        \\// catch {} catch unreachable catch |_| {}
        \\const text = "catch {} catch unreachable";
        \\pub fn example() void {
        \\    foo() catch {};
        \\    bar() catch unreachable;
        \\    baz() catch |_| {};
        \\}
        \\
    ;

    var violations: std.ArrayList(Violation) = .empty;
    defer violations.deinit(gpa);

    try lintSource(gpa, source, &violations);
    try std.testing.expectEqual(@as(usize, 3), violations.items.len);
    try std.testing.expectEqual(Rule.no_empty_catch, violations.items[0].rule);
    try std.testing.expectEqual(Rule.no_catch_unreachable, violations.items[1].rule);
    try std.testing.expectEqual(Rule.no_empty_catch_discard, violations.items[2].rule);
}

test "flags tabs and trailing whitespace" {
    const gpa = std.testing.allocator;
    const source: [:0]const u8 = "\tconst a = 1; \n";

    var violations: std.ArrayList(Violation) = .empty;
    defer violations.deinit(gpa);

    try lintSource(gpa, source, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations.items.len);
    try std.testing.expectEqual(Rule.no_tabs, violations.items[0].rule);
    try std.testing.expectEqual(Rule.trailing_whitespace, violations.items[1].rule);
}
