const std = @import("std");

const timer = @import("../../core/timer.zig");

pub const pixel_width: usize = 46;
pub const pixel_height: usize = 16;
pub const cols: u16 = pixel_width / 2;
pub const rows: u16 = pixel_height / 2;
pub const max_overlays: usize = 3;
pub const focus_period: usize = 19;
pub const break_period: usize = 24;
pub const sleep_period: usize = 12;

/// Pixel and cell kind ordered by priority so a mixed 2x2 cell picks the
/// highest-priority kind (bill > water > body > bowl > empty).
pub const Kind = enum(u3) {
    empty = 0,
    bowl = 1,
    body = 2,
    water = 3,
    bill = 4,
};

pub const Pose = enum {
    stand,
    one_leg,
    lean,
    dip,
    tuck,
    rest,
    alert,
};

pub const Scene = enum {
    idle,
    focus,
    rest,
    paused,
    expired,

    pub fn fromTimerState(state: timer.State) Scene {
        return switch (state) {
            .idle => .idle,
            .focus_running => .focus,
            .rest_running => .rest,
            .focus_paused, .rest_paused => .paused,
            .focus_expired, .rest_expired => .expired,
        };
    }
};

// Store one byte per cell across all poses and resolve the shared glyph at draw time.
pub const Cell = packed struct {
    mask: u4,
    kind: Kind,

    pub fn glyph(self: Cell) []const u8 {
        return quad[self.mask];
    }
};

pub const Grid = [rows][cols]Cell;

pub const OverlayKind = enum {
    sleep_z,
    alert_bang,
};

pub const Overlay = struct {
    x: u16,
    y: u16,
    text: []const u8,
    kind: OverlayKind,
};

pub const Frame = struct {
    pose: Pose,
    cells: *const Grid,
    overlays_buf: [max_overlays]Overlay = undefined,
    overlays_len: usize = 0,
    asleep: bool = false,

    pub fn overlays(self: *const Frame) []const Overlay {
        return self.overlays_buf[0..self.overlays_len];
    }

    fn pushOverlay(self: *Frame, overlay: Overlay) void {
        std.debug.assert(self.overlays_len < max_overlays);
        self.overlays_buf[self.overlays_len] = overlay;
        self.overlays_len += 1;
    }
};

// Mask bits: TL = 1, TR = 2, BL = 4, BR = 8.
const quad = [16][]const u8{
    " ",
    "▘",
    "▝",
    "▀",
    "▖",
    "▌",
    "▞",
    "▛",
    "▗",
    "▚",
    "▐",
    "▜",
    "▄",
    "▙",
    "▟",
    "█",
};

const legs_rows = [5][]const u8{
    ".......y...y",
    ".......y...y",
    ".......y...y",
    ".......y...y",
    "......yy..yy",
};

const one_leg_rows = [5][]const u8{
    ".......y...y",
    ".......y..yy",
    ".......y.yy",
    ".......y",
    "......yy",
};

const body_rows = [4][]const u8{
    "......hhhhhhhh",
    "...hhhhhhhhhhhh",
    ".hhhhhhhhhhhhh",
    "hhhh.hhhhhhh",
};

const neck_rows = [7][]const u8{
    "............hhh",
    "........hhhhhhhhyyyyyy",
    "............hhh",
    ".............hh",
    "............hh",
    "...........hh",
    "...........hhh",
};

const pose_stand = neck_rows ++ body_rows ++ legs_rows;
const pose_one_leg = neck_rows ++ body_rows ++ one_leg_rows;

const pose_lean = [11][]const u8{
    "",
    "",
    "",
    "",
    ".....................hhhh",
    "..................hhhhhhhyy",
    "..............hhhhh.......yyyy",
    ".hh.......hhhhhh.............yyyyy",
    "..hhhhhhhhhhhhh",
    "...hhhhhhhhhhh",
    ".....hhhhhhh",
} ++ legs_rows;

const pose_dip = [16][]const u8{
    "",
    "",
    "",
    "",
    "",
    "h",
    "hhh...............hhhh",
    ".hhhhhhhh.......hhh....hh",
    "..hhhhhhhhhhhhhhhh.......hhhhh",
    "....hhhhhhhhhhh.............hhhyy",
    "......hhhhhhhh..................yyy",
    ".......y...y......................yy",
    ".......y...y",
    ".......y...y",
    ".......y...y",
    "......yy..yy",
};

