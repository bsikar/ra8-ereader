# ra8-ereader

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-ereader/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-ereader/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8P1 (CM85+CM33)](https://img.shields.io/badge/RA8P1-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig product firmware, RA8P1 board BSP, first-party `fw_os` apps, and `ra8-emulator` virtual board plugin for the RA8P1 E-Reader and portable/desktop audiophile DAP. Built on reusable platform libraries from [ra8-firmware](https://github.com/bsikar/ra8-firmware) (`fw_os`, `fw_os_audio`, `fw_drv_*`) and emulated end-to-end via [ra8-emulator](https://github.com/bsikar/ra8-emulator).

## Architecture

<img src="docs/architecture.svg" alt="Dual-core RA8P1 architecture: Cortex-M85 running fw_os apps and hardware drivers, Cortex-M33 running the always-on fw_os_audio DSP daemon over lock-free IPC, and the emu/ virtual board plugin wired into ra8-emulator and ra8-ereader-mcp" width="100%">

| Path | Role |
| :--- | :--- |
| `src/main.zig` | Cortex-M85 (`cpu0`) entry point binding `fw_os`, board BSP, drivers, and apps |
| `src/cpu1_main.zig` | Cortex-M33 (`cpu1`) always-running `fw_os_audio` zero-heap DSP daemon |
| `src/board/` | RA8P1 BGA289 BSP (pinmux, clock tree, SDRAM/OSPI map, I2C/GPIO registries) |
| `src/apps/` | First-party `fw_os` apps: `launcher`, `reader`, `dap`, `camera`, `settings` |
| `emu/` | Custom `ereader` `BoardRegistry` plugin, virtual ICs, and `ra8-ereader-mcp` host server |
| `content/library/` | Bundled public-domain EPUB library (Git LFS) |

## Power & Audio

<img src="docs/power_tree.svg" alt="Power distribution tree: dual USB-C PD controllers, private I2C_PD_LOCAL 2S charger, fuel gauge, LTC2954 supervisor, isolated EPD and camera rails, and gated portable/desktop headphone amplifier rails" width="100%">

<img src="docs/audio_signal_path.svg" alt="Audio signal path: digital I2S source mux, CPU1 zero-heap DSP pipeline, ES9039Q2M DAC, dual portable/desktop analog stages, Omron break-before-make output relays, and TLV320ADC5120 capture path" width="100%">

Hardware and firmware interlocks (relay break-before-make, 3.5 mm SE HV lockout, USB-PD >= 20 W desktop gate, thermal tiers, 2S LiPo clamps, wet-port/wet-jack inhibits, camera reverse-order shutdown, EPD HV sequencing, and `LTC2954` `KILL#` latch) are specified in [`docs/safety_invariants.md`](docs/safety_invariants.md).

## Building

Requires **Zig 0.17.0**:

```sh
zig build test
zig build fmt-check
```

For local multi-repo development against sibling checkouts of `ra8-firmware`, `ra8-emulator`, `fw-rpc`, and `ra8-target-model`, pass Zig `--fork=<path>` overrides (or launch through `ra8-dev.sh`).

## License

MIT. See [`LICENSE`](LICENSE).
