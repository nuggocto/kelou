//! SQLite reads and writes for Kelou. State changes take the write lock before reading the snapshot or clock.

const std = @import("std");

const task = @import("../core/task.zig");
const timer_mod = @import("../core/timer.zig");
const transition = @import("../core/transition.zig");
const clock = @import("../platform/clock.zig");

const sqlite = @import("sqlite.zig");

const Durations = timer_mod.Durations;
const Phase = timer_mod.Phase;
const Snapshot = transition.Snapshot;
const TaskId = transition.TaskId;
const Timer = timer_mod.Timer;

pub const schema_version: i64 = 3;
pub const default_busy_timeout_ms: c_int = 2000;

pub const OpenMode = sqlite.OpenMode;

pub const NoteId = enum(i64) {
    _,
};

pub const OpenOptions = struct {
    busy_timeout_ms: c_int = default_busy_timeout_ms,
    /// Required for `OpenMode.create` so schema migrations stamp existing rows
    /// with a deterministic or real wall-clock timestamp.
    clock: ?clock.Clock = null,
};

pub const Error = sqlite.Error || task.TextError || timer_mod.Durations.Error || error{
    SchemaMissing,
    SchemaTooOld,
    SchemaTooNew,
    CorruptState,
    TaskNotFound,
    TaskChanged,
    TaskCompleted,
    DuplicateTitle,
    NoteChanged,
    SettingsChanged,
};

/// Value snapshot returned by `Store.load`. Stores the title length rather than
/// a slice into the caller's buffer so copying `Loaded` cannot leave a dangling
/// pointer; callers obtain the slice with `currentTitle(&title_buf)`.
pub const Loaded = struct {
    snapshot: Snapshot,
    durations: Durations,
    title_len: ?usize,
    current_created_at_ms: ?i64 = null,
    motion_enabled: bool = true,
    southern_seasons: bool = false,

    pub fn currentTitle(self: Loaded, title_buf: *const [task.max_title_bytes]u8) ?[]const u8 {
        const len = self.title_len orelse return null;
        std.debug.assert(len <= task.max_title_bytes);
        return title_buf[0..len];
    }
};

pub const Settings = struct {
    focus_minutes: u16 = timer_mod.default_focus_minutes,
    rest_minutes: u16 = timer_mod.default_rest_minutes,
    southern_seasons: bool = false,

    pub fn fromLoaded(loaded: Loaded) Settings {
        return .{
            .focus_minutes = @intCast(@divExact(loaded.durations.focus_ms, timer_mod.ms_per_minute)),
            .rest_minutes = @intCast(@divExact(loaded.durations.rest_ms, timer_mod.ms_per_minute)),
            .southern_seasons = loaded.southern_seasons,
        };
    }
};

pub const TaskRow = struct {
    id: TaskId,
    title: []u8,
    created_at_ms: i64,
    completed_at_ms: ?i64,
};

pub const NoteRow = struct {
    id: NoteId,
    body: []u8,
    updated_at_ms: i64,
};

pub fn freeTaskRows(allocator: std.mem.Allocator, rows: []TaskRow) void {
    for (rows) |row| allocator.free(row.title);
    allocator.free(rows);
}

pub fn freeNoteRows(allocator: std.mem.Allocator, rows: []NoteRow) void {
    for (rows) |row| allocator.free(row.body);
    allocator.free(rows);
}

