//! Owns the loaded tasks, active form and selection. Reloads keep each list with its arena.

const std = @import("std");
const vaxis = @import("vaxis");
const linux = std.os.linux;

const task = @import("../core/task.zig");
const timer = @import("../core/timer.zig");
const transition = @import("../core/transition.zig");
const clock = @import("../platform/clock.zig");
const localtime = @import("../platform/localtime.zig");
const paths = @import("../platform/paths.zig");
const database_file = @import("../storage/database_file.zig");
const store = @import("../storage/store.zig");

const keymap = @import("keymap.zig");
const quotes = @import("quotes.zig");
const settings = @import("settings.zig");
const formatting = @import("view/formatting.zig");
const footer = @import("view/hints.zig");
const geometry = @import("view/layout.zig");
const screen = @import("view/model.zig");
const navigation = @import("view/selection.zig");

comptime {
    std.debug.assert(keymap.key_enter == vaxis.Key.enter);
    std.debug.assert(keymap.key_escape == vaxis.Key.escape);
    std.debug.assert(keymap.key_up == vaxis.Key.up);
    std.debug.assert(keymap.key_down == vaxis.Key.down);
}

pub const Mode = enum {
    main,
    new_task,
    edit_title,
    edit_settings,
    confirm_delete,
    notes,
    confirm_delete_note,
    history,
};

const TaskTarget = struct {
    id: transition.TaskId,
    created_at_ms: i64,
};

const NoteTarget = struct {
    id: store.NoteId,
    updated_at_ms: i64,
};

pub const NoteEditAction = union(enum) {
    add: TaskTarget,
    edit: NoteTarget,
};

pub const KeyResult = union(enum) {
    none,
    quit,
    note_editor: NoteEditAction,
};

