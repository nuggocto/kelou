const std = @import("std");
const linux = std.os.linux;
const vaxis = @import("vaxis");

const bigdigits = @import("bigdigits.zig");
const clock = @import("clock.zig");
const editor = @import("editor.zig");
const heron = @import("heron.zig");
const keymap = @import("keymap.zig");
const localtime = @import("localtime.zig");
const open = @import("open.zig");
const particles = @import("particles.zig");
const paths = @import("paths.zig");
const quotes = @import("quotes.zig");
const season = @import("season.zig");
const store = @import("store.zig");
const task = @import("task.zig");
const timer = @import("timer.zig");
const transition = @import("transition.zig");
const view = @import("view.zig");
const watch = @import("watch.zig");
const watch_linux = @import("watch_linux.zig");

comptime {
    std.debug.assert(keymap.key_enter == vaxis.Key.enter);
    std.debug.assert(keymap.key_escape == vaxis.Key.escape);
    std.debug.assert(keymap.key_up == vaxis.Key.up);
    std.debug.assert(keymap.key_down == vaxis.Key.down);
    std.debug.assert(heron.cols == view.stage_width);
    std.debug.assert(heron.rows == view.stage_height);
}

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    focus_in,
    focus_out,
    tick,
    quit,
};

const Mode = enum {
    main,
    new_task,
    edit_title,
    edit_settings,
    confirm_delete,
    notes,
    confirm_delete_note,
    history,
};

const SettingsField = enum {
    focus,
    rest,
    seasons,
};

const TaskTarget = struct {
    id: transition.TaskId,
    created_at_ms: i64,
};

const NoteTarget = struct {
    id: store.NoteId,
    updated_at_ms: i64,
};

const NoteEditAction = union(enum) {
    add: TaskTarget,
    edit: NoteTarget,
};

const KeyResult = union(enum) {
    none,
    quit,
    note_editor: NoteEditAction,
};

const query_timeout = std.Io.Duration.fromMilliseconds(250);
const poll_interval_ms: i32 = 250;
// DEC private mode 1004: report focus_in / focus_out without enabling mouse tracking.
const focus_reporting_set = "\x1b[?1004h";
const focus_reporting_reset = "\x1b[?1004l";
const layout_pad: u16 = 2;
const layout_value_col: u16 = layout_pad + 14;
const layout_cursor_col: u16 = layout_value_col - 2;

/// Global eventfd descriptor written by SIGHUP/SIGTERM handlers (async-signal-safe).
var signal_event_fd: std.atomic.Value(i32) = .init(-1);

