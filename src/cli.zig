const std = @import("std");

pub const Command = union(enum) {
    tui,
    version,
    status,
    status_watch,
    toggle,
    open,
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
    \\  kelou status [--waybar --watch]
    \\  kelou toggle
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

    if (std.mem.eql(u8, head, "status")) {
        if (args.len == 1) return .status;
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

test "parse accepts every valid invocation" {
    try std.testing.expectEqual(Command.tui, try parse(&.{}));
    try std.testing.expectEqual(Command.version, try parse(&.{"--version"}));
    try std.testing.expectEqual(Command.status, try parse(&.{"status"}));
    try std.testing.expectEqual(
        Command.status_watch,
        try parse(&.{ "status", "--waybar", "--watch" }),
    );
    try std.testing.expectEqual(
        Command.status_watch,
        try parse(&.{ "status", "--watch", "--waybar" }),
    );
    try std.testing.expectEqual(Command.toggle, try parse(&.{"toggle"}));
    try std.testing.expectEqual(Command.open, try parse(&.{"open"}));
}

test "parse rejects unknown commands" {
    try std.testing.expectError(error.UnknownCommand, parse(&.{"bogus"}));
    try std.testing.expectError(error.UnknownCommand, parse(&.{""}));
    try std.testing.expectError(error.UnknownCommand, parse(&.{"--help"}));
    try std.testing.expectError(error.UnknownCommand, parse(&.{ "bogus", "extra" }));
}

test "parse rejects incomplete or duplicate status flags" {
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "status", "--waybar" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "status", "--watch" }));
    try std.testing.expectError(
        error.InvalidArguments,
        parse(&.{ "status", "--waybar", "--waybar" }),
    );
    try std.testing.expectError(
        error.InvalidArguments,
        parse(&.{ "status", "--watch", "--watch" }),
    );
    try std.testing.expectError(
        error.InvalidArguments,
        parse(&.{ "status", "--waybar", "--bogus" }),
    );
}

test "parse rejects extra arguments" {
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "--version", "extra" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "toggle", "extra" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "open", "extra" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "status", "extra" }));
    try std.testing.expectError(
        error.InvalidArguments,
        parse(&.{ "status", "--waybar", "--watch", "extra" }),
    );
}