pub const Store = struct {
    db: sqlite.Db,

    pub fn open(path: [:0]const u8, mode: OpenMode, options: OpenOptions) Error!Store {
        var db = try sqlite.Db.open(path, mode);
        errdefer db.close();

        try db.setBusyTimeout(options.busy_timeout_ms);
        try db.exec("PRAGMA foreign_keys = ON;");

        switch (mode) {
            .create => {
                std.debug.assert(options.clock != null);
                // Rollback journal lets read-only readers open without WAL -shm files.
                try db.exec("PRAGMA journal_mode = DELETE;");
                try migrate(&db, options.clock.?);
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
            \\    t.title,
            \\    t.completed_at_ms,
            \\    t.created_at_ms,
            \\    s.motion_enabled,
            \\    s.southern_seasons
            \\FROM state s
            \\LEFT JOIN tasks t ON t.id = s.current_task_id
            \\WHERE s.id = 1;
        ;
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

        var current_created_at_ms: ?i64 = null;
        const title_len: ?usize = if (current != null) blk: {
            if (!stmt.columnIsNull(9) or stmt.columnIsNull(10)) return error.CorruptState;
            const raw_title = stmt.columnText(8) orelse return error.CorruptState;
            const valid_title = task.validateTitle(raw_title) catch return error.CorruptState;
            if (valid_title.len != raw_title.len) return error.CorruptState;
            @memcpy(title_buf[0..raw_title.len], raw_title);
            current_created_at_ms = stmt.columnInt64(10);
            break :blk raw_title.len;
        } else null;

        const motion_enabled = try parseBoolFlag(stmt.columnInt64(11));
        const southern_seasons = try parseBoolFlag(stmt.columnInt64(12));

        return .{
            .snapshot = .{
                .timer = timer,
                .current = current,
            },
            .durations = durations,
            .title_len = title_len,
            .current_created_at_ms = current_created_at_ms,
            .motion_enabled = motion_enabled,
            .southern_seasons = southern_seasons,
        };
    }

    /// Runs a state transition inside one BEGIN IMMEDIATE transaction, deciding
    /// from fresh database state and a clock read taken after acquiring the lock.
    pub fn apply(
        self: *Store,
        action: transition.Action,
        time_source: clock.Clock,
    ) Error!transition.Outcome {
        return self.applyInTx(action, null, time_source);
    }

    /// Runs a task-targeted transition only if the target task's `created_at_ms`
    /// still matches, preventing a stale view from acting on a different row that
    /// reused the ID.
    pub fn applyToTask(
        self: *Store,
        action: transition.Action,
        expected_created_at_ms: i64,
        time_source: clock.Clock,
    ) Error!transition.Outcome {
        std.debug.assert(action.targetTask() != null);
        return self.applyInTx(action, expected_created_at_ms, time_source);
    }

    fn applyInTx(
        self: *Store,
        action: transition.Action,
        expected_created_at_ms: ?i64,
        time_source: clock.Clock,
    ) Error!transition.Outcome {
        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        if (expected_created_at_ms) |created_ms| {
            try ensureTaskIdentity(&self.db, action.targetTask().?, created_ms);
        }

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
                if (action == .switch_task) {
                    try ensureTaskUnfinished(&self.db, action.switch_task);
                }

                // Update state first so clearing current_task_id satisfies the FK
                // before deleting or completing the referenced task row.
                try writeSnapshot(&self.db, change.snapshot);

                if (change.task_effect) |effect| switch (effect) {
                    .mark_done => |id| try markTaskDoneRow(&self.db, id, now_ms),
                    .delete => |id| try deleteTaskRow(&self.db, id, action.delete_task.expected_title),
                };

                try tx.commit();
                return outcome;
            },
        }
    }

    /// Validates `raw_title`, inserts the task, and selects it as Current only
    /// if Current is empty, all inside one BEGIN IMMEDIATE transaction.
    pub fn addTask(
        self: *Store,
        raw_title: []const u8,
        time_source: clock.Clock,
    ) Error!TaskId {
        const title = try task.validateTitle(raw_title);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        try ensureTitleUnique(&self.db, title, null);

        var title_buf: [task.max_title_bytes]u8 = undefined;
        const loaded = try self.load(&title_buf);

        const now_ms = time_source.nowMs();
        const task_id = try insertTaskRow(&self.db, title, now_ms);

        if (loaded.snapshot.current == null) {
            // Assigning the first task leaves the timer alone, even after a break expires.
            try writeSnapshot(&self.db, .{ .current = task_id, .timer = loaded.snapshot.timer });
        }

        try tx.commit();
        return task_id;
    }

    /// Returns whether `task_id` still exists with `expected_created_at_ms`.
    pub fn hasTask(self: *Store, task_id: TaskId, expected_created_at_ms: i64) Error!bool {
        try checkSchemaVersion(&self.db);
        ensureTaskIdentity(&self.db, task_id, expected_created_at_ms) catch |err| switch (err) {
            error.TaskChanged => return false,
            else => return err,
        };
        return true;
    }

    pub fn renameTask(
        self: *Store,
        task_id: TaskId,
        expected_created_at_ms: i64,
        expected_title: []const u8,
        raw_title: []const u8,
    ) Error!void {
        const title = try task.validateTitle(raw_title);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        {
            const sql_rename_task =
                "UPDATE tasks SET title = ?1 " ++
                "WHERE id = ?2 AND created_at_ms = ?3 AND title = ?4 RETURNING id;";
            var stmt = try self.db.prepare(sql_rename_task);
            defer stmt.finalize();

            try stmt.bindText(1, title);
            try stmt.bindInt64(2, @backingInt(task_id));
            try stmt.bindInt64(3, expected_created_at_ms);
            try stmt.bindText(4, expected_title);
            switch (try stmt.step()) {
                .row => {},
                .done => return error.TaskChanged,
            }
        }

        try ensureTitleUnique(&self.db, title, task_id);

        try tx.commit();
    }

    /// Clears `completed_at_ms` so the task returns to Todo only if its
    /// `created_at_ms` still matches and it is currently completed.
    pub fn reopenTask(
        self: *Store,
        task_id: TaskId,
        expected_created_at_ms: i64,
    ) Error!void {
        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        {
            const sql_reopen_task =
                "UPDATE tasks SET completed_at_ms = NULL " ++
                "WHERE id = ?1 AND created_at_ms = ?2 AND completed_at_ms IS NOT NULL RETURNING id;";
            var stmt = try self.db.prepare(sql_reopen_task);
            defer stmt.finalize();

            try stmt.bindInt64(1, @backingInt(task_id));
            try stmt.bindInt64(2, expected_created_at_ms);
            switch (try stmt.step()) {
                .row => {},
                .done => return error.TaskChanged,
            }
        }

        try tx.commit();
    }

    /// Lists unfinished tasks except Current, oldest first (`created_at_ms`, then `id`),
    /// returning at most `max_rows` items owned by `allocator`. Free with `freeTaskRows`.
    pub fn listTodo(
        self: *Store,
        allocator: std.mem.Allocator,
        max_rows: usize,
    ) (Error || std.mem.Allocator.Error)![]TaskRow {
        try checkSchemaVersion(&self.db);
        if (max_rows == 0) return &.{};
        std.debug.assert(max_rows <= std.math.maxInt(i64));

        const sql_list_todo =
            \\SELECT t.id, t.title, t.created_at_ms, t.completed_at_ms
            \\FROM tasks t
            \\CROSS JOIN state s
            \\WHERE s.id = 1
            \\  AND t.completed_at_ms IS NULL
            \\  AND (s.current_task_id IS NULL OR t.id != s.current_task_id)
            \\ORDER BY t.created_at_ms ASC, t.id ASC
            \\LIMIT ?1;
        ;
        var stmt = try self.db.prepare(sql_list_todo);
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(max_rows));

        return readTaskRows(&stmt, allocator, max_rows);
    }

    /// Lists tasks completed in `[start_ms, end_ms)`, newest first (`completed_at_ms`,
    /// then `id`), returning at most `max_rows` items owned by `allocator`.
    /// Free with `freeTaskRows`.
    pub fn listCompletedBetween(
        self: *Store,
        allocator: std.mem.Allocator,
        start_ms: i64,
        end_ms: i64,
        max_rows: usize,
    ) (Error || std.mem.Allocator.Error)![]TaskRow {
        try checkSchemaVersion(&self.db);
        std.debug.assert(start_ms <= end_ms);
        if (max_rows == 0) return &.{};
        std.debug.assert(max_rows <= std.math.maxInt(i64));

        const sql_list_completed_between =
            \\SELECT id, title, created_at_ms, completed_at_ms
            \\FROM tasks
            \\WHERE completed_at_ms >= ?1 AND completed_at_ms < ?2
            \\ORDER BY completed_at_ms DESC, id DESC
            \\LIMIT ?3;
        ;
        var stmt = try self.db.prepare(sql_list_completed_between);
        defer stmt.finalize();
        try stmt.bindInt64(1, start_ms);
        try stmt.bindInt64(2, end_ms);
        try stmt.bindInt64(3, @intCast(max_rows));

        return readTaskRows(&stmt, allocator, max_rows);
    }

    pub fn addNote(
        self: *Store,
        task_id: TaskId,
        expected_created_at_ms: i64,
        raw_body: []const u8,
        time_source: clock.Clock,
    ) Error!NoteId {
        const body = try task.validateNoteBody(raw_body);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        try ensureTaskIdentity(&self.db, task_id, expected_created_at_ms);

        const now_ms = time_source.nowMs();
        const note_id = blk: {
            const sql_insert_note =
                "INSERT INTO notes (task_id, body, created_at_ms, updated_at_ms) " ++
                "VALUES (?1, ?2, ?3, ?3) RETURNING id;";
            var stmt = try self.db.prepare(sql_insert_note);
            defer stmt.finalize();

            try stmt.bindInt64(1, @backingInt(task_id));
            try stmt.bindText(2, body);
            try stmt.bindInt64(3, now_ms);
            if (try stmt.step() != .row) return error.SqliteFailed;
            break :blk @as(NoteId, @fromBackingInt(@intCast(stmt.columnInt64(0))));
        };

        try tx.commit();
        return note_id;
    }

    pub fn editNote(
        self: *Store,
        note_id: NoteId,
        expected_updated_at_ms: i64,
        raw_body: []const u8,
        time_source: clock.Clock,
    ) Error!void {
        const body = try task.validateNoteBody(raw_body);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        const now_ms = time_source.nowMs();
        {
            const sql_edit_note =
                "UPDATE notes SET body = ?1, updated_at_ms = ?2 " ++
                "WHERE id = ?3 AND updated_at_ms = ?4 RETURNING id;";
            var stmt = try self.db.prepare(sql_edit_note);
            defer stmt.finalize();

            try stmt.bindText(1, body);
            try stmt.bindInt64(2, now_ms);
            try stmt.bindInt64(3, @backingInt(note_id));
            try stmt.bindInt64(4, expected_updated_at_ms);
            switch (try stmt.step()) {
                .row => {},
                .done => return error.NoteChanged,
            }
        }

        try tx.commit();
    }

    pub fn deleteNote(self: *Store, note_id: NoteId, expected_updated_at_ms: i64) Error!void {
        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        {
            const sql_delete_note = "DELETE FROM notes WHERE id = ?1 AND updated_at_ms = ?2 RETURNING id;";
            var stmt = try self.db.prepare(sql_delete_note);
            defer stmt.finalize();

            try stmt.bindInt64(1, @backingInt(note_id));
            try stmt.bindInt64(2, expected_updated_at_ms);
            switch (try stmt.step()) {
                .row => {},
                .done => return error.NoteChanged,
            }
        }

        try tx.commit();
    }

    /// Lists the latest `max_rows` notes for `task_id` (`created_at_ms`, then `id`),
    /// returned oldest first and owned by `allocator`. Free with `freeNoteRows`.
    pub fn listNotes(
        self: *Store,
        allocator: std.mem.Allocator,
        task_id: TaskId,
        max_rows: usize,
    ) (Error || std.mem.Allocator.Error)![]NoteRow {
        try checkSchemaVersion(&self.db);
        if (max_rows == 0) return &.{};
        std.debug.assert(max_rows <= std.math.maxInt(i64));

        const sql_list_notes =
            \\SELECT id, body, updated_at_ms
            \\FROM (
            \\    SELECT id, body, created_at_ms, updated_at_ms
            \\    FROM notes
            \\    WHERE task_id = ?1
            \\    ORDER BY created_at_ms DESC, id DESC
            \\    LIMIT ?2
            \\)
            \\ORDER BY created_at_ms ASC, id ASC;
        ;
        var stmt = try self.db.prepare(sql_list_notes);
        defer stmt.finalize();
        try stmt.bindInt64(1, @backingInt(task_id));
        try stmt.bindInt64(2, @intCast(max_rows));

        var list: std.ArrayList(NoteRow) = .empty;
        errdefer {
            for (list.items) |row| allocator.free(row.body);
            list.deinit(allocator);
        }

        while (list.items.len < max_rows and try stmt.step() == .row) {
            const raw_body = stmt.columnText(1) orelse return error.CorruptState;
            _ = task.validateNoteBody(raw_body) catch return error.CorruptState;
            const body_copy = try allocator.dupe(u8, raw_body);
            errdefer allocator.free(body_copy);

            try list.append(allocator, .{
                .id = @fromBackingInt(@intCast(stmt.columnInt64(0))),
                .body = body_copy,
                .updated_at_ms = stmt.columnInt64(2),
            });
        }

        return list.toOwnedSlice(allocator);
    }

    /// Copies the newest note for `task_id` (`updated_at_ms DESC, id DESC`) into
    /// `buf`, or returns `null` when the task has no notes.
    pub fn latestNote(
        self: *Store,
        task_id: TaskId,
        buf: *[task.max_note_bytes]u8,
    ) Error!?[]const u8 {
        try checkSchemaVersion(&self.db);

        const sql_latest_note =
            \\SELECT body
            \\FROM notes
            \\WHERE task_id = ?1
            \\ORDER BY updated_at_ms DESC, id DESC
            \\LIMIT 1;
        ;
        var stmt = try self.db.prepare(sql_latest_note);
        defer stmt.finalize();
        try stmt.bindInt64(1, @backingInt(task_id));

        if (try stmt.step() != .row) return null;

        const raw_body = stmt.columnText(0) orelse return error.CorruptState;
        _ = task.validateNoteBody(raw_body) catch return error.CorruptState;
        @memcpy(buf[0..raw_body.len], raw_body);
        return buf[0..raw_body.len];
    }

    /// Merge edits against the values seen when the form opened, under the write lock.
    pub fn setSettings(self: *Store, original: Settings, edited: Settings) Error!void {
        _ = try Durations.initMinutes(edited.focus_minutes, edited.rest_minutes);

        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        var title_buf: [task.max_title_bytes]u8 = undefined;
        var merged = Settings.fromLoaded(try self.load(&title_buf));
        inline for (.{ "focus_minutes", "rest_minutes", "southern_seasons" }) |field| {
            const before = @field(original, field);
            const after = @field(edited, field);
            const current = @field(merged, field);
            if (before != after) {
                if (current != before and current != after) return error.SettingsChanged;
                @field(merged, field) = after;
            }
        }

        {
            const sql_update_settings =
                "UPDATE state SET focus_minutes = ?1, rest_minutes = ?2, southern_seasons = ?3 WHERE id = 1;";
            var stmt = try self.db.prepare(sql_update_settings);
            defer stmt.finalize();

            try stmt.bindInt64(1, merged.focus_minutes);
            try stmt.bindInt64(2, merged.rest_minutes);
            try stmt.bindInt64(3, @intFromBool(merged.southern_seasons));
            if (try stmt.step() != .done) return error.SqliteFailed;
        }

        try tx.commit();
    }

    /// Toggle the stored value so two windows can each apply one keypress.
    pub fn toggleMotion(self: *Store) Error!bool {
        var tx = try Transaction.begin(&self.db);
        defer tx.rollbackUnlessCommitted();

        const enabled = blk: {
            const sql_toggle_motion =
                "UPDATE state SET motion_enabled = 1 - motion_enabled WHERE id = 1 RETURNING motion_enabled;";
            var stmt = try self.db.prepare(sql_toggle_motion);
            defer stmt.finalize();
            if (try stmt.step() != .row) return error.CorruptState;
            break :blk try parseBoolFlag(stmt.columnInt64(0));
        };

        try tx.commit();
        return enabled;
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

    /// Begins an IMMEDIATE write transaction and rechecks `PRAGMA user_version`
    /// while holding the write lock so an older binary cannot write to an
    /// upgraded database.
    fn begin(db: *sqlite.Db) Error!Transaction {
        var tx = try beginMigration(db);
        errdefer tx.rollbackUnlessCommitted();
        try checkSchemaVersion(db);
        return tx;
    }

    fn beginMigration(db: *sqlite.Db) sqlite.Error!Transaction {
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

const sql_create_tasks_v1 =
    \\CREATE TABLE tasks (
    \\    id INTEGER PRIMARY KEY,
    \\    title TEXT NOT NULL CHECK (
    \\        length(CAST(title AS BLOB)) >= 1
    \\        AND length(CAST(title AS BLOB)) <= 256
    \\    )
    \\);
;

const sql_create_state_v1 =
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

const sql_insert_default_state_v1 =
    \\INSERT INTO state (
    \\    id, current_task_id, timer_kind, timer_phase,
    \\    deadline_ms, remaining_ms, interval_ms,
    \\    focus_minutes, rest_minutes
    \\) VALUES (1, NULL, 'idle', NULL, NULL, NULL, NULL, 25, 5);
;

fn applyMigrationV1(db: *sqlite.Db) sqlite.Error!void {
    try db.exec(sql_create_tasks_v1);
    try db.exec(sql_create_state_v1);
    try db.exec(sql_insert_default_state_v1);
    try db.exec("PRAGMA user_version = 1;");
}

const sql_migrate_v2_add_created =
    "ALTER TABLE tasks ADD COLUMN created_at_ms INTEGER NOT NULL DEFAULT 0;";

const sql_migrate_v2_add_completed =
    "ALTER TABLE tasks ADD COLUMN completed_at_ms INTEGER " ++
    "CHECK (completed_at_ms IS NULL OR completed_at_ms > 0);";

const sql_migrate_v2_stamp_created =
    "UPDATE tasks SET created_at_ms = ?1;";

const sql_create_notes_v2 =
    \\CREATE TABLE notes (
    \\    id INTEGER PRIMARY KEY,
    \\    task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    \\    body TEXT NOT NULL CHECK (
    \\        length(CAST(body AS BLOB)) >= 1
    \\        AND length(CAST(body AS BLOB)) <= 4096
    \\    ),
    \\    created_at_ms INTEGER NOT NULL,
    \\    updated_at_ms INTEGER NOT NULL
    \\);
;

const sql_create_indexes_v2 =
    \\CREATE INDEX idx_notes_task_id ON notes(task_id);
    \\CREATE INDEX idx_tasks_completed_at_ms ON tasks(completed_at_ms);
;

fn applyMigrationV2(db: *sqlite.Db, now_ms: i64) sqlite.Error!void {
    try db.exec(sql_migrate_v2_add_created);
    try db.exec(sql_migrate_v2_add_completed);

    {
        var stmt = try db.prepare(sql_migrate_v2_stamp_created);
        defer stmt.finalize();
        try stmt.bindInt64(1, now_ms);
        if (try stmt.step() != .done) return error.SqliteFailed;
    }

    try db.exec(sql_create_notes_v2);
    try db.exec(sql_create_indexes_v2);
    try db.exec("PRAGMA user_version = 2;");
}

const sql_migrate_v3_add_motion =
    "ALTER TABLE state ADD COLUMN motion_enabled INTEGER NOT NULL DEFAULT 1 " ++
    "CHECK (motion_enabled IN (0, 1));";

const sql_migrate_v3_add_southern =
    "ALTER TABLE state ADD COLUMN southern_seasons INTEGER NOT NULL DEFAULT 0 " ++
    "CHECK (southern_seasons IN (0, 1));";

fn applyMigrationV3(db: *sqlite.Db) sqlite.Error!void {
    try db.exec(sql_migrate_v3_add_motion);
    try db.exec(sql_migrate_v3_add_southern);
    try db.exec("PRAGMA user_version = 3;");
}

fn migrate(db: *sqlite.Db, time_source: clock.Clock) Error!void {
    var tx = try Transaction.beginMigration(db);
    defer tx.rollbackUnlessCommitted();

    var version = try readUserVersion(db);
    if (version > schema_version) return error.SchemaTooNew;

    if (version < 1) {
        try applyMigrationV1(db);
        version = 1;
    }

    if (version < 2) {
        try applyMigrationV2(db, time_source.nowMs());
        version = 2;
    }

    if (version < 3) {
        try applyMigrationV3(db);
        version = 3;
    }

    std.debug.assert(version == schema_version);
    try tx.commit();
}

fn readTaskRows(
    stmt: *sqlite.Statement,
    allocator: std.mem.Allocator,
    max_rows: usize,
) (Error || std.mem.Allocator.Error)![]TaskRow {
    var list: std.ArrayList(TaskRow) = .empty;
    errdefer {
        for (list.items) |row| allocator.free(row.title);
        list.deinit(allocator);
    }

    while (list.items.len < max_rows and try stmt.step() == .row) {
        const raw_title = stmt.columnText(1) orelse return error.CorruptState;
        const valid_title = task.validateTitle(raw_title) catch return error.CorruptState;
        if (valid_title.len != raw_title.len) return error.CorruptState;

        const title_copy = try allocator.dupe(u8, raw_title);
        errdefer allocator.free(title_copy);

        const completed_at_ms: ?i64 = if (stmt.columnIsNull(3))
            null
        else
            stmt.columnInt64(3);

        try list.append(allocator, .{
            .id = @fromBackingInt(@intCast(stmt.columnInt64(0))),
            .title = title_copy,
            .created_at_ms = stmt.columnInt64(2),
            .completed_at_ms = completed_at_ms,
        });
    }

    return list.toOwnedSlice(allocator);
}

fn parseBoolFlag(raw: i64) Error!bool {
    return switch (raw) {
        0 => false,
        1 => true,
        else => error.CorruptState,
    };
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
        interval_ms <= timer_mod.max_duration_ms and
        @mod(interval_ms, timer_mod.ms_per_minute) == 0;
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

fn ensureTaskIdentity(db: *sqlite.Db, task_id: TaskId, expected_created_at_ms: i64) Error!void {
    const sql_task_identity = "SELECT 1 FROM tasks WHERE id = ?1 AND created_at_ms = ?2;";
    var stmt = try db.prepare(sql_task_identity);
    defer stmt.finalize();

    try stmt.bindInt64(1, @backingInt(task_id));
    try stmt.bindInt64(2, expected_created_at_ms);
    if (try stmt.step() != .row) return error.TaskChanged;
}

fn ensureTitleUnique(db: *sqlite.Db, title: []const u8, exclude_id: ?TaskId) Error!void {
    const sql_unfinished_titles = "SELECT title FROM tasks WHERE completed_at_ms IS NULL;";
    const sql_other_unfinished_titles = "SELECT title FROM tasks WHERE completed_at_ms IS NULL AND id != ?1;";
    var stmt = try db.prepare(if (exclude_id != null)
        sql_other_unfinished_titles
    else
        sql_unfinished_titles);
    defer stmt.finalize();

    if (exclude_id) |id| try stmt.bindInt64(1, @backingInt(id));
    while (try stmt.step() == .row) {
        const existing = stmt.columnText(0) orelse return error.CorruptState;
        if (task.titlesEqualFold(existing, title)) return error.DuplicateTitle;
    }
}

fn ensureTaskUnfinished(db: *sqlite.Db, task_id: TaskId) Error!void {
    const sql_select_task_completed = "SELECT completed_at_ms FROM tasks WHERE id = ?1;";
    var stmt = try db.prepare(sql_select_task_completed);
    defer stmt.finalize();

    try stmt.bindInt64(1, @backingInt(task_id));
    if (try stmt.step() != .row) return error.TaskNotFound;
    if (!stmt.columnIsNull(0)) return error.TaskCompleted;
}

fn insertTaskRow(db: *sqlite.Db, title: []const u8, created_at_ms: i64) sqlite.Error!TaskId {
    const sql_insert_task = "INSERT INTO tasks (title, created_at_ms) VALUES (?1, ?2) RETURNING id;";
    var stmt = try db.prepare(sql_insert_task);
    defer stmt.finalize();

    try stmt.bindText(1, title);
    try stmt.bindInt64(2, created_at_ms);
    if (try stmt.step() != .row) return error.SqliteFailed;
    return @fromBackingInt(@intCast(stmt.columnInt64(0)));
}

fn markTaskDoneRow(db: *sqlite.Db, task_id: TaskId, completed_at_ms: i64) Error!void {
    std.debug.assert(completed_at_ms > 0);
    const sql_mark_task_done =
        "UPDATE tasks SET completed_at_ms = ?1 " ++
        "WHERE id = ?2 AND completed_at_ms IS NULL RETURNING id;";
    var stmt = try db.prepare(sql_mark_task_done);
    defer stmt.finalize();

    try stmt.bindInt64(1, completed_at_ms);
    try stmt.bindInt64(2, @backingInt(task_id));
    if (try stmt.step() != .row) return error.TaskChanged;
}

fn deleteTaskRow(db: *sqlite.Db, task_id: TaskId, expected_title: []const u8) Error!void {
    const sql_delete_task =
        "DELETE FROM tasks WHERE id = ?1 AND title = ?2 AND completed_at_ms IS NULL RETURNING id;";
    var stmt = try db.prepare(sql_delete_task);
    defer stmt.finalize();

    try stmt.bindInt64(1, @backingInt(task_id));
    try stmt.bindText(2, expected_title);
    if (try stmt.step() != .row) return error.TaskChanged;
}

const test_support = @import("../test_support.zig");

test "missing path creates nothing; create initializes schema 3 with defaults" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    try std.testing.expectError(error.CantOpen, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.CantOpen, Store.open(path, .read_write, .{}));
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));

    const t0: i64 = 1_700_000_000_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();
    try std.testing.expectEqual(schema_version, try readUserVersion(&s.db));

    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try s.load(&buf);
    try std.testing.expectEqual(Timer.idle, loaded.snapshot.timer);
    try std.testing.expectEqual(@as(?TaskId, null), loaded.snapshot.current);
    try std.testing.expectEqual(Durations.defaults, loaded.durations);
    try std.testing.expectEqual(@as(?[]const u8, null), loaded.currentTitle(&buf));
    try std.testing.expect(loaded.motion_enabled);
    try std.testing.expect(!loaded.southern_seasons);
}

