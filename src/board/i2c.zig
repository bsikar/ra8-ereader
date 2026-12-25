//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete 5-bus I2C bus and 7-bit address registry for the RA8P1 ereader board.
//! Derived 100% read-only from `bsikar/ra8-hardware` `specs/ra8p1_pinmux.json` (v1.1.0)
//! and `specs/specialty_modules.json` (v1.1.0).
//!
//! Rev 1.1 hardware facts reflected faithfully:
//! - Rear camera on `IIC1_CAM` is RPi Camera Module 3 (`SC1223`: Sony `IMX708` at `0x1A`
//!   + Dongwoon `DW9807` VCM AF at `0x0C`), superseding `Pcam 5C / OV5640 (0x3C)`.
//! - `BQ25798RQMR` (`0x6B`) sits on private `I2C_PD_LOCAL` behind `TPS25751` Port A (`0x20`)
//!   `I2Cr`/`I2Cw` 4CC proxy (zero multi-master contention on `I2C_PWR`).

const std = @import("std");
const mcu = @import("mcu.zig");

pub const Ball = mcu.Ball;
pub const PortId = mcu.PortId;

pub const BusId = enum(u8) {
    i2c_pd_local,
    i2c_pwr,
    i2c_sens,
    iic1_cam,
    i2c_pdb_local,
};

pub const BusKind = enum(u8) {
    mcu_hardware_iic,
    private_controller_local,
};

pub const BusPin = struct {
    port: PortId,
    ball: Ball,
    function: []const u8,
};

pub const BusSpec = struct {
    id: BusId,
    name: []const u8,
    kind: BusKind,
    mcu_peripheral: ?[]const u8,
    controller: []const u8,
    multi_master: bool,
    speed_khz: u16,
    pullup_mv: u16,
    pullup_rail: []const u8,
    pullup_ohm: u16,
    scl: ?BusPin,
    sda: ?BusPin,
};

pub const DeviceSpec = struct {
    bus: BusId,
    name: []const u8,
    mpn: []const u8,
    address_7bit: u7,
    alt_address_7bit: ?u7 = null,
    bus_voltage_mv: u16,
    power_domain: []const u8,
    power_gated: bool,
    enable_signal: ?[]const u8 = null,
    isolator: ?[]const u8 = null,
    proxy_via_bus: ?BusId = null,
    proxy_via_addr: ?u7 = null,
};

pub const addr = struct {
    pub const cat24c512_port_a: u7 = 0x50;
    pub const bq25798: u7 = 0x6B;

    pub const tps25751_port_a: u7 = 0x20;
    pub const tps25751_port_b: u7 = 0x21;
    pub const tps61052: u7 = 0x33;
    pub const max17261: u7 = 0x36;
    pub const bq28z610_alt: u7 = 0x55;
    pub const tmp1075: u7 = 0x49;
    pub const tps651851: u7 = 0x68;
    pub const tps651851_alt_factory: u7 = 0x48;

    pub const lis2dtw12: u7 = 0x18;
    pub const tt21100: u7 = 0x24;
    pub const xu316_ctrl: u7 = 0x42;
    pub const opt4001: u7 = 0x44;
    pub const es9039q2m: u7 = 0x48;
    pub const tlv320adc5120: u7 = 0x4E;
    pub const tlv320adc5120_alt: u7 = 0x4C;

    pub const dw9807_vcm: u7 = 0x0C;
    pub const imx708: u7 = 0x1A;
    pub const legacy_ov5640_unpopulated: u7 = 0x3C;

    pub const cat24c512_port_b: u7 = 0x50;
};

pub const buses: [5]BusSpec = .{
    .{
        .id = .i2c_pd_local,
        .name = "I2C_PD_LOCAL",
        .kind = .private_controller_local,
        .mcu_peripheral = null,
        .controller = "TPS25751SRSMR (I2Cc)",
        .multi_master = false,
        .speed_khz = 400,
        .pullup_mv = 3300,
        .pullup_rail = "TPS25751 LDO_3V3",
        .pullup_ohm = 2200,
        .scl = null,
        .sda = null,
    },
    .{
        .id = .i2c_pwr,
        .name = "I2C_PWR",
        .kind = .mcu_hardware_iic,
        .mcu_peripheral = "IIC2_A",
        .controller = "RA8P1 IIC2_A",
        .multi_master = false,
        .speed_khz = 400,
        .pullup_mv = 3300,
        .pullup_rail = "+3V3_MCU",
        .pullup_ohm = 2200,
        .scl = .{ .port = PortId.init(0x7, 9), .ball = Ball.init('P', 16), .function = "SCL2_A*1" },
        .sda = .{ .port = PortId.init(0x7, 8), .ball = Ball.init('N', 12), .function = "SDA2_A*1" },
    },
    .{
        .id = .i2c_sens,
        .name = "I2C_SENS",
        .kind = .mcu_hardware_iic,
        .mcu_peripheral = "IIC0_A",
        .controller = "RA8P1 IIC0_A",
        .multi_master = false,
        .speed_khz = 400,
        .pullup_mv = 3300,
        .pullup_rail = "+3V3_MCU",
        .pullup_ohm = 4700,
        .scl = .{ .port = PortId.init(0x4, 10), .ball = Ball.init('K', 13), .function = "SCL0_A*1" },
        .sda = .{ .port = PortId.init(0x4, 9), .ball = Ball.init('R', 16), .function = "SDA0_A*1" },
    },
    .{
        .id = .iic1_cam,
        .name = "IIC1_CAM",
        .kind = .mcu_hardware_iic,
        .mcu_peripheral = "IIC1_A",
        .controller = "RA8P1 IIC1_A",
        .multi_master = false,
        .speed_khz = 400,
        .pullup_mv = 3300,
        .pullup_rail = "+3V3_MCU",
        .pullup_ohm = 4700,
        .scl = .{ .port = PortId.init(0x5, 12), .ball = Ball.init('P', 13), .function = "SCL1_A*1" },
        .sda = .{ .port = PortId.init(0x5, 11), .ball = Ball.init('U', 15), .function = "SDA1_A*1" },
    },
    .{
        .id = .i2c_pdb_local,
        .name = "I2C_PDB_LOCAL",
        .kind = .private_controller_local,
        .mcu_peripheral = null,
        .controller = "TPS25751SRSMR Port B (U201B I2Cc)",
        .multi_master = false,
        .speed_khz = 400,
        .pullup_mv = 3300,
        .pullup_rail = "U201B LDO_3V3",
        .pullup_ohm = 2200,
        .scl = null,
        .sda = null,
    },
};

