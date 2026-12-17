//! Computes the cell coordinates shared by drawing, scrolling and particle placement.

const std = @import("std");

const timer = @import("../../core/timer.zig");
const localtime = @import("../../platform/localtime.zig");

const formatting = @import("formatting.zig");

pub const layout_pad: u16 = 2;
pub const layout_value_col: u16 = layout_pad + 14;
pub const layout_cursor_col: u16 = layout_value_col - 2;

pub const min_full_width: u16 = 60;
pub const min_full_height: u16 = 20;
pub const max_full_width: u16 = 84;
pub const tall_card_min_height: u16 = 28;
pub const card_top_row: u16 = 2;

pub const ListSplit = struct {
    todo: usize = 0,
    done: usize = 0,
};

/// Splits `avail` rows between Todo and Done today, giving Todo priority so
/// Todo is never hidden to make room for Done today. Each visible section gets
/// at least `min_section` rows (2 in full layout for heading + item, 1 in
/// compact layout), with one blank separator row when both are shown.
pub fn splitListRows(
    avail: usize,
    todo_rows: usize,
    done_rows: usize,
    min_section: usize,
) ListSplit {
    std.debug.assert(min_section >= 1);
    const has_todo = todo_rows > 0;
    const has_done = done_rows > 0;
    if (!has_todo and !has_done) return .{};

    if (has_todo and !has_done) {
        if (avail < min_section) return .{};
        return .{ .todo = @min(todo_rows, avail) };
    }
    if (!has_todo and has_done) {
        if (avail < min_section) return .{};
        return .{ .done = @min(done_rows, avail) };
    }

    if (avail < min_section) return .{};
    if (avail < min_section * 2 + 1) {
        return .{ .todo = @min(todo_rows, avail) };
    }

    const max_done_reserve = avail - (min_section + 1);
    const desired_done = @min(done_rows, @max(min_section, avail / 3));
    const done_reserve = @min(desired_done, max_done_reserve);
    const todo_cap = @min(todo_rows, avail - (done_reserve + 1));
    const remaining = avail -| (todo_cap + 1);
    const done_cap = if (remaining >= min_section) @min(done_rows, remaining) else 0;
    return .{ .todo = todo_cap, .done = done_cap };
}

pub const LayoutKind = enum {
    full,
    compact,
};

pub fn chooseLayout(width: u16, height: u16) LayoutKind {
    return if (width >= min_full_width and height >= min_full_height) .full else .compact;
}

pub fn contentWidth(width: u16) u16 {
    return @min(width, max_full_width);
}

pub fn contentOriginX(width: u16) u16 {
    return (width - contentWidth(width)) / 2;
}

pub fn cardInteriorHeight(height: u16) u16 {
    return if (height >= tall_card_min_height) 9 else 7;
}

pub const Rect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,

    pub fn contains(self: Rect, px: u16, py: u16) bool {
        return px >= self.x and px < self.x + self.w and
            py >= self.y and py < self.y + self.h;
    }

    pub fn eql(self: Rect, other: Rect) bool {
        return self.x == other.x and self.y == other.y and
            self.w == other.w and self.h == other.h;
    }
};

pub const max_card_occupied_rects: usize = 5;

pub const CardLayout = struct {
    outer: Rect,
    /// Interior cells inside the rounded border (`w = outer.w - 2`, `h = interior_h`).
    interior: Rect,
    /// Area inside `interior` above the bottom bar/hint row where particles may move.
    particle_area: Rect,
    digits_pos: ?struct { x: u16, y: u16 } = null,
    title_x: u16,
    title_y: u16,
    title_max_w: u16,
    cursor_x: ?u16 = null,
    sub_x: u16,
    sub_y: u16,
    sub_max_w: u16,
    bottom_y: u16,
    bar_x: u16,
    bar_w: u16,
    occupied_buf: [max_card_occupied_rects]Rect = undefined,
    occupied_len: usize = 0,

    pub fn occupied(self: *const CardLayout) []const Rect {
        return self.occupied_buf[0..self.occupied_len];
    }

    pub fn isOccupied(self: *const CardLayout, x: u16, y: u16) bool {
        for (self.occupied()) |r| {
            if (r.contains(x, y)) return true;
        }
        return false;
    }

    fn addOccupied(self: *CardLayout, rect: Rect) void {
        if (rect.w == 0 or rect.h == 0) return;
        const x0 = @max(rect.x, self.interior.x);
        const y0 = @max(rect.y, self.interior.y);
        const x1 = @min(rect.x + rect.w, self.interior.x + self.interior.w);
        const y1 = @min(rect.y + rect.h, self.interior.y + self.interior.h);
        if (x1 <= x0 or y1 <= y0) return;
        std.debug.assert(self.occupied_len < max_card_occupied_rects);
        self.occupied_buf[self.occupied_len] = .{
            .x = x0,
            .y = y0,
            .w = x1 - x0,
            .h = y1 - y0,
        };
        self.occupied_len += 1;
    }
};

