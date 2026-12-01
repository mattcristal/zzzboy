//! Pure Zig Game Boy (DMG) emulation core.
//! Zero OS, filesystem, or UI imports; all state resides in a flat, pointer-free struct.

const std = @import("std");

pub const screen_width: usize = 160;
pub const screen_height: usize = 144;
pub const framebuffer_len: usize = screen_width * screen_height;

pub const t_cycles_per_m_cycle: u32 = 4;

/// Serial transfer data register (SB).
pub const io_sb: u16 = 0xFF01;
/// Serial transfer control register (SC).
pub const io_sc: u16 = 0xFF02;

/// Classic 4-shade DMG grayscale palette (0 = lightest/white, 3 = darkest/black).
pub const default_palette: [4][3]u8 = .{
    .{ 0xFF, 0xFF, 0xFF },
    .{ 0xAA, 0xAA, 0xAA },
    .{ 0x55, 0x55, 0x55 },
    .{ 0x00, 0x00, 0x00 },
};

/// SM83 CPU Flags register (F).
/// Hardware bit layout (MSB to LSB):
///   bit 7: Z (Zero)
///   bit 6: N (Subtract)
///   bit 5: H (Half Carry)
///   bit 4: C (Carry)
///   bits 3..0: always 0 on hardware
pub const Flags = packed struct(u8) {
    _unused: u4 = 0,
    c: bool = false,
    h: bool = false,
    n: bool = false,
    z: bool = false,

    pub inline fn toByte(self: Flags) u8 {
        return @backingInt(self) & 0xF0;
    }

    pub inline fn fromByte(byte: u8) Flags {
        return @fromBackingInt(byte & 0xF0);
    }
};

/// SM83 CPU register file with 16-bit pair accessors and wraparound helpers.
pub const Registers = struct {
    a: u8 = 0,
    f: Flags = .{},
    b: u8 = 0,
    c: u8 = 0,
    d: u8 = 0,
    e: u8 = 0,
    h: u8 = 0,
    l: u8 = 0,
    sp: u16 = 0,
    pc: u16 = 0,

    /// Standard DMG post-boot-ROM register state (entry at 0x0100).
    pub const dmg_post_boot: Registers = .{
        .a = 0x01,
        .f = Flags.fromByte(0xB0),
        .b = 0x00,
        .c = 0x13,
        .d = 0x00,
        .e = 0xD8,
        .h = 0x01,
        .l = 0x4D,
        .sp = 0xFFFE,
        .pc = 0x0100,
    };

    pub inline fn af(self: Registers) u16 {
        return (@as(u16, self.a) << 8) | self.f.toByte();
    }

    pub inline fn setAF(self: *Registers, value: u16) void {
        self.a = @truncate(value >> 8);
        self.f = Flags.fromByte(@truncate(value));
    }

    pub inline fn bc(self: Registers) u16 {
        return (@as(u16, self.b) << 8) | self.c;
    }

    pub inline fn setBC(self: *Registers, value: u16) void {
        self.b = @truncate(value >> 8);
        self.c = @truncate(value);
    }

    pub inline fn de(self: Registers) u16 {
        return (@as(u16, self.d) << 8) | self.e;
    }

    pub inline fn setDE(self: *Registers, value: u16) void {
        self.d = @truncate(value >> 8);
        self.e = @truncate(value);
    }

    pub inline fn hl(self: Registers) u16 {
        return (@as(u16, self.h) << 8) | self.l;
    }

    pub inline fn setHL(self: *Registers, value: u16) void {
        self.h = @truncate(value >> 8);
        self.l = @truncate(value);
    }

    pub inline fn incBC(self: *Registers) void {
        self.setBC(self.bc() +% 1);
    }

    pub inline fn decBC(self: *Registers) void {
        self.setBC(self.bc() -% 1);
    }

    pub inline fn incDE(self: *Registers) void {
        self.setDE(self.de() +% 1);
    }

    pub inline fn decDE(self: *Registers) void {
        self.setDE(self.de() -% 1);
    }

    pub inline fn incHL(self: *Registers) void {
        self.setHL(self.hl() +% 1);
    }

    pub inline fn decHL(self: *Registers) void {
        self.setHL(self.hl() -% 1);
    }

    pub inline fn hlPostInc(self: *Registers) u16 {
        const addr = self.hl();
        self.setHL(addr +% 1);
        return addr;
    }

    pub inline fn hlPostDec(self: *Registers) u16 {
        const addr = self.hl();
        self.setHL(addr -% 1);
        return addr;
    }

    pub inline fn incSP(self: *Registers) void {
        self.sp +%= 1;
    }

    pub inline fn decSP(self: *Registers) void {
        self.sp -%= 1;
    }

    pub inline fn advancePC(self: *Registers) u16 {
        const addr = self.pc;
        self.pc +%= 1;
        return addr;
    }

    pub inline fn addSignedPC(self: *Registers, offset: i8) void {
        const signed_ext: u16 = @bitCast(@as(i16, offset));
        self.pc +%= signed_ext;
    }
};

