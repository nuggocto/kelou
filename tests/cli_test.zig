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
    var argv_buf: [6][]const u8 = undefined;
    argv_buf[0] = test_options.kelou_bin;
    for (args, 0..) |arg, i| argv_buf[i + 1] = arg;

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", xdg_data_home);
    try env_map.put("HOME", xdg_data_home);

    return std.process.run(allocator, std.testing.io, .{
        .argv = argv_buf[0 .. args.len + 1],
        .environ_map = &env_map,
    });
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

test "status and toggle before a database exists exit 0 silently and create nothing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    for ([_][]const []const u8{ &.{"status"}, &.{ "status", "--waybar" }, &.{"toggle"} }) |args| {
        const res = try runKelou(allocator, data_home, args);
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));
}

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
        const res = try runKelou(allocator, data_home, &.{ "status", "--waybar" });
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

    const res = try runKelou(allocator, data_home, &.{ "status", "--waybar" });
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
    const exit_status = try waitChildExit(child.id.?, 2_000);
    child.id = null;
    try std.testing.expect(linux.W.IFEXITED(exit_status));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(exit_status));
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

const PtyChild = struct {
    master_fd: std.posix.fd_t,
    pid: std.posix.pid_t,

    fn spawn(
        allocator: std.mem.Allocator,
        data_home: []const u8,
        visual: ?[]const u8,
    ) !PtyChild {
        return spawnWithSize(allocator, data_home, visual, 80, 24);
    }

    fn spawnWithSize(
        allocator: std.mem.Allocator,
        data_home: []const u8,
        visual: ?[]const u8,
        cols: u16,
        rows: u16,
    ) !PtyChild {
        const linux = std.os.linux;
        const flags: c_int = @bitCast(linux.O{ .ACCMODE = .RDWR, .NOCTTY = true });
        const master_fd: std.posix.fd_t = posix_openpt(flags);
        if (master_fd < 0) return error.OpenPtyFailed;
        errdefer _ = linux.close(master_fd);
        if (grantpt(master_fd) != 0 or unlockpt(master_fd) != 0) return error.OpenPtyFailed;
        const slave_name = ptsname(master_fd) orelse return error.OpenPtyFailed;
        const slave_rc = linux.open(slave_name, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
        if (linux.errno(slave_rc) != .SUCCESS) return error.OpenPtyFailed;
        const slave_fd: std.posix.fd_t = @intCast(slave_rc);

        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = linux.ioctl(slave_fd, linux.T.IOCSWINSZ, @intFromPtr(&ws));

        const bin_z = try allocator.dupeSentinel(u8, test_options.kelou_bin, 0);
        defer allocator.free(bin_z);
        const xdg = try std.fmt.allocPrintSentinel(allocator, "XDG_DATA_HOME={s}", .{data_home}, 0);
        defer allocator.free(xdg);
        const rt = try std.fmt.allocPrintSentinel(
            allocator,
            "XDG_RUNTIME_DIR={s}",
            .{data_home},
            0,
        );
        defer allocator.free(rt);
        const home = try std.fmt.allocPrintSentinel(allocator, "HOME={s}", .{data_home}, 0);
        defer allocator.free(home);
        const path_env: [:0]const u8 = "PATH=/usr/local/bin:/usr/bin:/bin";
        const term: [:0]const u8 = "TERM=xterm-256color";
        const vis_z = if (visual) |v|
            try std.fmt.allocPrintSentinel(allocator, "VISUAL={s}", .{v}, 0)
        else
            null;
        defer if (vis_z) |v| allocator.free(v);
        const argv = [_:null]?[*:0]const u8{bin_z.ptr};
        const envp = [_:null]?[*:0]const u8{
            xdg.ptr,
            rt.ptr,
            home.ptr,
            path_env.ptr,
            term.ptr,
            if (vis_z) |v| v.ptr else null,
        };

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
        return .{ .master_fd = master_fd, .pid = @intCast(fork_rc) };
    }

    fn deinit(self: *PtyChild) void {
        const linux = std.os.linux;
        if (self.pid > 0) {
            _ = linux.kill(self.pid, std.posix.SIG.KILL);
            var st: i32 = 0;
            _ = linux.waitpid(self.pid, &st, 0);
            self.pid = 0;
        }
        _ = linux.close(self.master_fd);
    }
};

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
        if (try std.posix.poll(&fds, @intCast(remaining)) == 0) return error.Timeout;
        const n = std.posix.read(master_fd, &tmp) catch |err| switch (err) {
            error.InputOutput => return error.EndOfStream,
            else => return err,
        };
        if (n == 0) return error.EndOfStream;
        try accum.appendSlice(allocator, tmp[0..n]);
    }
}

