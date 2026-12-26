// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) primary OS and application entrypoint for `ra8-ereader`.
//! Wires `board.board_init.initCpu0Board()`, all 12 reusable `ra8-firmware`
//! libraries (`fw_os`, `fw_os_audio`, `fw_os_security`, `fw_os_sync`,
//! `fw_os_diagnostics`, `fw_drv_{audio,display,power,camera,sensors,comms,rtc}`),
//! all 5 first-party apps (`launcher`, `reader`, `dap`, `camera`, `settings`),
//! RA8P1 SDRAM `1072x1448` gray4 framebuffer + SPI0 EPD flush bridge,
//! `TT21100` RIIC0 touch polling, and shared-SRAM `AudioClient` IPC.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board/root.zig");

pub const firmware_name = "ra8-ereader";
pub const firmware_version = "0.1.0";
pub const full_stack_enabled = build_options.has_fw_libs;

pub const System = if (full_stack_enabled) FullSystem else MinimalSystem;

const spi0_base_addr: usize = 0x4035_C100;
const spi0_off_spdr: usize = 0x00;
const spi0_off_spcr: usize = 0x08;
const spi0_spcr_spe: u32 = 0x0000_0001;

const epd_spi_cmd_begin: u8 = 0xF1;
const epd_spi_cmd_rle: u8 = 0xF2;
const epd_spi_cmd_lit: u8 = 0xF3;
const epd_spi_cmd_commit: u8 = 0xF4;

const MinimalSystem = struct {
    pub fn init(self: *MinimalSystem) !void {
        _ = self;
    }

    pub fn deinit(_: *MinimalSystem) void {}
};

noinline fn initDefaultsInPlace(comptime T: type, ptr: *T) void {
    @memset(std.mem.asBytes(ptr), 0);
    initStructFields(T, ptr);
}

fn initStructFields(comptime T: type, ptr: *T) void {
    @setEvalBranchQuota(2_000_000);
    const info = @typeInfo(T);
    if (info != .@"struct") return;
    const st = info.@"struct";
    inline for (st.field_names, st.field_types, st.field_attrs) |fname, FType, fattr| {
        const fi = @typeInfo(FType);
        if (fi == .@"struct" and @sizeOf(FType) > 64) {
            initStructFields(FType, &@field(ptr.*, fname));
        } else if (fi == .array and @sizeOf(FType) > 64) {
            if (@typeInfo(fi.array.child) == .@"struct") {
                for (&@field(ptr.*, fname)) |*elem| {
                    initStructFields(fi.array.child, elem);
                }
            }
            // Large scalar/byte buffers remain zero-initialized from @memset.
        } else if (fattr.default_value_ptr) |raw_ptr| {
            const typed: *const FType = @ptrCast(@alignCast(raw_ptr));
            @field(ptr.*, fname) = typed.*;
        }
    }
}

fn spi0SendByte(mmio: board.hal_mmio.MmioBus, byte: u8) void {
    mmio.write32(spi0_base_addr + spi0_off_spdr, byte);
    _ = mmio.read32(spi0_base_addr + spi0_off_spdr);
}

