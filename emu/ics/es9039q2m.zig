//! ESS ES9039Q2M virtual stereo reference DAC (`I2C_SENS` @ 0x48, isolated
//! via U404 + U424 PCA9306DCUR gated by `AUDIO_DIG_EN` & `AUDIO_AUX_EN`).
//!
//! Exposes sample rate, MCLK family (`45.1584 MHz` vs `49.152 MHz`), digital
//! filter shape, per-channel half-dB volume, mute state, and DAC telemetry.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x48;
pub const default_chip_id: u8 = 0x39;

pub const reg = struct {
    pub const sys_config: u8 = 0x00;
    pub const sys_mode_config: u8 = 0x01;
    pub const dac_clock_config: u8 = 0x02;
    pub const master_clock_config: u8 = 0x03;
    pub const input_select: u8 = 0x39;
    pub const tdm_config: u8 = 0x3A;
    pub const volume_ch1: u8 = 0x4A;
    pub const volume_ch2: u8 = 0x4B;
    pub const dac_mute: u8 = 0x56;
    pub const filter_shape: u8 = 0x58;
    pub const automute_enable: u8 = 0x5A;
    pub const status_read: u8 = 0xE0;
    pub const chip_id: u8 = 0xE1;
};

pub const FilterShape = enum(u3) {
    minimum_phase = 0,
    linear_phase_fast_apodizing = 1,
    linear_phase_fast = 2,
    linear_phase_fast_low_ripple = 3,
    linear_phase_slow = 4,
    minimum_phase_fast = 5,
    minimum_phase_slow = 6,
    minimum_phase_slow_low_dispersion = 7,

    pub fn label(self: FilterShape) []const u8 {
        return switch (self) {
            .minimum_phase => "minimum_phase",
            .linear_phase_fast_apodizing => "linear_phase_fast_apodizing",
            .linear_phase_fast => "linear_phase_fast",
            .linear_phase_fast_low_ripple => "linear_phase_fast_low_ripple",
            .linear_phase_slow => "linear_phase_slow",
            .minimum_phase_fast => "minimum_phase_fast",
            .minimum_phase_slow => "minimum_phase_slow",
            .minimum_phase_slow_low_dispersion => "minimum_phase_slow_low_dispersion",
        };
    }
};

pub const InputFormat = enum(u2) {
    i2s = 0,
    left_justified = 1,
    dsd = 2,
    dop = 3,
};

pub const MclkFamily = enum(u1) {
    family_44k1 = 0,
    family_48k = 1,
};

pub const Telemetry = struct {
    powered: bool,
    dac_enabled: bool,
    mclk_hz: u32,
    sample_rate_hz: u32,
    bit_depth: u8,
    input_format: InputFormat,
    filter: FilterShape,
    volume_ch1_half_db: i16,
    volume_ch2_half_db: i16,
    ch1_muted: bool,
    ch2_muted: bool,
    all_muted: bool,
    automute_enabled: bool,
};