test "TUI under PTY adds task, starts focus, agrees with status, quits, and reopens" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    // Stub editor writes a note into the temp file passed as $1.
    const stub_path = try std.fmt.allocPrint(allocator, "{s}/stub-editor.sh", .{data_home});
    defer allocator.free(stub_path);
    {
        const f = try tmp.dir.createFile(std.testing.io, "stub-editor.sh", .{
            .permissions = .fromMode(0o755),
        });
        defer f.close(std.testing.io);
        const script = "#!/bin/sh\nprintf 'Next: check Tab\\n' > \"$1\"\n";
        try f.writeStreamingAll(std.testing.io, script);
    }

    // Avoid spaces so libvaxis does not compress blank-screen spaces into CSI cursor moves.
    const title = "Ship-TUI";
    const second = "Next-Todo";
    {
        var pty = try PtyChild.spawn(allocator, data_home, stub_path);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "No current task", 2_000);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b]2;Kelou\x1b\\") != null);

        var dir_buf: [kelou.paths.max_path_bytes]u8 = undefined;
        const dir_path = try kelou.paths.dataDir(&dir_buf, .{ .xdg_data_home = data_home });
        var dir_st: linux.Statx = undefined;
        const st_rc = linux.statx(linux.AT.FDCWD, dir_path.ptr, 0, .{ .MODE = true }, &dir_st);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(st_rc));
        try std.testing.expectEqual(@as(u16, 0o700), dir_st.mode & 0o777);
        try writeAllFd(pty.master_fd, "a");
        try waitForPtyText(allocator, pty.master_fd, &out, "New task", 2_000);
        try writeAllFd(pty.master_fd, title ++ "\r");
        try waitForPtyText(allocator, pty.master_fd, &out, title, 2_000);
        try writeAllFd(pty.master_fd, " ");
        try waitForPtyText(allocator, pty.master_fd, &out, "Focus", 2_000);

        // Adding a second task puts it in Todo without replacing Current.
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "a");
        try waitForPtyText(allocator, pty.master_fd, &out, "New task", 2_000);
        try writeAllFd(pty.master_fd, second ++ "\r");
        try waitForPtyText(allocator, pty.master_fd, &out, second, 2_000);

        const res = try runKelou(allocator, data_home, &.{"status"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expect(std.mem.endsWith(u8, res.stdout, " · " ++ title ++ "\n"));

        // Open notes, add one via stub VISUAL, return to main screen, then quit.
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "n");
        try waitForPtyText(allocator, pty.master_fd, &out, "Notes", 2_000);
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "a");
        try waitForPtyText(allocator, pty.master_fd, &out, "Next:", 2_000);
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "q");
        try waitForPtyText(allocator, pty.master_fd, &out, "Next:", 2_000);

        try writeAllFd(pty.master_fd, "Q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // Verify the note persisted for the Current task.
    {
        var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
        const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });
        var db = try Store.open(db_path, .read_only, .{});
        defer db.close();
        var tbuf: [kelou.task.max_title_bytes]u8 = undefined;
        const loaded = try db.load(&tbuf);
        var nbuf: [kelou.task.max_note_bytes]u8 = undefined;
        const note = try db.latestNote(loaded.snapshot.current.?, &nbuf);
        try std.testing.expectEqualStrings("Next: check Tab", note.?);
    }

    // Reopen existing DB and verify the Current task renders on the initial frame.
    {
        var pty = try PtyChild.spawn(allocator, data_home, null);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, title, 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Focus", 2_000);
        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }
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

