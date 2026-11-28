const std = @import("std");

/// Reads the real wall clock as UTC Unix epoch milliseconds.
/// Call only at the command or event-loop edge and pass `now_ms` down.
pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}
