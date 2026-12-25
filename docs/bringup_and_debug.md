# Bring-Up & Debug Runbook

Practical bring-up, hardware verification, emulator debugging, and crash-triage guide for the RA8P1 E-Reader and audiophile DAP (`bsikar/ra8-ereader`).

## 1. Dual-Core Cold-Boot Sequence (`src/board/board_init.zig`)

CPU0 (`Cortex-M85` @ 1 GHz, `src/main.zig`, MRAM `0x0201_0000`) executes `board_init.initCpu0Board()`, which orchestrates startup, warm/cold classification, the 10-step `bringup.zig` sequencer (with reverse rollback on any fault), and the 7-check non-destructive selftest before releasing CPU1 (`Cortex-M33` @ 250 MHz, `src/cpu1_main.zig`, MRAM `0x020C_0000`) via `CPU_CTRL` (`0x4000_F000`, `CPU1_INITVTOR` + `CPU1_WAITCR` + `CPU1_ACTCSR`).

### 10-Step `bringup.zig` Cold-Boot Order

| Step | Operation (`BringupOps`) | Hardware Target & Failure Action |
| ---: | :--- | :--- |
| 1 | `initClocks` | 24 MHz XTAL (`MOSCSF`), `PLL1` (`PLL1SF`), `32.768 kHz` RTC (`SOMCR.SODRV=0b10`), muted `XU_CLK_SEL` |
| 2 | `initSdram` | 64 MiB 16-bit `IS42S16320F-6BLI` (`0x6800_0000`) SDRAMC init + walk-1 / alias test |
| 3 | `initOspiNor` | 64 MiB `IS25LX512M-JHLE` on `OSPI0 CS1` (`0x9000_0000`), verify JEDEC `0x9D 0x5A 0x1A` + XIP |
| 4 | `holdPowerLatch` | Drive `LTC2954` `POWER_KILL_N` (`P207`) HIGH to latch `MAIN_PWR_EN` |
| 5 | `probeI2cAndIsolators` | Initialize `RIIC0/1/2` (`ICE=1`, `BBSY=0`); confirm `PCA9306` isolators (`U301`, `U304`, `U328`, `U404`, `U424`) |
| 6 | `probePdChargerProxy` | Probe `TPS25751S` (`0x20`/`0x21`) and verify `BQ25798` (`0x6B`) via `I2Cr`/`I2Cw` 4CC proxy |
| 7 | `checkFuelGaugePor` | Read `MAX17261` (`0x36`), handle POR recovery, enforce minimum `VBAT` boot floor |
| 8 | `checkThermalGate` | Sample `TMP1075` (`0x49`); refuse boot and release `KILL#` if above critical thermal limit |
| 9 | `initEpdHv` | Bring up `+5V0_PERIPH` -> `TPS651851` (`0x68`) HV sequence -> verify `EPD_PWRGOOD` (`P500`) |
| 10 | `releaseCpu1M33` | Program `CPU_CTRL` VTOR/ACTCSR to boot CPU1 `fw_os_audio` DSP daemon |

Any step failure runs reverse-order rollback hooks (`FaultReport.traceSlice()`), disables EPD HV and audio rails, and drops `POWER_KILL_N` on fatal thermal or battery faults.

### 7-Check Boot Selftest (`src/board/board_selftest.zig`)

| Check ID | Verification |
| :--- | :--- |
| `clocks_locked` | `MOSCSF`, `PLL1SF`, `SOSCCR == 0`, `SOMCR.SODRV == 0b10` |
| `sdram_ok` | `SDCCR` 16-bit enabled, `SDRFEN` running, non-destructive save/walk-1/restore |
| `ospi_nor_jedec_ok` | `OSPI0 CS1` JEDEC ID matches `0x9D 0x5A 0x1A` (`IS25LX512M`) |
| `power_kill_held` | `LTC2954` `POWER_KILL_N` (`P207`) output state HIGH |
| `i2c_buses_ok` | `RIIC0/1/2` enabled & bus-free (`ICE=1`, `BBSY=0`) + private PD bus contract |
| `dma_contract_ok` | Zero-conflict static `DMAC0` (8 ch) & `DTC0` (11 slots) + 199-port pinmux check |
| `crashlog_readable` | `NOINIT_CRASHLOG` (`0x220F_FF00`) readable + valid/empty CRC-32 record |

