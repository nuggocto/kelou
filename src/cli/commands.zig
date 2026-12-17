const std = @import("std");

const task = @import("../core/task.zig");
const timer_mod = @import("../core/timer.zig");
const clock = @import("../platform/clock.zig");
const store = @import("../storage/store.zig");
const bar = @import("../waybar/display.zig");
const waybar = @import("../waybar/json.zig");

const OpenOptions = store.OpenOptions;
const Store = store.Store;
const CommandError = store.Error || std.Io.Dir.AccessError;

pub const StatusFormat = enum {
    plain,
    waybar,
};

const FilePresence = enum {
    present,
    missing,
};

pub fn status(
    io: std.Io,
    db_path: [:0]const u8,
    time_source: clock.Clock,
    format: StatusFormat,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    const presence = checkDatabaseExists(io, db_path) catch |err| {
        return failStatus(stdout, stderr, db_path, err, waybar.access_error_reason, format);
    };
    if (presence == .missing) return 0;

    var db = Store.open(db_path, .read_only, .{}) catch |err| switch (err) {
        error.SchemaMissing => return 0,
        else => return failStatus(
            stdout,
            stderr,
            db_path,
            err,
            waybar.errorReason(err),
            format,
        ),
    };
    defer db.close();

    var title_buf: [task.max_title_bytes]u8 = undefined;
    const loaded = db.load(&title_buf) catch |err| {
        return failStatus(stdout, stderr, db_path, err, waybar.errorReason(err), format);
    };

    if (loaded.snapshot.timer == .idle) return 0;
    var note_buf: [task.max_note_bytes]u8 = undefined;
    const latest_note = if (format == .waybar and loaded.snapshot.current != null)
        db.latestNote(loaded.snapshot.current.?, &note_buf) catch |err| {
            return failStatus(stdout, stderr, db_path, err, waybar.errorReason(err), format);
        }
    else
        null;

    // SQLite may have waited for a writer. Sample time after the last read.
    const now_ms = time_source.nowMs();
    const state = timer_mod.stateAt(loaded.snapshot.timer, now_ms);
    const remaining_ms = timer_mod.remainingMs(loaded.snapshot.timer, now_ms);
    const title = loaded.currentTitle(&title_buf);
    var bar_buf: [bar.max_text_len]u8 = undefined;
    const display = bar.render(&bar_buf, state, remaining_ms, title);

    switch (format) {
        .plain => {
            writeLine(stdout, display.text) catch |err| {
                return failOutput(stderr, err);
            };
        },
        .waybar => {
            var tip_buf: [waybar.max_tooltip_bytes]u8 = undefined;
            const tooltip = waybar.formatTooltip(&tip_buf, title, latest_note);
            var line_buf: [waybar.max_line_bytes]u8 = undefined;
            const line = waybar.formatLine(&line_buf, display, tooltip) catch unreachable;
            writeBytes(stdout, line) catch |err| {
                return failOutput(stderr, err);
            };
        },
    }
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

fn writeBytes(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(bytes);
    try writer.flush();
}

fn writeLine(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(text);
    try writer.writeByte('\n');
    try writer.flush();
}

fn failOutput(stderr: *std.Io.Writer, err: std.Io.Writer.Error) u8 {
    stderr.print("kelou: failed to write output: {s}\n", .{@errorName(err)}) catch {};
    stderr.flush() catch {};
    return 1;
}

fn failStatus(
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    db_path: []const u8,
    err: CommandError,
    waybar_reason: []const u8,
    format: StatusFormat,
) u8 {
    if (format == .waybar) {
        var line_buf: [waybar.max_line_bytes]u8 = undefined;
        const line = waybar.formatError(&line_buf, waybar_reason) catch unreachable;
        writeBytes(stdout, line) catch {};
    }
    writeDbError(stderr, db_path, err);
    return 1;
}

pub fn writeDbError(stderr: *std.Io.Writer, db_path: []const u8, err: CommandError) void {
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

const test_support = @import("../test_support.zig");

test "status and toggle on missing or empty file exit 0 silently and create nothing" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_000_000;
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&ob);
    var err = std.Io.Writer.fixed(&eb);

    try std.testing.expectEqual(
        @as(u8, 0),
        status(std.testing.io, path, clock.Clock.fixed(&now_ms), .plain, &out, &err),
    );
    try std.testing.expectEqual(
        @as(u8, 0),
        toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
    );
    try std.testing.expectEqualStrings("", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
    try std.testing.expectEqual(@as(usize, 0), try test_support.countDirEntries(tmp.dir));

    // Empty unmigrated file (user_version 0) is also treated as idle.
    const empty = try tmp.dir.createFile(std.testing.io, "kelou.db", .{});
    empty.close(std.testing.io);
    try std.testing.expectEqual(
        @as(u8, 0),
        status(std.testing.io, path, clock.Clock.fixed(&now_ms), .plain, &out, &err),
    );
    try std.testing.expectEqual(
        @as(u8, 0),
        toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
    );
    try std.testing.expectEqualStrings("", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
}

test "status and toggle handle running, paused, resumed, expired, SchemaTooNew, and Busy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);

    const now_ms: i64 = 1_700_000_500_000;
    const start_ms = now_ms - 378_000;
    {
        var db = try Store.open(path, .create, .{ .clock = clock.Clock.fixed(&start_ms) });
        defer db.close();
        _ = try db.addTask("Fix nav", clock.Clock.fixed(&start_ms));
        _ = try db.apply(.start_focus, clock.Clock.fixed(&start_ms));
    }

    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;

    // Running -> toggle pause -> toggle resume -> expired no-op.
    {
        var out = std.Io.Writer.fixed(&ob);
        var err = std.Io.Writer.fixed(&eb);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, clock.Clock.fixed(&now_ms), .plain, &out, &err),
        );
        try std.testing.expectEqualStrings("18:42 · Fix nav\n", out.buffered());
        try std.testing.expectEqual(
            @as(u8, 0),
            toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
        );
        const resume_ms = now_ms + 60_000;
        out = std.Io.Writer.fixed(&ob);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, clock.Clock.fixed(&resume_ms), .plain, &out, &err),
        );
        try std.testing.expectEqualStrings("Paused · 18:42 · Fix nav\n", out.buffered());
        try std.testing.expectEqual(
            @as(u8, 0),
            toggle(std.testing.io, path, clock.Clock.fixed(&resume_ms), .{}, &err),
        );
        const exp_ms = resume_ms + 20 * timer_mod.ms_per_minute;
        out = std.Io.Writer.fixed(&ob);
        try std.testing.expectEqual(
            @as(u8, 0),
            status(std.testing.io, path, clock.Clock.fixed(&exp_ms), .plain, &out, &err),
        );
        try std.testing.expectEqualStrings("Time's up · Fix nav\n", out.buffered());
        try std.testing.expectEqual(
            @as(u8, 0),
            toggle(std.testing.io, path, clock.Clock.fixed(&exp_ms), .{}, &err),
        );
        try std.testing.expectEqualStrings("", err.buffered());
    }

    // Busy lock -> exit 1 with busy message.
    {
        var locker = try Store.open(path, .read_write, .{ .busy_timeout_ms = 50 });
        defer locker.close();
        try locker.db.exec("BEGIN IMMEDIATE;");
        defer locker.db.exec("ROLLBACK;") catch {};
        var err = std.Io.Writer.fixed(&eb);
        const clk = clock.Clock.fixed(&now_ms);
        const rc = toggle(std.testing.io, path, clk, .{ .busy_timeout_ms = 20 }, &err);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expectEqualStrings(
            "kelou: the database is busy; try again\n",
            err.buffered(),
        );
    }

    // Newer schema -> exit 1 with out-of-date message.
    {
        var db = try Store.open(path, .read_write, .{});
        defer db.close();
        try db.db.exec("PRAGMA user_version = 99;");
    }
    var out = std.Io.Writer.fixed(&ob);
    var err = std.Io.Writer.fixed(&eb);
    const want_new = "kelou: this kelou is older than the database; update kelou\n";
    try std.testing.expectEqual(
        @as(u8, 1),
        status(std.testing.io, path, clock.Clock.fixed(&now_ms), .plain, &out, &err),
    );
    try std.testing.expectEqualStrings(want_new, err.buffered());
    out = std.Io.Writer.fixed(&ob);
    err = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(
        @as(u8, 1),
        status(std.testing.io, path, clock.Clock.fixed(&now_ms), .waybar, &out, &err),
    );
    try std.testing.expectEqualStrings(
        "{\"text\":\"Kelou: binary is out of date\"," ++
            "\"tooltip\":\"binary is out of date\",\"class\":[\"error\"]}\n",
        out.buffered(),
    );
    try std.testing.expectEqualStrings(want_new, err.buffered());
    err = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(
        @as(u8, 1),
        toggle(std.testing.io, path, clock.Clock.fixed(&now_ms), .{}, &err),
    );
    try std.testing.expectEqualStrings(want_new, err.buffered());
}

