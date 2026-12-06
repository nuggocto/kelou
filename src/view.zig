const std = @import("std");
const localtime = @import("localtime.zig");
const store = @import("store.zig");
const timer = @import("timer.zig");
const transition = @import("transition.zig");

pub const no_task_placeholder = "No current task. Press a to add one.";
pub const hint_gap: usize = 3;
pub const max_hints_per_row: usize = 12;
pub const max_right_hints: usize = 2;
pub const max_footer_rows: usize = 16;
pub const max_overlay_items: usize = 20;
pub const max_overlay_cols: usize = 4;

pub const Hint = struct {
    key: []const u8,
    label: []const u8,

    /// Display width of `key` + space + `label` (all hint strings use single-width glyphs).
    pub fn width(self: Hint) usize {
        return hintTextWidth(self.key) + 1 + hintTextWidth(self.label);
    }
};

fn hintTextWidth(s: []const u8) usize {
    var cols: usize = 0;
    for (s) |b| {
        if (b & 0xc0 != 0x80) cols += 1;
    }
    return cols;
}

pub const KeyBinding = struct {
    id: Id,
    key: []const u8,
    overlay_key: ?[]const u8 = null,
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
        toggle_motion,
        show_keys,
        back,
        quit,
    };

    pub fn hint(self: KeyBinding) Hint {
        return .{ .key = self.key, .label = self.label };
    }

    pub fn displayKey(self: KeyBinding) []const u8 {
        return self.overlay_key orelse self.key;
    }
};

/// Single table of main-view key bindings shared by the `?` overlay and the
/// wrapped key hints footer so labels and keys stay in sync.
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
    .{ .id = .settings, .key = "t", .label = "settings", .description = "settings: durations, seasons" },
    .{ .id = .toggle_motion, .key = "m", .label = "motion", .description = "motion on or off" },
    .{ .id = .show_keys, .key = "?", .label = "keys", .description = "show this key list" },
    .{ .id = .quit, .key = "q", .overlay_key = "q, Ctrl-C", .label = "quit", .description = "quit" },
};

pub const notes_key_bindings = [_]KeyBinding{
    .{ .id = .move, .key = "j/k", .label = "move", .description = "move selection" },
    .{ .id = .new_task, .key = "a", .label = "add", .description = "add a note" },
    .{ .id = .edit_title, .key = "e", .label = "edit", .description = "edit selected note" },
    .{ .id = .delete_task, .key = "x", .label = "del", .description = "delete note" },
    .{ .id = .show_keys, .key = "?", .label = "keys", .description = "show this key list" },
    .{ .id = .back, .key = "Esc/q", .label = "back", .description = "back to main" },
    .{ .id = .quit, .key = "Ctrl-C", .label = "quit", .description = "quit" },
};

pub const history_key_bindings = [_]KeyBinding{
    .{ .id = .move, .key = "j/k", .label = "move", .description = "move selection" },
    .{ .id = .select_current, .key = "Enter", .label = "reopen", .description = "reopen into Todo" },
    .{ .id = .show_keys, .key = "?", .label = "keys", .description = "show this key list" },
    .{ .id = .back, .key = "Esc/q", .label = "back", .description = "back to main" },
    .{ .id = .quit, .key = "Ctrl-C", .label = "quit", .description = "quit" },
};

pub const HintRow = struct {
    left_buf: [max_hints_per_row]Hint = undefined,
    left_len: usize = 0,
    right_buf: [max_right_hints]Hint = undefined,
    right_len: usize = 0,

    pub fn left(self: *const HintRow) []const Hint {
        return self.left_buf[0..self.left_len];
    }

    pub fn right(self: *const HintRow) []const Hint {
        return self.right_buf[0..self.right_len];
    }

    pub fn leftWidth(self: *const HintRow) usize {
        return hintsWidth(self.left());
    }

    pub fn rightWidth(self: *const HintRow) usize {
        return hintsWidth(self.right());
    }

    pub fn totalWidth(self: *const HintRow) usize {
        const lw = self.leftWidth();
        const rw = self.rightWidth();
        if (lw == 0) return rw;
        if (rw == 0) return lw;
        return lw + hint_gap + rw;
    }

    fn appendLeft(self: *HintRow, item: Hint) void {
        std.debug.assert(self.left_len < max_hints_per_row);
        self.left_buf[self.left_len] = item;
        self.left_len += 1;
    }
};

