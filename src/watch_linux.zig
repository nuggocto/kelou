const std = @import("std");
const linux = std.os.linux;
const clock = @import("clock.zig");
const store = @import("store.zig");
const watch = @import("watch.zig");
const waybar = @import("waybar.zig");

const watch_linux = @This();

/// Stats the database file to return its device/inode identity or `.missing`.
pub fn statDatabase(path: [:0]const u8) error{AccessFailed}!watch.DbStat {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .INO = true }, &st);
    return switch (linux.errno(rc)) {
        .SUCCESS => .{ .present = .{
            .dev = (@as(u64, st.dev_major) << 32) | st.dev_minor,
            .ino = st.ino,
        } },
        .NOENT, .NOTDIR => .missing,
        else => error.AccessFailed,
    };
}

/// Real Linux watcher platform backed by stat, POSIX poll on stdout, and stdout writes.
/// All buffers live on the struct so the watcher allocates nothing per tick.
pub const LinuxPlatform = struct {
    io: std.Io,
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

    pub fn nowMs(self: *LinuxPlatform) i64 {
        return clock.nowMs(self.io);
    }

    pub fn statDatabase(_: *LinuxPlatform, path: [:0]const u8) error{AccessFailed}!watch.DbStat {
        return watch_linux.statDatabase(path);
    }

    pub fn openStore(_: *LinuxPlatform, db_path: [:0]const u8) store.Error!store.Store {
        return store.Store.open(db_path, .read_only, .{});
    }

    /// Sleeps up to `timeout_ms` while watching stdout for hangup so an idle or
    /// paused watcher exits immediately when Waybar closes its pipe.
    pub fn wait(_: *LinuxPlatform, timeout_ms: u32) !void {
        var fds = [_]std.posix.pollfd{.{
            .fd = std.Io.File.stdout().handle,
            .events = 0,
            .revents = 0,
        }};
        const poll_ms: i32 = @intCast(@min(timeout_ms, std.math.maxInt(i32)));
        const ready = try std.posix.poll(&fds, poll_ms);
        if (ready == 0) return;

        const closed = std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL;
        if (fds[0].revents & closed != 0) return error.BrokenPipe;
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
};
