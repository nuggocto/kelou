const std = @import("std");
const linux = std.os.linux;
const vaxis = @import("vaxis");

const clock = @import("clock.zig");
const editor = @import("editor.zig");
const keymap = @import("keymap.zig");
const localtime = @import("localtime.zig");
const store = @import("store.zig");
const task = @import("task.zig");
const timer = @import("timer.zig");
const transition = @import("transition.zig");
const view = @import("view.zig");

comptime {
    std.debug.assert(keymap.key_enter == vaxis.Key.enter);
    std.debug.assert(keymap.key_escape == vaxis.Key.escape);
    std.debug.assert(keymap.key_up == vaxis.Key.up);
    std.debug.assert(keymap.key_down == vaxis.Key.down);
}

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    tick,
    quit,
};

const Mode = enum {
    main,
    new_task,
    edit_title,
    edit_durations,
    confirm_delete,
    notes,
    confirm_delete_note,
    history,
};

const DurationField = enum {
    focus,
    rest,
};

const KeyResult = union(enum) {
    none,
    quit,
    add_note: transition.TaskId,
    edit_note: struct {
        task_id: transition.TaskId,
        note_id: store.NoteId,
    },
};

const query_timeout = std.Io.Duration.fromMilliseconds(250);
const poll_interval_ms: i32 = 250;

/// Global eventfd descriptor written by SIGHUP/SIGTERM handlers (async-signal-safe).
var signal_event_fd: std.atomic.Value(i32) = .init(-1);

fn handleQuitSignal(_: std.posix.SIG) callconv(.c) void {
    const fd = signal_event_fd.load(.acquire);
    if (fd >= 0) {
        const one: u64 = 1;
        _ = linux.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
    }
}

fn writeEventFd(fd: std.posix.fd_t) void {
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
}

fn installSignalHandlers(event_fd: std.posix.fd_t) void {
    signal_event_fd.store(event_fd, .release);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handleQuitSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}

fn restoreSignalHandlers() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    signal_event_fd.store(-1, .release);
}

const HelperContext = struct {
    loop: *vaxis.Loop(Event),
    event_fd: std.posix.fd_t,
    stop_requested: std.atomic.Value(bool) = .init(false),
    quit_requested: std.atomic.Value(bool) = .init(false),
};