test "TUI leaves a note unchanged when the editor makes no edits" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });

    const t_a: i64 = 1_700_000_000_000;
    const t_b: i64 = 1_700_000_060_000;
    const clk_a = kelou.clock.Clock.fixed(&t_a);
    const clk_b = kelou.clock.Clock.fixed(&t_b);
    var task_id: kelou.transition.TaskId = undefined;
    var note_a_id: kelou.store.NoteId = undefined;
    var note_b_id: kelou.store.NoteId = undefined;
    {
        var db = try Store.open(db_path, .create, .{ .clock = clk_a });
        defer db.close();
        task_id = try db.addTask("Note-Order", clk_a);
        note_a_id = try db.addNote(task_id, t_a, "Old-note-A", clk_a);
        note_b_id = try db.addNote(task_id, t_a, "Newer-note-B", clk_b);
    }

    {
        var pty = try PtyChild.spawn(allocator, data_home, "true");
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Note-Order", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "n");
        try waitForPtyText(allocator, pty.master_fd, &out, "Old-note-A", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "e");
        // runNoteEditor restores the window title and refreshes the notes view on exit.
        try waitForPtyText(allocator, pty.master_fd, &out, "\x1b]2;Kelou\x1b\\", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Old-note-A", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "q");
        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        try writeAllFd(pty.master_fd, "Q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // Only the `kelou` data directory should remain; no temp note file left behind.
    try std.testing.expectEqual(@as(usize, 1), try test_support.countDirEntries(tmp.dir));

    var db = try Store.open(db_path, .read_only, .{});
    defer db.close();

    const notes = try db.listNotes(allocator, task_id, 10);
    defer kelou.store.freeNoteRows(allocator, notes);
    try std.testing.expectEqual(@as(usize, 2), notes.len);
    try std.testing.expectEqual(note_a_id, notes[0].id);
    try std.testing.expectEqual(t_a, notes[0].updated_at_ms);
    try std.testing.expectEqual(note_b_id, notes[1].id);
    try std.testing.expectEqual(t_b, notes[1].updated_at_ms);

    var nbuf: [kelou.task.max_note_bytes]u8 = undefined;
    const latest = try db.latestNote(task_id, &nbuf);
    try std.testing.expectEqualStrings("Newer-note-B", latest.?);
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

    const res = try runKelou(allocator, data_home, &.{});
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, res.term);
    try std.testing.expectEqualStrings("", res.stdout);
    try std.testing.expectEqualStrings(
        "kelou: this kelou is older than the database; update kelou\n",
        res.stderr,
    );
}

test "TUI ? opens the key list overlay and any key closes it without side effects" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    var pty = try PtyChild.spawn(allocator, data_home, null);
    defer pty.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try waitForPtyText(allocator, pty.master_fd, &out, "No current task", 2_000);

    // Open the overlay and verify key names from the shared binding table appear.
    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "?");
    try waitForPtyText(allocator, pty.master_fd, &out, "Keys", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Enter", 2_000);

    // Pressing `q` closes the overlay without quitting; the Ready card text
    // covered by the overlay reappears, and `a` then opens the modal.
    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "q");
    try waitForPtyText(allocator, pty.master_fd, &out, "Press", 2_000);

    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "a");
    try waitForPtyText(allocator, pty.master_fd, &out, "New task", 2_000);
    try writeAllFd(pty.master_fd, "Keep-Alive\r");
    try waitForPtyText(allocator, pty.master_fd, &out, "Keep-Alive", 2_000);

    try writeAllFd(pty.master_fd, "q");
    const st = try waitChildExit(pty.pid, 2_000);
    pty.pid = 0;
    try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
}