fn handleQuitSignal(_: std.posix.SIG) callconv(.c) void {
    const fd = signal_event_fd.load(.acquire);
    if (fd >= 0) writeEventFd(fd);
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

const Palette = struct {
    use_color: bool,

    fn init(no_color_env: ?[]const u8) Palette {
        // https://no-color.org: non-empty NO_COLOR disables ANSI colours.
        const disabled = if (no_color_env) |v| v.len > 0 else false;
        return .{ .use_color = !disabled };
    }

    fn fg(self: Palette, index: u8) vaxis.Color {
        return if (self.use_color) .{ .index = index } else .default;
    }

    fn stateColor(self: Palette, state: timer.State) vaxis.Color {
        return switch (state) {
            .idle => .default,
            .focus_running => self.fg(1),
            .rest_running => self.fg(2),
            .focus_paused, .rest_paused => self.fg(3),
            .focus_expired, .rest_expired => self.fg(5),
        };
    }

    fn stateStyle(self: Palette, state: timer.State) vaxis.Style {
        if (state == .idle) return .{ .dim = true };
        return .{ .fg = self.stateColor(state), .bold = true };
    }

    fn barFilledStyle(self: Palette, state: timer.State) vaxis.Style {
        return .{ .fg = self.stateColor(state) };
    }

    fn cardBorderStyle(self: Palette, state: timer.State) vaxis.Style {
        if (state == .idle) return .{ .dim = true };
        return .{ .fg = self.stateColor(state) };
    }

    fn cardDigitsStyle(self: Palette, state: timer.State) vaxis.Style {
        return .{ .fg = self.stateColor(state) };
    }

    fn selectedStyle(self: Palette) vaxis.Style {
        return .{ .fg = self.fg(4), .bold = true };
    }

    fn messageStyle(self: Palette, is_confirm: bool) vaxis.Style {
        return .{ .fg = self.fg(if (is_confirm) 3 else 1), .bold = true };
    }

    fn doneTitleStyle(self: Palette) vaxis.Style {
        return .{ .fg = self.fg(2), .dim = true };
    }

    fn particleStyle(self: Palette, color_index: u8, dim: bool) vaxis.Style {
        const color: vaxis.Color = if (!self.use_color or color_index == 7)
            .default
        else
            .{ .index = color_index };
        return .{ .fg = color, .dim = dim };
    }

    fn heronCellStyle(self: Palette, kind: heron.Kind, asleep: bool) vaxis.Style {
        return switch (kind) {
            .empty => .{},
            .body => .{ .fg = .default, .dim = asleep },
            .bill => .{ .fg = self.fg(3) },
            .bowl => .{ .fg = self.fg(3), .dim = true },
            .water => .{ .fg = self.fg(6) },
        };
    }

    fn heronOverlayStyle(self: Palette, kind: heron.OverlayKind) vaxis.Style {
        return switch (kind) {
            .sleep_z => .{ .dim = true },
            .alert_bang => .{ .fg = self.fg(5), .bold = true },
        };
    }
};

const AppState = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    palette: Palette,
    dir_path: [:0]const u8,
    db_path: [:0]const u8,
    db: ?store.Store = null,
    db_id: ?watch.FileId = null,
    list_arena: std.heap.ArenaAllocator,
    notes_arena: std.heap.ArenaAllocator,
    history_arena: std.heap.ArenaAllocator,
    render_arena: std.heap.ArenaAllocator,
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
    last_note_len: usize = 0,
    has_last_note: bool = false,
    todo: []store.TaskRow = &.{},
    todo_truncated: bool = false,
    done_today: []store.TaskRow = &.{},
    done_today_truncated: bool = false,
    selection: view.Selection = .{},
    mode: Mode = .main,
    edit_task: ?TaskTarget = null,
    original_title_buf: [task.max_title_bytes]u8 = undefined,
    original_title_len: usize = 0,
    confirm_delete: ?TaskTarget = null,
    notes_task: ?TaskTarget = null,
    notes_title_buf: [task.max_title_bytes]u8 = undefined,
    notes_title_len: usize = 0,
    notes: []store.NoteRow = &.{},
    note_rows: [view.max_notes_items]view.Window = undefined,
    notes_truncated: bool = false,
    note_index: usize = 0,
    note_scroll: usize = 0,
    note_line_offset: usize = 0,
    confirm_delete_note: ?NoteTarget = null,
    history_rows: []store.TaskRow = &.{},
    history_groups: []view.HistoryGroup = &.{},
    history_truncated: bool = false,
    history_index: usize = 0,
    history_scroll: usize = 0,
    render_rows: std.ArrayList(ListRow) = .empty,
    quotes_path: ?[]const u8 = null,
    quotes_display_path: []const u8 = "~/.config/kelou/quotes.txt",
    quote_line_buf: [paths.max_path_bytes + 32]u8 = undefined,
    quote_line_len: usize = 0,
    quote_loaded_day: ?i64 = null,
    dyn_msg_buf: [std.fs.max_path_bytes + 64]u8 = undefined,
    dyn_msg_len: usize = 0,
    message: ?[]const u8 = null,
    title_input: vaxis.widgets.TextInput,
    focus_input: vaxis.widgets.TextInput,
    rest_input: vaxis.widgets.TextInput,
    settings_field: SettingsField = .focus,
    original_settings: store.Settings = .{},
    settings_southern: bool = false,
    prng: std.Random.DefaultPrng,
    particles: particles.Field = .{},
    particle_season: ?season.Season = null,
    particle_area: ?view.Rect = null,
    particles_motion_was_on: bool = false,
    anim_tick: u64 = 0,
    anim_scene: ?heron.Scene = null,
    terminal_focused: bool = true,

    fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        palette: Palette,
        dir_path: [:0]const u8,
        db_path: [:0]const u8,
        quotes_path: ?[]const u8,
        quotes_display_path: []const u8,
    ) !AppState {
        var self: AppState = .{
            .io = io,
            .allocator = allocator,
            .palette = palette,
            .dir_path = dir_path,
            .db_path = db_path,
            .list_arena = std.heap.ArenaAllocator.init(allocator),
            .notes_arena = std.heap.ArenaAllocator.init(allocator),
            .history_arena = std.heap.ArenaAllocator.init(allocator),
            .render_arena = std.heap.ArenaAllocator.init(allocator),
            .quotes_path = quotes_path,
            .quotes_display_path = quotes_display_path,
            .title_input = vaxis.widgets.TextInput.init(allocator),
            .focus_input = vaxis.widgets.TextInput.init(allocator),
            .rest_input = vaxis.widgets.TextInput.init(allocator),
            .prng = std.Random.DefaultPrng.init(@bitCast(clock.nowMs(io))),
        };
        errdefer self.deinit();
        self.db = try store.Store.open(
            db_path,
            .create,
            .{ .clock = clock.Clock.system(&self.io) },
        );
        self.db_id = statPresentId(db_path);
        try self.reload();
        return self;
    }

    fn deinit(self: *AppState) void {
        if (self.db) |*db| {
            db.close();
            self.db = null;
        }
        self.list_arena.deinit();
        self.notes_arena.deinit();
        self.history_arena.deinit();
        self.render_arena.deinit();
        self.render_rows.deinit(self.allocator);
        self.title_input.deinit();
        self.focus_input.deinit();
        self.rest_input.deinit();
    }

    fn activeDb(self: *AppState) ?*store.Store {
        return if (self.db) |*db| db else null;
    }

    fn requireDb(self: *AppState) ?*store.Store {
        return self.activeDb() orelse {
            self.setStaticMessage("Database unavailable");
            return null;
        };
    }

    fn hasDatabaseChanged(self: *const AppState) bool {
        if (self.db == null) return true;
        const expected = self.db_id orelse return true;
        const st = watch_linux.statDatabase(self.db_path) catch return true;
        return switch (st) {
            .missing => true,
            .present => |id| id.dev != expected.dev or id.ino != expected.ino,
        };
    }

    fn reopenDatabase(self: *AppState) void {
        if (self.db) |*db| {
            db.close();
            self.db = null;
        }
        self.db_id = null;

        self.mode = .main;
        self.edit_task = null;
        self.confirm_delete = null;
        self.notes_task = null;
        self.confirm_delete_note = null;
        self.notes = &.{};
        self.notes_truncated = false;
        self.note_line_offset = 0;
        self.history_rows = &.{};
        self.history_groups = &.{};
        self.history_truncated = false;

        _ = ensurePrivateDataDir(self.io, self.dir_path) catch {
            self.setStaticMessage("Could not access data directory");
            return;
        };
        const new_db = store.Store.open(
            self.db_path,
            .create,
            .{ .clock = clock.Clock.system(&self.io) },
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

    fn rememberTitle(self: *AppState, title: []const u8) void {
        @memcpy(self.original_title_buf[0..title.len], title);
        self.original_title_len = title.len;
    }

    fn originalTitle(self: *const AppState) []const u8 {
        return self.original_title_buf[0..self.original_title_len];
    }

    fn leaveNotesView(self: *AppState, msg: ?[]const u8) void {
        self.mode = .main;
        self.notes_task = null;
        self.confirm_delete_note = null;
        self.notes = &.{};
        self.notes_truncated = false;
        self.note_line_offset = 0;
        self.setStaticMessage(msg);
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

    fn isDeleteConfirm(self: *const AppState) bool {
        return self.mode == .confirm_delete or self.mode == .confirm_delete_note;
    }

    fn reload(self: *AppState) !void {
        // An error replaces the prompt, so a later 'y' must not confirm a deletion.
        errdefer switch (self.mode) {
            .confirm_delete_note => {
                self.mode = .notes;
                self.confirm_delete_note = null;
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
        var next_note_len: usize = 0;
        var next_has_note = false;
        if (next_loaded.snapshot.current) |cur_id| {
            if (try db.latestNote(cur_id, &next_note_buf)) |n| {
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
        self.todo_truncated = false;
        self.done_today = &.{};
        self.done_today_truncated = false;
        _ = self.list_arena.reset(.retain_capacity);
        const arena_alloc = self.list_arena.allocator();

        const raw_todo = try db.listTodo(arena_alloc, view.max_todo_items + 1);
        const capped_todo = capSlice(store.TaskRow, raw_todo, view.max_todo_items, false);
        const raw_done = try db.listCompletedBetween(
            arena_alloc,
            day_start,
            next_midnight,
            view.max_done_today_items + 1,
        );
        const capped_done = capSlice(store.TaskRow, raw_done, view.max_done_today_items, false);

        self.title_buf = next_title_buf;
        self.loaded = next_loaded;
        if (next_has_note) {
            @memcpy(self.last_note_buf[0..next_note_len], next_note_buf[0..next_note_len]);
        }
        self.last_note_len = next_note_len;
        self.has_last_note = next_has_note;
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

    fn quoteLine(self: *const AppState) []const u8 {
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
        const now_ms = clock.nowMs(self.io);
        const day_start = @max(@as(i64, 0), localtime.LocalTime.system.dayStartMs(now_ms));
        const today_day = localtime.LocalTime.system.dayNumber(now_ms);

        self.history_rows = &.{};
        self.history_groups = &.{};
        self.history_truncated = false;
        _ = self.history_arena.reset(.retain_capacity);
        const arena_alloc = self.history_arena.allocator();

        const raw_rows = try db.listCompletedBetween(
            arena_alloc,
            0,
            day_start,
            view.max_history_items + 1,
        );
        const capped = capSlice(store.TaskRow, raw_rows, view.max_history_items, false);
        const groups = try view.groupHistoryByDay(
            arena_alloc,
            capped.items,
            localtime.LocalTime.system,
            today_day,
        );

        self.history_rows = capped.items;
        self.history_groups = groups;
        self.history_truncated = capped.truncated;
        clampListCursor(self.history_rows.len, &self.history_index, &self.history_scroll);
    }

    fn reloadNotes(self: *AppState) !void {
        const db = self.activeDb() orelse return error.CantOpen;
        const target = self.notes_task orelse return;
        const selected_id = if (self.notes.len > 0) self.notes[self.note_index].id else null;
        self.notes = &.{};
        self.notes_truncated = false;
        _ = self.notes_arena.reset(.retain_capacity);

        if (!try db.hasTask(target.id, target.created_at_ms)) {
            self.leaveNotesView("That task no longer exists");
            return;
        }

        const raw_notes = try db.listNotes(
            self.notes_arena.allocator(),
            target.id,
            view.max_notes_items + 1,
        );
        const capped = capSlice(store.NoteRow, raw_notes, view.max_notes_items, true);
        self.notes = capped.items;
        // Each range excludes the blank line separating adjacent notes.
        var start: usize = 0;
        for (self.notes, 0..) |note, i| {
            const end = start + std.mem.count(u8, note.body, "\n") + 1;
            self.note_rows[i] = .{ .start = start, .end = end };
            start = end + 1;
        }
        self.notes_truncated = capped.truncated;
        // Another window may have shifted the rows or pushed this note out of the list.
        if (selected_id) |id| {
            for (self.notes, 0..) |note, index| {
                if (note.id == id) {
                    self.note_index = index;
                    break;
                }
            } else self.note_line_offset = 0;
        }
        clampListCursor(self.notes.len, &self.note_index, &self.note_scroll);
        if (self.confirm_delete_note) |pending| {
            if (self.notes.len == 0 or self.notes[self.note_index].id != pending.id or
                self.notes[self.note_index].updated_at_ms != pending.updated_at_ms)
            {
                self.mode = .notes;
                self.confirm_delete_note = null;
                self.setStaticMessage(storeErrorMessage(error.NoteChanged));
            }
        }
    }

    fn pushRow(self: *AppState, row: ListRow) bool {
        self.render_rows.append(self.allocator, row) catch return false;
        return true;
    }

    fn reloadOrReport(self: *AppState) void {
        self.reload() catch |err| {
            self.setStaticMessage(storeErrorMessage(err));
        };
    }

    fn selected(self: *AppState) ?view.SelectedTask {
        return self.selection.resolve(
            self.loaded.snapshot.current,
            self.currentTitle(),
            self.loaded.current_created_at_ms,
            self.todo,
        );
    }

    fn requireSelected(self: *AppState) ?view.SelectedTask {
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
    fn syncOnTick(self: *AppState, layout: view.LayoutKind) bool {
        if (self.hasDatabaseChanged()) {
            self.reopenDatabase();
            return true;
        }
        const db = self.activeDb() orelse return true;
        const version = db.dataVersion() catch return true;
        const day_num = localtime.LocalTime.system.dayNumber(clock.nowMs(self.io));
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
        const outcome = db.apply(action, clock.Clock.system(&self.io)) catch |err| {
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
            clock.Clock.system(&self.io),
        ) catch |err| {
            if (err == error.TaskChanged) self.reloadOrReport();
            self.setStaticMessage(storeErrorMessage(err));
            return;
        };
        self.applyOutcome(outcome);
    }

    fn handleKey(self: *AppState, key: vaxis.Key, win_width: u16, win_height: u16) !KeyResult {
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
                var pbuf: [view.max_delete_prompt_bytes]u8 = undefined;
                self.setDynamicMessage("{s}", .{view.formatDeletePrompt(&pbuf, sel.title)});
                self.rememberTitle(sel.title);
                self.confirm_delete = .{ .id = sel.id, .created_at_ms = sel.created_at_ms };
                self.mode = .confirm_delete;
            },
            .open_notes => {
                const sel = self.requireSelected() orelse return .none;
                self.notes_task = .{ .id = sel.id, .created_at_ms = sel.created_at_ms };
                @memcpy(self.notes_title_buf[0..sel.title.len], sel.title);
                self.notes_title_len = sel.title.len;
                self.note_index = 0;
                self.note_scroll = 0;
                self.note_line_offset = 0;
                self.mode = .notes;
                self.setStaticMessage(null);
                self.reloadNotes() catch |err| {
                    self.leaveNotesView(storeErrorMessage(err));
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
        const target = self.notes_task orelse {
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
                const hints = view.fitNotesHints(subviewFooterWidth(win_width, win_height));
                const frame = subviewFrame(win_width, win_height, hints.height());
                const visible_rows: usize = subviewListEnd(frame, self.notes_truncated) -|
                    frame.list_start;
                const selected_lines: usize = if (self.notes.len > 0)
                    self.note_rows[self.note_index].end - self.note_rows[self.note_index].start
                else
                    0;
                view.stepNoteCursor(
                    &self.note_index,
                    &self.note_line_offset,
                    self.notes.len,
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
                if (self.notes.len == 0) {
                    self.setStaticMessage("No note selected");
                    return .none;
                }
                self.setStaticMessage(null);
                const note = self.notes[self.note_index];
                return .{ .note_editor = .{ .edit = .{
                    .id = note.id,
                    .updated_at_ms = note.updated_at_ms,
                } } };
            },
            'x', 'X' => {
                if (self.notes.len == 0) {
                    self.setStaticMessage("No note selected");
                    return .none;
                }
                const note = self.notes[self.note_index];
                self.confirm_delete_note = .{ .id = note.id, .updated_at_ms = note.updated_at_ms };
                self.setStaticMessage("Delete note? y/n");
                self.mode = .confirm_delete_note;
            },
            else => {},
        }
        return .none;
    }

    fn handleConfirmDeleteNoteKey(self: *AppState, key: vaxis.Key) KeyResult {
        const target = self.confirm_delete_note;
        self.confirm_delete_note = null;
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
                const db = self.requireDb() orelse return .none;
                const target = self.history_rows[self.history_index];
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
        var buf: [16]u8 = undefined;
        self.original_settings = store.Settings.fromLoaded(self.loaded);

        const focus_str = std.fmt.bufPrint(&buf, "{d}", .{self.original_settings.focus_minutes}) catch return;
        self.focus_input.clearRetainingCapacity();
        self.focus_input.insertSliceAtCursor(focus_str) catch return;

        const rest_str = std.fmt.bufPrint(&buf, "{d}", .{self.original_settings.rest_minutes}) catch return;
        self.rest_input.clearRetainingCapacity();
        self.rest_input.insertSliceAtCursor(rest_str) catch return;

        self.settings_southern = self.loaded.southern_seasons;
        self.settings_field = .focus;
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

    fn syncAnim(self: *AppState, state: timer.State, step_now: bool) void {
        const scene = heron.Scene.fromTimerState(state);
        if (self.anim_scene != scene) {
            self.anim_scene = scene;
            self.anim_tick = 0;
        } else if (step_now and self.loaded.motion_enabled and self.terminal_focused) {
            self.anim_tick +%= 1;
        }
    }

    fn syncParticles(
        self: *AppState,
        now_ms: i64,
        state: timer.State,
        area: ?view.Rect,
        step_now: bool,
    ) void {
        const interior = area orelse {
            self.particle_area = null;
            self.particles_motion_was_on = self.loaded.motion_enabled;
            return;
        };
        if (!self.loaded.motion_enabled) {
            self.particles_motion_was_on = false;
            return;
        }

        const active_season = season.seasonAt(
            now_ms,
            localtime.LocalTime.system,
            self.loaded.southern_seasons,
        );
        const area_changed = if (self.particle_area) |prev|
            !prev.eql(interior)
        else
            true;
        if (!self.particles_motion_was_on or
            self.particle_season != active_season or
            area_changed)
        {
            self.particles.reset(active_season, interior, self.prng.random());
            self.particle_season = active_season;
            self.particle_area = interior;
            self.particles_motion_was_on = true;
            return;
        }

        if (step_now and
            particles.shouldStep(state, self.loaded.motion_enabled, self.terminal_focused))
        {
            self.particles.step(self.prng.random());
        }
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
                const clk = clock.Clock.system(&self.io);
                _ = db.addTask(valid, clk) catch |err| {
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
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.down, .{})) {
            self.settings_field = switch (self.settings_field) {
                .focus => .rest,
                .rest => .seasons,
                .seasons => .focus,
            };
            return .none;
        }
        if (key.matches(vaxis.Key.tab, .{ .shift = true }) or key.matches(vaxis.Key.up, .{})) {
            self.settings_field = switch (self.settings_field) {
                .focus => .seasons,
                .rest => .focus,
                .seasons => .rest,
            };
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

            const focus_min: u16 = @intCast(@divExact(durations.focus_ms, timer.ms_per_minute));
            const rest_min: u16 = @intCast(@divExact(durations.rest_ms, timer.ms_per_minute));
            const db = self.requireDb() orelse return .none;
            db.setSettings(self.original_settings, .{
                .focus_minutes = focus_min,
                .rest_minutes = rest_min,
                .southern_seasons = self.settings_southern,
            }) catch |err| {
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

        switch (self.settings_field) {
            .focus => try self.focus_input.update(.{ .key_press = key }),
            .rest => try self.rest_input.update(.{ .key_press = key }),
            .seasons => {
                if (key.matches(vaxis.Key.left, .{}) or
                    key.matches(vaxis.Key.right, .{}) or
                    key.matches(' ', .{}))
                {
                    self.settings_southern = !self.settings_southern;
                }
            },
        }
        return .none;
    }
};

fn ensurePrivateDataDir(io: std.Io, dir_path: [:0]const u8) !?[]const u8 {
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

fn statPresentId(db_path: [:0]const u8) ?watch.FileId {
    const st = watch_linux.statDatabase(db_path) catch return null;
    return switch (st) {
        .present => |id| id,
        .missing => null,
    };
}

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    dir_path: [:0]const u8,
    db_path: [:0]const u8,
) !void {
    const dir_warn = try ensurePrivateDataDir(io, dir_path);

    var quotes_path_buf: [paths.max_path_bytes]u8 = undefined;
    var quotes_disp_buf: [paths.max_path_bytes]u8 = undefined;
    const home = env_map.get("HOME");
    const quotes_path: ?[]const u8 = paths.quotesPath(&quotes_path_buf, .{
        .xdg_config_home = env_map.get("XDG_CONFIG_HOME"),
        .home = home,
    }) catch null;
    const quotes_display_path: []const u8 = if (quotes_path) |p|
        paths.shortenHome(&quotes_disp_buf, p, home)
    else
        "~/.config/kelou/quotes.txt";

    var app = try AppState.init(
        io,
        allocator,
        Palette.init(env_map.get("NO_COLOR")),
        dir_path,
        db_path,
        quotes_path,
        quotes_display_path,
    );
    defer app.deinit();
    if (dir_warn) |warn| app.setStaticMessage(warn);

    const efd_rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    const event_fd: std.posix.fd_t = switch (linux.errno(efd_rc)) {
        .SUCCESS => @intCast(efd_rc),
        else => return error.EventFdFailed,
    };
    defer _ = linux.close(event_fd);

    // Install before terminal setup so defer restores default handlers only
    // after loop.stop, vx.deinit, and tty.deinit finish leaving raw mode.
    installSignalHandlers(event_fd);
    defer restoreSignalHandlers();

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
    try enableFocusReporting(tty.writer());
    defer disableFocusReporting(tty.writer());
    try vx.setTitle(tty.writer(), open.window_title);
    try vx.queryTerminal(tty.writer(), query_timeout);

    while (!helper_ctx.quit_requested.load(.acquire)) {
        const event = loop.nextEvent() catch |err| switch (err) {
            error.Closed, error.EndOfStream => break,
            else => return err,
        };

        switch (event) {
            .quit => break,
            .focus_in => app.terminal_focused = true,
            .focus_out => app.terminal_focused = false,
            .key_press => |key| {
                const win = vx.window();
                const res = try app.handleKey(key, win.width, win.height);
                switch (res) {
                    .quit => break,
                    .none => {},
                    .note_editor => |action| try runNoteEditor(
                        io,
                        allocator,
                        env_map,
                        &vx,
                        &tty,
                        &loop,
                        &app,
                        action,
                    ),
                }
                try drawAndRender(&vx, &tty, &app, false);
            },
            .winsize => |ws| {
                try vx.resize(allocator, tty.writer(), ws);
                try drawAndRender(&vx, &tty, &app, false);
            },
            .tick => {
                const win = vx.window();
                if (app.syncOnTick(view.chooseLayout(win.width, win.height))) {
                    try drawAndRender(&vx, &tty, &app, true);
                }
            },
        }
    }
}

fn enableFocusReporting(writer: *std.Io.Writer) !void {
    try writer.writeAll(focus_reporting_set);
    try writer.flush();
}

fn disableFocusReporting(writer: *std.Io.Writer) void {
    writer.writeAll(focus_reporting_reset) catch return;
    writer.flush() catch {};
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
    action: NoteEditAction,
) !void {
    const initial: []const u8 = switch (action) {
        .add => "",
        .edit => |target| blk: {
            for (app.notes) |n| {
                if (n.id == target.id) break :blk n.body;
            }
            app.setStaticMessage("Note no longer exists");
            return;
        },
    };

    const env = editorEnv(env_map);
    const cmd = editor.chooseCommand(
        env,
        editor.lookupFallbacks(io, env_map.get("PATH")),
    ) orelse {
        app.setStaticMessage("No editor found; set $EDITOR");
        return;
    };

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_path = editor.createTempFile(&path_buf, env, initial) catch {
        app.setStaticMessage("Could not create temporary file");
        return;
    };

    const had_in_band_resize = vx.state.in_band_resize;
    // Hand the terminal back to cooked mode while the external editor runs.
    loop.stop();
    disableFocusReporting(tty.writer());
    vx.resetState(tty.writer()) catch {};
    // Use Linux kernel tcsetattr ioctl to match libvaxis's kernel termios struct.
    _ = linux.tcsetattr(tty.fd.handle, .FLUSH, &tty.termios);

    const exited_ok = editor.runEditor(io, env_map, cmd, temp_path) catch false;

    // Always restore raw mode, alt screen, resize reporting, and event loop.
    _ = try vaxis.Tty.makeRaw(tty.fd.handle);
    try vx.enterAltScreen(tty.writer());
    try enableFocusReporting(tty.writer());
    app.terminal_focused = true;
    try vx.setTitle(tty.writer(), open.window_title);
    // resetState turned off mode 2048 and Loop uninstalled SIGWINCH when in-band
    // resize was first detected, so re-enable mode 2048 (and detected keyboard/
    // unicode modes) so resizes keep arriving after the editor exits.
    try vx.enableDetectedFeatures(tty.writer());
    if (had_in_band_resize) {
        try tty.writer().writeAll(vaxis.ctlseqs.in_band_resize_set);
        try tty.writer().flush();
        vx.state.in_band_resize = true;
    }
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
            // Skip writing unchanged edits so viewing a note does not bump updated_at_ms.
            if (action == .edit and std.mem.eql(u8, body, initial)) {
                std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};
                app.setStaticMessage(null);
                return;
            }
            if (app.hasDatabaseChanged()) {
                app.reopenDatabase();
                app.setDynamicMessage(
                    "Database changed on disk; kept your text in {s}",
                    .{temp_path},
                );
                return;
            }
            const db = app.activeDb() orelse {
                app.setDynamicMessage("Database unavailable; kept your text in {s}", .{temp_path});
                return;
            };
            const clk = clock.Clock.system(&io);
            const save_result: store.Error!void = switch (action) {
                .edit => |target| db.editNote(target.id, target.updated_at_ms, body, clk),
                .add => |target| if (db.addNote(
                    target.id,
                    target.created_at_ms,
                    body,
                    clk,
                )) |_| {} else |err| err,
            };
            save_result catch |err| {
                app.setDynamicMessage(
                    "{s}; kept your text in {s}",
                    .{ storeErrorMessage(err), temp_path },
                );
                return;
            };
            std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};
            app.setStaticMessage(null);
            app.reloadOrReport();
        },
    }
}

fn drawAndRender(
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    app: *AppState,
    step_particles: bool,
) !void {
    _ = app.render_arena.reset(.retain_capacity);
    const win = vx.window();
    win.clear();
    win.hideCursor();

    const now_ms = clock.nowMs(app.io);
    if (app.mode == .notes or app.mode == .confirm_delete_note) {
        drawNotesView(win, app, now_ms);
    } else if (app.mode == .history) {
        drawHistoryView(win, app);
    } else {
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

        switch (view.chooseLayout(win.width, win.height)) {
            .full => drawMainFull(win, app, &model, now_ms, step_particles),
            .compact => {
                app.syncParticles(now_ms, model.state, null, false);
                drawMainCompact(win, app, &model);
            },
        }
        // Render while `model` is still on the stack: libvaxis cells borrow the
        // slices passed to `win.print` until `vx.render` flushes them.
        try vx.render(tty.writer());
        return;
    }

    try vx.render(tty.writer());
}

fn drawMainFull(
    win: vaxis.Window,
    app: *AppState,
    model: *const view.Model,
    now_ms: i64,
    step_particles: bool,
) void {
    const w = view.contentWidth(win.width);
    const ox = view.contentOriginX(win.width);

    // Header row: `kelou` dim on the left, local date dim on the right.
    printAt(win, 0, ox + 1, "kelou", .{ .dim = true });
    var date_buf: [view.max_day_heading_bytes]u8 = undefined;
    const raw_date = view.formatHeaderDate(&date_buf, now_ms, localtime.LocalTime.system);
    if (app.render_arena.allocator().dupe(u8, raw_date)) |date_str| {
        const date_w: u16 = @intCast(win.gwidth(date_str));
        if (w > date_w + 2) {
            printAt(win, 0, ox + w - 1 - date_w, date_str, .{ .dim = true });
        }
    } else |_| {}

    app.syncAnim(model.state, step_particles);
    const card = drawTimerCard(win, app, model);
    app.syncParticles(now_ms, model.state, card.particle_area, step_particles);
    if (app.loaded.motion_enabled) drawParticles(win, app, &card);

    const hint_avail: usize = w -| 2;
    const hints = mainFooterHints(app.mode, model.state, hint_avail);
    const hint_rows = @max(@as(u16, 1), hints.height());
    const hint_top = win.height -| hint_rows;
    const msg_row = hint_top -| 1;
    const quote_row = msg_row -| 1;
    const modal_rows = activeModalRows(app.mode);
    const list_start = card.outer.y + card.outer.h + 1;

    var draw_quote = false;
    if (modal_rows > 0) {
        const modal_end = if (quote_row >= list_start + modal_rows) quote_row else msg_row;
        const modal_start = modal_end -| modal_rows;
        const list_end = modal_start -| 1;
        _ = drawFullLists(win, app, model, ox, ox + w - 2, list_start, list_end);
        if (modal_start >= list_start -| 1) {
            drawModalAt(win, app, modal_start, ox + 2, ox + 16, ox + w - 2);
        }
        draw_quote = quote_row >= modal_start + modal_rows;
    } else {
        // Keep the quote row reserved when lists have comfortable room; on tight
        // full heights (like 60x20 with a wrapped footer), let Todo use
        // those rows and draw the quote only if the lists leave it free.
        const list_end = if (quote_row >= list_start + 4) quote_row -| 1 else msg_row;
        const split = splitFullLists(app, model, list_end -| list_start);
        const has_lists = (split.todo >= 2 and model.todo.len > 0) or
            (split.done >= 2 and model.done_today.len > 0);
        const quote_reserved = quote_row >= list_start and (!has_lists or list_end < quote_row);
        const stage_rect: ?view.Rect = if (app.mode == .main) view.computeStageRect(.{
            .content_x = ox,
            .content_w = w,
            .card_bottom_y = card.outer.y + card.outer.h,
            .quote_row = quote_row,
            .quote_drawn = quote_reserved,
            .has_lists = has_lists,
        }) else null;
        const list_right: u16 = if (stage_rect) |sr|
            (if (has_lists) sr.x - 2 else ox + w - 2)
        else
            ox + w - 2;
        const lists_end = drawFullLists(win, app, model, ox, list_right, list_start, list_end);
        draw_quote = quote_row >= list_start and (lists_end == list_start or quote_row > lists_end);
        if (draw_quote) {
            if (stage_rect) |sr| drawHeronStage(win, app, model.state, sr);
        }
    }

    if (draw_quote) {
        const quote = app.quoteLine();
        const max_q = w -| 2;
        const q_w: u16 = @min(@as(u16, @intCast(win.gwidth(quote))), max_q);
        const q_col = ox + (w -| q_w) / 2;
        printClipped(win, quote_row, q_col, max_q, quote, .{ .dim = true, .italic = true });
    }

    drawFooterAt(
        win,
        app,
        if (model.message.len > 0) model.message else null,
        hints,
        ox + 1,
        w -| 2,
        hint_top,
        msg_row,
    );
}

fn drawTimerCard(
    win: vaxis.Window,
    app: *AppState,
    model: *const view.Model,
) view.CardLayout {
    const cur_selected = if (model.selected) |s| s.is_current else false;
    const is_expired = model.state == .focus_expired or model.state == .rest_expired;

    const note_display: ?[]const u8 = if (!is_expired) blk: {
        const line = model.last_note_first_line orelse break :blk null;
        break :blk view.expandTabs(app.render_arena.allocator(), line) catch line;
    } else null;
    const expired_hint = "b for a break, Space for another focus";
    const sub_text: ?[]const u8 = if (is_expired) expired_hint else note_display;

    var until_buf: [view.max_until_suffix_bytes]u8 = undefined;
    const title_suffix: []const u8 = if (model.deadline_ms) |deadline| blk: {
        const raw = view.formatUntilSuffix(&until_buf, deadline, localtime.LocalTime.system);
        break :blk app.render_arena.allocator().dupe(u8, raw) catch "";
    } else "";

    const digits_cols: u16 = if (model.countdownText()) |cd|
        bigdigits.displayWidth(cd)
    else
        0;

    const card = view.computeCardLayout(.{
        .term_w = win.width,
        .term_h = win.height,
        .digits_cols = digits_cols,
        .title_cols = @intCast(win.gwidth(model.task_text)),
        .sub_cols = if (sub_text) |s| @intCast(win.gwidth(s)) else 0,
        .current_selected = cur_selected,
    });

    drawRoundedBox(
        win,
        card.outer,
        view.cardTitle(model.state),
        title_suffix,
        app.palette.cardBorderStyle(model.state),
        app.palette.stateStyle(model.state),
        app.palette.barFilledStyle(model.state),
    );

    if (model.countdownText()) |cd| {
        const rendered = bigdigits.render(cd);
        const dp = card.digits_pos.?;
        const dig_style = app.palette.cardDigitsStyle(model.state);
        for (0..bigdigits.height) |r| {
            const copy = app.render_arena.allocator().dupe(u8, rendered.row(r)) catch continue;
            printClipped(
                win,
                dp.y + @as(u16, @intCast(r)),
                dp.x,
                card.interior.x + card.interior.w -| dp.x,
                copy,
                dig_style,
            );
        }
    }

    if (card.cursor_x) |cx| {
        printAt(win, card.title_y, cx, "▌", app.palette.selectedStyle());
    }
    const title_style: vaxis.Style = if (!model.has_task)
        .{ .dim = true }
    else if (cur_selected)
        app.palette.selectedStyle()
    else
        .{ .bold = true };
    const title_text = truncateWithEllipsis(
        win,
        app.render_arena.allocator(),
        model.task_text,
        card.title_max_w,
    );
    printClipped(win, card.title_y, card.title_x, card.title_max_w, title_text, title_style);

    if (sub_text) |sub| {
        const sub_style: vaxis.Style = if (is_expired)
            .{ .fg = app.palette.fg(5) }
        else
            .{ .dim = true };
        const sub_display = truncateWithEllipsis(
            win,
            app.render_arena.allocator(),
            sub,
            card.sub_max_w,
        );
        printClipped(win, card.sub_y, card.sub_x, card.sub_max_w, sub_display, sub_style);
    }

    if (model.state == .idle) {
        var ready_buf: [64]u8 = undefined;
        const ready_hint = view.formatReadyHint(
            &ready_buf,
            model.focus_minutes,
            model.rest_minutes,
        );
        if (app.render_arena.allocator().dupe(u8, ready_hint)) |copy| {
            printClipped(win, card.bottom_y, card.title_x, card.title_max_w, copy, .{ .dim = true });
        } else |_| {}
    } else if (view.computeDropsLayout(model.interval_minutes, card.bar_w)) |drops| {
        const spent: u16 = if (model.progress) |p|
            drops.spentCount(p.elapsed_ms, p.interval_ms)
        else
            drops.count;
        const is_running = model.state == .focus_running or model.state == .rest_running;
        const pulse = is_running and app.loaded.motion_enabled and app.terminal_focused;
        drawDropsBar(
            win,
            card.bottom_y,
            card.bar_x,
            drops,
            spent,
            pulse,
            app.anim_tick,
            app.palette.barFilledStyle(model.state),
        );
    }

    return card;
}

fn drawDropsBar(
    win: vaxis.Window,
    row: u16,
    col: u16,
    drops: view.DropsLayout,
    spent: u16,
    pulse: bool,
    tick: u64,
    filled_style: vaxis.Style,
) void {
    const dim_style: vaxis.Style = .{ .dim = true };
    var i: u16 = 0;
    while (i < drops.count) : (i += 1) {
        const glyph: []const u8 = if (i < spent)
            "●"
        else if (i == spent)
            (if (pulse and tick % 4 < 2) "●" else "○")
        else
            "·";
        const style = if (i <= spent) filled_style else dim_style;
        win.writeCell(col + view.DropsLayout.offset(i), row, .{
            .char = .{ .grapheme = glyph, .width = 1 },
            .style = style,
        });
    }
}

fn drawHeronStage(
    win: vaxis.Window,
    app: *const AppState,
    state: timer.State,
    rect: view.Rect,
) void {
    const f = heron.frame(
        heron.Scene.fromTimerState(state),
        app.anim_tick,
        app.loaded.motion_enabled,
    );
    for (0..heron.rows) |r| {
        for (0..heron.cols) |c| {
            const cell = f.cells[r][c];
            if (cell.kind == .empty) continue;
            win.writeCell(rect.x + @as(u16, @intCast(c)), rect.y + @as(u16, @intCast(r)), .{
                .char = .{ .grapheme = cell.glyph(), .width = 1 },
                .style = app.palette.heronCellStyle(cell.kind, f.asleep),
            });
        }
    }
    for (f.overlays()) |ov| {
        win.writeCell(rect.x + ov.x, rect.y + ov.y, .{
            .char = .{ .grapheme = ov.text, .width = 1 },
            .style = app.palette.heronOverlayStyle(ov.kind),
        });
    }
}

fn drawParticles(win: vaxis.Window, app: *const AppState, card: *const view.CardLayout) void {
    for (app.particles.slice()) |p| {
        const dc = particles.drawableCell(p, card) orelse continue;
        win.writeCell(dc.x, dc.y, .{
            .char = .{ .grapheme = dc.glyph, .width = 1 },
            .style = app.palette.particleStyle(dc.color_index, dc.dim),
        });
    }
}

fn drawMainCompact(win: vaxis.Window, app: *AppState, model: *const view.Model) void {
    // Header row: Current + title on the left, phase and countdown on the right.
    printAt(win, 1, layout_pad, "Current", .{ .bold = true });

    const cur_selected = if (model.selected) |s| s.is_current else false;
    if (cur_selected) printAt(win, 1, layout_cursor_col, "▌", app.palette.selectedStyle());

    const status = model.statusText();
    const status_width = win.gwidth(status);
    const status_col: u16 = if (win.width > status_width + layout_pad)
        win.width - status_width - layout_pad
    else
        layout_value_col;

    const task_style: vaxis.Style = if (!model.has_task)
        .{ .dim = true }
    else if (cur_selected)
        app.palette.selectedStyle()
    else
        .{};
    const title_max_w = status_col -| (layout_value_col + 2);
    const task_disp = truncateWithEllipsis(
        win,
        app.render_arena.allocator(),
        model.task_text,
        title_max_w,
    );
    printClipped(
        win,
        1,
        layout_value_col,
        title_max_w,
        task_disp,
        task_style,
    );
    printAt(win, 1, status_col, status, app.palette.stateStyle(model.state));

    var next_row: u16 = 2;
    if (model.progress) |p| {
        const bar_width = win.width -| (layout_value_col + layout_pad);
        if (bar_width > 0) {
            const filled = view.progressFill(p.elapsed_ms, p.interval_ms, bar_width);
            drawProgressBar(
                win,
                next_row,
                layout_value_col,
                bar_width,
                filled,
                app.palette.barFilledStyle(model.state),
            );
            next_row += 1;
        }
    }

    // Optional Last note row under Current.
    if (model.last_note_first_line) |line| {
        const alloc = app.render_arena.allocator();
        const expanded = view.expandTabs(alloc, line) catch line;
        const note_max_w = win.width -| (layout_value_col + layout_pad);
        const display_line = truncateWithEllipsis(win, alloc, expanded, note_max_w);
        printAt(win, next_row, layout_pad, "Last note", .{ .dim = true });
        printClipped(
            win,
            next_row,
            layout_value_col,
            note_max_w,
            display_line,
            .{ .dim = true },
        );
        next_row += 1;
    }

    // Durations row.
    printAt(win, next_row, layout_pad, "Durations", .{ .dim = true });
    printAt(win, next_row, layout_value_col, model.durationsText(), .{ .dim = true });
    next_row += 2;

    const hint_width: usize = win.width -| 2;
    const hints = mainFooterHints(app.mode, model.state, hint_width);
    const hint_rows = @max(@as(u16, 1), hints.height());
    const hint_top = win.height -| hint_rows;
    const msg_row = hint_top -| 1;
    const quote_row = msg_row -| 1;
    const modal_rows = activeModalRows(app.mode);
    const modal_end = if (modal_rows > 0 and quote_row >= next_row + modal_rows)
        quote_row
    else
        msg_row;
    const modal_start = modal_end -| modal_rows;
    const list_end = if (modal_rows > 0) modal_start -| 1 else quote_row -| 1;

    drawLists(win, app, model, next_row, list_end);
    if (modal_rows > 0 and modal_start > 3) {
        drawModalAt(win, app, modal_start, layout_pad, layout_value_col, win.width -| layout_pad);
    }
    if (quote_row > next_row and (modal_rows == 0 or quote_row >= modal_start + modal_rows)) {
        printClipped(
            win,
            quote_row,
            layout_pad,
            win.width -| (layout_pad * 2),
            app.quoteLine(),
            .{ .dim = true, .italic = true },
        );
    }
    drawFooterAt(
        win,
        app,
        if (model.message.len > 0) model.message else null,
        hints,
        1,
        win.width -| 2,
        hint_top,
        msg_row,
    );
}

fn mainFooterHints(mode: Mode, state: timer.State, max_width: usize) view.WrappedHints {
    return switch (mode) {
        .new_task, .edit_title => view.fitTitleInputHints(max_width),
        .edit_settings => view.fitSettingsHints(max_width),
        .confirm_delete => view.fitConfirmDeleteHints(max_width),
        else => view.fitMainHints(state, max_width),
    };
}

fn activeModalRows(mode: Mode) u16 {
    return switch (mode) {
        .main, .confirm_delete, .notes, .confirm_delete_note, .history => 0,
        .new_task, .edit_title => 1,
        .edit_settings => 3,
    };
}

const ListArea = struct {
    top: u16,
    bottom: u16,
    cursor_col: u16,
    text_col: u16,
    right_pad: u16,
};

const ListRow = struct {
    text: []const u8,
    style: vaxis.Style = .{},
    selectable: bool = true,
    col: ?u16 = null,
    prefix: []const u8 = "",
    right_text: []const u8 = "",
};

fn printAt(win: vaxis.Window, row: u16, col: u16, text: []const u8, style: vaxis.Style) void {
    _ = win.print(&.{.{ .text = text, .style = style }}, .{
        .row_offset = row,
        .col_offset = col,
        .wrap = .none,
    });
}

fn printClipped(
    win: vaxis.Window,
    row: u16,
    col: u16,
    width: u16,
    text: []const u8,
    style: vaxis.Style,
) void {
    if (width == 0) return;
    const child = win.child(.{ .x_off = col, .y_off = row, .width = width, .height = 1 });
    _ = child.print(&.{.{ .text = text, .style = style }}, .{ .wrap = .none });
}

fn truncateWithEllipsis(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    text: []const u8,
    max_cols: u16,
) []const u8 {
    if (max_cols == 0) return "";
    if (win.gwidth(text) <= max_cols) return text;
    if (max_cols == 1) return "…";

    const budget = max_cols - 1;
    var used: u16 = 0;
    var cut: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |g| {
        const w = win.gwidth(g.bytes(text));
        if (used + w > budget) break;
        used += w;
        cut = g.start + g.len;
    }

    const prefix = std.mem.trimEnd(u8, text[0..cut], " ");
    const ellipsis = "…";
    const out = alloc.alloc(u8, prefix.len + ellipsis.len) catch return text[0..cut];
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..], ellipsis);
    return out;
}

fn drawProgressBar(
    win: vaxis.Window,
    row: u16,
    col: u16,
    width: u16,
    filled: u16,
    filled_style: vaxis.Style,
) void {
    const empty_style: vaxis.Style = .{ .dim = true };
    var i: u16 = 0;
    while (i < width) : (i += 1) {
        const is_filled = i < filled;
        win.writeCell(col + i, row, .{
            .char = .{ .grapheme = if (is_filled) "━" else "─", .width = 1 },
            .style = if (is_filled) filled_style else empty_style,
        });
    }
}

fn drawFooterAt(
    win: vaxis.Window,
    app: *const AppState,
    message: ?[]const u8,
    hints: view.WrappedHints,
    origin_x: u16,
    avail: u16,
    hint_top: u16,
    msg_row: u16,
) void {
    if (message) |msg| {
        if (msg.len > 0 and msg_row > 1) {
            const style = app.palette.messageStyle(app.isDeleteConfirm());
            printClipped(win, msg_row, origin_x, avail, msg, style);
        }
    }
    if (win.height <= 2 or avail == 0) return;

    for (hints.rows(), 0..) |row, ri| {
        const y = hint_top + @as(u16, @intCast(ri));
        if (y >= win.height) break;

        var x: u16 = origin_x;
        for (row.items(), 0..) |h, i| {
            if (i > 0) x += view.hint_gap;
            x = drawHint(win, y, x, h);
        }
    }
}

fn drawHint(win: vaxis.Window, row: u16, col: u16, h: view.Hint) u16 {
    printAt(win, row, col, h.key, .{ .bold = true });
    const label_col = col + @as(u16, @intCast(win.gwidth(h.key))) + 1;
    printAt(win, row, label_col, h.label, .{ .dim = true });
    return label_col + @as(u16, @intCast(win.gwidth(h.label)));
}

fn drawRoundedBox(
    win: vaxis.Window,
    rect: view.Rect,
    title: []const u8,
    title_suffix: []const u8,
    border_style: vaxis.Style,
    title_style: vaxis.Style,
    suffix_style: vaxis.Style,
) void {
    if (rect.w < 2 or rect.h < 2) return;
    const box = win.child(.{
        .x_off = rect.x,
        .y_off = rect.y,
        .width = rect.w,
        .height = rect.h,
    });

    _ = box.child(.{ .border = .{ .where = .all, .style = border_style } });
    const title_w: u16 = @intCast(box.gwidth(title));
    if (title_w > 0 and title_w + 5 <= rect.w) {
        const suffix_w: u16 = @intCast(box.gwidth(title_suffix));
        const show_suffix = view.cardTitleSuffixFits(rect.w, title_w, suffix_w);
        printAt(box, 0, 2, " ", border_style);
        printAt(box, 0, 3, title, title_style);
        var after_title: u16 = 3 + title_w;
        if (show_suffix) {
            printAt(box, 0, after_title, title_suffix, suffix_style);
            after_title += suffix_w;
        }
        printAt(box, 0, after_title, " ", border_style);
    }
}

fn drawScrollingList(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    area: ListArea,
    rows: []const ListRow,
    selected_item: ?usize,
    scroll_offset: *usize,
    selected_style: vaxis.Style,
) u16 {
    if (area.bottom <= area.top or rows.len == 0) {
        scroll_offset.* = 0;
        return 0;
    }

    const avail: usize = area.bottom - area.top;
    var sel_start: ?usize = null;
    if (selected_item) |target| {
        var item_idx: usize = 0;
        for (rows, 0..) |row, r| {
            if (!row.selectable) continue;
            if (item_idx == target) {
                sel_start = r;
                break;
            }
            item_idx += 1;
        }
    }

    const focus_top: ?usize = if (sel_start) |r| blk: {
        // Keep an immediately preceding heading visible with its first item.
        if (avail >= 2 and r > 0 and !rows[r - 1].selectable and rows[r - 1].text.len > 0) {
            break :blk r - 1;
        }
        break :blk r;
    } else null;

    const w = view.scrollWindow(scroll_offset, rows.len, avail, focus_top, sel_start, 0);
    for (rows[w.start..w.end], w.start..) |row, r| {
        const y = area.top + @as(u16, @intCast(r - w.start));
        const selected = sel_start == r;
        if (selected) printAt(win, y, area.cursor_col, "▌", selected_style);
        drawListRow(win, alloc, area, y, row, if (selected) selected_style else row.style);
    }
    return @intCast(w.end - w.start);
}

fn drawListRow(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    area: ListArea,
    y: u16,
    row: ListRow,
    style: vaxis.Style,
) void {
    if (row.text.len == 0 and row.prefix.len == 0 and row.right_text.len == 0) return;
    const col = row.col orelse area.text_col;
    const row_right = win.width -| area.right_pad;
    var text_col = col;
    if (row.prefix.len > 0) {
        const prefix_w: u16 = @intCast(win.gwidth(row.prefix));
        printClipped(win, y, col, row_right -| col, row.prefix, style);
        text_col = col + prefix_w;
    }
    const avail_w = row_right -| text_col;
    var text_w = avail_w;
    if (row.right_text.len > 0) {
        const rw: u16 = @intCast(win.gwidth(row.right_text));
        if (avail_w >= rw + 2 + min_note_text_cols_for_ts) {
            text_w = avail_w - rw - 2;
            printAt(win, y, row_right - rw, row.right_text, .{ .dim = true });
        }
    }
    const display_text = truncateWithEllipsis(win, alloc, row.text, text_w);
    printClipped(win, y, text_col, text_w, display_text, style);
}

const min_note_text_cols_for_ts: u16 = 10;

const SubviewFrame = struct {
    w: u16,
    header_row: u16,
    header_left: u16,
    header_right: u16,
    list_start: u16,
    msg_row: u16,
    hint_row: u16,
    cursor_col: u16,
    text_col: u16,
    right_pad: u16,
    footer_left: u16,
    footer_width: u16,
};

fn subviewFooterWidth(win_width: u16, win_height: u16) u16 {
    const is_full = view.chooseLayout(win_width, win_height) == .full;
    const w = if (is_full) view.contentWidth(win_width) else win_width;
    return w -| 2;
}

fn subviewFrame(win_width: u16, win_height: u16, hint_rows: u16) SubviewFrame {
    const is_full = view.chooseLayout(win_width, win_height) == .full;
    const w = if (is_full) view.contentWidth(win_width) else win_width;
    const ox = if (is_full) view.contentOriginX(win_width) else 0;
    const rows = @max(@as(u16, 1), hint_rows);
    const hint_row = win_height -| rows;
    const msg_row = hint_row -| 1;
    return .{
        .w = w,
        .header_row = 0,
        .header_left = ox + 1,
        .header_right = ox + w -| 1,
        .list_start = 2,
        .msg_row = msg_row,
        .hint_row = hint_row,
        .cursor_col = ox + 2,
        .text_col = ox + 4,
        .right_pad = win_width -| (ox + w -| 2),
        .footer_left = ox + 1,
        .footer_width = w -| 2,
    };
}

fn subviewListEnd(frame: SubviewFrame, truncated: bool) u16 {
    const notice_row = frame.msg_row -| 1;
    return if (truncated) notice_row -| 1 else frame.msg_row -| 1;
}

fn drawNotesHeader(win: vaxis.Window, app: *AppState, frame: SubviewFrame) void {
    const alloc = app.render_arena.allocator();
    const header_avail = frame.header_right -| frame.header_left;
    if (header_avail == 0) return;

    var count_buf: [view.max_note_count_bytes]u8 = undefined;
    const raw_count = view.formatNoteCount(&count_buf, app.notes.len);
    const count_str = alloc.dupe(u8, raw_count) catch "";
    const count_w: u16 = @intCast(count_str.len);
    const show_count = count_w > 0 and header_avail >= count_w + 2;
    const left_budget = if (show_count) header_avail - (count_w + 2) else header_avail;

    const prefix = "kelou › ";
    const suffix = " › Notes";
    const prefix_w: u16 = @intCast(win.gwidth(prefix));
    const suffix_w: u16 = @intCast(win.gwidth(suffix));
    const fixed_w = prefix_w + suffix_w;

    if (left_budget > fixed_w) {
        const title_budget = left_budget - fixed_w;
        const title_disp = truncateWithEllipsis(win, alloc, app.notesTitle(), title_budget);
        const title_w: u16 = @intCast(win.gwidth(title_disp));
        printAt(win, frame.header_row, frame.header_left, prefix, .{ .dim = true });
        printClipped(win, frame.header_row, frame.header_left + prefix_w, title_budget, title_disp, .{
            .dim = true,
        });
        printAt(win, frame.header_row, frame.header_left + prefix_w + title_w, suffix, .{
            .dim = true,
        });
    } else {
        printClipped(win, frame.header_row, frame.header_left, left_budget, "kelou › Notes", .{
            .dim = true,
        });
    }

    if (show_count) {
        printAt(win, frame.header_row, frame.header_right - count_w, count_str, .{ .dim = true });
    }
}

fn drawNoteRows(win: vaxis.Window, app: *AppState, now_ms: i64, area: ListArea) void {
    const alloc = app.render_arena.allocator();
    const selected = app.note_rows[app.note_index];
    const visible = view.scrollWindow(
        &app.note_scroll,
        app.note_rows[app.notes.len - 1].end,
        area.bottom - area.top,
        selected.start,
        selected.end - 1,
        app.note_line_offset,
    );

    // The screen was cleared before drawing. Gaps between ranges stay blank.
    for (app.notes, 0..) |note, i| {
        const rows = app.note_rows[i];
        if (rows.end <= visible.start) continue;
        if (rows.start >= visible.end) break;

        const style: vaxis.Style = if (i == app.note_index) app.palette.selectedStyle() else .{};
        var lines = std.mem.splitScalar(u8, note.body, '\n');
        for (rows.start..@min(rows.end, visible.end)) |r| {
            const line = lines.next().?;
            if (r < visible.start) continue;
            const y = area.top + @as(u16, @intCast(r - visible.start));
            var timestamp: []const u8 = "";
            if (r == rows.start) {
                if (i == app.note_index) printAt(win, y, area.cursor_col, "▌", style);
                var buf: [view.max_note_timestamp_bytes]u8 = undefined;
                const text = view.formatNoteTimestamp(&buf, note.updated_at_ms, now_ms, localtime.LocalTime.system);
                timestamp = alloc.dupe(u8, text) catch "";
            }
            drawListRow(win, alloc, area, y, .{
                .text = view.expandTabs(alloc, line) catch line,
                .right_text = timestamp,
            }, style);
        }
    }
}

fn drawNotesView(win: vaxis.Window, app: *AppState, now_ms: i64) void {
    const footer_w = subviewFooterWidth(win.width, win.height);
    const hints = if (app.mode == .confirm_delete_note)
        view.fitConfirmDeleteHints(footer_w)
    else
        view.fitNotesHints(footer_w);
    const frame = subviewFrame(win.width, win.height, hints.height());
    drawNotesHeader(win, app, frame);

    const notice_row = frame.msg_row -| 1;
    const list_end = subviewListEnd(frame, app.notes_truncated);
    const text_width = (win.width -| frame.right_pad) -| frame.text_col;

    if (app.notes.len == 0) {
        if (list_end > frame.list_start) {
            printClipped(
                win,
                frame.list_start,
                frame.text_col,
                text_width,
                "No notes yet. Press a to add one.",
                .{ .dim = true },
            );
        }
    } else if (list_end > frame.list_start and text_width > 0) {
        drawNoteRows(win, app, now_ms, .{
            .top = frame.list_start,
            .bottom = list_end,
            .cursor_col = frame.cursor_col,
            .text_col = frame.text_col,
            .right_pad = frame.right_pad,
        });
    }

    if (app.notes_truncated and notice_row > frame.header_row) {
        const notice = std.fmt.comptimePrint(
            "Showing the latest {d} notes",
            .{view.max_notes_items},
        );
        printClipped(win, notice_row, frame.cursor_col, frame.w -| 4, notice, .{ .dim = true });
    }

    drawFooterAt(
        win,
        app,
        app.activeMessage(),
        hints,
        frame.footer_left,
        frame.footer_width,
        frame.hint_row,
        frame.msg_row,
    );
}

fn drawHistoryView(win: vaxis.Window, app: *AppState) void {
    const hints = view.fitHistoryHints(subviewFooterWidth(win.width, win.height));
    const frame = subviewFrame(win.width, win.height, hints.height());
    const header_avail = frame.header_right -| frame.header_left;
    printClipped(win, frame.header_row, frame.header_left, header_avail, "kelou › History", .{
        .dim = true,
    });

    const notice_row = frame.msg_row -| 1;
    const list_end = subviewListEnd(frame, app.history_truncated);
    const text_width = (win.width -| frame.right_pad) -| frame.text_col;

    if (app.history_rows.len == 0) {
        if (list_end > frame.list_start) {
            printClipped(
                win,
                frame.list_start,
                frame.cursor_col,
                frame.w -| 4,
                "No completed tasks before today.",
                .{ .dim = true },
            );
        }
    } else if (list_end > frame.list_start and text_width > 0) {
        app.render_rows.clearRetainingCapacity();
        const done_style = app.palette.doneTitleStyle();
        outer: for (app.history_groups, 0..) |*group, gi| {
            if (gi > 0 and !app.pushRow(.{ .text = "", .selectable = false })) break;
            if (!app.pushRow(.{
                .text = group.heading(),
                .style = .{ .bold = true },
                .selectable = false,
                .col = frame.cursor_col,
            })) break;
            for (app.history_rows[group.start .. group.start + group.len]) |row| {
                if (!app.pushRow(.{
                    .text = row.title,
                    .prefix = "✓ ",
                    .style = done_style,
                })) break :outer;
            }
        }
        _ = drawScrollingList(
            win,
            app.render_arena.allocator(),
            .{
                .top = frame.list_start,
                .bottom = list_end,
                .cursor_col = frame.cursor_col,
                .text_col = frame.text_col,
                .right_pad = frame.right_pad,
            },
            app.render_rows.items,
            app.history_index,
            &app.history_scroll,
            app.palette.selectedStyle(),
        );
    }

    if (app.history_truncated and notice_row > frame.header_row) {
        const notice = std.fmt.comptimePrint("Showing the latest {d}", .{view.max_history_items});
        printClipped(win, notice_row, frame.cursor_col, frame.w -| 4, notice, .{ .dim = true });
    }

    drawFooterAt(
        win,
        app,
        app.activeMessage(),
        hints,
        frame.footer_left,
        frame.footer_width,
        frame.hint_row,
        frame.msg_row,
    );
}

fn splitFullLists(app: *const AppState, model: *const view.Model, avail: usize) view.ListSplit {
    const todo_rows = if (model.todo.len > 0)
        1 + model.todo.len + @intFromBool(app.todo_truncated)
    else
        0;
    const done_rows = if (model.done_today.len > 0)
        1 + model.done_today.len + @intFromBool(app.done_today_truncated)
    else
        0;
    return view.splitListRows(avail, todo_rows, done_rows, 2);
}

fn drawTodoRows(win: vaxis.Window, app: *AppState, model: *const view.Model, area: ListArea) u16 {
    app.render_rows.clearRetainingCapacity();
    for (model.todo) |item| {
        if (!app.pushRow(.{ .text = item.title })) break;
    }
    const sel_idx: ?usize = if (model.selected) |s| blk: {
        if (s.is_current) break :blk null;
        break :blk app.selection.last_index - @as(usize, @intFromBool(model.has_task));
    } else null;
    return drawScrollingList(
        win,
        app.render_arena.allocator(),
        area,
        app.render_rows.items,
        sel_idx,
        &app.selection.scroll_offset,
        app.palette.selectedStyle(),
    );
}

fn drawDoneRows(
    win: vaxis.Window,
    app: *AppState,
    items: []const store.TaskRow,
    top: u16,
    col: u16,
    text_width: u16,
) u16 {
    const style = app.palette.doneTitleStyle();
    const title_width = text_width -| 2;
    var row = top;
    for (items) |item| {
        printAt(win, row, col, "✓ ", style);
        const title = truncateWithEllipsis(win, app.render_arena.allocator(), item.title, title_width);
        printClipped(win, row, col + 2, title_width, title, style);
        row += 1;
    }
    return row;
}

fn drawFullLists(
    win: vaxis.Window,
    app: *AppState,
    model: *const view.Model,
    ox: u16,
    list_right: u16,
    start_row: u16,
    end_row: u16,
) u16 {
    const heading_col = ox + 2;
    const item_col = ox + 4;
    if (end_row <= start_row or list_right <= item_col) return start_row;
    const avail: usize = end_row - start_row;
    const right_pad = win.width -| list_right;
    const text_width = list_right -| item_col;

    const split = splitFullLists(app, model, avail);
    const todo_cap = split.todo;
    const done_cap = split.done;

    var row_y: u16 = start_row;
    var drawn_end: u16 = start_row;
    if (todo_cap >= 2 and model.todo.len > 0) {
        drawSectionHeading(
            win,
            app.render_arena.allocator(),
            row_y,
            heading_col,
            "Todo",
            2,
            model.todo.len,
        );
        row_y += 1;

        const body_cap = todo_cap - 1;
        const todo_notice = app.todo_truncated and body_cap >= 2;
        const todo_list_cap = body_cap - @intFromBool(todo_notice);
        row_y += drawTodoRows(win, app, model, .{
            .top = row_y,
            .bottom = row_y + @as(u16, @intCast(todo_list_cap)),
            .cursor_col = heading_col,
            .text_col = item_col,
            .right_pad = right_pad,
        });
        if (todo_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the oldest {d}",
                .{view.max_todo_items},
            );
            printClipped(win, row_y, item_col, text_width, notice, .{ .dim = true });
            row_y += 1;
        }
        drawn_end = row_y;
        row_y += 1;
    }

    if (done_cap >= 2 and model.done_today.len > 0 and row_y < end_row) {
        drawSectionHeading(
            win,
            app.render_arena.allocator(),
            row_y,
            heading_col,
            "Done today",
            2,
            model.done_today.len,
        );
        row_y += 1;

        const body_cap = done_cap - 1;
        const done_notice = app.done_today_truncated and body_cap >= 2;
        const done_item_cap = @min(model.done_today.len, body_cap - @intFromBool(done_notice));
        const items = model.done_today[0..@min(done_item_cap, end_row - row_y)];
        row_y = drawDoneRows(win, app, items, row_y, item_col, text_width);
        if (done_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the latest {d}",
                .{view.max_done_today_items},
            );
            printClipped(win, row_y, item_col, text_width, notice, .{ .dim = true });
            row_y += 1;
        }
        drawn_end = row_y;
    }
    return drawn_end;
}

fn drawSectionHeading(
    win: vaxis.Window,
    alloc: std.mem.Allocator,
    row: u16,
    col: u16,
    heading: []const u8,
    count_gap: u16,
    count: usize,
) void {
    printAt(win, row, col, heading, .{ .bold = true });
    var count_buf: [16]u8 = undefined;
    const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{count}) catch return;
    const count_copy = alloc.dupe(u8, count_str) catch return;
    printAt(win, row, col + @as(u16, @intCast(heading.len)) + count_gap, count_copy, .{
        .dim = true,
    });
}

fn drawLists(
    win: vaxis.Window,
    app: *AppState,
    model: *const view.Model,
    start_row: u16,
    end_row: u16,
) void {
    if (end_row <= start_row) return;
    const avail: usize = end_row - start_row;
    const text_width = win.width -| (layout_value_col + layout_pad);
    if (text_width == 0) return;

    const todo_rows = model.todo.len + @intFromBool(app.todo_truncated);
    const done_rows = model.done_today.len + @intFromBool(app.done_today_truncated);
    const split = view.splitListRows(avail, todo_rows, done_rows, 1);
    const todo_cap = split.todo;
    const done_cap = split.done;

    var row_y: u16 = start_row;
    if (todo_cap > 0) {
        const todo_notice = app.todo_truncated and todo_cap >= 2;
        const todo_list_cap = todo_cap - @intFromBool(todo_notice);
        drawSectionHeading(
            win,
            app.render_arena.allocator(),
            row_y,
            layout_pad,
            "Todo",
            2,
            model.todo.len,
        );
        row_y += drawTodoRows(win, app, model, .{
            .top = row_y,
            .bottom = row_y + @as(u16, @intCast(todo_list_cap)),
            .cursor_col = layout_cursor_col,
            .text_col = layout_value_col,
            .right_pad = layout_pad,
        });
        if (todo_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the oldest {d}",
                .{view.max_todo_items},
            );
            printAt(win, row_y, layout_value_col, notice, .{ .dim = true });
            row_y += 1;
        }
        row_y += 1;
    }

    if (done_cap > 0 and row_y < end_row) {
        const done_notice = app.done_today_truncated and done_cap >= 2;
        const done_item_cap = @min(model.done_today.len, done_cap - @intFromBool(done_notice));
        // Compact label column leaves 3 cells between "Done today" (cols 2..11)
        // and the `✓ ` item column (col 16), so a 1-cell gap fits up to "100".
        drawSectionHeading(
            win,
            app.render_arena.allocator(),
            row_y,
            layout_pad,
            "Done today",
            1,
            model.done_today.len,
        );
        const items = model.done_today[0..@min(done_item_cap, end_row - row_y)];
        row_y = drawDoneRows(win, app, items, row_y, layout_value_col, text_width);
        if (done_notice and row_y < end_row) {
            const notice = std.fmt.comptimePrint(
                "Showing the latest {d}",
                .{view.max_done_today_items},
            );
            printAt(win, row_y, layout_value_col, notice, .{ .dim = true });
        }
    }
}

fn drawModalAt(
    win: vaxis.Window,
    app: *AppState,
    row: u16,
    label_col: u16,
    value_col: u16,
    right_col: u16,
) void {
    switch (app.mode) {
        .main, .confirm_delete, .notes, .confirm_delete_note, .history => {},
        .new_task, .edit_title => {
            const prompt = if (app.mode == .new_task) "New task" else "Edit title";
            printAt(win, row, label_col, prompt, .{ .bold = true });

            const input_width = right_col -| value_col;
            if (input_width > 0) {
                const input_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row,
                    .width = input_width,
                    .height = 1,
                });
                app.title_input.draw(input_win);
            }
        },
        .edit_settings => {
            const fields = [_]struct { field: SettingsField, label: []const u8 }{
                .{ .field = .focus, .label = "Focus (min)" },
                .{ .field = .rest, .label = "Break (min)" },
                .{ .field = .seasons, .label = "Seasons" },
            };
            for (fields, 0..) |f, idx| {
                const y = row + @as(u16, @intCast(idx));
                const sel = app.settings_field == f.field;
                if (sel) printAt(win, y, label_col, "▌", app.palette.selectedStyle());
                printAt(
                    win,
                    y,
                    label_col + 2,
                    f.label,
                    if (sel) app.palette.selectedStyle() else .{ .dim = true },
                );
            }

            const avail_width = right_col -| value_col;
            const field_width: u16 = @min(avail_width, 12);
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
                // Draw the active text field last so libvaxis places the cursor in it.
                if (app.settings_field == .focus) {
                    app.rest_input.draw(rest_win);
                    app.focus_input.draw(focus_win);
                } else {
                    app.focus_input.draw(focus_win);
                    app.rest_input.draw(rest_win);
                }
                if (app.settings_field == .seasons) win.hideCursor();
            }

            const season_label = if (app.settings_southern) "‹ Southern ›" else "‹ Northern ›";
            printClipped(
                win,
                row + 2,
                value_col,
                avail_width,
                season_label,
                if (app.settings_field == .seasons) .{ .bold = true } else .{},
            );
        },
    }
}

