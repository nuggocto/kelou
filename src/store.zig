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

test "missing path creates nothing; create initializes schema 1" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    try std.testing.expectError(error.CantOpen, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.CantOpen, Store.open(path, .read_write, .{}));
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));

    var s = try Store.open(path, .create, .{});
    defer s.close();
    try std.testing.expectEqual(schema_version, try readUserVersion(&s.db));

    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try s.load(&buf);
    try std.testing.expectEqual(Timer.idle, loaded.snapshot.timer);
    try std.testing.expectEqual(@as(?TaskId, null), loaded.snapshot.current);
    try std.testing.expectEqual(Durations.defaults, loaded.durations);
    try std.testing.expectEqual(@as(?[]const u8, null), loaded.currentTitle(&buf));
}

test "round trip through second connection, dataVersion, read_only, and delete" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 60_000;
    const t2 = t1 + 120_000;
    var w = try Store.open(path, .create, .{});
    defer w.close();
    var r = try Store.open(path, .read_only, .{});
    defer r.close();

    const v0 = try r.dataVersion();
    const tid = try w.createTask("  Fix nav  ");
    _ = try w.apply(.{ .switch_task = tid }, clock.Clock.fixed(&t0));
    _ = try w.apply(.start_focus, clock.Clock.fixed(&t0));
    try std.testing.expect(try r.dataVersion() != v0);

    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try r.load(&buf);
    try std.testing.expectEqualStrings("Fix nav", loaded.currentTitle(&buf).?);
    try std.testing.expectEqual(
        t0 + Durations.defaults.focus_ms,
        loaded.snapshot.timer.running.deadline_ms,
    );

    // Pause, resume, refusal preserves data_version, and read_only rejects writes.
    _ = try w.apply(.toggle, clock.Clock.fixed(&t1));
    _ = try w.apply(.toggle, clock.Clock.fixed(&t2));
    const v1 = try r.dataVersion();
    try std.testing.expectEqual(
        transition.Outcome{ .refused = .stop_focus_first },
        try w.apply(.start_break, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectEqual(v1, try r.dataVersion());
    try std.testing.expectError(
        error.MarkDoneNeedsSchemaUpgrade,
        w.apply(.{ .mark_done = tid }, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(
        error.ReadOnly,
        r.setDurations(try Durations.initMinutes(30, 10)),
    );

    _ = try w.apply(.stop, clock.Clock.fixed(&t2));
    _ = try w.apply(.{ .delete_task = tid }, clock.Clock.fixed(&t2));
    try std.testing.expectEqual(@as(?TaskId, null), (try r.load(&buf)).snapshot.current);
}

test "busy lock and clock read after acquiring BEGIN IMMEDIATE write lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "busy.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    var a = try Store.open(path, .create, .{ .busy_timeout_ms = 50 });
    defer a.close();
    var b = try Store.open(path, .read_write, .{ .busy_timeout_ms = 0 });
    defer b.close();

    try a.db.exec("BEGIN IMMEDIATE;");
    try std.testing.expectError(error.Busy, b.apply(.start_break, clock.Clock.fixed(&t0)));
    try a.db.exec("COMMIT;");

    _ = try a.createCurrentTask("Lock clock", clock.Clock.fixed(&t0));
    const started = try a.apply(.start_focus, clock.Clock.fixed(&t0));
    const deadline = started.changed.snapshot.timer.running.deadline_ms;

    const Probe = struct {
        other: *sqlite.Db,
        saw_busy: *bool,
        ts: i64,
        fn nowMs(ctx: *const anyopaque) i64 {
            const p: *const @This() = @ptrCast(@alignCast(ctx));
            if (p.other.exec("BEGIN IMMEDIATE;")) |_| {
                p.other.exec("ROLLBACK;") catch {};
            } else |err| if (err == error.Busy) {
                p.saw_busy.* = true;
            }
            return p.ts;
        }
    };
    var saw_busy = false;
    const probe: Probe = .{ .other = &b.db, .saw_busy = &saw_busy, .ts = deadline + 1_000 };
    const outcome = try a.apply(.toggle, .{ .ctx = &probe, .now_ms_fn = Probe.nowMs });
    try std.testing.expect(saw_busy);
    try std.testing.expectEqual(transition.Outcome.no_op, outcome);
}

test "schema missing, older, and newer rejected on open and already-open load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const empty_path = try test_support.dbPath(std.testing.allocator, &tmp, "empty.db");
    defer std.testing.allocator.free(empty_path);
    (try tmp.dir.createFile(std.testing.io, "empty.db", .{})).close(std.testing.io);
    try std.testing.expectError(error.SchemaMissing, Store.open(empty_path, .read_only, .{}));

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "ver.db");
    defer std.testing.allocator.free(path);
    var w = try Store.open(path, .create, .{});
    defer w.close();
    var r = try Store.open(path, .read_only, .{});
    defer r.close();

    var buf: [task.max_title_bytes]u8 = undefined;
    try w.db.exec("PRAGMA user_version = -1;");
    try std.testing.expectError(error.SchemaTooOld, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.SchemaTooOld, r.load(&buf));

    try w.db.exec("PRAGMA user_version = 2;");
    try std.testing.expectError(error.SchemaTooNew, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.SchemaTooNew, r.load(&buf));
}

test "load rejects corrupt state rows written with check constraints disabled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "corrupt.db");
    defer std.testing.allocator.free(path);

    var s = try Store.open(path, .create, .{});
    defer s.close();
    const tid = try s.createTask("Check");
    try s.db.exec("PRAGMA ignore_check_constraints = ON;");

    var buf: [task.max_title_bytes]u8 = undefined;
    try s.db.exec(
        "UPDATE state SET current_task_id=1,timer_kind='paused',timer_phase='focus'," ++
            "deadline_ms=NULL,remaining_ms=0,interval_ms=60000 WHERE id=1;",
    );
    _ = tid;
    try std.testing.expectError(error.CorruptState, s.load(&buf));

    try s.db.exec(
        "UPDATE state SET current_task_id=NULL,timer_kind='running',timer_phase='focus'," ++
            "deadline_ms=1700000060000,remaining_ms=NULL,interval_ms=60000 WHERE id=1;",
    );
    try std.testing.expectError(error.CorruptState, s.load(&buf));
}

test "createCurrentTask rolls back on refusal and renameTask checks missing id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "atomic.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    var s = try Store.open(path, .create, .{});
    defer s.close();

    const created = try s.createCurrentTask("  First  ", clock.Clock.fixed(&t0));
    const tid = created.changed.snapshot.current.?;
    try s.renameTask(tid, "  Renamed  ");
    var buf: [task.max_title_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Renamed", (try s.load(&buf)).currentTitle(&buf).?);

    _ = try s.apply(.start_focus, clock.Clock.fixed(&t0));
    try std.testing.expectEqual(
        transition.Outcome{ .refused = .stop_focus_first },
        try s.createCurrentTask("Blocked", clock.Clock.fixed(&t0)),
    );
    var stmt = try s.db.prepare("SELECT COUNT(*) FROM tasks;");
    defer stmt.finalize();
    try std.testing.expectEqual(sqlite.StepResult.row, try stmt.step());
    try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));

    try std.testing.expectError(error.TaskNotFound, s.renameTask(@fromBackingInt(999), "Ghost"));
    try std.testing.expectError(error.Empty, s.renameTask(tid, "   "));
}
