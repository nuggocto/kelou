//! Keeps the selected task or note visible as lists change.

const std = @import("std");

const transition = @import("../../core/transition.zig");
const store = @import("../../storage/store.zig");

pub const SelectedTask = struct {
    id: transition.TaskId,
    title: []const u8,
    created_at_ms: i64,
    is_current: bool,
};

pub const Window = struct {
    start: usize,
    end: usize,
};

/// Updates `scroll_offset` so `[focus_top, focus_bottom]` (when present) stays
/// within a viewport of `visible_rows` lines over `total_rows`, and returns the
/// visible `[start, end)` range. When a focused span is taller than
/// `visible_rows`, `span_offset` scrolls within it (clamped so its last line
/// reaches the bottom). Resets `scroll_offset` to 0 when `focus_top` is `null`.
pub fn scrollWindow(
    scroll_offset: *usize,
    total_rows: usize,
    visible_rows: usize,
    focus_top: ?usize,
    focus_bottom: ?usize,
    span_offset: usize,
) Window {
    if (total_rows == 0 or visible_rows == 0) {
        scroll_offset.* = 0;
        return .{ .start = 0, .end = 0 };
    }

    if (focus_top) |top| {
        const clamped_top = @min(top, total_rows - 1);
        const clamped_bottom = @min(focus_bottom orelse clamped_top, total_rows - 1);
        std.debug.assert(clamped_top <= clamped_bottom);
        const span_len = clamped_bottom - clamped_top + 1;

        if (span_len > visible_rows) {
            scroll_offset.* = clamped_top + @min(span_offset, span_len - visible_rows);
        } else if (clamped_top < scroll_offset.*) {
            scroll_offset.* = clamped_top;
        } else if (clamped_bottom >= scroll_offset.* + visible_rows) {
            scroll_offset.* = clamped_bottom + 1 - visible_rows;
        }
    } else {
        scroll_offset.* = 0;
    }

    const max_offset = total_rows -| visible_rows;
    scroll_offset.* = @min(scroll_offset.*, max_offset);
    return .{
        .start = scroll_offset.*,
        .end = @min(scroll_offset.* + visible_rows, total_rows),
    };
}

/// Steps a note cursor by `delta` (`+1` down or `-1` up). When the selected
/// note has more lines than `visible_rows`, scrolls one line at a time within
/// it before moving to the adjacent note.
pub fn stepNoteCursor(
    index: *usize,
    line_offset: *usize,
    note_count: usize,
    selected_lines: usize,
    visible_rows: usize,
    delta: i2,
) void {
    std.debug.assert(delta == 1 or delta == -1);
    if (note_count == 0) {
        index.* = 0;
        line_offset.* = 0;
        return;
    }

    const max_offset: usize = if (visible_rows == 0) 0 else selected_lines -| visible_rows;
    line_offset.* = @min(line_offset.*, max_offset);

    if (delta > 0) {
        if (line_offset.* < max_offset) {
            line_offset.* += 1;
        } else if (index.* + 1 < note_count) {
            index.* += 1;
            line_offset.* = 0;
        }
    } else {
        if (line_offset.* > 0) {
            line_offset.* -= 1;
        } else if (index.* > 0) {
            index.* -= 1;
            line_offset.* = 0;
        }
    }
}

/// Cursor over the Current row (if present) followed by Todo rows.
/// Keeps selection on the same task id across reloads and clamps when gone.
pub const Selection = struct {
    task_id: ?transition.TaskId = null,
    last_index: usize = 0,
    scroll_offset: usize = 0,

    pub fn resolve(
        self: *Selection,
        current_id: ?transition.TaskId,
        current_title: ?[]const u8,
        current_created_at_ms: ?i64,
        todo: []const store.TaskRow,
    ) ?SelectedTask {
        const has_current = current_id != null and current_title != null;
        const cur_created = current_created_at_ms orelse 0;
        const total: usize = @as(usize, @intFromBool(has_current)) + todo.len;
        if (total == 0) {
            self.task_id = null;
            self.last_index = 0;
            self.scroll_offset = 0;
            return null;
        }

        if (self.task_id) |wanted| {
            if (has_current and current_id.? == wanted) {
                self.last_index = 0;
                return .{
                    .id = wanted,
                    .title = current_title.?,
                    .created_at_ms = cur_created,
                    .is_current = true,
                };
            }
            for (todo, 0..) |row, i| {
                if (row.id == wanted) {
                    self.last_index = @as(usize, @intFromBool(has_current)) + i;
                    return .{
                        .id = row.id,
                        .title = row.title,
                        .created_at_ms = row.created_at_ms,
                        .is_current = false,
                    };
                }
            }
        }

        const idx = @min(self.last_index, total - 1);
        self.last_index = idx;
        if (has_current and idx == 0) {
            self.task_id = current_id.?;
            return .{
                .id = current_id.?,
                .title = current_title.?,
                .created_at_ms = cur_created,
                .is_current = true,
            };
        }
        const row = todo[idx - @as(usize, @intFromBool(has_current))];
        self.task_id = row.id;
        return .{
            .id = row.id,
            .title = row.title,
            .created_at_ms = row.created_at_ms,
            .is_current = false,
        };
    }

    pub fn move(
        self: *Selection,
        delta: i2,
        current_id: ?transition.TaskId,
        current_title: ?[]const u8,
        todo: []const store.TaskRow,
    ) void {
        _ = self.resolve(current_id, current_title, null, todo) orelse return;
        const has_current = current_id != null and current_title != null;
        const total: usize = @as(usize, @intFromBool(has_current)) + todo.len;
        const next_idx: usize = if (delta > 0)
            @min(self.last_index + 1, total - 1)
        else
            self.last_index -| 1;

        self.last_index = next_idx;
        self.task_id = if (has_current and next_idx == 0)
            current_id.?
        else
            todo[next_idx - @as(usize, @intFromBool(has_current))].id;
    }
};

