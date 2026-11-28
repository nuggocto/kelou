const std = @import("std");

pub const max_title_bytes: usize = 256;

pub const TitleError = error{
    Empty,
    TooLong,
    InvalidUtf8,
    ControlChar,
};

/// Validates a task title and returns the outer-trimmed slice:
/// valid UTF-8, 1 to 256 bytes after trimming outer whitespace, with no ASCII
/// control bytes (< 0x20, 0x7f) or Unicode line/paragraph separators.
pub fn validateTitle(raw: []const u8) TitleError![]const u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.Empty;

    if (!std.unicode.utf8ValidateSlice(trimmed)) return error.InvalidUtf8;
    if (trimmed.len > max_title_bytes) return error.TooLong;

    var iter = std.unicode.Utf8View.initUnchecked(trimmed).iterator();
    while (iter.nextCodepoint()) |cp| {
        if (isDisallowedCodepoint(cp)) return error.ControlChar;
    }

    return trimmed;
}

fn isDisallowedCodepoint(cp: u21) bool {
    return cp < 0x20 or cp == 0x7f or cp == 0x2028 or cp == 0x2029;
}

test "validateTitle covers bounds, whitespace, UTF-8, and control characters" {
    const exact_256: [max_title_bytes]u8 = @splat('a');
    const too_long_257: [max_title_bytes + 1]u8 = @splat('a');
    const padded_256 = "  " ++ exact_256 ++ "  ";
    // 85 * 3-byte CJK character = 255 bytes, plus 1 or 2 ASCII bytes.
    var multibyte_buf: [max_title_bytes + 1]u8 = undefined;
    for (0..85) |i| {
        @memcpy(multibyte_buf[i * 3 ..][0..3], "刻");
    }
    multibyte_buf[255] = 'a';
    multibyte_buf[256] = 'b';
    const multibyte_256 = multibyte_buf[0..256];
    const multibyte_257 = multibyte_buf[0..257];

    const Case = struct {
        label: []const u8,
        input: []const u8,
        expected: TitleError![]const u8,
    };

    const cases = [_]Case{
        .{ .label = "empty", .input = "", .expected = error.Empty },
        .{ .label = "spaces only", .input = "   ", .expected = error.Empty },
        .{ .label = "whitespace only", .input = " \t\r\n ", .expected = error.Empty },
        .{ .label = "exact 256 bytes", .input = &exact_256, .expected = &exact_256 },
        .{ .label = "padded 256 bytes", .input = padded_256, .expected = &exact_256 },
        .{ .label = "257 bytes", .input = &too_long_257, .expected = error.TooLong },
        .{ .label = "invalid utf-8", .input = "bad\xffutf8", .expected = error.InvalidUtf8 },
        .{ .label = "tab inside", .input = "a\tb", .expected = error.ControlChar },
        .{ .label = "newline inside", .input = "a\nb", .expected = error.ControlChar },
        .{ .label = "DEL byte", .input = "a\x7fb", .expected = error.ControlChar },
        .{ .label = "U+2028 separator", .input = "a\u{2028}b", .expected = error.ControlChar },
        .{ .label = "U+2029 separator", .input = "a\u{2029}b", .expected = error.ControlChar },
        .{ .label = "multibyte 256 bytes", .input = multibyte_256, .expected = multibyte_256 },
        .{ .label = "multibyte 257 bytes", .input = multibyte_257, .expected = error.TooLong },
        .{
            .label = "inner spaces kept",
            .input = "  Fix   keyboard navigation  ",
            .expected = "Fix   keyboard navigation",
        },
    };

    for (cases) |case| {
        if (case.expected) |want| {
            const got = try validateTitle(case.input);
            try std.testing.expectEqualStrings(want, got);
        } else |want_err| {
            try std.testing.expectError(want_err, validateTitle(case.input));
        }
    }
}
