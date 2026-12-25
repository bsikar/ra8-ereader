//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Deterministic cold-boot sequencing state machine for the RA8P1 ereader board:
//!   1. clocks_init         (24 MHz main + 32.768 kHz RTC + PLL lock + VCC >= 3.0 V)
//!   2. sdram_init          (64 MiB IS42S16320F @ 0x6800_0000 + walk-1 sanity)
//!   3. ospi_nor_init       (64 MiB IS25LX512M @ 0x9000_0000 OM_0_CS1 + JEDEC ID)
//!   4. power_latch_hold    (LTC2954 POWER_KILL_N hold)
//!   5. i2c_bus_probe       (IIC0/1/2 init + verify power-gated PCA9306 isolators off)
//!   6. pd_charger_proxy    (TPS25751S 0x20/0x21 + BQ25798 0x6B via I2Cr/I2Cw proxy)
//!   7. fuel_gauge_por      (MAX17261 0x36 POR check + VBAT >= 6.0 V cutoff)
//!   8. thermal_gate        (TMP1075 0x49 threshold config + over-temp gate)
//!   9. epd_hv_init         (PERIPH_5V_EN -> U301 isolator -> TPS651851 0x68 HV/VCOM)
//!  10. cpu1_m33_release    (IPC SRAM/MPU init + MRAM_CPU1 verify + M33 reset release)
//!
//! Any step failure triggers deterministic reverse-order rollback of energized
//! subsystems and transitions the board into an idempotent `.safe_halted` state.

const std = @import("std");
const power = @import("power.zig");

pub const Step = enum(u4) {
    clocks_init = 0,
    sdram_init = 1,
    ospi_nor_init = 2,
    power_latch_hold = 3,
    i2c_bus_probe = 4,
    pd_charger_proxy = 5,
    fuel_gauge_por = 6,
    thermal_gate = 7,
    epd_hv_init = 8,
    cpu1_m33_release = 9,

    pub const count: usize = 10;
};

pub const Phase = enum(u8) {
    reset,
    booting,
    running,
    safe_halted,
};

pub const FaultCode = enum(u8) {
    none = 0,
    clock_lock_failed,
    vcc_below_sdram_min,
    sdram_test_failed,
    ospi_id_failed,
    power_latch_failed,
    i2c_bus_stuck,
    pd_proxy_failed,
    wet_port_fault,
    fuel_gauge_comm_failed,
    battery_undervoltage,
    thermal_sensor_failed,
    over_temperature_abort,
    epd_hv_fault,
    cpu1_boot_timeout,
};

pub const RollbackAction = enum(u8) {
    quiesce_cpu1,
    disable_epd_hv,
    disable_periph_5v,
    isolate_gated_rails,
    release_power_kill,
    enter_safe_halt,
};

pub const Policy = struct {
    min_vcc_mv: u16 = 3000,
    min_vbat_mv: u16 = power.battery.min_cutoff_mv,
    max_boot_temp_c: i16 = power.thermal.max_continuous_case_temp_c,
    /// Release `LTC2954 KILL#` automatically on severe battery UV or over-temperature.
    release_kill_on_power_or_thermal_fault: bool = true,
};

pub const StepOutcome = union(enum) {
    ok,
    fault: FaultCode,
};

pub const FaultReport = struct {
    failed_step: Step,
    fault_code: FaultCode,
    power_kill_released: bool,
    rollback_count: u8,
    rollback_trace: [6]RollbackAction,

    pub fn traceSlice(self: *const FaultReport) []const RollbackAction {
        return self.rollback_trace[0..self.rollback_count];
    }
};

