//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party Home Launcher controller unifying the app grid (E-Reader,
//! Music/DAP, Camera, Settings + discovered `.fwapp` third-party apps),
//! recent activity feed, and pull-down quick-toggles shade.

const std = @import("std");
const registry = @import("registry.zig");
const recent = @import("recent.zig");
const quick_shade = @import("quick_shade.zig");

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const LaunchIntent = struct {
    app_id_buf: [registry.max_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    pending: bool = false,

    pub fn appId(self: *const LaunchIntent) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }
};

pub const Action = union(enum) {
    select_tile_index: usize,
    launch_selected,
    launch_app_id: []const u8,
    launch_recent_index: usize,
    next_page,
    prev_page,
    register_fwapp: registry.FwappDescriptor,
    unregister_fwapp: []const u8,
    record_activity: struct {
        kind: recent.ActivityKind,
        app_id: []const u8,
        label: []const u8,
        subtitle: []const u8,
        timestamp_s: u64,
    },
    clear_recent,
    shade_open,
    shade_close,
    shade_toggle,
    shade_set_warm: u8,
    shade_set_cool: u8,
    shade_step_warm: i8,
    shade_step_cool: i8,
    shade_frontlight_preset: quick_shade.FrontlightPreset,
    shade_toggle_wifi,
    shade_toggle_bt,
    shade_cycle_audio_route,
    shade_cycle_refresh_mode,
    shade_full_refresh,
};

pub const LauncherApp = struct {
    pub const app_id: []const u8 = "launcher";
    pub const app_title: []const u8 = "Home";

    reg: registry.AppRegistry = registry.AppRegistry.initWithFirstParty(),
    recent_feed: recent.RecentActivity = recent.RecentActivity.init(),
    shade: quick_shade.QuickShade = quick_shade.QuickShade.init(),
    pending_launch: LaunchIntent = .{},
    dirty_refresh: RefreshHint = .quality_gc16,
    last_timestamp_s: u64 = 0,

    pub fn init() LauncherApp {
        return .{};
    }

    pub fn handleAction(self: *LauncherApp, action: Action) void {
        switch (action) {
            .select_tile_index => |idx| {
                if (idx < self.reg.count) {
                    self.reg.selected_index = idx;
                    self.reg.page_index = idx / self.reg.itemsPerPage();
                    self.dirty_refresh = .fast_du;
                }
            },
            .launch_selected => {
                if (self.reg.selected_index < self.reg.count) {
                    const id = self.reg.entries[self.reg.selected_index].id();
                    self.emitLaunch(id);
                }
            },
            .launch_app_id => |id| {
                self.emitLaunch(id);
            },
            .launch_recent_index => |idx| {
                if (idx < self.recent_feed.count) {
                    const id = self.recent_feed.items[idx].appId();
                    self.emitLaunch(id);
                }
            },
            .next_page => {
                self.reg.nextPage();
                self.dirty_refresh = .quality_gc16;
            },
            .prev_page => {
                self.reg.prevPage();
                self.dirty_refresh = .quality_gc16;
            },
            .register_fwapp => |desc| {
                self.reg.registerFwapp(desc) catch return;
                self.dirty_refresh = .quality_gc16;
            },
            .unregister_fwapp => |id| {
                self.reg.unregisterFwapp(id) catch return;
                self.dirty_refresh = .quality_gc16;
            },
            .record_activity => |act| {
                self.last_timestamp_s = act.timestamp_s;
                self.recent_feed.record(act.kind, act.app_id, act.label, act.subtitle, act.timestamp_s);
                self.dirty_refresh = .fast_du;
            },
            .clear_recent => {
                self.recent_feed.clear();
                self.dirty_refresh = .fast_du;
            },
            .shade_open => {
                self.shade.setOpen(true);
                self.dirty_refresh = .fast_du;
            },
            .shade_close => {
                self.shade.setOpen(false);
                self.dirty_refresh = .quality_gc16;
            },
            .shade_toggle => {
                self.shade.toggleOpen();
                self.dirty_refresh = if (self.shade.open) .fast_du else .quality_gc16;
            },
            .shade_set_warm => |pct| {
                self.shade.setWarmPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .shade_set_cool => |pct| {
                self.shade.setCoolPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .shade_step_warm => |d| {
                self.shade.stepWarm(d);
                self.dirty_refresh = .fast_du;
            },
            .shade_step_cool => |d| {
                self.shade.stepCool(d);
                self.dirty_refresh = .fast_du;
            },
            .shade_frontlight_preset => |p| {
                self.shade.applyFrontlightPreset(p);
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_wifi => {
                self.shade.toggleWifi();
                self.dirty_refresh = .fast_du;
            },
            .shade_toggle_bt => {
                self.shade.toggleBt();
                self.dirty_refresh = .fast_du;
            },
            .shade_cycle_audio_route => {
                self.shade.cycleAudioRoute();
                self.dirty_refresh = .fast_du;
            },
            .shade_cycle_refresh_mode => {
                self.shade.cycleRefreshMode();
                self.dirty_refresh = .fast_du;
            },
            .shade_full_refresh => {
                self.shade.requestFullRefresh();
                self.dirty_refresh = .quality_gc16;
            },
        }
    }

    /// Maps a portrait 1072x1448 viewport tap to a grid tile index (3x3 layout).
    pub fn hitTestGridTile(self: *const LauncherApp, x: u16, y: u16, viewport_w: u16, viewport_h: u16) ?usize {
        if (self.shade.open or viewport_w == 0 or viewport_h == 0) return null;
        if (x >= viewport_w or y >= viewport_h) return null;
        const grid_top: u16 = 48;
        const grid_bottom: u16 = @intCast((@as(u32, viewport_h) * 65) / 100);
        if (grid_bottom <= grid_top or y < grid_top or y >= grid_bottom) return null;

        const cols: u16 = self.reg.grid_cols;
        const rows: u16 = self.reg.grid_rows;
        if (cols == 0 or rows == 0) return null;
        const cell_w = viewport_w / cols;
        const cell_h = (grid_bottom - grid_top) / rows;
        if (cell_w == 0 or cell_h == 0) return null;

        const col: usize = @min(@as(usize, x / cell_w), @as(usize, cols - 1));
        const row: usize = @min(@as(usize, (y - grid_top) / cell_h), @as(usize, rows - 1));
        const local_idx = row * cols + col;
        const global_idx = self.reg.page_index * self.reg.itemsPerPage() + local_idx;
        if (global_idx >= self.reg.count) return null;
        return global_idx;
    }

    pub fn consumeLaunchIntent(self: *LauncherApp) ?[]const u8 {
        if (!self.pending_launch.pending) return null;
        self.pending_launch.pending = false;
        return self.pending_launch.appId();
    }

    pub fn consumeRefreshHint(self: *LauncherApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }

    fn emitLaunch(self: *LauncherApp, id: []const u8) void {
        const entry = self.reg.recordLaunch(id) orelse return;
        const n = @min(id.len, registry.max_id_len);
        @memcpy(self.pending_launch.app_id_buf[0..n], id[0..n]);
        self.pending_launch.app_id_len = @intCast(n);
        self.pending_launch.pending = true;
        self.shade.setOpen(false);
        self.last_timestamp_s +|= 1;
        self.recent_feed.record(.app_launch, entry.id(), entry.title(), "Opened", self.last_timestamp_s);
        self.dirty_refresh = .quality_gc16;
    }
};

test "launcher grid hit-testing, fwapp launch, recent activity, and quick shade controls" {
    var home = LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.2.0",
        .signature_verified = true,
    } });
    try std.testing.expectEqual(@as(usize, 5), home.reg.count);

    // Hit test top-left (reader = 0) and middle-center (notes.fwapp = 4) on 1072x1408 viewport.
    try std.testing.expectEqual(@as(?usize, 0), home.hitTestGridTile(100, 120, 1072, 1408));
    try std.testing.expectEqual(@as(?usize, 4), home.hitTestGridTile(500, 400, 1072, 1408));

    home.handleAction(.{ .select_tile_index = 4 });
    home.handleAction(.launch_selected);
    const launched = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("notes.fwapp", launched);
    const notes_entry = home.reg.find("notes.fwapp") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), notes_entry.launch_count);
    try std.testing.expectEqualStrings("notes.fwapp", home.recent_feed.items[0].appId());

    // Shade blocks background grid taps until closed.
    home.handleAction(.shade_open);
    try std.testing.expect(home.hitTestGridTile(100, 120, 1072, 1408) == null);
    home.handleAction(.{ .shade_set_warm = 70 });
    home.handleAction(.shade_toggle_wifi);
    home.handleAction(.shade_cycle_audio_route);
    home.handleAction(.shade_close);
    try std.testing.expectEqual(@as(u8, 70), home.shade.frontlight_warm_pct);
    try std.testing.expect(home.shade.wifi_enabled);
    try std.testing.expectEqual(quick_shade.AudioRoute.bal_4_4mm, home.shade.audio_route);
}

