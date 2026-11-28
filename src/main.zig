const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const vaxis = @import("vaxis");

pub const cli = @import("cli.zig");
pub const clock = @import("clock.zig");
pub const commands = @import("commands.zig");
pub const inotify = @import("inotify.zig");
pub const keymap = @import("keymap.zig");
pub const open = @import("open.zig");
pub const paths = @import("paths.zig");
pub const sqlite = @import("sqlite.zig");
pub const store = @import("store.zig");
pub const task = @import("task.zig");
pub const test_support = @import("test_support.zig");
pub const timer = @import("timer.zig");
pub const transition = @import("transition.zig");
pub const bar = @import("bar.zig");
pub const view = @import("view.zig");
pub const watch = @import("watch.zig");
pub const watch_linux = @import("watch_linux.zig");
pub const waybar = @import("waybar.zig");
const tui = @import("tui.zig");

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
            try writeStderr(init.io, cli.usage);
            return 2;
        }
        arg_buf[arg_count] = arg;
        arg_count += 1;
    }

    const command = cli.parse(arg_buf[0..arg_count]) catch {
        try writeStderr(init.io, cli.usage);
        return 2;
    };

    switch (command) {
        .tui => return runTui(init.io, allocator, init.environ_map),
        .version => {
            try printVersion(init.io);
            return 0;
        },
        .status => return runDbCommand(init.io, init.environ_map, .status),
        .toggle => return runDbCommand(init.io, init.environ_map, .toggle),
        .open => return runOpen(init.io, allocator, init.environ_map),
        .status_watch => return runWatch(init.io, init.environ_map),
    }
}

fn runOpen(
    io: std.Io,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var stderr_buf: [512]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    return open.run(io, allocator, environ_map, &stderr_writer.interface);
}

fn runTui(
    io: std.Io,
    allocator: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
) !u8 {
    var dir_buf: [paths.max_path_bytes]u8 = undefined;
    var db_buf: [paths.max_path_bytes]u8 = undefined;
    const env = pathsEnv(environ_map);

    const dir_path = paths.dataDir(&dir_buf, env) catch |err| {
        reportPathError(io, err);
        return 1;
    };
    const db_path = paths.databasePath(&db_buf, env) catch |err| {
        reportPathError(io, err);
        return 1;
    };

    try tui.run(io, allocator, environ_map, dir_path, db_path);
    return 0;
}

fn runWatch(io: std.Io, environ_map: *const std.process.Environ.Map) u8 {
    var dir_buf: [paths.max_path_bytes]u8 = undefined;
    var db_buf: [paths.max_path_bytes]u8 = undefined;
    const env = pathsEnv(environ_map);

    const dir_path = paths.dataDir(&dir_buf, env) catch |err| {
        reportPathError(io, err);
        return 1;
    };
    const db_path = paths.databasePath(&db_buf, env) catch |err| {
        reportPathError(io, err);
        return 1;
    };

    var platform = watch_linux.LinuxPlatform.init(io);
    defer platform.deinit();

    watch.run(watch_linux.LinuxPlatform, &platform, db_path, dir_path) catch |err| {
        if (err == error.BrokenPipe) return 0;
        var err_buf: [256]u8 = undefined;
        var err_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);
        err_writer.interface.print(
            "kelou: watcher failed: {s}\n",
            .{@errorName(err)},
        ) catch {};
        err_writer.interface.flush() catch {};
        return 1;
    };
    return 0;
}

fn runDbCommand(
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    kind: enum { status, toggle },
) u8 {
    var path_buf: [paths.max_path_bytes]u8 = undefined;
    const db_path = resolveDbPath(io, environ_map, &path_buf) orelse return 1;

    var stderr_buf: [512]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);

    return switch (kind) {
        .status => {
            var stdout_buf: [512]u8 = undefined;
            var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
            return commands.status(
                io,
                db_path,
                clock.nowMs(io),
                .{},
                &stdout_writer.interface,
                &stderr_writer.interface,
            );
        },
        .toggle => commands.toggle(
            io,
            db_path,
            clock.Clock.system(&io),
            .{},
            &stderr_writer.interface,
        ),
    };
}

fn pathsEnv(environ_map: *const std.process.Environ.Map) paths.Env {
    return .{
        .xdg_data_home = environ_map.get("XDG_DATA_HOME"),
        .home = environ_map.get("HOME"),
    };
}

fn resolveDbPath(
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    buf: *[paths.max_path_bytes]u8,
) ?[:0]const u8 {
    return paths.databasePath(buf, pathsEnv(environ_map)) catch |err| {
        reportPathError(io, err);
        return null;
    };
}

fn reportPathError(io: std.Io, err: paths.Error) void {
    const msg = switch (err) {
        error.NoHome => "kelou: HOME is not set\n",
        error.PathTooLong => "kelou: database path is too long\n",
    };
    writeStderr(io, msg) catch {};
}

fn printVersion(io: std.Io) !void {
    var stdout_buf: [256]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    try stdout_writer.interface.print("kelou {s} (SQLite {s})\n", .{
        build_options.version,
        sqlite.libVersion(),
    });
    try stdout_writer.interface.flush();
}

fn writeStderr(io: std.Io, message: []const u8) !void {
    var stderr_buf: [256]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    try stderr_writer.interface.writeAll(message);
    try stderr_writer.interface.flush();
}

test {
    _ = cli;
    _ = commands;
    _ = keymap;
    _ = open;
    _ = paths;
    _ = sqlite;
    _ = timer;
    _ = transition;
    _ = bar;
    _ = task;
    _ = store;
    _ = view;
    _ = waybar;
    _ = watch;
}
