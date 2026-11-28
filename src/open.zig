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

test "hasKelouClient parses exact titles and ignores partial, missing, or malformed JSON" {
    const allocator = std.testing.allocator;

    const Case = struct {
        label: []const u8,
        json: []const u8,
        expected: bool,
    };

    const cases = [_]Case{
        .{
            .label = "compact exact match",
            .json = "[{\"title\":\"Kelou\"}]",
            .expected = true,
        },
        .{
            .label = "pretty formatted with extra fields",
            .json =
            \\[
            \\  {
            \\    "address": "0x1234",
            \\    "at": [10, 20],
            \\    "workspace": { "id": 1, "name": "1" },
            \\    "title": "Firefox"
            \\  },
            \\  {
            \\    "address": "0x5678",
            \\    "title": "Kelou"
            \\  }
            \\]
            ,
            .expected = true,
        },
        .{
            .label = "partial title does not match",
            .json = "[{\"title\":\"Kelou - docs\"},{\"title\":\"My Kelou\"}]",
            .expected = false,
        },
        .{
            .label = "empty array",
            .json = "[]",
            .expected = false,
        },
        .{
            .label = "client with no title or null title",
            .json = "[{\"class\":\"foot\"},{\"title\":null}]",
            .expected = false,
        },
        .{
            .label = "malformed json",
            .json = "[{\"title\":\"Kelou\"",
            .expected = false,
        },
        .{
            .label = "non-array json",
            .json = "{\"title\":\"Kelou\"}",
            .expected = false,
        },
        .{
            .label = "empty input",
            .json = "",
            .expected = false,
        },
    };

    for (cases) |case| {
        const actual = hasKelouClient(allocator, case.json);
        std.testing.expectEqual(case.expected, actual) catch |err| {
            std.debug.print("case failed: {s}\n", .{case.label});
            return err;
        };
    }
}

test "plan covers Hyprland focus, xdg-terminal-exec, TERMINAL, failure, and hyprctl error" {
    const allocator = std.testing.allocator;

    const Case = struct {
        label: []const u8,
        env: Env,
        lookups: Lookups,
        clients_json: ?[]const u8,
        expected: Plan,
    };

    const cases = [_]Case{
        .{
            .label = "Hyprland with Kelou client focuses",
            .env = .{ .hyprland_instance_signature = "sig-1", .terminal = "foot" },
            .lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = true },
            .clients_json = "[{\"title\":\"Kelou\"}]",
            .expected = .focus,
        },
        .{
            .label = "Hyprland without Kelou client launches xdg-terminal-exec",
            .env = .{ .hyprland_instance_signature = "sig-1", .terminal = "foot" },
            .lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = true },
            .clients_json = "[{\"title\":\"Kelou - docs\"}]",
            .expected = .launch_xdg,
        },
        .{
            .label = "Hyprland hyprctl failure falls back to xdg-terminal-exec",
            .env = .{ .hyprland_instance_signature = "sig-1" },
            .lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = true },
            .clients_json = null,
            .expected = .launch_xdg,
        },
        .{
            .label = "Hyprland malformed JSON falls back to TERMINAL",
            .env = .{ .hyprland_instance_signature = "sig-1", .terminal = "foot" },
            .lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = false },
            .clients_json = "not valid json",
            .expected = .{ .launch_terminal = "foot" },
        },
        .{
            .label = "No Hyprland ignores clients JSON and launches xdg-terminal-exec",
            .env = .{ .hyprland_instance_signature = null },
            .lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = true },
            .clients_json = "[{\"title\":\"Kelou\"}]",
            .expected = .launch_xdg,
        },
        .{
            .label = "Empty Hyprland signature treated as outside Hyprland",
            .env = .{ .hyprland_instance_signature = "", .terminal = "alacritty" },
            .lookups = .{ .has_hyprctl = true, .has_xdg_terminal_exec = false },
            .clients_json = "[{\"title\":\"Kelou\"}]",
            .expected = .{ .launch_terminal = "alacritty" },
        },
        .{
            .label = "No xdg-terminal-exec falls back to TERMINAL",
            .env = .{ .terminal = "kitty" },
            .lookups = .{ .has_hyprctl = false, .has_xdg_terminal_exec = false },
            .clients_json = null,
            .expected = .{ .launch_terminal = "kitty" },
        },
        .{
            .label = "Neither launcher nor TERMINAL fails",
            .env = .{},
            .lookups = .{},
            .clients_json = null,
            .expected = .fail,
        },
        .{
            .label = "Empty TERMINAL with no xdg-terminal-exec fails",
            .env = .{ .terminal = "" },
            .lookups = .{},
            .clients_json = null,
            .expected = .fail,
        },
    };

    for (cases) |case| {
        const actual = plan(allocator, case.env, case.lookups, case.clients_json);
        std.testing.expectEqualDeep(case.expected, actual) catch |err| {
            std.debug.print("case failed: {s}\n", .{case.label});
            return err;
        };
    }
}
