//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pull-down Quick-Toggles Shade for the Home Launcher:
//! dual warm/cool frontlight sliders, Wi-Fi & Bluetooth toggles,
//! audio output route switcher, and E-Ink refresh mode control.

const std = @import("std");

pub const AudioRoute = enum(u8) {
    se_3_5mm,
    bal_4_4mm,
    bluetooth,
    usb_dac,

    pub fn label(self: AudioRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm SE",
            .bal_4_4mm => "4.4mm BAL",
            .bluetooth => "Bluetooth",
            .usb_dac => "USB-DAC",
        };
    }

    pub fn next(self: AudioRoute) AudioRoute {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const RefreshMode = enum(u8) {
    gc16,
    gc4,
    du,
    a2,

    pub fn label(self: RefreshMode) []const u8 {
        return switch (self) {
            .gc16 => "GC16",
            .gc4 => "GC4",
            .du => "DU",
            .a2 => "A2",
        };
    }

    pub fn next(self: RefreshMode) RefreshMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const FrontlightPreset = enum(u8) {
    off,
    night_warm,
    reading_balanced,
    daylight_cool,
};

pub const QuickShade = struct {
    open: bool = false,
    frontlight_warm_pct: u8 = 30,
    frontlight_cool_pct: u8 = 30,
    wifi_enabled: bool = false,
    bt_enabled: bool = false,
    audio_route: AudioRoute = .se_3_5mm,
    desktop_amp_active: bool = false,
    refresh_mode: RefreshMode = .gc16,
    manual_gc16_requested: bool = false,

    pub fn init() QuickShade {
        return .{};
    }

    pub fn setOpen(self: *QuickShade, visible: bool) void {
        self.open = visible;
    }

    pub fn toggleOpen(self: *QuickShade) void {
        self.open = !self.open;
    }

    pub fn setWarmPct(self: *QuickShade, pct: u8) void {
        self.frontlight_warm_pct = @min(pct, 100);
    }

    pub fn setCoolPct(self: *QuickShade, pct: u8) void {
        self.frontlight_cool_pct = @min(pct, 100);
    }

    pub fn stepWarm(self: *QuickShade, delta: i8) void {
        const next_val: i16 = @as(i16, self.frontlight_warm_pct) + delta;
        self.frontlight_warm_pct = @intCast(std.math.clamp(next_val, 0, 100));
    }

    pub fn stepCool(self: *QuickShade, delta: i8) void {
        const next_val: i16 = @as(i16, self.frontlight_cool_pct) + delta;
        self.frontlight_cool_pct = @intCast(std.math.clamp(next_val, 0, 100));
    }

    pub fn applyFrontlightPreset(self: *QuickShade, preset: FrontlightPreset) void {
        switch (preset) {
            .off => {
                self.frontlight_warm_pct = 0;
                self.frontlight_cool_pct = 0;
            },
            .night_warm => {
                self.frontlight_warm_pct = 45;
                self.frontlight_cool_pct = 5;
            },
            .reading_balanced => {
                self.frontlight_warm_pct = 40;
                self.frontlight_cool_pct = 40;
            },
            .daylight_cool => {
                self.frontlight_warm_pct = 15;
                self.frontlight_cool_pct = 75;
            },
        }
    }

    pub fn toggleWifi(self: *QuickShade) void {
        self.wifi_enabled = !self.wifi_enabled;
    }

    pub fn toggleBt(self: *QuickShade) void {
        self.bt_enabled = !self.bt_enabled;
    }

    pub fn cycleAudioRoute(self: *QuickShade) void {
        self.audio_route = self.audio_route.next();
        if (self.audio_route != .bal_4_4mm) {
            self.desktop_amp_active = false;
        }
    }

    pub fn cycleRefreshMode(self: *QuickShade) void {
        self.refresh_mode = self.refresh_mode.next();
    }

    pub fn requestFullRefresh(self: *QuickShade) void {
        self.manual_gc16_requested = true;
    }

    pub fn consumeManualRefresh(self: *QuickShade) bool {
        const req = self.manual_gc16_requested;
        self.manual_gc16_requested = false;
        return req;
    }
};

test "quick toggles shade warm/cool sliders, presets, radios, audio route, and refresh mode" {
    var shade = QuickShade.init();
    shade.toggleOpen();
    try std.testing.expect(shade.open);

    shade.stepWarm(15);
    shade.stepCool(-50);
    try std.testing.expectEqual(@as(u8, 45), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 0), shade.frontlight_cool_pct);

    shade.applyFrontlightPreset(.night_warm);
    try std.testing.expectEqual(@as(u8, 45), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 5), shade.frontlight_cool_pct);

    shade.toggleWifi();
    shade.toggleBt();
    try std.testing.expect(shade.wifi_enabled);
    try std.testing.expect(shade.bt_enabled);

    shade.desktop_amp_active = true;
    shade.cycleAudioRoute(); // bal_4_4mm
    try std.testing.expectEqual(AudioRoute.bal_4_4mm, shade.audio_route);
    try std.testing.expect(shade.desktop_amp_active);
    shade.cycleAudioRoute(); // bluetooth clears desktop flag
    try std.testing.expectEqual(AudioRoute.bluetooth, shade.audio_route);
    try std.testing.expect(!shade.desktop_amp_active);

    shade.cycleRefreshMode();
    try std.testing.expectEqual(RefreshMode.gc4, shade.refresh_mode);
    shade.requestFullRefresh();
    try std.testing.expect(shade.consumeManualRefresh());
    try std.testing.expect(!shade.consumeManualRefresh());
}

test "quick_shade fault injection: frontlight slider clamping, desktop auto-clear, and one-shot refresh" {
    var shade = QuickShade.init();
    shade.setWarmPct(255);
    shade.setCoolPct(255);
    try std.testing.expectEqual(@as(u8, 100), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 100), shade.frontlight_cool_pct);
    shade.stepWarm(std.math.minInt(i8));
    shade.stepCool(std.math.minInt(i8));
    try std.testing.expectEqual(@as(u8, 0), shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 0), shade.frontlight_cool_pct);
    shade.stepWarm(std.math.maxInt(i8));
    try std.testing.expectEqual(@as(u8, 100), shade.frontlight_warm_pct);

    // Leaving 4.4mm BAL clears desktop_amp_active cleanly.
    shade.audio_route = .bal_4_4mm;
    shade.desktop_amp_active = true;
    shade.cycleAudioRoute();
    try std.testing.expectEqual(AudioRoute.bluetooth, shade.audio_route);
    try std.testing.expect(!shade.desktop_amp_active);

    // Manual full refresh is strictly one-shot.
    try std.testing.expect(!shade.consumeManualRefresh());
    shade.requestFullRefresh();
    try std.testing.expect(shade.consumeManualRefresh());
    try std.testing.expect(!shade.consumeManualRefresh());
}
