//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Unified zero-heap RA8P1 board initialization orchestrator for Cortex-M85
//! (`initCpu0Board`) and Cortex-M33 (`initCpu1Board`), tying together:
//! - `startup` (VTOR, MSPLIM, FPU CPACR, CRC-32 `NOINIT_CRASHLOG`)
//! - `clock_tree_hw` (24 MHz XTAL, PLL1, 32.768 kHz RTC, muted `XU_CLK_SEL`)
//! - `sdram_ospi_init` (64 MiB 16-bit SDRAM + 64 MiB OSPI0 CS1 NOR JEDEC/XIP)
//! - `dma_channels` (static zero-conflict DMAC0/DTC0 contract verification)
//! - `power_modes` (warm standby SDRAM self-refresh exit, `DPSBYCR.IOKEEP` clear)
//! - `ipc_layout` + `hal_mmio.pmsav8_mpu` (shared-SRAM MPU & M85<->M33 mailbox)
//! - `bringup` (10-step cold-boot sequencer with reverse rollback & `KILL#` release)
//! - `board_selftest` (7-check non-destructive boot selftest)
//! - `bsp_bindings` (freestanding hardware trait handles for `main.zig` & `cpu1_main.zig`)
//!
//! Preserves `VBTBKR` (`R_SYSTEM + 0xD00`) and `NOINIT_CRASHLOG` (`0x220F_FF00`)
//! across Software/Deep Software Standby wakes and crash-loop safe-mode recovery.

const std = @import("std");
const board_selftest = @import("board_selftest.zig");
const bringup = @import("bringup.zig");
const bsp_bindings = @import("bsp_bindings.zig");
const clock_tree_hw = @import("clock_tree_hw.zig");
const clocks = @import("clocks.zig");
const dma_channels = @import("dma_channels.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const ipc_layout = @import("ipc_layout.zig");
const linker_contract = @import("linker_contract.zig");
const memory_map = @import("memory_map.zig");
const power_modes = @import("power_modes.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");
const startup = @import("startup.zig");

/// Canonical RA8P1 `R_SYSTEM` reset-status and VBATT backup register offsets
/// matching Renesas RA8P1 HUM Ch 6.2 & Ch 12 (`ra8_hal` `reset.zig` & `bkup.zig`).
pub const sysc_regs = struct {
    pub const base: usize = power_modes.sysc_base;
    pub const off_rstsr1: usize = 0x0C0;
    pub const off_rstsr0: usize = 0xA40;
    pub const off_rstsr2: usize = 0xA44;
    pub const off_rstsr3: usize = 0xA48;
    pub const off_dpsifr: [4]usize = .{ 0xA18, 0xA1C, 0xA20, 0xA24 };
    pub const off_vbtber: usize = 0xC40;
    pub const off_vbtbkr0: usize = 0xD00;

    pub const vbtber_vbae: u8 = 0x08;
    pub const rstsr0_porf: u8 = 0x01;
    pub const rstsr0_dpsrstf: u8 = 0x80;
    pub const rstsr2_cwsf: u8 = 0x01;
    /// Watchdog, bus, lockup, or ECC fault reset bits in `RSTSR1`.
    pub const rstsr1_fault_mask: u32 = 0x0002_0433;
};

/// Canonical RA8P1 `CPU_CTRL` block for CPU0 releasing/halting CPU1 (Cortex-M33).
/// Matches Renesas RA8P1 HUM Ch 2.9.1 (`ra8_hal` `dual_core.zig`).
pub const cpu_ctrl = struct {
    pub const base: usize = 0x4000_F000;
    pub const off_cpu1_initvtor: usize = 0x044;
    pub const off_cpu1_waitcr: usize = 0x054;
    pub const off_cpu1_actcsr: usize = 0x064;

    pub const waitcr_cpuwait: u8 = 1 << 0;
    pub const actcsr_actreq: u16 = 1 << 0;
    pub const actcsr_act: u16 = 1 << 7;
    pub const actcsr_key_actreq: u16 = (0xA5 << 8) | actcsr_actreq;
};

/// Magic `"RA8B"` (`0x5241_3842`) and schema version for persistent `VBTBKR` boot state.
pub const vbtbkr_magic: u32 = 0x5241_3842;
pub const vbtbkr_version: u16 = 1;
pub const default_crash_loop_threshold: u16 = 3;

pub const BootMode = enum(u8) {
    cold_boot = 0,
    warm_wake_standby = 1,
    warm_wake_deep_standby = 2,
    crash_loop_safe_mode = 3,
};

/// Raw RA8P1 reset-status and deep-standby wake flags captured before clearing.
pub const ResetSnapshot = struct {
    rstsr0: u8 = 0,
    rstsr1: u32 = 0,
    rstsr2: u8 = 0,
    rstsr3: u8 = 0,
    dpsifr: [4]u8 = @splat(0),

    pub fn packedWakeFlags(self: ResetSnapshot) u32 {
        return @as(u32, self.dpsifr[0]) |
            (@as(u32, self.dpsifr[1]) << 8) |
            (@as(u32, self.dpsifr[2]) << 16) |
            (@as(u32, self.dpsifr[3]) << 24);
    }

    pub fn isDeepStandbyWake(self: ResetSnapshot) bool {
        return (self.rstsr0 & sysc_regs.rstsr0_dpsrstf) != 0;
    }

    pub fn isWarmReset(self: ResetSnapshot) bool {
        return (self.rstsr2 & sysc_regs.rstsr2_cwsf) != 0 and
            (self.rstsr0 & sysc_regs.rstsr0_porf) == 0;
    }

    pub fn hasFaultReset(self: ResetSnapshot) bool {
        return (self.rstsr1 & sysc_regs.rstsr1_fault_mask) != 0;
    }
};

/// CRC-32 protected boot control record persisted in `VBTBKR[0..23]` (6 x `u32`).
/// Leaves `VBTBKR[24..127]` free for OS RTC/sleep state.
pub const BootControlBlock = extern struct {
    magic: u32 = vbtbkr_magic,
    version: u16 = vbtbkr_version,
    consecutive_crash_boots: u16 = 0,
    total_boots: u32 = 0,
    last_boot_mode: u8 = 0,
    safe_mode_latched: u8 = 0,
    reserved: u16 = 0,
    last_wake_flags: u32 = 0,
    crc32: u32 = 0,

    pub fn computeCrc(self: *const BootControlBlock) u32 {
        const raw = std.mem.asBytes(self);
        return std.hash.Crc32.hash(raw[0..@offsetOf(BootControlBlock, "crc32")]);
    }

    pub fn finalize(self: *BootControlBlock) void {
        self.magic = vbtbkr_magic;
        self.version = vbtbkr_version;
        self.crc32 = self.computeCrc();
    }

    pub fn isValid(self: *const BootControlBlock) bool {
        return self.magic == vbtbkr_magic and
            self.version == vbtbkr_version and
            self.crc32 == self.computeCrc();
    }
};

comptime {
    if (@sizeOf(BootControlBlock) != 24) {
        @compileError("BootControlBlock must be exactly 24 bytes (6 VBTBKR words)");
    }
}

pub const SafeModeSkipMask = packed struct(u8) {
    epd_hv: bool = false,
    cpu1_m33: bool = false,
    selftest: bool = false,
    _reserved: u5 = 0,
};

pub const BoardInitError = error{
    StartupFailed,
    DmaContractFailed,
    MpuLoadFailed,
    RiicBindingFailed,
    SciBindingFailed,
    Cpu1AudioClockFailed,
    Cpu1MailboxMagicMissing,
};

/// Optional board-level probe hooks for external I2C/PMIC/fuel-gauge/thermal checks
/// during `bringup.Sequencer`. Default no-op hooks return `.ok` so bringup runs
/// cleanly on minimal boards while allowing full driver or fault-injection wiring.
pub const PlatformProbes = struct {
    ptr: ?*anyopaque = null,
    probeI2cAndIsolators: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome = null,
    probePdChargerProxy: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome = null,
    checkFuelGaugePor: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus, min_vbat_mv: u16) bringup.StepOutcome = null,
    checkThermalGate: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus, max_temp_c: i16) bringup.StepOutcome = null,
    initEpdHv: ?*const fn (ctx: ?*anyopaque, mmio: hal_mmio.MmioBus) bringup.StepOutcome = null,
    onSafeHalt: ?*const fn (ctx: ?*anyopaque, step: bringup.Step, code: bringup.FaultCode) void = null,
};