test "v1 database migrates to v3 keeping Current, running timer, durations, and Todo tasks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "v1.db");
    defer std.testing.allocator.free(path);

    const deadline_ms: i64 = 1_700_001_500_000;
    {
        var raw = try sqlite.Db.open(path, .create);
        defer raw.close();
        try raw.exec("PRAGMA foreign_keys = ON;");
        try applyMigrationV1(&raw);
        try raw.exec("INSERT INTO tasks (title) VALUES ('Active task');");
        try raw.exec("INSERT INTO tasks (title) VALUES ('Leftover todo');");
        try raw.exec("UPDATE state SET focus_minutes = 40, rest_minutes = 10 WHERE id = 1;");
        var stmt = try raw.prepare(sql_update_snapshot);
        defer stmt.finalize();
        try stmt.bindInt64(1, 1);
        try stmt.bindText(2, "running");
        try stmt.bindText(3, "focus");
        try stmt.bindInt64(4, deadline_ms);
        try stmt.bindNull(5);
        try stmt.bindInt64(6, Durations.defaults.focus_ms);
        try std.testing.expectEqual(sqlite.StepResult.done, try stmt.step());
    }

    try std.testing.expectError(error.SchemaTooOld, Store.open(path, .read_only, .{}));

    const migrate_ms: i64 = 1_700_000_900_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&migrate_ms) });
    defer s.close();
    try std.testing.expectEqual(@as(i64, 3), try readUserVersion(&s.db));

    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try s.load(&buf);
    try std.testing.expectEqual(@as(?TaskId, @fromBackingInt(1)), loaded.snapshot.current);
    try std.testing.expectEqualStrings("Active task", loaded.currentTitle(&buf).?);
    try std.testing.expectEqual(deadline_ms, loaded.snapshot.timer.running.deadline_ms);
    try std.testing.expectEqual(try Durations.initMinutes(40, 10), loaded.durations);
    try std.testing.expect(loaded.motion_enabled);
    try std.testing.expect(!loaded.southern_seasons);

    const todo = try s.listTodo(std.testing.allocator, 10);
    defer freeTaskRows(std.testing.allocator, todo);
    try std.testing.expectEqual(@as(usize, 1), todo.len);
    try std.testing.expectEqualStrings("Leftover todo", todo[0].title);
    try std.testing.expectEqual(migrate_ms, todo[0].created_at_ms);
    try std.testing.expectEqual(@as(?i64, null), todo[0].completed_at_ms);
}

