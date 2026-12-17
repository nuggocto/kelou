//! Formats text for the terminal and groups History rows by local day.

const std = @import("std");

const timer = @import("../../core/timer.zig");
const localtime = @import("../../platform/localtime.zig");
const store = @import("../../storage/store.zig");

pub const max_day_heading_bytes: usize = 24;
pub const max_note_timestamp_bytes: usize = 32;
pub const max_note_count_bytes: usize = 24;
pub const max_delete_prompt_bytes: usize = 96;
const max_prompt_title_bytes: usize = 40;

pub fn cardTitle(state: timer.State) []const u8 {
    return switch (state) {
        .idle => "Ready",
        .focus_running => "Focus",
        .rest_running => "Break",
        .focus_paused, .rest_paused => "Paused",
        .focus_expired => "Time's up",
        .rest_expired => "Break over",
    };
}

/// Formats the header date (for example `Sun 6 Dec`) using the injected
/// local-time conversion so tests remain deterministic.
pub fn formatHeaderDate(
    buf: *[max_day_heading_bytes]u8,
    now_ms: i64,
    lt: localtime.LocalTime,
) []const u8 {
    const day_num = lt.dayNumber(now_ms);
    const year = localtime.civilFromDays(day_num).year;
    return formatDayHeading(buf, day_num, year);
}

pub const max_until_suffix_bytes: usize = " · until 23:59".len;

/// Formats ` · until HH:MM` for a running interval's deadline in `lt`.
pub fn formatUntilSuffix(
    buf: *[max_until_suffix_bytes]u8,
    deadline_ms: i64,
    lt: localtime.LocalTime,
) []const u8 {
    const tod = lt.timeOfDay(deadline_ms);
    return writeFixed(buf, " · until {d:0>2}:{d:0>2}", .{ tod.hour, tod.minute });
}

const weekday_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

pub const HistoryGroup = struct {
    day_number: i64,
    start: usize,
    len: usize,
    heading_buf: [max_day_heading_bytes]u8 = undefined,
    heading_len: u8 = 0,

    pub fn heading(self: *const HistoryGroup) []const u8 {
        return self.heading_buf[0..self.heading_len];
    }
};

/// Formats a local day heading: `Fri 27 Nov` in `current_year`, or
/// `Fri 27 Nov 2025` for other years.
pub fn formatDayHeading(
    buf: *[max_day_heading_bytes]u8,
    day_number: i64,
    current_year: i32,
) []const u8 {
    const d = localtime.civilFromDays(day_number);
    const wday = weekday_names[d.weekday];
    const mon = month_names[d.month - 1];
    if (d.year == current_year) {
        return writeFixed(buf, "{s} {d} {s}", .{ wday, d.day, mon });
    }
    return writeFixed(buf, "{s} {d} {s} {d}", .{ wday, d.day, mon, d.year });
}

/// Formats a History day heading: `Yesterday` for the local day before
/// `today_day`, otherwise `formatDayHeading` against `today_day`'s year.
pub fn formatHistoryDayHeading(
    buf: *[max_day_heading_bytes]u8,
    day_number: i64,
    today_day: i64,
) []const u8 {
    if (day_number == today_day - 1) {
        return writeFixed(buf, "Yesterday", .{});
    }
    const today_year = localtime.civilFromDays(today_day).year;
    return formatDayHeading(buf, day_number, today_year);
}