const Notes = struct {
    arena: std.heap.ArenaAllocator,
    task: ?TaskTarget = null,
    title_buf: [task.max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    items: []store.NoteRow = &.{},
    rows: [screen.max_notes_items]navigation.Window = undefined,
    truncated: bool = false,
    index: usize = 0,
    scroll: usize = 0,
    line_offset: usize = 0,
    confirm_delete: ?NoteTarget = null,
};

const History = struct {
    arena: std.heap.ArenaAllocator,
    rows: []store.TaskRow = &.{},
    groups: []formatting.HistoryGroup = &.{},
    truncated: bool = false,
    index: usize = 0,
    scroll: usize = 0,
};

pub const AppState = struct {
    io: std.Io,
    time_source: clock.Clock,
    calendar: localtime.LocalTime,
    allocator: std.mem.Allocator,

    dir_path: [:0]const u8,
    db_path: [:0]const u8,
    db: ?store.Store = null,
    db_id: ?database_file.FileId = null,
    list_arena: std.heap.ArenaAllocator,
    last_data_version: i64 = 0,
    last_day_number: i64 = 0,

    title_buf: [task.max_title_bytes]u8 = undefined,
    loaded: store.Loaded = .{
        .snapshot = .{ .timer = .idle, .current = null },
        .durations = timer.Durations.defaults,
        .title_len = null,
        .current_created_at_ms = null,
    },
    last_note_buf: [task.max_note_bytes]u8 = undefined,
    last_note_len: ?usize = null,

    todo: []store.TaskRow = &.{},
    todo_truncated: bool = false,
    done_today: []store.TaskRow = &.{},
    done_today_truncated: bool = false,
    selection: navigation.Selection = .{},

    terminal_focused: bool = true,
    mode: Mode = .main,
    title_input: vaxis.widgets.TextInput,
    edit_task: ?TaskTarget = null,
    original_title_buf: [task.max_title_bytes]u8 = undefined,
    original_title_len: usize = 0,
    confirm_delete: ?TaskTarget = null,

    notes: Notes,
    history: History,
    settings: settings.Form,

    quotes_path: ?[]const u8,
    quotes_display_path: []const u8,
    quote_line_buf: [paths.max_path_bytes + 32]u8 = undefined,
    quote_line_len: usize = 0,
    quote_loaded_day: ?i64 = null,

    dyn_msg_buf: [std.fs.max_path_bytes + 64]u8 = undefined,
    dyn_msg_len: usize = 0,
    message: ?[]const u8 = null,

    pub const Options = struct {
        dir_path: [:0]const u8,
        db_path: [:0]const u8,
        quotes_path: ?[]const u8 = null,
        quotes_display_path: []const u8 = "~/.config/kelou/quotes.txt",
        time_source: clock.Clock,
        calendar: localtime.LocalTime,
    };

    /// The paths and time sources are borrowed for the lifetime of the app.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, options: Options) !AppState {
        var self: AppState = .{
            .io = io,
            .time_source = options.time_source,
            .calendar = options.calendar,
            .allocator = allocator,
            .dir_path = options.dir_path,
            .db_path = options.db_path,
            .list_arena = std.heap.ArenaAllocator.init(allocator),
            .notes = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .history = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .quotes_path = options.quotes_path,
            .quotes_display_path = options.quotes_display_path,
            .title_input = vaxis.widgets.TextInput.init(allocator),
            .settings = settings.Form.init(allocator),
        };
        errdefer self.deinit();
        self.db = try store.Store.open(
            self.db_path,
            .create,
            .{ .clock = self.time_source },
        );
        self.db_id = statPresentId(self.db_path);
        try self.reload();
        return self;
    }

    pub fn deinit(self: *AppState) void {
        if (self.db) |*db| {
            db.close();
            self.db = null;
        }
        self.list_arena.deinit();
        self.notes.arena.deinit();
        self.history.arena.deinit();
        self.title_input.deinit();
        self.settings.deinit();
    }

    pub fn activeDb(self: *AppState) ?*store.Store {
        return if (self.db) |*db| db else null;
    }

    fn requireDb(self: *AppState) ?*store.Store {
        return self.activeDb() orelse {
            self.setStaticMessage("Database unavailable");
            return null;
        };
    }

    pub fn hasDatabaseChanged(self: *const AppState) bool {
        if (self.db == null) return true;
        const expected = self.db_id orelse return true;
        const st = database_file.statDatabase(self.db_path) catch return true;
        return switch (st) {
            .missing => true,
            .present => |id| id.dev != expected.dev or id.ino != expected.ino,
        };
    }

    pub fn reopenDatabase(self: *AppState) void {
        if (self.db) |*db| {
            db.close();
            self.db = null;
        }
        self.db_id = null;

        self.mode = .main;
        self.edit_task = null;
        self.confirm_delete = null;
        self.notes.task = null;
        self.notes.confirm_delete = null;
        self.notes.items = &.{};
        self.notes.truncated = false;
        self.notes.line_offset = 0;
        self.history.rows = &.{};
        self.history.groups = &.{};
        self.history.truncated = false;

        _ = ensurePrivateDataDir(self.io, self.dir_path) catch {
            self.setStaticMessage("Could not access data directory");
            return;
        };
        const new_db = store.Store.open(
            self.db_path,
            .create,
            .{ .clock = self.time_source },
        ) catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.db = new_db;
        self.db_id = statPresentId(self.db_path);
        self.reload() catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.setStaticMessage("Database changed on disk; reloaded");
    }

    pub fn currentTitle(self: *const AppState) ?[]const u8 {
        return self.loaded.currentTitle(&self.title_buf);
    }

    pub fn latestNote(self: *const AppState) ?[]const u8 {
        const len = self.last_note_len orelse return null;
        return self.last_note_buf[0..len];
    }

    pub fn notesTitle(self: *const AppState) []const u8 {
        return self.notes.title_buf[0..self.notes.title_len];
    }

    fn rememberTitle(self: *AppState, title: []const u8) void {
        @memcpy(self.original_title_buf[0..title.len], title);
        self.original_title_len = title.len;
    }

    fn originalTitle(self: *const AppState) []const u8 {
        return self.original_title_buf[0..self.original_title_len];
    }

    fn leaveNotesView(self: *AppState, msg: ?[]const u8) void {
        self.mode = .main;
        self.notes.task = null;
        self.notes.confirm_delete = null;
        self.notes.items = &.{};
        self.notes.truncated = false;
        self.notes.line_offset = 0;
        self.setStaticMessage(msg);
    }

    pub fn setStaticMessage(self: *AppState, msg: ?[]const u8) void {
        self.dyn_msg_len = 0;
        self.message = msg;
    }

    pub fn setDynamicMessage(self: *AppState, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.dyn_msg_buf, fmt, args) catch {
            self.setStaticMessage("Error");
            return;
        };
        self.dyn_msg_len = written.len;
        self.message = null;
    }

    pub fn activeMessage(self: *const AppState) ?[]const u8 {
        if (self.dyn_msg_len > 0) return self.dyn_msg_buf[0..self.dyn_msg_len];
        return self.message;
    }

    pub fn isDeleteConfirm(self: *const AppState) bool {
        return self.mode == .confirm_delete or self.mode == .confirm_delete_note;
    }

    fn reload(self: *AppState) !void {
        // An error replaces the prompt, so a later 'y' must not confirm a deletion.
        errdefer switch (self.mode) {
            .confirm_delete_note => {
                self.mode = .notes;
                self.notes.confirm_delete = null;
            },
            .confirm_delete => {
                self.mode = .main;
                self.confirm_delete = null;
            },
            else => {},
        };
        const db = self.activeDb() orelse return error.CantOpen;
        // Read data_version before loading so a commit in between leaves
        // last_data_version behind and triggers a reload on the next check.
        const version = try db.dataVersion();
        var next_title_buf: [task.max_title_bytes]u8 = undefined;
        const next_loaded = try db.load(&next_title_buf);

        var next_note_buf: [task.max_note_bytes]u8 = undefined;
        const next_note = if (next_loaded.snapshot.current) |id|
            try db.latestNote(id, &next_note_buf)
        else
            null;

        const now_ms = self.time_source.nowMs();
        const day_num = self.calendar.dayNumber(now_ms);
        const day_start = self.calendar.dayStartMs(now_ms);
        const next_midnight = self.calendar.nextMidnightMs(now_ms);

        // Reset the list arena on every reload; clear slices if a query fails
        // so we never hold dangling pointers into reset memory.
        self.todo = &.{};
        self.todo_truncated = false;
        self.done_today = &.{};
        self.done_today_truncated = false;
        _ = self.list_arena.reset(.retain_capacity);
        const arena_alloc = self.list_arena.allocator();

        const raw_todo = try db.listTodo(arena_alloc, screen.max_todo_items + 1);
        const capped_todo = capSlice(store.TaskRow, raw_todo, screen.max_todo_items, .first);
        const raw_done = try db.listCompletedBetween(
            arena_alloc,
            day_start,
            next_midnight,
            screen.max_done_today_items + 1,
        );
        const capped_done = capSlice(store.TaskRow, raw_done, screen.max_done_today_items, .first);

        self.title_buf = next_title_buf;
        self.loaded = next_loaded;
        self.last_note_len = if (next_note) |note| blk: {
            @memcpy(self.last_note_buf[0..note.len], note);
            break :blk note.len;
        } else null;
        self.todo = capped_todo.items;
        self.todo_truncated = capped_todo.truncated;
        self.done_today = capped_done.items;
        self.done_today_truncated = capped_done.truncated;

        const sel = self.selected();
        if (self.confirm_delete) |pending| {
            if (sel == null or sel.?.id != pending.id or sel.?.created_at_ms != pending.created_at_ms or
                !std.mem.eql(u8, sel.?.title, self.originalTitle()))
            {
                self.mode = .main;
                self.confirm_delete = null;
                self.setStaticMessage(storeErrorMessage(error.TaskChanged));
            }
        }

        if (self.quote_loaded_day == null or self.quote_loaded_day.? != day_num) {
            self.loadQuoteForDay(day_num);
        }

        if (self.mode == .notes or self.mode == .confirm_delete_note) {
            try self.reloadNotes();
        } else if (self.mode == .history) {
            try self.reloadHistory();
        }
        self.last_data_version = version;
        self.last_day_number = day_num;
    }

    pub fn quoteLine(self: *const AppState) []const u8 {
        return self.quote_line_buf[0..self.quote_line_len];
    }

    fn loadQuoteForDay(self: *AppState, day_num: i64) void {
        self.quote_loaded_day = day_num;
        var qbuf: [quotes.max_line_bytes]u8 = undefined;
        const result: quotes.LoadResult = if (self.quotes_path) |path|
            quotes.loadForDay(self.io, path, day_num, &qbuf)
        else
            .missing_or_empty;

        const line = switch (result) {
            .quote => |text| std.fmt.bufPrint(&self.quote_line_buf, "{s}", .{text}),
            .too_large => std.fmt.bufPrint(
                &self.quote_line_buf,
                "{s}",
                .{quotes.too_large_warning},
            ),
            .missing_or_empty => std.fmt.bufPrint(
                &self.quote_line_buf,
                "Add quotes to {s}",
                .{self.quotes_display_path},
            ),
        } catch "";
        self.quote_line_len = line.len;
    }

    fn reloadHistory(self: *AppState) !void {
        const db = self.activeDb() orelse return error.CantOpen;
        const now_ms = self.time_source.nowMs();
        const day_start = @max(@as(i64, 0), self.calendar.dayStartMs(now_ms));
        const today_day = self.calendar.dayNumber(now_ms);

        self.history.rows = &.{};
        self.history.groups = &.{};
        self.history.truncated = false;
        _ = self.history.arena.reset(.retain_capacity);
        const arena_alloc = self.history.arena.allocator();

        const raw_rows = try db.listCompletedBetween(
            arena_alloc,
            0,
            day_start,
            screen.max_history_items + 1,
        );
        const capped = capSlice(store.TaskRow, raw_rows, screen.max_history_items, .first);
        const groups = try formatting.groupHistoryByDay(
            arena_alloc,
            capped.items,
            self.calendar,
            today_day,
        );

        self.history.rows = capped.items;
        self.history.groups = groups;
        self.history.truncated = capped.truncated;
        clampListCursor(self.history.rows.len, &self.history.index, &self.history.scroll);
    }

    fn reloadNotes(self: *AppState) !void {
        const db = self.activeDb() orelse return error.CantOpen;
        const target = self.notes.task orelse return;
        const selected_id = if (self.notes.items.len > 0) self.notes.items[self.notes.index].id else null;
        self.notes.items = &.{};
        self.notes.truncated = false;
        _ = self.notes.arena.reset(.retain_capacity);

        if (!try db.hasTask(target.id, target.created_at_ms)) {
            self.leaveNotesView("That task no longer exists");
            return;
        }

        const raw_notes = try db.listNotes(
            self.notes.arena.allocator(),
            target.id,
            screen.max_notes_items + 1,
        );
        const capped = capSlice(store.NoteRow, raw_notes, screen.max_notes_items, .last);
        self.notes.items = capped.items;
        // Each range excludes the blank line separating adjacent notes.
        var start: usize = 0;
        for (self.notes.items, 0..) |note, i| {
            const end = start + std.mem.count(u8, note.body, "\n") + 1;
            self.notes.rows[i] = .{ .start = start, .end = end };
            start = end + 1;
        }
        self.notes.truncated = capped.truncated;
        // Another window may have shifted the rows or pushed this note out of the list.
        if (selected_id) |id| {
            for (self.notes.items, 0..) |note, index| {
                if (note.id == id) {
                    self.notes.index = index;
                    break;
                }
            } else self.notes.line_offset = 0;
        }
        clampListCursor(self.notes.items.len, &self.notes.index, &self.notes.scroll);
        if (self.notes.confirm_delete) |pending| {
            if (self.notes.items.len == 0 or self.notes.items[self.notes.index].id != pending.id or
                self.notes.items[self.notes.index].updated_at_ms != pending.updated_at_ms)
            {
                self.mode = .notes;
                self.notes.confirm_delete = null;
                self.setStaticMessage(storeErrorMessage(error.NoteChanged));
            }
        }
    }

    pub fn reloadOrReport(self: *AppState) void {
        self.reload() catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
        };
    }

    fn selected(self: *AppState) ?navigation.SelectedTask {
        return self.selection.resolve(
            self.loaded.snapshot.current,
            self.currentTitle(),
            self.loaded.current_created_at_ms,
            self.todo,
        );
    }

    fn requireSelected(self: *AppState) ?navigation.SelectedTask {
        return self.selected() orelse {
            self.setStaticMessage("No task selected");
            return null;
        };
    }

    fn moveSelection(self: *AppState, delta: i2) void {
        self.selection.move(
            delta,
            self.loaded.snapshot.current,
            self.currentTitle(),
            self.todo,
        );
        self.setStaticMessage(null);
    }

    /// Keep polling static views so external writes and midnight still trigger a redraw.
    pub fn syncOnTick(self: *AppState, layout: geometry.LayoutKind) bool {
        if (self.hasDatabaseChanged()) {
            self.reopenDatabase();
            return true;
        }
        const db = self.activeDb() orelse return true;
        const version = db.dataVersion() catch return true;
        const day_num = self.calendar.dayNumber(self.time_source.nowMs());
        if (version != self.last_data_version or day_num != self.last_day_number) {
            self.reloadOrReport();
            return true;
        }
        return switch (self.mode) {
            .notes, .confirm_delete_note, .history => false,
            else => self.loaded.snapshot.timer == .running or
                (layout == .full and self.loaded.motion_enabled and self.terminal_focused),
        };
    }

    fn applyOutcome(self: *AppState, outcome: transition.Outcome) void {
        switch (outcome) {
            .changed => {
                self.setStaticMessage(null);
                self.reloadOrReport();
            },
            .no_op => self.setStaticMessage(null),
            .refused => |reason| {
                self.setStaticMessage(switch (reason) {
                    .stop_focus_first => "Stop focus first",
                    .no_current_task => "Pick a task first",
                });
            },
        }
    }

    fn applyAction(self: *AppState, action: transition.Action) void {
        const db = self.requireDb() orelse return;
        const outcome = db.apply(action, self.time_source) catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.applyOutcome(outcome);
    }

    fn applyTaskAction(
        self: *AppState,
        action: transition.Action,
        expected_created_at_ms: i64,
    ) void {
        const db = self.requireDb() orelse return;
        const outcome = db.applyToTask(
            action,
            expected_created_at_ms,
            self.time_source,
        ) catch |err| {
            if (err == error.TaskChanged) self.reloadOrReport();
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.applyOutcome(outcome);
    }

    pub fn handleKey(self: *AppState, key: vaxis.Key, win_width: u16, win_height: u16) !KeyResult {
        if (key.matches('c', .{ .ctrl = true })) return .quit;

        return switch (self.mode) {
            .main => self.handleMainKey(key),
            .new_task, .edit_title => try self.handleTitleInputKey(key),
            .edit_settings => try self.handleSettingsInputKey(key),
            .confirm_delete => self.handleConfirmDeleteKey(key),
            .notes => self.handleNotesKey(key, win_width, win_height),
            .confirm_delete_note => self.handleConfirmDeleteNoteKey(key),
            .history => self.handleHistoryKey(key),
        };
    }

    fn handleMainKey(self: *AppState, key: vaxis.Key) KeyResult {
        const mods: keymap.Modifiers = .{
            .shift = key.mods.shift,
            .ctrl = key.mods.ctrl,
            .alt = key.mods.alt,
            .super = key.mods.super,
        };
        const cmd = keymap.mapKey(key.codepoint, mods) orelse return .none;

        switch (cmd) {
            .quit => return .quit,
            .move_down => self.moveSelection(1),
            .move_up => self.moveSelection(-1),
            .select_current => {
                const sel = self.selected() orelse return .none;
                if (!sel.is_current) {
                    self.applyTaskAction(.{ .switch_task = sel.id }, sel.created_at_ms);
                }
            },
            .new_task => {
                self.title_input.clearRetainingCapacity();
                self.setStaticMessage(null);
                self.mode = .new_task;
            },
            .edit_title => {
                const sel = self.requireSelected() orelse return .none;
                self.title_input.clearRetainingCapacity();
                self.title_input.insertSliceAtCursor(sel.title) catch {
                    self.setStaticMessage("Out of memory");
                    return .none;
                };
                self.edit_task = .{ .id = sel.id, .created_at_ms = sel.created_at_ms };
                self.rememberTitle(sel.title);
                self.setStaticMessage(null);
                self.mode = .edit_title;
            },
            .mark_done => {
                const sel = self.requireSelected() orelse return .none;
                self.applyTaskAction(.{ .mark_done = sel.id }, sel.created_at_ms);
            },
            .delete_task => {
                const sel = self.requireSelected() orelse return .none;
                var pbuf: [formatting.max_delete_prompt_bytes]u8 = undefined;
                self.setDynamicMessage("{s}", .{formatting.formatDeletePrompt(&pbuf, sel.title)});
                self.rememberTitle(sel.title);
                self.confirm_delete = .{ .id = sel.id, .created_at_ms = sel.created_at_ms };
                self.mode = .confirm_delete;
            },
            .open_notes => {
                const sel = self.requireSelected() orelse return .none;
                self.notes.task = .{ .id = sel.id, .created_at_ms = sel.created_at_ms };
                @memcpy(self.notes.title_buf[0..sel.title.len], sel.title);
                self.notes.title_len = sel.title.len;
                self.notes.index = 0;
                self.notes.scroll = 0;
                self.notes.line_offset = 0;
                self.mode = .notes;
                self.setStaticMessage(null);
                self.reloadNotes() catch |err| {
                    self.leaveNotesView(storeErrorMessage(err));
                };
            },
            .open_history => {
                self.history.index = 0;
                self.history.scroll = 0;
                self.mode = .history;
                self.setStaticMessage(null);
                self.reloadHistory() catch |err| {
                    self.mode = .main;
                    self.setStaticMessage(storeErrorMessage(err));
                };
            },
            .space => self.applyAction(.space),
            .pause_resume => self.applyAction(.toggle),
            .start_break => self.applyAction(.start_break),
            .stop => self.applyAction(.stop),
            .open_settings => self.openSettingsForm(),
            .toggle_motion => self.toggleMotion(),
        }
        return .none;
    }

    fn handleConfirmDeleteKey(self: *AppState, key: vaxis.Key) KeyResult {
        const target = self.confirm_delete;
        self.confirm_delete = null;
        self.setStaticMessage(null);
        self.mode = .main;

        if (isConfirmYes(key)) {
            if (target) |t| {
                self.applyTaskAction(.{ .delete_task = .{
                    .id = t.id,
                    .expected_title = self.originalTitle(),
                } }, t.created_at_ms);
            }
        }
        return .none;
    }

    fn handleNotesKey(
        self: *AppState,
        key: vaxis.Key,
        win_width: u16,
        win_height: u16,
    ) KeyResult {
        if (key.mods.alt or key.mods.super or key.mods.ctrl) return .none;
        const target = self.notes.task orelse {
            self.mode = .main;
            return .none;
        };

        switch (key.codepoint) {
            keymap.key_escape, 'q', 'Q' => {
                self.leaveNotesView(null);
                self.reloadOrReport();
            },
            'j', 'J', keymap.key_down, 'k', 'K', keymap.key_up => {
                const delta: i2 = switch (key.codepoint) {
                    'j', 'J', keymap.key_down => 1,
                    else => -1,
                };
                const hints = footer.fitNotesHints(geometry.subviewFooterWidth(win_width, win_height));
                const frame = geometry.subviewFrame(win_width, win_height, hints.height());
                const visible_rows: usize = geometry.subviewListEnd(frame, self.notes.truncated) -|
                    frame.list_start;
                const selected_lines: usize = if (self.notes.items.len > 0)
                    self.notes.rows[self.notes.index].end - self.notes.rows[self.notes.index].start
                else
                    0;
                navigation.stepNoteCursor(
                    &self.notes.index,
                    &self.notes.line_offset,
                    self.notes.items.len,
                    selected_lines,
                    visible_rows,
                    delta,
                );
                self.setStaticMessage(null);
            },
            'a', 'A' => {
                self.setStaticMessage(null);
                return .{ .note_editor = .{ .add = target } };
            },
            'e', 'E' => {
                if (self.notes.items.len == 0) {
                    self.setStaticMessage("No note selected");
                    return .none;
                }
                self.setStaticMessage(null);
                const note = self.notes.items[self.notes.index];
                return .{ .note_editor = .{ .edit = .{
                    .id = note.id,
                    .updated_at_ms = note.updated_at_ms,
                } } };
            },
            'x', 'X' => {
                if (self.notes.items.len == 0) {
                    self.setStaticMessage("No note selected");
                    return .none;
                }
                const note = self.notes.items[self.notes.index];
                self.notes.confirm_delete = .{ .id = note.id, .updated_at_ms = note.updated_at_ms };
                self.setStaticMessage("Delete note? y/n");
                self.mode = .confirm_delete_note;
            },
            else => {},
        }
        return .none;
    }

    fn handleConfirmDeleteNoteKey(self: *AppState, key: vaxis.Key) KeyResult {
        const target = self.notes.confirm_delete;
        self.notes.confirm_delete = null;
        self.setStaticMessage(null);
        self.mode = .notes;

        if (isConfirmYes(key)) {
            if (target) |t| {
                const db = self.requireDb() orelse return .none;
                db.deleteNote(t.id, t.updated_at_ms) catch |err| {
                    if (err == error.NoteChanged) self.reloadOrReport();
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.reloadOrReport();
            }
        }
        return .none;
    }

    fn handleHistoryKey(self: *AppState, key: vaxis.Key) KeyResult {
        if (key.mods.alt or key.mods.super or key.mods.ctrl) return .none;

        switch (key.codepoint) {
            keymap.key_escape, 'q', 'Q' => {
                self.mode = .main;
                self.setStaticMessage(null);
                self.reloadOrReport();
            },
            'j', 'J', keymap.key_down => {
                if (self.history.rows.len > 0 and
                    self.history.index + 1 < self.history.rows.len)
                {
                    self.history.index += 1;
                }
                self.setStaticMessage(null);
            },
            'k', 'K', keymap.key_up => {
                self.history.index -|= 1;
                self.setStaticMessage(null);
            },
            keymap.key_enter => {
                if (self.history.rows.len == 0) return .none;
                const db = self.requireDb() orelse return .none;
                const target = self.history.rows[self.history.index];
                db.reopenTask(target.id, target.created_at_ms) catch |err| {
                    if (err == error.TaskChanged) self.reloadOrReport();
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.setStaticMessage(null);
                self.reloadOrReport();
            },
            else => {},
        }
        return .none;
    }

    fn openSettingsForm(self: *AppState) void {
        self.settings.open(self.loaded) catch return;
        self.setStaticMessage(null);
        self.mode = .edit_settings;
    }

    fn toggleMotion(self: *AppState) void {
        const db = self.requireDb() orelse return;
        const next = db.toggleMotion() catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.reload() catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.setStaticMessage(if (next) "Motion on" else "Motion off");
    }

    fn handleTitleInputKey(self: *AppState, key: vaxis.Key) !KeyResult {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.edit_task = null;
            self.mode = .main;
            self.setStaticMessage(null);
            return .none;
        }
        if (key.matches(vaxis.Key.tab, .{})) return .none;

        if (key.matches(vaxis.Key.enter, .{})) {
            const raw = try self.title_input.toOwnedContents(self.allocator);
            defer self.allocator.free(raw);

            const valid = task.validateTitle(raw) catch |err| {
                self.setStaticMessage(titleErrorMessage(err));
                return .none;
            };

            const db = self.requireDb() orelse return .none;
            if (self.mode == .new_task) {
                _ = db.addTask(valid, self.time_source) catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.mode = .main;
                self.setStaticMessage(null);
                self.reloadOrReport();
            } else {
                const target = self.edit_task orelse {
                    self.mode = .main;
                    self.setStaticMessage("No task selected");
                    return .none;
                };
                db.renameTask(
                    target.id,
                    target.created_at_ms,
                    self.originalTitle(),
                    valid,
                ) catch |err| {
                    if (err == error.TaskChanged) {
                        self.edit_task = null;
                        self.mode = .main;
                        self.reloadOrReport();
                    }
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.edit_task = null;
                self.mode = .main;
                self.setStaticMessage(null);
                self.reloadOrReport();
            }
            return .none;
        }

        try self.title_input.update(.{ .key_press = key });
        return .none;
    }

    fn handleSettingsInputKey(self: *AppState, key: vaxis.Key) !KeyResult {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.mode = .main;
            self.setStaticMessage(null);
            return .none;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const edited = self.settings.read(self.allocator) catch |err| switch (err) {
                error.InvalidMinutes => {
                    self.setStaticMessage(storeErrorMessage(error.InvalidDuration));
                    return .none;
                },
                else => return err,
            };
            const db = self.requireDb() orelse return .none;
            db.setSettings(self.settings.original, edited) catch |err| {
                if (err == error.SettingsChanged) {
                    self.mode = .main;
                    self.reloadOrReport();
                }
                self.setStaticMessage(storeErrorMessage(err));
                return .none;
            };
            self.mode = .main;
            self.setStaticMessage(null);
            self.reloadOrReport();
            return .none;
        }

        try self.settings.update(key);
        return .none;
    }
};

pub fn ensurePrivateDataDir(io: std.Io, dir_path: [:0]const u8) !?[]const u8 {
    if (std.fs.path.dirname(dir_path)) |parent| {
        if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);
    }

    // Create Kelou's own directory as 0700. The 0700 directory gates access,
    // so kelou.db inside it does not need its own chmod.
    const mk_rc = linux.mkdirat(linux.AT.FDCWD, dir_path.ptr, 0o700);
    switch (linux.errno(mk_rc)) {
        .SUCCESS => return null,
        .EXIST => {},
        else => try std.Io.Dir.cwd().createDirPath(io, dir_path),
    }

    var st: linux.Statx = undefined;
    const st_rc = linux.statx(linux.AT.FDCWD, dir_path.ptr, 0, .{ .MODE = true }, &st);
    if (linux.errno(st_rc) != .SUCCESS) {
        return "Could not check data directory permissions";
    }
    if (st.mode & 0o077 == 0) return null;

    const ch_rc = linux.fchmodat(linux.AT.FDCWD, dir_path.ptr, 0o700);
    if (linux.errno(ch_rc) != .SUCCESS) {
        return "Could not set data directory permissions to 0700";
    }
    return null;
}

