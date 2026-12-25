# Safety Invariants

Hardware and firmware safety locks enforced across the RA8P1 E-Reader and audiophile DAP (`src/board/`, `fw_drv_power`, `fw_drv_audio`, `fw_drv_display`, `fw_drv_camera`, and `emu/`). Every safety-critical rail has a hardware gate or passive pull-down so MCU reset or software faults fail safe.

## 1. Relay Hot-Switch & Break-Before-Make Anti-Pop

- **Hardware:** Omron `K404`/`K405` output selector (`AUDIO_OUT_SEL`: LOW = 3.5 mm SE `J401` via 100k pull-down `R554`; HIGH = 4.4 mm balanced `J402`) and anti-pop mute relay (`AUDIO_MUTE_RELAY_N`, `P600`).
- **Invariants (`amp_relays.zig`):**
  1. Boots into safe-off muted state (`AUDIO_MUTE_RELAY_N = LOW`, `AUDIO_DESK_EN = LOW`, `AUDIO_AUX_EN = LOW`).
  2. Every relay or rail transition engages mute first and observes the configured settle window before switching.
  3. Break-before-make: desktop HV rails (`AUDIO_DESK_EN = LOW`) disable and discharge before any `K404`/`K405` toggle or mode transition.
  4. Immediate safe-off and latched fault on `AUDIO_FAULT_N` (`P008` / `IRQ12-DS` DC-offset/OCP), thermal trip, `AUDIO_AUX_PG` (`PC14`) timeout, moisture trip, or jack hot-unplug.

## 2. 3.5 mm Single-Ended High-Voltage Lockout

- **Hardware:** `AUDIO_DESK_EN` (`P809`) is hardware-AND-gated with `AUDIO_OUT_SEL = HIGH` (4.4 mm balanced), `AUDIO_FAULT_N`, `AUDIO_THERM_ALERT_N`, and `MAIN_PWR_EN`.
- **Firmware:** Refuses both `+/-8.5 V` (`desktop_8v5`) and `+/-12.0 V` (`desktop_12v0`) whenever the target jack is `se_3_5mm` (`Error.HighVoltageLockoutOnSe`) or whenever a 3.5 mm plug is physically inserted (`HP_JACK_DET_35_N` `P009` / `IRQ13-DS`, `Error.SeEarbudPresentLockout`). Only the quiet `+/-5.0 V` portable stage (`2x OPA1622`) may drive `J401`.

## 3. USB-PD >= 20 W Desktop Amplifier Gate

- **Hardware:** Dual USB-C PD controllers (`2x TI TPS25751SRSMR` on `I2C_PWR`: Port A `0x20`, Port B `0x21`; `PD_PWR_GOOD` / `PD_B_PWR_GOOD`).
- **Firmware (`tps25751s.zig`):** `desktop_amp_capable` requires an active sink PD contract with negotiated power `>= 20_000 mW` (`desktop_amp_min_power_mw`) and zero PD faults (no OCP, OVP, or wet-port fault).
- **Enforcement:** `+/-12.0 V` high-Z desktop mode (`AUDIO_HP_RAIL_SEL = HIGH`) is denied without `desktop_amp_capable` (`Error.PdRequiredForDesktop12v`). Contract loss (`desktop_amp_lost`) immediately folds back desktop rails through the mute-first break-before-make sequence.

## 4. Tiered Thermal Policy & Hardware Alert

- **Hardware:** `TI TMP1075DGKR` (`0x49` on `I2C_PWR`) placed centered in the `8x BUF634A` + `LT8582` hot zone. Open-drain `AUDIO_THERM_ALERT_N` (`P108` / `IRQ24`) both notifies the MCU and hardware-locks `AUDIO_DESK_ACTIVE` off.
- **Firmware Tiers (`tmp1075.zig`):**

| Tier | Enter | Exit (Hysteresis) | Action |
| :--- | ---: | ---: | :--- |
| `.normal` | `< 45 C` | -- | Full operation |
| `.warm_throttle` | `>= 45 C` | `< 42 C` | Reduce charge current / display refresh duty |
| `.hot_disable_desktop_amp` | `>= 50 C` | `< 47 C` | Immediate desktop HV foldback (`LT8582` off, mute-first) |
| `.critical_shutdown` | `>= 60 C` | `< 55 C` (latched) | Safe-off all power consumers and assert `LTC2954` `KILL#` |

## 5. 2S LiPo Charger & Pack Safety Clamps

- **Bus Isolation:** `TI BQ25798RQMR` (`0x6B`) sits exclusively on private `I2C_PD_LOCAL` (`TPS25751` Port A `I2Cc` + `CAT24C512` `0x50`) with zero direct RA8P1 wiring, eliminating multi-master collisions and preserving dead-battery boot. The MCU accesses `BQ25798` solely through `TPS25751` `I2Ct` (`0x20`) `I2Cr`/`I2Cw` 4CC proxy commands.
- **Pack & Firmware Clamps (`bq25798.zig`, `max17261.zig`):**
  - 2S1P 3500 mAh pack: `VSYS_MIN` clamped to `6000..8000 mV` (`VSYS` operating range `6.0..8.8 V`; never connect 5.5 V-max ICs directly to `VSYS`).
  - Charge voltage clamped to `6000..8400 mV` (`8200 mV` longevity target); charge current `50..2000 mA`; input current `100..3300 mA`; input voltage `3600..22000 mV`; termination current `40..1000 mA`.
  - Continuous pack discharge capped `<= 3.0 A` (`J201` JST-XH contact rating); `104JT-025` NTC enforces `0..45 C` charge and `-20..60 C` discharge with hardware open/short inhibit.
  - Primary/secondary hardware protectors: `S-8252AAG` (OV `4.30 V`, UV `2.80 V`, OCD ~`5.2..6.8 A`, SCD `280 us`) + `BQ29209` (`4.30 V` secondary OV + `15 mA` passive balancing).
  - Fuel gauge (`MAX17261` @ `0x36` on `I2C_PWR`, `10 mOhm` sense): enforces 15% low-battery / 8% critical-battery nag hysteresis and POR recovery.

