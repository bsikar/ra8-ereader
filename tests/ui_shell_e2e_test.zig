//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cross-subsystem UI Shell E2E test suite verifying real interoperability across:
//! - `fw_os.{input_buttons, status_bar, overlay_ctrl, locale, power_policy, state_store}`
//! - `fw_drv_display.{compositor, widgets, screensaver, transitions, waveform_sched, blit}`
//! - `launcher` (`src/apps/launcher/` -- `LauncherApp`, `UiShell`, `PersistenceBridge`)
//!
//! Covers Light/Dark polarity toggles, RTL locales (`ar-SA`/`he-IL`) &
//! high-contrast/font-scale invariants, critical modal preemption & focus trap,
//! `power+vol_down` screenshot chords & handedness remap, `HitMap` touch
//! dispatch, and sleep -> `GC16` -> HV-off transitions.

const std = @import("std");
const os = @import("fw_os");
const disp = @import("fw_drv_display");
const launcher = @import("launcher");

const blit = disp.blit;
const dcomp = disp.compositor;
const widgets = disp.widgets;
const screensaver = disp.screensaver;
const transitions = disp.transitions;
const wsched = disp.waveform_sched;

const PANEL_W: u16 = 320;
const PANEL_H: u16 = 240;
const STRIDE: usize = (@as(usize, PANEL_W) + 1) / 2;

const DemoPanelCtx = struct {
    pal: widgets.Palette = widgets.Palette.forTheme(.light),
    hits: widgets.HitMap = .{},
    active_tab: u8 = 0,
    wifi_on: bool = false,
    warm_permille: u16 = 450,
    title_label: []const u8 = "RA8P1 Home",
    draw_calls: u32 = 0,

    fn draw(raw_ctx: ?*anyopaque, surface: *blit.Surface, _: blit.Rect) void {
        const ptr = raw_ctx orelse return;
        const self: *DemoPanelCtx = @ptrCast(@alignCast(ptr));
        self.draw_calls += 1;
        self.hits.clear();

        surface.fillRect(surface.bounds(), self.pal.surface_bg);

        const tabs = [_][]const u8{ "Home", "Books", "Audio" };
        widgets.drawTabBar(surface, .{
            .id = 10,
            .bounds = .{ .x = 8, .y = 8, .w = 304, .h = 34 },
            .labels = &tabs,
            .active_index = self.active_tab,
            .focused = true,
        }, self.pal, &self.hits);

        widgets.drawListRow(surface, .{
            .id = 20,
            .bounds = .{ .x = 8, .y = 50, .w = 304, .h = 44 },
            .title = "Wi-Fi",
            .subtitle = "2.4 GHz",
            .icon = .wifi_3,
            .accessory = .{ .toggle = self.wifi_on },
        }, self.pal, &self.hits);

        widgets.drawListRow(surface, .{
            .id = 21,
            .bounds = .{ .x = 8, .y = 98, .w = 304, .h = 44 },
            .title = "Frontlight",
            .icon = .frontlight,
            .accessory = .{ .slider = .{ .value_permille = self.warm_permille } },
        }, self.pal, &self.hits);

        widgets.drawProgressBar(surface, .{
            .bounds = .{ .x = 8, .y = 148, .w = 304, .h = 20 },
            .value_permille = 760,
            .label = self.title_label,
            .show_percent = true,
        }, self.pal);

        widgets.drawButton(surface, .{
            .id = 30,
            .bounds = .{ .x = 8, .y = 178, .w = 148, .h = 42 },
            .label = "Launch",
            .icon = .book,
            .variant = .primary,
            .focused = true,
        }, self.pal, &self.hits);

        widgets.drawTextInput(surface, .{
            .id = 31,
            .bounds = .{ .x = 164, .y = 178, .w = 148, .h = 42 },
            .text = "Dune",
            .caret_pos = 4,
        }, self.pal, &self.hits);
    }
};

const ModalLayerCtx = struct {
    fill: u4 = 15,
    border: u4 = 0,
    draws: u32 = 0,

    fn draw(raw_ctx: ?*anyopaque, surface: *blit.Surface, _: blit.Rect) void {
        const ptr = raw_ctx orelse return;
        const self: *ModalLayerCtx = @ptrCast(@alignCast(ptr));
        self.draws += 1;
        const r = surface.clip;
        surface.fillRect(r, self.fill);
        surface.strokeRect(r, 2, self.border);
    }
};

fn makeOsCanvas(fb: []u8, w: u16, h: u16, dirty: *os.DirtyTracker) os.Canvas {
    return .{
        .pixels = fb,
        .fb_width = w,
        .fb_height = h,
        .format = .gray8,
        .viewport = os.Rect.init(0, 0, w, h),
        .dirty = dirty,
    };
}

