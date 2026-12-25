//! Custom `ereader` board definition (`ra8.board.CustomPart`) for
//! `bsikar/ra8-ereader`.
//!
//! Layers the Rev 1 hardware topology on top of the `ra8p1` base MCU:
//! - 1072x1448 16-gray Carta 1300 (`ED060KHE`) virtual EPD panel + dual
//!   cool/warm (`2x TPS61165`) frontlight state.
//! - Parade `TT21100` (`0x24`) multi-touch controller hook (`TP_INT_N`).
//! - Virtual I2C/UART/GPIO IC suite: `TPS651851` (`0x68`), `ES9039Q2M`
//!   (`0x48`), `TLV320ADC5120` (`0x4E`), `BQ25798` (`0x6B` behind `TPS25751S`
//!   `0x20` `I2Cr`/`I2Cw` proxy), `MAX17261` (`0x36`), `TPS25751S`
//!   (`0x20`/`0x21`), `TMP1075` (`0x49`), `FSC-BT1058` (`SCI5`), Omron
//!   `K404`/`K405` + Portable/Desktop amp relay safety monitor, `OV5640`
//!   (`0x3C`) + Rev 1.1 `IMX708` (`0x1A`) / `DW9807` (`0x0C`) / `TPS61052`
//!   (`0x33`) camera stubs.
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
    pub const xu_clk_sel: Pin = .{ .port = 7, .pin = 11 }; // P711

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
};

const Bridge = ics.i2c_bus.StreamBridge;

