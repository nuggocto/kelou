const std = @import("std");

pub fn dbPath(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    name: []const u8,
) ![:0]u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    return std.fmt.allocPrintSentinel(
        allocator,
        "{s}/{s}",
        .{ dir_buf[0..dir_len], name },
        0,
    );
}

pub fn tempDirAbsPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buf);
    return allocator.dupe(u8, buf[0..len]);
}

pub fn countDirEntries(dir: std.Io.Dir) !usize {
    var iter = dir.iterate();
    var count: usize = 0;
    while (try iter.next(std.testing.io)) |_| {
        count += 1;
    }
    return count;
}
