//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap touch hit-testing (top-edge QuickShade swipe, 2x2 core
//! cards, `.fwapp` strip, recent feed), Hall-effect sleep cover handler, and
//! 4-angle orientation rotation dispatcher matching `fw_drv_display.blit`.

const std = @import("std");
const launcher_app = @import("app.zig");

pub const TouchKind = enum(u8) { tap, drag, swipe_down, swipe_up };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const HitResult = enum(u8) {
    none,
    shade_opened,
    shade_closed,
    shade_warm_slider,
    shade_cool_slider,
    shade_toggle_tile,
    core_card_launch,
    fwapp_tile_launch,
    recent_item_launch,
};

/// Pixel-accurate touch controller matching `src/apps/launcher/render.zig`.
pub const TouchController = struct {
    pub fn handleTouch(app: *launcher_app.LauncherApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (vw == 0 or vh == 0) return .none;

        // Top-edge swipe down opens QuickShade
        if (!app.shade.open and input.kind == .swipe_down and input.y < 140) {
            app.handleAction(.shade_open);
            return .shade_opened;
        }

        if (app.shade.open) {
            if (input.kind == .swipe_up or (input.kind == .tap and input.y > 480)) {
                app.handleAction(.shade_close);
                return .shade_closed;
            }
            const sw: u16 = vw -| 268;
            if (sw > 0 and input.x >= 148) {
                const clamped_dx: u32 = @min(@as(u32, input.x - 148), @as(u32, sw));
                if (input.y +| 12 >= 148 and input.y <= 192) {
                    const pct: u8 = @intCast(@min((clamped_dx * 100) / sw, 100));
                    app.handleAction(.{ .shade_set_warm = pct });
                    return .shade_warm_slider;
                }
                if (input.y +| 12 >= 220 and input.y <= 264) {
                    const pct: u8 = @intCast(@min((clamped_dx * 100) / sw, 100));
                    app.handleAction(.{ .shade_set_cool = pct });
                    return .shade_cool_slider;
                }
            }
            if (input.kind == .tap and input.y >= 316 and input.y <= 420) {
                const slot = @min((@as(usize, input.x) * 4) / vw, 3);
                switch (slot) {
                    0 => app.handleAction(.shade_toggle_wifi),
                    1 => app.handleAction(.shade_toggle_bt),
                    2 => app.handleAction(.shade_cycle_audio_route),
                    else => app.handleAction(.shade_cycle_refresh_mode),
                }
                return .shade_toggle_tile;
            }
            return .none;
        }

        if (input.kind != .tap) return .none;

        // 2x2 Featured Core Cards: card_gap=28, card_w=(vw-84)/2, card_h=220, top=32
        const card_gap: u16 = 28;
        const card_w: u16 = (vw -| (card_gap * 3)) / 2;
        const card_h: u16 = 220;
        for (0..@min(app.reg.count, 4)) |i| {
            const col: u16 = @intCast(i % 2);
            const row: u16 = @intCast(i / 2);
            const cx: u16 = card_gap +| col *| (card_w +| card_gap);
            const cy: u16 = 32 +| row *| (card_h +| card_gap);
            if (input.x >= cx and input.x < cx +| card_w and input.y >= cy and input.y < cy +| card_h) {
                app.handleAction(.{ .select_tile_index = i });
                app.handleAction(.launch_selected);
                return .core_card_launch;
            }
        }

        // Third-party .fwapp 3-column strip: tile_y = 32 + 248*2 + 12 + 52 = 592, h=148
        const tile_w: u16 = (vw -| 112) / 3;
        const tile_y: u16 = 32 + (card_h + card_gap) * 2 + 64;
        if (input.y >= tile_y and input.y < tile_y + 148) {
            var slot_idx: usize = 0;
            for (app.reg.entries[0..app.reg.count], 0..) |*entry, idx| {
                if (entry.kind != .third_party_fwapp) continue;
                if (slot_idx >= 3) break;
                const tx: u16 = 28 +| @as(u16, @intCast(slot_idx)) *| (tile_w +| 28);
                if (input.x >= tx and input.x < tx +| tile_w) {
                    app.handleAction(.{ .select_tile_index = idx });
                    app.handleAction(.launch_selected);
                    return .fwapp_tile_launch;
                }
                slot_idx += 1;
            }
        }

        // Recent Activity rows: recent_y = (vh * 68) / 100, items at recent_y + 56 + i*72
        const recent_y: u16 = @intCast((@as(u32, vh) * 68) / 100);
        const recent_top: u16 = recent_y +| 56;
        if (input.y >= recent_top and input.x >= 28 and input.x < vw -| 28) {
            const ridx = (input.y - recent_top) / 72;
            if (ridx < app.recent_feed.count and ridx < 4) {
                app.handleAction(.{ .launch_recent_index = ridx });
                return .recent_item_launch;
            }
        }

        return .none;
    }
};