pub const CardInputs = struct {
    term_w: u16,
    term_h: u16,
    digits_cols: u16,
    title_cols: u16,
    sub_cols: u16,
    current_selected: bool,
};

/// Computes the full-layout timer card geometry and the occupied cells inside
/// its interior so rendering and seasonal particles share one layout calculation.
pub fn computeCardLayout(in: CardInputs) CardLayout {
    std.debug.assert(chooseLayout(in.term_w, in.term_h) == .full);

    const w = contentWidth(in.term_w);
    const ox = contentOriginX(in.term_w);
    const interior_h = cardInteriorHeight(in.term_h);
    const outer: Rect = .{ .x = ox, .y = card_top_row, .w = w, .h = interior_h + 2 };
    const interior: Rect = .{ .x = ox + 1, .y = card_top_row + 1, .w = w - 2, .h = interior_h };
    const particle_area: Rect = .{
        .x = interior.x,
        .y = interior.y,
        .w = interior.w,
        .h = interior_h - 1,
    };

    const bottom_y = interior.y + interior_h - 1;
    const d_top = interior.y + (interior_h - 1 - 3) / 2;
    const dx = ox + 5;
    const right_edge = ox + w - 3;

    const has_digits = in.digits_cols > 0;
    const text_x: u16 = if (has_digits) dx + in.digits_cols + 6 else dx;
    const text_max_w: u16 = right_edge -| text_x;
    const cursor_x: ?u16 = if (in.current_selected and text_x >= interior.x + 2)
        text_x - 2
    else
        null;

    // Drops start at the same column as the Ready hint (`dx`).
    const bar_x = dx;
    const bar_w = right_edge -| bar_x;

    var layout: CardLayout = .{
        .outer = outer,
        .interior = interior,
        .particle_area = particle_area,
        .digits_pos = if (has_digits) .{ .x = dx, .y = d_top } else null,
        .title_x = text_x,
        .title_y = d_top + 1,
        .title_max_w = text_max_w,
        .cursor_x = cursor_x,
        .sub_x = text_x,
        .sub_y = d_top + 2,
        .sub_max_w = text_max_w,
        .bottom_y = bottom_y,
        .bar_x = bar_x,
        .bar_w = bar_w,
    };

    if (has_digits) {
        layout.addOccupied(.{
            .x = dx - 1,
            .y = d_top,
            .w = in.digits_cols + 2,
            .h = 3,
        });
    }

    const title_vis = @min(in.title_cols, text_max_w);
    if (cursor_x) |cx| {
        layout.addOccupied(.{ .x = cx -| 1, .y = layout.title_y, .w = title_vis + 4, .h = 1 });
    } else if (title_vis > 0) {
        layout.addOccupied(.{ .x = text_x -| 1, .y = layout.title_y, .w = title_vis + 2, .h = 1 });
    }

    const sub_vis = @min(in.sub_cols, text_max_w);
    if (sub_vis > 0) {
        layout.addOccupied(.{ .x = text_x -| 1, .y = layout.sub_y, .w = sub_vis + 2, .h = 1 });
    }

    // Reserve the entire bottom interior row (drops bar or Ready hint).
    layout.addOccupied(.{ .x = interior.x, .y = bottom_y, .w = interior.w, .h = 1 });

    return layout;
}

pub const stage_width: u16 = 23;
pub const stage_height: u16 = 8;
pub const min_stage_list_cols: u16 = 24;

pub const StageInputs = struct {
    content_x: u16,
    content_w: u16,
    /// First row below the timer card's bottom border (`card.outer.y + card.outer.h`).
    card_bottom_y: u16,
    quote_row: u16,
    quote_drawn: bool,
    has_lists: bool,
};

