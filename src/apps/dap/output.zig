//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Audiophile output route & amp stage switcher plus inline/MEMS mic recorder
//! stub for the first-party DAP app.
//! Enforces break-before-make relay transitions, blocks +/-12V Desktop amp mode
//! on 3.5mm SE earbuds, requires USB-C PD >= 20W for Desktop mode, and demotes
//! immediately on thermal hot/critical trips.

const std = @import("std");

pub const OutputRoute = enum(u8) {
    se_3_5mm,
    bal_4_4mm,
    bluetooth,
    usb_dac,

    pub fn label(self: OutputRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm SE",
            .bal_4_4mm => "4.4mm BAL",
            .bluetooth => "Bluetooth",
            .usb_dac => "USB-DAC",
        };
    }

    pub fn isAnalog(self: OutputRoute) bool {
        return self == .se_3_5mm or self == .bal_4_4mm;
    }

    pub fn next(self: OutputRoute) OutputRoute {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const AmpMode = enum(u8) {
    portable,
    desktop,

    pub fn label(self: AmpMode) []const u8 {
        return switch (self) {
            .portable => "Portable (+/-8.5V)",
            .desktop => "Desktop (+/-12.0V)",
        };
    }
};

pub const ThermalTier = enum(u8) {
    normal,
    warm_throttle,
    hot_disable_desktop_amp,
    critical_shutdown,

    pub fn allowsDesktopAmp(self: ThermalTier) bool {
        return self == .normal or self == .warm_throttle;
    }
};

pub const LockoutReason = enum(u8) {
    none,
    se_headphone_hv_blocked,
    pd_contract_required,
    thermal_hot_lockout,
    thermal_critical_mute,
    route_not_analog,

    pub fn bannerText(self: LockoutReason) []const u8 {
        return switch (self) {
            .none => "",
            .se_headphone_hv_blocked => "Desktop +/-12V locked out on 3.5mm SE jack",
            .pd_contract_required => "Connect >=20W USB-C PD for Desktop mode",
            .thermal_hot_lockout => "Thermal limit: Desktop amp locked out",
            .thermal_critical_mute => "Thermal critical: Audio outputs muted",
            .route_not_analog => "Analog amp stage inactive on digital route",
        };
    }
};

pub const EnvironmentTelemetry = struct {
    pd_desktop_capable: bool = false,
    pd_contract_watts: u16 = 0,
    thermal_tier: ThermalTier = .normal,
    board_temp_dc: i16 = 300,
    bt_connected: bool = false,
    usb_host_attached: bool = false,
    se_jack_inserted: bool = false,
    bal_jack_inserted: bool = false,
};

pub const SwitchResult = struct {
    accepted: bool,
    lockout: LockoutReason,
    requires_mute_transition: bool,
    demoted_to_portable: bool = false,
};

pub const OutputController = struct {
    route: OutputRoute = .se_3_5mm,
    amp_mode: AmpMode = .portable,
    env: EnvironmentTelemetry = .{},
    active_lockout: LockoutReason = .none,
    switch_count: u32 = 0,
    mute_transitions: u32 = 0,
    emergency_muted: bool = false,

    pub fn init() OutputController {
        return .{};
    }

    pub fn canEnableDesktop(self: *const OutputController) LockoutReason {
        if (self.env.thermal_tier == .critical_shutdown) return .thermal_critical_mute;
        if (!self.env.thermal_tier.allowsDesktopAmp()) return .thermal_hot_lockout;
        if (!self.route.isAnalog()) return .route_not_analog;
        if (self.route == .se_3_5mm) return .se_headphone_hv_blocked;
        if (!self.env.pd_desktop_capable) return .pd_contract_required;
        return .none;
    }

    pub fn setRoute(self: *OutputController, next_route: OutputRoute) SwitchResult {
        if (self.env.thermal_tier == .critical_shutdown) {
            self.active_lockout = .thermal_critical_mute;
            self.emergency_muted = true;
            return .{
                .accepted = false,
                .lockout = .thermal_critical_mute,
                .requires_mute_transition = false,
            };
        }
        if (next_route == self.route) {
            self.active_lockout = .none;
            return .{
                .accepted = true,
                .lockout = .none,
                .requires_mute_transition = false,
            };
        }

        var demoted = false;
        var lockout: LockoutReason = .none;
        if (self.amp_mode == .desktop and next_route != .bal_4_4mm) {
            self.amp_mode = .portable;
            demoted = true;
            lockout = if (next_route == .se_3_5mm) .se_headphone_hv_blocked else .route_not_analog;
        }

        self.route = next_route;
        self.switch_count +|= 1;
        self.mute_transitions +|= 1;
        self.active_lockout = lockout;
        return .{
            .accepted = true,
            .lockout = lockout,
            .requires_mute_transition = true,
            .demoted_to_portable = demoted,
        };
    }

    pub fn setAmpMode(self: *OutputController, mode: AmpMode) SwitchResult {
        if (self.env.thermal_tier == .critical_shutdown) {
            self.amp_mode = .portable;
            self.emergency_muted = true;
            self.active_lockout = .thermal_critical_mute;
            return .{
                .accepted = false,
                .lockout = .thermal_critical_mute,
                .requires_mute_transition = false,
            };
        }

        if (mode == .portable) {
            const changed = self.amp_mode != .portable;
            self.amp_mode = .portable;
            self.active_lockout = .none;
            if (changed) {
                self.switch_count +|= 1;
                self.mute_transitions +|= 1;
            }
            return .{
                .accepted = true,
                .lockout = .none,
                .requires_mute_transition = changed,
            };
        }

        const reason = self.canEnableDesktop();
        if (reason != .none) {
            self.active_lockout = reason;
            return .{
                .accepted = false,
                .lockout = reason,
                .requires_mute_transition = false,
            };
        }

        const changed = self.amp_mode != .desktop;
        self.amp_mode = .desktop;
        self.active_lockout = .none;
        if (changed) {
            self.switch_count +|= 1;
            self.mute_transitions +|= 1;
        }
        return .{
            .accepted = true,
            .lockout = .none,
            .requires_mute_transition = changed,
        };
    }

    /// Updates PD/thermal/jack telemetry and enforces automatic safe demotion.
    pub fn updateEnvironment(self: *OutputController, env: EnvironmentTelemetry) SwitchResult {
        self.env = env;

        if (env.thermal_tier == .critical_shutdown) {
            const was_desktop = self.amp_mode == .desktop;
            const newly_muted = !self.emergency_muted;
            self.amp_mode = .portable;
            self.emergency_muted = true;
            self.active_lockout = .thermal_critical_mute;
            if (was_desktop or newly_muted) self.mute_transitions +|= 1;
            return .{
                .accepted = true,
                .lockout = .thermal_critical_mute,
                .requires_mute_transition = was_desktop or newly_muted,
                .demoted_to_portable = was_desktop,
            };
        }

        self.emergency_muted = false;
        if (self.amp_mode == .desktop) {
            const reason = self.canEnableDesktop();
            if (reason != .none) {
                self.amp_mode = .portable;
                self.mute_transitions +|= 1;
                self.active_lockout = reason;
                return .{
                    .accepted = true,
                    .lockout = reason,
                    .requires_mute_transition = true,
                    .demoted_to_portable = true,
                };
            }
        }

        if (self.active_lockout == .thermal_critical_mute or
            (self.active_lockout == .pd_contract_required and env.pd_desktop_capable) or
            (self.active_lockout == .thermal_hot_lockout and env.thermal_tier.allowsDesktopAmp()))
        {
            self.active_lockout = .none;
        }

        return .{
            .accepted = true,
            .lockout = self.active_lockout,
            .requires_mute_transition = false,
        };
    }
};

pub const MicSource = enum(u8) {
    mems_im73a135,
    inline_trrs_ctia,

    pub fn label(self: MicSource) []const u8 {
        return switch (self) {
            .mems_im73a135 => "Onboard MEMS",
            .inline_trrs_ctia => "3.5mm Inline Mic",
        };
    }
};

pub const RecorderState = enum(u8) {
    idle,
    recording,
    paused,
    saved,
};

/// Inline/MEMS microphone recorder stub backed by TLV320ADC5120 on hardware.
pub const MicRecorderStub = struct {
    pub const max_gain_db: u8 = 42;
    pub const max_clip_ms: u32 = 3_600_000;

    source: MicSource = .mems_im73a135,
    state: RecorderState = .idle,
    sample_rate_hz: u32 = 48_000,
    gain_db: u8 = 18,
    hpf_enabled: bool = true,
    inline_mic_detected: bool = false,
    elapsed_ms: u32 = 0,
    peak_dbfs_tenths: i16 = -600,
    saved_clips: u32 = 0,

    pub fn init() MicRecorderStub {
        return .{};
    }

    pub fn selectSource(self: *MicRecorderStub, src: MicSource) error{ InlineMicAbsent, BusyRecording }!void {
        if (self.state == .recording) return error.BusyRecording;
        if (src == .inline_trrs_ctia and !self.inline_mic_detected) {
            return error.InlineMicAbsent;
        }
        self.source = src;
    }

    pub fn setInlineDetected(self: *MicRecorderStub, detected: bool) void {
        self.inline_mic_detected = detected;
        if (!detected and self.source == .inline_trrs_ctia) {
            self.source = .mems_im73a135;
        }
    }

    pub fn setGainDb(self: *MicRecorderStub, gain: u8) void {
        self.gain_db = @min(gain, max_gain_db);
    }

    pub fn toggleHpf(self: *MicRecorderStub) void {
        self.hpf_enabled = !self.hpf_enabled;
    }

    pub fn start(self: *MicRecorderStub) void {
        if (self.state == .idle or self.state == .saved) {
            self.elapsed_ms = 0;
            self.peak_dbfs_tenths = -600;
        }
        self.state = .recording;
    }

    pub fn pause(self: *MicRecorderStub) void {
        if (self.state == .recording) {
            self.state = .paused;
        }
    }

    pub fn tick(self: *MicRecorderStub, dt_ms: u32, measured_peak_tenths: i16) void {
        if (self.state != .recording) return;
        const next_ms = @as(u64, self.elapsed_ms) + dt_ms;
        self.elapsed_ms = @intCast(@min(next_ms, max_clip_ms));
        self.peak_dbfs_tenths = std.math.clamp(measured_peak_tenths, -960, 0);
    }

    pub fn stopAndSave(self: *MicRecorderStub) bool {
        if (self.state != .recording and self.state != .paused) return false;
        self.state = .saved;
        if (self.elapsed_ms > 0) {
            self.saved_clips +|= 1;
            return true;
        }
        return false;
    }
};

test "desktop amp lockouts for 3.5mm SE, missing PD, and thermal trip with auto-demotion" {
    var out = OutputController.init();

    // 3.5mm SE blocks desktop +/-12V even with PD active.
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .pd_contract_watts = 30, .thermal_tier = .normal });
    const se_res = out.setAmpMode(.desktop);
    try std.testing.expect(!se_res.accepted);
    try std.testing.expectEqual(LockoutReason.se_headphone_hv_blocked, se_res.lockout);

    // 4.4mm BAL without PD blocks desktop mode cleanly.
    _ = out.setRoute(.bal_4_4mm);
    _ = out.updateEnvironment(.{ .pd_desktop_capable = false, .pd_contract_watts = 0, .thermal_tier = .normal });
    const pd_res = out.setAmpMode(.desktop);
    try std.testing.expect(!pd_res.accepted);
    try std.testing.expectEqual(LockoutReason.pd_contract_required, pd_res.lockout);

    // 4.4mm BAL with PD >= 20W and normal thermal enables desktop mode.
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .pd_contract_watts = 45, .thermal_tier = .normal });
    const ok_res = out.setAmpMode(.desktop);
    try std.testing.expect(ok_res.accepted);
    try std.testing.expect(ok_res.requires_mute_transition);
    try std.testing.expectEqual(AmpMode.desktop, out.amp_mode);

    // Thermal hot trip automatically demotes back to portable with mute transition.
    const hot_res = out.updateEnvironment(.{
        .pd_desktop_capable = true,
        .pd_contract_watts = 45,
        .thermal_tier = .hot_disable_desktop_amp,
    });
    try std.testing.expect(hot_res.demoted_to_portable);
    try std.testing.expectEqual(AmpMode.portable, out.amp_mode);
    try std.testing.expectEqual(LockoutReason.thermal_hot_lockout, out.active_lockout);

    // Switching from desktop BAL to 3.5mm SE auto-demotes safely.
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .pd_contract_watts = 45, .thermal_tier = .normal });
    try std.testing.expect(out.setAmpMode(.desktop).accepted);
    const sw = out.setRoute(.se_3_5mm);
    try std.testing.expect(sw.accepted);
    try std.testing.expect(sw.demoted_to_portable);
    try std.testing.expectEqual(AmpMode.portable, out.amp_mode);
}

