const std = @import("std");

pub const ms_per_second: i64 = 1_000;
pub const ms_per_minute: i64 = 60 * ms_per_second;

pub const min_duration_minutes: u16 = 1;
pub const max_duration_minutes: u16 = 180;
pub const min_duration_ms: i64 = @as(i64, min_duration_minutes) * ms_per_minute;
pub const max_duration_ms: i64 = @as(i64, max_duration_minutes) * ms_per_minute;

pub const default_focus_minutes: u16 = 25;
pub const default_rest_minutes: u16 = 5;

/// Longest formatted countdown is 180 minutes ("3:00:00"), 7 ASCII bytes.
pub const max_formatted_len: usize = "3:00:00".len;

/// Interval phase. `rest` corresponds to "break" in the spec because `break`
/// is a Zig keyword.
pub const Phase = enum {
    focus,
    rest,
};

pub const Running = struct {
    phase: Phase,
    /// UTC Unix epoch milliseconds when this interval expires.
    deadline_ms: i64,
    /// Duration of this interval in milliseconds, captured when it started so
    /// later preference changes apply only to the next interval.
    interval_ms: i64,
};

pub const Paused = struct {
    phase: Phase,
    /// Remaining time saved at pause, in milliseconds.
    remaining_ms: i64,
    /// Duration of this interval in milliseconds.
    interval_ms: i64,
};

pub const Timer = union(enum) {
    idle,
    running: Running,
    paused: Paused,
};

pub const State = enum {
    idle,
    focus_running,
    focus_paused,
    focus_expired,
    rest_running,
    rest_paused,
    rest_expired,
};

pub const Durations = struct {
    focus_ms: i64,
    rest_ms: i64,

    pub const Error = error{InvalidDuration};

    pub const defaults: Durations = .{
        .focus_ms = @as(i64, default_focus_minutes) * ms_per_minute,
        .rest_ms = @as(i64, default_rest_minutes) * ms_per_minute,
    };

    pub fn initMinutes(focus_minutes: u16, rest_minutes: u16) Error!Durations {
        if (!isValidMinutes(focus_minutes) or !isValidMinutes(rest_minutes)) {
            return error.InvalidDuration;
        }
        return .{
            .focus_ms = @as(i64, focus_minutes) * ms_per_minute,
            .rest_ms = @as(i64, rest_minutes) * ms_per_minute,
        };
    }

    pub fn forPhase(self: Durations, phase: Phase) i64 {
        const duration_ms = switch (phase) {
            .focus => self.focus_ms,
            .rest => self.rest_ms,
        };
        assertValidInterval(duration_ms);
        return duration_ms;
    }
};

pub fn isValidMinutes(minutes: u16) bool {
    return minutes >= min_duration_minutes and minutes <= max_duration_minutes;
}

pub fn assertValidInterval(interval_ms: i64) void {
    std.debug.assert(interval_ms >= min_duration_ms);
    std.debug.assert(interval_ms <= max_duration_ms);
}

pub fn assertValidTimer(timer: Timer) void {
    switch (timer) {
        .idle => {},
        .running => |running| {
            assertValidInterval(running.interval_ms);
        },
        .paused => |paused| {
            assertValidInterval(paused.interval_ms);
            std.debug.assert(paused.remaining_ms >= 0);
            std.debug.assert(paused.remaining_ms <= paused.interval_ms);
        },
    }
}

/// Computes the effective timer state at `now_ms`. Expiration is derived from
/// `now_ms >= deadline_ms` and is never stored.
pub fn stateAt(timer: Timer, now_ms: i64) State {
    assertValidTimer(timer);

    return switch (timer) {
        .idle => .idle,
        .running => |running| {
            const expired = now_ms >= running.deadline_ms;
            return switch (running.phase) {
                .focus => if (expired) .focus_expired else .focus_running,
                .rest => if (expired) .rest_expired else .rest_running,
            };
        },
        .paused => |paused| switch (paused.phase) {
            .focus => .focus_paused,
            .rest => .rest_paused,
        },
    };
}

/// Returns remaining time in milliseconds. For a running timer, clamps
/// `deadline_ms - now_ms` to `[0, interval_ms]` so backwards NTP adjustments
/// never display more than the interval's own duration.
pub fn remainingMs(timer: Timer, now_ms: i64) i64 {
    assertValidTimer(timer);

    return switch (timer) {
        .idle => 0,
        .running => |running| std.math.clamp(
            running.deadline_ms -| now_ms,
            0,
            running.interval_ms,
        ),
        .paused => |paused| paused.remaining_ms,
    };
}

