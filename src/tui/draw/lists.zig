//! Draws Todo, Done today and the scrolling rows shared with History.

const std = @import("std");
const vaxis = @import("vaxis");

const store = @import("../../storage/store.zig");
const geometry = @import("../view/layout.zig");
const screen = @import("../view/model.zig");
const navigation = @import("../view/selection.zig");

const drawing = @import("text.zig");

const AppState = @import("../app.zig").AppState;
const Renderer = @import("renderer.zig").Renderer;
const ListRow = @import("renderer.zig").ListRow;

pub const ListArea = struct {
    top: u16,
    bottom: u16,
    cursor_col: u16,
    text_col: u16,
    right_pad: u16,
};

pub fn drawScrollingList(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    area: ListArea,
    rows: []const ListRow,
    selected_item: ?usize,
    scroll_offset: *usize,
    selected_style: vaxis.Style,
) u16 {
    if (area.bottom <= area.top or rows.len == 0) {
        scroll_offset.* = 0;
        return 0;
    }

    const avail: usize = area.bottom - area.top;
    var sel_start: ?usize = null;
    if (selected_item) |target| {
        var item_idx: usize = 0;
        for (rows, 0..) |row, r| {
            if (!row.selectable) continue;
            if (item_idx == target) {
                sel_start = r;
                break;
            }
            item_idx += 1;
        }
    }

    const focus_top: ?usize = if (sel_start) |r| blk: {
        // Keep an immediately preceding heading visible with its first item.
        if (avail >= 2 and r > 0 and !rows[r - 1].selectable and rows[r - 1].text.len > 0) {
            break :blk r - 1;
        }
        break :blk r;
    } else null;

    const w = navigation.scrollWindow(scroll_offset, rows.len, avail, focus_top, sel_start, 0);
    for (rows[w.start..w.end], w.start..) |row, r| {
        const y = area.top + @as(u16, @intCast(r - w.start));
        const selected = sel_start == r;
        if (selected) drawing.printAt(win, y, area.cursor_col, "▌", selected_style);
        drawListRow(win, alloc, area, y, row, if (selected) selected_style else row.style);
    }
    return @intCast(w.end - w.start);
}

pub fn drawListRow(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    area: ListArea,
    y: u16,
    row: ListRow,
    style: vaxis.Style,
) void {
    if (row.text.len == 0 and row.prefix.len == 0 and row.right_text.len == 0) return;
    const col = row.col orelse area.text_col;
    const row_right = win.width -| area.right_pad;
    var text_col = col;
    if (row.prefix.len > 0) {
        const prefix_w: u16 = @intCast(win.gwidth(row.prefix));
        drawing.printClipped(win, y, col, row_right -| col, row.prefix, style);
        text_col = col + prefix_w;
    }
    const avail_w = row_right -| text_col;
    var text_w = avail_w;
    if (row.right_text.len > 0) {
        const rw: u16 = @intCast(win.gwidth(row.right_text));
        if (avail_w >= rw + 2 + min_note_text_cols_for_ts) {
            text_w = avail_w - rw - 2;
            drawing.printAt(win, y, row_right - rw, row.right_text, .{ .dim = true });
        }
    }
    const display_text = drawing.truncateWithEllipsis(win, alloc, row.text, text_w);
    drawing.printClipped(win, y, text_col, text_w, display_text, style);
}

const min_note_text_cols_for_ts: u16 = 10;

pub fn splitFullLists(app: *const AppState, model: *const screen.Model, avail: usize) geometry.ListSplit {
    const todo_rows = if (model.todo.len > 0)
        1 + model.todo.len + @intFromBool(app.todo_truncated)
    else
        0;
    const done_rows = if (model.done_today.len > 0)
        1 + model.done_today.len + @intFromBool(app.done_today_truncated)
    else
        0;
    return geometry.splitListRows(avail, todo_rows, done_rows, 2);
}

fn drawTodoRows(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *AppState,
    model: *const screen.Model,
    area: ListArea,
) u16 {
    renderer.rows.clearRetainingCapacity();
    for (model.todo) |item| {
        if (!renderer.pushRow(.{ .text = item.title })) break;
    }
    const sel_idx: ?usize = if (model.selected) |s| blk: {
        if (s.is_current) break :blk null;
        break :blk app.selection.last_index - @as(usize, @intFromBool(model.has_task));
    } else null;
    return drawScrollingList(
        win,
        renderer.arena.allocator(),
        area,
        renderer.rows.items,
        sel_idx,
        &app.selection.scroll_offset,
        renderer.palette.selectedStyle(),
    );
}

fn drawDoneRows(
    win: vaxis.Window,
    renderer: *Renderer,
    items: []const store.TaskRow,
    top: u16,
    col: u16,
    text_width: u16,
) u16 {
    const style = renderer.palette.doneTitleStyle();
    const title_width = text_width -| 2;
    var row = top;
    for (items) |item| {
        drawing.printAt(win, row, col, "✓ ", style);
        const title = drawing.truncateWithEllipsis(win, renderer.arena.allocator(), item.title, title_width);
        drawing.printClipped(win, row, col + 2, title_width, title, style);
        row += 1;
    }
    return row;
}