pub const Cpu0InitConfig = struct {
    core_config: startup.BootConfig = startup.defaultCpu0Config(),
    clock_config: clock_tree_hw.Pll1Config = .{},
    sdram_vcc_mv: u16 = 3300,
    sdram_poll_limit: u32 = 100_000,
    ospi_read_cmd: u8 = sdram_ospi_init.nor_xip.cmd_fast_read_4b,
    ospi_addr_bytes: u8 = 4,
    ospi_enable_dtr: bool = false,
    ospi_require_jedec: bool = true,
    cpu1_vtor_addr: u32 = linker_contract.mram_cpu1_audio_dsp.base,
    cpu1_release_poll_limit: u32 = 100_000,
    bringup_policy: bringup.Policy = .{},
    crash_loop_threshold: u16 = default_crash_loop_threshold,
    /// Caller hint when resuming directly from Software Standby WFI.
    warm_standby_resume: bool = false,
    /// Run non-destructive 7-check `board_selftest` on cold boot.
    run_selftest: bool = true,
    selftest_sdram_scratch_addr: usize = memory_map.sdram.base + 0x0010_0000,
    probes: PlatformProbes = .{},
    clock_ctx: ?*anyopaque = null,
    clock_now_ms: ?*const fn (ptr: *anyopaque) u64 = null,
    clock_delay_ms: ?*const fn (ptr: *anyopaque, ms: u32) void = null,
};

pub const Cpu1InitConfig = struct {
    core_config: startup.BootConfig = startup.defaultCpu1Config(),
    initial_mclk_family: clocks.audio_mclk.Family = .family_44k1,
    /// Require CPU0 to have written `ipc_layout.mailbox_magic` before CPU1 marks ready.
    require_cpu0_magic: bool = true,
};

/// Zero-heap CPU0 (Cortex-M85) hardware handles returned by `initCpu0Board`.
pub const Cpu0BoardHandles = struct {
    mmio: hal_mmio.MmioBus,
    boot_mode: BootMode,
    reset_info: ResetSnapshot,
    boot_control: BootControlBlock,
    prior_crash: ?startup.CrashRecord,
    bringup_phase: bringup.Phase,
    bringup_completed_mask: u16,
    fault_report: ?bringup.FaultReport,
    selftest: ?board_selftest.SelftestReport,
    skipped_in_safe_mode: SafeModeSkipMask,
    i2c_pwr: bsp_bindings.HardwareRiicBus,
    i2c_sens: bsp_bindings.HardwareRiicBus,
    i2c_cam: bsp_bindings.HardwareRiicBus,
    fl_cool_pwm: bsp_bindings.HardwareFrontlightPwm,
    fl_warm_pwm: bsp_bindings.HardwareFrontlightPwm,
    uart_esp32: bsp_bindings.HardwareSciUart,
    uart_bt: bsp_bindings.HardwareSciUart,
    power_kill_pin: bsp_bindings.HardwareGpioPin,
    clock: bsp_bindings.HardwareClock,

    pub fn isReady(self: *const Cpu0BoardHandles) bool {
        return self.bringup_phase == .running;
    }

    pub fn isSafeMode(self: *const Cpu0BoardHandles) bool {
        return self.boot_mode == .crash_loop_safe_mode;
    }

    /// Borrow `&self.i2c_pwr` to construct the `TPS25751` (`0x20`) -> `BQ25798` (`0x6B`) proxy.
    pub fn pdChargerProxy(self: *Cpu0BoardHandles) bsp_bindings.Tps25751ProxyI2cBus {
        return bsp_bindings.Tps25751ProxyI2cBus.init(&self.i2c_pwr);
    }

    /// Mark the current boot healthy in `VBTBKR`, resetting the crash-loop counter.
    pub fn confirmHealthy(self: *Cpu0BoardHandles) void {
        self.boot_control.consecutive_crash_boots = 0;
        self.boot_control.safe_mode_latched = 0;
        self.boot_control.finalize();
        writeBootControl(self.mmio, &self.boot_control);
    }
};

/// Zero-heap CPU1 (Cortex-M33) audio daemon handles returned by `initCpu1Board`.
pub const Cpu1BoardHandles = struct {
    mmio: hal_mmio.MmioBus,
    core_config: startup.BootConfig,
    mpu_loaded: bool,
    mailbox_magic_seen: u32,
    mclk_family: clocks.audio_mclk.Family,
    audio_muted: bool,
    dma_tx_channel: u8,
    dma_rx_channel: u8,
    mute_relay_pin: bsp_bindings.HardwareGpioPin,
    desk_en_pin: bsp_bindings.HardwareGpioPin,
    aux_en_pin: bsp_bindings.HardwareGpioPin,
    xu_clk_sel_pin: bsp_bindings.HardwareGpioPin,
    uart_bt: bsp_bindings.HardwareSciUart,
};

fn enableVbtbkrAccess(mmio: hal_mmio.MmioBus) void {
    const vbtber = mmio.read8(sysc_regs.base + sysc_regs.off_vbtber);
    if ((vbtber & sysc_regs.vbtber_vbae) == 0) {
        mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_unlock_lpm);
        mmio.write8(sysc_regs.base + sysc_regs.off_vbtber, vbtber | sysc_regs.vbtber_vbae);
        mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_lock_all);
        mmio.barrier();
    }
}

/// Read and CRC-verify the persistent `BootControlBlock` from `VBTBKR[0..23]`.
pub fn readBootControl(mmio: hal_mmio.MmioBus) ?BootControlBlock {
    enableVbtbkrAccess(mmio);
    var rec: BootControlBlock = undefined;
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(&rec));
    for (words, 0..) |*w, i| {
        w.* = mmio.read32(sysc_regs.base + sysc_regs.off_vbtbkr0 + i * 4);
    }
    return if (rec.isValid()) rec else null;
}

/// Write a finalized `BootControlBlock` into `VBTBKR[0..23]` under `PRCR` protection.
pub fn writeBootControl(mmio: hal_mmio.MmioBus, rec: *const BootControlBlock) void {
    enableVbtbkrAccess(mmio);
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_unlock_lpm);
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(rec));
    for (words, 0..) |w, i| {
        mmio.write32(sysc_regs.base + sysc_regs.off_vbtbkr0 + i * 4, w);
    }
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_lock_all);
    mmio.barrier();
}

/// Snapshot RA8P1 `RSTSR0..3` and `DPSIFR0..3` before clearing LPM wake flags.
pub fn readResetSnapshot(mmio: hal_mmio.MmioBus) ResetSnapshot {
    var snap: ResetSnapshot = .{
        .rstsr0 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr0),
        .rstsr1 = mmio.read32(sysc_regs.base + sysc_regs.off_rstsr1),
        .rstsr2 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr2),
        .rstsr3 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr3),
    };
    for (sysc_regs.off_dpsifr, 0..) |off, i| {
        snap.dpsifr[i] = mmio.read8(sysc_regs.base + off);
    }
    return snap;
}

