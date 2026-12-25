# `bsikar/ra8-ereader` Custom Emulator Parts (`emu/`)

Custom virtual board plugin (`ereader`, aliases `ereader-rev1`, `ra8-ereader`)
for `bsikar/ra8-emulator` built against `ra8.board.CustomPart` and
`ra8.board.BoardRegistry`.

## Architecture

- `emu/board.zig`: Custom `ereader` board (`base_mcu = "ra8p1"`), wiring the
  Rev 1.1 GPIO pinmap, 12 MCU-visible I2C virtual ICs on RIIC, `FSC-BT1058` on
  `SCI5`, `1072x1448` 16-gray Carta 1300 EPD panel, dual cool/warm frontlight,
  `TT21100` multi-touch input hook, structured telemetry, safety-fault
  reporting, and live `control` knobs.
- `emu/epd_panel.zig`: Packed 4-bit grayscale `1072x1448` (`ED060KHE`) virtual
  EPD framebuffer, waveform refresh counters, dirty-rect tracking, HV readiness
  enforcement, and dual `TPS61165` cool/warm frontlight state + CCT model.
- `emu/ics/`: Standalone virtual IC models:
  - `tps651851.zig` (`0x68`): EPD HV PMIC rail sequencing, 9-bit VCOM DAC, temp.
  - `es9039q2m.zig` (`0x48`): Stereo DAC sample rate, filter, volume, mute.
  - `tlv320adc5120.zig` (`0x4E`): 2-ch audio capture ADC + CTIA headset IRQ.
  - `bq25798.zig` (`0x6B`): 2S buck-boost NVDC charger on private `I2C_PD_LOCAL`.
  - `max17261.zig` (`0x36`): 2S ModelGauge m5 fuel gauge SoC/V/I + J201 3A cap.
  - `tps25751s.zig` (`0x20`/`0x21`): Dual USB-C PD + wet-port controllers with
    `I2Cr`/`I2Cw` 4CC proxy to `BQ25798`.
  - `tmp1075.zig` (`0x49`): Audio hot-zone thermal knob + `AUDIO_THERM_ALERT_N`.
  - `fsc_bt1058.zig` (`SCI5`): Bluetooth audio sink UART AT stub + 100 ms
    `BT_SYS_CTRL` power sequencing check.
  - `amp_relay.zig`: Omron `K404`/`K405` + Portable/Desktop amp safety monitor
    catching `RELAY_HOT_SWITCH`, `HV_ON_SE_VIOLATION`, `RAIL_HOT_SWITCH`,
    `THERMAL_LOCKOUT_VIOLATION`, `AUDIO_FAULT_LOCKOUT`, `WET_JACK_ENERGIZE`,
    and `BATT_OVERCURRENT_CAP`.
  - `camera.zig`: `OV5640` (`0x3C`) stub + Rev 1.1 `IMX708` (`0x1A`), `DW9807`
    (`0x0C`), and `TPS61052` (`0x33`) stubs.
  - `tt21100.zig` (`0x24`): 10-point capacitive multi-touch controller.
- `emu/mcp_main.zig`: Ergonomic entrypoint (`zig build mcp` /
  `zig build mcp-http`) registering `ereader` in `ra8.board.BoardRegistry` and
  forwarding straight to `ra8.mcp.runWithRegistry` /
  `ra8.serve.serveWithRegistry`.

## Live Control Knobs (`Mounted.control`)

| Command | Argument | Example |
|---|---|---|
| `pd.contract` | `<mv>,<ma>` (`0,0` disconnects) | `15000,3000` |
| `pd.wet` | `0` or `1` | `1` |
| `thermal.temp_mc` | milli-Celsius (`i32`) | `82000` |
| `battery.set` | `<soc_pct>,<pack_mv>,<current_ma>` | `80,7850,-400` |
| `frontlight.set` | `<cool_permille>,<warm_permille>` | `700,300` |
| `epd.fill` | `<gray 0..15>` | `6` |
| `epd.refresh` | `a2\|du\|gc4\|gc16\|glr16\|eclipse` | `gc16` |
| `amp.moisture` | `<jack35_mv>,<jack44_mv>` | `3300,1500` |
| `faults.clear` | *(empty)* | `""` |
