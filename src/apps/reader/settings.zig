//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! E-Reader typography, margins, frontlight presets, E-Ink GC16 cadence, and
//! default reading-direction settings with CRC-32 binary persistence.

const std = @import("std");

pub const DISPLAY_WIDTH_PX: u16 = 1072;
pub const DISPLAY_HEIGHT_PX: u16 = 1448;

pub const MIN_FONT_SIZE_PT: u8 = 8;
pub const MAX_FONT_SIZE_PT: u8 = 48;
pub const DEFAULT_FONT_SIZE_PT: u8 = 16;

pub const MIN_MARGIN_PX: u16 = 0;
pub const MAX_MARGIN_PX: u16 = 120;
pub const DEFAULT_MARGIN_H_PX: u16 = 48;
pub const DEFAULT_MARGIN_V_PX: u16 = 56;

pub const MIN_LINE_SPACING_PCT: u16 = 100;
pub const MAX_LINE_SPACING_PCT: u16 = 220;
pub const DEFAULT_LINE_SPACING_PCT: u16 = 135;

pub const MAX_GC16_CADENCE: u8 = 30;
pub const DEFAULT_GC16_CADENCE: u8 = 6;

pub const SETTINGS_MAGIC = [4]u8{ 'E', 'R', 'S', 'T' };
pub const SETTINGS_VERSION: u16 = 1;
pub const ENCODED_LEN: usize = 32;

pub const SettingsError = error{
    BufferTooSmall,
    InvalidMagic,
    UnsupportedVersion,
    ChecksumMismatch,
    InvalidEnumValue,
};

pub const FontFamily = enum(u8) {
    serif = 0,
    sans_serif = 1,
    monospace = 2,
    dyslexic = 3,
    cjk_mincho = 4,

    pub fn label(self: FontFamily) []const u8 {
        return switch (self) {
            .serif => "Serif",
            .sans_serif => "Sans",
            .monospace => "Mono",
            .dyslexic => "OpenDyslexic",
            .cjk_mincho => "Mincho",
        };
    }

    pub fn fromByte(b: u8) SettingsError!FontFamily {
        return switch (b) {
            0 => .serif,
            1 => .sans_serif,
            2 => .monospace,
            3 => .dyslexic,
            4 => .cjk_mincho,
            else => error.InvalidEnumValue,
        };
    }
};

pub const FrontlightPreset = enum(u8) {
    off = 0,
    daylight = 1,
    reading_warm = 2,
    night_amber = 3,
    bright_cool = 4,
    custom = 5,

    pub fn label(self: FrontlightPreset) []const u8 {
        return switch (self) {
            .off => "Off",
            .daylight => "Daylight",
            .reading_warm => "Warm Reading",
            .night_amber => "Night Amber",
            .bright_cool => "Bright Cool",
            .custom => "Custom",
        };
    }

    pub fn fromByte(b: u8) SettingsError!FrontlightPreset {
        return switch (b) {
            0 => .off,
            1 => .daylight,
            2 => .reading_warm,
            3 => .night_amber,
            4 => .bright_cool,
            5 => .custom,
            else => error.InvalidEnumValue,
        };
    }
};

pub const TapZoneLayout = enum(u8) {
    standard = 0,
    left_handed = 1,
    one_hand_right = 2,
    edges_only = 3,

    pub fn fromByte(b: u8) SettingsError!TapZoneLayout {
        return switch (b) {
            0 => .standard,
            1 => .left_handed,
            2 => .one_hand_right,
            3 => .edges_only,
            else => error.InvalidEnumValue,
        };
    }
};

