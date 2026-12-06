const std = @import("std");
const timer = @import("timer.zig");

pub const height: usize = 3;
pub const digit_width: usize = 3;
pub const colon_width: usize = 1;
pub const glyph_gap: usize = 1;

/// Widest formatted countdown is "3:00:00" (5 digits * 3 + 2 colons * 1 + 6 gaps).
pub const max_cols: usize = 5 * digit_width + 2 * colon_width + 6 * glyph_gap;
/// Every box-drawing glyph or bullet is at most 3 UTF-8 bytes per cell.
pub const max_row_bytes: usize = max_cols * 3;

const Glyph = [height][]const u8;

const digit_glyphs = [10]Glyph{
    .{ "┏━┓", "┃ ┃", "┗━┛" },
    .{ "  ╻", "  ┃", "  ╹" },
    .{ "╺━┓", "┏━┛", "┗━╸" },
    .{ "╺━┓", " ━┫", "╺━┛" },
    .{ "╻ ╻", "┗━┫", "  ╹" },
    .{ "┏━╸", "┗━┓", "╺━┛" },
    .{ "┏━╸", "┣━┓", "┗━┛" },
    .{ "╺━┓", "  ┃", "  ╹" },
    .{ "┏━┓", "┣━┫", "┗━┛" },
    .{ "┏━┓", "┗━┫", "╺━┛" },
};

const colon_glyph: Glyph = .{ " ", "•", "•" };

pub const Rendered = struct {
    row_bufs: [height][max_row_bytes]u8 = undefined,
    row_lens: [height]usize = .{ 0, 0, 0 },
    /// Visual column width (identical across all three rows).
    cols: u16 = 0,

    pub fn row(self: *const Rendered, index: usize) []const u8 {
        std.debug.assert(index < height);
        return self.row_bufs[index][0..self.row_lens[index]];
    }
};

/// Returns the visual column width of `text` rendered as big digits.
pub fn displayWidth(text: []const u8) u16 {
    std.debug.assert(text.len > 0 and text.len <= timer.max_formatted_len);
    var cols: usize = 0;
    for (text, 0..) |ch, i| {
        if (i > 0) cols += glyph_gap;
        cols += switch (ch) {
            '0'...'9' => digit_width,
            ':' => colon_width,
            else => unreachable,
        };
    }
    return @intCast(cols);
}

/// Renders a formatted countdown string (`MM:SS` or `H:MM:SS`) into three rows
/// of heavy box-drawing glyphs with no heap allocation.
pub fn render(text: []const u8) Rendered {
    std.debug.assert(text.len > 0 and text.len <= timer.max_formatted_len);

    var out: Rendered = .{};
    var cols: usize = 0;

    for (text, 0..) |ch, i| {
        const glyph: Glyph = switch (ch) {
            '0'...'9' => digit_glyphs[ch - '0'],
            ':' => colon_glyph,
            else => unreachable,
        };
        const gw: usize = if (ch == ':') colon_width else digit_width;

        for (0..height) |r| {
            var pos = out.row_lens[r];
            if (i > 0) {
                out.row_bufs[r][pos] = ' ';
                pos += 1;
            }
            const seg = glyph[r];
            @memcpy(out.row_bufs[r][pos..][0..seg.len], seg);
            out.row_lens[r] = pos + seg.len;
        }
        if (i > 0) cols += glyph_gap;
        cols += gw;
    }

    out.cols = @intCast(cols);
    return out;
}

test "render matches timer.formatRemaining for MM:SS, H:MM:SS, 3:00:00, and 00:00" {
    const Case = struct { ms: i64, want_text: []const u8, want_cols: u16 };
    const cases = [_]Case{
        .{
            .ms = 24 * timer.ms_per_minute + 58 * timer.ms_per_second,
            .want_text = "24:58",
            .want_cols = 17,
        },
        .{
            .ms = 85 * timer.ms_per_minute,
            .want_text = "1:25:00",
            .want_cols = 23,
        },
        .{
            .ms = timer.max_duration_ms,
            .want_text = "3:00:00",
            .want_cols = 23,
        },
        .{
            .ms = 0,
            .want_text = "00:00",
            .want_cols = 17,
        },
    };

    var fmt_buf: [timer.max_formatted_len]u8 = undefined;
    for (cases) |c| {
        const formatted = timer.formatRemaining(&fmt_buf, c.ms);
        try std.testing.expectEqualStrings(c.want_text, formatted);

        const rendered = render(formatted);
        try std.testing.expectEqual(c.want_cols, displayWidth(formatted));
        try std.testing.expectEqual(c.want_cols, rendered.cols);

        for (0..height) |r| {
            const line = rendered.row(r);
            const cp_count = try std.unicode.utf8CountCodepoints(line);
            try std.testing.expectEqual(@as(usize, c.want_cols), cp_count);
        }
    }
}