/// Computes the 23x8 heron stage rectangle in the full main layout, or `null`
/// when the stage would overlap the card, leave fewer than 24 columns for list
/// text, or appear without a quote row below it.
pub fn computeStageRect(in: StageInputs) ?Rect {
    if (!in.quote_drawn) return null;
    if (in.quote_row < stage_height + 1) return null;
    const top_y = in.quote_row - 1 - stage_height;
    if (top_y < in.card_bottom_y) return null;
    if (in.content_w < stage_width) return null;

    if (!in.has_lists) {
        return .{
            .x = in.content_x + (in.content_w - stage_width) / 2,
            .y = top_y,
            .w = stage_width,
            .h = stage_height,
        };
    }

    // List text starts at `content_x + 4`, ends at least 2 cols before the
    // stage, and the stage sits 2 cols inside the right content edge.
    const min_total_w: u16 = 4 + min_stage_list_cols + 2 + stage_width + 2;
    if (in.content_w < min_total_w) return null;
    return .{
        .x = in.content_x + in.content_w - 2 - stage_width,
        .y = top_y,
        .w = stage_width,
        .h = stage_height,
    };
}

/// Reports whether a card top border of width `box_w` fits `title_cols` plus
/// `suffix_cols` alongside the `╭─ `, ` `, and `╮` framing.
pub fn cardTitleSuffixFits(box_w: u16, title_cols: u16, suffix_cols: u16) bool {
    return suffix_cols > 0 and @as(usize, title_cols) + suffix_cols + 5 <= box_w;
}

pub const drop_steps = [_]u16{ 1, 2, 3, 5, 10, 15, 30 };

/// Display width of `count` drops grouped in fives (`2n - 1 + 2*floor((n-1)/5)`).
pub fn dropsWidth(count: u16) u16 {
    if (count == 0) return 0;
    return 2 * count - 1 + 2 * ((count - 1) / 5);
}

pub const DropsLayout = struct {
    count: u16,
    minutes_per_drop: u16,

    pub fn width(self: DropsLayout) u16 {
        return dropsWidth(self.count);
    }

    /// Column offset of drop `index` (`2*i + 2*floor(i/5)`).
    pub fn offset(index: u16) u16 {
        return 2 * index + 2 * (index / 5);
    }

    /// Number of spent drops (`floor(elapsed / minutes_per_drop)`), capped at `count`.
    pub fn spentCount(self: DropsLayout, elapsed_ms: i64, interval_ms: i64) u16 {
        if (self.count == 0 or interval_ms <= 0 or elapsed_ms <= 0) return 0;
        if (elapsed_ms >= interval_ms) return self.count;
        const drop_ms: i64 = @as(i64, self.minutes_per_drop) * timer.ms_per_minute;
        const spent: i64 = @divFloor(elapsed_ms, drop_ms);
        return @intCast(@min(spent, self.count));
    }
};

/// Picks the smallest step from `{1, 2, 3, 5, 10, 15, 30}` minutes per drop
/// whose `ceil(interval_minutes / step)` drops fit inside `max_width`.
pub fn computeDropsLayout(interval_minutes: u16, max_width: u16) ?DropsLayout {
    if (interval_minutes == 0 or max_width == 0) return null;
    for (drop_steps) |step| {
        const count: u16 = (interval_minutes + step - 1) / step;
        if (dropsWidth(count) <= max_width) {
            return .{ .count = count, .minutes_per_drop = step };
        }
    }
    return null;
}

/// Computes how many of `width` cells are filled for `elapsed_ms` out of
/// `interval_ms`, rounding to the nearest cell and clamping to `[0, width]`.
pub fn progressFill(elapsed_ms: i64, interval_ms: i64, width: u16) u16 {
    if (width == 0 or interval_ms <= 0 or elapsed_ms <= 0) return 0;
    if (elapsed_ms >= interval_ms) return width;

    const num: u128 = @as(u128, @intCast(elapsed_ms)) * @as(u128, width) +
        @as(u128, @intCast(interval_ms)) / 2;
    const filled: u128 = num / @as(u128, @intCast(interval_ms));
    return @intCast(@min(filled, width));
}

pub const SubviewFrame = struct {
    w: u16,
    header_row: u16,
    header_left: u16,
    header_right: u16,
    list_start: u16,
    msg_row: u16,
    hint_row: u16,
    cursor_col: u16,
    text_col: u16,
    right_pad: u16,
    footer_left: u16,
    footer_width: u16,
};

