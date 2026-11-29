const std = @import("std");
const bar = @import("bar.zig");
const clock = @import("clock.zig");
const sqlite = @import("sqlite.zig");
const store = @import("store.zig");
const task = @import("task.zig");
const test_support = @import("test_support.zig");
const timer_mod = @import("timer.zig");
const transition = @import("transition.zig");
const waybar = @import("waybar.zig");

pub const poll_interval_ms: u32 = 250;

pub const FileId = struct {
    dev: u64,
    ino: u64,
};

pub const DbStat = union(enum) {
    missing,
    present: FileId,
};

const CachedState = struct {
    snapshot: transition.Snapshot,
    title_buf: [task.max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    has_title: bool = false,
    note_buf: [task.max_note_bytes]u8 = undefined,
    note_len: usize = 0,
    has_note: bool = false,

    fn title(self: *const CachedState) ?[]const u8 {
        if (!self.has_title) return null;
        return self.title_buf[0..self.title_len];
    }

    fn note(self: *const CachedState) ?[]const u8 {
        if (!self.has_note) return null;
        return self.note_buf[0..self.note_len];
    }
};

const WatchState = struct {
    db: ?store.Store = null,
    db_id: ?FileId = null,
    last_data_version: ?i64 = null,
    cached: ?CachedState = null,
    last_line_buf: [waybar.max_line_bytes]u8 = undefined,
    last_line_len: usize = 0,
    has_emitted: bool = false,

    fn closeDb(self: *WatchState) void {
        if (self.db) |*db| {
            db.close();
            self.db = null;
        }
        self.db_id = null;
        self.last_data_version = null;
        self.cached = null;
    }
};

/// Polls the database every 250 ms using `platform` for clock, stat, sleep/hangup
/// detection, and stdout I/O. Never returns on a database error; exits only when
/// `writeLine` or `wait` returns an error (such as `error.BrokenPipe`).
pub fn run(
    comptime Platform: type,
    platform: *Platform,
    db_path: [:0]const u8,
) !void {
    var state: WatchState = .{};
    defer state.closeDb();

    while (true) {
        try refresh(Platform, &state, platform, db_path);
        try platform.wait(poll_interval_ms);
    }
}

fn refresh(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
    db_path: [:0]const u8,
) !void {
    const stat = platform.statDatabase(db_path) catch {
        state.closeDb();
        try emitError(Platform, state, platform, "cannot access database");
        return;
    };

    const file_id = switch (stat) {
        .missing => {
            state.closeDb();
            try emitIdle(Platform, state, platform);
            return;
        },
        .present => |id| id,
    };

    // Reopen when the path points to a different device/inode so deletes and
    // atomic replacements never leave the watcher pinned to an unlinked file.
    if (state.db != null and !std.meta.eql(state.db_id, file_id)) {
        state.closeDb();
    }

    if (state.db == null) {
        state.db = platform.openStore(db_path) catch |err| {
            try handleDbError(Platform, state, platform, db_path, err);
            return;
        };
        state.db_id = file_id;
        // Clear any cache or data_version left behind after an earlier failed reopen.
        state.last_data_version = null;
        state.cached = null;
    }

    const version = state.db.?.dataVersion() catch |err| {
        try handleDbError(Platform, state, platform, db_path, err);
        return;
    };

    if (state.cached == null or state.last_data_version != version) {
        var next_cached: CachedState = undefined;
        loadIntoCache(&state.db.?, &next_cached) catch |err| {
            try handleDbError(Platform, state, platform, db_path, err);
            return;
        };
        state.cached = next_cached;
        state.last_data_version = version;
    }

    try renderAndEmit(Platform, state, platform);
}

fn loadIntoCache(db: *store.Store, out: *CachedState) store.Error!void {
    out.* = .{ .snapshot = .{ .timer = .idle, .current = null } };
    const loaded = try db.load(&out.title_buf);
    out.snapshot = loaded.snapshot;
    if (loaded.title_len) |len| {
        out.title_len = len;
        out.has_title = true;
    }
    if (loaded.snapshot.current) |cur_id| {
        if (try db.latestNote(cur_id, &out.note_buf)) |n| {
            out.note_len = n.len;
            out.has_note = true;
        }
    }
}

fn handleDbError(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
    db_path: [:0]const u8,
    err: store.Error,
) !void {
    switch (err) {
        // Transient lock or hot journal: keep the last line until the next poll.
        error.Busy, error.ReadOnlyRollback => {},
        error.CantOpen => {
            state.closeDb();
            const stat = platform.statDatabase(db_path) catch {
                try emitError(Platform, state, platform, "cannot access database");
                return;
            };
            switch (stat) {
                .missing => try emitIdle(Platform, state, platform),
                .present => try emitError(Platform, state, platform, "cannot open database"),
            }
        },
        error.SchemaMissing => {
            // File exists before the first migration commits: stay idle and keep polling.
            state.closeDb();
            try emitIdle(Platform, state, platform);
        },
        error.SchemaTooOld => {
            state.closeDb();
            try emitError(Platform, state, platform, "open kelou to upgrade the database");
        },
        error.SchemaTooNew => {
            state.closeDb();
            try emitError(Platform, state, platform, "binary is out of date");
        },
        error.Corrupt, error.CorruptState => {
            state.closeDb();
            try emitError(Platform, state, platform, "database is damaged");
        },
        else => {
            state.closeDb();
            try emitError(Platform, state, platform, "database error");
        },
    }
}

fn renderAndEmit(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
) !void {
    const cached = &state.cached.?;
    const now_ms = platform.nowMs();
    const timer_state = timer_mod.stateAt(cached.snapshot.timer, now_ms);
    const remaining_ms = timer_mod.remainingMs(cached.snapshot.timer, now_ms);

    var bar_buf: [bar.max_text_len]u8 = undefined;
    const display = bar.render(&bar_buf, timer_state, remaining_ms, cached.title());
    var tip_buf: [waybar.max_tooltip_bytes]u8 = undefined;
    const tooltip = waybar.formatTooltip(&tip_buf, cached.title(), cached.note());

    var line_buf: [waybar.max_line_bytes]u8 = undefined;
    const line = waybar.formatLine(&line_buf, display, tooltip) catch unreachable;
    try emitIfChanged(Platform, state, platform, line);
}

fn emitIdle(comptime Platform: type, state: *WatchState, platform: *Platform) !void {
    var bar_buf: [bar.max_text_len]u8 = undefined;
    const display = bar.render(&bar_buf, .idle, 0, null);
    var line_buf: [waybar.max_line_bytes]u8 = undefined;
    const line = waybar.formatLine(&line_buf, display, "") catch unreachable;
    try emitIfChanged(Platform, state, platform, line);
}

fn emitError(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
    reason: []const u8,
) !void {
    var line_buf: [waybar.max_line_bytes]u8 = undefined;
    const line = waybar.formatError(&line_buf, reason) catch unreachable;
    try emitIfChanged(Platform, state, platform, line);
}

fn emitIfChanged(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
    line: []const u8,
) !void {
    if (state.has_emitted and
        std.mem.eql(u8, state.last_line_buf[0..state.last_line_len], line))
    {
        return;
    }

    try platform.writeLine(line);
    @memcpy(state.last_line_buf[0..line.len], line);
    state.last_line_len = line.len;
    state.has_emitted = true;
}

const SimStep = union(enum) {
    tick: i64,
    callback: *const fn (ctx: *anyopaque) anyerror!void,
    broken_pipe,
    stop,
};

const SimPlatform = struct {
    allocator: std.mem.Allocator,
    now_ms: i64,
    steps: []const SimStep,
    step_index: usize = 0,
    callback_ctx: ?*anyopaque = null,
    lines: std.ArrayList([]u8) = .empty,

    fn deinit(self: *SimPlatform) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.deinit(self.allocator);
    }

    pub fn nowMs(self: *SimPlatform) i64 {
        return self.now_ms;
    }

    pub fn statDatabase(_: *SimPlatform, path: [:0]const u8) error{AccessFailed}!DbStat {
        return @import("watch_linux.zig").statDatabase(path);
    }

    pub fn openStore(_: *SimPlatform, db_path: [:0]const u8) store.Error!store.Store {
        return store.Store.open(db_path, .read_only, .{ .busy_timeout_ms = 20 });
    }

    pub fn wait(self: *SimPlatform, timeout_ms: u32) !void {
        if (timeout_ms != poll_interval_ms) return error.UnexpectedTimeout;
        if (self.step_index >= self.steps.len) return error.EndOfScript;
        const step = self.steps[self.step_index];
        self.step_index += 1;
        switch (step) {
            .tick => |advance_ms| self.now_ms += advance_ms,
            .callback => |cb| try cb(self.callback_ctx.?),
            .broken_pipe => return error.BrokenPipe,
            .stop => return error.EndOfScript,
        }
    }

    pub fn writeLine(self: *SimPlatform, bytes: []const u8) !void {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.lines.append(self.allocator, copy);
    }
};

