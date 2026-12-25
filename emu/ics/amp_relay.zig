//! Omron K404/K405 (`G6K-2F-Y`) + Hybrid Headphone Amplifier Safety Monitor.
//!
//! Models the Rev 1 audio output relay & rail interlock matrix:
//! - Portable/IEM stage: `OPA1622` on +/-5V0_AUDIO (`AUDIO_AUX_EN`).
//! - Desktop Balanced stage: `2x OPA1656 + 8x BUF634A` on `LT8582` (+/-8.5 V
//!   low-Z or +/-12.0 V high-Z via `AUDIO_HP_RAIL_SEL`), enabled by
//!   `AUDIO_DESK_EN` and hardware-interlocked by `AUDIO_OUT_SEL = 4.4mm`,
//!   `AUDIO_FAULT_N`, `TMP1075` `AUDIO_THERM_ALERT_N`, and `MAIN_PWR_EN`.
//! - Output relays `K404`/`K405` controlled by `AUDIO_OUT_SEL` (`PC15`) and
//!   anti-pop mute relay controlled by `AUDIO_MUTE_RELAY_N` (`P600`).
//!
//! Catches and latches unsafe transitions so `ra8-emulator` surfaces them
//! directly in `fault_report` and `session_info`:
//! - `RELAY_HOT_SWITCH`: switching `K404`/`K405` while unmuted or HV energized
//! - `HV_ON_SE_VIOLATION`: requesting Desktop HV (+/-8.5/+/-12V) on 3.5 mm SE
//! - `RAIL_HOT_SWITCH`: toggling +/-8.5V <-> +/-12V while Desktop rail is live
//! - `THERMAL_LOCKOUT_VIOLATION`: requesting Desktop HV under TMP1075 alert
//! - `AUDIO_FAULT_LOCKOUT`: energizing amp while `AUDIO_FAULT_N` is asserted
//! - `WET_JACK_ENERGIZE`: unmuting into a moisture-contaminated headphone jack
//! - `BATT_OVERCURRENT_CAP`: battery desktop discharge > 3.0 A J201 rating
const std = @import("std");

pub const max_faults: usize = 16;

pub const OutputRoute = enum(u8) {
    se_3_5mm = 0,
    bal_4_4mm = 1,

    pub fn label(self: OutputRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm_se",
            .bal_4_4mm => "4.4mm_bal",
        };
    }
};

pub const HpRailLevel = enum(u8) {
    low_z_8v5 = 0,
    high_z_12v = 1,
};

pub const AmpMode = enum(u8) {
    off = 0,
    portable_5v = 1,
    desktop_8v5 = 2,
    desktop_12v = 3,

    pub fn label(self: AmpMode) []const u8 {
        return switch (self) {
            .off => "off",
            .portable_5v => "portable_5v",
            .desktop_8v5 => "desktop_8v5",
            .desktop_12v => "desktop_12v",
        };
    }

    pub fn railMilliVolts(self: AmpMode) u16 {
        return switch (self) {
            .off => 0,
            .portable_5v => 5000,
            .desktop_8v5 => 8500,
            .desktop_12v => 12000,
        };
    }
};

pub const FaultKind = enum {
    relay_hot_switch,
    hv_on_se_violation,
    rail_hot_switch,
    thermal_lockout_violation,
    audio_fault_lockout,
    wet_jack_energize,
    battery_discharge_cap_exceeded,

    pub fn code(self: FaultKind) []const u8 {
        return switch (self) {
            .relay_hot_switch => "RELAY_HOT_SWITCH",
            .hv_on_se_violation => "HV_ON_SE_VIOLATION",
            .rail_hot_switch => "RAIL_HOT_SWITCH",
            .thermal_lockout_violation => "THERMAL_LOCKOUT_VIOLATION",
            .audio_fault_lockout => "AUDIO_FAULT_LOCKOUT",
            .wet_jack_energize => "WET_JACK_ENERGIZE",
            .battery_discharge_cap_exceeded => "BATT_OVERCURRENT_CAP",
        };
    }

    pub fn message(self: FaultKind) []const u8 {
        return switch (self) {
            .relay_hot_switch => "Omron K404/K405 switched while output unmuted or HV rail energized",
            .hv_on_se_violation => "Desktop HV (+/-8.5V/+/-12V) requested while 3.5mm SE jack selected (blocked by U458)",
            .rail_hot_switch => "LT8582 +/-8.5V/+/-12V rail selector toggled while AUDIO_DESK_EN energized",
            .thermal_lockout_violation => "AUDIO_DESK_EN asserted while TMP1075 AUDIO_THERM_ALERT_N is active (Safety #4)",
            .audio_fault_lockout => "Amp rail requested while AUDIO_FAULT_N DC/OCP latch is active",
            .wet_jack_energize => "Headphone output unmuted while moisture ADC detected wet jack",
            .battery_discharge_cap_exceeded => "Desktop balanced battery discharge exceeded 3.0 A J201 continuous limit",
        };
    }
};