test "TUI uses the timer card at 80x24 and falls back to compact layout at 50x16" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    // At 80x24: add a task, start focus -> `╭─ Focus` card; stop with `s` -> `Ready`.
    {
        var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 80, 24);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);
        try writeAllFd(pty.master_fd, "a");
        try waitForPtyText(allocator, pty.master_fd, &out, "New task", 2_000);
        try writeAllFd(pty.master_fd, "Card-Task\r");
        try waitForPtyText(allocator, pty.master_fd, &out, "Card-Task", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, " ");
        try waitForPtyText(allocator, pty.master_fd, &out, "╭─", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Focus", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "s");
        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // At 50x16: falls back to the compact layout with the `Current` row.
    {
        var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 50, 16);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Current", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Card-Task", 2_000);

        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }
}

test "TUI Settings persists Southern seasons across restart and Esc cancels changes" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    // Open Settings, move to Seasons, switch to Southern with Right arrow, save, and quit.
    {
        var pty = try PtyChild.spawn(allocator, data_home, null);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "t");
        try waitForPtyText(allocator, pty.master_fd, &out, "Northern", 2_000);

        // Move Focus -> Break -> Seasons, switch Northern -> Southern, save, and quit.
        // Note: "Northern" -> "Southern" keeps 'o' and "thern" in place, so libvaxis
        // only redraws 'S' and 'u'; the full "Southern" check happens on reopen below.
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "\t\t\x1b[C");
        try waitForPtyText(allocator, pty.master_fd, &out, "u", 2_000);

        try writeAllFd(pty.master_fd, "\r");
        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // Reopen, check Southern persisted, switch to Northern then Esc to cancel, and quit.
    {
        var pty = try PtyChild.spawn(allocator, data_home, null);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "t");
        try waitForPtyText(allocator, pty.master_fd, &out, "Southern", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "\t\t\x1b[C");
        try waitForPtyText(allocator, pty.master_fd, &out, "N", 2_000);

        // Esc cancels without saving; use Ctrl-C next so Esc + q cannot merge into Alt-q.
        try writeAllFd(pty.master_fd, "\x1b");
        try std.Io.sleep(std.testing.io, .fromMilliseconds(50), .awake);
        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // Reopen again and verify Southern is still saved.
    {
        var pty = try PtyChild.spawn(allocator, data_home, null);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "t");
        try waitForPtyText(allocator, pty.master_fd, &out, "Southern", 2_000);

        try writeAllFd(pty.master_fd, "\x03");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }
}

test "TUI m key toggles motion, shows status message, and persists across restart" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    // Press `m`: shows `Motion off`, quit, and confirm `motion_enabled` is false in SQLite.
    {
        var pty = try PtyChild.spawn(allocator, data_home, null);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "m");
        try waitForPtyText(allocator, pty.master_fd, &out, "Motion off", 2_000);

        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    var title_buf: [kelou.task.max_title_bytes]u8 = undefined;
    {
        var s = try Store.open(db_path, .read_only, .{});
        defer s.close();
        try std.testing.expect(!(try s.load(&title_buf)).motion_enabled);
    }

    // Reopen on the same database: motion stays off until `m` turns it back on.
    {
        var pty = try PtyChild.spawn(allocator, data_home, null);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        {
            var s = try Store.open(db_path, .read_only, .{});
            defer s.close();
            try std.testing.expect(!(try s.load(&title_buf)).motion_enabled);
        }

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "m");
        try waitForPtyText(allocator, pty.master_fd, &out, "Motion on", 2_000);

        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    {
        var s = try Store.open(db_path, .read_only, .{});
        defer s.close();
        try std.testing.expect((try s.load(&title_buf)).motion_enabled);
    }
}

