//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cross-subsystem Power, Thermal, RTC, Diagnostics & Board-Init E2E suite.
//! Wires real implementations across:
//! - `fw_drv_power` Phase 4 (`BrownoutThermalFsm`, `SocAgingModel`, `WakeArbitrator`,
//!   `auditSleepLeakBudget`, `ShippingModeFsm`, `Bq25798`, `Max17261`, `Ltc2954`, `PowerTreeSequencer`)
//! - `fw_os_diagnostics` Phase 3 (`ThermalTelemetry`, `BootTimingLedger`,
//!   `ResetReasonCounters`, `WatchdogMarginScorer`, `DefaultFlightRecorder`, `support_bundle`)
//! - `fw_drv_rtc` Phase 2 (`BackupSramStore`, `MonotonicSntpGuard`, `dst_engine`, `Ra8Rtc`)
//! - `board` (`src/board/board_init.zig` -- `initCpu0Board`, `BootControlBlock`, `VBTBKR[0..5]`
//!   vs `VBTBKR[8..23]` non-overlap, abnormal-reset crash-loop Safe Mode)

const std = @import("std");
const pwr = @import("fw_drv_power");
const diag = @import("fw_os_diagnostics");
const rtc = @import("fw_drv_rtc");
const board = @import("board");

const bq25798 = pwr.bq25798;
const max17261 = pwr.max17261;
const tps25751s = pwr.tps25751s;
const tmp1075 = pwr.tmp1075;
const ltc2954 = pwr.ltc2954;
const power_tree = pwr.power_tree;
const bt_fsm = pwr.brownout_thermal_fsm;
const soc_model = pwr.soc_aging_model;
const sleep_wake = pwr.sleep_wake;
const ship_mode = pwr.shipping_mode;

const bi = board.board_init;
const hal_mmio = board.hal_mmio;
const power_modes = board.power_modes;
const clock_tree_hw = board.clock_tree_hw;
const sdram_ospi_init = board.sdram_ospi_init;
const startup = board.startup;
const gpio = board.gpio;
const ipc_layout = board.ipc_layout;
const memory_map = board.memory_map;

