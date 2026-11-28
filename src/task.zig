const std = @import("std");

pub const max_title_bytes: usize = 256;
pub const max_note_bytes: usize = 4096;

pub const TextError = error{
    Empty,
    TooLong,
    InvalidUtf8,
    ControlChar,
};

pub const TitleError = TextError;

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
        if (isDisallowedTitleCodepoint(cp)) return error.ControlChar;
    }

    return trimmed;
}

/// Validates a note body: valid UTF-8, 1 to 4096 bytes, not whitespace-only.
/// Newlines (`\n`) and tabs (`\t`) are allowed; other ASCII control bytes are rejected.
pub fn validateNoteBody(raw: []const u8) TextError![]const u8 {
    if (raw.len == 0) return error.Empty;
    if (std.mem.trim(u8, raw, &std.ascii.whitespace).len == 0) return error.Empty;

    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    if (raw.len > max_note_bytes) return error.TooLong;

    for (raw) |b| {
        if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) {
            return error.ControlChar;
        }
    }

    return raw;
}

fn isDisallowedTitleCodepoint(cp: u21) bool {
    return cp < 0x20 or cp == 0x7f or cp == 0x2028 or cp == 0x2029;
}

test "validateTitle covers bounds, whitespace, UTF-8, and control characters" {
    const exact_256: [max_title_bytes]u8 = @splat('a');
    const too_long_257: [max_title_bytes + 1]u8 = @splat('a');
    const padded_256 = "  " ++ exact_256 ++ "  ";
    var multibyte_buf: [max_title_bytes + 1]u8 = undefined;
    for (0..85) |i| @memcpy(multibyte_buf[i * 3 ..][0..3], "刻");
    multibyte_buf[255] = 'a';
    multibyte_buf[256] = 'b';

    const Case = struct { []const u8, TitleError![]const u8 };
    const cases = [_]Case{
        .{ "", error.Empty },
        .{ "   ", error.Empty },
        .{ " \t\r\n ", error.Empty },
        .{ &exact_256, &exact_256 },
        .{ padded_256, &exact_256 },
        .{ &too_long_257, error.TooLong },
        .{ "bad\xffutf8", error.InvalidUtf8 },
        .{ "a\tb", error.ControlChar },
        .{ "a\nb", error.ControlChar },
        .{ "a\x7fb", error.ControlChar },
        .{ "a\u{2028}b", error.ControlChar },
        .{ "a\u{2029}b", error.ControlChar },
        .{ multibyte_buf[0..256], multibyte_buf[0..256] },
        .{ multibyte_buf[0..257], error.TooLong },
        .{ "  Fix   keyboard navigation  ", "Fix   keyboard navigation" },
    };

    for (cases) |c| {
        if (c[1]) |want| {
            try std.testing.expectEqualStrings(want, try validateTitle(c[0]));
        } else |want_err| {
            try std.testing.expectError(want_err, validateTitle(c[0]));
        }
    }
}

test "validateNoteBody covers bounds, newlines, tabs, UTF-8, and control bytes" {
    const exact_4096: [max_note_bytes]u8 = @splat('n');
    const too_long_4097: [max_note_bytes + 1]u8 = @splat('n');

    const Case = struct { []const u8, TextError![]const u8 };
    const cases = [_]Case{
        .{ "", error.Empty },
        .{ "  \t\n ", error.Empty },
        .{ "line 1\n\tline 2\n", "line 1\n\tline 2\n" },
        .{ &exact_4096, &exact_4096 },
        .{ &too_long_4097, error.TooLong },
        .{ "bad\xffutf8", error.InvalidUtf8 },
        .{ "has\x00nul", error.ControlChar },
        .{ "has\rcr", error.ControlChar },
        .{ "has\x1besc", error.ControlChar },
        .{ "has\x7fdel", error.ControlChar },
    };

    for (cases) |c| {
        if (c[1]) |want| {
            try std.testing.expectEqualStrings(want, try validateNoteBody(c[0]));
        } else |want_err| {
            try std.testing.expectError(want_err, validateNoteBody(c[0]));
        }
    }
}
