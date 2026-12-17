//! The TUI driven through a pseudo-terminal.
//!
//! These tests check what reaches the terminal for whole user flows. The
//! exact hint lists, wrapping, and truncation rules have unit tests in the
//! view module.

const std = @import("std");
const kelou = @import("kelou");
const process = @import("process.zig");
const pty = @import("pty.zig");

const Store = kelou.store.Store;
const test_support = kelou.test_support;

test "TUI under PTY adds task, starts focus, agrees with status, quits, and reopens" {
    const linux = std.os.linux;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    // Stub editor writes a note into the temp file passed as $1.
    const stub_path = try std.fmt.allocPrint(allocator, "{s}/stub-editor.sh", .{data_home});
    defer allocator.free(stub_path);
    {
        const f = try tmp.dir.createFile(std.testing.io, "stub-editor.sh", .{
            .permissions = .fromMode(0o755),
        });
        defer f.close(std.testing.io);
        const script = "#!/bin/sh\nprintf 'Next: check Tab\\n' > \"$1\"\n";
        try f.writeStreamingAll(std.testing.io, script);
    }

    // Avoid spaces so libvaxis does not compress blank-screen spaces into CSI cursor moves.
    const title = "Ship-TUI";
    const second = "Next-Todo";
    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .visual = stub_path });
        defer session.deinit();

        try session.waitFor("No current task");
        try std.testing.expect(std.mem.indexOf(u8, session.output.items, "\x1b]2;Kelou\x1b\\") != null);

        var dir_buf: [kelou.paths.max_path_bytes]u8 = undefined;
        const dir_path = try kelou.paths.dataDir(&dir_buf, .{ .xdg_data_home = data_home });
        var dir_st: linux.Statx = undefined;
        const st_rc = linux.statx(linux.AT.FDCWD, dir_path.ptr, 0, .{ .MODE = true }, &dir_st);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(st_rc));
        try std.testing.expectEqual(@as(u16, 0o700), dir_st.mode & 0o777);
        try session.send("a");
        try session.waitFor("New task");
        try session.send(title ++ "\r");
        try session.waitFor(title);
        try session.send(" ");
        try session.waitFor("Focus");

        // Adding a second task puts it in Todo without replacing Current.
        session.clearOutput();
        try session.send("a");
        try session.waitFor("New task");
        try session.send(second ++ "\r");
        try session.waitFor(second);

        const res = try process.runKelou(allocator, data_home, &.{"status"});
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expect(std.mem.endsWith(u8, res.stdout, " · " ++ title ++ "\n"));

        // Open notes, add one via stub VISUAL, return to main screen, then quit.
        session.clearOutput();
        try session.send("n");
        try session.waitFor("Notes");
        session.clearOutput();
        try session.send("a");
        try session.waitFor("Next:");
        session.clearOutput();
        try session.send("q");
        try session.waitFor("Next:");

        try session.send("Q");
        try session.expectCleanExit();
    }

    // Verify the note persisted for the Current task.
    {
        var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
        const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });
        var db = try Store.open(db_path, .read_only, .{});
        defer db.close();
        var tbuf: [kelou.task.max_title_bytes]u8 = undefined;
        const loaded = try db.load(&tbuf);
        var nbuf: [kelou.task.max_note_bytes]u8 = undefined;
        const note = try db.latestNote(loaded.snapshot.current.?, &nbuf);
        try std.testing.expectEqualStrings("Next: check Tab", note.?);
    }

    // Reopen existing DB and verify the Current task renders on the initial frame.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{});
        defer session.deinit();

        try session.waitFor(title);
        try session.waitFor("Focus");
        try session.send("q");
        try session.expectCleanExit();
    }
}

