const std = @import("std");
const season = @import("season.zig");
const timer = @import("timer.zig");
const view = @import("view.zig");

pub const max_particles: usize = 48;
pub const density: f64 = 0.055;
pub const sway_amplitude: f64 = 1.8;
pub const flutter_amplitude: f64 = 0.22;
pub const firefly_min_life: u16 = 14;
pub const firefly_max_life: u16 = 34;

pub const Cell = struct {
    x: u16,
    y: u16,
};

pub const DrawCell = struct {
    x: u16,
    y: u16,
    glyph: []const u8,
    color_index: u8,
    dim: bool,
};

pub const Particle = struct {
    x: f64,
    x0: f64,
    y: f64,
    vy: f64,
    phase: f64,
    glyph: []const u8,
    color_index: u8,
    dim: bool,
    life: u16,
    max_life: u16,

    pub fn cell(self: Particle) Cell {
        return .{
            .x = @intFromFloat(@floor(self.x)),
            .y = @intFromFloat(@floor(self.y)),
        };
    }
};

const SeasonSpec = struct {
    glyphs: []const []const u8,
    colors: []const u8,
    vy_min: f64,
    vy_max: f64,
};

const winter_glyphs = [_][]const u8{ "*", "·", "•", "·" };
const winter_colors = [_]u8{ 7, 7, 6 };

const spring_glyphs = [_][]const u8{ "°", "'", ",", "°" };
const spring_colors = [_]u8{ 5, 5, 5, 2 };

const summer_glyphs = [_][]const u8{ "·", "•" };
const summer_colors = [_]u8{3};

const autumn_glyphs = [_][]const u8{ ",", "~", "'", "," };
const autumn_colors = [_]u8{ 3, 1, 3, 1 };

fn specFor(s: season.Season) SeasonSpec {
    return switch (s) {
        .winter => .{
            .glyphs = &winter_glyphs,
            .colors = &winter_colors,
            .vy_min = 0.16,
            .vy_max = 0.26,
        },
        .spring => .{
            .glyphs = &spring_glyphs,
            .colors = &spring_colors,
            .vy_min = 0.13,
            .vy_max = 0.20,
        },
        .summer => .{
            .glyphs = &summer_glyphs,
            .colors = &summer_colors,
            .vy_min = -0.09,
            .vy_max = -0.04,
        },
        .autumn => .{
            .glyphs = &autumn_glyphs,
            .colors = &autumn_colors,
            .vy_min = 0.17,
            .vy_max = 0.25,
        },
    };
}

/// Fixed-capacity seasonal particle simulation with no heap allocation.
pub const Field = struct {
    active_season: season.Season = .winter,
    interior: view.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    buf: [max_particles]Particle = undefined,
    len: usize = 0,
    tick: u64 = 0,

    pub fn slice(self: *const Field) []const Particle {
        return self.buf[0..self.len];
    }

    pub fn targetCount(interior: view.Rect) usize {
        const area: usize = @as(usize, interior.w) * @as(usize, interior.h);
        if (area == 0) return 0;
        const scaled = @round(@as(f64, @floatFromInt(area)) * density);
        return @min(max_particles, @as(usize, @intFromFloat(scaled)));
    }

    /// Re-populates the field for `active_season` inside `interior`.
    pub fn reset(
        self: *Field,
        active_season: season.Season,
        interior: view.Rect,
        rng: std.Random,
    ) void {
        self.active_season = active_season;
        self.interior = interior;
        self.tick = 0;
        self.len = targetCount(interior);
        for (self.buf[0..self.len]) |*p| {
            spawn(p, active_season, interior, true, rng);
        }
    }

    /// Advances every particle by one 250 ms tick.
    pub fn step(self: *Field, rng: std.Random) void {
        if (self.len == 0 or self.interior.w == 0 or self.interior.h == 0) return;

        self.tick +%= 1;
        const t_f: f64 = @floatFromInt(self.tick);
        const fx: f64 = @floatFromInt(self.interior.x);
        const fw: f64 = @floatFromInt(self.interior.w);
        const fy: f64 = @floatFromInt(self.interior.y);
        const fh: f64 = @floatFromInt(self.interior.h);
        const y_end = fy + fh;

        for (self.buf[0..self.len]) |*p| {
            switch (self.active_season) {
                .winter => {
                    p.y += p.vy;
                    p.x += (rng.float(f64) - 0.5) * 0.18;
                },
                .spring => {
                    p.y += p.vy;
                    p.x += @sin(t_f * 0.35 + p.phase) * flutter_amplitude;
                },
                .autumn => {
                    p.y += p.vy;
                    p.x = p.x0 + @sin(t_f * 0.22 + p.phase) * sway_amplitude;
                },
                .summer => {
                    p.y += p.vy;
                    p.x += (rng.float(f64) - 0.5) * 0.35;
                    p.life +|= 1;
                    const progress = @as(f64, @floatFromInt(p.life)) /
                        @as(f64, @floatFromInt(p.max_life));
                    p.dim = progress < 0.25 or progress > 0.75;
                    p.glyph = if (p.dim) "·" else "•";
                    if (p.life >= p.max_life or p.y < fy) {
                        spawn(p, .summer, self.interior, false, rng);
                    }
                },
            }

            wrapX(&p.x, &p.x0, fx, fw);
            if (self.active_season != .summer and p.y >= y_end) {
                spawn(p, self.active_season, self.interior, false, rng);
            }

            const c = p.cell();
            std.debug.assert(self.interior.contains(c.x, c.y));
        }
    }
};

