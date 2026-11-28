const std = @import("std");
const bar = @import("bar.zig");
const clock = @import("clock.zig");
const inotify = @import("inotify.zig");
const store = @import("store.zig");
const task = @import("task.zig");
const test_support = @import("test_support.zig");
const timer_mod = @import("timer.zig");
const transition = @import("transition.zig");
const waybar = @import("waybar.zig");

const db_filename = inotify.db_filename;
const journal_filename = inotify.journal_filename;
const poll_interval_ms: u32 = 1_000;

pub const EventKind = inotify.EventKind;
pub const FsEvent = inotify.FsEvent;

const CachedState = struct {
    snapshot: transition.Snapshot,
    title_buf: [task.max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    has_title: bool = false,

    fn title(self: *const CachedState) ?[]const u8 {
        if (!self.has_title) return null;
        return self.title_buf[0..self.title_len];
    }
};

const WatchState = struct {
    db: ?store.Store = null,
    watching: bool = false,
    last_data_version: ?i64 = null,
    cached: ?CachedState = null,
    last_rendered_state: ?timer_mod.State = null,
    retry_poll: bool = false,
    last_line_buf: [waybar.max_line_bytes]u8 = undefined,
    last_line_len: usize = 0,
    has_emitted: bool = false,

    fn closeDb(self: *WatchState) void {
        if (self.db) |*db| {
            db.close();
            self.db = null;
        }
        self.last_data_version = null;
        self.cached = null;
        self.last_rendered_state = null;
    }
};

/// Runs the Waybar watcher loop using `platform` for clock, filesystem,
/// inotify/poll, and stdout I/O. Never returns on a database error; exits
/// only when `writeLine` (or `wait`) returns an error.
pub fn run(
    comptime Platform: type,
    platform: *Platform,
    db_path: [:0]const u8,
    dir_path: [:0]const u8,
) !void {
    var state: WatchState = .{};
    defer state.closeDb();

    try refresh(Platform, &state, platform, db_path, dir_path);

    while (true) {
        const timeout_ms = nextTimeoutMs(&state, platform.nowMs());
        const event = try platform.wait(timeout_ms);

        if (event) |ev| {
            const action = classifyEvent(ev);
            switch (action) {
                .ignore => continue,
                .check => try refresh(Platform, &state, platform, db_path, dir_path),
                .reopen_or_idle => {
                    state.closeDb();
                    try refresh(Platform, &state, platform, db_path, dir_path);
                },
            }
        } else {
            try refresh(Platform, &state, platform, db_path, dir_path);
        }
    }
}

const EventAction = enum {
    ignore,
    check,
    reopen_or_idle,
};

fn classifyEvent(event: FsEvent) EventAction {
    if (std.mem.eql(u8, event.name, db_filename)) {
        return switch (event.kind) {
            .deleted, .moved_from, .moved_to => .reopen_or_idle,
            .modified, .created => .check,
        };
    }

    if (std.mem.eql(u8, event.name, journal_filename)) {
        return .check;
    }

    return .ignore;
}

fn nextTimeoutMs(state: *const WatchState, now_ms: i64) ?u32 {
    if (state.db == null or state.retry_poll or !state.watching) {
        return poll_interval_ms;
    }

    const cached = state.cached orelse return poll_interval_ms;
    const current = timer_mod.stateAt(cached.snapshot.timer, now_ms);
    // Only allow an indefinite wait once the emitted display matches the current
    // state; if a deadline crossed after render or during an ignored event, wake
    // immediately to emit Time's up / Break over.
    if (state.last_rendered_state != current) {
        return 0;
    }
    return switch (current) {
        .focus_running, .rest_running => blk: {
            const rem_in_sec = @mod(now_ms, 1_000);
            break :blk @intCast(1_000 - rem_in_sec);
        },
        .idle, .focus_paused, .focus_expired, .rest_paused, .rest_expired => null,
    };
}

fn refresh(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
    db_path: [:0]const u8,
    dir_path: [:0]const u8,
) !void {
    // Without an inotify watch, unlink or atomic rename would not notify us,
    // so close and reopen by path on each fallback poll.
    if (state.db != null and !state.watching) {
        state.closeDb();
    }

    if (state.db == null) {
        const exists = platform.fileExists(db_path) catch {
            state.retry_poll = true;
            try emitError(Platform, state, platform, "cannot access database");
            return;
        };
        if (!exists) {
            state.retry_poll = false;
            try emitIdle(Platform, state, platform);
            return;
        }

        const db = platform.openStore(db_path) catch |err| {
            try handleDbError(Platform, state, platform, db_path, err);
            return;
        };
        state.db = db;
        state.last_data_version = null;
        state.cached = null;
        state.retry_poll = false;

        if (platform.watchDir(dir_path)) |_| {
            state.watching = true;
        } else |_| {
            state.watching = false;
        }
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

    state.retry_poll = false;
    try renderAndEmit(Platform, state, platform);
}

fn loadIntoCache(db: *store.Store, out: *CachedState) store.Error!void {
    out.* = .{
        .snapshot = .{ .timer = .idle, .current = null },
    };
    const loaded = try db.load(&out.title_buf);
    out.snapshot = loaded.snapshot;
    if (loaded.title_len) |len| {
        out.title_len = len;
        out.has_title = true;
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
        error.Busy, error.ReadOnlyRollback => {
            // Transient lock or hot journal: keep the last output and retry.
            state.retry_poll = true;
        },
        error.CantOpen => {
            state.closeDb();
            const exists = platform.fileExists(db_path) catch {
                state.retry_poll = true;
                try emitError(Platform, state, platform, "cannot access database");
                return;
            };
            if (!exists) {
                state.retry_poll = false;
                try emitIdle(Platform, state, platform);
            } else {
                state.retry_poll = true;
                try emitError(Platform, state, platform, "cannot open database");
            }
        },
        error.SchemaMissing => {
            // File exists before the first migration commits: stay idle and keep polling.
            state.closeDb();
            state.retry_poll = false;
            try emitIdle(Platform, state, platform);
        },
        error.SchemaTooOld => {
            state.closeDb();
            state.retry_poll = true;
            try emitError(Platform, state, platform, "open kelou to upgrade the database");
        },
        error.SchemaTooNew => {
            state.closeDb();
            state.retry_poll = true;
            try emitError(Platform, state, platform, "binary is out of date");
        },
        error.Corrupt, error.CorruptState => {
            state.closeDb();
            state.retry_poll = true;
            try emitError(Platform, state, platform, "database is damaged");
        },
        else => {
            state.closeDb();
            state.retry_poll = true;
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
    const tooltip = cached.title() orelse "";

    var line_buf: [waybar.max_line_bytes]u8 = undefined;
    // waybar.max_line_bytes is sized for the worst-case escaped bar text and tooltip.
    const line = waybar.formatLine(&line_buf, display, tooltip) catch unreachable;
    try emitIfChanged(Platform, state, platform, line);
    state.last_rendered_state = timer_state;
}

fn emitIdle(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
) !void {
    var bar_buf: [bar.max_text_len]u8 = undefined;
    const display = bar.render(&bar_buf, .idle, 0, null);
    var line_buf: [waybar.max_line_bytes]u8 = undefined;
    // waybar.max_line_bytes is sized for the worst-case escaped bar text and tooltip.
    const line = waybar.formatLine(&line_buf, display, "") catch unreachable;
    try emitIfChanged(Platform, state, platform, line);
    state.last_rendered_state = null;
}

fn emitError(
    comptime Platform: type,
    state: *WatchState,
    platform: *Platform,
    reason: []const u8,
) !void {
    var line_buf: [waybar.max_line_bytes]u8 = undefined;
    // waybar.max_line_bytes is sized for the worst-case escaped error text and tooltip.
    const line = waybar.formatError(&line_buf, reason) catch unreachable;
    try emitIfChanged(Platform, state, platform, line);
    state.last_rendered_state = null;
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

const CallbackFn = *const fn (ctx: *anyopaque) anyerror!void;

const ScriptAction = union(enum) {
    tick: i64,
    event: FsEvent,
    tick_event: struct {
        advance_ms: i64,
        event: FsEvent,
    },
    callback: CallbackFn,
    callback_event: struct {
        cb: CallbackFn,
        event: FsEvent,
    },
    stop,
};

const ScriptStep = struct {
    expect_timeout: ?ExpectTimeout = null,
    action: ScriptAction,
};

const ExpectTimeout = union(enum) {
    none,
    exact: u32,
};

const SimPlatform = struct {
    allocator: std.mem.Allocator,
    now_ms: i64,
    now_ms_sequence: ?[]const i64 = null,
    now_ms_index: usize = 0,
    busy_timeout_ms: c_int = 20,
    steps: []const ScriptStep,
    step_index: usize = 0,
    max_steps: usize = 64,
    wait_calls: usize = 0,
    open_count: usize = 0,
    watch_dir_count: usize = 0,
    fail_watch_dir: bool = false,
    callback_ctx: ?*anyopaque = null,
    fail_write_after: ?usize = null,
    lines: std.ArrayList([]u8) = .empty,

    const StopError = error{ EndOfScript, StepBudgetExceeded, UnexpectedTimeout };

    fn deinit(self: *SimPlatform) void {
        for (self.lines.items) |line| {
            self.allocator.free(line);
        }
        self.lines.deinit(self.allocator);
    }

    pub fn nowMs(self: *SimPlatform) i64 {
        if (self.now_ms_sequence) |seq| {
            const idx = @min(self.now_ms_index, seq.len - 1);
            if (self.now_ms_index < seq.len) self.now_ms_index += 1;
            return seq[idx];
        }
        return self.now_ms;
    }

    pub fn fileExists(_: *SimPlatform, path: [:0]const u8) std.Io.Dir.AccessError!bool {
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    pub fn openStore(self: *SimPlatform, db_path: [:0]const u8) store.Error!store.Store {
        self.open_count += 1;
        return store.Store.open(
            db_path,
            .read_only,
            .{ .busy_timeout_ms = self.busy_timeout_ms },
        );
    }

    pub fn watchDir(self: *SimPlatform, _: [:0]const u8) !void {
        self.watch_dir_count += 1;
        if (self.fail_watch_dir) return error.InotifyUnavailable;
    }

    pub fn wait(self: *SimPlatform, timeout_ms: ?u32) !?FsEvent {
        self.wait_calls += 1;
        if (self.wait_calls > self.max_steps) return error.StepBudgetExceeded;
        if (self.step_index >= self.steps.len) return error.EndOfScript;

        const step = self.steps[self.step_index];
        self.step_index += 1;

        if (step.expect_timeout) |expected| switch (expected) {
            .none => if (timeout_ms != null) return error.UnexpectedTimeout,
            .exact => |want| if (timeout_ms != want) return error.UnexpectedTimeout,
        };

        switch (step.action) {
            .tick => |advance_ms| {
                self.now_ms += advance_ms;
                return null;
            },
            .event => |ev| return ev,
            .tick_event => |te| {
                self.now_ms += te.advance_ms;
                return te.event;
            },
            .callback => |cb| {
                try cb(self.callback_ctx.?);
                return null;
            },
            .callback_event => |ce| {
                try ce.cb(self.callback_ctx.?);
                return ce.event;
            },
            .stop => return error.EndOfScript,
        }
    }

    pub fn writeLine(self: *SimPlatform, bytes: []const u8) !void {
        if (self.fail_write_after) |limit| {
            if (self.lines.items.len >= limit) return error.BrokenPipe;
        }
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.lines.append(self.allocator, copy);
    }
};

fn createRunningDb(db_path: [:0]const u8, title: []const u8, start_ms: i64) !void {
    var db = try store.Store.open(db_path, .create, .{});
    defer db.close();

    const task_id = try db.createTask(title);
    _ = try db.apply(.{ .switch_task = task_id }, clock.Clock.fixed(&start_ms));
    _ = try db.apply(.start_focus, clock.Clock.fixed(&start_ms));
}

test "watcher emits idle before file exists then picks up created database" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;

    const Ctx = struct {
        path: [:0]const u8,
        start_ms: i64,
        fn create(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.path, "Fix keyboard navigation", c.start_ms);
        }
    };
    var ctx: Ctx = .{ .path = db_path, .start_ms = start_ms + 2_000 };

    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .tick = 1_000 } },
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .callback = Ctx.create } },
        .{ .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 1), plat.open_count);
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Fix keyboard navigation\"," ++
            "\"tooltip\":\"Fix keyboard navigation\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[1],
    );
}

