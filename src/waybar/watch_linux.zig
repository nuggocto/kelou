const std = @import("std");
const linux = std.os.linux;

const clock = @import("../platform/clock.zig");
const database_file = @import("../storage/database_file.zig");
const store = @import("../storage/store.zig");

/// Real Linux watcher platform backed by stat, POSIX poll on stdout, and stdout writes.
/// Allocates nothing per tick and writes serialized JSON lines directly to stdout.
pub const LinuxPlatform = struct {
    io: std.Io,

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

    pub fn statDatabase(_: *LinuxPlatform, path: [:0]const u8) error{AccessFailed}!database_file.DbStat {
        return database_file.statDatabase(path);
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

    pub fn writeLine(_: *LinuxPlatform, bytes: []const u8) !void {
        const fd = std.Io.File.stdout().handle;
        var written: usize = 0;
        while (written < bytes.len) {
            const rest = bytes[written..];
            const rc = linux.write(fd, rest.ptr, rest.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.WriteFailed;
                    written += rc;
                },
                .INTR => continue,
                .PIPE => return error.BrokenPipe,
                else => return error.WriteFailed,
            }
        }
    }
};
