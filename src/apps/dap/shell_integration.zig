//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 6 shell integration for the first-party Audiophile DAP app:
//! wires `fw_os.input_buttons` (volume/mute/handedness chord handling),
//! `fw_os_diagnostics.FlightRecorder` (audio-fault and thermal event logging),
//! and a zero-heap `MiniAudioBarSnapshot` for the display compositor.

const std = @import("std");
const app_mod = @import("app.zig");
const output = @import("output.zig");

pub const DapApp = app_mod.DapApp;

pub const MiniAudioBarSnapshot = struct {
    visible: bool = false,
    playing: bool = false,
    muted: bool = false,
    volume_step: u8 = 0,
    progress_permille: u16 = 0,
    route: output.OutputRoute = .se_3_5mm,
    desktop_amp: bool = false,
    title_buf: [48]u8 = @splat(0),
    title_len: u8 = 0,
    badge_buf: [32]u8 = @splat(0),
    badge_len: u8 = 0,

    pub fn title(self: *const MiniAudioBarSnapshot) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn badge(self: *const MiniAudioBarSnapshot) []const u8 {
        return self.badge_buf[0..self.badge_len];
    }
};

pub const DapInputDispatch = struct {
    actions_processed: u16 = 0,
    volume_up_steps: u16 = 0,
    volume_down_steps: u16 = 0,
    toggled_mute: bool = false,
    toggled_play_pause: bool = false,
    next_tracks: u8 = 0,
    prev_tracks: u8 = 0,
};

