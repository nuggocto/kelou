const std = @import("std");

const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(
        bool,
        "strip",
        "Strip debug info from the installed kelou binary (default: true except debug)",
    ) orelse (optimize != .debug);

    const unicode = b.dependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .build_config_path = b.path("src/unicode_tables.zig"),
    });
    const vaxis_dep = b.dependency("vaxis", .{
        .external_uucode = true,
        .target = target,
        .optimize = optimize,
    });

    vaxis_dep.module("vaxis").addImport("uucode", unicode.module("uucode"));

    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);

    const exe_mod = createRootModule(b, target, optimize, vaxis_dep, options, strip);
    const exe = b.addExecutable(.{
        .name = "kelou",
        .root_module = exe_mod,
    });
    // Enable PIE for ASLR and Arch packaging expectations.
    exe.pie = true;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run kelou");
    run_step.dependOn(&run_cmd.step);

    // Keep debug info in test binaries so failing tests retain stack traces.
    const test_mod = createRootModule(b, target, optimize, vaxis_dep, options, false);
    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const cli_test_options = b.addOptions();
    cli_test_options.addOptionPath("kelou_bin", exe.getEmittedBin());

    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/cli_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kelou", .module = test_mod },
            .{ .name = "test_options", .module = cli_test_options.createModule() },
        },
    });
    const cli_tests = b.addTest(.{
        .root_module = cli_test_mod,
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const test_step = b.step("test", "Run unit and CLI tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_cli_tests.step);
}

fn createRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    vaxis_dep: *std.Build.Dependency,
    options: *std.Build.Step.Options,
    strip: bool,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = if (strip) .none else null,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis_dep.module("vaxis") },
        },
    });
    inline for (@import("src/waybar_setup.zig").asset_names) |name| {
        mod.addAnonymousImport(name, .{ .root_source_file = b.path("examples/waybar/" ++ name) });
    }
    mod.addOptions("build_options", options);
    mod.linkSystemLibrary("sqlite3", .{});
    return mod;
}
