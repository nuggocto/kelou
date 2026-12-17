//! Draws the timer card and its surrounding animations.

const std = @import("std");
const vaxis = @import("vaxis");

const timer = @import("../../core/timer.zig");
const heron = @import("../animation/heron.zig");
const particles = @import("../animation/particles.zig");
const formatting = @import("../view/formatting.zig");
const geometry = @import("../view/layout.zig");
const screen = @import("../view/model.zig");

const bigdigits = @import("bigdigits.zig");
const drawing = @import("text.zig");

const AppState = @import("../app.zig").AppState;
const Renderer = @import("renderer.zig").Renderer;

comptime {
    std.debug.assert(heron.cols == geometry.stage_width);
    std.debug.assert(heron.rows == geometry.stage_height);
}

pub fn drawTimerCard(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *AppState,
    model: *const screen.Model,
) geometry.CardLayout {
    const cur_selected = if (model.selected) |s| s.is_current else false;
    const is_expired = model.state == .focus_expired or model.state == .rest_expired;

    const note_display: ?[]const u8 = if (!is_expired) blk: {
        const line = model.last_note_first_line orelse break :blk null;
        break :blk formatting.expandTabs(renderer.arena.allocator(), line) catch line;
    } else null;
    const expired_hint = "b for a break, Space for another focus";
    const sub_text: ?[]const u8 = if (is_expired) expired_hint else note_display;

    var until_buf: [formatting.max_until_suffix_bytes]u8 = undefined;
    const title_suffix: []const u8 = if (model.deadline_ms) |deadline| blk: {
        const raw = formatting.formatUntilSuffix(&until_buf, deadline, app.calendar);
        break :blk renderer.arena.allocator().dupe(u8, raw) catch "";
    } else "";

    const digits_cols: u16 = if (model.countdownText()) |cd|
        bigdigits.displayWidth(cd)
    else
        0;

    const card = geometry.computeCardLayout(.{
        .term_w = win.width,
        .term_h = win.height,
        .digits_cols = digits_cols,
        .title_cols = @intCast(win.gwidth(model.task_text)),
        .sub_cols = if (sub_text) |s| @intCast(win.gwidth(s)) else 0,
        .current_selected = cur_selected,
    });

    drawRoundedBox(
        win,
        card.outer,
        formatting.cardTitle(model.state),
        title_suffix,
        renderer.palette.cardBorderStyle(model.state),
        renderer.palette.stateStyle(model.state),
        renderer.palette.barFilledStyle(model.state),
    );

    if (model.countdownText()) |cd| {
        const rendered = bigdigits.render(cd);
        const dp = card.digits_pos.?;
        const dig_style = renderer.palette.cardDigitsStyle(model.state);
        for (0..bigdigits.height) |r| {
            const copy = renderer.arena.allocator().dupe(u8, rendered.row(r)) catch continue;
            drawing.printClipped(
                win,
                dp.y + @as(u16, @intCast(r)),
                dp.x,
                card.interior.x + card.interior.w -| dp.x,
                copy,
                dig_style,
            );
        }
    }

    if (card.cursor_x) |cx| {
        drawing.printAt(win, card.title_y, cx, "▌", renderer.palette.selectedStyle());
    }
    const title_style: vaxis.Style = if (!model.has_task)
        .{ .dim = true }
    else if (cur_selected)
        renderer.palette.selectedStyle()
    else
        .{ .bold = true };
    const title_text = drawing.truncateWithEllipsis(
        win,
        renderer.arena.allocator(),
        model.task_text,
        card.title_max_w,
    );
    drawing.printClipped(win, card.title_y, card.title_x, card.title_max_w, title_text, title_style);

    if (sub_text) |sub| {
        const sub_style: vaxis.Style = if (is_expired)
            .{ .fg = renderer.palette.fg(5) }
        else
            .{ .dim = true };
        const sub_display = drawing.truncateWithEllipsis(
            win,
            renderer.arena.allocator(),
            sub,
            card.sub_max_w,
        );
        drawing.printClipped(win, card.sub_y, card.sub_x, card.sub_max_w, sub_display, sub_style);
    }

    if (model.state == .idle) {
        var ready_buf: [64]u8 = undefined;
        const ready_hint = formatting.formatReadyHint(
            &ready_buf,
            model.focus_minutes,
            model.rest_minutes,
        );
        if (renderer.arena.allocator().dupe(u8, ready_hint)) |copy| {
            drawing.printClipped(win, card.bottom_y, card.title_x, card.title_max_w, copy, .{ .dim = true });
        } else |_| {}
    } else if (geometry.computeDropsLayout(model.interval_minutes, card.bar_w)) |drops| {
        const spent: u16 = if (model.progress) |p|
            drops.spentCount(p.elapsed_ms, p.interval_ms)
        else
            drops.count;
        const is_running = model.state == .focus_running or model.state == .rest_running;
        const pulse = is_running and app.loaded.motion_enabled and app.terminal_focused;
        drawDropsBar(
            win,
            card.bottom_y,
            card.bar_x,
            drops,
            spent,
            pulse,
            renderer.anim_tick,
            renderer.palette.barFilledStyle(model.state),
        );
    }

    return card;
}