pub const CoverAction = enum(u8) {
    none,
    enter_sleep,
    wake_resume,
};

/// Magnetic Hall-effect folio cover sleep/wake handler with debounce and
/// saved frontlight restoration.
pub const HallCoverController = struct {
    pub const debounce_ms: u32 = 120;

    cover_closed: bool = false,
    asleep: bool = false,
    saved_warm_pct: u8 = 30,
    saved_cool_pct: u8 = 30,
    last_transition_ms: u64 = 0,
    sleep_count: u32 = 0,
    wake_count: u32 = 0,

    pub fn onHallSensor(
        self: *HallCoverController,
        app: *launcher_app.LauncherApp,
        magnet_detected: bool,
        now_ms: u64,
    ) CoverAction {
        if (magnet_detected == self.cover_closed) return .none;
        if (now_ms < (self.last_transition_ms +| debounce_ms) and (self.sleep_count +| self.wake_count) > 0) {
            return .none;
        }
        self.cover_closed = magnet_detected;
        self.last_transition_ms = now_ms;

        if (magnet_detected) {
            self.saved_warm_pct = app.shade.frontlight_warm_pct;
            self.saved_cool_pct = app.shade.frontlight_cool_pct;
            app.handleAction(.{ .shade_set_warm = 0 });
            app.handleAction(.{ .shade_set_cool = 0 });
            app.handleAction(.shade_close);
            self.asleep = true;
            self.sleep_count +|= 1;
            return .enter_sleep;
        } else {
            app.handleAction(.{ .shade_set_warm = self.saved_warm_pct });
            app.handleAction(.{ .shade_set_cool = self.saved_cool_pct });
            app.dirty_refresh = .quality_gc16;
            self.asleep = false;
            self.wake_count +|= 1;
            return .wake_resume;
        }
    }
};

pub const ScreenAngle = enum(u2) {
    deg0 = 0,
    deg90 = 1,
    deg180 = 2,
    deg270 = 3,

    pub fn nextCw(self: ScreenAngle) ScreenAngle {
        return @fromBackingInt(@intCast(@as(u2, @truncate((@as(u8, @backingInt(self)) + 1) % 4))));
    }
};

/// 4-angle orientation controller matching LIS2DTW12 gravity vectors and
/// `fw_drv_display.blit.Rotation`.
pub const OrientationController = struct {
    angle: ScreenAngle = .deg0,
    locked: bool = false,
    threshold_mg: i16 = 650,

    pub fn setLocked(self: *OrientationController, lock: bool) void {
        self.locked = lock;
    }

    pub fn rotateManualCw(self: *OrientationController) ScreenAngle {
        self.angle = self.angle.nextCw();
        return self.angle;
    }

    /// Classifies accelerometer X/Y milli-g gravity readings into 4 orientations.
    pub fn updateFromAccelMg(self: *OrientationController, ax_mg: i16, ay_mg: i16) bool {
        if (self.locked) return false;
        const abs_x: i32 = if (ax_mg < 0) -@as(i32, ax_mg) else ax_mg;
        const abs_y: i32 = if (ay_mg < 0) -@as(i32, ay_mg) else ay_mg;
        if (@max(abs_x, abs_y) < self.threshold_mg) return false;

        const next: ScreenAngle = if (abs_y >= abs_x)
            (if (ay_mg >= 0) .deg0 else .deg180)
        else
            (if (ax_mg >= 0) .deg90 else .deg270);

        if (next == self.angle) return false;
        self.angle = next;
        return true;
    }

    pub fn toDisplayRotation(self: *const OrientationController, comptime DispDrv: type) DispDrv.blit.Rotation {
        return switch (self.angle) {
            .deg0 => .deg0,
            .deg90 => .deg90,
            .deg180 => .deg180,
            .deg270 => .deg270,
        };
    }
};