pub const WrappedHints = struct {
    rows_buf: [max_footer_rows]HintRow = undefined,
    row_count: usize = 0,

    pub fn rows(self: *const WrappedHints) []const HintRow {
        return self.rows_buf[0..self.row_count];
    }

    pub fn height(self: *const WrappedHints) u16 {
        return @intCast(self.row_count);
    }

    fn pushRow(self: *WrappedHints) *HintRow {
        std.debug.assert(self.row_count < max_footer_rows);
        self.rows_buf[self.row_count] = .{};
        self.row_count += 1;
        return &self.rows_buf[self.row_count - 1];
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

fn wrapSliceIntoRows(
    out: *WrappedHints,
    items: []const Hint,
    max_width: usize,
    first_row: ?*HintRow,
    first_row_budget: usize,
) void {
    if (items.len == 0) return;

    var idx: usize = 0;
    if (first_row) |row| {
        var used: usize = row.leftWidth();
        while (idx < items.len) : (idx += 1) {
            const item = items[idx];
            const add = if (row.left_len == 0) item.width() else hint_gap + item.width();
            if (used + add > first_row_budget) break;
            row.appendLeft(item);
            used += add;
        }
    }

    while (idx < items.len) {
        const row = out.pushRow();
        var used: usize = 0;
        while (idx < items.len) : (idx += 1) {
            const item = items[idx];
            const add = if (row.left_len == 0) item.width() else hint_gap + item.width();
            if (row.left_len > 0 and used + add > max_width) break;
            row.appendLeft(item);
            used += add;
        }
    }
}

fn wrapHintGroups(
    group_a: []const Hint,
    group_b: []const Hint,
    right_pinned: []const Hint,
    max_width: usize,
) WrappedHints {
    std.debug.assert(right_pinned.len <= max_right_hints);
    var out: WrappedHints = .{};

    const right_w = hintsWidth(right_pinned);
    if (right_pinned.len > 0 and right_w <= max_width) {
        const row0 = out.pushRow();
        @memcpy(row0.right_buf[0..right_pinned.len], right_pinned);
        row0.right_len = right_pinned.len;
        const row0_budget = max_width -| (right_w + hint_gap);
        wrapSliceIntoRows(&out, group_a, max_width, row0, row0_budget);
    } else {
        wrapSliceIntoRows(&out, group_a, max_width, null, 0);
        wrapSliceIntoRows(&out, right_pinned, max_width, null, 0);
    }

    wrapSliceIntoRows(&out, group_b, max_width, null, 0);
    return out;
}

/// Lays out main-view key hints into fixed-capacity rows without dropping any
/// hint: Group A (state keys, `m motion`, `t settings`) with right-aligned
/// `? keys` and `q quit` on row 0, and Group B (`j/k` through `h history`)
/// starting on a new row, wrapping at hint boundaries when narrow.
pub fn fitMainHints(state: timer.State, max_width: usize) WrappedHints {
    var group_a_buf: [max_hints_per_row]Hint = undefined;
    var a_len: usize = 0;

    switch (state) {
        .focus_running => {
            group_a_buf[a_len] = .{ .key = "Space/p", .label = "pause" };
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.stop);
            a_len += 1;
        },
        .focus_paused => {
            group_a_buf[a_len] = .{ .key = "Space/p", .label = "resume" };
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.stop);
            a_len += 1;
        },
        .rest_running => {
            group_a_buf[a_len] = bindingHintWithLabel(.space, "focus");
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.pause_resume);
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.stop);
            a_len += 1;
        },
        .rest_paused => {
            group_a_buf[a_len] = bindingHintWithLabel(.space, "focus");
            a_len += 1;
            group_a_buf[a_len] = bindingHintWithLabel(.pause_resume, "resume");
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.stop);
            a_len += 1;
        },
        .focus_expired, .rest_expired => {
            group_a_buf[a_len] = bindingHintWithLabel(.space, "focus");
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.start_break);
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.stop);
            a_len += 1;
        },
        .idle => {
            group_a_buf[a_len] = bindingHintWithLabel(.space, "focus");
            a_len += 1;
            group_a_buf[a_len] = bindingHint(.start_break);
            a_len += 1;
        },
    }

    group_a_buf[a_len] = bindingHint(.toggle_motion);
    a_len += 1;
    group_a_buf[a_len] = bindingHint(.settings);
    a_len += 1;

    const group_b = [_]Hint{
        bindingHint(.move),
        bindingHint(.select_current),
        bindingHint(.new_task),
        bindingHint(.edit_title),
        bindingHint(.mark_done),
        bindingHint(.delete_task),
        bindingHint(.open_notes),
        bindingHint(.open_history),
    };

    const right = [_]Hint{
        bindingHint(.show_keys),
        bindingHint(.quit),
    };
    return wrapHintGroups(group_a_buf[0..a_len], &group_b, &right, max_width);
}

/// Lays out Notes-view key hints without dropping any hint, keeping `? keys`
/// and `Esc/q back` right-aligned on the first row.
pub fn fitNotesHints(max_width: usize) WrappedHints {
    const left = [_]Hint{
        bindingHint(.new_task),
        bindingHint(.edit_title),
        bindingHint(.delete_task),
        bindingHint(.move),
    };
    const right = [_]Hint{
        bindingHint(.show_keys),
        .{ .key = "Esc/q", .label = "back" },
    };
    return wrapHintGroups(&left, &.{}, &right, max_width);
}