fn createRunningDb(db_path: [:0]const u8, title: []const u8, start_ms: i64) !void {
    var db = try store.Store.open(db_path, .create, .{ .clock = clock.Clock.fixed(&start_ms) });
    defer db.close();
    _ = try db.addTask(title, clock.Clock.fixed(&start_ms));
    _ = try db.apply(.start_focus, clock.Clock.fixed(&start_ms));
}

test "watcher: missing file -> idle -> created -> running" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(db_path);

    const start_ms: i64 = 1_700_000_000_000;
    const Ctx = struct {
        path: [:0]const u8,
        ms: i64,
        fn create(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.path, "Focus task", c.ms);
        }
    };
    var ctx: Ctx = .{ .path = db_path, .ms = start_ms };
    var plat: SimPlatform = .{
        .allocator = std.testing.allocator,
        .now_ms = start_ms,
        .steps = &.{ .{ .callback = Ctx.create }, .stop },
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(error.EndOfScript, run(SimPlatform, &plat, db_path));
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Focus task\",\"tooltip\":\"Focus task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[1],
    );
}

test "watcher: external toggle shows Paused and expiry shows Time's up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(db_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Toggle task", start_ms);

    const Ctx = struct {
        path: [:0]const u8,
        ms: i64,
        fn toggle(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            var db = try store.Store.open(c.path, .read_write, .{});
            defer db.close();
            _ = try db.apply(.toggle, clock.Clock.fixed(&c.ms));
        }
    };
    var ctx: Ctx = .{ .path = db_path, .ms = start_ms + 1_000 };
    const focus_ms = timer_mod.Durations.defaults.focus_ms;
    var plat: SimPlatform = .{
        .allocator = std.testing.allocator,
        .now_ms = start_ms,
        .steps = &.{
            .{ .callback = Ctx.toggle },
            .{ .callback = Ctx.toggle },
            .{ .tick = focus_ms + 2_000 },
            .stop,
        },
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(error.EndOfScript, run(SimPlatform, &plat, db_path));
    try std.testing.expectEqual(@as(usize, 4), plat.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, plat.lines.items[1], "{\"text\":\"Paused · "));
    try std.testing.expect(std.mem.startsWith(u8, plat.lines.items[3], "{\"text\":\"Time's up · "));
}