const pose_tuck = [11][]const u8{
    "",
    "",
    "",
    "",
    "..........hhhh",
    "........hhhhhhh",
    "......hhhhhhhhhyyy",
    "...hhhhhhhhhhhhh",
    ".hhhhhhhhhhhhhh",
    "hhhhhhhhhhhhhh",
    "hhhh.hhhhhhh",
} ++ one_leg_rows;

const pose_rest = [16][]const u8{
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    ".........hhh",
    "........hhhhhyyyyyy",
    "....hhhhhhhh",
    ".hhhhhhhhhhhhh",
    "hhhhhhhhhhhhhhh",
    "..hhhhhhhhhhhh",
    "....hhhhhhhh",
};

const pose_alert = [7][]const u8{
    "............hhh..yy",
    "........hhhhhhhyy",
    "............hhh",
    "............hh",
    "............hh",
    "...........hh",
    "...........hhh",
} ++ body_rows ++ legs_rows;

const bowl_x: usize = 30;
const BowlRow = struct { y: usize, line: []const u8 };
const bowl_rows = [_]BowlRow{
    .{ .y = 10, .line = "bb............bb" },
    .{ .y = 12, .line = "bbbbbbbbbbbbbbbb" },
    .{ .y = 13, .line = "..bbbbbbbbbbbb" },
    .{ .y = 14, .line = "......bbbb" },
    .{ .y = 15, .line = "....bbbbbbbb" },
};

const water_calm = "..wwwwwwwwwwww";
const ripple_1 = "..www.wwww.www";
const ripple_2 = "..ww.wwwwww.ww";
const water_drop_hit = "..wwwwww.wwwww";

const ExtraPixel = struct { x: usize, y: usize, kind: Kind };

fn pixelKind(ch: u8) Kind {
    return switch (ch) {
        '.', ' ' => .empty,
        'b' => .bowl,
        'h' => .body,
        'w' => .water,
        'y' => .bill,
        else => @compileError("unknown heron sprite pixel"),
    };
}

fn poseRows(pose: Pose) [pixel_height][]const u8 {
    return switch (pose) {
        .stand => pose_stand,
        .one_leg => pose_one_leg,
        .lean => pose_lean,
        .dip => pose_dip,
        .tuck => pose_tuck,
        .rest => pose_rest,
        .alert => pose_alert,
    };
}

fn bakeGrid(
    comptime pose: Pose,
    comptime extras: []const ExtraPixel,
    comptime water: []const u8,
) Grid {
    @setEvalBranchQuota(50_000);

    var pixels: [pixel_height][pixel_width]Kind = @splat(@splat(.empty));

    for (bowl_rows) |br| {
        for (br.line, 0..) |ch, i| {
            const k = pixelKind(ch);
            if (k != .empty) pixels[br.y][bowl_x + i] = k;
        }
    }
    for (water, 0..) |ch, i| {
        const k = pixelKind(ch);
        if (k != .empty) pixels[10][bowl_x + i] = k;
    }
    const sprite = poseRows(pose);
    for (sprite, 0..) |line, y| {
        for (line, 0..) |ch, x| {
            const k = pixelKind(ch);
            if (k != .empty) pixels[y][x] = k;
        }
    }
    for (extras) |e| {
        if (e.y < pixel_height and e.x < pixel_width) {
            pixels[e.y][e.x] = e.kind;
        }
    }

    var grid: Grid = undefined;
    for (0..rows) |r| {
        for (0..cols) |c| {
            const quad_px = [4]Kind{
                pixels[2 * r][2 * c],
                pixels[2 * r][2 * c + 1],
                pixels[2 * r + 1][2 * c],
                pixels[2 * r + 1][2 * c + 1],
            };
            var winner: Kind = .empty;
            for (quad_px) |k| {
                if (@backingInt(k) > @backingInt(winner)) winner = k;
            }
            var mask: u4 = 0;
            if (winner != .empty) {
                for (quad_px, 0..) |k, bit| {
                    if (k == winner) mask |= @as(u4, 1) << @intCast(bit);
                }
            }
            grid[r][c] = .{
                .mask = mask,
                .kind = winner,
            };
        }
    }
    return grid;
}

const grid_stand = bakeGrid(.stand, &.{}, water_calm);
const grid_one_leg = bakeGrid(.one_leg, &.{}, water_calm);
const grid_lean = bakeGrid(.lean, &.{}, water_calm);
const grid_tuck = bakeGrid(.tuck, &.{}, water_calm);
const grid_rest = bakeGrid(.rest, &.{}, water_calm);
const grid_alert = bakeGrid(.alert, &.{}, water_calm);