test "TUI Notes shows breadcrumb and today timestamp; History shows breadcrumb, Yesterday, and checkmarks" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    const lt = kelou.localtime.LocalTime.system;
    const today_start = lt.dayStartMs(now_ms);
    const yesterday_ms = today_start - 12 * kelou.localtime.ms_per_hour;
    const yesterday_created = yesterday_ms - kelou.localtime.ms_per_hour;

    var ts_buf: [kelou.view.max_note_timestamp_bytes]u8 = undefined;
    const want_ts = kelou.view.formatNoteTimestamp(&ts_buf, now_ms, now_ms, lt);
    try std.testing.expect(std.mem.startsWith(u8, want_ts, "today "));

    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&yesterday_created) });
        defer db.close();

        const old_id = try db.addTask("Yesterday-Done", kelou.clock.Clock.fixed(&yesterday_created));
        _ = try db.apply(.{ .mark_done = old_id }, kelou.clock.Clock.fixed(&yesterday_ms));

        const cur_id = try db.addTask("Bread-Task", kelou.clock.Clock.fixed(&now_ms));
        _ = try db.addNote(cur_id, now_ms, "First-note-body", kelou.clock.Clock.fixed(&now_ms));
    }

    var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 80, 24);
    defer pty.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try waitForPtyText(allocator, pty.master_fd, &out, "kelou", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Bread-Task", 2_000);

    // Open Notes: `kelou` stays at row 0 col 1 while `› Bread-Task › Notes`, `1 note`,
    // and the `today HH:MM` timestamp render.
    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "n");
    try waitForPtyText(allocator, pty.master_fd, &out, "›", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Bread-Task", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Notes", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "1 note", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, want_ts, 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "First-note-body", 2_000);

    // Leave Notes and open History: `› History`, `Yesterday`, `✓`, and the completed task render.
    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "q");
    try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "h");
    try waitForPtyText(allocator, pty.master_fd, &out, "›", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "History", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Yesterday", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "✓", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Yesterday-Done", 2_000);

    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "q");
    try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

    try writeAllFd(pty.master_fd, "q");
    const st = try waitChildExit(pty.pid, 2_000);
    pty.pid = 0;
    try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
}

test "TUI Notes at 60x20 ends a cut note line with an ellipsis and keeps its timestamp" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    const lt = kelou.localtime.LocalTime.system;
    var ts_buf: [kelou.view.max_note_timestamp_bytes]u8 = undefined;
    const want_ts = kelou.view.formatNoteTimestamp(&ts_buf, now_ms, now_ms, lt);

    // Keep the task title short so the breadcrumb needs no ellipsis; any `…` in
    // the Notes render must come from the cut note line.
    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        defer db.close();
        const cur_id = try db.addTask("Short", kelou.clock.Clock.fixed(&now_ms));
        _ = try db.addNote(
            cur_id,
            now_ms,
            "Long-note-line-that-must-truncate-before-the-timestamp-at-sixty-columns",
            kelou.clock.Clock.fixed(&now_ms),
        );
    }

    var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 60, 20);
    defer pty.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try waitForPtyText(allocator, pty.master_fd, &out, "Short", 2_000);

    out.clearRetainingCapacity();
    try writeAllFd(pty.master_fd, "n");
    try waitForPtyText(allocator, pty.master_fd, &out, want_ts, 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Long-note-line", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "…", 2_000);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "sixty-columns") == null);

    try writeAllFd(pty.master_fd, "\x03");
    const st = try waitChildExit(pty.pid, 2_000);
    pty.pid = 0;
    try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
}

test "TUI compact layout at 50x16 ends a cut Current title with an ellipsis and keeps state text" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        defer db.close();
        _ = try db.addTask(
            "Fix-keyboard-navigation-across-narrow-compact-terminals",
            kelou.clock.Clock.fixed(&now_ms),
        );
    }

    var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 50, 16);
    defer pty.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try waitForPtyText(allocator, pty.master_fd, &out, "Current", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Idle", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "Fix-keyboard", 2_000);
    try waitForPtyText(allocator, pty.master_fd, &out, "…", 2_000);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "compact-terminals") == null);

    try writeAllFd(pty.master_fd, "q");
    const st = try waitChildExit(pty.pid, 2_000);
    pty.pid = 0;
    try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
}