pub fn subviewFooterWidth(win_width: u16, win_height: u16) u16 {
    const is_full = chooseLayout(win_width, win_height) == .full;
    const w = if (is_full) contentWidth(win_width) else win_width;
    return w -| 2;
}

pub fn subviewFrame(win_width: u16, win_height: u16, hint_rows: u16) SubviewFrame {
    const is_full = chooseLayout(win_width, win_height) == .full;
    const w = if (is_full) contentWidth(win_width) else win_width;
    const ox = if (is_full) contentOriginX(win_width) else 0;
    const rows = @max(@as(u16, 1), hint_rows);
    const hint_row = win_height -| rows;
    const msg_row = hint_row -| 1;
    return .{
        .w = w,
        .header_row = 0,
        .header_left = ox + 1,
        .header_right = ox + w -| 1,
        .list_start = 2,
        .msg_row = msg_row,
        .hint_row = hint_row,
        .cursor_col = ox + 2,
        .text_col = ox + 4,
        .right_pad = win_width -| (ox + w -| 2),
        .footer_left = ox + 1,
        .footer_width = w -| 2,
    };
}

pub fn subviewListEnd(frame: SubviewFrame, truncated: bool) u16 {
    const notice_row = frame.msg_row -| 1;
    return if (truncated) notice_row -| 1 else frame.msg_row -| 1;
}

test "progressFill computes 0%, 50%, 100%, narrow rounding, and width 0" {
    const Case = struct { elapsed: i64, interval: i64, width: u16, want: u16 };
    const cases = [_]Case{
        .{ .elapsed = 0, .interval = 1_500_000, .width = 40, .want = 0 },
        .{ .elapsed = 750_000, .interval = 1_500_000, .width = 40, .want = 20 },
        .{ .elapsed = 1_500_000, .interval = 1_500_000, .width = 40, .want = 40 },
        .{ .elapsed = 90, .interval = 1_000, .width = 5, .want = 0 },
        .{ .elapsed = 100, .interval = 1_000, .width = 5, .want = 1 },
        .{ .elapsed = 500, .interval = 1_000, .width = 5, .want = 3 },
        .{ .elapsed = 890, .interval = 1_000, .width = 5, .want = 4 },
        .{ .elapsed = 900, .interval = 1_000, .width = 5, .want = 5 },
        .{ .elapsed = 500, .interval = 1_000, .width = 0, .want = 0 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.want, progressFill(c.elapsed, c.interval, c.width));
    }
}

fn rectInside(inner: Rect, outer: Rect) bool {
    if (inner.w == 0 or inner.h == 0) return true;
    return inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.w <= outer.x + outer.w and
        inner.y + inner.h <= outer.y + outer.h;
}

test "chooseLayout switches at 60x20 and computeCardLayout keeps occupied cells inside interior" {
    try std.testing.expectEqual(LayoutKind.compact, chooseLayout(59, 20));
    try std.testing.expectEqual(LayoutKind.compact, chooseLayout(60, 19));
    try std.testing.expectEqual(LayoutKind.full, chooseLayout(60, 20));
    try std.testing.expectEqual(LayoutKind.full, chooseLayout(80, 24));
    try std.testing.expectEqual(@as(u16, 84), contentWidth(120));
    try std.testing.expectEqual(@as(u16, 18), contentOriginX(120));
    try std.testing.expectEqual(@as(u16, 7), cardInteriorHeight(27));
    try std.testing.expectEqual(@as(u16, 9), cardInteriorHeight(28));

    const cases = [_]CardInputs{
        .{
            .term_w = 80,
            .term_h = 24,
            .digits_cols = 17,
            .title_cols = 23,
            .sub_cols = 33,
            .current_selected = true,
        },
        .{
            .term_w = 60,
            .term_h = 20,
            .digits_cols = 23,
            .title_cols = 50,
            .sub_cols = 40,
            .current_selected = false,
        },
        .{
            .term_w = 100,
            .term_h = 30,
            .digits_cols = 0,
            .title_cols = 20,
            .sub_cols = 30,
            .current_selected = true,
        },
    };

    for (cases) |c| {
        const card = computeCardLayout(c);
        for (card.occupied()) |rect| {
            try std.testing.expect(rectInside(rect, card.interior));
        }
        // Bottom row is always occupied.
        try std.testing.expect(card.isOccupied(card.interior.x, card.bottom_y));
        try std.testing.expect(card.isOccupied(
            card.interior.x + card.interior.w - 1,
            card.bottom_y,
        ));
        // Drops start at the same column as the Ready hint (`ox + 5`).
        try std.testing.expectEqual(contentOriginX(c.term_w) + 5, card.bar_x);
        // Title cell (and cursor if selected) is covered.
        if (card.title_max_w > 0) {
            try std.testing.expect(card.isOccupied(card.title_x, card.title_y));
        }
        if (card.cursor_x) |cx| {
            try std.testing.expect(card.isOccupied(cx, card.title_y));
        }
        // All three digit rows are covered when digits are shown.
        if (card.digits_pos) |dp| {
            try std.testing.expect(card.isOccupied(dp.x, dp.y));
            try std.testing.expect(card.isOccupied(dp.x + c.digits_cols - 1, dp.y + 2));
        }
    }
}