pub const SafetyFault = struct {
    kind: FaultKind,
    timestamp_ns: u64 = 0,
};

pub const PinState = struct {
    main_pwr_en: bool = true,
    audio_aux_en: bool = false,
    audio_desk_en: bool = false,
    audio_hp_rail_sel: HpRailLevel = .low_z_8v5,
    audio_out_sel: OutputRoute = .se_3_5mm,
    /// `AUDIO_MUTE_RELAY_N`: false = muted/safe, true = unmuted/live.
    audio_mute_relay_n: bool = false,
    /// Active-low `AUDIO_THERM_ALERT_N`: false = thermal alert active.
    audio_therm_alert_n: bool = true,
    /// Active-low `AUDIO_FAULT_N`: false = DC/OCP fault active.
    audio_fault_n: bool = true,
    /// Passive jack moisture ADC readings (~3300 mV dry empty, 500..2800 mV wet, ~0 mV dry plug).
    jack35_moist_mv: u16 = 3300,
    jack44_moist_mv: u16 = 3300,
    /// Active-low jack detect pins (false = plug inserted).
    hp_jack_det_35_n: bool = true,
    hp_jack_det_44_n: bool = true,
    /// True when battery discharge exceeds J201 3.0 A continuous limit without PD.
    battery_overcurrent: bool = false,
};

pub const AmpRelayMonitor = struct {
    pins: PinState = .{},
    relay_switch_count: u32 = 0,
    faults: [max_faults]SafetyFault = undefined,
    fault_count: usize = 0,

    pub fn isJackWet(moist_mv: u16) bool {
        return moist_mv >= 500 and moist_mv <= 2800;
    }

    pub fn effectiveAmpMode(self: *const AmpRelayMonitor) AmpMode {
        if (!self.pins.main_pwr_en or !self.pins.audio_fault_n) return .off;
        if (self.pins.audio_desk_en and
            self.pins.audio_out_sel == .bal_4_4mm and
            self.pins.audio_therm_alert_n)
        {
            return switch (self.pins.audio_hp_rail_sel) {
                .low_z_8v5 => .desktop_8v5,
                .high_z_12v => .desktop_12v,
            };
        }
        if (self.pins.audio_aux_en) return .portable_5v;
        return .off;
    }

    pub fn isSafe(self: *const AmpRelayMonitor) bool {
        return self.fault_count == 0;
    }

    pub fn faultSlice(self: *const AmpRelayMonitor) []const SafetyFault {
        return self.faults[0..self.fault_count];
    }

    pub fn hasFault(self: *const AmpRelayMonitor, kind: FaultKind) bool {
        for (self.faultSlice()) |f| {
            if (f.kind == kind) return true;
        }
        return false;
    }

    pub fn clearFaults(self: *AmpRelayMonitor) void {
        self.fault_count = 0;
    }

    pub fn applyPins(self: *AmpRelayMonitor, next: PinState, timestamp_ns: u64) void {
        const prev = self.pins;
        const prev_hv_live = prev.main_pwr_en and prev.audio_desk_en and
            prev.audio_out_sel == .bal_4_4mm and prev.audio_therm_alert_n and prev.audio_fault_n;

        if (next.audio_out_sel != prev.audio_out_sel) {
            self.relay_switch_count +|= 1;
            if (prev.audio_mute_relay_n or next.audio_mute_relay_n or prev_hv_live or next.audio_desk_en) {
                self.recordFault(.relay_hot_switch, timestamp_ns);
            }
        }

        if (next.audio_desk_en and next.audio_out_sel == .se_3_5mm) {
            self.recordFault(.hv_on_se_violation, timestamp_ns);
        }

        if (next.audio_hp_rail_sel != prev.audio_hp_rail_sel and (prev.audio_desk_en or next.audio_desk_en or prev.audio_mute_relay_n)) {
            self.recordFault(.rail_hot_switch, timestamp_ns);
        }

        if (next.audio_desk_en and !next.audio_therm_alert_n) {
            self.recordFault(.thermal_lockout_violation, timestamp_ns);
        }

        if ((next.audio_aux_en or next.audio_desk_en) and !next.audio_fault_n) {
            self.recordFault(.audio_fault_lockout, timestamp_ns);
        }

        if (next.audio_mute_relay_n) {
            const active_wet = switch (next.audio_out_sel) {
                .se_3_5mm => isJackWet(next.jack35_moist_mv),
                .bal_4_4mm => isJackWet(next.jack44_moist_mv),
            };
            if (active_wet) {
                self.recordFault(.wet_jack_energize, timestamp_ns);
            }
        }

        if (next.audio_desk_en and next.audio_out_sel == .bal_4_4mm and next.battery_overcurrent) {
            self.recordFault(.battery_discharge_cap_exceeded, timestamp_ns);
        }

        self.pins = next;
    }

    fn recordFault(self: *AmpRelayMonitor, kind: FaultKind, timestamp_ns: u64) void {
        if (self.hasFault(kind)) return;
        if (self.fault_count < self.faults.len) {
            self.faults[self.fault_count] = .{ .kind = kind, .timestamp_ns = timestamp_ns };
            self.fault_count += 1;
        }
    }
};

