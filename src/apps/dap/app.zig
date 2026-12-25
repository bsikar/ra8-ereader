//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party Audiophile DAP application state machine and UI controller.
//! Coordinates Library browse, Now Playing (cover art hook, codec badge, seek,
//! gapless queue, 10-band EQ, crossfeed, loudness norm, 0.5 dB volume),
//! Output/Amp switcher with PD & thermal lockouts, and Mic Recorder stub.

const std = @import("std");
const library = @import("library.zig");
const dsp = @import("dsp.zig");
const output = @import("output.zig");

pub const max_queue_len: usize = 64;

pub const Screen = enum(u8) {
    library,
    now_playing,
    eq_editor,
    output_amp,
    recorder,
};

pub const PlaybackState = enum(u8) {
    stopped,
    playing,
    paused,
};

pub const RepeatMode = enum(u8) {
    off,
    all,
    one,

    pub fn next(self: RepeatMode) RepeatMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 3));
    }
};

pub const GaplessStatus = enum(u8) {
    disabled,
    idle,
    preloading_next,
    armed,
    transitioned,

    pub fn label(self: GaplessStatus) []const u8 {
        return switch (self) {
            .disabled => "Gapless Off",
            .idle => "Gapless Ready",
            .preloading_next => "Preloading Next",
            .armed => "Gapless Armed",
            .transitioned => "Gapless Seamless",
        };
    }
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const CoverArtHook = struct {
    track_id: u32 = 0,
    available: bool = false,
    requested: bool = false,
    decoded_generation: u32 = 0,
    width_px: u16 = 420,
    height_px: u16 = 420,
};

pub const DaemonCommandKind = enum(u8) {
    none,
    play_track,
    pause,
    resume_play,
    seek_ms,
    set_volume_half_db,
    set_output_route,
    set_amp_mode,
    sync_dsp,
};

pub const DaemonCommand = struct {
    kind: DaemonCommandKind = .none,
    track_id: u32 = 0,
    position_ms: u32 = 0,
    volume_step: u8 = 0,
    route: output.OutputRoute = .se_3_5mm,
    amp_mode: output.AmpMode = .portable,
};

pub const Action = union(enum) {
    open_screen: Screen,
    back,
    select_browse_tab: library.BrowseTab,
    next_browse_tab,
    prev_browse_tab,
    play_track_id: u32,
    play_album: []const u8,
    play_cue_sheet: u16,
    play_playlist: u16,
    toggle_play_pause,
    next_track,
    prev_track,
    seek_to_ms: u32,
    seek_relative_ms: i32,
    toggle_gapless,
    cycle_repeat,
    toggle_shuffle,
    volume_up: u8,
    volume_down: u8,
    toggle_mute,
    apply_eq_preset: dsp.EqPreset,
    eq_select_next_band,
    eq_select_prev_band,
    eq_adjust_band: i8,
    toggle_eq,
    cycle_crossfeed,
    cycle_loudness,
    select_output_route: output.OutputRoute,
    select_amp_mode: output.AmpMode,
    update_environment: output.EnvironmentTelemetry,
    recorder_start,
    recorder_pause,
    recorder_stop_save,
    recorder_select_source: output.MicSource,
};

pub const DapApp = struct {
    pub const app_id: []const u8 = "dap";
    pub const app_title: []const u8 = "Music";

    screen: Screen = .library,
    prev_screen: Screen = .library,
    browse_tab: library.BrowseTab = .artists,
    selected_index: usize = 0,

    lib: library.MusicLibrary = library.MusicLibrary.init(),
    dsp_state: dsp.DspState = dsp.DspState.init(),
    out_ctrl: output.OutputController = output.OutputController.init(),
    recorder: output.MicRecorderStub = output.MicRecorderStub.init(),

    queue: [max_queue_len]u32 = @splat(0),
    queue_len: usize = 0,
    queue_index: usize = 0,

    playback: PlaybackState = .stopped,
    position_ms: u32 = 0,
    duration_ms: u32 = 0,
    gapless_enabled: bool = true,
    gapless_status: GaplessStatus = .idle,
    repeat: RepeatMode = .off,
    shuffle: bool = false,
    cover_art: CoverArtHook = .{},

    suspended: bool = false,
    dirty_refresh: RefreshHint = .quality_gc16,
    last_command: DaemonCommand = .{},
    command_seq: u32 = 0,

    pub fn init() DapApp {
        return .{};
    }

    pub fn currentTrack(self: *const DapApp) ?*const library.TrackMeta {
        if (self.queue_len == 0 or self.queue_index >= self.queue_len) return null;
        return self.lib.findTrack(self.queue[self.queue_index]);
    }

    pub fn nextQueuedTrackId(self: *const DapApp) ?u32 {
        if (self.queue_len == 0) return null;
        if (self.repeat == .one) return self.queue[self.queue_index];
        if (self.queue_index + 1 < self.queue_len) return self.queue[self.queue_index + 1];
        if (self.repeat == .all) return self.queue[0];
        return null;
    }

    pub fn formatCurrentBadge(self: *const DapApp, out: []u8) []const u8 {
        const track = self.currentTrack() orelse return std.fmt.bufPrint(out, "IDLE", .{}) catch out[0..0];
        return track.formatBadge(out);
    }

    pub fn onSuspend(self: *DapApp) void {
        self.suspended = true;
        // Audio continues on cpu1; persist audiobook bookmark if currently listening.
        self.persistCurrentAudiobookBookmark();
    }

    pub fn onResume(self: *DapApp) void {
        self.suspended = false;
        self.dirty_refresh = .quality_gc16;
    }

    pub fn handleAction(self: *DapApp, action: Action) void {
        switch (action) {
            .open_screen => |scr| {
                if (scr != self.screen) {
                    self.prev_screen = self.screen;
                    self.screen = scr;
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .back => {
                if (self.screen != .library) {
                    const target = if (self.prev_screen != self.screen) self.prev_screen else .library;
                    self.screen = target;
                    self.prev_screen = .library;
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .select_browse_tab => |tab| {
                self.browse_tab = tab;
                self.selected_index = 0;
                self.dirty_refresh = .fast_du;
            },
            .next_browse_tab => {
                self.browse_tab = self.browse_tab.next();
                self.selected_index = 0;
                self.dirty_refresh = .fast_du;
            },
            .prev_browse_tab => {
                self.browse_tab = self.browse_tab.prev();
                self.selected_index = 0;
                self.dirty_refresh = .fast_du;
            },
            .play_track_id => |tid| self.loadSingleAndPlay(tid),
            .play_album => |alb| {
                var ids: [max_queue_len]u32 = undefined;
                const n = self.lib.collectTracksByAlbum(alb, &ids);
                if (n > 0) self.loadQueueAndPlay(ids[0..n], 0);
            },
            .play_cue_sheet => |cue_id| {
                for (self.lib.cue_sheets[0..self.lib.cue_count]) |*c| {
                    if (c.id == cue_id and c.track_count > 0) {
                        self.loadQueueAndPlay(c.tracks(), 0);
                        break;
                    }
                }
            },
            .play_playlist => |pl_id| {
                if (self.lib.findPlaylist(pl_id)) |pl| {
                    if (pl.track_count > 0) self.loadQueueAndPlay(pl.tracks(), 0);
                }
            },
            .toggle_play_pause => {
                if (self.queue_len == 0) return;
                if (self.playback == .playing) {
                    self.playback = .paused;
                    self.persistCurrentAudiobookBookmark();
                    self.emit(.{ .kind = .pause });
                } else {
                    if (self.out_ctrl.emergency_muted) return;
                    self.playback = .playing;
                    self.emit(.{
                        .kind = .resume_play,
                        .track_id = self.queue[self.queue_index],
                        .position_ms = self.position_ms,
                    });
                }
                self.dirty_refresh = .fast_du;
            },
            .next_track => self.advanceTrack(false),
            .prev_track => self.retreatTrack(),
            .seek_to_ms => |ms| self.seekTo(ms),
            .seek_relative_ms => |delta| {
                const cur: i64 = @intCast(self.position_ms);
                const target = std.math.clamp(cur + delta, 0, @as(i64, @intCast(self.duration_ms)));
                self.seekTo(@intCast(target));
            },
            .toggle_gapless => {
                self.gapless_enabled = !self.gapless_enabled;
                self.refreshGaplessState();
                self.dirty_refresh = .fast_du;
            },
            .cycle_repeat => {
                self.repeat = self.repeat.next();
                self.refreshGaplessState();
                self.dirty_refresh = .fast_du;
            },
            .toggle_shuffle => {
                self.shuffle = !self.shuffle;
                self.dirty_refresh = .fast_du;
            },
            .volume_up => |steps| {
                self.dsp_state.volume.stepUp(steps);
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
                self.dirty_refresh = .fast_du;
            },
            .volume_down => |steps| {
                self.dsp_state.volume.stepDown(steps);
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
                self.dirty_refresh = .fast_du;
            },
            .toggle_mute => {
                self.dsp_state.volume.toggleMute();
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = if (self.dsp_state.volume.muted) 0 else self.dsp_state.volume.step });
                self.dirty_refresh = .fast_du;
            },
            .apply_eq_preset => |p| {
                self.dsp_state.applyPreset(p);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .eq_select_next_band => {
                self.dsp_state.selectNextBand();
                self.dirty_refresh = .fast_du;
            },
            .eq_select_prev_band => {
                self.dsp_state.selectPrevBand();
                self.dirty_refresh = .fast_du;
            },
            .eq_adjust_band => |delta| {
                self.dsp_state.adjustSelectedBand(delta);
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .toggle_eq => {
                self.dsp_state.toggleEq();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .cycle_crossfeed => {
                self.dsp_state.cycleCrossfeed();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .cycle_loudness => {
                self.dsp_state.cycleLoudness();
                self.emit(.{ .kind = .sync_dsp });
                self.dirty_refresh = .fast_du;
            },
            .select_output_route => |route| {
                const res = self.out_ctrl.setRoute(route);
                if (res.accepted) {
                    if (route == .se_3_5mm) {
                        self.dsp_state.volume.setLimit(dsp.VolumeControl.se_route_cap_step);
                    } else {
                        self.dsp_state.volume.setLimit(dsp.VolumeControl.max_step);
                    }
                    self.emit(.{
                        .kind = .set_output_route,
                        .route = route,
                        .amp_mode = self.out_ctrl.amp_mode,
                    });
                }
                self.dirty_refresh = .fast_du;
            },
            .select_amp_mode => |mode| {
                const res = self.out_ctrl.setAmpMode(mode);
                if (res.accepted) {
                    self.emit(.{
                        .kind = .set_amp_mode,
                        .route = self.out_ctrl.route,
                        .amp_mode = mode,
                    });
                }
                self.dirty_refresh = .fast_du;
            },
            .update_environment => |env| {
                const res = self.out_ctrl.updateEnvironment(env);
                if (res.lockout == .thermal_critical_mute and self.playback == .playing) {
                    self.playback = .paused;
                    self.emit(.{ .kind = .pause });
                } else if (res.demoted_to_portable) {
                    self.emit(.{
                        .kind = .set_amp_mode,
                        .route = self.out_ctrl.route,
                        .amp_mode = .portable,
                    });
                }
                self.dirty_refresh = .fast_du;
            },
            .recorder_start => {
                self.recorder.start();
                self.dirty_refresh = .fast_du;
            },
            .recorder_pause => {
                self.recorder.pause();
                self.dirty_refresh = .fast_du;
            },
            .recorder_stop_save => {
                _ = self.recorder.stopAndSave();
                self.dirty_refresh = .fast_du;
            },
            .recorder_select_source => |src| {
                self.recorder.selectSource(src) catch {};
                self.dirty_refresh = .fast_du;
            },
        }
    }

    pub fn tick(self: *DapApp, dt_ms: u32) void {
        if (self.recorder.state == .recording) {
            self.recorder.tick(dt_ms, -180);
        }
        if (self.playback != .playing or self.queue_len == 0) return;

        const next_pos: u64 = @as(u64, self.position_ms) + dt_ms;
        if (self.duration_ms > 0 and next_pos >= self.duration_ms) {
            self.advanceTrack(true);
            return;
        }
        self.position_ms = @intCast(@min(next_pos, std.math.maxInt(u32)));

        if (self.gapless_enabled and self.duration_ms > 5_000 and
            self.duration_ms - self.position_ms <= 5_000 and
            self.nextQueuedTrackId() != null)
        {
            self.gapless_status = .armed;
        }
    }

    pub fn setEqBand(self: *DapApp, band: usize, half_db: i8) error{InvalidBand}!void {
        try self.dsp_state.setBandHalfDb(band, half_db);
        self.dsp_state.selected_band = @intCast(band);
        self.emit(.{ .kind = .sync_dsp });
        self.dirty_refresh = .fast_du;
    }

    pub fn consumeRefreshHint(self: *DapApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }

    fn loadSingleAndPlay(self: *DapApp, track_id: u32) void {
        if (self.lib.findTrack(track_id) == null) return;
        const single = [_]u32{track_id};
        self.loadQueueAndPlay(&single, 0);
    }

    fn loadQueueAndPlay(self: *DapApp, track_ids: []const u32, start_index: usize) void {
        const count = @min(track_ids.len, max_queue_len);
        if (count == 0) return;
        self.persistCurrentAudiobookBookmark();
        for (0..count) |i| {
            self.queue[i] = track_ids[i];
        }
        self.queue_len = count;
        self.queue_index = @min(start_index, count - 1);
        self.startCurrentTrack(false);
        self.prev_screen = self.screen;
        self.screen = .now_playing;
        self.dirty_refresh = .quality_gc16;
    }

    fn startCurrentTrack(self: *DapApp, seamless_gapless: bool) void {
        const track = self.currentTrack() orelse {
            self.playback = .stopped;
            return;
        };
        self.duration_ms = track.duration_ms;
        self.position_ms = if (track.is_audiobook) track.resume_position_ms else track.cue_offset_ms;
        self.playback = if (self.out_ctrl.emergency_muted) .paused else .playing;
        self.cover_art = .{
            .track_id = track.id,
            .available = track.has_cover_art,
            .requested = track.has_cover_art,
            .decoded_generation = self.cover_art.decoded_generation +% 1,
        };
        self.gapless_status = if (!self.gapless_enabled)
            .disabled
        else if (seamless_gapless)
            .transitioned
        else if (self.nextQueuedTrackId() != null)
            .preloading_next
        else
            .idle;
        self.emit(.{
            .kind = .play_track,
            .track_id = track.id,
            .position_ms = self.position_ms,
        });
    }

    fn advanceTrack(self: *DapApp, from_eof: bool) void {
        if (self.queue_len == 0) return;
        self.persistCurrentAudiobookBookmark();

        if (self.repeat == .one and from_eof) {
            self.startCurrentTrack(self.gapless_enabled);
            return;
        }
        if (self.queue_index + 1 < self.queue_len) {
            self.queue_index += 1;
            self.startCurrentTrack(from_eof and self.gapless_enabled);
            self.dirty_refresh = .quality_gc16;
            return;
        }
        if (self.repeat == .all) {
            self.queue_index = 0;
            self.startCurrentTrack(from_eof and self.gapless_enabled);
            self.dirty_refresh = .quality_gc16;
            return;
        }
        self.playback = .stopped;
        self.position_ms = 0;
        self.gapless_status = if (self.gapless_enabled) .idle else .disabled;
        self.dirty_refresh = .fast_du;
    }

    fn retreatTrack(self: *DapApp) void {
        if (self.queue_len == 0) return;
        if (self.position_ms > 3_000) {
            self.seekTo(0);
            return;
        }
        if (self.queue_index > 0) {
            self.queue_index -= 1;
            self.startCurrentTrack(false);
            self.dirty_refresh = .quality_gc16;
        } else if (self.repeat == .all) {
            self.queue_index = self.queue_len - 1;
            self.startCurrentTrack(false);
            self.dirty_refresh = .quality_gc16;
        } else {
            self.seekTo(0);
        }
    }

    fn seekTo(self: *DapApp, target_ms: u32) void {
        if (self.queue_len == 0) return;
        self.position_ms = @min(target_ms, self.duration_ms);
        self.emit(.{
            .kind = .seek_ms,
            .track_id = self.queue[self.queue_index],
            .position_ms = self.position_ms,
        });
        self.dirty_refresh = .fast_du;
    }

    fn refreshGaplessState(self: *DapApp) void {
        if (!self.gapless_enabled) {
            self.gapless_status = .disabled;
        } else if (self.nextQueuedTrackId() != null) {
            self.gapless_status = .preloading_next;
        } else {
            self.gapless_status = .idle;
        }
    }

    fn persistCurrentAudiobookBookmark(self: *DapApp) void {
        const track = self.currentTrack() orelse return;
        if (!track.is_audiobook) return;
        self.lib.saveAudiobookBookmark(track.id, self.position_ms, track.chapter_index) catch {};
    }

    fn emit(self: *DapApp, cmd: DaemonCommand) void {
        self.last_command = cmd;
        self.command_seq +%= 1;
    }
};

test "dap end-to-end playback, gapless transition, eq, lockouts, and audiobook resume" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{
        .id = 10,
        .title = "Time",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 96_000,
        .bit_depth = 24,
        .duration_ms = 10_000,
        .has_cover_art = true,
    });
    try dap.lib.addTrack(.{
        .id = 11,
        .title = "The Great Gig in the Sky",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 96_000,
        .bit_depth = 24,
        .duration_ms = 12_000,
        .has_cover_art = true,
    });
    try dap.lib.addTrack(.{
        .id = 20,
        .title = "Foundation",
        .artist = "Isaac Asimov",
        .album = "Foundation",
        .codec = .opus,
        .sample_rate_hz = 48_000,
        .bit_depth = 16,
        .duration_ms = 60_000,
        .is_audiobook = true,
        .resume_position_ms = 15_000,
    });

    dap.handleAction(.{ .play_album = "DSOTM" });
    try std.testing.expectEqual(Screen.now_playing, dap.screen);
    try std.testing.expectEqual(PlaybackState.playing, dap.playback);
    try std.testing.expect(dap.cover_art.requested);
    try std.testing.expectEqual(GaplessStatus.preloading_next, dap.gapless_status);

    var badge: [32]u8 = undefined;
    try std.testing.expectEqualStrings("FLAC 96kHz/24-bit", dap.formatCurrentBadge(&badge));

    dap.tick(6_000);
    try std.testing.expectEqual(GaplessStatus.armed, dap.gapless_status);
    dap.tick(4_500);
    const next_tr = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 11), next_tr.id);
    try std.testing.expectEqual(GaplessStatus.transitioned, dap.gapless_status);

    dap.handleAction(.{ .seek_relative_ms = 5_000 });
    try std.testing.expectEqual(@as(u32, 5_000), dap.position_ms);

    // Output route safety cap + Desktop PD/thermal lockout flow.
    dap.handleAction(.{ .open_screen = .output_amp });
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .pd_contract_watts = 30, .thermal_tier = .normal } });
    dap.handleAction(.{ .select_amp_mode = .desktop });
    try std.testing.expectEqual(output.AmpMode.desktop, dap.out_ctrl.amp_mode);

    // Thermal critical pauses playback and demotes amp.
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .pd_contract_watts = 30, .thermal_tier = .critical_shutdown } });
    try std.testing.expectEqual(output.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);

    // Clear thermal fault and verify audiobook resume bookmark saves on suspend.
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = false, .thermal_tier = .normal } });
    dap.handleAction(.{ .play_track_id = 20 });
    try std.testing.expectEqual(@as(u32, 15_000), dap.position_ms);
    dap.tick(5_000);
    dap.onSuspend();
    const resumed_ab = dap.lib.findTrack(20) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 20_000), resumed_ab.resume_position_ms);
}

