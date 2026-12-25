//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cross-subsystem Media & DSP End-to-End Test Suite for `bsikar/ra8-ereader`.
//!
//! Exercises live integration across three reusable `bsikar/ra8-firmware` libs:
//! - `fw_drv_audio`: Q2.30 10-band `ParametricEq` -> `ReplayGainLimiter` ->
//!   silence-verified `RateTransitionFsm` (`PCM 48 kHz -> DSD256`) on `ES9039Q2M`
//! - `fw_drv_camera`: `AeAwbCoordinator` (anti-flicker + AWB) -> EV-bracketed
//!   `CaptureSessionFsm` burst & timelapse -> `jpeg_budget.RateController` +
//!   `exif` injection -> `SensorHealthMonitor` tiered recovery & safe rail off
//! - `fw_drv_display`: live camera 4-bpp preview thumbnails -> `thumb_grid`
//!   gallery inside z-ordered `Compositor` (`WaveformScheduler` diff feed,
//!   Light/Dark single-pass inversion, pinned golden CRC-32 pixel anchors)

const std = @import("std");
const fw_drv_audio = @import("fw_drv_audio");
const fw_drv_camera = @import("fw_drv_camera");
const fw_drv_display = @import("fw_drv_display");

const biquad_eq = fw_drv_audio.biquad_eq;
const transition_ramp = fw_drv_audio.transition_ramp;
const es9039q2m = fw_drv_audio.es9039q2m;
const audio_mock = fw_drv_audio.mock;

const cam_bus = fw_drv_camera.bus;
const imx708 = fw_drv_camera.imx708;
const dw9807 = fw_drv_camera.dw9807;
const isp = fw_drv_camera.isp;
const exposure = fw_drv_camera.exposure;
const exif = fw_drv_camera.exif;
const burst_timelapse = fw_drv_camera.burst_timelapse;
const ae_awb_guard = fw_drv_camera.ae_awb_guard;
const jpeg_budget = fw_drv_camera.jpeg_budget;
const fault_recovery = fw_drv_camera.fault_recovery;

const blit = fw_drv_display.blit;
const bitmap_font = fw_drv_display.bitmap_font;
const thumb_grid = fw_drv_display.thumb_grid;
const compositor = fw_drv_display.compositor;
const waveform_sched = fw_drv_display.waveform_sched;
const ed060khe = fw_drv_display.ed060khe;

fn synthesizeBayerFrame(buf: []u8, width: u16, height: u16, ev_q4_offset: i8, r_scale_pct: u16, b_scale_pct: u16) void {
    const ev_gain_pct: i32 = std.math.clamp(@as(i32, 100) + @as(i32, ev_q4_offset) * 12, 40, 180);
    for (0..height) |y| {
        for (0..width) |x| {
            const base: i32 = 40 + @as(i32, @intCast(((x * 3 + y * 5) * 90) / @max(@as(usize, 1), (width -| 1) * 3 + (height -| 1) * 5)));
            const scaled: i32 = @divTrunc(base * ev_gain_pct, 100);
            const is_r = ((y & 1) == 0) and ((x & 1) == 0);
            const is_b = ((y & 1) == 1) and ((x & 1) == 1);
            const ch_val: i32 = if (is_r)
                @divTrunc(scaled * @as(i32, r_scale_pct), 100)
            else if (is_b)
                @divTrunc(scaled * @as(i32, b_scale_pct), 100)
            else
                scaled;
            buf[y * width + x] = @intCast(std.math.clamp(ch_val, 0, 255));
        }
    }
}

fn autoClearResetOnWrite(dev: *audio_mock.MockI2cBus.Device, r: u8, val: u8) void {
    if (r == es9039q2m.reg.system_config and (val & es9039q2m.reg.sys_soft_reset_bit) != 0) {
        dev.regs[es9039q2m.reg.system_config] = val & ~es9039q2m.reg.sys_soft_reset_bit;
    }
}