fn streamGray4FrameOverSpi0(mmio: board.hal_mmio.MmioBus, fb: []const u8, mode: u8) void {
    // Cancel RA8P1 module-stop for SPI1 (MSTPCRB bit 18) and read back to settle.
    const mstpcrb_addr: usize = 0x4020_3004;
    const spi1_mstp_bit: u32 = @as(u32, 1) << 18;
    mmio.write32(mstpcrb_addr, mmio.read32(mstpcrb_addr) & ~spi1_mstp_bit);
    _ = mmio.read32(mstpcrb_addr);
    mmio.barrier();
    mmio.write32(spi0_base_addr + spi0_off_spcr, spi0_spcr_spe);
    spi0SendByte(mmio, epd_spi_cmd_begin);

    var i: usize = 0;
    while (i < fb.len) {
        // Count consecutive identical bytes for RLE run (up to 256 bytes).
        const first = fb[i];
        var run_len: usize = 1;
        while (i + run_len < fb.len and run_len < 256 and fb[i + run_len] == first) : (run_len += 1) {}
        if (run_len >= 3) {
            spi0SendByte(mmio, epd_spi_cmd_rle);
            spi0SendByte(mmio, @intCast(run_len - 1));
            spi0SendByte(mmio, first);
            i += run_len;
            continue;
        }

        // Gather literal bytes until a >=3 byte run or 256 byte cap.
        const lit_start = i;
        var lit_len: usize = 0;
        while (i + lit_len < fb.len and lit_len < 256) {
            if (i + lit_len + 2 < fb.len and
                fb[i + lit_len] == fb[i + lit_len + 1] and
                fb[i + lit_len] == fb[i + lit_len + 2])
            {
                break;
            }
            lit_len += 1;
        }
        if (lit_len == 0) lit_len = 1;
        spi0SendByte(mmio, epd_spi_cmd_lit);
        spi0SendByte(mmio, @intCast(lit_len - 1));
        for (fb[lit_start .. lit_start + lit_len]) |b| {
            spi0SendByte(mmio, b);
        }
        i += lit_len;
    }

    spi0SendByte(mmio, epd_spi_cmd_commit);
    spi0SendByte(mmio, mode);
    mmio.barrier();
}

/// Read a TT21100 HID touch report packet over RIIC0 (`0x24`) using the exact
/// Renesas HUM Ch 39.3.4 dummy-read and zero-overread STOP sequence.
fn readTt21100PacketRiic0(mmio: board.hal_mmio.MmioBus, out: []u8) usize {
    if (out.len < 7) return 0;
    const base = board.hal_mmio.riic.base(0) orelse return 0;
    const riic = board.hal_mmio.riic;
    if ((mmio.read8(base + riic.off_iccr2) & riic.iccr2_bbsy) != 0) return 0;

    mmio.write8(base + riic.off_iccr2, riic.iccr2_st);
    var wait: u32 = 0;
    while (wait < 64) : (wait += 1) {
        const sr = mmio.read8(base + riic.off_icsr2);
        if ((sr & (riic.icsr2_nackf | riic.icsr2_al)) != 0) {
            mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
            return 0;
        }
        if ((sr & riic.icsr2_tdre) != 0) break;
    }

    mmio.write8(base + riic.off_icdrt, (@as(u8, 0x24) << 1) | 1);
    const addr_sr = mmio.read8(base + riic.off_icsr2);
    if ((addr_sr & (riic.icsr2_nackf | riic.icsr2_al)) != 0) {
        mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
        return 0;
    }

    // HUM Ch 39.3.4: mandatory dummy ICDRR read to prime the receive shift clock.
    _ = mmio.read8(base + riic.off_icdrr);

    const len_lo = mmio.read8(base + riic.off_icdrr);
    const len_hi = mmio.read8(base + riic.off_icdrr);
    out[0] = len_lo;
    out[1] = len_hi;
    const pkt_len: usize = @as(usize, len_lo) | (@as(usize, len_hi) << 8);
    if (pkt_len < 7) {
        mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
        return 2;
    }

    const want: usize = @min(pkt_len, out.len);
    var idx: usize = 2;
    while (idx < want) : (idx += 1) {
        if (idx + 1 == want) {
            mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
        }
        out[idx] = mmio.read8(base + riic.off_icdrr);
    }
    return want;
}

