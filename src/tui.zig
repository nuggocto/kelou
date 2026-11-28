const std = @import("std");
const vaxis = @import("vaxis");

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
};

const query_timeout = std.Io.Duration.fromMilliseconds(250);

pub fn run(io: std.Io, allocator: std.mem.Allocator, env_map: *std.process.Environ.Map) !void {
    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, allocator, env_map, .{});
    defer vx.deinit(allocator, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();

    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), query_timeout);

    while (true) {
        const event = loop.nextEvent() catch |err| switch (err) {
            error.Closed, error.EndOfStream => break,
            else => return err,
        };

        switch (event) {
            .key_press => |key| {
                if (isQuitKey(key)) break;
            },
            .winsize => |ws| {
                try vx.resize(allocator, tty.writer(), ws);
                draw(&vx);
                try vx.render(tty.writer());
            },
        }
    }
}

fn isQuitKey(key: vaxis.Key) bool {
    return key.matches('q', .{}) or
        key.matches('Q', .{}) or
        key.matches('c', .{ .ctrl = true });
}

fn draw(vx: *vaxis.Vaxis) void {
    const win = vx.window();
    win.clear();

    _ = win.print(&.{.{
        .text = "Kelou",
        .style = .{ .bold = true },
    }}, .{
        .row_offset = 1,
        .col_offset = 2,
    });

    _ = win.print(&.{.{
        .text = "q: quit",
        .style = .{ .dim = true },
    }}, .{
        .row_offset = 3,
        .col_offset = 2,
    });
}
