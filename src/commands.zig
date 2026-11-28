const std = @import("std");
const bar = @import("bar.zig");
const clock = @import("clock.zig");
const store = @import("store.zig");
const task = @import("task.zig");
const test_support = @import("test_support.zig");
const timer_mod = @import("timer.zig");

const OpenOptions = store.OpenOptions;
const Store = store.Store;
const CommandError = store.Error || std.Io.Dir.AccessError;

const FilePresence = enum {
    present,
    missing,
};

pub fn status(
    io: std.Io,
    db_path: [:0]const u8,
    now_ms: i64,
    open_options: OpenOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    const presence = checkDatabaseExists(io, db_path) catch |err| {
        writeDbError(stderr, db_path, err);
        return 1;
    };
    if (presence == .missing) return 0;

    var db = Store.open(db_path, .read_only, open_options) catch |err| switch (err) {
        error.SchemaMissing => return 0,
        else => {
            writeDbError(stderr, db_path, err);
            return 1;
        },
    };
    defer db.close();

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const loaded = db.load(&title_buf) catch |err| {
        writeDbError(stderr, db_path, err);
        return 1;
    };

    const state = timer_mod.stateAt(loaded.snapshot.timer, now_ms);
    const remaining_ms = timer_mod.remainingMs(loaded.snapshot.timer, now_ms);
    var bar_buf: [bar.max_text_len]u8 = undefined;
    const display = bar.render(
        &bar_buf,
        state,
        remaining_ms,
        loaded.currentTitle(&title_buf),
    );

    if (display.text.len == 0) return 0;

    writeLine(stdout, display.text) catch return 1;
    return 0;
}

pub fn toggle(
    io: std.Io,
    db_path: [:0]const u8,
    time_source: clock.Clock,
    open_options: OpenOptions,
    stderr: *std.Io.Writer,
) u8 {
    const presence = checkDatabaseExists(io, db_path) catch |err| {
        writeDbError(stderr, db_path, err);
        return 1;
    };
    if (presence == .missing) return 0;

    var db = Store.open(db_path, .read_write, open_options) catch |err| switch (err) {
        error.SchemaMissing => return 0,
        else => {
            writeDbError(stderr, db_path, err);
            return 1;
        },
    };
    defer db.close();

    _ = db.apply(.toggle, time_source) catch |err| {
        writeDbError(stderr, db_path, err);
        return 1;
    };
    return 0;
}

fn checkDatabaseExists(io: std.Io, db_path: []const u8) std.Io.Dir.AccessError!FilePresence {
    std.Io.Dir.cwd().access(io, db_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    return .present;
}

fn writeLine(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(text);
    try writer.writeByte('\n');
    try writer.flush();
}

fn writeDbError(stderr: *std.Io.Writer, db_path: []const u8, err: CommandError) void {
    const write_res = switch (err) {
        error.SchemaTooOld => stderr.writeAll(
            "kelou: open kelou to upgrade the database\n",
        ),
        error.SchemaTooNew => stderr.writeAll(
            "kelou: this kelou is older than the database; update kelou\n",
        ),
        error.Busy => stderr.writeAll(
            "kelou: the database is busy; try again\n",
        ),
        error.Corrupt, error.CorruptState => stderr.print(
            "kelou: the database at {s} is damaged\n",
            .{db_path},
        ),
        else => stderr.print(
            "kelou: cannot read the database at {s}: {s}\n",
            .{ db_path, @errorName(err) },
        ),
    };
    write_res catch return;
    stderr.flush() catch {};
}

test "status and toggle on missing file exit 0, print nothing, and create nothing" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_000_000;

    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var err = std.Io.Writer.fixed(&err_buf);

    try std.testing.expectEqual(
        @as(u8, 0),
        status(std.testing.io, path, now_ms, .{}, &out, &err),
    );
    try std.testing.expectEqualStrings("", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());

    try std.testing.expectEqual(
        @as(u8, 0),
        toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
    );
    try std.testing.expectEqualStrings("", err.buffered());
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));
}

test "status and toggle treat an empty unmigrated file as idle and exit 0" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const empty_file = try tmp.dir.createFile(std.testing.io, "kelou.db", .{});
    empty_file.close(std.testing.io);

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_000_000;
    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var err = std.Io.Writer.fixed(&err_buf);

    try std.testing.expectEqual(
        @as(u8, 0),
        status(std.testing.io, path, now_ms, .{}, &out, &err),
    );
    try std.testing.expectEqualStrings("", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());

    try std.testing.expectEqual(
        @as(u8, 0),
        toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
    );
    try std.testing.expectEqualStrings("", err.buffered());
}

