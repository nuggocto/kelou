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

fn expectValidJsonLine(
    line: []const u8,
    expected_text: []const u8,
    expected_tooltip: []const u8,
    expected_classes: []const []const u8,
) !void {
    try std.testing.expect(line.len > 0 and line[line.len - 1] == '\n');
    const body = line[0 .. line.len - 1];
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, body, '\n'));

    const parsed = try std.json.parseFromSlice(
        Payload,
        std.testing.allocator,
        body,
        .{},
    );
    defer parsed.deinit();

    try std.testing.expectEqualStrings(expected_text, parsed.value.text);
    try std.testing.expectEqualStrings(expected_tooltip, parsed.value.tooltip);
    try std.testing.expectEqualDeep(expected_classes, parsed.value.class);
}

test "formatLine and formatError match every row of the Waybar table" {
    const timer = @import("timer.zig");
    const title = "Fix keyboard navigation";
    const focus_rem_ms = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
    const rest_rem_ms = 4 * timer.ms_per_minute + 12 * timer.ms_per_second;

    const Case = struct {
        state: timer.State,
        remaining_ms: i64,
        title: ?[]const u8,
        expected_json: []const u8,
    };

    const cases = [_]Case{
        .{
            .state = .idle,
            .remaining_ms = 0,
            .title = null,
            .expected_json = "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        },
        .{
            .state = .focus_running,
            .remaining_ms = focus_rem_ms,
            .title = title,
            .expected_json = "{\"text\":\"18:42 · Fix keyboard navigation\"," ++
                "\"tooltip\":\"Fix keyboard navigation\"," ++
                "\"class\":[\"focus\",\"running\"]}\n",
        },
        .{
            .state = .focus_paused,
            .remaining_ms = focus_rem_ms,
            .title = title,
            .expected_json = "{\"text\":\"Paused · 18:42 · Fix keyboard navigation\"," ++
                "\"tooltip\":\"Fix keyboard navigation\"," ++
                "\"class\":[\"focus\",\"paused\"]}\n",
        },
        .{
            .state = .focus_expired,
            .remaining_ms = 0,
            .title = title,
            .expected_json = "{\"text\":\"Time's up · Fix keyboard navigation\"," ++
                "\"tooltip\":\"Fix keyboard navigation\"," ++
                "\"class\":[\"focus\",\"expired\"]}\n",
        },
        .{
            .state = .rest_running,
            .remaining_ms = rest_rem_ms,
            .title = null,
            .expected_json = "{\"text\":\"Break · 04:12\",\"tooltip\":\"\"," ++
                "\"class\":[\"break\",\"running\"]}\n",
        },
        .{
            .state = .rest_paused,
            .remaining_ms = rest_rem_ms,
            .title = null,
            .expected_json = "{\"text\":\"Paused · Break · 04:12\",\"tooltip\":\"\"," ++
                "\"class\":[\"break\",\"paused\"]}\n",
        },
        .{
            .state = .rest_expired,
            .remaining_ms = 0,
            .title = null,
            .expected_json = "{\"text\":\"Break over\",\"tooltip\":\"\"," ++
                "\"class\":[\"break\",\"expired\"]}\n",
        },
    };

    var bar_buf: [bar.max_text_len]u8 = undefined;
    var line_buf: [max_line_bytes]u8 = undefined;

    for (cases) |case| {
        const display = bar.render(&bar_buf, case.state, case.remaining_ms, case.title);
        const tooltip = case.title orelse "";
        const line = try formatLine(&line_buf, display, tooltip);
        try std.testing.expectEqualStrings(case.expected_json, line);
        try expectValidJsonLine(line, display.text, tooltip, display.classes);
    }

    const err_line = try formatError(&line_buf, "database is damaged");
    try std.testing.expectEqualStrings(
        "{\"text\":\"Kelou: database is damaged\"," ++
            "\"tooltip\":\"database is damaged\"," ++
            "\"class\":[\"error\"]}\n",
        err_line,
    );
    try expectValidJsonLine(
        err_line,
        "Kelou: database is damaged",
        "database is damaged",
        &.{"error"},
    );
}

test "formatLine escapes quotes, backslashes, control bytes, and UTF-8" {
    const title = "Quote \"a\\b\"\x1f 刻漏";
    var bar_buf: [bar.max_text_len]u8 = undefined;
    var line_buf: [max_line_bytes]u8 = undefined;

    const display = bar.render(&bar_buf, .focus_expired, 0, title);
    const line = try formatLine(&line_buf, display, title);
    try expectValidJsonLine(line, display.text, title, display.classes);
}

test "formatLine fits worst-case escaped text and tooltip in max_line_bytes" {
    const timer = @import("timer.zig");
    const worst_title: [task.max_title_bytes]u8 = @splat(0x01);

    var bar_buf: [bar.max_text_len]u8 = undefined;
    var line_buf: [max_line_bytes]u8 = undefined;

    const display = bar.render(
        &bar_buf,
        .focus_paused,
        timer.max_duration_ms,
        &worst_title,
    );
    const line = try formatLine(&line_buf, display, &worst_title);
    try expectValidJsonLine(line, display.text, &worst_title, display.classes);
}