test "computeDropsLayout scales step for long intervals and spentCount matches minute boundaries" {
    // 25 min fits at 1 min/drop inside the 80-column card bar width (72 cols).
    const card80 = computeCardLayout(.{
        .term_w = 80,
        .term_h = 24,
        .digits_cols = 17,
        .title_cols = 10,
        .sub_cols = 0,
        .current_selected = false,
    });
    const d25 = computeDropsLayout(25, card80.bar_w).?;
    try std.testing.expectEqual(@as(u16, 1), d25.minutes_per_drop);
    try std.testing.expectEqual(@as(u16, 25), d25.count);
    try std.testing.expectEqual(@as(u16, 57), d25.width());
    try std.testing.expect(d25.width() <= card80.bar_w);
    // Group gap after every 5 drops: drop 4 at offset 8, drop 5 at offset 12.
    try std.testing.expectEqual(@as(u16, 8), DropsLayout.offset(4));
    try std.testing.expectEqual(@as(u16, 12), DropsLayout.offset(5));
    try std.testing.expectEqual(d25.width() - 1, DropsLayout.offset(d25.count - 1));

    // Spent-drop count at 0 ms, 59 999 ms, 60 000 ms, and full 25m interval.
    const interval_25m = 25 * timer.ms_per_minute;
    try std.testing.expectEqual(@as(u16, 0), d25.spentCount(0, interval_25m));
    try std.testing.expectEqual(@as(u16, 0), d25.spentCount(59_999, interval_25m));
    try std.testing.expectEqual(@as(u16, 1), d25.spentCount(60_000, interval_25m));
    try std.testing.expectEqual(@as(u16, 25), d25.spentCount(interval_25m, interval_25m));

    // 180 min falls back to a larger step and fits at the 60-column minimum.
    const card60 = computeCardLayout(.{
        .term_w = 60,
        .term_h = 20,
        .digits_cols = 23,
        .title_cols = 10,
        .sub_cols = 0,
        .current_selected = false,
    });
    const d180 = computeDropsLayout(180, card60.bar_w).?;
    try std.testing.expect(d180.minutes_per_drop > 1);
    try std.testing.expect(d180.width() <= card60.bar_w);
    try std.testing.expectEqual(d180.count, d180.spentCount(timer.max_duration_ms, timer.max_duration_ms));
}

