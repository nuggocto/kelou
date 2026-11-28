const std = @import("std");

// Hand-written C ABI declarations checked against /usr/include/sqlite3.h.
// See docs/decisions/0001-hand-written-sqlite-bindings.md.
const SqliteDb = opaque {};
const SqliteStmt = opaque {};

const ExecCallback = ?*const fn (
    ?*anyopaque,
    c_int,
    [*]?[*:0]u8,
    [*]?[*:0]u8,
) callconv(.c) c_int;

extern "c" fn sqlite3_libversion() [*:0]const u8;
extern "c" fn sqlite3_open_v2(
    filename: [*:0]const u8,
    pp_db: *?*SqliteDb,
    flags: c_int,
    z_vfs: ?[*:0]const u8,
) c_int;
extern "c" fn sqlite3_close_v2(db: ?*SqliteDb) c_int;
extern "c" fn sqlite3_prepare_v2(
    db: *SqliteDb,
    z_sql: [*]const u8,
    n_byte: c_int,
    pp_stmt: *?*SqliteStmt,
    pz_tail: ?*?[*]const u8,
) c_int;
extern "c" fn sqlite3_step(stmt: *SqliteStmt) c_int;
extern "c" fn sqlite3_reset(stmt: *SqliteStmt) c_int;
extern "c" fn sqlite3_finalize(stmt: *SqliteStmt) c_int;
extern "c" fn sqlite3_bind_int64(stmt: *SqliteStmt, index: c_int, value: i64) c_int;
// Destructor is passed as isize because SQLITE_TRANSIENT is ((void(*)(void*))-1),
// which violates function-pointer alignment checks on architectures with aligned code.
extern "c" fn sqlite3_bind_text(
    stmt: *SqliteStmt,
    index: c_int,
    text: [*]const u8,
    n_bytes: c_int,
    destructor: isize,
) c_int;
extern "c" fn sqlite3_bind_null(stmt: *SqliteStmt, index: c_int) c_int;
extern "c" fn sqlite3_column_int64(stmt: *SqliteStmt, col: c_int) i64;
extern "c" fn sqlite3_column_text(stmt: *SqliteStmt, col: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *SqliteStmt, col: c_int) c_int;
extern "c" fn sqlite3_column_type(stmt: *SqliteStmt, col: c_int) c_int;
extern "c" fn sqlite3_exec(
    db: *SqliteDb,
    sql: [*:0]const u8,
    callback: ExecCallback,
    arg: ?*anyopaque,
    errmsg: ?*?[*:0]u8,
) c_int;
extern "c" fn sqlite3_errmsg(db: *SqliteDb) [*:0]const u8;
extern "c" fn sqlite3_busy_timeout(db: *SqliteDb, ms: c_int) c_int;

// Result codes from sqlite3.h.
const sqlite_ok: c_int = 0;
const sqlite_busy: c_int = 5;
const sqlite_readonly: c_int = 8;
const sqlite_corrupt: c_int = 11;
const sqlite_cantopen: c_int = 14;
const sqlite_notadb: c_int = 26;
const sqlite_row: c_int = 100;
const sqlite_done: c_int = 101;
const sqlite_readonly_rollback: c_int = sqlite_readonly | (3 << 8);

// Open flags from sqlite3.h.
const sqlite_open_readonly: c_int = 0x00000001;
const sqlite_open_readwrite: c_int = 0x00000002;
const sqlite_open_create: c_int = 0x00000004;
const sqlite_open_exrescode: c_int = 0x02000000;

// Fundamental column types from sqlite3.h.
pub const ColumnType = enum(c_int) {
    integer = 1,
    float = 2,
    text = 3,
    blob = 4,
    null_value = 5,
};

const sqlite_transient: isize = -1;

pub const Error = error{
    Busy,
    ReadOnlyRollback,
    ReadOnly,
    CantOpen,
    Corrupt,
    SqliteFailed,
};

pub const OpenMode = enum {
    create,
    read_write,
    read_only,
};

pub const StepResult = enum {
    row,
    done,
};

