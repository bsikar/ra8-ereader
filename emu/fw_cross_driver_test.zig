//! Live cross-driver parity suite binding the REAL `fw_drv_sensors` and
//! `fw_drv_audio` drivers directly to the mounted `ereader` `ra8p1` RIIC bus
//! and GPIO peripheral registers (`OPT4001`, `LIS2DTW12`, `DRV5032` Hall cover,
//! `XU316`, `ES9039Q2M`, and `TLV320ADC5120`).
//!
//! Run with `zig test` supplying `-Mra8`, `-Mfw_drv_sensors`, and
//! `-Mfw_drv_audio` pointing at `ra8-emulator` and `ra8-firmware`.
const std = @import("std");
const ra8 = @import("ra8");
const fw_drv_sensors = @import("fw_drv_sensors");
const fw_drv_audio = @import("fw_drv_audio");

const board = @import("board.zig");
const e2e = @import("e2e_boot_test.zig");
const mcp_main = @import("mcp_main.zig");
const pins = board.pins;

const SensRiicAdapter = struct {
    brd: *ra8.board.board.Board,

    fn write(ctx: *anyopaque, addr: u7, data: []const u8) fw_drv_sensors.bus.BusError!void {
        const self: *SensRiicAdapter = @ptrCast(@alignCast(ctx));
        const dev = self.brd.wire.controller.devices.find(addr) orelse return error.Nack;
        if (!dev.acks()) return error.Nack;
        for (data) |b| dev.write(b);
        dev.stop();
    }

    fn read(ctx: *anyopaque, addr: u7, out: []u8) fw_drv_sensors.bus.BusError!void {
        const self: *SensRiicAdapter = @ptrCast(@alignCast(ctx));
        const dev = self.brd.wire.controller.devices.find(addr) orelse return error.Nack;
        if (!dev.acks()) return error.Nack;
        const n = dev.read(out);
        dev.stop();
        if (n != out.len) return error.IoError;
    }

    fn writeRead(ctx: *anyopaque, addr: u7, tx: []const u8, rx: []u8) fw_drv_sensors.bus.BusError!void {
        const self: *SensRiicAdapter = @ptrCast(@alignCast(ctx));
        const dev = self.brd.wire.controller.devices.find(addr) orelse return error.Nack;
        if (!dev.acks()) return error.Nack;
        for (tx) |b| dev.write(b);
        const n = dev.read(rx);
        dev.stop();
        if (n != rx.len) return error.IoError;
    }

    const vtable: fw_drv_sensors.bus.I2cBus.VTable = .{
        .write = write,
        .read = read,
        .writeRead = writeRead,
    };

    fn interface(self: *SensRiicAdapter) fw_drv_sensors.bus.I2cBus {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

const SensGpioAdapter = struct {
    g: *ra8.chip.periph.gpio.Gpio,
    pin: board.Pin,

    fn read(ctx: *anyopaque) fw_drv_sensors.bus.GpioError!fw_drv_sensors.bus.GpioLevel {
        const self: *SensGpioAdapter = @ptrCast(@alignCast(ctx));
        return if (self.g.pinLevel(self.pin.port, self.pin.pin)) .high else .low;
    }

    fn write(ctx: *anyopaque, level: fw_drv_sensors.bus.GpioLevel) fw_drv_sensors.bus.GpioError!void {
        const self: *SensGpioAdapter = @ptrCast(@alignCast(ctx));
        board.driveGpioOutput(self.g, self.pin, level == .high);
    }

    const vtable: fw_drv_sensors.bus.GpioPin.VTable = .{
        .read = read,
        .write = write,
    };

    fn interface(self: *SensGpioAdapter) fw_drv_sensors.bus.GpioPin {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

const AudioRiicAdapter = struct {
    brd: *ra8.board.board.Board,

    fn write(ptr: *anyopaque, addr: u7, data: []const u8) fw_drv_audio.bus.I2cError!void {
        const self: *AudioRiicAdapter = @ptrCast(@alignCast(ptr));
        const dev = self.brd.wire.controller.devices.find(addr) orelse return error.Nack;
        if (!dev.acks()) return error.Nack;
        for (data) |b| dev.write(b);
        dev.stop();
    }

    fn read(ptr: *anyopaque, addr: u7, out: []u8) fw_drv_audio.bus.I2cError!void {
        const self: *AudioRiicAdapter = @ptrCast(@alignCast(ptr));
        const dev = self.brd.wire.controller.devices.find(addr) orelse return error.Nack;
        if (!dev.acks()) return error.Nack;
        const n = dev.read(out);
        dev.stop();
        if (n != out.len) return error.BusError;
    }

    fn writeRead(ptr: *anyopaque, addr: u7, tx: []const u8, rx: []u8) fw_drv_audio.bus.I2cError!void {
        const self: *AudioRiicAdapter = @ptrCast(@alignCast(ptr));
        const dev = self.brd.wire.controller.devices.find(addr) orelse return error.Nack;
        if (!dev.acks()) return error.Nack;
        for (tx) |b| dev.write(b);
        const n = dev.read(rx);
        dev.stop();
        if (n != rx.len) return error.BusError;
    }

    const vtable: fw_drv_audio.bus.I2cBus.VTable = .{
        .write = write,
        .read = read,
        .writeRead = writeRead,
    };

    fn interface(self: *AudioRiicAdapter) fw_drv_audio.bus.I2cBus {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

const AudioGpioAdapter = struct {
    g: *ra8.chip.periph.gpio.Gpio,
    pin: board.Pin,

    fn write(ptr: *anyopaque, high: bool) fw_drv_audio.bus.GpioError!void {
        const self: *AudioGpioAdapter = @ptrCast(@alignCast(ptr));
        board.driveGpioOutput(self.g, self.pin, high);
    }

    fn read(ptr: *anyopaque) fw_drv_audio.bus.GpioError!bool {
        const self: *AudioGpioAdapter = @ptrCast(@alignCast(ptr));
        return self.g.pinLevel(self.pin.port, self.pin.pin);
    }

    const vtable: fw_drv_audio.bus.GpioPin.VTable = .{
        .write = write,
        .read = read,
    };

    fn interface(self: *AudioGpioAdapter) fw_drv_audio.bus.GpioPin {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

const StepClock = struct {
    now_ms: u64 = 1000,

    fn sensNowMs(ctx: *anyopaque) u64 {
        const self: *StepClock = @ptrCast(@alignCast(ctx));
        return self.now_ms;
    }

    fn sensDelayMs(ctx: *anyopaque, ms: u32) void {
        const self: *StepClock = @ptrCast(@alignCast(ctx));
        self.now_ms += ms;
    }

    const sens_vt: fw_drv_sensors.bus.Clock.VTable = .{
        .nowMs = sensNowMs,
        .delayMs = sensDelayMs,
    };

    fn sensClock(self: *StepClock) fw_drv_sensors.bus.Clock {
        return .{ .ctx = self, .vtable = &sens_vt };
    }

    fn audioNowMs(ptr: *anyopaque) u64 {
        const self: *StepClock = @ptrCast(@alignCast(ptr));
        return self.now_ms;
    }

    fn audioDelayMs(ptr: *anyopaque, ms: u32) void {
        const self: *StepClock = @ptrCast(@alignCast(ptr));
        self.now_ms += ms;
    }

    const audio_vt: fw_drv_audio.bus.Clock.VTable = .{
        .nowMs = audioNowMs,
        .delayMs = audioDelayMs,
    };

    fn audioClock(self: *StepClock) fw_drv_audio.bus.Clock {
        return .{ .ptr = self, .vtable = &audio_vt };
    }
};

test "live cross-driver parity: real fw_drv_sensors (Opt4001, Lis2dtw12, HallCover) talks over ra8p1 RIIC/GPIO" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out_buf: [128]u8 = undefined;
    var clk = StepClock{};
    var riic_bus = SensRiicAdapter{ .brd = brd };

    // 1. Real fw_drv_sensors.als.Opt4001 over ra8p1 RIIC 0x44.
    var als = fw_drv_sensors.als.Opt4001.init(riic_bus.interface(), fw_drv_sensors.als.default_addr, null);
    try std.testing.expectEqual(@as(u16, 0x0121), try als.verifyDeviceId());
    try als.configure(.{ .mode = .continuous, .conv_time = .ms100 });

    _ = try mounted.control("als.lux", "140", &out_buf);
    const s140 = try als.readSample();
    try std.testing.expectEqual(@as(u32, 140), s140.lux);
    const fl_indoor = try als.pollFrontlightTarget();
    try std.testing.expect(fl_indoor.brightness_permille > 0);

    _ = try mounted.control("als.lux", "2000", &out_buf);
    const fl_day = try als.pollFrontlightTarget();
    try std.testing.expectEqual(@as(u16, 0), fl_day.brightness_permille);

    // 2. Real fw_drv_sensors.accel.Lis2dtw12 over ra8p1 RIIC 0x18.
    var acc = fw_drv_sensors.accel.Lis2dtw12.init(riic_bus.interface(), clk.sensClock(), fw_drv_sensors.accel.default_addr);
    try acc.verifyWhoAmI();
    try acc.configure(.{ .odr = .hz50, .full_scale = .g4 });

    _ = try mounted.control("accel.orientation", "landscape_cw", &out_buf);
    _ = try acc.poll();
    clk.now_ms += 400;
    const p_rot = try acc.poll();
    try std.testing.expectEqual(@as(?fw_drv_sensors.accel.Orientation, .landscape_cw), p_rot.new_orientation);

    _ = try mounted.control("accel.drop", "freefall", &out_buf);
    _ = try acc.poll();
    clk.now_ms += 150;
    const p_ff = try acc.poll();
    try std.testing.expectEqual(fw_drv_sensors.accel.MotionEvent.freefall_drop, p_ff.motion);

    _ = try mounted.control("accel.drop", "impact", &out_buf);
    clk.now_ms += 200;
    const p_imp = try acc.poll();
    try std.testing.expectEqual(fw_drv_sensors.accel.MotionEvent.drop_then_impact, p_imp.motion);

    // 3. Real fw_drv_sensors.hall_cover.HallCover over ra8p1 GPIO P412 (COVER_INT_N).
    var cover_pin = SensGpioAdapter{ .g = &brd.pins, .pin = pins.cover_int_n };
    var cover = try fw_drv_sensors.hall_cover.HallCover.init(cover_pin.interface(), clk.sensClock(), .{});
    try std.testing.expectEqual(fw_drv_sensors.hall_cover.CoverState.open, try cover.syncInitial());

    _ = try mounted.control("cover.set", "closed", &out_buf);
    try std.testing.expectEqual(fw_drv_sensors.hall_cover.CoverEvent.none, try cover.poll());
    clk.now_ms += 120;
    try std.testing.expectEqual(fw_drv_sensors.hall_cover.CoverEvent.closed_sleep, try cover.poll());
    try std.testing.expect(cover.isClosed());

    _ = try mounted.control("cover.set", "open", &out_buf);
    try std.testing.expectEqual(fw_drv_sensors.hall_cover.CoverEvent.none, try cover.poll());
    clk.now_ms += 120;
    try std.testing.expectEqual(fw_drv_sensors.hall_cover.CoverEvent.opened_wake, try cover.poll());
    try std.testing.expect(!cover.isClosed());
}

test "live cross-driver parity: real fw_drv_audio (self_test, Xu316Usb, Uac2BridgeController) talks over ra8p1 RIIC/GPIO" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out_buf: [128]u8 = undefined;
    var clk = StepClock{};
    var riic_bus = AudioRiicAdapter{ .brd = brd };

    // Enable audio rails so ES9039Q2M (0x48) & TLV320ADC5120 (0x4E) ACK alongside XU316 (0x42).
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);

    // 1. Real fw_drv_audio.self_test.runPost verifies DAC (0x48), ADC (0x4E), & XU316 (0x42) heartbeat!
    const post = fw_drv_audio.self_test.runPost(.{
        .i2c = riic_bus.interface(),
        .probe_xu316 = true,
    });
    try std.testing.expect(post.allPassed());
    try std.testing.expect(post.passed.dac_i2c);
    try std.testing.expect(post.passed.adc_i2c);
    try std.testing.expect(post.passed.xu316_heartbeat);
    try std.testing.expectEqual(@as(u8, 0x31), post.xu_magic);

    // 2. Real fw_drv_audio.xu316_usb.Xu316Usb + Uac2BridgeController over ra8p1 RIIC + GPIO.
    var pin_core = AudioGpioAdapter{ .g = &brd.pins, .pin = pins.xu_core_en };
    var pin_rst = AudioGpioAdapter{ .g = &brd.pins, .pin = pins.xu_reset_n };
    var pin_clk = AudioGpioAdapter{ .g = &brd.pins, .pin = pins.xu_clk_sel };
    var pin_hub = AudioGpioAdapter{ .g = &brd.pins, .pin = pins.usb_hub_reset_n };
    var pin_int = AudioGpioAdapter{ .g = &brd.pins, .pin = pins.xu_int_n };

    var xu = try fw_drv_audio.xu316_usb.Xu316Usb.init(
        riic_bus.interface(),
        clk.audioClock(),
        .{
            .core_en = pin_core.interface(),
            .reset_n = pin_rst.interface(),
            .clk_sel = pin_clk.interface(),
            .hub_reset_n = pin_hub.interface(),
            .int_n = pin_int.interface(),
        },
        .{},
    );
    var dac = try fw_drv_audio.es9039q2m.Es9039q2m.init(riic_bus.interface(), clk.audioClock(), .{});

    var ctl = fw_drv_audio.usb_uac2.Uac2BridgeController.init(&xu, .{});
    try ctl.acquireExclusiveMode(1);
    try std.testing.expect(ctl.isExclusiveLocked());

    // Host switches to 32-bit 192 kHz PCM + -10.0 dB unmuted.
    _ = try mounted.control("xu316.stream", "pcm_32,pcm_192k", &out_buf);
    _ = try mounted.control("xu316.volume", "20,0", &out_buf);
    try std.testing.expect(try xu.isInterruptAsserted());

    const step1 = try ctl.pollAndSync(1, &dac, 512, 1024, null, .se_3_5mm, .{});
    try std.testing.expect(step1.format_changed);
    try std.testing.expect(step1.volume_synced);
    try std.testing.expect(step1.status.clock_locked);
    try std.testing.expectEqual(fw_drv_audio.xu316_usb.Uac2Rate.pcm_192k, step1.status.rate);

    // Host switches to native DSD512 + muted.
    _ = try mounted.control("xu316.stream", "dsd_native,dsd512", &out_buf);
    _ = try mounted.control("xu316.volume", "0,1", &out_buf);
    const step2 = try ctl.pollAndSync(1, &dac, 512, 1024, null, .bal_4_4mm, .{});
    try std.testing.expect(step2.format_changed);
    try std.testing.expect(step2.mute_synced);
    try std.testing.expect(step2.status.clock_locked);
    try std.testing.expect(step2.status.host_muted);

    try ctl.releaseExclusiveMode(1);
    try std.testing.expect(!ctl.isExclusiveLocked());
}
