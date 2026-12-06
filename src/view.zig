const std = @import("std");
const localtime = @import("localtime.zig");
const store = @import("store.zig");
const timer = @import("timer.zig");
const transition = @import("transition.zig");

pub const no_task_placeholder = "No current task. Press a to add one.";
pub const hint_gap: usize = 3;
pub const max_left_hints: usize = 12;
pub const max_right_hints: usize = 2;

pub const Hint = struct {
    key: []const u8,
    label: []const u8,

    /// Display width of `key` + space + `label` (ASCII keys and labels).
    pub fn width(self: Hint) usize {
        return self.key.len + 1 + self.label.len;
    }
};

pub const KeyBinding = struct {
    id: Id,
    key: []const u8,
    label: []const u8,
    description: []const u8,

    pub const Id = enum {
        move,
        select_current,
        space,
        pause_resume,
        start_break,
        stop,
        new_task,
        edit_title,
        mark_done,
        delete_task,
        open_notes,
        open_history,
        settings,
        show_keys,
        quit,
    };

    pub fn hint(self: KeyBinding) Hint {
        return .{ .key = self.key, .label = self.label };
    }
};

/// Single table of main-view key bindings shared by the `?` overlay and the
/// fitted key hints row so labels and keys stay in sync.
pub const main_key_bindings = [_]KeyBinding{
    .{ .id = .move, .key = "j/k", .label = "move", .description = "move selection" },
    .{ .id = .select_current, .key = "Enter", .label = "pick", .description = "make task Current" },
    .{ .id = .space, .key = "Space", .label = "focus", .description = "focus, pause or resume" },
    .{ .id = .pause_resume, .key = "p", .label = "pause", .description = "pause or resume" },
    .{ .id = .start_break, .key = "b", .label = "break", .description = "start a break" },
    .{ .id = .stop, .key = "s", .label = "stop", .description = "stop timer" },
    .{ .id = .new_task, .key = "a", .label = "add", .description = "add a task" },
    .{ .id = .edit_title, .key = "e", .label = "edit", .description = "edit title" },
    .{ .id = .mark_done, .key = "d", .label = "done", .description = "mark done" },
    .{ .id = .delete_task, .key = "x", .label = "del", .description = "delete task" },
    .{ .id = .open_notes, .key = "n", .label = "notes", .description = "view and edit notes" },
    .{ .id = .open_history, .key = "h", .label = "history", .description = "open History" },
    .{ .id = .settings, .key = "t", .label = "settings", .description = "edit durations" },
    .{ .id = .show_keys, .key = "?", .label = "keys", .description = "show this key list" },
    .{ .id = .quit, .key = "q", .label = "quit", .description = "quit" },
};

pub const FittedHints = struct {
    left_buf: [max_left_hints]Hint = undefined,
    left_len: usize = 0,
    right_buf: [max_right_hints]Hint = undefined,
    right_len: usize = 0,

    pub fn left(self: *const FittedHints) []const Hint {
        return self.left_buf[0..self.left_len];
    }

    pub fn right(self: *const FittedHints) []const Hint {
        return self.right_buf[0..self.right_len];
    }

    pub fn leftWidth(self: *const FittedHints) usize {
        return hintsWidth(self.left());
    }

    pub fn rightWidth(self: *const FittedHints) usize {
        return hintsWidth(self.right());
    }

    pub fn totalWidth(self: *const FittedHints) usize {
        const lw = self.leftWidth();
        const rw = self.rightWidth();
        if (lw == 0) return rw;
        if (rw == 0) return lw;
        return lw + hint_gap + rw;
    }
};

pub fn hintsWidth(items: []const Hint) usize {
    if (items.len == 0) return 0;
    var total: usize = 0;
    for (items, 0..) |item, i| {
        if (i > 0) total += hint_gap;
        total += item.width();
    }
    return total;
}

fn binding(id: KeyBinding.Id) KeyBinding {
    for (main_key_bindings) |entry| {
        if (entry.id == id) return entry;
    }
    unreachable;
}

fn bindingHint(id: KeyBinding.Id) Hint {
    return binding(id).hint();
}

fn bindingHintWithLabel(id: KeyBinding.Id, label: []const u8) Hint {
    return .{ .key = binding(id).key, .label = label };
}