const FullSystem = struct {
    pub const fw_os = @import("fw_os");
    pub const fw_rpc = @import("fw_rpc");
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_os_security = @import("fw_os_security");
    pub const fw_os_sync = @import("fw_os_sync");
    pub const fw_os_diagnostics = @import("fw_os_diagnostics");
    pub const fw_drv_audio = @import("fw_drv_audio");
    pub const fw_drv_display = @import("fw_drv_display");
    pub const fw_drv_power = @import("fw_drv_power");
    pub const fw_drv_camera = @import("fw_drv_camera");
    pub const fw_drv_sensors = @import("fw_drv_sensors");
    pub const fw_drv_comms = @import("fw_drv_comms");
    pub const fw_drv_rtc = @import("fw_drv_rtc");

    pub const reader_mod = @import("apps/reader/root.zig");
    pub const dap_mod = @import("apps/dap/root.zig");
    pub const camera_mod = @import("apps/camera/root.zig");
    pub const settings_mod = @import("apps/settings/root.zig");
    pub const launcher_mod = @import("apps/launcher/root.zig");

    pub const linked_library_count: usize = 12;
    pub const fb_gray4_bytes: usize = (@as(usize, fw_os.DISPLAY_WIDTH) * @as(usize, fw_os.DISPLAY_HEIGHT)) / 2;

    comptime {
        // Cross-check BSP geometry, I2C addresses, IPC layout, and all 12 reusable libs.
        if (fw_os.DISPLAY_WIDTH != 1072 or fw_os.DISPLAY_HEIGHT != 1448)
            @compileError("fw_os display geometry mismatch with ED060KHE Carta 1300");
        if (fb_gray4_bytes > board.linker_contract.sdram_epd_fb_front.size)
            @compileError("1072x1448 gray4 framebuffer exceeds SDRAM_EPD_FB_FRONT");
        if (fw_drv_display.tps651851.default_addr != 0x68)
            @compileError("TPS651851 I2C address mismatch");
        if (fw_drv_display.tt21100.default_addr != 0x24)
            @compileError("TT21100 I2C address mismatch");
        if (fw_drv_display.tps61052.default_addr != 0x33)
            @compileError("TPS61052 I2C address mismatch");
        if (fw_drv_camera.imx708.i2c_addr != 0x1A)
            @compileError("IMX708 I2C address mismatch");
        if (fw_drv_camera.dw9807.i2c_addr != 0x0C)
            @compileError("DW9807 I2C address mismatch");
        if (fw_drv_power.bq25798.default_addr != 0x6B)
            @compileError("BQ25798 I2C address mismatch");
        if (fw_drv_power.max17261.default_addr != 0x36)
            @compileError("MAX17261 I2C address mismatch");
        if (fw_drv_power.tmp1075.default_addr != 0x49)
            @compileError("TMP1075 I2C address mismatch");
        if (fw_drv_audio.es9039q2m.default_i2c_addr != 0x48)
            @compileError("ES9039Q2M I2C address mismatch");
        if (fw_drv_audio.tlv320adc5120.default_i2c_addr != 0x4E)
            @compileError("TLV320ADC5120 I2C address mismatch");
        if (fw_drv_sensors.als.default_addr != 0x44)
            @compileError("OPT4001 I2C address mismatch");
        if (fw_drv_sensors.accel.default_addr != 0x18)
            @compileError("LIS2DTW12 I2C address mismatch");
        if (fw_drv_sensors.tt21100.default_addr != 0x24)
            @compileError("TT21100 sensor I2C address mismatch");
        if (board.ipc_layout.seqlock_audio_snapshot.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("IPC seqlock_audio_snapshot window too small for SharedSnapshot");
        // Verify compile-time surface of security, sync, diagnostics, comms, and rtc libs.
        _ = fw_os_security.keystore.KeyStore;
        _ = fw_os_security.tls_pinning.TlsPinTable;
        _ = fw_os_security.ota_verify.OtaStreamVerifier;
        _ = fw_os_sync.sync_queue.SyncQueue(16);
        _ = fw_os_sync.sync_journal.SyncJournal;
        _ = fw_os_diagnostics.flight_recorder.DefaultFlightRecorder;
        _ = fw_os_diagnostics.suite.SuiteRunner;
        _ = fw_drv_comms.esp32_c6.Esp32C6;
        _ = fw_drv_comms.http_client.HttpClient;
        _ = fw_drv_comms.fat32.Fat32Volume;
        _ = fw_drv_rtc.rtc.Ra8Rtc;
        _ = fw_drv_rtc.dst_engine.DstProfile;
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

    const AudioBackendGlue = struct {
        fn play(ctx: *anyopaque) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            _ = c.play() catch return error.BackendFailed;
        }
        fn pause(ctx: *anyopaque) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            _ = c.pause() catch return error.BackendFailed;
        }
        fn stop(ctx: *anyopaque) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            _ = c.stop() catch return error.BackendFailed;
        }
        fn setVolumeHalfDb(ctx: *anyopaque, half_db: i16) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            _ = c.setVolumeHalfDb(half_db) catch return error.BackendFailed;
        }
        fn setOutputRoute(ctx: *anyopaque, route: fw_os.OutputRoute) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            const r: fw_os_audio.OutputRoute = @fromBackingInt(@intCast(@backingInt(route)));
            _ = c.setOutputRoute(r) catch return error.BackendFailed;
        }
        fn setAmpMode(ctx: *anyopaque, mode: fw_os.AmpMode) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            const m: fw_os_audio.AmpMode = @fromBackingInt(@intCast(@backingInt(mode)));
            _ = c.setAmpMode(m) catch return error.BackendFailed;
        }
        fn setEq(ctx: *anyopaque, preset: fw_os.EqPreset, bands: [10]i8) fw_os.Error!void {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            const p: fw_os_audio.EqPreset = @fromBackingInt(@intCast(@backingInt(preset)));
            _ = c.setEq(p != .flat, p, bands) catch return error.BackendFailed;
        }
        fn pollStatus(ctx: *anyopaque, out: *fw_os.AudioStatus) bool {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            var src: fw_os_audio.AudioStatus = undefined;
            if (!c.pollStatus(&src)) return false;
            out.state = @fromBackingInt(@intCast(@backingInt(src.state)));
            out.volume_half_db = src.volume_half_db;
            out.muted = src.muted;
            out.route = @fromBackingInt(@intCast(@backingInt(src.route)));
            out.amp_mode = @fromBackingInt(@intCast(@backingInt(src.amp_mode)));
            out.desktop_lockout_reason = @fromBackingInt(@intCast(@backingInt(src.desktop_lockout_reason)));
            out.eq_preset = @fromBackingInt(@intCast(@backingInt(src.eq_preset)));
            out.eq_bands_db = src.eq_bands_db;
            out.crossfeed_enabled = src.crossfeed_enabled;
            out.loudness_norm_enabled = src.loudness_norm_enabled;
            out.gapless_ready = src.gapless_ready;
            out.shuffle = src.shuffle;
            out.repeat = @fromBackingInt(@intCast(@backingInt(src.repeat)));
            out.position_ms = src.position_ms;
            out.duration_ms = src.duration_ms;
            out.sample_rate_hz = src.sample_rate_hz;
            out.bit_depth = src.bit_depth;
            out.setCodec(src.codec());
            out.setTitle(src.title());
            out.setArtist(src.artist());
            out.queue_index = src.queue_index;
            out.queue_len = src.queue_len;
            out.underrun_count = src.underrun_count;
            return true;
        }
        fn bind(client: *fw_os_audio.AudioClient) fw_os.AudioBackend {
            return .{
                .ptr = @ptrCast(client),
                .play = play,
                .pause = pause,
                .stop = stop,
                .setVolumeHalfDb = setVolumeHalfDb,
                .setOutputRoute = setOutputRoute,
                .setAmpMode = setAmpMode,
                .setEq = setEq,
                .pollStatus = pollStatus,
            };
        }
    };

    const SpiDisplaySinkGlue = struct {
        fn flush(ptr: *anyopaque, f: fw_os.FrameFlush) void {
            const self: *FullSystem = @ptrCast(@alignCast(ptr));
            const fb = self.runtime.compositor.framebuffer orelse return;
            const mmio = if (self.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
            streamGray4FrameOverSpi0(mmio, fb, @backingInt(f.mode));
            self.epd_flushes +|= 1;
        }
    };

    runtime: fw_os.Os,
    launcher_app: launcher_mod.os_adapter.Adapter(fw_os) = .{},
    reader_app: reader_mod.ReaderApp = reader_mod.ReaderApp.create(),
    dap_app: dap_mod.os_adapter.Adapter(fw_os) = .{},
    camera_app: camera_mod.os_adapter.Adapter(fw_os) = .{},
    settings_app: settings_mod.os_adapter.Adapter(fw_os) = .{},
    shared_audio: fw_os_audio.SharedSnapshot = .{},
    flight_recorder: fw_os_diagnostics.flight_recorder.DefaultFlightRecorder = .{},
    sync_queue: fw_os_sync.sync_queue.SyncQueue(16) = .{},
    tls_pins: fw_os_security.tls_pinning.TlsPinTable = .{},
    buttons: fw_os.input_buttons.ButtonInputProcessor = .{},
    status_bar: fw_os.status_bar.StatusBarController = .{},
    board_handles: ?board.board_init.Cpu0BoardHandles = null,

    audio_rpc_channel: board.ipc_transport.SharedRpcChannel = undefined,
    audio_rpc_rx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    audio_rpc_tx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    audio_client: fw_os_audio.AudioClient = undefined,
    audio_ipc_attached: bool = false,
    audio_ipc_greeted: bool = false,
    audio_ipc_demo_stage: u8 = 0,

    touch_down: bool = false,
    touch_events_seen: u32 = 0,
    epd_flushes: u32 = 0,
    tick_count: u32 = 0,

    pub noinline fn init(self: *FullSystem) !void {
        initDefaultsInPlace(FullSystem, self);
        // Restore the 4 first-party Launcher app tiles (initDefaultsInPlace zeroes >64B structs).
        self.launcher_app.inner.reg = launcher_mod.registry.AppRegistry.initWithFirstParty();
        self.runtime = fw_os.Os.init(.{});
        _ = try self.runtime.registerApp(self.launcher_app.asApp());
        _ = try self.runtime.registerApp(self.reader_app.asApp());
        _ = try self.runtime.registerApp(self.dap_app.asApp());
        _ = try self.runtime.registerApp(self.camera_app.asApp());
        _ = try self.runtime.registerApp(self.settings_app.asApp());
        try self.runtime.launchApp("launcher");
        _ = self.flight_recorder.record(0, .system, .info, 0x0001, @intCast(linked_library_count), "cpu0_init");
    }

    pub noinline fn initHardware(self: *FullSystem, mmio: board.hal_mmio.MmioBus, cfg: board.board_init.Cpu0InitConfig) !void {
        self.board_handles = null;
        const handles = board.board_init.initCpu0Board(mmio, cfg) catch |err| {
            _ = self.flight_recorder.record(1, .system, .fault, 0x00F0, 0, "cpu0_hw_fail");
            return err;
        };
        self.board_handles = handles;
        const sev: fw_os_diagnostics.flight_recorder.Severity = if (handles.isReady() and !handles.isSafeMode())
            .info
        else
            .warn;
        _ = self.flight_recorder.record(1, .system, sev, 0x0002, @intCast(@backingInt(handles.boot_mode)), "cpu0_hw");
    }

    /// Attach an `fw_os_audio.AudioClient` over a shared-SRAM or loopback `SharedRpcChannel`.
    pub noinline fn attachAudioIpc(
        self: *FullSystem,
        channel: board.ipc_transport.SharedRpcChannel,
        snapshot_ro: ?*const fw_os_audio.SharedSnapshot,
    ) void {
        self.audio_rpc_channel = channel;
        const wire: fw_rpc.Transport = .{
            .ctx = @ptrCast(&self.audio_rpc_channel),
            .vtable = &RpcTransportGlue.vtable,
        };
        self.audio_client = fw_os_audio.AudioClient.init(
            wire,
            &self.audio_rpc_rx_buf,
            &self.audio_rpc_tx_buf,
            snapshot_ro,
        );
        self.audio_ipc_attached = true;
        self.audio_ipc_greeted = false;
        self.audio_ipc_demo_stage = 0;
        self.runtime.services.audio.backend = AudioBackendGlue.bind(&self.audio_client);
    }

    /// Attach freestanding SDRAM framebuffer (`0x6800_0000`) and SPI0 EPD flush sink.
    pub fn attachFreestandingDisplay(self: *FullSystem) void {
        const fb_ptr: [*]u8 = @ptrFromInt(board.linker_contract.sdram_epd_fb_front.base);
        const fb = fb_ptr[0..fb_gray4_bytes];
        @memset(fb, 0xFF);
        self.runtime.compositor.framebuffer = fb;
        self.runtime.compositor.pixel_format = .gray4_packed;
        self.runtime.compositor.display_sink = .{
            .ptr = @ptrCast(self),
            .flush = SpiDisplaySinkGlue.flush,
        };
        self.runtime.compositor.force_full_refresh = true;
        self.runtime.compositor.dirty.markAll(.gc16);
    }

    /// Power up `TT21100` (`TP_PWR_EN` + `TP_XRES_N`) and poll `TP_INT_N` over `RIIC0`.
    pub fn enableTouchHardware(self: *FullSystem) void {
        const mmio = if (self.board_handles) |h| h.mmio else return;
        var pwr = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.pwr_en);
        var xres = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.xres_n);
        pwr.writeHigh(true);
        xres.writeHigh(true);
        mmio.barrier();
    }

    pub fn pollTouchHardware(self: *FullSystem) bool {
        const mmio = if (self.board_handles) |h| h.mmio else return false;
        const int_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.int_n);
        if (int_pin.readHigh()) return false;

        var pkt: [27]u8 = @splat(0);
        const n = readTt21100PacketRiic0(mmio, &pkt);
        if (n < 7 or pkt[2] != 0x01) return false;

        const count = pkt[6];
        if (count == 0) {
            self.touch_down = false;
            return false;
        }
        if (n < 17) return false;
        const x: u16 = @as(u16, pkt[9]) | (@as(u16, pkt[10]) << 8);
        const y: u16 = @as(u16, pkt[11]) | (@as(u16, pkt[12]) << 8);
        if (!self.touch_down) {
            self.touch_down = true;
            self.touch_events_seen +|= 1;
            return self.runtime.pushTouch(.{
                .action = .tap,
                .x = x,
                .y = y,
            });
        }
        return false;
    }

    /// Service `AudioClient` RPC handshake, commands, and lock-free `SharedSnapshot` polling.
    pub fn serviceAudioIpc(self: *FullSystem, cpu1_ready: bool) void {
        if (!self.audio_ipc_attached or !cpu1_ready) return;

        if (!self.audio_ipc_greeted) {
            self.audio_client.greet() catch return;
            self.audio_ipc_greeted = true;
        }

        _ = self.audio_client.poll() catch {};
        var st: fw_os_audio.AudioStatus = undefined;
        _ = self.audio_client.pollStatus(&st);

        // Once the RPC handshake completes and Music/DAP is launched, dispatch
        // real audio RPC commands over 0x2218_0000 in break-before-make safe order:
        // Stage 0: volume (-12 dB), 10-band vocal EQ, and 4.4mm balanced route switch.
        // Stage 1: once the relay transition settles onto bal_4_4mm, start playback.
        if (self.audio_client.isReady()) {
            const active_id = if (self.runtime.apps.activeApp()) |a| a.id else "";
            if (self.audio_ipc_demo_stage == 0 and std.mem.eql(u8, active_id, "dap")) {
                _ = self.audio_client.setVolumeHalfDb(-24) catch {};
                _ = self.audio_client.setEq(true, .vocal, .{ 0, 0, 2, 4, 4, 2, 0, 0, 0, 0 }) catch {};
                _ = self.audio_client.setOutputRoute(.bal_4_4mm) catch {};
                self.audio_ipc_demo_stage = 1;
            } else if (self.audio_ipc_demo_stage == 1 and
                st.route == .bal_4_4mm and
                !self.audio_client.telemetry().transition_active)
            {
                _ = self.audio_client.play() catch {};
                self.audio_ipc_demo_stage = 2;
            }
        }
    }

    pub fn deinit(self: *FullSystem) void {
        self.runtime.deinit();
    }

    pub fn tick(self: *FullSystem, dt_ms: u32) fw_os.TickResult {
        self.tick_count +|= 1;
        return self.runtime.runTick(dt_ms);
    }

    pub fn launchApp(self: *FullSystem, id: []const u8) !void {
        try self.runtime.launchApp(id);
    }
};

