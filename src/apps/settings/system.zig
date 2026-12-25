//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! System About/Versions, fw_ota update state machine (with battery guard),
//! and multi-step Factory Reset confirmation state machine.

const std = @import("std");
const device = @import("device.zig");

pub const max_ver_len: usize = 32;

pub const AboutInfo = struct {
    firmware_ver: []const u8 = "1.0.0",
    board_name: []const u8 = "RA8P1 ereader",
    active_slot: enum(u8) { bank_a, bank_b } = .bank_a,
    c6_fw_ver: []const u8 = "1.2.0",
    bt_fw_ver: []const u8 = "2.4.1",
    xu316_fw_ver: []const u8 = "1.0.3",
    sdram_mib: u16 = 64,
    nor_mib: u16 = 64,
    uptime_s: u64 = 0,
};

pub const OtaState = enum(u8) {
    idle,
    checking,
    up_to_date,
    update_available,
    downloading,
    verifying_signature,
    ready_to_reboot,
    rebooting,
    failed,
};

pub const OtaErrorReason = enum(u8) {
    none,
    no_network,
    low_battery_guard,
    download_error,
    signature_invalid,
    flash_write_error,
};

pub const OtaController = struct {
    state: OtaState = .idle,
    last_error: OtaErrorReason = .none,
    available_ver_buf: [max_ver_len]u8 = @splat(0),
    available_ver_len: u8 = 0,
    image_size_kb: u32 = 0,
    download_pct: u8 = 0,
    reboot_requested: bool = false,

    pub fn init() OtaController {
        return .{};
    }

    pub fn checkForUpdate(self: *OtaController, wifi_connected: bool) bool {
        if (self.state == .downloading or self.state == .verifying_signature or self.state == .rebooting) {
            return false;
        }
        if (!wifi_connected) {
            self.state = .failed;
            self.last_error = .no_network;
            return false;
        }
        self.last_error = .none;
        self.state = .checking;
        self.download_pct = 0;
        return true;
    }

    pub fn onCheckComplete(self: *OtaController, update_found: bool, new_ver: []const u8, size_kb: u32) void {
        if (self.state != .checking) return;
        if (!update_found) {
            self.state = .up_to_date;
            self.available_ver_len = 0;
            self.image_size_kb = 0;
            return;
        }
        const n = @min(new_ver.len, max_ver_len);
        @memcpy(self.available_ver_buf[0..n], new_ver[0..n]);
        self.available_ver_len = @intCast(n);
        self.image_size_kb = size_kb;
        self.state = .update_available;
    }

    pub fn startDownloadAndApply(self: *OtaController, power: *const device.PowerStatus, wifi_connected: bool) bool {
        if (self.state != .update_available) return false;
        if (!wifi_connected) {
            self.state = .failed;
            self.last_error = .no_network;
            return false;
        }
        if (!power.allowsOtaUpdate()) {
            self.state = .failed;
            self.last_error = .low_battery_guard;
            return false;
        }
        self.last_error = .none;
        self.download_pct = 0;
        self.state = .downloading;
        return true;
    }

    pub fn onDownloadProgress(self: *OtaController, pct: u8) void {
        if (self.state != .downloading) return;
        self.download_pct = @min(pct, 100);
        if (self.download_pct == 100) {
            self.state = .verifying_signature;
        }
    }

    pub fn onSignatureVerified(self: *OtaController, valid: bool) void {
        if (self.state != .verifying_signature) return;
        if (!valid) {
            self.state = .failed;
            self.last_error = .signature_invalid;
            return;
        }
        self.state = .ready_to_reboot;
    }

    pub fn onTransferFailed(self: *OtaController, reason: OtaErrorReason) void {
        if (self.state != .downloading and self.state != .verifying_signature) return;
        self.state = .failed;
        self.last_error = reason;
    }

    pub fn commitAndReboot(self: *OtaController, power: *const device.PowerStatus) bool {
        if (self.state != .ready_to_reboot) return false;
        if (!power.allowsOtaUpdate()) {
            self.state = .failed;
            self.last_error = .low_battery_guard;
            return false;
        }
        self.state = .rebooting;
        self.reboot_requested = true;
        return true;
    }

    pub fn availableVersion(self: *const OtaController) []const u8 {
        return self.available_ver_buf[0..self.available_ver_len];
    }
};

pub const FactoryResetStage = enum(u8) {
    idle,
    warning_prompt,
    final_confirmation,
    erasing,
    reboot_pending,
};

pub const FactoryResetController = struct {
    stage: FactoryResetStage = .idle,
    keep_sd_media: bool = true,
    wipe_executed: bool = false,

    pub fn init() FactoryResetController {
        return .{};
    }

    pub fn begin(self: *FactoryResetController) void {
        if (self.stage == .idle) {
            self.stage = .warning_prompt;
        }
    }

    pub fn toggleKeepSdMedia(self: *FactoryResetController) void {
        if (self.stage == .warning_prompt or self.stage == .idle) {
            self.keep_sd_media = !self.keep_sd_media;
        }
    }

    pub fn advanceToFinalConfirm(self: *FactoryResetController) bool {
        if (self.stage != .warning_prompt) return false;
        self.stage = .final_confirmation;
        return true;
    }

    pub fn confirmErase(self: *FactoryResetController) bool {
        if (self.stage != .final_confirmation) return false;
        self.stage = .erasing;
        self.wipe_executed = true;
        self.stage = .reboot_pending;
        return true;
    }

    pub fn cancel(self: *FactoryResetController) void {
        if (self.stage == .warning_prompt or self.stage == .final_confirmation) {
            self.stage = .idle;
        }
    }
};