test "launcher hitTestGridTile rejects OOB coords, tiny viewports, zero grid, and saturates timestamp" {
    var home = LauncherApp.init();
    // Out-of-bounds X/Y must never launch rightmost tile.
    try std.testing.expect(home.hitTestGridTile(1072, 120, 1072, 1408) == null);
    try std.testing.expect(home.hitTestGridTile(65_000, 120, 1072, 1408) == null);
    try std.testing.expect(home.hitTestGridTile(100, 1408, 1072, 1408) == null);
    // Tiny viewport where grid_bottom <= grid_top returns null cleanly.
    try std.testing.expect(home.hitTestGridTile(10, 50, 100, 60) == null);
    // Zero grid dimensions never divide by zero.
    home.reg.grid_cols = 0;
    try std.testing.expect(home.hitTestGridTile(100, 120, 1072, 1408) == null);
    home.reg.grid_cols = 3;
    home.reg.grid_rows = 0;
    try std.testing.expect(home.hitTestGridTile(100, 120, 1072, 1408) == null);
    home.reg.grid_rows = 3;

    // Launch timestamp saturates at maxInt(u64) instead of wrapping/panicking.
    home.last_timestamp_s = std.math.maxInt(u64);
    home.handleAction(.{ .launch_app_id = "reader" });
    try std.testing.expectEqual(std.math.maxInt(u64), home.last_timestamp_s);
    const reader_intent = home.consumeLaunchIntent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("reader", reader_intent);
}
