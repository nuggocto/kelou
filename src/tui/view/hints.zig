//! Fits keyboard hints into the space available below the active screen.

const std = @import("std");

const timer = @import("../../core/timer.zig");

pub const hint_gap: usize = 3;
pub const max_hints_per_row: usize = 12;
pub const max_footer_rows: usize = 16;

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

pub const HintRow = struct {
    items_buf: [max_hints_per_row]Hint = undefined,
    len: usize = 0,

    pub fn items(self: *const HintRow) []const Hint {
        return self.items_buf[0..self.len];
    }

    pub fn width(self: *const HintRow) usize {
        return hintsWidth(self.items());
    }

    fn append(self: *HintRow, item: Hint) void {
        std.debug.assert(self.len < max_hints_per_row);
        self.items_buf[self.len] = item;
        self.len += 1;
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

fn hintsWidth(items: []const Hint) usize {
    if (items.len == 0) return 0;
    var total: usize = 0;
    for (items, 0..) |item, i| {
        if (i > 0) total += hint_gap;
        total += item.width();
    }
    return total;
}

fn wrapSliceIntoRows(
    out: *WrappedHints,
    items: []const Hint,
    max_width: usize,
) void {
    if (items.len == 0) return;

    var idx: usize = 0;
    while (idx < items.len) {
        const row = out.pushRow();
        var used: usize = 0;
        while (idx < items.len) : (idx += 1) {
            const item = items[idx];
            const add = if (row.len == 0) item.width() else hint_gap + item.width();
            if (row.len > 0 and used + add > max_width) break;
            row.append(item);
            used += add;
        }
    }
}

fn wrapHintGroups(
    group_a: []const Hint,
    group_b: []const Hint,
    max_width: usize,
) WrappedHints {
    var out: WrappedHints = .{};
    wrapSliceIntoRows(&out, group_a, max_width);
    wrapSliceIntoRows(&out, group_b, max_width);
    return out;
}

/// Lays out main-view key hints into fixed-capacity rows without dropping any
/// hint: Group A (state keys, `m motion`, `t settings`, `q quit`) on row 0,
/// and Group B (`j/k` through `h history`) starting on a new row, wrapping at
/// hint boundaries when narrow.
pub fn fitMainHints(state: timer.State, max_width: usize) WrappedHints {
    const focus: Hint = .{ .key = "Space", .label = "focus" };
    const rest: Hint = .{ .key = "b", .label = "break" };
    const stop: Hint = .{ .key = "s", .label = "stop" };
    const common = [_]Hint{
        .{ .key = "m", .label = "motion" },
        .{ .key = "t", .label = "settings" },
        .{ .key = "q", .label = "quit" },
    };
    const group_a: []const Hint = switch (state) {
        .focus_running => &([_]Hint{ .{ .key = "Space/p", .label = "pause" }, stop } ++ common),
        .focus_paused => &([_]Hint{ .{ .key = "Space/p", .label = "resume" }, stop } ++ common),
        .rest_running => &([_]Hint{ focus, .{ .key = "p", .label = "pause" }, stop } ++ common),
        .rest_paused => &([_]Hint{ focus, .{ .key = "p", .label = "resume" }, stop } ++ common),
        .focus_expired, .rest_expired => &([_]Hint{ focus, rest, stop } ++ common),
        .idle => &([_]Hint{ focus, rest } ++ common),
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

    return wrapHintGroups(group_a, &group_b, max_width);
}

/// Lays out Notes-view key hints inline without dropping any hint.
pub fn fitNotesHints(max_width: usize) WrappedHints {
    const items = [_]Hint{
        .{ .key = "a", .label = "add" },
        .{ .key = "e", .label = "edit" },
        .{ .key = "x", .label = "del" },
        .{ .key = "j/k", .label = "move" },
        .{ .key = "Esc/q", .label = "back" },
    };
    return wrapHintGroups(&items, &.{}, max_width);
}

/// Lays out History-view key hints inline without dropping any hint.
pub fn fitHistoryHints(max_width: usize) WrappedHints {
    const items = [_]Hint{
        .{ .key = "Enter", .label = "reopen" },
        .{ .key = "j/k", .label = "move" },
        .{ .key = "Esc/q", .label = "back" },
    };
    return wrapHintGroups(&items, &.{}, max_width);
}

/// Lays out New task / Edit title key hints inline.
pub fn fitTitleInputHints(max_width: usize) WrappedHints {
    const items = [_]Hint{
        .{ .key = "Enter", .label = "save" },
        .{ .key = "Esc", .label = "cancel" },
        .{ .key = "Ctrl-C", .label = "quit" },
    };
    return wrapHintGroups(&items, &.{}, max_width);
}

/// Lays out Settings key hints inline.
pub fn fitSettingsHints(max_width: usize) WrappedHints {
    const items = [_]Hint{
        .{ .key = "Tab/↑↓", .label = "next" },
        .{ .key = "←/→/Space", .label = "switch" },
        .{ .key = "Enter", .label = "save" },
        .{ .key = "Esc", .label = "cancel" },
        .{ .key = "Ctrl-C", .label = "quit" },
    };
    return wrapHintGroups(&items, &.{}, max_width);
}

/// Lays out delete-confirmation key hints inline (`y` deletes; any other key cancels).
pub fn fitConfirmDeleteHints(max_width: usize) WrappedHints {
    const items = [_]Hint{
        .{ .key = "y", .label = "delete" },
        .{ .key = "any other key", .label = "cancel" },
        .{ .key = "Ctrl-C", .label = "quit" },
    };
    return wrapHintGroups(&items, &.{}, max_width);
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
        .{ .key = "q", .label = "quit" },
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

    for (states) |entry| {
        var want: [16]Hint = undefined;
        var wn: usize = 0;
        for (entry.state_hints) |h| {
            want[wn] = h;
            wn += 1;
        }
        for (group_a_tail) |h| {
            want[wn] = h;
            wn += 1;
        }
        const group_a_len = wn;
        for (group_b) |h| {
            want[wn] = h;
            wn += 1;
        }

        for ([_]usize{ 78, 58, 48 }) |w| {
            const wrapped = fitMainHints(entry.state, w);
            if (w == 78) try std.testing.expectEqual(@as(usize, 2), wrapped.rows().len);

            var got: [16]Hint = undefined;
            var gn: usize = 0;
            var group_b_starts_new_row = false;
            for (wrapped.rows(), 0..) |row, ri| {
                try std.testing.expect(row.width() <= w);
                if (gn == group_a_len and ri > 0 and row.items().len > 0) {
                    group_b_starts_new_row = true;
                }
                for (row.items()) |h| {
                    got[gn] = h;
                    gn += 1;
                }
            }
            try std.testing.expect(group_b_starts_new_row);
            try std.testing.expectEqualDeep(want[0..wn], got[0..gn]);
        }
    }
}

test "fitNotesHints and fitHistoryHints wrap without dropping and include Esc/q back inline" {
    const want_notes = [_]Hint{
        .{ .key = "a", .label = "add" },
        .{ .key = "e", .label = "edit" },
        .{ .key = "x", .label = "del" },
        .{ .key = "j/k", .label = "move" },
        .{ .key = "Esc/q", .label = "back" },
    };
    const want_history = [_]Hint{
        .{ .key = "Enter", .label = "reopen" },
        .{ .key = "j/k", .label = "move" },
        .{ .key = "Esc/q", .label = "back" },
    };

    for ([_]usize{ 78, 58, 48, 30 }) |w| {
        const n = fitNotesHints(w);
        var got_n: [8]Hint = undefined;
        var ni: usize = 0;
        for (n.rows()) |row| {
            try std.testing.expect(row.width() <= w);
            for (row.items()) |h| {
                got_n[ni] = h;
                ni += 1;
            }
        }
        try std.testing.expectEqualDeep(&want_notes, got_n[0..ni]);

        const h = fitHistoryHints(w);
        var got_h: [8]Hint = undefined;
        var hi: usize = 0;
        for (h.rows()) |row| {
            try std.testing.expect(row.width() <= w);
            for (row.items()) |item| {
                got_h[hi] = item;
                hi += 1;
            }
        }
        try std.testing.expectEqualDeep(&want_history, got_h[0..hi]);
    }
}

test "form and delete confirmation footers wrap without dropping and include Ctrl-C quit inline" {
    const Case = struct {
        fit: *const fn (usize) WrappedHints,
        want: []const Hint,
    };
    const cases = [_]Case{
        .{
            .fit = fitTitleInputHints,
            .want = &.{
                .{ .key = "Enter", .label = "save" },
                .{ .key = "Esc", .label = "cancel" },
                .{ .key = "Ctrl-C", .label = "quit" },
            },
        },
        .{
            .fit = fitSettingsHints,
            .want = &.{
                .{ .key = "Tab/↑↓", .label = "next" },
                .{ .key = "←/→/Space", .label = "switch" },
                .{ .key = "Enter", .label = "save" },
                .{ .key = "Esc", .label = "cancel" },
                .{ .key = "Ctrl-C", .label = "quit" },
            },
        },
        .{
            .fit = fitConfirmDeleteHints,
            .want = &.{
                .{ .key = "y", .label = "delete" },
                .{ .key = "any other key", .label = "cancel" },
                .{ .key = "Ctrl-C", .label = "quit" },
            },
        },
    };

    for (cases) |c| {
        for ([_]usize{ 78, 58, 48 }) |w| {
            const wrapped = c.fit(w);
            var got: [8]Hint = undefined;
            var n: usize = 0;
            for (wrapped.rows()) |row| {
                try std.testing.expect(row.width() <= w);
                for (row.items()) |h| {
                    got[n] = h;
                    n += 1;
                }
            }
            try std.testing.expectEqualDeep(c.want, got[0..n]);
        }
    }

    // Verify UTF-8 arrow display widths keep Settings on 1 row at 78 cols and 2 rows at 58 and 48.
    try std.testing.expectEqual(@as(usize, 1), fitSettingsHints(78).rows().len);
    try std.testing.expectEqual(@as(usize, 2), fitSettingsHints(58).rows().len);
    try std.testing.expectEqual(@as(usize, 2), fitSettingsHints(48).rows().len);
}