fn helperThreadMain(ctx: *HelperContext) void {
    while (!ctx.stop_requested.load(.acquire)) {
        var fds = [_]std.posix.pollfd{.{
            .fd = ctx.event_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};

        const ready = std.posix.poll(&fds, poll_interval_ms) catch continue;
        if (ready == 0) {
            _ = ctx.loop.tryPostEvent(.tick) catch {};
            continue;
        }

        if (fds[0].revents & std.posix.POLL.IN != 0) {
            var counter_buf: [8]u8 = undefined;
            _ = std.posix.read(ctx.event_fd, &counter_buf) catch {};
            if (ctx.stop_requested.load(.acquire)) break;
            // Record the quit request before posting so a full event queue
            // cannot drop a SIGHUP/SIGTERM shutdown.
            ctx.quit_requested.store(true, .release);
            _ = ctx.loop.tryPostEvent(.quit) catch {};
            break;
        }
    }
}

const AppState = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    db: *store.Store,
    list_arena: std.heap.ArenaAllocator,
    notes_arena: std.heap.ArenaAllocator,
    history_arena: std.heap.ArenaAllocator,
    last_data_version: i64 = 0,
    last_day_number: i64 = 0,
    title_buf: [task.max_title_bytes]u8 = undefined,
    loaded: store.Loaded = undefined,
    last_note_buf: [task.max_note_bytes]u8 = undefined,
    last_note_len: usize = 0,
    has_last_note: bool = false,
    todo: []store.TaskRow = &.{},
    done_today: []store.TaskRow = &.{},
    selection: view.Selection = .{},
    mode: Mode = .main,
    edit_task_id: ?transition.TaskId = null,
    confirm_delete_id: ?transition.TaskId = null,
    notes_task_id: ?transition.TaskId = null,
    notes_title_buf: [task.max_title_bytes]u8 = undefined,
    notes_title_len: usize = 0,
    notes: []store.NoteRow = &.{},
    note_index: usize = 0,
    note_scroll: usize = 0,
    confirm_delete_note_id: ?store.NoteId = null,
    history_rows: []store.TaskRow = &.{},
    history_groups: []view.HistoryGroup = &.{},
    history_index: usize = 0,
    history_scroll: usize = 0,
    dyn_msg_buf: [std.fs.max_path_bytes + 64]u8 = undefined,
    dyn_msg_len: usize = 0,
    message: ?[]const u8 = null,
    title_input: vaxis.widgets.TextInput,
    focus_input: vaxis.widgets.TextInput,
    rest_input: vaxis.widgets.TextInput,
    duration_field: DurationField = .focus,

    fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        db: *store.Store,
    ) !AppState {
        var self: AppState = .{
            .io = io,
            .allocator = allocator,
            .db = db,
            .list_arena = std.heap.ArenaAllocator.init(allocator),
            .notes_arena = std.heap.ArenaAllocator.init(allocator),
            .history_arena = std.heap.ArenaAllocator.init(allocator),
            .title_input = vaxis.widgets.TextInput.init(allocator),
            .focus_input = vaxis.widgets.TextInput.init(allocator),
            .rest_input = vaxis.widgets.TextInput.init(allocator),
        };
        errdefer self.deinit();
        try self.reload();
        return self;
    }

    fn deinit(self: *AppState) void {
        self.list_arena.deinit();
        self.notes_arena.deinit();
        self.history_arena.deinit();
        self.title_input.deinit();
        self.focus_input.deinit();
        self.rest_input.deinit();
    }

    fn currentTitle(self: *const AppState) ?[]const u8 {
        return self.loaded.currentTitle(&self.title_buf);
    }

    fn latestNote(self: *const AppState) ?[]const u8 {
        if (!self.has_last_note) return null;
        return self.last_note_buf[0..self.last_note_len];
    }

    fn notesTitle(self: *const AppState) []const u8 {
        return self.notes_title_buf[0..self.notes_title_len];
    }

    fn setStaticMessage(self: *AppState, msg: ?[]const u8) void {
        self.dyn_msg_len = 0;
        self.message = msg;
    }

    fn setDynamicMessage(self: *AppState, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.dyn_msg_buf, fmt, args) catch {
            self.setStaticMessage("Error");
            return;
        };
        self.dyn_msg_len = written.len;
        self.message = null;
    }

    fn activeMessage(self: *const AppState) ?[]const u8 {
        if (self.dyn_msg_len > 0) return self.dyn_msg_buf[0..self.dyn_msg_len];
        return self.message;
    }

    fn reload(self: *AppState) !void {
        // Read data_version before loading so a commit in between leaves
        // last_data_version behind and triggers a reload on the next check.
        const version = try self.db.dataVersion();
        var next_title_buf: [task.max_title_bytes]u8 = undefined;
        const next_loaded = try self.db.load(&next_title_buf);

        var next_note_buf: [task.max_note_bytes]u8 = undefined;
        var next_note_len: usize = 0;
        var next_has_note = false;
        if (next_loaded.snapshot.current) |cur_id| {
            if (try self.db.latestNote(cur_id, &next_note_buf)) |n| {
                next_note_len = n.len;
                next_has_note = true;
            }
        }

        const now_ms = clock.nowMs(self.io);
        const day_num = localtime.LocalTime.system.dayNumber(now_ms);
        const day_start = localtime.LocalTime.system.dayStartMs(now_ms);
        const next_midnight = localtime.LocalTime.system.nextMidnightMs(now_ms);

        // Reset the list arena on every reload; clear slices if a query fails
        // so we never hold dangling pointers into reset memory.
        self.todo = &.{};
        self.done_today = &.{};
        _ = self.list_arena.reset(.retain_capacity);
        const arena_alloc = self.list_arena.allocator();

        const next_todo = try self.db.listTodo(arena_alloc, view.max_todo_items);
        const next_done = try self.db.listCompletedBetween(
            arena_alloc,
            day_start,
            next_midnight,
            view.max_done_today_items,
        );

        self.title_buf = next_title_buf;
        self.loaded = next_loaded;
        if (next_has_note) {
            @memcpy(self.last_note_buf[0..next_note_len], next_note_buf[0..next_note_len]);
        }
        self.last_note_len = next_note_len;
        self.has_last_note = next_has_note;
        self.todo = next_todo;
        self.done_today = next_done;
        self.last_data_version = version;
        self.last_day_number = day_num;
        _ = self.selected();

        if (self.mode == .notes or self.mode == .confirm_delete_note) {
            try self.reloadNotes();
        } else if (self.mode == .history) {
            try self.reloadHistory();
        }
    }

    fn reloadHistory(self: *AppState) !void {
        const now_ms = clock.nowMs(self.io);
        const day_start = @max(@as(i64, 0), localtime.LocalTime.system.dayStartMs(now_ms));
        const today_year = localtime.civilFromDays(
            localtime.LocalTime.system.dayNumber(now_ms),
        ).year;

        self.history_rows = &.{};
        self.history_groups = &.{};
        _ = self.history_arena.reset(.retain_capacity);
        const arena_alloc = self.history_arena.allocator();

        const rows = try self.db.listCompletedBetween(
            arena_alloc,
            0,
            day_start,
            view.max_history_items,
        );
        const groups = try view.groupHistoryByDay(
            arena_alloc,
            rows,
            localtime.LocalTime.system,
            today_year,
        );

        self.history_rows = rows;
        self.history_groups = groups;
        if (self.history_rows.len == 0) {
            self.history_index = 0;
            self.history_scroll = 0;
        } else if (self.history_index >= self.history_rows.len) {
            self.history_index = self.history_rows.len - 1;
        }
    }

    fn reloadNotes(self: *AppState) !void {
        const tid = self.notes_task_id orelse return;
        self.notes = &.{};
        _ = self.notes_arena.reset(.retain_capacity);
        const next_notes = try self.db.listNotes(
            self.notes_arena.allocator(),
            tid,
            view.max_notes_items,
        );
        self.notes = next_notes;
        if (self.notes.len == 0) {
            self.note_index = 0;
            self.note_scroll = 0;
        } else if (self.note_index >= self.notes.len) {
            self.note_index = self.notes.len - 1;
        }
    }

    fn selected(self: *AppState) ?view.SelectedTask {
        return self.selection.resolve(
            self.loaded.snapshot.current,
            self.currentTitle(),
            self.todo,
        );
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

    fn syncOnTick(self: *AppState) void {
        const version = self.db.dataVersion() catch return;
        const day_num = localtime.LocalTime.system.dayNumber(clock.nowMs(self.io));
        if (version == self.last_data_version and day_num == self.last_day_number) return;
        self.reload() catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
        };
    }

    fn applyOutcome(self: *AppState, outcome: transition.Outcome) void {
        switch (outcome) {
            .changed => {
                self.setStaticMessage(null);
                self.reload() catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                };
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
        const outcome = self.db.apply(action, clock.Clock.system(&self.io)) catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.applyOutcome(outcome);
    }

    fn handleKey(self: *AppState, key: vaxis.Key) !KeyResult {
        if (key.matches('c', .{ .ctrl = true })) return .quit;

        return switch (self.mode) {
            .main => self.handleMainKey(key),
            .new_task, .edit_title => try self.handleTitleInputKey(key),
            .edit_durations => try self.handleDurationInputKey(key),
            .confirm_delete => self.handleConfirmDeleteKey(key),
            .notes => self.handleNotesKey(key),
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
                if (!sel.is_current) self.applyAction(.{ .switch_task = sel.id });
            },
            .new_task => {
                self.title_input.clearRetainingCapacity();
                self.setStaticMessage(null);
                self.mode = .new_task;
            },
            .edit_title => {
                const sel = self.selected() orelse {
                    self.setStaticMessage("No task selected");
                    return .none;
                };
                self.title_input.clearRetainingCapacity();
                self.title_input.insertSliceAtCursor(sel.title) catch {
                    self.setStaticMessage("Out of memory");
                    return .none;
                };
                self.edit_task_id = sel.id;
                self.setStaticMessage(null);
                self.mode = .edit_title;
            },
            .mark_done => {
                const sel = self.selected() orelse {
                    self.setStaticMessage("No task selected");
                    return .none;
                };
                self.applyAction(.{ .mark_done = sel.id });
            },
            .delete_task => {
                const sel = self.selected() orelse {
                    self.setStaticMessage("No task selected");
                    return .none;
                };
                var pbuf: [view.max_delete_prompt_bytes]u8 = undefined;
                const prompt = view.formatDeletePrompt(&pbuf, sel.title);
                @memcpy(self.dyn_msg_buf[0..prompt.len], prompt);
                self.dyn_msg_len = prompt.len;
                self.message = null;
                self.confirm_delete_id = sel.id;
                self.mode = .confirm_delete;
            },
            .open_notes => {
                const sel = self.selected() orelse {
                    self.setStaticMessage("No task selected");
                    return .none;
                };
                self.notes_task_id = sel.id;
                @memcpy(self.notes_title_buf[0..sel.title.len], sel.title);
                self.notes_title_len = sel.title.len;
                self.note_index = 0;
                self.note_scroll = 0;
                self.mode = .notes;
                self.setStaticMessage(null);
                self.reloadNotes() catch |err| {
                    self.mode = .main;
                    self.setStaticMessage(storeErrorMessage(err));
                };
            },
            .open_history => {
                self.history_index = 0;
                self.history_scroll = 0;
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
            .edit_durations => self.openDurationForm(),
        }
        return .none;
    }

    fn handleConfirmDeleteKey(self: *AppState, key: vaxis.Key) KeyResult {
        const target_id = self.confirm_delete_id;
        self.confirm_delete_id = null;
        self.setStaticMessage(null);
        self.mode = .main;

        const unmodified = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        if (unmodified and (key.codepoint == 'y' or key.codepoint == 'Y')) {
            if (target_id) |id| self.applyAction(.{ .delete_task = id });
        }
        return .none;
    }

    fn handleNotesKey(self: *AppState, key: vaxis.Key) KeyResult {
        if (key.mods.alt or key.mods.super or key.mods.ctrl) return .none;
        const tid = self.notes_task_id orelse {
            self.mode = .main;
            return .none;
        };

        switch (key.codepoint) {
            keymap.key_escape, 'q', 'Q' => {
                self.mode = .main;
                self.notes_task_id = null;
                self.setStaticMessage(null);
                self.reload() catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                };
            },
            'j', 'J', keymap.key_down => {
                if (self.notes.len > 0 and self.note_index + 1 < self.notes.len) {
                    self.note_index += 1;
                }
                self.setStaticMessage(null);
            },
            'k', 'K', keymap.key_up => {
                self.note_index -|= 1;
                self.setStaticMessage(null);
            },
            'a', 'A' => {
                self.setStaticMessage(null);
                return .{ .add_note = tid };
            },
            'e', 'E' => {
                if (self.notes.len == 0) {
                    self.setStaticMessage("No note selected");
                    return .none;
                }
                self.setStaticMessage(null);
                return .{ .edit_note = .{
                    .task_id = tid,
                    .note_id = self.notes[self.note_index].id,
                } };
            },
            'x', 'X' => {
                if (self.notes.len == 0) {
                    self.setStaticMessage("No note selected");
                    return .none;
                }
                self.confirm_delete_note_id = self.notes[self.note_index].id;
                self.setStaticMessage("Delete note? y/n");
                self.mode = .confirm_delete_note;
            },
            else => {},
        }
        return .none;
    }

    fn handleConfirmDeleteNoteKey(self: *AppState, key: vaxis.Key) KeyResult {
        const target_id = self.confirm_delete_note_id;
        self.confirm_delete_note_id = null;
        self.setStaticMessage(null);
        self.mode = .notes;

        const unmodified = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        if (unmodified and (key.codepoint == 'y' or key.codepoint == 'Y')) {
            if (target_id) |nid| {
                self.db.deleteNote(nid) catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.reload() catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                };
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
                self.reload() catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                };
            },
            'j', 'J', keymap.key_down => {
                if (self.history_rows.len > 0 and
                    self.history_index + 1 < self.history_rows.len)
                {
                    self.history_index += 1;
                }
                self.setStaticMessage(null);
            },
            'k', 'K', keymap.key_up => {
                self.history_index -|= 1;
                self.setStaticMessage(null);
            },
            keymap.key_enter => {
                if (self.history_rows.len == 0) return .none;
                const target = self.history_rows[self.history_index];
                self.db.reopenTask(target.id) catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.setStaticMessage(null);
                self.reload() catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                };
            },
            else => {},
        }
        return .none;
    }

    fn openDurationForm(self: *AppState) void {
        var buf: [16]u8 = undefined;
        const focus_min = @divExact(self.loaded.durations.focus_ms, timer.ms_per_minute);
        const rest_min = @divExact(self.loaded.durations.rest_ms, timer.ms_per_minute);

        const focus_str = std.fmt.bufPrint(&buf, "{d}", .{focus_min}) catch return;
        self.focus_input.clearRetainingCapacity();
        self.focus_input.insertSliceAtCursor(focus_str) catch return;

        const rest_str = std.fmt.bufPrint(&buf, "{d}", .{rest_min}) catch return;
        self.rest_input.clearRetainingCapacity();
        self.rest_input.insertSliceAtCursor(rest_str) catch return;

        self.duration_field = .focus;
        self.setStaticMessage(null);
        self.mode = .edit_durations;
    }

    fn handleTitleInputKey(self: *AppState, key: vaxis.Key) !KeyResult {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.edit_task_id = null;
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

            if (self.mode == .new_task) {
                const clk = clock.Clock.system(&self.io);
                if (self.loaded.snapshot.current == null) {
                    const outcome = self.db.createCurrentTask(valid, clk) catch |err| {
                        self.setStaticMessage(storeErrorMessage(err));
                        return .none;
                    };
                    self.mode = .main;
                    self.applyOutcome(outcome);
                } else {
                    _ = self.db.createTask(valid, clk) catch |err| {
                        self.setStaticMessage(storeErrorMessage(err));
                        return .none;
                    };
                    self.mode = .main;
                    self.setStaticMessage(null);
                    try self.reload();
                }
            } else {
                const target_id = self.edit_task_id orelse {
                    self.mode = .main;
                    self.setStaticMessage("No task selected");
                    return .none;
                };
                self.db.renameTask(target_id, valid) catch |err| {
                    self.setStaticMessage(storeErrorMessage(err));
                    return .none;
                };
                self.edit_task_id = null;
                self.mode = .main;
                self.setStaticMessage(null);
                try self.reload();
            }
            return .none;
        }

        try self.title_input.update(.{ .key_press = key });
        return .none;
    }

    fn handleDurationInputKey(self: *AppState, key: vaxis.Key) !KeyResult {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.mode = .main;
            self.setStaticMessage(null);
            return .none;
        }
        if (key.matches(vaxis.Key.tab, .{})) {
            self.duration_field = if (self.duration_field == .focus) .rest else .focus;
            return .none;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const focus_raw = try self.focus_input.toOwnedContents(self.allocator);
            defer self.allocator.free(focus_raw);
            const rest_raw = try self.rest_input.toOwnedContents(self.allocator);
            defer self.allocator.free(rest_raw);

            const durations = view.parseDurationForm(focus_raw, rest_raw) catch {
                self.setStaticMessage("Durations must be whole minutes from 1 to 180");
                return .none;
            };

            self.db.setDurations(durations) catch |err| {
                self.setStaticMessage(storeErrorMessage(err));
                return .none;
            };
            self.mode = .main;
            self.setStaticMessage(null);
            try self.reload();
            return .none;
        }

        const active = switch (self.duration_field) {
            .focus => &self.focus_input,
            .rest => &self.rest_input,
        };
        try active.update(.{ .key_press = key });
        return .none;
    }
};

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    dir_path: [:0]const u8,
    db_path: [:0]const u8,
) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    var db = try store.Store.open(db_path, .create, .{ .clock = clock.Clock.system(&io) });
    defer db.close();

    var app = try AppState.init(io, allocator, &db);
    defer app.deinit();

    const efd_rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    const event_fd: std.posix.fd_t = switch (linux.errno(efd_rc)) {
        .SUCCESS => @intCast(efd_rc),
        else => return error.EventFdFailed,
    };
    defer _ = linux.close(event_fd);

    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, allocator, env_map, .{});
    defer vx.deinit(allocator, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();

    try loop.start();
    defer loop.stop();

    installSignalHandlers(event_fd);
    defer restoreSignalHandlers();

    var helper_ctx: HelperContext = .{
        .loop = &loop,
        .event_fd = event_fd,
    };
    const helper = try std.Thread.spawn(.{}, helperThreadMain, .{&helper_ctx});
    defer {
        helper_ctx.stop_requested.store(true, .release);
        writeEventFd(event_fd);
        helper.join();
    }

    try vx.enterAltScreen(tty.writer());
    try vx.setTitle(tty.writer(), "Kelou");
    try vx.queryTerminal(tty.writer(), query_timeout);

    while (!helper_ctx.quit_requested.load(.acquire)) {
        const event = loop.nextEvent() catch |err| switch (err) {
            error.Closed, error.EndOfStream => break,
            else => return err,
        };

        switch (event) {
            .quit => break,
            .key_press => |key| {
                const res = try app.handleKey(key);
                switch (res) {
                    .quit => break,
                    .none => {},
                    .add_note => |tid| try runNoteEditor(
                        io,
                        allocator,
                        env_map,
                        &vx,
                        &tty,
                        &loop,
                        &app,
                        tid,
                        null,
                    ),
                    .edit_note => |edit| try runNoteEditor(
                        io,
                        allocator,
                        env_map,
                        &vx,
                        &tty,
                        &loop,
                        &app,
                        edit.task_id,
                        edit.note_id,
                    ),
                }
                try drawAndRender(&vx, &tty, &app);
            },
            .winsize => |ws| {
                try vx.resize(allocator, tty.writer(), ws);
                try drawAndRender(&vx, &tty, &app);
            },
            .tick => {
                app.syncOnTick();
                try drawAndRender(&vx, &tty, &app);
            },
        }
    }
}