test "dap cue sheet, playlist playback, repeat modes, prev-track restart, eq and recorder screens" {
    var dap = DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "One", .artist = "A", .album = "Alb", .duration_ms = 10_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "Two", .artist = "A", .album = "Alb", .duration_ms = 10_000 });
    try dap.lib.addCueSheet(7, "Live CUE", "/Music/live.cue", &.{ 1, 2 });
    const pl = try dap.lib.createPlaylist(3, "Mix");
    try pl.appendTrack(2);
    try pl.appendTrack(1);

    // Play CUE sheet and verify repeat .one loops track 1 at EOF.
    dap.handleAction(.{ .play_cue_sheet = 7 });
    const cue_tr1 = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), cue_tr1.id);
    dap.handleAction(.cycle_repeat); // .all
    dap.handleAction(.cycle_repeat); // .one
    dap.tick(10_500);
    const cue_loop = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), cue_loop.id);

    // Switch to playlist, advance >3s then prev_track restarts at 0; second prev_track wraps in .all.
    dap.handleAction(.cycle_repeat); // .off
    dap.handleAction(.cycle_repeat); // .all
    dap.handleAction(.{ .play_playlist = 3 });
    const pl_tr2 = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), pl_tr2.id);
    dap.tick(4_000);
    dap.handleAction(.prev_track);
    try std.testing.expectEqual(@as(u32, 0), dap.position_ms);
    dap.handleAction(.prev_track);
    const pl_wrap = dap.currentTrack() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), pl_wrap.id);

    // EQ, crossfeed, loudness, mute, and recorder navigation flow.
    dap.handleAction(.{ .open_screen = .eq_editor });
    dap.handleAction(.{ .apply_eq_preset = .jazz });
    dap.handleAction(.eq_select_next_band);
    dap.handleAction(.{ .eq_adjust_band = 2 });
    dap.handleAction(.cycle_crossfeed);
    dap.handleAction(.cycle_loudness);
    try std.testing.expectEqual(dsp.EqPreset.custom, dap.dsp_state.preset);
    try std.testing.expectEqual(dsp.CrossfeedMode.subtle, dap.dsp_state.crossfeed);
    try std.testing.expectEqual(dsp.LoudnessNorm.replaygain_track, dap.dsp_state.loudness);

    dap.handleAction(.{ .open_screen = .recorder });
    dap.handleAction(.recorder_start);
    dap.tick(1_500);
    dap.handleAction(.recorder_stop_save);
    try std.testing.expectEqual(@as(u32, 1), dap.recorder.saved_clips);

    dap.handleAction(.back);
    try std.testing.expectEqual(Screen.eq_editor, dap.screen);
    dap.handleAction(.back);
    try std.testing.expectEqual(Screen.library, dap.screen);
}

