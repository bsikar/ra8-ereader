# Safety Invariants

Hardware and firmware safety locks enforced across the RA8P1 E-Reader and audiophile DAP (`src/board/`, all 12 reusable `fw_*` platform libraries, and the `emu/` virtual board). Every safety-critical power rail, relay, isolator, and cryptographic gate defaults to a hardware-safe or fail-closed state across MCU reset, brownout, or software fault.

## 1. Relay Hot-Switch & Break-Before-Make Anti-Pop

- **Hardware:** Omron `K404`/`K405` output selector (`AUDIO_OUT_SEL`, `PC15`: LOW = 3.5 mm SE `J401` via 100k pull-down `R554`; HIGH = 4.4 mm balanced `J402`) and anti-pop mute relay (`AUDIO_MUTE_RELAY_N`, `P600`).
- **Invariants (`fw_drv_audio.amp_relays`, `emu/ics/amp_relay.zig`):**
  1. Boots into safe-off muted state (`AUDIO_MUTE_RELAY_N = LOW`, `AUDIO_DESK_EN = LOW`, `AUDIO_AUX_EN = LOW`).
  2. Every relay or rail transition engages mute first and waits the configured settle window before switching.
  3. Break-before-make: desktop HV rails (`AUDIO_DESK_EN = LOW`) disable and discharge before any `K404`/`K405` toggle or output-mode change.
  4. Immediate safe-off and latched fault on `AUDIO_FAULT_N` (`P008` / `IRQ12-DS` DC-offset or OCP), thermal trip, `AUDIO_AUX_PG` (`PC14`) timeout, moisture trip, or jack hot-unplug.

## 2. 3.5 mm Single-Ended High-Voltage Lockout

- **Hardware:** `AUDIO_DESK_EN` (`P809`) is hardware-AND-gated with `AUDIO_OUT_SEL = HIGH` (4.4 mm balanced), `AUDIO_FAULT_N`, `AUDIO_THERM_ALERT_N`, and `MAIN_PWR_EN`.
- **Firmware:** Refuses both `+/-8.5 V` (`desktop_8v5`) and `+/-12.0 V` (`desktop_12v0`) whenever the target jack is `se_3_5mm` (`Error.HighVoltageLockoutOnSe`) or whenever a 3.5 mm plug is physically inserted (`HP_JACK_DET_35_N` `P009` / `IRQ13-DS`, `Error.SeEarbudPresentLockout`). Only the quiet `+/-5.0 V` portable stage (`2x OPA1622`) may drive `J401`.

## 3. USB-PD >= 20 W Desktop Amplifier Gate & Brownout FSM

- **Hardware:** Dual USB-C PD controllers (`2x TI TPS25751SRSMR` on `I2C_PWR`: Port A `0x20`, Port B `0x21`; `PD_PWR_GOOD` `P411` / `PD_B_PWR_GOOD` `PC05`).
- **Firmware (`fw_drv_power.{tps25751s,brownout_thermal_fsm}`):** `desktop_amp_capable` requires an active sink PD contract with negotiated power `>= 20_000 mW` (`desktop_amp_min_power_mw`) and zero PD faults (no OCP, OVP, or wet-port fault).
- **Enforcement:** `+/-12.0 V` high-Z desktop mode (`AUDIO_HP_RAIL_SEL` `P812 = HIGH`) is denied without `desktop_amp_capable` (`Error.PdRequiredForDesktop12v`). Contract drop or VBUS brownout invokes the dwell-gated `brownout_thermal_fsm`, immediately folding desktop rails back through the mute-first break-before-make sequence and shedding load before `VSYS` sags below `6.0 V`.

## 4. Tiered Thermal Policy, Hardware Alert & Predictive Telemetry

- **Hardware:** `TI TMP1075DGKR` (`0x49` on `I2C_PWR`) centered in the `8x BUF634A` + `LT8582` hot zone. Open-drain `AUDIO_THERM_ALERT_N` (`P108` / `IRQ24`) notifies the MCU and hardware-locks `AUDIO_DESK_ACTIVE` off.
- **Firmware Tiers (`fw_drv_power.tmp1075`, `fw_os_diagnostics.thermal_telemetry`):**

| Tier | Enter | Exit (Hysteresis) | Action |
| :--- | ---: | ---: | :--- |
| `.normal` | `< 45 C` | -- | Full operation |
| `.warm_throttle` | `>= 45 C` | `< 42 C` | Reduce charge current and display refresh duty; enforce fanless skin-temp budget |
| `.hot_disable_desktop_amp` | `>= 50 C` | `< 47 C` | Immediate desktop HV foldback (`LT8582` off, mute-first) |
| `.critical_shutdown` | `>= 60 C` | `< 55 C` (latched) | Safe-off all power consumers and assert `LTC2954` `KILL#` |