/// Zero-dependency freestanding hardware operations vtable for board cold boot.
pub const BringupOps = struct {
    ptr: *anyopaque,
    initClocks: *const fn (*anyopaque, min_vcc_mv: u16) StepOutcome,
    initSdram: *const fn (*anyopaque) StepOutcome,
    initOspiNor: *const fn (*anyopaque) StepOutcome,
    holdPowerLatch: *const fn (*anyopaque) StepOutcome,
    probeI2cAndIsolators: *const fn (*anyopaque) StepOutcome,
    probePdChargerProxy: *const fn (*anyopaque) StepOutcome,
    checkFuelGaugePor: *const fn (*anyopaque, min_vbat_mv: u16) StepOutcome,
    checkThermalGate: *const fn (*anyopaque, max_temp_c: i16) StepOutcome,
    initEpdHv: *const fn (*anyopaque) StepOutcome,
    releaseCpu1M33: *const fn (*anyopaque) StepOutcome,

    // Rollback / safe-halt hooks (all infallible; must complete even under faults).
    quiesceCpu1: *const fn (*anyopaque) void,
    disableEpdHv: *const fn (*anyopaque) void,
    disablePeriph5v: *const fn (*anyopaque) void,
    isolateGatedRails: *const fn (*anyopaque) void,
    releasePowerKill: *const fn (*anyopaque) void,
    enterSafeHalt: *const fn (*anyopaque, failed_step: Step, code: FaultCode) void,
};

pub const Sequencer = struct {
    ops: BringupOps,
    policy: Policy = .{},
    phase: Phase = .reset,
    next_step_idx: u8 = 0,
    completed_mask: u16 = 0,
    power_latch_held: bool = false,
    i2c_initialized: bool = false,
    epd_attempted: bool = false,
    cpu1_attempted: bool = false,
    last_fault: ?FaultReport = null,

    pub fn init(ops: BringupOps, policy: Policy) Sequencer {
        return .{ .ops = ops, .policy = policy };
    }

    pub fn isCompleted(self: *const Sequencer, s: Step) bool {
        return (self.completed_mask & (@as(u16, 1) << @backingInt(s))) != 0;
    }

    pub fn reset(self: *Sequencer) void {
        self.phase = .reset;
        self.next_step_idx = 0;
        self.completed_mask = 0;
        self.power_latch_held = false;
        self.i2c_initialized = false;
        self.epd_attempted = false;
        self.cpu1_attempted = false;
        self.last_fault = null;
    }

    /// Execute the next single step of the cold-boot sequence.
    /// Idempotent once `.running` or `.safe_halted`.
    pub fn step(self: *Sequencer) Phase {
        if (self.phase == .running or self.phase == .safe_halted) return self.phase;
        self.phase = .booting;

        const current: Step = @fromBackingInt(@intCast(self.next_step_idx));
        const outcome: StepOutcome = switch (current) {
            .clocks_init => self.ops.initClocks(self.ops.ptr, self.policy.min_vcc_mv),
            .sdram_init => self.ops.initSdram(self.ops.ptr),
            .ospi_nor_init => self.ops.initOspiNor(self.ops.ptr),
            .power_latch_hold => blk: {
                const res = self.ops.holdPowerLatch(self.ops.ptr);
                if (res == .ok) self.power_latch_held = true;
                break :blk res;
            },
            .i2c_bus_probe => blk: {
                self.i2c_initialized = true;
                break :blk self.ops.probeI2cAndIsolators(self.ops.ptr);
            },
            .pd_charger_proxy => self.ops.probePdChargerProxy(self.ops.ptr),
            .fuel_gauge_por => self.ops.checkFuelGaugePor(self.ops.ptr, self.policy.min_vbat_mv),
            .thermal_gate => self.ops.checkThermalGate(self.ops.ptr, self.policy.max_boot_temp_c),
            .epd_hv_init => blk: {
                self.epd_attempted = true;
                break :blk self.ops.initEpdHv(self.ops.ptr);
            },
            .cpu1_m33_release => blk: {
                self.cpu1_attempted = true;
                break :blk self.ops.releaseCpu1M33(self.ops.ptr);
            },
        };

        switch (outcome) {
            .ok => {
                self.completed_mask |= (@as(u16, 1) << @backingInt(current));
                self.next_step_idx += 1;
                if (self.next_step_idx >= Step.count) {
                    self.phase = .running;
                }
                return self.phase;
            },
            .fault => |code| {
                self.rollbackAndHalt(current, code);
                return self.phase;
            },
        }
    }

    /// Run cold-boot sequence to completion (`.running`) or `.safe_halted`.
    pub fn runToCompletion(self: *Sequencer) Phase {
        var guard: usize = 0;
        while (guard <= Step.count) : (guard += 1) {
            const p = self.step();
            if (p == .running or p == .safe_halted) return p;
        }
        return self.phase;
    }

    fn rollbackAndHalt(self: *Sequencer, failed_step: Step, code: FaultCode) void {
        var report: FaultReport = .{
            .failed_step = failed_step,
            .fault_code = code,
            .power_kill_released = false,
            .rollback_count = 0,
            .rollback_trace = @splat(.enter_safe_halt),
        };

        if (self.cpu1_attempted) {
            self.ops.quiesceCpu1(self.ops.ptr);
            appendRollback(&report, .quiesce_cpu1);
        }
        if (self.epd_attempted) {
            self.ops.disableEpdHv(self.ops.ptr);
            appendRollback(&report, .disable_epd_hv);
            self.ops.disablePeriph5v(self.ops.ptr);
            appendRollback(&report, .disable_periph_5v);
        }
        if (self.i2c_initialized) {
            self.ops.isolateGatedRails(self.ops.ptr);
            appendRollback(&report, .isolate_gated_rails);
        }

        const fatal_power_or_thermal =
            code == .battery_undervoltage or
            code == .over_temperature_abort or
            code == .wet_port_fault;
        if (self.power_latch_held and fatal_power_or_thermal and self.policy.release_kill_on_power_or_thermal_fault) {
            self.ops.releasePowerKill(self.ops.ptr);
            self.power_latch_held = false;
            report.power_kill_released = true;
            appendRollback(&report, .release_power_kill);
        }

        self.ops.enterSafeHalt(self.ops.ptr, failed_step, code);
        appendRollback(&report, .enter_safe_halt);

        self.last_fault = report;
        self.phase = .safe_halted;
    }
};