var cpu0_system_storage: System = undefined;

pub fn bootCpu0() callconv(.c) noreturn {
    if (full_stack_enabled) {
        // Enable Armv8-M FPU (CP10/CP11) before any VFP/f64 init runs.
        const cpacr_mmio = board.hal_mmio.HardwareMmio.bus();
        cpacr_mmio.write32(
            board.startup.scb_cpacr_addr,
            cpacr_mmio.read32(board.startup.scb_cpacr_addr) | board.startup.cpacr_fpu_full_access,
        );
        cpacr_mmio.barrier();
        cpu0_system_storage.init() catch faultSpin();

        // Ensure shared-SRAM RPC rings are initialized before releasing CPU1.
        const hw_chan = board.ipc_transport.SharedRpcChannel.cpu0Hardware();
        if (hw_chan.tx.ctrl.capacity != board.ipc_transport.ring_capacity or
            hw_chan.rx.ctrl.capacity != board.ipc_transport.ring_capacity)
        {
            hw_chan.resetBoth();
        }

        cpu0_system_storage.initHardware(board.hal_mmio.HardwareMmio.bus(), .{
            .run_selftest = false,
            .ospi_require_jedec = false,
            .sdram_poll_limit = 64,
            .cpu1_release_poll_limit = 64,
        }) catch faultSpin();
        if (cpu0_system_storage.board_handles) |h| {
            if (!h.isReady()) faultSpin();
        } else {
            faultSpin();
        }

        cpu0_system_storage.attachFreestandingDisplay();
        cpu0_system_storage.enableTouchHardware();
        const snap_ro: *const FullSystem.fw_os_audio.SharedSnapshot = @ptrFromInt(board.ipc_layout.seqlock_audio_snapshot.base);
        cpu0_system_storage.attachAudioIpc(hw_chan, snap_ro);

        const mmio = board.hal_mmio.HardwareMmio.bus();
        const mb_base = board.ipc_layout.mailbox_header.base;
        const cpu1_ready_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_ready");
        const cpu0_hb_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu0_heartbeat_ms");

        var uptime_ms: u32 = 0;
        while (true) {
            _ = cpu0_system_storage.pollTouchHardware();
            const cpu1_ready = (mmio.read32(cpu1_ready_addr) & 0xFFFF) != 0;
            cpu0_system_storage.serviceAudioIpc(cpu1_ready);
            _ = cpu0_system_storage.tick(16);
            uptime_ms +%= 16;
            mmio.write32(cpu0_hb_addr, uptime_ms);
        }
    }
    while (true) {}
}

