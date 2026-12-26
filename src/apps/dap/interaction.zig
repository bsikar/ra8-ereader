//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap touch hit-testing & `fw_drv_audio` Phase-2 action
//! controller for the first-party Audiophile DAP app (1072x1448 layout).
//! Covers library tabs/rows, Now Playing transport & scrubber seek, 10-band EQ
//! bar drag, Output/Amp route/mode cards, ES9039Q2M 8 digital filters + H2/H3
//! THD profile + DSD Native/DoP switching, CTIA 3-button dispatch,
//! `WetJackGuard` safety lockout, and `BtAudioController` codec profile control.

const std = @import("std");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");

pub const TouchKind = enum(u8) { tap, drag, swipe_left, swipe_right };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const DacFilterPreset = enum(u3) {
    minimum_phase = 0,
    linear_phase_fast_apodizing = 1,
    linear_phase_fast = 2,
    linear_phase_fast_low_ripple = 3,
    linear_phase_slow = 4,
    minimum_phase_fast = 5,
    minimum_phase_slow = 6,
    minimum_phase_slow_low_dispersion = 7,

    pub fn next(self: DacFilterPreset) DacFilterPreset {
        return @fromBackingInt(@intCast(@as(u3, @truncate((@as(u8, @backingInt(self)) + 1) % 8))));
    }
};

pub const DsdTransportMode = enum(u8) {
    pcm,
    dsd_native,
    dsd_dop,

    pub fn next(self: DsdTransportMode) DsdTransportMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 3));
    }
};

