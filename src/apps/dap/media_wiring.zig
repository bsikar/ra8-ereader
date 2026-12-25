//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase-3 wiring for the first-party Audiophile DAP app:
//! - `MediaBridge(fw_os_audio)`: indexes `WavDecoder`, `DsdDecoder`,
//!   `parseId3v2`/`parseFlacMetadata`, and `parseCueSheet` into `MusicLibrary`,
//!   and mirrors `AudioRecorder.meterSnapshot()` into `DapApp.recorder`.
//! - `PersistenceBridge(fw_os)`: persists volume, route, EQ, DSP toggles, and
//!   audiobook resume bookmarks in `fw_os.StateStore`.
//! - `UiShell(fw_os)`: wires `fw_os.ui.ListView`, `ModalDialog`, and
//!   `ToastQueue` for library browsing, lockout alerts, and status toasts.

const std = @import("std");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");

/// Namespaced StateStore keys for DAP preferences (namespace 0x20).
pub const StoreKeys = struct {
    pub const namespace_id: u8 = 0x20;
    pub const eq_preset_local: u8 = 0x01;
    pub const eq_enabled_local: u8 = 0x02;
    pub const crossfeed_local: u8 = 0x03;
    pub const loudness_local: u8 = 0x04;
    pub const gapless_local: u8 = 0x05;
    pub const repeat_local: u8 = 0x06;
    pub const shuffle_local: u8 = 0x07;
    pub const last_track_id_local: u8 = 0x08;
    pub const last_pos_ms_local: u8 = 0x09;
};

/// Typed bridge connecting `fw_os_audio` Phase-3 decoders, metadata parsers,
/// CUE parser, and `AudioRecorder` directly into `MusicLibrary` and `DapApp`.
pub fn MediaBridge(comptime AudioMod: type) type {
    return struct {
        pub fn mapCodec(codec: AudioMod.AudioCodec) dap_lib.Codec {
            return switch (codec) {
                .flac => .flac,
                .alac => .alac,
                .wav => .wav,
                .dsd64 => .dsd64,
                .dsd128 => .dsd128,
                .dsd256 => .dsd256,
                .dsd512 => .dsd512,
                .mp3 => .mp3,
                .aac => .aac,
                .opus => .opus,
                else => .flac,
            };
        }

        pub fn indexFromMetadata(
            lib: *dap_lib.MusicLibrary,
            track_id: u32,
            folder: []const u8,
            meta: *const AudioMod.TrackMetadata,
        ) dap_lib.LibraryError!void {
            const title_str = if (meta.title.slice().len > 0) meta.title.slice() else "Untitled";
            const artist_str = if (meta.artist.slice().len > 0) meta.artist.slice() else "Unknown Artist";
            const album_str = if (meta.album.slice().len > 0) meta.album.slice() else "Unknown Album";
            try lib.addTrack(.{
                .id = track_id,
                .title = title_str,
                .artist = artist_str,
                .album = album_str,
                .folder = folder,
                .codec = mapCodec(meta.codec),
                .sample_rate_hz = if (meta.sample_rate_hz > 0) meta.sample_rate_hz else 44_100,
                .bit_depth = if (meta.bit_depth > 0) meta.bit_depth else 16,
                .duration_ms = meta.duration_ms,
                .track_no = if (meta.track_number > 0) meta.track_number else 1,
                .disc_no = if (meta.disc_number > 0) @intCast(@min(meta.disc_number, 255)) else 1,
                .has_cover_art = meta.cover_art.present,
            });
        }

        pub fn indexWavStream(
            lib: *dap_lib.MusicLibrary,
            track_id: u32,
            title: []const u8,
            artist: []const u8,
            album: []const u8,
            folder: []const u8,
            wav: *const AudioMod.WavDecoder,
        ) dap_lib.LibraryError!void {
            const info = wav.info();
            try lib.addTrack(.{
                .id = track_id,
                .title = title,
                .artist = artist,
                .album = album,
                .folder = folder,
                .codec = .wav,
                .sample_rate_hz = info.sample_rate_hz,
                .bit_depth = info.bit_depth,
                .duration_ms = info.durationMs(),
            });
        }

        pub fn indexDsdStream(
            lib: *dap_lib.MusicLibrary,
            track_id: u32,
            title: []const u8,
            artist: []const u8,
            album: []const u8,
            folder: []const u8,
            dsd: *const AudioMod.DsdDecoder,
        ) dap_lib.LibraryError!void {
            const info = dsd.info();
            try lib.addTrack(.{
                .id = track_id,
                .title = title,
                .artist = artist,
                .album = album,
                .folder = folder,
                .codec = mapCodec(info.codec),
                .sample_rate_hz = info.sample_rate_hz,
                .bit_depth = 1,
                .duration_ms = info.durationMs(),
            });
        }

        pub fn importCueSheet(
            lib: *dap_lib.MusicLibrary,
            cue_id: u16,
            cue_path: []const u8,
            folder: []const u8,
            cue_text: []const u8,
            total_duration_ms: u32,
            base_track_id: u32,
        ) !usize {
            const parsed = try AudioMod.metadata.parseCueSheet(cue_text, total_duration_ms);
            const entries = parsed.slice();
            var ids: [dap_lib.max_cue_tracks]u32 = @splat(0);
            var added: usize = 0;

            for (entries, 0..) |*entry, i| {
                if (added >= dap_lib.max_cue_tracks) break;
                const tid = std.math.add(u32, base_track_id, @intCast(i)) catch return error.LibraryFull;
                const end_ms = if (entry.end_ms > entry.start_ms) entry.end_ms else total_duration_ms;
                const dur = end_ms -| entry.start_ms;
                try lib.addTrack(.{
                    .id = tid,
                    .title = if (entry.title.slice().len > 0) entry.title.slice() else "CUE Track",
                    .artist = if (entry.performer.slice().len > 0)
                        entry.performer.slice()
                    else if (parsed.album_performer.slice().len > 0)
                        parsed.album_performer.slice()
                    else
                        "Unknown Artist",
                    .album = if (parsed.album_title.slice().len > 0) parsed.album_title.slice() else "CUE Album",
                    .folder = folder,
                    .codec = .flac,
                    .sample_rate_hz = 44_100,
                    .bit_depth = 16,
                    .duration_ms = dur,
                    .track_no = entry.track_number,
                    .cue_offset_ms = entry.start_ms,
                });
                ids[added] = tid;
                added += 1;
            }
            const sheet_title = if (parsed.album_title.slice().len > 0) parsed.album_title.slice() else "CUE Sheet";
            try lib.addCueSheet(cue_id, sheet_title, cue_path, ids[0..added]);
            return added;
        }

        pub fn syncRecorderMeter(app: *dap_app.DapApp, rec: *const AudioMod.AudioRecorder) void {
            const m = rec.meterSnapshot();
            app.recorder.peak_dbfs_tenths = std.math.clamp(m.peak_dbfs_x10, -960, 0);
            if (rec.isRecording()) {
                app.recorder.state = .recording;
                if (app.recorder.sample_rate_hz > 0) {
                    const ms: u64 = (m.frames_recorded * 1000) / app.recorder.sample_rate_hz;
                    app.recorder.elapsed_ms = @intCast(@min(ms, dap_out.MicRecorderStub.max_clip_ms));
                }
            }
        }
    };
}