test "inline and MEMS mic recorder stub flow" {
    var rec = MicRecorderStub.init();
    try std.testing.expectError(error.InlineMicAbsent, rec.selectSource(.inline_trrs_ctia));
    rec.setInlineDetected(true);
    try rec.selectSource(.inline_trrs_ctia);
    rec.setGainDb(60);
    try std.testing.expectEqual(MicRecorderStub.max_gain_db, rec.gain_db);
    rec.start();
    try std.testing.expectError(error.BusyRecording, rec.selectSource(.mems_im73a135));
    rec.tick(2500, -125);
    rec.pause();
    try std.testing.expect(rec.stopAndSave());
    try std.testing.expectEqual(@as(u32, 1), rec.saved_clips);
    rec.setInlineDetected(false);
    try std.testing.expectEqual(MicSource.mems_im73a135, rec.source);
}

test "dap output fault injection: critical thermal mute from portable, counter saturation, and recorder bounds" {
    var out = OutputController.init();
    // Critical thermal from portable mode must still trigger an emergency mute transition once.
    const crit1 = out.updateEnvironment(.{ .thermal_tier = .critical_shutdown });
    try std.testing.expect(out.emergency_muted);
    try std.testing.expect(crit1.requires_mute_transition);
    try std.testing.expect(!crit1.demoted_to_portable);
    try std.testing.expectEqual(@as(u32, 1), out.mute_transitions);
    const crit2 = out.updateEnvironment(.{ .thermal_tier = .critical_shutdown });
    try std.testing.expect(!crit2.requires_mute_transition);

    // Route & amp changes refused while critical thermal stands.
    try std.testing.expect(!out.setRoute(.bal_4_4mm).accepted);
    try std.testing.expect(!out.setAmpMode(.desktop).accepted);

    // Recovery clears emergency mute and saturates counters without overflow.
    _ = out.updateEnvironment(.{ .thermal_tier = .normal, .pd_desktop_capable = true });
    try std.testing.expect(!out.emergency_muted);
    out.switch_count = std.math.maxInt(u32);
    out.mute_transitions = std.math.maxInt(u32);
    try std.testing.expect(out.setRoute(.bal_4_4mm).accepted);
    try std.testing.expectEqual(std.math.maxInt(u32), out.switch_count);
    try std.testing.expectEqual(std.math.maxInt(u32), out.mute_transitions);

    // Recorder bounds: zero-length save returns false, huge dt_ms clamps to max_clip_ms, saved_clips saturates.
    var rec = MicRecorderStub.init();
    try std.testing.expect(!rec.stopAndSave());
    rec.start();
    try std.testing.expect(!rec.stopAndSave());
    rec.start();
    rec.tick(std.math.maxInt(u32), 500);
    try std.testing.expectEqual(MicRecorderStub.max_clip_ms, rec.elapsed_ms);
    try std.testing.expectEqual(@as(i16, 0), rec.peak_dbfs_tenths);
    rec.saved_clips = std.math.maxInt(u32);
    try std.testing.expect(rec.stopAndSave());
    try std.testing.expectEqual(std.math.maxInt(u32), rec.saved_clips);
}