/// Unified fake RA8P1 hardware bus sharing ONE `vbtbkr: [32]u32` backing store
/// between `board.board_init` (`VBTBKR[0..5]`) and `fw_drv_rtc.BackupSramStore`
/// (`VBTBKR[8..23]`), proving zero register-file overlap across resets.
const SharedBoardHw = struct {
    vtor: u32 = 0,
    cpacr: u32 = 0,
    mpu_ctrl: u32 = 0,
    mpu_mair0: u32 = 0,
    mpu_regions_written: usize = 0,
    rstsr0: u8 = bi.sysc_regs.rstsr0_porf,
    rstsr1: u32 = 0,
    rstsr2: u8 = 0,
    rstsr3: u8 = 0,
    dpsifr: [4]u8 = @splat(0),
    sbycr: u8 = 0,
    dpsbycr: u8 = 0,
    vbtber: u8 = 0,
    vbtbpsr: u8 = 0,
    vbtbkr: [32]u32 = @splat(0),
    oscsf: u8 = 0,
    sosccr: u8 = 1,
    somcr: u8 = 0,
    prcr: u16 = 0,
    sdccr: u8 = 0,
    sdrfen: u8 = 0,
    sdself: u8 = 0,
    sdsr: u8 = 0,
    sdram_scratch: u32 = 0xCAFE_BABE,
    ospi_jedec_word: u32 = 0x001A_5A9D,
    ospi_xip_enabled: bool = false,
    cpu1_initvtor: u32 = 0,
    cpu1_waitcr: u8 = bi.cpu_ctrl.waitcr_cpuwait,
    cpu1_actcsr: u16 = 0,
    riic_iccr1: [3]u8 = @splat(0),
    riic_iccr2: [3]u8 = @splat(0),
    port_state: [16]u16 = @splat(0),
    mailbox_words: [64]u32 = @splat(0),
    crashlog_words: [64]u32 = @splat(0),

    fn mmioBus(self: *SharedBoardHw) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = onBarrier,
        };
    }

    fn syscRegBus(self: *SharedBoardHw) rtc.bus.RegBus {
        const vt = struct {
            fn rbRead8(ctx: *anyopaque, off: usize) rtc.bus.Error!u8 {
                return r8(ctx, bi.sysc_regs.base + off);
            }
            fn rbWrite8(ctx: *anyopaque, off: usize, val: u8) rtc.bus.Error!void {
                w8(ctx, bi.sysc_regs.base + off, val);
            }
            fn rbRead16(ctx: *anyopaque, off: usize) rtc.bus.Error!u16 {
                return r16(ctx, bi.sysc_regs.base + off);
            }
            fn rbWrite16(ctx: *anyopaque, off: usize, val: u16) rtc.bus.Error!void {
                w16(ctx, bi.sysc_regs.base + off, val);
            }
            fn rbRead32(ctx: *anyopaque, off: usize) rtc.bus.Error!u32 {
                return r32(ctx, bi.sysc_regs.base + off);
            }
            fn rbWrite32(ctx: *anyopaque, off: usize, val: u32) rtc.bus.Error!void {
                w32(ctx, bi.sysc_regs.base + off, val);
            }
            const table: rtc.bus.RegBus.VTable = .{
                .read8 = rbRead8,
                .write8 = rbWrite8,
                .read16 = rbRead16,
                .write16 = rbWrite16,
                .read32 = rbRead32,
                .write32 = rbWrite32,
            };
        };
        return .{ .ptr = self, .vtable = &vt.table };
    }

    fn wordSlice(s: *SharedBoardHw, addr: usize) ?*u32 {
        const vb = bi.sysc_regs.base + bi.sysc_regs.off_vbtbkr0;
        if (addr >= vb and addr < vb + 128) return &s.vbtbkr[(addr - vb) / 4];
        if (addr >= ipc_layout.mailbox_header.base and addr < ipc_layout.mailbox_header.base + 256)
            return &s.mailbox_words[(addr - ipc_layout.mailbox_header.base) / 4];
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes)
            return &s.crashlog_words[(addr - startup.crashlog_base_addr) / 4];
        return null;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const s: *SharedBoardHw = @ptrCast(@alignCast(ptr));
        const sb = bi.sysc_regs.base;
        const sd = sdram_ospi_init.sdramc;
        return switch (addr) {
            sb + bi.sysc_regs.off_rstsr0 => s.rstsr0,
            sb + bi.sysc_regs.off_rstsr2 => s.rstsr2,
            sb + bi.sysc_regs.off_rstsr3 => s.rstsr3,
            sb + bi.sysc_regs.off_dpsifr[0] => s.dpsifr[0],
            sb + bi.sysc_regs.off_dpsifr[1] => s.dpsifr[1],
            sb + bi.sysc_regs.off_dpsifr[2] => s.dpsifr[2],
            sb + bi.sysc_regs.off_dpsifr[3] => s.dpsifr[3],
            sb + power_modes.off_sbycr => s.sbycr,
            sb + power_modes.off_dpsbycr => s.dpsbycr,
            sb + bi.sysc_regs.off_vbtber => s.vbtber,
            sb + rtc.rtc.regs.off_vbtbpsr => s.vbtbpsr,
            sb + clock_tree_hw.off_oscsf => s.oscsf,
            sb + clock_tree_hw.off_sosccr => s.sosccr,
            sb + clock_tree_hw.off_somcr => s.somcr,
            sd.base + sd.off_sdccr => s.sdccr,
            sd.base + sd.off_sdrfen => s.sdrfen,
            sd.base + sd.off_sdsr => s.sdsr,
            bi.cpu_ctrl.base + bi.cpu_ctrl.off_cpu1_waitcr => s.cpu1_waitcr,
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
        const s: *SharedBoardHw = @ptrCast(@alignCast(ptr));
        const sb = bi.sysc_regs.base;
        const sd = sdram_ospi_init.sdramc;
        switch (addr) {
            sb + bi.sysc_regs.off_rstsr0 => s.rstsr0 = val,
            sb + bi.sysc_regs.off_rstsr2 => s.rstsr2 = val,
            sb + bi.sysc_regs.off_dpsifr[0] => s.dpsifr[0] = val,
            sb + bi.sysc_regs.off_dpsifr[1] => s.dpsifr[1] = val,
            sb + bi.sysc_regs.off_dpsifr[2] => s.dpsifr[2] = val,
            sb + bi.sysc_regs.off_dpsifr[3] => s.dpsifr[3] = val,
            sb + power_modes.off_sbycr => s.sbycr = val,
            sb + power_modes.off_dpsbycr => s.dpsbycr = val,
            sb + bi.sysc_regs.off_vbtber => s.vbtber = val,
            sb + rtc.rtc.regs.off_vbtbpsr => s.vbtbpsr = val,
            sb + clock_tree_hw.off_mosccr => {
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_moscsf else s.oscsf &= ~clock_tree_hw.oscsf_moscsf;
            },
            sb + clock_tree_hw.off_pllcr => {
                if (val == 0) s.oscsf |= clock_tree_hw.oscsf_pll1sf else s.oscsf &= ~clock_tree_hw.oscsf_pll1sf;
            },
            sb + clock_tree_hw.off_sosccr => s.sosccr = val,
            sb + clock_tree_hw.off_somcr => s.somcr = val,
            sd.base + sd.off_sdccr => s.sdccr = val,
            sd.base + sd.off_sdrfen => s.sdrfen = val,
            sd.base + sd.off_sdself => {
                s.sdself = val;
                if (val != 0) s.sdsr |= 0x10 else s.sdsr &= ~@as(u8, 0x10);
            },
            bi.cpu_ctrl.base + bi.cpu_ctrl.off_cpu1_waitcr => s.cpu1_waitcr = val & bi.cpu_ctrl.waitcr_cpuwait,
            else => for (0..3) |ch| {
                const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
                if (addr == rb + hal_mmio.riic.off_iccr1) s.riic_iccr1[ch] = val;
                if (addr == rb + hal_mmio.riic.off_iccr2) s.riic_iccr2[ch] = val;
            },
        }
    }

    fn r16(ptr: *anyopaque, addr: usize) u16 {
        const s: *SharedBoardHw = @ptrCast(@alignCast(ptr));
        if (addr == bi.cpu_ctrl.base + bi.cpu_ctrl.off_cpu1_actcsr) return s.cpu1_actcsr;
        if (addr == bi.sysc_regs.base + power_modes.off_prcr) return s.prcr;
        return 0;
    }

    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const s: *SharedBoardHw = @ptrCast(@alignCast(ptr));
        if (addr == bi.sysc_regs.base + power_modes.off_prcr) s.prcr = val;
        if (addr == bi.cpu_ctrl.base + bi.cpu_ctrl.off_cpu1_actcsr and val == bi.cpu_ctrl.actcsr_key_actreq) {
            s.cpu1_actcsr |= bi.cpu_ctrl.actcsr_act;
        }
    }

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const s: *SharedBoardHw = @ptrCast(@alignCast(ptr));
        if (s.wordSlice(addr)) |slot| return slot.*;
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            if ((rel % hal_mmio.port_io.port_stride) == hal_mmio.port_io.off_pcntr2) {
                return @as(u32, s.port_state[rel / hal_mmio.port_io.port_stride]);
            }
        }
        return switch (addr) {
            startup.scb_vtor_addr => s.vtor,
            startup.scb_cpacr_addr => s.cpacr,
            bi.sysc_regs.base + bi.sysc_regs.off_rstsr1 => s.rstsr1,
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0 => s.ospi_jedec_word,
            memory_map.sdram.base + 0x0010_0000 => s.sdram_scratch,
            else => 0,
        };
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const s: *SharedBoardHw = @ptrCast(@alignCast(ptr));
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
            hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cmctlch1 => {
                s.ospi_xip_enabled = (val & sdram_ospi_init.nor_xip.cmctl_xipen) != 0;
            },
            bi.cpu_ctrl.base + bi.cpu_ctrl.off_cpu1_initvtor => s.cpu1_initvtor = val,
            else => {},
        }
    }

    fn onBarrier(_: *anyopaque) void {}
};