## 2. Memory Map, IPC & VBATT Persistence

### Key Address Spaces (`src/board/memory_map.zig`, `linker_contract.zig`)

| Region | Base Address | Size | Notes |
| :--- | :--- | ---: | :--- |
| `ITCM` (CPU0) | `0x0000_0000` | 64 KiB | Fast ISRs & hot routines |
| `MRAM_CPU0` | `0x0200_0000` | 768 KiB | Bootloader + CPU0 M85 app (`_start` @ `0x0201_0000`) |
| `MRAM_CPU1` | `0x020C_0000` | 256 KiB | CPU1 M33 `fw_os_audio` DSP firmware |
| `DTCM` (CPU0) | `0x2000_0000` | 64 KiB | Stack & latency-critical state |
| `SRAM_CPU0` | `0x2200_0000` | 1024 KiB - 256 B | Main SRAM + 64 KiB PMSAv8 non-cacheable M85<->M33 IPC mailbox |
| `NOINIT_CRASHLOG` | `0x220F_FF00` | 256 B | CRC-32 crash record preserved across warm/standby reset |
| `SRAM_CPU1` | `0x2219_0000` | 64 KiB | CPU1 M33 private scratch & audio DMA buffers |
| `SDRAM` (`U100`) | `0x6800_0000` | 64 MiB | Triple `1072x1448` EPD framebuffers, audio rings, `.fwapp` arenas |
| `OSPI0_CS1_NOR` (`U101`) | `0x9000_0000` | 64 MiB | State store, fonts/UI (8 MiB), NPU models (32 MiB), `.fwapp` bundles |

### `VBTBKR` Retention Map (`R_SYSTEM + 0xD00` / `0x4001_ED00`)

Always unlock with `PRCR = 0xA502` and `VBTBER.VBAE = 0x08` before accessing `VBTBKR`:

- **`VBTBKR[0..5]` (`+0x00..+0x17`):** `board_init.BootControlBlock` (`'RA8B'` + IEEE CRC-32). Tracks `consecutive_crash_boots`, `total_boots`, `last_boot_mode`, `safe_mode_latched`, and packed `DPSIFR[0..3]` wake flags.
- **`VBTBKR[6..7]` (`+0x18..+0x1F`):** Reserved guard gap (do not allocate).
- **`VBTBKR[8..23]` (`+0x20..+0x5F`):** `fw_drv_rtc.BackupSramStore` A/B dual-slot (`Slot A = 8..15`, `Slot B = 16..23`, magic `'RBK2'` + IEEE CRC-32) storing reading-streak epoch, timezone/DST profile, crystal trim, and oscillator-fault count.
- **`VBTBKR[24..31]` (`+0x60..+0x7F`):** Free.

**Crash-Loop Safe Mode:** When `RSTSR1` fault bits (`0x0002_0433`: WDT, bus, lockup, ECC) push `consecutive_crash_boots >= 3`, `initCpu0Board()` enters `BootMode.crash_loop_safe_mode` and skips non-essential bring-up via `SafeModeSkipMask` (EPD HV, CPU1 M33, selftest). Calling `markBootHealthy()` after shell initialization zeroes `consecutive_crash_boots` and updates the CRC-32.

## 3. Five-Bus I2C Topology & Isolation Checklist (`src/board/i2c.zig`)