pub const devices: [17]DeviceSpec = .{
    .{ .bus = .i2c_pd_local, .name = "TPS25751 Port A Patch EEPROM", .mpn = "CAT24C512WI-GT3", .address_7bit = addr.cat24c512_port_a, .bus_voltage_mv = 3300, .power_domain = "TPS25751 LDO_3V3", .power_gated = false },
    .{ .bus = .i2c_pd_local, .name = "2S Buck-Boost Charger", .mpn = "BQ25798RQMR", .address_7bit = addr.bq25798, .bus_voltage_mv = 3300, .power_domain = "TPS25751 LDO_3V3 / VSYS", .power_gated = false, .proxy_via_bus = .i2c_pwr, .proxy_via_addr = addr.tps25751_port_a },
    .{ .bus = .i2c_pwr, .name = "USB-PD + Wet Port Controller A (I2Ct)", .mpn = "TPS25751SRSMR", .address_7bit = addr.tps25751_port_a, .bus_voltage_mv = 3300, .power_domain = "+3V3_AON", .power_gated = false },
    .{ .bus = .i2c_pwr, .name = "USB-PD + Wet Port Controller B (U201B I2Ct)", .mpn = "TPS25751SRSMR", .address_7bit = addr.tps25751_port_b, .bus_voltage_mv = 3300, .power_domain = "+3V3_AON", .power_gated = false },
    .{ .bus = .i2c_pwr, .name = "Rear Flash/Torch LED Driver", .mpn = "TPS61052DRCT", .address_7bit = addr.tps61052, .bus_voltage_mv = 3300, .power_domain = "+3V3_SYS", .power_gated = false },
    .{ .bus = .i2c_pwr, .name = "2S ModelGauge m5 EZ Fuel Gauge", .mpn = "MAX17261METD+T", .address_7bit = addr.max17261, .alt_address_7bit = addr.bq28z610_alt, .bus_voltage_mv = 3300, .power_domain = "2S_PACK_AON", .power_gated = false },
    .{ .bus = .i2c_pwr, .name = "Audio Hot-Zone Temp Sensor", .mpn = "TMP1075DGKR", .address_7bit = addr.tmp1075, .bus_voltage_mv = 3300, .power_domain = "+3V3_MCU", .power_gated = false },
    .{ .bus = .i2c_pwr, .name = "EPD HV PMIC", .mpn = "TPS651851RSLR", .address_7bit = addr.tps651851, .alt_address_7bit = addr.tps651851_alt_factory, .bus_voltage_mv = 3300, .power_domain = "+5V0_PERIPH / +3V3_SYS", .power_gated = true, .enable_signal = "PERIPH_5V_EN", .isolator = "TI PCA9306DCUR (U301)" },
    .{ .bus = .i2c_sens, .name = "3-Axis Accelerometer", .mpn = "LIS2DTW12TR", .address_7bit = addr.lis2dtw12, .bus_voltage_mv = 3300, .power_domain = "+3V3_MCU", .power_gated = false },
    .{ .bus = .i2c_sens, .name = "Capacitive Touch Controller", .mpn = "TT21100-56LQI44", .address_7bit = addr.tt21100, .bus_voltage_mv = 1800, .power_domain = "VDD_TOUCH_1V8", .power_gated = true, .enable_signal = "TP_PWR_EN", .isolator = "TI PCA9306DCUR (U304)" },
    .{ .bus = .i2c_sens, .name = "USB Audio Bridge Control Target", .mpn = "XU316-1024-QF60B-C24", .address_7bit = addr.xu316_ctrl, .bus_voltage_mv = 3300, .power_domain = "+3V3_AUDIO_DIG", .power_gated = true, .enable_signal = "AUDIO_DIG_EN", .isolator = "TI PCA9306DCUR (U404)" },
    .{ .bus = .i2c_sens, .name = "Ambient Light Sensor", .mpn = "OPT4001DTSR", .address_7bit = addr.opt4001, .bus_voltage_mv = 3300, .power_domain = "+3V3_MCU", .power_gated = false },
    .{ .bus = .i2c_sens, .name = "Stereo Reference Audio DAC", .mpn = "ES9039Q2M", .address_7bit = addr.es9039q2m, .bus_voltage_mv = 3300, .power_domain = "+3V3_AUDIO_DIG / +3V3_DAC_AVCC", .power_gated = true, .enable_signal = "AUDIO_DIG_EN", .isolator = "TI PCA9306DCUR (U404 + U424)" },
    .{ .bus = .i2c_sens, .name = "2-Ch 120dB Audio ADC", .mpn = "TLV320ADC5120IRTER", .address_7bit = addr.tlv320adc5120, .alt_address_7bit = addr.tlv320adc5120_alt, .bus_voltage_mv = 3300, .power_domain = "+3V3_AUDIO_DIG", .power_gated = true, .enable_signal = "AUDIO_DIG_EN", .isolator = "TI PCA9306DCUR (U404)" },
    .{ .bus = .iic1_cam, .name = "Rear 12MP PDAF Camera Sensor", .mpn = "Sony IMX708 (RPi Cam 3 SC1223)", .address_7bit = addr.imx708, .bus_voltage_mv = 1800, .power_domain = "CAM_3V3 (onboard 1.8V LDO)", .power_gated = true, .enable_signal = "CAM_PWR_EN", .isolator = "TI PCA9306DCUR (U328)" },
    .{ .bus = .iic1_cam, .name = "Rear Camera VCM Autofocus Actuator", .mpn = "Dongwoon DW9807", .address_7bit = addr.dw9807_vcm, .bus_voltage_mv = 1800, .power_domain = "CAM_3V3 (onboard 1.8V/2.8V LDO)", .power_gated = true, .enable_signal = "CAM_PWR_EN", .isolator = "TI PCA9306DCUR (U328)" },
    .{ .bus = .i2c_pdb_local, .name = "TPS25751 Port B Patch EEPROM (U202B)", .mpn = "CAT24C512WI-GT3", .address_7bit = addr.cat24c512_port_b, .bus_voltage_mv = 3300, .power_domain = "U201B LDO_3V3", .power_gated = false },
};