fn pdContract20v3a() tps25751s.Contract {
    return .{
        .mode = .app,
        .attached = true,
        .role = .sink,
        .pd_active = true,
        .voltage_mv = 20_000,
        .current_ma = 3000,
        .power_mw = 60_000,
        .profile = .v20,
        .desktop_amp_capable = true,
    };
}

fn chargerStatus(vindpm: bool) bq25798.Status {
    return .{
        .iindpm_active = false,
        .vindpm_active = vindpm,
        .watchdog_expired = false,
        .power_good = !vindpm,
        .ac2_present = false,
        .ac1_present = true,
        .vbus_present = true,
        .charge_state = .fast_cc,
        .vbus_type = .usb_cdp,
    };
}

test "e2e 1: PD brownout voltage fallback, BQ25798 apply, droop histogram, thermal trend, and flight recorder" {
    var i2c_mock = pwr.mock.MockI2c{};
    const chg_dev = i2c_mock.addDevice(bq25798.default_addr);
    chg_dev.regs[bq25798.reg.charger_control_0] = 0x20;
    var ce_pin = pwr.mock.MockGpio{ .level = .low };
    const chg = pwr.Bq25798.init(i2c_mock.interface(), bq25798.default_addr, ce_pin.interface());

    var fsm = try pwr.BrownoutThermalFsm.init(.{
        .base_charge_current_ma = 1000,
        .base_input_current_ma = 3000,
        .charge_step_ma = 500,
        .input_step_ma = 500,
        .pd_downgrade_after_steps = 3,
        .step_interval_ms = 500,
        .recovery_dwell_ms = 2000,
    });
    var therm = diag.ThermalTelemetry.init(.{});
    var recorder = diag.DefaultFlightRecorder{};

    // Nominal 20V/3A operation allows desktop amp and full 1A charge.
    const d0 = fsm.step(.{
        .timestamp_ms = 1_000,
        .charger_status = chargerStatus(false),
        .charger_adc = .{ .ibus_ma = 1200, .ibat_ma = 1000, .vbus_mv = 20_000, .vbat_mv = 7700, .vsys_mv = 7750, .tdie_deci_c = 400 },
        .pd_contract = pdContract20v3a(),
        .enclosure_temp_milli_c = 30_000,
    });
    try std.testing.expectEqual(bt_fsm.FsmState.normal, d0.state);
    try std.testing.expect(d0.desktop_amp_allowed);
    try pwr.BrownoutThermalFsm.applyToCharger(chg, d0);
    try therm.recordZone(.charger_ic, 1_000, 40_000);
    _ = therm.recordRail(.vsys_2s, 7750, 7750);

    // 3 brownout steps under VINDPM + VBUS sag -> shed charge -> shed input -> PD fallback 20V -> 15V.
    const ts_steps = [_]u64{ 2_000, 2_600, 3_200 };
    var last_dec = d0;
    for (ts_steps) |ts| {
        last_dec = fsm.step(.{
            .timestamp_ms = ts,
            .charger_status = chargerStatus(true),
            .charger_adc = .{ .ibus_ma = 2800, .ibat_ma = 500, .vbus_mv = 17_400, .vbat_mv = 7600, .vsys_mv = 7100, .tdie_deci_c = 880 },
            .pd_contract = pdContract20v3a(),
            .enclosure_temp_milli_c = 44_000,
        });
        try pwr.BrownoutThermalFsm.applyToCharger(chg, last_dec);
        const droop = therm.recordRail(.vsys_2s, 7750, 7100);
        try std.testing.expect(droop == .brownout_ge_500mv or droop == .severe_300_500mv);
        try therm.recordZone(.charger_ic, ts, 88_000);
    }

    try std.testing.expectEqual(bt_fsm.FsmState.input_brownout_shed, last_dec.state);
    try std.testing.expect(!last_dec.desktop_amp_allowed);
    try std.testing.expect(last_dec.request_pd_fallback);
    try std.testing.expectEqual(tps25751s.VoltageProfile.v15, last_dec.recommended_pd_profile);
    try std.testing.expectEqual(@as(u16, 2500), last_dec.input_current_ma);
    try std.testing.expect(therm.droop.totalBrownouts() >= 3);
    try std.testing.expectEqual(diag.ThermalZone.charger_ic, therm.hottestZone().zone);

    _ = recorder.record(3_200, .power, .warn, 0x0101, 15_000, "PD brownout fallback 20V->15V");

    // Wet-port fault forces HIZ and disables charging immediately.
    var wet = pdContract20v3a();
    wet.faults.wet_port = true;
    wet.desktop_amp_capable = false;
    const d_wet = fsm.step(.{
        .timestamp_ms = 4_000,
        .charger_status = chargerStatus(false),
        .charger_adc = .{ .ibus_ma = 0, .ibat_ma = -120, .vbus_mv = 5000, .vbat_mv = 7600, .vsys_mv = 7600, .tdie_deci_c = 420 },
        .pd_contract = wet,
    });
    try std.testing.expectEqual(bt_fsm.FsmState.pd_fault_hiz, d_wet.state);
    try std.testing.expect(d_wet.enter_hiz);
    try pwr.BrownoutThermalFsm.applyToCharger(chg, d_wet);
    try std.testing.expect((chg_dev.regs[bq25798.reg.charger_control_0] & (1 << 2)) != 0);
    try std.testing.expectEqual(pwr.GpioLevel.high, ce_pin.level);
    _ = recorder.record(4_000, .power, .critical, 0x0102, 5_000, "USB-C wet-port HIZ");

    // Verify flight recorder CRC-32 'FLR1' snapshot round-trip.
    var snap_buf: [4096]u8 = undefined;
    const written = try recorder.encodeSnapshot(&snap_buf);
    const decoded = try diag.DefaultFlightRecorder.decodeSnapshot(snap_buf[0..written], .{});
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
}