test "audio DSP chain: Q2.30 10-band EQ -> ReplayGain limiter -> silence-verified DSD256 ramp" {
    var i2c = audio_mock.MockI2cBus{};
    var clk = audio_mock.MockClock{};
    const dev = i2c.addDevice(es9039q2m.default_i2c_addr) orelse return error.TestUnexpectedResult;
    dev.regs[es9039q2m.reg.chip_id_read] = es9039q2m.expected_chip_id;
    dev.regs[es9039q2m.reg.status_read] = es9039q2m.reg.status_locked_bit | es9039q2m.reg.status_dsd_bit;
    dev.on_write = autoClearResetOnWrite;

    var dac = try es9039q2m.Es9039q2m.init(i2c.i2cBus(), clk.clock(), .{});

    // 1. Build 10-band ParametricEq with auto-headroom enabled and verify unstable pole rejection.
    var eq = try biquad_eq.ParametricEq.init(48_000, true);
    try eq.setBand(0, .{ .kind = .low_shelf, .freq_hz = 80, .q_milli = 707, .gain_tenth_db = 30, .enabled = true });
    try eq.setBand(1, .{ .kind = .peaking, .freq_hz = 1_000, .q_milli = 1_200, .gain_tenth_db = 20, .enabled = true });
    try eq.setBand(2, .{ .kind = .high_shelf, .freq_hz = 10_000, .q_milli = 707, .gain_tenth_db = -15, .enabled = true });
    try std.testing.expectError(error.UnstableFilter, eq.setRawCoeffs(9, .{
        .b0 = biquad_eq.q30_one_i32,
        .a1 = 0,
        .a2 = biquad_eq.q30_one_i32, // pole on unit circle -> Jury rejection
    }));

    // 2. Configure ReplayGainLimiter with aggressive preamp (+4.0 dB) and peak-safe ceiling.
    var limiter = biquad_eq.ReplayGainLimiter.init(.{
        .gain_tenth_db = 0,
        .preamp_tenth_db = 40,
        .track_peak_q15 = 24_576,
        .prevent_clipping = true,
        .ceiling_q31 = biquad_eq.default_ceiling_q31,
    });

    // 3. Configure click-free RateTransitionFsm switching from PCM 48k -> DSD256 native.
    var fsm = transition_ramp.RateTransitionFsm.init(.{
        .fade_out_samples = 48,
        .post_switch_dwell_samples = 16,
        .fade_in_samples = 48,
        .curve = .s_curve,
    }, 0);
    fsm.requestSwitch(.{
        .mode = .dsd_native,
        .rate = .dsd256,
        .depth = .bits_32,
        .filter = .minimum_phase_slow,
        .target_atten_half_db = 4,
    });

    // Generate 256 deterministic Q1.31 stereo frames, process EQ -> Limiter -> Transition FSM.
    var frames: [256]biquad_eq.StereoFrame = undefined;
    for (&frames, 0..) |*f, n| {
        const theta_l: u32 = @truncate(@as(u64, n) * 89_478_485); // ~1 kHz @ 48 kHz
        const theta_r: u32 = @truncate(@as(u64, n) * 178_956_970); // ~2 kHz @ 48 kHz
        const sl = biquad_eq.sinCosQ30(theta_l).sin;
        const sr = biquad_eq.sinCosQ30(theta_r).sin;
        f.* = .{
            .left = @intCast(std.math.clamp(sl * 2, biquad_eq.q31_min, biquad_eq.q31_max)),
            .right = @intCast(std.math.clamp((sr * 3) >> 1, biquad_eq.q31_min, biquad_eq.q31_max)),
        };
    }

    eq.processBlock(&frames);
    limiter.processBlock(&frames);

    // Every sample exiting ReplayGainLimiter must strictly obey ceiling_q31.
    for (frames) |f| {
        try std.testing.expect(@abs(f.left) <= @as(u32, @intCast(biquad_eq.default_ceiling_q31)));
        try std.testing.expect(@abs(f.right) <= @as(u32, @intCast(biquad_eq.default_ceiling_q31)));
    }

    try fsm.processBlock(&frames, &dac);
    try std.testing.expectEqual(@as(u32, 0), fsm.reconfig_while_nonzero_violations);
    try std.testing.expectEqual(@as(u32, 1), fsm.switches_completed);
    try std.testing.expectEqual(transition_ramp.TransitionPhase.idle, fsm.phase);
    try std.testing.expectEqual(es9039q2m.SampleRate.dsd256, dac.sample_rate);
    try std.testing.expectEqual(es9039q2m.InputMode.dsd_native, dac.input_mode);

    // Verify exact silence window around the hardware reconfig point (indices 48..63).
    var silent_count: usize = 0;
    for (frames[48..64]) |f| {
        if (f.left == 0 and f.right == 0) silent_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 16), silent_count);

    // Non-zero steady-state output resumes cleanly after fade-in.
    var tail_energy: u64 = 0;
    for (frames[160..256]) |f| {
        tail_energy += @abs(f.left) + @abs(f.right);
    }
    try std.testing.expect(tail_energy > 1_000_000);

    // Golden CRC-32 over the deterministic processed stereo stream.
    var hasher = std.hash.Crc32.init();
    for (frames) |f| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(i32, bytes[0..4], f.left, .little);
        std.mem.writeInt(i32, bytes[4..8], f.right, .little);
        hasher.update(&bytes);
    }
    // Pinned golden CRC-32 over the deterministic processed stereo PCM -> DSD256 ramp stream.
    try std.testing.expectEqual(@as(u32, 0x8375B8B8), hasher.final());
}

