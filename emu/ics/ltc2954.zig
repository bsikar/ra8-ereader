//! ADI LTC2954ITS8-1 virtual pushbutton on/off controller (`POWER_BUTTON_N`
//! P303 / IRQ29-DS, `POWER_KILL_N` P207 open-drain).
//!
//! Models INT# glitch debounce, short vs long press injection, 512 ms KILL#
//! boot-blanking hold timer, soft-shutdown handshake, and irreversible
//! emergency `KILL# = LOW` latch until power cycle.
const std = @import("std");

pub const default_debounce_ns: u64 = 32_000_000;
pub const default_long_press_ns: u64 = 1_500_000_000;
pub const default_boot_hold_window_ns: u64 = 512_000_000;

pub const PressKind = enum(u8) {
    none = 0,
    short_press = 1,
    long_press = 2,
};

pub const PowerState = enum(u8) {
    boot_blanking = 0,
    running = 1,
    soft_shutdown_pending = 2,
    powered_off_clean = 3,
    emergency_kill_latched = 4,

    pub fn label(self: PowerState) []const u8 {
        return switch (self) {
            .boot_blanking => "boot_blanking",
            .running => "running",
            .soft_shutdown_pending => "soft_shutdown_pending",
            .powered_off_clean => "powered_off_clean",
            .emergency_kill_latched => "emergency_kill_latched",
        };
    }
};

pub const Telemetry = struct {
    state: PowerState,
    main_pwr_en: bool,
    int_n_pin: bool,
    kill_n_held: bool,
    last_press: PressKind,
    short_press_count: u32,
    long_press_count: u32,
    glitch_rejected_count: u32,
    emergency_kill_latched: bool,
    boot_hold_expired: bool,
};

pub const Ltc2954 = struct {
    state: PowerState = .boot_blanking,
    boot_start_ns: u64 = 0,
    last_tick_ns: u64 = 0,
    boot_hold_window_ns: u64 = default_boot_hold_window_ns,
    debounce_ns: u64 = default_debounce_ns,
    long_press_ns: u64 = default_long_press_ns,

    kill_n_high: bool = false,
    kill_ever_held: bool = false,
    int_n_pin: bool = true,
    last_press: PressKind = .none,
    short_press_count: u32 = 0,
    long_press_count: u32 = 0,
    glitch_rejected_count: u32 = 0,
    boot_hold_expired: bool = false,

    pub fn mainPwrEn(self: *const Ltc2954) bool {
        return switch (self.state) {
            .boot_blanking, .running, .soft_shutdown_pending => true,
            .powered_off_clean, .emergency_kill_latched => false,
        };
    }

    pub fn isEmergencyLatched(self: *const Ltc2954) bool {
        return self.state == .emergency_kill_latched or self.boot_hold_expired;
    }

    /// Emulator knob: inject a pushbutton press of `duration_ms`.
    /// Pulses shorter than `debounce_ns` are rejected as contact bounce.
    pub fn injectPress(self: *Ltc2954, duration_ms: u32) PressKind {
        const dur_ns: u64 = @as(u64, duration_ms) * 1_000_000;
        if (dur_ns < self.debounce_ns) {
            self.glitch_rejected_count +|= 1;
            return .none;
        }
        if (self.state == .powered_off_clean or self.state == .emergency_kill_latched) {
            self.powerCycle(self.last_tick_ns);
            return .short_press;
        }
        self.int_n_pin = false; // assert active-low INT#
        if (dur_ns >= self.long_press_ns) {
            self.last_press = .long_press;
            self.long_press_count +|= 1;
            if (self.state == .running or self.state == .boot_blanking) {
                self.state = .soft_shutdown_pending;
            }
            return .long_press;
        }
        self.last_press = .short_press;
        self.short_press_count +|= 1;
        return .short_press;
    }

    pub fn releaseInt(self: *Ltc2954) void {
        self.int_n_pin = true;
    }

    /// Update firmware-driven open-drain `POWER_KILL_N` (`P207`).
    pub fn setKillPin(self: *Ltc2954, high: bool) void {
        if (self.state == .emergency_kill_latched or self.state == .powered_off_clean) {
            self.kill_n_high = high;
            return;
        }
        self.kill_n_high = high;
        if (high) {
            self.kill_ever_held = true;
            if (self.state == .boot_blanking) {
                self.state = .running;
            }
        } else if (self.kill_ever_held) {
            if (self.state == .soft_shutdown_pending) {
                self.state = .powered_off_clean;
                self.int_n_pin = true;
            } else {
                self.state = .emergency_kill_latched;
                self.int_n_pin = true;
            }
        }
    }

    /// Advance virtual clock to enforce the 512 ms KILL# boot-blanking timer.
    pub fn tick(self: *Ltc2954, now_ns: u64) void {
        self.last_tick_ns = now_ns;
        if (self.state == .boot_blanking and !self.kill_n_high) {
            if ((now_ns -| self.boot_start_ns) >= self.boot_hold_window_ns) {
                self.boot_hold_expired = true;
                self.state = .emergency_kill_latched;
            }
        }
    }

    /// Full power cycle (clears irreversible emergency KILL# latch).
    pub fn powerCycle(self: *Ltc2954, now_ns: u64) void {
        self.state = .boot_blanking;
        self.boot_start_ns = now_ns;
        self.last_tick_ns = now_ns;
        self.kill_n_high = false;
        self.kill_ever_held = false;
        self.int_n_pin = true;
        self.boot_hold_expired = false;
    }

    pub fn telemetry(self: *const Ltc2954) Telemetry {
        return .{
            .state = self.state,
            .main_pwr_en = self.mainPwrEn(),
            .int_n_pin = self.int_n_pin,
            .kill_n_held = self.kill_n_high,
            .last_press = self.last_press,
            .short_press_count = self.short_press_count,
            .long_press_count = self.long_press_count,
            .glitch_rejected_count = self.glitch_rejected_count,
            .emergency_kill_latched = self.isEmergencyLatched(),
            .boot_hold_expired = self.boot_hold_expired,
        };
    }
};