/// Persists and restores DAP settings and playback preferences via `fw_os.StateStore`.
pub fn PersistenceBridge(comptime Os: type) type {
    return struct {
        pub fn save(app: *const dap_app.DapApp, store: *Os.StateStore) !void {
            _ = try store.putI32(Os.StateKey.AUDIO_VOLUME_HALF_DB, app.dsp_state.volume.deciDb());
            _ = try store.putU32(Os.StateKey.AUDIO_ROUTE, @backingInt(app.out_ctrl.route));
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.eq_preset_local), @backingInt(app.dsp_state.preset));
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.eq_enabled_local), app.dsp_state.eq_enabled);
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.crossfeed_local), @backingInt(app.dsp_state.crossfeed));
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.loudness_local), @backingInt(app.dsp_state.loudness));
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.gapless_local), app.gapless_enabled);
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.repeat_local), @backingInt(app.repeat));
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.shuffle_local), app.shuffle);
            if (app.currentTrack()) |tr| {
                _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.last_track_id_local), tr.id);
                _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.last_pos_ms_local), app.position_ms);
            }
        }

        pub fn load(app: *dap_app.DapApp, store: *const Os.StateStore) void {
            if (store.getI32(Os.StateKey.AUDIO_VOLUME_HALF_DB)) |deci_db| {
                const neg_deci: i64 = -@as(i64, deci_db);
                const atten: u32 = @intCast(std.math.clamp(@divTrunc(neg_deci, 5), 0, dap_dsp.VolumeControl.max_step));
                app.dsp_state.volume.setStep(@intCast(dap_dsp.VolumeControl.max_step - atten));
            }
            if (store.getU32(Os.StateKey.AUDIO_ROUTE)) |r| {
                if (r < 4) _ = app.out_ctrl.setRoute(@fromBackingInt(@intCast(r)));
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.eq_preset_local))) |p| {
                if (p < 10) app.dsp_state.applyPreset(@fromBackingInt(@intCast(p)));
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.eq_enabled_local))) |en| {
                if (app.dsp_state.eq_enabled != en) app.dsp_state.toggleEq();
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.crossfeed_local))) |cf| {
                if (cf < 4) app.dsp_state.crossfeed = @fromBackingInt(@intCast(cf));
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.loudness_local))) |ln| {
                if (ln < 4) app.dsp_state.loudness = @fromBackingInt(@intCast(ln));
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.gapless_local))) |g| {
                app.gapless_enabled = g;
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.repeat_local))) |rep| {
                if (rep < 3) app.repeat = @fromBackingInt(@intCast(rep));
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.shuffle_local))) |sh| {
                app.shuffle = sh;
            }
        }
    };
}