test "e2e 2: MAX17261 telemetry feeds SocAgingModel drift, relaxed-OCV anchor, and SAGM CRC-32 persistence" {
    var i2c_mock = pwr.mock.MockI2c{};
    const fg_dev = i2c_mock.addDevice(max17261.default_addr);
    fg_dev.word16_mode = true;
    fg_dev.setReg16Le(max17261.reg.status, 0);
    fg_dev.setReg16Le(max17261.reg.rep_soc, 80 << 8);
    fg_dev.setReg16Le(max17261.reg.rep_cap, 5600);
    fg_dev.setReg16Le(max17261.reg.full_cap_rep, 7000);
    fg_dev.setReg16Le(max17261.reg.vcell, 51_072); // ~3990 mV/cell -> 7980 mV 2S
    fg_dev.setReg16Le(max17261.reg.avg_vcell, 51_072);
    fg_dev.setReg16Le(max17261.reg.current, 0);
    fg_dev.setReg16Le(max17261.reg.avg_current, 0);
    fg_dev.setReg16Le(max17261.reg.temp, 25 << 8);
    fg_dev.setReg16Le(max17261.reg.tte, 0xFFFF);
    fg_dev.setReg16Le(max17261.reg.ttf, 0xFFFF);

    const fg = try pwr.Max17261.init(i2c_mock.interface(), max17261.default_addr, 10, 2);
    var model = try pwr.SocAgingModel.init(.{
        .design_cap_mah = 3500,
        .baseline_ir_mohm = 90,
        .rest_current_ma = 25,
        .rest_dwell_ms = 600_000,
        .max_ocv_correction_permille = 40,
    }, 800);

    const t0 = try fg.readTelemetry();
    _ = model.update(0, t0);

    // Heavy discharge for 1h (-1750 mA) with drifted fuel-gauge rep_soc (38% vs 30% coulomb).
    var t1 = t0;
    t1.current_ma = -1750;
    t1.pack_mv = 7550;
    t1.cell_mv = 3775;
    t1.soc_pct = 38;
    t1.soc_permille = 380;
    const r_dis = model.update(3_600_000, t1);
    try std.testing.expectEqual(@as(u16, 300), r_dis.coulomb_soc_permille);
    try std.testing.expectEqual(@as(i16, -80), r_dis.gauge_drift_permille);
    try std.testing.expect(r_dis.recalibration_recommended);
    try std.testing.expectEqual(@as(u32, 50), r_dis.efc_centi);
    try std.testing.expect(r_dis.dc_ir_mohm > 90);

    // Relax pack at -10 mA, 3990 mV/cell (OCV = 800 permille) for 600s -> bounded +40 permille nudge.
    var t_rest = t0;
    t_rest.current_ma = -10;
    t_rest.cell_mv = 3990;
    t_rest.pack_mv = 7980;
    _ = model.update(3_601_000, t_rest);
    const r_ocv = model.update(4_201_000, t_rest);
    try std.testing.expectEqual(@as(?u16, 800), r_ocv.ocv_soc_permille);
    try std.testing.expect(r_ocv.coulomb_soc_permille >= 338 and r_ocv.coulomb_soc_permille <= 342);

    // Persist 'SAGM' CRC-32 snapshot across simulated deep sleep and reject tampering.
    const raw_snap = model.toSnapshot().toBytes();
    const decoded = try soc_model.Snapshot.fromBytes(raw_snap);
    const restored = try pwr.SocAgingModel.restoreFromSnapshot(.{ .design_cap_mah = 3500, .baseline_ir_mohm = 90 }, decoded);
    try std.testing.expectEqual(model.computeSohPermille(), restored.computeSohPermille());
    try std.testing.expectEqual(model.equivalentFullCyclesCenti(), restored.equivalentFullCyclesCenti());

    var corrupt = raw_snap;
    corrupt[16] ^= 0x80;
    try std.testing.expectError(soc_model.Error.CorruptSnapshot, soc_model.Snapshot.fromBytes(corrupt));
}