test "watcher ticks every second while running and stops ticking when paused" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Focus task", start_ms);

    const Ctx = struct {
        path: [:0]const u8,
        now_ms: i64,
        fn pause(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            var db = try store.Store.open(c.path, .read_write, .{});
            defer db.close();
            _ = try db.apply(.toggle, clock.Clock.fixed(&c.now_ms));
        }
    };
    var ctx: Ctx = .{ .path = db_path, .now_ms = start_ms + 2_000 };

    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .tick = 1_000 } },
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .tick = 1_000 } },
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .callback = Ctx.pause } },
        // While paused, wait must receive `null` (no tick timeout).
        .{ .expect_timeout = .none, .action = .{ .event = .{
            .name = "unrelated.tmp",
            .kind = .modified,
        } } },
        .{ .expect_timeout = .none, .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 4), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Focus task\",\"tooltip\":\"Focus task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"24:59 · Focus task\",\"tooltip\":\"Focus task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[1],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"24:58 · Focus task\",\"tooltip\":\"Focus task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[2],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"Paused · 24:58 · Focus task\",\"tooltip\":\"Focus task\"," ++
            "\"class\":[\"focus\",\"paused\"]}\n",
        plat.lines.items[3],
    );
}

test "journal deleted event refreshes via data_version without reopening handle" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Check journal event", start_ms);

    const Ctx = struct {
        path: [:0]const u8,
        now_ms: i64,
        fn toggleExternally(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            var db = try store.Store.open(c.path, .read_write, .{});
            defer db.close();
            _ = try db.apply(.toggle, clock.Clock.fixed(&c.now_ms));
        }
    };
    var ctx: Ctx = .{ .path = db_path, .now_ms = start_ms + 500 };

    const steps = [_]ScriptStep{
        .{ .action = .{ .callback_event = .{
            .cb = Ctx.toggleExternally,
            .event = .{ .name = journal_filename, .kind = .deleted },
        } } },
        .{ .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 1), plat.open_count);
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expect(std.mem.startsWith(
        u8,
        plat.lines.items[1],
        "{\"text\":\"Paused · 25:00 · Check journal event\",",
    ));
}