pub fn drawFullLists(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *AppState,
    model: *const screen.Model,
    ox: u16,
    list_right: u16,
    start_row: u16,
    end_row: u16,
) u16 {
    const heading_col = ox + 2;
    const item_col = ox + 4;
    if (end_row <= start_row or list_right <= item_col) return start_row;
    const avail: usize = end_row - start_row;
    const right_pad = win.width -| list_right;
    const text_width = list_right -| item_col;

    const split = splitFullLists(app, model, avail);
    const todo_cap = split.todo;
    const done_cap = split.done;

    var row_y: u16 = start_row;
    var drawn_end: u16 = start_row;
    if (todo_cap >= 2 and model.todo.len > 0) {
        drawSectionHeading(
            win,
            renderer.arena.allocator(),
            row_y,
            heading_col,
            "Todo",
            2,
            model.todo.len,
        );
        row_y += 1;

        const body_cap = todo_cap - 1;
        const todo_notice = app.todo_truncated and body_cap >= 2;
        const todo_list_cap = body_cap - @intFromBool(todo_notice);
        row_y += drawTodoRows(win, renderer, app, model, .{
            .top = row_y,
            .bottom = row_y + @as(u16, @intCast(todo_list_cap)),
            .cursor_col = heading_col,
            .text_col = item_col,
            .right_pad = right_pad,
        });
        if (todo_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the oldest {d}",
                .{screen.max_todo_items},
            );
            drawing.printClipped(win, row_y, item_col, text_width, notice, .{ .dim = true });
            row_y += 1;
        }
        drawn_end = row_y;
        row_y += 1;
    }

    if (done_cap >= 2 and model.done_today.len > 0 and row_y < end_row) {
        drawSectionHeading(
            win,
            renderer.arena.allocator(),
            row_y,
            heading_col,
            "Done today",
            2,
            model.done_today.len,
        );
        row_y += 1;

        const body_cap = done_cap - 1;
        const done_notice = app.done_today_truncated and body_cap >= 2;
        const done_item_cap = @min(model.done_today.len, body_cap - @intFromBool(done_notice));
        const items = model.done_today[0..@min(done_item_cap, end_row - row_y)];
        row_y = drawDoneRows(win, renderer, items, row_y, item_col, text_width);
        if (done_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the latest {d}",
                .{screen.max_done_today_items},
            );
            drawing.printClipped(win, row_y, item_col, text_width, notice, .{ .dim = true });
            row_y += 1;
        }
        drawn_end = row_y;
    }
    return drawn_end;
}

fn drawSectionHeading(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    row: u16,
    col: u16,
    heading: []const u8,
    count_gap: u16,
    count: usize,
) void {
    drawing.printAt(win, row, col, heading, .{ .bold = true });
    var count_buf: [16]u8 = undefined;
    const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{count}) catch return;
    const count_copy = alloc.dupe(u8, count_str) catch return;
    drawing.printAt(win, row, col + @as(u16, @intCast(heading.len)) + count_gap, count_copy, .{
        .dim = true,
    });
}

pub fn drawLists(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *AppState,
    model: *const screen.Model,
    start_row: u16,
    end_row: u16,
) void {
    if (end_row <= start_row) return;
    const avail: usize = end_row - start_row;
    const text_width = win.width -| (geometry.layout_value_col + geometry.layout_pad);
    if (text_width == 0) return;

    const todo_rows = model.todo.len + @intFromBool(app.todo_truncated);
    const done_rows = model.done_today.len + @intFromBool(app.done_today_truncated);
    const split = geometry.splitListRows(avail, todo_rows, done_rows, 1);
    const todo_cap = split.todo;
    const done_cap = split.done;

    var row_y: u16 = start_row;
    if (todo_cap > 0) {
        const todo_notice = app.todo_truncated and todo_cap >= 2;
        const todo_list_cap = todo_cap - @intFromBool(todo_notice);
        drawSectionHeading(
            win,
            renderer.arena.allocator(),
            row_y,
            geometry.layout_pad,
            "Todo",
            2,
            model.todo.len,
        );
        row_y += drawTodoRows(win, renderer, app, model, .{
            .top = row_y,
            .bottom = row_y + @as(u16, @intCast(todo_list_cap)),
            .cursor_col = geometry.layout_cursor_col,
            .text_col = geometry.layout_value_col,
            .right_pad = geometry.layout_pad,
        });
        if (todo_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the oldest {d}",
                .{screen.max_todo_items},
            );
            drawing.printAt(win, row_y, geometry.layout_value_col, notice, .{ .dim = true });
            row_y += 1;
        }
        row_y += 1;
    }

    if (done_cap > 0 and row_y < end_row) {
        const done_notice = app.done_today_truncated and done_cap >= 2;
        const done_item_cap = @min(model.done_today.len, done_cap - @intFromBool(done_notice));
        // Compact label column leaves 3 cells between "Done today" (cols 2..11)
        // and the `✓ ` item column (col 16), so a 1-cell gap fits up to "100".
        drawSectionHeading(
            win,
            renderer.arena.allocator(),
            row_y,
            geometry.layout_pad,
            "Done today",
            1,
            model.done_today.len,
        );
        const items = model.done_today[0..@min(done_item_cap, end_row - row_y)];
        row_y = drawDoneRows(win, renderer, items, row_y, geometry.layout_value_col, text_width);
        if (done_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the latest {d}",
                .{screen.max_done_today_items},
            );
            drawing.printAt(win, row_y, geometry.layout_value_col, notice, .{ .dim = true });
        }
    }
}
