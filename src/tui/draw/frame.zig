//! Draws one frame and flushes it before its borrowed text goes out of scope.

const vaxis = @import("vaxis");

const timer = @import("../../core/timer.zig");
const formatting = @import("../view/formatting.zig");
const footer = @import("../view/hints.zig");
const geometry = @import("../view/layout.zig");
const screen = @import("../view/model.zig");

const cards = @import("card.zig");
const forms = @import("forms.zig");
const lists = @import("lists.zig");
const subviews = @import("subviews.zig");
const drawing = @import("text.zig");

const AppState = @import("../app.zig").AppState;
const Mode = @import("../app.zig").Mode;
const Renderer = @import("renderer.zig").Renderer;

pub const Reason = enum { redraw, tick };

pub fn drawAndRender(
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    renderer: *Renderer,
    app: *AppState,
    reason: Reason,
) !void {
    _ = renderer.arena.reset(.retain_capacity);
    const win = vx.window();
    win.clear();
    win.hideCursor();

    const now_ms = app.time_source.nowMs();
    if (app.mode == .notes or app.mode == .confirm_delete_note) {
        subviews.drawNotesView(win, renderer, app, now_ms);
    } else if (app.mode == .history) {
        subviews.drawHistoryView(win, renderer, app);
    } else {
        const model = screen.build(.{
            .snapshot = app.loaded.snapshot,
            .durations = app.loaded.durations,
            .current_title = app.currentTitle(),
            .latest_note = app.latestNote(),
            .todo = app.todo,
            .done_today = app.done_today,
            .selection = &app.selection,
            .now_ms = now_ms,
        });

        switch (geometry.chooseLayout(win.width, win.height)) {
            .full => drawMainFull(win, renderer, app, &model, now_ms, reason),
            .compact => {
                renderer.syncParticles(app, now_ms, model.state, null, false);
                drawMainCompact(win, renderer, app, &model);
            },
        }
        // Render while `model` is still on the stack: libvaxis cells borrow the
        // slices passed to `win.print` until `vx.render` flushes them.
        try vx.render(tty.writer());
        return;
    }

    try vx.render(tty.writer());
}