fn statPresentId(db_path: [:0]const u8) ?database_file.FileId {
    const st = database_file.statDatabase(db_path) catch return null;
    return switch (st) {
        .present => |id| id,
        .missing => null,
    };
}

fn capSlice(comptime T: type, items: []T, limit: usize, keep: enum { first, last }) struct {
    items: []T,
    truncated: bool,
} {
    if (items.len <= limit) return .{ .items = items, .truncated = false };
    return .{
        .items = if (keep == .last) items[items.len - limit ..] else items[0..limit],
        .truncated = true,
    };
}

fn clampListCursor(len: usize, index: *usize, scroll: *usize) void {
    if (len == 0) {
        index.* = 0;
        scroll.* = 0;
    } else if (index.* >= len) {
        index.* = len - 1;
    }
}

fn isConfirmYes(key: vaxis.Key) bool {
    return !key.mods.ctrl and !key.mods.alt and !key.mods.super and
        (key.codepoint == 'y' or key.codepoint == 'Y');
}

fn titleErrorMessage(err: task.TitleError) []const u8 {
    return switch (err) {
        error.Empty => "Title cannot be empty",
        error.TooLong => "Title must be at most 256 bytes",
        error.ControlChar => "Title cannot contain control characters",
        error.InvalidUtf8 => "Title must be valid UTF-8",
    };
}