fn editorEnv(env_map: *const std.process.Environ.Map) editor.Env {
    return .{
        .visual = env_map.get("VISUAL"),
        .editor = env_map.get("EDITOR"),
        .xdg_runtime_dir = env_map.get("XDG_RUNTIME_DIR"),
    };
}

fn runNoteEditor(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    loop: *vaxis.Loop(Event),
    app: *AppState,
    task_id: transition.TaskId,
    edit_note_id: ?store.NoteId,
) !void {
    const initial: []const u8 = if (edit_note_id) |nid| blk: {
        for (app.notes) |n| {
            if (n.id == nid) break :blk n.body;
        }
        app.setStaticMessage("Note no longer exists");
        return;
    } else "";

    const env = editorEnv(env_map);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_path = editor.createTempFile(&path_buf, env, initial) catch {
        app.setStaticMessage("Could not create temporary file");
        return;
    };

    // Hand the terminal back to cooked mode while the external editor runs.
    loop.stop();
    vx.resetState(tty.writer()) catch {};
    // Use Linux kernel tcsetattr ioctl to match libvaxis's kernel termios struct.
    _ = linux.tcsetattr(tty.fd.handle, .FLUSH, &tty.termios);

    const cmd = editor.chooseCommand(env);
    const exited_ok = editor.runEditor(io, allocator, env_map, cmd, temp_path) catch false;

    // Always restore raw mode, alt screen, and event loop before returning.
    _ = try vaxis.Tty.makeRaw(tty.fd.handle);
    try vx.enterAltScreen(tty.writer());
    try vx.setTitle(tty.writer(), "Kelou");
    if (tty.getWinsize()) |ws| {
        vx.resize(allocator, tty.writer(), ws) catch {};
    } else |_| {}
    vx.queueRefresh();
    try loop.start();

    if (!exited_ok) {
        app.setDynamicMessage("Editor failed; kept your text in {s}", .{temp_path});
        return;
    }

    var read_buf: [editor.max_read_bytes]u8 = undefined;
    const edited = editor.readEditedFile(io, temp_path, &read_buf) catch {
        app.setDynamicMessage("Could not read note; kept your text in {s}", .{temp_path});
        return;
    };

    switch (edited) {
        .empty => {
            std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};
            app.setStaticMessage(null);
        },
        .too_long => {
            app.setDynamicMessage("Note too long; kept your text in {s}", .{temp_path});
        },
        .invalid => {
            app.setDynamicMessage("Note has invalid text; kept your text in {s}", .{temp_path});
        },
        .ok => |body| {
            const clk = clock.Clock.system(&io);
            if (edit_note_id) |nid| {
                app.db.editNote(nid, body, clk) catch |err| {
                    app.setDynamicMessage(
                        "{s}; kept your text in {s}",
                        .{ storeErrorMessage(err), temp_path },
                    );
                    return;
                };
            } else {
                _ = app.db.addNote(task_id, body, clk) catch |err| {
                    app.setDynamicMessage(
                        "{s}; kept your text in {s}",
                        .{ storeErrorMessage(err), temp_path },
                    );
                    return;
                };
            }
            std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};
            app.setStaticMessage(null);
            app.reload() catch |err| {
                app.setStaticMessage(storeErrorMessage(err));
            };
        },
    }
}