test "E2E: Light/Dark polarity toggle across DisplayPrefs, StatusBarController, fw_drv_display.Compositor, and widgets" {
    // 1. OS status bar across Light -> unchanged skip -> Dark inversion.
    const sb_w: u16 = 640;
    const sb_h: u16 = 40;
    var sb_fb: [@as(usize, sb_w) * @as(usize, sb_h)]u8 = @splat(0);
    var sb_dirty = os.DirtyTracker.init(sb_w, sb_h, 8);
    var sb_canvas = makeOsCanvas(&sb_fb, sb_w, sb_h, &sb_dirty);

    var prefs = os.DisplayPrefs{
        .locale = .en_US,
        .theme_mode = .light,
        .high_contrast = false,
        .font_scale_pct = 100,
    };

    var sb_model = os.StatusBarModel{
        .hour = 21,
        .minute = 15,
        .battery = .{ .pct = 84, .charging = true, .pd_desktop = true },
        .wifi_state = .connected,
        .wifi_rssi_dbm = -54,
        .bt_enabled = true,
        .bt_connected = true,
        .bt_codec = .ldac,
        .audio_route = .bal_4_4mm,
        .audio_playing = true,
        .audio_amp_desktop = true,
        .frontlight_enabled = true,
        .frontlight_pct = 55,
        .sync_state = .syncing,
        .sync_progress_pct = 60,
        .thermal_state = .warm,
    };
    sb_model.setTitle("Home");

    var sb_ctrl = os.StatusBarController.init(.{});
    const light_theme = prefs.effectiveTheme();
    try std.testing.expect(sb_ctrl.renderIfChanged(&sb_model, &light_theme, &sb_canvas));
    try std.testing.expectEqual(os.WHITE, sb_canvas.getPixel(1, 1));
    try std.testing.expectEqual(os.BLACK, sb_canvas.getPixel(1, sb_h - 1));
    sb_dirty.clear();

    // Unchanged frame is skipped cleanly (zero E-Ink dirty rect).
    try std.testing.expect(!sb_ctrl.renderIfChanged(&sb_model, &light_theme, &sb_canvas));
    try std.testing.expect(!sb_dirty.isDirty());

    // Toggle to Dark mode -> status bar inverts cleanly.
    prefs.theme_mode = prefs.theme_mode.toggled();
    const dark_theme = prefs.effectiveTheme();
    try std.testing.expect(sb_ctrl.renderIfChanged(&sb_model, &dark_theme, &sb_canvas));
    try std.testing.expectEqual(os.BLACK, sb_canvas.getPixel(1, 1));
    try std.testing.expectEqual(os.WHITE, sb_canvas.getPixel(1, sb_h - 1));

    // 2. Display-driver Compositor + widgets Light -> Dark single-pass nibble inversion.
    var front_buf: [STRIDE * PANEL_H]u8 = @splat(0xFF);
    var front = try blit.Surface.init(&front_buf, PANEL_W, PANEL_H);

    var panel_ctx = DemoPanelCtx{};
    var comp = dcomp.Compositor{};
    try comp.addLayer(.{
        .id = 1,
        .role = .app_viewport,
        .bounds = front.bounds(),
        .ctx = &panel_ctx,
        .draw_fn = DemoPanelCtx.draw,
    });

    const light_res = comp.compose(&front);
    try std.testing.expectEqual(@as(u8, 1), light_res.drawn_layers);
    try std.testing.expect(!light_res.dark_inverted);
    try std.testing.expectEqual(@as(u4, 15), front.getPixel(1, 1));

    comp.setTheme(.dark);
    const dark_res = comp.compose(&front);
    try std.testing.expect(dark_res.dark_inverted);
    try std.testing.expect(dark_res.surface_crc32 != light_res.surface_crc32);
    try std.testing.expectEqual(@as(u4, 0), front.getPixel(1, 1));

    // 3. Launcher UiShell theme tracks polarity toggle cleanly.
    const Shell = launcher.UiShell(os);
    var shell = Shell{};
    try std.testing.expectEqual(os.ui.ThemeMode.light, shell.theme_mode);
    shell.theme_mode = shell.theme_mode.toggled();
    try std.testing.expectEqual(os.ui.ThemeMode.dark, shell.theme_mode);
}