/// Returns whether particles should advance on the current tick.
/// Particles move in Ready, Focus, Break, and expired states, freeze while
/// Paused or unfocused, and do not move when motion is off.
pub fn shouldStep(state: timer.State, motion_enabled: bool, terminal_focused: bool) bool {
    if (!motion_enabled or !terminal_focused) return false;
    return switch (state) {
        .idle, .focus_running, .rest_running, .focus_expired, .rest_expired => true,
        .focus_paused, .rest_paused => false,
    };
}

/// Filters a particle through the timer card geometry so particles only draw
/// inside `card.particle_area` and never overwrite occupied cells.
pub fn drawableCell(p: Particle, card: *const view.CardLayout) ?DrawCell {
    const c = p.cell();
    if (!card.particle_area.contains(c.x, c.y)) return null;
    if (card.isOccupied(c.x, c.y)) return null;
    return .{
        .x = c.x,
        .y = c.y,
        .glyph = p.glyph,
        .color_index = p.color_index,
        .dim = p.dim,
    };
}

fn spawn(
    p: *Particle,
    active_season: season.Season,
    interior: view.Rect,
    fresh: bool,
    rng: std.Random,
) void {
    std.debug.assert(interior.w > 0 and interior.h > 0);
    const spec = specFor(active_season);
    const fx: f64 = @floatFromInt(interior.x);
    const fw: f64 = @floatFromInt(interior.w);
    const fy: f64 = @floatFromInt(interior.y);
    const fh: f64 = @floatFromInt(interior.h);

    const x = clampBelow(fx + rng.float(f64) * fw, fx, fx + fw);
    const vy = spec.vy_min + rng.float(f64) * (spec.vy_max - spec.vy_min);
    const phase = rng.float(f64) * std.math.tau;
    const color_index = spec.colors[rng.uintLessThan(usize, spec.colors.len)];

    if (active_season == .summer) {
        const y = if (fresh)
            clampBelow(fy + rng.float(f64) * fh, fy, fy + fh)
        else
            clampBelow(fy + fh * (0.4 + rng.float(f64) * 0.6), fy, fy + fh);
        const span = firefly_max_life - firefly_min_life + 1;
        p.* = .{
            .x = x,
            .x0 = x,
            .y = y,
            .vy = vy,
            .phase = phase,
            .glyph = "·",
            .color_index = color_index,
            .dim = true,
            .life = 0,
            .max_life = firefly_min_life + rng.uintLessThan(u16, span),
        };
    } else {
        const y = if (fresh)
            clampBelow(fy + rng.float(f64) * fh, fy, fy + fh)
        else
            fy;
        p.* = .{
            .x = x,
            .x0 = x,
            .y = y,
            .vy = vy,
            .phase = phase,
            .glyph = spec.glyphs[rng.uintLessThan(usize, spec.glyphs.len)],
            .color_index = color_index,
            .dim = true,
            .life = 0,
            .max_life = 0,
        };
    }

    const c = p.cell();
    std.debug.assert(interior.contains(c.x, c.y));
}