test "e2e 3: 25-rail deep-sleep leak audit, wake-storm suppression, and two-step safe shipping mode" {
    var clk = pwr.mock.MockClock{};
    var pwr_btn = pwr.mock.MockGpio{ .level = .high };
    var pwr_kill = pwr.mock.MockGpio{ .level = .low };
    var pwr_ctrl = try pwr.Ltc2954.init(pwr_btn.interface(), pwr_kill.interface(), clk.interface(), .{});
    var main_en = pwr.mock.MockGpio{};
    var wifi_en = pwr.mock.MockGpio{};

    var seq = pwr.PowerTreeSequencer.init(.{
        .main_pwr_en = main_en.interface(),
        .wifi_pwr_en = wifi_en.interface(),
    }, clk.interface());
    try seq.bootCoreSequence(&pwr_ctrl);

    // Core rails only -> passes Rev 1.1 deep_sleep 2000 uA leak budget.
    const clean_audit = sleep_wake.auditSleepLeakBudget(seq, .deep_sleep, 0, 3500, 7680);
    try std.testing.expect(clean_audit.allowed);
    try std.testing.expectEqual(@as(u8, 0), clean_audit.offending_rail_count);

    // Energizing Wi-Fi radio blocks deep_sleep AND blocks safe shipping mode.
    try seq.enableRail(.v3v3_radio);
    const dirty_audit = sleep_wake.auditSleepLeakBudget(seq, .deep_sleep, 0, 3500, 7680);
    try std.testing.expect(!dirty_audit.allowed);
    try std.testing.expectEqual(@as(u8, 1), dirty_audit.offending_rail_count);
    try std.testing.expect(!ship_mode.highPowerRailsAreOff(seq));

    // Wake-storm suppression mutes noisy touch_irq but NEVER masks critical_fault or power_button.
    var arb = try pwr.WakeArbitrator.init(.{
        .storm_window_ms = 10_000,
        .max_wakes_per_window = 3,
        .storm_cooldown_ms = 60_000,
    });
    const touch_mask = sleep_wake.WakeMask.none.with(.touch_irq);
    _ = arb.arbitrate(1_000, touch_mask, .eink_standby, 50, false, false);
    _ = arb.arbitrate(2_000, touch_mask, .eink_standby, 50, false, false);
    const storm = arb.arbitrate(3_000, touch_mask, .eink_standby, 50, false, false);
    try std.testing.expect(storm.storm_triggered);
    try std.testing.expect(arb.isSourceStormMuted(.touch_irq, 4_000));
    try std.testing.expectEqual(@as(?sleep_wake.WakeSource, null), arb.arbitrate(5_000, touch_mask, .eink_standby, 50, false, false).winner);

    const crit_and_touch = touch_mask.with(.critical_fault);
    try std.testing.expectEqual(@as(?sleep_wake.WakeSource, .critical_fault), arb.arbitrate(6_000, crit_and_touch, .deep_sleep, 4, true, false).winner);

    // Two-step safe shipping mode refuses active Wi-Fi rail, then succeeds cleanly once disabled.
    var i2c_mock = pwr.mock.MockI2c{};
    const chg_dev = i2c_mock.addDevice(bq25798.default_addr);
    chg_dev.regs[bq25798.reg.charger_control_0] = 0x20;
    chg_dev.regs[ship_mode.bq25798_reg_charger_control_2] = 0x40;
    var ce_pin = pwr.mock.MockGpio{ .level = .low };
    const chg = pwr.Bq25798.init(i2c_mock.interface(), bq25798.default_addr, ce_pin.interface());

    var ship = try pwr.ShippingModeFsm.init(.{ .use_10s_grace_delay = true });
    const safe_tel: max17261.Telemetry = .{
        .soc_pct = 50,
        .soc_permille = 500,
        .remaining_mah = 1750,
        .full_cap_mah = 3500,
        .cell_mv = 3840,
        .avg_cell_mv = 3840,
        .pack_mv = 7680,
        .current_ma = -15,
        .avg_current_ma = -15,
        .temp_milli_c = 24_000,
        .tte_seconds = null,
        .ttf_seconds = null,
        .por_detected = false,
    };

    try std.testing.expectError(ship_mode.Error.PreconditionFailed, ship.requestShipMode(.{
        .timestamp_ms = 10_000,
        .vbus_present = false,
        .telemetry = safe_tel,
        .fs_synced = true,
        .gauge_params_saved = true,
        .high_power_rails_off = ship_mode.highPowerRailsAreOff(seq),
    }));
    try std.testing.expectEqual(ship_mode.AbortReason.high_power_rails_active, ship.last_abort);
    try ship.resetAfterAbort();

    try seq.disableRail(.v3v3_radio);
    try std.testing.expect(ship_mode.highPowerRailsAreOff(seq));

    const ship_in: ship_mode.PreconditionInput = .{
        .timestamp_ms = 11_000,
        .vbus_present = false,
        .telemetry = safe_tel,
        .fs_synced = true,
        .gauge_params_saved = true,
        .high_power_rails_off = ship_mode.highPowerRailsAreOff(seq),
    };
    try ship.requestShipMode(ship_in);
    try ship.commitShipMode(ship.cfg.confirm_token, ship_in, chg, &pwr_ctrl);
    try std.testing.expectEqual(ship_mode.State.ship_armed, ship.currentState());
    try std.testing.expectEqual(@as(u8, 0x44), chg_dev.regs[ship_mode.bq25798_reg_charger_control_2]);
    try std.testing.expectEqual(pwr.GpioLevel.high, ce_pin.level);
    try std.testing.expect(pwr_ctrl.isKillLatched());
}

