//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Audiophile DSP control state for the first-party DAP app:
//! 10-band ISO EQ with presets and custom editor, Bauer/Meier crossfeed,
//! loudness normalization, and 0.5 dB precision volume control with
//! output-route safety capping.

const std = @import("std");

pub const eq_band_count: usize = 10;
pub const eq_min_half_db: i8 = -24;
pub const eq_max_half_db: i8 = 24;

pub const eq_band_hz: [eq_band_count]u16 = .{
    31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000,
};

pub const EqPreset = enum(u8) {
    flat,
    reference,
    bass_boost,
    vocal,
    classical,
    jazz,
    rock,
    electronic,
    warm_tube,
    custom,

    pub fn label(self: EqPreset) []const u8 {
        return switch (self) {
            .flat => "Flat",
            .reference => "Reference",
            .bass_boost => "Bass Boost",
            .vocal => "Vocal",
            .classical => "Classical",
            .jazz => "Jazz",
            .rock => "Rock",
            .electronic => "Electronic",
            .warm_tube => "Warm Tube",
            .custom => "Custom",
        };
    }

    pub fn gainsHalfDb(self: EqPreset) [eq_band_count]i8 {
        return switch (self) {
            .flat => .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .reference => .{ 1, 1, 0, 0, 0, 0, 0, 1, 1, 0 },
            .bass_boost => .{ 8, 7, 5, 2, 0, 0, 0, 0, 1, 1 },
            .vocal => .{ -3, -2, 0, 2, 5, 6, 4, 2, 0, -2 },
            .classical => .{ 3, 2, 1, 0, 0, 0, 1, 2, 3, 4 },
            .jazz => .{ 3, 2, 1, 2, -1, -1, 0, 2, 3, 2 },
            .rock => .{ 5, 4, 2, 0, -2, -1, 2, 4, 5, 4 },
            .electronic => .{ 7, 6, 3, 0, -2, 0, 2, 4, 6, 5 },
            .warm_tube => .{ 4, 3, 2, 1, 0, 0, -1, -2, -3, -4 },
            .custom => .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        };
    }

    pub fn nextPreset(self: EqPreset) EqPreset {
        if (self == .custom) return .flat;
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 9));
    }
};

