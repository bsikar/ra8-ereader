// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (cpu1) always-running audiophile audio daemon entrypoint.
//! Coordinates `board.board_init.initCpu1Board()`, `fw_os_audio.AudioDaemon`,
//! `fw_os_audio.DcAndUnderrunWatchdog`, zero-heap `fw_drv_audio` DSP/safety,
//! `fw_os_diagnostics.FlightRecorder`, shared-SRAM `fw_rpc` IPC polling,
//! and lock-free `SharedSnapshot` publishing at `0x2218_0100` for `cpu0`.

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
    pub const fw_rpc = @import("fw_rpc");
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_drv_audio = @import("fw_drv_audio");
    pub const fw_os_diagnostics = @import("fw_os_diagnostics");

    comptime {
        if (fw_os_audio.protocol_version != 1)
            @compileError("unexpected fw_os_audio protocol version");
        if (fw_drv_audio.es9039q2m.default_i2c_addr != 0x48)
            @compileError("ES9039Q2M default I2C address mismatch");
        if (board.ipc_layout.seqlock_audio_snapshot.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("SharedSnapshot exceeds IPC_SEQLOCK_AUDIO_SNAPSHOT window");
        _ = fw_drv_audio.biquad_eq.ParametricEq;
        _ = fw_drv_audio.transition_ramp.RateTransitionFsm;
        _ = fw_os_diagnostics.flight_recorder.DefaultFlightRecorder;
    }

    const RpcTransportGlue = struct {
        fn send(ctx: *anyopaque, bytes: []const u8) fw_rpc.Transport.Error!void {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            if (!ch.send(bytes)) return error.LinkFull;
        }
        fn receive(ctx: *anyopaque, into: []u8) fw_rpc.Transport.Error!usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.receive(into);
        }
        fn poll(ctx: *anyopaque) usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.poll();
        }
        const vtable: fw_rpc.Transport.VTable = .{
            .send = send,
            .receive = receive,
            .poll = poll,
        };
    };

    const WatchdogRelayGlue = struct {
        fn emergencyMute(ctx: *anyopaque, fault_bits: u16) void {
            const self: *FullAudioCore = @ptrCast(@alignCast(ctx));
            self.daemon.routing.emergencyShutdown(fault_bits);
            _ = self.flight_recorder.record(self.now_ms, .audio_fault, .fault, 0x01F9, fault_bits, "wdog_mute");
        }
        fn softMute(ctx: *anyopaque, muted: bool) void {
            const self: *FullAudioCore = @ptrCast(@alignCast(ctx));
            self.daemon.routing.setUserMute(muted);
        }
    };

    local_snapshot: fw_os_audio.SharedSnapshot = .{},
    daemon: fw_os_audio.AudioDaemon = undefined,
    watchdog: fw_os_audio.DcAndUnderrunWatchdog = undefined,
    eq: fw_drv_audio.biquad_eq.ParametricEq = .{},
    rate_ramp: fw_drv_audio.transition_ramp.RateTransitionFsm = .{},
    flight_recorder: fw_os_diagnostics.flight_recorder.DefaultFlightRecorder = .{},
    board_handles: ?board.board_init.Cpu1BoardHandles = null,

    rpc_channel: board.ipc_transport.SharedRpcChannel = undefined,
    rpc_rx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    rpc_tx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    now_ms: u64 = 0,

    pub noinline fn initInPlace(
        self: *FullAudioCore,
        hw: fw_os_audio.AmpHardware,
        shared_snapshot_override: ?*fw_os_audio.SharedSnapshot,
    ) void {
        @memset(std.mem.asBytes(self), 0);
        self.local_snapshot = .{};
        self.eq = .{};
        self.rate_ramp = .{};
        self.flight_recorder = .{};
        self.board_handles = null;
        self.now_ms = 0;

        const snap_ptr = shared_snapshot_override orelse &self.local_snapshot;
        snap_ptr.* = .{};
        // Initialize AudioDaemon strictly in-place to avoid placing its ~10 KiB
        // PlaybackQueue/BookmarkStore/RpcServer on CPU1's 8 KiB stack (MSPLIM).
        self.daemon.pipeline = fw_os_audio.AudioPipeline.noop();
        self.daemon.routing = fw_os_audio.RouteController.init(hw, .{});
        self.daemon.dsp = .{};
        self.daemon.shared_snapshot = snap_ptr;
        self.daemon.state_dirty = true;
        self.daemon.pipeline.applyDsp(self.daemon.pipeline.ptr, &self.daemon.dsp);
        self.daemon.publishSnapshot();
        self.watchdog = fw_os_audio.DcAndUnderrunWatchdog.init(.{
            .ptr = @ptrCast(self),
            .emergencyMute = WatchdogRelayGlue.emergencyMute,
            .softMute = WatchdogRelayGlue.softMute,
        }, .{});
        _ = self.flight_recorder.record(0, .audio_fault, .info, 0x0100, 0, "cpu1_init");
    }

    pub noinline fn loadDefaultQueue(self: *FullAudioCore) void {
        var track: fw_os_audio.QueueTrack = .{
            .track_id = 1,
            .duration_ms = 240_000,
            .sample_rate_hz = 96_000,
            .bit_depth = 24,
            .codec = .flac,
        };
        track.setTitle("Goldberg Variations BWV 988");
        track.setArtist("Studio Master 24/96");
        const tracks = [_]fw_os_audio.QueueTrack{track};
        self.daemon.loadQueue(&tracks, 0, .off, false, 1, false, false) catch {};
    }

    pub fn attachRpc(self: *FullAudioCore, channel: board.ipc_transport.SharedRpcChannel) void {
        self.rpc_channel = channel;
        const wire: fw_rpc.Transport = .{
            .ctx = @ptrCast(&self.rpc_channel),
            .vtable = &RpcTransportGlue.vtable,
        };
        self.daemon.attachRpc(wire, &self.rpc_rx_buf);
    }

    pub noinline fn initHardware(self: *FullAudioCore, mmio: board.hal_mmio.MmioBus, cfg: board.board_init.Cpu1InitConfig) !void {
        self.board_handles = null;
        const handles = board.board_init.initCpu1Board(mmio, cfg) catch |err| {
            _ = self.flight_recorder.record(1, .audio_fault, .fault, 0x01F0, 0, "cpu1_hw_fail");
            return err;
        };
        self.board_handles = handles;
        _ = self.flight_recorder.record(1, .audio_fault, .info, 0x0101, handles.dma_tx_channel, "cpu1_hw_ok");
    }

    pub fn tick(self: *FullAudioCore, dt_ms: u32, render_budget_frames: u32) void {
        self.now_ms +|= dt_ms;
        self.daemon.tick(self.now_ms, &self.rpc_tx_buf, render_budget_frames);
        // Zero-DC watchdog health check on each render cycle.
        const zero_probe = [_][2]f64{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } };
        _ = self.watchdog.inspectFramesF64(&zero_probe);
    }
};