fn clearLpmWakeState(mmio: hal_mmio.MmioBus, deep_wake: bool) void {
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_unlock_lpm);
    mmio.write8(sysc_regs.base + power_modes.off_sbycr, 0x00);
    mmio.write8(sysc_regs.base + power_modes.off_dpsbycr, 0x00);
    if (deep_wake) {
        for (power_modes.off_dpsifr) |off| {
            _ = mmio.read8(sysc_regs.base + off);
            mmio.write8(sysc_regs.base + off, 0x00);
        }
        const r0 = mmio.read8(sysc_regs.base + sysc_regs.off_rstsr0);
        mmio.write8(sysc_regs.base + sysc_regs.off_rstsr0, r0 & ~sysc_regs.rstsr0_dpsrstf);
    }
    mmio.write8(sysc_regs.base + sysc_regs.off_rstsr2, sysc_regs.rstsr2_cwsf);
    mmio.write16(sysc_regs.base + power_modes.off_prcr, power_modes.prcr_lock_all);
    mmio.barrier();
}

fn defaultClockNowMs(_: *anyopaque) u64 {
    return 0;
}

fn defaultClockDelayMs(_: *anyopaque, _: u32) void {}

var dummy_clock_ctx: u8 = 0;

fn driveGpio(mmio: hal_mmio.MmioBus, sig: gpio.Signal, high: bool) void {
    var pin = bsp_bindings.HardwareGpioPin.init(mmio, sig);
    pin.writeHigh(high);
}

fn writeMailboxCpu0Header(mmio: hal_mmio.MmioBus, state: u16) void {
    const base = ipc_layout.mailbox_header.base;
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "magic"), ipc_layout.mailbox_magic);
    const ver_state: u32 = @as(u32, ipc_layout.mailbox_version) | (@as(u32, state) << 16);
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "version"), ver_state);
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu0_doorbell"), 0);
    mmio.write32(base + @offsetOf(ipc_layout.MailboxHeader, "cpu0_heartbeat_ms"), 0);
    mmio.barrier();
}

const HardwareBringupCtx = struct {
    mmio: hal_mmio.MmioBus,
    cfg: Cpu0InitConfig,
    boot_mode: BootMode,
    skipped: SafeModeSkipMask = .{},

    fn ops(self: *HardwareBringupCtx) bringup.BringupOps {
        return .{
            .ptr = self,
            .initClocks = initClocks,
            .initSdram = initSdram,
            .initOspiNor = initOspiNor,
            .holdPowerLatch = holdPowerLatch,
            .probeI2cAndIsolators = probeI2cAndIsolators,
            .probePdChargerProxy = probePdChargerProxy,
            .checkFuelGaugePor = checkFuelGaugePor,
            .checkThermalGate = checkThermalGate,
            .initEpdHv = initEpdHv,
            .releaseCpu1M33 = releaseCpu1M33,
            .quiesceCpu1 = quiesceCpu1,
            .disableEpdHv = disableEpdHv,
            .disablePeriph5v = disablePeriph5v,
            .isolateGatedRails = isolateGatedRails,
            .releasePowerKill = releasePowerKill,
            .enterSafeHalt = enterSafeHalt,
        };
    }

    fn initClocks(ptr: *anyopaque, min_vcc_mv: u16) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.cfg.sdram_vcc_mv < min_vcc_mv) {
            return .{ .fault = .vcc_below_sdram_min };
        }
        // On Software Standby warm wake, skip redundant PLL restart if already locked.
        if (self.boot_mode == .warm_wake_standby) {
            const oscsf = self.mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_oscsf);
            const locked = clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf;
            if ((oscsf & locked) == locked) return .ok;
        }
        clock_tree_hw.initMainOscAndPll1(self.mmio, self.cfg.clock_config) catch {
            return .{ .fault = .clock_lock_failed };
        };
        clock_tree_hw.initRtcSubOsc(self.mmio);
        return .ok;
    }

    fn initSdram(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.boot_mode == .warm_wake_standby) {
            power_modes.exitSdramSelfRefresh(self.mmio, self.cfg.sdram_poll_limit) catch {
                return .{ .fault = .sdram_test_failed };
            };
            return .ok;
        }
        sdram_ospi_init.initSdram16Bit(self.mmio, .{
            .vcc_mv = self.cfg.sdram_vcc_mv,
            .poll_limit = self.cfg.sdram_poll_limit,
        }) catch |err| {
            return switch (err) {
                error.VccBelowSdramMin => .{ .fault = .vcc_below_sdram_min },
                else => .{ .fault = .sdram_test_failed },
            };
        };
        return .ok;
    }

    fn initOspiNor(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        sdram_ospi_init.initOspi0Cs1NorXip(
            self.mmio,
            self.cfg.ospi_read_cmd,
            self.cfg.ospi_addr_bytes,
            self.cfg.ospi_enable_dtr,
        ) catch |err| {
            if (err == error.UnexpectedJedecId and !self.cfg.ospi_require_jedec) {
                var liocfg1 = self.mmio.read32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_liocfg1);
                if (self.cfg.ospi_enable_dtr) {
                    liocfg1 |= sdram_ospi_init.nor_xip.liocfg_ddren;
                } else {
                    liocfg1 &= ~sdram_ospi_init.nor_xip.liocfg_ddren;
                }
                self.mmio.write32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_liocfg1, liocfg1);
                self.mmio.write32(
                    hal_mmio.ospi0.base_addr + sdram_ospi_init.nor_xip.off_cmcfg_read_cmd,
                    @as(u32, self.cfg.ospi_read_cmd) << 16,
                );
                self.mmio.write32(hal_mmio.ospi0.base_addr + sdram_ospi_init.nor_xip.off_cmcfg_addr, self.cfg.ospi_addr_bytes);
                self.mmio.write32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_bmctl0, sdram_ospi_init.nor_xip.bmctl0_read_only);
                self.mmio.write32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cmctlch1, sdram_ospi_init.nor_xip.cmctl_xipen);
                self.mmio.barrier();
                return .ok;
            }
            return .{ .fault = .ospi_id_failed };
        };
        return .ok;
    }

    fn holdPowerLatch(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        driveGpio(self.mmio, gpio.power.kill_n, true);
        return .ok;
    }

    fn probeI2cAndIsolators(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        // Cancel RA8P1 module-stop for RIIC0/1/2 (MSTPCRB bits 9/8/7) before touching RIIC regs.
        const mstpcrb_addr: usize = 0x4020_3004;
        const riic_mstp_mask: u32 = (@as(u32, 1) << 9) | (@as(u32, 1) << 8) | (@as(u32, 1) << 7);
        self.mmio.write32(mstpcrb_addr, self.mmio.read32(mstpcrb_addr) & ~riic_mstp_mask);
        _ = self.mmio.read32(mstpcrb_addr);
        self.mmio.barrier();
        for ([_]u8{ 0, 1, 2 }) |ch| {
            if (!hal_mmio.riic.configureController(self.mmio, ch, 1, 0x10, 0x0F, false)) {
                return .{ .fault = .i2c_bus_stuck };
            }
        }
        return if (self.cfg.probes.probeI2cAndIsolators) |f| f(self.cfg.probes.ptr, self.mmio) else .ok;
    }

    fn probePdChargerProxy(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        return if (self.cfg.probes.probePdChargerProxy) |f| f(self.cfg.probes.ptr, self.mmio) else .ok;
    }
    fn checkFuelGaugePor(ptr: *anyopaque, min_vbat_mv: u16) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        return if (self.cfg.probes.checkFuelGaugePor) |f| f(self.cfg.probes.ptr, self.mmio, min_vbat_mv) else .ok;
    }
    fn checkThermalGate(ptr: *anyopaque, max_temp_c: i16) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        return if (self.cfg.probes.checkThermalGate) |f| f(self.cfg.probes.ptr, self.mmio, max_temp_c) else .ok;
    }

    fn initEpdHv(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.boot_mode == .crash_loop_safe_mode) {
            driveGpio(self.mmio, gpio.epd.pwrup, false);
            driveGpio(self.mmio, gpio.epd.wakeup, false);
            self.skipped.epd_hv = true;
            return .ok;
        }
        if (self.cfg.probes.initEpdHv) |f| {
            return f(self.cfg.probes.ptr, self.mmio);
        }
        // Sequence TPS651851 HV rails in strict datasheet order: WAKEUP -> PWRUP -> VCOM_CTRL.
        driveGpio(self.mmio, gpio.epd.wakeup, true);
        driveGpio(self.mmio, gpio.epd.pwrup, true);
        driveGpio(self.mmio, gpio.epd.vcom_ctrl, true);
        self.mmio.barrier();
        return .ok;
    }

    fn releaseCpu1M33(ptr: *anyopaque) bringup.StepOutcome {
        const self: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (self.boot_mode == .crash_loop_safe_mode) {
            self.mmio.write8(cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr, cpu_ctrl.waitcr_cpuwait);
            self.skipped.cpu1_m33 = true;
            return .ok;
        }
        const cpu1_mram = linker_contract.mram_cpu1_audio_dsp;
        if ((self.cfg.cpu1_vtor_addr & 0x7F) != 0 or
            self.cfg.cpu1_vtor_addr < cpu1_mram.base or
            self.cfg.cpu1_vtor_addr >= cpu1_mram.base + cpu1_mram.size)
        {
            return .{ .fault = .cpu1_boot_timeout };
        }
        if (self.boot_mode != .warm_wake_standby) {
            writeMailboxCpu0Header(self.mmio, 1);
        }
        self.mmio.write32(cpu_ctrl.base + cpu_ctrl.off_cpu1_initvtor, self.cfg.cpu1_vtor_addr);
        self.mmio.write8(cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr, 0);
        self.mmio.write16(cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr, cpu_ctrl.actcsr_key_actreq);
        self.mmio.barrier();

        var i: u32 = 0;
        while (i < self.cfg.cpu1_release_poll_limit) : (i += 1) {
            if ((self.mmio.read16(cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr) & cpu_ctrl.actcsr_act) != 0) {
                return .ok;
            }
        }
        return .{ .fault = .cpu1_boot_timeout };
    }

    fn quiesceCpu1(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        s.mmio.write8(cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr, cpu_ctrl.waitcr_cpuwait);
        s.mmio.barrier();
    }
    fn disableEpdHv(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        for ([_]gpio.Signal{ gpio.epd.pwrup, gpio.epd.wakeup }) |sig| driveGpio(s.mmio, sig, false);
    }
    fn disablePeriph5v(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        driveGpio(s.mmio, gpio.power.periph_5v_en, false);
    }
    fn isolateGatedRails(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        const rails = [_]gpio.Signal{ gpio.camera.pwr_en, gpio.touch.pwr_en, gpio.audio.mute_relay_n, gpio.audio.desk_en, gpio.audio.aux_en, gpio.audio.dig_en };
        for (rails) |sig| driveGpio(s.mmio, sig, false);
    }
    fn releasePowerKill(ptr: *anyopaque) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        driveGpio(s.mmio, gpio.power.kill_n, false);
        s.mmio.barrier();
    }
    fn enterSafeHalt(ptr: *anyopaque, step: bringup.Step, code: bringup.FaultCode) void {
        const s: *HardwareBringupCtx = @ptrCast(@alignCast(ptr));
        if (s.cfg.probes.onSafeHalt) |f| f(s.cfg.probes.ptr, step, code);
    }
};