fn drawAndRender(vx: *vaxis.Vaxis, tty: *vaxis.Tty, app: *AppState) !void {
    const win = vx.window();
    win.clear();
    win.hideCursor();

    if (app.mode == .notes or app.mode == .confirm_delete_note) {
        drawNotesView(win, app);
        try vx.render(tty.writer());
        return;
    }
    if (app.mode == .history) {
        drawHistoryView(win, app);
        try vx.render(tty.writer());
        return;
    }

    const now_ms = clock.nowMs(app.io);
    const model = view.build(
        app.loaded.snapshot,
        app.loaded.durations,
        app.currentTitle(),
        app.latestNote(),
        app.todo,
        app.done_today,
        &app.selection,
        now_ms,
        app.activeMessage(),
    );

    const pad: u16 = 2;
    const label_width: u16 = 14;
    const value_col = pad + label_width;
    const cursor_col = value_col - 2;

    // Header row: Current + title on the left, phase and countdown on the right.
    _ = win.print(&.{.{
        .text = "Current",
        .style = .{ .bold = true },
    }}, .{ .row_offset = 1, .col_offset = pad });

    const cur_selected = if (model.selected) |s| s.is_current else false;
    if (cur_selected) {
        _ = win.print(&.{.{ .text = ">", .style = .{ .bold = true } }}, .{
            .row_offset = 1,
            .col_offset = cursor_col,
        });
    }

    const status = model.statusText();
    const status_width = win.gwidth(status);
    const status_col: u16 = if (win.width > status_width + pad)
        win.width - status_width - pad
    else
        value_col;

    const task_style: vaxis.Style = if (!model.has_task)
        .{ .dim = true }
    else if (cur_selected)
        .{ .bold = true }
    else
        .{};
    const title_max = status_col -| (value_col + 2);
    if (title_max > 0) {
        const title_win = win.child(.{
            .x_off = value_col,
            .y_off = 1,
            .width = title_max,
            .height = 1,
        });
        _ = title_win.print(&.{.{ .text = model.task_text, .style = task_style }}, .{
            .wrap = .none,
        });
    }
    _ = win.print(&.{.{
        .text = status,
        .style = .{ .bold = true },
    }}, .{ .row_offset = 1, .col_offset = status_col, .wrap = .none });

    // Optional Last note row under Current.
    var next_row: u16 = 2;
    if (model.last_note_first_line) |line| {
        _ = win.print(&.{.{
            .text = "Last note",
            .style = .{ .dim = true },
        }}, .{ .row_offset = next_row, .col_offset = pad });
        const note_width = win.width -| (value_col + pad);
        if (note_width > 0) {
            const note_win = win.child(.{
                .x_off = value_col,
                .y_off = next_row,
                .width = note_width,
                .height = 1,
            });
            _ = note_win.print(&.{.{ .text = line, .style = .{ .dim = true } }}, .{
                .wrap = .none,
            });
        }
        next_row += 1;
    }

    // Durations row.
    _ = win.print(&.{.{
        .text = "Durations",
        .style = .{ .dim = true },
    }}, .{ .row_offset = next_row, .col_offset = pad });
    _ = win.print(&.{.{
        .text = model.durationsText(),
        .style = .{ .dim = true },
    }}, .{ .row_offset = next_row, .col_offset = value_col, .wrap = .none });
    next_row += 2;

    const hint_row = win.height -| 2;
    const msg_row = win.height -| 3;
    const modal_rows: u16 = switch (app.mode) {
        .main, .confirm_delete, .notes, .confirm_delete_note, .history => 0,
        .new_task, .edit_title => 3,
        .edit_durations => 4,
    };
    const modal_start = msg_row -| modal_rows;
    const list_end = if (modal_rows > 0) modal_start -| 1 else msg_row -| 1;

    drawLists(win, &model, &app.selection, pad, value_col, cursor_col, next_row, list_end);

    if (modal_rows > 0 and modal_start > 3) {
        drawModal(win, app, pad, value_col, modal_start);
    }

    if (model.message.len > 0 and msg_row > 2) {
        _ = win.print(&.{.{
            .text = model.message,
            .style = .{ .bold = true },
        }}, .{ .row_offset = msg_row, .col_offset = pad, .wrap = .none });
    }

    if (win.height > 2) {
        _ = win.print(&.{.{
            .text = view.key_hints,
            .style = .{ .dim = true },
        }}, .{ .row_offset = hint_row, .col_offset = pad, .wrap = .none });
    }

    // Render while `model` is still on the stack: libvaxis cells borrow the
    // slices passed to `win.print` until `vx.render` flushes them.
    try vx.render(tty.writer());
}

