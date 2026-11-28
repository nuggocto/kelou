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
        _ = try db.apply(.{ .switch_task = task_id }, kelou.clock.Clock.fixed(&now_ms));
        _ = try db.apply(.start_focus, kelou.clock.Clock.fixed(&now_ms));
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
        _ = try db.apply(.{ .switch_task = task_id }, kelou.clock.Clock.fixed(&now_ms));
        _ = try db.apply(.start_focus, kelou.clock.Clock.fixed(&now_ms));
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

test "kelou status --waybar --watch exits 0 when stdout pipe closes while idle" {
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
    const first_line = try readLineWithTimeout(child.stdout.?.handle, &line_buf, 3_000);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        first_line,
    );

    // Closing the read end must wake the idle watcher and exit 0 promptly.
    child.stdout.?.close(std.testing.io);
    child.stdout = null;

    const exit_status = try waitChildExit(child.id.?, 2_000);
    child.id = null;

    try std.testing.expect(linux.W.IFEXITED(exit_status));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(exit_status));
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.os.linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => written += rc,
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn waitForPtyText(
    allocator: std.mem.Allocator,
    master_fd: std.posix.fd_t,
    accum: *std.ArrayList(u8),
    needle: []const u8,
    timeout_ms: i64,
) !void {
    const deadline_ms = kelou.clock.nowMs(std.testing.io) + timeout_ms;
    var tmp: [2048]u8 = undefined;

    while (std.mem.indexOf(u8, accum.items, needle) == null) {
        const remaining = deadline_ms - kelou.clock.nowMs(std.testing.io);
        if (remaining <= 0) return error.Timeout;

        var fds = [_]std.posix.pollfd{.{
            .fd = master_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&fds, @intCast(remaining));
        if (ready == 0) return error.Timeout;

        const n = std.posix.read(master_fd, &tmp) catch |err| switch (err) {
            error.InputOutput => return error.EndOfStream,
            else => return err,
        };
        if (n == 0) return error.EndOfStream;
        try accum.appendSlice(allocator, tmp[0..n]);
    }
}

fn waitChildExit(pid: std.posix.pid_t, timeout_ms: i64) !u32 {
    const linux = std.os.linux;
    const deadline_ms = kelou.clock.nowMs(std.testing.io) + timeout_ms;
    var status: i32 = 0;

    while (true) {
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(pid))) {
            return @bitCast(status);
        }
        if (kelou.clock.nowMs(std.testing.io) >= deadline_ms) return error.Timeout;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake);
    }
}

