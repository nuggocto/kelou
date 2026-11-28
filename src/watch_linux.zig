const std = @import("std");
const clock = @import("clock.zig");
const inotify = @import("inotify.zig");
const store = @import("store.zig");
const watch = @import("watch.zig");
const waybar = @import("waybar.zig");

/// Real Linux watcher platform backed by inotify, POSIX poll, and stdout.
/// All buffers live on the struct so the watcher allocates nothing per tick.
pub const LinuxPlatform = struct {
    io: std.Io,
    watcher: inotify.DirWatcher = .{},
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
        self.watcher.deinit();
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
        try self.watcher.watchDir(dir_path);
    }

    pub fn wait(self: *LinuxPlatform, timeout_ms: ?u32) !?watch.FsEvent {
        if (self.watcher.popBufferedEvent()) |ev| return ev;

        const poll_timeout: i32 = if (timeout_ms) |ms|
            @intCast(@min(ms, std.math.maxInt(i32)))
        else
            -1;

        const fd = self.watcher.fileDescriptor() orelse {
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

        return self.watcher.readEvents();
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
