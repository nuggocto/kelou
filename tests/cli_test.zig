const std = @import("std");
const kelou = @import("kelou");
const test_options = @import("test_options");

const Store = kelou.store.Store;
const test_support = kelou.test_support;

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

    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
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

    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));
}

test "kelou status and toggle report running and paused focus interval" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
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

    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    const res = try runKelou(allocator, data_home, &.{"bogus"});
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, res.term);
    try std.testing.expectEqualStrings("", res.stdout);
    try std.testing.expect(std.mem.startsWith(u8, res.stderr, "Usage:\n"));
}

fn readLineWithTimeout(fd: std.posix.fd_t, buf: []u8, timeout_ms: i32) ![]const u8 {
    var len: usize = 0;
    const deadline_ms = kelou.clock.nowMs(std.testing.io) + timeout_ms;

    while (len < buf.len) {
        const remaining = deadline_ms - kelou.clock.nowMs(std.testing.io);
        if (remaining <= 0) return error.Timeout;

        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&fds, @intCast(remaining));
        if (ready == 0) return error.Timeout;

        const n = try std.posix.read(fd, buf[len .. len + 1]);
        if (n == 0) return error.EndOfStream;
        len += 1;
        if (buf[len - 1] == '\n') return buf[0..len];
    }

    return error.LineTooLong;
}

test "kelou status --waybar --watch emits idle then running task JSON" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", data_home);
    try env_map.put("HOME", data_home);

    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ test_options.kelou_bin, "status", "--waybar", "--watch" },
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(std.testing.io);

    const stdout_fd = child.stdout.?.handle;
    var line_buf: [kelou.waybar.max_line_bytes]u8 = undefined;

    const first_line = try readLineWithTimeout(stdout_fd, &line_buf, 3_000);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        first_line,
    );

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);

    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{
        .xdg_data_home = data_home,
        .home = data_home,
    });

    const title = "Watch from bar";
    {
        var db = try Store.open(db_path, .create, .{});
        defer db.close();

        const now_ms = kelou.clock.nowMs(std.testing.io);
        const task_id = try db.createTask(title);
        _ = try db.apply(.{ .switch_task = task_id }, now_ms);
        _ = try db.apply(.start_focus, now_ms);
    }

    const Parsed = struct {
        text: []const u8,
        tooltip: []const u8,
        class: []const []const u8,
    };

    const next_line = try readLineWithTimeout(stdout_fd, &line_buf, 3_000);
    const parsed = try std.json.parseFromSlice(
        Parsed,
        allocator,
        next_line[0 .. next_line.len - 1],
        .{},
    );
    defer parsed.deinit();

    try std.testing.expect(std.mem.endsWith(u8, parsed.value.text, " · " ++ title));
    try std.testing.expectEqualStrings(title, parsed.value.tooltip);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "focus", "running" }),
        parsed.value.class,
    );
}