fn drawNotesView(win: vaxis.Window, app: *AppState) void {
    const pad: u16 = 2;
    const label_width: u16 = 14;
    const value_col = pad + label_width;
    const cursor_col = value_col - 2;
    const text_width = win.width -| (value_col + pad);

    _ = win.print(&.{.{ .text = "Notes", .style = .{ .bold = true } }}, .{
        .row_offset = 1,
        .col_offset = pad,
    });
    if (text_width > 0) {
        const title_win = win.child(.{
            .x_off = value_col,
            .y_off = 1,
            .width = text_width,
            .height = 1,
        });
        _ = title_win.print(&.{.{ .text = app.notesTitle(), .style = .{ .bold = true } }}, .{
            .wrap = .none,
        });
    }

    const hint_row = win.height -| 2;
    const msg_row = win.height -| 3;
    const list_start: u16 = 3;
    const list_end = msg_row -| 1;

    if (app.notes.len == 0) {
        if (list_end > list_start) {
            _ = win.print(&.{.{
                .text = "No notes yet. Press a to add one.",
                .style = .{ .dim = true },
            }}, .{ .row_offset = list_start, .col_offset = value_col, .wrap = .none });
        }
    } else if (list_end > list_start and text_width > 0) {
        const avail: usize = list_end - list_start;
        if (app.note_index < app.note_scroll) {
            app.note_scroll = app.note_index;
        } else if (app.note_index >= app.note_scroll + avail) {
            app.note_scroll = app.note_index + 1 - avail;
        }

        var row_y: u16 = list_start;
        var idx = app.note_scroll;
        while (idx < app.notes.len and row_y < list_end) : (idx += 1) {
            const is_sel = idx == app.note_index;
            if (is_sel) {
                _ = win.print(&.{.{ .text = ">", .style = .{ .bold = true } }}, .{
                    .row_offset = row_y,
                    .col_offset = cursor_col,
                });
            }
            const style: vaxis.Style = if (is_sel) .{ .bold = true } else .{};
            var lines = std.mem.splitScalar(u8, app.notes[idx].body, '\n');
            while (lines.next()) |line| {
                if (row_y >= list_end) break;
                const line_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row_y,
                    .width = text_width,
                    .height = 1,
                });
                _ = line_win.print(&.{.{ .text = line, .style = style }}, .{ .wrap = .none });
                row_y += 1;
            }
            row_y += 1;
        }
    }

    if (app.activeMessage()) |msg| {
        if (msg.len > 0 and msg_row > 2) {
            _ = win.print(&.{.{ .text = msg, .style = .{ .bold = true } }}, .{
                .row_offset = msg_row,
                .col_offset = pad,
                .wrap = .none,
            });
        }
    }

    if (win.height > 2) {
        _ = win.print(&.{.{
            .text = view.notes_key_hints,
            .style = .{ .dim = true },
        }}, .{ .row_offset = hint_row, .col_offset = pad, .wrap = .none });
    }
}

