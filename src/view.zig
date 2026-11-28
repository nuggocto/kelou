const std = @import("std");
const timer = @import("timer.zig");
const transition = @import("transition.zig");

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
pub fn build(
    snapshot: transition.Snapshot,
    durations: timer.Durations,
    current_title: ?[]const u8,
    now_ms: i64,
    message: ?[]const u8,
) Model {
    const state = timer.stateAt(snapshot.timer, now_ms);
    const remaining_ms = timer.remainingMs(snapshot.timer, now_ms);

    var model: Model = .{
        .task_text = current_title orelse no_task_placeholder,
        .has_task = current_title != null,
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

test "build formats every timer state and parseDurationForm validates bounds" {
    const now: i64 = 1_700_000_000_000;
    const tid: transition.TaskId = @fromBackingInt(1);
    const d = timer.Durations.defaults;
    const f_rem = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
    const r_rem = 4 * timer.ms_per_minute + 12 * timer.ms_per_second;

    const empty = build(.{ .timer = .idle, .current = null }, d, null, now, null);
    try std.testing.expect(!empty.has_task);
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
        const m = build(.{ .timer = c[0], .current = c[1] }, d, c[2], now, "Note");
        try std.testing.expectEqualStrings(c[3], m.statusText());
        try std.testing.expectEqualStrings("Note", m.message);
    }

    const want_d = try timer.Durations.initMinutes(50, 10);
    try std.testing.expectEqual(want_d, try parseDurationForm(" 50 ", "10"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("0", "5"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("25", "181"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationForm("25m", "5"));
}