test "watcher: delete -> idle, replace -> new content, newer schema -> error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(db_path);
    const alt_path = try test_support.dbPath(std.testing.allocator, &tmp, "alt.db");
    defer std.testing.allocator.free(alt_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "First", start_ms);

    const Ctx = struct {
        dir: std.Io.Dir,
        db_path: [:0]const u8,
        alt_path: [:0]const u8,
        ms: i64,
        fn deleteDb(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try c.dir.deleteFile(std.testing.io, "kelou.db");
        }
        fn installReplacement(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.alt_path, "Second", c.ms);
            try c.dir.rename("alt.db", c.dir, "kelou.db", std.testing.io);
        }
        fn swapLive(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.alt_path, "Third", c.ms);
            try c.dir.rename("alt.db", c.dir, "kelou.db", std.testing.io);
        }
        fn upgradeSchema(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            var raw = try sqlite.Db.open(c.db_path, .read_write);
            defer raw.close();
            try raw.exec("PRAGMA user_version = 99;");
        }
    };
    var ctx: Ctx = .{ .dir = tmp.dir, .db_path = db_path, .alt_path = alt_path, .ms = start_ms };
    var plat: SimPlatform = .{
        .allocator = std.testing.allocator,
        .now_ms = start_ms,
        .steps = &.{
            .{ .callback = Ctx.deleteDb },
            .{ .callback = Ctx.installReplacement },
            .{ .callback = Ctx.swapLive },
            .{ .callback = Ctx.upgradeSchema },
            .stop,
        },
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(error.EndOfScript, run(SimPlatform, &plat, db_path));
    try std.testing.expectEqual(@as(usize, 5), plat.lines.items.len);
    try std.testing.expect(std.mem.indexOf(u8, plat.lines.items[0], "First") != null);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        plat.lines.items[1],
    );
    try std.testing.expect(std.mem.indexOf(u8, plat.lines.items[2], "Second") != null);
    try std.testing.expect(std.mem.indexOf(u8, plat.lines.items[3], "Third") != null);
    try std.testing.expectEqualStrings(
        "{\"text\":\"Kelou: binary is out of date\"," ++
            "\"tooltip\":\"binary is out of date\",\"class\":[\"error\"]}\n",
        plat.lines.items[4],
    );
}

test "watcher: BrokenPipe from wait exits run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(db_path);

    var plat: SimPlatform = .{
        .allocator = std.testing.allocator,
        .now_ms = 1_700_000_000_000,
        .steps = &.{.broken_pipe},
    };
    defer plat.deinit();

    try std.testing.expectError(error.BrokenPipe, run(SimPlatform, &plat, db_path));
}