fn faultSpin() callconv(.c) noreturn {
    while (true) {}
}

const cpu0_initial_sp: usize = board.linker_contract.dtcm_stack_hot.base + board.linker_contract.dtcm_stack_hot.size;

const cpu0_vector_table = [16]*const anyopaque{
    @ptrFromInt(cpu0_initial_sp),
    @ptrCast(&bootCpu0),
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
        @export(&bootCpu0, .{ .name = "_start" });
        @export(&cpu0_vector_table, .{ .name = "g_cpu0_vectors", .section = ".vectors" });
    }
}

pub fn main() void {}

test "firmware identity and board BSP invariants" {
    try std.testing.expectEqualStrings("ra8-ereader", firmware_name);
    try std.testing.expectEqualStrings("0.1.0", firmware_version);
    try std.testing.expectEqual(@as(usize, 199), board.pinmux.entries.len);
    try std.testing.expectEqual(@as(usize, 90), board.dedicated.balls.len);
    try std.testing.expectEqual(@as(usize, 26), board.linker_contract.all_partitions.len);
}

test "full cpu0 system wires all 12 reusable libs, registers 5 apps, preserves 4 launcher tiles, and runs ticks" {
    if (!full_stack_enabled) return;

    try std.testing.expectEqual(@as(usize, 12), FullSystem.linked_library_count);

    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Verify all 4 first-party Launcher tiles survived initDefaultsInPlace.
    try std.testing.expectEqual(@as(usize, 4), sys.launcher_app.inner.reg.count);

    const app_ids = [_][]const u8{ "launcher", "reader", "dap", "camera", "settings", "launcher" };
    for (app_ids) |id| {
        try sys.launchApp(id);
        const res = sys.tick(16);
        try std.testing.expectEqualStrings(id, res.active_app_id);
        try std.testing.expect(res.flushed);
    }

    try std.testing.expectEqual(@as(usize, 1), sys.flight_recorder.count);
}

