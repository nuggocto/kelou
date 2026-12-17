const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const vaxis = @import("vaxis");

// Integration tests import these modules through @import("kelou").
pub const clock = @import("platform/clock.zig");
pub const localtime = @import("platform/localtime.zig");
pub const paths = @import("platform/paths.zig");
pub const sqlite = @import("storage/sqlite.zig");
pub const store = @import("storage/store.zig");
pub const task = @import("core/task.zig");
pub const test_support = @import("test_support.zig");
pub const transition = @import("core/transition.zig");
pub const view = @import("tui/view/formatting.zig");
pub const waybar = @import("waybar/json.zig");

const cli = @import("cli/args.zig");
const commands = @import("cli/commands.zig");
const open = @import("cli/open.zig");
const tui = @import("tui/run.zig");
const watch = @import("waybar/watch.zig");
const waybar_setup = @import("waybar/setup.zig");
const watch_linux = @import("waybar/watch_linux.zig");

pub const panic = vaxis.Panic;

pub fn main(init: std.process.Init) !u8 {
    // std.start uses SafeAllocator in both debug and safe modes, and SafeAllocator
    // never reuses freed memory. Keep SafeAllocator for debug runs and use libc's
    // allocator for optimized builds.
    const allocator = if (builtin.mode == .debug) init.gpa else std.heap.c_allocator;

    var arg_buf: [cli.max_args][]const u8 = undefined;
    var arg_count: usize = 0;

    var args_iter = init.minimal.args.iterate();
    _ = args_iter.skip();
    while (args_iter.next()) |arg| {
        if (arg_count == arg_buf.len) {
            writeStderr(init.io, cli.usage);
            return 2;
        }
        arg_buf[arg_count] = arg;
        arg_count += 1;
    }

    const command = cli.parse(arg_buf[0..arg_count]) catch {
        writeStderr(init.io, cli.usage);
        return 2;
    };

    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buf);
    var err_w: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buf);
    const env = pathsEnv(init.environ_map);

    return switch (command) {
        .tui => runTui(init.io, allocator, init.environ_map, env, &err_w.interface),
        .version => printVersion(&out_w, &err_w.interface),
        .status => runStatus(init.io, env, .plain, &out_w.interface, &err_w.interface),
        .status_waybar => runStatus(init.io, env, .waybar, &out_w.interface, &err_w.interface),
        .toggle => runToggle(init.io, env, &err_w.interface),
        .open => open.run(init.io, allocator, init.environ_map, &err_w.interface),
        .setup_waybar => |action| waybar_setup.run(
            init.io,
            allocator,
            env,
            action,
            &out_w.interface,
            &err_w.interface,
        ),
        .status_watch => runWatch(init.io, env, &err_w.interface),
    };
}

fn runTui(
    io: std.Io,
    allocator: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    env: paths.Env,
    stderr: *std.Io.Writer,
) u8 {
    var dir_buf: [paths.max_path_bytes]u8 = undefined;
    var db_buf: [paths.max_path_bytes]u8 = undefined;
    const dir_path = paths.dataDir(&dir_buf, env) catch |err| return failPath(io, err);
    const db_path = paths.databasePath(&db_buf, env) catch |err| return failPath(io, err);
    tui.run(io, allocator, environ_map, dir_path, db_path) catch |err| {
        writeTuiError(stderr, db_path, err);
        return 1;
    };
    return 0;
}

fn writeTuiError(stderr: *std.Io.Writer, db_path: []const u8, err: anyerror) void {
    if (isStoreError(err)) {
        const store_err: store.Error = @errorCast(err);
        commands.writeDbError(stderr, db_path, store_err);
        return;
    }
    stderr.print("kelou: cannot start: {s}\n", .{@errorName(err)}) catch {};
    stderr.flush() catch {};
}

fn isStoreError(err: anyerror) bool {
    inline for (@typeInfo(store.Error).error_set.error_names.?) |name| {
        if (err == @field(store.Error, name)) return true;
    }
    return false;
}

fn runStatus(
    io: std.Io,
    env: paths.Env,
    format: commands.StatusFormat,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    var db_buf: [paths.max_path_bytes]u8 = undefined;
    const db_path = paths.databasePath(&db_buf, env) catch |err| return failPath(io, err);
    return commands.status(io, db_path, clock.Clock.system(&io), format, stdout, stderr);
}

