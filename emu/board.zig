//! Custom `ereader` board definition (`ra8.board.CustomPart`) for
//! `bsikar/ra8-ereader`.
//!
//! Layers the full Rev 1.1 hardware topology on top of the `ra8p1` base MCU:
//! - 1072x1448 16-gray Carta 1300 (`ED060KHE`) virtual EPD panel + dual
//!   cool/warm (`2x TPS61165`) frontlight driver model.
//! - Parade `TT21100` (`0x24`) multi-touch controller hook (`TP_INT_N`).
//! - Virtual IC suite: `TPS651851` (`0x68`), `ES9039Q2M` (`0x48`),
//!   `TLV320ADC5120` (`0x4E`), `BQ25798` (`0x6B` behind `TPS25751S` `0x20`
//!   `I2Cr`/`I2Cw` proxy), `MAX17261` (`0x36`), `TPS25751S` (`0x20`/`0x21`),
//!   `TMP1075` (`0x49`), `OPT4001` (`0x44`), `LIS2DTW12` (`0x18`), `XU316`
//!   (`0x42`), `DRV5032` Hall cover (`COVER_INT_N` `P412`), `FSC-BT1058`
//!   (`SCI5`), Omron `K404`/`K405` + Portable/Desktop amp relay safety monitor,
//!   `PCA9306` (`U328`) camera I2C isolator, `OV5640` (`0x3C`) + Rev 1.1
//!   `IMX708` (`0x1A`) / `DW9807` (`0x0C`) / `TPS61052` (`0x33`), `ESP32-C6`
//!   Wi-Fi bridge, `LTC2954` pushbutton controller, and virtual microSD
//!   (`VirtualSdCard`).
const std = @import("std");
const ra8 = @import("ra8");

pub const epd_panel = @import("epd_panel.zig");
pub const ics = @import("ics/root.zig");

const CustomPart = ra8.board.CustomPart;
const BoardRegistry = ra8.board.BoardRegistry;
const cp = ra8.board.custom_part;
const gpio = ra8.chip.periph.gpio;
const riic = ra8.chip.periph.riic;
const sci = ra8.chip.periph.sci;
const spi = ra8.chip.periph.spi;

pub const part_name = "ereader";
pub const part_aliases = [_][]const u8{ "ereader-rev1", "ra8-ereader" };

/// Authoritative RA8P1 BGA-289 pin mapping from `bsikar/ra8-hardware`
/// `specs/ra8p1_pinmux.json` (Rev 1.1). Port indices: P0..P9 = 0..9,
/// PA = 10, PB = 11, PC = 12, PD = 13.
pub const Pin = struct {
    port: u8,
    pin: u4,
};

pub const pins = struct {
    pub const epd_wakeup: Pin = .{ .port = 9, .pin = 5 }; // P905
    pub const epd_pwrup: Pin = .{ .port = 9, .pin = 6 }; // P906
    pub const epd_vcom_ctrl: Pin = .{ .port = 9, .pin = 7 }; // P907
    pub const epd_pwrgood: Pin = .{ .port = 5, .pin = 0 }; // P500
    pub const epd_int_n: Pin = .{ .port = 0, .pin = 1 }; // P001

    pub const tp_pwr_en: Pin = .{ .port = 5, .pin = 2 }; // P502
    pub const tp_xres_n: Pin = .{ .port = 7, .pin = 3 }; // P703
    pub const tp_int_n: Pin = .{ .port = 0, .pin = 0 }; // P000

    pub const audio_dig_en: Pin = .{ .port = 7, .pin = 12 }; // P712
    pub const audio_aux_en: Pin = .{ .port = 1, .pin = 7 }; // P107
    pub const audio_desk_en: Pin = .{ .port = 8, .pin = 9 }; // P809
    pub const audio_hp_rail_sel: Pin = .{ .port = 8, .pin = 12 }; // P812
    pub const audio_out_sel: Pin = .{ .port = 12, .pin = 15 }; // PC15
    pub const audio_mute_relay_n: Pin = .{ .port = 6, .pin = 0 }; // P600
    pub const audio_therm_alert_n: Pin = .{ .port = 1, .pin = 8 }; // P108
    pub const audio_fault_n: Pin = .{ .port = 0, .pin = 8 }; // P008
    pub const audio_adc_int_n: Pin = .{ .port = 9, .pin = 8 }; // P908
    pub const hp_jack_det_35_n: Pin = .{ .port = 0, .pin = 9 }; // P009
    pub const hp_jack_det_44_n: Pin = .{ .port = 0, .pin = 10 }; // P010
    pub const xu_core_en: Pin = .{ .port = 11, .pin = 0 }; // PB00
    pub const xu_reset_n: Pin = .{ .port = 7, .pin = 10 }; // P710
    pub const xu_clk_sel: Pin = .{ .port = 7, .pin = 11 }; // P711
    pub const xu_int_n: Pin = .{ .port = 0, .pin = 12 }; // P012
    pub const usb_hub_reset_n: Pin = .{ .port = 13, .pin = 7 }; // PD07
    pub const cover_int_n: Pin = .{ .port = 4, .pin = 12 }; // P412 (IRQ20-DS)
    pub const als_int_n: Pin = .{ .port = 0, .pin = 11 }; // P011 (IRQ16)

    pub const bt_pwr_en: Pin = .{ .port = 11, .pin = 7 }; // PB07
    pub const bt_reset_n: Pin = .{ .port = 11, .pin = 4 }; // PB04
    pub const bt_sys_ctrl: Pin = .{ .port = 11, .pin = 1 }; // PB01

    pub const pd_pwr_good: Pin = .{ .port = 4, .pin = 11 }; // P411
    pub const pd_b_pwr_good: Pin = .{ .port = 12, .pin = 5 }; // PC05
    pub const pd_int_n: Pin = .{ .port = 0, .pin = 2 }; // P002
    pub const wet_port_fault_n: Pin = .{ .port = 0, .pin = 6 }; // P006
    pub const wet_port_b_fault_n: Pin = .{ .port = 12, .pin = 12 }; // PC12
    pub const gauge_alert_n: Pin = .{ .port = 0, .pin = 5 }; // P005
    pub const chg_int_n: Pin = .{ .port = 0, .pin = 4 }; // P004
    pub const chg_stat: Pin = .{ .port = 4, .pin = 13 }; // P413

    pub const cam_pwr_en: Pin = .{ .port = 4, .pin = 15 }; // P415
    pub const power_kill_n: Pin = .{ .port = 2, .pin = 7 }; // P207
    pub const power_button_n: Pin = .{ .port = 3, .pin = 3 }; // P303
    pub const sd_pwr_en: Pin = .{ .port = 1, .pin = 6 }; // P106
    pub const sd_io_req: Pin = .{ .port = 4, .pin = 14 }; // P414
    pub const sd_cd_n: Pin = .{ .port = 4, .pin = 6 }; // P406
    pub const sd_ready: Pin = .{ .port = 4, .pin = 7 }; // P407
    pub const wifi_pwr_en: Pin = .{ .port = 7, .pin = 7 }; // P707
    pub const radio_reset_req_n: Pin = .{ .port = 7, .pin = 6 }; // P706
};