test "watcher keeps last output on Busy and recovers after 1000 ms retry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Locked task", start_ms);

    var locker = try store.Store.open(db_path, .read_write, .{ .busy_timeout_ms = 50 });
    defer locker.close();

    const Ctx = struct {
        locker: *store.Store,
        now_ms: i64,
        fn lockExclusive(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            // BEGIN EXCLUSIVE acquires an exclusive lock so read-only dataVersion
            // fails with SQLITE_BUSY (BEGIN IMMEDIATE only takes a RESERVED lock).
            try c.locker.db.exec("BEGIN EXCLUSIVE;");
        }
        fn unlockAndPause(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try c.locker.db.exec("COMMIT;");
            _ = try c.locker.apply(.toggle, clock.Clock.fixed(&c.now_ms));
        }
    };
    var ctx: Ctx = .{ .locker = &locker, .now_ms = start_ms + 1_000 };

    const steps = [_]ScriptStep{
        // Hold exclusive lock before the refresh triggers.
        .{ .action = .{ .callback = Ctx.lockExclusive } },
        // After Busy, watcher must retry in 1000 ms without emitting an error line.
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .callback = Ctx.unlockAndPause } },
        .{ .expect_timeout = .none, .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 1), plat.open_count);
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Locked task\",\"tooltip\":\"Locked task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"Paused · 24:59 · Locked task\",\"tooltip\":\"Locked task\"," ++
            "\"class\":[\"focus\",\"paused\"]}\n",
        plat.lines.items[1],
    );
}

