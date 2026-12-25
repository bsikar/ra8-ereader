//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 5 full E2E hardware workflows for the first-party Audiophile DAP app:
//! wires `fw_drv_audio` P3/P4 (`AmpProtectionFsm`, `UnitCalibration`,
//! `Uac2BridgeController`, and `self_test.runPost`) into `DapApp` with zero
//! heap allocations and full Cortex-M85 freestanding compatibility.

const std = @import("std");
const app_mod = @import("app.zig");
const dsp = @import("dsp.zig");
const output = @import("output.zig");

pub const DapApp = app_mod.DapApp;

pub const WorkflowError = error{
    AudioPostFailed,
    ThermalLockout,
    UsbDacNotActive,
    InvalidCalibration,
};

pub const AudioPostSummary = struct {
    all_passed: bool = false,
    hv_remained_off: bool = true,
    attempted_bits: u8 = 0,
    passed_bits: u8 = 0,
    failed_bits: u8 = 0,
    dac_chip_id: u8 = 0,
    xu_magic: u8 = 0,
    wet_35_detected: bool = false,
    wet_44_detected: bool = false,
    summary_buf: [128]u8 = @splat(0),
    summary_len: u8 = 0,

    pub fn summary(self: *const AudioPostSummary) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
};

pub const CalibrationView = struct {
    valid: bool = false,
    balance_half_db: i8 = 0,
    balance_enabled: bool = true,
    dc_trim_l_uv: i16 = 0,
    dc_trim_r_uv: i16 = 0,
    impedance_ohm: u16 = 32,
    se_atten_floor_half_db: u8 = 12,
    recommended_desktop: bool = false,
    max_vrms_mv: u16 = 0,
    safe_start_atten_half_db: u8 = 0,
    applied_ch1_half_db: u8 = 0,
    applied_ch2_half_db: u8 = 0,
};

pub const ProtectionStateKind = enum(u8) {
    normal,
    thermal_foldback,
    cooling_down,
    locked_out,
};

pub const ProtectionActionKind = enum(u8) {
    none,
    foldback_portable,
    emergency_mute_off,
    auto_recover_ready,
    permanent_lockout,
};

pub const ProtectionStatusView = struct {
    state: ProtectionStateKind = .normal,
    action: ProtectionActionKind = .none,
    allows_desktop_hv: bool = true,
    locked_out: bool = false,
    trip_count: u8 = 0,
};

pub const Uac2SessionState = struct {
    owner_id: u32 = 1,
    active: bool = false,
    post_verified: bool = false,
    last_feedback_q16_16: u32 = 0,
    feedback_packet: [4]u8 = @splat(0),
    format_changes: u32 = 0,
    sync_ticks: u32 = 0,
};

