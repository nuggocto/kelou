//! Chooses terminal styles for the timer, lists and animations.

const vaxis = @import("vaxis");

const timer = @import("../../core/timer.zig");
const heron = @import("../animation/heron.zig");

pub const Palette = struct {
    use_color: bool,

    pub fn init(no_color_env: ?[]const u8) Palette {
        // https://no-color.org: non-empty NO_COLOR disables ANSI colours.
        const disabled = if (no_color_env) |v| v.len > 0 else false;
        return .{ .use_color = !disabled };
    }

    pub fn fg(self: Palette, index: u8) vaxis.Color {
        return if (self.use_color) .{ .index = index } else .default;
    }

    fn stateColor(self: Palette, state: timer.State) vaxis.Color {
        return switch (state) {
            .idle => .default,
            .focus_running => self.fg(1),
            .rest_running => self.fg(2),
            .focus_paused, .rest_paused => self.fg(3),
            .focus_expired, .rest_expired => self.fg(5),
        };
    }

    pub fn stateStyle(self: Palette, state: timer.State) vaxis.Style {
        if (state == .idle) return .{ .dim = true };
        return .{ .fg = self.stateColor(state), .bold = true };
    }

    pub fn barFilledStyle(self: Palette, state: timer.State) vaxis.Style {
        return .{ .fg = self.stateColor(state) };
    }

    pub fn cardBorderStyle(self: Palette, state: timer.State) vaxis.Style {
        if (state == .idle) return .{ .dim = true };
        return .{ .fg = self.stateColor(state) };
    }

    pub fn cardDigitsStyle(self: Palette, state: timer.State) vaxis.Style {
        return .{ .fg = self.stateColor(state) };
    }

    pub fn selectedStyle(self: Palette) vaxis.Style {
        return .{ .fg = self.fg(4), .bold = true };
    }

    pub fn messageStyle(self: Palette, is_confirm: bool) vaxis.Style {
        return .{ .fg = self.fg(if (is_confirm) 3 else 1), .bold = true };
    }

    pub fn doneTitleStyle(self: Palette) vaxis.Style {
        return .{ .fg = self.fg(2), .dim = true };
    }

    pub fn particleStyle(self: Palette, color_index: u8, dim: bool) vaxis.Style {
        const color: vaxis.Color = if (!self.use_color or color_index == 7)
            .default
        else
            .{ .index = color_index };
        return .{ .fg = color, .dim = dim };
    }

    pub fn heronCellStyle(self: Palette, kind: heron.Kind, asleep: bool) vaxis.Style {
        return switch (kind) {
            .empty => .{},
            .body => .{ .fg = .default, .dim = asleep },
            .bill => .{ .fg = self.fg(3) },
            .bowl => .{ .fg = self.fg(3), .dim = true },
            .water => .{ .fg = self.fg(6) },
        };
    }

    pub fn heronOverlayStyle(self: Palette, kind: heron.OverlayKind) vaxis.Style {
        return switch (kind) {
            .sleep_z => .{ .dim = true },
            .alert_bang => .{ .fg = self.fg(5), .bold = true },
        };
    }
};