test "v2 database migrates to v3 keeping tasks, notes, durations, and timer intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "v2.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const deadline_ms = t0 + 1_500_000;
    {
        var raw = try sqlite.Db.open(path, .create);
        defer raw.close();
        try raw.exec("PRAGMA foreign_keys = ON;");
        try applyMigrationV1(&raw);
        try applyMigrationV2(&raw, t0);
        try raw.exec("INSERT INTO tasks (title, created_at_ms) VALUES ('V2 current', 1700000000000);");
        try raw.exec(
            "INSERT INTO notes (task_id, body, created_at_ms, updated_at_ms) " ++
                "VALUES (1, 'Keep this note', 1700000000000, 1700000000000);",
        );
        try raw.exec("UPDATE state SET focus_minutes = 50, rest_minutes = 15 WHERE id = 1;");
        var stmt = try raw.prepare(sql_update_snapshot);
        defer stmt.finalize();
        try stmt.bindInt64(1, 1);
        try stmt.bindText(2, "running");
        try stmt.bindText(3, "focus");
        try stmt.bindInt64(4, deadline_ms);
        try stmt.bindNull(5);
        try stmt.bindInt64(6, Durations.defaults.focus_ms);
        try std.testing.expectEqual(sqlite.StepResult.done, try stmt.step());
    }

    try std.testing.expectError(error.SchemaTooOld, Store.open(path, .read_only, .{}));

    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();
    try std.testing.expectEqual(@as(i64, 3), try readUserVersion(&s.db));

    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try s.load(&buf);
    try std.testing.expectEqualStrings("V2 current", loaded.currentTitle(&buf).?);
    try std.testing.expectEqual(deadline_ms, loaded.snapshot.timer.running.deadline_ms);
    try std.testing.expectEqual(try Durations.initMinutes(50, 15), loaded.durations);
    try std.testing.expect(loaded.motion_enabled);
    try std.testing.expect(!loaded.southern_seasons);

    var nbuf: [task.max_note_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Keep this note",
        (try s.latestNote(@fromBackingInt(1), &nbuf)).?,
    );
}

