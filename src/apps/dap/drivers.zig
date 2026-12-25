//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed `fw_os_audio` & `fw_os.Services` driver bridge for the first-party
//! Audiophile DAP app. Zero mocks in production code: binds directly via
//! comptime types to `fw_os_audio.AudioClient`, `fw_os_audio.protocol`, and
//! `fw_os.Services` (audio, power, thermal).

const std = @import("std");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_out = @import("output.zig");

/// Typed bridge translating `DapApp` state/commands to `fw_os_audio.AudioClient`.
pub fn AudioBridge(comptime AudioMod: type) type {
    return struct {
        pub fn mapRoute(route: dap_out.OutputRoute) AudioMod.OutputRoute {
            return switch (route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
        }

        pub fn mapAmpMode(mode: dap_out.AmpMode) AudioMod.AmpMode {
            return switch (mode) {
                .portable => .portable,
                .desktop => .desktop,
            };
        }

        pub fn mapEqPreset(preset: dap_dsp.EqPreset) AudioMod.EqPreset {
            return switch (preset) {
                .flat => .flat,
                .bass_boost => .bass_boost,
                .vocal => .vocal,
                .classical => .classical,
                .jazz => .jazz,
                .rock => .rock,
                .reference, .electronic, .warm_tube, .custom => .custom,
            };
        }

        pub fn mapCrossfeed(mode: dap_dsp.CrossfeedMode) AudioMod.CrossfeedPreset {
            return switch (mode) {
                .off => .off,
                .subtle => .subtle,
                .medium => .meier,
                .strong => .strong,
            };
        }

        pub fn mapLoudness(mode: dap_dsp.LoudnessNorm) AudioMod.LoudnessNormMode {
            return switch (mode) {
                .off => .off,
                .replaygain_track => .track,
                .replaygain_album => .album,
                .ebu_r128 => .ebu_r128,
            };
        }

        pub fn mapRepeat(mode: dap_app.RepeatMode) AudioMod.RepeatMode {
            return switch (mode) {
                .off => .off,
                .one => .one,
                .all => .all,
            };
        }

        /// Dispatches the most recent `DapApp.last_command` to `fw_os_audio.AudioClient`.
        pub fn flushCommand(app: *const dap_app.DapApp, client: *AudioMod.AudioClient) !void {
            switch (app.last_command.kind) {
                .none => {},
                .play_track, .resume_play => {
                    _ = try client.play();
                },
                .pause => {
                    _ = try client.pause();
                },
                .seek_ms => {
                    _ = try client.seekMs(app.last_command.position_ms);
                },
                .set_volume_half_db => {
                    const atten: i16 = -@as(i16, app.dsp_state.volume.attenuationHalfDb());
                    _ = try client.setVolumeHalfDb(atten);
                    _ = try client.setMuted(app.dsp_state.volume.muted);
                },
                .set_output_route => {
                    _ = try client.setOutputRoute(mapRoute(app.last_command.route));
                },
                .set_amp_mode => {
                    _ = try client.setAmpMode(mapAmpMode(app.last_command.amp_mode));
                },
                .sync_dsp => {
                    _ = try client.setEq(
                        app.dsp_state.eq_enabled,
                        mapEqPreset(app.dsp_state.preset),
                        app.dsp_state.bands_half_db,
                    );
                    _ = try client.setCrossfeed(
                        app.dsp_state.crossfeed != .off,
                        mapCrossfeed(app.dsp_state.crossfeed),
                    );
                    _ = try client.setLoudnessNorm(
                        mapLoudness(app.dsp_state.loudness),
                        @as(i16, app.dsp_state.preamp_half_db) * 5,
                    );
                },
            }
        }

        /// Pulls live `fw_os_audio.AudioStatus` back into `DapApp` playback/lockout state.
        pub fn syncFromStatus(app: *dap_app.DapApp, status: AudioMod.AudioStatus) void {
            app.playback = switch (status.state) {
                .playing => .playing,
                .paused => .paused,
                else => .stopped,
            };
            app.position_ms = status.position_ms;
            if (status.duration_ms > 0) app.duration_ms = status.duration_ms;
            app.out_ctrl.route = switch (status.route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
            app.out_ctrl.amp_mode = switch (status.amp_mode) {
                .portable => .portable,
                .desktop => .desktop,
            };
            app.out_ctrl.active_lockout = switch (status.desktop_lockout_reason) {
                .none => .none,
                .se_headphone_connected => .se_headphone_hv_blocked,
                .no_pd_power => .pd_contract_required,
                .thermal_limit => .thermal_hot_lockout,
            };
        }
    };
}

/// Typed bridge syncing `fw_drv_power` (`tps25751s.Contract` + `tmp1075.ThermalTier`)
/// directly into `DapApp`'s output safety environment.
pub fn PowerThermalBridge(comptime PowerDrv: type) type {
    return struct {
        pub fn applyTelemetry(
            app: *dap_app.DapApp,
            contract: PowerDrv.tps25751s.Contract,
            tier: PowerDrv.tmp1075.ThermalTier,
            board_temp_dc: i16,
        ) void {
            const mapped_tier: dap_out.ThermalTier = switch (tier) {
                .normal => .normal,
                .warm_throttle => .warm_throttle,
                .hot_disable_desktop_amp => .hot_disable_desktop_amp,
                .critical_shutdown => .critical_shutdown,
            };
            var env = app.out_ctrl.env;
            env.pd_desktop_capable = contract.desktop_amp_capable;
            env.pd_contract_watts = @intCast(@min(contract.power_mw / 1000, 240));
            env.thermal_tier = mapped_tier;
            env.board_temp_dc = board_temp_dc;
            app.handleAction(.{ .update_environment = env });
        }
    };
}

const StubAudioMod = struct {
    pub const OutputRoute = enum(u8) { se_3_5mm, bal_4_4mm, bluetooth, usb_dac };
    pub const AmpMode = enum(u8) { portable, desktop };
    pub const EqPreset = enum(u8) { flat, bass_boost, vocal, classical, jazz, rock, custom };
    pub const CrossfeedPreset = enum(u8) { off, subtle, meier, bauer, strong };
    pub const LoudnessNormMode = enum(u8) { off, track, album, ebu_r128 };
    pub const RepeatMode = enum(u8) { off, one, all };
    pub const PlaybackState = enum(u8) { stopped, playing, paused, buffering, faulted };
    pub const DesktopLockout = enum(u8) { none, se_headphone_connected, no_pd_power, thermal_limit };
    pub const AudioStatus = struct {
        state: PlaybackState = .stopped,
        position_ms: u32 = 0,
        duration_ms: u32 = 0,
        route: OutputRoute = .se_3_5mm,
        amp_mode: AmpMode = .portable,
        desktop_lockout_reason: DesktopLockout = .none,
    };
    pub const AudioClient = struct {
        play_calls: u32 = 0,
        pause_calls: u32 = 0,
        last_seek_ms: u32 = 0,
        last_vol_half_db: i16 = 0,
        last_route: OutputRoute = .se_3_5mm,
        last_amp: AmpMode = .portable,
        eq_synced: bool = false,
        pub fn play(self: *AudioClient) !u32 {
            self.play_calls += 1;
            return self.play_calls;
        }
        pub fn pause(self: *AudioClient) !u32 {
            self.pause_calls += 1;
            return self.pause_calls;
        }
        pub fn seekMs(self: *AudioClient, pos: u32) !u32 {
            self.last_seek_ms = pos;
            return 1;
        }
        pub fn setVolumeHalfDb(self: *AudioClient, v: i16) !u32 {
            self.last_vol_half_db = v;
            return 1;
        }
        pub fn setMuted(_: *AudioClient, _: bool) !u32 {
            return 1;
        }
        pub fn setOutputRoute(self: *AudioClient, r: OutputRoute) !u32 {
            self.last_route = r;
            return 1;
        }
        pub fn setAmpMode(self: *AudioClient, m: AmpMode) !u32 {
            self.last_amp = m;
            return 1;
        }
        pub fn setEq(self: *AudioClient, _: bool, _: EqPreset, _: [10]i8) !u32 {
            self.eq_synced = true;
            return 1;
        }
        pub fn setCrossfeed(_: *AudioClient, _: bool, _: CrossfeedPreset) !u32 {
            return 1;
        }
        pub fn setLoudnessNorm(_: *AudioClient, _: LoudnessNormMode, _: i16) !u32 {
            return 1;
        }
    };
};

test "dap audio bridge flushes commands and syncs daemon status and lockouts" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "Aja", .artist = "Steely Dan", .album = "Aja", .duration_ms = 300_000 });
    var client = StubAudioMod.AudioClient{};
    const Bridge = AudioBridge(StubAudioMod);

    dap.handleAction(.{ .play_track_id = 1 });
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expectEqual(@as(u32, 1), client.play_calls);

    dap.handleAction(.{ .seek_to_ms = 42_000 });
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expectEqual(@as(u32, 42_000), client.last_seek_ms);

    dap.handleAction(.{ .apply_eq_preset = .warm_tube });
    try Bridge.flushCommand(&dap, &client);
    try std.testing.expect(client.eq_synced);

    Bridge.syncFromStatus(&dap, .{
        .state = .paused,
        .position_ms = 88_000,
        .duration_ms = 300_000,
        .route = .bal_4_4mm,
        .amp_mode = .portable,
        .desktop_lockout_reason = .thermal_limit,
    });
    try std.testing.expectEqual(dap_app.PlaybackState.paused, dap.playback);
    try std.testing.expectEqual(@as(u32, 88_000), dap.position_ms);
    try std.testing.expectEqual(dap_out.LockoutReason.thermal_hot_lockout, dap.out_ctrl.active_lockout);
}