const ReloadError = store.Error || std.mem.Allocator.Error;

pub fn storeErrorMessage(err: ReloadError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.Empty,
        error.TooLong,
        error.ControlChar,
        error.InvalidUtf8,
        => |title_err| titleErrorMessage(title_err),
        error.InvalidDuration => "Durations must be whole minutes from 1 to 180",
        error.TaskChanged => "That task changed in another window",
        error.SettingsChanged => "Settings changed in another window. Press t to try again",
        error.TaskNotFound => "That task no longer exists",
        error.TaskCompleted => "That task is already done",
        error.DuplicateTitle => "Already in your list",
        error.NoteChanged => "That note changed in another window",
        error.Busy => "Database is busy; try again",
        error.SchemaTooNew => "This kelou is older than the database",
        error.Corrupt, error.CorruptState => "Database is damaged",
        else => "Database error",
    };
}

const test_support = @import("../test_support.zig");

const TestApp = struct {
    const test_now_ms: i64 = 1_700_000_000_000;
    const utc_offset: i32 = 0;

    tmp: std.testing.TmpDir,
    dir_path: [:0]u8,
    db_path: [:0]u8,
    app: AppState,

    fn init(allocator: std.mem.Allocator) !TestApp {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const dir_path = try test_support.dbPath(allocator, &tmp, "kelou");
        errdefer allocator.free(dir_path);

        const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/kelou.db", .{dir_path}, 0);
        errdefer allocator.free(db_path);

        _ = try ensurePrivateDataDir(std.testing.io, dir_path);
        var app = try AppState.init(std.testing.io, allocator, .{
            .dir_path = dir_path,
            .db_path = db_path,
            .time_source = clock.Clock.fixed(&test_now_ms),
            .calendar = localtime.LocalTime.fixedOffset(&utc_offset),
        });
        errdefer app.deinit();

        return .{
            .tmp = tmp,
            .dir_path = dir_path,
            .db_path = db_path,
            .app = app,
        };
    }

    fn deinit(self: *TestApp, allocator: std.mem.Allocator) void {
        self.app.deinit();
        allocator.free(self.db_path);
        allocator.free(self.dir_path);
        self.tmp.cleanup();
    }
};

