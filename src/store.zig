const std = @import("std");
const clock = @import("clock.zig");
const sqlite = @import("sqlite.zig");
const task = @import("task.zig");
const test_support = @import("test_support.zig");
const timer_mod = @import("timer.zig");
const transition = @import("transition.zig");

const Durations = timer_mod.Durations;
const Phase = timer_mod.Phase;
const Snapshot = transition.Snapshot;
const TaskId = transition.TaskId;
const Timer = timer_mod.Timer;

pub const schema_version: i64 = 1;
pub const default_busy_timeout_ms: c_int = 2000;

pub const OpenMode = sqlite.OpenMode;

pub const OpenOptions = struct {
    busy_timeout_ms: c_int = default_busy_timeout_ms,
};

pub const Error = sqlite.Error || task.TitleError || error{
    SchemaMissing,
    SchemaTooOld,
    SchemaTooNew,
    CorruptState,
    TaskNotFound,
    MarkDoneNeedsSchemaUpgrade,
};

/// Value snapshot returned by `Store.load`. Stores the title length rather than
/// a slice into the caller's buffer so copying `Loaded` cannot leave a dangling
/// pointer; callers obtain the slice with `currentTitle(&title_buf)`.
pub const Loaded = struct {
    snapshot: Snapshot,
    durations: Durations,
    title_len: ?usize,

    pub fn currentTitle(self: Loaded, title_buf: *const [task.max_title_bytes]u8) ?[]const u8 {
        const len = self.title_len orelse return null;
        std.debug.assert(len <= task.max_title_bytes);
        return title_buf[0..len];
    }
};

const sql_create_tasks =
    \\CREATE TABLE tasks (
    \\    id INTEGER PRIMARY KEY,
    \\    title TEXT NOT NULL CHECK (
    \\        length(CAST(title AS BLOB)) >= 1
    \\        AND length(CAST(title AS BLOB)) <= 256
    \\    )
    \\);
;

const sql_create_state =
    \\CREATE TABLE state (
    \\    id INTEGER PRIMARY KEY CHECK (id = 1),
    \\    current_task_id INTEGER REFERENCES tasks(id),
    \\    timer_kind TEXT NOT NULL CHECK (
    \\        timer_kind IN ('idle', 'running', 'paused')
    \\    ),
    \\    timer_phase TEXT CHECK (
    \\        timer_phase IS NULL OR timer_phase IN ('focus', 'rest')
    \\    ),
    \\    deadline_ms INTEGER,
    \\    remaining_ms INTEGER,
    \\    interval_ms INTEGER CHECK (
    \\        interval_ms IS NULL
    \\        OR (interval_ms >= 60000 AND interval_ms <= 10800000)
    \\    ),
    \\    focus_minutes INTEGER NOT NULL CHECK (
    \\        focus_minutes >= 1 AND focus_minutes <= 180
    \\    ),
    \\    rest_minutes INTEGER NOT NULL CHECK (
    \\        rest_minutes >= 1 AND rest_minutes <= 180
    \\    ),
    \\    CHECK (
    \\        (
    \\            timer_kind = 'idle'
    \\            AND timer_phase IS NULL
    \\            AND deadline_ms IS NULL
    \\            AND remaining_ms IS NULL
    \\            AND interval_ms IS NULL
    \\        ) OR (
    \\            timer_kind = 'running'
    \\            AND timer_phase IS NOT NULL
    \\            AND deadline_ms IS NOT NULL
    \\            AND remaining_ms IS NULL
    \\            AND interval_ms IS NOT NULL
    \\        ) OR (
    \\            timer_kind = 'paused'
    \\            AND timer_phase IS NOT NULL
    \\            AND deadline_ms IS NULL
    \\            AND remaining_ms IS NOT NULL
    \\            AND interval_ms IS NOT NULL
    \\            AND remaining_ms >= 1
    \\            AND remaining_ms <= interval_ms
    \\        )
    \\    ),
    \\    CHECK (
    \\        timer_phase IS NULL
    \\        OR timer_phase != 'focus'
    \\        OR current_task_id IS NOT NULL
    \\    )
    \\);
;