/// Wires `fw_os.ui` (`ListView`, `ModalDialog`, `ToastQueue`) into the DAP app.
pub fn UiShell(comptime Os: type) type {
    return struct {
        const Self = @This();

        list: Os.ui.ListView = .{ .row_height = 88 },
        modal: Os.ui.ModalDialog = .{},
        toasts: Os.ui.ToastQueue = .{},
        theme_mode: Os.ui.ThemeMode = .light,

        pub fn syncListCount(self: *Self, app: *const dap_app.DapApp) void {
            self.list.item_count = app.lib.track_count;
            if (app.lib.track_count > 0) {
                self.list.selected_index = @min(app.selected_index, app.lib.track_count - 1);
            } else {
                self.list.selected_index = null;
            }
        }

        pub fn notifyLockout(self: *Self, reason: dap_out.LockoutReason) void {
            if (reason == .none) return;
            const msg = reason.bannerText();
            self.modal.openAlert("AMP SAFETY LOCKOUT", msg);
            _ = self.toasts.push(msg, 3500);
        }

        pub fn pushNotice(self: *Self, msg: []const u8) void {
            _ = self.toasts.push(msg, 2500);
        }

        pub fn handleTouch(self: *Self, app: *dap_app.DapApp, viewport: Os.Rect, touch: Os.TouchEvent) bool {
            if (self.modal.isOpen()) {
                const res = self.modal.handleTouch(viewport, touch);
                return res != .none;
            }
            if (app.screen == .library and touch.action == .tap) {
                self.syncListCount(app);
                const list_rect = Os.Rect{
                    .x = 0,
                    .y = 128,
                    .w = viewport.w,
                    .h = viewport.h -| 210,
                };
                if (self.list.hitTest(list_rect, touch.x, touch.y)) |idx| {
                    app.selected_index = idx;
                    if (idx < app.lib.track_count) {
                        app.handleAction(.{ .play_track_id = app.lib.tracks[idx].id });
                        self.pushNotice("Playing track");
                        return true;
                    }
                }
            }
            return false;
        }

        pub fn tick(self: *Self, dt_ms: u32) bool {
            return self.toasts.tick(dt_ms);
        }

        pub fn renderOverlays(self: *const Self, app: *const dap_app.DapApp, canvas: *Os.Canvas) Os.RefreshMode {
            const theme = Os.ui.Theme.forMode(self.theme_mode);
            if (app.screen == .library and self.list.item_count > 0) {
                const list_rect = Os.Rect{
                    .x = 0,
                    .y = 128,
                    .w = canvas.width(),
                    .h = canvas.height() -| 210,
                };
                self.list.renderScrollbar(canvas, list_rect, &theme);
            }
            var mode: Os.RefreshMode = .none;
            if (self.toasts.current() != null) {
                mode = self.toasts.render(canvas, &theme);
            }
            if (self.modal.isOpen()) {
                mode = self.modal.render(canvas, &theme);
            }
            return mode;
        }
    };
}