test "note selection and pending deletion follow the note across external changes" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    const app = &ctx.app;
    var other = try store.Store.open(ctx.db_path, .read_write, .{});
    defer other.close();
    const t: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t);
    const id = try other.addTask("Notes", clk);
    const a = try other.addNote(id, t, "Alpha", clk);
    const b = try other.addNote(id, t, "Bravo", clk);
    const c = try other.addNote(id, t, "Charlie", clk);
    try std.testing.expect(app.syncOnTick(.full));
    _ = try app.handleKey(.{ .codepoint = 'n' }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = 'j' }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);

    try other.deleteNote(a, t);
    try std.testing.expect(app.syncOnTick(.full));
    try std.testing.expectEqual(b, app.notes.items[app.notes.index].id);
    _ = try app.handleKey(.{ .codepoint = 'y' }, 80, 24);
    try std.testing.expectEqual(@as(usize, 1), app.notes.items.len);
    try std.testing.expectEqual(c, app.notes.items[0].id);

    _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);
    const later = t + 1;
    try other.editNote(c, t, "Revised", clock.Clock.fixed(&later));
    try std.testing.expect(app.syncOnTick(.full));
    try std.testing.expectEqual(Mode.notes, app.mode);
    try std.testing.expectEqualStrings("Revised", app.notes.items[app.notes.index].body);

    _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);
    try other.deleteNote(c, later);
    try std.testing.expect(app.syncOnTick(.full));
    try std.testing.expectEqual(Mode.notes, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.notes.items.len);
}

