const std = @import("std");

pub const ms_per_second: i64 = 1000;
pub const ms_per_minute: i64 = 60 * ms_per_second;
pub const ms_per_hour: i64 = 60 * ms_per_minute;
pub const ms_per_day: i64 = 24 * ms_per_hour;

// Hand-written C ABI declarations checked against /usr/include/time.h and
// /usr/include/bits/types/struct_tm.h (libc is already linked for SQLite).
const TimeT = c_long;

const Tm = extern struct {
    tm_sec: c_int = 0,
    tm_min: c_int = 0,
    tm_hour: c_int = 0,
    tm_mday: c_int = 0,
    tm_mon: c_int = 0,
    tm_year: c_int = 0,
    tm_wday: c_int = 0,
    tm_yday: c_int = 0,
    tm_isdst: c_int = 0,
    tm_gmtoff: c_long = 0,
    tm_zone: ?[*:0]const u8 = null,
};

extern "c" fn localtime_r(timer: *const TimeT, result: *Tm) ?*Tm;
extern "c" fn mktime(tp: *Tm) TimeT;
extern "c" fn tzset() void;

/// Reloads libc's timezone rules from `TZ`. Call after changing `TZ` in tests.
pub fn refreshTimezone() void {
    tzset();
}

pub const TimeOfDay = struct {
    hour: u8,
    minute: u8,
};

/// Injectable local-calendar interface so core logic never reads process
/// timezone state directly unless given `LocalTime.system`.
pub const LocalTime = struct {
    ctx: *const anyopaque,
    day_number_fn: *const fn (ctx: *const anyopaque, now_ms: i64) i64,
    day_start_ms_fn: *const fn (ctx: *const anyopaque, now_ms: i64) i64,
    next_midnight_ms_fn: *const fn (ctx: *const anyopaque, now_ms: i64) i64,
    time_of_day_fn: *const fn (ctx: *const anyopaque, now_ms: i64) TimeOfDay,

    pub fn dayNumber(self: LocalTime, now_ms: i64) i64 {
        return self.day_number_fn(self.ctx, now_ms);
    }

    pub fn dayStartMs(self: LocalTime, now_ms: i64) i64 {
        return self.day_start_ms_fn(self.ctx, now_ms);
    }

    pub fn nextMidnightMs(self: LocalTime, now_ms: i64) i64 {
        return self.next_midnight_ms_fn(self.ctx, now_ms);
    }

    pub fn timeOfDay(self: LocalTime, now_ms: i64) TimeOfDay {
        return self.time_of_day_fn(self.ctx, now_ms);
    }

    pub const system: LocalTime = .{
        .ctx = &system_sentinel,
        .day_number_fn = systemDayNumber,
        .day_start_ms_fn = systemDayStartMs,
        .next_midnight_ms_fn = systemNextMidnightMs,
        .time_of_day_fn = systemTimeOfDay,
    };

    /// Fixed UTC offset in minutes (for example `+540` for UTC+9, `-300` for UTC-5)
    /// for deterministic caller tests without mutating process-global `TZ`.
    pub fn fixedOffset(offset_minutes: *const i32) LocalTime {
        return .{
            .ctx = offset_minutes,
            .day_number_fn = fixedDayNumber,
            .day_start_ms_fn = fixedDayStartMs,
            .next_midnight_ms_fn = fixedNextMidnightMs,
            .time_of_day_fn = fixedTimeOfDay,
        };
    }
};

const system_sentinel: u8 = 0;

pub const CivilDate = struct {
    year: i32,
    month: u8,
    day: u8,
    weekday: u8, // 0 = Sunday .. 6 = Saturday
};