test "E2E: RTL locales (ar-SA, he-IL), locale formatting, and high-contrast font-scale invariants" {
    const ar = os.LocaleId.parseBcp47("ar-SA") orelse return error.TestUnexpectedResult;
    const he = os.LocaleId.parseBcp47("he-IL") orelse return error.TestUnexpectedResult;
    const de = os.LocaleId.parseBcp47("de-DE") orelse return error.TestUnexpectedResult;

    try std.testing.expect(ar.isRtl());
    try std.testing.expect(he.isRtl());
    try std.testing.expectEqual(os.TextDir.rtl, ar.textDir());
    try std.testing.expectEqual(os.TextDir.rtl, he.textDir());
    try std.testing.expectEqual(os.TextDir.ltr, de.textDir());

    // Zero-heap formatting for telemetry & media readouts across locales.
    var buf: [64]u8 = @splat(0);
    try std.testing.expectEqualStrings("38.5 C", os.locale.formatTemperature(ar, .metric, 385, &buf));
    try std.testing.expectEqualStrings("38,5 C", os.locale.formatTemperature(de, .metric, 385, &buf));
    try std.testing.expectEqualStrings("101.3 F", os.locale.formatTemperature(.en_US, .imperial, 385, &buf));
    try std.testing.expectEqualStrings("44.1 kHz", os.locale.formatSampleRate(he, 44_100, &buf));
    try std.testing.expectEqualStrings("2.5 MB", os.locale.formatBytes(ar, 2560 * 1024, &buf));
    try std.testing.expectEqualStrings("1h 15m", os.locale.formatDuration(4500, .compact, &buf));
    try std.testing.expectEqualStrings("04:05", os.locale.formatDuration(245, .clock, &buf));

    // High-contrast + large-print preference invariants enforce safe clamps in Light & Dark.
    const adversarial = os.DisplayPrefs{
        .locale = he,
        .theme_mode = .light,
        .high_contrast = true,
        .font_scale_pct = 400,
        .line_height_pct = 95,
        .margin_px = 0,
    };
    try std.testing.expect(!adversarial.isValid());

    const safe = adversarial.sanitize();
    try std.testing.expect(safe.isValid());
    try std.testing.expect(safe.isRtl());
    try std.testing.expectEqual(os.locale.MAX_FONT_SCALE_PCT, safe.font_scale_pct);
    try std.testing.expectEqual(@as(u16, 120), safe.line_height_pct);
    try std.testing.expectEqual(os.locale.MIN_MARGIN_PX, safe.margin_px);
    try std.testing.expect(safe.scaledLineHeightPx(18) >= safe.scaledFontPx(18));

    const hc_light = safe.effectiveTheme();
    try std.testing.expect(os.locale.meetsHighContrast(&hc_light));
    try std.testing.expect(os.locale.contrastDelta(hc_light.fg, hc_light.bg) >= 14);
    try std.testing.expect(os.locale.contrastDelta(hc_light.muted, hc_light.bg) >= os.locale.MIN_HIGH_CONTRAST_DELTA);

    var safe_dark = safe;
    safe_dark.theme_mode = .dark;
    const hc_dark = safe_dark.effectiveTheme();
    try std.testing.expect(os.locale.meetsHighContrast(&hc_dark));
    try std.testing.expectEqual(os.BLACK, hc_dark.bg);
    try std.testing.expectEqual(os.WHITE, hc_dark.fg);
}

