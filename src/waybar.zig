const std = @import("std");
const bar = @import("bar.zig");
const task = @import("task.zig");

const error_prefix = "Kelou: ";
const error_classes = [_][]const u8{"error"};

/// Fixed JSON overhead: keys, punctuation, newline, and the longest class list
/// (`["focus","running"]` / `["focus","expired"]`).
const json_framing_bytes =
    "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"focus\",\"running\"]}\n".len;

/// Worst-case single JSON line: a 277-byte text (`bar.max_text_len`) and a
/// 256-byte tooltip (`task.max_title_bytes`), each potentially escaped to
/// `\u00XX` (6 bytes per input byte), plus fixed JSON framing.
pub const max_line_bytes: usize =
    bar.max_text_len * 6 + task.max_title_bytes * 6 + json_framing_bytes;

pub const Error = error{
    BufferTooSmall,
};

const Payload = struct {
    text: []const u8,
    tooltip: []const u8,
    class: []const []const u8,
};

/// Serializes one Waybar JSON line (`{"text":...,"tooltip":...,"class":[...]}\n`)
/// into `buf` using `std.json.Stringify`.
pub fn formatLine(
    buf: *[max_line_bytes]u8,
    display: bar.Display,
    tooltip: []const u8,
) Error![]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    const payload: Payload = .{
        .text = display.text,
        .tooltip = tooltip,
        .class = display.classes,
    };

    std.json.Stringify.value(payload, .{}, &writer) catch return error.BufferTooSmall;
    writer.writeByte('\n') catch return error.BufferTooSmall;
    return writer.buffered();
}

/// Serializes the Waybar error payload: text `Kelou: <reason>`, tooltip with
/// the same reason, and class `["error"]`.
pub fn formatError(buf: *[max_line_bytes]u8, reason: []const u8) Error![]const u8 {
    var text_buf: [bar.max_text_len]u8 = undefined;
    if (error_prefix.len + reason.len > text_buf.len) return error.BufferTooSmall;

    @memcpy(text_buf[0..error_prefix.len], error_prefix);
    @memcpy(text_buf[error_prefix.len..][0..reason.len], reason);
    const text = text_buf[0 .. error_prefix.len + reason.len];

    return formatLine(buf, .{
        .text = text,
        .classes = &error_classes,
    }, reason);
}

fn expectJson(line: []const u8, text: []const u8, tip: []const u8, cls: []const []const u8) !void {
    try std.testing.expect(line.len > 0 and line[line.len - 1] == '\n');
    const body = line[0 .. line.len - 1];
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, body, '\n'));
    const parsed = try std.json.parseFromSlice(Payload, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(text, parsed.value.text);
    try std.testing.expectEqualStrings(tip, parsed.value.tooltip);
    try std.testing.expectEqualDeep(cls, parsed.value.class);
}

test "bar and waybar format every state, error, and escaped JSON cleanly" {
    const timer = @import("timer.zig");
    const t = "Fix nav";
    const f_ms = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
    const r_ms = 4 * timer.ms_per_minute + 12 * timer.ms_per_second;

    const Case = struct { timer.State, i64, ?[]const u8, []const u8, []const []const u8 };
    const cases = [_]Case{
        .{ .idle, 0, null, "", &.{"idle"} },
        .{ .focus_running, f_ms, t, "18:42 · Fix nav", &.{ "focus", "running" } },
        .{ .focus_paused, f_ms, t, "Paused · 18:42 · Fix nav", &.{ "focus", "paused" } },
        .{ .focus_expired, 0, t, "Time's up · Fix nav", &.{ "focus", "expired" } },
        .{ .rest_running, r_ms, null, "Break · 04:12", &.{ "break", "running" } },
        .{ .rest_paused, r_ms, null, "Paused · Break · 04:12", &.{ "break", "paused" } },
        .{ .rest_expired, 0, null, "Break over", &.{ "break", "expired" } },
    };

    var bar_buf: [bar.max_text_len]u8 = undefined;
    var line_buf: [max_line_bytes]u8 = undefined;
    for (cases) |c| {
        const display = bar.render(&bar_buf, c[0], c[1], c[2]);
        const line = try formatLine(&line_buf, display, c[2] orelse "");
        try expectJson(line, c[3], c[2] orelse "", c[4]);
    }

    const err_line = try formatError(&line_buf, "database is damaged");
    try expectJson(err_line, "Kelou: database is damaged", "database is damaged", &.{"error"});

    const tricky = "Quote \"a\\b\"\x1f 刻漏";
    const esc = bar.render(&bar_buf, .focus_expired, 0, tricky);
    try expectJson(try formatLine(&line_buf, esc, tricky), esc.text, tricky, esc.classes);
}