pub const Margins = struct {
    top: u16 = DEFAULT_MARGIN_V_PX,
    bottom: u16 = DEFAULT_MARGIN_V_PX,
    left: u16 = DEFAULT_MARGIN_H_PX,
    right: u16 = DEFAULT_MARGIN_H_PX,

    pub fn clamped(self: Margins) Margins {
        return .{
            .top = std.math.clamp(self.top, MIN_MARGIN_PX, MAX_MARGIN_PX),
            .bottom = std.math.clamp(self.bottom, MIN_MARGIN_PX, MAX_MARGIN_PX),
            .left = std.math.clamp(self.left, MIN_MARGIN_PX, MAX_MARGIN_PX),
            .right = std.math.clamp(self.right, MIN_MARGIN_PX, MAX_MARGIN_PX),
        };
    }

    pub fn contentWidth(self: Margins, viewport_w: u16) u16 {
        const c = self.clamped();
        const used: u32 = @as(u32, c.left) + @as(u32, c.right);
        if (used >= viewport_w) return 1;
        return @intCast(@as(u32, viewport_w) - used);
    }

    pub fn contentHeight(self: Margins, viewport_h: u16) u16 {
        const c = self.clamped();
        const used: u32 = @as(u32, c.top) + @as(u32, c.bottom);
        if (used >= viewport_h) return 1;
        return @intCast(@as(u32, viewport_h) - used);
    }
};

pub const FrontlightMix = struct {
    cool_duty: u16,
    warm_duty: u16,
};

pub const FrontlightState = struct {
    preset: FrontlightPreset = .reading_warm,
    brightness_pct: u8 = 45,
    warmth_pct: u8 = 55,

    pub fn applyPreset(self: *FrontlightState, preset: FrontlightPreset) void {
        self.preset = preset;
        switch (preset) {
            .off => {
                self.brightness_pct = 0;
            },
            .daylight => {
                self.brightness_pct = 65;
                self.warmth_pct = 25;
            },
            .reading_warm => {
                self.brightness_pct = 45;
                self.warmth_pct = 55;
            },
            .night_amber => {
                self.brightness_pct = 18;
                self.warmth_pct = 90;
            },
            .bright_cool => {
                self.brightness_pct = 85;
                self.warmth_pct = 10;
            },
            .custom => {},
        }
    }

    pub fn setCustom(self: *FrontlightState, brightness_pct: u8, warmth_pct: u8) void {
        self.brightness_pct = @min(brightness_pct, 100);
        self.warmth_pct = @min(warmth_pct, 100);
        self.preset = if (self.brightness_pct == 0) .off else .custom;
    }

    pub fn adjustBrightness(self: *FrontlightState, delta: i8) void {
        const next: i16 = @as(i16, self.brightness_pct) + @as(i16, delta);
        self.brightness_pct = @intCast(std.math.clamp(next, 0, 100));
        self.preset = if (self.brightness_pct == 0) .off else .custom;
    }

    pub fn adjustWarmth(self: *FrontlightState, delta: i8) void {
        const next: i16 = @as(i16, self.warmth_pct) + @as(i16, delta);
        self.warmth_pct = @intCast(std.math.clamp(next, 0, 100));
        if (self.brightness_pct > 0) self.preset = .custom;
    }

    /// Computes gamma-shaped cool/warm PWM duty values in 0..65535 for TPS61165.
    pub fn computeDuty(self: FrontlightState) FrontlightMix {
        const b: u32 = @min(self.brightness_pct, 100);
        if (b == 0) return .{ .cool_duty = 0, .warm_duty = 0 };
        const w: u32 = @min(self.warmth_pct, 100);
        const c: u32 = 100 - w;
        const total_duty: u32 = (b * b * 65535) / 10000;
        const warm_duty: u16 = @intCast((total_duty * w) / 100);
        const cool_duty: u16 = @intCast((total_duty * c) / 100);
        return .{ .cool_duty = cool_duty, .warm_duty = warm_duty };
    }
};