| Bus | Controller / Pins | Devices (7-bit Addr) | Isolation / Proxy Notes |
| :--- | :--- | :--- | :--- |
| `I2C_PD_LOCAL` | `TPS25751` Port A `I2Cc` | `CAT24C512` (`0x50`), `BQ25798` (`0x6B`) | Private bus; MCU accesses `0x6B` ONLY via `0x20` `I2Cr`/`I2Cw` 4CC proxy |
| `I2C_PWR` | `RA8P1 IIC2_A` (`P709`/`P708`) | `TPS25751` A (`0x20`), B (`0x21`), `TPS61052` (`0x33`), `MAX17261` (`0x36`), `TMP1075` (`0x49`), `TPS651851` (`0x68`) | `U301 PCA9306` isolates `0x68` until `PERIPH_5V_EN` rises |
| `I2C_SENS` | `RA8P1 IIC0_A` (`P410`/`P409`) | `LIS2DTW12` (`0x18`), `TT21100` (`0x24`), `XU316` (`0x42`), `OPT4001` (`0x44`), `ES9039Q2M` (`0x48`), `TLV320ADC5120` (`0x4E`) | `U304 PCA9306` isolates `0x24` (`TP_PWR_EN`); `U404`/`U424` isolate audio ICs (`AUDIO_DIG_EN`/`AUDIO_AUX_EN`) |
| `IIC1_CAM` | `RA8P1 IIC1_A` (`P512`/`P511`) | `DW9807` VCM (`0x0C`), `IMX708` (`0x1A`) | `U328 PCA9306` (`VREF2=EN` tied to `CAM_3V3`); `OV5640` (`0x3C`) unpopulated |
| `I2C_PDB_LOCAL` | `TPS25751` Port B `I2Cc` | `CAT24C512` (`0x50`) | Private patch EEPROM for Port B |

## 4. First-Article Silicon & Sample-Receipt Bring-Up Gates (`src/board/tbds.zig`)

| Gate ID | Status | Bench Verification Action |
| :--- | :--- | :--- |
| `TBD-EPD-01` | Open (sample receipt) | Ring out 34p EPD / 10p TP / 6p FL FPC pinout and verify `ED060KHE` HV rail currents |
| `TBD-EPD-02` | Open (sample receipt) | Read panel barcode `VCOM` voltage (`0.50..3.50 V`) and load calibrated Carta 1300 `.wbf` LUT |
| `TBD-FL-01` | Open (sample receipt) | Curve-trace Cool (7-LED) and Warm (6-LED) strings at 1 mA compliance to lock `Vf`, `Rsense`, OVP |
| `TBD-TP-01` | Open (sample receipt) | Verify `TT21100` ACK at `0x24` and confirm internal vs external `VDD_TOUCH_1V8` |
| `TBD-BT-01` | Open (sample receipt) | Measure `FSC-BT1058` peak 3.3 V TX current, `AT+VER` codec keys, and I2S phase vs `XU316` |
| `TBD-CAM-01` | Open (sample receipt) | Verify `J304` FFC orientation for RPi Cam 3 (`IMX708` `0x1A`) and 24 MHz `XVCLK` PLL vs `VIN0` |
| `TBD-CLK-01` | Pending silicon | Tune `PLL1`/`PLL2` dividers and `PmnPFS.DSCR` drive strength for SDRAM/OSPI0 on first-article silicon |
| `DELTA-CAM-01` | Locked (Rev 1.1) | `IMX708` (`0x1A`) + `DW9807` (`0x0C`) + `TPS61052` (`0x33`) supersede `OV5640` (`0x3C`) + `LM3644` |
| `DELTA-PWR-01` | Locked (Rev 1.1) | `BQ25798` (`0x6B`) behind `TPS25751` (`0x20`) proxy; `J201` battery discharge capped `<= 3.0 A` |

## 5. Host, Freestanding & Virtual-Board Emulator Debugging

### Build & Test Commands

```sh
# 1. Standalone host unit tests (board BSP, apps, emu/ics, epd_panel)
zig build test

# 2. Full-stack host tests wired against all 12 ra8-firmware libs
zig build test -Dfw-root=/path/to/ra8-firmware

# 3. Build freestanding Cortex-M85 (CPU0) and Cortex-M33 (CPU1) MRAM ELFs
zig build freestanding -Dfw-root=/path/to/ra8-firmware

# 4. Run live dual-core emulator tests (boot, parity, rewind=240, --mcp-http)
zig build test-emu -Dwith-emu=true --fork /path/to/ra8-emulator

# 5. Launch MCP server for interactive register/EPD/fault inspection
zig build mcp -Dwith-emu=true --fork /path/to/ra8-emulator
zig build mcp-http -Dwith-emu=true --fork /path/to/ra8-emulator

# 6. Run repository parity, hygiene, SBOM, and EPUB library verification gates (plus --selftest)
python3 tools/check_driver_parity.py --root . --fw-root /path/to/ra8-firmware
python3 tools/check_ereader_hygiene.py --root .
python3 tools/gen_release_sbom.py --root . --selftest
python3 tools/verify_library_manifest.py --root .
```