const sql_insert_default_state =
    \\INSERT INTO state (
    \\    id, current_task_id, timer_kind, timer_phase,
    \\    deadline_ms, remaining_ms, interval_ms,
    \\    focus_minutes, rest_minutes
    \\) VALUES (1, NULL, 'idle', NULL, NULL, NULL, NULL, 25, 5);
;

const sql_load_state =
    \\SELECT
    \\    s.current_task_id,
    \\    s.timer_kind,
    \\    s.timer_phase,
    \\    s.deadline_ms,
    \\    s.remaining_ms,
    \\    s.interval_ms,
    \\    s.focus_minutes,
    \\    s.rest_minutes,
    \\    t.title
    \\FROM state s
    \\LEFT JOIN tasks t ON t.id = s.current_task_id
    \\WHERE s.id = 1;
;

const sql_update_snapshot =
    \\UPDATE state
    \\SET
    \\    current_task_id = ?1,
    \\    timer_kind = ?2,
    \\    timer_phase = ?3,
    \\    deadline_ms = ?4,
    \\    remaining_ms = ?5,
    \\    interval_ms = ?6
    \\WHERE id = 1;
;

const sql_insert_task = "INSERT INTO tasks (title) VALUES (?1) RETURNING id;";
const sql_rename_task = "UPDATE tasks SET title = ?1 WHERE id = ?2 RETURNING id;";
const sql_delete_task = "DELETE FROM tasks WHERE id = ?1;";
const sql_update_durations =
    "UPDATE state SET focus_minutes = ?1, rest_minutes = ?2 WHERE id = 1;";