test "e2e 4: VBTBKR[0..5] board_init BootControlBlock and VBTBKR[8..23] fw_drv_rtc BackupSramStore non-overlap" {
    var hw: SharedBoardHw = .{};
    // Seed guard canary in unused words VBTBKR[6..7] and VBTBKR[24..31].
    hw.vbtbkr[6] = 0xA5A5_5A5A;
    hw.vbtbkr[7] = 0x5A5A_A5A5;
    hw.vbtbkr[24] = 0xDEAD_C0DE;

    const mmio = hw.mmioBus();
    const rtc_store = rtc.BackupSramStore.init(hw.syscRegBus());

    // 1. Cold boot writes BootControlBlock into VBTBKR[0..5].
    const boot1 = try bi.initCpu0Board(mmio, .{ .run_selftest = false });
    try std.testing.expectEqual(bi.BootMode.cold_boot, boot1.boot_mode);
    try std.testing.expectEqual(@as(u32, 1), boot1.boot_control.total_boots);

    // 2. Save two generations to fw_drv_rtc BackupSramStore -> populates BOTH Slot A [8..15] & Slot B [16..23].
    const zone = rtc.DstZone.eu_central;
    const epoch_s1: i64 = try rtc.calendar.toUnixSeconds(.{ .year = 2026, .month = 3, .day = 29, .hour = 1, .minute = 0, .second = 0 });
    const seq1 = try rtc_store.save(.{
        .streak_epoch_sec = epoch_s1,
        .streak_day_index = 42,
        .base_trim_ppm_tenths = -50,
        .tz_std_offset_min = zone.std_offset_min,
        .tz_profile = zone.profile,
        .tz_dst_delta_min = @intCast(zone.dst_delta_min),
    });
    const seq2 = try rtc_store.save(.{
        .streak_epoch_sec = epoch_s1 + 86_400,
        .streak_day_index = 43,
        .base_trim_ppm_tenths = -45,
        .tz_std_offset_min = zone.std_offset_min,
        .tz_profile = zone.profile,
        .tz_dst_delta_min = @intCast(zone.dst_delta_min),
    });
    try std.testing.expect(seq2 > seq1);

    // 3. Prove VBTBKR[0..5] BootControlBlock AND guard canaries [6..7], [24] are 100% untouched.
    const ctrl_after_rtc = bi.readBootControl(mmio) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ctrl_after_rtc.isValid());
    try std.testing.expectEqual(@as(u32, 1), ctrl_after_rtc.total_boots);
    try std.testing.expectEqual(@as(u32, 0xA5A5_5A5A), hw.vbtbkr[6]);
    try std.testing.expectEqual(@as(u32, 0x5A5A_A5A5), hw.vbtbkr[7]);
    try std.testing.expectEqual(@as(u32, 0xDEAD_C0DE), hw.vbtbkr[24]);

    // 4. Subsequent warm boot updates VBTBKR[0..5] without disturbing VBTBKR[8..23].
    hw.rstsr0 = 0;
    hw.rstsr2 = bi.sysc_regs.rstsr2_cwsf;
    const boot2 = try bi.initCpu0Board(mmio, .{ .run_selftest = false });
    try std.testing.expectEqual(@as(u32, 2), boot2.boot_control.total_boots);
    const loaded_rtc = try rtc_store.load();
    try std.testing.expectEqual(rtc.BackupReadStatus.ok, loaded_rtc.status);
    try std.testing.expectEqual(@as(u32, 43), loaded_rtc.payload.streak_day_index);

    // 5. Corrupting Slot B triggers clean fallback to Slot A while VBTBKR[0..5] remains valid.
    hw.vbtbkr[18] ^= 0xFFFF_FFFF;
    const fallback = try rtc_store.load();
    try std.testing.expectEqual(rtc.BackupReadStatus.recovered_fallback, fallback.status);
    try std.testing.expectEqual(@as(u32, 42), fallback.payload.streak_day_index);
    try std.testing.expect((bi.readBootControl(mmio) orelse return error.TestUnexpectedResult).isValid());
}