pub const Es9039q2m = struct {
    audio_dig_en: bool = true,
    audio_aux_en: bool = true,
    mclk_family: MclkFamily = .family_48k,

    reg_sys_config: u8 = 0x00,
    reg_sys_mode: u8 = 0x00,
    reg_dac_clock: u8 = 15,
    reg_master_clock: u8 = 0x00,
    reg_input_select: u8 = 0x00,
    reg_tdm_config: u8 = 0x00,
    reg_vol_ch1: u8 = 0x40,
    reg_vol_ch2: u8 = 0x40,
    reg_mute: u8 = 0x03,
    reg_filter_shape: u8 = @backingInt(FilterShape.minimum_phase_fast),
    reg_automute: u8 = 0x01,

    reg_ptr: u8 = 0,
    override_sample_rate_hz: ?u32 = null,
    bit_depth: u8 = 32,

    pub fn setPowerRails(self: *Es9039q2m, audio_dig_en: bool, audio_aux_en: bool) void {
        self.audio_dig_en = audio_dig_en;
        self.audio_aux_en = audio_aux_en;
    }

    pub fn setMclkFamily(self: *Es9039q2m, family: MclkFamily) void {
        self.mclk_family = family;
    }

    pub fn setStreamSampleRateHz(self: *Es9039q2m, rate_hz: ?u32) void {
        self.override_sample_rate_hz = rate_hz;
    }

    pub fn isIsolated(self: *const Es9039q2m) bool {
        return !(self.audio_dig_en and self.audio_aux_en);
    }

    pub fn i2cAck(self: *const Es9039q2m) bool {
        return !self.isIsolated();
    }

    pub fn isMuted(self: *const Es9039q2m) bool {
        return (self.reg_mute & 0x03) == 0x03 or self.isIsolated();
    }

    pub fn sampleRateHz(self: *const Es9039q2m) u32 {
        if (self.override_sample_rate_hz) |sr| return sr;
        const base: u32 = switch (self.mclk_family) {
            .family_44k1 => 705_600,
            .family_48k => 768_000,
        };
        const div: u32 = @as(u32, self.reg_dac_clock & 0x3F) + 1;
        return base / div;
    }

    pub fn i2cWrite(self: *Es9039q2m, data: []const u8) i2c.I2cError!void {
        if (self.isIsolated()) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |byte, idx| {
            const target: u8 = base_reg +% @as(u8, @truncate(idx));
            self.writeReg(target, byte);
        }
    }

    pub fn i2cRead(self: *Es9039q2m, out: []u8) i2c.I2cError!usize {
        if (self.isIsolated()) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = self.readReg(target);
        }
        return out.len;
    }

    fn writeReg(self: *Es9039q2m, addr: u8, val: u8) void {
        switch (addr) {
            reg.sys_config => {
                if ((val & 0x80) != 0) {
                    const dig = self.audio_dig_en;
                    const aux = self.audio_aux_en;
                    const fam = self.mclk_family;
                    self.* = .{
                        .audio_dig_en = dig,
                        .audio_aux_en = aux,
                        .mclk_family = fam,
                    };
                    return;
                }
                self.reg_sys_config = val;
            },
            reg.sys_mode_config => self.reg_sys_mode = val,
            reg.dac_clock_config => self.reg_dac_clock = val,
            reg.master_clock_config => self.reg_master_clock = val,
            reg.input_select => self.reg_input_select = val,
            reg.tdm_config => self.reg_tdm_config = val,
            reg.volume_ch1 => self.reg_vol_ch1 = val,
            reg.volume_ch2 => self.reg_vol_ch2 = val,
            reg.dac_mute => self.reg_mute = val & 0x03,
            reg.filter_shape => self.reg_filter_shape = val & 0x07,
            reg.automute_enable => self.reg_automute = val & 0x01,
            else => {},
        }
    }

    fn statusByte(self: *const Es9039q2m) u8 {
        if (self.isIsolated() or (self.reg_sys_config & 0x02) == 0) return 0x00;
        var st: u8 = 0x01; // status_locked_bit
        if ((self.reg_sys_mode & 0x02) != 0) st |= 0x08; // status_dsd_bit
        if ((self.reg_sys_mode & 0x04) != 0) st |= 0x10; // status_dop_bit
        return st;
    }

    fn readReg(self: *const Es9039q2m, addr: u8) u8 {
        return switch (addr) {
            reg.sys_config => self.reg_sys_config,
            reg.sys_mode_config => self.reg_sys_mode,
            reg.dac_clock_config => self.reg_dac_clock,
            reg.master_clock_config => self.reg_master_clock,
            reg.input_select => self.reg_input_select,
            reg.tdm_config => self.reg_tdm_config,
            reg.volume_ch1 => self.reg_vol_ch1,
            reg.volume_ch2 => self.reg_vol_ch2,
            reg.dac_mute => self.reg_mute,
            reg.filter_shape => self.reg_filter_shape,
            reg.automute_enable => self.reg_automute,
            reg.status_read => self.statusByte(),
            reg.chip_id => default_chip_id,
            else => 0x00,
        };
    }

    pub fn telemetry(self: *const Es9039q2m) Telemetry {
        return .{
            .powered = !self.isIsolated(),
            .dac_enabled = !self.isIsolated() and ((self.reg_sys_config & 0x02) != 0),
            .mclk_hz = switch (self.mclk_family) {
                .family_44k1 => 45_158_400,
                .family_48k => 49_152_000,
            },
            .sample_rate_hz = self.sampleRateHz(),
            .bit_depth = self.bit_depth,
            .input_format = @fromBackingInt(@intCast(@as(u2, @truncate(self.reg_input_select & 0x03)))),
            .filter = @fromBackingInt(@intCast(@as(u3, @truncate(self.reg_filter_shape & 0x07)))),
            .volume_ch1_half_db = -@as(i16, self.reg_vol_ch1),
            .volume_ch2_half_db = -@as(i16, self.reg_vol_ch2),
            .ch1_muted = (self.reg_mute & 0x01) != 0,
            .ch2_muted = (self.reg_mute & 0x02) != 0,
            .all_muted = self.isMuted(),
            .automute_enabled = (self.reg_automute & 0x01) != 0,
        };
    }
};

