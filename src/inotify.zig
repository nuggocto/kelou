const std = @import("std");
const linux = std.os.linux;

pub const db_filename = "kelou.db";
pub const journal_filename = "kelou.db-journal";

pub fn isDatabaseFile(name: []const u8) bool {
    return std.mem.eql(u8, name, db_filename) or
        std.mem.eql(u8, name, journal_filename);
}

pub const EventKind = enum {
    modified,
    created,
    deleted,
    moved_from,
    moved_to,
};

pub const FsEvent = struct {
    name: []const u8,
    kind: EventKind,
};

const watch_mask: u32 =
    linux.IN.MODIFY |
    linux.IN.CLOSE_WRITE |
    linux.IN.CREATE |
    linux.IN.DELETE |
    linux.IN.MOVED_FROM |
    linux.IN.MOVED_TO |
    linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF;

/// Linux inotify directory watcher using a fixed internal buffer (no heap
/// allocations). Returned event names point into `event_buf` until the next
/// `readEvents` or `watchDir` call.
pub const DirWatcher = struct {
    fd: ?std.posix.fd_t = null,
    wd: ?i32 = null,
    event_buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined,
    event_pos: usize = 0,
    event_end: usize = 0,

    pub fn deinit(self: *DirWatcher) void {
        if (self.fd) |fd| {
            _ = linux.close(fd);
            self.fd = null;
            self.wd = null;
        }
    }

    pub fn fileDescriptor(self: *const DirWatcher) ?std.posix.fd_t {
        return self.fd;
    }

    pub fn watchDir(self: *DirWatcher, dir_path: [:0]const u8) !void {
        const fd = self.fd orelse blk: {
            const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    const new_fd: std.posix.fd_t = @intCast(rc);
                    self.fd = new_fd;
                    break :blk new_fd;
                },
                else => return error.InotifyInitFailed,
            }
        };

        if (self.wd) |old_wd| {
            _ = linux.inotify_rm_watch(fd, old_wd);
            self.wd = null;
            self.event_pos = 0;
            self.event_end = 0;
        }

        const wd_rc = linux.inotify_add_watch(fd, dir_path.ptr, watch_mask);
        switch (linux.errno(wd_rc)) {
            .SUCCESS => self.wd = @intCast(wd_rc),
            .NOENT => return error.FileNotFound,
            .ACCES => return error.AccessDenied,
            else => return error.InotifyWatchFailed,
        }
    }

    /// Reads the next batch from the non-blocking inotify fd and returns the
    /// first mapped event, or `null` if no event is ready.
    pub fn readEvents(self: *DirWatcher) !?FsEvent {
        if (self.popBufferedEvent()) |ev| return ev;

        const fd = self.fd orelse return null;
        const n = std.posix.read(fd, &self.event_buf) catch |err| switch (err) {
            error.WouldBlock => return null,
            else => return err,
        };
        self.event_pos = 0;
        self.event_end = n;
        return self.popBufferedEvent();
    }

    pub fn popBufferedEvent(self: *DirWatcher) ?FsEvent {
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
                return .{ .name = db_filename, .kind = .deleted };
            }

            const name = ev.getName() orelse continue;
            const kind = mapEventKind(ev.mask) orelse continue;
            return .{ .name = name, .kind = kind };
        }
        return null;
    }
};

fn mapEventKind(mask: u32) ?EventKind {
    if (mask & linux.IN.DELETE != 0) return .deleted;
    if (mask & linux.IN.MOVED_FROM != 0) return .moved_from;
    if (mask & linux.IN.MOVED_TO != 0) return .moved_to;
    if (mask & linux.IN.CREATE != 0) return .created;
    if (mask & (linux.IN.MODIFY | linux.IN.CLOSE_WRITE) != 0) return .modified;
    return null;
}
