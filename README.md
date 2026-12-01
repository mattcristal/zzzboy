<p align="center">
  <img src="assets/logo.svg" alt="zzzboy — Pure Zig Game Boy Emulator" width="760" />
</p>

<p align="center">
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/zig-0.17.1-F7A41D?style=flat-square&logo=zig&logoColor=141418&labelColor=1E1E26" alt="Zig 0.17.1" /></a>
  <a href="https://github.com/mattcristal/zzzboy/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/mattcristal/zzzboy/ci.yml?branch=main&style=flat-square&label=ci&labelColor=1E1E26" alt="CI" /></a>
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
# Build the core library (gb_core) and headless CLI runner (gb_cli)
zig build

# Run unit tests and the headless CLI smoke test
zig build test

# Run a ROM with the headless CLI test runner (gb_cli)
zig build run -- path/to/rom.gb

# View all gb_cli options (--max-cycles, --entry, --ref-image, --dump-fb, --expect-serial, --expect-breakpoint, --stop-on-halt, --quiet)
zig build run -- --help
```

## Emulation Status

| Subsystem | Scope | Status |
| :--- | :--- | :---: |
| **Headless CLI (`gb_cli`)** | T-cycle budget stepping, serial & `ld b, b` breakpoint assertions, PPM dump, PPM/PGM/PNG reference image comparison | Done |
| **CPU (SM83)** | Registers, flags, DMG post-boot state, minimal bring-up opcodes; full instruction set, CB-prefixed ops, interrupts, HALT/STOP | In Progress |
| **Bus & Timers** | Flat 64 KiB bus, M-cycle ticking, serial (`SB`/`SC`) capture; DIV/TIMA/TMA/TAC timers, OAM DMA | In Progress |
| **PPU** | Background, Window, Sprites, STAT/VBlank interrupts | Planned |
| **Cartridge / MBC** | ROM-only, MBC1, MBC3, MBC5, battery-backed SRAM | Planned |
| **APU** | Pulse 1 & 2, Wave, Noise channels | Planned |
| **Input & UI** | Joypad matrix, native window/audio frontend | Planned |

## License

Released under the [MIT License](LICENSE).