test "TUI 80x24 footer shows every idle and running-focus hint; ? works in Notes, History, and 50x16" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        defer db.close();
        _ = try db.addTask("Hint-Task", kelou.clock.Clock.fixed(&now_ms));
    }

    // 1. At 80x24 idle: every idle hint appears verbatim, `?` works in Notes and
    // History, and starting focus saves a running interval for session 2.
    {
        var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 80, 24);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        const idle_needles = [_][]const u8{
            "Space", "focus", "b", "break",   "m",   "motion", "t",     "settings",
            "?",     "keys",  "q", "quit",    "j/k", "move",   "Enter", "pick",
            "a",     "add",   "e", "edit",    "d",   "done",   "x",     "del",
            "n",     "notes", "h", "history",
        };
        for (idle_needles) |needle| {
            try waitForPtyText(allocator, pty.master_fd, &out, needle, 2_000);
        }

        // Open Notes, open `?` overlay, close it back to Notes, then leave Notes.
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "n");
        try waitForPtyText(allocator, pty.master_fd, &out, "Esc/q", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Notes", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "?");
        try waitForPtyText(allocator, pty.master_fd, &out, "Keys", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "add a note", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "back to main", 2_000);

        // First `x` closes the overlay without acting; a second `x` runs in Notes
        // and reports "No note selected", proving we stayed in Notes.
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "x");
        try std.Io.sleep(std.testing.io, .fromMilliseconds(50), .awake);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "No note selected") == null);
        try writeAllFd(pty.master_fd, "x");
        try waitForPtyText(allocator, pty.master_fd, &out, "No note selected", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "q");
        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        // Open History, open `?` overlay, close it with `j`, then `q` returns to Main
        // (rather than quitting, proving we returned to History).
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "h");
        try waitForPtyText(allocator, pty.master_fd, &out, "History", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Esc/q", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "?");
        try waitForPtyText(allocator, pty.master_fd, &out, "Keys", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "reopen into Todo", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "back to main", 2_000);

        try writeAllFd(pty.master_fd, "j");
        try std.Io.sleep(std.testing.io, .fromMilliseconds(50), .awake);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "q");
        try waitForPtyText(allocator, pty.master_fd, &out, "Ready", 2_000);

        // Start focus so the next fresh 80x24 launch paints the running-focus footer.
        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, " ");
        try waitForPtyText(allocator, pty.master_fd, &out, "Focus", 2_000);

        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // 2. At 80x24 running focus: every running-focus hint renders verbatim.
    {
        var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 80, 24);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        const focus_needles = [_][]const u8{
            "Space/p", "pause", "s", "stop",    "m",   "motion", "t",     "settings",
            "?",       "keys",  "q", "quit",    "j/k", "move",   "Enter", "pick",
            "a",       "add",   "e", "edit",    "d",   "done",   "x",     "del",
            "n",       "notes", "h", "history",
        };
        for (focus_needles) |needle| {
            try waitForPtyText(allocator, pty.master_fd, &out, needle, 2_000);
        }

        try writeAllFd(pty.master_fd, "q");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // 3. At 50x16: the main `?` overlay switches to columns and still shows `q, Ctrl-C`.
    {
        var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 50, 16);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Hint-Task", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "?");
        try waitForPtyText(allocator, pty.master_fd, &out, "Keys", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "q, Ctrl-C", 2_000);

        try writeAllFd(pty.master_fd, "\x03");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }

    // 4. At 60x20: Settings puts its keys in the wrapped footer (including `Esc cancel`,
    // which was previously cut off) and replaces the main-screen footer hints.
    {
        var pty = try PtyChild.spawnWithSize(allocator, data_home, null, 60, 20);
        defer pty.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);

        try waitForPtyText(allocator, pty.master_fd, &out, "Hint-Task", 2_000);

        out.clearRetainingCapacity();
        try writeAllFd(pty.master_fd, "t");
        try waitForPtyText(allocator, pty.master_fd, &out, "Northern", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Tab/↑↓", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "←/→/Space", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Esc", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "cancel", 2_000);
        try waitForPtyText(allocator, pty.master_fd, &out, "Ctrl-C", 2_000);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "Space focus") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "focus") == null);

        try writeAllFd(pty.master_fd, "\x03");
        const st = try waitChildExit(pty.pid, 2_000);
        pty.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }
}