test "scrollWindow keeps focus visible, handles multi-line spans, and clamps" {
    const Case = struct {
        scroll: usize,
        total: usize,
        visible: usize,
        top: ?usize,
        bottom: ?usize = null,
        span_offset: usize = 0,
        want: Window,
    };
    const cases = [_]Case{
        // Empty list or zero-height viewport resets scroll.
        .{ .scroll = 3, .total = 0, .visible = 5, .top = 0, .want = .{ .start = 0, .end = 0 } },
        .{ .scroll = 3, .total = 5, .visible = 0, .top = 1, .want = .{ .start = 0, .end = 0 } },
        // No focused item resets scroll to top.
        .{ .scroll = 4, .total = 10, .visible = 4, .top = null, .want = .{ .start = 0, .end = 4 } },
        // Focus already inside viewport leaves scroll unchanged.
        .{ .scroll = 2, .total = 10, .visible = 4, .top = 4, .want = .{ .start = 2, .end = 6 } },
        // Moving past bottom advances viewport just enough.
        .{ .scroll = 0, .total = 10, .visible = 4, .top = 5, .want = .{ .start = 2, .end = 6 } },
        // Moving above top pulls viewport up (including a heading line above an item).
        .{
            .scroll = 5,
            .total = 10,
            .visible = 4,
            .top = 3,
            .bottom = 4,
            .want = .{ .start = 3, .end = 7 },
        },
        // Multi-line span taller than viewport pins its top at offset 0 and scrolls within it.
        .{
            .scroll = 0,
            .total = 10,
            .visible = 4,
            .top = 2,
            .bottom = 7,
            .want = .{ .start = 2, .end = 6 },
        },
        .{
            .scroll = 2,
            .total = 10,
            .visible = 4,
            .top = 2,
            .bottom = 7,
            .span_offset = 2,
            .want = .{ .start = 4, .end = 8 },
        },
        // List shrinking clamps scroll to max offset.
        .{ .scroll = 8, .total = 6, .visible = 4, .top = 5, .want = .{ .start = 2, .end = 6 } },
    };

    for (cases) |c| {
        var scroll = c.scroll;
        const got = scrollWindow(&scroll, c.total, c.visible, c.top, c.bottom, c.span_offset);
        try std.testing.expectEqual(c.want, got);
        try std.testing.expectEqual(c.want.start, scroll);
    }
}

test "stepNoteCursor scrolls within a tall note before moving to adjacent notes" {
    // Three notes: 1 line (row 0), 6 lines (rows 2..7), 2 lines (rows 9..10); viewport 4 rows.
    const spans = [_][2]usize{ .{ 0, 0 }, .{ 2, 7 }, .{ 9, 10 } };
    const total_rows: usize = 11;
    const visible: usize = 4;

    var idx: usize = 0;
    var off: usize = 0;
    var scroll: usize = 0;

    const Step = struct { delta: i2, want_idx: usize, want_off: usize, want_win: Window };
    const steps = [_]Step{
        .{ .delta = 1, .want_idx = 1, .want_off = 0, .want_win = .{ .start = 2, .end = 6 } },
        .{ .delta = 1, .want_idx = 1, .want_off = 1, .want_win = .{ .start = 3, .end = 7 } },
        .{ .delta = 1, .want_idx = 1, .want_off = 2, .want_win = .{ .start = 4, .end = 8 } },
        .{ .delta = 1, .want_idx = 2, .want_off = 0, .want_win = .{ .start = 7, .end = 11 } },
        .{ .delta = -1, .want_idx = 1, .want_off = 0, .want_win = .{ .start = 2, .end = 6 } },
        .{ .delta = 1, .want_idx = 1, .want_off = 1, .want_win = .{ .start = 3, .end = 7 } },
        .{ .delta = -1, .want_idx = 1, .want_off = 0, .want_win = .{ .start = 2, .end = 6 } },
        .{ .delta = -1, .want_idx = 0, .want_off = 0, .want_win = .{ .start = 0, .end = 4 } },
    };

    for (steps) |s| {
        const lines = spans[idx][1] - spans[idx][0] + 1;
        stepNoteCursor(&idx, &off, spans.len, lines, visible, s.delta);
        const win = scrollWindow(&scroll, total_rows, visible, spans[idx][0], spans[idx][1], off);
        try std.testing.expectEqual(s.want_idx, idx);
        try std.testing.expectEqual(s.want_off, off);
        try std.testing.expectEqual(s.want_win, win);
    }
}