pub const ReaderSettings = struct {
    font_family: FontFamily = .serif,
    font_size_pt: u8 = DEFAULT_FONT_SIZE_PT,
    margins: Margins = .{},
    line_spacing_pct: u16 = DEFAULT_LINE_SPACING_PCT,
    frontlight: FrontlightState = .{},
    gc16_cadence: u8 = DEFAULT_GC16_CADENCE,
    rtl_default: bool = false,
    tap_zone_layout: TapZoneLayout = .standard,
    justify_text: bool = true,
    show_progress_bar: bool = true,
    show_clock_in_footer: bool = true,
    auto_crop_margins: bool = false,
    fast_du_turns: bool = true,
    a2_for_scroll: bool = true,

    pub fn defaults() ReaderSettings {
        return .{};
    }

    pub fn normalize(self: *ReaderSettings) void {
        self.font_size_pt = std.math.clamp(self.font_size_pt, MIN_FONT_SIZE_PT, MAX_FONT_SIZE_PT);
        self.margins = self.margins.clamped();
        self.line_spacing_pct = std.math.clamp(self.line_spacing_pct, MIN_LINE_SPACING_PCT, MAX_LINE_SPACING_PCT);
        self.frontlight.brightness_pct = @min(self.frontlight.brightness_pct, 100);
        self.frontlight.warmth_pct = @min(self.frontlight.warmth_pct, 100);
        self.gc16_cadence = @min(self.gc16_cadence, MAX_GC16_CADENCE);
    }

    pub fn stepFontSize(self: *ReaderSettings, delta_pt: i8) void {
        const next: i16 = @as(i16, self.font_size_pt) + @as(i16, delta_pt);
        self.font_size_pt = @intCast(std.math.clamp(next, MIN_FONT_SIZE_PT, MAX_FONT_SIZE_PT));
    }

    pub fn stepLineSpacing(self: *ReaderSettings, delta_pct: i16) void {
        const next: i32 = @as(i32, self.line_spacing_pct) + @as(i32, delta_pct);
        self.line_spacing_pct = @intCast(std.math.clamp(next, MIN_LINE_SPACING_PCT, MAX_LINE_SPACING_PCT));
    }

    pub fn setUniformMargins(self: *ReaderSettings, px: u16) void {
        const clamped = std.math.clamp(px, MIN_MARGIN_PX, MAX_MARGIN_PX);
        self.margins = .{ .top = clamped, .bottom = clamped, .left = clamped, .right = clamped };
    }

    pub fn setGc16Cadence(self: *ReaderSettings, cadence: u8) void {
        self.gc16_cadence = @min(cadence, MAX_GC16_CADENCE);
    }

    /// Returns true if a GC16 full refresh should fire after `pages_since_gc16` fast turns.
    pub fn shouldTriggerGc16(self: ReaderSettings, pages_since_gc16: u16) bool {
        if (self.gc16_cadence == 0) return true;
        return pages_since_gc16 >= self.gc16_cadence;
    }

    pub fn encode(self: ReaderSettings, out: []u8) SettingsError!usize {
        if (out.len < ENCODED_LEN) return error.BufferTooSmall;
        var norm = self;
        norm.normalize();

        @memset(out[0..ENCODED_LEN], 0);
        @memcpy(out[0..4], &SETTINGS_MAGIC);
        std.mem.writeInt(u16, out[4..6], SETTINGS_VERSION, .little);
        out[6] = @backingInt(norm.font_family);
        out[7] = norm.font_size_pt;
        std.mem.writeInt(u16, out[8..10], norm.margins.top, .little);
        std.mem.writeInt(u16, out[10..12], norm.margins.bottom, .little);
        std.mem.writeInt(u16, out[12..14], norm.margins.left, .little);
        std.mem.writeInt(u16, out[14..16], norm.margins.right, .little);
        std.mem.writeInt(u16, out[16..18], norm.line_spacing_pct, .little);
        out[18] = @backingInt(norm.frontlight.preset);
        out[19] = norm.frontlight.brightness_pct;
        out[20] = norm.frontlight.warmth_pct;
        out[21] = norm.gc16_cadence;
        out[22] = @backingInt(norm.tap_zone_layout);
        var flags: u8 = 0;
        if (norm.rtl_default) flags |= 1 << 0;
        if (norm.justify_text) flags |= 1 << 1;
        if (norm.show_progress_bar) flags |= 1 << 2;
        if (norm.show_clock_in_footer) flags |= 1 << 3;
        if (norm.auto_crop_margins) flags |= 1 << 4;
        if (norm.fast_du_turns) flags |= 1 << 5;
        if (norm.a2_for_scroll) flags |= 1 << 6;
        out[23] = flags;

        const crc = ieeeCrc32(out[0..28]);
        std.mem.writeInt(u32, out[28..32], crc, .little);
        return ENCODED_LEN;
    }

    pub fn decode(data: []const u8) SettingsError!ReaderSettings {
        if (data.len < ENCODED_LEN) return error.BufferTooSmall;
        if (!std.mem.eql(u8, data[0..4], &SETTINGS_MAGIC)) return error.InvalidMagic;
        const ver = std.mem.readInt(u16, data[4..6], .little);
        if (ver != SETTINGS_VERSION) return error.UnsupportedVersion;
        const expected_crc = std.mem.readInt(u32, data[28..32], .little);
        if (ieeeCrc32(data[0..28]) != expected_crc) return error.ChecksumMismatch;

        const flags = data[23];
        var s = ReaderSettings{
            .font_family = try FontFamily.fromByte(data[6]),
            .font_size_pt = data[7],
            .margins = .{
                .top = std.mem.readInt(u16, data[8..10], .little),
                .bottom = std.mem.readInt(u16, data[10..12], .little),
                .left = std.mem.readInt(u16, data[12..14], .little),
                .right = std.mem.readInt(u16, data[14..16], .little),
            },
            .line_spacing_pct = std.mem.readInt(u16, data[16..18], .little),
            .frontlight = .{
                .preset = try FrontlightPreset.fromByte(data[18]),
                .brightness_pct = data[19],
                .warmth_pct = data[20],
            },
            .gc16_cadence = data[21],
            .tap_zone_layout = try TapZoneLayout.fromByte(data[22]),
            .rtl_default = (flags & (1 << 0)) != 0,
            .justify_text = (flags & (1 << 1)) != 0,
            .show_progress_bar = (flags & (1 << 2)) != 0,
            .show_clock_in_footer = (flags & (1 << 3)) != 0,
            .auto_crop_margins = (flags & (1 << 4)) != 0,
            .fast_du_turns = (flags & (1 << 5)) != 0,
            .a2_for_scroll = (flags & (1 << 6)) != 0,
        };
        s.normalize();
        return s;
    }
};