fn clampBelow(val: f64, min_val: f64, max_exclusive: f64) f64 {
    if (val < min_val) return min_val;
    if (val >= max_exclusive) return std.math.nextAfter(f64, max_exclusive, min_val);
    return val;
}

fn wrapX(x: *f64, x0: *f64, min_x: f64, width: f64) void {
    const rel = x.* - min_x;
    if (rel < 0.0 or rel >= width) {
        var wrapped = @mod(rel, width);
        if (wrapped < 0.0 or wrapped >= width) wrapped = 0.0;
        var next_x = min_x + wrapped;
        if (next_x >= min_x + width) next_x = min_x;
        x0.* += next_x - x.*;
        x.* = next_x;
    }
}

test "particles stay inside interior and never draw over occupied cells across seasons and seeds" {
    const seasons = std.meta.tags(season.Season);
    const seeds = [_]u64{ 0, 1, 42, 0x6b656c6f, 0xdeadbeef };
    const cards = [_]view.CardLayout{
        view.computeCardLayout(.{
            .term_w = 80,
            .term_h = 24,
            .digits_cols = 19,
            .title_cols = 23,
            .sub_cols = 34,
            .label_cols = 6,
            .current_selected = true,
        }),
        view.computeCardLayout(.{
            .term_w = 80,
            .term_h = 24,
            .digits_cols = 0,
            .title_cols = 37,
            .sub_cols = 20,
            .label_cols = 0,
            .current_selected = false,
        }),
        view.computeCardLayout(.{
            .term_w = 100,
            .term_h = 30,
            .digits_cols = 27,
            .title_cols = 30,
            .sub_cols = 38,
            .label_cols = 7,
            .current_selected = false,
        }),
        view.computeCardLayout(.{
            .term_w = 60,
            .term_h = 20,
            .digits_cols = 19,
            .title_cols = 20,
            .sub_cols = 20,
            .label_cols = 6,
            .current_selected = true,
        }),
    };

    for (cards) |card| {
        for (seasons) |s| {
            for (seeds) |seed| {
                var prng = std.Random.DefaultPrng.init(seed);
                var field: Field = .{};
                field.reset(s, card.particle_area, prng.random());
                var drawn_total: usize = 0;

                for (0..200) |_| {
                    for (field.slice()) |p| {
                        const c = p.cell();
                        try std.testing.expect(card.particle_area.contains(c.x, c.y));
                        if (drawableCell(p, &card)) |dc| {
                            try std.testing.expect(card.particle_area.contains(dc.x, dc.y));
                            try std.testing.expect(!card.isOccupied(dc.x, dc.y));
                            drawn_total += 1;
                        }
                    }
                    field.step(prng.random());
                }

                try std.testing.expect(drawn_total > 0);
            }
        }
    }
}

test "same seed produces identical particle positions after N steps" {
    const area: view.Rect = .{ .x = 1, .y = 3, .w = 78, .h = 6 };
    for (std.meta.tags(season.Season)) |s| {
        var prng_a = std.Random.DefaultPrng.init(0x6b656c6f);
        var prng_b = std.Random.DefaultPrng.init(0x6b656c6f);
        var a: Field = .{};
        var b: Field = .{};
        a.reset(s, area, prng_a.random());
        b.reset(s, area, prng_b.random());

        for (0..120) |_| {
            a.step(prng_a.random());
            b.step(prng_b.random());
        }

        try std.testing.expectEqual(a.len, b.len);
        for (a.slice(), b.slice()) |pa, pb| {
            try std.testing.expectEqual(pa.cell(), pb.cell());
            try std.testing.expectEqual(pa.x, pb.x);
            try std.testing.expectEqual(pa.y, pb.y);
            try std.testing.expectEqual(pa.life, pb.life);
        }
    }
}

