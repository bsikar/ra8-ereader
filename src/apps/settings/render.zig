//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Ink Canvas renderer for the first-party Settings app.
//! Renders the root menu and every settings detail panel (Wi-Fi, Bluetooth,
//! Display sliders/toggles, 2S Power/PD gauge, Storage bars, Thermal sensors,
//! OTA progress bar, About specs, and Factory Reset confirmation dialog).

const std = @import("std");
const settings_app = @import("app.zig");
const device = @import("device.zig");

const menu_sections = [_]settings_app.Section{
    .wifi,
    .bluetooth,
    .display,
    .power,
    .storage,
    .thermal,
    .ota,
    .about,
    .factory_reset,
};

pub const RenderStats = struct {
    section: settings_app.Section,
    dark_mode: bool,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const settings_app.SettingsApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            const bg = if (app.display.dark_mode) Os.BLACK else Os.WHITE;
            const fg = if (app.display.dark_mode) Os.WHITE else Os.BLACK;
            const subtle = if (app.display.dark_mode) Os.DARK_GRAY else Os.LIGHT_GRAY;

            canvas.clear(bg);
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 68 }, subtle);
            canvas.drawHLine(0, 68, w, fg);
            if (app.section != .root_menu) {
                canvas.fillRect(.{ .x = 16, .y = 12, .w = 136, .h = 44 }, bg);
                canvas.strokeRect(.{ .x = 16, .y = 12, .w = 136, .h = 44 }, 2, fg);
                canvas.drawText(30, 26, "< BACK", fg, 2);
                canvas.drawText(172, 24, app.section.title(), fg, 2);
            } else {
                canvas.drawText(24, 24, app.section.title(), fg, 2);
            }

            switch (app.section) {
                .root_menu => drawRootMenu(app, canvas, w, fg, subtle),
                .wifi => drawWifi(app, canvas, w, fg, bg, subtle),
                .bluetooth => drawBluetooth(app, canvas, w, fg, bg, subtle),
                .display => drawDisplay(app, canvas, w, fg, bg),
                .power => drawPower(app, canvas, w, fg, bg),
                .storage => drawStorage(app, canvas, w, fg),
                .thermal => drawThermal(app, canvas, w, fg, subtle),
                .ota => drawOta(app, canvas, w, fg, bg),
                .about => drawAbout(app, canvas, fg),
                .factory_reset => drawFactoryReset(app, canvas, w, h, fg, bg, subtle),
            }

            return .{ .section = app.section, .dark_mode = app.display.dark_mode };
        }

        fn drawToggle(canvas: *Os.Canvas, x: u16, y: u16, on: bool, fg: u4, bg: u4) void {
            canvas.strokeRect(.{ .x = x, .y = y, .w = 96, .h = 44 }, 2, fg);
            if (on) {
                canvas.fillRect(.{ .x = x +| 2, .y = y +| 2, .w = 92, .h = 40 }, fg);
                canvas.fillRect(.{ .x = x +| 52, .y = y +| 6, .w = 36, .h = 32 }, bg);
            } else {
                canvas.fillRect(.{ .x = x +| 6, .y = y +| 6, .w = 36, .h = 32 }, fg);
            }
        }

        fn drawSlider(canvas: *Os.Canvas, x: u16, y: u16, width_px: u16, pct: u8, fg: u4) void {
            canvas.strokeRect(.{ .x = x, .y = y, .w = width_px, .h = 28 }, 2, fg);
            const inner_w = width_px -| 4;
            const fill_w: u16 = @intCast((@as(u32, @min(pct, 100)) * inner_w) / 100);
            if (fill_w > 0) {
                canvas.fillRect(.{ .x = x +| 2, .y = y +| 2, .w = fill_w, .h = 24 }, fg);
            }
        }

        fn drawRootMenu(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, subtle: u4) void {
            for (menu_sections, 0..) |sec, idx| {
                const y: u16 = @intCast(84 + idx * 96);
                const selected = (idx == app.menu_index);
                if (selected) {
                    canvas.fillRect(.{ .x = 24, .y = y, .w = w -| 48, .h = 80 }, subtle);
                }
                canvas.strokeRect(.{ .x = 24, .y = y, .w = w -| 48, .h = 80 }, if (selected) 3 else 1, fg);
                canvas.drawText(44, y + 28, sec.title(), fg, 2);
            }
        }

        fn drawWifi(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, subtle: u4) void {
            canvas.drawText(32, 100, "ESP32-C6 Wi-Fi Radio", fg, 2);
            drawToggle(canvas, w -| 136, 88, app.wifi.enabled, fg, bg);

            if (app.wifi.state == .connected) {
                canvas.fillRect(.{ .x = 32, .y = 152, .w = w -| 64, .h = 72 }, subtle);
                canvas.strokeRect(.{ .x = 32, .y = 152, .w = w -| 64, .h = 72 }, 2, fg);
                canvas.drawText(48, 168, app.wifi.connectedSsid(), fg, 2);
                canvas.drawText(48, 198, app.wifi.ipv4(), fg, 1);
            }

            for (app.wifi.aps[0..app.wifi.ap_count], 0..) |*ap, idx| {
                if (idx >= 8) break;
                const y: u16 = @intCast(248 + idx * 80);
                const sel = (idx == app.wifi.selected_index);
                canvas.strokeRect(.{ .x = 32, .y = y, .w = w -| 64, .h = 68 }, if (sel) 3 else 1, fg);
                canvas.drawText(48, y + 22, ap.ssid(), fg, 2);
                const bars = ap.signalBars();
                for (0..4) |b| {
                    const bx: u16 = (w -| 120) +| @as(u16, @intCast(b * 16));
                    const bh: u16 = @intCast(10 + b * 8);
                    const by: u16 = (y +| 52) -| bh;
                    if (b < bars) {
                        canvas.fillRect(.{ .x = bx, .y = by, .w = 10, .h = bh }, fg);
                    } else {
                        canvas.strokeRect(.{ .x = bx, .y = by, .w = 10, .h = bh }, 1, fg);
                    }
                }
            }
        }

        fn drawBluetooth(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, subtle: u4) void {
            canvas.drawText(32, 100, "FSC-BT1058 Audio Radio", fg, 2);
            drawToggle(canvas, w -| 136, 88, app.bt.enabled, fg, bg);

            for (app.bt.devices[0..app.bt.device_count], 0..) |*dev, idx| {
                if (idx >= 8) break;
                const y: u16 = @intCast(172 + idx * 84);
                const sel = (idx == app.bt.selected_index);
                if (dev.state == .connected) {
                    canvas.fillRect(.{ .x = 32, .y = y, .w = w -| 64, .h = 72 }, subtle);
                }
                canvas.strokeRect(.{ .x = 32, .y = y, .w = w -| 64, .h = 72 }, if (sel) 3 else 1, fg);
                canvas.drawText(48, y + 18, dev.name(), fg, 2);
                canvas.drawText(48, y + 48, dev.preferred_codec.label(), fg, 1);
            }
        }

        fn drawDisplay(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4) void {
            var wbuf: [16]u8 = undefined;
            const wpct = std.fmt.bufPrint(&wbuf, "{d}%", .{app.display.frontlight_warm_pct}) catch "";
            canvas.drawText(32, 96, "Warm Frontlight", fg, 2);
            if (w > 140) canvas.drawText(w - 112, 96, wpct, fg, 2);
            drawSlider(canvas, 32, 136, w -| 64, app.display.frontlight_warm_pct, fg);

            var cbuf: [16]u8 = undefined;
            const cpct = std.fmt.bufPrint(&cbuf, "{d}%", .{app.display.frontlight_cool_pct}) catch "";
            canvas.drawText(32, 196, "Cool Frontlight", fg, 2);
            if (w > 140) canvas.drawText(w - 112, 196, cpct, fg, 2);
            drawSlider(canvas, 32, 236, w -| 64, app.display.frontlight_cool_pct, fg);

            canvas.drawText(32, 306, "Refresh Waveform", fg, 2);
            if (w > 420) {
                const px: u16 = w - 392;
                canvas.strokeRect(.{ .x = px, .y = 292, .w = 360, .h = 48 }, 2, fg);
                canvas.drawText(px + 20, 308, app.display.refresh_pref.label(), fg, 2);
            }

            canvas.drawText(32, 376, "Eclipse Dark Mode", fg, 2);
            drawToggle(canvas, w -| 136, 364, app.display.dark_mode, fg, bg);

            if (w > 120) {
                canvas.strokeRect(.{ .x = 32, .y = 448, .w = w -| 64, .h = 148 }, 2, fg);
                canvas.drawText(52, 468, "PANEL: ED060KHE 1072x1448 (300 PPI)", fg, 2);
                var gbuf: [48]u8 = undefined;
                const gstr = std.fmt.bufPrint(&gbuf, "GC16 CADENCE: EVERY {d} PAGES", .{app.display.gc16_cadence_pages}) catch "";
                canvas.drawText(52, 508, gstr, fg, 2);
                var sbuf: [48]u8 = undefined;
                const sstr = std.fmt.bufPrint(&sbuf, "AUTO-SLEEP: {d} SEC", .{app.display.sleep_timeout_s}) catch "";
                canvas.drawText(52, 548, sstr, fg, 2);
            }
        }

        fn drawPower(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4) void {
            var pbuf: [48]u8 = undefined;
            const summary = std.fmt.bufPrint(&pbuf, "2S Battery {d}%  {d} mV", .{
                app.power.soc_pct,
                app.power.pack_mv,
            }) catch "";
            canvas.drawText(32, 96, summary, fg, 2);
            drawSlider(canvas, 32, 140, w -| 64, app.power.soc_pct, fg);
            canvas.drawText(32, 196, app.power.charge_state.label(), fg, 2);

            var pdbuf: [48]u8 = undefined;
            const pd_str = std.fmt.bufPrint(&pdbuf, "USB-C PD: {d}V / {d}W", .{
                app.power.pd_voltage.volts(),
                app.power.pd_watts,
            }) catch "";
            canvas.drawText(32, 244, pd_str, fg, 2);

            canvas.drawText(32, 316, "80% Longevity Charge Limit", fg, 2);
            drawToggle(canvas, w -| 136, 304, app.power.charge_limit_80_pct, fg, bg);

            if (w > 120) {
                canvas.strokeRect(.{ .x = 32, .y = 384, .w = w -| 64, .h = 200 }, 2, fg);
                canvas.drawText(52, 404, "2S PACK & SAFETY TELEMETRY", fg, 2);
                var t1: [64]u8 = undefined;
                const l1 = std.fmt.bufPrint(&t1, "CELL DELTA: {d} mV   HEALTH: {d}%", .{
                    app.power.cell_delta_mv,
                    app.power.health_pct,
                }) catch "";
                canvas.drawText(52, 444, l1, fg, 2);
                var t2: [64]u8 = undefined;
                const l2 = std.fmt.bufPrint(&t2, "CYCLES: {d}   EST RUNTIME: {d} MIN", .{
                    app.power.cycle_count,
                    app.power.time_to_empty_min,
                }) catch "";
                canvas.drawText(52, 484, l2, fg, 2);
                const amp_msg = if (app.power.pd_watts >= 20 or app.power.desktop_amp_capable)
                    "DESKTOP HV AMP (+/-12V): PD READY"
                else
                    "DESKTOP HV AMP (+/-12V): NEEDS PD >= 20W";
                canvas.drawText(52, 524, amp_msg, fg, 2);
            }
        }

        fn drawStorage(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4) void {
            const sd_used = @min(app.storage.sdUsedMib(), app.storage.sd_total_mib);
            const sd_pct: u8 = if (app.storage.sd_total_mib > 0)
                @intCast((@as(u64, sd_used) * 100) / app.storage.sd_total_mib)
            else
                0;
            canvas.drawText(32, 96, if (app.storage.sd_mounted) "microSD Mounted" else "microSD Ejected", fg, 2);
            drawSlider(canvas, 32, 140, w -| 64, sd_pct, fg);

            const nor_used = @min(app.storage.nor_used_mib, app.storage.nor_total_mib);
            const nor_pct: u8 = if (app.storage.nor_total_mib > 0)
                @intCast((@as(u64, nor_used) * 100) / app.storage.nor_total_mib)
            else
                0;
            canvas.drawText(32, 212, "Octal NOR (64 MiB)", fg, 2);
            drawSlider(canvas, 32, 256, w -| 64, nor_pct, fg);
        }

        fn drawThermal(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, subtle: u4) void {
            canvas.fillRect(.{ .x = 32, .y = 92, .w = w -| 64, .h = 68 }, subtle);
            canvas.strokeRect(.{ .x = 32, .y = 92, .w = w -| 64, .h = 68 }, 2, fg);
            canvas.drawText(48, 114, app.thermal.tier.label(), fg, 2);

            const temps = [_]struct { lbl: []const u8, dc: i16 }{
                .{ .lbl = "Board TMP1075", .dc = app.thermal.board_temp_dc },
                .{ .lbl = "Headphone Amp", .dc = app.thermal.amp_temp_dc },
                .{ .lbl = "EPD HV PMIC", .dc = app.thermal.epd_pmic_temp_dc },
                .{ .lbl = "2S Pack NTC", .dc = app.thermal.battery_temp_dc },
            };
            for (temps, 0..) |row, idx| {
                const y: u16 = @intCast(196 + idx * 64);
                var tbuf: [16]u8 = undefined;
                canvas.drawText(36, y, row.lbl, fg, 2);
                canvas.drawText(w -| 200, y, device.ThermalTelemetry.formatTempC(row.dc, &tbuf), fg, 2);
            }
        }

        fn drawOta(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4) void {
            const lbl = switch (app.ota.state) {
                .idle => "Ready to Check for Updates",
                .checking => "Checking Update Manifest...",
                .up_to_date => "Firmware is Up to Date",
                .update_available => "Update Available",
                .downloading => "Downloading Inactive Bank...",
                .verifying_signature => "Verifying Ed25519 Signature...",
                .ready_to_reboot => "Ready to Reboot & Swap Bank",
                .rebooting => "Rebooting...",
                .failed => "Update Failed",
            };
            canvas.drawText(32, 100, lbl, fg, 2);
            drawSlider(canvas, 32, 152, w -| 64, app.ota.download_pct, fg);
            canvas.fillRect(.{ .x = 32, .y = 224, .w = 320, .h = 68 }, fg);
            canvas.drawText(64, 248, "CHECK / APPLY", bg, 2);
        }

        fn drawAbout(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, fg: u4) void {
            canvas.drawText(32, 96, app.about.board_name, fg, 2);
            canvas.drawText(32, 144, app.about.firmware_ver, fg, 2);
            canvas.drawText(32, 192, app.about.c6_fw_ver, fg, 1);
            canvas.drawText(32, 224, app.about.bt_fw_ver, fg, 1);
            canvas.drawText(32, 256, app.about.xu316_fw_ver, fg, 1);
        }

        fn drawFactoryReset(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, h: u16, fg: u4, bg: u4, subtle: u4) void {
            canvas.drawText(32, 96, "Erase user settings and pairing keys", fg, 2);
            canvas.drawText(32, 152, "Keep microSD Media", fg, 2);
            drawToggle(canvas, w -| 136, 140, app.reset.keep_sd_media, fg, bg);

            if (app.reset.stage == .warning_prompt or app.reset.stage == .final_confirmation) {
                const mw: u16 = @min(660, w -| 80);
                const mh: u16 = 220;
                const mx: u16 = (w -| mw) / 2;
                const my: u16 = (h -| mh) / 2;
                canvas.fillRect(.{ .x = mx, .y = my, .w = mw, .h = mh }, subtle);
                canvas.strokeRect(.{ .x = mx, .y = my, .w = mw, .h = mh }, 4, fg);
                const prompt = if (app.reset.stage == .warning_prompt)
                    "PROCEED TO FACTORY RESET?"
                else
                    "FINAL CONFIRM: ERASE NOW?";
                canvas.drawText(mx +| 28, my +| 40, prompt, fg, 2);
            }
        }
    };
}

