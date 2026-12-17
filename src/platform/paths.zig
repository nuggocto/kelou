const std = @import("std");

pub const max_path_bytes: usize = std.fs.max_path_bytes;

pub const Env = struct {
    xdg_data_home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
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

pub fn waybarDir(buf: []u8, env: Env) Error![:0]const u8 {
    if (usableAbsolute(env.xdg_config_home)) |xdg| {
        return joinPath(buf, &.{ trimTrailingSlashes(xdg), "/waybar" });
    }
    const home = usableAbsolute(env.home) orelse return error.NoHome;
    return joinPath(buf, &.{ trimTrailingSlashes(home), "/.config/waybar" });
}

/// Resolves the daily quotes path (`$XDG_CONFIG_HOME/kelou/quotes.txt` or
/// `$HOME/.config/kelou/quotes.txt`) into `buf` as a NUL-terminated path.
pub fn quotesPath(buf: []u8, env: Env) Error![:0]const u8 {
    if (usableAbsolute(env.xdg_config_home)) |xdg| {
        return joinPath(buf, &.{ trimTrailingSlashes(xdg), "/kelou/quotes.txt" });
    }

    const home = usableAbsolute(env.home) orelse return error.NoHome;
    return joinPath(buf, &.{ trimTrailingSlashes(home), "/.config/kelou/quotes.txt" });
}

/// Shortens `path` with a leading `~` when it sits under `home`.
/// Returns a slice inside `buf`, or `path` unchanged if it does not match.
pub fn shortenHome(buf: []u8, path: []const u8, home: ?[]const u8) []const u8 {
    const h = usableAbsolute(home) orelse return path;
    const prefix = trimTrailingSlashes(h);
    if (prefix.len == 0 or path.len <= prefix.len) return path;
    if (!std.mem.startsWith(u8, path, prefix) or path[prefix.len] != '/') return path;

    const rest = path[prefix.len..];
    if (1 + rest.len > buf.len) return path;
    buf[0] = '~';
    @memcpy(buf[1..][0..rest.len], rest);
    return buf[0 .. 1 + rest.len];
}

/// Reports whether an executable regular file named `name` exists in `path_env`.
pub fn isOnPath(io: std.Io, path_env: ?[]const u8, name: []const u8) bool {
    const path = path_env orelse return false;
    if (path.len == 0) return false;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var iter = std.mem.splitScalar(u8, path, ':');
    while (iter.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (stat.kind != .file) continue;
        std.Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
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

    try std.testing.expectEqualStrings(
        "/tmp/cfg/kelou/quotes.txt",
        try quotesPath(&buf, .{ .xdg_config_home = "/tmp/cfg/", .home = "/h/a" }),
    );
    try std.testing.expectEqualStrings(
        "/h/a/.config/kelou/quotes.txt",
        try quotesPath(&buf, .{ .xdg_config_home = "rel", .home = "/h/a/" }),
    );
    var disp: [max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "~/.config/kelou/quotes.txt",
        shortenHome(&disp, "/h/a/.config/kelou/quotes.txt", "/h/a/"),
    );
    try std.testing.expectEqualStrings(
        "/h/a2/.config/kelou/quotes.txt",
        shortenHome(&disp, "/h/a2/.config/kelou/quotes.txt", "/h/a"),
    );
}
