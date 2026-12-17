const std = @import("std");

pub const max_file_bytes: usize = 64 * 1024;
pub const max_line_bytes: usize = 512;
pub const too_large_warning = "quotes.txt is over 64 KiB";

pub const LoadResult = union(enum) {
    quote: []const u8,
    missing_or_empty,
    too_large,
};

/// Returns the trimmed line if it is valid UTF-8, non-empty, and at most
/// `max_line_bytes` bytes; otherwise returns `null`.
pub fn usableLine(raw_line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw_line, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed.len > max_line_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(trimmed)) return null;
    return trimmed;
}

/// Picks the quote for `day_number` (`day_number mod usable_count`) from `content`.
/// Skips blank, over-length, and invalid UTF-8 lines. Returns `null` if none remain.
pub fn pickForDay(content: []const u8, day_number: i64) ?[]const u8 {
    var count: usize = 0;
    var count_it = std.mem.splitScalar(u8, content, '\n');
    while (count_it.next()) |line| {
        if (usableLine(line) != null) count += 1;
    }
    if (count == 0) return null;

    const target: usize = @intCast(@mod(day_number, @as(i64, @intCast(count))));
    var idx: usize = 0;
    var pick_it = std.mem.splitScalar(u8, content, '\n');
    while (pick_it.next()) |line| {
        if (usableLine(line)) |clean| {
            if (idx == target) return clean;
            idx += 1;
        }
    }
    unreachable;
}

/// Reads `path` into a fixed 64 KiB (+1 sentinel byte) buffer without allocating
/// and copies the selected quote into `out_buf`. Never creates or writes the file.
pub fn loadForDay(
    io: std.Io,
    path: []const u8,
    day_number: i64,
    out_buf: *[max_line_bytes]u8,
) LoadResult {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return .missing_or_empty;
    defer file.close(io);

    var read_buf: [max_file_bytes + 1]u8 = undefined;
    var total: usize = 0;
    while (total < read_buf.len) {
        const n = std.posix.read(file.handle, read_buf[total..]) catch return .missing_or_empty;
        if (n == 0) break;
        total += n;
    }
    if (total > max_file_bytes) return .too_large;

    const chosen = pickForDay(read_buf[0..total], day_number) orelse return .missing_or_empty;
    @memcpy(out_buf[0..chosen.len], chosen);
    return .{ .quote = out_buf[0..chosen.len] };
}

test "pickForDay filters unusable lines and selects day mod count" {
    const too_long: [max_line_bytes + 1]u8 = @splat('x');
    const exact_max: [max_line_bytes]u8 = @splat('y');
    const mixed = "\n   \t\r\n" ++
        "  First quote  \r\n" ++
        too_long ++ "\n" ++
        "\xff\xfe invalid utf8\n" ++
        "Second quote\n" ++
        exact_max ++ "\n";

    const Case = struct {
        content: []const u8,
        day: i64,
        want: ?[]const u8,
    };
    const cases = [_]Case{
        .{ .content = "", .day = 0, .want = null },
        .{ .content = "  \n\t\r\n\xff\n" ++ too_long, .day = 5, .want = null },
        .{ .content = mixed, .day = 0, .want = "First quote" },
        .{ .content = mixed, .day = 1, .want = "Second quote" },
        .{ .content = mixed, .day = 2, .want = &exact_max },
        .{ .content = mixed, .day = 20785, .want = "Second quote" }, // 20785 % 3 == 1
    };

    for (cases) |c| {
        const got = pickForDay(c.content, c.day);
        if (c.want) |w| {
            try std.testing.expectEqualStrings(w, got.?);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), got);
        }
    }
}