const TestFbCanvas = struct {
    pub const BLACK: u4 = 0;
    pub const DARK_GRAY: u4 = 4;
    pub const LIGHT_GRAY: u4 = 12;
    pub const WHITE: u4 = 15;
    pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

    pub const Canvas = struct {
        w: u16,
        h: u16,
        pixels: []u8,
        oob_writes: u32 = 0,

        pub fn width(self: *const Canvas) u16 {
            return self.w;
        }
        pub fn height(self: *const Canvas) u16 {
            return self.h;
        }
        pub fn clear(self: *Canvas, color: u4) void {
            @memset(self.pixels, (@as(u8, color) << 4) | color);
        }
        pub fn setPixel(self: *Canvas, x: u16, y: u16, color: u4) void {
            if (x >= self.w or y >= self.h) {
                self.oob_writes += 1;
                return;
            }
            const idx: usize = (@as(usize, y) * self.w + x) / 2;
            if (idx >= self.pixels.len) {
                self.oob_writes += 1;
                return;
            }
            if ((x & 1) == 0) {
                self.pixels[idx] = (self.pixels[idx] & 0x0F) | (@as(u8, color) << 4);
            } else {
                self.pixels[idx] = (self.pixels[idx] & 0xF0) | color;
            }
        }
        pub fn fillRect(self: *Canvas, r: Rect, color: u4) void {
            const x1 = @min(@as(u32, r.x) + r.w, self.w);
            const y1 = @min(@as(u32, r.y) + r.h, self.h);
            var y: u32 = r.y;
            while (y < y1) : (y += 1) {
                var x: u32 = r.x;
                while (x < x1) : (x += 1) {
                    self.setPixel(@intCast(x), @intCast(y), color);
                }
            }
        }
        pub fn strokeRect(self: *Canvas, r: Rect, thickness: u16, color: u4) void {
            const t = @max(thickness, 1);
            self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = @min(t, r.h) }, color);
            self.fillRect(.{ .x = r.x, .y = (r.y +| r.h) -| t, .w = r.w, .h = @min(t, r.h) }, color);
            self.fillRect(.{ .x = r.x, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
            self.fillRect(.{ .x = (r.x +| r.w) -| t, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
        }
        pub fn drawHLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
            self.fillRect(.{ .x = x, .y = y, .w = len, .h = 1 }, color);
        }
        pub fn drawText(self: *Canvas, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
            const s: u16 = @max(scale, 1);
            for (text, 0..) |ch, i| {
                const gx: u16 = x +| @as(u16, @intCast(@min(i, std.math.maxInt(u16)))) *| (6 * s);
                if (gx >= self.w) break;
                if (ch != ' ') {
                    self.fillRect(.{ .x = gx, .y = y, .w = 4 * s, .h = 6 * s }, color);
                }
            }
        }
        pub fn crc32(self: *const Canvas) u32 {
            return std.hash.Crc32.hash(self.pixels);
        }
    };
};

test "settings renderer draws distinct framebuffers across sections and light/dark inversion" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = TestFbCanvas.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(TestFbCanvas);

    var s = settings_app.SettingsApp.init();
    _ = R.draw(&s, &canvas);
    const crc_root_light = canvas.crc32();

    s.handleAction(.display_toggle_dark_mode);
    _ = R.draw(&s, &canvas);
    const crc_root_dark = canvas.crc32();
    s.handleAction(.display_toggle_dark_mode);

    s.handleAction(.{ .open_section = .wifi });
    s.handleAction(.wifi_toggle);
    try s.wifi.addScanResult("StudioNet", -54, 6, .wpa3, true);
    _ = R.draw(&s, &canvas);
    const crc_wifi = canvas.crc32();

    s.handleAction(.{ .open_section = .power });
    _ = R.draw(&s, &canvas);
    const crc_power = canvas.crc32();

    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    _ = R.draw(&s, &canvas);
    const crc_reset = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_root_light != crc_root_dark);
    try std.testing.expect(crc_root_light != crc_wifi);
    try std.testing.expect(crc_wifi != crc_power);
    try std.testing.expect(crc_power != crc_reset);
}