test "computeStageRect centres without lists, right-aligns with lists, and hides when tight" {
    // 80x24: card occupies rows 2..10 (card_bottom_y = 11), quote at row 20 -> stage fills rows 11..18.
    const no_lists = computeStageRect(.{
        .content_x = 0,
        .content_w = 80,
        .card_bottom_y = 11,
        .quote_row = 20,
        .quote_drawn = true,
        .has_lists = false,
    }).?;
    try std.testing.expectEqual(Rect{ .x = 28, .y = 11, .w = 23, .h = 8 }, no_lists);
    try std.testing.expect(no_lists.y >= 11);
    try std.testing.expect(no_lists.y + no_lists.h < 20);

    // With lists at 80x24: right-aligned with a 2-col margin (x = 55), leaving >= 24 cols for list text.
    const with_lists = computeStageRect(.{
        .content_x = 0,
        .content_w = 80,
        .card_bottom_y = 11,
        .quote_row = 20,
        .quote_drawn = true,
        .has_lists = true,
    }).?;
    try std.testing.expectEqual(Rect{ .x = 55, .y = 11, .w = 23, .h = 8 }, with_lists);
    try std.testing.expect(with_lists.x - 2 - 4 >= min_stage_list_cols);

    // Hidden when rows are too short (quote_row 19 would put top at 10, overlapping card bottom).
    try std.testing.expectEqual(@as(?Rect, null), computeStageRect(.{
        .content_x = 0,
        .content_w = 80,
        .card_bottom_y = 11,
        .quote_row = 19,
        .quote_drawn = true,
        .has_lists = false,
    }));

    // Hidden when quote is not drawn.
    try std.testing.expectEqual(@as(?Rect, null), computeStageRect(.{
        .content_x = 0,
        .content_w = 80,
        .card_bottom_y = 11,
        .quote_row = 20,
        .quote_drawn = false,
        .has_lists = false,
    }));

    // Hidden when lists would drop under 24 columns (content_w 54 -> 23 cols; 55 -> 24 cols fits).
    try std.testing.expectEqual(@as(?Rect, null), computeStageRect(.{
        .content_x = 0,
        .content_w = 54,
        .card_bottom_y = 11,
        .quote_row = 20,
        .quote_drawn = true,
        .has_lists = true,
    }));
    try std.testing.expect(computeStageRect(.{
        .content_x = 0,
        .content_w = 55,
        .card_bottom_y = 11,
        .quote_row = 20,
        .quote_drawn = true,
        .has_lists = true,
    }) != null);
}

test "formatUntilSuffix respects TZ and cardTitleSuffixFits drops suffix on narrow borders" {
    // 2026-12-06 13:30 UTC is 14:30 in Europe/Paris (UTC+1).
    const tz = localtime.TzGuard.set("Europe/Paris");
    defer tz.restore();
    const deadline_ms = localtime.daysFromCivil(2026, 12, 6) * localtime.ms_per_day +
        13 * localtime.ms_per_hour +
        30 * localtime.ms_per_minute;
    var buf: [formatting.max_until_suffix_bytes]u8 = undefined;
    const suffix = formatting.formatUntilSuffix(&buf, deadline_ms, localtime.LocalTime.system);
    try std.testing.expectEqualStrings(" · until 14:30", suffix);

    // `Focus` (5 cols) + ` · until 14:30` (14 cols) + 5 framing cols = 24 cols minimum.
    try std.testing.expect(cardTitleSuffixFits(24, 5, 14));
    try std.testing.expect(!cardTitleSuffixFits(23, 5, 14));
    try std.testing.expect(!cardTitleSuffixFits(80, 5, 0));
}

test "splitListRows prioritizes Todo over Done today and never exceeds avail" {
    const sizes = [_][2]usize{
        .{ 0, 0 },
        .{ 0, 2 },
        .{ 2, 0 },
        .{ 2, 2 },
        .{ 3, 2 },
        .{ 5, 4 },
        .{ 20, 15 },
    };

    for ([_]usize{ 1, 2 }) |min_sec| {
        for (sizes) |pair| {
            const todo_rows = pair[0];
            const done_rows = pair[1];
            var avail: usize = 0;
            while (avail <= 30) : (avail += 1) {
                const split = splitListRows(avail, todo_rows, done_rows, min_sec);
                const gap: usize = if (split.todo > 0 and split.done > 0) 1 else 0;
                try std.testing.expect(split.todo + split.done + gap <= avail);
                try std.testing.expect(split.todo <= todo_rows);
                try std.testing.expect(split.done <= done_rows);
                if (todo_rows >= min_sec and avail >= min_sec) {
                    try std.testing.expect(split.todo >= min_sec);
                }
                if (split.done > 0) {
                    try std.testing.expect(split.done >= min_sec);
                }
            }
        }
    }

    // Regression case: 60x20 full layout (avail = 4) with 2 Todo items + 1 Done item
    // must show Todo (3 rows) and drop Done today rather than hiding Todo.
    try std.testing.expectEqual(ListSplit{ .todo = 3, .done = 0 }, splitListRows(4, 3, 2, 2));
    try std.testing.expectEqual(ListSplit{ .todo = 2, .done = 2 }, splitListRows(5, 3, 2, 2));
}