const grid_dip_0 = bakeGrid(.dip, &.{.{ .x = 37, .y = 9, .kind = .water }}, ripple_1);
const grid_dip_1 = bakeGrid(
    .dip,
    &.{ .{ .x = 39, .y = 8, .kind = .water }, .{ .x = 36, .y = 8, .kind = .water } },
    ripple_2,
);
const grid_dip_2 = bakeGrid(.dip, &.{.{ .x = 40, .y = 7, .kind = .water }}, ripple_1);
const grid_dip_3 = bakeGrid(.dip, &.{}, ripple_1);
const grid_lean_drop_0 = bakeGrid(.lean, &.{.{ .x = 33, .y = 8, .kind = .water }}, water_calm);
const grid_lean_drop_1 = bakeGrid(.lean, &.{.{ .x = 33, .y = 9, .kind = .water }}, water_calm);
const grid_stand_ripple_0 = bakeGrid(.stand, &.{}, water_drop_hit);
const grid_stand_ripple_1 = bakeGrid(.stand, &.{}, ripple_2);

const SeqStep = struct {
    pose: Pose,
    grid: *const Grid,
};

const focus_seq = [focus_period]SeqStep{
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .stand, .grid = &grid_stand },
    .{ .pose = .lean, .grid = &grid_lean },
    .{ .pose = .lean, .grid = &grid_lean },
    .{ .pose = .dip, .grid = &grid_dip_0 },
    .{ .pose = .dip, .grid = &grid_dip_1 },
    .{ .pose = .dip, .grid = &grid_dip_2 },
    .{ .pose = .dip, .grid = &grid_dip_3 },
    .{ .pose = .lean, .grid = &grid_lean },
    .{ .pose = .lean, .grid = &grid_lean_drop_0 },
    .{ .pose = .lean, .grid = &grid_lean_drop_1 },
    .{ .pose = .stand, .grid = &grid_stand_ripple_0 },
    .{ .pose = .stand, .grid = &grid_stand_ripple_1 },
};

const break_seq = blk: {
    var steps: [break_period]SeqStep = undefined;
    for (0..12) |i| steps[i] = .{ .pose = .stand, .grid = &grid_stand };
    for (12..24) |i| steps[i] = .{ .pose = .one_leg, .grid = &grid_one_leg };
    break :blk steps;
};

const zzz_tuck = [3]Overlay{
    .{ .x = 7, .y = 1, .text = "z", .kind = .sleep_z },
    .{ .x = 8, .y = 0, .text = "z", .kind = .sleep_z },
    .{ .x = 10, .y = 0, .text = "Z", .kind = .sleep_z },
};

const zzz_rest = [3]Overlay{
    .{ .x = 8, .y = 4, .text = "z", .kind = .sleep_z },
    .{ .x = 9, .y = 3, .text = "z", .kind = .sleep_z },
    .{ .x = 11, .y = 2, .text = "Z", .kind = .sleep_z },
};

const alert_overlay: Overlay = .{ .x = 11, .y = 0, .text = "!", .kind = .alert_bang };

/// Returns the pre-baked 23x8 heron stage frame and text overlays for `scene`
/// at animation `tick` (one tick per 250 ms). Allocates nothing.
pub fn frame(scene: Scene, tick: u64, motion_on: bool) Frame {
    var out: Frame = switch (scene) {
        .idle => .{ .pose = .rest, .cells = &grid_rest, .asleep = true },
        .paused => .{ .pose = .tuck, .cells = &grid_tuck, .asleep = true },
        .expired => .{ .pose = .alert, .cells = &grid_alert },
        .focus => if (motion_on) blk: {
            const step = focus_seq[tick % focus_seq.len];
            break :blk .{ .pose = step.pose, .cells = step.grid };
        } else .{ .pose = .stand, .cells = &grid_stand },
        .rest => if (motion_on) blk: {
            const step = break_seq[tick % break_seq.len];
            break :blk .{ .pose = step.pose, .cells = step.grid };
        } else .{ .pose = .one_leg, .cells = &grid_one_leg },
    };

    switch (scene) {
        .idle, .paused => {
            const zzz = if (scene == .paused) zzz_tuck else zzz_rest;
            if (!motion_on) {
                out.pushOverlay(zzz[0]);
            } else {
                const phase = tick % sleep_period;
                if (phase >= 1) out.pushOverlay(zzz[0]);
                if (phase >= 4) out.pushOverlay(zzz[1]);
                if (phase >= 7) out.pushOverlay(zzz[2]);
            }
        },
        .expired => {
            if (!motion_on or tick % 4 < 2) {
                out.pushOverlay(alert_overlay);
            }
        },
        .focus, .rest => {},
    }

    return out;
}