/// Comptime-generic bridge wiring `fw_os.input_buttons` and
/// `fw_os_diagnostics.FlightRecorder` into `DapApp`.
pub fn DapShellBridge(comptime Os: type, comptime Diagnostics: type) type {
    return struct {
        /// Configure left/right handedness and page-button remapping on the
        /// OS hardware button processor.
        pub fn configureHandedness(
            proc: *Os.ButtonInputProcessor,
            handedness: Os.Handedness,
            invert_page_turn: bool,
            volume_turns_pages: bool,
        ) void {
            proc.setHandedness(handedness);
            proc.setInvertPageTurn(invert_page_turn);
            proc.setVolumeTurnsPages(volume_turns_pages);
        }

        /// Update `ButtonInputProcessor` and dispatch volume/mute/transport
        /// buttons (including key-hold repeats and long-press mute) to `DapApp`.
        pub fn processButtons(
            dap: *DapApp,
            proc: *Os.ButtonInputProcessor,
            raw_mask: u16,
            dt_ms: u32,
        ) DapInputDispatch {
            _ = proc.update(raw_mask, dt_ms);
            var out = DapInputDispatch{};
            while (proc.popAction()) |act| {
                out.actions_processed +|= 1;
                switch (act) {
                    .button => |be| {
                        if (!be.pressed) continue;
                        switch (be.button) {
                            .volume_up => {
                                dap.handleAction(.{ .volume_up = 1 });
                                out.volume_up_steps +|= 1;
                            },
                            .volume_down => {
                                if (be.long_press) {
                                    dap.handleAction(.toggle_mute);
                                    out.toggled_mute = true;
                                } else {
                                    dap.handleAction(.{ .volume_down = 1 });
                                    out.volume_down_steps +|= 1;
                                }
                            },
                            .play_pause => {
                                dap.handleAction(.toggle_play_pause);
                                out.toggled_play_pause = true;
                            },
                            .page_next => {
                                dap.handleAction(.next_track);
                                out.next_tracks +|= 1;
                            },
                            .page_prev => {
                                dap.handleAction(.prev_track);
                                out.prev_tracks +|= 1;
                            },
                            .home, .back, .power, .shutter => {},
                        }
                    },
                    .button_repeat => |btn| switch (btn) {
                        .volume_up => {
                            dap.handleAction(.{ .volume_up = 1 });
                            out.volume_up_steps +|= 1;
                        },
                        .volume_down => {
                            dap.handleAction(.{ .volume_down = 1 });
                            out.volume_down_steps +|= 1;
                        },
                        else => {},
                    },
                    .chord => {},
                }
            }
            return out;
        }

        /// Record an `.audio_fault` domain event into `FlightRecorder`.
        pub fn logAudioFault(
            comptime cap: usize,
            rec: *Diagnostics.FlightRecorder(cap),
            now_ms: u64,
            severity: Diagnostics.Severity,
            code: u16,
            value_i32: i32,
            tag_text: []const u8,
        ) Diagnostics.flight_recorder.RecordOutcome {
            return rec.record(now_ms, .audio_fault, severity, code, value_i32, tag_text);
        }

        /// Record a `.thermal` domain event reflecting `DapApp`'s active thermal tier.
        pub fn logThermalState(
            comptime cap: usize,
            rec: *Diagnostics.FlightRecorder(cap),
            dap: *const DapApp,
            now_ms: u64,
            board_temp_mc: i32,
        ) Diagnostics.flight_recorder.RecordOutcome {
            const sev: Diagnostics.Severity = switch (dap.out_ctrl.env.thermal_tier) {
                .normal => .info,
                .warm_throttle => .warn,
                .hot_disable_desktop_amp => .fault,
                .critical_shutdown => .critical,
            };
            const tag: []const u8 = switch (dap.out_ctrl.env.thermal_tier) {
                .normal => "dap_therm_ok",
                .warm_throttle => "dap_therm_warm",
                .hot_disable_desktop_amp => "dap_desk_lock",
                .critical_shutdown => "dap_therm_crit",
            };
            return rec.record(
                now_ms,
                .thermal,
                sev,
                @backingInt(dap.out_ctrl.env.thermal_tier),
                board_temp_mc,
                tag,
            );
        }

        /// Snapshot live DAP playback & route metadata for the display
        /// compositor's `mini_audio_bar` overlay layer.
        pub fn buildMiniAudioBar(dap: *const DapApp) MiniAudioBarSnapshot {
            var snap = MiniAudioBarSnapshot{
                .visible = dap.playback != .stopped or dap.currentTrack() != null,
                .playing = dap.playback == .playing,
                .muted = dap.dsp_state.volume.muted,
                .volume_step = dap.dsp_state.volume.step,
                .route = dap.out_ctrl.route,
                .desktop_amp = dap.out_ctrl.amp_mode == .desktop,
            };
            if (dap.duration_ms > 0) {
                const clamped_pos: u64 = @min(dap.position_ms, dap.duration_ms);
                snap.progress_permille = @intCast((clamped_pos * 1000) / dap.duration_ms);
            }
            if (dap.currentTrack()) |t| {
                const tname = t.title();
                const tn = @min(tname.len, snap.title_buf.len);
                @memcpy(snap.title_buf[0..tn], tname[0..tn]);
                snap.title_len = @intCast(tn);
            }
            const badge = dap.formatCurrentBadge(&snap.badge_buf);
            snap.badge_len = @intCast(badge.len);
            return snap;
        }
    };
}