fn drawMainFull(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *AppState,
    model: *const screen.Model,
    now_ms: i64,
    reason: Reason,
) void {
    const w = geometry.contentWidth(win.width);
    const ox = geometry.contentOriginX(win.width);

    // Header row: `kelou` dim on the left, local date dim on the right.
    drawing.printAt(win, 0, ox + 1, "kelou", .{ .dim = true });
    var date_buf: [formatting.max_day_heading_bytes]u8 = undefined;
    const raw_date = formatting.formatHeaderDate(&date_buf, now_ms, app.calendar);
    if (renderer.arena.allocator().dupe(u8, raw_date)) |date_str| {
        const date_w: u16 = @intCast(win.gwidth(date_str));
        if (w > date_w + 2) {
            drawing.printAt(win, 0, ox + w - 1 - date_w, date_str, .{ .dim = true });
        }
    } else |_| {}

    renderer.syncAnim(app, model.state, reason == .tick);
    const card = cards.drawTimerCard(win, renderer, app, model);
    renderer.syncParticles(app, now_ms, model.state, card.particle_area, reason == .tick);
    if (app.loaded.motion_enabled) cards.drawParticles(win, renderer, &card);

    const hint_avail: usize = w -| 2;
    const hints = mainFooterHints(app.mode, model.state, hint_avail);
    const hint_rows = @max(@as(u16, 1), hints.height());
    const hint_top = win.height -| hint_rows;
    const msg_row = hint_top -| 1;
    const quote_row = msg_row -| 1;
    const modal_rows = activeModalRows(app.mode);
    const list_start = card.outer.y + card.outer.h + 1;

    var draw_quote = false;
    if (modal_rows > 0) {
        const modal_end = if (quote_row >= list_start + modal_rows) quote_row else msg_row;
        const modal_start = modal_end -| modal_rows;
        const list_end = modal_start -| 1;
        _ = lists.drawFullLists(win, renderer, app, model, ox, ox + w - 2, list_start, list_end);
        if (modal_start >= list_start -| 1) {
            forms.drawModalAt(win, renderer, app, modal_start, ox + 2, ox + 16, ox + w - 2);
        }
        draw_quote = quote_row >= modal_start + modal_rows;
    } else {
        // Keep the quote row reserved when lists have comfortable room; on tight
        // full heights (like 60x20 with a wrapped footer), let Todo use
        // those rows and draw the quote only if the lists leave it free.
        const list_end = if (quote_row >= list_start + 4) quote_row -| 1 else msg_row;
        const split = lists.splitFullLists(app, model, list_end -| list_start);
        const has_lists = (split.todo >= 2 and model.todo.len > 0) or
            (split.done >= 2 and model.done_today.len > 0);
        const quote_reserved = quote_row >= list_start and (!has_lists or list_end < quote_row);
        const stage_rect: ?geometry.Rect = if (app.mode == .main) geometry.computeStageRect(.{
            .content_x = ox,
            .content_w = w,
            .card_bottom_y = card.outer.y + card.outer.h,
            .quote_row = quote_row,
            .quote_drawn = quote_reserved,
            .has_lists = has_lists,
        }) else null;
        const list_right: u16 = if (stage_rect) |sr|
            (if (has_lists) sr.x - 2 else ox + w - 2)
        else
            ox + w - 2;
        const lists_end = lists.drawFullLists(win, renderer, app, model, ox, list_right, list_start, list_end);
        draw_quote = quote_row >= list_start and (lists_end == list_start or quote_row > lists_end);
        if (draw_quote) {
            if (stage_rect) |sr| cards.drawHeronStage(win, renderer, app, model.state, sr);
        }
    }

    if (draw_quote) {
        const quote = app.quoteLine();
        const max_q = w -| 2;
        const q_w: u16 = @min(@as(u16, @intCast(win.gwidth(quote))), max_q);
        const q_col = ox + (w -| q_w) / 2;
        drawing.printClipped(win, quote_row, q_col, max_q, quote, .{ .dim = true, .italic = true });
    }

    drawing.drawFooterAt(win, renderer, app, &hints, .{
        .left = ox + 1,
        .width = w -| 2,
        .hint_row = hint_top,
        .message_row = msg_row,
    });
}

