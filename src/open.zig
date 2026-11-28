const std = @import("std");

pub const max_clients_json_bytes: usize = 1024 * 1024;
pub const window_title = "Kelou";
pub const missing_launcher_error = "kelou: install xdg-terminal-exec or set TERMINAL\n";

pub const Env = struct {
    hyprland_instance_signature: ?[]const u8 = null,
    terminal: ?[]const u8 = null,
};

pub const Lookups = struct {
    has_hyprctl: bool = false,
    has_xdg_terminal_exec: bool = false,
};

pub const Plan = union(enum) {
    focus,
    launch_xdg,
    launch_terminal: []const u8,
    fail,
};

const HyprClient = struct {
    title: ?[]const u8 = null,
};

/// Returns true if `clients_json` is a JSON array containing a Hyprland client
/// whose `title` is exactly `"Kelou"`. Malformed JSON returns false.
pub fn hasKelouClient(allocator: std.mem.Allocator, clients_json: []const u8) bool {
    const parsed = std.json.parseFromSlice(
        []const HyprClient,
        allocator,
        clients_json,
        .{ .ignore_unknown_fields = true },
    ) catch return false;
    defer parsed.deinit();

    for (parsed.value) |client| {
        if (client.title) |title| {
            if (std.mem.eql(u8, title, window_title)) return true;
        }
    }
    return false;
}

/// Pure decision function for `kelou open`. Decides whether to focus an open
/// Kelou window on Hyprland, launch through xdg-terminal-exec or $TERMINAL, or
/// report that no launcher is available.
pub fn plan(
    allocator: std.mem.Allocator,
    env: Env,
    lookups: Lookups,
    clients_json: ?[]const u8,
) Plan {
    if (isNonEmpty(env.hyprland_instance_signature) and lookups.has_hyprctl) {
        if (clients_json) |json| {
            if (hasKelouClient(allocator, json)) return .focus;
        }
    }

    if (lookups.has_xdg_terminal_exec) return .launch_xdg;

    if (env.terminal) |term| {
        if (term.len > 0) return .{ .launch_terminal = term };
    }

    return .fail;
}

/// Gathers environment, PATH lookups, and optional Hyprland client JSON, then
/// replaces the current process with the chosen focus or terminal command.
/// Only returns on failure, with exit code 1.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    stderr: *std.Io.Writer,
) u8 {
    const env: Env = .{
        .hyprland_instance_signature = environ_map.get("HYPRLAND_INSTANCE_SIGNATURE"),
        .terminal = environ_map.get("TERMINAL"),
    };
    const path_env = environ_map.get("PATH");

    const lookups: Lookups = .{
        .has_hyprctl = isNonEmpty(env.hyprland_instance_signature) and
            isOnPath(io, path_env, "hyprctl"),
        .has_xdg_terminal_exec = isOnPath(io, path_env, "xdg-terminal-exec"),
    };

    var clients_json: ?[]u8 = null;
    defer if (clients_json) |buf| allocator.free(buf);
    if (lookups.has_hyprctl) {
        clients_json = readHyprlandClients(io, allocator);
    }

    const decision = plan(allocator, env, lookups, clients_json);
    switch (decision) {
        .focus => return replaceProcess(
            io,
            &.{ "hyprctl", "dispatch", "focuswindow", "title:^(Kelou)$" },
            stderr,
        ),
        .launch_xdg => {
            var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const self_exe = currentExecutablePath(io, &exe_buf, stderr) orelse return 1;
            return replaceProcess(io, &.{ "xdg-terminal-exec", self_exe }, stderr);
        },
        .launch_terminal => |term| {
            var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const self_exe = currentExecutablePath(io, &exe_buf, stderr) orelse return 1;
            return replaceProcess(io, &.{ term, "-e", self_exe }, stderr);
        },
        .fail => {
            stderr.writeAll(missing_launcher_error) catch {};
            stderr.flush() catch {};
            return 1;
        },
    }
}

fn isNonEmpty(value: ?[]const u8) bool {
    const slice = value orelse return false;
    return slice.len > 0;
}

fn isOnPath(io: std.Io, path_env: ?[]const u8, name: []const u8) bool {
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

fn readHyprlandClients(io: std.Io, allocator: std.mem.Allocator) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "hyprctl", "clients", "-j" },
        .stdout_limit = .limited(max_clients_json_bytes),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer allocator.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code == 0) return res.stdout,
        else => {},
    }
    allocator.free(res.stdout);
    return null;
}

fn currentExecutablePath(
    io: std.Io,
    buf: *[std.Io.Dir.max_path_bytes]u8,
    stderr: *std.Io.Writer,
) ?[]const u8 {
    // Use the running executable's own absolute path so the launched terminal
    // finds this kelou binary even when ~/.local/bin is missing from PATH.
    const len = std.process.executablePath(io, buf) catch |err| {
        stderr.print("kelou: cannot locate kelou binary: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        return null;
    };
    return buf[0..len];
}

fn replaceProcess(io: std.Io, argv: []const []const u8, stderr: *std.Io.Writer) u8 {
    const err = std.process.replace(io, .{ .argv = argv });
    stderr.print("kelou: cannot run {s}: {s}\n", .{ argv[0], @errorName(err) }) catch {};
    stderr.flush() catch {};
    return 1;
}

test "hasKelouClient handles exact, pretty, partial, empty, null, and malformed JSON" {
    const Case = struct { []const u8, bool };
    const pretty = "[\n  {\"address\":\"0x1\",\"title\":\"Firefox\"},\n  {\"title\":\"Kelou\"}\n]";
    const cases = [_]Case{
        .{ "[{\"title\":\"Kelou\"}]", true },
        .{ pretty, true },
        .{ "[{\"title\":\"Kelou - docs\"},{\"title\":\"My Kelou\"}]", false },
        .{ "[]", false },
        .{ "[{\"class\":\"foot\"},{\"title\":null}]", false },
        .{ "[{\"title\":\"Kelou\"", false },
        .{ "{\"title\":\"Kelou\"}", false },
        .{ "", false },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c[1], hasKelouClient(std.testing.allocator, c[0]));
    }
}

test "plan covers Hyprland focus, xdg-terminal-exec, TERMINAL, failure, and hyprctl error" {
    const k_json = "[{\"title\":\"Kelou\"}]";
    const both: Lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = true };
    const hypr: Lookups = .{ .has_hyprctl = true };
    const foot: Plan = .{ .launch_terminal = "foot" };
    const Case = struct { Env, Lookups, ?[]const u8, Plan };
    const cases = [_]Case{
        .{ .{ .hyprland_instance_signature = "s", .terminal = "foot" }, both, k_json, .focus },
        .{ .{ .hyprland_instance_signature = "s" }, both, "[]", .launch_xdg },
        .{ .{ .hyprland_instance_signature = "s" }, both, null, .launch_xdg },
        .{ .{ .hyprland_instance_signature = "s", .terminal = "foot" }, hypr, "bad", foot },
        .{ .{}, both, k_json, .launch_xdg },
        .{ .{ .hyprland_instance_signature = "", .terminal = "foot" }, hypr, k_json, foot },
        .{ .{ .terminal = "kitty" }, .{}, null, .{ .launch_terminal = "kitty" } },
        .{ .{}, .{}, null, .fail },
        .{ .{ .terminal = "" }, .{}, null, .fail },
    };
    for (cases) |c| {
        try std.testing.expectEqualDeep(c[3], plan(std.testing.allocator, c[0], c[1], c[2]));
    }
}
