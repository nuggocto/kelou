const std = @import("std");
const linux = std.os.linux;
const vaxis = @import("vaxis");

const clock = @import("clock.zig");
const inotify = @import("inotify.zig");
const keymap = @import("keymap.zig");
const store = @import("store.zig");
const task = @import("task.zig");
const timer = @import("timer.zig");
const transition = @import("transition.zig");
const view = @import("view.zig");

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    tick,
    db_changed,
    quit,
};

const Mode = enum {
    main,
    new_task,
    edit_title,
    edit_durations,
};

const DurationField = enum {
    focus,
    rest,
};

const query_timeout = std.Io.Duration.fromMilliseconds(250);
const db_filename = "kelou.db";
const journal_filename = "kelou.db-journal";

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
    io: std.Io,
    loop: *vaxis.Loop(Event),
    dir_path: [:0]const u8,
    event_fd: std.posix.fd_t,
    stop_requested: std.atomic.Value(bool) = .init(false),
};

fn helperThreadMain(ctx: *HelperContext) void {
    var watcher: inotify.DirWatcher = .{};
    defer watcher.deinit();

    watcher.watchDir(ctx.dir_path) catch {};

    while (!ctx.stop_requested.load(.acquire)) {
        const now_ms = clock.nowMs(ctx.io);
        const timeout_ms: i32 = @intCast(1_000 - @mod(now_ms, 1_000));

        var fds: [2]std.posix.pollfd = undefined;
        var nfds: usize = 1;
        fds[0] = .{ .fd = ctx.event_fd, .events = std.posix.POLL.IN, .revents = 0 };
        if (watcher.fileDescriptor()) |wfd| {
            fds[1] = .{ .fd = wfd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds = 2;
        }

        const ready = std.posix.poll(fds[0..nfds], timeout_ms) catch continue;
        if (ready == 0) {
            _ = ctx.loop.tryPostEvent(.tick) catch {};
            continue;
        }

        if (fds[0].revents & std.posix.POLL.IN != 0) {
            var counter_buf: [8]u8 = undefined;
            _ = std.posix.read(ctx.event_fd, &counter_buf) catch {};
            if (ctx.stop_requested.load(.acquire)) break;
            _ = ctx.loop.tryPostEvent(.quit) catch {};
            break;
        }

        if (nfds == 2 and fds[1].revents & std.posix.POLL.IN != 0) {
            var saw_db_event = false;
            while (watcher.readEvents() catch null) |ev| {
                if (std.mem.eql(u8, ev.name, db_filename) or
                    std.mem.eql(u8, ev.name, journal_filename))
                {
                    saw_db_event = true;
                }
            }
            if (saw_db_event) {
                _ = ctx.loop.tryPostEvent(.db_changed) catch {};
            }
        }
    }
}

const AppState = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    db: *store.Store,
    last_data_version: i64,
    title_buf: [task.max_title_bytes]u8 = undefined,
    loaded: store.Loaded = undefined,
    mode: Mode = .main,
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
            .last_data_version = try db.dataVersion(),
            .title_input = vaxis.widgets.TextInput.init(allocator),
            .focus_input = vaxis.widgets.TextInput.init(allocator),
            .rest_input = vaxis.widgets.TextInput.init(allocator),
        };
        errdefer self.deinit();
        try self.reload();
        return self;
    }

    fn deinit(self: *AppState) void {
        self.title_input.deinit();
        self.focus_input.deinit();
        self.rest_input.deinit();
    }

    fn reload(self: *AppState) !void {
        self.loaded = try self.db.load(&self.title_buf);
        self.last_data_version = try self.db.dataVersion();
    }

    fn syncIfExternalChange(self: *AppState) void {
        const version = self.db.dataVersion() catch return;
        if (version == self.last_data_version) return;
        self.reload() catch |err| {
            self.message = storeErrorMessage(err);
        };
    }

    fn applyAction(self: *AppState, action: transition.Action) void {
        const now_ms = clock.nowMs(self.io);
        const outcome = self.db.apply(action, now_ms) catch |err| {
            self.message = storeErrorMessage(err);
            return;
        };

        switch (outcome) {
            .changed => {
                self.message = null;
                self.reload() catch |err| {
                    self.message = storeErrorMessage(err);
                };
            },
            .no_op => self.message = null,
            .refused => |reason| {
                self.message = switch (reason) {
                    .stop_focus_first => "Stop focus first",
                    .no_current_task => "Pick a task first",
                };
            },
        }
    }

    fn handleKey(self: *AppState, key: vaxis.Key) !bool {
        if (key.matches('c', .{ .ctrl = true })) return true;

        return switch (self.mode) {
            .main => self.handleMainKey(key),
            .new_task, .edit_title => try self.handleTitleInputKey(key),
            .edit_durations => try self.handleDurationInputKey(key),
        };
    }

    fn handleMainKey(self: *AppState, key: vaxis.Key) bool {
        const mods: keymap.Modifiers = .{
            .shift = key.mods.shift,
            .ctrl = key.mods.ctrl,
            .alt = key.mods.alt,
            .super = key.mods.super,
        };
        const cmd = keymap.mapKey(key.codepoint, mods) orelse return false;

        switch (cmd) {
            .quit => return true,
            .new_task => {
                const state = timer.stateAt(self.loaded.snapshot.timer, clock.nowMs(self.io));
                if (state == .focus_running or state == .focus_paused) {
                    self.message = "Stop focus first";
                    return false;
                }
                self.title_input.clearRetainingCapacity();
                self.message = null;
                self.mode = .new_task;
            },
            .edit_title => {
                const current_title = self.loaded.current_title orelse {
                    self.message = "No current task";
                    return false;
                };
                self.title_input.clearRetainingCapacity();
                self.title_input.insertSliceAtCursor(current_title) catch {
                    self.message = "Out of memory";
                    return false;
                };
                self.message = null;
                self.mode = .edit_title;
            },
            .delete_task => {
                const current_id = self.loaded.snapshot.current orelse {
                    self.message = "No current task";
                    return false;
                };
                self.applyAction(.{ .delete_task = current_id });
            },
            .space => {
                const state = timer.stateAt(self.loaded.snapshot.timer, clock.nowMs(self.io));
                self.applyAction(keymap.resolveSpace(state));
            },
            .pause_resume => self.applyAction(.toggle),
            .start_break => self.applyAction(.start_break),
            .stop => self.applyAction(.stop),
            .edit_durations => {
                self.openDurationForm();
            },
        }
        return false;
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
        self.message = null;
        self.mode = .edit_durations;
    }

    fn handleTitleInputKey(self: *AppState, key: vaxis.Key) !bool {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.mode = .main;
            self.message = null;
            return false;
        }
        if (key.matches(vaxis.Key.tab, .{})) return false;

        if (key.matches(vaxis.Key.enter, .{})) {
            const raw = try self.title_input.toOwnedContents(self.allocator);
            defer self.allocator.free(raw);

            const valid = task.validateTitle(raw) catch |err| {
                self.message = titleErrorMessage(err);
                return false;
            };

            if (self.mode == .new_task) {
                const task_id = self.db.createTask(valid) catch |err| {
                    self.message = storeErrorMessage(err);
                    return false;
                };
                self.mode = .main;
                self.applyAction(.{ .switch_task = task_id });
            } else {
                const current_id = self.loaded.snapshot.current orelse {
                    self.mode = .main;
                    self.message = "No current task";
                    return false;
                };
                self.db.renameTask(current_id, valid) catch |err| {
                    self.message = storeErrorMessage(err);
                    return false;
                };
                self.mode = .main;
                self.message = null;
                try self.reload();
            }
            return false;
        }

        try self.title_input.update(.{ .key_press = key });
        return false;
    }

    fn handleDurationInputKey(self: *AppState, key: vaxis.Key) !bool {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.mode = .main;
            self.message = null;
            return false;
        }
        if (key.matches(vaxis.Key.tab, .{})) {
            self.duration_field = if (self.duration_field == .focus) .rest else .focus;
            return false;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const focus_raw = try self.focus_input.toOwnedContents(self.allocator);
            defer self.allocator.free(focus_raw);
            const rest_raw = try self.rest_input.toOwnedContents(self.allocator);
            defer self.allocator.free(rest_raw);

            const durations = view.parseDurationForm(focus_raw, rest_raw) catch {
                self.message = "Durations must be whole minutes from 1 to 180";
                return false;
            };

            self.db.setDurations(durations) catch |err| {
                self.message = storeErrorMessage(err);
                return false;
            };
            self.mode = .main;
            self.message = null;
            try self.reload();
            return false;
        }

        const active = switch (self.duration_field) {
            .focus => &self.focus_input,
            .rest => &self.rest_input,
        };
        try active.update(.{ .key_press = key });
        return false;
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

    var db = try store.Store.open(db_path, .create, .{});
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
        .io = io,
        .loop = &loop,
        .dir_path = dir_path,
        .event_fd = event_fd,
    };
    const helper = try std.Thread.spawn(.{}, helperThreadMain, .{&helper_ctx});
    defer {
        helper_ctx.stop_requested.store(true, .release);
        writeEventFd(event_fd);
        helper.join();
    }

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), query_timeout);

    while (true) {
        const event = loop.nextEvent() catch |err| switch (err) {
            error.Closed, error.EndOfStream => break,
            else => return err,
        };

        switch (event) {
            .quit => break,
            .key_press => |key| {
                const should_quit = try app.handleKey(key);
                if (should_quit) break;
                draw(&vx, &app);
                try vx.render(tty.writer());
            },
            .winsize => |ws| {
                try vx.resize(allocator, tty.writer(), ws);
                draw(&vx, &app);
                try vx.render(tty.writer());
            },
            .tick => {
                app.syncIfExternalChange();
                draw(&vx, &app);
                try vx.render(tty.writer());
            },
            .db_changed => {
                app.syncIfExternalChange();
                draw(&vx, &app);
                try vx.render(tty.writer());
            },
        }
    }
}