/// Formats a note's `updated_at_ms` relative to `now_ms` in the injected local
/// timezone: `today 14:02`, `yesterday 09:10`, `Thu 4 Dec 09:15`, or
/// `Thu 4 Dec 2025 09:15` for other years.
pub fn formatNoteTimestamp(
    buf: *[max_note_timestamp_bytes]u8,
    timestamp_ms: i64,
    now_ms: i64,
    lt: localtime.LocalTime,
) []const u8 {
    const today = lt.dayNumber(now_ms);
    const note_day = lt.dayNumber(timestamp_ms);
    const tod = lt.timeOfDay(timestamp_ms);
    if (note_day == today) {
        return writeFixed(buf, "today {d:0>2}:{d:0>2}", .{ tod.hour, tod.minute });
    }
    if (note_day == today - 1) {
        return writeFixed(buf, "yesterday {d:0>2}:{d:0>2}", .{ tod.hour, tod.minute });
    }
    const today_year = localtime.civilFromDays(today).year;
    var day_buf: [max_day_heading_bytes]u8 = undefined;
    const day_str = formatDayHeading(&day_buf, note_day, today_year);
    return writeFixed(buf, "{s} {d:0>2}:{d:0>2}", .{ day_str, tod.hour, tod.minute });
}

/// Formats the right-aligned note count shown in the Notes breadcrumb header.
pub fn formatNoteCount(buf: *[max_note_count_bytes]u8, count: usize) []const u8 {
    return switch (count) {
        0 => writeFixed(buf, "No notes", .{}),
        1 => writeFixed(buf, "1 note", .{}),
        else => writeFixed(buf, "{d} notes", .{count}),
    };
}

/// Groups completed tasks (ordered newest `completed_at_ms` first) by local calendar day,
/// labelling `today_day - 1` as `Yesterday`. Caller owns the returned slice.
pub fn groupHistoryByDay(
    allocator: std.mem.Allocator,
    rows: []const store.TaskRow,
    lt: localtime.LocalTime,
    today_day: i64,
) std.mem.Allocator.Error![]HistoryGroup {
    if (rows.len == 0) return &.{};

    var count: usize = 0;
    var prev_day: i64 = 0;
    for (rows, 0..) |row, i| {
        const completed_ms = row.completed_at_ms.?;
        std.debug.assert(i == 0 or rows[i - 1].completed_at_ms.? >= completed_ms);
        const day = lt.dayNumber(completed_ms);
        if (i == 0 or day != prev_day) {
            count += 1;
            prev_day = day;
        }
    }

    const groups = try allocator.alloc(HistoryGroup, count);
    var g: usize = 0;
    for (rows, 0..) |row, i| {
        const day = lt.dayNumber(row.completed_at_ms.?);
        if (i == 0 or day != groups[g - 1].day_number) {
            groups[g] = .{ .day_number = day, .start = i, .len = 1 };
            const h = formatHistoryDayHeading(&groups[g].heading_buf, day, today_day);
            groups[g].heading_len = @intCast(h.len);
            g += 1;
        } else {
            groups[g - 1].len += 1;
        }
    }
    std.debug.assert(g == count);
    return groups;
}

pub fn formatReadyHint(buf: *[64]u8, focus_min: u16, rest_min: u16) []const u8 {
    return writeFixed(
        buf,
        "Space starts a {d} min focus · b a {d} min break",
        .{ focus_min, rest_min },
    );
}

const tab_width: usize = 4;

/// Expands each ASCII tab (`\t`) to `tab_width` spaces for terminal display.
/// Returns `line` unchanged without allocating when it contains no tabs.
pub fn expandTabs(
    allocator: std.mem.Allocator,
    line: []const u8,
) std.mem.Allocator.Error![]const u8 {
    const tabs = std.mem.count(u8, line, "\t");
    if (tabs == 0) return line;

    const out = try allocator.alloc(u8, line.len + tabs * (tab_width - 1));
    var pos: usize = 0;
    for (line) |b| {
        if (b == '\t') {
            @memset(out[pos..][0..tab_width], ' ');
            pos += tab_width;
        } else {
            out[pos] = b;
            pos += 1;
        }
    }
    std.debug.assert(pos == out.len);
    return out;
}

/// Returns the first line of `note` (up to the first `\n`), or `null` if none.
pub fn firstLine(note: ?[]const u8) ?[]const u8 {
    const text = note orelse return null;
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..nl];
}

