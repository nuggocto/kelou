//! Draws Notes and History with a shared header and footer layout.

const std = @import("std");
const vaxis = @import("vaxis");

const formatting = @import("../view/formatting.zig");
const footer = @import("../view/hints.zig");
const geometry = @import("../view/layout.zig");
const screen = @import("../view/model.zig");
const navigation = @import("../view/selection.zig");

const lists = @import("lists.zig");
const drawing = @import("text.zig");

const AppState = @import("../app.zig").AppState;
const Renderer = @import("renderer.zig").Renderer;

fn drawNotesHeader(win: vaxis.Window, renderer: *Renderer, app: *AppState, frame: geometry.SubviewFrame) void {
    const alloc = renderer.arena.allocator();
    const header_avail = frame.header_right -| frame.header_left;
    if (header_avail == 0) return;

    var count_buf: [formatting.max_note_count_bytes]u8 = undefined;
    const raw_count = formatting.formatNoteCount(&count_buf, app.notes.items.len);
    const count_str = alloc.dupe(u8, raw_count) catch "";
    const count_w: u16 = @intCast(count_str.len);
    const show_count = count_w > 0 and header_avail >= count_w + 2;
    const left_budget = if (show_count) header_avail - (count_w + 2) else header_avail;

    const prefix = "kelou › ";
    const suffix = " › Notes";
    const prefix_w: u16 = @intCast(win.gwidth(prefix));
    const suffix_w: u16 = @intCast(win.gwidth(suffix));
    const fixed_w = prefix_w + suffix_w;

    if (left_budget > fixed_w) {
        const title_budget = left_budget - fixed_w;
        const title_disp = drawing.truncateWithEllipsis(win, alloc, app.notesTitle(), title_budget);
        const title_w: u16 = @intCast(win.gwidth(title_disp));
        drawing.printAt(win, frame.header_row, frame.header_left, prefix, .{ .dim = true });
        drawing.printClipped(win, frame.header_row, frame.header_left + prefix_w, title_budget, title_disp, .{
            .dim = true,
        });
        drawing.printAt(win, frame.header_row, frame.header_left + prefix_w + title_w, suffix, .{
            .dim = true,
        });
    } else {
        drawing.printClipped(win, frame.header_row, frame.header_left, left_budget, "kelou › Notes", .{
            .dim = true,
        });
    }

    if (show_count) {
        drawing.printAt(win, frame.header_row, frame.header_right - count_w, count_str, .{ .dim = true });
    }
}

fn drawNoteRows(win: vaxis.Window, renderer: *Renderer, app: *AppState, now_ms: i64, area: lists.ListArea) void {
    const alloc = renderer.arena.allocator();
    const selected = app.notes.rows[app.notes.index];
    const visible = navigation.scrollWindow(
        &app.notes.scroll,
        app.notes.rows[app.notes.items.len - 1].end,
        area.bottom - area.top,
        selected.start,
        selected.end - 1,
        app.notes.line_offset,
    );

    // The screen was cleared before drawing. Gaps between ranges stay blank.
    for (app.notes.items, 0..) |note, i| {
        const rows = app.notes.rows[i];
        if (rows.end <= visible.start) continue;
        if (rows.start >= visible.end) break;

        const style: vaxis.Style = if (i == app.notes.index) renderer.palette.selectedStyle() else .{};
        var lines = std.mem.splitScalar(u8, note.body, '\n');
        for (rows.start..@min(rows.end, visible.end)) |r| {
            const line = lines.next().?;
            if (r < visible.start) continue;
            const y = area.top + @as(u16, @intCast(r - visible.start));
            var timestamp: []const u8 = "";
            if (r == rows.start) {
                if (i == app.notes.index) drawing.printAt(win, y, area.cursor_col, "▌", style);
                var buf: [formatting.max_note_timestamp_bytes]u8 = undefined;
                const text = formatting.formatNoteTimestamp(&buf, note.updated_at_ms, now_ms, app.calendar);
                timestamp = alloc.dupe(u8, text) catch "";
            }
            lists.drawListRow(win, alloc, area, y, .{
                .text = formatting.expandTabs(alloc, line) catch line,
                .right_text = timestamp,
            }, style);
        }
    }
}