fn fitHintBar(
    left_candidates: []const Hint,
    right_pinned: []const Hint,
    max_width: usize,
) FittedHints {
    std.debug.assert(left_candidates.len <= max_left_hints);
    std.debug.assert(right_pinned.len <= max_right_hints);

    var out: FittedHints = .{};

    // Keep pinned right hints whenever they fit; if narrower than all of them,
    // keep the longest trailing suffix that fits without cutting a hint.
    const full_right_w = hintsWidth(right_pinned);
    if (full_right_w <= max_width) {
        @memcpy(out.right_buf[0..right_pinned.len], right_pinned);
        out.right_len = right_pinned.len;
    } else {
        var start: usize = 1;
        while (start < right_pinned.len) : (start += 1) {
            const suffix = right_pinned[start..];
            if (hintsWidth(suffix) <= max_width) {
                @memcpy(out.right_buf[0..suffix.len], suffix);
                out.right_len = suffix.len;
                return out;
            }
        }
        return out;
    }

    const budget = if (out.right_len > 0)
        max_width -| (full_right_w + hint_gap)
    else
        max_width;

    var used: usize = 0;
    for (left_candidates) |item| {
        const add = if (out.left_len == 0) item.width() else hint_gap + item.width();
        if (used + add > budget) break;
        out.left_buf[out.left_len] = item;
        out.left_len += 1;
        used += add;
    }

    return out;
}

/// Fits main-view key hints into `max_width` columns without allocating:
/// state-specific hints first, then the priority list, with `? keys` and
/// `q quit` right-aligned.
pub fn fitMainHints(state: timer.State, max_width: usize) FittedHints {
    var left_buf: [max_left_hints]Hint = undefined;
    var n: usize = 0;

    switch (state) {
        .focus_running => {
            left_buf[n] = bindingHintWithLabel(.space, "pause");
            n += 1;
            left_buf[n] = bindingHint(.start_break);
            n += 1;
            left_buf[n] = bindingHint(.stop);
            n += 1;
        },
        .rest_running => {
            left_buf[n] = bindingHintWithLabel(.space, "focus");
            n += 1;
            left_buf[n] = bindingHint(.pause_resume);
            n += 1;
            left_buf[n] = bindingHint(.stop);
            n += 1;
        },
        .focus_paused, .rest_paused => {
            left_buf[n] = bindingHintWithLabel(.space, "resume");
            n += 1;
            left_buf[n] = bindingHint(.stop);
            n += 1;
        },
        .idle, .focus_expired, .rest_expired => {
            left_buf[n] = bindingHintWithLabel(.space, "focus");
            n += 1;
            left_buf[n] = bindingHint(.start_break);
            n += 1;
        },
    }

    const priority = [_]KeyBinding.Id{
        .mark_done,
        .new_task,
        .open_notes,
        .settings,
        .open_history,
        .edit_title,
        .delete_task,
    };
    for (priority) |id| {
        left_buf[n] = bindingHint(id);
        n += 1;
    }

    const right = [_]Hint{
        bindingHint(.show_keys),
        bindingHint(.quit),
    };
    return fitHintBar(left_buf[0..n], &right, max_width);
}

/// Fits Notes-view key hints into `max_width` columns, keeping `Esc back` right-aligned.
pub fn fitNotesHints(max_width: usize) FittedHints {
    const left = [_]Hint{
        bindingHint(.new_task),
        bindingHint(.edit_title),
        bindingHint(.delete_task),
        bindingHint(.move),
    };
    const right = [_]Hint{.{ .key = "Esc", .label = "back" }};
    return fitHintBar(&left, &right, max_width);
}

/// Fits History-view key hints into `max_width` columns, keeping `Esc back` right-aligned.
pub fn fitHistoryHints(max_width: usize) FittedHints {
    const left = [_]Hint{
        .{ .key = binding(.select_current).key, .label = "reopen" },
        bindingHint(.move),
    };
    const right = [_]Hint{.{ .key = "Esc", .label = "back" }};
    return fitHintBar(&left, &right, max_width);
}

pub const max_todo_items: usize = 200;
pub const max_done_today_items: usize = 100;
pub const max_notes_items: usize = 100;
pub const max_history_items: usize = 300;
pub const max_day_heading_bytes: usize = 24;
pub const max_delete_prompt_bytes: usize = 96;
const max_prompt_title_bytes: usize = 40;

