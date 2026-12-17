const std = @import("std");

const task = @import("../core/task.zig");
const timer_mod = @import("../core/timer.zig");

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