test "a reload error cancels a task or note deletion when it replaces the prompt" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    const app = &ctx.app;
    const db = app.activeDb().?;
    const t: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t);
    const id = try db.addTask("Keep", clk);
    _ = try db.addNote(id, t, "Keep this too", clk);
    try app.reload();

    for ([_]Mode{ .main, .notes }) |mode| {
        if (mode == .notes) _ = try app.handleKey(.{ .codepoint = 'n' }, 80, 24);
        _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);
        try std.testing.expect(app.isDeleteConfirm());
        try db.db.exec("PRAGMA user_version = 99;");
        app.reloadOrReport();
        try db.db.exec(std.fmt.comptimePrint("PRAGMA user_version = {d};", .{store.schema_version}));
        _ = try app.handleKey(.{ .codepoint = 'y' }, 80, 24);
        try std.testing.expect(try db.hasTask(id, t));
        var buf: [task.max_note_bytes]u8 = undefined;
        try std.testing.expect((try db.latestNote(id, &buf)) != null);
    }
}

test "motion toggles use the saved setting even before the next refresh" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    var other = try store.Store.open(ctx.db_path, .read_write, .{});
    defer other.close();
    try std.testing.expect(!try other.toggleMotion());
    ctx.app.toggleMotion();
    var buf: [task.max_title_bytes]u8 = undefined;
    try std.testing.expect((try other.load(&buf)).motion_enabled);
    try std.testing.expectEqualStrings("Motion on", ctx.app.activeMessage().?);
}