const weekday_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

pub const HistoryGroup = struct {
    day_number: i64,
    start: usize,
    len: usize,
    heading_buf: [max_day_heading_bytes]u8 = undefined,
    heading_len: u8 = 0,

    pub fn heading(self: *const HistoryGroup) []const u8 {
        return self.heading_buf[0..self.heading_len];
    }
};

/// Formats a local day heading: `Fri 27 Nov` in `current_year`, or
/// `Fri 27 Nov 2025` for other years.
pub fn formatDayHeading(
    buf: *[max_day_heading_bytes]u8,
    day_number: i64,
    current_year: i32,
) []const u8 {
    const d = localtime.civilFromDays(day_number);
    const wday = weekday_names[d.weekday];
    const mon = month_names[d.month - 1];
    if (d.year == current_year) {
        return writeFixed(buf, "{s} {d} {s}", .{ wday, d.day, mon });
    }
    return writeFixed(buf, "{s} {d} {s} {d}", .{ wday, d.day, mon, d.year });
}

/// Groups completed tasks (ordered newest `completed_at_ms` first) by local calendar day.
/// Caller owns the returned slice.
pub fn groupHistoryByDay(
    allocator: std.mem.Allocator,
    rows: []const store.TaskRow,
    lt: localtime.LocalTime,
    current_year: i32,
) std.mem.Allocator.Error![]HistoryGroup {
    if (rows.len == 0) return &.{};

    var count: usize = 0;
    var prev_day: i64 = 0;
    for (rows, 0..) |row, i| {
        const completed_ms = row.completed_at_ms.?;
        std.debug.assert(i == 0 or rows[i - 1].completed_at_ms.? >= completed_ms);
        const day = lt.dayNumber(completed_ms);
        if (i == 0 or day != prev_day) {
            count += 1;
            prev_day = day;
        }
    }

    const groups = try allocator.alloc(HistoryGroup, count);
    var g: usize = 0;
    for (rows, 0..) |row, i| {
        const day = lt.dayNumber(row.completed_at_ms.?);
        if (i == 0 or day != groups[g - 1].day_number) {
            groups[g] = .{ .day_number = day, .start = i, .len = 1 };
            const h = formatDayHeading(&groups[g].heading_buf, day, current_year);
            groups[g].heading_len = @intCast(h.len);
            g += 1;
        } else {
            groups[g - 1].len += 1;
        }
    }
    std.debug.assert(g == count);
    return groups;
}

pub const DurationInputError = error{
    InvalidMinutes,
};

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

pub const Progress = struct {
    elapsed_ms: i64,
    interval_ms: i64,
};

/// Plain screen model rendered by the TUI from a `store.Loaded` snapshot and lists.
pub const Model = struct {
    state: timer.State,
    progress: ?Progress,
    task_text: []const u8,
    has_task: bool,
    last_note_first_line: ?[]const u8,
    todo: []const store.TaskRow,
    done_today: []const store.TaskRow,
    selected: ?SelectedTask,
    status_buf: [32]u8 = undefined,
    status_len: usize = 0,
    durations_buf: [48]u8 = undefined,
    durations_len: usize = 0,
    message: []const u8,

    pub fn statusText(self: *const Model) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn durationsText(self: *const Model) []const u8 {
        return self.durations_buf[0..self.durations_len];
    }
};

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

const tab_width: usize = 4;

/// Expands each ASCII tab (`\t`) to `tab_width` spaces for terminal display.
/// Returns `line` unchanged without allocating when it contains no tabs.
pub fn expandTabs(
    allocator: std.mem.Allocator,
    line: []const u8,
) std.mem.Allocator.Error![]const u8 {
    const tabs = std.mem.count(u8, line, "\t");
    if (tabs == 0) return line;

    const out = try allocator.alloc(u8, line.len + tabs * (tab_width - 1));
    var pos: usize = 0;
    for (line) |b| {
        if (b == '\t') {
            @memset(out[pos..][0..tab_width], ' ');
            pos += tab_width;
        } else {
            out[pos] = b;
            pos += 1;
        }
    }
    std.debug.assert(pos == out.len);
    return out;
}

