//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 5 full E2E hardware workflows for the first-party System Settings app:
//! wires `fw_drv_comms` (`Esp32C6`, `HttpClient`, `SdhiBlockDevice`),
//! `fw_os` (`OtaManager`, `FsService`), and `fw_drv_audio` (`self_test.runPost`,
//! `UnitCalibration`) into `SettingsApp` with zero heap allocations.

const std = @import("std");
const app_mod = @import("app.zig");
const connectivity = @import("connectivity.zig");
const system = @import("system.zig");

pub const SettingsApp = app_mod.SettingsApp;

pub const WorkflowError = error{
    WifiNotSelected,
    OtaDownloadBlocked,
    HttpUnexpectedStatus,
    OtaSizeMismatch,
};

pub const OtaBootSummary = struct {
    active_slot_is_b: bool = false,
    trial_in_progress: bool = false,
    rolled_back: bool = false,
    meta_reinitialized: bool = false,
    progress_pct: u8 = 0,
    active_major: u16 = 1,
    active_minor: u16 = 0,
    active_patch: u16 = 0,
    updates_confirmed: u32 = 0,
    rollbacks_performed: u32 = 0,
};

pub const AudioDiagnosticsView = struct {
    post_passed: bool = false,
    hv_remained_off: bool = true,
    failed_mask: u8 = 0,
    dac_chip_id: u8 = 0,
    xu_magic: u8 = 0,
    wet_35_detected: bool = false,
    wet_44_detected: bool = false,
    post_text_buf: [128]u8 = @splat(0),
    post_text_len: u8 = 0,

    cal_valid: bool = false,
    balance_half_db: i8 = 0,
    dc_trim_l_uv: i16 = 0,
    dc_trim_r_uv: i16 = 0,
    impedance_ohm: u16 = 32,
    se_atten_floor_half_db: u8 = 12,
    unit_serial_hash: u32 = 0,

    pub fn postText(self: *const AudioDiagnosticsView) []const u8 {
        return self.post_text_buf[0..self.post_text_len];
    }
};

pub const SdCardHealthView = struct {
    present: bool = false,
    mounted: bool = false,
    hot_eject_latched: bool = false,
    dirty_sectors: usize = 0,
    capacity_mib: u32 = 0,
    max_speed_khz: u32 = 0,
    write_protected: bool = false,
};