fn runToggle(io: std.Io, env: paths.Env, stderr: *std.Io.Writer) u8 {
    var db_buf: [paths.max_path_bytes]u8 = undefined;
    const db_path = paths.databasePath(&db_buf, env) catch |err| return failPath(io, err);
    return commands.toggle(io, db_path, clock.Clock.system(&io), .{}, stderr);
}

fn runWatch(io: std.Io, env: paths.Env, stderr: *std.Io.Writer) u8 {
    var db_buf: [paths.max_path_bytes]u8 = undefined;
    const db_path = paths.databasePath(&db_buf, env) catch |err| return failPath(io, err);
    var platform = watch_linux.LinuxPlatform.init(io);
    watch.run(watch_linux.LinuxPlatform, &platform, db_path) catch |err| {
        if (err == error.BrokenPipe) return 0;
        stderr.print("kelou: watcher failed: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        return 1;
    };
    return 0;
}

fn printVersion(out_w: *std.Io.File.Writer, stderr: *std.Io.Writer) u8 {
    out_w.interface.print("kelou {s} (SQLite {s})\n", .{
        build_options.version,
        sqlite.libVersion(),
    }) catch |err| return failStdout(stderr, out_w.err orelse err);
    out_w.interface.flush() catch |err| return failStdout(stderr, out_w.err orelse err);
    return 0;
}

fn failStdout(stderr: *std.Io.Writer, err: anyerror) u8 {
    stderr.print("kelou: failed to write output: {s}\n", .{@errorName(err)}) catch {};
    stderr.flush() catch {};
    return 1;
}

fn pathsEnv(environ_map: *const std.process.Environ.Map) paths.Env {
    return .{
        .xdg_data_home = environ_map.get("XDG_DATA_HOME"),
        .xdg_config_home = environ_map.get("XDG_CONFIG_HOME"),
        .home = environ_map.get("HOME"),
    };
}

fn failPath(io: std.Io, err: paths.Error) u8 {
    writeStderr(io, switch (err) {
        error.NoHome => "kelou: HOME is not set\n",
        error.PathTooLong => "kelou: database path is too long\n",
    });
    return 1;
}

fn writeStderr(io: std.Io, message: []const u8) void {
    var buf: [256]u8 = undefined;
    var writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &buf);
    writer.interface.writeAll(message) catch return;
    writer.interface.flush() catch {};
}

test "writeTuiError routes store errors to writeDbError and others to cannot start" {
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        .{ error.SchemaTooNew, "kelou: this kelou is older than the database; update kelou\n" },
        .{ error.Busy, "kelou: the database is busy; try again\n" },
        .{ error.CorruptState, "kelou: the database at /tmp/kelou.db is damaged\n" },
        .{ error.CantOpen, "kelou: cannot read the database at /tmp/kelou.db: CantOpen\n" },
        .{ error.AccessDenied, "kelou: cannot start: AccessDenied\n" },
    };
    var buf: [256]u8 = undefined;
    for (cases) |c| {
        var writer = std.Io.Writer.fixed(&buf);
        writeTuiError(&writer, "/tmp/kelou.db", c[0]);
        try std.testing.expectEqualStrings(c[1], writer.buffered());
    }
}

test {
    _ = cli;
    _ = commands;
    _ = open;
    _ = localtime;
    _ = paths;

    _ = task;
    _ = @import("core/timer.zig");
    _ = transition;
    _ = sqlite;
    _ = store;
    _ = waybar;
    _ = watch;

    _ = tui;
    _ = @import("tui/app.zig");
    _ = @import("tui/editor.zig");
    _ = @import("tui/keymap.zig");
    _ = @import("tui/quotes.zig");
    _ = @import("tui/settings.zig");

    _ = view;
    _ = @import("tui/view/hints.zig");
    _ = @import("tui/view/layout.zig");
    _ = @import("tui/view/model.zig");
    _ = @import("tui/view/selection.zig");
    _ = @import("tui/draw/bigdigits.zig");
    _ = @import("tui/animation/heron.zig");
    _ = @import("tui/animation/particles.zig");
    _ = @import("tui/animation/season.zig");
}
