//! Runs the kelou TUI on a pseudo-terminal and collects the bytes it writes.
//!
//! libvaxis sends only the cells that changed since the last frame, so after a
//! key press the output holds the changed cells, not the whole screen. A fresh
//! launch or a `resize` paints every non-blank cell.

const std = @import("std");
const kelou = @import("kelou");
const test_options = @import("test_options");
const process = @import("process.zig");

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

const wait_timeout_ms = 2_000;

pub const Options = struct {
    /// The `VISUAL` editor command, or null to leave `VISUAL` unset.
    visual: ?[]const u8 = null,
    cols: u16 = 80,
    rows: u16 = 24,
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    master_fd: std.posix.fd_t,
    /// Zero once the child has been reaped.
    pid: std.posix.pid_t,
    /// Everything read from the terminal since the last `clearOutput`.
    output: std.ArrayList(u8),

    /// Starts kelou on a new terminal with `data_home` as XDG_DATA_HOME,
    /// XDG_RUNTIME_DIR, and HOME.
    pub fn spawn(allocator: std.mem.Allocator, data_home: []const u8, options: Options) !Session {
        const linux = std.os.linux;

        const bin_z = try allocator.dupeSentinel(u8, test_options.kelou_bin, 0);
        defer allocator.free(bin_z);
        const xdg = try std.fmt.allocPrintSentinel(allocator, "XDG_DATA_HOME={s}", .{data_home}, 0);
        defer allocator.free(xdg);
        const rt = try std.fmt.allocPrintSentinel(allocator, "XDG_RUNTIME_DIR={s}", .{data_home}, 0);
        defer allocator.free(rt);
        const home = try std.fmt.allocPrintSentinel(allocator, "HOME={s}", .{data_home}, 0);
        defer allocator.free(home);
        const path_env: [:0]const u8 = "PATH=/usr/local/bin:/usr/bin:/bin";
        const term: [:0]const u8 = "TERM=xterm-256color";
        const vis_z = if (options.visual) |v|
            try std.fmt.allocPrintSentinel(allocator, "VISUAL={s}", .{v}, 0)
        else
            null;
        defer if (vis_z) |v| allocator.free(v);
        const argv = [_:null]?[*:0]const u8{bin_z.ptr};
        const envp = [_:null]?[*:0]const u8{
            xdg.ptr,
            rt.ptr,
            home.ptr,
            path_env.ptr,
            term.ptr,
            if (vis_z) |v| v.ptr else null,
        };

        const flags: c_int = @bitCast(linux.O{ .ACCMODE = .RDWR, .NOCTTY = true });
        const master_fd: std.posix.fd_t = posix_openpt(flags);
        if (master_fd < 0) return error.OpenPtyFailed;
        errdefer _ = linux.close(master_fd);
        if (grantpt(master_fd) != 0 or unlockpt(master_fd) != 0) return error.OpenPtyFailed;
        const slave_name = ptsname(master_fd) orelse return error.OpenPtyFailed;
        const slave_rc = linux.open(slave_name, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
        if (linux.errno(slave_rc) != .SUCCESS) return error.OpenPtyFailed;
        const slave_fd: std.posix.fd_t = @intCast(slave_rc);

        var ws: std.posix.winsize = .{
            .row = options.rows,
            .col = options.cols,
            .xpixel = 0,
            .ypixel = 0,
        };
        _ = linux.ioctl(slave_fd, linux.T.IOCSWINSZ, @intFromPtr(&ws));

        const fork_rc = linux.fork();
        if (linux.errno(fork_rc) != .SUCCESS) {
            _ = linux.close(slave_fd);
            return error.ForkFailed;
        }
        if (fork_rc == 0) {
            _ = linux.close(master_fd);
            _ = linux.setsid();
            _ = linux.ioctl(slave_fd, linux.T.IOCSCTTY, 0);
            _ = linux.dup2(slave_fd, 0);
            _ = linux.dup2(slave_fd, 1);
            _ = linux.dup2(slave_fd, 2);
            if (slave_fd > 2) _ = linux.close(slave_fd);
            _ = linux.execve(bin_z.ptr, &argv, &envp);
            linux.exit_group(127);
        }
        _ = linux.close(slave_fd);
        return .{
            .allocator = allocator,
            .master_fd = master_fd,
            .pid = @intCast(fork_rc),
            .output = .empty,
        };
    }

    /// Kills the child if it is still running, then releases the terminal.
    pub fn deinit(self: *Session) void {
        const linux = std.os.linux;
        if (self.pid > 0) {
            _ = linux.kill(self.pid, std.posix.SIG.KILL);
            var st: i32 = 0;
            _ = linux.waitpid(self.pid, &st, 0);
            self.pid = 0;
        }
        _ = linux.close(self.master_fd);
        self.output.deinit(self.allocator);
    }

    /// Types `bytes` into the terminal.
    pub fn send(self: *Session, bytes: []const u8) !void {
        var written: usize = 0;
        while (written < bytes.len) {
            const rc = std.os.linux.write(self.master_fd, bytes[written..].ptr, bytes.len - written);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => written += rc,
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }

    /// Reads until `needle` appears anywhere in `output`.
    pub fn waitFor(self: *Session, needle: []const u8) !void {
        const deadline_ms = kelou.clock.nowMs(std.testing.io) + wait_timeout_ms;
        var buf: [2048]u8 = undefined;
        while (std.mem.indexOf(u8, self.output.items, needle) == null) {
            const remaining = deadline_ms - kelou.clock.nowMs(std.testing.io);
            if (remaining <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{
                .fd = self.master_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            if (try std.posix.poll(&fds, @intCast(remaining)) == 0) return error.Timeout;
            const n = std.posix.read(self.master_fd, &buf) catch |err| switch (err) {
                error.InputOutput => return error.EndOfStream,
                else => return err,
            };
            if (n == 0) return error.EndOfStream;
            try self.output.appendSlice(self.allocator, buf[0..n]);
        }
    }

    /// Forgets collected output so the next `waitFor` only matches new bytes.
    pub fn clearOutput(self: *Session) void {
        self.output.clearRetainingCapacity();
    }

    /// Resizes the terminal. libvaxis answers with a full frame, so text a
    /// differential update would leave out reaches `output` again.
    pub fn resize(self: *Session, cols: u16, rows: u16) !void {
        const linux = std.os.linux;
        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        if (linux.errno(linux.ioctl(self.master_fd, linux.T.IOCSWINSZ, @intFromPtr(&ws))) != .SUCCESS)
            return error.ResizeFailed;
    }

    /// Waits for kelou to exit and checks that it exited with status 0.
    pub fn expectCleanExit(self: *Session) !void {
        const linux = std.os.linux;
        const st = try process.waitExit(self.pid, wait_timeout_ms);
        self.pid = 0;
        try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
    }
};