test "particle count scales with area and caps at 48" {
    try std.testing.expectEqual(@as(usize, 0), Field.targetCount(.{ .x = 0, .y = 0, .w = 0, .h = 6 }));
    try std.testing.expectEqual(@as(usize, 0), Field.targetCount(.{ .x = 0, .y = 0, .w = 78, .h = 0 }));

    const small = Field.targetCount(.{ .x = 1, .y = 3, .w = 58, .h = 6 }); // 348 * 0.055 = 19.14 -> 19
    const standard = Field.targetCount(.{ .x = 1, .y = 3, .w = 78, .h = 6 }); // 468 * 0.055 = 25.74 -> 26
    const tall = Field.targetCount(.{ .x = 1, .y = 3, .w = 82, .h = 8 }); // 656 * 0.055 = 36.08 -> 36
    const huge = Field.targetCount(.{ .x = 1, .y = 3, .w = 200, .h = 20 });

    try std.testing.expectEqual(@as(usize, 19), small);
    try std.testing.expectEqual(@as(usize, 26), standard);
    try std.testing.expectEqual(@as(usize, 36), tall);
    try std.testing.expect(small < standard and standard < tall);
    try std.testing.expectEqual(max_particles, huge);
}

test "fireflies drift upward on average and falling seasons drift downward" {
    const area: view.Rect = .{ .x = 1, .y = 3, .w = 78, .h = 8 };

    for (std.meta.tags(season.Season)) |s| {
        var prng = std.Random.DefaultPrng.init(12345);
        var field: Field = .{};
        field.reset(s, area, prng.random());

        var sum_dy: f64 = 0.0;
        var samples: usize = 0;

        for (0..100) |_| {
            var prev_y: [max_particles]f64 = undefined;
            var prev_life: [max_particles]u16 = undefined;
            for (field.slice(), 0..) |p, i| {
                prev_y[i] = p.y;
                prev_life[i] = p.life;
            }
            field.step(prng.random());
            for (field.slice(), 0..) |p, i| {
                // Skip respawn ticks so we measure motion over each particle's life.
                if (s == .summer) {
                    if (p.life <= prev_life[i]) continue;
                } else {
                    if (p.y < prev_y[i]) continue;
                }
                sum_dy += p.y - prev_y[i];
                samples += 1;
            }
        }

        try std.testing.expect(samples > 0);
        if (s == .summer) {
            try std.testing.expect(sum_dy < 0.0);
        } else {
            try std.testing.expect(sum_dy > 0.0);
        }
    }
}

test "shouldStep matches timer state, motion flag, and terminal focus" {
    for (std.meta.tags(timer.State)) |state| {
        const active_state = switch (state) {
            .idle, .focus_running, .rest_running, .focus_expired, .rest_expired => true,
            .focus_paused, .rest_paused => false,
        };
        for ([_]bool{ false, true }) |motion_enabled| {
            for ([_]bool{ false, true }) |focused| {
                const want = active_state and motion_enabled and focused;
                try std.testing.expectEqual(want, shouldStep(state, motion_enabled, focused));
            }
        }
    }
}

test "drawableCell keeps a one-cell margin left and right of title and subtitle" {
    const particleAt = struct {
        fn make(x: u16, y: u16) Particle {
            return .{
                .x = @floatFromInt(x),
                .x0 = @floatFromInt(x),
                .y = @floatFromInt(y),
                .vy = 0.0,
                .phase = 0.0,
                .glyph = "·",
                .color_index = 3,
                .dim = true,
                .life = 0,
                .max_life = 20,
            };
        }
    }.make;

    const title_cols: u16 = 24;
    const sub_cols: u16 = 18;
    for ([_]bool{ false, true }) |selected| {
        const card = view.computeCardLayout(.{
            .term_w = 80,
            .term_h = 24,
            .digits_cols = 0,
            .title_cols = title_cols,
            .sub_cols = sub_cols,
            .label_cols = 0,
            .current_selected = selected,
        });

        const title_left = (card.cursor_x orelse card.title_x) - 1;
        const title_right = card.title_x + title_cols;
        try std.testing.expectEqual(@as(?DrawCell, null), drawableCell(particleAt(title_left, card.title_y), &card));
        try std.testing.expectEqual(@as(?DrawCell, null), drawableCell(particleAt(title_right, card.title_y), &card));
        try std.testing.expect(drawableCell(particleAt(title_right + 1, card.title_y), &card) != null);

        const sub_left = card.sub_x - 1;
        const sub_right = card.sub_x + sub_cols;
        try std.testing.expectEqual(@as(?DrawCell, null), drawableCell(particleAt(sub_left, card.sub_y), &card));
        try std.testing.expectEqual(@as(?DrawCell, null), drawableCell(particleAt(sub_right, card.sub_y), &card));
        try std.testing.expect(drawableCell(particleAt(sub_right + 1, card.sub_y), &card) != null);
    }
}