const PtyChild = struct {
    master_fd: std.posix.fd_t,
    pid: std.posix.pid_t,

    fn spawn(allocator: std.mem.Allocator, data_home: []const u8) !PtyChild {
        const linux = std.os.linux;

        const open_flags: c_int = @bitCast(linux.O{ .ACCMODE = .RDWR, .NOCTTY = true });
        const master_raw = posix_openpt(open_flags);
        if (master_raw < 0) return error.OpenPtyFailed;
        const master_fd: std.posix.fd_t = master_raw;
        errdefer _ = linux.close(master_fd);

        if (grantpt(master_fd) != 0 or unlockpt(master_fd) != 0) return error.OpenPtyFailed;
        const slave_name = ptsname(master_fd) orelse return error.OpenPtyFailed;

        const slave_rc = linux.open(slave_name, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
        if (linux.errno(slave_rc) != .SUCCESS) return error.OpenPtyFailed;
        const slave_fd: std.posix.fd_t = @intCast(slave_rc);

        var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        _ = linux.ioctl(slave_fd, linux.T.IOCSWINSZ, @intFromPtr(&ws));

        const bin_z = try allocator.dupeSentinel(u8, test_options.kelou_bin, 0);
        defer allocator.free(bin_z);
        const xdg_env = try std.fmt.allocPrintSentinel(
            allocator,
            "XDG_DATA_HOME={s}",
            .{data_home},
            0,
        );
        defer allocator.free(xdg_env);
        const home_env = try std.fmt.allocPrintSentinel(
            allocator,
            "HOME={s}",
            .{data_home},
            0,
        );
        defer allocator.free(home_env);
        const term_env: [:0]const u8 = "TERM=xterm-256color";

        const argv = [_:null]?[*:0]const u8{bin_z.ptr};
        const envp = [_:null]?[*:0]const u8{ xdg_env.ptr, home_env.ptr, term_env.ptr };

        const fork_rc = linux.fork();
        if (linux.errno(fork_rc) != .SUCCESS) {
            _ = linux.close(slave_fd);
            return error.ForkFailed;
        }

        if (fork_rc == 0) {
            _ = linux.close(master_fd);
            _ = linux.setsid();
            _ = linux.ioctl(slave_fd, linux.T.IOCSCTTY, 0);
            _ = linux.dup2(slave_fd, 0);
            _ = linux.dup2(slave_fd, 1);
            _ = linux.dup2(slave_fd, 2);
            if (slave_fd > 2) _ = linux.close(slave_fd);
            _ = linux.execve(bin_z.ptr, &argv, &envp);
            linux.exit_group(127);
        }

        _ = linux.close(slave_fd);
        return .{
            .master_fd = master_fd,
            .pid = @intCast(fork_rc),
        };
    }

    fn deinit(self: *PtyChild) void {
        const linux = std.os.linux;
        if (self.pid > 0) {
            _ = linux.kill(self.pid, std.posix.SIG.KILL);
            var reap_status: i32 = 0;
            _ = linux.waitpid(self.pid, &reap_status, 0);
            self.pid = 0;
        }
        _ = linux.close(self.master_fd);
    }
};

test "kelou TUI under PTY adds task, starts focus, agrees with status, quits on Q" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    var pty = try PtyChild.spawn(allocator, data_home);
    defer pty.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try waitForPtyText(allocator, pty.master_fd, &output, "No current task", 3_000);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "\x1b]2;Kelou\x1b\\") != null);

    try writeAllFd(pty.master_fd, "a");
    try waitForPtyText(allocator, pty.master_fd, &output, "New task", 3_000);

    try writeAllFd(pty.master_fd, "Ship the TUI\r");
    try waitForPtyText(allocator, pty.master_fd, &output, "Ship the TUI", 3_000);

    try writeAllFd(pty.master_fd, " ");
    try waitForPtyText(allocator, pty.master_fd, &output, "Focus  ", 3_000);

    // Confirm `kelou status` sees the live running focus interval.
    {
        const res = try runKelou(allocator, data_home, &.{"status"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const suffix = " · Ship the TUI\n";
        try std.testing.expect(std.mem.endsWith(u8, res.stdout, suffix));
        const time_prefix = res.stdout[0 .. res.stdout.len - suffix.len];
        try std.testing.expect(isMmSs(time_prefix));
    }

    // Capital Q must quit cleanly with exit 0 (case-insensitive shortcut rule).
    try writeAllFd(pty.master_fd, "Q");
    const exit_status = try waitChildExit(pty.pid, 3_000);
    pty.pid = 0;

    try std.testing.expect(linux.W.IFEXITED(exit_status));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(exit_status));
}

test "kelou TUI under PTY renders existing Current task on reopen" {
    const linux = std.os.linux;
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

    // Avoid spaces so libvaxis cannot optimize blank-screen spaces into CSI cursor moves.
    const title = "Reopened-task-title";
    {
        var db = try Store.open(db_path, .create, .{});
        defer db.close();

        const now_ms = kelou.clock.nowMs(std.testing.io);
        _ = try db.createCurrentTask(title, kelou.clock.Clock.fixed(&now_ms));
        _ = try db.apply(.start_focus, kelou.clock.Clock.fixed(&now_ms));
    }

    var pty = try PtyChild.spawn(allocator, data_home);
    defer pty.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try waitForPtyText(allocator, pty.master_fd, &output, title, 3_000);
    try waitForPtyText(allocator, pty.master_fd, &output, "Focus  ", 3_000);

    try writeAllFd(pty.master_fd, "q");
    const exit_status = try waitChildExit(pty.pid, 3_000);
    pty.pid = 0;

    try std.testing.expect(linux.W.IFEXITED(exit_status));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(exit_status));
}

fn writeExecutableStub(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    const file = try dir.createFile(std.testing.io, name, .{
        .permissions = .fromMode(0o755),
    });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, content);
}