test "LTC2954 debounces INT#, completes soft-shutdown, and latches emergency KILL#" {
    var pwr = Ltc2954{};
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    pwr.setKillPin(true);
    try std.testing.expectEqual(PowerState.running, pwr.state);

    // 10 ms glitch rejected
    try std.testing.expectEqual(PressKind.none, pwr.injectPress(10));
    try std.testing.expectEqual(@as(u32, 1), pwr.glitch_rejected_count);

    // Short press asserts INT# without entering shutdown
    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(120));
    try std.testing.expect(!pwr.int_n_pin);
    pwr.releaseInt();
    try std.testing.expectEqual(PowerState.running, pwr.state);

    // Long press enters soft_shutdown_pending; dropping KILL# shuts down cleanly
    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(2000));
    try std.testing.expectEqual(PowerState.soft_shutdown_pending, pwr.state);
    pwr.setKillPin(false);
    try std.testing.expectEqual(PowerState.powered_off_clean, pwr.state);
    try std.testing.expect(!pwr.mainPwrEn());

    // Power cycle -> running -> unrequested KILL# LOW latches emergency shutdown
    pwr.powerCycle(1_000_000_000);
    pwr.setKillPin(true);
    pwr.setKillPin(false);
    try std.testing.expectEqual(PowerState.emergency_kill_latched, pwr.state);
    try std.testing.expect(pwr.isEmergencyLatched());
}

test "LTC2954 wake press anchors boot-hold timer to last_tick_ns and saturates counters" {
    var pwr = Ltc2954{};
    pwr.setKillPin(true);
    pwr.tick(1_000_000_000);

    // Clean shutdown at t = 1.0 s.
    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(2000));
    pwr.setKillPin(false);
    try std.testing.expectEqual(PowerState.powered_off_clean, pwr.state);

    // Button wake at t = 1.0 s must anchor boot_start_ns = 1.0 s, NOT 0.
    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(100));
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    pwr.tick(1_200_000_000);
    try std.testing.expectEqual(PowerState.boot_blanking, pwr.state);
    try std.testing.expect(!pwr.boot_hold_expired);

    // Missing KILL# past the full 512 ms boot window (1.512 s) latches emergency shutdown.
    pwr.tick(1_512_000_000);
    try std.testing.expectEqual(PowerState.emergency_kill_latched, pwr.state);
    try std.testing.expect(pwr.boot_hold_expired);

    // Counters saturate without panicking.
    pwr.powerCycle(2_000_000_000);
    pwr.setKillPin(true);
    pwr.glitch_rejected_count = std.math.maxInt(u32);
    pwr.short_press_count = std.math.maxInt(u32);
    pwr.long_press_count = std.math.maxInt(u32);
    try std.testing.expectEqual(PressKind.none, pwr.injectPress(5));
    try std.testing.expectEqual(PressKind.short_press, pwr.injectPress(100));
    try std.testing.expectEqual(PressKind.long_press, pwr.injectPress(2000));
    try std.testing.expectEqual(std.math.maxInt(u32), pwr.glitch_rejected_count);
    try std.testing.expectEqual(std.math.maxInt(u32), pwr.short_press_count);
    try std.testing.expectEqual(std.math.maxInt(u32), pwr.long_press_count);
}
