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

pub fn remainingSeconds(remaining_ms: i64) u32 {
    std.debug.assert(remaining_ms >= 0);
    std.debug.assert(remaining_ms <= max_duration_ms);

    return @intCast(@divTrunc(
        remaining_ms + ms_per_second - 1,
        ms_per_second,
    ));
}

/// Formats `remaining_ms` rounded up to whole seconds as `MM:SS` under an hour
/// and `H:MM:SS` from an hour up.
pub fn formatRemaining(buf: *[max_formatted_len]u8, remaining_ms: i64) []const u8 {
    const total_seconds = remainingSeconds(remaining_ms);
    const hours = total_seconds / 3_600;
    const minutes = (total_seconds % 3_600) / 60;
    const seconds = total_seconds % 60;

    if (hours > 0) {
        buf[0] = '0' + @as(u8, @intCast(hours));
        buf[1] = ':';
        writeTwoDigits(buf[2..4], minutes);
        buf[4] = ':';
        writeTwoDigits(buf[5..7], seconds);
        return buf[0..7];
    }

    writeTwoDigits(buf[0..2], minutes);
    buf[2] = ':';
    writeTwoDigits(buf[3..5], seconds);
    return buf[0..5];
}

fn writeTwoDigits(buf: *[2]u8, value: u32) void {
    std.debug.assert(value < 100);
    buf[0] = '0' + @as(u8, @intCast(value / 10));
    buf[1] = '0' + @as(u8, @intCast(value % 10));
}

test "formatRemaining, deadline boundary, backwards clock clamp, and Durations bounds" {
    const Case = struct { ms: i64, want: []const u8 };
    const cases = [_]Case{
        .{ .ms = 1, .want = "00:01" },
        .{ .ms = 25 * ms_per_minute, .want = "25:00" },
        .{ .ms = 59 * ms_per_minute + 59 * ms_per_second, .want = "59:59" },
        .{ .ms = 59 * ms_per_minute + 59 * ms_per_second + 1, .want = "1:00:00" },
        .{ .ms = 60 * ms_per_minute, .want = "1:00:00" },
        .{ .ms = max_duration_ms, .want = "3:00:00" },
    };
    var buf: [max_formatted_len]u8 = undefined;
    for (cases) |c| try std.testing.expectEqualStrings(c.want, formatRemaining(&buf, c.ms));

    const start_ms: i64 = 1_700_000_000_000;
    const focus_ms = Durations.defaults.focus_ms;
    const deadline_ms = start_ms + focus_ms;
    const running: Timer = .{ .running = .{
        .phase = .focus,
        .deadline_ms = deadline_ms,
        .interval_ms = focus_ms,
    } };
    try std.testing.expectEqual(State.focus_running, stateAt(running, deadline_ms - 1));
    try std.testing.expectEqual(@as(i64, 1), remainingMs(running, deadline_ms - 1));
    try std.testing.expectEqual(State.focus_expired, stateAt(running, deadline_ms));
    try std.testing.expectEqual(@as(i64, 0), remainingMs(running, deadline_ms));
    // Backwards NTP jump clamps to interval_ms.
    try std.testing.expectEqual(focus_ms, remainingMs(running, start_ms - 10 * ms_per_minute));

    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(0, 5));
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(25, 0));
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(181, 5));
    try std.testing.expectError(error.InvalidDuration, Durations.initMinutes(25, 181));
    try std.testing.expectEqual(min_duration_ms, (try Durations.initMinutes(1, 1)).focus_ms);
    try std.testing.expectEqual(max_duration_ms, (try Durations.initMinutes(180, 180)).rest_ms);
}