fn classifyBootAndUpdateControl(
    reset: ResetSnapshot,
    prior_crash: ?startup.CrashRecord,
    existing_ctrl: ?BootControlBlock,
    cfg: Cpu0InitConfig,
) struct { mode: BootMode, ctrl: BootControlBlock } {
    var ctrl = existing_ctrl orelse BootControlBlock{};
    const had_crash_or_fault = (prior_crash != null) or reset.hasFaultReset();

    const crash_threshold: u16 = @max(cfg.crash_loop_threshold, 1);
    var mode: BootMode = .cold_boot;
    if (had_crash_or_fault) {
        ctrl.consecutive_crash_boots = ctrl.consecutive_crash_boots +| 1;
        if (ctrl.consecutive_crash_boots >= crash_threshold or ctrl.safe_mode_latched != 0) {
            ctrl.safe_mode_latched = 1;
            mode = .crash_loop_safe_mode;
        } else {
            mode = .cold_boot;
        }
    } else if (ctrl.safe_mode_latched != 0 or ctrl.consecutive_crash_boots >= crash_threshold) {
        ctrl.safe_mode_latched = 1;
        mode = .crash_loop_safe_mode;
    } else if (reset.isDeepStandbyWake()) {
        mode = .warm_wake_deep_standby;
    } else if (cfg.warm_standby_resume or reset.isWarmReset()) {
        mode = .warm_wake_standby;
    } else {
        mode = .cold_boot;
    }

    ctrl.total_boots = ctrl.total_boots +| 1;
    ctrl.last_boot_mode = @backingInt(mode);
    ctrl.last_wake_flags = reset.packedWakeFlags();
    ctrl.finalize();
    return .{ .mode = mode, .ctrl = ctrl };
}