fn ieeeCrc32(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (bytes) |b| {
        crc ^= @as(u32, b);
        for (0..8) |_| {
            const mask: u32 = if ((crc & 1) != 0) 0xEDB8_8320 else 0;
            crc = (crc >> 1) ^ mask;
        }
    }
    return ~crc;
}

test "settings defaults and clamping bounds" {
    var s = ReaderSettings.defaults();
    try std.testing.expectEqual(FontFamily.serif, s.font_family);
    try std.testing.expectEqual(@as(u8, 16), s.font_size_pt);
    try std.testing.expectEqual(@as(u16, 135), s.line_spacing_pct);
    try std.testing.expectEqual(@as(u8, 6), s.gc16_cadence);
    try std.testing.expect(!s.rtl_default);

    s.stepFontSize(100);
    try std.testing.expectEqual(MAX_FONT_SIZE_PT, s.font_size_pt);
    s.stepFontSize(-100);
    try std.testing.expectEqual(MIN_FONT_SIZE_PT, s.font_size_pt);

    s.stepLineSpacing(500);
    try std.testing.expectEqual(MAX_LINE_SPACING_PCT, s.line_spacing_pct);
    s.stepLineSpacing(-500);
    try std.testing.expectEqual(MIN_LINE_SPACING_PCT, s.line_spacing_pct);

    s.setUniformMargins(999);
    try std.testing.expectEqual(MAX_MARGIN_PX, s.margins.left);
    try std.testing.expectEqual(@as(u16, DISPLAY_WIDTH_PX - 2 * MAX_MARGIN_PX), s.margins.contentWidth(DISPLAY_WIDTH_PX));
    try std.testing.expectEqual(@as(u16, DISPLAY_HEIGHT_PX - 2 * MAX_MARGIN_PX), s.margins.contentHeight(DISPLAY_HEIGHT_PX));
}