const Bridge = ics.i2c_bus.StreamBridge;

pub const EpdSpiBridge = @import("epd_spi_bridge.zig").EpdSpiBridge;

fn epdSpiExchangeThunk(ctx: *anyopaque, byte: u8) u8 {
    const owner: *EreaderState = @ptrCast(@alignCast(ctx));
    const hv_ok = owner.pmic.pwrgoodPin() and owner.pmic.isVcomActive();
    return owner.epd_spi.onByte(&owner.epd, hv_ok, byte);
}

pub const EreaderState = struct {
    epd: epd_panel.EpdPanel,
    fl_drv: ics.tps61165.Tps61165Dual = .{},
    touch: ics.tt21100.Tt21100 = .{},
    pmic: ics.tps651851.Tps651851 = .{},
    dac: ics.es9039q2m.Es9039q2m = .{},
    adc: ics.tlv320adc5120.Tlv320adc5120 = .{},
    charger: ics.bq25798.Bq25798 = .{},
    gauge: ics.max17261.Max17261 = .{},
    pd_a: ics.tps25751s.Tps25751s = .{ .i2c_addr = ics.tps25751s.port_a_address },
    pd_b: ics.tps25751s.Tps25751s = .{ .i2c_addr = ics.tps25751s.port_b_address },
    therm: ics.tmp1075.Tmp1075 = .{},
    als: ics.opt4001.Opt4001 = .{},
    accel: ics.lis2dtw12.Lis2dtw12 = .{},
    xu316: ics.xu316.Xu316 = .{},
    cover_closed: bool = false,
    bt: ics.fsc_bt1058.FscBt1058 = .{},
    amp: ics.amp_relay.AmpRelayMonitor = .{},
    cam_iso: ics.pca9306.Pca9306 = .{ .name = "U328_CAM" },
    ov5640: ics.camera.Ov5640 = .{},
    imx708: ics.camera.Imx708 = .{},
    dw9807: ics.camera.Dw9807 = .{},
    flash: ics.camera.Tps61052 = .{},
    wifi: ics.esp32_c6.Esp32C6 = .{},
    pwr_ctl: ics.ltc2954.Ltc2954 = .{},
    sd: ics.sdcard.VirtualSdCard = ics.sdcard.VirtualSdCard.initWithFixtures(),

    periph_5v_en: bool = true,
    in_gpio_sync: bool = false,
    now_ns: u64 = 0,
    gpio_ref: ?*gpio.Gpio = null,
    epd_spi: EpdSpiBridge = .{},

    // Stable RIIC stream bridges for every MCU-visible I2C target (15 <= 16 max).
    br_pmic: Bridge(ics.tps651851.Tps651851) = .{},
    br_dac: Bridge(ics.es9039q2m.Es9039q2m) = .{},
    br_adc: Bridge(ics.tlv320adc5120.Tlv320adc5120) = .{},
    br_gauge: Bridge(ics.max17261.Max17261) = .{},
    br_pd_a: Bridge(ics.tps25751s.Tps25751s) = .{},
    br_pd_b: Bridge(ics.tps25751s.Tps25751s) = .{},
    br_therm: Bridge(ics.tmp1075.Tmp1075) = .{},
    br_als: Bridge(ics.opt4001.Opt4001) = .{},
    br_accel: Bridge(ics.lis2dtw12.Lis2dtw12) = .{},
    br_xu316: Bridge(ics.xu316.Xu316) = .{},
    br_touch: Bridge(ics.tt21100.Tt21100) = .{},
    br_ov5640: Bridge(ics.camera.Ov5640) = .{},
    br_imx708: Bridge(ics.camera.Imx708) = .{},
    br_dw9807: Bridge(ics.camera.Dw9807) = .{},
    br_flash: Bridge(ics.camera.Tps61052) = .{},

    pub fn fromBoard(brd: *ra8.board.board.Board) ?*EreaderState {
        const mounted = brd.custom_part orelse return null;
        const inst = mounted.instance orelse return null;
        return @ptrCast(@alignCast(inst));
    }

    fn makeRiicDevice(comptime DevT: type, addr: u7, bridge: *Bridge(DevT), dev: *DevT) riic.bus.Device {
        bridge.bind(dev);
        return .{
            .address = addr,
            .context = bridge,
            .writeFn = Bridge(DevT).onWriteByte,
            .readFn = Bridge(DevT).onRead,
            .stopFn = Bridge(DevT).onStop,
            .ackFn = Bridge(DevT).onAck,
        };
    }

    pub fn syncInputsToGpio(self: *EreaderState, g: *gpio.Gpio) void {
        const was_syncing = self.in_gpio_sync;
        self.in_gpio_sync = true;
        defer self.in_gpio_sync = was_syncing;
        g.setInput(pins.epd_pwrgood.port, pins.epd_pwrgood.pin, self.pmic.pwrgoodPin());
        g.setInput(pins.epd_int_n.port, pins.epd_int_n.pin, self.pmic.intNPin());
        g.setInput(pins.tp_int_n.port, pins.tp_int_n.pin, self.touch.intNPin());
        g.setInput(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin, self.therm.alertNPin());
        g.setInput(pins.audio_fault_n.port, pins.audio_fault_n.pin, self.amp.pins.audio_fault_n);
        g.setInput(pins.audio_adc_int_n.port, pins.audio_adc_int_n.pin, self.adc.intNPin());
        g.setInput(pins.hp_jack_det_35_n.port, pins.hp_jack_det_35_n.pin, self.amp.pins.hp_jack_det_35_n);
        g.setInput(pins.hp_jack_det_44_n.port, pins.hp_jack_det_44_n.pin, self.amp.pins.hp_jack_det_44_n);
        g.setInput(pins.pd_pwr_good.port, pins.pd_pwr_good.pin, self.pd_a.pdPwrGoodPin());
        g.setInput(pins.pd_b_pwr_good.port, pins.pd_b_pwr_good.pin, self.pd_b.pdPwrGoodPin());
        g.setInput(pins.pd_int_n.port, pins.pd_int_n.pin, self.pd_a.intNPin());
        g.setInput(pins.wet_port_fault_n.port, pins.wet_port_fault_n.pin, self.pd_a.wetPortFaultNPin());
        g.setInput(pins.wet_port_b_fault_n.port, pins.wet_port_b_fault_n.pin, self.pd_b.wetPortFaultNPin());
        g.setInput(pins.gauge_alert_n.port, pins.gauge_alert_n.pin, self.gauge.alertNPin());
        g.setInput(pins.chg_int_n.port, pins.chg_int_n.pin, self.charger.intNPin());
        g.setInput(pins.chg_stat.port, pins.chg_stat.pin, self.charger.chgStatPin());
        g.setInput(pins.power_button_n.port, pins.power_button_n.pin, self.pwr_ctl.int_n_pin);
        g.setInput(pins.sd_cd_n.port, pins.sd_cd_n.pin, self.sd.cdNPin());
        g.setInput(pins.sd_ready.port, pins.sd_ready.pin, self.sd.readyPin());
        g.setInput(pins.cover_int_n.port, pins.cover_int_n.pin, !self.cover_closed);
        g.setInput(pins.als_int_n.port, pins.als_int_n.pin, self.als.intNPin());
        g.setInput(pins.xu_int_n.port, pins.xu_int_n.pin, self.xu316.intNPin());
    }

    fn readPin(g: *const gpio.Gpio, p: Pin) bool {
        return g.pinLevel(p.port, p.pin);
    }

    fn isPinOutput(g: *const gpio.Gpio, p: Pin) bool {
        const bit: u32 = @as(u32, 1) << p.pin;
        return (g.readReg(gpio.regAddress(p.port, gpio.pcntr1), 4) & bit) != 0;
    }

    fn syncFromGpio(self: *EreaderState, g: *gpio.Gpio) void {
        self.pwr_ctl.setKillPin(readPin(g, pins.power_kill_n));
        self.pmic.setPins(
            self.periph_5v_en,
            readPin(g, pins.epd_wakeup),
            readPin(g, pins.epd_pwrup),
            readPin(g, pins.epd_vcom_ctrl),
        );
        self.touch.setPowerPins(readPin(g, pins.tp_pwr_en), readPin(g, pins.tp_xres_n));

        const cam_en = readPin(g, pins.cam_pwr_en);
        self.cam_iso.setGate(cam_en, cam_en and self.periph_5v_en, self.now_ns);
        self.ov5640.setPower(cam_en);
        self.imx708.setPower(cam_en);
        self.dw9807.setPower(cam_en);

        self.sd.setControlPins(readPin(g, pins.sd_pwr_en), readPin(g, pins.sd_io_req));
        self.wifi.setPowerPins(readPin(g, pins.wifi_pwr_en), readPin(g, pins.radio_reset_req_n));

        const dig_en = readPin(g, pins.audio_dig_en);
        const aux_en = readPin(g, pins.audio_aux_en);
        self.dac.setPowerRails(dig_en, aux_en);
        self.dac.setMclkFamily(if (readPin(g, pins.xu_clk_sel)) .family_48k else .family_44k1);
        self.adc.setPower(dig_en);
        if (isPinOutput(g, pins.xu_core_en)) {
            self.xu316.setPowerPins(
                readPin(g, pins.xu_core_en),
                readPin(g, pins.xu_reset_n),
                readPin(g, pins.xu_clk_sel),
                readPin(g, pins.usb_hub_reset_n),
            );
        }

        self.bt.setControlPins(
            readPin(g, pins.bt_pwr_en),
            readPin(g, pins.bt_reset_n),
            readPin(g, pins.bt_sys_ctrl),
            self.now_ns,
        );

        var next_amp = self.amp.pins;
        next_amp.main_pwr_en = self.pwr_ctl.mainPwrEn();
        next_amp.audio_aux_en = aux_en;
        next_amp.audio_desk_en = readPin(g, pins.audio_desk_en);
        next_amp.audio_hp_rail_sel = if (readPin(g, pins.audio_hp_rail_sel)) .high_z_12v else .low_z_8v5;
        next_amp.audio_out_sel = if (readPin(g, pins.audio_out_sel)) .bal_4_4mm else .se_3_5mm;
        next_amp.audio_mute_relay_n = readPin(g, pins.audio_mute_relay_n);
        next_amp.audio_therm_alert_n = self.therm.alertNPin();
        next_amp.battery_overcurrent = !self.pd_a.pdPwrGoodPin() and self.gauge.exceedsJ201DischargeLimit();
        self.amp.applyPins(next_amp, self.now_ns);

        self.syncInputsToGpio(g);
    }

    fn onGpioChanged(ctx: *anyopaque, g: *gpio.Gpio, _: u8) void {
        const self: *EreaderState = @ptrCast(@alignCast(ctx));
        if (self.in_gpio_sync) return;
        self.in_gpio_sync = true;
        defer self.in_gpio_sync = false;
        self.syncFromGpio(g);
    }

    fn mount(_: ?*anyopaque, allocator: std.mem.Allocator, host: *cp.MountHost) anyerror!*anyopaque {
        const self = try allocator.create(EreaderState);
        errdefer allocator.destroy(self);

        const panel = try epd_panel.EpdPanel.init(allocator);
        errdefer {
            var p = panel;
            p.deinit(allocator);
        }

        self.* = .{
            .epd = panel,
            .gpio_ref = host.pins,
        };
        self.pd_a.attachLocalCharger(&self.charger);
        self.ov5640.attachIsolator(&self.cam_iso);
        self.imx708.attachIsolator(&self.cam_iso);
        self.dw9807.attachIsolator(&self.cam_iso);

        // Camera starts isolated (CAM_PWR_EN=0) matching Rev 1.1 hardware reset.
        self.cam_iso.setGate(false, false, 0);
        self.ov5640.setPower(false);
        self.imx708.setPower(false);
        self.dw9807.setPower(false);

        try host.attachI2c(.riic, makeRiicDevice(ics.tps651851.Tps651851, ics.tps651851.address, &self.br_pmic, &self.pmic));
        try host.attachI2c(.riic, makeRiicDevice(ics.es9039q2m.Es9039q2m, ics.es9039q2m.address, &self.br_dac, &self.dac));
        try host.attachI2c(.riic, makeRiicDevice(ics.tlv320adc5120.Tlv320adc5120, ics.tlv320adc5120.address, &self.br_adc, &self.adc));
        try host.attachI2c(.riic, makeRiicDevice(ics.max17261.Max17261, ics.max17261.address, &self.br_gauge, &self.gauge));
        try host.attachI2c(.riic, makeRiicDevice(ics.tps25751s.Tps25751s, ics.tps25751s.port_a_address, &self.br_pd_a, &self.pd_a));
        try host.attachI2c(.riic, makeRiicDevice(ics.tps25751s.Tps25751s, ics.tps25751s.port_b_address, &self.br_pd_b, &self.pd_b));
        try host.attachI2c(.riic, makeRiicDevice(ics.tmp1075.Tmp1075, ics.tmp1075.address, &self.br_therm, &self.therm));
        try host.attachI2c(.riic, makeRiicDevice(ics.opt4001.Opt4001, ics.opt4001.address, &self.br_als, &self.als));
        try host.attachI2c(.riic, makeRiicDevice(ics.lis2dtw12.Lis2dtw12, ics.lis2dtw12.address, &self.br_accel, &self.accel));
        try host.attachI2c(.riic, makeRiicDevice(ics.xu316.Xu316, ics.xu316.address, &self.br_xu316, &self.xu316));
        try host.attachI2c(.riic, makeRiicDevice(ics.tt21100.Tt21100, ics.tt21100.address, &self.br_touch, &self.touch));
        try host.attachI2c(.riic, makeRiicDevice(ics.camera.Ov5640, ics.camera.ov5640_address, &self.br_ov5640, &self.ov5640));
        try host.attachI2c(.riic, makeRiicDevice(ics.camera.Imx708, ics.camera.imx708_address, &self.br_imx708, &self.imx708));
        try host.attachI2c(.riic, makeRiicDevice(ics.camera.Dw9807, ics.camera.dw9807_address, &self.br_dw9807, &self.dw9807));
        try host.attachI2c(.riic, makeRiicDevice(ics.camera.Tps61052, ics.camera.tps61052_address, &self.br_flash, &self.flash));

        const bt_dev: sci.device.Device = .{
            .context = &self.bt,
            .feedFn = ics.fsc_bt1058.FscBt1058.sciFeedThunk,
            .spi_only = false,
        };
        try host.attachUart(ics.fsc_bt1058.sci_channel, bt_dev);
        try host.attachSpi(1, .{
            .context = self,
            .exchangeFn = epdSpiExchangeThunk,
        });

        host.observeGpio(self, onGpioChanged);
        self.syncInputsToGpio(host.pins);
        return self;
    }

    fn unmount(instance: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        self.epd.deinit(allocator);
        allocator.destroy(self);
    }

    fn tick(instance: *anyopaque, host: *cp.TickHost) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        self.now_ns = host.now_ns;
        self.gpio_ref = host.pins;
        self.pwr_ctl.tick(host.now_ns);
        self.syncInputsToGpio(host.pins);
    }

    fn displaySnapshot(instance: *anyopaque) cp.DisplaySnapshot {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        return .{
            .width = epd_panel.width,
            .height = epd_panel.height,
            .gray_levels = epd_panel.gray_levels,
            .refreshes = self.epd.refresh_count,
            .dirty = .{
                .x = self.epd.last_dirty.x,
                .y = self.epd.last_dirty.y,
                .width = self.epd.last_dirty.w,
                .height = self.epd.last_dirty.h,
            },
            .frontlight = .{
                .cool_level = self.epd.frontlight.cool_permille,
                .warm_level = self.epd.frontlight.warm_permille,
                .max_level = 1000,
                .enabled = self.epd.frontlight.enabled(),
            },
        };
    }

    fn copyFrame(instance: *anyopaque, dst: []u8) usize {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        return self.epd.copyVisibleFrame(dst);
    }

    fn injectTouch(instance: *anyopaque, point: cp.TouchPoint) bool {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        if (point.x >= epd_panel.width or point.y >= epd_panel.height) return false;
        const active = switch (point.action) {
            .down, .move => true,
            .up, .cancel => false,
        };
        const ok = self.touch.injectTouch(point.id, point.x, point.y, point.pressure, active);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return ok;
    }

    fn audioSnapshot(instance: *anyopaque) cp.AudioSnapshot {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        const dac_t = self.dac.telemetry();
        const mode = self.amp.effectiveAmpMode();
        return .{
            .sample_rate_hz = dac_t.sample_rate_hz,
            .bit_depth = dac_t.bit_depth,
            .volume_half_db = dac_t.volume_ch1_half_db,
            .muted = dac_t.all_muted or !self.amp.pins.audio_mute_relay_n,
            .route = self.amp.pins.audio_out_sel.label(),
            .amp_mode = mode.label(),
            .filter = dac_t.filter.label(),
            .relays_safe = self.amp.isSafe(),
        };
    }

    fn collectTelemetry(instance: *anyopaque, sink: *cp.TelemetrySink) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        const pmic_t = self.pmic.telemetry();
        const dac_t = self.dac.telemetry();
        const pd_t = self.pd_a.telemetry();
        const chg_t = self.charger.telemetry();
        const fg_t = self.gauge.telemetry();
        const th_t = self.therm.telemetry();
        const bt_t = self.bt.telemetry();
        const fl_t = self.fl_drv.telemetry();
        const wifi_t = self.wifi.telemetry();
        const pwr_t = self.pwr_ctl.telemetry();
        const sd_t = self.sd.telemetry();
        const als_t = self.als.telemetry();
        const acc_t = self.accel.telemetry();
        const xu_t = self.xu316.telemetry();
        const amp_mode = self.amp.effectiveAmpMode();

        sink.emit(.{ .subsystem = "epd", .key = "refreshes", .value = .{ .uint = self.epd.refresh_count } });
        sink.emit(.{ .subsystem = "epd", .key = "vpos_mv", .value = .{ .milli = pmic_t.vpos_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "epd", .key = "vcom_mv", .value = .{ .milli = pmic_t.vcom_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "epd", .key = "pwrgood", .value = .{ .boolean = pmic_t.pwrgood } });
        sink.emit(.{ .subsystem = "frontlight", .key = "cool_permille", .value = .{ .uint = fl_t.cool_permille } });
        sink.emit(.{ .subsystem = "frontlight", .key = "warm_permille", .value = .{ .uint = fl_t.warm_permille } });
        sink.emit(.{ .subsystem = "frontlight", .key = "power_mw", .value = .{ .uint = fl_t.total_power_mw }, .unit = "mW" });
        sink.emit(.{ .subsystem = "frontlight", .key = "cct_k", .value = .{ .uint = fl_t.cct_kelvin }, .unit = "K" });
        sink.emit(.{ .subsystem = "touch", .key = "active_contacts", .value = .{ .uint = self.touch.activeCount() } });

        sink.emit(.{ .subsystem = "dac", .key = "sample_rate_hz", .value = .{ .uint = dac_t.sample_rate_hz }, .unit = "Hz" });
        sink.emit(.{ .subsystem = "dac", .key = "volume_ch1_half_db", .value = .{ .int = dac_t.volume_ch1_half_db }, .unit = "0.5dB" });
        sink.emit(.{ .subsystem = "dac", .key = "muted", .value = .{ .boolean = dac_t.all_muted } });
        sink.emit(.{ .subsystem = "dac", .key = "filter", .value = .{ .text = dac_t.filter.label() } });

        sink.emit(.{ .subsystem = "amp", .key = "mode", .value = .{ .text = amp_mode.label() } });
        sink.emit(.{ .subsystem = "amp", .key = "route", .value = .{ .text = self.amp.pins.audio_out_sel.label() } });
        sink.emit(.{ .subsystem = "amp", .key = "rail_mv", .value = .{ .milli = amp_mode.railMilliVolts() }, .unit = "mV" });
        sink.emit(.{ .subsystem = "amp", .key = "relays_safe", .value = .{ .boolean = self.amp.isSafe() } });

        sink.emit(.{ .subsystem = "pd", .key = "mode", .value = .{ .text = pd_t.power_mode.label() } });
        sink.emit(.{ .subsystem = "pd", .key = "contract_mv", .value = .{ .milli = pd_t.voltage_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "pd", .key = "contract_ma", .value = .{ .milli = pd_t.current_ma }, .unit = "mA" });
        sink.emit(.{ .subsystem = "pd", .key = "pd_pwr_good", .value = .{ .boolean = pd_t.pd_pwr_good } });
        sink.emit(.{ .subsystem = "pd", .key = "proxy_ops", .value = .{ .uint = pd_t.proxy_ops } });

        sink.emit(.{ .subsystem = "charger", .key = "phase", .value = .{ .text = chg_t.phase.label() } });
        sink.emit(.{ .subsystem = "charger", .key = "vbus_mv", .value = .{ .milli = chg_t.vbus_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "charger", .key = "ibat_ma", .value = .{ .milli = chg_t.ibat_ma }, .unit = "mA" });

        sink.emit(.{ .subsystem = "battery", .key = "soc_pct", .value = .{ .uint = fg_t.soc_pct }, .unit = "%" });
        sink.emit(.{ .subsystem = "battery", .key = "pack_mv", .value = .{ .milli = fg_t.pack_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "battery", .key = "current_ma", .value = .{ .milli = fg_t.current_ma }, .unit = "mA" });

        sink.emit(.{ .subsystem = "thermal", .key = "audio_temp_mc", .value = .{ .milli = th_t.temp_mc }, .unit = "mC" });
        sink.emit(.{ .subsystem = "thermal", .key = "alert_active", .value = .{ .boolean = th_t.alert_active } });

        sink.emit(.{ .subsystem = "bt", .key = "ready", .value = .{ .boolean = bt_t.ready } });
        sink.emit(.{ .subsystem = "camera", .key = "u328_pass", .value = .{ .boolean = self.cam_iso.isPassThrough() } });
        sink.emit(.{ .subsystem = "camera", .key = "dw9807_pos", .value = .{ .uint = self.dw9807.vcm_position } });
        sink.emit(.{ .subsystem = "camera", .key = "af_sharpness", .value = .{ .uint = self.imx708.afSharpnessScore(self.dw9807.vcm_position) } });

        sink.emit(.{ .subsystem = "wifi", .key = "state", .value = .{ .text = wifi_t.state.label() } });
        sink.emit(.{ .subsystem = "wifi", .key = "rssi_dbm", .value = .{ .int = wifi_t.rssi_dbm }, .unit = "dBm" });
        sink.emit(.{ .subsystem = "wifi", .key = "tls_active", .value = .{ .boolean = wifi_t.tls_active } });

        sink.emit(.{ .subsystem = "power_ctl", .key = "state", .value = .{ .text = pwr_t.state.label() } });
        sink.emit(.{ .subsystem = "power_ctl", .key = "main_pwr_en", .value = .{ .boolean = pwr_t.main_pwr_en } });

        sink.emit(.{ .subsystem = "sdcard", .key = "present", .value = .{ .boolean = sd_t.card_present } });
        sink.emit(.{ .subsystem = "sdcard", .key = "ready", .value = .{ .boolean = sd_t.sd_ready } });
        sink.emit(.{ .subsystem = "sdcard", .key = "fixtures", .value = .{ .uint = sd_t.fixture_count } });

        sink.emit(.{ .subsystem = "als", .key = "lux", .value = .{ .uint = als_t.lux }, .unit = "lux" });
        sink.emit(.{ .subsystem = "accel", .key = "orientation", .value = .{ .text = acc_t.orientation.label() } });
        sink.emit(.{ .subsystem = "accel", .key = "z_mg", .value = .{ .int = acc_t.z_mg }, .unit = "mg" });
        sink.emit(.{ .subsystem = "cover", .key = "closed", .value = .{ .boolean = self.cover_closed } });
        sink.emit(.{ .subsystem = "xu316", .key = "ready", .value = .{ .boolean = xu_t.ready } });
        sink.emit(.{ .subsystem = "xu316", .key = "sample_rate_hz", .value = .{ .uint = xu_t.sample_rate_hz }, .unit = "Hz" });
        sink.emit(.{ .subsystem = "xu316", .key = "host_muted", .value = .{ .boolean = xu_t.host_muted } });
        sink.emit(.{ .subsystem = "xu316", .key = "host_vol_half_db", .value = .{ .uint = xu_t.host_vol_half_db }, .unit = "0.5dB" });
    }

    fn collectFaults(instance: *anyopaque, sink: *cp.FaultSink) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        for (self.amp.faultSlice()) |f| {
            sink.report(.{
                .code = f.kind.code(),
                .subsystem = "audio_relays",
                .severity = .critical,
                .message = f.kind.message(),
                .timestamp_ns = f.timestamp_ns,
                .latched = true,
            });
        }
        if (self.epd.hv_not_ready_faults > 0) {
            sink.report(.{
                .code = "EPD_HV_NOT_READY",
                .subsystem = "epd",
                .severity = .warning,
                .message = "EPD refresh attempted while TPS651851 HV rails or VCOM were inactive",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.pmic.seq_fault_count > 0) {
            sink.report(.{
                .code = "PMIC_SEQ_FAULT",
                .subsystem = "epd",
                .severity = .critical,
                .message = "TPS651851 WAKEUP/PWRUP asserted out of sequence or with PERIPH_5V_EN low",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.fl_drv.power_cap_fault) {
            sink.report(.{
                .code = "FL_POWER_CAP_EXCEEDED",
                .subsystem = "frontlight",
                .severity = .warning,
                .message = "TPS61165 dual frontlight exceeded combined 650 mW power cap",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.fl_drv.flicker_freq_fault) {
            sink.report(.{
                .code = "FL_PWM_FLICKER_FREQ",
                .subsystem = "frontlight",
                .severity = .warning,
                .message = "TPS61165 frontlight PWM frequency outside 5..100 kHz safe window",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.cam_iso.hasViolation()) {
            sink.report(.{
                .code = "CAM_I2C_ISOLATION_VIOLATION",
                .subsystem = "camera",
                .severity = .critical,
                .message = "Camera I2C target accessed while U328 PCA9306 isolator / CAM_PWR_EN was off",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.bt.seq_violation_count > 0) {
            sink.report(.{
                .code = "BT_SYS_CTRL_SEQ_FAULT",
                .subsystem = "bt",
                .severity = .warning,
                .message = "FSC-BT1058 SYS_CTRL asserted before 100ms post-power stabilization",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.pd_a.wet_port_fault or self.pd_b.wet_port_fault) {
            sink.report(.{
                .code = "USB_WET_PORT_FAULT",
                .subsystem = "pd",
                .severity = .critical,
                .message = "TPS25751S SBU liquid detection triggered wet-port lockout",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.pmic.fault_nack) {
            sink.report(.{
                .code = "PMIC_I2C_NACK",
                .subsystem = "epd",
                .severity = .critical,
                .message = "TPS651851 I2C NACK fault injected (HV rails locked out)",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.therm.fault_stuck_low) {
            sink.report(.{
                .code = "TMP1075_STUCK_LOW",
                .subsystem = "thermal",
                .severity = .critical,
                .message = "TMP1075 audio thermal bus stuck low (AUDIO_THERM_ALERT_N asserted)",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.charger.isBrownout()) {
            sink.report(.{
                .code = "CHARGER_BROWNOUT_WARNING",
                .subsystem = "charger",
                .severity = .warning,
                .message = "BQ25798 2S pack dropped below 6.5V brownout threshold without VBUS",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.therm.alert_active or self.therm.fault_stuck_low) {
            sink.report(.{
                .code = "AUDIO_THERM_ALERT",
                .subsystem = "thermal",
                .severity = .warning,
                .message = "TMP1075 audio hot-zone exceeded HLIM threshold (desktop amp locked out)",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.pwr_ctl.isEmergencyLatched()) {
            sink.report(.{
                .code = "LTC2954_KILL_LATCHED",
                .subsystem = "power_ctl",
                .severity = .critical,
                .message = "LTC2954 emergency KILL# shutdown latched (requires power cycle)",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.sd.unsafe_hot_eject_latched) {
            sink.report(.{
                .code = "SD_UNSAFE_HOT_EJECT",
                .subsystem = "sdcard",
                .severity = .critical,
                .message = "microSD card ejected while SD_PWR_EN or SD_IO_REQ was active",
                .timestamp_ns = self.now_ns,
            });
        }
        if (self.wifi.last_fault != .none) {
            sink.report(.{
                .code = self.wifi.last_fault.code(),
                .subsystem = "wifi",
                .severity = .warning,
                .message = "ESP32-C6 Wi-Fi fault injected or unexpected disconnect occurred",
                .timestamp_ns = self.now_ns,
            });
        }
        if ((self.xu316.status & ics.xu316.reg.status_fault_bit) != 0) {
            sink.report(.{
                .code = "XU316_BRIDGE_FAULT",
                .subsystem = "xu316",
                .severity = .warning,
                .message = "XU316 UAC2 bridge fault flag asserted",
                .timestamp_ns = self.now_ns,
            });
        }
    }

    fn parseBoolArg(arg: []const u8) error{InvalidArg}!bool {
        if (std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true")) return true;
        if (std.mem.eql(u8, arg, "0") or std.mem.eql(u8, arg, "false")) return false;
        return error.InvalidArg;
    }

    fn refreshAmpPowerInterlock(self: *EreaderState) void {
        var next_amp = self.amp.pins;
        next_amp.battery_overcurrent = !self.pd_a.pdPwrGoodPin() and self.gauge.exceedsJ201DischargeLimit();
        self.amp.applyPins(next_amp, self.now_ns);
    }

    fn control(instance: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        if (std.mem.eql(u8, cmd, "pd.contract")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const mv = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const ma = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            if (it.next() != null) return error.InvalidArg;
            if (mv == 0 or ma == 0) self.pd_a.disconnect() else self.pd_a.setPdContract(mv, ma);
            self.refreshAmpPowerInterlock();
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{s}:{d}mV/{d}mA", .{
                self.pd_a.powerMode().label(),
                self.pd_a.contract_mv,
                self.pd_a.contract_ma,
            });
        }
        if (std.mem.eql(u8, cmd, "pd.wet")) {
            const wet = try parseBoolArg(arg);
            self.pd_a.setWetPortFault(wet);
            self.refreshAmpPowerInterlock();
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "wet={}", .{wet});
        }
        if (std.mem.eql(u8, cmd, "thermal.temp_mc")) {
            const mc = try std.fmt.parseInt(i32, arg, 10);
            self.therm.setTempMilliC(mc);
            var next_amp = self.amp.pins;
            next_amp.audio_therm_alert_n = self.therm.alertNPin();
            self.amp.applyPins(next_amp, self.now_ns);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{d}mC,alert={}", .{ self.therm.temp_mc, self.therm.telemetry().alert_active });
        }
        if (std.mem.eql(u8, cmd, "thermal.stuck_low")) {
            const stuck = try parseBoolArg(arg);
            self.therm.setStuckLowFault(stuck);
            var next_amp = self.amp.pins;
            next_amp.audio_therm_alert_n = self.therm.alertNPin();
            self.amp.applyPins(next_amp, self.now_ns);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "stuck_low={},alert={}", .{ stuck, self.therm.telemetry().alert_active });
        }
        if (std.mem.eql(u8, cmd, "pmic.nack")) {
            const nack = try parseBoolArg(arg);
            self.pmic.setNackFault(nack);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "nack={},pwrgood={}", .{ nack, self.pmic.pwrgoodPin() });
        }
        if (std.mem.eql(u8, cmd, "als.crc_fault")) {
            const bad = try parseBoolArg(arg);
            self.als.injectCrcFault(bad);
            return std.fmt.bufPrint(out_buf, "crc_fault={}", .{bad});
        }
        if (std.mem.eql(u8, cmd, "battery.set")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const soc = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
            const mv = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const ma = try std.fmt.parseInt(i16, it.next() orelse return error.InvalidArg, 10);
            if (it.next() != null) return error.InvalidArg;
            self.gauge.setBattery(soc, mv, ma, self.gauge.temp_mc);
            self.charger.setBatteryState(mv, @intCast(@divTrunc(self.gauge.temp_mc, 1000)));
            self.refreshAmpPowerInterlock();
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{d}%,{d}mV,{d}mA", .{ self.gauge.soc_pct, self.gauge.pack_mv, self.gauge.current_ma });
        }
        if (std.mem.eql(u8, cmd, "frontlight.set")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const cool = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const warm = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const freq = if (it.next()) |fs| try std.fmt.parseInt(u32, fs, 10) else self.fl_drv.pwm_freq_hz;
            if (it.next() != null) return error.InvalidArg;
            self.epd.frontlight.set(cool, warm);
            self.fl_drv.setPwm(cool, warm, freq);
            return std.fmt.bufPrint(out_buf, "cool={d},warm={d},mw={d},cct={d}K", .{
                self.fl_drv.cool_permille,
                self.fl_drv.warm_permille,
                self.fl_drv.totalPowerMw(),
                self.fl_drv.cctKelvin(),
            });
        }
        if (std.mem.eql(u8, cmd, "epd.fill")) {
            const gray = try std.fmt.parseInt(u4, arg, 10);
            self.epd.clear(gray);
            return std.fmt.bufPrint(out_buf, "staged={d}", .{gray});
        }
        if (std.mem.eql(u8, cmd, "epd.refresh")) {
            const mode = std.meta.stringToEnum(epd_panel.RefreshMode, arg) orelse return error.InvalidArg;
            const hv_ready = self.pmic.pwrgoodPin() and self.pmic.isVcomActive();
            const ok = self.epd.commitRefresh(mode, hv_ready);
            return std.fmt.bufPrint(out_buf, "ok={},refreshes={d}", .{ ok, self.epd.refresh_count });
        }
        if (std.mem.eql(u8, cmd, "amp.moisture")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const m35 = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const m44 = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            if (it.next() != null) return error.InvalidArg;
            var next_amp = self.amp.pins;
            next_amp.jack35_moist_mv = m35;
            next_amp.jack44_moist_mv = m44;
            self.amp.applyPins(next_amp, self.now_ns);
            return std.fmt.bufPrint(out_buf, "j35={d}mV,j44={d}mV", .{ m35, m44 });
        }
        if (std.mem.eql(u8, cmd, "cam.af_target")) {
            const code = try std.fmt.parseInt(u10, arg, 10);
            self.imx708.setAfTargetCode(code);
            return std.fmt.bufPrint(out_buf, "af_target={d}", .{code});
        }
        if (std.mem.eql(u8, cmd, "power.button_ms")) {
            const dur_ms = try std.fmt.parseInt(u32, arg, 10);
            const kind = self.pwr_ctl.injectPress(dur_ms);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{s}:{s}", .{ @tagName(kind), self.pwr_ctl.state.label() });
        }
        if (std.mem.eql(u8, cmd, "power.cycle")) {
            self.pwr_ctl.powerCycle(self.now_ns);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{s}", .{self.pwr_ctl.state.label()});
        }
        if (std.mem.eql(u8, cmd, "sd.present")) {
            const present = try parseBoolArg(arg);
            self.sd.setCardPresent(present);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "present={},unsafe={d}", .{ present, self.sd.unsafe_hot_eject_count });
        }
        if (std.mem.eql(u8, cmd, "wifi.fault")) {
            if (std.mem.eql(u8, arg, "timeout")) {
                self.wifi.setFaultKnobs(true, false);
            } else if (std.mem.eql(u8, arg, "drop")) {
                self.wifi.triggerUnexpectedDisconnect();
            } else if (std.mem.eql(u8, arg, "clear")) {
                self.wifi.clearFault();
            } else return error.InvalidArg;
            return std.fmt.bufPrint(out_buf, "wifi={s}", .{self.wifi.state.label()});
        }
        if (std.mem.eql(u8, cmd, "als.lux")) {
            const lux = try std.fmt.parseInt(u32, arg, 10);
            self.als.setLux(lux);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "lux={d}", .{self.als.milli_lux / 1000});
        }
        if (std.mem.eql(u8, cmd, "accel.orientation")) {
            const preset = std.meta.stringToEnum(ics.lis2dtw12.OrientationPreset, arg) orelse return error.InvalidArg;
            self.accel.setOrientation(preset);
            return std.fmt.bufPrint(out_buf, "{s}:x={d},y={d},z={d}", .{
                preset.label(),
                self.accel.x_mg,
                self.accel.y_mg,
                self.accel.z_mg,
            });
        }
        if (std.mem.eql(u8, cmd, "accel.drop")) {
            const phase: ics.lis2dtw12.DropPhase = if (std.mem.eql(u8, arg, "freefall"))
                .freefall
            else if (std.mem.eql(u8, arg, "impact"))
                .impact
            else if (std.mem.eql(u8, arg, "clear") or std.mem.eql(u8, arg, "none"))
                .none
            else
                return error.InvalidArg;
            self.accel.injectDrop(phase);
            return std.fmt.bufPrint(out_buf, "drop={s}", .{phase.label()});
        }
        if (std.mem.eql(u8, cmd, "cover.set")) {
            const closed = if (std.mem.eql(u8, arg, "closed") or std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true"))
                true
            else if (std.mem.eql(u8, arg, "open") or std.mem.eql(u8, arg, "0") or std.mem.eql(u8, arg, "false"))
                false
            else
                return error.InvalidArg;
            self.cover_closed = closed;
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "cover={s}", .{if (closed) "closed" else "open"});
        }
        if (std.mem.eql(u8, cmd, "xu316.stream")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const fmt_s = it.next() orelse return error.InvalidArg;
            const rate_s = it.next() orelse return error.InvalidArg;
            if (it.next() != null) return error.InvalidArg;
            const fmt = std.meta.stringToEnum(ics.xu316.Uac2Format, fmt_s) orelse return error.InvalidArg;
            const rate = std.meta.stringToEnum(ics.xu316.Uac2Rate, rate_s) orelse return error.InvalidArg;
            self.xu316.setHostStream(fmt, rate);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{s}:{d}Hz", .{ fmt.label(), rate.hz() });
        }
        if (std.mem.eql(u8, cmd, "xu316.volume")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const vol = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
            const muted = if (it.next()) |muted_s| try parseBoolArg(muted_s) else false;
            if (it.next() != null) return error.InvalidArg;
            self.xu316.setHostVolume(vol, muted);
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "vol={d},muted={}", .{ vol, muted });
        }
        if (std.mem.eql(u8, cmd, "faults.clear")) {
            self.amp.clearFaults();
            self.epd.hv_not_ready_faults = 0;
            self.pmic.seq_fault_count = 0;
            self.pmic.setNackFault(false);
            self.therm.setStuckLowFault(false);
            self.amp.pins.audio_therm_alert_n = self.therm.alertNPin();
            self.bt.seq_violation_count = 0;
            self.fl_drv.clearFaults();
            self.cam_iso.clearFaults();
            self.sd.clearFaults();
            self.wifi.clearFault();
            self.als.injectCrcFault(false);
            self.accel.clearDrop();
            self.xu316.clearFault();
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "cleared", .{});
        }
        return error.UnknownCommand;
    }
};

pub const vtable: cp.VTable = .{
    .mountFn = EreaderState.mount,
    .unmountFn = EreaderState.unmount,
    .tickFn = EreaderState.tick,
    .display = .{
        .snapshotFn = EreaderState.displaySnapshot,
        .copyFrameFn = EreaderState.copyFrame,
        .injectTouchFn = EreaderState.injectTouch,
    },
    .audio = .{
        .snapshotFn = EreaderState.audioSnapshot,
    },
    .telemetryFn = EreaderState.collectTelemetry,
    .faultReportFn = EreaderState.collectFaults,
    .controlFn = EreaderState.control,
};

pub const part_spec: CustomPart = .{
    .name = part_name,
    .aliases = &part_aliases,
    .label = "RA8P1 E-Reader & Audiophile DAP (Rev 1)",
    .description = "Custom RA8P1 1072x1448 Carta 1300 EPD, ES9039Q2M/K404-K405 hybrid amp, and 2S USB-PD board",
    .base_mcu = "ra8p1",
    .panel_dims = .{
        .width = epd_panel.width,
        .height = epd_panel.height,
        .ppi = epd_panel.ppi,
        .gray_levels = epd_panel.gray_levels,
        .kind = .epd_gray4,
        .name = "ED060KHE Carta 1300",
    },
    .vtable = &vtable,
};

pub fn customPart() *const CustomPart {
    return &part_spec;
}

pub fn register(reg: *BoardRegistry) !void {
    try reg.register(&part_spec);
}

pub fn driveGpioOutput(g: *gpio.Gpio, p: Pin, high: bool) void {
    const bit: u32 = @as(u32, 1) << p.pin;
    const addr = gpio.regAddress(p.port, gpio.pcntr1);
    const cur = g.readReg(addr, 4);
    var next = cur | bit;
    if (high) {
        next |= (bit << 16);
    } else {
        next &= ~(bit << 16);
    }
    g.applyWrite(addr, 4, next);
}

test "ereader part spec registers cleanly under canonical name and aliases" {
    var reg = BoardRegistry.init();
    try register(&reg);
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.contains("ereader"));
    try std.testing.expect(reg.contains("ereader-rev1"));
    try std.testing.expect(reg.contains("ra8-ereader"));
    const spec = reg.find("ereader") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ra8p1", spec.base_mcu);
}

test "EreaderState.parseBoolArg strictly accepts 0/1/true/false and rejects garbage" {
    try std.testing.expect(try EreaderState.parseBoolArg("1"));
    try std.testing.expect(try EreaderState.parseBoolArg("true"));
    try std.testing.expect(!try EreaderState.parseBoolArg("0"));
    try std.testing.expect(!try EreaderState.parseBoolArg("false"));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg(""));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg("yes"));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg("2"));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg("TRUE"));
}
