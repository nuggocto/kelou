const std = @import("std");
const task = @import("task.zig");
const timer_mod = @import("timer.zig");

const State = timer_mod.State;

/// Separator used in bar text. `·` (U+00B7) is 2 bytes in UTF-8, so " · " is 4 bytes.
const sep = " · ";

/// Worst-case length is `focus_paused`: "Paused · 3:00:00 · <256-byte title>" (277 bytes).
pub const max_text_len: usize =
    "Paused".len + sep.len + timer_mod.max_formatted_len + sep.len + task.max_title_bytes;

pub const Display = struct {
    text: []const u8,
    classes: []const []const u8,
};

const classes_idle = [_][]const u8{"idle"};
const classes_focus_running = [_][]const u8{ "focus", "running" };
const classes_focus_paused = [_][]const u8{ "focus", "paused" };
const classes_focus_expired = [_][]const u8{ "focus", "expired" };
const classes_rest_running = [_][]const u8{ "break", "running" };
const classes_rest_paused = [_][]const u8{ "break", "paused" };
const classes_rest_expired = [_][]const u8{ "break", "expired" };

/// Renders the Waybar/status text and CSS classes for the current timer state.
/// The returned `text` slice points into `buf`.
pub fn render(
    buf: *[max_text_len]u8,
    state: State,
    remaining_ms: i64,
    title: ?[]const u8,
) Display {
    var time_buf: [timer_mod.max_formatted_len]u8 = undefined;
    var len: usize = 0;

    return switch (state) {
        .idle => .{
            .text = buf[0..0],
            .classes = &classes_idle,
        },
        .focus_running => {
            const task_title = requireTitle(title);
            const time_str = timer_mod.formatRemaining(&time_buf, remaining_ms);
            append(buf, &len, time_str);
            append(buf, &len, sep);
            append(buf, &len, task_title);
            return .{
                .text = buf[0..len],
                .classes = &classes_focus_running,
            };
        },
        .focus_paused => {
            const task_title = requireTitle(title);
            const time_str = timer_mod.formatRemaining(&time_buf, remaining_ms);
            append(buf, &len, "Paused");
            append(buf, &len, sep);
            append(buf, &len, time_str);
            append(buf, &len, sep);
            append(buf, &len, task_title);
            return .{
                .text = buf[0..len],
                .classes = &classes_focus_paused,
            };
        },
        .focus_expired => {
            const task_title = requireTitle(title);
            append(buf, &len, "Time's up");
            append(buf, &len, sep);
            append(buf, &len, task_title);
            return .{
                .text = buf[0..len],
                .classes = &classes_focus_expired,
            };
        },
        .rest_running => {
            const time_str = timer_mod.formatRemaining(&time_buf, remaining_ms);
            append(buf, &len, "Break");
            append(buf, &len, sep);
            append(buf, &len, time_str);
            return .{
                .text = buf[0..len],
                .classes = &classes_rest_running,
            };
        },
        .rest_paused => {
            const time_str = timer_mod.formatRemaining(&time_buf, remaining_ms);
            append(buf, &len, "Paused");
            append(buf, &len, sep);
            append(buf, &len, "Break");
            append(buf, &len, sep);
            append(buf, &len, time_str);
            return .{
                .text = buf[0..len],
                .classes = &classes_rest_paused,
            };
        },
        .rest_expired => {
            append(buf, &len, "Break over");
            return .{
                .text = buf[0..len],
                .classes = &classes_rest_expired,
            };
        },
    };
}

fn requireTitle(title: ?[]const u8) []const u8 {
    std.debug.assert(title != null);
    const value = title.?;
    std.debug.assert(value.len <= task.max_title_bytes);
    return value;
}

fn append(buf: []u8, len: *usize, slice: []const u8) void {
    std.debug.assert(len.* + slice.len <= buf.len);
    @memcpy(buf[len.*..][0..slice.len], slice);
    len.* += slice.len;
}

test "render matches every row of the Waybar table" {
    const title = "Fix keyboard navigation";
    const focus_rem_ms = 18 * timer_mod.ms_per_minute + 42 * timer_mod.ms_per_second;
    const rest_rem_ms = 4 * timer_mod.ms_per_minute + 12 * timer_mod.ms_per_second;

    const Case = struct {
        state: State,
        remaining_ms: i64,
        title: ?[]const u8,
        expected_text: []const u8,
        expected_classes: []const []const u8,
    };

    const cases = [_]Case{
        .{
            .state = .idle,
            .remaining_ms = 0,
            .title = null,
            .expected_text = "",
            .expected_classes = &.{"idle"},
        },
        .{
            .state = .focus_running,
            .remaining_ms = focus_rem_ms,
            .title = title,
            .expected_text = "18:42 · Fix keyboard navigation",
            .expected_classes = &.{ "focus", "running" },
        },
        .{
            .state = .focus_paused,
            .remaining_ms = focus_rem_ms,
            .title = title,
            .expected_text = "Paused · 18:42 · Fix keyboard navigation",
            .expected_classes = &.{ "focus", "paused" },
        },
        .{
            .state = .focus_expired,
            .remaining_ms = 0,
            .title = title,
            .expected_text = "Time's up · Fix keyboard navigation",
            .expected_classes = &.{ "focus", "expired" },
        },
        .{
            .state = .rest_running,
            .remaining_ms = rest_rem_ms,
            .title = null,
            .expected_text = "Break · 04:12",
            .expected_classes = &.{ "break", "running" },
        },
        .{
            .state = .rest_paused,
            .remaining_ms = rest_rem_ms,
            .title = null,
            .expected_text = "Paused · Break · 04:12",
            .expected_classes = &.{ "break", "paused" },
        },
        .{
            .state = .rest_expired,
            .remaining_ms = 0,
            .title = null,
            .expected_text = "Break over",
            .expected_classes = &.{ "break", "expired" },
        },
    };

    var buf: [max_text_len]u8 = undefined;
    for (cases) |case| {
        const display = render(&buf, case.state, case.remaining_ms, case.title);
        try std.testing.expectEqualStrings(case.expected_text, display.text);
        try std.testing.expectEqualDeep(case.expected_classes, display.classes);
    }
}

test "render fits maximum 256-byte title and 180-minute paused timer" {
    const long_title: [task.max_title_bytes]u8 = @splat('a');
    var buf: [max_text_len]u8 = undefined;

    const display = render(&buf, .focus_paused, timer_mod.max_duration_ms, &long_title);
    try std.testing.expectEqual(max_text_len, display.text.len);
    try std.testing.expect(std.mem.startsWith(u8, display.text, "Paused · 3:00:00 · "));
    try std.testing.expect(std.mem.endsWith(u8, display.text, &long_title));
}
