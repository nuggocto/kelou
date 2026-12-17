//! Keeps the original settings and the editable fields together until save or cancel.

const std = @import("std");
const vaxis = @import("vaxis");

const timer = @import("../core/timer.zig");
const store = @import("../storage/store.zig");

pub const Field = enum {
    focus,
    rest,
    seasons,
};

pub const Form = struct {
    focus_input: vaxis.widgets.TextInput,
    rest_input: vaxis.widgets.TextInput,
    field: Field = .focus,
    original: store.Settings = .{},
    southern: bool = false,

    pub fn init(allocator: std.mem.Allocator) Form {
        return .{
            .focus_input = vaxis.widgets.TextInput.init(allocator),
            .rest_input = vaxis.widgets.TextInput.init(allocator),
        };
    }

    pub fn deinit(self: *Form) void {
        self.focus_input.deinit();
        self.rest_input.deinit();
    }

    pub fn open(self: *Form, loaded: store.Loaded) !void {
        var buf: [16]u8 = undefined;
        self.original = store.Settings.fromLoaded(loaded);

        const focus_str = std.fmt.bufPrint(&buf, "{d}", .{self.original.focus_minutes}) catch unreachable;
        self.focus_input.clearRetainingCapacity();
        try self.focus_input.insertSliceAtCursor(focus_str);

        const rest_str = std.fmt.bufPrint(&buf, "{d}", .{self.original.rest_minutes}) catch unreachable;
        self.rest_input.clearRetainingCapacity();
        try self.rest_input.insertSliceAtCursor(rest_str);

        self.southern = loaded.southern_seasons;
        self.field = .focus;
    }

    pub fn update(self: *Form, key: vaxis.Key) !void {
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.down, .{})) {
            self.field = switch (self.field) {
                .focus => .rest,
                .rest => .seasons,
                .seasons => .focus,
            };
            return;
        }
        if (key.matches(vaxis.Key.tab, .{ .shift = true }) or key.matches(vaxis.Key.up, .{})) {
            self.field = switch (self.field) {
                .focus => .seasons,
                .rest => .focus,
                .seasons => .rest,
            };
            return;
        }

        switch (self.field) {
            .focus => try self.focus_input.update(.{ .key_press = key }),
            .rest => try self.rest_input.update(.{ .key_press = key }),
            .seasons => {
                if (key.matches(vaxis.Key.left, .{}) or
                    key.matches(vaxis.Key.right, .{}) or
                    key.matches(' ', .{}))
                {
                    self.southern = !self.southern;
                }
            },
        }
    }

    pub fn read(self: *Form, allocator: std.mem.Allocator) !store.Settings {
        const focus = try self.focus_input.toOwnedContents(allocator);
        defer allocator.free(focus);
        const rest = try self.rest_input.toOwnedContents(allocator);
        defer allocator.free(rest);

        return .{
            .focus_minutes = try parseDurationMinutes(focus),
            .rest_minutes = try parseDurationMinutes(rest),
            .southern_seasons = self.southern,
        };
    }
};

const DurationInputError = error{
    InvalidMinutes,
};

/// Parses a duration field in whole minutes (1 to 180).
fn parseDurationMinutes(raw: []const u8) DurationInputError!u16 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.InvalidMinutes;

    const minutes = std.fmt.parseInt(u16, trimmed, 10) catch return error.InvalidMinutes;
    if (!timer.isValidMinutes(minutes)) return error.InvalidMinutes;
    return minutes;
}

test "duration form accepts whole minutes within bounds" {
    try std.testing.expectEqual(@as(u16, 50), try parseDurationMinutes(" 50 "));
    try std.testing.expectEqual(@as(u16, 180), try parseDurationMinutes("180"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("0"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("181"));
    try std.testing.expectError(error.InvalidMinutes, parseDurationMinutes("25m"));
}