test "TUI leaves a note unchanged when the editor makes no edits" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    var path_buf: [kelou.paths.max_path_bytes]u8 = undefined;
    const db_path = try kelou.paths.databasePath(&path_buf, .{ .xdg_data_home = data_home });

    const t_a: i64 = 1_700_000_000_000;
    const t_b: i64 = 1_700_000_060_000;
    const clk_a = kelou.clock.Clock.fixed(&t_a);
    const clk_b = kelou.clock.Clock.fixed(&t_b);
    var task_id: kelou.transition.TaskId = undefined;
    var note_a_id: kelou.store.NoteId = undefined;
    var note_b_id: kelou.store.NoteId = undefined;
    {
        var db = try Store.open(db_path, .create, .{ .clock = clk_a });
        defer db.close();
        task_id = try db.addTask("Note-Order", clk_a);
        note_a_id = try db.addNote(task_id, t_a, "Old-note-A", clk_a);
        note_b_id = try db.addNote(task_id, t_a, "Newer-note-B", clk_b);
    }

    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .visual = "true" });
        defer session.deinit();

        try session.waitFor("Note-Order");

        session.clearOutput();
        try session.send("n");
        try session.waitFor("Old-note-A");

        session.clearOutput();
        try session.send("e");
        // runNoteEditor restores the window title and refreshes the notes view on exit.
        try session.waitFor("\x1b]2;Kelou\x1b\\");
        try session.waitFor("Old-note-A");

        session.clearOutput();
        try session.send("q");
        try session.waitFor("Ready");

        try session.send("Q");
        try session.expectCleanExit();
    }

    // Only the `kelou` data directory should remain; no temp note file left behind.
    try std.testing.expectEqual(@as(usize, 1), try test_support.countDirEntries(tmp.dir));

    var db = try Store.open(db_path, .read_only, .{});
    defer db.close();

    const notes = try db.listNotes(allocator, task_id, 10);
    defer kelou.store.freeNoteRows(allocator, notes);
    try std.testing.expectEqual(@as(usize, 2), notes.len);
    try std.testing.expectEqual(note_a_id, notes[0].id);
    try std.testing.expectEqual(t_a, notes[0].updated_at_ms);
    try std.testing.expectEqual(note_b_id, notes[1].id);
    try std.testing.expectEqual(t_b, notes[1].updated_at_ms);

    var nbuf: [kelou.task.max_note_bytes]u8 = undefined;
    const latest = try db.latestNote(task_id, &nbuf);
    try std.testing.expectEqualStrings("Newer-note-B", latest.?);
}

test "TUI uses the timer card at 80x24 and falls back to compact layout at 50x16" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    // At 80x24: add a task, start focus -> `╭─ Focus` card; stop with `s` -> `Ready`.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 80, .rows = 24 });
        defer session.deinit();

        try session.waitFor("Ready");
        try session.send("a");
        try session.waitFor("New task");
        try session.send("Card-Task\r");
        try session.waitFor("Card-Task");

        session.clearOutput();
        try session.send(" ");
        try session.waitFor("╭─");
        try session.waitFor("Focus");

        session.clearOutput();
        try session.send("s");
        try session.waitFor("Ready");

        try session.send("q");
        try session.expectCleanExit();
    }

    // At 50x16: falls back to the compact layout with the `Current` row.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 50, .rows = 16 });
        defer session.deinit();

        try session.waitFor("Current");
        try session.waitFor("Card-Task");

        try session.send("q");
        try session.expectCleanExit();
    }
}

test "TUI Settings persists Southern seasons across restart and Esc cancels changes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);

    // Open Settings, move to Seasons, switch to Southern with Right arrow, save, and quit.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{});
        defer session.deinit();

        try session.waitFor("Ready");

        session.clearOutput();
        try session.send("t");
        try session.waitFor("Northern");

        // Tab away after the change so libvaxis redraws the whole label.
        session.clearOutput();
        try session.send("\t\t\x1b[C\t");
        try session.waitFor("Southern");

        try session.send("\r");
        try session.send("q");
        try session.expectCleanExit();
    }

    // Reopen, check Southern persisted, switch to Northern then Esc to cancel, and quit.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{});
        defer session.deinit();

        try session.waitFor("Ready");

        session.clearOutput();
        try session.send("t");
        try session.waitFor("Southern");

        session.clearOutput();
        try session.send("\t\t\x1b[C\t");
        try session.waitFor("Northern");

        // Wait for the main footer before sending q so Esc cannot become Alt-q.
        session.clearOutput();
        try session.send("\x1b");
        try session.waitFor("history");
        try session.send("q");
        try session.expectCleanExit();
    }

    // Reopen again and verify Southern is still saved.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{});
        defer session.deinit();

        try session.waitFor("Ready");

        session.clearOutput();
        try session.send("t");
        try session.waitFor("Southern");

        try session.send("\x03");
        try session.expectCleanExit();
    }
}

test "TUI m key toggles motion, shows status message, and persists across restart" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    // Press `m`: shows `Motion off`, quit, and confirm `motion_enabled` is false in SQLite.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{});
        defer session.deinit();

        try session.waitFor("Ready");

        session.clearOutput();
        try session.send("m");
        try session.waitFor("Motion off");

        try session.send("q");
        try session.expectCleanExit();
    }

    var title_buf: [kelou.task.max_title_bytes]u8 = undefined;
    {
        var s = try Store.open(db_path, .read_only, .{});
        defer s.close();
        try std.testing.expect(!(try s.load(&title_buf)).motion_enabled);
    }

    // Reopen on the same database: motion stays off until `m` turns it back on.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{});
        defer session.deinit();

        try session.waitFor("Ready");

        {
            var s = try Store.open(db_path, .read_only, .{});
            defer s.close();
            try std.testing.expect(!(try s.load(&title_buf)).motion_enabled);
        }

        session.clearOutput();
        try session.send("m");
        try session.waitFor("Motion on");

        try session.send("q");
        try session.expectCleanExit();
    }

    {
        var s = try Store.open(db_path, .read_only, .{});
        defer s.close();
        try std.testing.expect((try s.load(&title_buf)).motion_enabled);
    }
}

