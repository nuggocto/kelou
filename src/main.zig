const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const vaxis = @import("vaxis");

pub const cli = @import("cli.zig");
pub const clock = @import("clock.zig");
pub const commands = @import("commands.zig");
pub const paths = @import("paths.zig");
pub const sqlite = @import("sqlite.zig");
pub const store = @import("store.zig");
pub const task = @import("task.zig");
pub const timer = @import("timer.zig");
pub const transition = @import("transition.zig");
pub const bar = @import("bar.zig");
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
        .tui => {
            try tui.run(init.io, allocator, init.environ_map);
            return 0;
        },
        .version => {
            try printVersion(init.io);
            return 0;
        },
        .status => {
            var path_buf: [paths.max_path_bytes]u8 = undefined;
            const db_path = resolveDbPath(init.io, init.environ_map, &path_buf) orelse return 1;
            const now_ms = clock.nowMs(init.io);

            var stdout_buf: [512]u8 = undefined;
            var stderr_buf: [512]u8 = undefined;
            var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buf);
            var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &stderr_buf);

            return commands.status(
                init.io,
                db_path,
                now_ms,
                .{},
                &stdout_writer.interface,
                &stderr_writer.interface,
            );
        },
        .toggle => {
            var path_buf: [paths.max_path_bytes]u8 = undefined;
            const db_path = resolveDbPath(init.io, init.environ_map, &path_buf) orelse return 1;
            const now_ms = clock.nowMs(init.io);

            var stderr_buf: [512]u8 = undefined;
            var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &stderr_buf);

            return commands.toggle(
                init.io,
                db_path,
                now_ms,
                .{},
                &stderr_writer.interface,
            );
        },
        .status_watch => {
            try writeStderr(init.io, "kelou: not implemented yet\n");
            return 1;
        },
    }
}

fn resolveDbPath(
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    buf: *[paths.max_path_bytes]u8,
) ?[:0]const u8 {
    const env: paths.Env = .{
        .xdg_data_home = environ_map.get("XDG_DATA_HOME"),
        .home = environ_map.get("HOME"),
    };
    return paths.databasePath(buf, env) catch |err| {
        const msg = switch (err) {
            error.NoHome => "kelou: HOME is not set\n",
            error.PathTooLong => "kelou: database path is too long\n",
        };
        writeStderr(io, msg) catch {};
        return null;
    };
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
    _ = paths;
    _ = sqlite;
    _ = timer;
    _ = transition;
    _ = bar;
    _ = task;
    _ = store;
}