/// Unified Cortex-M85 (CPU0) board initialization entrypoint ready for `src/main.zig`.
pub fn initCpu0Board(mmio: hal_mmio.MmioBus, cfg: Cpu0InitConfig) BoardInitError!Cpu0BoardHandles {
    if (cfg.core_config.core != .cpu0_m85) return error.StartupFailed;
    startup.initCoreRegisters(mmio, cfg.core_config) catch return error.StartupFailed;
    dma_channels.validateAll() catch return error.DmaContractFailed;

    // 1. Read prior crash & persistent VBTBKR state before touching LPM or peripherals.
    const prior_crash = startup.readCrashRecord(mmio);
    const reset = readResetSnapshot(mmio);
    const existing_ctrl = readBootControl(mmio);
    const classified = classifyBootAndUpdateControl(reset, prior_crash, existing_ctrl, cfg);
    writeBootControl(mmio, &classified.ctrl);

    // 2. Program CPU0 PMSAv8 non-cacheable IPC SRAM + RO snapshot MPU regions.
    const cpu0_regions = [_]ipc_layout.Pmsav8Region{
        ipc_layout.cpu0_ipc_mpu_region,
        ipc_layout.cpu0_snapshot_ro_mpu_region,
    };
    if (!hal_mmio.pmsav8_mpu.loadRegions(
        mmio,
        &cpu0_regions,
        hal_mmio.pmsav8_mpu.default_mair0,
        hal_mmio.pmsav8_mpu.default_mair1,
    )) {
        return error.MpuLoadFailed;
    }

    // 3. Clear SBYCR/DPSBYCR (releasing IOKEEP on Deep Standby wake) & latch CWSF.
    clearLpmWakeState(mmio, classified.mode == .warm_wake_deep_standby);

    // 4. Execute the deterministic 10-step bringup sequencer with automatic rollback.
    var ctx: HardwareBringupCtx = .{
        .mmio = mmio,
        .cfg = cfg,
        .boot_mode = classified.mode,
    };
    var seq = bringup.Sequencer.init(ctx.ops(), cfg.bringup_policy);
    const phase = seq.runToCompletion();

    // 5. Run non-destructive 7-check boot selftest on cold boot when healthy.
    var selftest_report: ?board_selftest.SelftestReport = null;
    if (phase == .running) {
        if (classified.mode == .crash_loop_safe_mode) {
            ctx.skipped.selftest = true;
        } else if (cfg.run_selftest and classified.mode == .cold_boot) {
            selftest_report = board_selftest.runBootSelftest(mmio, cfg.selftest_sdram_scratch_addr);
        }
    }

    // 6. Bind freestanding hardware trait handles for `src/main.zig`.
    const i2c_pwr = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return error.RiicBindingFailed;
    const i2c_sens = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return error.RiicBindingFailed;
    const i2c_cam = bsp_bindings.HardwareRiicBus.init(mmio, .iic1_cam) orelse return error.RiicBindingFailed;
    const uart_esp32 = bsp_bindings.HardwareSciUart.init(mmio, hal_mmio.sci.esp32_channel) orelse return error.SciBindingFailed;
    const uart_bt = bsp_bindings.HardwareSciUart.init(mmio, hal_mmio.sci.bt_channel) orelse return error.SciBindingFailed;

    const clk = bsp_bindings.HardwareClock.init(
        cfg.clock_ctx orelse @ptrCast(&dummy_clock_ctx),
        cfg.clock_now_ms orelse defaultClockNowMs,
        cfg.clock_delay_ms orelse defaultClockDelayMs,
    );

    return .{
        .mmio = mmio,
        .boot_mode = classified.mode,
        .reset_info = reset,
        .boot_control = classified.ctrl,
        .prior_crash = prior_crash,
        .bringup_phase = phase,
        .bringup_completed_mask = seq.completed_mask,
        .fault_report = seq.last_fault,
        .selftest = selftest_report,
        .skipped_in_safe_mode = ctx.skipped,
        .i2c_pwr = i2c_pwr,
        .i2c_sens = i2c_sens,
        .i2c_cam = i2c_cam,
        .fl_cool_pwm = bsp_bindings.HardwareFrontlightPwm.init(mmio, .cool),
        .fl_warm_pwm = bsp_bindings.HardwareFrontlightPwm.init(mmio, .warm),
        .uart_esp32 = uart_esp32,
        .uart_bt = uart_bt,
        .power_kill_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.power.kill_n),
        .clock = clk,
    };
}

/// Unified Cortex-M33 (CPU1) audio daemon board initialization ready for `src/cpu1_main.zig`.
pub fn initCpu1Board(mmio: hal_mmio.MmioBus, cfg: Cpu1InitConfig) BoardInitError!Cpu1BoardHandles {
    comptime {
        if (@offsetOf(ipc_layout.MailboxHeader, "cpu1_fault_code") != @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready") + 2) {
            @compileError("MailboxHeader cpu1_ready/cpu1_fault_code word packing changed");
        }
    }
    if (cfg.core_config.core != .cpu1_m33) return error.StartupFailed;
    startup.initCoreRegisters(mmio, cfg.core_config) catch return error.StartupFailed;
    dma_channels.validateAll() catch return error.DmaContractFailed;

    // 1. Assert safe-muted audio posture BEFORE switching audio MCLK.
    var mute_relay = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.mute_relay_n);
    var desk_en = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.desk_en);
    var aux_en = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.aux_en);
    mute_relay.writeHigh(false);
    desk_en.writeHigh(false);
    aux_en.writeHigh(false);

    clock_tree_hw.selectAudioMclk(mmio, cfg.initial_mclk_family, true) catch {
        return error.Cpu1AudioClockFailed;
    };

    // 2. Program CPU1 PMSAv8 non-cacheable IPC SRAM MPU region.
    const cpu1_regions = [_]ipc_layout.Pmsav8Region{
        ipc_layout.cpu1_ipc_mpu_region,
    };
    if (!hal_mmio.pmsav8_mpu.loadRegions(
        mmio,
        &cpu1_regions,
        hal_mmio.pmsav8_mpu.default_mair0,
        hal_mmio.pmsav8_mpu.default_mair1,
    )) {
        return error.MpuLoadFailed;
    }

    // 3. Verify CPU1 exclusive DMAC0 ownership for SSI1 TX (ch 1) and RX (ch 2).
    const ssi_tx = dma_channels.findDmacByName("AUDIO_SSI1_TX") orelse return error.DmaContractFailed;
    const ssi_rx = dma_channels.findDmacByName("AUDIO_SSI1_RX") orelse return error.DmaContractFailed;
    if (ssi_tx.owner != .cpu1_m33 or ssi_rx.owner != .cpu1_m33) {
        return error.DmaContractFailed;
    }

    // 4. Verify CPU0 IPC mailbox magic and publish CPU1 ready ack on cacheline 1.
    const mb_base = ipc_layout.mailbox_header.base;
    const magic_seen = mmio.read32(mb_base + @offsetOf(ipc_layout.MailboxHeader, "magic"));
    if (cfg.require_cpu0_magic and magic_seen != ipc_layout.mailbox_magic) {
        return error.Cpu1MailboxMagicMissing;
    }
    mmio.write32(mb_base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_magic_ack"), ipc_layout.mailbox_magic);
    mmio.write32(mb_base + @offsetOf(ipc_layout.MailboxHeader, "cpu1_ready"), 1);
    mmio.barrier();

    const uart_bt = bsp_bindings.HardwareSciUart.init(mmio, hal_mmio.sci.bt_channel) orelse return error.SciBindingFailed;

    return .{
        .mmio = mmio,
        .core_config = cfg.core_config,
        .mpu_loaded = true,
        .mailbox_magic_seen = magic_seen,
        .mclk_family = cfg.initial_mclk_family,
        .audio_muted = true,
        .dma_tx_channel = ssi_tx.channel,
        .dma_rx_channel = ssi_rx.channel,
        .mute_relay_pin = mute_relay,
        .desk_en_pin = desk_en,
        .aux_en_pin = aux_en,
        .xu_clk_sel_pin = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_clk_sel),
        .uart_bt = uart_bt,
    };
}