test "ota update flow enforces network, battery guard, and signature verification" {
    var ota = OtaController.init();
    var low_pwr = device.PowerStatus{ .soc_pct = 10, .charge_state = .discharging };
    var ok_pwr = device.PowerStatus{ .soc_pct = 75, .charge_state = .discharging };

    try std.testing.expect(!ota.checkForUpdate(false));
    try std.testing.expectEqual(OtaErrorReason.no_network, ota.last_error);

    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.1.0", 2048);
    try std.testing.expectEqual(OtaState.update_available, ota.state);
    try std.testing.expectEqualStrings("1.1.0", ota.availableVersion());

    // Refuses download on low battery when not charging.
    try std.testing.expect(!ota.startDownloadAndApply(&low_pwr, true));
    try std.testing.expectEqual(OtaErrorReason.low_battery_guard, ota.last_error);

    // Re-check and complete full verified apply.
    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.1.0", 2048);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(50);
    try std.testing.expectEqual(OtaState.downloading, ota.state);
    ota.onDownloadProgress(100);
    try std.testing.expectEqual(OtaState.verifying_signature, ota.state);
    ota.onSignatureVerified(false);
    try std.testing.expectEqual(OtaErrorReason.signature_invalid, ota.last_error);

    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.1.0", 2048);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(100);
    ota.onSignatureVerified(true);
    try std.testing.expect(ota.commitAndReboot(&ok_pwr));
    try std.testing.expect(ota.reboot_requested);
}

test "factory reset requires multi-step confirmation and allows cancel before erase" {
    var reset = FactoryResetController.init();
    try std.testing.expect(!reset.confirmErase());
    reset.begin();
    try std.testing.expectEqual(FactoryResetStage.warning_prompt, reset.stage);
    reset.toggleKeepSdMedia();
    try std.testing.expect(!reset.keep_sd_media);
    try std.testing.expect(reset.advanceToFinalConfirm());
    reset.cancel();
    try std.testing.expectEqual(FactoryResetStage.idle, reset.stage);
    try std.testing.expect(!reset.wipe_executed);

    reset.begin();
    try std.testing.expect(reset.advanceToFinalConfirm());
    try std.testing.expect(reset.confirmErase());
    try std.testing.expect(reset.wipe_executed);
    try std.testing.expectEqual(FactoryResetStage.reboot_pending, reset.stage);
}

test "system ota and factory reset fault injection: out-of-order transitions and in-flight check guard" {
    var ota = OtaController.init();
    const ok_pwr = device.PowerStatus{ .soc_pct = 80, .charge_state = .discharging };
    const low_pwr = device.PowerStatus{ .soc_pct = 5, .charge_state = .discharging };

    // Out-of-order callbacks while idle do not corrupt state.
    ota.onCheckComplete(true, "9.9.9", 100);
    try std.testing.expectEqual(OtaState.idle, ota.state);
    try std.testing.expect(!ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(100);
    ota.onSignatureVerified(true);
    try std.testing.expect(!ota.commitAndReboot(&ok_pwr));

    // Oversized version string truncates cleanly; checkForUpdate is blocked mid-download/verify/reboot.
    try std.testing.expect(ota.checkForUpdate(true));
    const long_ver = ("2.").* ++ @as([40]u8, @splat('0'));
    ota.onCheckComplete(true, &long_ver, 4096);
    try std.testing.expectEqual(@as(usize, max_ver_len), ota.availableVersion().len);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    try std.testing.expect(!ota.checkForUpdate(true));
    ota.onDownloadProgress(250);
    try std.testing.expectEqual(@as(u8, 100), ota.download_pct);
    try std.testing.expectEqual(OtaState.verifying_signature, ota.state);
    try std.testing.expect(!ota.checkForUpdate(true));
    ota.onSignatureVerified(true);

    // Low battery right before commit blocks reboot safely.
    try std.testing.expect(!ota.commitAndReboot(&low_pwr));
    try std.testing.expectEqual(OtaErrorReason.low_battery_guard, ota.last_error);
    try std.testing.expect(!ota.reboot_requested);

    // Factory reset rejects skipped stages and freezes keep_sd_media/cancel after erase.
    var fr = FactoryResetController.init();
    try std.testing.expect(!fr.advanceToFinalConfirm());
    try std.testing.expect(!fr.confirmErase());
    fr.begin();
    try std.testing.expect(!fr.confirmErase());
    try std.testing.expect(fr.advanceToFinalConfirm());
    const keep_before = fr.keep_sd_media;
    fr.toggleKeepSdMedia();
    try std.testing.expectEqual(keep_before, fr.keep_sd_media);
    try std.testing.expect(fr.confirmErase());
    fr.cancel();
    try std.testing.expectEqual(FactoryResetStage.reboot_pending, fr.stage);
}

test "ota onTransferFailed unwedges active downloads and allows clean retry" {
    var ota = OtaController.init();
    const ok_pwr = device.PowerStatus{ .soc_pct = 85, .charge_state = .discharging };

    // Ignored when idle.
    ota.onTransferFailed(.download_error);
    try std.testing.expectEqual(OtaState.idle, ota.state);

    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.3.0", 1024);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(35);
    ota.onTransferFailed(.download_error);
    try std.testing.expectEqual(OtaState.failed, ota.state);
    try std.testing.expectEqual(OtaErrorReason.download_error, ota.last_error);

    // Retry must succeed after transfer failure (not wedged in .downloading).
    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.3.0", 1024);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(100);
    ota.onTransferFailed(.flash_write_error);
    try std.testing.expectEqual(OtaState.failed, ota.state);
    try std.testing.expectEqual(OtaErrorReason.flash_write_error, ota.last_error);
}