test "ES9039Q2M exposes sample rate, filter, volume, mute and isolator gating" {
    var dac = Es9039q2m{};
    dac.setPowerRails(false, true);
    try std.testing.expect(!dac.i2cAck());
    try std.testing.expectError(error.BusIsolated, dac.i2cWrite(&.{reg.chip_id}));

    dac.setPowerRails(true, true);
    dac.setMclkFamily(.family_44k1);
    try dac.i2cWrite(&.{ reg.sys_config, 0x02 });
    try dac.i2cWrite(&.{ reg.dac_clock_config, 3 });
    try dac.i2cWrite(&.{ reg.filter_shape, @backingInt(FilterShape.linear_phase_fast_apodizing) });
    try dac.i2cWrite(&.{ reg.volume_ch1, 20, 22 });
    try dac.i2cWrite(&.{ reg.dac_mute, 0x00 });

    const t = dac.telemetry();
    try std.testing.expect(t.dac_enabled);
    try std.testing.expectEqual(@as(u32, 45_158_400), t.mclk_hz);
    try std.testing.expectEqual(@as(u32, 176_400), t.sample_rate_hz);
    try std.testing.expectEqual(FilterShape.linear_phase_fast_apodizing, t.filter);
    try std.testing.expectEqual(@as(i16, -20), t.volume_ch1_half_db);
    try std.testing.expectEqual(@as(i16, -22), t.volume_ch2_half_db);
    try std.testing.expect(!t.all_muted);
}

test "ES9039Q2M burst soft-reset preserves pointer/rails, partial rail isolation, and DSD/DoP lock status" {
    var dac = Es9039q2m{};

    // Partial rail loss (only one of AUDIO_DIG_EN / AUDIO_AUX_EN high) must isolate I2C.
    dac.setPowerRails(true, false);
    try std.testing.expect(dac.isIsolated());
    try std.testing.expectError(error.BusIsolated, dac.i2cWrite(&.{ reg.sys_config, 0x02 }));
    var st: [1]u8 = undefined;
    try std.testing.expectError(error.BusIsolated, dac.i2cRead(&st));

    dac.setPowerRails(true, true);
    dac.setMclkFamily(.family_44k1);
    try std.testing.expectError(error.InvalidLength, dac.i2cWrite(&.{}));

    // Burst write across SYS_CONFIG (soft reset 0x80) into SYS_MODE_CONFIG (0x01 = DSD 0x02).
    try dac.i2cWrite(&.{ reg.sys_config, 0x80, 0x02 });
    try std.testing.expectEqual(MclkFamily.family_44k1, dac.mclk_family);
    try std.testing.expectEqual(@as(u8, 0x02), dac.reg_sys_mode);

    // Enable DAC (0x02) -> STATUS (0xE0) reports locked + DSD bit (0x09).
    try dac.i2cWrite(&.{ reg.sys_config, 0x02 });
    try dac.i2cWrite(&.{reg.status_read});
    _ = try dac.i2cRead(&st);
    try std.testing.expectEqual(@as(u8, 0x09), st[0]);

    // Invalid register reads 0x00.
    try dac.i2cWrite(&.{0xDF});
    _ = try dac.i2cRead(&st);
    try std.testing.expectEqual(@as(u8, 0x00), st[0]);
}
