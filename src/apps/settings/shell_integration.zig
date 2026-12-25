//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 6 shell integration for the first-party System Settings app:
//! wires `fw_os_security.{device_identity,tls_pinning}` status and zero-downtime
//! pin-rotation views plus `fw_os_diagnostics.support_bundle` secret-scrubbed
//! RFC 8259 JSON export into `SettingsApp` with zero heap allocations.

const std = @import("std");
const app_mod = @import("app.zig");

pub const SettingsApp = app_mod.SettingsApp;

pub const ProvisioningStateKind = enum(u8) {
    unprovisioned = 0,
    provisioned = 1,
    production_locked = 2,
};

pub const IdentityStatusView = struct {
    state: ProvisioningStateKind = .unprovisioned,
    provisioned: bool = false,
    production_locked: bool = false,
    has_factory_cert: bool = false,
    hardware_rev: u16 = 0,
    batch_code: u32 = 0,
    attestation_count: u32 = 0,
    serial_buf: [32]u8 = @splat(0),
    serial_len: u8 = 0,
    id_digest_prefix: [8]u8 = @splat(0),

    pub fn serial(self: *const IdentityStatusView) []const u8 {
        return self.serial_buf[0..self.serial_len];
    }
};

pub const PinTableSummary = struct {
    entry_count: usize = 0,
    reject_count: u32 = 0,
    backup_hit_count: u32 = 0,
    report_only_violations: u32 = 0,
    ota_pinned: bool = false,
    opds_pinned: bool = false,
    kosync_pinned: bool = false,

    pub fn allCriticalServicesPinned(self: *const PinTableSummary) bool {
        return self.ota_pinned and self.opds_pinned and self.kosync_pinned;
    }
};

pub const SupportExportResult = struct {
    json_len: usize = 0,
    events_exported: usize = 0,
    redactions_applied: u32 = 0,
};

/// Comptime-generic bridge wiring `fw_os_security` (`DeviceIdentity`,
/// `TlsPinTable`) and `fw_os_diagnostics` (`FlightRecorder`, `support_bundle`)
/// into `SettingsApp`.
pub fn SettingsSecurityDiagnosticsBridge(comptime Security: type, comptime Diagnostics: type) type {
    return struct {
        /// Build a non-sensitive UI view of the per-unit `DeviceIdentity`
        /// (never touches or exports private key material).
        pub fn inspectDeviceIdentity(identity: *const Security.DeviceIdentity) IdentityStatusView {
            const digest = identity.info.deviceIdDigest();
            const ser = identity.info.serialSlice();
            var view = IdentityStatusView{
                .state = switch (identity.state) {
                    .unprovisioned => .unprovisioned,
                    .provisioned => .provisioned,
                    .production_locked => .production_locked,
                },
                .provisioned = identity.isProvisioned(),
                .production_locked = identity.isProductionLocked(),
                .has_factory_cert = identity.info.has_factory_cert,
                .hardware_rev = identity.info.hardware_rev,
                .batch_code = identity.info.batch_code,
                .attestation_count = identity.attestation_count,
                .id_digest_prefix = digest[0..8].*,
            };
            const n = @min(ser.len, view.serial_buf.len);
            @memcpy(view.serial_buf[0..n], ser[0..n]);
            view.serial_len = @intCast(n);
            return view;
        }

        /// Summarize active SPKI pins and reject/backup counters in `TlsPinTable`.
        pub fn inspectTlsPins(table: *const Security.TlsPinTable) PinTableSummary {
            var out = PinTableSummary{
                .entry_count = table.count(),
                .reject_count = table.reject_count,
                .backup_hit_count = table.backup_hit_count,
                .report_only_violations = table.report_only_violations,
            };
            for (table.entries) |e| {
                if (!e.occupied) continue;
                switch (e.service) {
                    .ota => out.ota_pinned = true,
                    .opds => out.opds_pinned = true,
                    .kosync => out.kosync_pinned = true,
                    .custom => {},
                }
            }
            return out;
        }

        /// Perform monotonic zero-downtime SPKI pin rotation for a pinned
        /// service host and return the updated summary for Settings UI.
        pub fn rotateServicePin(
            table: *Security.TlsPinTable,
            service: Security.ServiceKind,
            host: []const u8,
            new_backup_spki_sha256: [32]u8,
            new_not_before_unix_s: u64,
            new_expires_at_unix_s: u64,
            new_pin_epoch: u32,
        ) !PinTableSummary {
            try table.rotatePins(
                service,
                host,
                new_backup_spki_sha256,
                new_not_before_unix_s,
                new_expires_at_unix_s,
                new_pin_epoch,
            );
            return inspectTlsPins(table);
        }

        /// Export a secret-scrubbed RFC 8259 JSON support bundle combining
        /// `SettingsApp.about`, crash summary, and `FlightRecorder` events.
        pub fn exportScrubbedSupportBundle(
            comptime cap: usize,
            s: *const SettingsApp,
            rec: *const Diagnostics.FlightRecorder(cap),
            device_note: []const u8,
            uptime_ms: u64,
            crash: ?Diagnostics.CrashSummary,
            out_json: []u8,
        ) !SupportExportResult {
            const base = Diagnostics.SupportBundleInput{
                .firmware_version = s.about.firmware_ver,
                .uptime_ms = uptime_ms,
                .device_note = device_note,
                .crash = crash,
            };
            const stats = try Diagnostics.support_bundle.exportFromRecorder(cap, rec, base, out_json);
            return .{
                .json_len = stats.json.len,
                .events_exported = stats.events_exported,
                .redactions_applied = stats.redactions_applied,
            };
        }
    };
}

