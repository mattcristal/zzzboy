const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Pure Zig Game Boy emulation core (zero OS, file, or UI imports).
    const gb_core_mod = b.addModule("gb_core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    const gb_core_lib = b.addLibrary(.{
        .name = "gb_core",
        .root_module = gb_core_mod,
    });
    b.installArtifact(gb_core_lib);

    // Headless CLI test runner executable.
    const gb_cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gb_core", .module = gb_core_mod },
        },
    });

    const gb_cli = b.addExecutable(.{
        .name = "gb_cli",
        .root_module = gb_cli_mod,
    });
    b.installArtifact(gb_cli);

    // `zig build run -- <args>` runs gb_cli.
    const run_step = b.step("run", "Run the headless Game Boy CLI runner");
    const run_cmd = b.addRunArtifact(gb_cli);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // Unit tests for gb_core.
    const core_tests = b.addTest(.{
        .name = "gb_core_tests",
        .root_module = gb_core_mod,
    });
    const run_core_tests = b.addRunArtifact(core_tests);

    // Unit tests for gb_cli (including image loader and comparator).
    const cli_tests = b.addTest(.{
        .name = "gb_cli_tests",
        .root_module = gb_cli_mod,
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    // End-to-end headless ROM execution check using gb_cli.
    const run_smoke_rom = b.addRunArtifact(gb_cli);
    run_smoke_rom.addFileArg(b.path("tests/fixtures/smoke_serial_bp.gb"));
    run_smoke_rom.addArgs(&.{
        "--max-cycles",
        "10000",
        "--expect-breakpoint",
        "--expect-serial",
        "OK\n",
        "--quiet",
        "--ref-image",
    });
    run_smoke_rom.addFileArg(b.path("tests/fixtures/blank_160x144.ppm"));
    run_smoke_rom.expectStdOutEqual("OK\n");

    const test_step = b.step("test", "Run unit tests and headless CLI smoke test");
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_smoke_rom.step);

    // Compiler-enforced portability check: ensure gb_core compiles cleanly for a
    // freestanding target with zero OS, filesystem, or UI dependencies.
    const freestanding_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const gb_core_freestanding_mod = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = freestanding_target,
        .optimize = optimize,
    });
    const freestanding_check_files = b.addWriteFiles();
    const freestanding_check_src = freestanding_check_files.add("freestanding_check.zig",
        \\const gb_core = @import("gb_core");
        \\
        \\fn refAllDeclsRecursive(comptime T: type) void {
        \\    const decl_names = switch (@typeInfo(T)) {
        \\        .@"struct" => |info| info.decl_names,
        \\        .@"enum" => |info| info.decl_names,
        \\        .@"union" => |info| info.decl_names,
        \\        .@"opaque" => |info| info.decl_names,
        \\        else => return,
        \\    };
        \\    inline for (decl_names) |decl_name| {
        \\        const value = @field(T, decl_name);
        \\        if (@TypeOf(value) == type) {
        \\            refAllDeclsRecursive(value);
        \\        } else {
        \\            _ = &@field(T, decl_name);
        \\        }
        \\    }
        \\}
        \\
        \\export fn _zzzboy_freestanding_check() void {
        \\    comptime refAllDeclsRecursive(gb_core);
        \\    var core: gb_core.Core = .{};
        \\    core.loadRom(&.{ 0x00, 0x40 });
        \\    _ = core.step();
        \\}
        \\
    );
    const freestanding_check_mod = b.createModule(.{
        .root_source_file = freestanding_check_src,
        .target = freestanding_target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gb_core", .module = gb_core_freestanding_mod },
        },
    });
    const freestanding_check_obj = b.addObject(.{
        .name = "gb_core_freestanding_check",
        .root_module = freestanding_check_mod,
    });
    const check_core_step = b.step(
        "check-core-freestanding",
        "Verify gb_core compiles cleanly for wasm32-freestanding",
    );
    check_core_step.dependOn(&freestanding_check_obj.step);
}