pub fn isValid7BitAddress(address: u7) bool {
    return address >= 0x08 and address <= 0x77;
}

comptime {
    for (buses, 0..) |b, idx| {
        if (@backingInt(b.id) != idx) @compileError("i2c.buses order must match BusId enum");
    }
}

pub fn busSpec(id: BusId) BusSpec {
    return switch (id) {
        .i2c_pd_local => buses[0],
        .i2c_pwr => buses[1],
        .i2c_sens => buses[2],
        .iic1_cam => buses[3],
        .i2c_pdb_local => buses[4],
    };
}

pub fn findDevice(bus: BusId, address_7bit: u7) ?DeviceSpec {
    for (devices) |dev| {
        if (dev.bus == bus and dev.address_7bit == address_7bit) return dev;
    }
    return null;
}

pub fn countDevicesOnBus(bus: BusId) usize {
    var n: usize = 0;
    for (devices) |dev| {
        if (dev.bus == bus) n += 1;
    }
    return n;
}

test "i2c registry lookups match hardware buses and addresses" {
    try std.testing.expectEqual(@as(usize, 2), countDevicesOnBus(.i2c_pd_local));
    try std.testing.expectEqual(@as(usize, 6), countDevicesOnBus(.i2c_pwr));
    try std.testing.expectEqual(@as(usize, 6), countDevicesOnBus(.i2c_sens));
    try std.testing.expectEqual(@as(usize, 2), countDevicesOnBus(.iic1_cam));
    try std.testing.expectEqual(@as(usize, 1), countDevicesOnBus(.i2c_pdb_local));

    const pmic = findDevice(.i2c_pwr, addr.tps651851) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pmic.power_gated);
    const pmic_en = pmic.enable_signal orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("PERIPH_5V_EN", pmic_en);

    const chg = findDevice(.i2c_pd_local, addr.bq25798) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?BusId, .i2c_pwr), chg.proxy_via_bus);
    try std.testing.expectEqual(@as(?u7, addr.tps25751_port_a), chg.proxy_via_addr);

    const cam = findDevice(.iic1_cam, addr.imx708) orelse return error.TestUnexpectedResult;
    const cam_en = cam.enable_signal orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("CAM_PWR_EN", cam_en);
    try std.testing.expectEqual(@as(?DeviceSpec, null), findDevice(.iic1_cam, addr.legacy_ov5640_unpopulated));

    for ([_]BusId{ .i2c_pd_local, .i2c_pwr, .i2c_sens, .iic1_cam, .i2c_pdb_local }) |bid| {
        try std.testing.expectEqual(bid, busSpec(bid).id);
    }
}
