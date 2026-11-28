const std = @import("std");

extern "c" fn sqlite3_libversion() [*:0]const u8;

/// Returns the linked SQLite library version string.
/// The returned slice points to static storage owned by libsqlite3.
pub fn libVersion() []const u8 {
    return std.mem.span(sqlite3_libversion());
}

test "libVersion returns a SQLite 3 version string" {
    const version = libVersion();
    try std.testing.expect(std.mem.startsWith(u8, version, "3."));
}
