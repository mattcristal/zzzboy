<p align="center">
  <img src="assets/logo.svg" alt="zzzboy — Pure Zig Game Boy Emulator" width="760" />
</p>

<p align="center">
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/zig-0.17.1-F7A41D?style=flat-square&logo=zig&logoColor=141418&labelColor=1E1E26" alt="Zig 0.17.1" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-F7A41D?style=flat-square&labelColor=1E1E26" alt="MIT License" /></a>
</p>

<p align="center">
  A cycle-accurate Game Boy (DMG) emulator written in pure <strong>Zig 0.17.1</strong>.
</p>

---

## Design Principles

- **Pure, Portable Core (`gb_core`)** — Zero OS, filesystem, or UI imports inside the emulation core. Frontends drive the core and supply input, audio, and video output.
- **Flat, Snapshot-Ready State** — All emulator state resides in a flat, pointer-free struct, enabling instant, zero-allocation save states and rewind via plain struct copies.
- **M-Cycle Bus Timing** — Timers, DMA, and the PPU advance by 1 M-cycle (4 T-cycles) on every CPU memory read, write, or internal delay cycle.
- **Idiomatic Zig `0.17.1`** — Hardware registers modeled as `packed struct(u8)` using `@backingInt` / `@fromBackingInt`, explicit little-endian multibyte decoding via `std.mem.readInt`, and no `@cImport`.

## Requirements

- [Zig `0.17.1`](https://ziglang.org/download/)

## Getting Started

```sh
# Build the emulator
zig build

# Run unit & ROM tests
zig build test

# Launch with a ROM
zig build run -- path/to/rom.gb
```

## Emulation Status

| Subsystem | Scope | Status |
| :--- | :--- | :---: |
| **CPU (SM83)** | Instruction set, CB-prefixed ops, interrupts, HALT/STOP | Planned |
| **Bus & Timers** | M-cycle ticking, DIV/TIMA/TMA/TAC, OAM DMA | Planned |
| **PPU** | Background, Window, Sprites, STAT/VBlank interrupts | Planned |
| **Cartridge / MBC** | ROM-only, MBC1, MBC3, MBC5, battery-backed SRAM | Planned |
| **APU** | Pulse 1 & 2, Wave, Noise channels | Planned |
| **Input & UI** | Joypad matrix, native window/audio frontend | Planned |

## License

Released under the [MIT License](LICENSE).