test "TUI Notes shows breadcrumb and today timestamp; History shows breadcrumb, Yesterday, and checkmarks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    const lt = kelou.localtime.LocalTime.system;
    const today_start = lt.dayStartMs(now_ms);
    const yesterday_ms = today_start - 12 * kelou.localtime.ms_per_hour;
    const yesterday_created = yesterday_ms - kelou.localtime.ms_per_hour;

    var ts_buf: [kelou.view.max_note_timestamp_bytes]u8 = undefined;
    const want_ts = kelou.view.formatNoteTimestamp(&ts_buf, now_ms, now_ms, lt);
    try std.testing.expect(std.mem.startsWith(u8, want_ts, "today "));

    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&yesterday_created) });
        defer db.close();

        const old_id = try db.addTask("Yesterday-Done", kelou.clock.Clock.fixed(&yesterday_created));
        _ = try db.apply(.{ .mark_done = old_id }, kelou.clock.Clock.fixed(&yesterday_ms));

        const cur_id = try db.addTask("Bread-Task", kelou.clock.Clock.fixed(&now_ms));
        _ = try db.addNote(cur_id, now_ms, "First-note-body", kelou.clock.Clock.fixed(&now_ms));
    }

    var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 80, .rows = 24 });
    defer session.deinit();

    try session.waitFor("kelou");
    try session.waitFor("Bread-Task");

    // Open Notes: `kelou` stays at row 0 col 1 while `› Bread-Task › Notes`, `1 note`,
    // and the `today HH:MM` timestamp render.
    session.clearOutput();
    try session.send("n");
    try session.waitFor("Notes");

    // Request a full frame. In a differential update, the date can share
    // characters with the count, leaving only part of "1 note" on the wire.
    session.clearOutput();
    try session.resize(81, 24);
    try session.waitFor("›");
    try session.waitFor("Bread-Task");
    try session.waitFor("Notes");
    try session.waitFor("1 note");
    try session.waitFor(want_ts);
    try session.waitFor("First-note-body");

    // Leave Notes and open History: `› History`, `Yesterday`, `✓`, and the completed task render.
    session.clearOutput();
    try session.send("q");
    try session.waitFor("Ready");

    session.clearOutput();
    try session.send("h");
    try session.waitFor("›");
    try session.waitFor("History");
    try session.waitFor("Yesterday");
    try session.waitFor("✓");
    try session.waitFor("Yesterday-Done");

    session.clearOutput();
    try session.send("q");
    try session.waitFor("Ready");

    try session.send("q");
    try session.expectCleanExit();
}

test "TUI Notes at 60x20 ends a cut note line with an ellipsis and keeps its timestamp" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    const lt = kelou.localtime.LocalTime.system;
    var ts_buf: [kelou.view.max_note_timestamp_bytes]u8 = undefined;
    const want_ts = kelou.view.formatNoteTimestamp(&ts_buf, now_ms, now_ms, lt);

    // Keep the task title short so the breadcrumb needs no ellipsis; any `…` in
    // the Notes render must come from the cut note line.
    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        defer db.close();
        const cur_id = try db.addTask("Short", kelou.clock.Clock.fixed(&now_ms));
        _ = try db.addNote(
            cur_id,
            now_ms,
            "Long-note-line-that-must-truncate-before-the-timestamp-at-sixty-columns",
            kelou.clock.Clock.fixed(&now_ms),
        );
    }

    var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 60, .rows = 20 });
    defer session.deinit();

    try session.waitFor("Short");

    session.clearOutput();
    try session.send("n");
    try session.waitFor(want_ts);
    try session.waitFor("Long-note-line");
    try session.waitFor("…");
    try std.testing.expect(std.mem.indexOf(u8, session.output.items, "sixty-columns") == null);

    try session.send("\x03");
    try session.expectCleanExit();
}

test "TUI compact layout at 50x16 ends a cut Current title with an ellipsis and keeps state text" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        defer db.close();
        _ = try db.addTask(
            "Fix-keyboard-navigation-across-narrow-compact-terminals",
            kelou.clock.Clock.fixed(&now_ms),
        );
    }

    var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 50, .rows = 16 });
    defer session.deinit();

    try session.waitFor("Current");
    try session.waitFor("Idle");
    try session.waitFor("Fix-keyboard");
    try session.waitFor("…");
    try std.testing.expect(std.mem.indexOf(u8, session.output.items, "compact-terminals") == null);

    try session.send("q");
    try session.expectCleanExit();
}