pub const EreaderState = struct {
    epd: epd_panel.EpdPanel,
    touch: ics.tt21100.Tt21100 = .{},
    pmic: ics.tps651851.Tps651851 = .{},
    dac: ics.es9039q2m.Es9039q2m = .{},
    adc: ics.tlv320adc5120.Tlv320adc5120 = .{},
    charger: ics.bq25798.Bq25798 = .{},
    gauge: ics.max17261.Max17261 = .{},
    pd_a: ics.tps25751s.Tps25751s = .{ .i2c_addr = ics.tps25751s.port_a_address },
    pd_b: ics.tps25751s.Tps25751s = .{ .i2c_addr = ics.tps25751s.port_b_address },
    therm: ics.tmp1075.Tmp1075 = .{},
    bt: ics.fsc_bt1058.FscBt1058 = .{},
    amp: ics.amp_relay.AmpRelayMonitor = .{},
    ov5640: ics.camera.Ov5640 = .{},
    imx708: ics.camera.Imx708 = .{},
    dw9807: ics.camera.Dw9807 = .{},
    flash: ics.camera.Tps61052 = .{},

    periph_5v_en: bool = true,
    main_pwr_en: bool = true,
    in_gpio_sync: bool = false,
    now_ns: u64 = 0,
    gpio_ref: ?*gpio.Gpio = null,

    // Stable RIIC stream bridges for every MCU-visible I2C target (12 <= 16 max).
    br_pmic: Bridge(ics.tps651851.Tps651851) = .{},
    br_dac: Bridge(ics.es9039q2m.Es9039q2m) = .{},
    br_adc: Bridge(ics.tlv320adc5120.Tlv320adc5120) = .{},
    br_gauge: Bridge(ics.max17261.Max17261) = .{},
    br_pd_a: Bridge(ics.tps25751s.Tps25751s) = .{},
    br_pd_b: Bridge(ics.tps25751s.Tps25751s) = .{},
    br_therm: Bridge(ics.tmp1075.Tmp1075) = .{},
    br_touch: Bridge(ics.tt21100.Tt21100) = .{},
    br_ov5640: Bridge(ics.camera.Ov5640) = .{},
    br_imx708: Bridge(ics.camera.Imx708) = .{},
    br_dw9807: Bridge(ics.camera.Dw9807) = .{},
    br_flash: Bridge(ics.camera.Tps61052) = .{},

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

    fn syncInputsToGpio(self: *EreaderState, g: *gpio.Gpio) void {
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
    }

    fn readPin(g: *const gpio.Gpio, p: Pin) bool {
        return g.pinLevel(p.port, p.pin);
    }

    fn syncFromGpio(self: *EreaderState, g: *gpio.Gpio) void {
        self.pmic.setPins(
            self.periph_5v_en,
            readPin(g, pins.epd_wakeup),
            readPin(g, pins.epd_pwrup),
            readPin(g, pins.epd_vcom_ctrl),
        );
        self.touch.setPowerPins(readPin(g, pins.tp_pwr_en), readPin(g, pins.tp_xres_n));

        const dig_en = readPin(g, pins.audio_dig_en);
        const aux_en = readPin(g, pins.audio_aux_en);
        self.dac.setPowerRails(dig_en, aux_en);
        self.dac.setMclkFamily(if (readPin(g, pins.xu_clk_sel)) .family_48k else .family_44k1);
        self.adc.setPower(dig_en);

        self.bt.setControlPins(
            readPin(g, pins.bt_pwr_en),
            readPin(g, pins.bt_reset_n),
            readPin(g, pins.bt_sys_ctrl),
            self.now_ns,
        );

        var next_amp = self.amp.pins;
        next_amp.main_pwr_en = self.main_pwr_en;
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
        // Wire private I2C_PD_LOCAL charger behind TPS25751 Port A I2Cr/I2Cw proxy.
        self.pd_a.attachLocalCharger(&self.charger);

        // Default power-up bringup defaults so direct I2C probes succeed cleanly until GPIO overrides.
        self.pmic.setPins(true, true, false, false);
        self.touch.setPowerPins(true, true);
        self.dac.setPowerRails(true, true);
        self.adc.setPower(true);

        try host.attachI2c(.riic, makeRiicDevice(ics.tps651851.Tps651851, ics.tps651851.address, &self.br_pmic, &self.pmic));
        try host.attachI2c(.riic, makeRiicDevice(ics.es9039q2m.Es9039q2m, ics.es9039q2m.address, &self.br_dac, &self.dac));
        try host.attachI2c(.riic, makeRiicDevice(ics.tlv320adc5120.Tlv320adc5120, ics.tlv320adc5120.address, &self.br_adc, &self.adc));
        try host.attachI2c(.riic, makeRiicDevice(ics.max17261.Max17261, ics.max17261.address, &self.br_gauge, &self.gauge));
        try host.attachI2c(.riic, makeRiicDevice(ics.tps25751s.Tps25751s, ics.tps25751s.port_a_address, &self.br_pd_a, &self.pd_a));
        try host.attachI2c(.riic, makeRiicDevice(ics.tps25751s.Tps25751s, ics.tps25751s.port_b_address, &self.br_pd_b, &self.pd_b));
        try host.attachI2c(.riic, makeRiicDevice(ics.tmp1075.Tmp1075, ics.tmp1075.address, &self.br_therm, &self.therm));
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
        if (self.gpio_ref) |g| {
            g.setInput(pins.tp_int_n.port, pins.tp_int_n.pin, self.touch.intNPin());
        }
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
        const adc_t = self.adc.telemetry();
        const pd_t = self.pd_a.telemetry();
        const chg_t = self.charger.telemetry();
        const fg_t = self.gauge.telemetry();
        const th_t = self.therm.telemetry();
        const bt_t = self.bt.telemetry();
        const amp_mode = self.amp.effectiveAmpMode();

        sink.emit(.{ .subsystem = "epd", .key = "refreshes", .value = .{ .uint = self.epd.refresh_count } });
        sink.emit(.{ .subsystem = "epd", .key = "vpos_mv", .value = .{ .milli = pmic_t.vpos_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "epd", .key = "vneg_mv", .value = .{ .milli = pmic_t.vneg_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "epd", .key = "vcom_mv", .value = .{ .milli = pmic_t.vcom_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "epd", .key = "pwrgood", .value = .{ .boolean = pmic_t.pwrgood } });
        sink.emit(.{ .subsystem = "epd", .key = "fl_cool_permille", .value = .{ .uint = self.epd.frontlight.cool_permille }, .unit = "permille" });
        sink.emit(.{ .subsystem = "epd", .key = "fl_warm_permille", .value = .{ .uint = self.epd.frontlight.warm_permille }, .unit = "permille" });
        sink.emit(.{ .subsystem = "epd", .key = "fl_cct_k", .value = .{ .uint = self.epd.frontlight.cctKelvin() }, .unit = "K" });
        sink.emit(.{ .subsystem = "touch", .key = "active_contacts", .value = .{ .uint = self.touch.activeCount() } });
        sink.emit(.{ .subsystem = "touch", .key = "total_events", .value = .{ .uint = self.touch.total_events } });

        sink.emit(.{ .subsystem = "dac", .key = "sample_rate_hz", .value = .{ .uint = dac_t.sample_rate_hz }, .unit = "Hz" });
        sink.emit(.{ .subsystem = "dac", .key = "mclk_hz", .value = .{ .uint = dac_t.mclk_hz }, .unit = "Hz" });
        sink.emit(.{ .subsystem = "dac", .key = "volume_ch1_half_db", .value = .{ .int = dac_t.volume_ch1_half_db }, .unit = "0.5dB" });
        sink.emit(.{ .subsystem = "dac", .key = "muted", .value = .{ .boolean = dac_t.all_muted } });
        sink.emit(.{ .subsystem = "dac", .key = "filter", .value = .{ .text = dac_t.filter.label() } });
        sink.emit(.{ .subsystem = "adc", .key = "awake", .value = .{ .boolean = adc_t.awake } });
        sink.emit(.{ .subsystem = "adc", .key = "sample_rate_hz", .value = .{ .uint = adc_t.sample_rate_hz }, .unit = "Hz" });

        sink.emit(.{ .subsystem = "amp", .key = "mode", .value = .{ .text = amp_mode.label() } });
        sink.emit(.{ .subsystem = "amp", .key = "route", .value = .{ .text = self.amp.pins.audio_out_sel.label() } });
        sink.emit(.{ .subsystem = "amp", .key = "rail_mv", .value = .{ .milli = amp_mode.railMilliVolts() }, .unit = "mV" });
        sink.emit(.{ .subsystem = "amp", .key = "relay_switches", .value = .{ .uint = self.amp.relay_switch_count } });
        sink.emit(.{ .subsystem = "amp", .key = "relays_safe", .value = .{ .boolean = self.amp.isSafe() } });

        sink.emit(.{ .subsystem = "pd", .key = "mode", .value = .{ .text = pd_t.power_mode.label() } });
        sink.emit(.{ .subsystem = "pd", .key = "contract_mv", .value = .{ .milli = pd_t.voltage_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "pd", .key = "contract_ma", .value = .{ .milli = pd_t.current_ma }, .unit = "mA" });
        sink.emit(.{ .subsystem = "pd", .key = "pd_pwr_good", .value = .{ .boolean = pd_t.pd_pwr_good } });
        sink.emit(.{ .subsystem = "pd", .key = "wet_port_fault", .value = .{ .boolean = pd_t.wet_port_fault } });
        sink.emit(.{ .subsystem = "pd", .key = "proxy_ops", .value = .{ .uint = pd_t.proxy_ops } });

        sink.emit(.{ .subsystem = "charger", .key = "phase", .value = .{ .text = chg_t.phase.label() } });
        sink.emit(.{ .subsystem = "charger", .key = "vbus_mv", .value = .{ .milli = chg_t.vbus_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "charger", .key = "vsys_mv", .value = .{ .milli = chg_t.vsys_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "charger", .key = "ibat_ma", .value = .{ .milli = chg_t.ibat_ma }, .unit = "mA" });

        sink.emit(.{ .subsystem = "battery", .key = "soc_pct", .value = .{ .uint = fg_t.soc_pct }, .unit = "%" });
        sink.emit(.{ .subsystem = "battery", .key = "pack_mv", .value = .{ .milli = fg_t.pack_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "battery", .key = "current_ma", .value = .{ .milli = fg_t.current_ma }, .unit = "mA" });
        sink.emit(.{ .subsystem = "battery", .key = "j201_overcurrent", .value = .{ .boolean = fg_t.j201_overcurrent } });

        sink.emit(.{ .subsystem = "thermal", .key = "audio_temp_mc", .value = .{ .milli = th_t.temp_mc }, .unit = "mC" });
        sink.emit(.{ .subsystem = "thermal", .key = "alert_active", .value = .{ .boolean = th_t.alert_active } });

        sink.emit(.{ .subsystem = "bt", .key = "ready", .value = .{ .boolean = bt_t.ready } });
        sink.emit(.{ .subsystem = "bt", .key = "sample_rate_hz", .value = .{ .uint = bt_t.sample_rate_hz }, .unit = "Hz" });
        sink.emit(.{ .subsystem = "camera", .key = "ov5640_streaming", .value = .{ .boolean = self.ov5640.isStreaming() } });
        sink.emit(.{ .subsystem = "camera", .key = "imx708_streaming", .value = .{ .boolean = self.imx708.streaming } });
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
        if (self.therm.alert_active) {
            sink.report(.{
                .code = "AUDIO_THERM_ALERT",
                .subsystem = "thermal",
                .severity = .warning,
                .message = "TMP1075 audio hot-zone exceeded HLIM threshold (desktop amp locked out)",
                .timestamp_ns = self.now_ns,
            });
        }
    }

    fn control(instance: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        if (std.mem.eql(u8, cmd, "pd.contract")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const mv = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const ma = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            if (mv == 0 or ma == 0) {
                self.pd_a.disconnect();
            } else {
                self.pd_a.setPdContract(mv, ma);
            }
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{s}:{d}mV/{d}mA", .{
                self.pd_a.powerMode().label(),
                self.pd_a.contract_mv,
                self.pd_a.contract_ma,
            });
        }
        if (std.mem.eql(u8, cmd, "pd.wet")) {
            const wet = std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true");
            self.pd_a.setWetPortFault(wet);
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
            return std.fmt.bufPrint(out_buf, "{d}mC,alert={}", .{ self.therm.temp_mc, self.therm.alert_active });
        }
        if (std.mem.eql(u8, cmd, "battery.set")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const soc = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
            const mv = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const ma = try std.fmt.parseInt(i16, it.next() orelse return error.InvalidArg, 10);
            self.gauge.setBattery(soc, mv, ma, self.gauge.temp_mc);
            self.charger.setBatteryState(mv, @intCast(@divTrunc(self.gauge.temp_mc, 1000)));
            if (self.gpio_ref) |g| self.syncInputsToGpio(g);
            return std.fmt.bufPrint(out_buf, "{d}%,{d}mV,{d}mA", .{ self.gauge.soc_pct, self.gauge.pack_mv, self.gauge.current_ma });
        }
        if (std.mem.eql(u8, cmd, "frontlight.set")) {
            var it = std.mem.splitScalar(u8, arg, ',');
            const cool = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            const warm = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
            self.epd.frontlight.set(cool, warm);
            return std.fmt.bufPrint(out_buf, "cool={d},warm={d},cct={d}K", .{
                self.epd.frontlight.cool_permille,
                self.epd.frontlight.warm_permille,
                self.epd.frontlight.cctKelvin(),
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
            var next_amp = self.amp.pins;
            next_amp.jack35_moist_mv = m35;
            next_amp.jack44_moist_mv = m44;
            self.amp.applyPins(next_amp, self.now_ns);
            return std.fmt.bufPrint(out_buf, "j35={d}mV,j44={d}mV", .{ m35, m44 });
        }
        if (std.mem.eql(u8, cmd, "faults.clear")) {
            self.amp.clearFaults();
            self.epd.hv_not_ready_faults = 0;
            self.pmic.seq_fault_count = 0;
            self.bt.seq_violation_count = 0;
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

fn driveGpioOutput(g: *gpio.Gpio, p: Pin, high: bool) void {
    const bit: u32 = @as(u32, 1) << p.pin;
    const addr = gpio.regAddress(p.port, gpio.pcntr1);
    const cur = g.readReg(addr, 4);
    var next = cur | bit; // set PDR=1 (output)
    if (high) {
        next |= (bit << 16);
    } else {
        next &= ~(bit << 16);
    }
    g.applyWrite(addr, 4, next);
}

fn buildMinimalArmElf() [256]u8 {
    var buf: [256]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 2, .little);
    std.mem.writeInt(u16, buf[18..20], 40, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 0x0200_0041, .little);
    std.mem.writeInt(u32, buf[28..32], 52, .little);
    std.mem.writeInt(u16, buf[40..42], 52, .little);
    std.mem.writeInt(u16, buf[42..44], 32, .little);
    std.mem.writeInt(u16, buf[44..46], 1, .little);
    std.mem.writeInt(u32, buf[52..56], 1, .little);
    std.mem.writeInt(u32, buf[56..60], 0x80, .little);
    std.mem.writeInt(u32, buf[60..64], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[64..68], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[68..72], 0x80, .little);
    std.mem.writeInt(u32, buf[72..76], 0x80, .little);
    std.mem.writeInt(u32, buf[76..80], 5, .little);
    std.mem.writeInt(u32, buf[0x80..0x84], 0x2201_0000, .little);
    std.mem.writeInt(u32, buf[0x84..0x88], 0x0200_0041, .little);
    std.mem.writeInt(u16, buf[0xC0..0xC2], 0xE7FE, .little);
    return buf;
}

test "ereader registers in BoardRegistry, mounts on ra8p1, and exposes all virtual ICs on RIIC/SCI5" {
    var reg = BoardRegistry.init();
    try register(&reg);
    try std.testing.expect(reg.contains("ereader"));
    try std.testing.expect(reg.contains("ereader-rev1"));
    try std.testing.expectEqualStrings("ra8p1", reg.find("ereader").?.base_mcu);

    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf },
        &reg,
        "ereader",
    );
    defer opened.deinit();

    const brd = opened.board();
    // TPS651851 (0x68) is asleep until EPD_WAKEUP is driven HIGH, then answers REVID.
    const pmic_dev = brd.wire.controller.devices.find(ics.tps651851.address).?;
    driveGpioOutput(&brd.pins, pins.epd_wakeup, false);
    try std.testing.expect(!pmic_dev.acks());
    driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    try std.testing.expect(pmic_dev.acks());
    pmic_dev.write(ics.tps651851.reg.revid);
    var rx: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), pmic_dev.read(rx[0..1]));
    try std.testing.expectEqual(ics.tps651851.default_rev_id, rx[0]);
    pmic_dev.stop();

    // ES9039Q2M (0x48) is isolated until AUDIO_DIG_EN & AUDIO_AUX_EN are HIGH.
    const dac_dev = brd.wire.controller.devices.find(ics.es9039q2m.address).?;
    try std.testing.expect(!dac_dev.acks());
    driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    try std.testing.expect(dac_dev.acks());
    dac_dev.write(ics.es9039q2m.reg.chip_id);
    try std.testing.expectEqual(@as(usize, 1), dac_dev.read(rx[0..1]));
    try std.testing.expectEqual(ics.es9039q2m.default_chip_id, rx[0]);
    dac_dev.stop();

    // MAX17261 (0x36) answers DEV_NAME over RIIC (always-on 2S_PACK_AON).
    const fg_dev = brd.wire.controller.devices.find(ics.max17261.address).?;
    fg_dev.write(ics.max17261.reg.dev_name);
    try std.testing.expectEqual(@as(usize, 2), fg_dev.read(rx[0..2]));
    try std.testing.expectEqual(ics.max17261.default_dev_name, std.mem.readInt(u16, rx[0..2], .little));
    fg_dev.stop();

    // TPS25751S Port A (0x20) proxies BQ25798 (0x6B) PART_INFO over private I2C_PD_LOCAL via I2Cr 4CC.
    const pd_dev = brd.wire.controller.devices.find(ics.tps25751s.port_a_address).?;
    for ([_]u8{ ics.tps25751s.reg.data1, 3, ics.bq25798.address, ics.bq25798.reg.part_info, 1 }) |b| pd_dev.write(b);
    pd_dev.stop();
    for ([_]u8{ ics.tps25751s.reg.cmd1, 4, 'I', '2', 'C', 'r' }) |b| pd_dev.write(b);
    pd_dev.stop();
    pd_dev.write(ics.tps25751s.reg.data1);
    _ = pd_dev.read(&rx);
    pd_dev.stop();
    try std.testing.expectEqual(@as(u8, 0x00), rx[1]);
    try std.testing.expectEqual(ics.bq25798.default_part_info, rx[2]);

    // OV5640 (0x3C) & IMX708 (0x1A) camera stubs answer on RIIC.
    const ov_dev = brd.wire.controller.devices.find(ics.camera.ov5640_address).?;
    ov_dev.write(0x30);
    ov_dev.write(0x0A);
    try std.testing.expectEqual(@as(usize, 2), ov_dev.read(rx[0..2]));
    try std.testing.expectEqual(@as(u8, 0x56), rx[0]);
    try std.testing.expectEqual(@as(u8, 0x40), rx[1]);
    ov_dev.stop();

    const imx_dev = brd.wire.controller.devices.find(ics.camera.imx708_address).?;
    imx_dev.write(0x00);
    imx_dev.write(0x16);
    try std.testing.expectEqual(@as(usize, 2), imx_dev.read(rx[0..2]));
    try std.testing.expectEqual(@as(u8, 0x07), rx[0]);
    try std.testing.expectEqual(@as(u8, 0x08), rx[1]);
    imx_dev.stop();

    // FSC-BT1058 UART AT stub answers on SCI5 once BT_PWR_EN / BT_RESET_N / BT_SYS_CTRL are high.
    driveGpioOutput(&brd.pins, pins.bt_pwr_en, true);
    driveGpioOutput(&brd.pins, pins.bt_reset_n, true);
    driveGpioOutput(&brd.pins, pins.bt_sys_ctrl, true);
    const bt_uart = brd.serial.channels[ics.fsc_bt1058.sci_channel].device.?;
    try std.testing.expectEqual(@as(usize, 0), bt_uart.feed('A').len);
    try std.testing.expectEqual(@as(usize, 0), bt_uart.feed('T').len);
    const bt_reply = bt_uart.feed('\r');
    try std.testing.expect(std.mem.indexOf(u8, bt_reply, "OK") != null);
}

test "ereader drives 1072x1448 EPD panel, dual frontlight, and TT21100 multi-touch" {
    var reg = BoardRegistry.init();
    try register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf },
        &reg,
        "ereader",
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = &brd.custom_part.?;
    var ctl: [64]u8 = undefined;

    // Power up TPS651851 HV rails & VCOM via GPIO pins
    driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
    driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));

    // Stage gray level 6 and commit a GC16 refresh across 1072x1448 panel
    _ = try mounted.control("epd.fill", "6", &ctl);
    const refresh_res = try mounted.control("epd.refresh", "gc16", &ctl);
    try std.testing.expectEqualStrings("ok=true,refreshes=1", refresh_res);

    // Adjust cool/warm frontlight and verify DisplaySnapshot + visible framebuffer copy
    _ = try mounted.control("frontlight.set", "700,300", &ctl);
    const snap = mounted.displaySnapshot().?;
    try std.testing.expectEqual(@as(u16, 1072), snap.width);
    try std.testing.expectEqual(@as(u16, 1448), snap.height);
    try std.testing.expectEqual(@as(u16, 16), snap.gray_levels);
    try std.testing.expectEqual(@as(u32, 1), snap.refreshes);
    try std.testing.expect(snap.frontlight.enabled);
    try std.testing.expectEqual(@as(u16, 700), snap.frontlight.cool_level);
    try std.testing.expectEqual(@as(u16, 300), snap.frontlight.warm_level);

    var frame_head: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16), mounted.copyDisplayFrame(&frame_head));
    try std.testing.expectEqual(@as(u8, 0x66), frame_head[0]);

    // Inject multi-touch on TT21100 and confirm TP_INT_N asserts low
    driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
    driveGpioOutput(&brd.pins, pins.tp_xres_n, true);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = 400, .y = 800, .pressure = 220 }));
    try std.testing.expect(!brd.pins.pinLevel(pins.tp_int_n.port, pins.tp_int_n.pin));
}