pub const Store = struct {
    db: sqlite.Db,

    pub fn open(path: [:0]const u8, mode: OpenMode, options: OpenOptions) Error!Store {
        var db = try sqlite.Db.open(path, mode);
        errdefer db.close();

        try db.setBusyTimeout(options.busy_timeout_ms);
        try db.exec("PRAGMA foreign_keys = ON;");

        switch (mode) {
            .create => {
                // Rollback journal lets read-only readers open without WAL -shm files.
                try db.exec("PRAGMA journal_mode = DELETE;");
                try migrate(&db);
            },
            .read_write, .read_only => {
                try checkSchemaVersion(&db);
            },
        }

        return .{ .db = db };
    }

    pub fn close(self: *Store) void {
        self.db.close();
        self.* = undefined;
    }

    /// Reads and validates the current snapshot, duration preferences, and Current
    /// task title. Copies the title into `title_buf` before finalizing the query.
    pub fn load(self: *Store, title_buf: *[task.max_title_bytes]u8) Error!Loaded {
        try checkSchemaVersion(&self.db);

        var stmt = try self.db.prepare(sql_load_state);
        defer stmt.finalize();

        if (try stmt.step() != .row) return error.CorruptState;

        const current: ?TaskId = if (stmt.columnIsNull(0))
            null
        else
            @fromBackingInt(@intCast(stmt.columnInt64(0)));

        const kind_str = stmt.columnText(1) orelse return error.CorruptState;
        const phase_str = stmt.columnText(2);
        const deadline_ms: ?i64 = if (stmt.columnIsNull(3)) null else stmt.columnInt64(3);
        const remaining_ms: ?i64 = if (stmt.columnIsNull(4)) null else stmt.columnInt64(4);
        const interval_ms: ?i64 = if (stmt.columnIsNull(5)) null else stmt.columnInt64(5);

        const focus_raw = stmt.columnInt64(6);
        const rest_raw = stmt.columnInt64(7);
        const durations = try parseDurations(focus_raw, rest_raw);

        const timer = try parseTimer(
            kind_str,
            phase_str,
            deadline_ms,
            remaining_ms,
            interval_ms,
            current,
        );

        const title_len: ?usize = if (current != null) blk: {
            const raw_title = stmt.columnText(8) orelse return error.CorruptState;
            const valid_title = task.validateTitle(raw_title) catch return error.CorruptState;
            if (valid_title.len != raw_title.len) return error.CorruptState;
            @memcpy(title_buf[0..raw_title.len], raw_title);
            break :blk raw_title.len;
        } else null;

        return .{
            .snapshot = .{
                .timer = timer,
                .current = current,
            },
            .durations = durations,
            .title_len = title_len,
        };
    }

    /// Runs a state transition inside one BEGIN IMMEDIATE transaction, deciding
    /// from fresh database state and a clock read taken after acquiring the lock.
    pub fn apply(
        self: *Store,
        action: transition.Action,
        time_source: clock.Clock,
    ) Error!transition.Outcome {
        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        var title_buf: [task.max_title_bytes]u8 = undefined;
        const loaded = try self.load(&title_buf);

        const now_ms = time_source.nowMs();
        const outcome = transition.decide(
            loaded.snapshot,
            loaded.durations,
            action,
            now_ms,
        );

        switch (outcome) {
            .no_op, .refused => return outcome,
            .changed => |change| {
                // Schema version 1 has no completion timestamp column yet, so
                // mark_done cannot be stored until a later migration adds it.
                const delete_id: ?TaskId = if (change.task_effect) |effect| switch (effect) {
                    .mark_done => return error.MarkDoneNeedsSchemaUpgrade,
                    .delete => |id| id,
                } else null;

                // Update state first so clearing current_task_id satisfies the FK
                // before deleting the referenced task row.
                try writeSnapshot(&self.db, change.snapshot);

                if (delete_id) |id| {
                    try deleteTaskRow(&self.db, id);
                }

                try tx.commit();
                return outcome;
            },
        }
    }

    /// Validates `raw_title`, inserts the task and selects it as Current inside
    /// one BEGIN IMMEDIATE transaction. If `switch_task` is refused, the deferred
    /// rollback undoes the insert so no orphan task is left behind.
    pub fn createCurrentTask(
        self: *Store,
        raw_title: []const u8,
        time_source: clock.Clock,
    ) Error!transition.Outcome {
        const title = try task.validateTitle(raw_title);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        const task_id = try insertTaskRow(&self.db, title);

        var title_buf: [task.max_title_bytes]u8 = undefined;
        const loaded = try self.load(&title_buf);

        const now_ms = time_source.nowMs();
        const outcome = transition.decide(
            loaded.snapshot,
            loaded.durations,
            .{ .switch_task = task_id },
            now_ms,
        );

        switch (outcome) {
            .no_op, .refused => return outcome,
            .changed => |change| {
                try writeSnapshot(&self.db, change.snapshot);
                try tx.commit();
                return outcome;
            },
        }
    }

    pub fn createTask(self: *Store, raw_title: []const u8) Error!TaskId {
        const title = try task.validateTitle(raw_title);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        const task_id = try insertTaskRow(&self.db, title);
        try tx.commit();
        return task_id;
    }

    pub fn renameTask(self: *Store, task_id: TaskId, raw_title: []const u8) Error!void {
        const title = try task.validateTitle(raw_title);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        {
            var stmt = try self.db.prepare(sql_rename_task);
            defer stmt.finalize();

            try stmt.bindText(1, title);
            try stmt.bindInt64(2, @backingInt(task_id));
            switch (try stmt.step()) {
                .row => {},
                .done => return error.TaskNotFound,
            }
        }

        try tx.commit();
    }

    pub fn setDurations(self: *Store, durations: Durations) Error!void {
        timer_mod.assertValidInterval(durations.focus_ms);
        timer_mod.assertValidInterval(durations.rest_ms);

        const focus_minutes = @divExact(durations.focus_ms, timer_mod.ms_per_minute);
        const rest_minutes = @divExact(durations.rest_ms, timer_mod.ms_per_minute);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        {
            var stmt = try self.db.prepare(sql_update_durations);
            defer stmt.finalize();

            try stmt.bindInt64(1, focus_minutes);
            try stmt.bindInt64(2, rest_minutes);
            if (try stmt.step() != .done) return error.SqliteFailed;
        }

        try tx.commit();
    }

    pub fn dataVersion(self: *Store) Error!i64 {
        var stmt = try self.db.prepare("PRAGMA data_version;");
        defer stmt.finalize();

        if (try stmt.step() != .row) return error.SqliteFailed;
        return stmt.columnInt64(0);
    }
};

