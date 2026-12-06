const std = @import("std");

// Codepoints matching libvaxis Key constants (verified at comptime in tui.zig).
pub const key_enter: u21 = 0x0D;
pub const key_escape: u21 = 0x1B;
pub const key_up: u21 = 57352;
pub const key_down: u21 = 57353;

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
};

pub const UiCommand = enum {
    move_down,
    move_up,
    select_current,
    new_task,
    edit_title,
    mark_done,
    delete_task,
    open_notes,
    open_history,
    space,
    pause_resume,
    start_break,
    stop,
    open_settings,
    toggle_motion,
    show_keys,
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
        'j', 'J', key_down => .move_down,
        'k', 'K', key_up => .move_up,
        key_enter => .select_current,
        'a', 'A' => .new_task,
        'e', 'E' => .edit_title,
        'd', 'D' => .mark_done,
        'x', 'X' => .delete_task,
        'n', 'N' => .open_notes,
        'h', 'H' => .open_history,
        ' ' => .space,
        'p', 'P' => .pause_resume,
        'b', 'B' => .start_break,
        's', 'S' => .stop,
        't', 'T' => .open_settings,
        'm', 'M' => .toggle_motion,
        '?' => .show_keys,
        'q', 'Q' => .quit,
        else => null,
    };
}

test "mapKey handles navigation, actions, Ctrl-C, and ignores modified or unknown keys" {
    const Case = struct { cp: u21, mods: Modifiers = .{}, want: ?UiCommand };
    const cases = [_]Case{
        .{ .cp = 'j', .want = .move_down },
        .{ .cp = 'J', .want = .move_down },
        .{ .cp = key_down, .want = .move_down },
        .{ .cp = 'k', .want = .move_up },
        .{ .cp = 'K', .want = .move_up },
        .{ .cp = key_up, .want = .move_up },
        .{ .cp = key_enter, .want = .select_current },
        .{ .cp = 'a', .want = .new_task },
        .{ .cp = 'A', .mods = .{ .shift = true }, .want = .new_task },
        .{ .cp = 'e', .want = .edit_title },
        .{ .cp = 'E', .want = .edit_title },
        .{ .cp = 'd', .want = .mark_done },
        .{ .cp = 'D', .want = .mark_done },
        .{ .cp = 'x', .want = .delete_task },
        .{ .cp = 'X', .want = .delete_task },
        .{ .cp = 'n', .want = .open_notes },
        .{ .cp = 'N', .want = .open_notes },
        .{ .cp = 'h', .want = .open_history },
        .{ .cp = 'H', .want = .open_history },
        .{ .cp = ' ', .want = .space },
        .{ .cp = 'p', .want = .pause_resume },
        .{ .cp = 'P', .want = .pause_resume },
        .{ .cp = 'b', .want = .start_break },
        .{ .cp = 'B', .want = .start_break },
        .{ .cp = 's', .want = .stop },
        .{ .cp = 'S', .want = .stop },
        .{ .cp = 't', .want = .open_settings },
        .{ .cp = 'T', .want = .open_settings },
        .{ .cp = 'm', .want = .toggle_motion },
        .{ .cp = 'M', .want = .toggle_motion },
        .{ .cp = 'm', .mods = .{ .ctrl = true }, .want = null },
        .{ .cp = '?', .want = .show_keys },
        .{ .cp = '?', .mods = .{ .shift = true }, .want = .show_keys },
        .{ .cp = '?', .mods = .{ .ctrl = true }, .want = null },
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