test "setSettings saves durations and seasons atomically without touching timer, and rejects invalid durations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "settings.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t0);
    var s = try Store.open(path, .create, .{ .clock = clk });
    defer s.close();

    _ = try s.addTask("Focus task", clk);
    const started = try s.apply(.start_focus, clk);
    const running_timer = started.changed.snapshot.timer;

    // Invalid duration saves nothing, including Seasons.
    try std.testing.expectError(error.InvalidDuration, s.setSettings(.{}, .{ .focus_minutes = 0, .rest_minutes = 5, .southern_seasons = true }));
    try std.testing.expectError(error.InvalidDuration, s.setSettings(.{}, .{ .focus_minutes = 25, .rest_minutes = 181, .southern_seasons = true }));
    var buf: [task.max_title_bytes]u8 = undefined;
    {
        const loaded = try s.load(&buf);
        try std.testing.expectEqual(Durations.defaults, loaded.durations);
        try std.testing.expect(!loaded.southern_seasons);
        try std.testing.expectEqual(running_timer, loaded.snapshot.timer);
    }

    // Saving Southern persists and leaves the running timer untouched.
    try s.setSettings(.{}, .{ .focus_minutes = 45, .rest_minutes = 10, .southern_seasons = true });
    {
        const loaded = try s.load(&buf);
        try std.testing.expectEqual(try Durations.initMinutes(45, 10), loaded.durations);
        try std.testing.expect(loaded.southern_seasons);
        try std.testing.expectEqual(running_timer, loaded.snapshot.timer);
    }

    // Saving Northern again switches back cleanly.
    try s.setSettings(.{ .focus_minutes = 45, .rest_minutes = 10, .southern_seasons = true }, .{});
    {
        const loaded = try s.load(&buf);
        try std.testing.expectEqual(Durations.defaults, loaded.durations);
        try std.testing.expect(!loaded.southern_seasons);
        try std.testing.expectEqual(running_timer, loaded.snapshot.timer);
    }
}

