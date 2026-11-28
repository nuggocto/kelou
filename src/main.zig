const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const vaxis = @import("vaxis");

const cli = @import("cli.zig");
const sqlite = @import("sqlite.zig");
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
        .status, .status_watch, .toggle => {
            try writeStderr(init.io, "kelou: not implemented yet\n");
            return 1;
        },
    }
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
    _ = sqlite;
    _ = @import("timer.zig");
    _ = @import("transition.zig");
    _ = @import("bar.zig");
    _ = @import("task.zig");
    _ = @import("store.zig");
}