fn drawHistoryView(win: vaxis.Window, app: *AppState) void {
    const pad: u16 = 2;
    const cursor_col = pad + 2;
    const title_col = pad + 4;
    const text_width = win.width -| (title_col + pad);

    _ = win.print(&.{.{ .text = "History", .style = .{ .bold = true } }}, .{
        .row_offset = 1,
        .col_offset = pad,
    });

    const hint_row = win.height -| 2;
    const msg_row = win.height -| 3;
    const at_limit = app.history_rows.len == view.max_history_items;
    const notice_row = msg_row -| 1;
    const list_start: u16 = 3;
    const list_end = if (at_limit) notice_row -| 1 else msg_row -| 1;

    if (app.history_rows.len == 0) {
        if (list_end > list_start) {
            _ = win.print(&.{.{
                .text = "No completed tasks before today.",
                .style = .{ .dim = true },
            }}, .{ .row_offset = list_start, .col_offset = pad, .wrap = .none });
        }
    } else if (list_end > list_start and text_width > 0) {
        const avail: usize = list_end - list_start;
        var total_lines: usize = 0;
        var sel_line: usize = 0;
        var sel_top_line: usize = 0;
        for (app.history_groups, 0..) |group, gi| {
            if (gi > 0) total_lines += 1;
            const heading_line = total_lines;
            total_lines += 1;
            if (app.history_index >= group.start and
                app.history_index < group.start + group.len)
            {
                const offset = app.history_index - group.start;
                sel_line = total_lines + offset;
                sel_top_line = if (offset == 0) heading_line else sel_line;
            }
            total_lines += group.len;
        }

        if (sel_top_line < app.history_scroll) {
            app.history_scroll = sel_top_line;
        } else if (sel_line >= app.history_scroll + avail) {
            app.history_scroll = sel_line + 1 - avail;
        }
        app.history_scroll = @min(app.history_scroll, total_lines -| avail);

        const view_end = app.history_scroll + avail;
        var line: usize = 0;
        for (app.history_groups, 0..) |*group, gi| {
            if (gi > 0) line += 1;
            if (line >= app.history_scroll and line < view_end) {
                const row_y: u16 = list_start + @as(u16, @intCast(line - app.history_scroll));
                _ = win.print(&.{.{
                    .text = group.heading(),
                    .style = .{ .dim = true },
                }}, .{ .row_offset = row_y, .col_offset = pad, .wrap = .none });
            }
            line += 1;

            for (0..group.len) |offset| {
                if (line >= app.history_scroll and line < view_end) {
                    const row_y: u16 = list_start + @as(u16, @intCast(line - app.history_scroll));
                    const idx = group.start + offset;
                    const is_sel = idx == app.history_index;
                    if (is_sel) {
                        _ = win.print(&.{.{ .text = ">", .style = .{ .bold = true } }}, .{
                            .row_offset = row_y,
                            .col_offset = cursor_col,
                        });
                    }
                    const item_win = win.child(.{
                        .x_off = title_col,
                        .y_off = row_y,
                        .width = text_width,
                        .height = 1,
                    });
                    const style: vaxis.Style = if (is_sel) .{ .bold = true } else .{};
                    _ = item_win.print(&.{.{
                        .text = app.history_rows[idx].title,
                        .style = style,
                    }}, .{ .wrap = .none });
                }
                line += 1;
            }
        }
    }

    if (at_limit and notice_row > 2) {
        _ = win.print(&.{.{
            .text = std.fmt.comptimePrint("Showing the latest {d}", .{view.max_history_items}),
            .style = .{ .dim = true },
        }}, .{ .row_offset = notice_row, .col_offset = pad, .wrap = .none });
    }

    if (app.activeMessage()) |msg| {
        if (msg.len > 0 and msg_row > 2) {
            _ = win.print(&.{.{ .text = msg, .style = .{ .bold = true } }}, .{
                .row_offset = msg_row,
                .col_offset = pad,
                .wrap = .none,
            });
        }
    }

    if (win.height > 2) {
        _ = win.print(&.{.{
            .text = view.history_key_hints,
            .style = .{ .dim = true },
        }}, .{ .row_offset = hint_row, .col_offset = pad, .wrap = .none });
    }
}