fn appendRollback(report: *FaultReport, action: RollbackAction) void {
    if (report.rollback_count < report.rollback_trace.len) {
        report.rollback_trace[report.rollback_count] = action;
        report.rollback_count += 1;
    }
}

const MockHarness = struct {
    fail_at: ?Step = null,
    fail_code: FaultCode = .none,
    steps_called: [Step.count]Step = undefined,
    step_call_count: usize = 0,
    rollback_called: [8]RollbackAction = undefined,
    rollback_call_count: usize = 0,
    halted_step: ?Step = null,
    halted_code: ?FaultCode = null,

    fn ops(self: *MockHarness) BringupOps {
        return .{
            .ptr = self,
            .initClocks = onClocks,
            .initSdram = onSdram,
            .initOspiNor = onOspi,
            .holdPowerLatch = onLatch,
            .probeI2cAndIsolators = onI2c,
            .probePdChargerProxy = onPd,
            .checkFuelGaugePor = onGauge,
            .checkThermalGate = onThermal,
            .initEpdHv = onEpd,
            .releaseCpu1M33 = onCpu1,
            .quiesceCpu1 = rbCpu1,
            .disableEpdHv = rbEpdHv,
            .disablePeriph5v = rbPeriph5v,
            .isolateGatedRails = rbIsolate,
            .releasePowerKill = rbKill,
            .enterSafeHalt = rbHalt,
        };
    }

    fn recordStep(ptr: *anyopaque, s: Step) StepOutcome {
        const self: *MockHarness = @ptrCast(@alignCast(ptr));
        self.steps_called[self.step_call_count] = s;
        self.step_call_count += 1;
        if (self.fail_at) |fs| {
            if (fs == s) return .{ .fault = self.fail_code };
        }
        return .ok;
    }

    fn recordRollback(ptr: *anyopaque, a: RollbackAction) void {
        const self: *MockHarness = @ptrCast(@alignCast(ptr));
        self.rollback_called[self.rollback_call_count] = a;
        self.rollback_call_count += 1;
    }

    fn onClocks(ptr: *anyopaque, _: u16) StepOutcome {
        return recordStep(ptr, .clocks_init);
    }
    fn onSdram(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .sdram_init);
    }
    fn onOspi(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .ospi_nor_init);
    }
    fn onLatch(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .power_latch_hold);
    }
    fn onI2c(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .i2c_bus_probe);
    }
    fn onPd(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .pd_charger_proxy);
    }
    fn onGauge(ptr: *anyopaque, _: u16) StepOutcome {
        return recordStep(ptr, .fuel_gauge_por);
    }
    fn onThermal(ptr: *anyopaque, _: i16) StepOutcome {
        return recordStep(ptr, .thermal_gate);
    }
    fn onEpd(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .epd_hv_init);
    }
    fn onCpu1(ptr: *anyopaque) StepOutcome {
        return recordStep(ptr, .cpu1_m33_release);
    }

    fn rbCpu1(ptr: *anyopaque) void {
        recordRollback(ptr, .quiesce_cpu1);
    }
    fn rbEpdHv(ptr: *anyopaque) void {
        recordRollback(ptr, .disable_epd_hv);
    }
    fn rbPeriph5v(ptr: *anyopaque) void {
        recordRollback(ptr, .disable_periph_5v);
    }
    fn rbIsolate(ptr: *anyopaque) void {
        recordRollback(ptr, .isolate_gated_rails);
    }
    fn rbKill(ptr: *anyopaque) void {
        recordRollback(ptr, .release_power_kill);
    }
    fn rbHalt(ptr: *anyopaque, s: Step, c: FaultCode) void {
        const self: *MockHarness = @ptrCast(@alignCast(ptr));
        self.halted_step = s;
        self.halted_code = c;
        recordRollback(ptr, .enter_safe_halt);
    }
};