test "watcher emits error on SchemaTooNew and recovers once version is fixed" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Recover me", start_ms);
    {
        var db = try store.Store.open(db_path, .read_write, .{});
        defer db.close();
        try db.db.exec("PRAGMA user_version = 99;");
    }

    const Ctx = struct {
        path: [:0]const u8,
        fn fixVersion(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            var raw = try @import("sqlite.zig").Db.open(c.path, .read_write);
            defer raw.close();
            try raw.exec("PRAGMA user_version = 1;");
        }
    };
    var ctx: Ctx = .{ .path = db_path };

    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .callback = Ctx.fixVersion } },
        .{ .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"Kelou: binary is out of date\"," ++
            "\"tooltip\":\"binary is out of date\"," ++
            "\"class\":[\"error\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Recover me\",\"tooltip\":\"Recover me\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[1],
    );
}

test "kelou.db deleted returns to idle polling; moved_to reopens replaced file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const alt_path = try test_support.dbPath(allocator, &tmp, "replacement.db");
    defer allocator.free(alt_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Original task", start_ms);

    const Ctx = struct {
        dir: std.Io.Dir,
        alt_path: [:0]const u8,
        start_ms: i64,
        fn deleteDb(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try c.dir.deleteFile(std.testing.io, db_filename);
        }
        fn installReplacement(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.alt_path, "Replaced task", c.start_ms);
            try c.dir.rename("replacement.db", c.dir, db_filename, std.testing.io);
        }
        fn replaceWhileOpen(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.alt_path, "Swapped task", c.start_ms);
            try c.dir.rename("replacement.db", c.dir, db_filename, std.testing.io);
        }
    };
    var ctx: Ctx = .{ .dir = tmp.dir, .alt_path = alt_path, .start_ms = start_ms };

    const steps = [_]ScriptStep{
        .{ .action = .{ .callback_event = .{
            .cb = Ctx.deleteDb,
            .event = .{ .name = db_filename, .kind = .deleted },
        } } },
        // After deletion, watcher drops back to 1000 ms polling and opens the new file.
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{
            .callback = Ctx.installReplacement,
        } },
        // Atomic rename over the live open database triggers close + immediate reopen.
        .{ .action = .{ .callback_event = .{
            .cb = Ctx.replaceWhileOpen,
            .event = .{ .name = db_filename, .kind = .moved_to },
        } } },
        .{ .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 3), plat.open_count);
    try std.testing.expectEqual(@as(usize, 4), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Original task\",\"tooltip\":\"Original task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        plat.lines.items[1],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Replaced task\",\"tooltip\":\"Replaced task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[2],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Swapped task\",\"tooltip\":\"Swapped task\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[3],
    );
}