test "one-shot status reads the clock after loading the timer and Waybar note" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.dbPath(std.testing.allocator, &tmp, "kelou.db");
    defer std.testing.allocator.free(path);
    const t: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t);
    var db = try Store.open(path, .create, .{ .clock = clk });
    defer db.close();
    const id = try db.addTask("Deadline", clk);

    // A write at the instant the clock is sampled makes an early read observable.
    const Probe = struct {
        other: *Store,
        note_id: store.NoteId,
        deadline: i64,

        fn nowMs(ctx: *const anyopaque) i64 {
            const p: *const @This() = @ptrCast(@alignCast(ctx));
            _ = p.other.apply(.stop, clock.Clock.fixed(&p.deadline)) catch unreachable;
            p.other.deleteNote(p.note_id, t) catch unreachable;
            return p.deadline;
        }
    };
    for ([_]StatusFormat{ .plain, .waybar }) |format| {
        const note_id = try db.addNote(id, t, "Before clock", clk);
        const started = try db.apply(.start_focus, clk);
        const probe = Probe{ .other = &db, .note_id = note_id, .deadline = started.changed.snapshot.timer.running.deadline_ms };
        const at_deadline = clock.Clock{ .ctx = &probe, .now_ms_fn = Probe.nowMs };
        var ob: [512]u8 = undefined;
        var eb: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&ob);
        var err = std.Io.Writer.fixed(&eb);
        try std.testing.expectEqual(@as(u8, 0), status(std.testing.io, path, at_deadline, format, &out, &err));
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Time's up") != null);
        if (format == .waybar) try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Before clock") != null);
    }
}