const Transaction = struct {
    db: *sqlite.Db,
    committed: bool = false,

    fn begin(db: *sqlite.Db) sqlite.Error!Transaction {
        try db.exec("BEGIN IMMEDIATE;");
        return .{ .db = db };
    }

    fn commit(self: *Transaction) sqlite.Error!void {
        try self.db.exec("COMMIT;");
        self.committed = true;
    }

    fn rollbackUnlessCommitted(self: *Transaction) void {
        if (!self.committed) {
            self.db.exec("ROLLBACK;") catch {};
        }
    }
};

fn readUserVersion(db: *sqlite.Db) sqlite.Error!i64 {
    var stmt = try db.prepare("PRAGMA user_version;");
    defer stmt.finalize();

    if (try stmt.step() != .row) return error.SqliteFailed;
    return stmt.columnInt64(0);
}

fn checkSchemaVersion(db: *sqlite.Db) Error!void {
    const version = try readUserVersion(db);
    if (version == 0) return error.SchemaMissing;
    if (version < schema_version) return error.SchemaTooOld;
    if (version > schema_version) return error.SchemaTooNew;
}

fn migrate(db: *sqlite.Db) Error!void {
    var tx = try Transaction.begin(db);
    defer tx.rollbackUnlessCommitted();

    var version = try readUserVersion(db);
    if (version > schema_version) return error.SchemaTooNew;

    if (version < 1) {
        try db.exec(sql_create_tasks);
        try db.exec(sql_create_state);
        try db.exec(sql_insert_default_state);
        try db.exec("PRAGMA user_version = 1;");
        version = 1;
    }

    std.debug.assert(version == schema_version);
    try tx.commit();
}

fn parseDurations(focus_raw: i64, rest_raw: i64) Error!Durations {
    const focus = std.math.cast(u16, focus_raw) orelse return error.CorruptState;
    const rest = std.math.cast(u16, rest_raw) orelse return error.CorruptState;
    return Durations.initMinutes(focus, rest) catch error.CorruptState;
}

fn parsePhase(phase_str: ?[]const u8) Error!Phase {
    const value = phase_str orelse return error.CorruptState;
    if (std.mem.eql(u8, value, "focus")) return .focus;
    if (std.mem.eql(u8, value, "rest")) return .rest;
    return error.CorruptState;
}

fn isValidInterval(interval_ms: i64) bool {
    return interval_ms >= timer_mod.min_duration_ms and
        interval_ms <= timer_mod.max_duration_ms;
}

fn parseTimer(
    kind_str: []const u8,
    phase_str: ?[]const u8,
    deadline_ms: ?i64,
    remaining_ms: ?i64,
    interval_ms: ?i64,
    current: ?TaskId,
) Error!Timer {
    if (std.mem.eql(u8, kind_str, "idle")) {
        if (phase_str != null or
            deadline_ms != null or
            remaining_ms != null or
            interval_ms != null)
        {
            return error.CorruptState;
        }
        return .idle;
    }

    if (std.mem.eql(u8, kind_str, "running")) {
        const phase = try parsePhase(phase_str);
        const deadline = deadline_ms orelse return error.CorruptState;
        const interval = interval_ms orelse return error.CorruptState;
        if (remaining_ms != null) return error.CorruptState;
        if (!isValidInterval(interval)) return error.CorruptState;
        if (phase == .focus and current == null) return error.CorruptState;

        return .{ .running = .{
            .phase = phase,
            .deadline_ms = deadline,
            .interval_ms = interval,
        } };
    }

    if (std.mem.eql(u8, kind_str, "paused")) {
        const phase = try parsePhase(phase_str);
        const remaining = remaining_ms orelse return error.CorruptState;
        const interval = interval_ms orelse return error.CorruptState;
        if (deadline_ms != null) return error.CorruptState;
        if (!isValidInterval(interval)) return error.CorruptState;
        if (remaining < 1 or remaining > interval) return error.CorruptState;
        if (phase == .focus and current == null) return error.CorruptState;

        return .{ .paused = .{
            .phase = phase,
            .remaining_ms = remaining,
            .interval_ms = interval,
        } };
    }

    return error.CorruptState;
}

fn phaseToSql(phase: Phase) []const u8 {
    return switch (phase) {
        .focus => "focus",
        .rest => "rest",
    };
}