fn drawLists(
    win: vaxis.Window,
    model: *const view.Model,
    selection: *view.Selection,
    pad: u16,
    value_col: u16,
    cursor_col: u16,
    start_row: u16,
    end_row: u16,
) void {
    if (end_row <= start_row) return;
    const avail: usize = end_row - start_row;
    const text_width = win.width -| (value_col + pad);
    if (text_width == 0) return;

    var todo_cap: usize = 0;
    var done_cap: usize = 0;
    if (model.todo.len > 0 and model.done_today.len > 0) {
        if (avail <= 2) {
            todo_cap = avail;
        } else {
            const done_reserve = @min(model.done_today.len, @max(@as(usize, 1), avail / 3));
            todo_cap = avail -| (done_reserve + 1);
            const todo_used = @min(model.todo.len, todo_cap);
            done_cap = @min(model.done_today.len, avail -| (todo_used + 1));
        }
    } else if (model.todo.len > 0) {
        todo_cap = avail;
    } else if (model.done_today.len > 0) {
        done_cap = @min(model.done_today.len, avail);
    }

    var row_y: u16 = start_row;
    if (todo_cap > 0) {
        const w = selection.todoWindow(model.has_task, model.todo.len, todo_cap);
        _ = win.print(&.{.{ .text = "Todo", .style = .{ .bold = true } }}, .{
            .row_offset = row_y,
            .col_offset = pad,
        });
        for (model.todo[w.start..w.end]) |item| {
            const is_sel = if (model.selected) |s| !s.is_current and s.id == item.id else false;
            if (is_sel) {
                _ = win.print(&.{.{ .text = ">", .style = .{ .bold = true } }}, .{
                    .row_offset = row_y,
                    .col_offset = cursor_col,
                });
            }
            const item_win = win.child(.{
                .x_off = value_col,
                .y_off = row_y,
                .width = text_width,
                .height = 1,
            });
            const style: vaxis.Style = if (is_sel) .{ .bold = true } else .{};
            _ = item_win.print(&.{.{ .text = item.title, .style = style }}, .{ .wrap = .none });
            row_y += 1;
        }
        row_y += 1;
    }

    if (done_cap > 0 and row_y < end_row) {
        _ = win.print(&.{.{ .text = "Done today", .style = .{ .dim = true } }}, .{
            .row_offset = row_y,
            .col_offset = pad,
        });
        for (model.done_today[0..done_cap]) |item| {
            if (row_y >= end_row) break;
            const item_win = win.child(.{
                .x_off = value_col,
                .y_off = row_y,
                .width = text_width,
                .height = 1,
            });
            _ = item_win.print(&.{.{ .text = item.title, .style = .{ .dim = true } }}, .{
                .wrap = .none,
            });
            row_y += 1;
        }
    }
}