test "writeLine failure exits watcher loop with that error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = 1_700_000_000_000,
        .steps = &.{},
        .fail_write_after = 0,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.BrokenPipe,
        run(SimPlatform, &plat, db_path, dir_path),
    );
}

test "watcher treats empty unmigrated file as idle then picks up migrated db" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const empty_file = try tmp.dir.createFile(std.testing.io, db_filename, .{});
    empty_file.close(std.testing.io);

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;

    const Ctx = struct {
        path: [:0]const u8,
        start_ms: i64,
        fn migrateAndStart(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.path, "First launch", c.start_ms);
        }
    };
    var ctx: Ctx = .{ .path = db_path, .start_ms = start_ms + 1_000 };

    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .callback = Ctx.migrateAndStart } },
        .{ .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"\",\"tooltip\":\"\",\"class\":[\"idle\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · First launch\",\"tooltip\":\"First launch\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[1],
    );
}

test "watcher emits Time's up when clock crosses deadline between render and timeout" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    const deadline_ms = start_ms + timer_mod.Durations.defaults.focus_ms;
    try createRunningDb(db_path, "Deadline race", start_ms);

    const times = [_]i64{
        deadline_ms - 500, // initial render sees focus_running
        deadline_ms + 100, // nextTimeoutMs sees focus_expired -> must return 0
        deadline_ms + 100, // second render emits Time's up
        deadline_ms + 100, // nextTimeoutMs now matches rendered state -> null
    };
    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 0 }, .action = .{ .tick = 0 } },
        .{ .expect_timeout = .none, .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .now_ms_sequence = &times,
        .steps = &steps,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"00:01 · Deadline race\",\"tooltip\":\"Deadline race\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"Time's up · Deadline race\",\"tooltip\":\"Deadline race\"," ++
            "\"class\":[\"focus\",\"expired\"]}\n",
        plat.lines.items[1],
    );
}