test "ereader permits safe relay switching and catches unsafe hot-switch + HV-on-SE in fault_report" {
    var reg = BoardRegistry.init();
    try register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf },
        &reg,
        "ereader",
    );
    defer opened.deinit();

    const brd = opened.board();
    // Ensure safe boot pins first
    driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, false);
    driveGpioOutput(&brd.pins, pins.audio_out_sel, true); // 4.4mm balanced while muted
    driveGpioOutput(&brd.pins, pins.audio_hp_rail_sel, true); // +/-12V while desk off
    driveGpioOutput(&brd.pins, pins.audio_desk_en, true);
    driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, true); // unmute safely

    const safe_info = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expect(safe_info.audio.?.relays_safe);
    try std.testing.expectEqualStrings("desktop_12v", safe_info.audio.?.amp_mode);
    try std.testing.expect(!safe_info.faults.hasCritical());

    // Now perform an UNSAFE hot-switch back to 3.5mm SE while unmuted + HV energized!
    driveGpioOutput(&brd.pins, pins.audio_out_sel, false);

    const frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(frep.hasCritical());
    var saw_hot_switch = false;
    var saw_hv_on_se = false;
    for (frep.faults.items()) |f| {
        if (std.mem.eql(u8, f.code, "RELAY_HOT_SWITCH")) saw_hot_switch = true;
        if (std.mem.eql(u8, f.code, "HV_ON_SE_VIOLATION")) saw_hv_on_se = true;
    }
    try std.testing.expect(saw_hot_switch);
    try std.testing.expect(saw_hv_on_se);

    var json_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_buf.deinit();
    try ra8.session.custom_part.writeFaultReportJson(&frep, &json_buf.writer);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "RELAY_HOT_SWITCH") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "HV_ON_SE_VIOLATION") != null);
}