test "every timer.State maps to its documented static pose when motion is off" {
    const Case = struct {
        state: timer.State,
        pose: Pose,
        asleep: bool,
        want_overlay: ?[]const u8,
    };
    const cases = [_]Case{
        .{ .state = .idle, .pose = .rest, .asleep = true, .want_overlay = "z" },
        .{ .state = .focus_running, .pose = .stand, .asleep = false, .want_overlay = null },
        .{ .state = .rest_running, .pose = .one_leg, .asleep = false, .want_overlay = null },
        .{ .state = .focus_paused, .pose = .tuck, .asleep = true, .want_overlay = "z" },
        .{ .state = .rest_paused, .pose = .tuck, .asleep = true, .want_overlay = "z" },
        .{ .state = .focus_expired, .pose = .alert, .asleep = false, .want_overlay = "!" },
        .{ .state = .rest_expired, .pose = .alert, .asleep = false, .want_overlay = "!" },
    };

    for (cases) |c| {
        const f = frame(Scene.fromTimerState(c.state), 7, false);
        try std.testing.expectEqual(c.pose, f.pose);
        try std.testing.expectEqual(c.asleep, f.asleep);
        if (c.want_overlay) |want| {
            try std.testing.expectEqual(@as(usize, 1), f.overlays().len);
            try std.testing.expectEqualStrings(want, f.overlays()[0].text);
        } else {
            try std.testing.expectEqual(@as(usize, 0), f.overlays().len);
        }
    }
}

test "focus sequence includes lean and dip, repeats with period 19, and is deterministic" {
    var saw_stand = false;
    var saw_lean = false;
    var saw_dip = false;

    for (0..focus_period) |t| {
        const f0 = frame(.focus, t, true);
        const f1 = frame(.focus, t + focus_period, true);
        const f2 = frame(.focus, t, true);

        try std.testing.expectEqual(f0.pose, f1.pose);
        try std.testing.expectEqual(f0.cells, f1.cells);
        try std.testing.expectEqual(f0.cells, f2.cells);

        switch (f0.pose) {
            .stand => saw_stand = true,
            .lean => saw_lean = true,
            .dip => saw_dip = true,
            else => return error.UnexpectedPose,
        }
    }

    try std.testing.expect(saw_stand and saw_lean and saw_dip);

    // Break sequence alternates stand and one_leg over its 24-tick cycle.
    try std.testing.expectEqual(Pose.stand, frame(.rest, 0, true).pose);
    try std.testing.expectEqual(Pose.stand, frame(.rest, 11, true).pose);
    try std.testing.expectEqual(Pose.one_leg, frame(.rest, 12, true).pose);
    try std.testing.expectEqual(Pose.one_leg, frame(.rest, 23, true).pose);
    try std.testing.expectEqual(Pose.stand, frame(.rest, break_period, true).pose);
}

test "idle and paused sleep overlays follow the 12-tick cycle and expired blinks every 2 ticks" {
    const want_counts = [sleep_period]usize{ 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3, 3 };
    for ([_]Scene{ .idle, .paused }) |scene| {
        for (0..sleep_period * 2) |t| {
            const f = frame(scene, t, true);
            const expected_len = want_counts[t % sleep_period];
            try std.testing.expectEqual(expected_len, f.overlays().len);
            if (expected_len >= 1) try std.testing.expectEqualStrings("z", f.overlays()[0].text);
            if (expected_len >= 2) try std.testing.expectEqualStrings("z", f.overlays()[1].text);
            if (expected_len == 3) try std.testing.expectEqualStrings("Z", f.overlays()[2].text);
            for (f.overlays()) |ov| {
                try std.testing.expect(ov.x < cols and ov.y < rows);
            }
        }
    }

    for (0..8) |t| {
        const f = frame(.expired, t, true);
        const want_bang: usize = if (t % 4 < 2) 1 else 0;
        try std.testing.expectEqual(want_bang, f.overlays().len);
        if (want_bang == 1) {
            try std.testing.expectEqual(@as(u16, 11), f.overlays()[0].x);
            try std.testing.expectEqual(@as(u16, 0), f.overlays()[0].y);
            try std.testing.expectEqualStrings("!", f.overlays()[0].text);
        }
    }
}
