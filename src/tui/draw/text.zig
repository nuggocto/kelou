//! Prints clipped text and keyboard hints in terminal cells.

const std = @import("std");
const vaxis = @import("vaxis");

const footer = @import("../view/hints.zig");

const AppState = @import("../app.zig").AppState;
const Renderer = @import("renderer.zig").Renderer;

pub fn printAt(win: vaxis.Window, row: u16, col: u16, text: []const u8, style: vaxis.Style) void {
    _ = win.print(&.{.{ .text = text, .style = style }}, .{
        .row_offset = row,
        .col_offset = col,
        .wrap = .none,
    });
}

pub fn printClipped(
    win: vaxis.Window,
    row: u16,
    col: u16,
    width: u16,
    text: []const u8,
    style: vaxis.Style,
) void {
    if (width == 0) return;
    const child = win.child(.{ .x_off = col, .y_off = row, .width = width, .height = 1 });
    _ = child.print(&.{.{ .text = text, .style = style }}, .{ .wrap = .none });
}

pub fn truncateWithEllipsis(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    text: []const u8,
    max_cols: u16,
) []const u8 {
    if (max_cols == 0) return "";
    if (win.gwidth(text) <= max_cols) return text;
    if (max_cols == 1) return "…";

    const budget = max_cols - 1;
    var used: u16 = 0;
    var cut: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |g| {
        const w = win.gwidth(g.bytes(text));
        if (used + w > budget) break;
        used += w;
        cut = g.start + g.len;
    }

    const prefix = std.mem.trimEnd(u8, text[0..cut], " ");
    const ellipsis = "…";
    const out = alloc.alloc(u8, prefix.len + ellipsis.len) catch return text[0..cut];
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..], ellipsis);
    return out;
}

pub const FooterArea = struct {
    left: u16,
    width: u16,
    hint_row: u16,
    message_row: u16,
};

pub fn drawFooterAt(
    win: vaxis.Window,
    renderer: *const Renderer,
    app: *const AppState,
    hints: *const footer.WrappedHints,
    area: FooterArea,
) void {
    if (app.activeMessage()) |msg| {
        if (msg.len > 0 and area.message_row > 1) {
            const style = renderer.palette.messageStyle(app.isDeleteConfirm());
            printClipped(win, area.message_row, area.left, area.width, msg, style);
        }
    }
    if (win.height <= 2 or area.width == 0) return;

    for (hints.rows(), 0..) |row, ri| {
        const y = area.hint_row + @as(u16, @intCast(ri));
        if (y >= win.height) break;

        var x = area.left;
        for (row.items(), 0..) |h, i| {
            if (i > 0) x += footer.hint_gap;
            x = drawHint(win, y, x, h);
        }
    }
}

fn drawHint(win: vaxis.Window, row: u16, col: u16, h: footer.Hint) u16 {
    printAt(win, row, col, h.key, .{ .bold = true });
    const label_col = col + @as(u16, @intCast(win.gwidth(h.key))) + 1;
    printAt(win, row, label_col, h.label, .{ .dim = true });
    return label_col + @as(u16, @intCast(win.gwidth(h.label)));
}