pub const CrossfeedMode = enum(u8) {
    off,
    subtle,
    medium,
    strong,

    pub fn label(self: CrossfeedMode) []const u8 {
        return switch (self) {
            .off => "Off",
            .subtle => "Subtle",
            .medium => "Medium",
            .strong => "Strong",
        };
    }

    pub fn next(self: CrossfeedMode) CrossfeedMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const LoudnessNorm = enum(u8) {
    off,
    replaygain_track,
    replaygain_album,
    ebu_r128,

    pub fn label(self: LoudnessNorm) []const u8 {
        return switch (self) {
            .off => "Off",
            .replaygain_track => "RG Track",
            .replaygain_album => "RG Album",
            .ebu_r128 => "EBU R128",
        };
    }

    pub fn next(self: LoudnessNorm) LoudnessNorm {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

/// 0.5 dB step volume controller matching ES9039Q2M attenuation scale.
/// Step 0 = -99.5 dB, Step 199 = 0.0 dB.
pub const VolumeControl = struct {
    pub const min_step: u8 = 0;
    pub const max_step: u8 = 199;
    pub const default_safe_step: u8 = 120;
    pub const se_route_cap_step: u8 = 155;

    step: u8 = default_safe_step,
    muted: bool = false,
    limit_step: u8 = max_step,

    pub fn init(initial_step: u8) VolumeControl {
        return .{ .step = @min(initial_step, max_step) };
    }

    pub fn stepUp(self: *VolumeControl, half_db_steps: u8) void {
        self.muted = false;
        const next_val: u16 = @as(u16, self.step) + @as(u16, half_db_steps);
        self.step = @intCast(@min(next_val, self.limit_step));
    }

    pub fn stepDown(self: *VolumeControl, half_db_steps: u8) void {
        if (self.step <= half_db_steps) {
            self.step = min_step;
        } else {
            self.step -= half_db_steps;
        }
    }

    pub fn setStep(self: *VolumeControl, target: u8) void {
        self.step = @min(target, self.limit_step);
    }

    pub fn setLimit(self: *VolumeControl, cap: u8) void {
        self.limit_step = @min(cap, max_step);
        if (self.step > self.limit_step) {
            self.step = self.limit_step;
        }
    }

    pub fn toggleMute(self: *VolumeControl) void {
        self.muted = !self.muted;
    }

    /// Attenuation in 0.5 dB units (0 = 0.0 dB, 199 = -99.5 dB).
    pub fn attenuationHalfDb(self: *const VolumeControl) u8 {
        if (self.muted) return max_step;
        return max_step -| self.step;
    }

    /// Signed deci-dB representation (e.g. -395 means -39.5 dB).
    pub fn deciDb(self: *const VolumeControl) i16 {
        const atten: i16 = @intCast(self.attenuationHalfDb());
        return -atten * 5;
    }

    pub fn formatDb(self: *const VolumeControl, out: []u8) []const u8 {
        if (self.muted) {
            return std.fmt.bufPrint(out, "MUTE", .{}) catch out[0..0];
        }
        const atten = self.attenuationHalfDb();
        const whole = atten / 2;
        const frac: u8 = if ((atten & 1) == 1) 5 else 0;
        if (atten == 0) {
            return std.fmt.bufPrint(out, "0.0 dB", .{}) catch out[0..0];
        }
        return std.fmt.bufPrint(out, "-{d}.{d} dB", .{ whole, frac }) catch out[0..0];
    }
};

pub const DspState = struct {
    eq_enabled: bool = true,
    preset: EqPreset = .flat,
    bands_half_db: [eq_band_count]i8 = @splat(0),
    selected_band: u8 = 0,
    crossfeed: CrossfeedMode = .off,
    loudness: LoudnessNorm = .off,
    preamp_half_db: i8 = 0,
    volume: VolumeControl = .{},

    pub fn init() DspState {
        return .{};
    }

    pub fn applyPreset(self: *DspState, preset: EqPreset) void {
        self.preset = preset;
        if (preset != .custom) {
            self.bands_half_db = preset.gainsHalfDb();
        }
        self.recomputePreamp();
    }

    pub fn setBandHalfDb(self: *DspState, band_idx: usize, half_db: i8) error{InvalidBand}!void {
        if (band_idx >= eq_band_count) return error.InvalidBand;
        self.bands_half_db[band_idx] = std.math.clamp(half_db, eq_min_half_db, eq_max_half_db);
        self.preset = .custom;
        self.recomputePreamp();
    }

    pub fn adjustSelectedBand(self: *DspState, delta_half_db: i8) void {
        const idx: usize = @min(self.selected_band, eq_band_count - 1);
        self.selected_band = @intCast(idx);
        const cur: i16 = self.bands_half_db[idx];
        const next_val: i16 = cur + delta_half_db;
        self.bands_half_db[idx] = @intCast(std.math.clamp(next_val, eq_min_half_db, eq_max_half_db));
        self.preset = .custom;
        self.recomputePreamp();
    }

    pub fn selectNextBand(self: *DspState) void {
        self.selected_band = @intCast((@as(usize, self.selected_band) + 1) % eq_band_count);
    }

    pub fn selectPrevBand(self: *DspState) void {
        self.selected_band = @intCast((@as(usize, self.selected_band) + eq_band_count - 1) % eq_band_count);
    }

    pub fn toggleEq(self: *DspState) void {
        self.eq_enabled = !self.eq_enabled;
        self.recomputePreamp();
    }

    pub fn cycleCrossfeed(self: *DspState) void {
        self.crossfeed = self.crossfeed.next();
    }

    pub fn cycleLoudness(self: *DspState) void {
        self.loudness = self.loudness.next();
    }

    pub fn resetEqFlat(self: *DspState) void {
        self.applyPreset(.flat);
    }

    fn recomputePreamp(self: *DspState) void {
        if (!self.eq_enabled) {
            self.preamp_half_db = 0;
            return;
        }
        var max_boost: i8 = 0;
        for (self.bands_half_db) |g| {
            if (g > max_boost) max_boost = g;
        }
        self.preamp_half_db = -max_boost;
    }
};

test "10-band eq presets, custom clamping, preamp headroom, crossfeed, and 0.5 dB volume" {
    var dsp = DspState.init();
    dsp.applyPreset(.bass_boost);
    try std.testing.expectEqual(@as(i8, 8), dsp.bands_half_db[0]);
    try std.testing.expectEqual(@as(i8, -8), dsp.preamp_half_db);

    try dsp.setBandHalfDb(5, 40);
    try std.testing.expectEqual(EqPreset.custom, dsp.preset);
    try std.testing.expectEqual(eq_max_half_db, dsp.bands_half_db[5]);
    try std.testing.expectEqual(@as(i8, -24), dsp.preamp_half_db);
    try std.testing.expectError(error.InvalidBand, dsp.setBandHalfDb(10, 0));

    dsp.selectNextBand();
    try std.testing.expectEqual(@as(u8, 1), dsp.selected_band);
    dsp.adjustSelectedBand(-35);
    try std.testing.expectEqual(eq_min_half_db, dsp.bands_half_db[1]);

    dsp.toggleEq();
    try std.testing.expect(!dsp.eq_enabled);
    try std.testing.expectEqual(@as(i8, 0), dsp.preamp_half_db);

    dsp.cycleCrossfeed();
    try std.testing.expectEqual(CrossfeedMode.subtle, dsp.crossfeed);
    dsp.cycleLoudness();
    try std.testing.expectEqual(LoudnessNorm.replaygain_track, dsp.loudness);

    var buf: [16]u8 = undefined;
    dsp.volume.setStep(199);
    try std.testing.expectEqualStrings("0.0 dB", dsp.volume.formatDb(&buf));
    dsp.volume.stepDown(1);
    try std.testing.expectEqualStrings("-0.5 dB", dsp.volume.formatDb(&buf));
    try std.testing.expectEqual(@as(i16, -5), dsp.volume.deciDb());
    dsp.volume.setLimit(VolumeControl.se_route_cap_step);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, dsp.volume.step);
    dsp.volume.toggleMute();
    try std.testing.expectEqualStrings("MUTE", dsp.volume.formatDb(&buf));
    dsp.volume.stepUp(1);
    try std.testing.expect(!dsp.volume.muted);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, dsp.volume.step);
}

test "dap dsp fault injection: volume underflow/limit, invalid band, preset wrap, and tiny format buffer" {
    // Corrupt out-of-range volume step must not underflow attenuationHalfDb.
    var vol = VolumeControl{ .step = 250 };
    try std.testing.expectEqual(@as(u8, 0), vol.attenuationHalfDb());
    try std.testing.expectEqual(@as(i16, 0), vol.deciDb());
    vol.setLimit(VolumeControl.se_route_cap_step);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, vol.step);
    vol.stepUp(255);
    try std.testing.expectEqual(VolumeControl.se_route_cap_step, vol.step);
    vol.stepDown(255);
    try std.testing.expectEqual(VolumeControl.min_step, vol.step);
    var tiny_buf: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), vol.formatDb(&tiny_buf).len);

    // Out-of-range band index rejected on setBandHalfDb and clamped on adjustSelectedBand.
    var dsp = DspState.init();
    try std.testing.expectError(error.InvalidBand, dsp.setBandHalfDb(eq_band_count, 4));
    dsp.selected_band = 255;
    dsp.adjustSelectedBand(std.math.maxInt(i8));
    try std.testing.expectEqual(@as(u8, eq_band_count - 1), dsp.selected_band);
    try std.testing.expectEqual(eq_max_half_db, dsp.bands_half_db[eq_band_count - 1]);
    try std.testing.expectEqual(@as(i8, -eq_max_half_db), dsp.preamp_half_db);
    dsp.adjustSelectedBand(std.math.minInt(i8));
    try std.testing.expectEqual(eq_min_half_db, dsp.bands_half_db[eq_band_count - 1]);

    // Cycling from custom preset wraps cleanly to flat.
    try std.testing.expectEqual(EqPreset.flat, EqPreset.custom.nextPreset());
    dsp.toggleEq();
    try std.testing.expectEqual(@as(i8, 0), dsp.preamp_half_db);
}