/// Formats `Delete "<title>"? y/n`, truncating long titles on a UTF-8 boundary.
pub fn formatDeletePrompt(buf: *[max_delete_prompt_bytes]u8, title: []const u8) []const u8 {
    if (title.len <= max_prompt_title_bytes) {
        return writeFixed(buf, "Delete \"{s}\"? y/n", .{title});
    }
    const cutoff = utf8PrefixLen(title, max_prompt_title_bytes - 3);
    return writeFixed(buf, "Delete \"{s}...\"? y/n", .{title[0..cutoff]});
}

fn utf8PrefixLen(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var iter = std.unicode.Utf8View.initUnchecked(text).iterator();
    var len: usize = 0;
    while (iter.nextCodepointSlice()) |cp| {
        if (len + cp.len > max_bytes) break;
        len += cp.len;
    }
    return len;
}

pub fn writeFixed(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    // Each caller sizes its buffer for the longest possible result.
    writer.print(fmt, args) catch unreachable;
    return writer.buffered();
}

test "delete prompt shortens long titles" {
    var pbuf: [max_delete_prompt_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Delete \"Fix nav\"? y/n",
        formatDeletePrompt(&pbuf, "Fix nav"),
    );
    const long_title: [60]u8 = @splat('a');
    const trunc = formatDeletePrompt(&pbuf, &long_title);
    try std.testing.expect(std.mem.endsWith(u8, trunc, "...\"? y/n"));
}

test "expandTabs replaces tabs with spaces" {
    const expanded = try expandTabs(std.testing.allocator, "\tindented\tcol");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("    indented    col", expanded);
}

