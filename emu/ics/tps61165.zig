//! Dual TI TPS61165DBVR virtual frontlight boost LED driver model
//! (`FL_COOL_PWM` P810 GTIOC10A 7-LED string, `FL_WARM_PWM` P811 GTIOC10B
//! 6-LED string, powered from 2S `VSYS`).
//!
//! Models per-string boost output voltage/current, combined LED power cap
//! enforcement (`<= 650 mW`), zero-flicker PWM frequency window (`5..100 kHz`),
//! and correlated color temperature estimation (2700..6500 K).
const std = @import("std");

pub const cool_vf_mv: u32 = 21_000; // 7 white LEDs in series (~3.0 V each)
pub const warm_vf_mv: u32 = 18_000; // 6 warm LEDs in series (~3.0 V each)
pub const max_string_current_ma: u32 = 22;
pub const default_power_cap_mw: u32 = 650;
pub const min_pwm_freq_hz: u32 = 5_000;
pub const max_pwm_freq_hz: u32 = 100_000;

pub const Telemetry = struct {
    cool_permille: u16,
    warm_permille: u16,
    pwm_freq_hz: u32,
    cool_ma: u16,
    warm_ma: u16,
    total_power_mw: u32,
    cct_kelvin: u16,
    flicker_freq_fault: bool,
    power_cap_fault: bool,
};

pub const Tps61165Dual = struct {
    cool_permille: u16 = 0,
    warm_permille: u16 = 0,
    pwm_freq_hz: u32 = 25_000,
    power_cap_mw: u32 = default_power_cap_mw,
    flicker_freq_fault: bool = false,
    power_cap_fault: bool = false,

    pub fn setPwm(self: *Tps61165Dual, cool_permille: u16, warm_permille: u16, freq_hz: u32) void {
        self.cool_permille = @min(cool_permille, 1000);
        self.warm_permille = @min(warm_permille, 1000);
        self.pwm_freq_hz = freq_hz;
        self.evaluateFaults();
    }

    pub fn enabled(self: *const Tps61165Dual) bool {
        return self.cool_permille > 0 or self.warm_permille > 0;
    }

    pub fn coolCurrentMa(self: *const Tps61165Dual) u16 {
        return @intCast((@as(u32, self.cool_permille) * max_string_current_ma) / 1000);
    }

    pub fn warmCurrentMa(self: *const Tps61165Dual) u16 {
        return @intCast((@as(u32, self.warm_permille) * max_string_current_ma) / 1000);
    }

    pub fn totalPowerMw(self: *const Tps61165Dual) u32 {
        const cool_mw = (cool_vf_mv * @as(u32, self.cool_permille) * max_string_current_ma) / 1_000_000;
        const warm_mw = (warm_vf_mv * @as(u32, self.warm_permille) * max_string_current_ma) / 1_000_000;
        return cool_mw + warm_mw;
    }

    pub fn cctKelvin(self: *const Tps61165Dual) u16 {
        const sum: u32 = @as(u32, self.cool_permille) + @as(u32, self.warm_permille);
        if (sum == 0) return 0;
        return @intCast(2700 + (@as(u32, self.cool_permille) * 3800) / sum);
    }

    pub fn clearFaults(self: *Tps61165Dual) void {
        self.flicker_freq_fault = false;
        self.power_cap_fault = false;
    }

    fn evaluateFaults(self: *Tps61165Dual) void {
        if (self.enabled() and (self.pwm_freq_hz < min_pwm_freq_hz or self.pwm_freq_hz > max_pwm_freq_hz)) {
            self.flicker_freq_fault = true;
        }
        if (self.totalPowerMw() > self.power_cap_mw) {
            self.power_cap_fault = true;
        }
    }

    pub fn telemetry(self: *const Tps61165Dual) Telemetry {
        return .{
            .cool_permille = self.cool_permille,
            .warm_permille = self.warm_permille,
            .pwm_freq_hz = self.pwm_freq_hz,
            .cool_ma = self.coolCurrentMa(),
            .warm_ma = self.warmCurrentMa(),
            .total_power_mw = self.totalPowerMw(),
            .cct_kelvin = self.cctKelvin(),
            .flicker_freq_fault = self.flicker_freq_fault,
            .power_cap_fault = self.power_cap_fault,
        };
    }
};

test "TPS61165Dual computes string power/CCT and flags flicker frequency and power-cap violations" {
    var fl = Tps61165Dual{};
    fl.setPwm(500, 500, 25_000);
    try std.testing.expect(!fl.flicker_freq_fault);
    try std.testing.expect(!fl.power_cap_fault);
    try std.testing.expectEqual(@as(u16, 4600), fl.cctKelvin());

    // Driving both strings at 100% exceeds 650 mW combined power cap (462 + 396 = 858 mW)
    fl.setPwm(1000, 1000, 25_000);
    try std.testing.expect(fl.power_cap_fault);
    try std.testing.expect(fl.totalPowerMw() > default_power_cap_mw);

    // Sub-5kHz PWM triggers audible/visible flicker fault
    fl.clearFaults();
    fl.setPwm(300, 300, 1_000);
    try std.testing.expect(fl.flicker_freq_fault);
}
