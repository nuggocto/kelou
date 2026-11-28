const std = @import("std");
const linux = std.os.linux;
const clock = @import("clock.zig");
const store = @import("store.zig");
const watch = @import("watch.zig");
const waybar = @import("waybar.zig");

const watch_mask: u32 =
    linux.IN.MODIFY |
    linux.IN.CLOSE_WRITE |
    linux.IN.CREATE |
    linux.IN.DELETE |
    linux.IN.MOVED_FROM |
    linux.IN.MOVED_TO |
    linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF;

/// Real Linux watcher platform backed by inotify, POSIX poll, and stdout.
/// All buffers live on the struct so the watcher allocates nothing per tick.
pub const LinuxPlatform = struct {
    io: std.Io,
    inotify_fd: ?std.posix.fd_t = null,
    watch_wd: ?i32 = null,
    event_buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined,
    event_pos: usize = 0,
    event_end: usize = 0,
    stdout_buf: [waybar.max_line_bytes]u8 = undefined,

    pub fn init(io: std.Io) LinuxPlatform {
        // Ignore SIGPIPE so a closed Waybar pipe surfaces as error.BrokenPipe
        // instead of terminating before defer cleanup runs.
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.PIPE, &act, null);

        return .{ .io = io };
    }

    pub fn deinit(self: *LinuxPlatform) void {
        if (self.inotify_fd) |fd| {
            _ = linux.close(fd);
            self.inotify_fd = null;
            self.watch_wd = null;
        }
    }

    pub fn nowMs(self: *LinuxPlatform) i64 {
        return clock.nowMs(self.io);
    }

    pub fn fileExists(self: *LinuxPlatform, path: [:0]const u8) std.Io.Dir.AccessError!bool {
        std.Io.Dir.cwd().access(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    pub fn openStore(_: *LinuxPlatform, db_path: [:0]const u8) store.Error!store.Store {
        return store.Store.open(db_path, .read_only, .{});
    }

    pub fn watchDir(self: *LinuxPlatform, dir_path: [:0]const u8) !void {
        const fd = self.inotify_fd orelse blk: {
            const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    const new_fd: std.posix.fd_t = @intCast(rc);
                    self.inotify_fd = new_fd;
                    break :blk new_fd;
                },
                else => return error.InotifyInitFailed,
            }
        };

        if (self.watch_wd) |old_wd| {
            _ = linux.inotify_rm_watch(fd, old_wd);
            self.watch_wd = null;
            self.event_pos = 0;
            self.event_end = 0;
        }

        const wd_rc = linux.inotify_add_watch(fd, dir_path.ptr, watch_mask);
        switch (linux.errno(wd_rc)) {
            .SUCCESS => self.watch_wd = @intCast(wd_rc),
            .NOENT => return error.FileNotFound,
            .ACCES => return error.AccessDenied,
            else => return error.InotifyWatchFailed,
        }
    }

    pub fn wait(self: *LinuxPlatform, timeout_ms: ?u32) !?watch.FsEvent {
        if (self.popBufferedEvent()) |ev| return ev;

        const poll_timeout: i32 = if (timeout_ms) |ms|
            @intCast(@min(ms, std.math.maxInt(i32)))
        else
            -1;

        const fd = self.inotify_fd orelse {
            _ = try std.posix.poll(&.{}, poll_timeout);
            return null;
        };

        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&fds, poll_timeout);
        if (ready == 0) return null;

        const n = std.posix.read(fd, &self.event_buf) catch |err| switch (err) {
            error.WouldBlock => return null,
            else => return err,
        };
        self.event_pos = 0;
        self.event_end = n;
        return self.popBufferedEvent();
    }

    pub fn writeLine(self: *LinuxPlatform, bytes: []const u8) !void {
        var writer: std.Io.File.Writer = .initStreaming(
            .stdout(),
            self.io,
            &self.stdout_buf,
        );
        writer.interface.writeAll(bytes) catch return writer.err orelse error.WriteFailed;
        writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    }

    fn popBufferedEvent(self: *LinuxPlatform) ?watch.FsEvent {
        const header_size = @sizeOf(linux.inotify_event);
        while (self.event_pos + header_size <= self.event_end) {
            const ev: *const linux.inotify_event =
                @ptrCast(@alignCast(&self.event_buf[self.event_pos]));
            const step = header_size + ev.len;
            if (self.event_pos + step > self.event_end) {
                self.event_pos = self.event_end;
                return null;
            }
            self.event_pos += step;

            if (ev.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF) != 0) {
                return .{ .name = "kelou.db", .kind = .deleted };
            }

            const name = ev.getName() orelse continue;
            const kind = mapEventKind(ev.mask) orelse continue;
            return .{ .name = name, .kind = kind };
        }
        return null;
    }
};

fn mapEventKind(mask: u32) ?watch.EventKind {
    if (mask & linux.IN.DELETE != 0) return .deleted;
    if (mask & linux.IN.MOVED_FROM != 0) return .moved_from;
    if (mask & linux.IN.MOVED_TO != 0) return .moved_to;
    if (mask & linux.IN.CREATE != 0) return .created;
    if (mask & (linux.IN.MODIFY | linux.IN.CLOSE_WRITE) != 0) return .modified;
    return null;
}