/// Comptime-generic bridge wiring `fw_drv_audio` P3/P4 drivers into `DapApp`.
pub fn DapHardwareWorkflow(comptime DrvAudio: type) type {
    return struct {
        /// Execute non-destructive audio POST (`ES9039Q2M`, `TLV320ADC5120`,
        /// dry HV-off relay check, wet-jack ADC, BT AT echo, `XU316` heartbeat)
        /// and enforce safe DAP output state when any hazard is detected.
        pub fn runAudioPost(
            dap: *DapApp,
            post_in: DrvAudio.self_test.PostInputs,
        ) AudioPostSummary {
            const report = DrvAudio.self_test.runPost(post_in);
            var out = AudioPostSummary{
                .all_passed = report.allPassed(),
                .hv_remained_off = report.hv_remained_off,
                .attempted_bits = report.attempted.bits(),
                .passed_bits = report.passed.bits(),
                .failed_bits = report.failed.bits(),
                .dac_chip_id = report.dac_chip_id,
                .xu_magic = report.xu_magic,
                .wet_35_detected = report.wet_35_detected,
                .wet_44_detected = report.wet_44_detected,
            };

            if (report.formatSummary(&out.summary_buf)) |formatted| {
                out.summary_len = @intCast(formatted.len);
            } else |_| {
                const fallback = if (out.all_passed) "POST PASS" else "POST FAIL";
                @memcpy(out.summary_buf[0..fallback.len], fallback);
                out.summary_len = @intCast(fallback.len);
            }

            if (!out.all_passed or out.wet_35_detected or out.wet_44_detected or !out.hv_remained_off) {
                var env = dap.out_ctrl.env;
                env.thermal_tier = .critical_shutdown;
                _ = dap.out_ctrl.updateEnvironment(env);
                dap.dsp_state.volume.muted = true;
                if (dap.playback == .playing) {
                    dap.playback = .paused;
                }
                dap.dirty_refresh = .quality_gc16;
            }
            return out;
        }

        /// Validate per-unit `'ACAL'` calibration, compute impedance gain
        /// profile, and apply channel-balanced attenuation to `ES9039Q2M`.
        pub fn applyUnitCalibration(
            dap: *DapApp,
            cal: DrvAudio.UnitCalibration,
            dac: ?*DrvAudio.Es9039q2m,
            pd_desktop_capable: bool,
        ) !CalibrationView {
            try cal.validate();
            const jack: DrvAudio.amp_relays.OutputJack = switch (dap.out_ctrl.route) {
                .bal_4_4mm => .bal_4_4mm,
                .se_3_5mm => .se_3_5mm,
                .bluetooth, .usb_dac => .none,
            };
            const profile = try DrvAudio.calibration.profileForImpedance(
                cal.impedance_ohm,
                jack,
                pd_desktop_capable,
            );

            // Convert DAP volume step (0..199, higher = louder; muted = 199) to DAC
            // half-dB attenuation (0 = 0.0 dB, 199 = -99.5 dB) and enforce safe floor.
            const req_atten: u8 = dap.dsp_state.volume.attenuationHalfDb();
            const effective_atten: u8 = @max(req_atten, profile.safe_start_atten_half_db);
            const stereo = if (dac) |d|
                try cal.applyVolumeToDac(d, effective_atten, jack)
            else
                cal.applyBalance(effective_atten, jack);

            const rec_desk = profile.recommended_mode == .desktop_12v0;
            if (rec_desk and dap.out_ctrl.route == .bal_4_4mm and pd_desktop_capable) {
                var env = dap.out_ctrl.env;
                env.pd_desktop_capable = true;
                _ = dap.out_ctrl.updateEnvironment(env);
                _ = dap.out_ctrl.setAmpMode(.desktop);
            } else if (!rec_desk and dap.out_ctrl.amp_mode == .desktop) {
                _ = dap.out_ctrl.setAmpMode(.portable);
            }

            return .{
                .valid = true,
                .balance_half_db = cal.balance_half_db,
                .balance_enabled = cal.balance_enabled,
                .dc_trim_l_uv = cal.dc_trim_l_uv,
                .dc_trim_r_uv = cal.dc_trim_r_uv,
                .impedance_ohm = cal.impedance_ohm,
                .se_atten_floor_half_db = cal.se_atten_floor_half_db,
                .recommended_desktop = rec_desk,
                .max_vrms_mv = profile.max_vrms_mv,
                .safe_start_atten_half_db = profile.safe_start_atten_half_db,
                .applied_ch1_half_db = stereo.ch1_half_db,
                .applied_ch2_half_db = stereo.ch2_half_db,
            };
        }

        /// Advance `AmpProtectionFsm` (optionally driving hardware `AmpRelays`)
        /// and mirror thermal foldback, emergency mute, or lockout into `DapApp`.
        pub fn stepAmpProtection(
            dap: *DapApp,
            fsm: *DrvAudio.AmpProtectionFsm,
            sample: DrvAudio.amp_protection.SensorSample,
            relays: ?*DrvAudio.AmpRelays,
            safety_inputs: ?DrvAudio.amp_relays.SafetyInputs,
        ) !ProtectionStatusView {
            const act = if (relays) |r|
                try fsm.applyToRelays(r, sample, safety_inputs orelse .{})
            else
                fsm.step(sample);

            const action_kind: ProtectionActionKind = switch (act) {
                .none => .none,
                .foldback_portable => .foldback_portable,
                .emergency_mute_off => .emergency_mute_off,
                .auto_recover_ready => .auto_recover_ready,
                .permanent_lockout => .permanent_lockout,
            };
            const state_kind: ProtectionStateKind = switch (fsm.state) {
                .normal => .normal,
                .thermal_foldback => .thermal_foldback,
                .cooling_down => .cooling_down,
                .locked_out => .locked_out,
            };

            var env = dap.out_ctrl.env;
            env.board_temp_dc = @intCast(std.math.clamp(
                @divTrunc(sample.board_temp_mc, 100),
                std.math.minInt(i16),
                std.math.maxInt(i16),
            ));
            dap.out_ctrl.env.board_temp_dc = env.board_temp_dc;
            switch (action_kind) {
                .foldback_portable => {
                    env.thermal_tier = .hot_disable_desktop_amp;
                    _ = dap.out_ctrl.updateEnvironment(env);
                    dap.dirty_refresh = .quality_gc16;
                },
                .emergency_mute_off, .permanent_lockout => {
                    env.thermal_tier = .critical_shutdown;
                    _ = dap.out_ctrl.updateEnvironment(env);
                    dap.dsp_state.volume.muted = true;
                    if (dap.playback == .playing) {
                        dap.playback = .paused;
                    }
                    dap.dirty_refresh = .quality_gc16;
                },
                .auto_recover_ready => {
                    env.thermal_tier = .normal;
                    _ = dap.out_ctrl.updateEnvironment(env);
                },
                .none => {
                    if (state_kind == .normal and env.thermal_tier != .normal) {
                        env.thermal_tier = .normal;
                        _ = dap.out_ctrl.updateEnvironment(env);
                    }
                },
            }

            return .{
                .state = state_kind,
                .action = action_kind,
                .allows_desktop_hv = fsm.allowsDesktopHv(),
                .locked_out = fsm.isLockedOut(),
                .trip_count = fsm.trip_count,
            };
        }

        /// Acquire exclusive `XU316` USB-DAC ownership only after audio POST
        /// passes with HV rails confirmed off, then switch `DapApp` route.
        pub fn acquireUsbDac(
            dap: *DapApp,
            session: *Uac2SessionState,
            uac2: *DrvAudio.Uac2BridgeController,
            post: *const AudioPostSummary,
        ) !void {
            if (!post.all_passed or !post.hv_remained_off or post.wet_35_detected or post.wet_44_detected) {
                return WorkflowError.AudioPostFailed;
            }
            if (dap.out_ctrl.env.thermal_tier == .critical_shutdown) {
                return WorkflowError.ThermalLockout;
            }
            try uac2.acquireExclusiveMode(session.owner_id);
            session.active = true;
            session.post_verified = true;

            var env = dap.out_ctrl.env;
            env.usb_host_attached = true;
            _ = dap.out_ctrl.updateEnvironment(env);
            dap.handleAction(.{ .select_output_route = .usb_dac });
        }

        /// Poll `XU316` UAC2 bridge, synchronize `ES9039Q2M` format/rate/volume
        /// and 16.16 explicit feedback, and mirror host mute/volume into `DapApp`.
        pub fn syncUsbDac(
            dap: *DapApp,
            session: *Uac2SessionState,
            uac2: *DrvAudio.Uac2BridgeController,
            dac: *DrvAudio.Es9039q2m,
            dma_fill: u32,
            dma_cap: u32,
            cal: ?DrvAudio.UnitCalibration,
            jack: DrvAudio.amp_relays.OutputJack,
            switch_cfg: DrvAudio.es9039q2m_dsp.ModeSwitchConfig,
        ) !DrvAudio.usb_uac2.SyncStepResult {
            if (!session.active) return WorkflowError.UsbDacNotActive;
            const res = try uac2.pollAndSync(
                session.owner_id,
                dac,
                dma_fill,
                dma_cap,
                cal,
                jack,
                switch_cfg,
            );
            session.last_feedback_q16_16 = res.feedback_q16_16;
            session.feedback_packet = res.feedback_packet;
            session.sync_ticks +%= 1;
            if (res.format_changed) {
                session.format_changes +%= 1;
                dap.dirty_refresh = .quality_gc16;
            }
            if (res.mute_synced) {
                dap.dsp_state.volume.muted = res.status.host_muted;
            }
            if (res.volume_synced) {
                dap.dsp_state.volume.setStep(dsp.VolumeControl.max_step -| res.status.host_vol_half_db);
            }
            return res;
        }

        /// Release exclusive `XU316` USB-DAC ownership and restore safe portable route.
        pub fn releaseUsbDac(
            dap: *DapApp,
            session: *Uac2SessionState,
            uac2: *DrvAudio.Uac2BridgeController,
        ) !void {
            if (!session.active) return;
            try uac2.releaseExclusiveMode(session.owner_id);
            session.active = false;
            dap.handleAction(.{ .select_output_route = .se_3_5mm });
        }
    };
}