/// Days from 1970-01-01 to the proleptic Gregorian date `(year, month, day)`,
/// with `month` in 1..12 and `day` in 1..31 (Howard Hinnant's algorithm).
pub fn daysFromCivil(year: i32, month: u8, day: u8) i64 {
    std.debug.assert(month >= 1 and month <= 12);
    std.debug.assert(day >= 1 and day <= 31);

    const y: i64 = @as(i64, year) - @as(i64, @intFromBool(month <= 2));
    const era: i64 = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m: u64 = month;
    const doy: u64 = (153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + day - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

/// Inverse of `daysFromCivil`: proleptic Gregorian date and weekday for
/// `day_number` days since 1970-01-01 (which was a Thursday).
pub fn civilFromDays(day_number: i64) CivilDate {
    const z = day_number + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year: i32 = @intCast(y + @as(i64, @intFromBool(m <= 2)));
    const weekday: u8 = @intCast(@mod(day_number + 4, 7));
    return .{ .year = year, .month = m, .day = d, .weekday = weekday };
}

fn localTm(now_ms: i64) Tm {
    const sec: TimeT = @intCast(@divFloor(now_ms, ms_per_second));
    var tm: Tm = .{};
    const out = localtime_r(&sec, &tm);
    std.debug.assert(out != null);
    return tm;
}

fn systemDayNumber(_: *const anyopaque, now_ms: i64) i64 {
    const tm = localTm(now_ms);
    return daysFromCivil(
        tm.tm_year + 1900,
        @intCast(tm.tm_mon + 1),
        @intCast(tm.tm_mday),
    );
}

fn systemDayStartMs(_: *const anyopaque, now_ms: i64) i64 {
    const tm = localTm(now_ms);
    var start: Tm = .{
        .tm_year = tm.tm_year,
        .tm_mon = tm.tm_mon,
        .tm_mday = tm.tm_mday,
        .tm_isdst = -1,
    };
    const start_sec = mktime(&start);
    std.debug.assert(start_sec != -1);
    return @as(i64, start_sec) * ms_per_second;
}

fn systemNextMidnightMs(_: *const anyopaque, now_ms: i64) i64 {
    const tm = localTm(now_ms);
    // Let mktime normalize month/year rollovers and resolve DST for tomorrow's 00:00.
    var next: Tm = .{
        .tm_year = tm.tm_year,
        .tm_mon = tm.tm_mon,
        .tm_mday = tm.tm_mday + 1,
        .tm_isdst = -1,
    };
    const next_sec = mktime(&next);
    std.debug.assert(next_sec != -1);
    return @as(i64, next_sec) * ms_per_second;
}

fn systemTimeOfDay(_: *const anyopaque, now_ms: i64) TimeOfDay {
    const tm = localTm(now_ms);
    return .{
        .hour = @intCast(tm.tm_hour),
        .minute = @intCast(tm.tm_min),
    };
}

fn fixedDayNumber(ctx: *const anyopaque, now_ms: i64) i64 {
    const offset_min: *const i32 = @ptrCast(@alignCast(ctx));
    const offset_ms = @as(i64, offset_min.*) * ms_per_minute;
    return @divFloor(now_ms + offset_ms, ms_per_day);
}

fn fixedDayStartMs(ctx: *const anyopaque, now_ms: i64) i64 {
    const offset_min: *const i32 = @ptrCast(@alignCast(ctx));
    const offset_ms = @as(i64, offset_min.*) * ms_per_minute;
    return fixedDayNumber(ctx, now_ms) * ms_per_day - offset_ms;
}

fn fixedNextMidnightMs(ctx: *const anyopaque, now_ms: i64) i64 {
    return fixedDayStartMs(ctx, now_ms) + ms_per_day;
}

fn fixedTimeOfDay(ctx: *const anyopaque, now_ms: i64) TimeOfDay {
    const offset_min: *const i32 = @ptrCast(@alignCast(ctx));
    const offset_ms = @as(i64, offset_min.*) * ms_per_minute;
    const within_day = @mod(now_ms + offset_ms, ms_per_day);
    const total_min: u64 = @intCast(@divFloor(within_day, ms_per_minute));
    return .{
        .hour = @intCast(total_min / 60),
        .minute = @intCast(total_min % 60),
    };
}

pub const TzGuard = struct {
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, replace: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;

    saved_buf: [128]u8 = undefined,
    saved_len: ?usize = null,

    pub fn set(tz: [:0]const u8) TzGuard {
        var guard: TzGuard = .{};
        if (getenv("TZ")) |prev| {
            const slice = std.mem.span(prev);
            std.debug.assert(slice.len < guard.saved_buf.len);
            @memcpy(guard.saved_buf[0..slice.len], slice);
            guard.saved_buf[slice.len] = 0;
            guard.saved_len = slice.len;
        }
        const rc = setenv("TZ", tz.ptr, 1);
        std.debug.assert(rc == 0);
        refreshTimezone();
        return guard;
    }

    pub fn restore(self: *const TzGuard) void {
        if (self.saved_len) |len| {
            const prev: [:0]const u8 = self.saved_buf[0..len :0];
            const rc = setenv("TZ", prev.ptr, 1);
            std.debug.assert(rc == 0);
        } else {
            const rc = unsetenv("TZ");
            std.debug.assert(rc == 0);
        }
        refreshTimezone();
    }
};

fn utcMs(year: i32, month: u8, day: u8, hour: u8, min: u8) i64 {
    return daysFromCivil(year, month, day) * ms_per_day +
        @as(i64, hour) * ms_per_hour +
        @as(i64, min) * ms_per_minute;
}

test "daysFromCivil and civilFromDays match known Gregorian dates and leap days" {
    const Case = struct { i32, u8, u8, i64, u8 };
    const cases = [_]Case{
        .{ 1969, 12, 31, -1, 3 },
        .{ 1970, 1, 1, 0, 4 },
        .{ 2000, 2, 29, 11016, 2 },
        .{ 2000, 3, 1, 11017, 3 },
        .{ 2024, 2, 29, 19782, 4 },
        .{ 2026, 11, 28, 20785, 6 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c[3], daysFromCivil(c[0], c[1], c[2]));
        const civil = civilFromDays(c[3]);
        try std.testing.expectEqual(CivilDate{
            .year = c[0],
            .month = c[1],
            .day = c[2],
            .weekday = c[4],
        }, civil);
    }
}

test "dayNumber follows local date ahead of and behind UTC" {
    // 2026-06-15T15:05Z is 2026-06-16 00:05 in Asia/Tokyo (UTC+9).
    {
        const tz = TzGuard.set("Asia/Tokyo");
        defer tz.restore();
        const ts = utcMs(2026, 6, 15, 15, 5);
        const utc_day = @divFloor(ts, ms_per_day);
        try std.testing.expectEqual(utc_day + 1, LocalTime.system.dayNumber(ts));

        const plus9: i32 = 9 * 60;
        const fixed = LocalTime.fixedOffset(&plus9);
        try std.testing.expectEqual(utc_day + 1, fixed.dayNumber(ts));
        try std.testing.expectEqual(LocalTime.system.dayStartMs(ts), fixed.dayStartMs(ts));
    }

    // 2026-06-16T03:55Z is 2026-06-15 23:55 in America/New_York (UTC-4 EDT).
    {
        const tz = TzGuard.set("America/New_York");
        defer tz.restore();
        const ts = utcMs(2026, 6, 16, 3, 55);
        const utc_day = @divFloor(ts, ms_per_day);
        try std.testing.expectEqual(utc_day - 1, LocalTime.system.dayNumber(ts));
    }
}

test "Europe/Paris DST days are 23h on spring-forward, 25h on fall-back, and 24h normally" {
    const tz = TzGuard.set("Europe/Paris");
    defer tz.restore();

    const Case = struct { i64, i64 };
    const cases = [_]Case{
        .{ utcMs(2026, 3, 29, 12, 0), 23 * ms_per_hour },
        .{ utcMs(2026, 10, 25, 12, 0), 25 * ms_per_hour },
        .{ utcMs(2026, 6, 15, 12, 0), 24 * ms_per_hour },
    };

    for (cases) |c| {
        const start = LocalTime.system.dayStartMs(c[0]);
        const next = LocalTime.system.nextMidnightMs(c[0]);
        try std.testing.expectEqual(c[1], next - start);
        try std.testing.expect(start <= c[0] and c[0] < next);
        try std.testing.expectEqual(
            LocalTime.system.dayNumber(c[0]) + 1,
            LocalTime.system.dayNumber(next),
        );
    }
}