test "groupHistoryByDay groups newest day first and respects local midnight" {
    // UTC+2: 2026-11-26 22:05Z is 2026-11-27 00:05 local (Fri 27 Nov),
    // while 2026-11-26 21:55Z is 2026-11-26 23:55 local (Thu 26 Nov).
    const plus2: i32 = 2 * 60;
    const lt = localtime.LocalTime.fixedOffset(&plus2);

    const day27 = localtime.daysFromCivil(2026, 11, 27);
    const day26 = localtime.daysFromCivil(2026, 11, 26);
    const day_prev_year = localtime.daysFromCivil(2025, 12, 31);

    const ms = struct {
        fn utc(day: i64, hour: i64, min: i64) i64 {
            return day * localtime.ms_per_day +
                hour * localtime.ms_per_hour +
                min * localtime.ms_per_minute;
        }
    };

    var t1 = "Afternoon work".*;
    var t2 = "Just after midnight".*;
    var t3 = "Just before midnight".*;
    var t4 = "Last year task".*;

    const rows = [_]store.TaskRow{
        .{
            .id = @fromBackingInt(1),
            .title = &t1,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day27, 14, 0),
        },
        .{
            .id = @fromBackingInt(2),
            .title = &t2,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day26, 22, 5),
        },
        .{
            .id = @fromBackingInt(3),
            .title = &t3,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day26, 21, 55),
        },
        .{
            .id = @fromBackingInt(4),
            .title = &t4,
            .created_at_ms = 1,
            .completed_at_ms = ms.utc(day_prev_year, 12, 0),
        },
    };

    const day28 = localtime.daysFromCivil(2026, 11, 28);
    const groups = try groupHistoryByDay(std.testing.allocator, &rows, lt, day28);
    defer std.testing.allocator.free(groups);

    const Want = struct {
        day: i64,
        heading: []const u8,
        start: usize,
        len: usize,
    };
    const expected = [_]Want{
        .{ .day = day27, .heading = "Yesterday", .start = 0, .len = 2 },
        .{ .day = day26, .heading = "Thu 26 Nov", .start = 2, .len = 1 },
        .{ .day = day_prev_year, .heading = "Wed 31 Dec 2025", .start = 3, .len = 1 },
    };

    try std.testing.expectEqual(expected.len, groups.len);
    for (expected, groups) |want, got| {
        try std.testing.expectEqual(want.day, got.day_number);
        try std.testing.expectEqualStrings(want.heading, got.heading());
        try std.testing.expectEqual(want.start, got.start);
        try std.testing.expectEqual(want.len, got.len);
    }

    const empty = try groupHistoryByDay(std.testing.allocator, &.{}, lt, day28);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "formatNoteTimestamp handles today, yesterday across midnight and New Year, and earlier dates" {
    const utcMs = struct {
        fn make(year: i32, month: u8, day: u8, hour: u8, min: u8) i64 {
            return localtime.daysFromCivil(year, month, day) * localtime.ms_per_day +
                @as(i64, hour) * localtime.ms_per_hour +
                @as(i64, min) * localtime.ms_per_minute;
        }
    }.make;

    // Europe/Paris is UTC+1 in winter: 2026-12-06 00:15 local is 2026-12-05 23:15 UTC.
    {
        const tz = localtime.TzGuard.set("Europe/Paris");
        defer tz.restore();
        const lt = localtime.LocalTime.system;
        var buf: [max_note_timestamp_bytes]u8 = undefined;

        const now_afternoon = utcMs(2026, 12, 6, 15, 0); // 16:00 local on Sun 6 Dec 2026
        try std.testing.expectEqualStrings(
            "today 14:02",
            formatNoteTimestamp(&buf, utcMs(2026, 12, 6, 13, 2), now_afternoon, lt),
        );
        try std.testing.expectEqualStrings(
            "yesterday 09:10",
            formatNoteTimestamp(&buf, utcMs(2026, 12, 5, 8, 10), now_afternoon, lt),
        );
        try std.testing.expectEqualStrings(
            "Fri 4 Dec 09:15",
            formatNoteTimestamp(&buf, utcMs(2026, 12, 4, 8, 15), now_afternoon, lt),
        );
        try std.testing.expectEqualStrings(
            "Thu 4 Dec 2025 09:15",
            formatNoteTimestamp(&buf, utcMs(2025, 12, 4, 8, 15), now_afternoon, lt),
        );

        // Across local midnight while UTC is still 2026-12-05:
        // 23:15 UTC = 00:15 local (6 Dec), 22:50 UTC = 23:50 local (5 Dec).
        const just_after_midnight = utcMs(2026, 12, 5, 23, 15);
        const just_before_midnight = utcMs(2026, 12, 5, 22, 50);
        try std.testing.expectEqualStrings(
            "yesterday 23:50",
            formatNoteTimestamp(&buf, just_before_midnight, just_after_midnight, lt),
        );

        // Across New Year: 31 Dec 2025 23:45 local viewed on 1 Jan 2026 00:30 local
        // must read `yesterday 23:45`, while 30 Dec 2025 includes the year.
        const new_year_now = utcMs(2025, 12, 31, 23, 30); // 2026-01-01 00:30 local
        const dec31 = utcMs(2025, 12, 31, 22, 45); // 2025-12-31 23:45 local
        const dec30 = utcMs(2025, 12, 30, 17, 0); // 2025-12-30 18:00 local
        try std.testing.expectEqualStrings(
            "yesterday 23:45",
            formatNoteTimestamp(&buf, dec31, new_year_now, lt),
        );
        try std.testing.expectEqualStrings(
            "Tue 30 Dec 2025 18:00",
            formatNoteTimestamp(&buf, dec30, new_year_now, lt),
        );

        // History heading across New Year also labels 31 Dec as Yesterday.
        var hbuf: [max_day_heading_bytes]u8 = undefined;
        const jan1_day = lt.dayNumber(new_year_now);
        try std.testing.expectEqualStrings(
            "Yesterday",
            formatHistoryDayHeading(&hbuf, lt.dayNumber(dec31), jan1_day),
        );
        try std.testing.expectEqualStrings(
            "Tue 30 Dec 2025",
            formatHistoryDayHeading(&hbuf, lt.dayNumber(dec30), jan1_day),
        );
    }

    var cbuf: [max_note_count_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("No notes", formatNoteCount(&cbuf, 0));
    try std.testing.expectEqualStrings("1 note", formatNoteCount(&cbuf, 1));
    try std.testing.expectEqualStrings("3 notes", formatNoteCount(&cbuf, 3));
}
