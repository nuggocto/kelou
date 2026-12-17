//! Runs the terminal loop and hands the terminal to the note editor when requested.

const std = @import("std");
const vaxis = @import("vaxis");
const linux = std.os.linux;

const open = @import("../cli/open.zig");
const clock = @import("../platform/clock.zig");
const localtime = @import("../platform/localtime.zig");
const paths = @import("../platform/paths.zig");
const store = @import("../storage/store.zig");

const application = @import("app.zig");
const frame = @import("draw/frame.zig");
const editor = @import("editor.zig");
const geometry = @import("view/layout.zig");

const AppState = application.AppState;
const NoteEditAction = application.NoteEditAction;
const Renderer = @import("draw/renderer.zig").Renderer;

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    focus_in,
    focus_out,
    tick,
    quit,
};

const query_timeout = std.Io.Duration.fromMilliseconds(250);
const poll_interval_ms: i32 = 250;
// DEC private mode 1004: report focus_in / focus_out without enabling mouse tracking.
const focus_reporting_set = "\x1b[?1004h";
const focus_reporting_reset = "\x1b[?1004l";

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

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    dir_path: [:0]const u8,
    db_path: [:0]const u8,
) !void {
    const dir_warn = try application.ensurePrivateDataDir(io, dir_path);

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

    var renderer = Renderer.init(allocator, env_map.get("NO_COLOR"), @bitCast(clock.nowMs(io)));
    defer renderer.deinit();

    var app = try AppState.init(io, allocator, .{
        .dir_path = dir_path,
        .db_path = db_path,
        .quotes_path = quotes_path,
        .quotes_display_path = quotes_display_path,
        .time_source = clock.Clock.system(&io),
        .calendar = localtime.LocalTime.system,
    });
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
                try frame.drawAndRender(&vx, &tty, &renderer, &app, .redraw);
            },
            .winsize => |ws| {
                try vx.resize(allocator, tty.writer(), ws);
                try frame.drawAndRender(&vx, &tty, &renderer, &app, .redraw);
            },
            .tick => {
                const win = vx.window();
                if (app.syncOnTick(geometry.chooseLayout(win.width, win.height))) {
                    try frame.drawAndRender(&vx, &tty, &renderer, &app, .tick);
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
            for (app.notes.items) |n| {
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
            const clk = app.time_source;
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
                    .{ application.storeErrorMessage(err), temp_path },
                );
                return;
            };
            std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};
            app.setStaticMessage(null);
            app.reloadOrReport();
        },
    }
}