test "status and toggle follow running, paused, resumed, and expired states" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_500_000;
    const start_ms = now_ms - 378_000;

    {
        var db = try Store.open(path, .create, .{});
        defer db.close();

        const task_id = try db.createTask("Fix keyboard navigation");
        _ = try db.apply(.{ .switch_task = task_id }, clock.Clock.fixed(&start_ms));
        _ = try db.apply(.start_focus, clock.Clock.fixed(&start_ms));
    }

    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;

    // Running at 18:42 remaining.
    {
        var out = std.Io.Writer.fixed(&out_buf);
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, now_ms, .{}, &out, &err),
        );
        try std.testing.expectEqualStrings("18:42 · Fix keyboard navigation\n", out.buffered());
        try std.testing.expectEqualStrings("", err.buffered());
    }

    // First toggle pauses.
    {
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
        );
        try std.testing.expectEqualStrings("", err.buffered());
    }
    {
        var out = std.Io.Writer.fixed(&out_buf);
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, now_ms + 60_000, .{}, &out, &err),
        );
        try std.testing.expectEqualStrings(
            "Paused · 18:42 · Fix keyboard navigation\n",
            out.buffered(),
        );
        try std.testing.expectEqualStrings("", err.buffered());
    }

    // Second toggle resumes.
    const resume_ms = now_ms + 60_000;
    {
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            toggle(std.testing.io, path, clock.Clock.fixed(&resume_ms), .{}, &err),
        );
        try std.testing.expectEqualStrings("", err.buffered());
    }
    {
        var out = std.Io.Writer.fixed(&out_buf);
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, resume_ms, .{}, &out, &err),
        );
        try std.testing.expectEqualStrings("18:42 · Fix keyboard navigation\n", out.buffered());
        try std.testing.expectEqualStrings("", err.buffered());
    }

    // Expired prints Time's up, and toggle is a no-op with exit 0.
    const expired_ms = resume_ms + 20 * timer_mod.ms_per_minute;
    {
        var out = std.Io.Writer.fixed(&out_buf);
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, expired_ms, .{}, &out, &err),
        );
        try std.testing.expectEqualStrings(
            "Time's up · Fix keyboard navigation\n",
            out.buffered(),
        );
        try std.testing.expectEqualStrings("", err.buffered());
    }
    {
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 0),
            toggle(std.testing.io, path, clock.Clock.fixed(&expired_ms), .{}, &err),
        );
        try std.testing.expectEqualStrings("", err.buffered());
    }
}

test "status and toggle report SchemaTooNew and Busy errors with exit 1" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const now_ms: i64 = 1_700_000_000_000;

    // SchemaTooNew
    const future_path = try test_support.dbPath(std.testing.allocator, &tmp, "future.db");
    defer std.testing.allocator.free(future_path);
    {
        var db = try Store.open(future_path, .create, .{});
        defer db.close();
        try db.db.exec("PRAGMA user_version = 99;");
    }

    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    const want_new = "kelou: this kelou is older than the database; update kelou\n";

    {
        var out = std.Io.Writer.fixed(&out_buf);
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 1),
            status(std.testing.io, future_path, now_ms, .{}, &out, &err),
        );
        try std.testing.expectEqualStrings("", out.buffered());
        try std.testing.expectEqualStrings(want_new, err.buffered());
    }
    {
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 1),
            toggle(std.testing.io, future_path, clock.Clock.fixed(&now_ms), .{}, &err),
        );
        try std.testing.expectEqualStrings(want_new, err.buffered());
    }

    // Busy lock
    const busy_path = try test_support.dbPath(std.testing.allocator, &tmp, "busy.db");
    defer std.testing.allocator.free(busy_path);

    var locker = try Store.open(busy_path, .create, .{ .busy_timeout_ms = 50 });
    defer locker.close();

    try locker.db.exec("BEGIN IMMEDIATE;");
    defer locker.db.exec("ROLLBACK;") catch {};

    {
        var err = std.Io.Writer.fixed(&err_buf);
        try std.testing.expectEqual(
            @as(u8, 1),
            toggle(
                std.testing.io,
                busy_path,
                clock.Clock.fixed(&now_ms),
                .{ .busy_timeout_ms = 20 },
                &err,
            ),
        );
        try std.testing.expectEqualStrings(
            "kelou: the database is busy; try again\n",
            err.buffered(),
        );
    }
}
