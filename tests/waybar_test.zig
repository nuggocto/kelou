//! Waybar status output, the `--watch` loop, and `kelou setup waybar`.

const std = @import("std");
const kelou = @import("kelou");
const test_options = @import("test_options");
const process = @import("process.zig");

const Store = kelou.store.Store;
const test_support = kelou.test_support;

test "status --waybar prints nothing when idle and one JSON line when running" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });

    const now_ms = kelou.clock.nowMs(std.testing.io);
    const clk = kelou.clock.Clock.fixed(&now_ms);
    {
        var db = try Store.open(db_path, .create, .{ .clock = clk });
        defer db.close();
        const task_id = try db.addTask("Focus task", clk);
        _ = try db.addNote(task_id, now_ms, "Check Tab on an empty list.", clk);
    }

    // Idle with an existing task and note still prints nothing.
    {
        const res = try process.runKelou(allocator, data_home, &.{ "status", "--waybar" });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }

    {
        var db = try Store.open(db_path, .read_write, .{ .clock = clk });
        defer db.close();
        _ = try db.apply(.start_focus, clk);
    }

    const res = try process.runKelou(allocator, data_home, &.{ "status", "--waybar" });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    try std.testing.expectEqualStrings("", res.stderr);
    try std.testing.expect(res.stdout.len > 0 and res.stdout[res.stdout.len - 1] == '\n');
    const body = res.stdout[0 .. res.stdout.len - 1];
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, body, '\n'));

    const Payload = struct {
        text: []const u8,
        tooltip: []const u8,
        class: []const []const u8,
    };
    const parsed = try std.json.parseFromSlice(Payload, allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.endsWith(u8, parsed.value.text, " · Focus task"));
    try std.testing.expectEqualStrings(
        "Focus task\nCheck Tab on an empty list.",
        parsed.value.tooltip,
    );
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "focus", "running" }),
        parsed.value.class,
    );
}

test "watcher emits idle, picks up running task, and exits 0 when pipe closes" {
    const linux = std.os.linux;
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
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(std.testing.io);

    var line_buf: [kelou.waybar.max_line_bytes]u8 = undefined;
    const idle_line = try readLineWithTimeout(child.stdout.?.handle, &line_buf, 2_000);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        idle_line,
    );

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });
    {
        const now_ms = kelou.clock.nowMs(std.testing.io);
        const clk = kelou.clock.Clock.fixed(&now_ms);
        var db = try Store.open(db_path, .create, .{ .clock = clk });
        defer db.close();
        _ = try db.addTask("Watch from bar", clk);
        _ = try db.apply(.start_focus, clk);
    }

    const run_line = try readLineWithTimeout(child.stdout.?.handle, &line_buf, 2_000);
    try std.testing.expect(std.mem.indexOf(u8, run_line, " · Watch from bar\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, run_line, "[\"focus\",\"running\"]") != null);

    child.stdout.?.close(std.testing.io);
    child.stdout = null;
    const exit_status = try process.waitExit(child.id.?, 2_000);
    child.id = null;
    try std.testing.expect(linux.W.IFEXITED(exit_status));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(exit_status));
}

fn readLineWithTimeout(fd: std.posix.fd_t, buf: []u8, timeout_ms: i32) ![]const u8 {
    var len: usize = 0;
    const deadline_ms = kelou.clock.nowMs(std.testing.io) + timeout_ms;
    while (len < buf.len) {
        const remaining = deadline_ms - kelou.clock.nowMs(std.testing.io);
        if (remaining <= 0) return error.Timeout;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, @intCast(remaining)) == 0) return error.Timeout;
        const n = try std.posix.read(fd, buf[len .. len + 1]);
        if (n == 0) return error.EndOfStream;
        len += 1;
        if (buf[len - 1] == '\n') return buf[0..len];
    }
    return error.LineTooLong;
}