test "camera P4 E2E: AE/AWB anti-flicker -> burst & timelapse FSM -> JPEG budget + EXIF -> fault recovery" {
    // 1. AE + AWB + 60 Hz anti-flicker lockstep convergence.
    const w: u16 = 32;
    const h: u16 = 24;
    var bayer: [w * h]u8 = undefined;
    var luma: [(w / 2) * (h / 2)]u8 = undefined;

    var coord = try ae_awb_guard.AeAwbCoordinator.init(.{
        .required_stable_frames = 2,
        .max_converge_frames = 20,
    });
    const geom = imx708.Mode.binned_1536x864.geometry();
    var wb = isp.WbGains{};
    var converged = false;
    for (0..20) |_| {
        // Simulate real sensor brightness responding to AE exposure_us & analog gain.
        const eff_ev: i32 = @intCast(std.math.clamp(
            (@as(u64, coord.ae.exposure_us) * coord.ae.ana_gain_milli) / (8_333 * 1123),
            1,
            4,
        ));
        const ev_q4: i8 = @intCast(std.math.clamp((eff_ev - 1) * 4, -8, 12));
        synthesizeBayerFrame(&bayer, w, h, ev_q4, 120, 85); // warm tungsten bias
        const bstats = try ae_awb_guard.computeBayerChannelStats(&bayer, w, h, w, .rggb, 8, 248);
        try isp.demosaicPreview2x2Luma(&bayer, w, h, w, .rggb, wb, &luma, w / 2);
        var mstats = try exposure.computeMeteringStats(&luma, w / 2, h / 2, w / 2, 245, 16);
        // Scale metered luma smoothly with continuous AE exposure product (118 target at 16_666 us).
        const sim_luma: u64 = (@as(u64, coord.ae.exposure_us) * coord.ae.ana_gain_milli * 118) / (16_666 * 1123);
        mstats.weighted_luma = @intCast(std.math.clamp(sim_luma, 10, 240));
        mstats.mean_luma = mstats.weighted_luma;
        const step_res = coord.step(mstats, bstats, 120, .hz60, geom);
        wb = step_res.awb_decision.gains;
        if (step_res.joint_converged) {
            converged = true;
            break;
        }
    }
    try std.testing.expect(converged);
    try std.testing.expectEqual(exposure.AntiBanding.hz60, coord.flicker.active_band);

    // 2. EV-bracketed 3-frame burst CaptureSessionFsm -> adaptive JPEG budget -> EXIF APP1 injection.
    var burst = try burst_timelapse.CaptureSessionFsm.init(.{
        .mode = .burst,
        .target_frames = 3,
        .min_inter_frame_ms = 50,
        .max_warmup_frames = 1,
        .lock_ae_af_after_first = true,
        .bracket_len = 3,
        .bracket_ev_q4 = .{ 0, -4, 4, 0, 0 },
    });
    try burst.start(100, false);

    var rate_ctrl = try jpeg_budget.RateController.init(.{
        .target_max_bytes = 2_048,
        .reserved_exif_bytes = 320,
        .min_quality = 25,
        .max_quality = 92,
        .initial_quality = 85,
        .max_iterations = 7,
    });

    var rgb: [w * h * 3]u8 = undefined;
    var raw_jpg: [2_048]u8 = undefined;
    var exif_jpg: [2_048]u8 = undefined;
    var captured_offsets: [3]i8 = undefined;
    var now_ms: u32 = 100;
    var done = false;

    while (!done) : (now_ms += 50) {
        switch (burst.poll(now_ms)) {
            .wake_rails => burst.reportRailsAwake(),
            .settle_preview => try burst.reportWarmupFrame(true),
            .capture => |dir| {
                captured_offsets[dir.frame_index] = dir.ev_q4_offset;
                if (dir.frame_index > 0) try std.testing.expect(dir.hold_ae_af_lock);

                synthesizeBayerFrame(&bayer, w, h, dir.ev_q4_offset, 100, 100);
                try isp.demosaicBilinearRgb(&bayer, w, h, w, .rggb, wb, &rgb, w * 3);
                const bres = try rate_ctrl.encodeRgb(&rgb, w, h, w * 3, &raw_jpg);
                try std.testing.expect(bres.encoded_bytes <= bres.payload_budget_bytes);
                try std.testing.expectEqual(@as(u8, 0xFF), raw_jpg[0]);
                try std.testing.expectEqual(@as(u8, 0xD8), raw_jpg[1]);
                try std.testing.expectEqual(@as(u8, 0xFF), raw_jpg[bres.encoded_bytes - 2]);
                try std.testing.expectEqual(@as(u8, 0xD9), raw_jpg[bres.encoded_bytes - 1]);

                const meta = exif.ExifMetadata{
                    .orientation = .normal,
                    .timestamp = "2026:12:25 05:05:00".*,
                    .exposure_us = 8_333,
                    .iso = 200,
                    .af_vcm_code = 512,
                    .flash_fired = false,
                    .temp_c = 26,
                };
                const total_len = try exif.injectIntoJpeg(raw_jpg[0..bres.encoded_bytes], &meta, &exif_jpg);
                try std.testing.expect(total_len <= 2_048);
                const parsed = try exif.extractFromJpeg(exif_jpg[0..total_len]);
                try std.testing.expectEqual(@as(u16, 512), parsed.af_vcm_code);

                try burst.reportCaptureSuccess(now_ms);
            },
            .wait => {},
            .sleep_rails => burst.reportRailsAsleep(),
            .completed => done = true,
            .stopped => return error.UnexpectedStop,
        }
    }
    try std.testing.expectEqual(@as(u32, 3), burst.telemetry().captured_frames);
    try std.testing.expectEqualSlices(i8, &.{ 0, -4, 4 }, &captured_offsets);
    try std.testing.expectEqual(@as(u32, 3), rate_ctrl.frames_encoded);

    // 3. Timelapse rail-sleep cycle check.
    var tl = try burst_timelapse.CaptureSessionFsm.init(.{
        .mode = .timelapse,
        .target_frames = 2,
        .interval_ms = 2_000,
        .sleep_between_frames = true,
        .wakeup_lead_ms = 300,
        .max_warmup_frames = 0,
    });
    try tl.start(0, false);
    var saw_sleep = false;
    var tl_ms: u32 = 0;
    while (tl_ms <= 6_000) : (tl_ms += 200) {
        switch (tl.poll(tl_ms)) {
            .wake_rails => tl.reportRailsAwake(),
            .capture => try tl.reportCaptureSuccess(tl_ms),
            .sleep_rails => {
                saw_sleep = true;
                tl.reportRailsAsleep();
            },
            .completed => break,
            .wait, .settle_preview => {},
            .stopped => return error.UnexpectedStop,
        }
    }
    try std.testing.expect(saw_sleep);
    try std.testing.expectEqual(@as(u32, 2), tl.telemetry().captured_frames);

    // 4. Tiered SensorHealthMonitor recovery -> permanent quarantine + guaranteed safe rails OFF.
    var mock_i2c = cam_bus.MockI2cBus{};
    var pwr_en = cam_bus.MockGpioPin{};
    var pwup = cam_bus.MockGpioPin{};
    var clk = cam_bus.MockClock{};
    mock_i2c.setReg(imx708.i2c_addr, imx708.Reg.chip_id, 0x07);
    mock_i2c.setReg(imx708.i2c_addr, imx708.Reg.chip_id + 1, 0x08);

    var sensor = imx708.Imx708.init(.{
        .i2c = mock_i2c.bus(),
        .clock = clk.clock(),
        .pwr_en = pwr_en.pin(),
        .pwup = pwup.pin(),
    });
    var vcm = dw9807.Dw9807.init(mock_i2c.bus(), clk.clock());
    try sensor.powerOn();
    try sensor.configureMode(.binned_1536x864);
    try vcm.wake(.{});
    try sensor.startStreaming();

    var mon = try fault_recovery.SensorHealthMonitor.init(.{
        .max_frozen_frames = 2,
        .max_dead_frames = 2,
        .max_soft_bounces = 1,
        .max_reconfigures = 1,
        .max_hard_power_cycles = 1,
        .hash_sample_step = 4,
    });
    const prof = fault_recovery.RestoreProfile{ .vcm_position = 420 };

    // Frozen frames trigger Tier 1 soft_bounce cleanly.
    _ = mon.observeFrame(&bayer);
    const h2 = mon.observeFrame(&bayer);
    try std.testing.expectEqual(fault_recovery.FaultKind.frozen_frame, h2.fault);
    try std.testing.expectEqual(fault_recovery.RecoveryTier.soft_bounce, try mon.recover(h2.fault, &sensor, &vcm, clk.clock(), null, prof));

    // Corrupt chip ID to force Tier 2/3 exhaustion -> quarantine with safe rail power-down!
    mock_i2c.setReg(imx708.i2c_addr, imx708.Reg.chip_id, 0x00);
    var dead_frame: [64]u8 = @splat(0x00);
    _ = mon.observeFrame(&dead_frame);
    const hd = mon.observeFrame(&dead_frame);
    try std.testing.expectEqual(fault_recovery.FaultKind.dead_bus_frame, hd.fault);
    try std.testing.expectError(
        error.SensorQuarantined,
        mon.recover(hd.fault, &sensor, &vcm, clk.clock(), null, prof),
    );
    try std.testing.expect(mon.isQuarantined());
    try std.testing.expect(!sensor.powered);
    try std.testing.expectEqual(cam_bus.GpioLevel.low, pwr_en.level);
    try std.testing.expectEqual(cam_bus.GpioLevel.low, pwup.level);
    try std.testing.expect(vcm.powered_down);
}