test "cold boot orchestrates CPU0 + CPU1 end-to-end with selftest, MPU, mailbox, and muted audio" {
    var hw: FakeBoardHw = .{};
    var cpu0 = try initCpu0Board(hw.bus(), .{});

    try std.testing.expectEqual(BootMode.cold_boot, cpu0.boot_mode);
    try std.testing.expect(cpu0.isReady());
    try std.testing.expect(!cpu0.isSafeMode());
    try std.testing.expectEqual(@as(?bringup.FaultReport, null), cpu0.fault_report);
    try std.testing.expectEqual(@as(u32, 1), cpu0.boot_control.total_boots);
    try std.testing.expectEqual(@as(u16, 0), cpu0.boot_control.consecutive_crash_boots);
    try std.testing.expectEqual(linker_contract.mram_app_slot_a.base, hw.vtor);
    try std.testing.expect((hw.cpacr & startup.cpacr_fpu_full_access) == startup.cpacr_fpu_full_access);
    try std.testing.expectEqual(@as(usize, 2), hw.mpu_regions_written);
    try std.testing.expect(hw.ospi_xip_enabled);
    try std.testing.expect(hw.pinHigh(gpio.power.kill_n));
    try std.testing.expectEqual(linker_contract.mram_cpu1_audio_dsp.base, hw.cpu1_initvtor);
    try std.testing.expectEqual(@as(u8, 0), hw.cpu1_waitcr);
    try std.testing.expect((hw.cpu1_actcsr & cpu_ctrl.actcsr_act) != 0);
    try std.testing.expectEqual(ipc_layout.mailbox_magic, hw.mailbox_words[0]);

    // 7/7 non-destructive selftest passes and restores SDRAM scratch verbatim.
    const st = cpu0.selftest orelse return error.TestUnexpectedResult;
    try std.testing.expect(st.allPassed());
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw.sdram_scratch);

    // Boot CPU1 audio daemon: enforces muted relay + HV rails off + DMA ch 1/2 + mailbox ack.
    const cpu1 = try initCpu1Board(hw.bus(), .{ .initial_mclk_family = .family_48k });
    try std.testing.expect(cpu1.mpu_loaded);
    try std.testing.expect(cpu1.audio_muted);
    try std.testing.expectEqual(@as(u8, 1), cpu1.dma_tx_channel);
    try std.testing.expectEqual(@as(u8, 2), cpu1.dma_rx_channel);
    try std.testing.expectEqual(ipc_layout.mailbox_magic, cpu1.mailbox_magic_seen);
    try std.testing.expect(!hw.pinHigh(gpio.audio.mute_relay_n));
    try std.testing.expect(!hw.pinHigh(gpio.audio.desk_en));
    try std.testing.expect(!hw.pinHigh(gpio.audio.aux_en));
    try std.testing.expectEqual(ipc_layout.mailbox_magic, hw.mailbox_words[8]);
    try std.testing.expectEqual(@as(u32, 1), hw.mailbox_words[9]);

    // Confirm healthy boot clears crash counter cleanly in VBTBKR.
    cpu0.confirmHealthy();
    const persisted = readBootControl(hw.bus()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 0), persisted.consecutive_crash_boots);
    try std.testing.expectEqual(@as(u32, 1), persisted.total_boots);
}

test "warm wake from Software Standby and Deep Software Standby preserves VBTBKR and NOINIT_CRASHLOG" {
    var hw: FakeBoardHw = .{
        .rstsr0 = 0,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
        .oscsf = clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf,
        .sdccr = sdram_ospi_init.sdramc.sdccr_enable_16bit,
        .sdrfen = sdram_ospi_init.sdramc.kick,
        .sdself = 1,
        .sdsr = 0x10,
    };
    var prev_ctrl: BootControlBlock = .{ .total_boots = 41, .consecutive_crash_boots = 0 };
    prev_ctrl.finalize();
    writeBootControl(hw.bus(), &prev_ctrl);

    const cpu0_sw = try initCpu0Board(hw.bus(), .{ .warm_standby_resume = true });
    try std.testing.expectEqual(BootMode.warm_wake_standby, cpu0_sw.boot_mode);
    try std.testing.expect(cpu0_sw.isReady());
    try std.testing.expectEqual(@as(u32, 42), cpu0_sw.boot_control.total_boots);
    try std.testing.expectEqual(@as(usize, 0), hw.pll_init_writes);
    try std.testing.expectEqual(@as(usize, 0), hw.sdram_init_writes);
    try std.testing.expectEqual(@as(u8, 0), hw.sdself);
    try std.testing.expectEqual(@as(?board_selftest.SelftestReport, null), cpu0_sw.selftest);

    // Deep Software Standby wake preserves VBTBKR, captures DPSIFR wake flags, clears IOKEEP.
    var deep_hw: FakeBoardHw = .{
        .rstsr0 = sysc_regs.rstsr0_dpsrstf,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
        .dpsbycr = power_modes.dpsbycr_dpsby | power_modes.dpsbycr_iokeep,
        .dpsifr = .{ 0x00, 0x01, 0x04, 0x00 },
    };
    writeBootControl(deep_hw.bus(), &prev_ctrl);

    const cpu0_deep = try initCpu0Board(deep_hw.bus(), .{});
    try std.testing.expectEqual(BootMode.warm_wake_deep_standby, cpu0_deep.boot_mode);
    try std.testing.expect(cpu0_deep.isReady());
    try std.testing.expectEqual(@as(u32, 42), cpu0_deep.boot_control.total_boots);
    try std.testing.expectEqual(@as(u32, 0x0004_0100), cpu0_deep.reset_info.packedWakeFlags());
    try std.testing.expectEqual(@as(u8, 0), deep_hw.dpsbycr);
    try std.testing.expectEqual(@as(u8, 0), deep_hw.rstsr0 & sysc_regs.rstsr0_dpsrstf);
    try std.testing.expect(deep_hw.sdram_init_writes > 0);
}

test "crash-loop safe mode preserves NOINIT_CRASHLOG + VBTBKR and skips EPD HV, CPU1, and selftest" {
    var hw: FakeBoardHw = .{
        .rstsr0 = 0,
        .rstsr1 = 0x0000_0002,
        .rstsr2 = sysc_regs.rstsr2_cwsf,
    };

    var ctrl: BootControlBlock = .{ .total_boots = 10, .consecutive_crash_boots = 2 };
    ctrl.finalize();
    writeBootControl(hw.bus(), &ctrl);

    var crash: startup.CrashRecord = .{
        .core_id = @backingInt(startup.CoreId.cpu0_m85),
        .fault_kind = @backingInt(startup.FaultKind.hard_fault),
        .boot_count = 10,
        .pc = 0x0201_2344,
        .lr = 0x0201_2301,
        .sp = 0x2001_FF80,
    };
    crash.finalize();
    startup.writeCrashRecord(hw.bus(), &crash);

    const cpu0 = try initCpu0Board(hw.bus(), .{});
    try std.testing.expectEqual(BootMode.crash_loop_safe_mode, cpu0.boot_mode);
    try std.testing.expect(cpu0.isSafeMode());
    try std.testing.expect(cpu0.isReady());
    try std.testing.expectEqual(@as(u16, 3), cpu0.boot_control.consecutive_crash_boots);
    try std.testing.expectEqual(@as(u8, 1), cpu0.boot_control.safe_mode_latched);
    try std.testing.expectEqual(@as(u32, 11), cpu0.boot_control.total_boots);

    const recovered = cpu0.prior_crash orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x0201_2344), recovered.pc);
    const rec_bus = startup.readCrashRecord(hw.bus()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x0201_2344), rec_bus.pc);

    try std.testing.expect(hw.pinHigh(gpio.power.kill_n));
    try std.testing.expect(cpu0.skipped_in_safe_mode.epd_hv);
    try std.testing.expect(cpu0.skipped_in_safe_mode.cpu1_m33);
    try std.testing.expect(cpu0.skipped_in_safe_mode.selftest);
    try std.testing.expectEqual(cpu_ctrl.waitcr_cpuwait, hw.cpu1_waitcr);
    try std.testing.expectEqual(@as(u16, 0), hw.cpu1_actcsr);
    try std.testing.expectEqual(@as(?board_selftest.SelftestReport, null), cpu0.selftest);
}