/// Returns the first line of `note` (up to the first `\n`), or `null` if none.
pub fn firstLine(note: ?[]const u8) ?[]const u8 {
    const text = note orelse return null;
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..nl];
}

/// Builds the plain view model for the main screen using `timer.stateAt` and
/// `timer.formatRemaining` so the TUI and Waybar always agree.
pub fn build(
    snapshot: transition.Snapshot,
    durations: timer.Durations,
    current_title: ?[]const u8,
    latest_note: ?[]const u8,
    todo: []const store.TaskRow,
    done_today: []const store.TaskRow,
    selection: *Selection,
    now_ms: i64,
    message: ?[]const u8,
) Model {
    const state = timer.stateAt(snapshot.timer, now_ms);
    const remaining_ms = timer.remainingMs(snapshot.timer, now_ms);
    const progress: ?Progress = switch (state) {
        .focus_running, .rest_running => .{
            .elapsed_ms = snapshot.timer.running.interval_ms - remaining_ms,
            .interval_ms = snapshot.timer.running.interval_ms,
        },
        .focus_paused, .rest_paused => .{
            .elapsed_ms = snapshot.timer.paused.interval_ms - remaining_ms,
            .interval_ms = snapshot.timer.paused.interval_ms,
        },
        .idle, .focus_expired, .rest_expired => null,
    };

    var model: Model = .{
        .state = state,
        .progress = progress,
        .task_text = current_title orelse no_task_placeholder,
        .has_task = current_title != null,
        .last_note_first_line = firstLine(latest_note),
        .todo = todo,
        .done_today = done_today,
        .selected = selection.resolve(snapshot.current, current_title, null, todo),
        .message = message orelse "",
    };

    var time_buf: [timer.max_formatted_len]u8 = undefined;
    const status_slice = switch (state) {
        .idle => writeFixed(&model.status_buf, "Idle", .{}),
        .focus_running => writeFixed(
            &model.status_buf,
            "Focus  {s}",
            .{timer.formatRemaining(&time_buf, remaining_ms)},
        ),
        .focus_paused => writeFixed(
            &model.status_buf,
            "Paused  {s}",
            .{timer.formatRemaining(&time_buf, remaining_ms)},
        ),
        .focus_expired => writeFixed(&model.status_buf, "Time's up", .{}),
        .rest_running => writeFixed(
            &model.status_buf,
            "Break  {s}",
            .{timer.formatRemaining(&time_buf, remaining_ms)},
        ),
        .rest_paused => writeFixed(
            &model.status_buf,
            "Paused  Break  {s}",
            .{timer.formatRemaining(&time_buf, remaining_ms)},
        ),
        .rest_expired => writeFixed(&model.status_buf, "Break over", .{}),
    };
    model.status_len = status_slice.len;

    const focus_min = @divExact(durations.focus_ms, timer.ms_per_minute);
    const rest_min = @divExact(durations.rest_ms, timer.ms_per_minute);
    const durations_slice = writeFixed(
        &model.durations_buf,
        "Focus {d}m · Break {d}m",
        .{ focus_min, rest_min },
    );
    model.durations_len = durations_slice.len;

    return model;
}

/// Formats `Delete "<title>"? y/n`, truncating long titles on a UTF-8 boundary.
pub fn formatDeletePrompt(buf: *[max_delete_prompt_bytes]u8, title: []const u8) []const u8 {
    if (title.len <= max_prompt_title_bytes) {
        return writeFixed(buf, "Delete \"{s}\"? y/n", .{title});
    }
    const cutoff = utf8PrefixLen(title, max_prompt_title_bytes - 3);
    return writeFixed(buf, "Delete \"{s}...\"? y/n", .{title[0..cutoff]});
}

fn utf8PrefixLen(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var iter = std.unicode.Utf8View.initUnchecked(text).iterator();
    var len: usize = 0;
    while (iter.nextCodepointSlice()) |cp| {
        if (len + cp.len > max_bytes) break;
        len += cp.len;
    }
    return len;
}

/// Parses a duration field in whole minutes (1 to 180).
pub fn parseDurationMinutes(raw: []const u8) DurationInputError!u16 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.InvalidMinutes;

    const minutes = std.fmt.parseInt(u16, trimmed, 10) catch return error.InvalidMinutes;
    if (!timer.isValidMinutes(minutes)) return error.InvalidMinutes;
    return minutes;
}