test "e2e 5: abnormal-reset crash loop triggers board_init Safe Mode + BootMetrics + scrubbed support bundle" {
    var hw: SharedBoardHw = .{};
    const mmio = hw.mmioBus();
    const rtc_store = rtc.BackupSramStore.init(hw.syscRegBus());

    // Persist a reading streak in VBTBKR[8..23] before the crash loop begins.
    _ = try rtc_store.save(.{
        .streak_epoch_sec = 1_774_746_000,
        .streak_day_index = 99,
        .tz_profile = .us,
        .tz_std_offset_min = -300,
        .tz_dst_delta_min = 60,
    });

    var reset_counters = diag.ResetReasonCounters{};
    var wdt_scorer = try diag.WatchdogMarginScorer.init(4_000);
    _ = wdt_scorer.recordFeed(3_600); // tight margin -> degraded/critical

    // Simulate 3 consecutive abnormal watchdog resets through real board_init.initCpu0Board.
    var last_handles: bi.Cpu0BoardHandles = undefined;
    for (0..3) |attempt| {
        hw.rstsr0 = 0;
        hw.rstsr1 = bi.sysc_regs.rstsr1_fault_mask;
        hw.rstsr2 = bi.sysc_regs.rstsr2_cwsf;
        hw.cpu1_waitcr = bi.cpu_ctrl.waitcr_cpuwait;
        hw.cpu1_actcsr = 0;

        var ledger = diag.BootTimingLedger{};
        try ledger.beginStage(.clocks_and_sdram, 0);
        _ = try ledger.endStage(.clocks_and_sdram, 12_000);
        try ledger.beginStage(.power_rails_and_pmic, 12_000);
        last_handles = try bi.initCpu0Board(mmio, .{ .run_selftest = true });
        _ = try ledger.endStage(.power_rails_and_pmic, 28_000);

        reset_counters.recordBoot(.independent_watchdog, @intCast(ledger.totalBootTimeUs()));
        if (attempt < 2) {
            try std.testing.expect(!reset_counters.shouldEnterSafeMode(3));
            try std.testing.expect(last_handles.boot_mode != .crash_loop_safe_mode);
        }
    }

    // Boot #3 crosses crash-loop threshold 3: BOTH board_init & fw_os_diagnostics agree on Safe Mode!
    try std.testing.expectEqual(bi.BootMode.crash_loop_safe_mode, last_handles.boot_mode);
    try std.testing.expectEqual(@as(u8, 1), last_handles.boot_control.safe_mode_latched);
    try std.testing.expect(last_handles.skipped_in_safe_mode.epd_hv);
    try std.testing.expect(last_handles.skipped_in_safe_mode.cpu1_m33);
    try std.testing.expect(last_handles.skipped_in_safe_mode.selftest);
    try std.testing.expectEqual(bi.cpu_ctrl.waitcr_cpuwait, hw.cpu1_waitcr);
    try std.testing.expect(reset_counters.shouldEnterSafeMode(3));
    try std.testing.expectEqual(@as(u32, 3), reset_counters.abnormalTotal());
    try std.testing.expect(wdt_scorer.health().grade != .healthy);

    // 'BMR1' 56-byte CRC-32 ResetReasonCounters round-trip.
    var bmr_buf: [diag.boot_metrics.reset_nvm_bytes]u8 = undefined;
    reset_counters.encode(&bmr_buf);
    const decoded_rc = try diag.ResetReasonCounters.decode(&bmr_buf);
    try std.testing.expectEqual(@as(u32, 3), decoded_rc.abnormalTotal());
    try std.testing.expect(decoded_rc.shouldEnterSafeMode(3));

    // Confirm VBTBKR[8..23] reading streak survived all 3 crash-loop boots intact!
    const rtc_after = try rtc_store.load();
    try std.testing.expectEqual(rtc.BackupReadStatus.ok, rtc_after.status);
    try std.testing.expectEqual(@as(u32, 99), rtc_after.payload.streak_day_index);

    // Export PII-scrubbed RFC 8259 JSON support bundle and validate via std.json.
    var rec = diag.DefaultFlightRecorder{};
    _ = rec.record(50_000, .system, .critical, 0xDEAD, 3, "Bearer tok_e2e_9999");
    var json_buf: [4096]u8 = undefined;
    const stats = try diag.support_bundle.exportFromRecorder(
        64,
        &rec,
        .{
            .firmware_version = "0.4.0-e2e",
            .uptime_ms = 50_000,
            .device_note = "safe-mode Authorization: Bearer secret_tok_12345",
            .crash = .{
                .valid = true,
                .boot_count = 3,
                .pc = 0x0201_1234,
                .panic_msg = "crash_loop_safe_mode",
            },
        },
        &json_buf,
    );
    try std.testing.expect(stats.redactions_applied >= 1);
    try std.testing.expect(std.mem.indexOf(u8, stats.json, "secret_tok_12345") == null);
    try std.testing.expect(std.mem.indexOf(u8, stats.json, "tok_e2e_9999") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stats.json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "e2e 6: thermal throttle -> critical -> hysteresis recovery and degraded thermal boot fallback" {
    var fsm = try pwr.BrownoutThermalFsm.init(.{
        .base_charge_current_ma = 1000,
        .base_input_current_ma = 3000,
        .charge_step_ma = 500,
        .input_step_ma = 500,
        .pd_downgrade_after_steps = 3,
        .step_interval_ms = 500,
        .recovery_dwell_ms = 2000,
    });

    // 1. Nominal -> thermal foldback -> cool-down hysteresis recovery.
    const d_norm = fsm.step(.{
        .timestamp_ms = 1_000,
        .charger_status = chargerStatus(false),
        .charger_adc = .{ .ibus_ma = 1000, .ibat_ma = 1000, .vbus_mv = 20_000, .vbat_mv = 7700, .vsys_mv = 7750, .tdie_deci_c = 380 },
        .pd_contract = pdContract20v3a(),
        .enclosure_temp_milli_c = 32_000,
    });
    try std.testing.expectEqual(bt_fsm.FsmState.normal, d_norm.state);
    try std.testing.expect(d_norm.desktop_amp_allowed);

    // Hot enclosure (56C) trips thermal lockout and disables desktop amp.
    const d_hot = fsm.step(.{
        .timestamp_ms = 2_000,
        .charger_status = chargerStatus(false),
        .charger_adc = .{ .ibus_ma = 1000, .ibat_ma = 800, .vbus_mv = 20_000, .vbat_mv = 7700, .vsys_mv = 7750, .tdie_deci_c = 980 },
        .pd_contract = pdContract20v3a(),
        .enclosure_temp_milli_c = 56_000,
    });
    try std.testing.expect(!d_hot.desktop_amp_allowed);

    // Cooling back down below hysteresis and dwelling past recovery_dwell_ms restores normal + desktop amp.
    var d_rec = d_hot;
    var ts: u64 = 3_000;
    while (ts <= 15_000) : (ts += 1_000) {
        d_rec = fsm.step(.{
            .timestamp_ms = ts,
            .charger_status = chargerStatus(false),
            .charger_adc = .{ .ibus_ma = 800, .ibat_ma = 800, .vbus_mv = 20_000, .vbat_mv = 7700, .vsys_mv = 7750, .tdie_deci_c = 360 },
            .pd_contract = pdContract20v3a(),
            .enclosure_temp_milli_c = 30_000,
        });
    }
    try std.testing.expectEqual(bt_fsm.FsmState.normal, d_rec.state);
    try std.testing.expect(d_rec.desktop_amp_allowed);

    // 2. Degraded thermal boot aborts into safe_halted, then subsequent cool boot recovers while preserving VBTBKR[8..23].
    const ThermalFault = struct {
        fn abortTemp(_: ?*anyopaque, _: hal_mmio.MmioBus, _: i16) board.bringup.StepOutcome {
            return .{ .fault = .over_temperature_abort };
        }
    };
    var hw: SharedBoardHw = .{};
    for (8..24) |idx| {
        hw.vbtbkr[idx] = 0x5A5A_0000 | @as(u32, @intCast(idx));
    }
    const aborted = try bi.initCpu0Board(hw.mmioBus(), .{
        .probes = .{ .checkThermalGate = ThermalFault.abortTemp },
    });
    try std.testing.expect(!aborted.isReady());
    try std.testing.expectEqual(board.bringup.Phase.safe_halted, aborted.bringup_phase);
    const fault_rep = aborted.fault_report orelse return error.TestUnexpectedResult;
    try std.testing.expect(fault_rep.power_kill_released);

    // Cool boot recovers cleanly to .running with 7/7 selftest pass and intact VBTBKR[8..23].
    const recovered = try bi.initCpu0Board(hw.mmioBus(), .{});
    try std.testing.expect(recovered.isReady());
    const st = recovered.selftest orelse return error.TestUnexpectedResult;
    try std.testing.expect(st.allPassed());
    for (8..24) |idx| {
        try std.testing.expectEqual(@as(u32, 0x5A5A_0000 | @as(u32, @intCast(idx))), hw.vbtbkr[idx]);
    }
}