test "cpu0 system fault injection: unknown app launch, initHardware failure/rollback, and re-init idempotency" {
    if (!full_stack_enabled) return;

    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Launching an unregistered app ID fails cleanly without disturbing the active launcher.
    try std.testing.expectError(error.AppNotFound, sys.launchApp("nonexistent.fwapp"));
    const after_bad = sys.tick(16);
    try std.testing.expectEqualStrings("launcher", after_bad.active_app_id);

    // Zero-MMIO stub bus for testing initHardware error and degraded rollback paths.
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

    // Misaligned VTOR fails with StartupFailed, leaves board_handles null, and logs fault event.
    var bad_cfg: board.board_init.Cpu0InitConfig = .{};
    bad_cfg.core_config.vtor_addr += 4;
    try std.testing.expectError(error.StartupFailed, sys.initHardware(stub.bus(), bad_cfg));
    try std.testing.expectEqual(@as(?board.board_init.Cpu0BoardHandles, null), sys.board_handles);
    try std.testing.expectEqual(@as(usize, 2), sys.flight_recorder.count);

    // Degraded bringup (clocks fail to lock on stub bus) lands cleanly in safe_halted (!isReady).
    var degraded_cfg: board.board_init.Cpu0InitConfig = .{
        .run_selftest = false,
        .sdram_poll_limit = 4,
        .cpu1_release_poll_limit = 4,
    };
    degraded_cfg.clock_config.poll_limit = 4;
    try sys.initHardware(stub.bus(), degraded_cfg);
    try std.testing.expect(!sys.board_handles.?.isReady());
    try std.testing.expectEqual(board.bringup.Phase.safe_halted, sys.board_handles.?.bringup_phase);
    try std.testing.expectEqual(@as(usize, 3), sys.flight_recorder.count);

    // Re-init after degraded state restores clean launcher state idempotently.
    sys.deinit();
    try sys.init();
    try std.testing.expectEqual(@as(?board.board_init.Cpu0BoardHandles, null), sys.board_handles);
    try std.testing.expectEqual(@as(usize, 1), sys.flight_recorder.count);
}
