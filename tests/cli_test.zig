const std = @import("std");
const kelou = @import("kelou");
const test_options = @import("test_options");

const Store = kelou.store.Store;

fn runKelou(
    allocator: std.mem.Allocator,
    xdg_data_home: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    var argv_buf: [8][]const u8 = undefined;
    std.debug.assert(args.len + 1 <= argv_buf.len);
    argv_buf[0] = test_options.kelou_bin;
    for (args, 0..) |arg, i| {
        argv_buf[i + 1] = arg;
    }

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", xdg_data_home);
    try env_map.put("HOME", xdg_data_home);

    return std.process.run(allocator, std.testing.io, .{
        .argv = argv_buf[0 .. args.len + 1],
        .environ_map = &env_map,
    });
}

fn tempDirAbsPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buf);
    return allocator.dupe(u8, buf[0..len]);
}

fn countDirEntries(dir: std.Io.Dir) !usize {
    var iter = dir.iterate();
    var count: usize = 0;
    while (try iter.next(std.testing.io)) |_| {
        count += 1;
    }
    return count;
}

fn isMmSs(s: []const u8) bool {
    if (s.len != 5) return false;
    return std.ascii.isDigit(s[0]) and
        std.ascii.isDigit(s[1]) and
        s[2] == ':' and
        std.ascii.isDigit(s[3]) and
        std.ascii.isDigit(s[4]);
}

test "kelou status and toggle before any database exit 0 and create nothing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const data_home = try tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    {
        const res = try runKelou(allocator, data_home, &.{"status"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }

    {
        const res = try runKelou(allocator, data_home, &.{"toggle"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }

    try std.testing.expectEqual(@as(usize, 0), try countDirEntries(tmp.dir));
}

test "kelou status and toggle report running and paused focus interval" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_home = try tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);

    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{
        .xdg_data_home = data_home,
        .home = data_home,
    });

    const title = "Ship status command";
    {
        var db = try Store.open(db_path, .create, .{});
        defer db.close();

        const now_ms = kelou.clock.nowMs(std.testing.io);
        const task_id = try db.createTask(title);
        _ = try db.apply(.{ .switch_task = task_id }, now_ms);
        _ = try db.apply(.start_focus, now_ms);
    }

    // Running focus prints `MM:SS · <title>\n`.
    {
        const res = try runKelou(allocator, data_home, &.{"status"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const suffix = " · " ++ title ++ "\n";
        try std.testing.expect(std.mem.endsWith(u8, res.stdout, suffix));
        const time_prefix = res.stdout[0 .. res.stdout.len - suffix.len];
        try std.testing.expect(isMmSs(time_prefix));
    }

    // Toggle pauses the focus interval.
    {
        const res = try runKelou(allocator, data_home, &.{"toggle"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }

    // Status now starts with `Paused · `.
    {
        const res = try runKelou(allocator, data_home, &.{"status"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);
        try std.testing.expect(std.mem.startsWith(u8, res.stdout, "Paused · "));
        try std.testing.expect(std.mem.endsWith(u8, res.stdout, " · " ++ title ++ "\n"));
    }
}

test "kelou bogus prints usage and exits 2" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_home = try tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    const res = try runKelou(allocator, data_home, &.{"bogus"});
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, res.term);
    try std.testing.expectEqualStrings("", res.stdout);
    try std.testing.expect(std.mem.startsWith(u8, res.stderr, "Usage:\n"));
}