fn drawDropsBar(
    win: vaxis.Window,
    row: u16,
    col: u16,
    drops: geometry.DropsLayout,
    spent: u16,
    pulse: bool,
    tick: u64,
    filled_style: vaxis.Style,
) void {
    const dim_style: vaxis.Style = .{ .dim = true };
    var i: u16 = 0;
    while (i < drops.count) : (i += 1) {
        const glyph: []const u8 = if (i < spent)
            "●"
        else if (i == spent)
            (if (pulse and tick % 4 < 2) "●" else "○")
        else
            "·";
        const style = if (i <= spent) filled_style else dim_style;
        win.writeCell(col + geometry.DropsLayout.offset(i), row, .{
            .char = .{ .grapheme = glyph, .width = 1 },
            .style = style,
        });
    }
}

pub fn drawHeronStage(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *const AppState,
    state: timer.State,
    rect: geometry.Rect,
) void {
    const f = heron.frame(
        heron.Scene.fromTimerState(state),
        renderer.anim_tick,
        app.loaded.motion_enabled,
    );
    for (0..heron.rows) |r| {
        for (0..heron.cols) |c| {
            const cell = f.cells[r][c];
            if (cell.kind == .empty) continue;
            win.writeCell(rect.x + @as(u16, @intCast(c)), rect.y + @as(u16, @intCast(r)), .{
                .char = .{ .grapheme = cell.glyph(), .width = 1 },
                .style = renderer.palette.heronCellStyle(cell.kind, f.asleep),
            });
        }
    }
    for (f.overlays()) |ov| {
        win.writeCell(rect.x + ov.x, rect.y + ov.y, .{
            .char = .{ .grapheme = ov.text, .width = 1 },
            .style = renderer.palette.heronOverlayStyle(ov.kind),
        });
    }
}

pub fn drawParticles(win: vaxis.Window, renderer: *const Renderer, card: *const geometry.CardLayout) void {
    for (renderer.particles.slice()) |p| {
        const dc = particles.drawableCell(p, card) orelse continue;
        win.writeCell(dc.x, dc.y, .{
            .char = .{ .grapheme = dc.glyph, .width = 1 },
            .style = renderer.palette.particleStyle(dc.color_index, dc.dim),
        });
    }
}

fn drawRoundedBox(
    win: vaxis.Window,
    rect: geometry.Rect,
    title: []const u8,
    title_suffix: []const u8,
    border_style: vaxis.Style,
    title_style: vaxis.Style,
    suffix_style: vaxis.Style,
) void {
    if (rect.w < 2 or rect.h < 2) return;
    const box = win.child(.{
        .x_off = rect.x,
        .y_off = rect.y,
        .width = rect.w,
        .height = rect.h,
    });

    _ = box.child(.{ .border = .{ .where = .all, .style = border_style } });
    const title_w: u16 = @intCast(box.gwidth(title));
    if (title_w > 0 and title_w + 5 <= rect.w) {
        const suffix_w: u16 = @intCast(box.gwidth(title_suffix));
        const show_suffix = geometry.cardTitleSuffixFits(rect.w, title_w, suffix_w);
        drawing.printAt(box, 0, 2, " ", border_style);
        drawing.printAt(box, 0, 3, title, title_style);
        var after_title: u16 = 3 + title_w;
        if (show_suffix) {
            drawing.printAt(box, 0, after_title, title_suffix, suffix_style);
            after_title += suffix_w;
        }
        drawing.printAt(box, 0, after_title, " ", border_style);
    }
}