test "midnight moves a completed task from Done today to History without a database write" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    const app = &ctx.app;
    const midnight = app.calendar.nextMidnightMs(app.time_source.nowMs());
    var now_ms = midnight - 1;
    app.time_source = clock.Clock.fixed(&now_ms);

    const db = app.activeDb().?;
    const id = try db.addTask("Review", app.time_source);
    _ = try db.apply(.{ .mark_done = id }, app.time_source);
    try app.reload();
    try std.testing.expectEqual(@as(usize, 1), app.done_today.len);
    _ = try app.handleKey(.{ .codepoint = 'h' }, 80, 24);
    try std.testing.expectEqual(@as(usize, 0), app.history.rows.len);

    now_ms = midnight;
    try std.testing.expect(app.syncOnTick(.full));
    try std.testing.expectEqual(@as(usize, 0), app.done_today.len);
    try std.testing.expectEqual(@as(usize, 1), app.history.rows.len);
    try std.testing.expectEqual(id, app.history.rows[0].id);
    try std.testing.expectEqualStrings("Yesterday", app.history.groups[0].heading());
}

test "Tab in a new title leaves the typed text intact" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    const app = &ctx.app;

    _ = try app.handleKey(.{ .codepoint = 'a' }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = 'A', .text = "A" }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = vaxis.Key.tab, .text = "\t" }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = 'B', .text = "B" }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = vaxis.Key.enter }, 80, 24);

    try std.testing.expectEqualStrings("AB", app.currentTitle() orelse return error.MissingTask);
}

fn sendSettingsAscii(app: *AppState, text: []const u8) !void {
    for (text, 0..) |ch, i| {
        _ = try app.handleSettingsInputKey(.{
            .codepoint = ch,
            .text = text[i .. i + 1],
        });
    }
}

test "settings form keeps typed fields intact after invalid save" {
    const allocator = std.testing.allocator;
    var ctx = try TestApp.init(allocator);
    defer ctx.deinit(allocator);

    ctx.app.openSettingsForm();
    try std.testing.expectEqual(Mode.edit_settings, ctx.app.mode);

    // Clear default "25" in Focus and type "200", leaving Break at "5".
    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.backspace });
    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.backspace });
    try sendSettingsAscii(&ctx.app, "200");

    // Pressing Enter twice must keep the form open and never double the fields.
    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.enter });
    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.enter });

    try std.testing.expectEqual(Mode.edit_settings, ctx.app.mode);

    const focus_text = try ctx.app.settings.focus_input.toOwnedContents(allocator);
    defer allocator.free(focus_text);
    const rest_text = try ctx.app.settings.rest_input.toOwnedContents(allocator);
    defer allocator.free(rest_text);
    try std.testing.expectEqualStrings("200", focus_text);
    try std.testing.expectEqualStrings("5", rest_text);

    // Stored durations remain untouched in memory and on disk.
    try std.testing.expectEqual(timer.Durations.defaults, ctx.app.loaded.durations);
    var ro = try store.Store.open(ctx.db_path, .read_only, .{});
    defer ro.close();
    var title_buf: [task.max_title_bytes]u8 = undefined;
    const disk = try ro.load(&title_buf);
    try std.testing.expectEqual(timer.Durations.defaults, disk.durations);
}