fn drawMainCompact(win: vaxis.Window, renderer: *Renderer, app: *AppState, model: *const screen.Model) void {
    // Header row: Current + title on the left, phase and countdown on the right.
    drawing.printAt(win, 1, geometry.layout_pad, "Current", .{ .bold = true });

    const cur_selected = if (model.selected) |s| s.is_current else false;
    if (cur_selected) drawing.printAt(win, 1, geometry.layout_cursor_col, "▌", renderer.palette.selectedStyle());

    const status = model.statusText();
    const status_width = win.gwidth(status);
    const status_col: u16 = if (win.width > status_width + geometry.layout_pad)
        win.width - status_width - geometry.layout_pad
    else
        geometry.layout_value_col;

    const task_style: vaxis.Style = if (!model.has_task)
        .{ .dim = true }
    else if (cur_selected)
        renderer.palette.selectedStyle()
    else
        .{};
    const title_max_w = status_col -| (geometry.layout_value_col + 2);
    const task_disp = drawing.truncateWithEllipsis(
        win,
        renderer.arena.allocator(),
        model.task_text,
        title_max_w,
    );
    drawing.printClipped(
        win,
        1,
        geometry.layout_value_col,
        title_max_w,
        task_disp,
        task_style,
    );
    drawing.printAt(win, 1, status_col, status, renderer.palette.stateStyle(model.state));

    var next_row: u16 = 2;
    if (model.progress) |p| {
        const bar_width = win.width -| (geometry.layout_value_col + geometry.layout_pad);
        if (bar_width > 0) {
            const filled = geometry.progressFill(p.elapsed_ms, p.interval_ms, bar_width);
            drawProgressBar(
                win,
                next_row,
                geometry.layout_value_col,
                bar_width,
                filled,
                renderer.palette.barFilledStyle(model.state),
            );
            next_row += 1;
        }
    }

    // Optional Last note row under Current.
    if (model.last_note_first_line) |line| {
        const alloc = renderer.arena.allocator();
        const expanded = formatting.expandTabs(alloc, line) catch line;
        const note_max_w = win.width -| (geometry.layout_value_col + geometry.layout_pad);
        const display_line = drawing.truncateWithEllipsis(win, alloc, expanded, note_max_w);
        drawing.printAt(win, next_row, geometry.layout_pad, "Last note", .{ .dim = true });
        drawing.printClipped(
            win,
            next_row,
            geometry.layout_value_col,
            note_max_w,
            display_line,
            .{ .dim = true },
        );
        next_row += 1;
    }

    // Durations row.
    drawing.printAt(win, next_row, geometry.layout_pad, "Durations", .{ .dim = true });
    drawing.printAt(win, next_row, geometry.layout_value_col, model.durationsText(), .{ .dim = true });
    next_row += 2;

    const hint_width: usize = win.width -| 2;
    const hints = mainFooterHints(app.mode, model.state, hint_width);
    const hint_rows = @max(@as(u16, 1), hints.height());
    const hint_top = win.height -| hint_rows;
    const msg_row = hint_top -| 1;
    const quote_row = msg_row -| 1;
    const modal_rows = activeModalRows(app.mode);
    const modal_end = if (modal_rows > 0 and quote_row >= next_row + modal_rows)
        quote_row
    else
        msg_row;
    const modal_start = modal_end -| modal_rows;
    const list_end = if (modal_rows > 0) modal_start -| 1 else quote_row -| 1;

    lists.drawLists(win, renderer, app, model, next_row, list_end);
    if (modal_rows > 0 and modal_start > 3) {
        forms.drawModalAt(
            win,
            renderer,
            app,
            modal_start,
            geometry.layout_pad,
            geometry.layout_value_col,
            win.width -| geometry.layout_pad,
        );
    }
    if (quote_row > next_row and (modal_rows == 0 or quote_row >= modal_start + modal_rows)) {
        drawing.printClipped(
            win,
            quote_row,
            geometry.layout_pad,
            win.width -| (geometry.layout_pad * 2),
            app.quoteLine(),
            .{ .dim = true, .italic = true },
        );
    }
    drawing.drawFooterAt(win, renderer, app, &hints, .{
        .left = 1,
        .width = win.width -| 2,
        .hint_row = hint_top,
        .message_row = msg_row,
    });
}

fn mainFooterHints(mode: Mode, state: timer.State, max_width: usize) footer.WrappedHints {
    return switch (mode) {
        .new_task, .edit_title => footer.fitTitleInputHints(max_width),
        .edit_settings => footer.fitSettingsHints(max_width),
        .confirm_delete => footer.fitConfirmDeleteHints(max_width),
        else => footer.fitMainHints(state, max_width),
    };
}

fn activeModalRows(mode: Mode) u16 {
    return switch (mode) {
        .main, .confirm_delete, .notes, .confirm_delete_note, .history => 0,
        .new_task, .edit_title => 1,
        .edit_settings => 3,
    };
}

fn drawProgressBar(
    win: vaxis.Window,
    row: u16,
    col: u16,
    width: u16,
    filled: u16,
    filled_style: vaxis.Style,
) void {
    const empty_style: vaxis.Style = .{ .dim = true };
    var i: u16 = 0;
    while (i < width) : (i += 1) {
        const is_filled = i < filled;
        win.writeCell(col + i, row, .{
            .char = .{ .grapheme = if (is_filled) "━" else "─", .width = 1 },
            .style = if (is_filled) filled_style else empty_style,
        });
    }
}