test "cold-boot sequencer executes all 10 steps in exact order to running" {
    var mock: MockHarness = .{};
    var seq = Sequencer.init(mock.ops(), .{});
    try std.testing.expectEqual(Phase.running, seq.runToCompletion());
    try std.testing.expectEqual(@as(usize, Step.count), mock.step_call_count);
    try std.testing.expectEqual(@as(usize, 0), mock.rollback_call_count);
    try std.testing.expectEqual(@as(?FaultReport, null), seq.last_fault);

    for (0..Step.count) |i| {
        const s: Step = @fromBackingInt(@intCast(i));
        try std.testing.expectEqual(s, mock.steps_called[i]);
        try std.testing.expect(seq.isCompleted(s));
    }
    // Idempotent once running.
    try std.testing.expectEqual(Phase.running, seq.step());
    try std.testing.expectEqual(@as(usize, Step.count), mock.step_call_count);
}

test "fault injection at CPU1 release executes full reverse-order rollback and safe-halts" {
    var mock: MockHarness = .{ .fail_at = .cpu1_m33_release, .fail_code = .cpu1_boot_timeout };
    var seq = Sequencer.init(mock.ops(), .{});
    try std.testing.expectEqual(Phase.safe_halted, seq.runToCompletion());

    const report = seq.last_fault orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Step.cpu1_m33_release, report.failed_step);
    try std.testing.expectEqual(FaultCode.cpu1_boot_timeout, report.fault_code);
    try std.testing.expect(!report.power_kill_released);
    try std.testing.expectEqualSlices(RollbackAction, &.{
        .quiesce_cpu1,
        .disable_epd_hv,
        .disable_periph_5v,
        .isolate_gated_rails,
        .enter_safe_halt,
    }, report.traceSlice());

    // Calling step() while safe_halted must never re-run hardware steps.
    const calls_before = mock.step_call_count;
    try std.testing.expectEqual(Phase.safe_halted, seq.step());
    try std.testing.expectEqual(calls_before, mock.step_call_count);
}

