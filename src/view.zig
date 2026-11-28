const std = @import("std");
const store = @import("store.zig");
const timer = @import("timer.zig");

pub const no_task_placeholder = "No current task. Press a to add one.";
pub const key_hints =
    "Space focus/pause  p pause  b break  s stop  " ++
    "a new  e edit  x delete  t times  q quit";

pub const DurationInputError = error{
    InvalidMinutes,
};

/// Plain screen model rendered by the TUI from a `store.Loaded` snapshot.
pub const Model = struct {
    task_text: []const u8,
    has_task: bool,
    status_buf: [32]u8 = undefined,
    status_len: usize = 0,
    durations_buf: [48]u8 = undefined,
    durations_len: usize = 0,
    message: []const u8,
    state: timer.State,

    pub fn statusText(self: *const Model) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn durationsText(self: *const Model) []const u8 {
        return self.durations_buf[0..self.durations_len];
    }
};

/// Builds the plain view model for the main screen using `timer.stateAt` and
/// `timer.formatRemaining` so the TUI and Waybar always agree.
pub fn build(loaded: store.Loaded, now_ms: i64, message: ?[]const u8) Model {
    const state = timer.stateAt(loaded.snapshot.timer, now_ms);
    const remaining_ms = timer.remainingMs(loaded.snapshot.timer, now_ms);

    var model: Model = .{
        .task_text = loaded.current_title orelse no_task_placeholder,
        .has_task = loaded.current_title != null,
        .message = message orelse "",
        .state = state,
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

    const focus_min = @divExact(loaded.durations.focus_ms, timer.ms_per_minute);
    const rest_min = @divExact(loaded.durations.rest_ms, timer.ms_per_minute);
    const durations_slice = writeFixed(
        &model.durations_buf,
        "Focus {d}m · Break {d}m",
        .{ focus_min, rest_min },
    );
    model.durations_len = durations_slice.len;

    return model;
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
    // Buffer sizes in Model are chosen to fit the fixed status and duration templates.
    writer.print(fmt, args) catch unreachable;
    return writer.buffered();
}

test "build produces expected text for no task, idle, running, paused, and expired" {
    const now_ms: i64 = 1_700_000_000_000;
    const task_id: @import("transition.zig").TaskId = @fromBackingInt(1);
    const defaults = timer.Durations.defaults;

    // No current task.
    {
        const loaded: store.Loaded = .{
            .snapshot = .{ .timer = .idle, .current = null },
            .durations = defaults,
            .current_title = null,
        };
        const m = build(loaded, now_ms, null);
        try std.testing.expect(!m.has_task);
        try std.testing.expectEqualStrings(no_task_placeholder, m.task_text);
        try std.testing.expectEqualStrings("Idle", m.statusText());
        try std.testing.expectEqualStrings("Focus 25m · Break 5m", m.durationsText());
        try std.testing.expectEqualStrings("", m.message);
    }

    // Idle with task.
    {
        const loaded: store.Loaded = .{
            .snapshot = .{ .timer = .idle, .current = task_id },
            .durations = defaults,
            .current_title = "Fix keyboard navigation",
        };
        const m = build(loaded, now_ms, "Ready");
        try std.testing.expect(m.has_task);
        try std.testing.expectEqualStrings("Fix keyboard navigation", m.task_text);
        try std.testing.expectEqualStrings("Idle", m.statusText());
        try std.testing.expectEqualStrings("Ready", m.message);
    }

    // Focus running at 18:42 remaining.
    {
        const rem_ms = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
        const loaded: store.Loaded = .{
            .snapshot = .{
                .timer = .{ .running = .{
                    .phase = .focus,
                    .deadline_ms = now_ms + rem_ms,
                    .interval_ms = defaults.focus_ms,
                } },
                .current = task_id,
            },
            .durations = defaults,
            .current_title = "Fix keyboard navigation",
        };
        const m = build(loaded, now_ms, null);
        try std.testing.expectEqualStrings("Focus  18:42", m.statusText());
    }

    // Focus paused.
    {
        const rem_ms = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
        const loaded: store.Loaded = .{
            .snapshot = .{
                .timer = .{ .paused = .{
                    .phase = .focus,
                    .remaining_ms = rem_ms,
                    .interval_ms = defaults.focus_ms,
                } },
                .current = task_id,
            },
            .durations = defaults,
            .current_title = "Fix keyboard navigation",
        };
        const m = build(loaded, now_ms, null);
        try std.testing.expectEqualStrings("Paused  18:42", m.statusText());
    }

    // Focus expired.
    {
        const loaded: store.Loaded = .{
            .snapshot = .{
                .timer = .{ .running = .{
                    .phase = .focus,
                    .deadline_ms = now_ms,
                    .interval_ms = defaults.focus_ms,
                } },
                .current = task_id,
            },
            .durations = defaults,
            .current_title = "Fix keyboard navigation",
        };
        const m = build(loaded, now_ms, null);
        try std.testing.expectEqualStrings("Time's up", m.statusText());
    }

    // Break running, paused, and expired.
    {
        const rem_ms = 4 * timer.ms_per_minute + 12 * timer.ms_per_second;
        const loaded_run: store.Loaded = .{
            .snapshot = .{
                .timer = .{ .running = .{
                    .phase = .rest,
                    .deadline_ms = now_ms + rem_ms,
                    .interval_ms = defaults.rest_ms,
                } },
                .current = null,
            },
            .durations = try timer.Durations.initMinutes(50, 10),
            .current_title = null,
        };
        const m_run = build(loaded_run, now_ms, null);
        try std.testing.expectEqualStrings("Break  04:12", m_run.statusText());
        try std.testing.expectEqualStrings("Focus 50m · Break 10m", m_run.durationsText());

        const loaded_paused: store.Loaded = .{
            .snapshot = .{
                .timer = .{ .paused = .{
                    .phase = .rest,
                    .remaining_ms = rem_ms,
                    .interval_ms = defaults.rest_ms,
                } },
                .current = null,
            },
            .durations = defaults,
            .current_title = null,
        };
        try std.testing.expectEqualStrings(
            "Paused  Break  04:12",
            build(loaded_paused, now_ms, null).statusText(),
        );

        const loaded_exp: store.Loaded = .{
            .snapshot = .{
                .timer = .{ .running = .{
                    .phase = .rest,
                    .deadline_ms = now_ms - 1,
                    .interval_ms = defaults.rest_ms,
                } },
                .current = null,
            },
            .durations = defaults,
            .current_title = null,
        };
        try std.testing.expectEqualStrings(
            "Break over",
            build(loaded_exp, now_ms, null).statusText(),
        );
    }
}

test "parseDurationMinutes and parseDurationForm validate 1 to 180" {
    try std.testing.expectEqual(@as(u16, 1), try parseDurationMinutes("1"));
    try std.testing.expectEqual(@as(u16, 25), try parseDurationMinutes("25"));
    try std.testing.expectEqual(@as(u16, 180), try parseDurationMinutes(" 180 "));

    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes(""));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("   "));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("0"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("181"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("-5"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("25m"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("999999"));

    const durations = try parseDurationForm("50", "10");
    try std.testing.expectEqual(try timer.Durations.initMinutes(50, 10), durations);
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("0", "5"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("25", "181"));
}