/// Result returned from executing a single CPU step.
pub const StepResult = struct {
    t_cycles: u32,
    hit_breakpoint: bool = false,
    serial_byte: ?u8 = null,
    halted: bool = false,
    unimplemented_opcode: ?u8 = null,
};

/// Flat, pointer-free Game Boy emulator state suitable for instant snapshot copies.
pub const Core = struct {
    regs: Registers = .dmg_post_boot,
    mem: [65536]u8 = @splat(0),
    /// 160x144 framebuffer storing 2-bit DMG shade indices (0..3).
    framebuffer: [framebuffer_len]u8 = @splat(0),
    t_cycles: u64 = 0,
    halted: bool = false,
    breakpoint_hit: bool = false,
    pending_serial_byte: ?u8 = null,

    /// Resets emulator state to DMG post-boot defaults and maps up to 32 KiB of ROM at 0x0000..0x7FFF.
    pub fn loadRom(self: *Core, rom: []const u8) void {
        self.* = .{};
        const copy_len = @min(rom.len, 0x8000);
        @memcpy(self.mem[0..copy_len], rom[0..copy_len]);
    }

    /// Advances timers, DMA, and PPU by 1 M-cycle (4 T-cycles).
    pub fn tickMCycle(self: *Core) void {
        self.t_cycles += t_cycles_per_m_cycle;
    }

    /// Consumes 1 internal CPU M-cycle (4 T-cycles) without a memory access.
    pub fn internalDelay(self: *Core) void {
        self.tickMCycle();
    }

    /// Reads 1 byte from the flat 64 KiB address space, advancing by 1 M-cycle.
    pub fn readByte(self: *Core, addr: u16) u8 {
        self.tickMCycle();
        return self.mem[addr];
    }

    /// Writes 1 byte to the flat 64 KiB address space, advancing by 1 M-cycle.
    pub fn writeByte(self: *Core, addr: u16, value: u8) void {
        self.tickMCycle();
        self.mem[addr] = value;

        // Capture serial transfer when SC (0xFF02) bit 7 (transfer start) is set.
        if (addr == io_sc and (value & 0x80) != 0) {
            self.pending_serial_byte = self.mem[io_sb];
            self.mem[io_sc] = value & 0x7F;
        }
    }

    /// Fetches the byte at PC, wraps PC by +1, and advances by 1 M-cycle.
    pub fn fetchByte(self: *Core) u8 {
        return self.readByte(self.regs.advancePC());
    }

    /// Fetches a little-endian 16-bit immediate from PC (2 M-cycles).
    pub fn fetchU16(self: *Core) u16 {
        const bytes = [2]u8{ self.fetchByte(), self.fetchByte() };
        return std.mem.readInt(u16, &bytes, .little);
    }

    fn incReg8(self: *Core, reg: *u8) void {
        const before = reg.*;
        const after = before +% 1;
        reg.* = after;
        self.regs.f.z = (after == 0);
        self.regs.f.n = false;
        self.regs.f.h = ((before & 0x0F) + 1) > 0x0F;
    }

    fn decReg8(self: *Core, reg: *u8) void {
        const before = reg.*;
        const after = before -% 1;
        reg.* = after;
        self.regs.f.z = (after == 0);
        self.regs.f.n = true;
        self.regs.f.h = (before & 0x0F) == 0;
    }

    /// Executes a single SM83 instruction (minimal subset for bring-up and headless tests).
    pub fn step(self: *Core) StepResult {
        const start_t = self.t_cycles;
        self.pending_serial_byte = null;
        self.breakpoint_hit = false;

        if (self.halted) {
            self.internalDelay();
            return .{
                .t_cycles = @intCast(self.t_cycles - start_t),
                .halted = true,
            };
        }

        const opcode = self.fetchByte();
        var unimplemented: ?u8 = null;

        switch (opcode) {
            // NOP
            0x00 => {},

            // LD rr, d16
            0x01 => self.regs.setBC(self.fetchU16()),
            0x11 => self.regs.setDE(self.fetchU16()),
            0x21 => self.regs.setHL(self.fetchU16()),
            0x31 => self.regs.sp = self.fetchU16(),

            // INC rr (2 M-cycles: fetch + internal)
            0x03 => {
                self.regs.incBC();
                self.internalDelay();
            },
            0x13 => {
                self.regs.incDE();
                self.internalDelay();
            },
            0x23 => {
                self.regs.incHL();
                self.internalDelay();
            },
            0x33 => {
                self.regs.incSP();
                self.internalDelay();
            },

            // DEC rr (2 M-cycles: fetch + internal)
            0x0B => {
                self.regs.decBC();
                self.internalDelay();
            },
            0x1B => {
                self.regs.decDE();
                self.internalDelay();
            },
            0x2B => {
                self.regs.decHL();
                self.internalDelay();
            },
            0x3B => {
                self.regs.decSP();
                self.internalDelay();
            },

            // INC r (1 M-cycle)
            0x04 => self.incReg8(&self.regs.b),
            0x0C => self.incReg8(&self.regs.c),
            0x14 => self.incReg8(&self.regs.d),
            0x1C => self.incReg8(&self.regs.e),
            0x24 => self.incReg8(&self.regs.h),
            0x2C => self.incReg8(&self.regs.l),
            0x3C => self.incReg8(&self.regs.a),

            // DEC r (1 M-cycle)
            0x05 => self.decReg8(&self.regs.b),
            0x0D => self.decReg8(&self.regs.c),
            0x15 => self.decReg8(&self.regs.d),
            0x1D => self.decReg8(&self.regs.e),
            0x25 => self.decReg8(&self.regs.h),
            0x2D => self.decReg8(&self.regs.l),
            0x3D => self.decReg8(&self.regs.a),

            // LD r, d8 (2 M-cycles)
            0x06 => self.regs.b = self.fetchByte(),
            0x0E => self.regs.c = self.fetchByte(),
            0x16 => self.regs.d = self.fetchByte(),
            0x1E => self.regs.e = self.fetchByte(),
            0x26 => self.regs.h = self.fetchByte(),
            0x2E => self.regs.l = self.fetchByte(),
            0x3E => self.regs.a = self.fetchByte(),

            // JR r8 (3 M-cycles)
            0x18 => {
                const offset: i8 = @bitCast(self.fetchByte());
                self.regs.addSignedPC(offset);
                self.internalDelay();
            },

            // LD (HL+), A / LD A, (HL+) / LD (HL-), A / LD A, (HL-)
            0x22 => self.writeByte(self.regs.hlPostInc(), self.regs.a),
            0x2A => self.regs.a = self.readByte(self.regs.hlPostInc()),
            0x32 => self.writeByte(self.regs.hlPostDec(), self.regs.a),
            0x3A => self.regs.a = self.readByte(self.regs.hlPostDec()),

            // LD B, B — Mooneye/BGB software breakpoint (1 M-cycle)
            0x40 => {
                self.breakpoint_hit = true;
            },

            // HALT (1 M-cycle)
            0x76 => {
                self.halted = true;
            },

            // JP a16 (4 M-cycles)
            0xC3 => {
                const target = self.fetchU16();
                self.regs.pc = target;
                self.internalDelay();
            },

            // LDH (a8), A (3 M-cycles)
            0xE0 => {
                const low = self.fetchByte();
                self.writeByte(0xFF00 | @as(u16, low), self.regs.a);
            },

            // LDH A, (a8) (3 M-cycles)
            0xF0 => {
                const low = self.fetchByte();
                self.regs.a = self.readByte(0xFF00 | @as(u16, low));
            },

            // LD (a16), A (4 M-cycles)
            0xEA => {
                const addr = self.fetchU16();
                self.writeByte(addr, self.regs.a);
            },

            // LD A, (a16) (4 M-cycles)
            0xFA => {
                const addr = self.fetchU16();
                self.regs.a = self.readByte(addr);
            },

            else => {
                unimplemented = opcode;
            },
        }

        return .{
            .t_cycles = @intCast(self.t_cycles - start_t),
            .hit_breakpoint = self.breakpoint_hit,
            .serial_byte = self.pending_serial_byte,
            .halted = self.halted,
            .unimplemented_opcode = unimplemented,
        };
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "Flags packed struct bit layout and low-nibble masking" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(Flags));
    try std.testing.expectEqual(@as(usize, 8), @bitSizeOf(Flags));

    // Individual flag bit positions: Z=0x80, N=0x40, H=0x20, C=0x10.
    try std.testing.expectEqual(@as(u8, 0x00), (Flags{}).toByte());
    try std.testing.expectEqual(@as(u8, 0x80), (Flags{ .z = true }).toByte());
    try std.testing.expectEqual(@as(u8, 0x40), (Flags{ .n = true }).toByte());
    try std.testing.expectEqual(@as(u8, 0x20), (Flags{ .h = true }).toByte());
    try std.testing.expectEqual(@as(u8, 0x10), (Flags{ .c = true }).toByte());
    try std.testing.expectEqual(@as(u8, 0xF0), (Flags{ .z = true, .n = true, .h = true, .c = true }).toByte());

    // Low nibble must always be masked off to 0.
    const from_ff = Flags.fromByte(0xFF);
    try std.testing.expectEqual(@as(u8, 0xF0), from_ff.toByte());
    try std.testing.expectEqual(@as(u4, 0), from_ff._unused);
    try std.testing.expect(from_ff.z and from_ff.n and from_ff.h and from_ff.c);

    const from_low_only = Flags.fromByte(0x0F);
    try std.testing.expectEqual(@as(u8, 0x00), from_low_only.toByte());
    try std.testing.expect(!from_low_only.z and !from_low_only.n and !from_low_only.h and !from_low_only.c);

    // Exhaustive round-trip across all 256 byte inputs.
    for (0..256) |i| {
        const byte: u8 = @intCast(i);
        const f = Flags.fromByte(byte);
        try std.testing.expectEqual(byte & 0xF0, f.toByte());
        try std.testing.expectEqual((byte & 0x80) != 0, f.z);
        try std.testing.expectEqual((byte & 0x40) != 0, f.n);
        try std.testing.expectEqual((byte & 0x20) != 0, f.h);
        try std.testing.expectEqual((byte & 0x10) != 0, f.c);
        try std.testing.expectEqual(@as(u4, 0), f._unused);
    }
}

