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
        self.board_handles = try board.board_init.initCpu1Board(mmio, cfg);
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
