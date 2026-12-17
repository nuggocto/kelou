//! Runs the built kelou binary for the integration tests.

const std = @import("std");
const kelou = @import("kelou");
const test_options = @import("test_options");

/// Runs kelou with `args`, using `home` as both XDG_DATA_HOME and HOME so the
/// database and `~/.config/waybar` both live under it. The caller frees
/// `stdout` and `stderr`.
pub fn runKelou(
    allocator: std.mem.Allocator,
    home: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    var argv_buf: [6][]const u8 = undefined;
    std.debug.assert(args.len < argv_buf.len);
    argv_buf[0] = test_options.kelou_bin;
    for (args, 0..) |arg, i| argv_buf[i + 1] = arg;

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", home);
    try env_map.put("HOME", home);

    return std.process.run(allocator, std.testing.io, .{
        .argv = argv_buf[0 .. args.len + 1],
        .environ_map = &env_map,
    });
}

/// Reaps `pid` and returns its raw wait status, or `error.Timeout` if it is
/// still running after `timeout_ms`.
pub fn waitExit(pid: std.posix.pid_t, timeout_ms: i64) !u32 {
    const linux = std.os.linux;
    const deadline_ms = kelou.clock.nowMs(std.testing.io) + timeout_ms;
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(pid))) {
            return @bitCast(status);
        }
        if (kelou.clock.nowMs(std.testing.io) >= deadline_ms) return error.Timeout;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake);
    }
}