test "DapHardwareWorkflow: POST gate, UnitCalibration, AmpProtectionFsm, and UAC2 E2E" {
    const FakeDrvAudio = struct {
        pub const amp_relays = struct {
            pub const OutputJack = enum(u8) { none, se_3_5mm, bal_4_4mm };
            pub const AmpMode = enum(u8) { off, portable_5v0, desktop_12v0 };
            pub const Gain = enum(u8) { low, high };
            pub const SafetyInputs = struct {
                pd_desktop_capable: bool = false,
                moisture_35: bool = false,
                moisture_44: bool = false,
                sw_thermal_trip: bool = false,
            };
        };

        pub const AmpRelays = struct {
            last_mode: amp_relays.AmpMode = .portable_5v0,
            muted: bool = false,
        };

        pub const Es9039q2m = struct {
            ch1_atten: u8 = 0,
            ch2_atten: u8 = 0,
        };

        pub const es9039q2m_dsp = struct {
            pub const ModeSwitchConfig = struct {};
        };

        pub const self_test = struct {
            pub const PostChecks = struct {
                raw: u8 = 0,
                pub fn bits(self: PostChecks) u8 {
                    return self.raw;
                }
            };
            pub const PostInputs = struct {
                force_fail: bool = false,
                wet_44: bool = false,
            };
            pub const PostReport = struct {
                attempted: PostChecks = .{ .raw = 0x3F },
                passed: PostChecks = .{ .raw = 0x3F },
                failed: PostChecks = .{ .raw = 0x00 },
                hv_remained_off: bool = true,
                dac_chip_id: u8 = 0x99,
                xu_magic: u8 = 0x31,
                wet_35_detected: bool = false,
                wet_44_detected: bool = false,
                pub fn allPassed(self: *const PostReport) bool {
                    return self.hv_remained_off and self.failed.raw == 0 and self.attempted.raw != 0;
                }
                pub fn formatSummary(self: *const PostReport, out: []u8) ![]const u8 {
                    return std.fmt.bufPrint(out, "POST {s} dac=0x{X:0>2}", .{
                        if (self.allPassed()) "PASS" else "FAIL",
                        self.dac_chip_id,
                    });
                }
            };
            pub fn runPost(in: PostInputs) PostReport {
                if (in.force_fail) {
                    return .{
                        .passed = .{ .raw = 0x1F },
                        .failed = .{ .raw = 0x20 },
                        .wet_44_detected = in.wet_44,
                    };
                }
                return .{ .wet_44_detected = in.wet_44 };
            }
        };

        pub const calibration = struct {
            pub const StereoAtten = struct { ch1_half_db: u8, ch2_half_db: u8 };
            pub const ImpedanceGainProfile = struct {
                recommended_mode: amp_relays.AmpMode,
                max_vrms_mv: u16,
                safe_start_atten_half_db: u8,
            };
            pub fn profileForImpedance(z: u16, jack: amp_relays.OutputJack, pd_ok: bool) !ImpedanceGainProfile {
                if (z < 16 or z > 600) return error.ImpedanceOutOfRange;
                if (z >= 150 and jack == .bal_4_4mm and pd_ok) {
                    return .{ .recommended_mode = .desktop_12v0, .max_vrms_mv = 7000, .safe_start_atten_half_db = 40 };
                }
                return .{ .recommended_mode = .portable_5v0, .max_vrms_mv = 2000, .safe_start_atten_half_db = 32 };
            }
        };

        pub const UnitCalibration = struct {
            balance_half_db: i8 = 0,
            balance_enabled: bool = true,
            dc_trim_l_uv: i16 = 0,
            dc_trim_r_uv: i16 = 0,
            impedance_ohm: u16 = 32,
            se_atten_floor_half_db: u8 = 12,
            pub fn validate(self: UnitCalibration) !void {
                if (self.impedance_ohm < 16 or self.impedance_ohm > 600) return error.ImpedanceOutOfRange;
            }
            pub fn applyBalance(self: UnitCalibration, base_atten: u8, jack: amp_relays.OutputJack) calibration.StereoAtten {
                const eff = if (jack == .se_3_5mm) @max(base_atten, self.se_atten_floor_half_db) else base_atten;
                const ch1: u8 = if (self.balance_half_db > 0) eff +| @as(u8, @intCast(self.balance_half_db)) else eff;
                const ch2: u8 = if (self.balance_half_db < 0) eff +| @as(u8, @intCast(-self.balance_half_db)) else eff;
                return .{ .ch1_half_db = ch1, .ch2_half_db = ch2 };
            }
            pub fn applyVolumeToDac(self: UnitCalibration, dac: *Es9039q2m, base_atten: u8, jack: amp_relays.OutputJack) !calibration.StereoAtten {
                const s = self.applyBalance(base_atten, jack);
                dac.ch1_atten = s.ch1_half_db;
                dac.ch2_atten = s.ch2_half_db;
                return s;
            }
        };

        pub const amp_protection = struct {
            pub const ProtectionState = enum(u8) { normal, thermal_foldback, cooling_down, locked_out };
            pub const ProtectionAction = enum(u8) { none, foldback_portable, emergency_mute_off, auto_recover_ready, permanent_lockout };
            pub const SensorSample = struct {
                now_ms: u64,
                board_temp_mc: i32 = 25_000,
                leg_current_ma: u16 = 0,
            };
        };

        pub const AmpProtectionFsm = struct {
            state: amp_protection.ProtectionState = .normal,
            trip_count: u8 = 0,
            pub fn isLockedOut(self: *const AmpProtectionFsm) bool {
                return self.state == .locked_out;
            }
            pub fn allowsDesktopHv(self: *const AmpProtectionFsm) bool {
                return self.state == .normal;
            }
            pub fn step(self: *AmpProtectionFsm, s: amp_protection.SensorSample) amp_protection.ProtectionAction {
                if (s.board_temp_mc >= 60_000) {
                    self.state = .locked_out;
                    self.trip_count += 1;
                    return .permanent_lockout;
                }
                if (s.board_temp_mc >= 50_000) {
                    self.state = .thermal_foldback;
                    return .foldback_portable;
                }
                self.state = .normal;
                return .auto_recover_ready;
            }
            pub fn applyToRelays(self: *AmpProtectionFsm, r: *AmpRelays, s: amp_protection.SensorSample, _: amp_relays.SafetyInputs) !amp_protection.ProtectionAction {
                const act = self.step(s);
                if (act == .foldback_portable) r.last_mode = .portable_5v0;
                if (act == .permanent_lockout) r.muted = true;
                return act;
            }
        };

        pub const usb_uac2 = struct {
            pub const BridgeStatus = struct {
                host_vol_half_db: u8 = 24,
                host_muted: bool = false,
            };
            pub const SyncStepResult = struct {
                status: BridgeStatus = .{},
                format_changed: bool = true,
                volume_synced: bool = true,
                mute_synced: bool = true,
                feedback_q16_16: u32 = 0x0058_3333,
                feedback_packet: [4]u8 = .{ 0x33, 0x33, 0x58, 0x00 },
            };
        };

        pub const Uac2BridgeController = struct {
            owner: ?u32 = null,
            pub fn acquireExclusiveMode(self: *Uac2BridgeController, owner_id: u32) !void {
                if (self.owner != null) return error.AlreadyLocked;
                self.owner = owner_id;
            }
            pub fn releaseExclusiveMode(self: *Uac2BridgeController, owner_id: u32) !void {
                if (self.owner != owner_id) return error.NotLockOwner;
                self.owner = null;
            }
            pub fn pollAndSync(
                self: *Uac2BridgeController,
                owner_id: u32,
                _: *Es9039q2m,
                _: u32,
                _: u32,
                _: ?UnitCalibration,
                _: amp_relays.OutputJack,
                _: es9039q2m_dsp.ModeSwitchConfig,
            ) !usb_uac2.SyncStepResult {
                if (self.owner != owner_id) return error.NotLockOwner;
                return .{};
            }
        };
    };

    const Wf = DapHardwareWorkflow(FakeDrvAudio);
    var dap = DapApp.init();
    var uac2 = FakeDrvAudio.Uac2BridgeController{};
    var session = Uac2SessionState{ .owner_id = 42 };
    var dac = FakeDrvAudio.Es9039q2m{};

    // Failed POST blocks USB-DAC and mutes output.
    const bad_post = Wf.runAudioPost(&dap, .{ .force_fail = true, .wet_44 = true });
    try std.testing.expect(!bad_post.all_passed);
    try std.testing.expect(dap.dsp_state.volume.muted);
    try std.testing.expectError(WorkflowError.AudioPostFailed, Wf.acquireUsbDac(&dap, &session, &uac2, &bad_post));

    // Passing POST allows calibration + protection + exclusive USB-DAC streaming.
    dap.dsp_state.volume.muted = false;
    _ = dap.out_ctrl.updateEnvironment(.{ .pd_desktop_capable = true, .pd_contract_watts = 30, .bal_jack_inserted = true });
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    const good_post = Wf.runAudioPost(&dap, .{});
    try std.testing.expect(good_post.all_passed);
    try std.testing.expect(std.mem.indexOf(u8, good_post.summary(), "POST PASS") != null);

    const cal = FakeDrvAudio.UnitCalibration{ .balance_half_db = 2, .impedance_ohm = 300 };
    const cal_view = try Wf.applyUnitCalibration(&dap, cal, &dac, true);
    try std.testing.expect(cal_view.recommended_desktop);
    try std.testing.expectEqual(output.AmpMode.desktop, dap.out_ctrl.amp_mode);
    try std.testing.expect(dac.ch1_atten == dac.ch2_atten + 2);

    var fsm = FakeDrvAudio.AmpProtectionFsm{};
    var relays = FakeDrvAudio.AmpRelays{};
    const fold = try Wf.stepAmpProtection(&dap, &fsm, .{ .now_ms = 1000, .board_temp_mc = 52_000 }, &relays, .{});
    try std.testing.expectEqual(ProtectionActionKind.foldback_portable, fold.action);
    try std.testing.expectEqual(output.AmpMode.portable, dap.out_ctrl.amp_mode);

    const lock = try Wf.stepAmpProtection(&dap, &fsm, .{ .now_ms = 2000, .board_temp_mc = 62_000 }, &relays, .{});
    try std.testing.expect(lock.locked_out);
    try std.testing.expect(dap.dsp_state.volume.muted);
    try std.testing.expectError(WorkflowError.ThermalLockout, Wf.acquireUsbDac(&dap, &session, &uac2, &good_post));

    // Recover thermal state -> exclusive USB-DAC acquisition & sync succeed.
    const rec = try Wf.stepAmpProtection(&dap, &fsm, .{ .now_ms = 6000, .board_temp_mc = 32_000 }, &relays, .{});
    try std.testing.expectEqual(ProtectionActionKind.auto_recover_ready, rec.action);
    try Wf.acquireUsbDac(&dap, &session, &uac2, &good_post);
    try std.testing.expect(session.active);
    try std.testing.expectEqual(output.OutputRoute.usb_dac, dap.out_ctrl.route);

    const step = try Wf.syncUsbDac(&dap, &session, &uac2, &dac, 480, 1024, cal, .bal_4_4mm, .{});
    try std.testing.expect(step.format_changed);
    try std.testing.expectEqual(@as(u32, 1), session.sync_ticks);
    try std.testing.expectEqual(@as(u8, dsp.VolumeControl.max_step - 24), dap.dsp_state.volume.step);

    try Wf.releaseUsbDac(&dap, &session, &uac2);
    try std.testing.expect(!session.active);
    try std.testing.expectEqual(output.OutputRoute.se_3_5mm, dap.out_ctrl.route);
}

