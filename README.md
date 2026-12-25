# ra8-ereader

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-ereader/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-ereader/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8P1 (CM85+CM33)](https://img.shields.io/badge/RA8P1-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig dual-core product firmware, RA8P1 board BSP, first-party `fw_os` apps, and virtual board plugin for the RA8P1 E-Reader and portable/desktop audiophile DAP ([bsikar/ra8-ereader](https://github.com/bsikar/ra8-ereader)). Built on all 12 reusable platform libraries from [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware), shared contracts from [bsikar/ra8-target-model](https://github.com/bsikar/ra8-target-model) and [bsikar/fw-rpc](https://github.com/bsikar/fw-rpc), emulated end-to-end via [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator) and [bsikar/zig-mcp](https://github.com/bsikar/zig-mcp), and verified with [bsikar/ra8-ci](https://github.com/bsikar/ra8-ci).

## Architecture

<img src="docs/architecture.svg" alt="Dual-core RA8P1 architecture: Cortex-M85 running fw_os apps and hardware drivers, Cortex-M33 running the always-on fw_os_audio DSP daemon over lock-free IPC, and the emu/ virtual board plugin wired into ra8-emulator and ra8-ereader-mcp" width="100%">

| Path | Role |
| :--- | :--- |
| `src/main.zig` | Cortex-M85 (`cpu0`, MRAM `0x0201_0000`) entry point wiring `board_init.initCpu0Board()`, all 12 reusable `fw_*` libs, and 5 first-party apps |
| `src/cpu1_main.zig` | Cortex-M33 (`cpu1`, MRAM `0x020C_0000`) always-running `fw_os_audio` zero-heap DSP daemon wired via `board_init.initCpu1Board()` |
| `src/board/` | RA8P1 BGA289 BSP (`pinmux`, `clocks`, `linker_scripts`, `hal_mmio`, `startup`, `power_modes`, `dma_channels`, `bsp_bindings`, `board_init`) |
| `src/apps/` | First-party `fw_os` apps: `launcher`, `reader`, `dap`, `camera`, `settings` |
| `emu/` | Custom `ereader` `BoardRegistry` plugin (15 virtual RIIC ICs, `1072x1448` EPD, `history_frames=240` rewind, `ra8-ereader-mcp` stdio & `--mcp-http`) |
| `verify.zon` | Dual-core RA8P1 EIL verification contract for `ra8_verify` / `ra8_eil` |
| `packages/` | 12 book, comic, reflow, library, and reader packages (`fw_book`, `fw_comic`, `fw_epub`, `fw_fmt`, `fw_jof`, `fw_library`, `fw_longstrip`, `fw_rabook_compile`, `fw_rabook_import`, `fw_reader`, `fw_reflow`, `fw_zoom`) |
| `tools/` | Verification gates (`check_driver_parity.py`, `check_ereader_hygiene.py`, `gen_release_sbom.py`, `verify_library_manifest.py`) and 8 companion book host tools (`cache_bench`, `cbz2jof`, `epub_compile`, `image_pyramid`, `mkbookimg`, `rabook_imagepack`, `rabook_viewer`, `reader_vmem`) |
| `content/library/` | Bundled 64 public-domain EPUB library (Git LFS) |

### Reusable Platform Libraries (`-Dfw-root=<ra8-firmware>`)

Resolved from [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware) domain folders (`libs/{core,os,drivers,boards,hal,codecs,net,security}/`):

- **OS & Services (`libs/os/`):** `fw_os`, `fw_os_audio`, `fw_os_security`, `fw_os_sync`, `fw_os_diagnostics`
- **Hardware Drivers (`libs/drivers/`):** `fw_drv_audio`, `fw_drv_display`, `fw_drv_power`, `fw_drv_camera`, `fw_drv_sensors`, `fw_drv_comms`, `fw_drv_rtc`
- **Generic Codecs & Core (`libs/codecs/`, `libs/core/`):** consumed by `packages/*` and `tools/*` book stack packages

## Power & Audio

<img src="docs/power_tree.svg" alt="Power distribution tree: dual USB-C PD controllers, private I2C_PD_LOCAL 2S charger, fuel gauge, LTC2954 supervisor, isolated EPD and camera rails, and gated portable/desktop headphone amplifier rails" width="100%">

<img src="docs/audio_signal_path.svg" alt="Audio signal path: digital I2S source mux, CPU1 zero-heap DSP pipeline, ES9039Q2M DAC, dual portable/desktop analog stages, Omron break-before-make output relays, and TLV320ADC5120 capture path" width="100%">

Hardware and firmware interlocks (relay break-before-make, 3.5 mm SE HV lockout, USB-PD >= 20 W desktop gate, thermal tiers, 2S LiPo clamps, wet-port/wet-jack inhibits, camera reverse-order shutdown, EPD HV sequencing, and `LTC2954` `KILL#` latch) are specified in [`docs/safety_invariants.md`](docs/safety_invariants.md); cold-boot sequencing, I2C isolation, and live emulator fault knobs are detailed in [`docs/bringup_and_debug.md`](docs/bringup_and_debug.md).

## Building & Verification

Requires **Zig 0.17.0**:

```sh
# Standalone host tests & formatting
zig build test
zig build fmt-check

# Full 12-library host tests & dual-core freestanding MRAM ELFs
zig build test -Dfw-root=../ra8-firmware
zig build freestanding -Dfw-root=../ra8-firmware

# Live dual-core virtual twin & MCP server (stdio / --mcp-http)
zig build test-emu -Dwith-emu=true --fork=../ra8-emulator
zig build mcp -Dwith-emu=true --fork=../ra8-emulator
zig build mcp-http -Dwith-emu=true --fork=../ra8-emulator

# Hardware parity, hygiene, deterministic SBOM, and EPUB library gates
python3 tools/check_driver_parity.py --root . --fw-root ../ra8-firmware
python3 tools/check_ereader_hygiene.py --root .
python3 tools/gen_release_sbom.py --root . --selftest
python3 tools/verify_library_manifest.py --root .
```

## License

MIT. See [`LICENSE`](LICENSE).