fn writeSnapshot(db: *sqlite.Db, snapshot: Snapshot) sqlite.Error!void {
    var stmt = try db.prepare(sql_update_snapshot);
    defer stmt.finalize();

    if (snapshot.current) |task_id| {
        try stmt.bindInt64(1, @backingInt(task_id));
    } else {
        try stmt.bindNull(1);
    }

    switch (snapshot.timer) {
        .idle => {
            try stmt.bindText(2, "idle");
            try stmt.bindNull(3);
            try stmt.bindNull(4);
            try stmt.bindNull(5);
            try stmt.bindNull(6);
        },
        .running => |running| {
            try stmt.bindText(2, "running");
            try stmt.bindText(3, phaseToSql(running.phase));
            try stmt.bindInt64(4, running.deadline_ms);
            try stmt.bindNull(5);
            try stmt.bindInt64(6, running.interval_ms);
        },
        .paused => |paused| {
            try stmt.bindText(2, "paused");
            try stmt.bindText(3, phaseToSql(paused.phase));
            try stmt.bindNull(4);
            try stmt.bindInt64(5, paused.remaining_ms);
            try stmt.bindInt64(6, paused.interval_ms);
        },
    }

    if (try stmt.step() != .done) return error.SqliteFailed;
}

fn insertTaskRow(db: *sqlite.Db, title: []const u8) sqlite.Error!TaskId {
    var stmt = try db.prepare(sql_insert_task);
    defer stmt.finalize();

    try stmt.bindText(1, title);
    if (try stmt.step() != .row) return error.SqliteFailed;
    return @fromBackingInt(@intCast(stmt.columnInt64(0)));
}

fn deleteTaskRow(db: *sqlite.Db, task_id: TaskId) sqlite.Error!void {
    var stmt = try db.prepare(sql_delete_task);
    defer stmt.finalize();

    try stmt.bindInt64(1, @backingInt(task_id));
    if (try stmt.step() != .done) return error.SqliteFailed;
}

test "missing path returns CantOpen and creates no file; create initializes schema 1" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    try std.testing.expectError(error.CantOpen, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.CantOpen, Store.open(path, .read_write, .{}));
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));

    var store = try Store.open(path, .create, .{});
    defer store.close();

    try std.testing.expectEqual(schema_version, try readUserVersion(&store.db));
    try std.testing.expectEqual(@as(usize, 1), try test_support.countDirEntries(tmp.dir));

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try store.load(&title_buf);
    try std.testing.expectEqual(Timer.idle, loaded.snapshot.timer);
    try std.testing.expectEqual(@as(?TaskId, null), loaded.snapshot.current);
    try std.testing.expectEqual(Durations.defaults, loaded.durations);
    try std.testing.expectEqual(@as(?[]const u8, null), loaded.currentTitle(&title_buf));
}

test "round trip createTask, switch_task, start_focus, delete_task, and mark_done" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_000_000;
    const after_1s = now_ms + 1_000;
    const after_2s = now_ms + 2_000;

    var writer = try Store.open(path, .create, .{});
    defer writer.close();

    const task_id = try writer.createTask("  Fix keyboard navigation  ");
    _ = try writer.apply(.{ .switch_task = task_id }, clock.Clock.fixed(&now_ms));
    _ = try writer.apply(.start_focus, clock.Clock.fixed(&now_ms));

    // Second read-only connection sees the committed snapshot, durations, and title.
    var reader = try Store.open(path, .read_only, .{});
    defer reader.close();

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try reader.load(&title_buf);
    try std.testing.expectEqual(@as(?TaskId, task_id), loaded.snapshot.current);
    try std.testing.expectEqual(Durations.defaults, loaded.durations);
    try std.testing.expectEqualStrings(
        "Fix keyboard navigation",
        loaded.currentTitle(&title_buf).?,
    );
    try std.testing.expectEqualDeep(
        Timer{ .running = .{
            .phase = .focus,
            .deadline_ms = now_ms + Durations.defaults.focus_ms,
            .interval_ms = Durations.defaults.focus_ms,
        } },
        loaded.snapshot.timer,
    );

    // mark_done returns MarkDoneNeedsSchemaUpgrade without mutating state.
    try std.testing.expectError(
        error.MarkDoneNeedsSchemaUpgrade,
        writer.apply(.{ .mark_done = task_id }, clock.Clock.fixed(&after_1s)),
    );
    const after_mark = try reader.load(&title_buf);
    try std.testing.expectEqual(@as(?TaskId, task_id), after_mark.snapshot.current);

    // Stop focus, then delete the Current task.
    _ = try writer.apply(.stop, clock.Clock.fixed(&after_2s));
    _ = try writer.apply(.{ .delete_task = task_id }, clock.Clock.fixed(&after_2s));

    const after_delete = try reader.load(&title_buf);
    try std.testing.expectEqual(Timer.idle, after_delete.snapshot.timer);
    try std.testing.expectEqual(@as(?TaskId, null), after_delete.snapshot.current);
    try std.testing.expectEqual(@as(?[]const u8, null), after_delete.currentTitle(&title_buf));
}

