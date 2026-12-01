//! Headless Game Boy CLI test runner (`gb_cli`).
//! Loads a ROM, steps up to a T-cycle budget, captures serial output and `ld b, b`
//! software breakpoints, and optionally compares the 160x144 framebuffer against a reference image.

const std = @import("std");
const Io = std.Io;
const gb_core = @import("gb_core");
const image = @import("image.zig");

const max_rom_bytes: usize = 8 * 1024 * 1024;
const max_image_bytes: usize = 4 * 1024 * 1024;
const default_max_t_cycles: u64 = 4_194_304; // ~1 second of DMG clock (4.194304 MHz)

pub const CliOptions = struct {
    rom_path: []const u8 = "",
    max_t_cycles: u64 = default_max_t_cycles,
    entry_pc: ?u16 = null,
    ref_image_path: ?[]const u8 = null,
    dump_fb_path: ?[]const u8 = null,
    expect_serial: ?[]const u8 = null,
    expect_breakpoint: bool = false,
    stop_on_halt: bool = false,
    quiet: bool = false,
    show_help: bool = false,
};

pub const StopReason = union(enum) {
    cycle_limit,
    breakpoint,
    halted,
    unimplemented_opcode: u8,
};

pub const RunConfig = struct {
    max_t_cycles: u64 = default_max_t_cycles,
    stop_on_halt: bool = false,
};

pub const RunReport = struct {
    stop_reason: StopReason,
    t_cycles: u64,
    serial: std.ArrayList(u8),

    pub fn deinit(self: *RunReport, gpa: std.mem.Allocator) void {
        self.serial.deinit(gpa);
    }
};

pub fn runHeadless(
    gpa: std.mem.Allocator,
    core: *gb_core.Core,
    config: RunConfig,
) std.mem.Allocator.Error!RunReport {
    var serial: std.ArrayList(u8) = .empty;
    errdefer serial.deinit(gpa);

    var stop_reason: StopReason = .cycle_limit;

    while (core.t_cycles < config.max_t_cycles) {
        const res = core.step();

        if (res.serial_byte) |byte| {
            try serial.append(gpa, byte);
        }

        if (res.unimplemented_opcode) |op| {
            stop_reason = .{ .unimplemented_opcode = op };
            break;
        }

        if (res.hit_breakpoint) {
            stop_reason = .breakpoint;
            break;
        }

        if (res.halted and config.stop_on_halt) {
            stop_reason = .halted;
            break;
        }
    }

    return .{
        .stop_reason = stop_reason,
        .t_cycles = core.t_cycles,
        .serial = serial,
    };
}

pub const ParseError = error{
    MissingRomPath,
    MissingOptionValue,
    InvalidNumber,
    UnknownOption,
};

pub fn parseArgs(args: []const []const u8) ParseError!CliOptions {
    var opts: CliOptions = .{};
    var has_rom = false;

    var i: usize = 1; // Skip argv[0].
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.show_help = true;
            return opts;
        } else if (std.mem.eql(u8, arg, "--max-cycles")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.max_t_cycles = std.fmt.parseInt(u64, args[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, arg, "--entry")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            const hex_str = std.mem.trimStart(u8, args[i], "0x");
            opts.entry_pc = std.fmt.parseInt(u16, hex_str, 16) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, arg, "--ref-image")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.ref_image_path = args[i];
        } else if (std.mem.eql(u8, arg, "--dump-fb")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.dump_fb_path = args[i];
        } else if (std.mem.eql(u8, arg, "--expect-serial")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.expect_serial = args[i];
        } else if (std.mem.eql(u8, arg, "--expect-breakpoint")) {
            opts.expect_breakpoint = true;
        } else if (std.mem.eql(u8, arg, "--stop-on-halt")) {
            opts.stop_on_halt = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            opts.quiet = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (!has_rom) {
            opts.rom_path = arg;
            has_rom = true;
        } else {
            return error.UnknownOption;
        }
    }

    if (!has_rom) return error.MissingRomPath;
    return opts;
}