test "toggleMotion persists across reload and reopening" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "motion.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t0);
    var buf: [task.max_title_bytes]u8 = undefined;

    {
        var s = try Store.open(path, .create, .{ .clock = clk });
        defer s.close();
        try std.testing.expect((try s.load(&buf)).motion_enabled);

        try std.testing.expect(!try s.toggleMotion());
        try std.testing.expect(!(try s.load(&buf)).motion_enabled);
    }

    {
        var r = try Store.open(path, .read_only, .{});
        defer r.close();
        try std.testing.expect(!(try r.load(&buf)).motion_enabled);
        try std.testing.expectError(error.ReadOnly, r.toggleMotion());
    }

    {
        var s = try Store.open(path, .create, .{ .clock = clk });
        defer s.close();
        try std.testing.expect(!(try s.load(&buf)).motion_enabled);

        try std.testing.expect(try s.toggleMotion());
        try std.testing.expect((try s.load(&buf)).motion_enabled);
    }

    {
        var r = try Store.open(path, .read_only, .{});
        defer r.close();
        try std.testing.expect((try r.load(&buf)).motion_enabled);
    }
}

test "round trip, mark_done, reopenTask, todo order, and read_only rejection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 60_000;
    const t2 = t1 + 120_000;
    const t3 = t2 + 60_000;
    var w = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer w.close();
    var r = try Store.open(path, .read_only, .{});
    defer r.close();

    const v0 = try r.dataVersion();
    const newer_id = try w.addTask("Second", clock.Clock.fixed(&t1));
    const older_id = try w.addTask("First", clock.Clock.fixed(&t0));
    const cur_id = try w.addTask("  Fix nav  ", clock.Clock.fixed(&t2));
    _ = try w.apply(.{ .switch_task = cur_id }, clock.Clock.fixed(&t2));
    _ = try w.apply(.start_focus, clock.Clock.fixed(&t2));
    try std.testing.expect(try r.dataVersion() != v0);

    // Todo excludes Current and orders oldest first by created_at_ms.
    {
        const todo = try r.listTodo(std.testing.allocator, 10);
        defer freeTaskRows(std.testing.allocator, todo);
        try std.testing.expectEqual(@as(usize, 2), todo.len);
        try std.testing.expectEqual(older_id, todo[0].id);
        try std.testing.expectEqual(newer_id, todo[1].id);
    }

    var buf: [task.max_title_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Fix nav", (try r.load(&buf)).currentTitle(&buf).?);
    try std.testing.expectError(
        error.ReadOnly,
        r.setSettings(.{}, .{ .focus_minutes = 30, .rest_minutes = 10, .southern_seasons = false }),
    );

    // mark_done stops focus, clears Current, and moves task to completed list.
    const done_out = try w.apply(.{ .mark_done = cur_id }, clock.Clock.fixed(&t3));
    try std.testing.expectEqual(Timer.idle, done_out.changed.snapshot.timer);
    try std.testing.expectEqual(@as(?TaskId, null), done_out.changed.snapshot.current);
    try std.testing.expectError(
        error.TaskCompleted,
        w.apply(.{ .switch_task = cur_id }, clock.Clock.fixed(&t3)),
    );

    {
        const done = try r.listCompletedBetween(std.testing.allocator, t0, t3 + 1, 10);
        defer freeTaskRows(std.testing.allocator, done);
        try std.testing.expectEqual(@as(usize, 1), done.len);
        try std.testing.expectEqual(cur_id, done[0].id);
        try std.testing.expectEqual(@as(?i64, t3), done[0].completed_at_ms);

        const todo = try r.listTodo(std.testing.allocator, 10);
        defer freeTaskRows(std.testing.allocator, todo);
        try std.testing.expectEqual(@as(usize, 2), todo.len);
    }

    // reopenTask moves it back into Todo and rejects unknown ids.
    try w.reopenTask(cur_id, t2);
    try std.testing.expectError(error.TaskChanged, w.reopenTask(@fromBackingInt(999), t2));
    {
        const done = try r.listCompletedBetween(std.testing.allocator, t0, t3 + 1, 10);
        defer freeTaskRows(std.testing.allocator, done);
        try std.testing.expectEqual(@as(usize, 0), done.len);

        const todo = try r.listTodo(std.testing.allocator, 10);
        defer freeTaskRows(std.testing.allocator, todo);
        try std.testing.expectEqual(@as(usize, 3), todo.len);
        try std.testing.expectEqual(cur_id, todo[2].id);
    }
}