fn drawModal(
    win: vaxis.Window,
    app: *AppState,
    pad: u16,
    value_col: u16,
    row: u16,
) void {
    switch (app.mode) {
        .main, .confirm_delete, .notes, .confirm_delete_note, .history => {},
        .new_task, .edit_title => {
            const prompt = if (app.mode == .new_task) "New task" else "Edit title";
            _ = win.print(&.{.{ .text = prompt, .style = .{ .bold = true } }}, .{
                .row_offset = row,
                .col_offset = pad,
            });

            const input_width = win.width -| (value_col + pad);
            if (input_width > 0) {
                const input_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row,
                    .width = input_width,
                    .height = 1,
                });
                app.title_input.draw(input_win);
            }
            _ = win.print(&.{.{ .text = "Enter save  Esc cancel", .style = .{ .dim = true } }}, .{
                .row_offset = row + 1,
                .col_offset = value_col,
            });
        },
        .edit_durations => {
            const focus_style: vaxis.Style = if (app.duration_field == .focus)
                .{ .bold = true }
            else
                .{ .dim = true };
            const rest_style: vaxis.Style = if (app.duration_field == .rest)
                .{ .bold = true }
            else
                .{ .dim = true };

            _ = win.print(&.{.{ .text = "Focus (min)", .style = focus_style }}, .{
                .row_offset = row,
                .col_offset = pad,
            });
            _ = win.print(&.{.{ .text = "Break (min)", .style = rest_style }}, .{
                .row_offset = row + 1,
                .col_offset = pad,
            });

            const field_width: u16 = @min(win.width -| (value_col + pad), 12);
            if (field_width > 0) {
                const focus_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row,
                    .width = field_width,
                    .height = 1,
                });
                const rest_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row + 1,
                    .width = field_width,
                    .height = 1,
                });
                // Draw the active field last so libvaxis places the terminal cursor in it.
                if (app.duration_field == .focus) {
                    app.rest_input.draw(rest_win);
                    app.focus_input.draw(focus_win);
                } else {
                    app.focus_input.draw(focus_win);
                    app.rest_input.draw(rest_win);
                }
            }
            _ = win.print(&.{.{
                .text = "Tab switch  Enter save  Esc cancel",
                .style = .{ .dim = true },
            }}, .{ .row_offset = row + 2, .col_offset = value_col });
        },
    }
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

fn storeErrorMessage(err: ReloadError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.Empty,
        error.TooLong,
        error.ControlChar,
        error.InvalidUtf8,
        => |title_err| titleErrorMessage(title_err),
        error.TaskNotFound => "That task changed; reopen the editor",
        error.NoteNotFound => "That note no longer exists",
        error.Busy => "Database is busy; try again",
        error.SchemaTooNew => "This kelou is older than the database",
        error.Corrupt, error.CorruptState => "Database is damaged",
        else => "Database error",
    };
}