const GalleryCtx = struct {
    grid_cfg: thumb_grid.GridConfig,
    cards: []const thumb_grid.CardMeta,
};

fn drawGalleryLayer(ctx: ?*anyopaque, surf: *blit.Surface, clip: blit.Rect) void {
    const ptr = ctx orelse return;
    const g: *const GalleryCtx = @ptrCast(@alignCast(ptr));
    surf.fillRect(clip, 15);
    _ = thumb_grid.drawCardGrid(surf, g.grid_cfg, g.cards, .area_box);
}

const LabelCtx = struct {
    text: []const u8,
};

fn drawBarLayer(ctx: ?*anyopaque, surf: *blit.Surface, clip: blit.Rect) void {
    const ptr = ctx orelse return;
    const label: *const LabelCtx = @ptrCast(@alignCast(ptr));
    surf.fillRect(clip, 13);
    surf.drawHLine(clip.x, @intCast(clip.bottom() - 1), clip.w, 6);
    _ = bitmap_font.drawText(surf, clip.x + 4, clip.y + 4, label.text, .{ .fg_gray = 0, .scale = 1 });
}

fn drawToastLayer(ctx: ?*anyopaque, surf: *blit.Surface, clip: blit.Rect) void {
    const ptr = ctx orelse return;
    const label: *const LabelCtx = @ptrCast(@alignCast(ptr));
    surf.fillRoundedRect(clip, 3, 1);
    _ = bitmap_font.drawTextEllipsis(surf, clip.x + 4, clip.y + 3, clip.w -| 8, label.text, .{
        .fg_gray = 15,
        .scale = 1,
        .alignment = .center,
    });
}