test "ereader exposes PD, battery, thermal, and ES9039Q2M DAC telemetry cleanly in session_info" {
    var reg = BoardRegistry.init();
    try register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf },
        &reg,
        "ereader",
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = &brd.custom_part.?;
    var ctl: [64]u8 = undefined;

    // Configure PD desktop contract (15V / 3A), battery state, and thermal sensor
    _ = try mounted.control("pd.contract", "15000,3000", &ctl);
    _ = try mounted.control("battery.set", "88,7950,1400", &ctl);
    _ = try mounted.control("thermal.temp_mc", "41500", &ctl);
    try std.testing.expect(brd.pins.pinLevel(pins.pd_pwr_good.port, pins.pd_pwr_good.pin));

    // Program ES9039Q2M DAC via RIIC: 192 kHz, linear-phase apodizing filter, -6 dB, unmuted
    driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    driveGpioOutput(&brd.pins, pins.xu_clk_sel, true); // 49.152 MHz family
    const dac_dev = brd.wire.controller.devices.find(ics.es9039q2m.address).?;
    dac_dev.write(ics.es9039q2m.reg.dac_clock_config);
    dac_dev.write(3); // 768k / 4 = 192 kHz
    dac_dev.stop();
    dac_dev.write(ics.es9039q2m.reg.filter_shape);
    dac_dev.write(@backingInt(ics.es9039q2m.FilterShape.linear_phase_fast_apodizing));
    dac_dev.stop();
    dac_dev.write(ics.es9039q2m.reg.volume_ch1);
    dac_dev.write(12); // -6.0 dB
    dac_dev.write(12);
    dac_dev.stop();
    dac_dev.write(ics.es9039q2m.reg.dac_mute);
    dac_dev.write(0x00);
    dac_dev.stop();

    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expectEqualStrings("pd_desktop_ready", sinfo.telemetry.find("pd", "mode").?.value.text);
    try std.testing.expectEqual(@as(i64, 15000), sinfo.telemetry.find("pd", "contract_mv").?.value.milli);
    try std.testing.expectEqual(@as(u64, 88), sinfo.telemetry.find("battery", "soc_pct").?.value.uint);
    try std.testing.expectEqual(@as(i64, 7950), sinfo.telemetry.find("battery", "pack_mv").?.value.milli);
    try std.testing.expectEqual(@as(i64, 41500), sinfo.telemetry.find("thermal", "audio_temp_mc").?.value.milli);
    try std.testing.expectEqual(@as(u64, 192_000), sinfo.telemetry.find("dac", "sample_rate_hz").?.value.uint);
    try std.testing.expectEqual(@as(i64, -12), sinfo.telemetry.find("dac", "volume_ch1_half_db").?.value.int);
    try std.testing.expectEqualStrings("linear_phase_fast_apodizing", sinfo.audio.?.filter);

    // Thermal over-temp trips AUDIO_THERM_ALERT_N low and surfaces warning in faultReport
    _ = try mounted.control("thermal.temp_mc", "83000", &ctl);
    try std.testing.expect(!brd.pins.pinLevel(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin));
    const th_frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(th_frep.hasAny());
}