/// Formats `remaining_ms` rounded up to whole seconds as `MM:SS` under an hour
/// and `H:MM:SS` from an hour up.
pub fn formatRemaining(buf: *[max_formatted_len]u8, remaining_ms: i64) []const u8 {
    std.debug.assert(remaining_ms >= 0);
    std.debug.assert(remaining_ms <= max_duration_ms);

    const total_seconds: u32 = @intCast(@divTrunc(
        remaining_ms + ms_per_second - 1,
        ms_per_second,
    ));
    const hours = total_seconds / 3_600;
    const minutes = (total_seconds % 3_600) / 60;
    const seconds = total_seconds % 60;

    if (hours > 0) {
        buf[0] = '0' + @as(u8, @intCast(hours));
        buf[1] = ':';
        buf[2] = '0' + @as(u8, @intCast(minutes / 10));
        buf[3] = '0' + @as(u8, @intCast(minutes % 10));
        buf[4] = ':';
        buf[5] = '0' + @as(u8, @intCast(seconds / 10));
        buf[6] = '0' + @as(u8, @intCast(seconds % 10));
        return buf[0..7];
    }

    buf[0] = '0' + @as(u8, @intCast(minutes / 10));
    buf[1] = '0' + @as(u8, @intCast(minutes % 10));
    buf[2] = ':';
    buf[3] = '0' + @as(u8, @intCast(seconds / 10));
    buf[4] = '0' + @as(u8, @intCast(seconds % 10));
    return buf[0..5];
}

test "remaining time and state at start, mid-way, 1 ms left, and deadline" {
    const start_ms: i64 = 1_700_000_000_000;
    const interval_ms = Durations.defaults.focus_ms;
    const deadline_ms = start_ms + interval_ms;
    const timer: Timer = .{ .running = .{
        .phase = .focus,
        .deadline_ms = deadline_ms,
        .interval_ms = interval_ms,
    } };

    var buf: [max_formatted_len]u8 = undefined;

    try std.testing.expectEqual(State.focus_running, stateAt(timer, start_ms));
    try std.testing.expectEqual(interval_ms, remainingMs(timer, start_ms));
    try std.testing.expectEqualStrings(
        "25:00",
        formatRemaining(&buf, remainingMs(timer, start_ms)),
    );

    const midway_ms = start_ms + 6 * ms_per_minute + 18 * ms_per_second;
    try std.testing.expectEqual(State.focus_running, stateAt(timer, midway_ms));
    try std.testing.expectEqual(
        18 * ms_per_minute + 42 * ms_per_second,
        remainingMs(timer, midway_ms),
    );
    try std.testing.expectEqualStrings(
        "18:42",
        formatRemaining(&buf, remainingMs(timer, midway_ms)),
    );

    const one_ms_left = deadline_ms - 1;
    try std.testing.expectEqual(State.focus_running, stateAt(timer, one_ms_left));
    try std.testing.expectEqual(@as(i64, 1), remainingMs(timer, one_ms_left));
    try std.testing.expectEqualStrings(
        "00:01",
        formatRemaining(&buf, remainingMs(timer, one_ms_left)),
    );

    try std.testing.expectEqual(State.focus_expired, stateAt(timer, deadline_ms));
    try std.testing.expectEqual(@as(i64, 0), remainingMs(timer, deadline_ms));

    try std.testing.expectEqual(State.focus_expired, stateAt(timer, deadline_ms + 60_000));
    try std.testing.expectEqual(@as(i64, 0), remainingMs(timer, deadline_ms + 60_000));
}

test "backwards clock jump clamps remaining time to interval duration" {
    const start_ms: i64 = 1_700_000_000_000;
    const interval_ms = Durations.defaults.rest_ms;
    const timer: Timer = .{ .running = .{
        .phase = .rest,
        .deadline_ms = start_ms + interval_ms,
        .interval_ms = interval_ms,
    } };

    const jumped_back_ms = start_ms - 10 * ms_per_minute;
    try std.testing.expectEqual(State.rest_running, stateAt(timer, jumped_back_ms));
    try std.testing.expectEqual(interval_ms, remainingMs(timer, jumped_back_ms));
}

test "formatRemaining handles hour boundary and 180-minute maximum" {
    var buf: [max_formatted_len]u8 = undefined;

    try std.testing.expectEqualStrings(
        "59:59",
        formatRemaining(&buf, 59 * ms_per_minute + 59 * ms_per_second),
    );
    try std.testing.expectEqualStrings(
        "1:00:00",
        formatRemaining(&buf, 59 * ms_per_minute + 59 * ms_per_second + 1),
    );
    try std.testing.expectEqualStrings(
        "1:00:00",
        formatRemaining(&buf, 60 * ms_per_minute),
    );
    try std.testing.expectEqualStrings(
        "3:00:00",
        formatRemaining(&buf, max_duration_ms),
    );
}

test "Durations validates 1 to 180 minutes" {
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(0, 5));
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(25, 0));
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(181, 5));
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(25, 181));

    const min_d = try Durations.initMinutes(1, 1);
    try std.testing.expectEqual(min_duration_ms, min_d.focus_ms);
    try std.testing.expectEqual(min_duration_ms, min_d.rest_ms);

    const max_d = try Durations.initMinutes(180, 180);
    try std.testing.expectEqual(max_duration_ms, max_d.focus_ms);
    try std.testing.expectEqual(max_duration_ms, max_d.rest_ms);

    try std.testing.expectEqual(@as(i64, 25 * ms_per_minute), Durations.defaults.focus_ms);
    try std.testing.expectEqual(@as(i64, 5 * ms_per_minute), Durations.defaults.rest_ms);
}
