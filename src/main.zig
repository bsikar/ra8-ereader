// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) primary OS and application entrypoint for `ra8-ereader`.
//! Wires `board.board_init.initCpu0Board()`, all 12 reusable `ra8-firmware`
//! libraries (`fw_os`, `fw_os_audio`, `fw_os_security`, `fw_os_sync`,
//! `fw_os_diagnostics`, `fw_drv_{audio,display,power,camera,sensors,comms,rtc}`),
//! and all 5 first-party apps (`launcher`, `reader`, `dap`, `camera`, `settings`).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board/root.zig");

pub const firmware_name = "ra8-ereader";
pub const firmware_version = "0.1.0";
pub const full_stack_enabled = build_options.has_fw_libs;

pub const System = if (full_stack_enabled) FullSystem else MinimalSystem;

const MinimalSystem = struct {
    pub fn init(self: *MinimalSystem) !void {
        _ = self;
    }

    pub fn deinit(_: *MinimalSystem) void {}
};

fn initDefaultsInPlace(comptime T: type, ptr: *T) void {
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

const FullSystem = struct {
    pub const fw_os = @import("fw_os");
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

    comptime {
        // Cross-check BSP geometry, I2C addresses, IPC layout, and all 12 reusable libs.
        if (fw_os.DISPLAY_WIDTH != 1072 or fw_os.DISPLAY_HEIGHT != 1448)
            @compileError("fw_os display geometry mismatch with ED060KHE Carta 1300");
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
        if (board.ipc_layout.cpu0_ipc_mpu_region.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("IPC window too small for SharedSnapshot");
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

    pub fn init(self: *FullSystem) !void {
        initDefaultsInPlace(FullSystem, self);
        self.runtime = fw_os.Os.init(.{});
        _ = try self.runtime.registerApp(self.launcher_app.asApp());
        _ = try self.runtime.registerApp(self.reader_app.asApp());
        _ = try self.runtime.registerApp(self.dap_app.asApp());
        _ = try self.runtime.registerApp(self.camera_app.asApp());
        _ = try self.runtime.registerApp(self.settings_app.asApp());
        try self.runtime.launchApp("launcher");
        _ = self.flight_recorder.record(0, .system, .info, 0x0001, @intCast(linked_library_count), "cpu0_init");
    }

    pub fn initHardware(self: *FullSystem, mmio: board.hal_mmio.MmioBus, cfg: board.board_init.Cpu0InitConfig) !void {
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

    pub fn deinit(self: *FullSystem) void {
        self.runtime.deinit();
    }

    pub fn tick(self: *FullSystem, dt_ms: u32) fw_os.TickResult {
        return self.runtime.runTick(dt_ms);
    }

    pub fn launchApp(self: *FullSystem, id: []const u8) !void {
        try self.runtime.launchApp(id);
    }
};

var cpu0_system_storage: System = undefined;

pub fn bootCpu0() callconv(.c) noreturn {
    if (full_stack_enabled) {
        cpu0_system_storage.init() catch {};
        cpu0_system_storage.initHardware(board.hal_mmio.HardwareMmio.bus(), .{
            .run_selftest = false,
            .sdram_poll_limit = 64,
            .cpu1_release_poll_limit = 64,
        }) catch {};
        if (cpu0_system_storage.board_handles) |h| {
            if (!h.isReady()) faultSpin();
        }
        while (true) {
            _ = cpu0_system_storage.tick(16);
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

test "full cpu0 system wires all 12 reusable libs, registers 5 apps, and runs ticks" {
    if (!full_stack_enabled) return;

    try std.testing.expectEqual(@as(usize, 12), FullSystem.linked_library_count);

    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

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