fn writeUsage(writer: *Io.Writer) Io.Writer.Error!void {
    try writer.writeAll(
        \\Usage: gb_cli <rom.gb> [options]
        \\
        \\Headless Game Boy (DMG) test runner.
        \\
        \\Options:
        \\  --max-cycles <n>      Maximum T-cycles to execute (default: 4194304)
        \\  --entry <hex>         Override initial PC in hex (default: 0100)
        \\  --ref-image <path>    Compare final 160x144 framebuffer against reference image (PPM/PGM/PNG)
        \\  --dump-fb <path>      Write final 160x144 framebuffer to a P6 PPM file
        \\  --expect-serial <s>   Fail unless captured serial output matches <s> exactly
        \\  --expect-breakpoint   Fail unless execution stops on `ld b, b` (0x40)
        \\  --stop-on-halt        Stop execution when HALT (0x76) is reached
        \\  --quiet               Suppress diagnostic summary on stderr
        \\  -h, --help            Display this help message
        \\
    );
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file_writer.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const stderr = &stderr_file_writer.interface;

    const args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(args) catch |err| {
        try stderr.print("error: invalid arguments ({t})\n\n", .{err});
        try writeUsage(stderr);
        try stderr.flush();
        return 2;
    };

    if (opts.show_help) {
        try writeUsage(stdout);
        try stdout.flush();
        return 0;
    }

    const rom_bytes = Io.Dir.cwd().readFileAlloc(
        io,
        opts.rom_path,
        gpa,
        .limited(max_rom_bytes),
    ) catch |err| {
        try stderr.print("error: failed to read ROM '{s}': {t}\n", .{ opts.rom_path, err });
        try stderr.flush();
        return 1;
    };
    defer gpa.free(rom_bytes);

    var core: gb_core.Core = .{};
    core.loadRom(rom_bytes);
    if (opts.entry_pc) |pc| {
        core.regs.pc = pc;
    }

    var report = try runHeadless(gpa, &core, .{
        .max_t_cycles = opts.max_t_cycles,
        .stop_on_halt = opts.stop_on_halt,
    });
    defer report.deinit(gpa);

    // Emit captured serial output directly on stdout.
    if (report.serial.items.len > 0) {
        try stdout.writeAll(report.serial.items);
        try stdout.flush();
    }

    const actual_rgb = image.framebufferToRgb(&core.framebuffer);

    if (opts.dump_fb_path) |dump_path| {
        const ppm = try image.encodePpm(gpa, &actual_rgb);
        defer gpa.free(ppm);
        Io.Dir.cwd().writeFile(io, .{
            .sub_path = dump_path,
            .data = ppm,
        }) catch |err| {
            try stderr.print("error: failed to write framebuffer '{s}': {t}\n", .{ dump_path, err });
            try stderr.flush();
            return 1;
        };
    }

    var failed = false;
    var fb_status: []const u8 = "skipped";

    switch (report.stop_reason) {
        .unimplemented_opcode => |op| {
            try stderr.print("error: unimplemented opcode 0x{X:0>2} at PC=0x{X:0>4}\n", .{
                op,
                core.regs.pc -% 1,
            });
            failed = true;
        },
        else => {},
    }

    if (opts.expect_breakpoint and report.stop_reason != .breakpoint) {
        try stderr.print("error: expected ld b, b breakpoint, stopped with {s}\n", .{@tagName(report.stop_reason)});
        failed = true;
    }

    if (opts.expect_serial) |expected| {
        if (!std.mem.eql(u8, report.serial.items, expected)) {
            try stderr.print("error: serial mismatch (got {d} bytes, expected {d} bytes)\n", .{
                report.serial.items.len,
                expected.len,
            });
            failed = true;
        }
    }

    if (opts.ref_image_path) |ref_path| {
        const ref_bytes = Io.Dir.cwd().readFileAlloc(
            io,
            ref_path,
            gpa,
            .limited(max_image_bytes),
        ) catch |err| {
            try stderr.print("error: failed to read reference image '{s}': {t}\n", .{ ref_path, err });
            try stderr.flush();
            return 1;
        };
        defer gpa.free(ref_bytes);

        const expected_rgb = image.decodeReferenceImage(gpa, ref_bytes) catch |err| {
            try stderr.print("error: failed to decode reference image '{s}': {t}\n", .{ ref_path, err });
            try stderr.flush();
            return 1;
        };

        const cmp = image.compareRgb(&actual_rgb, &expected_rgb);
        if (cmp.matches) {
            fb_status = "match";
        } else {
            fb_status = "mismatch";
            try stderr.print(
                "error: framebuffer mismatch ({d}/{d} pixels differ; first at ({d},{d}) got #{X:0>2}{X:0>2}{X:0>2} expected #{X:0>2}{X:0>2}{X:0>2})\n",
                .{
                    cmp.mismatch_count,
                    image.pixel_count,
                    cmp.first_mismatch_x,
                    cmp.first_mismatch_y,
                    cmp.actual_rgb[0],
                    cmp.actual_rgb[1],
                    cmp.actual_rgb[2],
                    cmp.expected_rgb[0],
                    cmp.expected_rgb[1],
                    cmp.expected_rgb[2],
                },
            );
            failed = true;
        }
    }

    if (!opts.quiet) {
        try stderr.print(
            "stop={s} t_cycles={d} pc=0x{X:0>4} af=0x{X:0>4} bc=0x{X:0>4} de=0x{X:0>4} hl=0x{X:0>4} sp=0x{X:0>4} serial_bytes={d} fb={s}\n",
            .{
                @tagName(report.stop_reason),
                report.t_cycles,
                core.regs.pc,
                core.regs.af(),
                core.regs.bc(),
                core.regs.de(),
                core.regs.hl(),
                core.regs.sp,
                report.serial.items.len,
                fb_status,
            },
        );
    }

    try stderr.flush();
    return if (failed) 1 else 0;
}