test "launcher interaction handles swipe quick shade, 2x2 core cards, fwapp strip, hall cover, and 4-angle rotation" {
    var home = launcher_app.LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.0.0",
        .signature_verified = true,
    } });

    // Top-edge swipe opens shade, slider drag sets warm light, tap below closes shade.
    try std.testing.expectEqual(HitResult.shade_opened, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .swipe_down,
        .x = 500,
        .y = 40,
    }));
    try std.testing.expect(home.shade.open);
    try std.testing.expectEqual(HitResult.shade_warm_slider, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .drag,
        .x = 550,
        .y = 160,
    }));
    try std.testing.expect(home.shade.frontlight_warm_pct >= 48 and home.shade.frontlight_warm_pct <= 52);
    try std.testing.expectEqual(HitResult.shade_closed, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 500,
        .y = 600,
    }));
    try std.testing.expect(!home.shade.open);

    // Tap core card 1 (Music/DAP top-right) and .fwapp strip tile 0.
    try std.testing.expectEqual(HitResult.core_card_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 700,
        .y = 120,
    }));
    const dap_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dap", dap_intent);

    try std.testing.expectEqual(HitResult.fwapp_tile_launch, TouchController.handleTouch(&home, 1072, 1408, .{
        .kind = .tap,
        .x = 120,
        .y = 640,
    }));
    const notes_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("notes.fwapp", notes_intent);

    // Hall cover closes -> sleeps & saves frontlight; opens -> wakes & restores frontlight.
    var hall = HallCoverController{};
    const saved_w = home.shade.frontlight_warm_pct;
    try std.testing.expectEqual(CoverAction.enter_sleep, hall.onHallSensor(&home, true, 1000));
    try std.testing.expectEqual(@as(u8, 0), home.shade.frontlight_warm_pct);
    // Debounce suppresses rapid bounce < 120ms.
    try std.testing.expectEqual(CoverAction.none, hall.onHallSensor(&home, false, 1050));
    try std.testing.expectEqual(CoverAction.wake_resume, hall.onHallSensor(&home, false, 1200));
    try std.testing.expectEqual(saved_w, home.shade.frontlight_warm_pct);

    // 4-angle orientation classifier & rotation lock.
    var orient = OrientationController{};
    try std.testing.expect(orient.updateFromAccelMg(980, 100));
    try std.testing.expectEqual(ScreenAngle.deg90, orient.angle);
    try std.testing.expect(orient.updateFromAccelMg(0, -980));
    try std.testing.expectEqual(ScreenAngle.deg180, orient.angle);
    orient.setLocked(true);
    try std.testing.expect(!orient.updateFromAccelMg(-980, 0));
    try std.testing.expectEqual(ScreenAngle.deg180, orient.angle);
}

test "hall cover controller handles u64 timestamp saturation and extreme bounce storms" {
    var home = launcher_app.LauncherApp.init();
    var hall = HallCoverController{};
    hall.sleep_count = std.math.maxInt(u32);
    hall.wake_count = std.math.maxInt(u32);

    const near_max = std.math.maxInt(u64) - 20;
    try std.testing.expectEqual(CoverAction.enter_sleep, hall.onHallSensor(&home, true, near_max));
    try std.testing.expectEqual(std.math.maxInt(u32), hall.sleep_count);
    // Still inside debounce window even at maxInt(u64) without overflow.
    try std.testing.expectEqual(CoverAction.none, hall.onHallSensor(&home, false, std.math.maxInt(u64) - 1));
    try std.testing.expect(hall.asleep);
}
