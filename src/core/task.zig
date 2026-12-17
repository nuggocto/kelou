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

/// Compares two titles case-insensitively without allocating.
/// Falls back to byte equality on invalid UTF-8 so a damaged database row cannot crash.
pub fn titlesEqualFold(a: []const u8, b: []const u8) bool {
    const view_a = std.unicode.Utf8View.init(a) catch return std.mem.eql(u8, a, b);
    const view_b = std.unicode.Utf8View.init(b) catch return std.mem.eql(u8, a, b);
    var it_a = view_a.iterator();
    var it_b = view_b.iterator();
    while (true) {
        const cp_a = it_a.nextCodepoint();
        const cp_b = it_b.nextCodepoint();
        if (cp_a == null and cp_b == null) return true;
        if (cp_a == null or cp_b == null) return false;
        if (foldCodepoint(cp_a.?) != foldCodepoint(cp_b.?)) return false;
    }
}

// Covers the common Latin, Greek, and Cyrillic one-to-one case folds without a
// full Unicode CaseFolding table.
fn foldCodepoint(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 0x20,
        0x00C0...0x00D6, 0x00D8...0x00DE => cp + 0x20,
        0x0100...0x012F, 0x0132...0x0137, 0x014A...0x0177 => cp | 1,
        0x0139...0x0148, 0x0179...0x017E => if (cp & 1 == 1) cp + 1 else cp,
        0x0178 => 0x00FF,
        0x017F => 's',
        0x0386 => 0x03AC,
        0x0388...0x038A => cp + 0x25,
        0x038C => 0x03CC,
        0x038E...0x038F => cp + 0x3F,
        0x0391...0x03A1, 0x03A3...0x03A9, 0x03AA...0x03AB => cp + 0x20,
        0x03C2 => 0x03C3,
        0x0400...0x040F => cp + 0x50,
        0x0410...0x042F => cp + 0x20,
        else => cp,
    };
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

test "titlesEqualFold folds ASCII, Latin, Greek, and Cyrillic while keeping accents distinct" {
    const equal_pairs = [_][2][]const u8{
        .{ "Écrire", "ÉCRIRE" },
        .{ "Écrire", "écrire" },
        .{ "Привет", "ПРИВЕТ" },
        .{ "Ёлка", "ёлка" },
        .{ "ΣΟΦΙΑ", "σοφια" },
        .{ "ΟΣ", "ος" },
        .{ "Άλφα", "άλφα" },
        .{ "ΈΉΊ", "έήί" },
        .{ "ΌΎΏ", "όύώ" },
        .{ "ΪΫ", "ϊϋ" },
        .{ "Łódź", "ŁÓDŹ" },
        .{ "ŸES", "ÿes" },
        .{ "ſ", "S" },
        .{ "abc", "ABC" },
        .{ "\xffabc", "\xffabc" },
    };
    for (equal_pairs) |pair| {
        try std.testing.expect(titlesEqualFold(pair[0], pair[1]));
        try std.testing.expect(titlesEqualFold(pair[1], pair[0]));
    }

    const unequal_pairs = [_][2][]const u8{
        .{ "e", "é" },
        .{ "Ά", "Α" },
        .{ "ß", "ss" },
        .{ "abc", "abcd" },
        .{ "×", "÷" },
        .{ "\xffa", "\xffA" },
    };
    for (unequal_pairs) |pair| {
        try std.testing.expect(!titlesEqualFold(pair[0], pair[1]));
        try std.testing.expect(!titlesEqualFold(pair[1], pair[0]));
    }
}