test "dap PowerThermalBridge preserves jack/BT/USB attachment flags and clamps extreme PD wattage" {
    const FakePowerDrv = struct {
        pub const tps25751s = struct {
            pub const Contract = struct {
                desktop_amp_capable: bool = false,
                power_mw: u32 = 0,
            };
        };
        pub const tmp1075 = struct {
            pub const ThermalTier = enum(u8) {
                normal,
                warm_throttle,
                hot_disable_desktop_amp,
                critical_shutdown,
            };
        };
    };

    var dap = dap_app.DapApp.init();
    dap.out_ctrl.env.bt_connected = true;
    dap.out_ctrl.env.usb_host_attached = true;
    dap.out_ctrl.env.bal_jack_inserted = true;

    const Bridge = PowerThermalBridge(FakePowerDrv);
    Bridge.applyTelemetry(&dap, .{ .desktop_amp_capable = true, .power_mw = 999_999 }, .normal, 310);
    try std.testing.expectEqual(@as(u16, 240), dap.out_ctrl.env.pd_contract_watts);
    try std.testing.expect(dap.out_ctrl.env.bt_connected);
    try std.testing.expect(dap.out_ctrl.env.usb_host_attached);
    try std.testing.expect(dap.out_ctrl.env.bal_jack_inserted);

    // Thermal critical via bridge demotes desktop amp and preserves attachment flags.
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .select_amp_mode = .desktop });
    try std.testing.expectEqual(dap_out.AmpMode.desktop, dap.out_ctrl.amp_mode);
    Bridge.applyTelemetry(&dap, .{ .desktop_amp_capable = true, .power_mw = 45_000 }, .critical_shutdown, 700);
    try std.testing.expectEqual(dap_out.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expect(dap.out_ctrl.emergency_muted);
    try std.testing.expect(dap.out_ctrl.env.bal_jack_inserted);
}