/// Returns the linked SQLite library version string.
/// The returned slice points to static storage owned by libsqlite3.
pub fn libVersion() []const u8 {
    return std.mem.span(sqlite3_libversion());
}

pub const Db = struct {
    handle: *SqliteDb,

    pub fn open(path: [:0]const u8, mode: OpenMode) Error!Db {
        const flags: c_int = switch (mode) {
            .create => sqlite_open_readwrite | sqlite_open_create | sqlite_open_exrescode,
            .read_write => sqlite_open_readwrite | sqlite_open_exrescode,
            .read_only => sqlite_open_readonly | sqlite_open_exrescode,
        };

        var handle: ?*SqliteDb = null;
        const rc = sqlite3_open_v2(path.ptr, &handle, flags, null);
        if (rc != sqlite_ok) {
            // sqlite3_open_v2 may still allocate a handle on failure.
            if (handle) |raw| _ = sqlite3_close_v2(raw);
            return mapError(rc);
        }

        return .{ .handle = handle.? };
    }

    pub fn close(self: *Db) void {
        _ = sqlite3_close_v2(self.handle);
        self.* = undefined;
    }

    pub fn setBusyTimeout(self: *Db, ms: c_int) Error!void {
        std.debug.assert(ms >= 0);
        const rc = sqlite3_busy_timeout(self.handle, ms);
        if (rc != sqlite_ok) return mapError(rc);
    }

    pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
        const rc = sqlite3_exec(self.handle, sql.ptr, null, null, null);
        if (rc != sqlite_ok) return mapError(rc);
    }

    pub fn prepare(self: *Db, sql: []const u8) Error!Statement {
        std.debug.assert(sql.len <= std.math.maxInt(c_int));

        var stmt: ?*SqliteStmt = null;
        const rc = sqlite3_prepare_v2(
            self.handle,
            sql.ptr,
            @intCast(sql.len),
            &stmt,
            null,
        );
        if (rc != sqlite_ok) return mapError(rc);

        return .{ .handle = stmt.? };
    }

    /// Returns the most recent SQLite error message for this connection.
    /// The slice is owned by SQLite and invalidated by the next API call on `self`.
    pub fn errorMessage(self: *Db) []const u8 {
        return std.mem.span(sqlite3_errmsg(self.handle));
    }
};

pub const Statement = struct {
    handle: *SqliteStmt,

    pub fn finalize(self: *Statement) void {
        _ = sqlite3_finalize(self.handle);
        self.* = undefined;
    }

    pub fn reset(self: *Statement) Error!void {
        const rc = sqlite3_reset(self.handle);
        if (rc != sqlite_ok) return mapError(rc);
    }

    pub fn bindInt64(self: *Statement, index: c_int, value: i64) Error!void {
        std.debug.assert(index >= 1);
        const rc = sqlite3_bind_int64(self.handle, index, value);
        if (rc != sqlite_ok) return mapError(rc);
    }

    pub fn bindText(self: *Statement, index: c_int, text: []const u8) Error!void {
        std.debug.assert(index >= 1);
        std.debug.assert(text.len <= std.math.maxInt(c_int));

        // Always pass a non-null pointer so an empty slice binds '' instead of SQL NULL.
        const ptr: [*]const u8 = if (text.len == 0) "" else text.ptr;
        const rc = sqlite3_bind_text(
            self.handle,
            index,
            ptr,
            @intCast(text.len),
            sqlite_transient,
        );
        if (rc != sqlite_ok) return mapError(rc);
    }

    pub fn bindNull(self: *Statement, index: c_int) Error!void {
        std.debug.assert(index >= 1);
        const rc = sqlite3_bind_null(self.handle, index);
        if (rc != sqlite_ok) return mapError(rc);
    }

    pub fn step(self: *Statement) Error!StepResult {
        const rc = sqlite3_step(self.handle);
        return switch (rc) {
            sqlite_row => .row,
            sqlite_done => .done,
            else => mapError(rc),
        };
    }

    pub fn columnInt64(self: *Statement, col: c_int) i64 {
        std.debug.assert(col >= 0);
        return sqlite3_column_int64(self.handle, col);
    }

    pub fn columnType(self: *Statement, col: c_int) ColumnType {
        std.debug.assert(col >= 0);
        return @fromBackingInt(@intCast(sqlite3_column_type(self.handle, col)));
    }

    pub fn columnIsNull(self: *Statement, col: c_int) bool {
        return self.columnType(col) == .null_value;
    }

    /// Returns a text column slice, or `null` when the column is SQL NULL.
    /// The slice is valid only until the next `step`, `reset`, or `finalize`;
    /// callers must copy it if they need it past that point.
    pub fn columnText(self: *Statement, col: c_int) ?[]const u8 {
        std.debug.assert(col >= 0);
        if (self.columnIsNull(col)) return null;

        const ptr = sqlite3_column_text(self.handle, col);
        const len = sqlite3_column_bytes(self.handle, col);
        std.debug.assert(len >= 0);
        if (len == 0) return "";
        return ptr.?[0..@intCast(len)];
    }
};