/// Comptime-generic bridge wiring `fw_drv_comms`, `fw_drv_audio`, and `fw_os`
/// P4/P5 services into `SettingsApp`.
pub fn SettingsHardwareWorkflow(
    comptime DrvComms: type,
    comptime DrvAudio: type,
    comptime Os: type,
) type {
    return struct {
        fn mapSecurity(sec: DrvComms.SecurityMode) connectivity.WifiSecurity {
            return switch (sec) {
                .open => .open,
                .wpa2_psk => .wpa2,
                .wpa2_wpa3_psk, .wpa3_sae => .wpa3,
            };
        }

        fn mapSecurityReverse(sec: connectivity.WifiSecurity) DrvComms.SecurityMode {
            return switch (sec) {
                .open => .open,
                .wpa2 => .wpa2_psk,
                .wpa3 => .wpa3_sae,
            };
        }

        /// Scan APs via `ESP32-C6` and populate `SettingsApp.wifi`.
        pub fn syncWifiScan(s: *SettingsApp, wifi: *DrvComms.Esp32C6) !usize {
            if (!s.wifi.enabled) {
                s.wifi.setEnabled(true);
            }
            _ = s.wifi.startScan();
            var raw_entries: [DrvComms.esp32_c6.MAX_SCAN_RESULTS]DrvComms.ScanEntry = @splat(.{});
            const found = try wifi.scanNetworks(&raw_entries);
            s.wifi.clearScanResults();
            for (found) |*entry| {
                s.wifi.addScanResult(
                    entry.ssid(),
                    entry.rssi_dbm,
                    entry.channel,
                    mapSecurity(entry.security),
                    false,
                ) catch break;
            }
            s.dirty_refresh = .quality_gc16;
            return s.wifi.ap_count;
        }

        /// Connect `ESP32-C6` to the currently selected AP in `SettingsApp.wifi`,
        /// poll live RSSI, and mirror success or auth failure into UI state.
        pub fn connectSelectedWifi(
            s: *SettingsApp,
            wifi: *DrvComms.Esp32C6,
            passphrase: []const u8,
            ipv4_assigned: []const u8,
        ) !void {
            if (s.wifi.ap_count == 0 or s.wifi.selected_index >= s.wifi.ap_count) {
                return WorkflowError.WifiNotSelected;
            }
            const ap = &s.wifi.aps[s.wifi.selected_index];
            _ = s.wifi.connectSelected();
            wifi.connect(ap.ssid(), passphrase, mapSecurityReverse(ap.security)) catch |err| {
                s.wifi.onAuthFailed();
                s.dirty_refresh = .quality_gc16;
                return err;
            };
            s.wifi.onConnected(ipv4_assigned);
            if (wifi.pollRssi()) |rssi| {
                s.wifi.connected_rssi_dbm = rssi;
            } else |_| {}
            s.dirty_refresh = .quality_gc16;
        }

        /// Synchronize `SdhiBlockDevice` card-detect / mount state into both
        /// `Os.FsService` and `SettingsApp.storage`.
        pub fn syncSdAndFs(
            comptime cache_slots: usize,
            s: *SettingsApp,
            sd: *DrvComms.sdhi.SdhiBlockDevice(cache_slots),
            fs: *Os.FsService,
            bus: ?*Os.ServiceBus,
        ) SdCardHealthView {
            if (sd.initialized) {
                const still_ok = sd.pollCardDetect();
                const hot_ejected = sd.isHotEjectLatched();
                if (!still_ok or hot_ejected) {
                    fs.notifySdRemoved(bus);
                    s.storage.sd_present = false;
                    s.storage.sd_mounted = false;
                    return .{
                        .present = false,
                        .mounted = false,
                        .hot_eject_latched = hot_ejected,
                        .dirty_sectors = sd.dirtyCount(),
                    };
                }
            } else {
                sd.mount() catch {
                    fs.notifySdRemoved(bus);
                    s.storage.sd_present = false;
                    s.storage.sd_mounted = false;
                    return .{
                        .present = false,
                        .mounted = false,
                        .hot_eject_latched = sd.isHotEjectLatched(),
                        .dirty_sectors = sd.dirtyCount(),
                    };
                };
            }

            const cap_mib: u32 = @intCast(@min(sd.csd.capacity_bytes / (1024 * 1024), std.math.maxInt(u32)));
            s.storage.sd_present = true;
            s.storage.sd_mounted = true;
            if (cap_mib > 0) {
                s.storage.sd_total_mib = cap_mib;
            }
            fs.notifySdMounted(s.storage.sd_total_mib, s.storage.sdFreeMib(), bus);

            return .{
                .present = true,
                .mounted = true,
                .hot_eject_latched = false,
                .dirty_sectors = sd.dirtyCount(),
                .capacity_mib = s.storage.sd_total_mib,
                .max_speed_khz = sd.csd.max_tran_speed_khz,
                .write_protected = sd.csd.perm_write_protect or sd.csd.tmp_write_protect,
            };
        }

        /// Flush dirty SDHI cache sectors, detach `FsService`, and mark SD ejected.
        pub fn safeEjectSdCard(
            comptime cache_slots: usize,
            s: *SettingsApp,
            sd: *DrvComms.sdhi.SdhiBlockDevice(cache_slots),
            fs: *Os.FsService,
            bus: ?*Os.ServiceBus,
        ) !usize {
            const flushed = try sd.flushAll();
            fs.notifySdRemoved(bus);
            _ = s.storage.safeEjectSd();
            s.dirty_refresh = .quality_gc16;
            return flushed;
        }

        /// Audit A/B OTA boot state via `Os.OtaManager` and update `AboutInfo`.
        pub fn auditOtaOnBoot(
            s: *SettingsApp,
            ota_mgr: *Os.OtaManager,
            crash: ?*const Os.CrashRecovery,
        ) !OtaBootSummary {
            const audit = try ota_mgr.onBoot(crash);
            s.about.active_slot = if (audit.active_slot == .slot_b) .bank_b else .bank_a;
            const active_ver = ota_mgr.meta.activeVersion();
            return .{
                .active_slot_is_b = audit.active_slot == .slot_b,
                .trial_in_progress = audit.trial_in_progress,
                .rolled_back = audit.rolled_back,
                .meta_reinitialized = audit.meta_reinitialized,
                .progress_pct = ota_mgr.progressPct(),
                .active_major = active_ver.major,
                .active_minor = active_ver.minor,
                .active_patch = active_ver.patch,
                .updates_confirmed = ota_mgr.meta.updates_confirmed,
                .rollbacks_performed = ota_mgr.meta.rollbacks_performed,
            };
        }

        /// Stream an OTA firmware image over `Esp32C6` TLS + `HttpClient` directly
        /// into `Os.OtaManager`, verify SHA-256 + Ed25519 signature, and arm A/B trial boot.
        pub fn fetchAndStageOtaOverHttp(
            s: *SettingsApp,
            wifi: *DrvComms.Esp32C6,
            ota_mgr: *Os.OtaManager,
            host: []const u8,
            port: u16,
            path: []const u8,
            header: Os.OtaImageHeader,
            verify_ca: bool,
        ) !OtaBootSummary {
            const os_power = Os.PowerStatus{
                .battery_pct = s.power.soc_pct,
                .voltage_mv = s.power.pack_mv,
                .current_ma = s.power.current_ma,
                .charging = s.power.charge_state.isCharging(),
                .usb_connected = s.power.pd_watts > 0,
                .pd_desktop_ready = s.power.desktop_amp_capable,
            };

            if (!s.ota.startDownloadAndApply(&s.power, s.wifi.state == .connected)) {
                return WorkflowError.OtaDownloadBlocked;
            }
            errdefer {
                if (s.ota.state == .downloading or s.ota.state == .verifying_signature) {
                    s.ota.onTransferFailed(.download_error);
                }
            }
            try ota_mgr.beginUpdate(header, os_power);
            errdefer ota_mgr.abortUpdate();

            try wifi.openTlsSocket(host, port, verify_ca);
            defer _ = wifi.closeTlsSocket() catch {};

            var http = DrvComms.HttpClient.init(wifi.asHttpTransport());
            const head = try http.sendFollowingRedirects(.{
                .method = .get,
                .host = host,
                .path = path,
            }, 2);
            if (head.status_code != 200 and head.status_code != 206) {
                s.ota.onTransferFailed(.download_error);
                return WorkflowError.HttpUnexpectedStatus;
            }

            var chunk: [256]u8 = undefined;
            var offset: u32 = 0;
            while (true) {
                const n = try http.readBody(&chunk);
                if (n == 0) break;
                const remaining = header.image_size - offset;
                if (n > remaining) {
                    s.ota.onTransferFailed(.download_error);
                    return WorkflowError.OtaSizeMismatch;
                }
                try ota_mgr.writeChunk(offset, chunk[0..n]);
                offset += @intCast(n);
                s.ota.onDownloadProgress(ota_mgr.progressPct());
            }

            if (offset != header.image_size) {
                s.ota.onTransferFailed(.download_error);
                return WorkflowError.OtaSizeMismatch;
            }

            ota_mgr.finalizeAndArmTrialBoot() catch |err| {
                if (s.ota.state == .verifying_signature) {
                    s.ota.onSignatureVerified(false);
                } else {
                    s.ota.onTransferFailed(.signature_invalid);
                }
                return err;
            };
            s.ota.onDownloadProgress(100);
            s.ota.onSignatureVerified(true);
            _ = s.ota.commitAndReboot(&s.power);
            s.dirty_refresh = .quality_gc16;

            const active_ver = ota_mgr.meta.activeVersion();
            return .{
                .active_slot_is_b = ota_mgr.meta.activeSlotEnum() == .slot_b,
                .trial_in_progress = ota_mgr.meta.trial_boot_pending != 0,
                .rolled_back = false,
                .progress_pct = ota_mgr.progressPct(),
                .active_major = active_ver.major,
                .active_minor = active_ver.minor,
                .active_patch = active_ver.patch,
                .updates_confirmed = ota_mgr.meta.updates_confirmed,
                .rollbacks_performed = ota_mgr.meta.rollbacks_performed,
            };
        }

        /// Capture live audio POST + `'ACAL'` `UnitCalibration` snapshot for Settings UI.
        pub fn captureAudioDiagnostics(
            post_in: DrvAudio.self_test.PostInputs,
            cal: DrvAudio.UnitCalibration,
        ) AudioDiagnosticsView {
            const post = DrvAudio.self_test.runPost(post_in);
            const cal_ok = if (cal.validate()) |_| true else |_| false;

            var view = AudioDiagnosticsView{
                .post_passed = post.allPassed(),
                .hv_remained_off = post.hv_remained_off,
                .failed_mask = post.failed.bits(),
                .dac_chip_id = post.dac_chip_id,
                .xu_magic = post.xu_magic,
                .wet_35_detected = post.wet_35_detected,
                .wet_44_detected = post.wet_44_detected,
                .cal_valid = cal_ok,
                .balance_half_db = cal.balance_half_db,
                .dc_trim_l_uv = cal.dc_trim_l_uv,
                .dc_trim_r_uv = cal.dc_trim_r_uv,
                .impedance_ohm = cal.impedance_ohm,
                .se_atten_floor_half_db = cal.se_atten_floor_half_db,
                .unit_serial_hash = cal.unit_serial_hash,
            };
            if (post.formatSummary(&view.post_text_buf)) |text| {
                view.post_text_len = @intCast(text.len);
            } else |_| {}
            return view;
        }

        /// Adjust per-unit L/R balance & headphone impedance and serialize a
        /// CRC-32 `'ACAL'` calibration record ready for NVM persistence.
        pub fn adjustAndEncodeCalibration(
            cal: *DrvAudio.UnitCalibration,
            balance_half_db: i8,
            impedance_ohm: u16,
            encoded_out: *[DrvAudio.calibration.record_bytes]u8,
        ) !void {
            cal.balance_half_db = std.math.clamp(
                balance_half_db,
                -DrvAudio.calibration.max_balance_half_db,
                DrvAudio.calibration.max_balance_half_db,
            );
            cal.impedance_ohm = std.math.clamp(
                impedance_ohm,
                DrvAudio.calibration.min_impedance_ohm,
                DrvAudio.calibration.max_impedance_ohm,
            );
            try cal.validate();
            try cal.encode(encoded_out);
        }
    };
}

