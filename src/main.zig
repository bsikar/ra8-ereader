// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) unified firmware entrypoint for the RA8P1 E-Reader and
//! audiophile DAP. Wires the verified board BSP (`src/board/`), `fw_os`
//! SystemUI runtime, `fw_os_audio` IPC snapshot/client, reusable IC drivers
//! (`fw_drv_{audio,display,power,camera}`), and all 5 first-party apps
//! (`launcher`, `reader`, `dap`, `camera`, `settings`) plus `.fwapp` slot.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board/root.zig");

pub const firmware_name = "ra8-ereader";
pub const firmware_version = "0.1.0";

pub const full_stack_enabled = build_options.has_fw_libs;

pub const System = if (full_stack_enabled) FullSystem else MinimalSystem;

const MinimalSystem = struct {
    pub fn init() MinimalSystem {
        return .{};
    }

    pub fn deinit(_: *MinimalSystem) void {}
};

fn initDefaultsInPlace(comptime T: type, ptr: *T) void {
    @memset(std.mem.asBytes(ptr), 0);
    initNonZeroDefaults(T, ptr);
}

fn initNonZeroDefaults(comptime T: type, ptr: *T) void {
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |st| {
            inline for (st.field_names, st.field_types, st.field_attrs) |fname, FType, fattr| {
                if (fattr.defaultValue(FType)) |val| {
                    const bytes = std.mem.asBytes(&val);
                    const all_zero = comptime blk: {
                        @setEvalBranchQuota(500_000);
                        for (bytes) |b| {
                            if (b != 0) break :blk false;
                        }
                        break :blk true;
                    };
                    if (!all_zero) {
                        if (@typeInfo(FType) == .@"struct" and @sizeOf(FType) > 128) {
                            initNonZeroDefaults(FType, &@field(ptr.*, fname));
                        } else {
                            @field(ptr.*, fname) = val;
                        }
                    }
                } else if (@typeInfo(FType) == .@"struct") {
                    initNonZeroDefaults(FType, &@field(ptr.*, fname));
                }
            }
        },
        else => {},
    }
}

const FullSystem = struct {
    pub const fw_os = @import("fw_os");
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_drv_audio = @import("fw_drv_audio");
    pub const fw_drv_display = @import("fw_drv_display");
    pub const fw_drv_power = @import("fw_drv_power");
    pub const fw_drv_camera = @import("fw_drv_camera");

    pub const reader_mod = @import("apps/reader/root.zig");
    pub const dap_mod = @import("apps/dap/root.zig");
    pub const camera_mod = @import("apps/camera/root.zig");
    pub const settings_mod = @import("apps/settings/root.zig");
    pub const launcher_mod = @import("apps/launcher/root.zig");

    comptime {
        // Cross-check BSP geometry, I2C addresses, and IPC layout against reusable libs.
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
        if (board.ipc_layout.cpu0_ipc_mpu_region.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("IPC window too small for SharedSnapshot");
    }

    runtime: fw_os.Os,
    launcher_app: launcher_mod.os_adapter.Adapter(fw_os) = .{},
    reader_app: reader_mod.ReaderApp = reader_mod.ReaderApp.create(),
    dap_app: dap_mod.os_adapter.Adapter(fw_os) = .{},
    camera_app: camera_mod.os_adapter.Adapter(fw_os) = .{},
    settings_app: settings_mod.os_adapter.Adapter(fw_os) = .{},
    shared_audio: fw_os_audio.SharedSnapshot = .{},

    pub fn init(self: *FullSystem) !void {
        initDefaultsInPlace(FullSystem, self);
        self.runtime = fw_os.Os.init(.{});
        _ = try self.runtime.registerApp(self.launcher_app.asApp());
        _ = try self.runtime.registerApp(self.reader_app.asApp());
        _ = try self.runtime.registerApp(self.dap_app.asApp());
        _ = try self.runtime.registerApp(self.camera_app.asApp());
        _ = try self.runtime.registerApp(self.settings_app.asApp());
        try self.runtime.launchApp("launcher");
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

test "full cpu0 system boots, registers all 5 first-party apps, and runs ticks" {
    if (!full_stack_enabled) return;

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
}
