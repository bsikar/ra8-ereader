# RA8P1 E-Reader Board Support Package (`src/board/`)

Pure-Zig, zero-dependency, freestanding-compatible board support package for the
Renesas `R7KA8P1KFLCAC#UC0` (`PLBG0289JA-A`, BGA289 12x12 mm) ereader and
audiophile DAP board.

Every ball, port, alternate function, IRQ channel, voltage domain, clock source,
I2C bus/address, memory window, and open bringup TBD is derived 100% read-only
from `bsikar/ra8-hardware`:
- `specs/ra8p1_pinmux.json` (v1.1.0, `RA8HW-78`)
- `specs/specialty_modules.json` (v1.1.0, `RA8HW-76`)
- `specs/power_budget.json` (v1.0.0, `RA8HW-77`)

## Layout

- `root.zig` -- Public facade re-exporting all namespaces with a `comptime`
  `validate.validateAll()` check so invalid tables fail compilation.
- `mcu.zig` -- Part identity, 17x17 BGA289 `Ball` coordinate type, RA8P1
  `PortId`, and `+3V3_MCU` / `+1V8_MIPI_HOST` / `+3V3_AON` voltage domains.
- `dedicated.zig` -- All 90 non-GPIO power, ground, core-cap, DCDC inductor,
  reset, USBHS PHY, and MIPI CSI-2 PHY balls.
- `pinmux.zig` -- Complete 199-port pinmux table across all 17 subsystems with
  ball, port, signal, alternate function, direction, pull, drive class, IRQ
  channel (with deep-standby wake flag), and IO/external voltage domain.
- `clocks.zig` -- 24 MHz main crystal, 32.768 kHz RTC sub-oscillator, dedicated
  24 MHz `USB2512B` crystal, dual 45.1584/49.152 MHz audio master clock bank,
  and RPi Cam 3 (`IMX708`) 24 MHz onboard XVCLK / 672 Mbps/lane CSI-2 budget.
- `memory_map.zig` -- Reconciled RA8P1 CPU0 (Cortex-M85) / CPU1 (Cortex-M33)
  MRAM, SRAM, TCM, 64 MiB 16-bit SDRAM (`IS42S16320F-6BLI` at `0x6800_0000`),
  and 64 MiB Octal SPI NOR (`IS25LX512M-JHLE` on `OM_0_CS1` at `0x9000_0000`).
- `i2c.zig` -- Complete 5-bus I2C registry (`I2C_PD_LOCAL`, `I2C_PWR`,
  `I2C_SENS`, `IIC1_CAM`, `I2C_PDB_LOCAL`), 17 devices, power-gate isolators,
  and `BQ25798` (`0x6B`) `I2Cr`/`I2Cw` proxy metadata through `TPS25751` (`0x20`).
- `gpio.zig` -- Typed signal constants grouped by subsystem (`epd`, `touch`,
  `frontlight`, `camera`, `audio`, `usb`, `power`, `microsd`, `radio`,
  `buttons`, `nor`), including the Port 9 atomic `EPD_D0..D7` + `EPD_SPH` mask.
- `power.zig` -- 2S battery safety envelope (`<= 3.0 A` continuous J201 cap),
  thermal foldback limits (`50 C` / `55 C`), 1072x1448 Carta 1300 panel geometry,
  and all 25 power rails with regulator MPNs and enable GPIO links.
- `tbds.zig` -- Explicit registry of `open_for_sample_receipt` hardware gates,
  silicon bringup TBDs, and locked Rev 1.1 deltas (such as RPi Cam 3 `IMX708`
  `0x1A` + `DW9807` `0x0C` superseding `OV5640` `0x3C`).
- `linker_contract.zig` -- Exact dual-core MRAM, ITCM, DTCM, SRAM, 64 MiB
  SDRAM, and 64 MiB Octal SPI NOR partition table (bootloader, A/B signed app
  slots, M33 audio DSP slot, shared IPC mailbox, triple 1072x1448 EPD
  framebuffers, audio DMA rings, persistent `state_store` sectors, `.fwapp`
  sandbox arenas) with `comptime` non-overlap, alignment, and capacity proofs.
- `ipc_layout.zig` -- Cortex-M85 <-> Cortex-M33 64 KiB shared-SRAM mailbox,
  cacheline-separated `fw_rpc` SPSC rings, SeqLock audio snapshot slot, and
  Armv8-M PMSAv8 32-byte non-cacheable MPU region descriptors.
- `linker_scripts.zig` -- Comptime-verified generator and byte-for-byte
  contract producing zero-heap GNU ld / LLD scripts (`ra8p1_cpu0_m85.ld` and
  `ra8p1_cpu1_m33.ld`) directly from `linker_contract.zig` and `ipc_layout.zig`.