/// Parses both fields of the duration form into validated `timer.Durations`.
pub fn parseDurationForm(
    focus_raw: []const u8,
    rest_raw: []const u8,
) DurationInputError!timer.Durations {
    const focus = try parseDurationMinutes(focus_raw);
    const rest = try parseDurationMinutes(rest_raw);
    return timer.Durations.initMinutes(focus, rest) catch error.InvalidMinutes;
}

fn writeFixed(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    // Fixed buffers in Model and delete prompts are sized for their templates.
    writer.print(fmt, args) catch unreachable;
    return writer.buffered();
}

test "build formats every timer state and parseDurationForm validates bounds" {
    const now: i64 = 1_700_000_000_000;
    const tid: transition.TaskId = @fromBackingInt(1);
    const d = timer.Durations.defaults;
    const f_rem = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
    const r_rem = 4 * timer.ms_per_minute + 12 * timer.ms_per_second;
    var sel: Selection = .{};

    const empty = build(
        .{ .timer = .idle, .current = null },
        d,
        null,
        null,
        &.{},
        &.{},
        &sel,
        now,
        null,
    );
    try std.testing.expect(!empty.has_task);
    try std.testing.expectEqual(@as(?[]const u8, null), empty.last_note_first_line);
    try std.testing.expectEqualStrings(no_task_placeholder, empty.task_text);
    try std.testing.expectEqualStrings("Idle", empty.statusText());
    try std.testing.expectEqualStrings("Focus 25m · Break 5m", empty.durationsText());

    const H = struct {
        fn run(p: timer.Phase, dl: i64, iv: i64) timer.Timer {
            return .{ .running = .{ .phase = p, .deadline_ms = dl, .interval_ms = iv } };
        }
        fn pau(p: timer.Phase, rm: i64, iv: i64) timer.Timer {
            return .{ .paused = .{ .phase = p, .remaining_ms = rm, .interval_ms = iv } };
        }
    };
    const Case = struct { timer.Timer, ?transition.TaskId, ?[]const u8, []const u8 };
    const cases = [_]Case{
        .{ .idle, tid, "Nav", "Idle" },
        .{ H.run(.focus, now + f_rem, d.focus_ms), tid, "Nav", "Focus  18:42" },
        .{ H.pau(.focus, f_rem, d.focus_ms), tid, "Nav", "Paused  18:42" },
        .{ H.run(.focus, now, d.focus_ms), tid, "Nav", "Time's up" },
        .{ H.run(.rest, now + r_rem, d.rest_ms), null, null, "Break  04:12" },
        .{ H.pau(.rest, r_rem, d.rest_ms), null, null, "Paused  Break  04:12" },
        .{ H.run(.rest, now - 1, d.rest_ms), null, null, "Break over" },
    };
    for (cases) |c| {
        const snap: transition.Snapshot = .{ .timer = c[0], .current = c[1] };
        const m = build(snap, d, c[2], null, &.{}, &.{}, &sel, now, "Note");
        try std.testing.expectEqualStrings(c[3], m.statusText());
        try std.testing.expectEqualStrings("Note", m.message);
    }

    const want_d = try timer.Durations.initMinutes(50, 10);
    try std.testing.expectEqual(want_d, try parseDurationForm(" 50 ", "10"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("0", "5"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("25", "181"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("25m", "5"));
}

test "model holds Current, Last note, Todo, Done today; selection tracks task id and clamps" {
    const now: i64 = 1_700_000_000_000;
    const d = timer.Durations.defaults;
    const id_cur: transition.TaskId = @fromBackingInt(1);
    const id_a: transition.TaskId = @fromBackingInt(2);
    const id_b: transition.TaskId = @fromBackingInt(3);
    const id_done: transition.TaskId = @fromBackingInt(4);

    var title_a = "Write import".*;
    var title_b = "Reply issue".*;
    var title_done = "Fix bug".*;
    const todo = [_]store.TaskRow{
        .{ .id = id_a, .title = &title_a, .created_at_ms = now, .completed_at_ms = null },
        .{ .id = id_b, .title = &title_b, .created_at_ms = now + 1, .completed_at_ms = null },
    };
    const done = [_]store.TaskRow{
        .{ .id = id_done, .title = &title_done, .created_at_ms = now, .completed_at_ms = now + 2 },
    };

    var sel: Selection = .{};
    const snap: transition.Snapshot = .{ .timer = .idle, .current = id_cur };
    const note = "Next: check Tab\nSecond line";
    const m0 = build(snap, d, "Fix nav", note, &todo, &done, &sel, now, null);
    try std.testing.expectEqualStrings("Next: check Tab", m0.last_note_first_line.?);
    try std.testing.expectEqual(@as(usize, 2), m0.todo.len);
    try std.testing.expectEqual(@as(usize, 1), m0.done_today.len);
    try std.testing.expectEqual(id_cur, m0.selected.?.id);
    try std.testing.expect(m0.selected.?.is_current);

    // Move down to second Todo item, then remove it: selection clamps to remaining Todo item.
    sel.move(1, id_cur, "Fix nav", &todo);
    sel.move(1, id_cur, "Fix nav", &todo);
    const m1 = build(snap, d, "Fix nav", null, &todo, &done, &sel, now, null);
    try std.testing.expectEqual(@as(?[]const u8, null), m1.last_note_first_line);
    try std.testing.expectEqual(id_b, m1.selected.?.id);
    try std.testing.expect(!m1.selected.?.is_current);

    const m2 = build(snap, d, "Fix nav", null, todo[0..1], &done, &sel, now, null);
    try std.testing.expectEqual(id_a, m2.selected.?.id);

    var pbuf: [max_delete_prompt_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Delete \"Fix nav\"? y/n",
        formatDeletePrompt(&pbuf, "Fix nav"),
    );
    const long_title: [60]u8 = @splat('a');
    const trunc = formatDeletePrompt(&pbuf, &long_title);
    try std.testing.expect(std.mem.endsWith(u8, trunc, "...\"? y/n"));
}

test "expandTabs replaces tabs with spaces" {
    const expanded = try expandTabs(std.testing.allocator, "\tindented\tcol");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("    indented    col", expanded);
}

test "groupHistoryByDay groups newest day first and respects local midnight" {
    // UTC+2: 2026-11-26 22:05Z is 2026-11-27 00:05 local (Fri 27 Nov),
    // while 2026-11-26 21:55Z is 2026-11-26 23:55 local (Thu 26 Nov).
    const plus2: i32 = 2 * 60;
    const lt = localtime.LocalTime.fixedOffset(&plus2);

    const day27 = localtime.daysFromCivil(2026, 11, 27);
    const day26 = localtime.daysFromCivil(2026, 11, 26);
    const day_prev_year = localtime.daysFromCivil(2025, 12, 31);

    const ms = struct {
        fn utc(day: i64, hour: i64, min: i64) i64 {
            return day * localtime.ms_per_day +
                hour * localtime.ms_per_hour +
                min * localtime.ms_per_minute;
        }
    };

    var t1 = "Afternoon work".*;
    var t2 = "Just after midnight".*;
    var t3 = "Just before midnight".*;
    var t4 = "Last year task".*;

    const rows = [_]store.TaskRow{
        .{
            .id = @fromBackingInt(1),
            .title = &t1,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day27, 14, 0),
        },
        .{
            .id = @fromBackingInt(2),
            .title = &t2,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day26, 22, 5),
        },
        .{
            .id = @fromBackingInt(3),
            .title = &t3,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day26, 21, 55),
        },
        .{
            .id = @fromBackingInt(4),
            .title = &t4,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day_prev_year, 12, 0),
        },
    };

    const groups = try groupHistoryByDay(std.testing.allocator, &rows, lt, 2026);
    defer std.testing.allocator.free(groups);

    const Want = struct {
        day: i64,
        heading: []const u8,
        start: usize,
        len: usize,
    };
    const expected = [_]Want{
        .{ .day = day27, .heading = "Fri 27 Nov", .start = 0, .len = 2 },
        .{ .day = day26, .heading = "Thu 26 Nov", .start = 2, .len = 1 },
        .{ .day = day_prev_year, .heading = "Wed 31 Dec 2025", .start = 3, .len = 1 },
    };

    try std.testing.expectEqual(expected.len, groups.len);
    for (expected, groups) |want, got| {
        try std.testing.expectEqual(want.day, got.day_number);
        try std.testing.expectEqualStrings(want.heading, got.heading());
        try std.testing.expectEqual(want.start, got.start);
        try std.testing.expectEqual(want.len, got.len);
    }

    const empty = try groupHistoryByDay(std.testing.allocator, &.{}, lt, 2026);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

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

