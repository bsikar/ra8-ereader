//! TI PCA9306DCUR virtual I2C bus isolator & power-sequencing guard.
//!
//! Models the Rev 1.1 I2C isolation switches (`U328` on `IIC1_CAM` gated by
//! `CAM_PWR_EN`, `U301` on `I2C_PWR` gated by `PERIPH_5V_EN`, `U304` on
//! `I2C_SENS` gated by `TP_PWR_EN`, `U404`/`U424` gated by `AUDIO_DIG_EN` /
//! `AUDIO_AUX_EN`). Flags back-power / isolated-access violations whenever
//! firmware addresses a gated IC (such as `IMX708` `0x1A` or `DW9807` `0x0C`)
//! while the isolator enable or downstream rail is off.
const std = @import("std");

pub const Telemetry = struct {
    enabled: bool,
    rail_powered: bool,
    pass_through: bool,
    isolated_access_count: u32,
    last_violating_addr: u7,
    settle_violation_count: u32,
};

pub const Pca9306 = struct {
    name: []const u8 = "U328_CAM",
    enable_pin: bool = false,
    rail_powered: bool = false,
    enabled_since_ns: u64 = 0,
    min_settle_ns: u64 = 50_000_000, // 50 ms Rev 1.1 camera rail/PWUP settle

    isolated_access_count: u32 = 0,
    last_violating_addr: u7 = 0,
    settle_violation_count: u32 = 0,

    pub fn setGate(self: *Pca9306, enable_pin: bool, rail_powered: bool, now_ns: u64) void {
        const was_pass = self.isPassThrough();
        self.enable_pin = enable_pin;
        self.rail_powered = rail_powered;
        if (!was_pass and self.isPassThrough()) {
            self.enabled_since_ns = now_ns;
        }
    }

    pub fn isPassThrough(self: *const Pca9306) bool {
        return self.enable_pin and self.rail_powered;
    }

    pub fn hasViolation(self: *const Pca9306) bool {
        return self.isolated_access_count > 0;
    }

    /// Called by downstream ICs on every I2C address/read/write attempt.
    /// Returns true if the isolator is closed; otherwise latches an isolation
    /// violation with `addr` and returns false.
    pub fn checkAccess(self: *Pca9306, addr: u7) bool {
        if (!self.isPassThrough()) {
            self.isolated_access_count +|= 1;
            self.last_violating_addr = addr;
            return false;
        }
        return true;
    }

    pub fn checkSettledAccess(self: *Pca9306, addr: u7, now_ns: u64) bool {
        if (!self.checkAccess(addr)) return false;
        if ((now_ns -| self.enabled_since_ns) < self.min_settle_ns) {
            self.settle_violation_count +|= 1;
        }
        return true;
    }

    pub fn clearFaults(self: *Pca9306) void {
        self.isolated_access_count = 0;
        self.last_violating_addr = 0;
        self.settle_violation_count = 0;
    }

    pub fn telemetry(self: *const Pca9306) Telemetry {
        return .{
            .enabled = self.enable_pin,
            .rail_powered = self.rail_powered,
            .pass_through = self.isPassThrough(),
            .isolated_access_count = self.isolated_access_count,
            .last_violating_addr = self.last_violating_addr,
            .settle_violation_count = self.settle_violation_count,
        };
    }
};

test "PCA9306 flags isolated I2C access violations and passes once powered" {
    var iso = Pca9306{};
    try std.testing.expect(!iso.isPassThrough());
    try std.testing.expect(!iso.checkAccess(0x1A));
    try std.testing.expectEqual(@as(u32, 1), iso.isolated_access_count);
    try std.testing.expectEqual(@as(u7, 0x1A), iso.last_violating_addr);

    iso.setGate(true, true, 10_000_000);
    try std.testing.expect(iso.isPassThrough());
    try std.testing.expect(iso.checkSettledAccess(0x1A, 70_000_000));
    try std.testing.expectEqual(@as(u32, 0), iso.settle_violation_count);
}

test "PCA9306 flags premature settle violations, clears faults, and saturates counters" {
    var iso = Pca9306{};
    iso.isolated_access_count = std.math.maxInt(u32);
    try std.testing.expect(!iso.checkAccess(0x0C));
    try std.testing.expectEqual(std.math.maxInt(u32), iso.isolated_access_count);

    iso.setGate(true, true, 100_000_000);
    iso.settle_violation_count = std.math.maxInt(u32);
    try std.testing.expect(iso.checkSettledAccess(0x1A, 110_000_000));
    try std.testing.expectEqual(std.math.maxInt(u32), iso.settle_violation_count);

    iso.clearFaults();
    try std.testing.expectEqual(@as(u32, 0), iso.isolated_access_count);
    try std.testing.expectEqual(@as(u32, 0), iso.settle_violation_count);
    try std.testing.expect(!iso.hasViolation());
}