const StubStore = struct {
    pub const StateKey = struct {
        pub const AUDIO_VOLUME_HALF_DB: u16 = 0x0007;
        pub const AUDIO_ROUTE: u16 = 0x0008;
        pub fn appKey(ns: u8, local: u8) u16 {
            return (@as(u16, ns) << 8) | local;
        }
    };
    pub const StateStore = struct {
        u32_keys: [16]u16 = @splat(0),
        u32_vals: [16]u32 = @splat(0),
        u32_len: usize = 0,
        vol_deci_db: ?i32 = null,
        pub fn putI32(self: *StateStore, key: u16, v: i32) !bool {
            if (key == StateKey.AUDIO_VOLUME_HALF_DB) self.vol_deci_db = v;
            return true;
        }
        pub fn getI32(self: *const StateStore, key: u16) ?i32 {
            if (key == StateKey.AUDIO_VOLUME_HALF_DB) return self.vol_deci_db;
            return null;
        }
        pub fn putU32(self: *StateStore, key: u16, v: u32) !bool {
            for (0..self.u32_len) |i| {
                if (self.u32_keys[i] == key) {
                    self.u32_vals[i] = v;
                    return true;
                }
            }
            if (self.u32_len < 16) {
                self.u32_keys[self.u32_len] = key;
                self.u32_vals[self.u32_len] = v;
                self.u32_len += 1;
            }
            return true;
        }
        pub fn getU32(self: *const StateStore, key: u16) ?u32 {
            for (0..self.u32_len) |i| {
                if (self.u32_keys[i] == key) return self.u32_vals[i];
            }
            return null;
        }
        pub fn putBool(self: *StateStore, key: u16, v: bool) !bool {
            return self.putU32(key, if (v) 1 else 0);
        }
        pub fn getBool(self: *const StateStore, key: u16) ?bool {
            const v = self.getU32(key) orelse return null;
            return v != 0;
        }
    };
};

test "dap persistence bridge round-trips volume, route, eq, crossfeed, loudness, and repeat" {
    var dap1 = dap_app.DapApp.init();
    dap1.dsp_state.volume.setStep(150);
    _ = dap1.out_ctrl.setRoute(.bal_4_4mm);
    dap1.dsp_state.applyPreset(.jazz);
    dap1.dsp_state.cycleCrossfeed();
    dap1.dsp_state.cycleLoudness();
    dap1.repeat = .all;
    dap1.shuffle = true;

    var store = StubStore.StateStore{};
    try PersistenceBridge(StubStore).save(&dap1, &store);

    var dap2 = dap_app.DapApp.init();
    PersistenceBridge(StubStore).load(&dap2, &store);
    try std.testing.expectEqual(@as(u8, 150), dap2.dsp_state.volume.step);
    try std.testing.expectEqual(dap_out.OutputRoute.bal_4_4mm, dap2.out_ctrl.route);
    try std.testing.expectEqual(dap_dsp.EqPreset.jazz, dap2.dsp_state.preset);
    try std.testing.expectEqual(dap_dsp.CrossfeedMode.subtle, dap2.dsp_state.crossfeed);
    try std.testing.expectEqual(dap_dsp.LoudnessNorm.replaygain_track, dap2.dsp_state.loudness);
    try std.testing.expectEqual(dap_app.RepeatMode.all, dap2.repeat);
    try std.testing.expect(dap2.shuffle);
}

test "dap persistence bridge fault injection: minInt(i32) volume, OOB enums, and eq_enabled preamp sync" {
    var store = StubStore.StateStore{};
    _ = try store.putI32(StubStore.StateKey.AUDIO_VOLUME_HALF_DB, std.math.minInt(i32));
    _ = try store.putU32(StubStore.StateKey.AUDIO_ROUTE, 999);
    _ = try store.putU32(StubStore.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.eq_preset_local), @backingInt(dap_dsp.EqPreset.bass_boost));
    _ = try store.putBool(StubStore.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.eq_enabled_local), false);
    _ = try store.putU32(StubStore.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.crossfeed_local), 99);
    _ = try store.putU32(StubStore.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.loudness_local), 99);
    _ = try store.putU32(StubStore.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.repeat_local), 99);

    var dap = dap_app.DapApp.init();
    PersistenceBridge(StubStore).load(&dap, &store);
    try std.testing.expectEqual(@as(u8, 0), dap.dsp_state.volume.step);
    try std.testing.expectEqual(dap_out.OutputRoute.se_3_5mm, dap.out_ctrl.route);
    try std.testing.expect(!dap.dsp_state.eq_enabled);
    // Disabling EQ via persistence must recompute preamp headroom back to 0!
    try std.testing.expectEqual(@as(i8, 0), dap.dsp_state.preamp_half_db);
    try std.testing.expectEqual(dap_dsp.CrossfeedMode.off, dap.dsp_state.crossfeed);
    try std.testing.expectEqual(dap_dsp.LoudnessNorm.off, dap.dsp_state.loudness);
    try std.testing.expectEqual(dap_app.RepeatMode.off, dap.repeat);

    // Positive maxInt(i32) volume clamps safely to max_step (199).
    _ = try store.putI32(StubStore.StateKey.AUDIO_VOLUME_HALF_DB, std.math.maxInt(i32));
    PersistenceBridge(StubStore).load(&dap, &store);
    try std.testing.expectEqual(dap_dsp.VolumeControl.max_step, dap.dsp_state.volume.step);
}