test "ereader catches rail hot-switch, thermal lockout, wet jack, battery cap, EPD HV, and USB wet-port faults" {
    var reg = BoardRegistry.init();
    try register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf },
        &reg,
        "ereader",
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = &brd.custom_part.?;
    var ctl: [64]u8 = undefined;

    // 1. EPD refresh with HV off flags EPD_HV_NOT_READY
    const epd_res = try mounted.control("epd.refresh", "gc16", &ctl);
    try std.testing.expectEqualStrings("ok=false,refreshes=0", epd_res);

    // 2. USB wet-port fault asserts WET_PORT_FAULT_N low and reports USB_WET_PORT_FAULT
    _ = try mounted.control("pd.wet", "1", &ctl);
    try std.testing.expect(!brd.pins.pinLevel(pins.wet_port_fault_n.port, pins.wet_port_fault_n.pin));

    // 3. Battery overcurrent (>3.0A J201) + thermal alert (>80C) + wet 4.4mm jack + rail hot-switch
    _ = try mounted.control("battery.set", "50,7400,-3500", &ctl);
    _ = try mounted.control("thermal.temp_mc", "85000", &ctl);
    _ = try mounted.control("amp.moisture", "3300,1500", &ctl);

    driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, false);
    driveGpioOutput(&brd.pins, pins.audio_out_sel, true); // 4.4mm bal
    driveGpioOutput(&brd.pins, pins.audio_desk_en, true); // thermal lockout + battery cap violation
    driveGpioOutput(&brd.pins, pins.audio_hp_rail_sel, true); // rail hot-switch while desk_en high
    driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, true); // wet jack energize

    const frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(frep.hasCritical());
    var saw_epd = false;
    var saw_wet_usb = false;
    var saw_therm_lock = false;
    var saw_rail_hot = false;
    var saw_wet_jack = false;
    var saw_batt_cap = false;
    for (frep.faults.items()) |f| {
        if (std.mem.eql(u8, f.code, "EPD_HV_NOT_READY")) saw_epd = true;
        if (std.mem.eql(u8, f.code, "USB_WET_PORT_FAULT")) saw_wet_usb = true;
        if (std.mem.eql(u8, f.code, "THERMAL_LOCKOUT_VIOLATION")) saw_therm_lock = true;
        if (std.mem.eql(u8, f.code, "RAIL_HOT_SWITCH")) saw_rail_hot = true;
        if (std.mem.eql(u8, f.code, "WET_JACK_ENERGIZE")) saw_wet_jack = true;
        if (std.mem.eql(u8, f.code, "BATT_OVERCURRENT_CAP")) saw_batt_cap = true;
    }
    try std.testing.expect(saw_epd);
    try std.testing.expect(saw_wet_usb);
    try std.testing.expect(saw_therm_lock);
    try std.testing.expect(saw_rail_hot);
    try std.testing.expect(saw_wet_jack);
    try std.testing.expect(saw_batt_cap);

    // Clearing faults resets latched safety counters cleanly
    _ = try mounted.control("pd.wet", "0", &ctl);
    _ = try mounted.control("thermal.temp_mc", "35000", &ctl);
    _ = try mounted.control("faults.clear", "", &ctl);
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasAny());
}