test "fitMainHints matches state hints, preserves priority order, and never overflows width" {
    const all_states = [_]timer.State{
        .idle,
        .focus_running,
        .focus_paused,
        .focus_expired,
        .rest_running,
        .rest_paused,
        .rest_expired,
    };

    const StatePrefix = struct { state: timer.State, want: []const Hint };
    const prefixes = [_]StatePrefix{
        .{
            .state = .focus_running,
            .want = &.{
                .{ .key = "Space", .label = "pause" },
                .{ .key = "b", .label = "break" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .rest_running,
            .want = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "p", .label = "pause" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .focus_paused,
            .want = &.{
                .{ .key = "Space", .label = "resume" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .rest_paused,
            .want = &.{
                .{ .key = "Space", .label = "resume" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .idle,
            .want = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "b", .label = "break" },
            },
        },
        .{
            .state = .focus_expired,
            .want = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "b", .label = "break" },
            },
        },
        .{
            .state = .rest_expired,
            .want = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "b", .label = "break" },
            },
        },
    };

    // Every state starts with its spec-defined hints followed by the priority order.
    const want_rest = [_]Hint{
        .{ .key = "d", .label = "done" },
        .{ .key = "a", .label = "add" },
        .{ .key = "n", .label = "notes" },
        .{ .key = "t", .label = "settings" },
        .{ .key = "h", .label = "history" },
        .{ .key = "e", .label = "edit" },
        .{ .key = "x", .label = "del" },
    };
    const want_right = [_]Hint{
        .{ .key = "?", .label = "keys" },
        .{ .key = "q", .label = "quit" },
    };

    for (prefixes) |p| {
        const wide = fitMainHints(p.state, 200);
        try std.testing.expectEqualDeep(&want_right, wide.right());
        try std.testing.expectEqual(p.want.len + want_rest.len, wide.left().len);
        try std.testing.expectEqualDeep(p.want, wide.left()[0..p.want.len]);
        try std.testing.expectEqualDeep(&want_rest, wide.left()[p.want.len..]);
    }

    // Across every width from 0 to 160, hints stay within max_width, keep `? keys`
    // and `q quit` whenever 15+ columns are available, and drop strictly from the end.
    const min_right_w = hintsWidth(&want_right);
    for (all_states) |st| {
        const full = fitMainHints(st, 200);
        var prev_left_len: usize = 0;
        var w: usize = 0;
        while (w <= 160) : (w += 1) {
            const fitted = fitMainHints(st, w);
            try std.testing.expect(fitted.totalWidth() <= w);
            if (w >= min_right_w) {
                try std.testing.expectEqualDeep(&want_right, fitted.right());
            }
            // Left items are always an unbroken prefix of the priority list.
            try std.testing.expect(fitted.left().len >= prev_left_len);
            try std.testing.expectEqualDeep(full.left()[0..fitted.left().len], fitted.left());
            prev_left_len = fitted.left().len;
        }
    }
}

test "fitNotesHints and fitHistoryHints keep Esc back and never overflow width" {
    const want_back = [_]Hint{.{ .key = "Esc", .label = "back" }};
    const min_back_w = hintsWidth(&want_back);

    const full_notes = fitNotesHints(200);
    const full_hist = fitHistoryHints(200);
    var w: usize = 0;
    while (w <= 80) : (w += 1) {
        const n = fitNotesHints(w);
        try std.testing.expect(n.totalWidth() <= w);
        if (w >= min_back_w) try std.testing.expectEqualDeep(&want_back, n.right());
        try std.testing.expectEqualDeep(full_notes.left()[0..n.left().len], n.left());

        const h = fitHistoryHints(w);
        try std.testing.expect(h.totalWidth() <= w);
        if (w >= min_back_w) try std.testing.expectEqualDeep(&want_back, h.right());
        try std.testing.expectEqualDeep(full_hist.left()[0..h.left().len], h.left());
    }
}
