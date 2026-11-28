const std = @import("std");
const timer = @import("timer.zig");
const transition = @import("transition.zig");

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
};

pub const UiCommand = enum {
    new_task,
    edit_title,
    delete_task,
    space,
    pause_resume,
    start_break,
    stop,
    edit_durations,
    quit,
};

/// Maps a key press in the main view to a UI command.
/// Letter shortcuts are case-insensitive so Shift and Caps Lock do not matter.
pub fn mapKey(codepoint: u21, mods: Modifiers) ?UiCommand {
    if (mods.alt or mods.super) return null;

    if (mods.ctrl) {
        return switch (codepoint) {
            'c', 'C' => .quit,
            else => null,
        };
    }

    return switch (codepoint) {
        'a', 'A' => .new_task,
        'e', 'E' => .edit_title,
        'x', 'X' => .delete_task,
        ' ' => .space,
        'p', 'P' => .pause_resume,
        'b', 'B' => .start_break,
        's', 'S' => .stop,
        't', 'T' => .edit_durations,
        'q', 'Q' => .quit,
        else => null,
    };
}

/// Resolves Space into a core timer action: starts focus when idle, expired,
/// or on a break; pauses or resumes an active focus interval.
pub fn resolveSpace(state: timer.State) transition.Action {
    return switch (state) {
        .idle, .focus_expired, .rest_running, .rest_paused, .rest_expired => .start_focus,
        .focus_running, .focus_paused => .toggle,
    };
}

test "mapKey handles lowercase, uppercase, shift, Ctrl-C, and unknown keys" {
    const Case = struct {
        cp: u21,
        mods: Modifiers = .{},
        expected: ?UiCommand,
    };

    const cases = [_]Case{
        .{ .cp = 'a', .expected = .new_task },
        .{ .cp = 'A', .mods = .{ .shift = true }, .expected = .new_task },
        .{ .cp = 'e', .expected = .edit_title },
        .{ .cp = 'E', .expected = .edit_title },
        .{ .cp = 'x', .expected = .delete_task },
        .{ .cp = 'X', .mods = .{ .shift = true }, .expected = .delete_task },
        .{ .cp = ' ', .expected = .space },
        .{ .cp = 'p', .expected = .pause_resume },
        .{ .cp = 'P', .expected = .pause_resume },
        .{ .cp = 'b', .expected = .start_break },
        .{ .cp = 'B', .expected = .start_break },
        .{ .cp = 's', .expected = .stop },
        .{ .cp = 'S', .expected = .stop },
        .{ .cp = 't', .expected = .edit_durations },
        .{ .cp = 'T', .expected = .edit_durations },
        .{ .cp = 'q', .expected = .quit },
        .{ .cp = 'Q', .mods = .{ .shift = true }, .expected = .quit },
        .{ .cp = 'c', .mods = .{ .ctrl = true }, .expected = .quit },
        .{ .cp = 'C', .mods = .{ .ctrl = true, .shift = true }, .expected = .quit },
        // Unmapped or modified keys return null.
        .{ .cp = 'c', .expected = null },
        .{ .cp = 'd', .expected = null },
        .{ .cp = 'n', .expected = null },
        .{ .cp = 'h', .expected = null },
        .{ .cp = 'j', .expected = null },
        .{ .cp = 'k', .expected = null },
        .{ .cp = 'q', .mods = .{ .alt = true }, .expected = null },
        .{ .cp = 'q', .mods = .{ .super = true }, .expected = null },
        .{ .cp = 'a', .mods = .{ .ctrl = true }, .expected = null },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.expected, mapKey(case.cp, case.mods));
    }
}

test "resolveSpace covers every timer state" {
    try std.testing.expectEqual(transition.Action.start_focus, resolveSpace(.idle));
    try std.testing.expectEqual(transition.Action.toggle, resolveSpace(.focus_running));
    try std.testing.expectEqual(transition.Action.toggle, resolveSpace(.focus_paused));
    try std.testing.expectEqual(transition.Action.start_focus, resolveSpace(.focus_expired));
    try std.testing.expectEqual(transition.Action.start_focus, resolveSpace(.rest_running));
    try std.testing.expectEqual(transition.Action.start_focus, resolveSpace(.rest_paused));
    try std.testing.expectEqual(transition.Action.start_focus, resolveSpace(.rest_expired));
}