fn runKelouOpen(
    allocator: std.mem.Allocator,
    script_path: []const u8,
    path_env: []const u8,
    log_path: []const u8,
    hypr_sig: ?[]const u8,
    terminal_env: ?[]const u8,
) !std.process.RunResult {
    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("PATH", path_env);
    try env_map.put("STUB_LOG", log_path);
    if (hypr_sig) |sig| try env_map.put("HYPRLAND_INSTANCE_SIGNATURE", sig);
    if (terminal_env) |term| try env_map.put("TERMINAL", term);

    return std.process.run(allocator, std.testing.io, .{
        .argv = &.{script_path},
        .environ_map = &env_map,
    });
}

fn readLogFile(allocator: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.io, name, allocator, .limited(4096));
}

test "contrib/kelou-open focuses Hyprland window or launches default terminal" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(tmp_abs);

    // Case 1: Hyprland with an existing Kelou client dispatches focus only.
    {
        try tmp.dir.createDir(std.testing.io, "case1", .default_dir);
        var case_dir = try tmp.dir.openDir(std.testing.io, "case1", .{});
        defer case_dir.close(std.testing.io);

        try writeExecutableStub(
            case_dir,
            "hyprctl",
            "#!/bin/sh\n" ++
                "if [ \"$1\" = \"clients\" ]; then\n" ++
                "  printf '[{\"title\": \"Kelou\"}]\\n'\n" ++
                "else\n" ++
                "  printf 'hyprctl:%s\\n' \"$*\" >> \"$STUB_LOG\"\n" ++
                "fi\n",
        );
        try writeExecutableStub(
            case_dir,
            "xdg-terminal-exec",
            "#!/bin/sh\nprintf 'xdg:%s\\n' \"$*\" >> \"$STUB_LOG\"\n",
        );

        const bin_dir = try std.fmt.allocPrint(allocator, "{s}/case1", .{tmp_abs});
        defer allocator.free(bin_dir);
        const log_path = try std.fmt.allocPrint(allocator, "{s}/case1.log", .{tmp_abs});
        defer allocator.free(log_path);

        const res = try runKelouOpen(
            allocator,
            test_options.kelou_open,
            bin_dir,
            log_path,
            "test-sig",
            null,
        );
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const log = try readLogFile(allocator, tmp.dir, "case1.log");
        defer allocator.free(log);
        try std.testing.expectEqualStrings(
            "hyprctl:dispatch focuswindow title:^(Kelou)$\n",
            log,
        );
    }

    // Case 2: Hyprland with no exact Kelou client launches xdg-terminal-exec kelou.
    {
        try tmp.dir.createDir(std.testing.io, "case2", .default_dir);
        var case_dir = try tmp.dir.openDir(std.testing.io, "case2", .{});
        defer case_dir.close(std.testing.io);

        try writeExecutableStub(
            case_dir,
            "hyprctl",
            "#!/bin/sh\n" ++
                "if [ \"$1\" = \"clients\" ]; then\n" ++
                "  printf '[{\"title\": \"Firefox\"},{\"title\": \"Kelou - docs\"}]\\n'\n" ++
                "else\n" ++
                "  printf 'hyprctl:%s\\n' \"$*\" >> \"$STUB_LOG\"\n" ++
                "fi\n",
        );
        try writeExecutableStub(
            case_dir,
            "xdg-terminal-exec",
            "#!/bin/sh\nprintf 'xdg:%s\\n' \"$*\" >> \"$STUB_LOG\"\n",
        );

        const bin_dir = try std.fmt.allocPrint(allocator, "{s}/case2", .{tmp_abs});
        defer allocator.free(bin_dir);
        const log_path = try std.fmt.allocPrint(allocator, "{s}/case2.log", .{tmp_abs});
        defer allocator.free(log_path);

        const res = try runKelouOpen(
            allocator,
            test_options.kelou_open,
            bin_dir,
            log_path,
            "test-sig",
            null,
        );
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const log = try readLogFile(allocator, tmp.dir, "case2.log");
        defer allocator.free(log);
        try std.testing.expectEqualStrings("xdg:kelou\n", log);
    }

    // Case 3: Outside Hyprland launches xdg-terminal-exec kelou without calling hyprctl.
    {
        const bin_dir = try std.fmt.allocPrint(allocator, "{s}/case1", .{tmp_abs});
        defer allocator.free(bin_dir);
        const log_path = try std.fmt.allocPrint(allocator, "{s}/case3.log", .{tmp_abs});
        defer allocator.free(log_path);

        const res = try runKelouOpen(
            allocator,
            test_options.kelou_open,
            bin_dir,
            log_path,
            null,
            null,
        );
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const log = try readLogFile(allocator, tmp.dir, "case3.log");
        defer allocator.free(log);
        try std.testing.expectEqualStrings("xdg:kelou\n", log);
    }

    // Case 4: No xdg-terminal-exec falls back to $TERMINAL -e kelou.
    {
        try tmp.dir.createDir(std.testing.io, "case4", .default_dir);
        var case_dir = try tmp.dir.openDir(std.testing.io, "case4", .{});
        defer case_dir.close(std.testing.io);

        try writeExecutableStub(
            case_dir,
            "fake-term",
            "#!/bin/sh\nprintf 'term:%s\\n' \"$*\" >> \"$STUB_LOG\"\n",
        );

        const bin_dir = try std.fmt.allocPrint(allocator, "{s}/case4", .{tmp_abs});
        defer allocator.free(bin_dir);
        const log_path = try std.fmt.allocPrint(allocator, "{s}/case4.log", .{tmp_abs});
        defer allocator.free(log_path);

        const res = try runKelouOpen(
            allocator,
            test_options.kelou_open,
            bin_dir,
            log_path,
            null,
            "fake-term",
        );
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const log = try readLogFile(allocator, tmp.dir, "case4.log");
        defer allocator.free(log);
        try std.testing.expectEqualStrings("term:-e kelou\n", log);
    }

    // Case 5: Neither xdg-terminal-exec nor $TERMINAL exits 1 with an error on stderr.
    {
        try tmp.dir.createDir(std.testing.io, "case5", .default_dir);
        const bin_dir = try std.fmt.allocPrint(allocator, "{s}/case5", .{tmp_abs});
        defer allocator.free(bin_dir);
        const log_path = try std.fmt.allocPrint(allocator, "{s}/case5.log", .{tmp_abs});
        defer allocator.free(log_path);

        const res = try runKelouOpen(
            allocator,
            test_options.kelou_open,
            bin_dir,
            log_path,
            null,
            null,
        );
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings(
            "kelou-open: install xdg-terminal-exec or set TERMINAL\n",
            res.stderr,
        );
    }

    // Case 6: Copied next to a sibling kelou binary, launches that sibling even without PATH.
    {
        try tmp.dir.createDir(std.testing.io, "case6_bin", .default_dir);
        var bin_handle = try tmp.dir.openDir(std.testing.io, "case6_bin", .{});
        defer bin_handle.close(std.testing.io);
        try writeExecutableStub(
            bin_handle,
            "xdg-terminal-exec",
            "#!/bin/sh\nprintf 'xdg:%s\\n' \"$*\" >> \"$STUB_LOG\"\n",
        );

        try tmp.dir.createDir(std.testing.io, "case6_install", .default_dir);
        var install_dir = try tmp.dir.openDir(std.testing.io, "case6_install", .{});
        defer install_dir.close(std.testing.io);

        const script_src = try std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            test_options.kelou_open,
            allocator,
            .limited(8192),
        );
        defer allocator.free(script_src);
        try writeExecutableStub(install_dir, "kelou-open", script_src);
        try writeExecutableStub(install_dir, "kelou", "#!/bin/sh\nexit 0\n");

        const script_path = try std.fmt.allocPrint(
            allocator,
            "{s}/case6_install/kelou-open",
            .{tmp_abs},
        );
        defer allocator.free(script_path);
        const bin_dir = try std.fmt.allocPrint(allocator, "{s}/case6_bin", .{tmp_abs});
        defer allocator.free(bin_dir);
        const log_path = try std.fmt.allocPrint(allocator, "{s}/case6.log", .{tmp_abs});
        defer allocator.free(log_path);

        const res = try runKelouOpen(allocator, script_path, bin_dir, log_path, null, null);
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stderr);

        const log = try readLogFile(allocator, tmp.dir, "case6.log");
        defer allocator.free(log);
        const expected = try std.fmt.allocPrint(
            allocator,
            "xdg:{s}/case6_install/kelou\n",
            .{tmp_abs},
        );
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, log);
    }
}
