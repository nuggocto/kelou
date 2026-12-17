//! Integration tests that run the built kelou binary. This file is the test
//! root; the TUI and Waybar cases live in the files imported below.

const std = @import("std");
const kelou = @import("kelou");
const test_options = @import("test_options");
const process = @import("process.zig");

const Store = kelou.store.Store;
const test_support = kelou.test_support;

test {
    _ = @import("tui_test.zig");
    _ = @import("waybar_test.zig");
}

test "status and toggle before a database exists exit 0 silently and create nothing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    for ([_][]const []const u8{ &.{"status"}, &.{ "status", "--waybar" }, &.{"toggle"} }) |args| {
        const res = try process.runKelou(allocator, data_home, args);
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));
}

test "kelou open passes absolute executable path to xdg-terminal-exec" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(tmp_abs);

    {
        const stub = try tmp.dir.createFile(std.testing.io, "xdg-terminal-exec", .{
            .permissions = .fromMode(0o755),
        });
        defer stub.close(std.testing.io);
        const stub_script = "#!/bin/sh\nprintf '%s\\n' \"$*\" > \"$STUB_LOG\"\n";
        try stub.writeStreamingAll(std.testing.io, stub_script);
    }

    const log_path = try std.fmt.allocPrint(allocator, "{s}/open.log", .{tmp_abs});
    defer allocator.free(log_path);

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("PATH", tmp_abs);
    try env_map.put("STUB_LOG", log_path);

    const res = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{ test_options.kelou_bin, "open" },
        .environ_map = &env_map,
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = try std.Io.Dir.cwd().realPathFile(
        std.testing.io,
        test_options.kelou_bin,
        &exe_buf,
    );
    const expected = try std.fmt.allocPrint(allocator, "{s}\n", .{exe_buf[0..exe_len]});
    defer allocator.free(expected);

    const log = try tmp.dir.readFileAlloc(std.testing.io, "open.log", allocator, .limited(4096));
    defer allocator.free(log);
    try std.testing.expectEqualStrings(expected, log);
}

test "kelou explains a newer database schema instead of printing a raw error name" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });

    {
        const now_ms: i64 = 1_700_000_000_000;
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        db.close();
    }
    {
        var raw = try kelou.sqlite.Db.open(db_path, .read_write);
        defer raw.close();
        try raw.exec("PRAGMA user_version = 4;");
    }

    const res = try process.runKelou(allocator, data_home, &.{});
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, res.term);
    try std.testing.expectEqualStrings("", res.stdout);
    try std.testing.expectEqualStrings(
        "kelou: this kelou is older than the database; update kelou\n",
        res.stderr,
    );
}