- `hal_mmio.zig` -- Typed, freestanding RA8P1 register-map glue (generic over
  `MmioBus` with volatile `HardwareMmio` for M85/M33) covering RIIC0/1/2,
  SCI5/SCI0, OSPI0 CS1, Port 9 `PCNTR3` atomic EPD strobe, GPT10 frontlight
  PWM, AGT0 timer, and Armv8-M PMSAv8 MPU loader.
- `startup.zig` -- Freestanding Cortex-M85 and Cortex-M33 exception vector
  table, `.data`/`.bss` init, `SCB.VTOR`, FPU `CPACR`, `MSPLIM` stack guard,
  and CRC-32 `NOINIT_CRASHLOG` (`0x220F_FF00`) fault capture.
- `clock_tree_hw.zig` -- RA8P1 CGC bringup over `hal_mmio.MmioBus` (24 MHz
  XTAL, `PLL1`, 32.768 kHz `SOMCR.SODRV=0b10` RTC, and muted `XU_CLK_SEL`
  audio master clock switching).
- `sdram_ospi_init.zig` -- 64 MiB 16-bit `IS42S16320F-6BLI` SDRAMC init +
  walking-ones/address-alias self-test and `IS25LX512M-JHLE` OSPI0 CS1 JEDEC
  ID probe + XIP bringup.
- `power_modes.zig` -- RA8P1 Sleep, Software Standby, and Deep Software
  Standby transitions with `WUPEN0/1` and `DPSIER0..5`/`DPSWCR` wake routing
  matching `fw_os.PowerPolicy`, SDRAM self-refresh, and `MSTPCRA..E` save/restore.
- `dma_channels.zig` -- Static zero-conflict DMAC0 (8 channels) and DTC0
  (11 vector slots) assignment table for EPD, SSI1 audio, OSPI0, SDHI0/1,
  Camera, SPI, I2C, UART, and GPT10 with `comptime validateAll()`.
- `bsp_bindings.zig` -- Comptime hardware-trait adapters mapping
  `hal_mmio.MmioBus` + `pinmux` + `dma_channels` to the exact `I2cBus`,
  `GpioPin`, `Clock`, `PwmOut`, `UartBus`, and `RegBus` traits of
  `fw_drv_{power,display,audio,camera,sensors,comms,rtc}` with `PCA9306`
  isolator enforcement and `TPS25751S`->`BQ25798` 4CC proxy routing.
- `board_selftest.zig` -- Non-destructive 7-check BSP boot selftest covering
  clocks, SDRAM, OSPI0 JEDEC ID, `KILL#` latch, all 5 I2C buses, DMA/pinmux
  contracts, and `NOINIT_CRASHLOG` readability.
- `board_init.zig` -- Unified zero-heap `initCpu0Board()` and
  `initCpu1Board()` cold-boot, warm-wake (`VBTBKR` + `NOINIT_CRASHLOG`
  preservation), and crash-loop safe-mode orchestrator tying together
  startup, clocks, SDRAM/OSPI, DMA, low-power wake, MPU/IPC, bringup,
  selftest, and `bsp_bindings` handles for `main.zig` and `cpu1_main.zig`.
- `deep_hardening.zig` -- Deep register-sequence, power-tree rail-ordering,
  DMA/OSPI/SDRAM timing, clock-tree PLL bounds, and dual-core handoff
  fault-injection property test suite.
- `bringup.zig` -- Deterministic 10-step cold-boot sequencing state machine
  with reverse-order rollback and idempotent `.safe_halted` fault handling.
- `validate.zig` -- Compile-time and runtime invariant suite enforcing zero
  duplicate balls/ports/signals/IRQs, zero overlap with dedicated PHY/power
  balls, valid non-reserved 7-bit I2C addresses unique per bus, and memory-map
  non-overlap.

## Usage

```zig
const board = @import("board/root.zig");

const pmic_addr = board.i2c.addr.tps651851; // 0x68 on I2C_PWR (gated by PERIPH_5V_EN)
const sdram_base = board.memory_map.sdram.base; // 0x6800_0000 (64 MiB)
const nor_base = board.memory_map.octal_nor.base; // 0x9000_0000 (OSPI0 CS1, 64 MiB)
const mute_pin = board.gpio.audio.mute_relay_n.port; // P600 / P3
```

## Verification

```sh
zig fmt --check src/board
zig test src/board/root.zig
zig build-obj -target thumb-freestanding-eabihf -mcpu=cortex_m85 -O ReleaseSmall src/board/root.zig
zig build-obj -target thumb-freestanding-eabihf -mcpu=cortex_m33 -O ReleaseSmall src/board/root.zig
```
