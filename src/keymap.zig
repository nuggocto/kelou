const std = @import("std");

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

test "mapKey handles lowercase, uppercase, Ctrl-C, and ignores modified or unknown keys" {
    const Case = struct { cp: u21, mods: Modifiers = .{}, want: ?UiCommand };
    const cases = [_]Case{
        .{ .cp = 'a', .want = .new_task },
        .{ .cp = 'A', .mods = .{ .shift = true }, .want = .new_task },
        .{ .cp = 'e', .want = .edit_title },
        .{ .cp = 'E', .want = .edit_title },
        .{ .cp = 'x', .want = .delete_task },
        .{ .cp = 'X', .want = .delete_task },
        .{ .cp = ' ', .want = .space },
        .{ .cp = 'p', .want = .pause_resume },
        .{ .cp = 'P', .want = .pause_resume },
        .{ .cp = 'b', .want = .start_break },
        .{ .cp = 'B', .want = .start_break },
        .{ .cp = 's', .want = .stop },
        .{ .cp = 'S', .want = .stop },
        .{ .cp = 't', .want = .edit_durations },
        .{ .cp = 'T', .want = .edit_durations },
        .{ .cp = 'q', .want = .quit },
        .{ .cp = 'Q', .mods = .{ .shift = true }, .want = .quit },
        .{ .cp = 'c', .mods = .{ .ctrl = true }, .want = .quit },
        .{ .cp = 'C', .mods = .{ .ctrl = true, .shift = true }, .want = .quit },
        .{ .cp = 'c', .want = null },
        .{ .cp = 'q', .mods = .{ .alt = true }, .want = null },
        .{ .cp = 'q', .mods = .{ .super = true }, .want = null },
        .{ .cp = 'a', .mods = .{ .ctrl = true }, .want = null },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, mapKey(c.cp, c.mods));
}