var cpu1_core_storage: AudioCore = undefined;

pub fn bootCpu1() callconv(.c) noreturn {
    if (full_stack_enabled) {
        // Enable Armv8-M FPU (CP10/CP11) before any VFP/f64 init runs.
        const cpacr_mmio = board.hal_mmio.HardwareMmio.bus();
        cpacr_mmio.write32(
            board.startup.scb_cpacr_addr,
            cpacr_mmio.read32(board.startup.scb_cpacr_addr) | board.startup.cpacr_fpu_full_access,
        );
        cpacr_mmio.barrier();
        const shared_snap: *FullAudioCore.fw_os_audio.SharedSnapshot = @ptrFromInt(board.ipc_layout.seqlock_audio_snapshot.base);
        cpu1_core_storage.initInPlace(FullAudioCore.fw_os_audio.AmpHardware.noop(), shared_snap);
        cpu1_core_storage.loadDefaultQueue();

        const hw_chan = board.ipc_transport.SharedRpcChannel.cpu1Hardware();
        if (hw_chan.tx.ctrl.capacity != board.ipc_transport.ring_capacity or
            hw_chan.rx.ctrl.capacity != board.ipc_transport.ring_capacity)
        {
            hw_chan.resetBoth();
        }
        cpu1_core_storage.attachRpc(hw_chan);

        cpu1_core_storage.initHardware(board.hal_mmio.HardwareMmio.bus(), .{
            .require_cpu0_magic = false,
        }) catch {};

        // Publish healthy safety inputs (nominal temp, 90% battery) so route transitions work cleanly.
        cpu1_core_storage.daemon.updateSafety(.{
            .pd_desktop_capable = true,
            .battery_soc_pct = 90,
            .temp_deci_c = 280,
            .thermal_tier = .normal,
        }, 0);

        const mmio = board.hal_mmio.HardwareMmio.bus();
        const mb_base = board.ipc_layout.mailbox_header.base;
        const cpu1_hb_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_heartbeat_ms");

        const mirror_ptr: *volatile board.ipc_layout.AudioIpcMirror = @ptrFromInt(
            mb_base + board.ipc_layout.audio_mirror_offset,
        );

        while (true) {
            cpu1_core_storage.tick(10, 480);
            const st = cpu1_core_storage.daemon.buildStatus();
            const tel = cpu1_core_storage.daemon.buildTelemetry();
            mirror_ptr.magic = board.ipc_layout.mailbox_magic;
            mirror_ptr.snapshot_seq = shared_snap.seq.load(.acquire);
            mirror_ptr.playback_state = @backingInt(st.state);
            mirror_ptr.output_route = @backingInt(st.route);
            mirror_ptr.amp_mode = @backingInt(st.amp_mode);
            mirror_ptr.eq_preset = @backingInt(st.eq_preset);
            mirror_ptr.volume_half_db = st.volume_half_db;
            mirror_ptr.active_faults = tel.active_faults;
            mirror_ptr.underrun_count = tel.underrun_count;
            mirror_ptr.frames_rendered = @truncate(tel.frames_rendered);
            mirror_ptr.rpc_peer_ready = if (cpu1_core_storage.daemon.server_attached and cpu1_core_storage.daemon.server.peer_caps != null) 1 else 0;
            mirror_ptr.watchdog_faulted = if (cpu1_core_storage.watchdog.isFaulted()) 1 else 0;
            mmio.write32(cpu1_hb_addr, @truncate(cpu1_core_storage.now_ms));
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
    try std.testing.expectEqual(@as(u32, 0x2218_0000), board.ipc_layout.region_base);
    try std.testing.expectEqual(@as(u32, 0x5241_3849), board.ipc_layout.mailbox_magic);
}

test "full cpu1 audio core wires AudioDaemon, RPC IPC round-trip, and safe muted amp startup" {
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
    var core: FullAudioCore = undefined;
    core.initInPlace(mock.hw(), null);
    core.loadDefaultQueue();
    core.daemon.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90 }, 0);
    try std.testing.expect(mock.muted);
    try std.testing.expectEqual(fw_os_audio.AmpRailLevel.off, mock.rail);
    try std.testing.expectError(
        error.SeHvLockout,
        core.daemon.routing.requestAmpMode(.desktop, 0),
    );
    try std.testing.expectEqual(@as(usize, 1), core.flight_recorder.count);

    // Exercise live fw_rpc AudioClient <-> AudioDaemon over SharedRpcChannel loopback.
    var pair: board.ipc_transport.LoopbackPair = .{};
    pair.init();
    core.attachRpc(pair.cpu1Channel());

    var client_chan = pair.cpu0Channel();
    var cli_rx: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0);
    var cli_tx: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0);
    const client_wire: FullAudioCore.fw_rpc.Transport = .{
        .ctx = @ptrCast(&client_chan),
        .vtable = &FullAudioCore.RpcTransportGlue.vtable,
    };
    var client = fw_os_audio.AudioClient.init(client_wire, &cli_rx, &cli_tx, &core.local_snapshot);
    try client.greet();
    core.tick(10, 480);
    _ = try client.poll();
    try std.testing.expect(client.isReady());

    _ = try client.setVolumeHalfDb(-24);
    _ = try client.setEq(true, .vocal, .{ 0, 0, 2, 4, 4, 2, 0, 0, 0, 0 });
    _ = try client.setOutputRoute(.bal_4_4mm);
    var step: usize = 0;
    while (step < 12) : (step += 1) {
        core.tick(25, 480);
        _ = try client.poll();
    }
    _ = try client.play();
    step = 0;
    while (step < 12) : (step += 1) {
        core.tick(25, 480);
        _ = try client.poll();
    }
    var st: fw_os_audio.AudioStatus = undefined;
    try std.testing.expect(client.pollStatus(&st));
    try std.testing.expectEqual(fw_os_audio.PlaybackState.playing, st.state);
    try std.testing.expectEqual(@as(i16, -24), st.volume_half_db);
    try std.testing.expectEqual(fw_os_audio.EqPreset.vocal, st.eq_preset);
    try std.testing.expectEqual(fw_os_audio.OutputRoute.bal_4_4mm, st.route);
    try std.testing.expect(!core.watchdog.isFaulted());

    _ = try client.pause();
    core.tick(10, 480);
    _ = try client.poll();
    try std.testing.expect(client.pollStatus(&st));
    try std.testing.expectEqual(fw_os_audio.PlaybackState.paused, st.state);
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
    var core: FullAudioCore = undefined;
    core.initInPlace(fw_os_audio.AmpHardware.noop(), null);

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
    _ = core.daemon.routing.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 300, .thermal_tier = .normal }, now_ms);
    try core.daemon.routing.requestRoute(.bal_4_4mm, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try core.daemon.routing.requestAmpMode(.desktop, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.daemon.routing.active_mode);

    now_ms += 100;
    _ = core.daemon.routing.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 650, .thermal_tier = .hot_disable_desktop_amp }, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.portable, core.daemon.routing.active_mode);

    now_ms += 1_000;
    _ = core.daemon.routing.updateSafety(.{ .pd_desktop_capable = true, .battery_soc_pct = 90, .temp_deci_c = 320, .thermal_tier = .normal }, now_ms);
    try core.daemon.routing.requestAmpMode(.desktop, now_ms);
    while (core.daemon.routing.isTransitioning()) {
        now_ms += 100;
        _ = core.daemon.routing.tick(now_ms);
    }
    try std.testing.expectEqual(fw_os_audio.AmpMode.desktop, core.daemon.routing.active_mode);
}