test "E2E: Critical modal preemption, focus trap, Quick Shade preemption, and z-ordered compositor layers" {
    const vp = os.Rect.init(0, 0, PANEL_W, PANEL_H);
    var ov = os.OverlayController.init(.{ .shade_inactivity_timeout_ms = 12_000 });
    const app = launcher.LauncherApp.init();
    const shade_snap = os.ui.ShadeSnapshot{};

    // Open Quick Shade, normal modal, and normal toast.
    try std.testing.expect(ov.openShade());
    const m_norm = ov.pushConfirm("Format SD?", "Erase all files?", .{ .priority = .normal }) orelse return error.TestUnexpectedResult;
    const t_norm = ov.pushToast("Syncing library", .{ .priority = .normal, .duration_ms = 4_000 }) orelse return error.TestUnexpectedResult;
    _ = ov.tick(1_000);
    try std.testing.expectEqual(@as(u32, 3_000), (ov.activeToast() orelse return error.TestUnexpectedResult).remaining_ms);

    // Push critical thermal modal with back-button trap: preempts normal modal AND closes Quick Shade.
    const m_crit = ov.pushAlert("Thermal Critical", "Cooling down", .{
        .priority = .critical,
        .trap_back_button = true,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(m_crit, (ov.activeModal() orelse return error.TestUnexpectedResult).id);
    try std.testing.expect(!ov.shade.isOpen());
    try std.testing.expectEqual(os.FocusTarget.modal, ov.focusTarget());
    try std.testing.expect(!ov.openShade());

    // Back button is trapped; launcher must receive zero leaked page turns.
    const prev_page = app.reg.page_index;
    const back_res = ov.handleButton(.{ .button = .back, .pressed = true });
    try std.testing.expect(back_res == .consumed);
    const page_res = ov.handleButton(.{ .button = .page_next, .pressed = true });
    try std.testing.expect(page_res == .consumed);
    try std.testing.expectEqual(prev_page, app.reg.page_index);

    // Export z-ordered layers from OverlayController and mirror into fw_drv_display.Compositor.
    const exported = ov.toCompositorLayers(vp);
    try std.testing.expectEqual(@as(u8, 2), exported.count);
    try std.testing.expectEqual(os.OverlayKind.toast, exported.slice()[0].kind);
    try std.testing.expectEqual(os.OverlayKind.modal, exported.slice()[1].kind);
    try std.testing.expectEqual(os.RefreshMode.gc16, exported.recommended_refresh);
    try std.testing.expect(exported.traps_input);

    var fb: [STRIDE * PANEL_H]u8 = @splat(0xFF);
    var surface = try blit.Surface.init(&fb, PANEL_W, PANEL_H);
    var bg_ctx = DemoPanelCtx{};
    var modal_ctx = ModalLayerCtx{};
    var comp = dcomp.Compositor{};
    try comp.addLayer(.{
        .id = 1,
        .role = .app_viewport,
        .bounds = surface.bounds(),
        .ctx = &bg_ctx,
        .draw_fn = DemoPanelCtx.draw,
    });
    const m_rect = exported.slice()[1].rect;
    try comp.addLayer(.{
        .id = 2,
        .role = .modal_dialog,
        .bounds = .{ .x = m_rect.x, .y = m_rect.y, .w = m_rect.w, .h = m_rect.h },
        .backdrop_dim = true,
        .preferred_mode = .gc16,
        .ctx = &modal_ctx,
        .draw_fn = ModalLayerCtx.draw,
    });
    const comp_res = comp.compose(&surface);
    try std.testing.expect(comp_res.backdrop_dim_applied);
    try std.testing.expectEqual(@as(u32, 1), modal_ctx.draws);

    // Dismiss critical modal -> suspended normal modal resumes cleanly.
    try std.testing.expect(ov.dismissModal(m_crit));
    try std.testing.expectEqual(m_norm, (ov.activeModal() orelse return error.TestUnexpectedResult).id);

    // High-priority toast preempts normal toast, expires, and normal toast resumes with 3s TTL.
    const t_high = ov.pushToast("Thermal Foldback", .{ .priority = .high, .duration_ms = 1_500 }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(t_high, (ov.activeToast() orelse return error.TestUnexpectedResult).id);
    const tick_res = ov.tick(1_500);
    try std.testing.expectEqual(@as(u8, 1), tick_res.expired_toast_count);
    try std.testing.expectEqual(t_norm, (ov.activeToast() orelse return error.TestUnexpectedResult).id);
    try std.testing.expectEqual(@as(u32, 3_000), (ov.activeToast() orelse return error.TestUnexpectedResult).remaining_ms);

    // Dismiss remaining modal -> touch passes back through to app.
    try std.testing.expect(ov.dismissModal(m_norm));
    try std.testing.expect(ov.handleTouch(vp, .{ .action = .tap, .x = 20, .y = 20 }, shade_snap) == .pass_to_app);
}

test "E2E: Hardware button debouncer, power+vol_down screenshot chord, handedness remap, and AF-lock" {
    const maskOf = os.input_buttons.maskOf;
    var buttons = os.ButtonInputProcessor.init(.{
        .debounce_ms = 20,
        .chord_hold_ms = 250,
        .af_lock_hold_ms = 40,
        .long_power_ms = 3_000,
        .force_reset_ms = 10_000,
        .handedness = .right_handed,
    });
    var ov = os.OverlayController.init(.{});
    var app = launcher.LauncherApp.init();

    // Register extra fwapp tiles so page navigation has multiple tiles.
    app.handleAction(.{ .register_fwapp = .{
        .id = "chess",
        .title = "Chess",
        .version = "1.0",
        .icon = .third_party,
        .signature_verified = true,
    } });

    // Contact bounce (< 20ms) produces zero events.
    _ = buttons.update(maskOf(&.{.page_bottom}), 10);
    _ = buttons.update(0, 10);
    try std.testing.expectEqual(@as(usize, 0), buttons.pendingCount());

    // Left-hand remap flips physical page_top -> logical page_next.
    buttons.setHandedness(.left_handed);
    _ = buttons.update(maskOf(&.{.page_top}), 20);
    const nav_act = buttons.popAction() orelse return error.TestUnexpectedResult;
    const nav_ev = nav_act.toButtonEvent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(os.Button.page_next, nav_ev.button);
    try std.testing.expect(ov.handleButton(nav_ev) == .pass_to_app);
    app.handleAction(.{ .select_tile_index = 1 });
    try std.testing.expectEqual(@as(usize, 1), app.reg.selected_index);
    _ = buttons.update(0, 20);
    _ = buttons.popAction();

    // `power + volume_down` screenshot chord triggers toast and suppresses sleep & volume blip.
    const ss_chord = maskOf(&.{ .power, .volume_down });
    _ = buttons.update(maskOf(&.{.power}), 20);
    _ = buttons.update(ss_chord, 20);
    _ = buttons.update(ss_chord, 250);
    const chord_act = buttons.popAction() orelse return error.TestUnexpectedResult;
    try std.testing.expect(chord_act.eql(.{ .chord = .screenshot }));
    _ = ov.pushToast("Screenshot saved", .{ .priority = .normal, .duration_ms = 2_000 });
    try std.testing.expectEqualStrings("Screenshot saved", (ov.activeToast() orelse return error.TestUnexpectedResult).message());

    _ = buttons.update(0, 20);
    try std.testing.expectEqual(@as(usize, 0), buttons.pendingCount());

    // Two-stage camera half-press AF-lock -> full shutter -> AF-release.
    _ = buttons.update(maskOf(&.{.shutter_half}), 20);
    _ = buttons.update(maskOf(&.{.shutter_half}), 40);
    try std.testing.expect(buttons.isAfLocked());
    try std.testing.expect((buttons.popAction() orelse return error.TestUnexpectedResult).eql(.{ .chord = .camera_af_lock }));
    _ = buttons.update(maskOf(&.{ .shutter_half, .shutter_full }), 20);
    try std.testing.expect((buttons.popAction() orelse return error.TestUnexpectedResult).eql(.{ .button = .{ .button = .shutter, .pressed = true } }));
    _ = buttons.update(0, 20);
    var drain: [4]os.InputAction = undefined;
    const drained = buttons.drainActions(&drain);
    try std.testing.expectEqual(@as(usize, 2), drained);
    try std.testing.expect(!buttons.isAfLocked());

    // Long power (3s) -> shutdown modal; continued hold to 10s -> unconditional force_reset.
    const pwr = maskOf(&.{.power});
    _ = buttons.update(pwr, 20);
    _ = buttons.update(pwr, 3_000);
    try std.testing.expect((buttons.popAction() orelse return error.TestUnexpectedResult).eql(.{ .chord = .power_long_shutdown }));
    _ = ov.pushConfirm("Power Off?", "Shut down RA8P1?", .{ .priority = .high });
    try std.testing.expectEqual(os.FocusTarget.modal, ov.focusTarget());

    _ = buttons.update(pwr, 7_000);
    try std.testing.expect((buttons.popAction() orelse return error.TestUnexpectedResult).eql(.{ .chord = .force_reset }));
}

test "E2E: fw_drv_display widgets + HitMap touch dispatch drives LauncherApp and Compositor diff schedule" {
    var front_buf: [STRIDE * PANEL_H]u8 = @splat(0xFF);
    var prev_buf: [STRIDE * PANEL_H]u8 = @splat(0xFF);
    var front = try blit.Surface.init(&front_buf, PANEL_W, PANEL_H);
    var prev = try blit.Surface.init(&prev_buf, PANEL_W, PANEL_H);
    var sched = wsched.WaveformScheduler{};

    var panel_ctx = DemoPanelCtx{};
    var comp = dcomp.Compositor{};
    try comp.addLayer(.{
        .id = 1,
        .role = .app_viewport,
        .bounds = front.bounds(),
        .ctx = &panel_ctx,
        .draw_fn = DemoPanelCtx.draw,
    });

    // Initial full compose populates HitMap and commits baseline frame.
    const first = try comp.composeAndSchedule(&front, &prev, &sched, 25, 1_000);
    try std.testing.expect(first.damage_rect != null);
    try std.testing.expect(panel_ctx.hits.len >= 5);

    var app = launcher.LauncherApp.init();
    var sb_model = os.StatusBarModel{};

    // 1. Tap second tab ("Books") via HitMap.
    const tab_hit = panel_ctx.hits.hitTest(160, 24) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(widgets.HitKind.tab_segment, tab_hit.kind);
    try std.testing.expectEqual(@as(u8, 1), tab_hit.sub_index);
    panel_ctx.active_tab = tab_hit.sub_index;

    // 2. Tap Wi-Fi row toggle via HitMap -> dispatches LauncherApp.shade_toggle_wifi.
    var toggle_rect: ?blit.Rect = null;
    var slider_rect: ?blit.Rect = null;
    for (panel_ctx.hits.regions[0..panel_ctx.hits.len]) |reg| {
        if (reg.id == 20 and reg.kind == .row_toggle) toggle_rect = reg.rect;
        if (reg.id == 21 and reg.kind == .row_slider) slider_rect = reg.rect;
    }
    const tr = toggle_rect orelse return error.TestUnexpectedResult;
    const wifi_hit = panel_ctx.hits.hitTest(tr.x + tr.w / 2, tr.y + tr.h / 2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(widgets.HitKind.row_toggle, wifi_hit.kind);
    const was_wifi = app.shade.wifi_enabled;
    app.handleAction(.shade_toggle_wifi);
    try std.testing.expectEqual(!was_wifi, app.shade.wifi_enabled);
    panel_ctx.wifi_on = app.shade.wifi_enabled;

    // 3. Drag frontlight slider via HitMap -> updates LauncherApp & StatusBarModel.
    const sr = slider_rect orelse return error.TestUnexpectedResult;
    const sl_hit = panel_ctx.hits.hitTest(sr.x + (sr.w * 3) / 4, sr.y + sr.h / 2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(widgets.HitKind.row_slider, sl_hit.kind);
    const permille = sl_hit.slider_permille orelse return error.TestUnexpectedResult;
    try std.testing.expect(permille >= 650 and permille <= 850);
    const pct: u8 = @intCast((@as(u32, permille) * 100) / 1000);
    app.handleAction(.{ .shade_set_warm = pct });
    panel_ctx.warm_permille = permille;
    sb_model.frontlight_enabled = true;
    sb_model.frontlight_pct = pct;
    try std.testing.expectEqual(pct, sb_model.frontlight_pct);

    // 4. Tap primary Launch button via HitMap -> launches selected app on LauncherApp.
    const btn_hit = panel_ctx.hits.hitTest(80, 198) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(widgets.HitKind.button, btn_hit.kind);
    try std.testing.expectEqual(@as(u16, 30), btn_hit.id);
    app.handleAction(.launch_selected);
    try std.testing.expect(app.consumeLaunchIntent() != null);

    // 5. Dirty recompose diffs against previous frame and schedules waveform refresh.
    try comp.markLayerDirty(1);
    const second = try comp.composeAndSchedule(&front, &prev, &sched, 25, 1_500);
    try std.testing.expect(second.diff.tiles_changed > 0);
    try std.testing.expect(second.scheduled_refresh != null);
}

test "E2E: Sleep -> screensaver render -> GC16 commit -> HV-off transition with PowerPolicy and StateStore" {
    // 1. PowerPolicy drives active -> dim -> screensaver -> sleep on inactivity.
    var policy = os.PowerPolicy.init(.{
        .dim_after_ms = 5_000,
        .screensaver_after_ms = 10_000,
        .sleep_after_ms = 20_000,
        .deep_sleep_after_ms = 60_000,
    });
    const d1 = policy.tick(10_000, .{}, .{}, .{}, false);
    try std.testing.expectEqual(os.PowerMode.screensaver, d1.mode);
    const d2 = policy.tick(10_000, .{}, .{}, .{}, false);
    try std.testing.expectEqual(os.PowerMode.sleep, d2.mode);
    try std.testing.expect(!policy.wakeMaskForMode(.deep_sleep).allows(.touch));
    try std.testing.expect(policy.wakeMaskForMode(.deep_sleep).allows(.power_button));

    // 2. Persist LauncherApp state atomically to fw_os.StateStore before entering sleep.
    var app = launcher.LauncherApp.init();
    app.handleAction(.{ .shade_set_warm = 62 });
    app.handleAction(.{ .shade_set_cool = 24 });

    var backing = os.MemorySlotStorage{};
    var store = os.StateStore.init();
    const Persist = launcher.PersistenceBridge(os);
    try Persist.save(&app, &store, "reader");
    try std.testing.expect(try store.commit(backing.storage()));

    var restored_store = os.StateStore.init();
    const mrep = restored_store.mount(backing.storage());
    try std.testing.expect(mrep.slot_a_valid or mrep.slot_b_valid);
    try std.testing.expect(mrep.generation >= 1);
    var restored_app = launcher.LauncherApp.init();
    const last_id = Persist.load(&restored_app, &restored_store) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("reader", last_id);
    try std.testing.expectEqual(@as(u8, 62), restored_app.shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 24), restored_app.shade.frontlight_cool_pct);

    // 3. Render sleep screensaver, drain dim -> GC16 commit -> HV-off transition.
    var fb: [STRIDE * PANEL_H]u8 = @splat(0xFF);
    var surface = try blit.Surface.init(&fb, PANEL_W, PANEL_H);
    var planner = transitions.TransitionPlanner{};
    var sched = wsched.WaveformScheduler{};

    const ss_res = try screensaver.renderAndStartSleepTransition(&surface, .{
        .kind = .clock_badge,
        .time_text = "23:05",
        .date_text = "Thu Dec 25",
        .battery_pct = 84,
        .charging = false,
        .temp_c = 25,
        .start_frontlight_permille = 620,
    }, &planner, 4);
    try std.testing.expect(ss_res.hv_power_down_required);
    try std.testing.expect(ss_res.surface_crc32 != 0);

    const finish = try screensaver.finishSleepToHvOff(&planner, &sched, 5_000);
    try std.testing.expect(finish.steps >= 5);
    try std.testing.expect(finish.gc16_committed);
    try std.testing.expect(finish.hv_powered_down);

    // 4. Critical low-battery warning screensaver renders distinct frame & enforces HV-off.
    var crit_planner = transitions.TransitionPlanner{};
    const crit_res = try screensaver.renderAndStartSleepTransition(&surface, .{
        .kind = .critical_warning,
        .warning_reason = .low_battery,
        .battery_pct = 2,
        .temp_c = 25,
        .start_frontlight_permille = 100,
    }, &crit_planner, 2);
    try std.testing.expect(crit_res.surface_crc32 != ss_res.surface_crc32);
    const crit_finish = try screensaver.finishSleepToHvOff(&crit_planner, &sched, 9_000);
    try std.testing.expect(crit_finish.gc16_committed);
    try std.testing.expect(crit_finish.hv_powered_down);
}

test "E2E: out-of-bounds touch coordinates, modal overflow/cancel recovery, and huge button debounce dt_ms" {
    const vp = os.Rect.init(0, 0, PANEL_W, PANEL_H);
    var ov = os.OverlayController.init(.{ .shade_inactivity_timeout_ms = 5_000 });
    const shade_snap = os.ui.ShadeSnapshot{};

    // Out-of-bounds touch coordinates stay safe and pass cleanly when no overlay traps them.
    const oob_res = ov.handleTouch(vp, .{ .action = .tap, .x = 65_000, .y = 65_000 }, shade_snap);
    try std.testing.expect(oob_res == .pass_to_app);

    // Quick Shade auto-closes after inactivity timeout even under huge tick delta without overflow.
    try std.testing.expect(ov.openShade());
    try std.testing.expect(ov.shade.isOpen());
    _ = ov.tick(std.math.maxInt(u32));
    try std.testing.expect(!ov.shade.isOpen());

    // Dismissing nonexistent modal ID returns false cleanly without corrupting active state.
    try std.testing.expect(!ov.dismissModal(9999));

    // ButtonInputProcessor handles extreme dt_ms timestamps without overflow and releases cleanly.
    const maskOf = os.input_buttons.maskOf;
    var buttons = os.ButtonInputProcessor.init(.{
        .debounce_ms = 20,
        .chord_hold_ms = 250,
        .af_lock_hold_ms = 40,
        .long_power_ms = 3_000,
        .force_reset_ms = 10_000,
    });
    _ = buttons.update(maskOf(&.{.page_bottom}), 0);
    _ = buttons.update(maskOf(&.{.page_bottom}), 25);
    _ = buttons.update(0, 1_000_000);
    try std.testing.expect(buttons.pendingCount() >= 1);
}

test "E2E: multi-app switching under thermal and low-battery pressure preserves audio and desktop-amp lockout" {
    const StressApp = struct {
        suspends: u32 = 0,
        resumes: u32 = 0,
        frames: u32 = 0,
        pub fn onSuspend(self: *@This(), _: *os.AppContext) void {
            self.suspends += 1;
        }
        pub fn onResume(self: *@This(), _: *os.AppContext) void {
            self.resumes += 1;
        }
        pub fn onFrame(self: *@This(), _: *os.AppContext, _: *os.Canvas) void {
            self.frames += 1;
        }
    };

    var os_inst = os.Os.init(.{});
    var reader_app = StressApp{};
    var dap_app = StressApp{};
    var camera_app = StressApp{};
    var settings_app = StressApp{};
    _ = try os_inst.registerApp(os.App.from(StressApp, &reader_app, .{ .id = "reader", .title = "Reader", .icon = .book, .kind = .first_party }));
    _ = try os_inst.registerApp(os.App.from(StressApp, &dap_app, .{ .id = "dap", .title = "Music", .icon = .music, .kind = .first_party }));
    _ = try os_inst.registerApp(os.App.from(StressApp, &camera_app, .{ .id = "camera", .title = "Camera", .icon = .camera, .kind = .first_party }));
    _ = try os_inst.registerApp(os.App.from(StressApp, &settings_app, .{ .id = "settings", .title = "Settings", .icon = .settings, .kind = .first_party }));

    // Start background DAP playback on desktop amp while PD is healthy and board is cool.
    _ = os_inst.services.power.updateStatus(.{
        .battery_pct = 80,
        .voltage_mv = 7800,
        .charging = true,
        .usb_connected = true,
        .pd_desktop_ready = true,
    });
    _ = os_inst.services.thermal.updateStatus(os.ThermalStatus.classify(320, 310, 350));
    try os_inst.services.audio.setOutputRoute(.bal_4_4mm);
    try os_inst.services.audio.play();
    try os_inst.services.audio.setAmpModeGuarded(.desktop, os_inst.services.power.status(), os_inst.services.thermal.status());
    try std.testing.expectEqual(os.AmpMode.desktop, os_inst.services.audio.status().amp_mode);

    var policy = os.PowerPolicy.init(.{
        .low_batt_warn_pct = 15,
        .low_batt_critical_pct = 8,
    });
    var ov = os.OverlayController.init(.{});
    const app_ids = [_][]const u8{ "reader", "dap", "camera", "settings" };

    // Escalate thermal & battery pressure while rapidly switching across all 4 first-party apps.
    var step: usize = 0;
    while (step < 16) : (step += 1) {
        try os_inst.launchApp(app_ids[step % app_ids.len]);
        const batt: u8 = @intCast(20 -| step);
        const amp_temp: i16 = @intCast(380 + step * 22);
        const pwr = os.PowerStatus{
            .battery_pct = batt,
            .voltage_mv = 6900,
            .charging = false,
            .usb_connected = false,
            .pd_desktop_ready = false,
        };
        const th = os.ThermalStatus.classify(360 + @as(i16, @intCast(step * 15)), 340, amp_temp);
        _ = os_inst.services.power.updateStatus(pwr);
        _ = os_inst.services.thermal.updateStatus(th);
        _ = os_inst.services.audio.enforceSafety(pwr, th);
        var ctx = os_inst.makeContext();
        _ = os_inst.apps.handleMemoryPressure(.critical, &ctx, &os_inst.bus);
        _ = os_inst.runTick(50);

        const dec = policy.tick(50, pwr, th, .{ .warm = 60, .cool = 40 }, false);
        if (dec.nag == .low_warning or dec.nag == .critical_warning) {
            _ = ov.pushAlert("Low Battery", "Plug in USB-C PD", .{ .priority = .critical });
        }
    }

    // Background audio survives app switching, desktop amp folded down safely, and all apps cycled cleanly.
    try std.testing.expect(os_inst.services.audio.isMiniPlayerActive());
    try std.testing.expectEqual(os.AmpMode.portable, os_inst.services.audio.status().amp_mode);
    try std.testing.expectEqual(@as(u32, 3), reader_app.resumes);
    try std.testing.expectEqual(@as(u32, 4), reader_app.suspends);
    try std.testing.expectEqual(@as(u32, 3), dap_app.resumes);
    try std.testing.expectEqual(@as(u32, 4), dap_app.suspends);
    try std.testing.expectEqual(@as(u32, 3), camera_app.resumes);
    try std.testing.expectEqual(@as(u32, 4), camera_app.suspends);
    try std.testing.expectEqual(@as(u32, 3), settings_app.resumes);
    try std.testing.expectEqual(@as(u32, 3), settings_app.suspends);
    try std.testing.expect(reader_app.frames >= 4 and settings_app.frames >= 4);
    try std.testing.expect(ov.activeModal() != null);
}

test "E2E: fw_os OtaManager A/B trial-boot rollback, downgrade veto, and mid-write power-loss recovery" {
    const FakeVerifier = struct {
        accept: bool = true,
        fn verify(raw: *anyopaque, _: *const [32]u8, _: *const [64]u8, _: *const os.ota_manager_mod.OtaImageHeader) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.accept;
        }
        fn iface(self: *@This()) os.ota_manager_mod.OtaSignatureVerifier {
            return .{ .ptr = @ptrCast(self), .verify = verify };
        }
    };

    var flash = os.ota_manager_mod.MemoryOtaFlash(2048){};
    var verifier = FakeVerifier{ .accept = true };
    var ota = os.ota_manager_mod.OtaManager.init(flash.ops(), verifier.iface(), true);
    const boot0 = try ota.onBoot(null);
    try std.testing.expectEqual(os.ota_manager_mod.OtaSlot.slot_a, boot0.active_slot);
    try std.testing.expect(!boot0.rolled_back);

    const healthy_pwr = os.PowerStatus{ .battery_pct = 75, .charging = false };

    // 1. Mid-write simulated power loss fails chunk write and preserves slot A cleanly.
    var image_v11: [512]u8 = undefined;
    for (&image_v11, 0..) |*b, i| b.* = @truncate((i * 13) ^ 0xA5);
    var hash_v11: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&image_v11, &hash_v11, .{});
    const hdr_v11 = os.ota_manager_mod.OtaImageHeader{
        .version = .{ .major = 1, .minor = 1, .patch = 0 },
        .security_epoch = 2,
        .image_size = image_v11.len,
        .expected_sha256 = hash_v11,
        .signature = @splat(0x55),
    };

    flash.fail_after_writes = 1;
    try ota.beginUpdate(hdr_v11, healthy_pwr);
    try ota.writeChunk(0, image_v11[0..256]);
    try std.testing.expectError(os.ota_manager_mod.OtaManagerError.FlashFailed, ota.writeChunk(256, image_v11[256..512]));
    ota.abortUpdate();
    flash.fail_after_writes = null;
    flash.write_calls = 0;

    // Reboot after aborted flash must stay on slot A without rollback penalty.
    var ota_after_loss = os.ota_manager_mod.OtaManager.init(flash.ops(), verifier.iface(), true);
    const boot_loss = try ota_after_loss.onBoot(null);
    try std.testing.expectEqual(os.ota_manager_mod.OtaSlot.slot_a, boot_loss.active_slot);
    try std.testing.expect(!boot_loss.rolled_back);

    // 2. Stage valid v1.1 into slot B and exhaust trial boot budget without confirm -> automatic rollback to slot A.
    try ota_after_loss.beginUpdate(hdr_v11, healthy_pwr);
    try ota_after_loss.writeChunk(0, image_v11[0..256]);
    try ota_after_loss.writeChunk(256, image_v11[256..512]);
    try ota_after_loss.finalizeAndArmTrialBoot();

    var trial1 = os.ota_manager_mod.OtaManager.init(flash.ops(), verifier.iface(), true);
    const b1 = try trial1.onBoot(null);
    try std.testing.expectEqual(os.ota_manager_mod.OtaSlot.slot_b, b1.active_slot);
    try std.testing.expect(b1.trial_in_progress);

    var trial2 = os.ota_manager_mod.OtaManager.init(flash.ops(), verifier.iface(), true);
    const b2 = try trial2.onBoot(null);
    try std.testing.expectEqual(os.ota_manager_mod.OtaSlot.slot_b, b2.active_slot);
    try std.testing.expect(b2.trial_in_progress);

    // Third boot exceeds max_trial_boots=2 and automatically rolls back to slot A.
    var trial3 = os.ota_manager_mod.OtaManager.init(flash.ops(), verifier.iface(), true);
    const b3 = try trial3.onBoot(null);
    try std.testing.expectEqual(os.ota_manager_mod.OtaSlot.slot_a, b3.active_slot);
    try std.testing.expect(b3.rolled_back);
    try std.testing.expectEqual(@as(u32, 1), trial3.meta.rollbacks_performed);

    // 3. Stage v1.1 again, confirm trial boot -> epoch advances to 2 -> downgrade to epoch 1 vetoed.
    try trial3.beginUpdate(hdr_v11, healthy_pwr);
    try trial3.writeChunk(0, &image_v11);
    try trial3.finalizeAndArmTrialBoot();
    var good_boot = os.ota_manager_mod.OtaManager.init(flash.ops(), verifier.iface(), true);
    const bg = try good_boot.onBoot(null);
    try std.testing.expectEqual(os.ota_manager_mod.OtaSlot.slot_b, bg.active_slot);
    try good_boot.confirmTrialBoot();
    try std.testing.expectEqual(@as(u32, 1), good_boot.meta.updates_confirmed);

    var downgrade_hdr = hdr_v11;
    downgrade_hdr.version = .{ .major = 1, .minor = 0, .patch = 9 };
    downgrade_hdr.security_epoch = 1;
    try std.testing.expectError(
        os.ota_manager_mod.OtaManagerError.RollbackRejected,
        good_boot.beginUpdate(downgrade_hdr, healthy_pwr),
    );
}