fn mapError(rc: c_int) Error {
    if (rc == sqlite_readonly_rollback) return error.ReadOnlyRollback;

    return switch (rc & 0xff) {
        sqlite_busy => error.Busy,
        sqlite_readonly => error.ReadOnly,
        sqlite_cantopen => error.CantOpen,
        sqlite_corrupt, sqlite_notadb => error.Corrupt,
        else => error.SqliteFailed,
    };
}

test "libVersion returns a SQLite 3 version string" {
    const version = libVersion();
    try std.testing.expect(std.mem.startsWith(u8, version, "3."));
}

test "mapError distinguishes extended ReadOnlyRollback and primary codes" {
    try std.testing.expectEqual(Error.ReadOnlyRollback, mapError(sqlite_readonly_rollback));
    try std.testing.expectEqual(Error.ReadOnly, mapError(sqlite_readonly));
    try std.testing.expectEqual(Error.Busy, mapError(sqlite_busy));
    try std.testing.expectEqual(Error.Busy, mapError(sqlite_busy | (1 << 8)));
    try std.testing.expectEqual(Error.CantOpen, mapError(sqlite_cantopen));
    try std.testing.expectEqual(Error.Corrupt, mapError(sqlite_corrupt));
    try std.testing.expectEqual(Error.Corrupt, mapError(sqlite_notadb));
    try std.testing.expectEqual(Error.SqliteFailed, mapError(1));
}

test "bindings exercise prepare, bind, reset, column reads, and errmsg" {
    var db = try Db.open(":memory:", .create);
    defer db.close();

    try db.setBusyTimeout(100);
    try db.exec("CREATE TABLE items (n INTEGER, label TEXT);");

    var insert = try db.prepare("INSERT INTO items (n, label) VALUES (?1, ?2);");
    defer insert.finalize();

    // First row: int64 + non-empty text.
    try insert.bindInt64(1, 42);
    try insert.bindText(2, "alpha");
    try std.testing.expectEqual(StepResult.done, try insert.step());

    // Second row via reset: NULL + empty text (must stay '', not NULL).
    try insert.reset();
    try insert.bindNull(1);
    try insert.bindText(2, "");
    try std.testing.expectEqual(StepResult.done, try insert.step());

    var query = try db.prepare("SELECT n, label FROM items ORDER BY rowid;");
    defer query.finalize();

    try std.testing.expectEqual(StepResult.row, try query.step());
    try std.testing.expect(!query.columnIsNull(0));
    try std.testing.expectEqual(@as(i64, 42), query.columnInt64(0));
    try std.testing.expectEqualStrings("alpha", query.columnText(1).?);

    try std.testing.expectEqual(StepResult.row, try query.step());
    try std.testing.expect(query.columnIsNull(0));
    try std.testing.expect(!query.columnIsNull(1));
    try std.testing.expectEqualStrings("", query.columnText(1).?);

    try std.testing.expectEqual(StepResult.done, try query.step());

    // Invalid SQL surfaces an error and populates errmsg.
    try std.testing.expectError(error.SqliteFailed, db.exec("NOT VALID SQL;"));
    try std.testing.expect(db.errorMessage().len > 0);
}