- `fw_os_diagnostics.thermal_telemetry` supplements hard trip thresholds with fixed-point OLS slope prediction (`ZoneTrendRing`) and multi-rail droop histograms (`RailDroopHistogram`).

## 5. 2S LiPo Charger, Pack Clamps, SoC Aging & Shipping Mode

- **Bus Isolation:** `TI BQ25798RQMR` (`0x6B`) sits exclusively on private `I2C_PD_LOCAL` (`TPS25751` Port A `I2Cc` + `CAT24C512` `0x50`) with zero direct RA8P1 wiring, eliminating multi-master collisions and preserving dead-battery boot. Firmware accesses `BQ25798` solely through `TPS25751` `I2Ct` (`0x20`) `I2Cr`/`I2Cw` 4CC proxy commands.
- **Pack & Firmware Clamps (`fw_drv_power.{bq25798,max17261,soc_aging_model}`):**
  - 2S1P 3500 mAh pack (`7.4 V` nominal): `VSYS_MIN` clamped to `6000..8000 mV` (`VSYS` operating range `6.0..8.8 V`; never connect 5.5 V-max ICs such as `FSC-BT1058` directly to `VSYS`).
  - Charge voltage clamped to `6000..8400 mV` (`8200 mV` longevity target); charge current `50..2000 mA`; input current `100..3300 mA`; input voltage `3600..22000 mV`; termination current `40..1000 mA`.
  - Continuous pack discharge capped `<= 3.0 A` (`J201` JST-XH contact rating); `104JT-025` NTC enforces `0..45 C` charge and `-20..60 C` discharge with hardware open/short inhibit.
  - Primary/secondary hardware protectors: `S-8252AAG` (OV `4.30 V`, UV `2.80 V`, OCD ~`5.2..6.8 A`, SCD `280 us`) + `BQ29209` (`4.30 V` secondary OV + `15 mA` passive balancing).
  - Fuel gauge (`MAX17261` @ `0x36` on `I2C_PWR`, `10 mOhm` sense): enforces 15% low-battery / 8% critical-battery hysteresis, POR recovery, and independent relaxed-OCV SoC drift / EFC / DC-IR tracking (`'SAGM'` CRC-32 NVM snapshots).
- **Two-Step Shipping Mode (`fw_drv_power.shipping_mode`):** Entry requires zero VBUS, safe storage SoC/voltage/temperature window, flushed filesystem/fuel-gauge state, all high-power rails off, and a 2-step confirmation token before setting `BQ25798` `REG11_Charger_Control_2` (`SDRV_CTRL = 0b10`) and asserting `LTC2954` `KILL#`.

## 6. Wet-Port & Wet-Jack Moisture Lockout

- **USB-C Ports:** Both `TPS25751SRSMR` controllers run SBU liquid detection from their mandatory `CAT24C512` (`0x50`) patch EEPROMs. Detection asserts active-low `WET_PORT_FAULT_N` (`P006` / `IRQ11-DS`) or `WET_PORT_B_FAULT_N` (`PC12` / `IRQ2`), inhibiting VBUS charging, OTG sourcing (`USB_OTG_A_EN` / `USB_OTG_B_EN`), and `desktop_amp_capable`.
- **Headphone Jacks:** Passive moisture ADC sense on `JACK35_MOIST_ADC` (`P003` / `AN003`) and `JACK44_MOIST_ADC` (`P007` / `AN007`) via `10k / 100n` clamped networks (`~3.3 V` dry empty, `0.5..2.8 V` wet, `~0 V` dry plug). Readings in the wet window assert `Error.MoistureLockout`, muting and refusing audio rail bring-up.

## 7. Camera Power-Up & Reverse-Order Shutdown

- **Hardware:** Rev 1.1 `RPi Cam 3` (`SC1223`: `Sony IMX708` @ `0x1A` + `DW9807` VCM @ `0x0C`) on dedicated `IIC1_CAM` behind `U328 PCA9306DCUR` (`VREF2 = EN` tied to `CAM_3V3` -> zero back-power when unpowered). `CAM_PWR_EN` (`P415`) gates both `CAM_3V3` (`TPS7A2033` off `+5V0_PERIPH`) and `+1V8_MIPI_HOST` (`LT3042` off `+3V3_MCU` -> RA8P1 `VCC18_MIPI`), plus hardware `PWUP = CAM_PWR_REQ AND MCU_RESET_N`. Flash/torch driver `TPS61052DRCT` (`0x33` on `I2C_PWR`) defaults to shutdown at POR (`FLASH_SYNC` and `ENVM` 100k pulled down).
- **Sequencing (`fw_drv_camera.{imx708,dw9807,af_controller,fault_recovery}`):**
  - **Power-up:** Enable `CAM_PWR_EN` -> hold `PWUP` low `>= 100 ms` -> release `PWUP` high and wait `>= 50 ms` before first SCCB transaction -> verify chip ID `0x0708` -> clamp `DW9807` DAC strictly to `0..1023`.
  - **Reverse-order shutdown:** Stop CSI-2 streaming and disable `TPS61052` flash/torch -> park and power down `DW9807` VCM -> deassert `PWUP` -> disable `CAM_PWR_EN` (opens `U328` isolator so `IIC1_CAM` never back-powers sensor).