test "Waybar setup backs up once and restore keeps later edits" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(home);
    const dir = try tmp.dir.createDirPathOpen(io, ".config/waybar", .{});
    defer dir.close(io);
    const original = "/* existing customisations, no final newline */";
    try dir.writeFile(io, .{ .sub_path = "style.css", .data = original });

    const setup = &.{ "setup", "waybar" };
    try expectSetupExit(home, setup, 0);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(original, try dir.readFile(io, "kelou/style.css.1.bak", &buf));
    const installed = try dir.readFileAlloc(io, "style.css", allocator, .limited(1024));
    defer allocator.free(installed);
    try std.testing.expect(std.mem.indexOf(u8, installed, "kelou/kelou.css") != null);
    try dir.access(io, "kelou/kelou.css", .{});
    try expectSetupExit(home, setup, 0);
    try std.testing.expectEqualStrings(installed, try dir.readFile(io, "style.css", &buf));

    const extra = "/* my later edit */\n";
    const edited = try std.mem.concat(allocator, u8, &.{ installed, extra });
    defer allocator.free(edited);
    try dir.writeFile(io, .{ .sub_path = "style.css", .data = edited });
    try expectSetupExit(home, &.{ "setup", "waybar", "--restore" }, 0);
    try std.testing.expectEqualStrings(original ++ extra, try dir.readFile(io, "style.css", &buf));
    try expectSetupExit(home, setup, 0);
    try std.testing.expectEqualStrings(original, try dir.readFile(io, "kelou/style.css.1.bak", &buf));
    try std.testing.expectEqualStrings(original ++ extra, try dir.readFile(io, "kelou/style.css.2.bak", &buf));
}

test "Waybar setup leaves a customised badge and the active stylesheet intact" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(home);
    const dir = try tmp.dir.createDirPathOpen(io, ".config/waybar", .{});
    defer dir.close(io);
    try dir.createDir(io, "kelou", .default_dir);
    try dir.writeFile(io, .{ .sub_path = "style.css", .data = "/* original */" });
    try dir.writeFile(io, .{ .sub_path = "kelou/kelou.css", .data = "/* customised */" });
    try expectSetupExit(home, &.{ "setup", "waybar" }, 1);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/* customised */", try dir.readFile(io, "kelou/kelou.css", &buf));
    try std.testing.expectEqualStrings("/* original */", try dir.readFile(io, "style.css", &buf));
}

test "Waybar adoption requires consent and preserves surrounding rules" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(home);
    const dir = try tmp.dir.createDirPathOpen(io, ".config/waybar", .{});
    defer dir.close(io);
    const setup = &.{ "setup", "waybar" };
    const adopt = &.{ "setup", "waybar", "--adopt" };
    const restore = &.{ "setup", "waybar", "--restore" };
    const line = "@import url(\"kelou/kelou.css\");\n";
    const manual = "/* before */\n" ++ line ++ "/* after */\n";
    var buf: [512]u8 = undefined;

    try dir.writeFile(io, .{ .sub_path = "style.css", .data = "" });
    try expectSetupExit(home, setup, 0);
    try dir.writeFile(io, .{ .sub_path = "style.css", .data = manual });
    try expectSetupExit(home, setup, 0);
    try expectSetupExit(home, restore, 0);
    try std.testing.expectEqualStrings(manual, try dir.readFile(io, "style.css", &buf));

    try expectSetupExit(home, adopt, 0);
    try expectSetupExit(home, adopt, 0);
    try std.testing.expectEqualStrings(manual, try dir.readFile(io, "kelou/style.css.2.bak", &buf));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "kelou/style.css.3.bak", .{}));
    try expectSetupExit(home, restore, 0);
    try std.testing.expectEqualStrings("/* before */\n/* after */\n", try dir.readFile(io, "style.css", &buf));

    for ([_][]const u8{ line ++ line, "/*\n" ++ line ++ "*/", "" }) |invalid| {
        try dir.writeFile(io, .{ .sub_path = "style.css", .data = invalid });
        try expectSetupExit(home, adopt, 1);
        try std.testing.expectEqualStrings(invalid, try dir.readFile(io, "style.css", &buf));
    }
    try dir.writeFile(io, .{ .sub_path = "style.css", .data = manual });
    try dir.writeFile(io, .{ .sub_path = "kelou/tea-symbolic.svg", .data = "custom" });
    try expectSetupExit(home, adopt, 1);
    try std.testing.expectEqualStrings(manual, try dir.readFile(io, "style.css", &buf));
    try std.testing.expectEqualStrings("custom", try dir.readFile(io, "kelou/tea-symbolic.svg", &buf));
}

fn expectSetupExit(home: []const u8, args: []const []const u8, code: u8) !void {
    const allocator = std.testing.allocator;
    const result = try process.runKelou(allocator, home, args);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
}