test "dap app deep fault injection: live zero-duration tick overflow, u32 seq wrap, extreme seek, and empty queue guards" {
    var dap = DapApp.init();
    // Empty queue operations are safe no-ops.
    dap.handleAction(.toggle_play_pause);
    dap.handleAction(.next_track);
    dap.handleAction(.prev_track);
    dap.handleAction(.{ .seek_to_ms = 5000 });
    dap.handleAction(.{ .seek_relative_ms = std.math.minInt(i32) });
    dap.handleAction(.{ .play_track_id = 999 });
    dap.handleAction(.{ .play_album = "Missing" });
    dap.handleAction(.{ .play_cue_sheet = 99 });
    dap.handleAction(.{ .play_playlist = 99 });
    try std.testing.expectEqual(PlaybackState.stopped, dap.playback);

    // Zero-duration live stream must saturate position_ms instead of @intCast panicking.
    try dap.lib.addTrack(.{ .id = 50, .title = "Live Stream", .artist = "Radio", .album = "Stream", .duration_ms = 0 });
    dap.command_seq = std.math.maxInt(u32);
    dap.cover_art.decoded_generation = std.math.maxInt(u32);
    dap.handleAction(.{ .play_track_id = 50 });
    try std.testing.expectEqual(@as(u32, 0), dap.command_seq);
    try std.testing.expectEqual(@as(u32, 0), dap.cover_art.decoded_generation);

    dap.position_ms = std.math.maxInt(u32) - 10;
    dap.tick(100);
    try std.testing.expectEqual(std.math.maxInt(u32), dap.position_ms);

    // Extreme signed seek deltas clamp safely to [0, duration_ms].
    try dap.lib.addTrack(.{ .id = 51, .title = "Finite", .artist = "A", .album = "B", .duration_ms = 20_000 });
    dap.handleAction(.{ .play_track_id = 51 });
    dap.handleAction(.{ .seek_relative_ms = std.math.maxInt(i32) });
    try std.testing.expectEqual(@as(u32, 20_000), dap.position_ms);
    dap.handleAction(.{ .seek_relative_ms = std.math.minInt(i32) });
    try std.testing.expectEqual(@as(u32, 0), dap.position_ms);

    // setEqBand updates DSP, selects band, emits sync_dsp, and rejects invalid band.
    const seq_before = dap.command_seq;
    try dap.setEqBand(3, 6);
    try std.testing.expectEqual(DaemonCommandKind.sync_dsp, dap.last_command.kind);
    try std.testing.expectEqual(seq_before +% 1, dap.command_seq);
    try std.testing.expectEqual(@as(u8, 3), dap.dsp_state.selected_band);
    try std.testing.expectError(error.InvalidBand, dap.setEqBand(99, 0));

    // Emergency mute refuses toggle_play_pause resume.
    dap.handleAction(.{ .update_environment = .{ .thermal_tier = .critical_shutdown } });
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);
    dap.handleAction(.toggle_play_pause);
    try std.testing.expectEqual(PlaybackState.paused, dap.playback);
}