## 8. EPD HV-Ready Guard & Rail Sequencing

- **Hardware:** `ED060KHE` Carta 1300 (`1072x1448`, 16-gray) panel powered by `TI TPS651851RSLR` (`0x68` on `I2C_PWR`, isolated via `U301 PCA9306DCUR` gated by `PERIPH_5V_EN` so SDA/SCL never ESD-clamp before `+5V0_PERIPH` rises).
- **Invariants (`fw_drv_display.tps651851`):**
  - **Power-up:** `V3P3 -> VNEG (-15 V) -> VEE (-20 V) -> VPOS (+15 V) -> VDDH (+22 V) -> VCOM`.
  - **Power-down (exact reverse):** `VCOM -> VDDH -> VPOS -> VEE -> VNEG -> V3P3`.
  - `EPD_PWRGOOD` (`P500`) and PMIC `PG` status must assert before any parallel GLCDC/Port-9 waveform drive; any PG timeout or thermal/rail fault aborts immediately with automatic emergency discharge.
  - 9-bit `VCOM` DAC (`0..-5.11 V`, `10 mV/LSB`) enforces the per-panel barcode calibration window (`0.50..3.50 V` default bounds).

## 9. `LTC2954` Pushbutton Supervisor, 25-Rail Sleep Audit & `KILL#` Latch

- **Hardware:** Always-on `ADI LTC2954ITS8-1` (`+3V3_AON` / `VSYS`) controls `MAIN_PWR_EN`, reading `POWER_BUTTON_N` (`P303` / `IRQ29-DS` deep-standby wake) and receiving open-drain `POWER_KILL_N` (`P207`).
- **Invariants (`fw_drv_power.{ltc2954,sleep_wake}`, `src/board/power_modes.zig`):**
  - Firmware holds `POWER_KILL_N = HIGH` during normal run to keep `MAIN_PWR_EN` latched.
  - Long-press triggers graceful shutdown (`shutdown_requested`); exceeding `shutdown_timeout_ms` forces `POWER_KILL_N = LOW` (`shutdown_timeout_kill`).
  - Critical thermal or pack faults invoke `triggerCriticalShutdown()`, immediately dropping `MAIN_PWR_EN`, which hardware-gates `+3V3_SYS`, `+1V8_SYS`, `AUDIO_AUX_EN`, and `AUDIO_DESK_EN` off.
  - Before entering Software Standby or Deep Software Standby, `fw_drv_power.sleep_wake` audits all 25 rails against sleep-leakage allowances and enforces wake-storm suppression across IRQ wake sources (`DPSIER0..5`, `DPSBYCR.IOKEEP`).

## 10. Sensors, Hall Cover & `XU316` UAC2 Clock/Ownership Interlocks

- **Ambient Light (`OPT4001DTSR`, `I2C_SENS` `0x44`, `ALS_INT_N` `P011`):** `fw_drv_sensors.als` validates the TI 4-bit measurement CRC on every sample and rejects corrupted frames before adjusting `2x TPS61165` frontlight brightness.
- **Accelerometer (`LIS2DTW12TR`, `I2C_SENS` `0x18`):** `fw_drv_sensors.accel` verifies `WHO_AM_I = 0x44`, uses 6-byte `IF_ADD_INC` atomic bursts across `2g/4g/8g/16g`, and debounces orientation/freefall/impact events.
- **Magnetic Cover (`DRV5032` Hall sensor, `COVER_INT_N` `P412` / `IRQ20-DS`):** `fw_drv_sensors.hall_cover` debounces cover open/close transitions and routes deep-standby wake safely without enabling HV display rails on transient magnetic glitches.
- **Capacitive Touch (`TT21100`, `I2C_SENS` `0x24`):** Isolated behind `U304 PCA9306DCUR` gated by `TP_PWR_EN` (`P502`) so I2C stays unpowered in Deep Standby with zero back-power into `VDD_TOUCH_1V8`.
- **USB-DAC Bridge & Audio I2C Isolation (`XMOS XU316`, `I2C_SENS` `0x42`, `XU_INT_N` `P012`):** `U404`/`U424 PCA9306DCUR` isolate `XU316`, `ES9039Q2M` (`0x48`), and `TLV320ADC5120` (`0x4E`) whenever `AUDIO_DIG_EN` (`P712`) or `AUDIO_AUX_EN` (`P107`) is off. `fw_drv_audio.{xu316_usb,usb_uac2}` gates power/reset (`XU_CORE_EN` `PB00`, `XU_RESET_N` `P710`, `USB_HUB_RESET_N` `PD07`), enforces an exclusive USB-DAC ownership lock preventing concurrent DAP/BT contention, clamps 16.16 async feedback within UAC2 ppm limits, and permits `XU_CLK_SEL` (`P711`: `45.1584` vs `49.152 MHz`) toggles only while the audio path is muted.