test "TUI footer follows the timer state, and Notes, History, and Settings replace it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms = kelou.clock.nowMs(std.testing.io);
    {
        var db = try Store.open(db_path, .create, .{ .clock = kelou.clock.Clock.fixed(&now_ms) });
        defer db.close();
        _ = try db.addTask("Hint-Task", kelou.clock.Clock.fixed(&now_ms));
    }

    // The checks below use labels that only the footer prints. The idle ready
    // hint also says "Space", "focus", and "break", and one-letter keys match
    // almost any frame, so neither shows that the footer rendered.

    // 1. Idle at 80x24. The first frame paints every non-blank cell, and the
    // footer's state row comes before the row ending in `history`, so once
    // `history` arrives a missing `Space/p` means the idle footer is showing.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 80, .rows = 24 });
        defer session.deinit();

        try session.waitFor("settings");
        try session.waitFor("history");
        try std.testing.expect(std.mem.indexOf(u8, session.output.items, "Space/p") == null);

        // Notes and History show their own footers with `Esc/q back`.
        session.clearOutput();
        try session.send("n");
        try session.waitFor("Esc/q");
        try session.waitFor("back");
        try session.waitFor("Notes");

        session.clearOutput();
        try session.send("q");
        try session.waitFor("Ready");

        // Note: on row 23 col 8, Main's dim `move` already puts dim `e` where
        // History's dim `reopen` does, so libvaxis emits `r`, skips `e`, and emits `open`.
        session.clearOutput();
        try session.send("h");
        try session.waitFor("History");
        try session.waitFor("Enter");
        try session.waitFor("open");
        try session.waitFor("Esc/q");
        try session.waitFor("back");

        session.clearOutput();
        try session.send("q");
        try session.waitFor("Ready");

        // Start focus so the next launch paints the running-focus footer in
        // full. A differential update would skip the `Space` it shares with
        // the idle footer.
        session.clearOutput();
        try session.send(" ");
        try session.waitFor("Focus");

        try session.send("q");
        try session.expectCleanExit();
    }

    // 2. Running focus at 80x24: the state row offers pause and stop, and the
    // task row still ends in `history`.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 80, .rows = 24 });
        defer session.deinit();

        try session.waitFor("Space/p");
        try session.waitFor("pause");
        try session.waitFor("stop");
        try session.waitFor("history");

        try session.send("q");
        try session.expectCleanExit();
    }

    // 3. Settings at 60x20 swaps the main footer for its own keys. A resize
    // repaints every cell, so a main-screen hint still on screen would show up
    // in the output before Settings' last key, `Ctrl-C`.
    {
        var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 60, .rows = 20 });
        defer session.deinit();

        try session.waitFor("Hint-Task");

        try session.send("t");
        try session.waitFor("Northern");

        session.clearOutput();
        try session.resize(61, 20);
        try session.waitFor("Tab/↑↓");
        try session.waitFor("←/→/Space");
        try session.waitFor("cancel");
        try session.waitFor("Ctrl-C");
        try std.testing.expect(std.mem.indexOf(u8, session.output.items, "history") == null);

        try session.send("\x03");
        try session.expectCleanExit();
    }
}

test "Notes scrolls through a tall note to the next one and back to the first line" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try test_support.tempDirAbsPath(allocator, &tmp);
    defer allocator.free(data_home);
    try tmp.dir.createDir(std.testing.io, "kelou", .default_dir);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou/kelou.db", .{data_home}, 0);
    defer allocator.free(db_path);

    const now_ms: i64 = 1_700_000_000_000;
    const clk = kelou.clock.Clock.fixed(&now_ms);
    {
        var db = try Store.open(db_path, .create, .{ .clock = clk });
        defer db.close();
        const id = try db.addTask("Review", clk);
        const breaks: [31]u8 = @splat('\n');
        _ = try db.addNote(id, now_ms, "Beginning" ++ breaks ++ "Final-line", clk);
        _ = try db.addNote(id, now_ms, "SECOND", clk);
    }

    var session = try pty.Session.spawn(allocator, data_home, .{ .cols = 60, .rows = 20 });
    defer session.deinit();
    try session.waitFor("Review");
    session.clearOutput();
    try session.send("n");
    try session.waitFor("Beginning");
    const down: [32]u8 = @splat('j');
    try session.send(&down);
    try session.waitFor("Final-line");
    try session.waitFor("SECOND");
    session.clearOutput();
    try session.send("k");
    try session.waitFor("Beginning");
    try session.send("qq");
    try session.expectCleanExit();
}