test "pause, resume, and refused actions preserve data_version on refusal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const start_ms: i64 = 1_700_000_000_000;

    var writer = try Store.open(path, .create, .{});
    defer writer.close();

    var observer = try Store.open(path, .read_only, .{});
    defer observer.close();

    const task_id = try writer.createTask("Write storage tests");
    _ = try writer.apply(.{ .switch_task = task_id }, clock.Clock.fixed(&start_ms));
    _ = try writer.apply(.start_focus, clock.Clock.fixed(&start_ms));

    const pause_ms = start_ms + 60_000;
    const paused = try writer.apply(.toggle, clock.Clock.fixed(&pause_ms));
    try std.testing.expectEqual(
        Durations.defaults.focus_ms - 60_000,
        paused.changed.snapshot.timer.paused.remaining_ms,
    );

    const resume_ms = pause_ms + 120_000;
    const resumed = try writer.apply(.toggle, clock.Clock.fixed(&resume_ms));
    try std.testing.expectEqual(
        resume_ms + Durations.defaults.focus_ms - 60_000,
        resumed.changed.snapshot.timer.running.deadline_ms,
    );

    // Sync observer's data_version before issuing a refused action.
    const version_before = try observer.dataVersion();
    const after_resume_ms = resume_ms + 1_000;
    const refused = try writer.apply(.start_break, clock.Clock.fixed(&after_resume_ms));
    try std.testing.expectEqual(transition.Outcome{ .refused = .stop_focus_first }, refused);
    try std.testing.expectEqual(version_before, try observer.dataVersion());
}

test "concurrent BEGIN IMMEDIATE returns Busy until lock holder commits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_000_000;

    var conn_a = try Store.open(path, .create, .{ .busy_timeout_ms = 50 });
    defer conn_a.close();

    var conn_b = try Store.open(path, .read_write, .{ .busy_timeout_ms = 20 });
    defer conn_b.close();

    try conn_a.db.exec("BEGIN IMMEDIATE;");
    try std.testing.expectError(
        error.Busy,
        conn_b.apply(.start_break, clock.Clock.fixed(&now_ms)),
    );

    try conn_a.db.exec("COMMIT;");
    const outcome = try conn_b.apply(.start_break, clock.Clock.fixed(&now_ms));
    try std.testing.expectEqual(
        timer_mod.State.rest_running,
        timer_mod.stateAt(outcome.changed.snapshot.timer, now_ms),
    );
}

test "schema version checks reject newer and empty databases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const future_path = try test_support.dbPath(std.testing.allocator, &tmp, "future.db");
    defer std.testing.allocator.free(future_path);

    {
        var store = try Store.open(future_path, .create, .{});
        defer store.close();
        try store.db.exec("PRAGMA user_version = 99;");
    }

    try std.testing.expectError(
        error.SchemaTooNew,
        Store.open(future_path, .read_only, .{}),
    );
    try std.testing.expectError(
        error.SchemaTooNew,
        Store.open(future_path, .read_write, .{}),
    );

    const empty_path = try test_support.dbPath(std.testing.allocator, &tmp, "empty.db");
    defer std.testing.allocator.free(empty_path);

    const empty_file = try tmp.dir.createFile(std.testing.io, "empty.db", .{});
    empty_file.close(std.testing.io);

    try std.testing.expectError(
        error.SchemaMissing,
        Store.open(empty_path, .read_only, .{}),
    );
    try std.testing.expectError(
        error.SchemaMissing,
        Store.open(empty_path, .read_write, .{}),
    );
}