test "CPU register pairs and AF low-nibble masking" {
    var regs: Registers = .{};

    // AF masks low nibble of F.
    regs.setAF(0x12FF);
    try std.testing.expectEqual(@as(u8, 0x12), regs.a);
    try std.testing.expectEqual(@as(u8, 0xF0), regs.f.toByte());
    try std.testing.expectEqual(@as(u16, 0x12F0), regs.af());

    regs.setAF(0xAB5F);
    try std.testing.expectEqual(@as(u8, 0xAB), regs.a);
    try std.testing.expectEqual(@as(u16, 0xAB50), regs.af());
    try std.testing.expect(!regs.f.z);
    try std.testing.expect(regs.f.n);
    try std.testing.expect(!regs.f.h);
    try std.testing.expect(regs.f.c);

    // BC, DE, HL high/low byte pairing.
    regs.setBC(0x1234);
    try std.testing.expectEqual(@as(u8, 0x12), regs.b);
    try std.testing.expectEqual(@as(u8, 0x34), regs.c);
    try std.testing.expectEqual(@as(u16, 0x1234), regs.bc());

    regs.setDE(0x5678);
    try std.testing.expectEqual(@as(u8, 0x56), regs.d);
    try std.testing.expectEqual(@as(u8, 0x78), regs.e);
    try std.testing.expectEqual(@as(u16, 0x5678), regs.de());

    regs.setHL(0x9ABC);
    try std.testing.expectEqual(@as(u8, 0x9A), regs.h);
    try std.testing.expectEqual(@as(u8, 0xBC), regs.l);
    try std.testing.expectEqual(@as(u16, 0x9ABC), regs.hl());

    // DMG post-boot register values.
    const dmg = Registers.dmg_post_boot;
    try std.testing.expectEqual(@as(u16, 0x01B0), dmg.af());
    try std.testing.expectEqual(@as(u16, 0x0013), dmg.bc());
    try std.testing.expectEqual(@as(u16, 0x00D8), dmg.de());
    try std.testing.expectEqual(@as(u16, 0x014D), dmg.hl());
    try std.testing.expectEqual(@as(u16, 0xFFFE), dmg.sp);
    try std.testing.expectEqual(@as(u16, 0x0100), dmg.pc);
}

