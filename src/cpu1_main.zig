// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (cpu1) always-running audiophile audio daemon entrypoint.
//! Coordinates `board.board_init.initCpu1Board()`, `fw_os_audio.AudioDaemon`,
//! zero-heap `fw_drv_audio` DSP/safety, `fw_os_diagnostics.FlightRecorder`,
//! and lock-free `SharedSnapshot` for `cpu0`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board/root.zig");

pub const daemon_core = "cortex-m33";
pub const full_stack_enabled = build_options.has_fw_libs;

pub const AudioCore = if (full_stack_enabled) FullAudioCore else MinimalAudioCore;

const MinimalAudioCore = struct {
    pub fn init() MinimalAudioCore {
        return .{};
    }
};

const FullAudioCore = struct {
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_drv_audio = @import("fw_drv_audio");
    pub const fw_os_diagnostics = @import("fw_os_diagnostics");

    comptime {
        if (fw_os_audio.protocol_version != 1)
            @compileError("unexpected fw_os_audio protocol version");
        if (fw_drv_audio.es9039q2m.default_i2c_addr != 0x48)
            @compileError("ES9039Q2M default I2C address mismatch");
        _ = fw_drv_audio.biquad_eq.ParametricEq;
        _ = fw_drv_audio.transition_ramp.RateTransitionFsm;
        _ = fw_os_diagnostics.flight_recorder.DefaultFlightRecorder;
    }

    snapshot: fw_os_audio.SharedSnapshot = .{},
    routes: fw_os_audio.RouteController,
    eq: fw_drv_audio.biquad_eq.ParametricEq = .{},
    rate_ramp: fw_drv_audio.transition_ramp.RateTransitionFsm = .{},
    flight_recorder: fw_os_diagnostics.flight_recorder.DefaultFlightRecorder = .{},
    board_handles: ?board.board_init.Cpu1BoardHandles = null,

    pub fn init(hw: fw_os_audio.AmpHardware) FullAudioCore {
        var core = FullAudioCore{
            .snapshot = .{},
            .routes = fw_os_audio.RouteController.init(hw, .{}),
        };
        _ = core.flight_recorder.record(0, .audio_fault, .info, 0x0100, 0, "cpu1_init");
        return core;
    }

    pub fn initHardware(self: *FullAudioCore, mmio: board.hal_mmio.MmioBus, cfg: board.board_init.Cpu1InitConfig) !void {
        self.board_handles = null;
        const handles = board.board_init.initCpu1Board(mmio, cfg) catch |err| {
            _ = self.flight_recorder.record(1, .audio_fault, .fault, 0x01F0, 0, "cpu1_hw_fail");
            return err;
        };
        self.board_handles = handles;
        _ = self.flight_recorder.record(1, .audio_fault, .info, 0x0101, handles.dma_tx_channel, "cpu1_hw_ok");
    }
};

var cpu1_core_storage: AudioCore = undefined;

pub fn bootCpu1() callconv(.c) noreturn {
    if (full_stack_enabled) {
        cpu1_core_storage = FullAudioCore.init(FullAudioCore.fw_os_audio.AmpHardware.noop());
        cpu1_core_storage.initHardware(board.hal_mmio.HardwareMmio.bus(), .{
            .require_cpu0_magic = false,
        }) catch {};
        while (true) {
            _ = cpu1_core_storage.routes.tick(0);
        }
    }
    while (true) {}
}

fn faultSpin() callconv(.c) noreturn {
    while (true) {}
}

const cpu1_initial_sp: usize = board.linker_contract.sram_cpu1_audio.base + board.linker_contract.sram_cpu1_audio.size;

const cpu1_vector_table = [16]*const anyopaque{
    @ptrFromInt(cpu1_initial_sp),
    @ptrCast(&bootCpu1),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
    @ptrCast(&faultSpin),
};

comptime {
    if (builtin.os.tag == .freestanding) {
        @export(&bootCpu1, .{ .name = "_start" });
        @export(&cpu1_vector_table, .{ .name = "g_cpu1_vectors", .section = ".cpu1_vectors" });
    }
}

pub fn main() void {}

test "cpu1 daemon metadata and IPC/audio clock alignment" {
    try std.testing.expectEqualStrings("cortex-m33", daemon_core);
    try std.testing.expectEqual(@as(u32, 0x5241_3849), board.ipc_layout.mailbox_magic);
}