test "load refuses a database upgraded to a newer schema while already open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "upgrade.db");
    defer std.testing.allocator.free(path);

    var writer = try Store.open(path, .create, .{});
    defer writer.close();

    var reader = try Store.open(path, .read_only, .{});
    defer reader.close();

    var title_buf: [task.max_title_bytes]u8 = undefined;
    _ = try reader.load(&title_buf);

    try writer.db.exec("PRAGMA user_version = 2;");
    try std.testing.expectError(error.SchemaTooNew, reader.load(&title_buf));
}

test "load rejects corrupt state rows written with check constraints disabled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "corrupt.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(path, .create, .{});
    defer store.close();

    const task_id = try store.createTask("Check disk validation");
    try store.db.exec("PRAGMA ignore_check_constraints = ON;");

    var title_buf: [task.max_title_bytes]u8 = undefined;

    // Case 1: paused timer with remaining_ms = 0.
    {
        var stmt = try store.db.prepare(sql_update_snapshot);
        defer stmt.finalize();
        try stmt.bindInt64(1, @backingInt(task_id));
        try stmt.bindText(2, "paused");
        try stmt.bindText(3, "focus");
        try stmt.bindNull(4);
        try stmt.bindInt64(5, 0);
        try stmt.bindInt64(6, Durations.defaults.focus_ms);
        try std.testing.expectEqual(sqlite.StepResult.done, try stmt.step());
    }
    try std.testing.expectError(error.CorruptState, store.load(&title_buf));

    // Case 2: focus timer with no Current task.
    {
        var stmt = try store.db.prepare(sql_update_snapshot);
        defer stmt.finalize();
        try stmt.bindNull(1);
        try stmt.bindText(2, "running");
        try stmt.bindText(3, "focus");
        try stmt.bindInt64(4, 1_700_000_060_000);
        try stmt.bindNull(5);
        try stmt.bindInt64(6, Durations.defaults.focus_ms);
        try std.testing.expectEqual(sqlite.StepResult.done, try stmt.step());
    }
    try std.testing.expectError(error.CorruptState, store.load(&title_buf));
}

test "dataVersion changes for connection A after connection B commits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "watch.db");
    defer std.testing.allocator.free(path);

    var conn_a = try Store.open(path, .create, .{});
    defer conn_a.close();

    var conn_b = try Store.open(path, .read_write, .{});
    defer conn_b.close();

    const version_before = try conn_a.dataVersion();
    const updated = try Durations.initMinutes(50, 10);
    try conn_b.setDurations(updated);

    const version_after = try conn_a.dataVersion();
    try std.testing.expect(version_after != version_before);

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try conn_a.load(&title_buf);
    try std.testing.expectEqual(updated, loaded.durations);
}

test "read_only connection rejects writes with ReadOnly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "ro.db");
    defer std.testing.allocator.free(path);

    {
        var creator = try Store.open(path, .create, .{});
        defer creator.close();
    }

    var ro = try Store.open(path, .read_only, .{});
    defer ro.close();

    const next_durations = try Durations.initMinutes(30, 10);
    try std.testing.expectError(error.ReadOnly, ro.setDurations(next_durations));
}