test "AmpRelayMonitor permits safe mute-switch-enable sequence and blocks hot-switch and HV-on-SE" {
    var mon = AmpRelayMonitor{};
    var p = mon.pins;

    // 1. Safe startup on 3.5 mm SE portable
    p.audio_aux_en = true;
    p.audio_out_sel = .se_3_5mm;
    p.audio_mute_relay_n = true;
    mon.applyPins(p, 100);
    try std.testing.expect(mon.isSafe());
    try std.testing.expectEqual(AmpMode.portable_5v, mon.effectiveAmpMode());

    // 2. Safe sequence to 4.4 mm balanced desktop (+/-12V): mute -> switch -> set rail -> desk_en -> unmute
    p.audio_mute_relay_n = false;
    mon.applyPins(p, 200);
    p.audio_out_sel = .bal_4_4mm;
    mon.applyPins(p, 300);
    p.audio_hp_rail_sel = .high_z_12v;
    mon.applyPins(p, 400);
    p.audio_desk_en = true;
    mon.applyPins(p, 500);
    p.audio_mute_relay_n = true;
    mon.applyPins(p, 600);
    try std.testing.expect(mon.isSafe());
    try std.testing.expectEqual(AmpMode.desktop_12v, mon.effectiveAmpMode());

    // 3. Unsafe hot-switch back to 3.5 mm SE while unmuted + HV energized -> flags BOTH hot-switch and HV-on-SE
    p.audio_out_sel = .se_3_5mm;
    mon.applyPins(p, 700);
    try std.testing.expect(!mon.isSafe());
    try std.testing.expect(mon.hasFault(.relay_hot_switch));
    try std.testing.expect(mon.hasFault(.hv_on_se_violation));
    // Hardware interlock U458 keeps desktop HV off on 3.5mm SE
    try std.testing.expectEqual(AmpMode.portable_5v, mon.effectiveAmpMode());
}

test "AmpRelayMonitor deduplicates repeated fault storms and saturates relay_switch_count" {
    var mon = AmpRelayMonitor{};
    var p = mon.pins;
    p.audio_aux_en = true;
    p.audio_out_sel = .se_3_5mm;
    p.audio_desk_en = true;

    // 20 repeated HV-on-SE fault events must occupy only 1 slot, not crowd out distinct faults.
    for (0..20) |i| {
        mon.applyPins(p, @intCast(100 + i));
    }
    try std.testing.expectEqual(@as(usize, 1), mon.faultSlice().len);
    try std.testing.expect(mon.hasFault(.hv_on_se_violation));

    // Trigger all remaining distinct critical faults; every kind must be recorded.
    p.audio_mute_relay_n = true;
    p.jack35_moist_mv = 1500;
    p.audio_therm_alert_n = false;
    p.audio_fault_n = false;
    p.audio_hp_rail_sel = .high_z_12v;
    p.audio_out_sel = .bal_4_4mm;
    p.jack44_moist_mv = 1500;
    p.battery_overcurrent = true;
    mon.applyPins(p, 500);

    try std.testing.expect(mon.hasFault(.hv_on_se_violation));
    try std.testing.expect(mon.hasFault(.relay_hot_switch));
    try std.testing.expect(mon.hasFault(.rail_hot_switch));
    try std.testing.expect(mon.hasFault(.thermal_lockout_violation));
    try std.testing.expect(mon.hasFault(.audio_fault_lockout));
    try std.testing.expect(mon.hasFault(.wet_jack_energize));
    try std.testing.expect(mon.hasFault(.battery_discharge_cap_exceeded));
    try std.testing.expectEqual(@as(usize, 7), mon.faultSlice().len);

    // relay_switch_count saturates cleanly at maxInt(u32).
    mon.relay_switch_count = std.math.maxInt(u32);
    p.audio_out_sel = .se_3_5mm;
    mon.applyPins(p, 600);
    try std.testing.expectEqual(std.math.maxInt(u32), mon.relay_switch_count);
}