test "16-bit and 8-bit register wraparound behavior" {
    var regs: Registers = .{};

    // BC wraparound: 0xFFFF -> 0x0000 -> 0xFFFF.
    regs.setBC(0xFFFF);
    regs.incBC();
    try std.testing.expectEqual(@as(u16, 0x0000), regs.bc());
    regs.decBC();
    try std.testing.expectEqual(@as(u16, 0xFFFF), regs.bc());

    // Carry across low-to-high byte boundary: 0x00FF -> 0x0100 -> 0x00FF.
    regs.setDE(0x00FF);
    regs.incDE();
    try std.testing.expectEqual(@as(u8, 0x01), regs.d);
    try std.testing.expectEqual(@as(u8, 0x00), regs.e);
    try std.testing.expectEqual(@as(u16, 0x0100), regs.de());
    regs.decDE();
    try std.testing.expectEqual(@as(u16, 0x00FF), regs.de());

    // HL post-inc and post-dec wraparound.
    regs.setHL(0xFFFF);
    try std.testing.expectEqual(@as(u16, 0xFFFF), regs.hlPostInc());
    try std.testing.expectEqual(@as(u16, 0x0000), regs.hl());
    try std.testing.expectEqual(@as(u16, 0x0000), regs.hlPostDec());
    try std.testing.expectEqual(@as(u16, 0xFFFF), regs.hl());

    // SP wraparound.
    regs.sp = 0xFFFF;
    regs.incSP();
    try std.testing.expectEqual(@as(u16, 0x0000), regs.sp);
    regs.decSP();
    try std.testing.expectEqual(@as(u16, 0xFFFF), regs.sp);

    // PC wraparound on fetch and signed relative jumps.
    regs.pc = 0xFFFF;
    try std.testing.expectEqual(@as(u16, 0xFFFF), regs.advancePC());
    try std.testing.expectEqual(@as(u16, 0x0000), regs.pc);
    regs.addSignedPC(-2);
    try std.testing.expectEqual(@as(u16, 0xFFFE), regs.pc);
    regs.addSignedPC(5);
    try std.testing.expectEqual(@as(u16, 0x0003), regs.pc);

    // 8-bit INC/DEC wraparound via CPU step (preserves C flag, updates Z/N/H).
    var core: Core = .{};
    core.regs.pc = 0x0100;
    core.regs.a = 0xFF;
    core.regs.f = .{ .c = true };
    core.mem[0x0100] = 0x3C; // INC A
    core.mem[0x0101] = 0x3D; // DEC A
    _ = core.step();
    try std.testing.expectEqual(@as(u8, 0x00), core.regs.a);
    try std.testing.expect(core.regs.f.z);
    try std.testing.expect(!core.regs.f.n);
    try std.testing.expect(core.regs.f.h);
    try std.testing.expect(core.regs.f.c);

    _ = core.step();
    try std.testing.expectEqual(@as(u8, 0xFF), core.regs.a);
    try std.testing.expect(!core.regs.f.z);
    try std.testing.expect(core.regs.f.n);
    try std.testing.expect(core.regs.f.h);
    try std.testing.expect(core.regs.f.c);
}