test "renameTask updates title, rejects invalid titles, and reports TaskNotFound" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "rename.db");
    defer std.testing.allocator.free(path);

    const start_ms: i64 = 1_700_000_000_000;

    var store = try Store.open(path, .create, .{});
    defer store.close();

    const task_id = try store.createTask("Original title");
    _ = try store.apply(.{ .switch_task = task_id }, clock.Clock.fixed(&start_ms));

    try store.renameTask(task_id, "  Renamed title  ");

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const renamed = try store.load(&title_buf);
    try std.testing.expectEqualStrings("Renamed title", renamed.currentTitle(&title_buf).?);

    try std.testing.expectError(error.Empty, store.renameTask(task_id, "   "));
    try std.testing.expectError(error.ControlChar, store.renameTask(task_id, "bad\ntitle"));

    const after_invalid = try store.load(&title_buf);
    try std.testing.expectEqualStrings("Renamed title", after_invalid.currentTitle(&title_buf).?);

    // Missing and deleted task ids must return TaskNotFound.
    const missing_id: TaskId = @fromBackingInt(@intCast(999));
    try std.testing.expectError(error.TaskNotFound, store.renameTask(missing_id, "Ghost"));

    _ = try store.apply(.{ .delete_task = task_id }, clock.Clock.fixed(&start_ms));
    try std.testing.expectError(error.TaskNotFound, store.renameTask(task_id, "After delete"));
}

test "apply reads clock after acquiring BEGIN IMMEDIATE write lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "clock.db");
    defer std.testing.allocator.free(path);

    const start_ms: i64 = 1_700_000_000_000;

    var writer = try Store.open(path, .create, .{});
    defer writer.close();

    var probe_conn = try Store.open(path, .read_write, .{ .busy_timeout_ms = 0 });
    defer probe_conn.close();

    _ = try writer.createCurrentTask("Check lock clock", clock.Clock.fixed(&start_ms));
    const started = try writer.apply(.start_focus, clock.Clock.fixed(&start_ms));
    const deadline_ms = started.changed.snapshot.timer.running.deadline_ms;

    const Probe = struct {
        other: *sqlite.Db,
        saw_busy: *bool,
        ts_ms: i64,

        fn nowMs(ctx: *const anyopaque) i64 {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            const res = self.other.exec("BEGIN IMMEDIATE;");
            if (res) |_| {
                self.other.exec("ROLLBACK;") catch {};
            } else |err| {
                if (err == error.Busy) self.saw_busy.* = true;
            }
            return self.ts_ms;
        }
    };

    var saw_busy = false;
    const probe: Probe = .{
        .other = &probe_conn.db,
        .saw_busy = &saw_busy,
        .ts_ms = deadline_ms + 1_000,
    };
    const probe_clock: clock.Clock = .{
        .ctx = &probe,
        .now_ms_fn = Probe.nowMs,
    };

    const outcome = try writer.apply(.toggle, probe_clock);
    try std.testing.expect(saw_busy);
    try std.testing.expectEqual(transition.Outcome.no_op, outcome);

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const after = try writer.load(&title_buf);
    try std.testing.expect(after.snapshot.timer == .running);
}

fn countTasks(db: *sqlite.Db) !i64 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM tasks;");
    defer stmt.finalize();
    if (try stmt.step() != .row) return error.SqliteFailed;
    return stmt.columnInt64(0);
}

test "createCurrentTask inserts and selects atomically, inserting nothing when refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "atomic.db");
    defer std.testing.allocator.free(path);

    const start_ms: i64 = 1_700_000_000_000;

    var store = try Store.open(path, .create, .{});
    defer store.close();

    const created = try store.createCurrentTask("  First task  ", clock.Clock.fixed(&start_ms));
    const first_id = created.changed.snapshot.current.?;
    try std.testing.expectEqual(@as(i64, 1), try countTasks(&store.db));

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try store.load(&title_buf);
    try std.testing.expectEqual(@as(?TaskId, first_id), loaded.snapshot.current);
    try std.testing.expectEqualStrings("First task", loaded.currentTitle(&title_buf).?);

    // Start focus, then verify createCurrentTask is refused and leaves task count unchanged.
    _ = try store.apply(.start_focus, clock.Clock.fixed(&start_ms));
    const refused = try store.createCurrentTask("Blocked task", clock.Clock.fixed(&start_ms));
    try std.testing.expectEqual(transition.Outcome{ .refused = .stop_focus_first }, refused);
    try std.testing.expectEqual(@as(i64, 1), try countTasks(&store.db));

    // Invalid titles fail before touching the tasks table.
    try std.testing.expectError(
        error.Empty,
        store.createCurrentTask("   ", clock.Clock.fixed(&start_ms)),
    );
    try std.testing.expectEqual(@as(i64, 1), try countTasks(&store.db));
}