test "DapHardwareWorkflow fault injection: extreme temp clamping, volume scale cap, and inactive UAC2 guards" {
    const FaultDrv = struct {
        pub const amp_relays = struct {
            pub const OutputJack = enum(u8) { none, se_3_5mm, bal_4_4mm };
            pub const AmpMode = enum(u8) { off, portable_5v0, desktop_12v0 };
            pub const SafetyInputs = struct {};
        };
        pub const AmpRelays = struct {};
        pub const Es9039q2m = struct { ch1: u8 = 0, ch2: u8 = 0 };
        pub const es9039q2m_dsp = struct {
            pub const ModeSwitchConfig = struct {};
        };
        pub const calibration = struct {
            pub const StereoAtten = struct { ch1_half_db: u8, ch2_half_db: u8 };
            pub const ImpedanceGainProfile = struct {
                recommended_mode: amp_relays.AmpMode,
                max_vrms_mv: u16,
                safe_start_atten_half_db: u8,
            };
            pub fn profileForImpedance(_: u16, _: amp_relays.OutputJack, _: bool) !ImpedanceGainProfile {
                return .{ .recommended_mode = .portable_5v0, .max_vrms_mv = 2000, .safe_start_atten_half_db = 20 };
            }
        };
        pub const UnitCalibration = struct {
            balance_half_db: i8 = 0,
            balance_enabled: bool = true,
            dc_trim_l_uv: i16 = 0,
            dc_trim_r_uv: i16 = 0,
            impedance_ohm: u16 = 32,
            se_atten_floor_half_db: u8 = 12,
            pub fn validate(_: UnitCalibration) !void {}
            pub fn applyBalance(_: UnitCalibration, base_atten: u8, _: amp_relays.OutputJack) calibration.StereoAtten {
                return .{ .ch1_half_db = base_atten, .ch2_half_db = base_atten };
            }
            pub fn applyVolumeToDac(_: UnitCalibration, dac: *Es9039q2m, base_atten: u8, _: amp_relays.OutputJack) !calibration.StereoAtten {
                dac.ch1 = base_atten;
                dac.ch2 = base_atten;
                return .{ .ch1_half_db = base_atten, .ch2_half_db = base_atten };
            }
        };
        pub const amp_protection = struct {
            pub const ProtectionState = enum(u8) { normal, thermal_foldback, cooling_down, locked_out };
            pub const ProtectionAction = enum(u8) { none, foldback_portable, emergency_mute_off, auto_recover_ready, permanent_lockout };
            pub const SensorSample = struct { now_ms: u64, board_temp_mc: i32 };
        };
        pub const AmpProtectionFsm = struct {
            state: amp_protection.ProtectionState = .normal,
            trip_count: u8 = 0,
            pub fn isLockedOut(self: *const AmpProtectionFsm) bool {
                return self.state == .locked_out;
            }
            pub fn allowsDesktopHv(self: *const AmpProtectionFsm) bool {
                return self.state == .normal;
            }
            pub fn step(_: *AmpProtectionFsm, _: amp_protection.SensorSample) amp_protection.ProtectionAction {
                return .none;
            }
            pub fn applyToRelays(self: *AmpProtectionFsm, _: *AmpRelays, s: amp_protection.SensorSample, _: amp_relays.SafetyInputs) !amp_protection.ProtectionAction {
                return self.step(s);
            }
        };
        pub const usb_uac2 = struct {
            pub const BridgeStatus = struct { host_vol_half_db: u8 = 0, host_muted: bool = false };
            pub const SyncStepResult = struct {
                status: BridgeStatus = .{},
                format_changed: bool = false,
                volume_synced: bool = true,
                mute_synced: bool = false,
                feedback_q16_16: u32 = 0,
                feedback_packet: [4]u8 = @splat(0),
            };
        };
        pub const Uac2BridgeController = struct {
            pub fn releaseExclusiveMode(_: *Uac2BridgeController, _: u32) !void {}
            pub fn pollAndSync(
                _: *Uac2BridgeController,
                _: u32,
                _: *Es9039q2m,
                _: u32,
                _: u32,
                _: ?UnitCalibration,
                _: amp_relays.OutputJack,
                _: es9039q2m_dsp.ModeSwitchConfig,
            ) !usb_uac2.SyncStepResult {
                return .{ .status = .{ .host_vol_half_db = 0 }, .volume_synced = true };
            }
        };
    };

    const Wf = DapHardwareWorkflow(FaultDrv);
    var dap = DapApp.init();
    var dac = FaultDrv.Es9039q2m{};

    // Muted volume applies max attenuation (199 half-dB) during calibration.
    dap.dsp_state.volume.setStep(199);
    dap.dsp_state.volume.muted = true;
    const cal_muted = try Wf.applyUnitCalibration(&dap, .{}, &dac, false);
    try std.testing.expectEqual(dsp.VolumeControl.max_step, cal_muted.applied_ch1_half_db);
    dap.dsp_state.volume.muted = false;
    const cal_full = try Wf.applyUnitCalibration(&dap, .{}, &dac, false);
    try std.testing.expectEqual(@as(u8, 20), cal_full.applied_ch1_half_db);

    // Corrupt extreme millidegree temperatures clamp to i16 without panicking.
    var fsm = FaultDrv.AmpProtectionFsm{};
    _ = try Wf.stepAmpProtection(&dap, &fsm, .{ .now_ms = 1, .board_temp_mc = std.math.maxInt(i32) }, null, null);
    try std.testing.expectEqual(std.math.maxInt(i16), dap.out_ctrl.env.board_temp_dc);
    _ = try Wf.stepAmpProtection(&dap, &fsm, .{ .now_ms = 2, .board_temp_mc = std.math.minInt(i32) }, null, null);
    try std.testing.expectEqual(std.math.minInt(i16), dap.out_ctrl.env.board_temp_dc);

    // Inactive UAC2 rejects syncUsbDac; active UAC2 respects volume limit_step cap.
    var session = Uac2SessionState{};
    var uac2 = FaultDrv.Uac2BridgeController{};
    try std.testing.expectError(
        WorkflowError.UsbDacNotActive,
        Wf.syncUsbDac(&dap, &session, &uac2, &dac, 0, 1024, null, .se_3_5mm, .{}),
    );
    try Wf.releaseUsbDac(&dap, &session, &uac2);

    dap.dsp_state.volume.setLimit(dsp.VolumeControl.se_route_cap_step);
    session.active = true;
    _ = try Wf.syncUsbDac(&dap, &session, &uac2, &dac, 0, 1024, null, .se_3_5mm, .{});
    try std.testing.expectEqual(dsp.VolumeControl.se_route_cap_step, dap.dsp_state.volume.step);
}