test "Core flat snapshot copy and M-cycle bus timing" {
    var core: Core = .{};
    try std.testing.expectEqual(@as(u64, 0), core.t_cycles);

    core.writeByte(0xC000, 0x42);
    try std.testing.expectEqual(@as(u64, 4), core.t_cycles);
    try std.testing.expectEqual(@as(u8, 0x42), core.readByte(0xC000));
    try std.testing.expectEqual(@as(u64, 8), core.t_cycles);
    core.internalDelay();
    try std.testing.expectEqual(@as(u64, 12), core.t_cycles);

    // Plain struct copy must produce an independent snapshot.
    const snapshot = core;
    core.writeByte(0xC000, 0x99);
    core.regs.a = 0xAA;
    core.framebuffer[0] = 3;

    try std.testing.expectEqual(@as(u8, 0x42), snapshot.mem[0xC000]);
    try std.testing.expectEqual(@as(u8, 0x01), snapshot.regs.a);
    try std.testing.expectEqual(@as(u8, 0), snapshot.framebuffer[0]);
    try std.testing.expectEqual(@as(u64, 12), snapshot.t_cycles);
}

test "Core serial output and ld b, b software breakpoint" {
    var rom: [0x0120]u8 = @splat(0);
    // Program at 0x0100:
    //   LD A, 'Z'       ; 3E 5A (8 T)
    //   LDH (0x01), A   ; E0 01 (12 T) -> SB = 'Z'
    //   LD A, 0x81      ; 3E 81 (8 T)
    //   LDH (0x02), A   ; E0 02 (12 T) -> SC = 0x81 (trigger transfer)
    //   LD B, B         ; 40    (4 T)  -> breakpoint
    const program = [_]u8{
        0x3E, 'Z',
        0xE0, 0x01,
        0x3E, 0x81,
        0xE0, 0x02,
        0x40,
    };
    @memcpy(rom[0x0100 .. 0x0100 + program.len], &program);

    var core: Core = .{};
    core.loadRom(&rom);

    var serial: [8]u8 = undefined;
    var serial_len: usize = 0;
    var hit_bp = false;

    for (0..16) |_| {
        const res = core.step();
        if (res.serial_byte) |b| {
            serial[serial_len] = b;
            serial_len += 1;
        }
        if (res.hit_breakpoint) {
            hit_bp = true;
            break;
        }
    }

    try std.testing.expect(hit_bp);
    try std.testing.expectEqualStrings("Z", serial[0..serial_len]);
    try std.testing.expectEqual(@as(u64, 44), core.t_cycles);
}
