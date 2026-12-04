const std = @import("std");
const linux = std.os.linux;
const paths = @import("paths.zig");
const task = @import("task.zig");

pub const max_read_bytes: usize = task.max_note_bytes + 64;

pub const Env = struct {
    visual: ?[]const u8 = null,
    editor: ?[]const u8 = null,
    xdg_runtime_dir: ?[]const u8 = null,
};

pub const Lookups = struct {
    has_nvim: bool = false,
    has_vim: bool = false,
    has_vi: bool = false,
    has_nano: bool = false,
};

pub const ReadResult = union(enum) {
    empty,
    ok: []const u8,
    too_long,
    invalid: task.TextError,
};

/// Checks `$PATH` for fallback terminal editors.
pub fn lookupFallbacks(io: std.Io, path_env: ?[]const u8) Lookups {
    return .{
        .has_nvim = paths.isOnPath(io, path_env, "nvim"),
        .has_vim = paths.isOnPath(io, path_env, "vim"),
        .has_vi = paths.isOnPath(io, path_env, "vi"),
        .has_nano = paths.isOnPath(io, path_env, "nano"),
    };
}

/// Picks the editor command from `$VISUAL`, then `$EDITOR`, then the first of
/// `nvim`, `vim`, `vi`, `nano` present in `lookups`, or `null` if none exists.
pub fn chooseCommand(env: Env, lookups: Lookups) ?[]const u8 {
    if (env.visual) |v| {
        const trimmed = std.mem.trim(u8, v, &std.ascii.whitespace);
        if (trimmed.len > 0) return trimmed;
    }
    if (env.editor) |e| {
        const trimmed = std.mem.trim(u8, e, &std.ascii.whitespace);
        if (trimmed.len > 0) return trimmed;
    }
    if (lookups.has_nvim) return "nvim";
    if (lookups.has_vim) return "vim";
    if (lookups.has_vi) return "vi";
    if (lookups.has_nano) return "nano";
    return null;
}

/// Picks `$XDG_RUNTIME_DIR` when set and absolute, otherwise `/tmp`.
pub fn tempDir(env: Env) []const u8 {
    if (env.xdg_runtime_dir) |raw| {
        const dir = std.mem.trimEnd(u8, raw, "/");
        if (dir.len > 0 and dir[0] == '/') return dir;
    }
    return "/tmp";
}

/// Creates a private (`0600`) temp file for note editing and writes `initial`.
pub fn createTempFile(
    path_buf: *[std.fs.max_path_bytes]u8,
    env: Env,
    initial: []const u8,
) ![:0]const u8 {
    const dir = tempDir(env);

    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        try fillRandom(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const slice = std.fmt.bufPrint(
            path_buf[0 .. path_buf.len - 1],
            "{s}/kelou-note-{s}.txt",
            .{ dir, hex },
        ) catch return error.PathTooLong;
        path_buf[slice.len] = 0;
        const path: [:0]const u8 = path_buf[0..slice.len :0];

        const rc = linux.open(path.ptr, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o600);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const fd: std.posix.fd_t = @intCast(rc);
                defer _ = linux.close(fd);
                try writeAll(fd, initial);
                return path;
            },
            .EXIST => continue,
            else => return error.CreateTempFailed,
        }
    }

    return error.CreateTempFailed;
}

/// Runs `$EDITOR_CMD "$1"` through `sh`, inheriting the terminal.
/// Passing the path as `$1` avoids splicing filenames into the command string
/// while allowing `$EDITOR_CMD` to include arguments such as `code --wait`.
pub fn runEditor(
    io: std.Io,
    allocator: std.mem.Allocator,
    base_env: *const std.process.Environ.Map,
    command: []const u8,
    file_path: []const u8,
) !bool {
    var child_env = try base_env.clone(allocator);
    defer child_env.deinit();
    try child_env.put("EDITOR_CMD", command);

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "$EDITOR_CMD \"$1\"", "sh", file_path },
        .environ_map = &child_env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Reads back the edited temp file with a bounded cap slightly above 4 KiB,