test "fatal thermal fault triggers reverse rollback and releases LTC2954 POWER_KILL_N" {
    const FaultProbes = struct {
        fn overTemp(_: ?*anyopaque, _: hal_mmio.MmioBus, _: i16) bringup.StepOutcome {
            return .{ .fault = .over_temperature_abort };
        }
        fn busStuck(_: ?*anyopaque, _: hal_mmio.MmioBus) bringup.StepOutcome {
            return .{ .fault = .i2c_bus_stuck };
        }
    };

    var hw_therm: FakeBoardHw = .{};
    driveGpio(hw_therm.bus(), gpio.camera.pwr_en, true);
    driveGpio(hw_therm.bus(), gpio.audio.desk_en, true);

    const res_therm = try initCpu0Board(hw_therm.bus(), .{
        .probes = .{ .checkThermalGate = FaultProbes.overTemp },
    });
    try std.testing.expect(!res_therm.isReady());
    try std.testing.expectEqual(bringup.Phase.safe_halted, res_therm.bringup_phase);
    const fr = res_therm.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bringup.Step.thermal_gate, fr.failed_step);
    try std.testing.expectEqual(bringup.FaultCode.over_temperature_abort, fr.fault_code);
    try std.testing.expect(fr.power_kill_released);
    try std.testing.expect(!hw_therm.pinHigh(gpio.power.kill_n));
    try std.testing.expect(!hw_therm.pinHigh(gpio.camera.pwr_en));
    try std.testing.expect(!hw_therm.pinHigh(gpio.audio.desk_en));

    var hw_i2c: FakeBoardHw = .{};
    const res_i2c = try initCpu0Board(hw_i2c.bus(), .{
        .probes = .{ .probeI2cAndIsolators = FaultProbes.busStuck },
    });
    try std.testing.expectEqual(bringup.Phase.safe_halted, res_i2c.bringup_phase);
    const fr_i2c = res_i2c.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expect(!fr_i2c.power_kill_released);
    try std.testing.expect(hw_i2c.pinHigh(gpio.power.kill_n));

    var hw_no_mb: FakeBoardHw = .{};
    try std.testing.expectError(
        error.Cpu1MailboxMagicMissing,
        initCpu1Board(hw_no_mb.bus(), .{ .require_cpu0_magic = true }),
    );
    try std.testing.expect(!hw_no_mb.pinHigh(gpio.audio.mute_relay_n));

    // 4. CPU1 release timeout rolls back CPU1 waitcr, EPD HV, 5V rail, and gated rails.
    var hw_cpu1_to: FakeBoardHw = .{};
    driveGpio(hw_cpu1_to.bus(), gpio.epd.pwrup, true);
    driveGpio(hw_cpu1_to.bus(), gpio.power.periph_5v_en, true);
    const res_cpu1_to = try initCpu0Board(hw_cpu1_to.bus(), .{
        .cpu1_vtor_addr = linker_contract.mram_cpu1_audio_dsp.base + 4, // misaligned -> cpu1_boot_timeout
    });
    try std.testing.expectEqual(bringup.Phase.safe_halted, res_cpu1_to.bringup_phase);
    const fr_cpu1 = res_cpu1_to.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bringup.FaultCode.cpu1_boot_timeout, fr_cpu1.fault_code);
    try std.testing.expectEqual(cpu_ctrl.waitcr_cpuwait, hw_cpu1_to.cpu1_waitcr);
    try std.testing.expect(!hw_cpu1_to.pinHigh(gpio.epd.pwrup));
    try std.testing.expect(!hw_cpu1_to.pinHigh(gpio.power.periph_5v_en));
}