pub const BtCodecProfileChoice = enum(u8) {
    audiophile_hi_res,
    low_latency,
    compatibility_aac_sbc,
    sbc_only,

    pub fn next(self: BtCodecProfileChoice) BtCodecProfileChoice {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

/// State for ES9039Q2M advanced audiophile hardware controls + wet-jack lockout.
pub const HardwareDspControls = struct {
    dac_filter: DacFilterPreset = .linear_phase_fast_apodizing,
    thd_c2_ch1: i16 = 0,
    thd_c2_ch2: i16 = 0,
    thd_c3_ch1: i16 = 0,
    thd_c3_ch2: i16 = 0,
    dsd_mode: DsdTransportMode = .pcm,
    bt_profile: BtCodecProfileChoice = .audiophile_hi_res,
    wet_jack_locked: bool = false,
};

pub const HitResult = enum(u8) {
    none,
    nav_tab,
    browse_tab,
    library_track,
    transport_prev,
    transport_play_pause,
    transport_next,
    scrubber_seek,
    eq_band_drag,
    output_route_card,
    amp_mode_card,
    swipe_action,
};

/// Pixel-accurate touch controller matching `src/apps/dap/render.zig` geometry.
pub const TouchController = struct {
    pub fn handleTouch(app: *dap_app.DapApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (vw == 0 or vh == 0) return .none;

        if (input.kind == .swipe_left) {
            if (app.screen == .now_playing) {
                app.handleAction(.next_track);
            } else {
                app.handleAction(.next_browse_tab);
            }
            return .swipe_action;
        }
        if (input.kind == .swipe_right) {
            if (app.screen == .now_playing) {
                app.handleAction(.prev_track);
            } else {
                app.handleAction(.prev_browse_tab);
            }
            return .swipe_action;
        }

        // Bottom 5-tab navigation bar (height 76 matching render.zig)
        const nav_y: u16 = vh -| 76;
        if (input.kind == .tap and input.y >= nav_y) {
            const slot = @min((@as(usize, input.x) * 5) / vw, 4);
            app.handleAction(.{ .open_screen = @fromBackingInt(@intCast(slot)) });
            return .nav_tab;
        }

        return switch (app.screen) {
            .library => handleLibraryTouch(app, vw, vh, input),
            .now_playing => handleNowPlayingTouch(app, vw, vh, input),
            .eq_editor => handleEqTouch(app, vw, vh, input),
            .output_amp => handleOutputAmpTouch(app, vw, input),
            .recorder => .none,
        };
    }

    fn handleLibraryTouch(app: *dap_app.DapApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        // 7 browse tabs strip: y = 66..112
        if (input.y >= 66 and input.y < 112) {
            const idx = @min((@as(usize, input.x) * 7) / vw, 6);
            app.handleAction(.{ .select_browse_tab = @fromBackingInt(@intCast(idx)) });
            return .browse_tab;
        }
        // Track rows: list_top = 128, row_h = 88, list_bottom = vh - 96
        const list_top: u16 = 128;
        const list_bottom: u16 = vh -| 96;
        if (input.y >= list_top and input.y < list_bottom and input.x >= 20 and input.x < vw -| 20) {
            const row = (input.y - list_top) / 88;
            if (row < app.lib.track_count) {
                app.selected_index = row;
                app.handleAction(.{ .play_track_id = app.lib.tracks[row].id });
                return .library_track;
            }
        }
        return .none;
    }

    fn handleNowPlayingTouch(app: *dap_app.DapApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        const art_size: u16 = @min(440, vw -| 80);
        const info_y: u16 = 92 + art_size + 28;
        const bar_y: u16 = @min(info_y + 172, vh -| 240);
        const bar_w: u16 = vw -| 72;

        // Progress scrubber tap or drag (with generous +/- 16px touch target)
        if (input.y +| 16 >= bar_y and input.y <= bar_y +| 36 and bar_w > 0 and input.x >= 36 and input.x <= 36 +| bar_w) {
            const rel: u32 = input.x - 36;
            const target_ms: u32 = @intCast((@as(u64, rel) * app.duration_ms) / bar_w);
            app.handleAction(.{ .seek_to_ms = target_ms });
            return .scrubber_seek;
        }

        if (input.kind != .tap) return .none;
        const ctrl_y: u16 = bar_y +| 68;
        const row_w: u16 = 664;
        const start_x: u16 = if (vw > row_w) (vw - row_w) / 2 else 36;
        if (input.y >= ctrl_y and input.y <= ctrl_y +| 68) {
            if (input.x >= start_x and input.x <= start_x +| 200) {
                app.handleAction(.prev_track);
                return .transport_prev;
            }
            if (input.x >= start_x +| 232 and input.x <= start_x +| 432) {
                app.handleAction(.toggle_play_pause);
                return .transport_play_pause;
            }
            if (input.x >= start_x +| 464 and input.x <= start_x +| 664) {
                app.handleAction(.next_track);
                return .transport_next;
            }
        }
        return .none;
    }

    fn handleEqTouch(app: *dap_app.DapApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        const chart_top: u16 = 148;
        const chart_h: u16 = @min(560, vh -| 340);
        const margin_l: u16 = 92;
        const margin_r: u16 = 32;
        const usable_w: u16 = vw -| (margin_l + margin_r);
        if (usable_w == 0 or chart_h < 24) return .none;

        if (input.x >= margin_l and input.x < margin_l + usable_w and
            input.y >= chart_top and input.y < chart_top + chart_h)
        {
            const col_w: u16 = usable_w / @as(u16, dap_dsp.eq_band_count);
            if (col_w == 0) return .none;
            const band: usize = @min((input.x - margin_l) / col_w, dap_dsp.eq_band_count - 1);
            const rel_y: i32 = @intCast(input.y - chart_top);
            const mid: i32 = @intCast(chart_h / 2);
            const half_h: i32 = @max(mid - 12, 1);
            const gain_raw: i32 = @divTrunc((mid - rel_y) * dap_dsp.eq_max_half_db, half_h);
            const gain: i8 = @intCast(std.math.clamp(gain_raw, dap_dsp.eq_min_half_db, dap_dsp.eq_max_half_db));
            app.setEqBand(band, gain) catch return .none;
            return .eq_band_drag;
        }
        return .none;
    }

    fn handleOutputAmpTouch(app: *dap_app.DapApp, vw: u16, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const card_w: u16 = (vw -| 100) / 2;
        if (card_w == 0) return .none;

        // 4 Output Route cards: (32 + col*(card_w+36), 120 + row*124, card_w, 100)
        const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
        for (routes, 0..) |r, idx| {
            const col: u16 = @intCast(idx % 2);
            const row: u16 = @intCast(idx / 2);
            const cx: u16 = 32 + col * (card_w + 36);
            const cy: u16 = 120 + row * 124;
            if (input.x >= cx and input.x < cx + card_w and input.y >= cy and input.y < cy + 100) {
                app.handleAction(.{ .select_output_route = r });
                return .output_route_card;
            }
        }

        // Portable vs Desktop cards: y = 418..526
        const modes = [_]dap_out.AmpMode{ .portable, .desktop };
        for (modes, 0..) |m, idx| {
            const cx: u16 = 32 + @as(u16, @intCast(idx)) * (card_w + 36);
            if (input.x >= cx and input.x < cx + card_w and input.y >= 418 and input.y < 526) {
                app.handleAction(.{ .select_amp_mode = m });
                return .amp_mode_card;
            }
        }
        return .none;
    }
};

/// Typed bridge into `fw_drv_audio` Phase-2 (`es9039q2m_dsp`, `ctia_detect`, `bt_controller`).
pub fn AudioDriverPhase2Bridge(comptime AudioDrv: type) type {
    return struct {
        pub fn mapFilter(preset: DacFilterPreset) AudioDrv.es9039q2m.FilterPreset {
            return @fromBackingInt(@intCast(@backingInt(preset)));
        }

        pub fn applyFilter(dac: *AudioDrv.es9039q2m.Es9039q2m, ctrl: *const HardwareDspControls) !void {
            try AudioDrv.es9039q2m_dsp.applyFilterVerified(dac, mapFilter(ctrl.dac_filter), 5);
        }

        pub fn applyThdProfile(dac: *AudioDrv.es9039q2m.Es9039q2m, ctrl: *const HardwareDspControls) !void {
            const prof = AudioDrv.es9039q2m_dsp.ThdProfile{
                .comp = .{
                    .c2_ch1 = ctrl.thd_c2_ch1,
                    .c2_ch2 = ctrl.thd_c2_ch2,
                    .c3_ch1 = ctrl.thd_c3_ch1,
                    .c3_ch2 = ctrl.thd_c3_ch2,
                },
            };
            _ = try AudioDrv.es9039q2m_dsp.applyThdProfileVerified(dac, prof.clamped());
        }

        pub fn mapBtProfile(choice: BtCodecProfileChoice) AudioDrv.bt_controller.CodecProfile {
            return switch (choice) {
                .audiophile_hi_res => .audiophile_hi_res,
                .low_latency => .low_latency,
                .compatibility_aac_sbc => .compatibility_aac_sbc,
                .sbc_only => .sbc_only,
            };
        }

        pub fn applyBtCodecProfile(bt_ctrl: *AudioDrv.bt_controller.BtAudioController, ctrl: *const HardwareDspControls) !void {
            try bt_ctrl.applyProfile(mapBtProfile(ctrl.bt_profile));
        }

        /// Translates `ctia_detect.ButtonEvent` (Play/Vol+/Vol-) directly into `DapApp` actions.
        pub fn dispatchCtiaButton(app: *dap_app.DapApp, ev: AudioDrv.ctia_detect.ButtonEvent) bool {
            switch (ev) {
                .none => return false,
                .short_press => |btn| switch (btn) {
                    .play_pause => app.handleAction(.toggle_play_pause),
                    .volume_up => app.handleAction(.{ .volume_up = 2 }),
                    .volume_down => app.handleAction(.{ .volume_down = 2 }),
                    else => return false,
                },
                .double_press => |btn| switch (btn) {
                    .play_pause => app.handleAction(.next_track),
                    else => return false,
                },
                .long_press => |btn| switch (btn) {
                    .play_pause => app.handleAction(.prev_track),
                    .volume_up => app.handleAction(.{ .volume_up = 6 }),
                    .volume_down => app.handleAction(.{ .volume_down = 6 }),
                    else => return false,
                },
            }
            return true;
        }

        /// Mirrors `WetJackGuard.isLockedOut()` into `HardwareDspControls` and enforces safe mute.
        pub fn syncWetJackGuard(
            app: *dap_app.DapApp,
            ctrl: *HardwareDspControls,
            guard: *const AudioDrv.ctia_detect.WetJackGuard,
        ) bool {
            const locked = guard.isLockedOut();
            ctrl.wet_jack_locked = locked;
            if (locked) {
                app.out_ctrl.emergency_muted = true;
                if (app.out_ctrl.amp_mode == .desktop) {
                    app.out_ctrl.amp_mode = .portable;
                }
                if (app.playback == .playing) {
                    app.handleAction(.toggle_play_pause);
                }
                app.dirty_refresh = .fast_du;
            }
            return locked;
        }
    };
}

test "dap interaction hits library tabs, rows, scrubber, transport, 10-band eq drag, and amp cards" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "One", .artist = "A", .album = "Alb", .duration_ms = 200_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "Two", .artist = "A", .album = "Alb", .duration_ms = 200_000 });

    // Library tab tap (index 2 = tracks) and track row 0 tap -> opens Now Playing.
    try std.testing.expectEqual(HitResult.browse_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 360, .y = 85 }));
    try std.testing.expectEqual(dap_lib.BrowseTab.tracks, dap.browse_tab);
    try std.testing.expectEqual(HitResult.library_track, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 200, .y = 150 }));
    try std.testing.expectEqual(dap_app.Screen.now_playing, dap.screen);
    try std.testing.expectEqual(dap_app.PlaybackState.playing, dap.playback);

    // Scrubber drag halfway -> ~100s; centered transport pause button toggles pause.
    const art_size: u16 = 440;
    const bar_y: u16 = 92 + art_size + 28 + 172;
    try std.testing.expectEqual(HitResult.scrubber_seek, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = 536, .y = bar_y + 8 }));
    try std.testing.expect(dap.position_ms >= 95_000 and dap.position_ms <= 105_000);
    try std.testing.expectEqual(HitResult.transport_play_pause, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 536, .y = bar_y + 92 }));
    try std.testing.expectEqual(dap_app.PlaybackState.paused, dap.playback);

    // Bottom nav tap slot 2 -> EQ editor; drag band 0 near top -> positive boost.
    try std.testing.expectEqual(HitResult.nav_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 500, .y = 1310 }));
    try std.testing.expectEqual(dap_app.Screen.eq_editor, dap.screen);
    try std.testing.expectEqual(HitResult.eq_band_drag, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = 120, .y = 180 }));
    try std.testing.expect(dap.dsp_state.bands_half_db[0] > 12);

    // Bottom nav tap slot 3 -> Output/Amp; tap BAL card -> bal_4_4mm.
    try std.testing.expectEqual(HitResult.nav_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 720, .y = 1310 }));
    try std.testing.expectEqual(dap_app.Screen.output_amp, dap.screen);
    try std.testing.expectEqual(HitResult.output_route_card, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 700, .y = 160 }));
    try std.testing.expectEqual(dap_out.OutputRoute.bal_4_4mm, dap.out_ctrl.route);
}