/// Lays out History-view key hints without dropping any hint, keeping `? keys`
/// and `Esc/q back` right-aligned on the first row.
pub fn fitHistoryHints(max_width: usize) WrappedHints {
    const left = [_]Hint{
        .{ .key = binding(.select_current).key, .label = "reopen" },
        bindingHint(.move),
    };
    const right = [_]Hint{
        bindingHint(.show_keys),
        .{ .key = "Esc/q", .label = "back" },
    };
    return wrapHintGroups(&left, &.{}, &right, max_width);
}

/// Lays out New task / Edit title key hints with `Ctrl-C quit` right-aligned.
pub fn fitTitleInputHints(max_width: usize) WrappedHints {
    const left = [_]Hint{
        .{ .key = "Enter", .label = "save" },
        .{ .key = "Esc", .label = "cancel" },
    };
    const right = [_]Hint{.{ .key = "Ctrl-C", .label = "quit" }};
    return wrapHintGroups(&left, &.{}, &right, max_width);
}

/// Lays out Settings key hints with `Ctrl-C quit` right-aligned on the first row.
pub fn fitSettingsHints(max_width: usize) WrappedHints {
    const left = [_]Hint{
        .{ .key = "Tab/↑↓", .label = "next" },
        .{ .key = "←/→/Space", .label = "switch" },
        .{ .key = "Enter", .label = "save" },
        .{ .key = "Esc", .label = "cancel" },
    };
    const right = [_]Hint{.{ .key = "Ctrl-C", .label = "quit" }};
    return wrapHintGroups(&left, &.{}, &right, max_width);
}

/// Lays out delete-confirmation key hints (`y` deletes; any other key cancels)
/// with `Ctrl-C quit` right-aligned on the first row.
pub fn fitConfirmDeleteHints(max_width: usize) WrappedHints {
    const left = [_]Hint{
        .{ .key = "y", .label = "delete" },
        .{ .key = "any other key", .label = "cancel" },
    };
    const right = [_]Hint{.{ .key = "Ctrl-C", .label = "quit" }};
    return wrapHintGroups(&left, &.{}, &right, max_width);
}

pub const OverlayItem = struct {
    x: u16,
    y: u16,
    label_x: u16,
    label_max_w: u16,
    key: []const u8,
    text: []const u8,
};

pub const KeysOverlayLayout = struct {
    box: Rect,
    cols: u8,
    rows: u8,
    use_short: bool,
    items_buf: [max_overlay_items]OverlayItem = undefined,
    items_len: usize = 0,

    pub fn items(self: *const KeysOverlayLayout) []const OverlayItem {
        return self.items_buf[0..self.items_len];
    }
};

const OverlaySpec = struct {
    use_short: bool,
    cols: u8,
    v_pad: u16,
    h_pad: u16,
    key_gap: u16,
    col_gap: u16,
};

fn buildOverlayCandidate(
    bindings: []const KeyBinding,
    spec: OverlaySpec,
    term_w: u16,
    term_h: u16,
) ?KeysOverlayLayout {
    std.debug.assert(bindings.len <= max_overlay_items);
    if (bindings.len == 0 or term_w < 4 or term_h < 3) return null;

    const cols: usize = spec.cols;
    const rows: usize = (bindings.len + cols - 1) / cols;
    const needed_h: usize = rows + 2 + spec.v_pad * 2;
    if (needed_h > term_h) return null;

    var key_widths: [max_overlay_cols]u16 = @splat(0);
    var text_widths: [max_overlay_cols]u16 = @splat(0);
    for (bindings, 0..) |b, i| {
        const c = i / rows;
        const kw: u16 = @intCast(b.displayKey().len);
        const txt = if (spec.use_short) b.label else b.description;
        const tw: u16 = @intCast(txt.len);
        if (kw > key_widths[c]) key_widths[c] = kw;
        if (tw > text_widths[c]) text_widths[c] = tw;
    }

    var content_w: usize = 0;
    for (0..cols) |c| {
        if (c > 0) content_w += spec.col_gap;
        content_w += key_widths[c] + spec.key_gap + text_widths[c];
    }
    const min_title_w: usize = 10; // `╭─ Keys ─╮`
    const needed_w: usize = @max(min_title_w, content_w + 2 + spec.h_pad * 2);
    if (needed_w > term_w) return null;

    const box_w: u16 = @intCast(needed_w);
    const box_h: u16 = @intCast(needed_h);
    const box: Rect = .{
        .x = (term_w - box_w) / 2,
        .y = (term_h - box_h) / 2,
        .w = box_w,
        .h = box_h,
    };

    var col_x: [max_overlay_cols]u16 = undefined;
    var cursor_x: u16 = box.x + 1 + spec.h_pad;
    for (0..cols) |c| {
        col_x[c] = cursor_x;
        cursor_x += key_widths[c] + spec.key_gap + text_widths[c] + spec.col_gap;
    }

    var out: KeysOverlayLayout = .{
        .box = box,
        .cols = spec.cols,
        .rows = @intCast(rows),
        .use_short = spec.use_short,
    };
    const inner_top = box.y + 1 + spec.v_pad;
    for (bindings, 0..) |b, i| {
        const c = i / rows;
        const r = i % rows;
        const txt = if (spec.use_short) b.label else b.description;
        out.items_buf[out.items_len] = .{
            .x = col_x[c],
            .y = inner_top + @as(u16, @intCast(r)),
            .label_x = col_x[c] + key_widths[c] + spec.key_gap,
            .label_max_w = text_widths[c],
            .key = b.displayKey(),
            .text = txt,
        };
        out.items_len += 1;
    }
    return out;
}