test "SettingsHardwareWorkflow: Wi-Fi scan/connect, SDHI+FsService sync, HTTP OTA staging, and audio POST+cal" {
    const FakeDrvComms = struct {
        pub const SecurityMode = enum(u8) { open = 0, wpa2_psk = 3, wpa2_wpa3_psk = 4, wpa3_sae = 6 };
        pub const ScanEntry = struct {
            security: SecurityMode = .wpa2_psk,
            ssid_buf: [32]u8 = @splat(0),
            ssid_len: u8 = 0,
            rssi_dbm: i8 = -55,
            channel: u8 = 36,
            pub fn ssid(self: *const ScanEntry) []const u8 {
                return self.ssid_buf[0..self.ssid_len];
            }
        };
        pub const esp32_c6 = struct {
            pub const MAX_SCAN_RESULTS: usize = 4;
        };
        pub const HttpTransport = struct {
            payload: []const u8,
            pos: usize = 0,
        };
        pub const Esp32C6 = struct {
            connected: bool = false,
            tls_open: bool = false,
            ota_payload: []const u8 = "FIRMWARE_IMAGE_V120",
            pub fn scanNetworks(_: *Esp32C6, out: []ScanEntry) ![]ScanEntry {
                const name = "Studio-5G";
                @memcpy(out[0].ssid_buf[0..name.len], name);
                out[0].ssid_len = name.len;
                out[0].rssi_dbm = -48;
                out[0].security = .wpa3_sae;
                return out[0..1];
            }
            pub fn connect(self: *Esp32C6, _: []const u8, pass: []const u8, _: SecurityMode) !void {
                if (pass.len < 8) return error.InvalidCredentials;
                self.connected = true;
            }
            pub fn pollRssi(_: *Esp32C6) !i8 {
                return -46;
            }
            pub fn openTlsSocket(self: *Esp32C6, _: []const u8, _: u16, _: bool) !void {
                self.tls_open = true;
            }
            pub fn closeTlsSocket(self: *Esp32C6) !void {
                self.tls_open = false;
            }
            pub fn asHttpTransport(self: *Esp32C6) HttpTransport {
                return .{ .payload = self.ota_payload };
            }
        };
        pub const HttpClient = struct {
            tr: HttpTransport,
            pub fn init(tr: HttpTransport) HttpClient {
                return .{ .tr = tr };
            }
            pub const Request = struct { method: enum { get } = .get, host: []const u8, path: []const u8 };
            pub const ResponseHead = struct { status_code: u16 = 200 };
            pub fn sendFollowingRedirects(_: *HttpClient, _: Request, _: u8) !ResponseHead {
                return .{ .status_code = 200 };
            }
            pub fn readBody(self: *HttpClient, out: []u8) !usize {
                if (self.tr.pos >= self.tr.payload.len) return 0;
                const rem = self.tr.payload[self.tr.pos..];
                const n = @min(rem.len, out.len);
                @memcpy(out[0..n], rem[0..n]);
                self.tr.pos += n;
                return n;
            }
        };
        pub const sdhi = struct {
            pub const CsdInfo = struct {
                capacity_bytes: u64 = 64 * 1024 * 1024 * 1024,
                max_tran_speed_khz: u32 = 50_000,
                perm_write_protect: bool = false,
                tmp_write_protect: bool = false,
            };
            pub fn SdhiBlockDevice(comptime _: usize) type {
                return struct {
                    present: bool = true,
                    initialized: bool = false,
                    hot_ejected: bool = false,
                    dirty: usize = 2,
                    csd: CsdInfo = .{},
                    pub fn pollCardDetect(self: *@This()) bool {
                        if (self.initialized and !self.present) {
                            self.hot_ejected = true;
                            self.initialized = false;
                            return false;
                        }
                        return self.initialized and !self.hot_ejected;
                    }
                    pub fn isHotEjectLatched(self: *const @This()) bool {
                        return self.hot_ejected;
                    }
                    pub fn dirtyCount(self: *const @This()) usize {
                        return self.dirty;
                    }
                    pub fn mount(self: *@This()) !void {
                        if (!self.present) return error.NoCard;
                        self.hot_ejected = false;
                        self.initialized = true;
                    }
                    pub fn flushAll(self: *@This()) !usize {
                        const f = self.dirty;
                        self.dirty = 0;
                        return f;
                    }
                };
            }
        };
    };

    const FakeDrvAudio = struct {
        pub const self_test = struct {
            pub const PostChecks = struct {
                raw: u8 = 0,
                pub fn bits(self: PostChecks) u8 {
                    return self.raw;
                }
            };
            pub const PostInputs = struct {};
            pub const PostReport = struct {
                failed: PostChecks = .{ .raw = 0 },
                hv_remained_off: bool = true,
                dac_chip_id: u8 = 0x99,
                xu_magic: u8 = 0x31,
                wet_35_detected: bool = false,
                wet_44_detected: bool = false,
                pub fn allPassed(_: *const PostReport) bool {
                    return true;
                }
                pub fn formatSummary(_: *const PostReport, out: []u8) ![]const u8 {
                    return std.fmt.bufPrint(out, "POST PASS", .{});
                }
            };
            pub fn runPost(_: PostInputs) PostReport {
                return .{};
            }
        };
        pub const calibration = struct {
            pub const record_bytes: usize = 24;
            pub const max_balance_half_db: i8 = 12;
            pub const min_impedance_ohm: u16 = 16;
            pub const max_impedance_ohm: u16 = 600;
        };
        pub const UnitCalibration = struct {
            balance_half_db: i8 = 0,
            dc_trim_l_uv: i16 = 50,
            dc_trim_r_uv: i16 = -40,
            impedance_ohm: u16 = 32,
            se_atten_floor_half_db: u8 = 12,
            unit_serial_hash: u32 = 0xCAFEBABE,
            pub fn validate(_: UnitCalibration) !void {}
            pub fn encode(self: UnitCalibration, out: *[24]u8) !void {
                @memset(out, 0);
                @memcpy(out[0..4], "ACAL");
                out[4] = @bitCast(self.balance_half_db);
            }
        };
    };

    const FakeOs = struct {
        pub const ServiceBus = struct {};
        pub const CrashRecovery = struct {};
        pub const PowerStatus = struct {
            battery_pct: u8 = 80,
            voltage_mv: u16 = 7800,
            current_ma: i16 = 0,
            charging: bool = false,
            usb_connected: bool = false,
            pd_desktop_ready: bool = false,
        };
        pub const OtaSlot = enum(u8) { slot_a = 0, slot_b = 1 };
        pub const SemVer = struct { major: u16 = 1, minor: u16 = 0, patch: u16 = 0 };
        pub const OtaImageHeader = struct { image_size: u32 = 0 };
        pub const OtaBootMeta = struct {
            active: OtaSlot = .slot_a,
            trial_boot_pending: u8 = 0,
            updates_confirmed: u32 = 1,
            rollbacks_performed: u32 = 0,
            ver: SemVer = .{ .major = 1, .minor = 1, .patch = 0 },
            pub fn activeSlotEnum(self: *const OtaBootMeta) OtaSlot {
                return self.active;
            }
            pub fn activeVersion(self: *const OtaBootMeta) SemVer {
                return self.ver;
            }
        };
        pub const BootAuditResult = struct {
            active_slot: OtaSlot = .slot_b,
            trial_in_progress: bool = true,
            rolled_back: bool = false,
            meta_reinitialized: bool = false,
        };
        pub const OtaManager = struct {
            meta: OtaBootMeta = .{ .active = .slot_b },
            expected: u32 = 0,
            written: u32 = 0,
            pub fn onBoot(_: *OtaManager, _: ?*const CrashRecovery) !BootAuditResult {
                return .{};
            }
            pub fn beginUpdate(self: *OtaManager, header: OtaImageHeader, _: PowerStatus) !void {
                self.expected = header.image_size;
                self.written = 0;
            }
            pub fn writeChunk(self: *OtaManager, _: u32, data: []const u8) !void {
                self.written += @intCast(data.len);
            }
            pub fn finalizeAndArmTrialBoot(self: *OtaManager) !void {
                self.meta.trial_boot_pending = 1;
            }
            pub fn abortUpdate(self: *OtaManager) void {
                self.written = 0;
            }
            pub fn progressPct(self: *const OtaManager) u8 {
                if (self.expected == 0) return 0;
                return @intCast(@min(@as(u32, 100), (self.written * 100) / self.expected));
            }
        };
        pub const FsService = struct {
            sd_mounted: bool = false,
            pub fn notifySdMounted(self: *FsService, _: u32, _: u32, _: ?*ServiceBus) void {
                self.sd_mounted = true;
            }
            pub fn notifySdRemoved(self: *FsService, _: ?*ServiceBus) void {
                self.sd_mounted = false;
            }
        };
    };

    const Wf = SettingsHardwareWorkflow(FakeDrvComms, FakeDrvAudio, FakeOs);
    var s = SettingsApp.init();
    var wifi = FakeDrvComms.Esp32C6{};
    var sd = FakeDrvComms.sdhi.SdhiBlockDevice(4){};
    var fs = FakeOs.FsService{};
    var ota_mgr = FakeOs.OtaManager{};

    // Wi-Fi scan + connect (using RFC 5737 TEST-NET-1 IP).
    const count = try Wf.syncWifiScan(&s, &wifi);
    try std.testing.expectEqual(@as(usize, 1), count);
    try Wf.connectSelectedWifi(&s, &wifi, "strongpass123", "192.0.2.42");
    try std.testing.expectEqual(connectivity.WifiState.connected, s.wifi.state);
    try std.testing.expectEqual(@as(i8, -46), s.wifi.connected_rssi_dbm);

    // SDHI mount sync + safe eject.
    const sd_health = Wf.syncSdAndFs(4, &s, &sd, &fs, null);
    try std.testing.expect(sd_health.mounted);
    try std.testing.expect(fs.sd_mounted);
    const flushed = try Wf.safeEjectSdCard(4, &s, &sd, &fs, null);
    try std.testing.expectEqual(@as(usize, 2), flushed);
    try std.testing.expect(!fs.sd_mounted);

    // OTA boot audit + streaming HTTP update.
    const audit = try Wf.auditOtaOnBoot(&s, &ota_mgr, null);
    try std.testing.expect(audit.active_slot_is_b);
    try std.testing.expect(s.ota.checkForUpdate(true));
    s.ota.onCheckComplete(true, "1.2.0", 64);
    const staged = try Wf.fetchAndStageOtaOverHttp(
        &s,
        &wifi,
        &ota_mgr,
        "ota.example.invalid",
        443,
        "/fw/1.2.0.bin",
        .{ .image_size = @intCast(wifi.ota_payload.len) },
        true,
    );
    try std.testing.expect(staged.trial_in_progress);
    try std.testing.expectEqual(@as(u8, 100), staged.progress_pct);
    try std.testing.expect(s.ota.reboot_requested);
    try std.testing.expect(!wifi.tls_open);

    // Audio POST + calibration view & `'ACAL'` encode.
    var cal = FakeDrvAudio.UnitCalibration{};
    const diag = Wf.captureAudioDiagnostics(.{}, cal);
    try std.testing.expect(diag.post_passed);
    try std.testing.expectEqualStrings("POST PASS", diag.postText());

    var acal_raw: [24]u8 = undefined;
    try Wf.adjustAndEncodeCalibration(&cal, 20, 300, &acal_raw);
    try std.testing.expectEqual(@as(i8, 12), cal.balance_half_db);
    try std.testing.expectEqual(@as(u16, 300), cal.impedance_ohm);
    try std.testing.expectEqualStrings("ACAL", acal_raw[0..4]);
}