test "dap interaction fault injection: maxInt(u16) coords, tiny viewports, EQ sync_dsp, and wet-jack lockout" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "T1", .artist = "A", .album = "B", .duration_ms = 100_000 });
    dap.handleAction(.{ .play_track_id = 1 });

    // Extreme OOB touch coordinates and degenerate viewports must never overflow u16.
    try std.testing.expectEqual(HitResult.none, TouchController.handleTouch(&dap, 0, 0, .{ .kind = .tap, .x = 0, .y = 0 }));
    for ([_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder }) |scr| {
        dap.screen = scr;
        _ = TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = std.math.maxInt(u16), .y = std.math.maxInt(u16) });
        _ = TouchController.handleTouch(&dap, 20, 20, .{ .kind = .tap, .x = 10, .y = 10 });
    }

    // EQ bar drag emits sync_dsp to the audio daemon.
    dap.screen = .eq_editor;
    const seq_before = dap.command_seq;
    try std.testing.expectEqual(HitResult.eq_band_drag, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = 120, .y = 180 }));
    try std.testing.expectEqual(dap_app.DaemonCommandKind.sync_dsp, dap.last_command.kind);
    try std.testing.expectEqual(seq_before +% 1, dap.command_seq);

    // WetJackGuard forces emergency mute, desktop demotion, and pause.
    const FakePhase2 = struct {
        pub const ctia_detect = struct {
            pub const Button = enum(u8) { play_pause, volume_up, volume_down };
            pub const ButtonEvent = union(enum) { none, short_press: Button, double_press: Button, long_press: Button };
            pub const WetJackGuard = struct {
                locked: bool = false,
                pub fn isLockedOut(self: *const WetJackGuard) bool {
                    return self.locked;
                }
            };
        };
    };
    const P2 = AudioDriverPhase2Bridge(FakePhase2);
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .thermal_tier = .normal } });
    dap.handleAction(.{ .select_amp_mode = .desktop });
    var hw_ctrl = HardwareDspControls{};
    const guard = FakePhase2.ctia_detect.WetJackGuard{ .locked = true };
    try std.testing.expect(P2.syncWetJackGuard(&dap, &hw_ctrl, &guard));
    try std.testing.expect(hw_ctrl.wet_jack_locked);
    try std.testing.expect(dap.out_ctrl.emergency_muted);
    try std.testing.expectEqual(dap_out.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expectEqual(dap_app.PlaybackState.paused, dap.playback);
}