test "notes add, edit, delete, latest, validation, and cascade on task delete" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "notes.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 10_000;
    const t2 = t1 + 10_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();

    const tid = try s.addTask("Write docs", clock.Clock.fixed(&t0));
    var nbuf: [task.max_note_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), try s.latestNote(tid, &nbuf));

    const n1 = try s.addNote(tid, t0, "First\n\tindented", clock.Clock.fixed(&t0));
    const n2 = try s.addNote(tid, t0, "Second", clock.Clock.fixed(&t1));
    try std.testing.expectEqualStrings("Second", (try s.latestNote(tid, &nbuf)).?);

    // Editing n1 makes it the latest by updated_at_ms while listNotes stays oldest-created first.
    try s.editNote(n1, t0, "First edited", clock.Clock.fixed(&t2));
    try std.testing.expectEqualStrings("First edited", (try s.latestNote(tid, &nbuf)).?);
    {
        const notes = try s.listNotes(std.testing.allocator, tid, 10);
        defer freeNoteRows(std.testing.allocator, notes);
        try std.testing.expectEqual(@as(usize, 2), notes.len);
        try std.testing.expectEqual(n1, notes[0].id);
        try std.testing.expectEqual(n2, notes[1].id);
        try std.testing.expectEqualStrings("First edited", notes[0].body);
    }

    try std.testing.expectError(error.Empty, s.addNote(tid, t0, " \n ", clock.Clock.fixed(&t2)));
    try std.testing.expectError(
        error.ControlChar,
        s.editNote(n1, t2, "a\x00b", clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(
        error.TaskChanged,
        s.addNote(@fromBackingInt(999), t0, "Orphan", clock.Clock.fixed(&t2)),
    );

    try s.deleteNote(n1, t2);
    try std.testing.expectError(error.NoteChanged, s.deleteNote(n1, t2));
    try std.testing.expectEqualStrings("Second", (try s.latestNote(tid, &nbuf)).?);

    // Deleting the task removes its remaining notes via ON DELETE CASCADE.
    _ = try s.apply(.{ .delete_task = .{ .id = tid, .expected_title = "Write docs" } }, clock.Clock.fixed(&t2));
    var stmt = try s.db.prepare("SELECT COUNT(*) FROM notes;");
    defer stmt.finalize();
    try std.testing.expectEqual(sqlite.StepResult.row, try stmt.step());
    try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
}

test "busy lock and clock read after acquiring BEGIN IMMEDIATE write lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "busy.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t0);
    var a = try Store.open(path, .create, .{ .busy_timeout_ms = 50, .clock = clk });
    defer a.close();
    var b = try Store.open(path, .read_write, .{ .busy_timeout_ms = 0 });
    defer b.close();

    try a.db.exec("BEGIN IMMEDIATE;");
    try std.testing.expectError(error.Busy, b.apply(.start_break, clk));
    try a.db.exec("COMMIT;");

    _ = try a.addTask("Lock clock", clk);
    const started = try a.apply(.start_focus, clk);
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

    const t0: i64 = 1_700_000_000_000;
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "ver.db");
    defer std.testing.allocator.free(path);
    var w = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer w.close();
    var r = try Store.open(path, .read_only, .{});
    defer r.close();

    var buf: [task.max_title_bytes]u8 = undefined;
    try w.db.exec("PRAGMA user_version = 1;");
    try std.testing.expectError(error.SchemaTooOld, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.SchemaTooOld, r.load(&buf));

    try w.db.exec("PRAGMA user_version = 2;");
    try std.testing.expectError(error.SchemaTooOld, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.SchemaTooOld, r.load(&buf));

    try w.db.exec("PRAGMA user_version = 4;");
    try std.testing.expectError(error.SchemaTooNew, Store.open(path, .read_only, .{}));
    try std.testing.expectError(error.SchemaTooNew, r.load(&buf));
}

test "load rejects corrupt state rows and completed Current task" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "corrupt.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();
    const tid = try s.addTask("Check", clock.Clock.fixed(&t0));
    var buf: [task.max_title_bytes]u8 = undefined;
    // Both rows pass SQLite's range check, but cannot represent whole minutes.
    try s.db.exec(
        "UPDATE state SET timer_kind='running',timer_phase='focus'," ++
            "deadline_ms=1700000060001,interval_ms=60001 WHERE id=1;",
    );
    try std.testing.expectError(error.CorruptState, s.load(&buf));
    try s.db.exec(
        "UPDATE state SET timer_kind='paused',deadline_ms=NULL,remaining_ms=1000 WHERE id=1;",
    );
    try std.testing.expectError(error.CorruptState, s.load(&buf));
    try s.db.exec("PRAGMA ignore_check_constraints = ON;");

    try s.db.exec(
        "UPDATE state SET current_task_id=1,timer_kind='paused',timer_phase='focus'," ++
            "deadline_ms=NULL,remaining_ms=0,interval_ms=60000 WHERE id=1;",
    );
    _ = tid;
    try std.testing.expectError(error.CorruptState, s.load(&buf));

    try s.db.exec(
        "UPDATE state SET current_task_id=1,timer_kind='idle',timer_phase=NULL," ++
            "deadline_ms=NULL,remaining_ms=NULL,interval_ms=NULL WHERE id=1;",
    );
    try s.db.exec("UPDATE tasks SET completed_at_ms=1700000000000 WHERE id=1;");
    try std.testing.expectError(error.CorruptState, s.load(&buf));
}

test "adding the first task preserves an expired break" {
    const start: i64 = 1_700_000_000_000;
    const end = start + Durations.defaults.rest_ms;
    var s = try Store.open(":memory:", .create, .{ .clock = clock.Clock.fixed(&start) });
    defer s.close();
    const before = try s.apply(.start_break, clock.Clock.fixed(&start));
    const id = try s.addTask("First", clock.Clock.fixed(&end));
    var buf: [task.max_title_bytes]u8 = undefined;
    const after = (try s.load(&buf)).snapshot;
    try std.testing.expectEqual(id, after.current.?);
    try std.testing.expectEqualDeep(before.changed.snapshot.timer, after.timer);
}

test "addTask sets Current when empty and appends to Todo otherwise" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "add.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 1_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();

    const first = try s.addTask("  First  ", clock.Clock.fixed(&t0));
    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try s.load(&buf);
    try std.testing.expectEqual(@as(?TaskId, first), loaded.snapshot.current);
    try std.testing.expectEqualStrings("First", loaded.currentTitle(&buf).?);
    try std.testing.expectEqual(@as(?i64, t0), loaded.current_created_at_ms);

    _ = try s.apply(.start_focus, clock.Clock.fixed(&t0));
    const second = try s.addTask("Second", clock.Clock.fixed(&t1));
    try std.testing.expectEqual(@as(?TaskId, first), (try s.load(&buf)).snapshot.current);

    const todo = try s.listTodo(std.testing.allocator, 10);
    defer freeTaskRows(std.testing.allocator, todo);
    try std.testing.expectEqual(@as(usize, 1), todo.len);
    try std.testing.expectEqual(second, todo[0].id);
    try std.testing.expectEqualStrings("Second", todo[0].title);
}