test "DapShellBridge: volume/mute/handedness buttons, FlightRecorder logging, and mini_audio_bar snapshot" {
    const FakeOs = struct {
        pub const Handedness = enum(u8) { right_handed, left_handed };
        pub const Button = enum(u8) { page_next, page_prev, volume_up, volume_down, home, back, power, play_pause, shutter };
        pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
        pub const SystemChord = enum(u8) { screenshot };
        pub const InputAction = union(enum) { button: ButtonEvent, button_repeat: Button, chord: SystemChord };
        pub const ButtonInputProcessor = struct {
            handedness: Handedness = .right_handed,
            invert: bool = false,
            vol_pages: bool = false,
            queue: [8]InputAction = undefined,
            head: usize = 0,
            tail: usize = 0,
            pub fn setHandedness(self: *ButtonInputProcessor, h: Handedness) void {
                self.handedness = h;
            }
            pub fn setInvertPageTurn(self: *ButtonInputProcessor, inv: bool) void {
                self.invert = inv;
            }
            pub fn setVolumeTurnsPages(self: *ButtonInputProcessor, en: bool) void {
                self.vol_pages = en;
            }
            pub fn update(self: *ButtonInputProcessor, raw_mask: u16, _: u32) usize {
                self.head = 0;
                self.tail = 0;
                if ((raw_mask & 0x01) != 0) {
                    self.queue[self.tail] = .{ .button = .{ .button = .volume_up, .pressed = true } };
                    self.tail += 1;
                    self.queue[self.tail] = .{ .button_repeat = .volume_up };
                    self.tail += 1;
                }
                if ((raw_mask & 0x02) != 0) {
                    self.queue[self.tail] = .{ .button = .{ .button = .volume_down, .pressed = true, .long_press = true } };
                    self.tail += 1;
                }
                if ((raw_mask & 0x04) != 0) {
                    self.queue[self.tail] = .{ .button = .{ .button = .play_pause, .pressed = true } };
                    self.tail += 1;
                }
                return self.tail;
            }
            pub fn popAction(self: *ButtonInputProcessor) ?InputAction {
                if (self.head >= self.tail) return null;
                const v = self.queue[self.head];
                self.head += 1;
                return v;
            }
        };
    };

    const FakeDiagnostics = struct {
        pub const EventDomain = enum(u8) { power, thermal, audio_fault, epd_refresh, sensor, wifi, system };
        pub const Severity = enum(u8) { info, warn, fault, critical };
        pub const flight_recorder = struct {
            pub const RecordOutcome = enum(u8) { recorded, coalesced, storm_dropped };
        };
        pub fn FlightRecorder(comptime _: usize) type {
            return struct {
                count: usize = 0,
                last_domain: EventDomain = .system,
                last_severity: Severity = .info,
                pub fn record(self: *@This(), _: u64, d: EventDomain, sev: Severity, _: u16, _: i32, _: []const u8) flight_recorder.RecordOutcome {
                    self.count += 1;
                    self.last_domain = d;
                    self.last_severity = sev;
                    return .recorded;
                }
            };
        }
    };

    const Bridge = DapShellBridge(FakeOs, FakeDiagnostics);
    var dap = DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "Blue in Green",
        .artist = "Miles Davis",
        .album = "Kind of Blue",
        .folder = "/music/jazz",
        .codec = .flac,
        .sample_rate_hz = 192_000,
        .bit_depth = 24,
        .duration_ms = 327_000,
    });
    dap.handleAction(.{ .play_track_id = 1 });
    dap.handleAction(.{ .seek_to_ms = 163_500 });

    var proc = FakeOs.ButtonInputProcessor{};
    Bridge.configureHandedness(&proc, .left_handed, true, false);
    try std.testing.expectEqual(FakeOs.Handedness.left_handed, proc.handedness);

    const start_step = dap.dsp_state.volume.step;
    const disp = Bridge.processButtons(&dap, &proc, 0x07, 20);
    try std.testing.expectEqual(@as(u16, 2), disp.volume_up_steps);
    try std.testing.expectEqual(start_step + 2, dap.dsp_state.volume.step);
    try std.testing.expect(disp.toggled_mute);
    try std.testing.expect(disp.toggled_play_pause);

    var rec = FakeDiagnostics.FlightRecorder(16){};
    try std.testing.expectEqual(
        FakeDiagnostics.flight_recorder.RecordOutcome.recorded,
        Bridge.logAudioFault(16, &rec, 1000, .fault, 0x02, 51_000, "wet_jack_44"),
    );
    _ = dap.out_ctrl.updateEnvironment(.{ .thermal_tier = .hot_disable_desktop_amp });
    try std.testing.expectEqual(
        FakeDiagnostics.flight_recorder.RecordOutcome.recorded,
        Bridge.logThermalState(16, &rec, &dap, 2000, 52_000),
    );
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectEqual(FakeDiagnostics.EventDomain.thermal, rec.last_domain);
    try std.testing.expectEqual(FakeDiagnostics.Severity.fault, rec.last_severity);

    const bar = Bridge.buildMiniAudioBar(&dap);
    try std.testing.expect(bar.visible);
    try std.testing.expect(bar.muted);
    try std.testing.expectEqual(@as(u16, 500), bar.progress_permille);
    try std.testing.expectEqualStrings("Blue in Green", bar.title());
    try std.testing.expect(std.mem.indexOf(u8, bar.badge(), "FLAC") != null);
}
