# `bsikar/ra8-ereader` Custom Emulator Parts (`emu/`)

Custom virtual board plugin (`ereader`, aliases `ereader-rev1`, `ra8-ereader`)
for `bsikar/ra8-emulator` built against `ra8.board.CustomPart` and
`ra8.board.BoardRegistry`.

## Architecture

- `emu/board.zig`: Custom `ereader` board (`base_mcu = "ra8p1"`), wiring the
  Rev 1.1 GPIO pinmap, 15 MCU-visible I2C virtual ICs on RIIC, `FSC-BT1058` on
  `SCI5`, `1072x1448` 16-gray Carta 1300 EPD panel, dual `TPS61165` frontlight,
  `TT21100` multi-touch, `OPT4001` ALS, `LIS2DTW12` accelerometer, `DRV5032`
  Hall cover (`COVER_INT_N`), `XU316` UAC2 bridge, `PCA9306` camera isolator,
  `ESP32-C6` Wi-Fi bridge, `LTC2954` pushbutton controller, virtual microSD,
  structured telemetry, safety-fault reporting, and live `control` knobs.
- `emu/epd_panel.zig`: Packed 4-bit grayscale `1072x1448` (`ED060KHE`) virtual
  EPD framebuffer, waveform refresh counters, dirty-rect tracking, HV readiness
  enforcement, and frontlight brightness/CCT state.
- `emu/ics/`: Standalone virtual IC models (`tps651851`, `tps61165`, `pca9306`,
  `es9039q2m`, `tlv320adc5120`, `bq25798`, `max17261`, `tps25751s`, `tmp1075`,
  `fsc_bt1058`, `amp_relay`, `camera` [`OV5640` + Rev 1.1 `IMX708`/`DW9807`/
  `TPS61052`], `tt21100`, `opt4001`, `lis2dtw12`, `xu316`, `esp32_c6`,
  `ltc2954`, `sdcard`).
- `emu/driver_parity_test.zig` & `emu/fw_cross_driver_test.zig`: Live `ra8p1`
  RIIC/GPIO parity suites proving `OPT4001`, `LIS2DTW12`, `DRV5032` Hall cover,
  and `XU316` work byte-identically with `fw_drv_sensors` and `fw_drv_audio`.
- `emu/scenarios.zig`: End-to-end Rev 1.1 safety-invariant & recovery test
  suite running through `ra8.session.openWithRegistry`.
- `emu/e2e_boot_test.zig`: Live dual-core boot test loading real compiled
  `zig-out/bin/ra8_ereader_cpu0_m85.elf` (Cortex-M85) and
  `zig-out/bin/ra8_ereader_cpu1_m33.elf` (Cortex-M33), executing real
  instructions on both cores, verifying `1072x1448` EPD framebuffer, telemetry,
  `faultReport`, and `mcp_main.zig` compatibility with `RA8EMU-1508`
  (`runWithRegistry`) and `RA8EMU-1509` (`serveWithRegistry`).
- `emu/rewind_e2e_test.zig`: Live `history_frames = 240` capture, rewind, and
  restore E2E test against `ra8-emulator` PR `#2359` (`CustomPart` SDK v2),
  plus `verify.zon` contract alignment checks.
- `emu/mcp_http_e2e_test.zig`: Live Mode-3 `--mcp-http` E2E test against
  `ra8-emulator` PR `#2358` verifying RFC 9728 well-known metadata, Bearer 401,
  `initialize`, `tools/list`, Cloudflare SSE `: keepalive`, and `DELETE /mcp`.
- `emu/fault_soak_test.zig`: Automated dual-core virtual-twin fault-injection &
  soak suite exercising `TPS651851` NACK recovery, `TMP1075` stuck-low thermal
  foldback/recovery, `OPT4001` CRC fault + dark-pocket Hall wake veto,
  `LIS2DTW12` freefall -> impact, `BQ25798` `I2C_PD_LOCAL` brownout warning,
  `XU316` host-mute + live rate switch, and `history_frames = 240` rewind
  determinism.
- `emu/mcp_main.zig`: Entrypoint (`zig build mcp` / `zig build mcp-http`)
  registering `ereader` in `ra8.board.BoardRegistry`.

## Running Live Dual-Core Boot & Integration Tests

```sh
zig build freestanding -Dfw-root=/path/to/ra8-firmware
zig build test-emu -Dwith-emu=true --fork /path/to/ra8-emulator
zig build mcp -Dwith-emu=true --fork /path/to/ra8-emulator -- --probe
```

## Live Control Knobs (`Mounted.control`)

| Command | Argument | Example |
|---|---|---|
| `pd.contract` | `<mv>,<ma>` (`0,0` disconnects) | `15000,3000` |
| `pd.wet` | `0` or `1` | `1` |
| `thermal.temp_mc` | milli-Celsius (`i32`) | `82000` |
| `thermal.stuck_low` | `0` or `1` | `1` |
| `pmic.nack` | `0` or `1` | `1` |
| `als.crc_fault` | `0` or `1` | `1` |
| `battery.set` | `<soc_pct>,<pack_mv>,<current_ma>` | `80,7850,-400` |
| `frontlight.set` | `<cool>,<warm>[,<freq_hz>]` | `600,400,25000` |
| `epd.fill` | `<gray 0..15>` | `6` |
| `epd.refresh` | `a2\|du\|gc4\|gc16\|glr16\|eclipse` | `gc16` |
| `amp.moisture` | `<jack35_mv>,<jack44_mv>` | `3300,1500` |
| `cam.af_target` | `<vcm_code 0..1023>` | `640` |
| `power.button_ms` | `<duration_ms>` | `2000` |
| `power.cycle` | *(empty)* | `""` |
| `sd.present` | `0` or `1` | `0` |
| `wifi.fault` | `timeout\|drop\|clear` | `drop` |
| `als.lux` | ambient illuminance (`u32` lux) | `140` |
| `accel.orientation` | `portrait\|landscape_cw\|portrait_inv\|landscape_ccw\|flat` | `landscape_cw` |
| `accel.drop` | `freefall\|impact\|clear` | `freefall` |
| `cover.set` | `open\|closed\|0\|1` | `closed` |
| `xu316.stream` | `<format>,<rate>` | `dsd_native,dsd512` |
| `xu316.volume` | `<half_db>,<muted 0\|1>` | `24,0` |
| `faults.clear` | *(empty)* | `""` |