/// trims trailing whitespace, and validates the note body.
pub fn readEditedFile(
    io: std.Io,
    path: [:0]const u8,
    buf: *[max_read_bytes]u8,
) !ReadResult {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    defer file.close(io);

    var total: usize = 0;
    while (total < buf.len) {
        const n = try std.posix.read(file.handle, buf[total..]);
        if (n == 0) break;
        total += n;
    }

    if (total == buf.len) {
        var extra: [1]u8 = undefined;
        if (try std.posix.read(file.handle, &extra) > 0) return .too_long;
    }

    const trimmed = std.mem.trimEnd(u8, buf[0..total], &std.ascii.whitespace);
    if (trimmed.len == 0) return .empty;

    const valid = task.validateNoteBody(trimmed) catch |err| switch (err) {
        error.Empty => return .empty,
        error.TooLong => return .too_long,
        error.InvalidUtf8, error.ControlChar => return .{ .invalid = err },
    };
    return .{ .ok = valid };
}

fn fillRandom(buf: []u8) !void {
    var filled: usize = 0;
    while (filled < buf.len) {
        const rc = linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.CreateTempFailed;
                filled += rc;
            },
            .INTR => continue,
            else => return error.CreateTempFailed,
        }
    }
}

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += rc,
            .INTR => continue,
            else => return error.WriteTempFailed,
        }
    }
}

test "chooseCommand prefers VISUAL, then EDITOR, then PATH fallbacks" {
    const all: Lookups = .{ .has_nvim = true, .has_vim = true, .has_vi = true, .has_nano = true };
    const no_nvim: Lookups = .{ .has_vim = true, .has_vi = true, .has_nano = true };
    const vi_nano: Lookups = .{ .has_vi = true, .has_nano = true };
    const nano_only: Lookups = .{ .has_nano = true };
    const none: Lookups = .{};

    const Case = struct { Env, Lookups, ?[]const u8 };
    const cases = [_]Case{
        .{ .{ .visual = "hx", .editor = "nano" }, all, "hx" },
        .{ .{ .visual = "code --wait", .editor = "vi" }, none, "code --wait" },
        .{ .{ .visual = "   ", .editor = "helix" }, all, "helix" },
        .{ .{ .visual = "", .editor = "vim" }, none, "vim" },
        .{ .{ .visual = null, .editor = "nano" }, all, "nano" },
        .{ .{ .visual = "", .editor = "" }, all, "nvim" },
        .{ .{}, no_nvim, "vim" },
        .{ .{}, vi_nano, "vi" },
        .{ .{}, nano_only, "nano" },
        .{ .{}, none, null },
    };
    for (cases) |c| {
        try std.testing.expectEqualDeep(c[2], chooseCommand(c[0], c[1]));
    }
}

test "createTempFile writes initial text to a 0600 file with a random hex name" {
    const test_support = @import("test_support.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_support.tempDirAbsPath(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(dir);

    var buf1: [std.fs.max_path_bytes]u8 = undefined;
    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    const path1 = try createTempFile(&buf1, .{ .xdg_runtime_dir = dir }, "Note body");
    const path2 = try createTempFile(&buf2, .{ .xdg_runtime_dir = dir }, "");
    try std.testing.expect(!std.mem.eql(u8, path1, path2));

    const name1 = std.fs.path.basename(path1);
    try std.testing.expect(std.mem.startsWith(u8, name1, "kelou-note-"));
    try std.testing.expect(std.mem.endsWith(u8, name1, ".txt"));
    const hex = name1["kelou-note-".len .. name1.len - ".txt".len];
    try std.testing.expectEqual(@as(usize, 16), hex.len);
    for (hex) |ch| try std.testing.expect(std.ascii.isHex(ch));

    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path1.ptr, 0, .{ .MODE = true }, &st);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try std.testing.expectEqual(@as(u16, 0o600), st.mode & 0o777);

    var read_buf: [max_read_bytes]u8 = undefined;
    const res = try readEditedFile(std.testing.io, path1, &read_buf);
    try std.testing.expectEqualStrings("Note body", res.ok);
}