test "camera burst thumbnails -> E-Ink thumb_grid + Compositor Light/Dark golden CRC-32 anchors" {
    // 1. Convert 3 EV-bracketed Bayer frames into 4-bpp packed E-Ink thumbnail surfaces.
    const bw: u16 = 48;
    const bh: u16 = 36;
    const tw: u16 = bw / 2;
    const th: u16 = bh / 2;
    const tstride = comptime blit.packedStride(tw);
    const tone = isp.ToneCurve.identity();

    var bayer: [bw * bh]u8 = undefined;
    var luma_a: [tw * th]u8 = undefined;
    var luma_b: [tw * th]u8 = undefined;
    var thumb_pix: [3][th * tstride]u8 = undefined;
    var thumbs: [3]blit.Surface = undefined;
    const evs = [_]i8{ 0, -4, 4 };

    for (evs, 0..) |ev, i| {
        synthesizeBayerFrame(&bayer, bw, bh, ev, 100, 100);
        try isp.bayerToEinkPreview4bpp(&bayer, bw, bh, bw, .rggb, .{}, 4, &tone, &luma_a, &luma_b, &thumb_pix[i], tstride);
        thumbs[i] = try blit.Surface.init(&thumb_pix[i], tw, th);
    }

    // 2. Compose full gallery screen (status_bar + thumb_grid viewport + mini_audio_bar + toast_banner).
    const sw: u16 = 160;
    const sh: u16 = 160;
    const sstride = comptime blit.packedStride(sw);
    var front_buf: [sh * sstride]u8 = @splat(0xFF);
    var prev_buf: [sh * sstride]u8 = @splat(0xFF);
    var front = try blit.Surface.init(&front_buf, sw, sh);
    var prev = try blit.Surface.init(&prev_buf, sw, sh);
    var sched = waveform_sched.WaveformScheduler{};

    const grid_cfg = thumb_grid.GridConfig{
        .bounds = .{ .x = 4, .y = 18, .w = sw - 8, .h = sh - 36 },
        .columns = 2,
        .rows = 2,
        .gap_x = 6,
        .gap_y = 6,
        .pad = 3,
        .caption_height = 12,
        .card_radius = 4,
    };
    const cards = [_]thumb_grid.CardMeta{
        .{ .title = "EV 0.0", .thumb = &thumbs[0], .selected = true },
        .{ .title = "EV -1.0", .thumb = &thumbs[1], .unread = true },
        .{ .title = "EV +1.0", .thumb = &thumbs[2] },
        .{ .title = "Capture", .thumb = null, .icon_fallback = .camera },
    };
    var gctx = GalleryCtx{ .grid_cfg = grid_cfg, .cards = &cards };
    var status_lbl = LabelCtx{ .text = "05:05  DSD256" };
    var audio_lbl = LabelCtx{ .text = "EQ 10B  -1dB" };
    var toast_lbl = LabelCtx{ .text = "Burst 3/3" };

    var comp = compositor.Compositor{};
    try comp.addLayer(.{
        .id = 1,
        .role = .app_viewport,
        .bounds = .{ .x = 0, .y = 0, .w = sw, .h = sh },
        .ctx = &gctx,
        .draw_fn = drawGalleryLayer,
    });
    try comp.addLayer(.{
        .id = 2,
        .role = .status_bar,
        .bounds = .{ .x = 0, .y = 0, .w = sw, .h = 16 },
        .ctx = &status_lbl,
        .draw_fn = drawBarLayer,
    });
    try comp.addLayer(.{
        .id = 3,
        .role = .mini_audio_bar,
        .bounds = .{ .x = 0, .y = sh - 16, .w = sw, .h = 16 },
        .ctx = &audio_lbl,
        .draw_fn = drawBarLayer,
    });
    try comp.addLayer(.{
        .id = 4,
        .role = .toast_banner,
        .bounds = .{ .x = 44, .y = sh - 34, .w = 72, .h = 14 },
        .ctx = &toast_lbl,
        .draw_fn = drawToastLayer,
    });

    // Light-mode composition + scheduler diff feed.
    const light_res = try comp.composeAndSchedule(&front, &prev, &sched, 25, 100);
    try std.testing.expectEqual(@as(u8, 4), light_res.drawn_layers);
    try std.testing.expect(light_res.edge_clipped_layers >= 1);
    try std.testing.expect(!light_res.dark_inverted);
    try std.testing.expect(light_res.scheduled_refresh != null);

    // Hit-test gallery thumbnail card 0 cleanly.
    const c0 = thumb_grid.cardLayout(grid_cfg, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u16, 0), thumb_grid.hitTestCard(grid_cfg, c0.card_rect.x + 10, c0.card_rect.y + 10));

    // Toggle Dark mode: single-pass in-place inversion + GC16 clear.
    comp.setTheme(.dark);
    const dark_res = try comp.composeAndSchedule(&front, &prev, &sched, 25, 200);
    try std.testing.expect(dark_res.dark_inverted);
    const dark_ref = dark_res.scheduled_refresh orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ed060khe.RefreshMode.gc16, dark_ref.mode);
    // Pinned Light & Dark golden CRC-32 anchors for the 4-layer camera burst gallery screen.
    try std.testing.expectEqual(@as(u32, 0x9A6135E8), light_res.surface_crc32);
    try std.testing.expectEqual(@as(u32, 0x5ABA00BB), dark_res.surface_crc32);
}