## 11. VBATT Backup Partitioning, Crash-Loop Safe Mode & Security Boundaries

- **Strict Non-Overlapping `VBTBKR` Layout (`R_SYSTEM + 0xD00`, `0x4001_ED00`, 32 x `u32` words, gated by `PRCR = 0xA502` and `VBTBER.VBAE = 0x08`):**

| Words (`u32`) | Byte Offset | Owner | Contents & Protection |
| :--- | :--- | :--- | :--- |
| `VBTBKR[0..5]` | `+0x00..+0x17` (24 B) | `src/board/board_init.zig` | `BootControlBlock` (magic `'RA8B'`, `consecutive_crash_boots`, `total_boots`, `last_boot_mode`, `safe_mode_latched`, `last_wake_flags`, IEEE CRC-32) |
| `VBTBKR[6..7]` | `+0x18..+0x1F` (8 B) | Reserved guard gap | Unallocated boundary separating BSP boot state from RTC backup slots |
| `VBTBKR[8..15]` | `+0x20..+0x3F` (32 B) | `fw_drv_rtc.backup_health` | `BackupSramStore` Slot A (`'RBK2'`, streak epoch, DST profile, trim, osc-fault count, IEEE CRC-32) |
| `VBTBKR[16..23]` | `+0x40..+0x5F` (32 B) | `fw_drv_rtc.backup_health` | `BackupSramStore` Slot B (`'RBK2'` dual-slot mirror for torn-write recovery) |
| `VBTBKR[24..31]` | `+0x60..+0x7F` (32 B) | Free | Available for future always-on OS state |

- **Crash-Loop Safe Mode & RTC Guards:** `NOINIT_CRASHLOG` (`0x220F_FF00`, 256 B) preserves CRC-32 fault records across warm/standby resets. If `consecutive_crash_boots >= 3` (or `fw_os_diagnostics.boot_metrics` `'BMR1'` trips abnormal-reset streak), `board_init.initCpu0Board()` enters `crash_loop_safe_mode` and applies `SafeModeSkipMask` (bypassing EPD HV, CPU1 release, or non-essential selftest) until a healthy boot clears the counter. `fw_drv_rtc.{sntp_slew,backup_health}` enforces live `R64CNT` oscillator-stop detection, cold-boot `InvalidFormat` handling, and strictly monotonic `RADJ` drift-trim slewing.
- **Cryptographic, Sync & Storage Fail-Closed Locks (`fw_os_security`, `fw_os_sync`, `fw_drv_comms`, `fw_os_diagnostics`):**
  - TrustZone `KeyStore` keys are non-exportable (`nsc_callable`); factory provisioning locks `unprovisioned -> provisioned -> production_locked`.
  - `OtaStreamVerifier` rejects `BoardIdMismatch`, `VersionDowngrade`, `EpochRollback`, and single-bit stream tamper without advancing `EpochStore`.
  - `TlsPinTable` (`OPDS`/`KOSync`/`OTA`) fails closed on unset clock (`0`), expired pins, or rogue SPKI digests; `Esp32C6.openPinnedTlsSocket` immediately closes and faults on mismatch.
  - `'FBK1'` backup bundles refuse embedded secrets (`Error.SecretDataForbidden`); `'RA8B'` `sealed_backup` wraps bundles with XChaCha20-Poly1305 AEAD and zeroes output on tamper.
  - `fw_drv_comms.fat32_atomic` stages writes to temporary files, executes hardware sync barriers + CRC-32 read-back verification before atomic rename commit, and rolls back cleanly on fault.
  - `fw_os_diagnostics.support_bundle` scrubs credentials, tokens, emails, and host paths before emitting RFC 8259 JSON snapshots.