test "over-temperature and battery undervoltage release LTC2954 KILL latch during rollback" {
    const fatal_cases = [_]struct { step: Step, code: FaultCode }{
        .{ .step = .fuel_gauge_por, .code = .battery_undervoltage },
        .{ .step = .thermal_gate, .code = .over_temperature_abort },
        .{ .step = .pd_charger_proxy, .code = .wet_port_fault },
    };
    for (fatal_cases) |tc| {
        var mock: MockHarness = .{ .fail_at = tc.step, .fail_code = tc.code };
        var seq = Sequencer.init(mock.ops(), .{});
        try std.testing.expectEqual(Phase.safe_halted, seq.runToCompletion());
        const report = seq.last_fault orelse return error.TestUnexpectedResult;
        try std.testing.expect(report.power_kill_released);
        try std.testing.expectEqualSlices(RollbackAction, &.{
            .isolate_gated_rails,
            .release_power_kill,
            .enter_safe_halt,
        }, report.traceSlice());
    }
}

test "exhaustive fault injection across all 10 boot steps always terminates in safe_halted" {
    const fault_codes = [_]FaultCode{
        .clock_lock_failed,
        .sdram_test_failed,
        .ospi_id_failed,
        .power_latch_failed,
        .i2c_bus_stuck,
        .pd_proxy_failed,
        .fuel_gauge_comm_failed,
        .thermal_sensor_failed,
        .epd_hv_fault,
        .cpu1_boot_timeout,
    };
    for (0..Step.count) |i| {
        const s: Step = @fromBackingInt(@intCast(i));
        var mock: MockHarness = .{ .fail_at = s, .fail_code = fault_codes[i] };
        var seq = Sequencer.init(mock.ops(), .{});
        try std.testing.expectEqual(Phase.safe_halted, seq.runToCompletion());
        try std.testing.expectEqual(i + 1, mock.step_call_count);
        const halted_step = mock.halted_step orelse return error.TestUnexpectedResult;
        const halted_code = mock.halted_code orelse return error.TestUnexpectedResult;
        const fault = seq.last_fault orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(s, halted_step);
        try std.testing.expectEqual(fault_codes[i], halted_code);
        try std.testing.expect(!seq.isCompleted(s));
        // EPD HV rollback only happens if EPD init was reached.
        const saw_epd_rb = std.mem.indexOfScalar(RollbackAction, fault.traceSlice(), .disable_epd_hv) != null;
        try std.testing.expectEqual(i >= @backingInt(Step.epd_hv_init), saw_epd_rb);
    }
}

test "sequencer reset idempotency, early fault isolation, and release_kill policy toggle" {
    // 1. Fault on step 0 (before power latch or I2C) performs only enter_safe_halt.
    var early_mock: MockHarness = .{ .fail_at = .clocks_init, .fail_code = .vcc_below_sdram_min };
    var seq = Sequencer.init(early_mock.ops(), .{});
    try std.testing.expectEqual(Phase.safe_halted, seq.runToCompletion());
    const early_fault = seq.last_fault orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(RollbackAction, &.{.enter_safe_halt}, early_fault.traceSlice());
    try std.testing.expect(!early_fault.power_kill_released);

    // 2. Resetting the sequencer clears all latched fault state and allows a clean full boot.
    early_mock = .{};
    seq.reset();
    try std.testing.expectEqual(Phase.reset, seq.phase);
    try std.testing.expectEqual(@as(u16, 0), seq.completed_mask);
    try std.testing.expectEqual(@as(?FaultReport, null), seq.last_fault);
    try std.testing.expectEqual(Phase.running, seq.runToCompletion());
    try std.testing.expectEqual(@as(usize, Step.count), early_mock.step_call_count);

    // 3. Policy release_kill_on_power_or_thermal_fault=false keeps KILL latch held even on thermal abort.
    var no_kill_mock: MockHarness = .{ .fail_at = .thermal_gate, .fail_code = .over_temperature_abort };
    var seq_nk = Sequencer.init(no_kill_mock.ops(), .{ .release_kill_on_power_or_thermal_fault = false });
    try std.testing.expectEqual(Phase.safe_halted, seq_nk.runToCompletion());
    const nk_fault = seq_nk.last_fault orelse return error.TestUnexpectedResult;
    try std.testing.expect(!nk_fault.power_kill_released);
    try std.testing.expectEqualSlices(RollbackAction, &.{
        .isolate_gated_rails,
        .enter_safe_halt,
    }, nk_fault.traceSlice());
}