test "media DSP fault injection: invalid EQ rate/band, full-scale saturation limiter ceiling, and abort ramp" {
    // 1. Invalid sample rate and out-of-range band index fail closed cleanly.
    try std.testing.expectError(error.InvalidSampleRate, biquad_eq.ParametricEq.init(0, true));
    var eq = try biquad_eq.ParametricEq.init(48_000, true);
    try std.testing.expectError(
        error.InvalidBandIndex,
        eq.setBand(99, .{ .kind = .peaking, .freq_hz = 1_000, .q_milli = 1_000, .gain_tenth_db = 30, .enabled = true }),
    );

    // 2. Heavy multi-band boost + full-scale input stays strictly within ReplayGainLimiter ceiling_q31.
    try eq.setBand(0, .{ .kind = .low_shelf, .freq_hz = 80, .q_milli = 707, .gain_tenth_db = 120, .enabled = true });
    try eq.setBand(1, .{ .kind = .peaking, .freq_hz = 1_000, .q_milli = 1_000, .gain_tenth_db = 120, .enabled = true });
    try eq.setBand(2, .{ .kind = .high_shelf, .freq_hz = 8_000, .q_milli = 707, .gain_tenth_db = 120, .enabled = true });
    var limiter = biquad_eq.ReplayGainLimiter.init(.{
        .gain_tenth_db = 60,
        .preamp_tenth_db = 60,
        .track_peak_q15 = 32_767,
        .prevent_clipping = true,
        .ceiling_q31 = biquad_eq.default_ceiling_q31,
    });
    var frames: [64]biquad_eq.StereoFrame = undefined;
    for (&frames, 0..) |*f, i| {
        const even = (i & 1) == 0;
        f.* = .{
            .left = if (even) biquad_eq.q31_max else biquad_eq.q31_min,
            .right = if (even) biquad_eq.q31_min else biquad_eq.q31_max,
        };
    }
    eq.processBlock(&frames);
    limiter.processBlock(&frames);
    for (frames) |f| {
        try std.testing.expect(@abs(f.left) <= biquad_eq.default_ceiling_q31);
        try std.testing.expect(@abs(f.right) <= biquad_eq.default_ceiling_q31);
    }

    // 3. RateTransitionFsm gracefully completes a rate switch strictly at zero gain.
    var fsm = transition_ramp.RateTransitionFsm.init(.{
        .fade_out_samples = 8,
        .post_switch_dwell_samples = 4,
        .fade_in_samples = 8,
        .curve = .linear,
    }, 0);
    fsm.requestSwitch(.{
        .mode = .i2s_pcm,
        .rate = .pcm_192k,
        .depth = .bits_24,
        .filter = .linear_phase_fast,
        .target_atten_half_db = 0,
    });
    try fsm.processBlock(&frames, null);
    try std.testing.expectEqual(@as(u32, 1), fsm.switches_completed);
    try std.testing.expectEqual(@as(u32, 0), fsm.reconfig_while_nonzero_violations);
    try std.testing.expectEqual(transition_ramp.TransitionPhase.idle, fsm.phase);
}
