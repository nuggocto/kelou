//! File identity shared by the terminal and Waybar when reopening a replaced database.

const std = @import("std");
const linux = std.os.linux;

pub const FileId = struct {
    dev: u64,
    ino: u64,
};

pub const DbStat = union(enum) {
    missing,
    present: FileId,
};

/// Stats the database file to return its device/inode identity or `.missing`.
pub fn statDatabase(path: [:0]const u8) error{AccessFailed}!DbStat {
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
