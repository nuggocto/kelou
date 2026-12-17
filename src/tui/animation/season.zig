const std = @import("std");

const localtime = @import("../../platform/localtime.zig");

pub const Season = enum {
    winter,
    spring,
    summer,
    autumn,
};

/// Returns the meteorological season for `month` (`1..=12`).
/// Northern uses Dec–Feb winter, Mar–May spring, Jun–Aug summer, Sep–Nov autumn;
/// Southern shifts by six months.
pub fn seasonFor(month: u4, southern: bool) Season {
    std.debug.assert(month >= 1 and month <= 12);
    const north: Season = switch (month) {
        12, 1, 2 => .winter,
        3, 4, 5 => .spring,
        6, 7, 8 => .summer,
        9, 10, 11 => .autumn,
        else => unreachable,
    };
    if (!southern) return north;
    return switch (north) {
        .winter => .summer,
        .spring => .autumn,
        .summer => .winter,
        .autumn => .spring,
    };
}

/// Returns the active season at `now_ms` using the injected `LocalTime`
/// conversion so tests stay deterministic across timezones.
pub fn seasonAt(now_ms: i64, lt: localtime.LocalTime, southern: bool) Season {
    const day_num = lt.dayNumber(now_ms);
    const month: u4 = @intCast(localtime.civilFromDays(day_num).month);
    return seasonFor(month, southern);
}

test "seasonFor maps all 12 months for Northern and Southern calendars" {
    const Case = struct { month: u4, north: Season, south: Season };
    const cases = [_]Case{
        .{ .month = 1, .north = .winter, .south = .summer },
        .{ .month = 2, .north = .winter, .south = .summer },
        .{ .month = 3, .north = .spring, .south = .autumn },
        .{ .month = 4, .north = .spring, .south = .autumn },
        .{ .month = 5, .north = .spring, .south = .autumn },
        .{ .month = 6, .north = .summer, .south = .winter },
        .{ .month = 7, .north = .summer, .south = .winter },
        .{ .month = 8, .north = .summer, .south = .winter },
        .{ .month = 9, .north = .autumn, .south = .spring },
        .{ .month = 10, .north = .autumn, .south = .spring },
        .{ .month = 11, .north = .autumn, .south = .spring },
        .{ .month = 12, .north = .winter, .south = .summer },
    };

    for (cases) |c| {
        try std.testing.expectEqual(c.north, seasonFor(c.month, false));
        try std.testing.expectEqual(c.south, seasonFor(c.month, true));
    }
}

test "seasonAt follows the injected LocalTime across month boundaries" {
    // 2026-02-28 23:30 UTC is still February in UTC, but 2026-03-01 01:30 at UTC+2.
    const ts = localtime.daysFromCivil(2026, 2, 28) * localtime.ms_per_day +
        23 * localtime.ms_per_hour +
        30 * localtime.ms_per_minute;
    const utc_off: i32 = 0;
    const plus2_off: i32 = 2 * 60;
    const utc = localtime.LocalTime.fixedOffset(&utc_off);
    const plus2 = localtime.LocalTime.fixedOffset(&plus2_off);

    try std.testing.expectEqual(Season.winter, seasonAt(ts, utc, false));
    try std.testing.expectEqual(Season.summer, seasonAt(ts, utc, true));
    try std.testing.expectEqual(Season.spring, seasonAt(ts, plus2, false));
    try std.testing.expectEqual(Season.autumn, seasonAt(ts, plus2, true));
}
