const std = @import("std");

const paths = @import("../platform/paths.zig");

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

pub const Action = enum { install, adopt, restore };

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
            error.ManualImport => "expected one standalone Kelou import and unmodified badge files. Left the manual setup unchanged",
            error.NoImport => "no manual badge to adopt. Run kelou setup waybar first",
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

fn apply(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    action: Action,
    out: *std.Io.Writer,
) !void {
    const dir = try Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    const stat = try dir.statFile(io, "style.css", .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.permissions.readOnly()) return error.UnsafeStylesheet;

    const style = try dir.readFileAlloc(io, "style.css", allocator, .limited(max_style_bytes + block.len + 1));
    defer allocator.free(style);
    const index = std.mem.indexOf(u8, style, block);
    const references = std.mem.count(u8, style, "kelou/kelou.css");
    if (references > 1) return error.ManualImport;
    if (index == null and references == 1) {
        if (style.len > max_style_bytes) return error.StreamTooLong;
        return adoptManual(io, dir, stat.permissions, style, action, out);
    }

    switch (action) {
        .adopt => {
            if (index == null) return error.NoImport;
            try out.writeAll("Waybar badge already managed.\n");
        },
        .install => {
            if (index == null and style.len > max_style_bytes) return error.StreamTooLong;
            dir.createDir(io, "kelou", .default_dir) catch |e| if (e != error.PathAlreadyExists) return e;
            const badge = try dir.openDir(io, "kelou", .{ .follow_symlinks = false });
            defer badge.close(io);
            inline for (asset_names) |name| try installAsset(io, badge, name, @embedFile(name));
            if (index != null) return out.writeAll("Waybar badge already enabled.\n");

            var backup_buf: [64]u8 = undefined;
            const backup = try saveBackup(io, badge, style, &backup_buf);
            try writeStyle(io, dir, stat.permissions, style, block, "");
            try out.print("Backed up style.css to {s}/kelou/{s}\n", .{ path, backup });
            try out.writeAll("Badge enabled. Reload Waybar. If you need the custom/kelou module, see https://github.com/nuggocto/kelou#bar\n");
        },
        .restore => {
            // Removing our own block preserves edits made after installation.
            const start = index orelse return out.writeAll("No Waybar badge to restore.\n");
            try writeStyle(io, dir, stat.permissions, style[0..start], "", style[start + block.len ..]);
            try out.writeAll("Removed the badge import. Reload Waybar. Backups and icons remain in the kelou directory.\n");
        },
    }
}

fn adoptManual(
    io: std.Io,
    dir: Dir,
    permissions: std.Io.File.Permissions,
    style: []const u8,
    action: Action,
    out: *std.Io.Writer,
) !void {
    const start = std.mem.indexOf(u8, style, css_import) orelse return error.ManualImport;
    const end = start + css_import.len;
    if (start > 0 and style[start - 1] != '\n') return error.ManualImport;
    if (end < style.len and style[end] != '\n') return error.ManualImport;

    // A standalone line can still be inside a multiline comment.
    const before = style[0..start];
    if (std.mem.count(u8, before, "/*") != std.mem.count(u8, before, "*/")) return error.ManualImport;
    const badge = dir.openDir(io, "kelou", .{ .follow_symlinks = false }) catch return error.ManualImport;
    defer badge.close(io);
    inline for (asset_names) |name| {
        checkAsset(io, badge, name, @embedFile(name)) catch return error.ManualImport;
    }

    if (action != .adopt) {
        return out.writeAll("Matching manual badge found. Run kelou setup waybar --adopt to let Kelou manage it. No files changed.\n");
    }
    const after = style[if (end < style.len) end + 1 else end..];
    var backup_buf: [64]u8 = undefined;
    const backup = try saveBackup(io, badge, style, &backup_buf);
    try writeStyle(io, dir, permissions, before, block, after);
    try out.print("Adopted the Waybar badge. Original saved in kelou/{s}.\n", .{backup});
}

fn installAsset(io: std.Io, dir: Dir, name: []const u8, comptime contents: []const u8) !void {
    checkAsset(io, dir, name, contents) catch |e| {
        if (e != error.FileNotFound) return e;
        var file = try dir.createFileAtomic(io, name, .{});
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, contents);
        return file.link(io);
    };
}

fn checkAsset(io: std.Io, dir: Dir, name: []const u8, comptime contents: []const u8) !void {
    const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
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

fn writeStyle(
    io: std.Io,
    dir: Dir,
    permissions: std.Io.File.Permissions,
    first: []const u8,
    middle: []const u8,
    last: []const u8,
) !void {
    var file = try dir.createFileAtomic(io, "style.css", .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, first);
    try file.file.writeStreamingAll(io, middle);
    try file.file.writeStreamingAll(io, last);
    try file.file.setPermissions(io, permissions);
    try file.file.sync(io);
    try file.replace(io);
}