test "settings workflow OTA transfer faults unwedge controller and reject excess bytes" {
    const FakeFaultOs = struct {
        pub const PowerStatus = struct {
            battery_pct: u8 = 0,
            voltage_mv: u16 = 0,
            current_ma: i16 = 0,
            charging: bool = false,
            usb_connected: bool = false,
            pd_desktop_ready: bool = false,
        };
        pub const SemVer = struct { major: u8 = 1, minor: u8 = 0, patch: u16 = 0 };
        pub const OtaImageHeader = struct {
            version: SemVer = .{ .major = 1, .minor = 2, .patch = 0 },
            security_epoch: u32 = 2,
            image_size: u32 = 0,
            expected_sha256: [32]u8 = @splat(0),
            signature: [64]u8 = @splat(0),
        };
        pub const OtaManager = struct {
            aborted: u32 = 0,
            written: u32 = 0,
            expected: u32 = 1,
            meta: Meta = .{},
            pub const Meta = struct {
                trial_boot_pending: u8 = 0,
                updates_confirmed: u32 = 0,
                rollbacks_performed: u32 = 0,
                pub fn activeSlotEnum(_: *const @This()) enum { slot_a, slot_b } {
                    return .slot_a;
                }
                pub fn activeVersion(_: *const @This()) SemVer {
                    return .{ .major = 1, .minor = 0, .patch = 0 };
                }
            };
            pub fn beginUpdate(self: *@This(), hdr: OtaImageHeader, _: PowerStatus) !void {
                self.written = 0;
                self.expected = @max(hdr.image_size, 1);
            }
            pub fn writeChunk(self: *@This(), _: u32, data: []const u8) !void {
                self.written += @intCast(data.len);
            }
            pub fn progressPct(self: *const @This()) u8 {
                return @intCast(@min((@as(u64, self.written) * 100) / self.expected, 100));
            }
            pub fn finalizeAndArmTrialBoot(_: *@This()) !void {
                return error.SignatureInvalid;
            }
            pub fn abortUpdate(self: *@This()) void {
                self.aborted += 1;
            }
        };
    };

    const FakeFaultComms = struct {
        pub const Esp32C6 = struct {
            status_code: u16 = 503,
            payload: []const u8 = "0123456789ABCDEF",
            read_pos: usize = 0,
            tls_open: bool = false,
            pub fn openTlsSocket(self: *@This(), _: []const u8, _: u16, _: bool) !void {
                self.tls_open = true;
                self.read_pos = 0;
            }
            pub fn closeTlsSocket(self: *@This()) !void {
                self.tls_open = false;
            }
            pub fn asHttpTransport(self: *@This()) *@This() {
                return self;
            }
        };
        pub const HttpClient = struct {
            wifi: *Esp32C6,
            pub fn init(wifi: *Esp32C6) @This() {
                return .{ .wifi = wifi };
            }
            pub fn sendFollowingRedirects(self: *@This(), _: anytype, _: u8) !struct { status_code: u16 } {
                return .{ .status_code = self.wifi.status_code };
            }
            pub fn readBody(self: *@This(), out: []u8) !usize {
                if (self.wifi.read_pos >= self.wifi.payload.len) return 0;
                const rem = self.wifi.payload.len - self.wifi.read_pos;
                const n = @min(rem, out.len);
                @memcpy(out[0..n], self.wifi.payload[self.wifi.read_pos .. self.wifi.read_pos + n]);
                self.wifi.read_pos += n;
                return n;
            }
        };
    };

    const Dummy = struct {
        pub const self_test = struct {
            pub const PostInputs = struct {};
        };
        pub const UnitCalibration = struct {};
    };
    const Wf = SettingsHardwareWorkflow(FakeFaultComms, Dummy, FakeFaultOs);
    var s = app_mod.SettingsApp.init();
    s.wifi.setEnabled(true);
    try s.wifi.addScanResult("Lab", -50, 1, .wpa2, true);
    try std.testing.expect(s.wifi.connectSelected());
    s.wifi.onConnected("192.0.2.50");
    s.power.soc_pct = 85;

    var wifi = FakeFaultComms.Esp32C6{ .status_code = 503 };
    var ota_mgr = FakeFaultOs.OtaManager{};

    // 1. HTTP 503 fails download cleanly (not stuck in .downloading) and aborts ota_mgr.
    try std.testing.expect(s.ota.checkForUpdate(true));
    s.ota.onCheckComplete(true, "1.2.0", 16);
    try std.testing.expectError(
        WorkflowError.HttpUnexpectedStatus,
        Wf.fetchAndStageOtaOverHttp(&s, &wifi, &ota_mgr, "ota.example.invalid", 443, "/fw.bin", .{ .image_size = 16 }, true),
    );
    try std.testing.expectEqual(system.OtaState.failed, s.ota.state);
    try std.testing.expectEqual(system.OtaErrorReason.download_error, s.ota.last_error);
    try std.testing.expectEqual(@as(u32, 1), ota_mgr.aborted);
    try std.testing.expect(!wifi.tls_open);

    // 2. Excess bytes beyond declared header.image_size rejected before writeChunk and retryable.
    wifi.status_code = 200;
    try std.testing.expect(s.ota.checkForUpdate(true));
    s.ota.onCheckComplete(true, "1.2.0", 8);
    try std.testing.expectError(
        WorkflowError.OtaSizeMismatch,
        Wf.fetchAndStageOtaOverHttp(&s, &wifi, &ota_mgr, "ota.example.invalid", 443, "/fw.bin", .{ .image_size = 8 }, true),
    );
    try std.testing.expectEqual(system.OtaState.failed, s.ota.state);
    try std.testing.expectEqual(@as(u32, 0), ota_mgr.written);
    try std.testing.expectEqual(@as(u32, 2), ota_mgr.aborted);

    // 3. Signature failure transitions to .failed with .signature_invalid.
    try std.testing.expect(s.ota.checkForUpdate(true));
    s.ota.onCheckComplete(true, "1.2.0", 16);
    try std.testing.expectError(
        error.SignatureInvalid,
        Wf.fetchAndStageOtaOverHttp(&s, &wifi, &ota_mgr, "ota.example.invalid", 443, "/fw.bin", .{ .image_size = 16 }, true),
    );
    try std.testing.expectEqual(system.OtaState.failed, s.ota.state);
    try std.testing.expectEqual(system.OtaErrorReason.signature_invalid, s.ota.last_error);
    try std.testing.expectEqual(@as(u32, 3), ota_mgr.aborted);
}
