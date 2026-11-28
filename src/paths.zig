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
        const base = trimTrailingSlashes(xdg);
        return joinPath(buf, &.{ base, "/kelou" });
    }

    const home = usableAbsolute(env.home) orelse return error.NoHome;
    const base = trimTrailingSlashes(home);
    return joinPath(buf, &.{ base, "/.local/share/kelou" });
}

/// Resolves the SQLite database path (`$XDG_DATA_HOME/kelou/kelou.db` or
/// `$HOME/.local/share/kelou/kelou.db`) into `buf` as a NUL-terminated path.
pub fn databasePath(buf: []u8, env: Env) Error![:0]const u8 {
    if (usableAbsolute(env.xdg_data_home)) |xdg| {
        const base = trimTrailingSlashes(xdg);
        return joinPath(buf, &.{ base, "/kelou/kelou.db" });
    }

    const home = usableAbsolute(env.home) orelse return error.NoHome;
    const base = trimTrailingSlashes(home);
    return joinPath(buf, &.{ base, "/.local/share/kelou/kelou.db" });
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

test "databasePath and dataDir follow XDG rules" {
    const Case = struct {
        label: []const u8,
        env: Env,
        expected_dir: Error![]const u8,
        expected_db: Error![]const u8,
    };

    const cases = [_]Case{
        .{
            .label = "absolute XDG_DATA_HOME",
            .env = .{ .xdg_data_home = "/tmp/xdg", .home = "/home/alice" },
            .expected_dir = "/tmp/xdg/kelou",
            .expected_db = "/tmp/xdg/kelou/kelou.db",
        },
        .{
            .label = "XDG_DATA_HOME trailing slashes trimmed",
            .env = .{ .xdg_data_home = "/tmp/xdg///", .home = "/home/alice" },
            .expected_dir = "/tmp/xdg/kelou",
            .expected_db = "/tmp/xdg/kelou/kelou.db",
        },
        .{
            .label = "XDG_DATA_HOME at filesystem root",
            .env = .{ .xdg_data_home = "/", .home = "/home/alice" },
            .expected_dir = "/kelou",
            .expected_db = "/kelou/kelou.db",
        },
        .{
            .label = "XDG_DATA_HOME unset falls back to HOME",
            .env = .{ .xdg_data_home = null, .home = "/home/alice" },
            .expected_dir = "/home/alice/.local/share/kelou",
            .expected_db = "/home/alice/.local/share/kelou/kelou.db",
        },
        .{
            .label = "empty XDG_DATA_HOME falls back to HOME",
            .env = .{ .xdg_data_home = "", .home = "/home/alice" },
            .expected_dir = "/home/alice/.local/share/kelou",
            .expected_db = "/home/alice/.local/share/kelou/kelou.db",
        },
        .{
            .label = "relative XDG_DATA_HOME ignored per XDG spec",
            .env = .{ .xdg_data_home = "relative/data", .home = "/home/alice" },
            .expected_dir = "/home/alice/.local/share/kelou",
            .expected_db = "/home/alice/.local/share/kelou/kelou.db",
        },
        .{
            .label = "HOME trailing slash trimmed",
            .env = .{ .xdg_data_home = null, .home = "/home/alice/" },
            .expected_dir = "/home/alice/.local/share/kelou",
            .expected_db = "/home/alice/.local/share/kelou/kelou.db",
        },
        .{
            .label = "no HOME and no XDG_DATA_HOME",
            .env = .{ .xdg_data_home = null, .home = null },
            .expected_dir = error.NoHome,
            .expected_db = error.NoHome,
        },
        .{
            .label = "empty HOME and relative XDG_DATA_HOME",
            .env = .{ .xdg_data_home = "./data", .home = "" },
            .expected_dir = error.NoHome,
            .expected_db = error.NoHome,
        },
        .{
            .label = "relative HOME rejected",
            .env = .{ .xdg_data_home = null, .home = "home/alice" },
            .expected_dir = error.NoHome,
            .expected_db = error.NoHome,
        },
    };

    var buf: [max_path_bytes]u8 = undefined;
    for (cases) |case| {
        if (case.expected_dir) |want| {
            try std.testing.expectEqualStrings(want, try dataDir(&buf, case.env));
        } else |want_err| {
            try std.testing.expectError(want_err, dataDir(&buf, case.env));
        }

        if (case.expected_db) |want| {
            try std.testing.expectEqualStrings(want, try databasePath(&buf, case.env));
        } else |want_err| {
            try std.testing.expectError(want_err, databasePath(&buf, case.env));
        }
    }
}

test "databasePath and dataDir reject buffers without room for NUL sentinel" {
    const env: Env = .{ .xdg_data_home = "/tmp/x", .home = null };
    const want_dir = "/tmp/x/kelou";
    const want_db = "/tmp/x/kelou/kelou.db";

    var exact_dir: [want_dir.len + 1]u8 = undefined;
    try std.testing.expectEqualStrings(want_dir, try dataDir(&exact_dir, env));

    var short_dir: [want_dir.len]u8 = undefined;
    try std.testing.expectError(error.PathTooLong, dataDir(&short_dir, env));

    var exact_db: [want_db.len + 1]u8 = undefined;
    try std.testing.expectEqualStrings(want_db, try databasePath(&exact_db, env));

    var short_db: [want_db.len]u8 = undefined;
    try std.testing.expectError(error.PathTooLong, databasePath(&short_db, env));
}
