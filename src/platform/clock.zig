const std = @import("std");

/// Injected wall clock so write transactions can read the current time after
/// acquiring the database lock while staying deterministic in tests.
pub const Clock = struct {
    ctx: *const anyopaque,
    now_ms_fn: *const fn (ctx: *const anyopaque) i64,

    pub fn nowMs(self: Clock) i64 {
        return self.now_ms_fn(self.ctx);
    }

    pub fn system(io: *const std.Io) Clock {
        return .{
            .ctx = io,
            .now_ms_fn = systemNowMs,
        };
    }

    pub fn fixed(ts_ms: *const i64) Clock {
        return .{
            .ctx = ts_ms,
            .now_ms_fn = fixedNowMs,
        };
    }

    fn systemNowMs(ctx: *const anyopaque) i64 {
        const io: *const std.Io = @ptrCast(@alignCast(ctx));
        return std.Io.Timestamp.now(io.*, .real).toMilliseconds();
    }

    fn fixedNowMs(ctx: *const anyopaque) i64 {
        const ts: *const i64 = @ptrCast(@alignCast(ctx));
        return ts.*;
    }
};

/// Reads the real wall clock as UTC Unix epoch milliseconds.
/// Call only at the command or event-loop edge and pass `now_ms` down.
pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}