/// Computes the centred `?` overlay box and item positions so every binding in
/// `bindings` appears inside `term_w × term_h`. Prefers one column with full
/// descriptions, then adds columns, then switches to short footer labels.
pub fn computeKeysOverlayLayout(
    bindings: []const KeyBinding,
    term_w: u16,
    term_h: u16,
) KeysOverlayLayout {
    std.debug.assert(bindings.len <= max_overlay_items);

    const Padding = struct { v: u16, h: u16, kg: u16, cg: u16 };
    const paddings = [_]Padding{
        .{ .v = 1, .h = 2, .kg = 2, .cg = 3 },
        .{ .v = 0, .h = 1, .kg = 1, .cg = 2 },
    };

    for ([_]bool{ false, true }) |use_short| {
        var cols: u8 = 1;
        while (cols <= max_overlay_cols) : (cols += 1) {
            for (paddings) |pad| {
                if (buildOverlayCandidate(bindings, .{
                    .use_short = use_short,
                    .cols = cols,
                    .v_pad = pad.v,
                    .h_pad = pad.h,
                    .key_gap = pad.kg,
                    .col_gap = pad.cg,
                }, term_w, term_h)) |layout| {
                    return layout;
                }
            }
        }
    }

    // Fallback for terminals smaller than 40x12: clamp the box inside the screen.
    const box_w = term_w;
    const box_h = term_h;
    return .{
        .box = .{ .x = 0, .y = 0, .w = box_w, .h = box_h },
        .cols = 1,
        .rows = 0,
        .use_short = true,
    };
}

pub const max_todo_items: usize = 200;
pub const max_done_today_items: usize = 100;
pub const max_notes_items: usize = 100;
pub const max_history_items: usize = 300;
pub const max_day_heading_bytes: usize = 24;
pub const max_note_timestamp_bytes: usize = 32;
pub const max_note_count_bytes: usize = 24;
pub const max_delete_prompt_bytes: usize = 96;
const max_prompt_title_bytes: usize = 40;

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

pub fn cardTitle(state: timer.State) []const u8 {
    return switch (state) {
        .idle => "Ready",
        .focus_running => "Focus",
        .rest_running => "Break",
        .focus_paused, .rest_paused => "Paused",
        .focus_expired => "Time's up",
        .rest_expired => "Break over",
    };
}