test "settings renderer survives narrow canvases and clamped extreme storage/slider values" {
    const R = Renderer(TestFbCanvas);
    var s = settings_app.SettingsApp.init();
    s.wifi.setEnabled(true);
    try s.wifi.addScanResult("EdgeAP", -65, 1, .wpa3, true);
    s.bt.setEnabled(true);
    try s.bt.addDevice(1, "Headphones", .ldac, .connected);
    s.storage.nor_total_mib = 64;
    s.storage.nor_used_mib = std.math.maxInt(u32);
    s.storage.sd_total_mib = 128;
    s.storage.sd_books_mib = 9999;
    s.display.frontlight_warm_pct = 255;
    s.display.frontlight_cool_pct = 255;
    s.power.soc_pct = 255;
    s.ota.download_pct = 255;
    s.reset.stage = .final_confirmation;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };
    const sections = [_]settings_app.Section{
        .root_menu, .wifi,    .bluetooth, .display, .power,
        .storage,   .thermal, .ota,       .about,   .factory_reset,
    };

    for (dims) |d| {
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = TestFbCanvas.Canvas{ .w = d.w, .h = d.h, .pixels = buf };
        for (sections) |sec| {
            s.section = sec;
            _ = R.draw(&s, &canvas);
        }
        s.storage.sd_total_mib = 0;
        s.storage.nor_total_mib = 0;
        s.section = .storage;
        _ = R.draw(&s, &canvas);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}