test "frontlight presets and cool/warm PWM duty mixing" {
    var fl = FrontlightState{};
    fl.applyPreset(.off);
    try std.testing.expectEqual(@as(u16, 0), fl.computeDuty().cool_duty);
    try std.testing.expectEqual(@as(u16, 0), fl.computeDuty().warm_duty);

    fl.applyPreset(.night_amber);
    const night = fl.computeDuty();
    try std.testing.expect(night.warm_duty > night.cool_duty * 5);

    fl.applyPreset(.bright_cool);
    const cool = fl.computeDuty();
    try std.testing.expect(cool.cool_duty > cool.warm_duty * 5);

    fl.setCustom(100, 50);
    try std.testing.expectEqual(FrontlightPreset.custom, fl.preset);
    const half = fl.computeDuty();
    try std.testing.expectEqual(half.cool_duty, half.warm_duty);
    try std.testing.expect(half.cool_duty > 32000);
}

test "gc16 cadence trigger policy" {
    var s = ReaderSettings.defaults();
    s.setGc16Cadence(5);
    try std.testing.expect(!s.shouldTriggerGc16(0));
    try std.testing.expect(!s.shouldTriggerGc16(4));
    try std.testing.expect(s.shouldTriggerGc16(5));
    s.setGc16Cadence(0);
    try std.testing.expect(s.shouldTriggerGc16(0));
}

test "settings binary encode/decode round-trip and corruption detection" {
    const orig = ReaderSettings{
        .font_family = .cjk_mincho,
        .font_size_pt = 22,
        .margins = .{ .top = 40, .bottom = 44, .left = 36, .right = 36 },
        .line_spacing_pct = 150,
        .frontlight = .{ .preset = .night_amber, .brightness_pct = 20, .warmth_pct = 88 },
        .gc16_cadence = 10,
        .rtl_default = true,
        .tap_zone_layout = .one_hand_right,
        .justify_text = false,
        .show_progress_bar = true,
        .show_clock_in_footer = false,
        .auto_crop_margins = true,
        .fast_du_turns = true,
        .a2_for_scroll = false,
    };

    var buf: [ENCODED_LEN]u8 = undefined;
    const written = try orig.encode(&buf);
    try std.testing.expectEqual(ENCODED_LEN, written);

    const decoded = try ReaderSettings.decode(&buf);
    try std.testing.expectEqual(orig, decoded);

    buf[10] ^= 0x01;
    try std.testing.expectError(error.ChecksumMismatch, ReaderSettings.decode(&buf));

    buf[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, ReaderSettings.decode(&buf));

    try std.testing.expectError(error.BufferTooSmall, ReaderSettings.decode(buf[0..16]));
}

test "settings version, enum errors, and frontlight delta clamping" {
    var fl = FrontlightState{ .preset = .daylight, .brightness_pct = 95, .warmth_pct = 5 };
    fl.adjustBrightness(20);
    try std.testing.expectEqual(@as(u8, 100), fl.brightness_pct);
    try std.testing.expectEqual(FrontlightPreset.custom, fl.preset);
    fl.adjustBrightness(-120);
    try std.testing.expectEqual(@as(u8, 0), fl.brightness_pct);
    try std.testing.expectEqual(FrontlightPreset.off, fl.preset);
    fl.adjustWarmth(-50);
    try std.testing.expectEqual(@as(u8, 0), fl.warmth_pct);
    fl.adjustWarmth(127);
    try std.testing.expectEqual(@as(u8, 100), fl.warmth_pct);

    var buf: [ENCODED_LEN]u8 = undefined;
    _ = try ReaderSettings.defaults().encode(&buf);

    // Unsupported version
    std.mem.writeInt(u16, buf[4..6], 99, .little);
    try std.testing.expectError(error.UnsupportedVersion, ReaderSettings.decode(&buf));

    // Invalid enum with recomputed CRC
    _ = try ReaderSettings.defaults().encode(&buf);
    buf[6] = 250;
    std.mem.writeInt(u32, buf[28..32], ieeeCrc32(buf[0..28]), .little);
    try std.testing.expectError(error.InvalidEnumValue, ReaderSettings.decode(&buf));
}
