const std = @import("std");
const paths = @import("paths.zig");
const Dir = std.Io.Dir;

pub const asset_names = .{
    "kelou.css",
    "drop-symbolic.svg",
    "tea-symbolic.svg",
    "pause-symbolic.svg",
    "sunrise-symbolic.svg",
    "alert-symbolic.svg",
};

const css_import = "@import url(\"kelou/kelou.css\");";
const block = "\n/* Added by kelou setup waybar */\n" ++ css_import ++ "\n";
const max_style_bytes = 1024 * 1024;

pub const Action = enum { install, restore };

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: paths.Env,
    action: Action,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    var buf: [paths.max_path_bytes]u8 = undefined;
    const path = paths.waybarDir(&buf, env) catch |e| {
        err.print("kelou: cannot find Waybar config: {s}\n", .{@errorName(e)}) catch {};
        err.flush() catch {};
        return 1;
    };
    apply(io, allocator, path, action, out) catch |e| {
        const reason: []const u8 = switch (e) {
            error.FileNotFound => "expected an existing Waybar style.css",
            error.UnsafeStylesheet => "style.css must be a writable regular file, not a symlink",
            error.AssetConflict => "existing badge files differ. Move the kelou directory aside first",
            error.ManualImport => "found a manual kelou/kelou.css import. Leave it in place or remove it by hand",
            error.StreamTooLong => "style.css exceeds 1 MiB",
            else => @errorName(e),
        };
        err.print("kelou: {s}: {s}\n", .{ path, reason }) catch {};
        err.flush() catch {};
        return 1;
    };
    out.flush() catch return 1;
    return 0;
}

fn apply(io: std.Io, allocator: std.mem.Allocator, path: []const u8, action: Action, out: *std.Io.Writer) !void {
    const dir = try Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    const stat = try dir.statFile(io, "style.css", .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.permissions.readOnly()) return error.UnsafeStylesheet;

    const style = try dir.readFileAlloc(io, "style.css", allocator, .limited(max_style_bytes + block.len + 1));
    defer allocator.free(style);
    const index = std.mem.indexOf(u8, style, block);
    if (index == null and std.mem.indexOf(u8, style, "kelou/kelou.css") != null) return error.ManualImport;

    switch (action) {
        .install => {
            if (index == null and style.len > max_style_bytes) return error.StreamTooLong;
            dir.createDir(io, "kelou", .default_dir) catch |e| if (e != error.PathAlreadyExists) return e;
            const badge = try dir.openDir(io, "kelou", .{ .follow_symlinks = false });
            defer badge.close(io);
            inline for (asset_names) |name| try installAsset(io, badge, name, @embedFile(name));
            if (index != null) return out.writeAll("Waybar badge already enabled.\n");

            var backup_buf: [64]u8 = undefined;
            const backup = try saveBackup(io, badge, style, &backup_buf);
            try writeStyle(io, dir, stat.permissions, style, block);
            try out.print("Backed up style.css to {s}/kelou/{s}\n", .{ path, backup });
            try out.writeAll("Badge enabled. Reload Waybar. If you need the custom/kelou module, see https://github.com/nuggocto/kelou#bar\n");
        },
        .restore => {
            // Removing our own block preserves edits made after installation.
            const start = index orelse return out.writeAll("No Waybar badge to restore.\n");
            try writeStyle(io, dir, stat.permissions, style[0..start], style[start + block.len ..]);
            try out.writeAll("Removed the badge import. Reload Waybar. Backups and icons remain in the kelou directory.\n");
        },
    }
}

fn installAsset(io: std.Io, dir: Dir, name: []const u8, comptime contents: []const u8) !void {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |e| {
        if (e != error.FileNotFound) return e;
        var file = try dir.createFileAtomic(io, name, .{});
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, contents);
        return file.link(io);
    };
    if (stat.kind != .file or stat.size != contents.len) return error.AssetConflict;
    var buf: [contents.len + 1]u8 = undefined;
    const existing = try dir.readFile(io, name, &buf);
    if (!std.mem.eql(u8, existing, contents)) return error.AssetConflict;
}

fn saveBackup(io: std.Io, dir: Dir, style: []const u8, buf: []u8) ![]const u8 {
    for (1..1001) |n| {
        const name = try std.fmt.bufPrint(buf, "style.css.{d}.bak", .{n});
        const file = dir.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |e| {
            if (e == error.PathAlreadyExists) continue;
            return e;
        };
        defer file.close(io);
        errdefer dir.deleteFile(io, name) catch {};
        try file.writeStreamingAll(io, style);
        try file.sync(io);
        return name;
    }
    return error.TooManyBackups;
}

fn writeStyle(io: std.Io, dir: Dir, permissions: std.Io.File.Permissions, first: []const u8, last: []const u8) !void {
    var file = try dir.createFileAtomic(io, "style.css", .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, first);
    try file.file.writeStreamingAll(io, last);
    try file.file.setPermissions(io, permissions);
    try file.file.sync(io);
    try file.replace(io);
}