test "settings form saves valid durations and closes" {
    const allocator = std.testing.allocator;
    var ctx = try TestApp.init(allocator);
    defer ctx.deinit(allocator);

    ctx.app.openSettingsForm();

    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.backspace });
    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.backspace });
    try sendSettingsAscii(&ctx.app, "30");

    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.tab });
    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.backspace });
    try sendSettingsAscii(&ctx.app, "10");

    _ = try ctx.app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.enter });

    try std.testing.expectEqual(Mode.main, ctx.app.mode);
    const expected = try timer.Durations.initMinutes(30, 10);
    try std.testing.expectEqual(expected, ctx.app.loaded.durations);

    var ro = try store.Store.open(ctx.db_path, .read_only, .{});
    defer ro.close();
    var title_buf: [task.max_title_bytes]u8 = undefined;
    const disk = try ro.load(&title_buf);
    try std.testing.expectEqual(expected, disk.durations);
}

test "task deletion rejects renames and completion before and after a refresh" {
    for ([_]bool{ false, true }) |refresh| {
        var ctx = try TestApp.init(std.testing.allocator);
        defer ctx.deinit(std.testing.allocator);
        const app = &ctx.app;
        var other = try store.Store.open(ctx.db_path, .read_write, .{});
        defer other.close();
        const t: i64 = 1_700_000_000_000;
        const clk = clock.Clock.fixed(&t);
        const id = try other.addTask("Original", clk);
        _ = try other.addNote(id, t, "Keep this", clk);
        try app.reload();

        for ([_]bool{ false, true }) |complete| {
            _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);
            try std.testing.expect(app.isDeleteConfirm());
            if (complete) {
                _ = try other.applyToTask(.{ .mark_done = id }, t, clk);
            } else {
                try other.renameTask(id, t, "Original", "Revised");
            }
            if (refresh) {
                try std.testing.expect(app.syncOnTick(.full));
                try std.testing.expectEqual(Mode.main, app.mode);
            }
            _ = try app.handleKey(.{ .codepoint = 'y' }, 80, 24);
            var buf: [task.max_note_bytes]u8 = undefined;
            try std.testing.expectEqualStrings("Keep this", (try other.latestNote(id, &buf)).?);
            if (!complete) try std.testing.expectEqualStrings("Revised", app.currentTitle().?);
        }
    }
}

test "settings merge independent edits even if the form has seen a refresh" {
    for ([_]bool{ false, true }) |refresh| {
        var ctx = try TestApp.init(std.testing.allocator);
        defer ctx.deinit(std.testing.allocator);
        const app = &ctx.app;
        var other = try store.Store.open(ctx.db_path, .read_write, .{});
        defer other.close();
        app.openSettingsForm();
        try other.setSettings(.{}, .{ .rest_minutes = 10, .southern_seasons = true });
        if (refresh) try std.testing.expect(app.syncOnTick(.full));
        app.settings.focus_input.clearRetainingCapacity();
        try sendSettingsAscii(app, "30");
        _ = try app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.enter });

        try std.testing.expectEqual(Mode.main, app.mode);
        var buf: [task.max_title_bytes]u8 = undefined;
        const saved = try other.load(&buf);
        try std.testing.expectEqual(try timer.Durations.initMinutes(30, 10), saved.durations);
        try std.testing.expect(saved.southern_seasons);
    }
}

test "conflicting settings saves report the conflict and apply no partial edits" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    const app = &ctx.app;
    var other = try store.Store.open(ctx.db_path, .read_write, .{});
    defer other.close();
    app.openSettingsForm();
    try other.setSettings(.{}, .{ .focus_minutes = 35 });
    app.settings.focus_input.clearRetainingCapacity();
    try sendSettingsAscii(app, "30");
    app.settings.southern = true;
    _ = try app.handleSettingsInputKey(.{ .codepoint = vaxis.Key.enter });

    try std.testing.expectEqual(Mode.main, app.mode);
    try std.testing.expectEqualStrings(storeErrorMessage(error.SettingsChanged), app.activeMessage().?);
    try std.testing.expectEqual(try timer.Durations.initMinutes(35, 5), app.loaded.durations);
    try std.testing.expect(!app.loaded.southern_seasons);
}

test "a note shortened in another window no longer traps the cursor in its old lines" {
    var ctx = try TestApp.init(std.testing.allocator);
    defer ctx.deinit(std.testing.allocator);
    const app = &ctx.app;
    var other = try store.Store.open(ctx.db_path, .read_write, .{});
    defer other.close();
    const t: i64 = 1_700_000_000_000;
    const clk = clock.Clock.fixed(&t);
    const id = try other.addTask("Review", clk);
    const breaks: [40]u8 = @splat('\n');
    const first = try other.addNote(id, t, "Line" ++ breaks ++ "End", clk);
    const second = try other.addNote(id, t, "Next", clk);
    try app.reload();
    _ = try app.handleKey(.{ .codepoint = 'n' }, 80, 24);
    _ = try app.handleKey(.{ .codepoint = 'j' }, 80, 24);
    try std.testing.expectEqual(first, app.notes.items[app.notes.index].id);

    const later = t + 1;
    try other.editNote(first, t, "Short", clock.Clock.fixed(&later));
    try std.testing.expect(app.syncOnTick(.full));
    _ = try app.handleKey(.{ .codepoint = 'j' }, 80, 24);
    try std.testing.expectEqual(second, app.notes.items[app.notes.index].id);
}
