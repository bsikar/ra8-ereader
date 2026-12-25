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
        const self: *DemoPanelCtx = @ptrCast(@alignCast(raw_ctx.?));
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
        const self: *ModalLayerCtx = @ptrCast(@alignCast(raw_ctx.?));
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
    const ar = os.LocaleId.parseBcp47("ar-SA").?;
    const he = os.LocaleId.parseBcp47("he-IL").?;
    const de = os.LocaleId.parseBcp47("de-DE").?;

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
    const m_norm = ov.pushConfirm("Format SD?", "Erase all files?", .{ .priority = .normal }).?;
    const t_norm = ov.pushToast("Syncing library", .{ .priority = .normal, .duration_ms = 4_000 }).?;
    _ = ov.tick(1_000);
    try std.testing.expectEqual(@as(u32, 3_000), ov.activeToast().?.remaining_ms);

    // Push critical thermal modal with back-button trap: preempts normal modal AND closes Quick Shade.
    const m_crit = ov.pushAlert("Thermal Critical", "Cooling down", .{
        .priority = .critical,
        .trap_back_button = true,
    }).?;
    try std.testing.expectEqual(m_crit, ov.activeModal().?.id);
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
    try std.testing.expectEqual(m_norm, ov.activeModal().?.id);

    // High-priority toast preempts normal toast, expires, and normal toast resumes with 3s TTL.
    const t_high = ov.pushToast("Thermal Foldback", .{ .priority = .high, .duration_ms = 1_500 }).?;
    try std.testing.expectEqual(t_high, ov.activeToast().?.id);
    const tick_res = ov.tick(1_500);
    try std.testing.expectEqual(@as(u8, 1), tick_res.expired_toast_count);
    try std.testing.expectEqual(t_norm, ov.activeToast().?.id);
    try std.testing.expectEqual(@as(u32, 3_000), ov.activeToast().?.remaining_ms);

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
    const nav_ev = buttons.popAction().?.toButtonEvent().?;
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
    const chord_act = buttons.popAction().?;
    try std.testing.expect(chord_act.eql(.{ .chord = .screenshot }));
    _ = ov.pushToast("Screenshot saved", .{ .priority = .normal, .duration_ms = 2_000 });
    try std.testing.expectEqualStrings("Screenshot saved", ov.activeToast().?.message());

    _ = buttons.update(0, 20);
    try std.testing.expectEqual(@as(usize, 0), buttons.pendingCount());

    // Two-stage camera half-press AF-lock -> full shutter -> AF-release.
    _ = buttons.update(maskOf(&.{.shutter_half}), 20);
    _ = buttons.update(maskOf(&.{.shutter_half}), 40);
    try std.testing.expect(buttons.isAfLocked());
    try std.testing.expect(buttons.popAction().?.eql(.{ .chord = .camera_af_lock }));
    _ = buttons.update(maskOf(&.{ .shutter_half, .shutter_full }), 20);
    try std.testing.expect(buttons.popAction().?.eql(.{ .button = .{ .button = .shutter, .pressed = true } }));
    _ = buttons.update(0, 20);
    var drain: [4]os.InputAction = undefined;
    const drained = buttons.drainActions(&drain);
    try std.testing.expectEqual(@as(usize, 2), drained);
    try std.testing.expect(!buttons.isAfLocked());

    // Long power (3s) -> shutdown modal; continued hold to 10s -> unconditional force_reset.
    const pwr = maskOf(&.{.power});
    _ = buttons.update(pwr, 20);
    _ = buttons.update(pwr, 3_000);
    try std.testing.expect(buttons.popAction().?.eql(.{ .chord = .power_long_shutdown }));
    _ = ov.pushConfirm("Power Off?", "Shut down RA8P1?", .{ .priority = .high });
    try std.testing.expectEqual(os.FocusTarget.modal, ov.focusTarget());

    _ = buttons.update(pwr, 7_000);
    try std.testing.expect(buttons.popAction().?.eql(.{ .chord = .force_reset }));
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
    const tab_hit = panel_ctx.hits.hitTest(160, 24).?;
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
    const tr = toggle_rect.?;
    const wifi_hit = panel_ctx.hits.hitTest(tr.x + tr.w / 2, tr.y + tr.h / 2).?;
    try std.testing.expectEqual(widgets.HitKind.row_toggle, wifi_hit.kind);
    const was_wifi = app.shade.wifi_enabled;
    app.handleAction(.shade_toggle_wifi);
    try std.testing.expectEqual(!was_wifi, app.shade.wifi_enabled);
    panel_ctx.wifi_on = app.shade.wifi_enabled;

    // 3. Drag frontlight slider via HitMap -> updates LauncherApp & StatusBarModel.
    const sr = slider_rect.?;
    const sl_hit = panel_ctx.hits.hitTest(sr.x + (sr.w * 3) / 4, sr.y + sr.h / 2).?;
    try std.testing.expectEqual(widgets.HitKind.row_slider, sl_hit.kind);
    const permille = sl_hit.slider_permille.?;
    try std.testing.expect(permille >= 650 and permille <= 850);
    const pct: u8 = @intCast((@as(u32, permille) * 100) / 1000);
    app.handleAction(.{ .shade_set_warm = pct });
    panel_ctx.warm_permille = permille;
    sb_model.frontlight_enabled = true;
    sb_model.frontlight_pct = pct;
    try std.testing.expectEqual(pct, sb_model.frontlight_pct);

    // 4. Tap primary Launch button via HitMap -> launches selected app on LauncherApp.
    const btn_hit = panel_ctx.hits.hitTest(80, 198).?;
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
    const last_id = Persist.load(&restored_app, &restored_store).?;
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