test "SettingsSecurityDiagnosticsBridge: DeviceIdentity, TlsPinTable rotation, and adversarial secret-scrubbed JSON export" {
    const FakeSecurity = struct {
        pub const ProvisioningState = enum(u8) { unprovisioned = 0, provisioned = 1, production_locked = 2 };
        pub const DeviceInfo = struct {
            hardware_rev: u16 = 0x0110,
            batch_code: u32 = 202612,
            has_factory_cert: bool = true,
            serial_str: []const u8 = "RA8ER-000042",
            pub fn serialSlice(self: *const DeviceInfo) []const u8 {
                return self.serial_str;
            }
            pub fn deviceIdDigest(_: *const DeviceInfo) [32]u8 {
                return @splat(0xAB);
            }
        };
        pub const DeviceIdentity = struct {
            state: ProvisioningState = .production_locked,
            info: DeviceInfo = .{},
            attestation_count: u32 = 7,
            pub fn isProvisioned(self: *const DeviceIdentity) bool {
                return self.state != .unprovisioned;
            }
            pub fn isProductionLocked(self: *const DeviceIdentity) bool {
                return self.state == .production_locked;
            }
        };

        pub const ServiceKind = enum(u8) { opds = 0, kosync = 1, ota = 2, custom = 3 };
        pub const PinEntry = struct {
            occupied: bool = false,
            service: ServiceKind = .opds,
            pin_epoch: u32 = 1,
        };
        pub const TlsPinTable = struct {
            entries: [4]PinEntry = .{
                .{ .occupied = true, .service = .ota, .pin_epoch = 1 },
                .{ .occupied = true, .service = .opds, .pin_epoch = 1 },
                .{ .occupied = true, .service = .kosync, .pin_epoch = 1 },
                .{},
            },
            reject_count: u32 = 2,
            backup_hit_count: u32 = 1,
            report_only_violations: u32 = 0,
            pub fn count(self: *const TlsPinTable) usize {
                var n: usize = 0;
                for (self.entries) |e| {
                    if (e.occupied) n += 1;
                }
                return n;
            }
            pub fn rotatePins(
                self: *TlsPinTable,
                service: ServiceKind,
                _: []const u8,
                _: [32]u8,
                _: u64,
                _: u64,
                new_epoch: u32,
            ) !void {
                for (&self.entries) |*e| {
                    if (e.occupied and e.service == service) {
                        if (new_epoch <= e.pin_epoch) return error.EpochRollback;
                        e.pin_epoch = new_epoch;
                        return;
                    }
                }
                return error.PinNotFound;
            }
        };
    };

    const FakeDiagnostics = struct {
        pub const CrashSummary = struct {
            valid: bool = true,
            panic_msg: []const u8 = "",
        };
        pub const SupportBundleInput = struct {
            firmware_version: []const u8 = "1.0.0",
            uptime_ms: u64 = 0,
            device_note: []const u8 = "",
            crash: ?CrashSummary = null,
        };
        pub const BundleExportStats = struct {
            json: []const u8,
            events_exported: usize,
            redactions_applied: u32,
        };
        pub fn FlightRecorder(comptime _: usize) type {
            return struct { events: usize = 3 };
        }
        pub const support_bundle = struct {
            pub fn exportFromRecorder(
                comptime cap: usize,
                rec: *const FlightRecorder(cap),
                base: SupportBundleInput,
                out: []u8,
            ) !BundleExportStats {
                var redactions: u32 = 0;
                if (std.mem.indexOf(u8, base.device_note, "Bearer ") != null) redactions += 1;
                if (std.mem.indexOf(u8, base.device_note, "psk=") != null) redactions += 1;
                if (base.crash) |c| {
                    if (std.mem.indexOf(u8, c.panic_msg, "/Users/") != null) redactions += 1;
                }
                const json = try std.fmt.bufPrint(
                    out,
                    "{{\"fw\":\"{s}\",\"note\":\"[REDACTED]\",\"panic\":\"[REDACTED]\",\"events\":{d}}}",
                    .{ base.firmware_version, rec.events },
                );
                return .{
                    .json = json,
                    .events_exported = rec.events,
                    .redactions_applied = redactions,
                };
            }
        };
    };

    const Bridge = SettingsSecurityDiagnosticsBridge(FakeSecurity, FakeDiagnostics);
    var s = SettingsApp.init();
    const id = FakeSecurity.DeviceIdentity{};
    const id_view = Bridge.inspectDeviceIdentity(&id);
    try std.testing.expect(id_view.production_locked);
    try std.testing.expect(id_view.has_factory_cert);
    try std.testing.expectEqualStrings("RA8ER-000042", id_view.serial());
    try std.testing.expectEqual(@as(u8, 0xAB), id_view.id_digest_prefix[0]);

    var pins = FakeSecurity.TlsPinTable{};
    const p1 = Bridge.inspectTlsPins(&pins);
    try std.testing.expect(p1.allCriticalServicesPinned());
    try std.testing.expectEqual(@as(usize, 3), p1.entry_count);

    // Epoch rollback rejected; forward rotation succeeds.
    try std.testing.expectError(
        error.EpochRollback,
        Bridge.rotateServicePin(&pins, .ota, "ota.example.invalid", @splat(0x22), 100, 900, 1),
    );
    const p2 = try Bridge.rotateServicePin(&pins, .ota, "ota.example.invalid", @splat(0x22), 100, 900, 2);
    try std.testing.expect(p2.ota_pinned);

    // Adversarial secret injection must be scrubbed and yield valid RFC 8259 JSON.
    const rec = FakeDiagnostics.FlightRecorder(16){};
    var json_buf: [512]u8 = undefined;
    const exp = try Bridge.exportScrubbedSupportBundle(
        16,
        &s,
        &rec,
        "Bearer SUPER_SECRET_TOKEN psk=my_wifi_secret",
        42_000,
        .{ .valid = true, .panic_msg = "panic at /Users/alice/private/key.pem" },
        &json_buf,
    );
    const json_slice = json_buf[0..exp.json_len];
    try std.testing.expect(exp.redactions_applied >= 3);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "SUPER_SECRET_TOKEN") == null);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "my_wifi_secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "/Users/alice") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json_slice, .{});
    defer parsed.deinit();
    const fw_val = parsed.value.object.get("fw") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("1.0.0", fw_val.string);
}