test "task and note timestamp checks guard against reused IDs and concurrent edits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "identity.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 5_000;
    const t2 = t1 + 5_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();

    const old_id = try s.addTask("Original", clock.Clock.fixed(&t0));
    _ = try s.addNote(old_id, t0, "Original note", clock.Clock.fixed(&t0));
    _ = try s.applyToTask(.{ .delete_task = .{ .id = old_id, .expected_title = "Original" } }, t0, clock.Clock.fixed(&t0));

    // SQLite reuses the deleted row's ID when inserting the replacement task.
    const new_id = try s.addTask("Replacement", clock.Clock.fixed(&t1));
    try std.testing.expectEqual(old_id, new_id);

    try std.testing.expect(!try s.hasTask(old_id, t0));
    try std.testing.expect(try s.hasTask(new_id, t1));
    try std.testing.expectError(
        error.TaskChanged,
        s.renameTask(old_id, t0, "Original", "Hijack"),
    );
    try std.testing.expectError(
        error.TaskChanged,
        s.applyToTask(.{ .switch_task = old_id }, t0, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(
        error.TaskChanged,
        s.applyToTask(.{ .mark_done = old_id }, t0, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(
        error.TaskChanged,
        s.applyToTask(.{ .delete_task = .{ .id = old_id, .expected_title = "Original" } }, t0, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(
        error.TaskChanged,
        s.reopenTask(old_id, t0),
    );
    try std.testing.expectError(
        error.TaskChanged,
        s.addNote(old_id, t0, "Wrong task note", clock.Clock.fixed(&t2)),
    );
    var buf: [task.max_title_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Replacement", (try s.load(&buf)).currentTitle(&buf).?);
    var nbuf: [task.max_note_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), try s.latestNote(new_id, &nbuf));

    // A stale rename against an outdated title is refused and keeps the first rename.
    try s.renameTask(new_id, t1, "Replacement", "Renamed first");
    try std.testing.expectError(
        error.TaskChanged,
        s.renameTask(new_id, t1, "Replacement", "Stale rename"),
    );
    try std.testing.expectEqualStrings("Renamed first", (try s.load(&buf)).currentTitle(&buf).?);

    // Note edit and delete reject a stale updated_at_ms after another edit.
    const nid = try s.addNote(new_id, t1, "Draft", clock.Clock.fixed(&t1));
    try s.editNote(nid, t1, "Edited by other window", clock.Clock.fixed(&t2));
    try std.testing.expectError(
        error.NoteChanged,
        s.editNote(nid, t1, "Stale overwrite", clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(error.NoteChanged, s.deleteNote(nid, t1));

    try std.testing.expectEqualStrings(
        "Edited by other window",
        (try s.latestNote(new_id, &nbuf)).?,
    );

    // Stale switch_task against a non-current task is refused without changing Current.
    // Double mark_done on a non-current task must not overwrite completed_at_ms,
    // and reopenTask rejects a stale created_at_ms against a completed task.
    const todo_id = try s.addTask("Todo task", clock.Clock.fixed(&t1));
    try std.testing.expectError(
        error.TaskChanged,
        s.applyToTask(.{ .switch_task = todo_id }, t0, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectEqual(@as(?TaskId, new_id), (try s.load(&buf)).snapshot.current);
    _ = try s.applyToTask(.{ .mark_done = todo_id }, t1, clock.Clock.fixed(&t1));
    try std.testing.expectError(
        error.TaskChanged,
        s.applyToTask(.{ .mark_done = todo_id }, t1, clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(error.TaskChanged, s.reopenTask(todo_id, t0));
    const done = try s.listCompletedBetween(std.testing.allocator, t0, t2 + 1, 10);
    defer freeTaskRows(std.testing.allocator, done);
    try std.testing.expectEqual(@as(usize, 1), done.len);
    try std.testing.expectEqual(todo_id, done[0].id);
    try std.testing.expectEqual(@as(?i64, t1), done[0].completed_at_ms);
}

test "writes recheck schema version after acquiring BEGIN IMMEDIATE" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "write_ver.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();
    const added = try s.addTask("Keep me", clock.Clock.fixed(&t0));

    var other = try sqlite.Db.open(path, .read_write);
    defer other.close();
    try other.exec("PRAGMA user_version = 99;");

    try std.testing.expectError(
        error.SchemaTooNew,
        s.renameTask(added, t0, "Keep me", "Changed"),
    );
    try std.testing.expectError(
        error.SchemaTooNew,
        s.setSettings(.{}, .{ .focus_minutes = 50, .rest_minutes = 10, .southern_seasons = true }),
    );

    try other.exec("PRAGMA user_version = 3;");
    var buf: [task.max_title_bytes]u8 = undefined;
    const loaded = try s.load(&buf);
    try std.testing.expectEqualStrings("Keep me", loaded.currentTitle(&buf).?);
    try std.testing.expectEqual(Durations.defaults, loaded.durations);
}

test "listNotes returns the latest max_rows notes oldest first" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "latest_notes.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 1_000;
    const t2 = t1 + 1_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();

    const tid = try s.addTask("Notes limit", clock.Clock.fixed(&t0));
    _ = try s.addNote(tid, t0, "First", clock.Clock.fixed(&t0));
    const n2 = try s.addNote(tid, t0, "Second", clock.Clock.fixed(&t1));
    const n3 = try s.addNote(tid, t0, "Third", clock.Clock.fixed(&t2));

    const latest = try s.listNotes(std.testing.allocator, tid, 2);
    defer freeNoteRows(std.testing.allocator, latest);
    try std.testing.expectEqual(@as(usize, 2), latest.len);
    try std.testing.expectEqual(n2, latest[0].id);
    try std.testing.expectEqualStrings("Second", latest[0].body);
    try std.testing.expectEqual(n3, latest[1].id);
    try std.testing.expectEqualStrings("Third", latest[1].body);
}

test "duplicate unfinished titles are refused on add and rename, finished titles can be reused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "dupes.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 1_000;
    const t2 = t1 + 1_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();

    const first = try s.addTask("Write docs", clock.Clock.fixed(&t0));
    const second = try s.addTask("Review PR", clock.Clock.fixed(&t1));

    try std.testing.expectError(
        error.DuplicateTitle,
        s.addTask("write docs", clock.Clock.fixed(&t2)),
    );
    try std.testing.expectError(
        error.DuplicateTitle,
        s.addTask("REVIEW PR", clock.Clock.fixed(&t2)),
    );

    try std.testing.expectError(
        error.DuplicateTitle,
        s.renameTask(second, t1, "Review PR", "WRITE DOCS"),
    );
    // Changing case on the same task is allowed.
    try s.renameTask(second, t1, "Review PR", "review pr");

    // Once finished, the title can be added again, and History reopen stays allowed.
    _ = try s.apply(.{ .mark_done = first }, clock.Clock.fixed(&t2));
    _ = try s.addTask("Write docs", clock.Clock.fixed(&t2));
    try s.reopenTask(first, t0);
}

test "duplicate unfinished titles fold case beyond ASCII while keeping accents distinct" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "unicode_dupes.db");
    defer std.testing.allocator.free(path);

    const t0: i64 = 1_700_000_000_000;
    const t1 = t0 + 1_000;
    const t2 = t1 + 1_000;
    var s = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&t0) });
    defer s.close();

    const ecrire = try s.addTask("Écrire", clock.Clock.fixed(&t0));
    try std.testing.expectError(
        error.DuplicateTitle,
        s.addTask("ÉCRIRE", clock.Clock.fixed(&t1)),
    );
    try std.testing.expectError(
        error.DuplicateTitle,
        s.addTask("écrire", clock.Clock.fixed(&t1)),
    );

    // Accents still distinguish titles.
    _ = try s.addTask("Ecrire", clock.Clock.fixed(&t1));

    const other = try s.addTask("Autre", clock.Clock.fixed(&t1));
    try std.testing.expectError(
        error.DuplicateTitle,
        s.renameTask(other, t1, "Autre", "écrire"),
    );

    // Renaming the task itself to another case is allowed.
    try s.renameTask(ecrire, t0, "Écrire", "ÉCRIRE");

    // Once finished, the title can be added again.
    _ = try s.applyToTask(.{ .mark_done = ecrire }, t0, clock.Clock.fixed(&t2));
    _ = try s.addTask("ÉCRIRE", clock.Clock.fixed(&t2));
}