### Live Virtual-Board Fault Injection (`emu/board.zig` `Mounted.control`)

Use `ra8-ereader-mcp` (stdio or Mode-3 `--mcp-http` with Bearer auth and SSE keepalive) alongside `history_frames = 240` time-travel rewind to reproduce hardware faults deterministically:

| Knob | Argument | Fault / Scenario Tested |
| :--- | :--- | :--- |
| `pd.contract` | `<mv>,<ma>` (`0,0` unplug) | Negotiate `>= 20 W` desktop gate (`15000,3000`) or inject sudden PD drop |
| `pd.wet` | `0` or `1` | Trigger `WET_PORT_FAULT_N` (`P006`) SBU liquid lockout |
| `thermal.temp_mc` / `thermal.stuck_low` | milli-Celsius (`i32`) / `0\|1` | Trip `TMP1075` foldback (`50000`), critical `KILL#` (`62000`), or stuck-low bus fault |
| `pmic.nack` / `als.crc_fault` | `0\|1` | Inject `TPS651851` (`0x68`) I2C NACK or `OPT4001` 4-bit CRC corruption |
| `battery.set` | `<soc>,<pack_mv>,<ma>` | Simulate low/critical battery hysteresis or high discharge current |
| `frontlight.set` | `<cool>,<warm>` | Drive dual `TPS61165` cool/warm frontlight brightness channels |
| `epd.fill` / `epd.refresh` | `<gray4>` / `<mode>` | Fill `1072x1448` Carta 1300 framebuffer and trigger virtual EPD refresh |
| `amp.moisture` | `<jack35_mv>,<jack44_mv>` | Inject wet headphone jack ADC (`1500` mV) -> `MoistureLockout` |
| `cam.af_target` | `0..1023` | Set `IMX708`/`DW9807` focus target for contrast-sweep AF testing |
| `als.lux` | `<lux>` | Drive `OPT4001` (`0x44`) ambient-light curve & `ALS_INT_N` (`P011`) |
| `accel.orientation` | `portrait\|landscape_cw\|...` | Rotate `LIS2DTW12` (`0x18`) orientation state |
| `accel.drop` | `freefall\|impact\|clear` | Inject accelerometer freefall/impact interrupt |
| `cover.set` | `open\|closed` | Toggle `DRV5032` Hall cover (`COVER_INT_N` `P412` / `IRQ20-DS`) |
| `xu316.stream` | `<format>,<rate>` | Switch `XU316` (`0x42`) PCM / DoP / `dsd_native,dsd512` stream state |
| `xu316.volume` | `<half_db>,<muted>` | Sync UAC2 host volume & mute to `ES9039Q2M` |
| `power.button_ms` / `power.cycle` | `<duration_ms>` / *(empty)* | Test wake press, graceful shutdown / timeout kill, or cold power-cycle |
| `sd.present` / `wifi.fault` | `0\|1` / `timeout\|drop\|clear` | Test microSD hot-remove and `ESP32-C6` reconnect/captive-portal backoff |
| `faults.clear` | *(empty)* | Reset latched emulator fault counters between test phases |

## 6. Crash Triage & Diagnostics Export

1. **HardFault / Watchdog Capture:** On any CPU0/CPU1 exception, `startup.zig` writes a CRC-32 `CrashRecord` (`PC`, `LR`, `CFSR`, `HFSR`, `BFAR`, `MMFAR`) into `NOINIT_CRASHLOG` (`0x220F_FF00`) before reset.
2. **Flight Recorder (`fw_os_diagnostics.flight_recorder`):** Binary `'FLR1'` circular ring logs boot stages, EPD refreshes, audio relay transitions, thermal tiers, and TLS pin rejections without heap allocation.
3. **Scrubbed Support Bundle (`fw_os_diagnostics.support_bundle`):** Export RFC 8259 JSON diagnostics from Settings or the debug console; all Bearer tokens, PATs, Wi-Fi PSKs, email addresses, and local paths are scrubbed automatically before output.