const std = @import("std");

pub const Command = union(enum) {
    tui,
    version,
    status,
    status_waybar,
    status_watch,
    toggle,
    open,
    setup_waybar: @import("../waybar/setup.zig").Action,
};

pub const ParseError = error{
    UnknownCommand,
    InvalidArguments,
};

/// Longest valid invocation: `status --waybar --watch`.
pub const max_args = 3;

pub const usage =
    \\Usage:
    \\  kelou
    \\  kelou --version
    \\  kelou status [--waybar [--watch]]
    \\  kelou toggle
    \\  kelou setup waybar [--adopt | --restore]
    \\  kelou open
    \\
;

/// Parses command-line arguments after argv[0] into a Command.
pub fn parse(args: []const []const u8) ParseError!Command {
    if (args.len == 0) return .tui;

    const head = args[0];

    if (std.mem.eql(u8, head, "--version")) {
        if (args.len != 1) return error.InvalidArguments;
        return .version;
    }

    if (std.mem.eql(u8, head, "toggle")) {
        if (args.len != 1) return error.InvalidArguments;
        return .toggle;
    }

    if (std.mem.eql(u8, head, "open")) {
        if (args.len != 1) return error.InvalidArguments;
        return .open;
    }

    if (std.mem.eql(u8, head, "setup")) {
        if (args.len < 2 or !std.mem.eql(u8, args[1], "waybar")) return error.InvalidArguments;
        if (args.len == 2) return .{ .setup_waybar = .install };
        if (args.len == 3 and std.mem.eql(u8, args[2], "--adopt")) return .{ .setup_waybar = .adopt };
        if (args.len == 3 and std.mem.eql(u8, args[2], "--restore")) return .{ .setup_waybar = .restore };
        return error.InvalidArguments;
    }

    if (std.mem.eql(u8, head, "status")) {
        if (args.len == 1) return .status;
        if (args.len == 2 and std.mem.eql(u8, args[1], "--waybar")) return .status_waybar;
        if (args.len == 3 and isWatchFlags(args[1], args[2])) return .status_watch;
        return error.InvalidArguments;
    }

    return error.UnknownCommand;
}

fn isWatchFlags(first: []const u8, second: []const u8) bool {
    const waybar_then_watch =
        std.mem.eql(u8, first, "--waybar") and std.mem.eql(u8, second, "--watch");
    const watch_then_waybar =
        std.mem.eql(u8, first, "--watch") and std.mem.eql(u8, second, "--waybar");
    return waybar_then_watch or watch_then_waybar;
}

test "parse handles every valid command and rejects unknown or extra args" {
    const Case = struct { args: []const []const u8, want: ParseError!Command };
    const cases = [_]Case{
        .{ .args = &.{}, .want = .tui },
        .{ .args = &.{"--version"}, .want = .version },
        .{ .args = &.{"status"}, .want = .status },
        .{ .args = &.{ "status", "--waybar", "--watch" }, .want = .status_watch },
        .{ .args = &.{ "status", "--watch", "--waybar" }, .want = .status_watch },
        .{ .args = &.{"toggle"}, .want = .toggle },
        .{ .args = &.{"open"}, .want = .open },
        .{ .args = &.{ "setup", "waybar" }, .want = .{ .setup_waybar = .install } },
        .{ .args = &.{ "setup", "waybar", "--adopt" }, .want = .{ .setup_waybar = .adopt } },
        .{ .args = &.{ "setup", "waybar", "--restore" }, .want = .{ .setup_waybar = .restore } },
        .{ .args = &.{ "setup", "waybar", "--force" }, .want = error.InvalidArguments },
        .{ .args = &.{"bogus"}, .want = error.UnknownCommand },
        .{ .args = &.{""}, .want = error.UnknownCommand },
        .{ .args = &.{"--help"}, .want = error.UnknownCommand },
        .{ .args = &.{ "status", "--waybar" }, .want = .status_waybar },
        .{ .args = &.{ "status", "--watch" }, .want = error.InvalidArguments },
        .{ .args = &.{ "status", "--waybar", "--waybar" }, .want = error.InvalidArguments },
        .{ .args = &.{ "status", "--waybar", "--bogus" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--version", "extra" }, .want = error.InvalidArguments },
        .{ .args = &.{ "toggle", "extra" }, .want = error.InvalidArguments },
        .{ .args = &.{ "open", "extra" }, .want = error.InvalidArguments },
        .{ .args = &.{ "status", "--waybar", "--watch", "extra" }, .want = error.InvalidArguments },
    };
    for (cases) |c| {
        if (c.want) |want| {
            try std.testing.expectEqual(want, try parse(c.args));
        } else |want_err| {
            try std.testing.expectError(want_err, parse(c.args));
        }
    }
}