/// Formats the header date (for example `Sun 6 Dec`) using the injected
/// local-time conversion so tests remain deterministic.
pub fn formatHeaderDate(
    buf: *[max_day_heading_bytes]u8,
    now_ms: i64,
    lt: localtime.LocalTime,
) []const u8 {
    const day_num = lt.dayNumber(now_ms);
    const year = localtime.civilFromDays(day_num).year;
    return formatDayHeading(buf, day_num, year);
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

    pub fn inside(self: Rect, outer: Rect) bool {
        if (self.w == 0 or self.h == 0) return true;
        return self.x >= outer.x and self.y >= outer.y and
            self.x + self.w <= outer.x + outer.w and
            self.y + self.h <= outer.y + outer.h;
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
    digits_pos: ?struct { x: u16, y: u16, w: u16 } = null,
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
    label_x: u16,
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
    label_cols: u16,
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

    const bar_x = ox + 3;
    const label_x = right_edge -| in.label_cols;
    const bar_w = label_x -| (bar_x + 2);

    var layout: CardLayout = .{
        .outer = outer,
        .interior = interior,
        .particle_area = particle_area,
        .digits_pos = if (has_digits) .{ .x = dx, .y = d_top, .w = in.digits_cols } else null,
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
        .label_x = label_x,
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

    // Reserve the entire bottom interior row (progress bar + label, or Ready hint).
    layout.addOccupied(.{ .x = interior.x, .y = bottom_y, .w = interior.w, .h = 1 });

    return layout;
}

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

/// Formats a History day heading: `Yesterday` for the local day before
/// `today_day`, otherwise `formatDayHeading` against `today_day`'s year.
pub fn formatHistoryDayHeading(
    buf: *[max_day_heading_bytes]u8,
    day_number: i64,
    today_day: i64,
) []const u8 {
    if (day_number == today_day - 1) {
        return writeFixed(buf, "Yesterday", .{});
    }
    const today_year = localtime.civilFromDays(today_day).year;
    return formatDayHeading(buf, day_number, today_year);
}

/// Formats a note's `updated_at_ms` relative to `now_ms` in the injected local
/// timezone: `today 14:02`, `yesterday 09:10`, `Thu 4 Dec 09:15`, or
/// `Thu 4 Dec 2025 09:15` for other years.
pub fn formatNoteTimestamp(
    buf: *[max_note_timestamp_bytes]u8,
    timestamp_ms: i64,
    now_ms: i64,
    lt: localtime.LocalTime,
) []const u8 {
    const today = lt.dayNumber(now_ms);
    const note_day = lt.dayNumber(timestamp_ms);
    const tod = lt.timeOfDay(timestamp_ms);
    if (note_day == today) {
        return writeFixed(buf, "today {d:0>2}:{d:0>2}", .{ tod.hour, tod.minute });
    }
    if (note_day == today - 1) {
        return writeFixed(buf, "yesterday {d:0>2}:{d:0>2}", .{ tod.hour, tod.minute });
    }
    const today_year = localtime.civilFromDays(today).year;
    var day_buf: [max_day_heading_bytes]u8 = undefined;
    const day_str = formatDayHeading(&day_buf, note_day, today_year);
    return writeFixed(buf, "{s} {d:0>2}:{d:0>2}", .{ day_str, tod.hour, tod.minute });
}

/// Formats the right-aligned note count shown in the Notes breadcrumb header.
pub fn formatNoteCount(buf: *[max_note_count_bytes]u8, count: usize) []const u8 {
    return switch (count) {
        0 => writeFixed(buf, "No notes", .{}),
        1 => writeFixed(buf, "1 note", .{}),
        else => writeFixed(buf, "{d} notes", .{count}),
    };
}

/// Groups completed tasks (ordered newest `completed_at_ms` first) by local calendar day,
/// labelling `today_day - 1` as `Yesterday`. Caller owns the returned slice.
pub fn groupHistoryByDay(
    allocator: std.mem.Allocator,
    rows: []const store.TaskRow,
    lt: localtime.LocalTime,
    today_day: i64,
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
            const h = formatHistoryDayHeading(&groups[g].heading_buf, day, today_day);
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
    focus_minutes: u16,
    rest_minutes: u16,
    interval_minutes: u16 = 0,
    countdown_buf: [timer.max_formatted_len]u8 = undefined,
    countdown_len: usize = 0,
    status_buf: [32]u8 = undefined,
    status_len: usize = 0,
    durations_buf: [48]u8 = undefined,
    durations_len: usize = 0,
    message: []const u8,

    pub fn countdownText(self: *const Model) ?[]const u8 {
        if (self.countdown_len == 0) return null;
        return self.countdown_buf[0..self.countdown_len];
    }

    pub fn statusText(self: *const Model) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn durationsText(self: *const Model) []const u8 {
        return self.durations_buf[0..self.durations_len];
    }
};

pub fn formatReadyHint(buf: *[64]u8, focus_min: u16, rest_min: u16) []const u8 {
    return writeFixed(
        buf,
        "Space starts a {d} min focus · b a {d} min break",
        .{ focus_min, rest_min },
    );
}

pub fn formatIntervalLabel(buf: *[16]u8, minutes: u16) []const u8 {
    return writeFixed(buf, "of {d}m", .{minutes});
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

    const focus_min: u16 = @intCast(@divExact(durations.focus_ms, timer.ms_per_minute));
    const rest_min: u16 = @intCast(@divExact(durations.rest_ms, timer.ms_per_minute));
    const interval_min: u16 = switch (snapshot.timer) {
        .idle => 0,
        .running => |r| @intCast(@divExact(r.interval_ms, timer.ms_per_minute)),
        .paused => |p| @intCast(@divExact(p.interval_ms, timer.ms_per_minute)),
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
        .focus_minutes = focus_min,
        .rest_minutes = rest_min,
        .interval_minutes = interval_min,
        .message = message orelse "",
    };

    const countdown_slice: []const u8 = switch (state) {
        .idle => "",
        .focus_running, .focus_paused, .rest_running, .rest_paused => timer.formatRemaining(
            &model.countdown_buf,
            remaining_ms,
        ),
        .focus_expired, .rest_expired => timer.formatRemaining(&model.countdown_buf, 0),
    };
    model.countdown_len = countdown_slice.len;

    const status_slice = switch (state) {
        .idle => writeFixed(&model.status_buf, "Idle", .{}),
        .focus_running => writeFixed(&model.status_buf, "Focus  {s}", .{countdown_slice}),
        .focus_paused => writeFixed(&model.status_buf, "Paused  {s}", .{countdown_slice}),
        .focus_expired => writeFixed(&model.status_buf, "Time's up", .{}),
        .rest_running => writeFixed(&model.status_buf, "Break  {s}", .{countdown_slice}),
        .rest_paused => writeFixed(&model.status_buf, "Paused  Break  {s}", .{countdown_slice}),
        .rest_expired => writeFixed(&model.status_buf, "Break over", .{}),
    };
    model.status_len = status_slice.len;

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

    const day28 = localtime.daysFromCivil(2026, 11, 28);
    const groups = try groupHistoryByDay(std.testing.allocator, &rows, lt, day28);
    defer std.testing.allocator.free(groups);

    const Want = struct {
        day: i64,
        heading: []const u8,
        start: usize,
        len: usize,
    };
    const expected = [_]Want{
        .{ .day = day27, .heading = "Yesterday", .start = 0, .len = 2 },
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

    const empty = try groupHistoryByDay(std.testing.allocator, &.{}, lt, day28);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "formatNoteTimestamp handles today, yesterday across midnight and New Year, and earlier dates" {
    const utcMs = struct {
        fn make(year: i32, month: u8, day: u8, hour: u8, min: u8) i64 {
            return localtime.daysFromCivil(year, month, day) * localtime.ms_per_day +
                @as(i64, hour) * localtime.ms_per_hour +
                @as(i64, min) * localtime.ms_per_minute;
        }
    }.make;

    // Europe/Paris is UTC+1 in winter: 2026-12-06 00:15 local is 2026-12-05 23:15 UTC.
    {
        const tz = localtime.TzGuard.set("Europe/Paris");
        defer tz.restore();
        const lt = localtime.LocalTime.system;
        var buf: [max_note_timestamp_bytes]u8 = undefined;

        const now_afternoon = utcMs(2026, 12, 6, 15, 0); // 16:00 local on Sun 6 Dec 2026
        try std.testing.expectEqualStrings(
            "today 14:02",
            formatNoteTimestamp(&buf, utcMs(2026, 12, 6, 13, 2), now_afternoon, lt),
        );
        try std.testing.expectEqualStrings(
            "yesterday 09:10",
            formatNoteTimestamp(&buf, utcMs(2026, 12, 5, 8, 10), now_afternoon, lt),
        );
        try std.testing.expectEqualStrings(
            "Fri 4 Dec 09:15",
            formatNoteTimestamp(&buf, utcMs(2026, 12, 4, 8, 15), now_afternoon, lt),
        );
        try std.testing.expectEqualStrings(
            "Thu 4 Dec 2025 09:15",
            formatNoteTimestamp(&buf, utcMs(2025, 12, 4, 8, 15), now_afternoon, lt),
        );

        // Across local midnight while UTC is still 2026-12-05:
        // 23:15 UTC = 00:15 local (6 Dec), 22:50 UTC = 23:50 local (5 Dec).
        const just_after_midnight = utcMs(2026, 12, 5, 23, 15);
        const just_before_midnight = utcMs(2026, 12, 5, 22, 50);
        try std.testing.expectEqualStrings(
            "yesterday 23:50",
            formatNoteTimestamp(&buf, just_before_midnight, just_after_midnight, lt),
        );

        // Across New Year: 31 Dec 2025 23:45 local viewed on 1 Jan 2026 00:30 local
        // must read `yesterday 23:45`, while 30 Dec 2025 includes the year.
        const new_year_now = utcMs(2025, 12, 31, 23, 30); // 2026-01-01 00:30 local
        const dec31 = utcMs(2025, 12, 31, 22, 45); // 2025-12-31 23:45 local
        const dec30 = utcMs(2025, 12, 30, 17, 0); // 2025-12-30 18:00 local
        try std.testing.expectEqualStrings(
            "yesterday 23:45",
            formatNoteTimestamp(&buf, dec31, new_year_now, lt),
        );
        try std.testing.expectEqualStrings(
            "Tue 30 Dec 2025 18:00",
            formatNoteTimestamp(&buf, dec30, new_year_now, lt),
        );

        // History heading across New Year also labels 31 Dec as Yesterday.
        var hbuf: [max_day_heading_bytes]u8 = undefined;
        const jan1_day = lt.dayNumber(new_year_now);
        try std.testing.expectEqualStrings(
            "Yesterday",
            formatHistoryDayHeading(&hbuf, lt.dayNumber(dec31), jan1_day),
        );
        try std.testing.expectEqualStrings(
            "Tue 30 Dec 2025",
            formatHistoryDayHeading(&hbuf, lt.dayNumber(dec30), jan1_day),
        );
    }

    var cbuf: [max_note_count_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("No notes", formatNoteCount(&cbuf, 0));
    try std.testing.expectEqualStrings("1 note", formatNoteCount(&cbuf, 1));
    try std.testing.expectEqualStrings("3 notes", formatNoteCount(&cbuf, 3));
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

test "fitMainHints keeps every applicable hint in group order without overflowing" {
    const StateExpect = struct { state: timer.State, state_hints: []const Hint };
    const states = [_]StateExpect{
        .{
            .state = .focus_running,
            .state_hints = &.{
                .{ .key = "Space/p", .label = "pause" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .focus_paused,
            .state_hints = &.{
                .{ .key = "Space/p", .label = "resume" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .rest_running,
            .state_hints = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "p", .label = "pause" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .rest_paused,
            .state_hints = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "p", .label = "resume" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .idle,
            .state_hints = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "b", .label = "break" },
            },
        },
        .{
            .state = .focus_expired,
            .state_hints = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "b", .label = "break" },
                .{ .key = "s", .label = "stop" },
            },
        },
        .{
            .state = .rest_expired,
            .state_hints = &.{
                .{ .key = "Space", .label = "focus" },
                .{ .key = "b", .label = "break" },
                .{ .key = "s", .label = "stop" },
            },
        },
    };

    const group_a_tail = [_]Hint{
        .{ .key = "m", .label = "motion" },
        .{ .key = "t", .label = "settings" },
    };
    const group_b = [_]Hint{
        .{ .key = "j/k", .label = "move" },
        .{ .key = "Enter", .label = "pick" },
        .{ .key = "a", .label = "add" },
        .{ .key = "e", .label = "edit" },
        .{ .key = "d", .label = "done" },
        .{ .key = "x", .label = "del" },
        .{ .key = "n", .label = "notes" },
        .{ .key = "h", .label = "history" },
    };
    const want_right = [_]Hint{
        .{ .key = "?", .label = "keys" },
        .{ .key = "q", .label = "quit" },
    };

    for (states) |entry| {
        var want_left: [16]Hint = undefined;
        var wn: usize = 0;
        for (entry.state_hints) |h| {
            want_left[wn] = h;
            wn += 1;
        }
        for (group_a_tail) |h| {
            want_left[wn] = h;
            wn += 1;
        }
        const group_a_len = wn;
        for (group_b) |h| {
            want_left[wn] = h;
            wn += 1;
        }

        for ([_]usize{ 78, 58, 48 }) |w| {
            const wrapped = fitMainHints(entry.state, w);
            if (w == 78) try std.testing.expectEqual(@as(usize, 2), wrapped.rows().len);
            try std.testing.expectEqualDeep(&want_right, wrapped.rows()[0].right());

            var got_left: [16]Hint = undefined;
            var gn: usize = 0;
            var group_b_starts_new_row = false;
            for (wrapped.rows(), 0..) |row, ri| {
                try std.testing.expect(row.totalWidth() <= w);
                if (ri > 0) try std.testing.expectEqual(@as(usize, 0), row.right().len);
                if (gn == group_a_len and ri > 0 and row.left().len > 0) {
                    group_b_starts_new_row = true;
                }
                for (row.left()) |h| {
                    got_left[gn] = h;
                    gn += 1;
                }
            }
            try std.testing.expect(group_b_starts_new_row);
            try std.testing.expectEqualDeep(want_left[0..wn], got_left[0..gn]);
        }
    }
}

test "fitNotesHints and fitHistoryHints wrap without dropping and keep ? keys and Esc/q back" {
    const want_right = [_]Hint{
        .{ .key = "?", .label = "keys" },
        .{ .key = "Esc/q", .label = "back" },
    };
    const want_notes_left = [_]Hint{
        .{ .key = "a", .label = "add" },
        .{ .key = "e", .label = "edit" },
        .{ .key = "x", .label = "del" },
        .{ .key = "j/k", .label = "move" },
    };
    const want_history_left = [_]Hint{
        .{ .key = "Enter", .label = "reopen" },
        .{ .key = "j/k", .label = "move" },
    };

    for ([_]usize{ 78, 58, 48, 30 }) |w| {
        const n = fitNotesHints(w);
        try std.testing.expectEqualDeep(&want_right, n.rows()[0].right());
        var got_n: [8]Hint = undefined;
        var ni: usize = 0;
        for (n.rows()) |row| {
            try std.testing.expect(row.totalWidth() <= w);
            for (row.left()) |h| {
                got_n[ni] = h;
                ni += 1;
            }
        }
        try std.testing.expectEqualDeep(&want_notes_left, got_n[0..ni]);

        const h = fitHistoryHints(w);
        try std.testing.expectEqualDeep(&want_right, h.rows()[0].right());
        var got_h: [8]Hint = undefined;
        var hi: usize = 0;
        for (h.rows()) |row| {
            try std.testing.expect(row.totalWidth() <= w);
            for (row.left()) |item| {
                got_h[hi] = item;
                hi += 1;
            }
        }
        try std.testing.expectEqualDeep(&want_history_left, got_h[0..hi]);
    }
}

test "computeKeysOverlayLayout fits every binding inside the screen from 80x24 down to 40x12" {
    const Size = struct { w: u16, h: u16 };
    const sizes = [_]Size{
        .{ .w = 80, .h = 24 },
        .{ .w = 60, .h = 20 },
        .{ .w = 50, .h = 16 },
        .{ .w = 40, .h = 12 },
    };
    const sets = [_][]const KeyBinding{
        &main_key_bindings,
        &notes_key_bindings,
        &history_key_bindings,
    };

    for (sets) |bindings| {
        for (sizes) |sz| {
            const layout = computeKeysOverlayLayout(bindings, sz.w, sz.h);
            const screen: Rect = .{ .x = 0, .y = 0, .w = sz.w, .h = sz.h };
            try std.testing.expect(layout.box.inside(screen));
            try std.testing.expectEqual(bindings.len, layout.items().len);

            const inner_left = layout.box.x + 1;
            const inner_right = layout.box.x + layout.box.w - 1;
            const inner_top = layout.box.y + 1;
            const inner_bottom = layout.box.y + layout.box.h - 1;

            for (layout.items(), 0..) |item, i| {
                try std.testing.expectEqualStrings(bindings[i].displayKey(), item.key);
                try std.testing.expect(item.y >= inner_top and item.y < inner_bottom);
                try std.testing.expect(item.x >= inner_left);
                try std.testing.expect(item.label_x >= item.x + item.key.len + 1);
                try std.testing.expect(item.label_x + item.text.len <= inner_right);
                // Ensure no two items on the same row overlap.
                for (layout.items()[i + 1 ..]) |other| {
                    if (other.y != item.y) continue;
                    const item_end = item.label_x + item.text.len;
                    const other_end = other.label_x + other.text.len;
                    try std.testing.expect(item_end < other.x or other_end < item.x);
                }
            }
        }
    }

    // Main at 80x24 uses a single column with full descriptions; 50x16 switches to
    // multiple columns and still includes the last binding (`q, Ctrl-C`).
    const wide_main = computeKeysOverlayLayout(&main_key_bindings, 80, 24);
    try std.testing.expectEqual(@as(u8, 1), wide_main.cols);
    try std.testing.expect(!wide_main.use_short);

    const compact_main = computeKeysOverlayLayout(&main_key_bindings, 50, 16);
    try std.testing.expect(compact_main.cols >= 2);
    try std.testing.expectEqualStrings("q, Ctrl-C", compact_main.items()[compact_main.items().len - 1].key);
}

test "form and delete confirmation footers wrap without dropping and right-align Ctrl-C quit" {
    const want_right = [_]Hint{.{ .key = "Ctrl-C", .label = "quit" }};
    const Case = struct {
        fit: *const fn (usize) WrappedHints,
        want_left: []const Hint,
    };
    const cases = [_]Case{
        .{
            .fit = fitTitleInputHints,
            .want_left = &.{
                .{ .key = "Enter", .label = "save" },
                .{ .key = "Esc", .label = "cancel" },
            },
        },
        .{
            .fit = fitSettingsHints,
            .want_left = &.{
                .{ .key = "Tab/↑↓", .label = "next" },
                .{ .key = "←/→/Space", .label = "switch" },
                .{ .key = "Enter", .label = "save" },
                .{ .key = "Esc", .label = "cancel" },
            },
        },
        .{
            .fit = fitConfirmDeleteHints,
            .want_left = &.{
                .{ .key = "y", .label = "delete" },
                .{ .key = "any other key", .label = "cancel" },
            },
        },
    };

    for (cases) |c| {
        for ([_]usize{ 78, 58, 48 }) |w| {
            const wrapped = c.fit(w);
            try std.testing.expectEqualDeep(&want_right, wrapped.rows()[0].right());
            var got: [8]Hint = undefined;
            var n: usize = 0;
            for (wrapped.rows(), 0..) |row, ri| {
                try std.testing.expect(row.totalWidth() <= w);
                if (ri > 0) try std.testing.expectEqual(@as(usize, 0), row.right().len);
                for (row.left()) |h| {
                    got[n] = h;
                    n += 1;
                }
            }
            try std.testing.expectEqualDeep(c.want_left, got[0..n]);
        }
    }

    // Verify UTF-8 arrow display widths keep Settings on 1 row at 78 cols and 2 rows at 58 and 48.
    try std.testing.expectEqual(@as(usize, 1), fitSettingsHints(78).rows().len);
    try std.testing.expectEqual(@as(usize, 2), fitSettingsHints(58).rows().len);
    try std.testing.expectEqual(@as(usize, 2), fitSettingsHints(48).rows().len);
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
            .label_cols = 6,
            .current_selected = true,
        },
        .{
            .term_w = 60,
            .term_h = 20,
            .digits_cols = 23,
            .title_cols = 50,
            .sub_cols = 40,
            .label_cols = 7,
            .current_selected = false,
        },
        .{
            .term_w = 100,
            .term_h = 30,
            .digits_cols = 0,
            .title_cols = 20,
            .sub_cols = 30,
            .label_cols = 0,
            .current_selected = true,
        },
    };

    for (cases) |c| {
        const card = computeCardLayout(c);
        for (card.occupied()) |rect| {
            try std.testing.expect(rect.inside(card.interior));
        }
        // Bottom row is always occupied.
        try std.testing.expect(card.isOccupied(card.interior.x, card.bottom_y));
        try std.testing.expect(card.isOccupied(
            card.interior.x + card.interior.w - 1,
            card.bottom_y,
        ));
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
            try std.testing.expect(card.isOccupied(dp.x + dp.w - 1, dp.y + 2));
        }
    }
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