fn draw(vx: *vaxis.Vaxis, app: *AppState) void {
    const win = vx.window();
    win.clear();
    win.hideCursor();

    const now_ms = clock.nowMs(app.io);
    const model = view.build(app.loaded, now_ms, app.message);

    const pad: u16 = 2;
    const label_width: u16 = 14;
    const value_col = pad + label_width;

    // Header row: Current + title on the left, phase and countdown on the right.
    _ = win.print(&.{.{
        .text = "Current",
        .style = .{ .bold = true },
    }}, .{ .row_offset = 1, .col_offset = pad });

    const task_style: vaxis.Style = if (model.has_task) .{} else .{ .dim = true };
    _ = win.print(&.{.{
        .text = model.task_text,
        .style = task_style,
    }}, .{ .row_offset = 1, .col_offset = value_col, .wrap = .none });

    const status = model.statusText();
    const status_width = win.gwidth(status);
    const status_col: u16 = if (win.width > status_width + pad)
        win.width - status_width - pad
    else
        value_col;
    _ = win.print(&.{.{
        .text = status,
        .style = .{ .bold = true },
    }}, .{ .row_offset = 1, .col_offset = status_col, .wrap = .none });

    // Durations row.
    _ = win.print(&.{.{
        .text = "Durations",
        .style = .{ .dim = true },
    }}, .{ .row_offset = 3, .col_offset = pad });
    _ = win.print(&.{.{
        .text = model.durationsText(),
        .style = .{ .dim = true },
    }}, .{ .row_offset = 3, .col_offset = value_col, .wrap = .none });

    // Modal input area when adding/editing a title or editing durations.
    switch (app.mode) {
        .main => {},
        .new_task, .edit_title => {
            const prompt = if (app.mode == .new_task) "New task" else "Edit title";
            _ = win.print(&.{.{
                .text = prompt,
                .style = .{ .bold = true },
            }}, .{ .row_offset = 5, .col_offset = pad });

            const input_width = win.width -| (value_col + pad);
            if (input_width > 0) {
                const input_win = win.child(.{
                    .x_off = value_col,
                    .y_off = 5,
                    .width = input_width,
                    .height = 1,
                });
                app.title_input.draw(input_win);
            }
            _ = win.print(&.{.{
                .text = "Enter save  Esc cancel",
                .style = .{ .dim = true },
            }}, .{ .row_offset = 6, .col_offset = value_col });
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

            _ = win.print(&.{.{
                .text = "Focus (min)",
                .style = focus_style,
            }}, .{ .row_offset = 5, .col_offset = pad });
            _ = win.print(&.{.{
                .text = "Break (min)",
                .style = rest_style,
            }}, .{ .row_offset = 6, .col_offset = pad });

            const field_width: u16 = @min(win.width -| (value_col + pad), 12);
            if (field_width > 0) {
                const focus_win = win.child(.{
                    .x_off = value_col,
                    .y_off = 5,
                    .width = field_width,
                    .height = 1,
                });
                const rest_win = win.child(.{
                    .x_off = value_col,
                    .y_off = 6,
                    .width = field_width,
                    .height = 1,
                });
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
            }}, .{ .row_offset = 7, .col_offset = value_col });
        },
    }

    // Message line.
    if (model.message.len > 0) {
        _ = win.print(&.{.{
            .text = model.message,
            .style = .{ .bold = true },
        }}, .{ .row_offset = 9, .col_offset = pad });
    }

    // Key-hint line at the bottom.
    if (win.height > 2) {
        _ = win.print(&.{.{
            .text = view.key_hints,
            .style = .{ .dim = true },
        }}, .{ .row_offset = win.height - 2, .col_offset = pad, .wrap = .none });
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

fn storeErrorMessage(err: store.Error) []const u8 {
    return switch (err) {
        error.Busy => "Database is busy; try again",
        error.SchemaTooNew => "This kelou is older than the database",
        error.Corrupt, error.CorruptState => "Database is damaged",
        error.Empty => "Title cannot be empty",
        error.TooLong => "Title must be at most 256 bytes",
        error.ControlChar => "Title cannot contain control characters",
        error.InvalidUtf8 => "Title must be valid UTF-8",
        else => "Database error",
    };
}