const FakeBoardHw = struct {
    vtor: u32 = 0,
    cpacr: u32 = 0,
    mpu_ctrl: u32 = 0,
    mpu_mair0: u32 = 0,
    mpu_regions_written: usize = 0,
    rstsr0: u8 = sysc_regs.rstsr0_porf,
    rstsr1: u32 = 0,
    rstsr2: u8 = 0,
    rstsr3: u8 = 0,
    dpsifr: [4]u8 = @splat(0),
    sbycr: u8 = 0,
    dpsbycr: u8 = 0,
    vbtber: u8 = 0,
    vbtbkr: [32]u32 = @splat(0),
    oscsf: u8 = 0,
    sosccr: u8 = 1,
    somcr: u8 = 0,
    prcr: u16 = 0,
    pll_init_writes: usize = 0,
    sdccr: u8 = 0,
    sdrfen: u8 = 0,
    sdself: u8 = 0,
    sdsr: u8 = 0,
    sdram_init_writes: usize = 0,
    sdram_scratch: u32 = 0xCAFE_BABE,
    ospi_jedec_word: u32 = 0x001A_5A9D,
    ospi_xip_enabled: bool = false,
    cpu1_initvtor: u32 = 0,
    cpu1_waitcr: u8 = cpu_ctrl.waitcr_cpuwait,
    cpu1_actcsr: u16 = 0,
    riic_iccr1: [3]u8 = @splat(0),
    riic_iccr2: [3]u8 = @splat(0),
    port_state: [16]u16 = @splat(0),
    mailbox_words: [64]u32 = @splat(0),
    crashlog_words: [64]u32 = @splat(0),

    fn bus(self: *FakeBoardHw) hal_mmio.MmioBus {
        return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = onBarrier };
    }
    fn pinHigh(self: *const FakeBoardHw, sig: gpio.Signal) bool {
        return ((self.port_state[sig.port.bank] >> sig.port.pin) & 1) != 0;
    }
    fn wordSlice(s: *FakeBoardHw, addr: usize) ?*u32 {
        const vb = sysc_regs.base + sysc_regs.off_vbtbkr0;
        if (addr >= vb and addr < vb + 128) return &s.vbtbkr[(addr - vb) / 4];
        if (addr >= ipc_layout.mailbox_header.base and addr < ipc_layout.mailbox_header.base + 256)
            return &s.mailbox_words[(addr - ipc_layout.mailbox_header.base) / 4];
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes)
            return &s.crashlog_words[(addr - startup.crashlog_base_addr) / 4];
        return null;
    }
    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        const sb = sysc_regs.base;
        const sd = sdram_ospi_init.sdramc;
        return switch (addr) {
            sb + sysc_regs.off_rstsr0 => s.rstsr0,
            sb + sysc_regs.off_rstsr2 => s.rstsr2,
            sb + sysc_regs.off_rstsr3 => s.rstsr3,
            sb + sysc_regs.off_dpsifr[0] => s.dpsifr[0],
            sb + sysc_regs.off_dpsifr[1] => s.dpsifr[1],
            sb + sysc_regs.off_dpsifr[2] => s.dpsifr[2],
            sb + sysc_regs.off_dpsifr[3] => s.dpsifr[3],
            sb + power_modes.off_sbycr => s.sbycr,
            sb + power_modes.off_dpsbycr => s.dpsbycr,
            sb + sysc_regs.off_vbtber => s.vbtber,
            sb + clock_tree_hw.off_oscsf => s.oscsf,
            sb + clock_tree_hw.off_sosccr => s.sosccr,
            sb + clock_tree_hw.off_somcr => s.somcr,
            sd.base + sd.off_sdccr => s.sdccr,
            sd.base + sd.off_sdrfen => s.sdrfen,
            sd.base + sd.off_sdsr => s.sdsr,
            cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr => s.cpu1_waitcr,
            else => blk: {
                for (0..3) |ch| {
                    const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
                    if (addr == rb + hal_mmio.riic.off_iccr1) break :blk s.riic_iccr1[ch];
                    if (addr == rb + hal_mmio.riic.off_iccr2) break :blk s.riic_iccr2[ch];
                }
                break :blk 0;
            },
        };
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        const sb = sysc_regs.base;
        const sd = sdram_ospi_init.sdramc;
        switch (addr) {
            sb + sysc_regs.off_rstsr0 => s.rstsr0 = val,
            sb + sysc_regs.off_rstsr2 => s.rstsr2 = val,
            sb + sysc_regs.off_dpsifr[0] => s.dpsifr[0] = val,
            sb + sysc_regs.off_dpsifr[1] => s.dpsifr[1] = val,
            sb + sysc_regs.off_dpsifr[2] => s.dpsifr[2] = val,
            sb + sysc_regs.off_dpsifr[3] => s.dpsifr[3] = val,
            sb + power_modes.off_sbycr => s.sbycr = val,
            sb + power_modes.off_dpsbycr => s.dpsbycr = val,
            sb + sysc_regs.off_vbtber => s.vbtber = val,
            sb + clock_tree_hw.off_mosccr => {
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_moscsf else s.oscsf &= ~clock_tree_hw.oscsf_moscsf;
            },
            sb + clock_tree_hw.off_pllcr => {
                s.pll_init_writes += 1;
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_pll1sf else s.oscsf &= ~clock_tree_hw.oscsf_pll1sf;
            },
            sb + clock_tree_hw.off_sosccr => s.sosccr = val,
            sb + clock_tree_hw.off_somcr => s.somcr = val,
            sd.base + sd.off_sdccr => {
                s.sdccr = val;
                s.sdram_init_writes += 1;
            },
            sd.base + sd.off_sdrfen => s.sdrfen = val,
            sd.base + sd.off_sdself => {
                s.sdself = val;
                if (val != 0) s.sdsr |= 0x10 else s.sdsr &= ~@as(u8, 0x10);
            },
            cpu_ctrl.base + cpu_ctrl.off_cpu1_waitcr => s.cpu1_waitcr = val & cpu_ctrl.waitcr_cpuwait,
            else => for (0..3) |ch| {
                const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
                if (addr == rb + hal_mmio.riic.off_iccr1) s.riic_iccr1[ch] = val;
                if (addr == rb + hal_mmio.riic.off_iccr2) s.riic_iccr2[ch] = val;
            },
        }
    }
    fn r16(ptr: *anyopaque, addr: usize) u16 {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        return if (addr == cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr) s.cpu1_actcsr else 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        if (addr == sysc_regs.base + power_modes.off_prcr) s.prcr = val;
        if (addr == cpu_ctrl.base + cpu_ctrl.off_cpu1_actcsr and val == cpu_ctrl.actcsr_key_actreq) s.cpu1_actcsr |= cpu_ctrl.actcsr_act;
    }
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        if (s.wordSlice(addr)) |slot| return slot.*;
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            if ((rel % hal_mmio.port_io.port_stride) == hal_mmio.port_io.off_pcntr2) return @as(u32, s.port_state[rel / hal_mmio.port_io.port_stride]);
        }
        return switch (addr) {
            startup.scb_vtor_addr => s.vtor,
            startup.scb_cpacr_addr => s.cpacr,
            sysc_regs.base + sysc_regs.off_rstsr1 => s.rstsr1,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0 => s.ospi_jedec_word,
            memory_map.sdram.base + 0x0010_0000 => s.sdram_scratch,
            else => 0,
        };
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const s: *FakeBoardHw = @ptrCast(@alignCast(ptr));
        if (s.wordSlice(addr)) |slot| {
            slot.* = val;
            return;
        }
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            if ((rel % hal_mmio.port_io.port_stride) == hal_mmio.port_io.off_pcntr3) {
                const bank = rel / hal_mmio.port_io.port_stride;
                s.port_state[bank] = (s.port_state[bank] | @as(u16, @truncate(val))) & ~@as(u16, @truncate(val >> 16));
            }
            return;
        }
        switch (addr) {
            startup.scb_vtor_addr => s.vtor = val,
            startup.scb_cpacr_addr => s.cpacr = val,
            hal_mmio.pmsav8_mpu.base_addr + hal_mmio.pmsav8_mpu.off_ctrl => s.mpu_ctrl = val,
            hal_mmio.pmsav8_mpu.base_addr + hal_mmio.pmsav8_mpu.off_mair0 => s.mpu_mair0 = val,
            hal_mmio.pmsav8_mpu.base_addr + hal_mmio.pmsav8_mpu.off_rlar => s.mpu_regions_written += 1,
            memory_map.sdram.base + 0x0010_0000 => s.sdram_scratch = val,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cmctlch1 => s.ospi_xip_enabled = (val & sdram_ospi_init.nor_xip.cmctl_xipen) != 0,
            cpu_ctrl.base + cpu_ctrl.off_cpu1_initvtor => s.cpu1_initvtor = val,
            else => {},
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "VBTBKR words 0..5 stay strictly disjoint from RTC backup slots 8..23 and deep wake clears DPSIFR4..5" {
    // Compile-time contract: BootControlBlock occupies words 0..5 (bytes 0..23), disjoint from words 8..23 (bytes 32..95).
    comptime {
        const bcb_words = @sizeOf(BootControlBlock) / 4;
        if (bcb_words != 6) @compileError("BootControlBlock must occupy VBTBKR words 0..5");
    }

    var hw: FakeBoardHw = .{};
    // Seed VBTBKR words 6..31 (including RTC A/B backup slots 8..23) with sentinel words.
    for (6..hw.vbtbkr.len) |idx| {
        hw.vbtbkr[idx] = 0xA500_0000 | @as(u32, @intCast(idx));
    }

    // Zero crash_loop_threshold must clamp to >= 1 so a healthy cold boot never enters safe mode.
    var cpu0 = try initCpu0Board(hw.bus(), .{ .crash_loop_threshold = 0 });
    try std.testing.expectEqual(BootMode.cold_boot, cpu0.boot_mode);
    try std.testing.expect(!cpu0.isSafeMode());
    cpu0.confirmHealthy();

    // Corrupt VBTBKR[0..5] CRC must reset cleanly without touching VBTBKR[6..31].
    hw.vbtbkr[2] ^= 0x00FF_0000;
    try std.testing.expectEqual(@as(?BootControlBlock, null), readBootControl(hw.bus()));
    const cpu0_reinit = try initCpu0Board(hw.bus(), .{});
    try std.testing.expectEqual(@as(u32, 1), cpu0_reinit.boot_control.total_boots);

    // Every word in VBTBKR[6..31] (especially RTC backup slots 8..23) must remain bit-exact.
    for (6..hw.vbtbkr.len) |idx| {
        try std.testing.expectEqual(@as(u32, 0xA500_0000 | @as(u32, @intCast(idx))), hw.vbtbkr[idx]);
    }

    // Startup validation failures abort early before mutating board handles.
    var bad_cfg: Cpu0InitConfig = .{};
    bad_cfg.core_config.vtor_addr += 4;
    try std.testing.expectError(error.StartupFailed, initCpu0Board(hw.bus(), bad_cfg));

    // Re-init idempotency on CPU1 with require_cpu0_magic=false and repeated init.
    const c1_a = try initCpu1Board(hw.bus(), .{ .require_cpu0_magic = false });
    const c1_b = try initCpu1Board(hw.bus(), .{ .require_cpu0_magic = true });
    try std.testing.expectEqual(c1_a.dma_tx_channel, c1_b.dma_tx_channel);
    try std.testing.expectEqual(c1_a.dma_rx_channel, c1_b.dma_rx_channel);

    // Deep wake clears all 6 DPSIFR registers including DPSIFR4 (IRQ20 cover) and DPSIFR5 (IRQ29 power button).
    const DpsifrSpy = struct {
        cleared_mask: u8 = 0,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0xFF;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            for (power_modes.off_dpsifr, 0..) |off, i| {
                if (addr == sysc_regs.base + off and val == 0) self.cleared_mask |= (@as(u8, 1) << @intCast(i));
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };
    var spy: DpsifrSpy = .{};
    clearLpmWakeState(spy.bus(), true);
    try std.testing.expectEqual(@as(u8, 0b11_1111), spy.cleared_mask);
}