test "cpu1 audio core starts safe muted and enforces SE desktop HV lockout" {
    if (!full_stack_enabled) return;

    const fw_os_audio = FullAudioCore.fw_os_audio;
    const MockHw = struct {
        muted: bool = true,
        rail: fw_os_audio.AmpRailLevel = .off,
        route: fw_os_audio.OutputRoute = .se_3_5mm,

        fn setDacMute(ptr: *anyopaque, m: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.muted = m;
            return true;
        }
        fn setAmpStage(ptr: *anyopaque, r: fw_os_audio.AmpRailLevel) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.rail = r;
            return true;
        }
        fn setOutputRelay(ptr: *anyopaque, o: fw_os_audio.OutputRoute) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.route = o;
            return true;
        }
        fn readFaults(_: *anyopaque) u16 {
            return fw_os_audio.FaultBits.none;
        }
        fn hw(self: *@This()) fw_os_audio.AmpHardware {
            return .{
                .ptr = self,
                .setDacMute = setDacMute,
                .setOutputRelay = setOutputRelay,
                .setAmpStage = setAmpStage,
                .readFaults = readFaults,
            };
        }
    };

    var mock = MockHw{};
    var core = FullAudioCore.init(mock.hw());
    _ = core.routes.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90 }, 0);
    try std.testing.expect(mock.muted);
    try std.testing.expectEqual(fw_os_audio.AmpRailLevel.off, mock.rail);
    try std.testing.expectError(
        error.SeHvLockout,
        core.routes.requestAmpMode(.desktop, 0),
    );
    try std.testing.expectEqual(@as(usize, 1), core.flight_recorder.count);
}

test "cpu1 fault injection: initHardware errors log fault and thermal critical demotes desktop then recovers" {
    if (!full_stack_enabled) return;

    const fw_os_audio = FullAudioCore.fw_os_audio;
    const StubBus = struct {
        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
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

    var stub: StubBus = .{};
    var core = FullAudioCore.init(fw_os_audio.AmpHardware.noop());

    // Missing CPU0 mailbox magic fails closed, clears handles, and logs fault.
    try std.testing.expectError(
        error.Cpu1MailboxMagicMissing,
        core.initHardware(stub.bus(), .{ .require_cpu0_magic = true }),
    );
    try std.testing.expectEqual(@as(?board.board_init.Cpu1BoardHandles, null), core.board_handles);
    try std.testing.expectEqual(@as(usize, 2), core.flight_recorder.count);

    // Misaligned CPU1 VTOR fails cleanly with StartupFailed (leaves board_handles null).
    var bad_cfg: board.board_init.Cpu1InitConfig = .{ .require_cpu0_magic = false };
    bad_cfg.core_config.vtor_addr += 4;
    try std.testing.expectError(error.StartupFailed, core.initHardware(stub.bus(), bad_cfg));
    try std.testing.expectEqual(@as(?board.board_init.Cpu1BoardHandles, null), core.board_handles);

    // Clean initHardware with require_cpu0_magic=false succeeds and logs cpu1_hw_ok.
    const count_before_ok = core.flight_recorder.count;
    try core.initHardware(stub.bus(), .{ .require_cpu0_magic = false });
    try std.testing.expect(core.board_handles != null);
    try std.testing.expect(core.board_handles.?.audio_muted);
    try std.testing.expectEqual(count_before_ok + 1, core.flight_recorder.count);

    // Thermal hot demotes 4.4mm BAL desktop -> portable safely, and recovery re-enables desktop.
    var now_ms: u64 = 10;
    _ = core.routes.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 300, .thermal_tier = .normal }, now_ms);
    try core.routes.requestRoute(.bal_4_4mm, now_ms);
    while (core.routes.isTransitioning()) {
        now_ms += 100;
        _ = core.routes.tick(now_ms);
    }
    try core.routes.requestAmpMode(.desktop, now_ms);
    while (core.routes.isTransitioning()) {
        now_ms += 100;
        _ = core.routes.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.routes.active_mode);

    now_ms += 100;
    _ = core.routes.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 650, .thermal_tier = .hot_disable_desktop_amp }, now_ms);
    while (core.routes.isTransitioning()) {
        now_ms += 100;
        _ = core.routes.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.portable, core.routes.active_mode);

    now_ms += 1_000;
    _ = core.routes.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 320, .thermal_tier = .normal }, now_ms);
    try core.routes.requestAmpMode(.desktop, now_ms);
    while (core.routes.isTransitioning()) {
        now_ms += 100;
        _ = core.routes.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.routes.active_mode);
}
