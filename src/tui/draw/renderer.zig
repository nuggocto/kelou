//! Owns frame storage and animation state for one terminal session.

const std = @import("std");
const vaxis = @import("vaxis");

const timer = @import("../../core/timer.zig");
const heron = @import("../animation/heron.zig");
const particles = @import("../animation/particles.zig");
const season = @import("../animation/season.zig");
const geometry = @import("../view/layout.zig");

const AppState = @import("../app.zig").AppState;
const Palette = @import("palette.zig").Palette;

pub const ListRow = struct {
    text: []const u8,
    style: vaxis.Style = .{},
    selectable: bool = true,
    col: ?u16 = null,
    prefix: []const u8 = "",
    right_text: []const u8 = "",
};

pub const Renderer = struct {
    allocator: std.mem.Allocator,
    palette: Palette,
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(ListRow) = .empty,
    prng: std.Random.DefaultPrng,
    particles: particles.Field = .{},
    particle_season: ?season.Season = null,
    particle_area: ?geometry.Rect = null,
    particles_motion_was_on: bool = false,
    anim_tick: u64 = 0,
    anim_scene: ?heron.Scene = null,

    pub fn init(allocator: std.mem.Allocator, no_color: ?[]const u8, seed: u64) Renderer {
        return .{
            .allocator = allocator,
            .palette = Palette.init(no_color),
            .arena = std.heap.ArenaAllocator.init(allocator),
            .prng = std.Random.DefaultPrng.init(seed),
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.arena.deinit();
        self.rows.deinit(self.allocator);
    }

    pub fn pushRow(self: *Renderer, row: ListRow) bool {
        self.rows.append(self.allocator, row) catch return false;
        return true;
    }

    pub fn syncAnim(self: *Renderer, app: *const AppState, state: timer.State, step_now: bool) void {
        const scene = heron.Scene.fromTimerState(state);
        if (self.anim_scene != scene) {
            self.anim_scene = scene;
            self.anim_tick = 0;
        } else if (step_now and app.loaded.motion_enabled and app.terminal_focused) {
            self.anim_tick +%= 1;
        }
    }

    pub fn syncParticles(
        self: *Renderer,
        app: *const AppState,
        now_ms: i64,
        state: timer.State,
        area: ?geometry.Rect,
        step_now: bool,
    ) void {
        const interior = area orelse {
            self.particle_area = null;
            self.particles_motion_was_on = app.loaded.motion_enabled;
            return;
        };
        if (!app.loaded.motion_enabled) {
            self.particles_motion_was_on = false;
            return;
        }

        const active_season = season.seasonAt(
            now_ms,
            app.calendar,
            app.loaded.southern_seasons,
        );
        const area_changed = if (self.particle_area) |prev|
            !prev.eql(interior)
        else
            true;
        if (!self.particles_motion_was_on or
            self.particle_season != active_season or
            area_changed)
        {
            self.particles.reset(active_season, interior, self.prng.random());
            self.particle_season = active_season;
            self.particle_area = interior;
            self.particles_motion_was_on = true;
            return;
        }

        if (step_now and
            particles.shouldStep(state, app.loaded.motion_enabled, app.terminal_focused))
        {
            self.particles.step(self.prng.random());
        }
    }
};