// ============================================================================
// Unit Tests
// ============================================================================

test {
    _ = image;
}

test "parseArgs handles options and positional ROM path" {
    const argv = [_][]const u8{
        "gb_cli",
        "test.gb",
        "--max-cycles",
        "12345",
        "--entry",
        "0x0150",
        "--ref-image",
        "ref.ppm",
        "--expect-serial",
        "PASS",
        "--expect-breakpoint",
        "--quiet",
    };

    const opts = try parseArgs(&argv);
    try std.testing.expectEqualStrings("test.gb", opts.rom_path);
    try std.testing.expectEqual(@as(u64, 12345), opts.max_t_cycles);
    try std.testing.expectEqual(@as(?u16, 0x0150), opts.entry_pc);
    try std.testing.expectEqualStrings("ref.ppm", opts.ref_image_path.?);
    try std.testing.expectEqualStrings("PASS", opts.expect_serial.?);
    try std.testing.expect(opts.expect_breakpoint);
    try std.testing.expect(opts.quiet);
}

test "runHeadless captures serial output and stops on ld b, b" {
    const gpa = std.testing.allocator;
    var rom: [0x0200]u8 = @splat(0);

    // Emit "HI\n", set Mooneye-style registers, then execute `ld b, b` (0x40).
    const program = [_]u8{
        0x3E, 'H', // LD A, 'H'
        0xE0, 0x01, // LDH (SB), A
        0x3E, 0x81, // LD A, 0x81
        0xE0, 0x02, // LDH (SC), A
        0x3E, 'I', // LD A, 'I'
        0xE0, 0x01, // LDH (SB), A
        0x3E, 0x81, // LD A, 0x81
        0xE0, 0x02, // LDH (SC), A
        0x3E, '\n', // LD A, '\n'
        0xE0, 0x01, // LDH (SB), A
        0x3E, 0x81, // LD A, 0x81
        0xE0, 0x02, // LDH (SC), A
        0x06, 3, // LD B, 3
        0x0E, 5, // LD C, 5
        0x40, // LD B, B (software breakpoint)
    };
    @memcpy(rom[0x0100 .. 0x0100 + program.len], &program);

    var core: gb_core.Core = .{};
    core.loadRom(&rom);

    var report = try runHeadless(gpa, &core, .{ .max_t_cycles = 10_000 });
    defer report.deinit(gpa);

    try std.testing.expectEqual(StopReason.breakpoint, report.stop_reason);
    try std.testing.expectEqualStrings("HI\n", report.serial.items);
    try std.testing.expectEqual(@as(u8, 3), core.regs.b);
    try std.testing.expectEqual(@as(u8, 5), core.regs.c);
}

test "runHeadless stops at max T-cycle limit on infinite loop" {
    const gpa = std.testing.allocator;
    var rom: [0x0200]u8 = @splat(0);
    // JR -2 at 0x0100 (12 T-cycles per iteration)
    rom[0x0100] = 0x18;
    rom[0x0101] = 0xFE;

    var core: gb_core.Core = .{};
    core.loadRom(&rom);

    var report = try runHeadless(gpa, &core, .{ .max_t_cycles = 120 });
    defer report.deinit(gpa);

    try std.testing.expectEqual(StopReason.cycle_limit, report.stop_reason);
    try std.testing.expectEqual(@as(u64, 120), report.t_cycles);
    try std.testing.expectEqual(@as(u16, 0x0100), core.regs.pc);
}