test "watcher emits Time's up when an ignored event arrives after deadline" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    const deadline_ms = start_ms + timer_mod.Durations.defaults.focus_ms;
    try createRunningDb(db_path, "Ignored event race", start_ms);

    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 500 }, .action = .{ .tick_event = .{
            .advance_ms = 700,
            .event = .{ .name = "unrelated.tmp", .kind = .modified },
        } } },
        .{ .expect_timeout = .{ .exact = 0 }, .action = .{ .tick = 0 } },
        .{ .expect_timeout = .none, .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = deadline_ms - 500,
        .steps = &steps,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"00:01 · Ignored event race\",\"tooltip\":\"Ignored event race\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"Time's up · Ignored event race\",\"tooltip\":\"Ignored event race\"," ++
            "\"class\":[\"focus\",\"expired\"]}\n",
        plat.lines.items[1],
    );
}

test "open watcher detects user_version upgrade on next change and emits error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Live upgrade", start_ms);

    const Ctx = struct {
        path: [:0]const u8,
        fn upgradeSchema(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            var raw = try @import("sqlite.zig").Db.open(c.path, .read_write);
            defer raw.close();
            try raw.exec("PRAGMA user_version = 2;");
        }
    };
    var ctx: Ctx = .{ .path = db_path };

    const steps = [_]ScriptStep{
        .{ .action = .{ .callback_event = .{
            .cb = Ctx.upgradeSchema,
            .event = .{ .name = journal_filename, .kind = .deleted },
        } } },
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Live upgrade\",\"tooltip\":\"Live upgrade\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"Kelou: binary is out of date\"," ++
            "\"tooltip\":\"binary is out of date\"," ++
            "\"class\":[\"error\"]}\n",
        plat.lines.items[1],
    );
}

test "inotify fallback reopens replaced database on poll" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try test_support.dbPath(allocator, &tmp, db_filename);
    defer allocator.free(db_path);
    const alt_path = try test_support.dbPath(allocator, &tmp, "replacement.db");
    defer allocator.free(alt_path);
    const dir_path = try test_support.dbPath(allocator, &tmp, ".");
    defer allocator.free(dir_path);

    const start_ms: i64 = 1_700_000_000_000;
    try createRunningDb(db_path, "Before swap", start_ms);

    const Ctx = struct {
        dir: std.Io.Dir,
        alt_path: [:0]const u8,
        start_ms: i64,
        fn replaceDb(ptr: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            try createRunningDb(c.alt_path, "After swap", c.start_ms);
            try c.dir.rename("replacement.db", c.dir, db_filename, std.testing.io);
        }
    };
    var ctx: Ctx = .{ .dir = tmp.dir, .alt_path = alt_path, .start_ms = start_ms };

    const steps = [_]ScriptStep{
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .{ .callback = Ctx.replaceDb } },
        .{ .expect_timeout = .{ .exact = 1_000 }, .action = .stop },
    };

    var plat: SimPlatform = .{
        .allocator = allocator,
        .now_ms = start_ms,
        .steps = &steps,
        .fail_watch_dir = true,
        .callback_ctx = &ctx,
    };
    defer plat.deinit();

    try std.testing.expectError(
        error.EndOfScript,
        run(SimPlatform, &plat, db_path, dir_path),
    );
    try std.testing.expectEqual(@as(usize, 2), plat.open_count);
    try std.testing.expectEqual(@as(usize, 2), plat.lines.items.len);
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · Before swap\",\"tooltip\":\"Before swap\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"25:00 · After swap\",\"tooltip\":\"After swap\"," ++
            "\"class\":[\"focus\",\"running\"]}\n",
        plat.lines.items[1],
    );
}