pub fn drawNotesView(win: vaxis.Window, renderer: *Renderer, app: *AppState, now_ms: i64) void {
    const footer_w = geometry.subviewFooterWidth(win.width, win.height);
    const hints = if (app.mode == .confirm_delete_note)
        footer.fitConfirmDeleteHints(footer_w)
    else
        footer.fitNotesHints(footer_w);
    const frame = geometry.subviewFrame(win.width, win.height, hints.height());
    drawNotesHeader(win, renderer, app, frame);

    const notice_row = frame.msg_row -| 1;
    const list_end = geometry.subviewListEnd(frame, app.notes.truncated);
    const text_width = (win.width -| frame.right_pad) -| frame.text_col;

    if (app.notes.items.len == 0) {
        if (list_end > frame.list_start) {
            drawing.printClipped(
                win,
                frame.list_start,
                frame.text_col,
                text_width,
                "No notes yet. Press a to add one.",
                .{ .dim = true },
            );
        }
    } else if (list_end > frame.list_start and text_width > 0) {
        drawNoteRows(win, renderer, app, now_ms, .{
            .top = frame.list_start,
            .bottom = list_end,
            .cursor_col = frame.cursor_col,
            .text_col = frame.text_col,
            .right_pad = frame.right_pad,
        });
    }

    if (app.notes.truncated and notice_row > frame.header_row) {
        const notice = std.fmt.comptimePrint(
            "Showing the latest {d} notes",
            .{screen.max_notes_items},
        );
        drawing.printClipped(win, notice_row, frame.cursor_col, frame.w -| 4, notice, .{ .dim = true });
    }

    drawing.drawFooterAt(win, renderer, app, &hints, .{
        .left = frame.footer_left,
        .width = frame.footer_width,
        .hint_row = frame.hint_row,
        .message_row = frame.msg_row,
    });
}

pub fn drawHistoryView(win: vaxis.Window, renderer: *Renderer, app: *AppState) void {
    const hints = footer.fitHistoryHints(geometry.subviewFooterWidth(win.width, win.height));
    const frame = geometry.subviewFrame(win.width, win.height, hints.height());
    const header_avail = frame.header_right -| frame.header_left;
    drawing.printClipped(win, frame.header_row, frame.header_left, header_avail, "kelou › History", .{
        .dim = true,
    });

    const notice_row = frame.msg_row -| 1;
    const list_end = geometry.subviewListEnd(frame, app.history.truncated);
    const text_width = (win.width -| frame.right_pad) -| frame.text_col;

    if (app.history.rows.len == 0) {
        if (list_end > frame.list_start) {
            drawing.printClipped(
                win,
                frame.list_start,
                frame.cursor_col,
                frame.w -| 4,
                "No completed tasks before today.",
                .{ .dim = true },
            );
        }
    } else if (list_end > frame.list_start and text_width > 0) {
        renderer.rows.clearRetainingCapacity();
        const done_style = renderer.palette.doneTitleStyle();
        outer: for (app.history.groups, 0..) |*group, gi| {
            if (gi > 0 and !renderer.pushRow(.{ .text = "", .selectable = false })) break;
            if (!renderer.pushRow(.{
                .text = group.heading(),
                .style = .{ .bold = true },
                .selectable = false,
                .col = frame.cursor_col,
            })) break;
            for (app.history.rows[group.start .. group.start + group.len]) |row| {
                if (!renderer.pushRow(.{
                    .text = row.title,
                    .prefix = "✓ ",
                    .style = done_style,
                })) break :outer;
            }
        }
        _ = lists.drawScrollingList(
            win,
            renderer.arena.allocator(),
            .{
                .top = frame.list_start,
                .bottom = list_end,
                .cursor_col = frame.cursor_col,
                .text_col = frame.text_col,
                .right_pad = frame.right_pad,
            },
            renderer.rows.items,
            app.history.index,
            &app.history.scroll,
            renderer.palette.selectedStyle(),
        );
    }

    if (app.history.truncated and notice_row > frame.header_row) {
        const notice = std.fmt.comptimePrint("Showing the latest {d}", .{screen.max_history_items});
        drawing.printClipped(win, notice_row, frame.cursor_col, frame.w -| 4, notice, .{ .dim = true });
    }

    drawing.drawFooterAt(win, renderer, app, &hints, .{
        .left = frame.footer_left,
        .width = frame.footer_width,
        .hint_row = frame.hint_row,
        .message_row = frame.msg_row,
    });
}