fn capSlice(comptime T: type, items: []T, limit: usize, keep_tail: bool) struct {
    items: []T,
    truncated: bool,
} {
    if (items.len <= limit) return .{ .items = items, .truncated = false };
    return .{
        .items = if (keep_tail) items[items.len - limit ..] else items[0..limit],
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

fn storeErrorMessage(err: ReloadError) []const u8 {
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

const test_support = @import("test_support.zig");

const TestApp = struct {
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
        var app = try AppState.init(
            std.testing.io,
            allocator,
            Palette.init("1"),
            dir_path,
            db_path,
            null,
            "~/.config/kelou/quotes.txt",
        );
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
    try std.testing.expectEqual(b, app.notes[app.note_index].id);
    _ = try app.handleKey(.{ .codepoint = 'y' }, 80, 24);
    try std.testing.expectEqual(@as(usize, 1), app.notes.len);
    try std.testing.expectEqual(c, app.notes[0].id);

    _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);
    const later = t + 1;
    try other.editNote(c, t, "Revised", clock.Clock.fixed(&later));
    try std.testing.expect(app.syncOnTick(.full));
    try std.testing.expectEqual(Mode.notes, app.mode);
    try std.testing.expectEqualStrings("Revised", app.notes[app.note_index].body);

    _ = try app.handleKey(.{ .codepoint = 'x' }, 80, 24);
    try other.deleteNote(c, later);
    try std.testing.expect(app.syncOnTick(.full));
    try std.testing.expectEqual(Mode.notes, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.notes.len);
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

    const focus_text = try ctx.app.focus_input.toOwnedContents(allocator);
    defer allocator.free(focus_text);
    const rest_text = try ctx.app.rest_input.toOwnedContents(allocator);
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
        app.focus_input.clearRetainingCapacity();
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
    app.focus_input.clearRetainingCapacity();
    try sendSettingsAscii(app, "30");
    app.settings_southern = true;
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
    try std.testing.expectEqual(first, app.notes[app.note_index].id);

    const later = t + 1;
    try other.editNote(first, t, "Short", clock.Clock.fixed(&later));
    try std.testing.expect(app.syncOnTick(.full));
    _ = try app.handleKey(.{ .codepoint = 'j' }, 80, 24);
    try std.testing.expectEqual(second, app.notes[app.note_index].id);
}