## 6. Wet-Port & Wet-Jack Moisture Lockout

- **USB-C Ports:** Both `TPS25751SRSMR` controllers run SBU liquid detection from their mandatory `CAT24C512` (`0x50`) patch EEPROMs. Detection asserts active-low `WET_PORT_FAULT_N` (`P006` / `IRQ11-DS`) or `WET_PORT_B_FAULT_N` (`PC12` / `IRQ2`), inhibiting VBUS charging, OTG sourcing (`USB_OTG_A_EN` / `USB_OTG_B_EN`), and `desktop_amp_capable`.
- **Headphone Jacks:** Passive moisture ADC sense on `JACK35_MOIST_ADC` (`P003` / `AN003`) and `JACK44_MOIST_ADC` (`P007` / `AN007`) via `10k / 100n` clamped networks (`~3.3 V` dry empty, `0.5..2.8 V` wet, `~0 V` dry plug). Readings in the wet window assert `Error.MoistureLockout`, muting and refusing audio rail bring-up.

## 7. Camera Power-Up & Reverse-Order Shutdown

- **Hardware:** `RPi Cam 3` (`Sony IMX708` @ `0x1A` + `DW9807` VCM @ `0x0C`) on dedicated `IIC1_CAM` behind `U328 PCA9306DCUR` (`VREF2 = EN` tied to `CAM_3V3` -> zero back-power when unpowered). `CAM_PWR_EN` (`P415`) gates both `CAM_3V3` (`TPS7A2033` off `+5V0_PERIPH`) and `+1V8_MIPI_HOST` (`LT3042` off `+3V3_MCU` -> RA8P1 `VCC18_MIPI`), plus hardware `PWUP = CAM_PWR_REQ AND MCU_RESET_N`. Flash/torch driver `TPS61052DRCT` (`0x33` on `I2C_PWR`) defaults to shutdown at POR (`FLASH_SYNC` and `ENVM` 100k pulled down).
- **Sequencing (`imx708.zig`, `dw9807.zig`, `af_controller.zig`):**
  - **Power-up:** Enable `CAM_PWR_EN` -> hold `PWUP` low `>= 100 ms` -> release `PWUP` high and wait `>= 50 ms` before first SCCB transaction -> verify chip ID `0x0708` -> clamp `DW9807` DAC strictly to `0..1023`.
  - **Reverse-order shutdown:** Stop CSI-2 streaming and disable `TPS61052` flash/torch -> park and power down `DW9807` VCM -> deassert `PWUP` -> disable `CAM_PWR_EN` (opens `U328` isolator so `IIC1_CAM` never back-powers sensor).

## 8. EPD HV-Ready Guard & Rail Sequencing

- **Hardware:** `ED060KHE` Carta 1300 panel powered by `TI TPS651851RSLR` (`0x68` on `I2C_PWR`, isolated via `U301 PCA9306DCUR` gated by `PERIPH_5V_EN` so SDA/SCL never ESD-clamp before `+5V0_PERIPH` rises).
- **Invariants (`tps651851.zig`):**
  - **Power-up:** `V3P3 -> VNEG (-15 V) -> VEE (-20 V) -> VPOS (+15 V) -> VDDH (+22 V) -> VCOM`.
  - **Power-down (exact reverse):** `VCOM -> VDDH -> VPOS -> VEE -> VNEG -> V3P3`.
  - `EPD_PWRGOOD` and PMIC `PG` status must assert before any parallel GLCDC/Port-9 waveform drive; any PG timeout or thermal/rail fault aborts immediately with automatic emergency discharge.
  - 9-bit `VCOM` DAC (`0..-5.11 V`, `10 mV/LSB`) enforces the per-panel barcode calibration window (`0.50..3.50 V` default bounds).

## 9. `LTC2954` Pushbutton Supervisor & `KILL#` Latch

- **Hardware:** Always-on `ADI LTC2954ITS8-1` (`+3V3_AON` / `VSYS`) controls `MAIN_PWR_EN`, reading `POWER_BUTTON_N` (`P303` / `IRQ29-DS` deep-standby wake) and receiving open-drain `POWER_KILL_N` (`P207`).
- **Invariants (`ltc2954.zig`):**
  - Firmware holds `POWER_KILL_N = HIGH` during normal run to keep `MAIN_PWR_EN` latched.
  - Long-press triggers graceful shutdown (`shutdown_requested`); if the software flush/teardown handshake exceeds `shutdown_timeout_ms`, the driver forces `POWER_KILL_N = LOW` (`shutdown_timeout_kill`).
  - Critical thermal or pack faults invoke `triggerCriticalShutdown()`, immediately pulling `POWER_KILL_N = LOW` to drop `MAIN_PWR_EN`, which hardware-gates `+3V3_SYS`, `+1V8_SYS`, `AUDIO_AUX_EN`, and `AUDIO_DESK_EN` off.
