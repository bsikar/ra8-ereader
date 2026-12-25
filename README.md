# ra8-ereader

Product firmware, RA8P1 board BSP, first-party `fw_os` apps, and custom `ra8-emulator` virtual board parts for the RA8P1 E-Reader and audiophile DAP.

## Repository Layout

- `src/board/` — RA8P1 BGA289 board BSP (pinmux, clock tree, SDRAM/OSPI memory map, I2C/GPIO registries).
- `src/apps/` — First-party `fw_os` applications:
  - `reader/` — E-Reader (EPUB/CBZ/CBR/Manga/Longstrip, library, annotations, offline translation overlay, sync).
  - `dap/` — Audiophile DAP UI (library, EQ, crossfeed, output/amp routing with PD & thermal lockouts).
  - `camera/` — Rear camera viewfinder, capture, flash/torch, and gallery.
  - `settings/` — System settings, power/thermal telemetry, Wi-Fi/BT, and OTA.
  - `launcher/` — Home launcher, quick-toggles shade, and `.fwapp` slot.
- `src/main.zig` — Cortex-M85 (`cpu0`) system entry point (`fw_os` + BSP + drivers + apps).
- `src/cpu1_main.zig` — Cortex-M33 (`cpu1`) always-running audiophile audio daemon (`fw_os_audio`).
- `emu/` — Custom `ereader` board plugin and virtual ICs for `ra8-emulator` (`zig build mcp`).
- `content/library/` — Bundled public-domain EPUB library (Git LFS).

## Building & Testing

```sh
zig build test
```

For local multi-repo development against sibling checkouts of `ra8-firmware`, `ra8-emulator`, `fw-rpc`, and `ra8-target-model`, pass Zig `0.17.0` `--fork=<path>` flags (or run via `ra8-dev.sh`).
