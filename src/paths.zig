const std = @import("std");

pub const max_path_bytes: usize = std.fs.max_path_bytes;

pub const Env = struct {
    xdg_data_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

pub const Error = error{
    NoHome,
    PathTooLong,
};

/// Resolves the Kelou data directory (`$XDG_DATA_HOME/kelou` or
/// `$HOME/.local/share/kelou`) into `buf` as a NUL-terminated path.
pub fn dataDir(buf: []u8, env: Env) Error![:0]const u8 {
    if (usableAbsolute(env.xdg_data_home)) |xdg| {
        return joinPath(buf, &.{ trimTrailingSlashes(xdg), "/kelou" });
    }

    const home = usableAbsolute(env.home) orelse return error.NoHome;
    return joinPath(buf, &.{ trimTrailingSlashes(home), "/.local/share/kelou" });
}

/// Resolves the SQLite database path (`$XDG_DATA_HOME/kelou/kelou.db` or
/// `$HOME/.local/share/kelou/kelou.db`) into `buf` as a NUL-terminated path.
pub fn databasePath(buf: []u8, env: Env) Error![:0]const u8 {
    const dir = try dataDir(buf, env);
    const suffix = "/kelou.db";
    if (dir.len + suffix.len + 1 > buf.len) return error.PathTooLong;

    @memcpy(buf[dir.len..][0..suffix.len], suffix);
    const total = dir.len + suffix.len;
    buf[total] = 0;
    return buf[0..total :0];
}

fn usableAbsolute(value: ?[]const u8) ?[]const u8 {
    const slice = value orelse return null;
    if (slice.len == 0) return null;
    if (!std.fs.path.isAbsolute(slice)) return null;
    return slice;
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    return std.mem.trimEnd(u8, path, "/");
}

fn joinPath(buf: []u8, parts: []const []const u8) Error![:0]const u8 {
    var total: usize = 0;
    for (parts) |part| {
        total += part.len;
    }
    if (total + 1 > buf.len) return error.PathTooLong;

    var pos: usize = 0;
    for (parts) |part| {
        @memcpy(buf[pos..][0..part.len], part);
        pos += part.len;
    }
    buf[pos] = 0;
    return buf[0..pos :0];
}

test "dataDir and databasePath follow XDG rules and buffer bounds" {
    const Case = struct { Env, Error![]const u8, Error![]const u8 };
    const x_dir = "/tmp/x/kelou";
    const x_db = "/tmp/x/kelou/kelou.db";
    const def_dir = "/h/a/.local/share/kelou";
    const def_db = "/h/a/.local/share/kelou/kelou.db";
    const cases = [_]Case{
        .{ .{ .xdg_data_home = "/tmp/x", .home = "/h" }, x_dir, x_db },
        .{ .{ .xdg_data_home = "/tmp/x///", .home = "/h" }, x_dir, x_db },
        .{ .{ .xdg_data_home = "/", .home = "/h" }, "/kelou", "/kelou/kelou.db" },
        .{ .{ .home = "/h/a" }, def_dir, def_db },
        .{ .{ .xdg_data_home = "", .home = "/h/a/" }, def_dir, def_db },
        .{ .{ .xdg_data_home = "rel", .home = "/h/a" }, def_dir, def_db },
        .{ .{}, error.NoHome, error.NoHome },
        .{ .{ .xdg_data_home = "./d", .home = "rel" }, error.NoHome, error.NoHome },
    };

    var buf: [max_path_bytes]u8 = undefined;
    for (cases) |c| {
        if (c[1]) |want| {
            try std.testing.expectEqualStrings(want, try dataDir(&buf, c[0]));
        } else |e| try std.testing.expectError(e, dataDir(&buf, c[0]));
        if (c[2]) |want| {
            try std.testing.expectEqualStrings(want, try databasePath(&buf, c[0]));
        } else |e| try std.testing.expectError(e, databasePath(&buf, c[0]));
    }

    const env: Env = .{ .xdg_data_home = "/tmp/x" };
    var short_dir: ["/tmp/x/kelou".len]u8 = undefined;
    try std.testing.expectError(error.PathTooLong, dataDir(&short_dir, env));
    var short_db: ["/tmp/x/kelou/kelou.db".len]u8 = undefined;
    try std.testing.expectError(error.PathTooLong, databasePath(&short_db, env));
}
