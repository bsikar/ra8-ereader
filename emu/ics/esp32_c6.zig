//! Virtual ESP32-C6 Wi-Fi 6 / BLE co-processor bridge (`WIFI_PWR_EN` P707).
//!
//! Models power/reset gating, SSID scan results, WPA connect/disconnect, RSSI
//! telemetry, RFC 5737 (`192.0.2.x`) IPv4 assignment, TLS session state, and
//! deterministic fault-injection knobs (scan/connect timeout, unexpected drop).
const std = @import("std");

pub const max_scan_entries: usize = 6;

pub const WifiState = enum(u8) {
    off = 0,
    idle = 1,
    scanning = 2,
    connecting = 3,
    connected = 4,
    faulted = 5,

    pub fn label(self: WifiState) []const u8 {
        return switch (self) {
            .off => "off",
            .idle => "idle",
            .scanning => "scanning",
            .connecting => "connecting",
            .connected => "connected",
            .faulted => "faulted",
        };
    }
};

pub const FaultKind = enum(u8) {
    none = 0,
    scan_timeout = 1,
    connect_timeout = 2,
    unexpected_disconnect = 3,
    tls_handshake_failed = 4,

    pub fn code(self: FaultKind) []const u8 {
        return switch (self) {
            .none => "NONE",
            .scan_timeout => "WIFI_SCAN_TIMEOUT",
            .connect_timeout => "WIFI_CONNECT_TIMEOUT",
            .unexpected_disconnect => "WIFI_UNEXPECTED_DISCONNECT",
            .tls_handshake_failed => "WIFI_TLS_HANDSHAKE_FAILED",
        };
    }
};

pub const ScanResult = struct {
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: usize = 0,
    rssi_dbm: i8 = -60,
    channel: u8 = 6,
    wpa3: bool = true,

    pub fn init(name: []const u8, rssi_dbm: i8, channel: u8, wpa3: bool) ScanResult {
        var r = ScanResult{ .rssi_dbm = rssi_dbm, .channel = channel, .wpa3 = wpa3 };
        const n = @min(name.len, r.ssid_buf.len);
        @memcpy(r.ssid_buf[0..n], name[0..n]);
        r.ssid_len = n;
        return r;
    }

    pub fn ssid(self: *const ScanResult) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }
};

pub const Error = error{
    PoweredOff,
    ScanTimeout,
    ConnectTimeout,
    AuthFailed,
    NotConnected,
    TlsHandshakeFailed,
};

pub const Telemetry = struct {
    powered: bool,
    state: WifiState,
    rssi_dbm: i8,
    ipv4: [4]u8,
    tls_active: bool,
    scan_count: u32,
    fault_kind: FaultKind,
    fault_count: u32,
};

pub const Esp32C6 = struct {
    pwr_en: bool = true,
    reset_n: bool = true,
    state: WifiState = .idle,
    rssi_dbm: i8 = -52,
    /// RFC 5737 TEST-NET-1 documentation address (never RFC 1918).
    ipv4: [4]u8 = .{ 0, 0, 0, 0 },
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: usize = 0,
    tls_active: bool = false,
    tls_host_buf: [64]u8 = @splat(0),
    tls_host_len: usize = 0,

    scan_table: [max_scan_entries]ScanResult = defaultScanTable(),
    scan_len: usize = 3,
    scan_count: u32 = 0,

    /// Fault injection knobs for deterministic emulator scenarios.
    inject_timeout: bool = false,
    inject_tls_fail: bool = false,
    last_fault: FaultKind = .none,
    fault_count: u32 = 0,

    fn defaultScanTable() [max_scan_entries]ScanResult {
        var tbl: [max_scan_entries]ScanResult = @splat(.{});
        tbl[0] = ScanResult.init("RA8-Lab-5G", -48, 36, true);
        tbl[1] = ScanResult.init("Library-WiFi", -63, 6, false);
        tbl[2] = ScanResult.init("Offline-AP", -78, 11, false);
        return tbl;
    }

    pub fn setPowerPins(self: *Esp32C6, pwr_en: bool, reset_n: bool) void {
        self.pwr_en = pwr_en;
        self.reset_n = reset_n;
        if (!pwr_en or !reset_n) {
            self.state = .off;
            self.tls_active = false;
            self.ipv4 = .{ 0, 0, 0, 0 };
            self.ssid_len = 0;
        } else if (self.state == .off) {
            self.state = .idle;
        }
    }

    pub fn isPowered(self: *const Esp32C6) bool {
        return self.pwr_en and self.reset_n;
    }

    pub fn setFaultKnobs(self: *Esp32C6, timeout: bool, tls_fail: bool) void {
        self.inject_timeout = timeout;
        self.inject_tls_fail = tls_fail;
    }

    pub fn triggerUnexpectedDisconnect(self: *Esp32C6) void {
        if (self.state == .connected) {
            self.state = .faulted;
            self.tls_active = false;
            self.ipv4 = .{ 0, 0, 0, 0 };
            self.last_fault = .unexpected_disconnect;
            self.fault_count += 1;
        }
    }

    pub fn clearFault(self: *Esp32C6) void {
        self.inject_timeout = false;
        self.inject_tls_fail = false;
        self.last_fault = .none;
        if (self.isPowered() and self.state == .faulted) {
            self.state = .idle;
        }
    }

    pub fn scan(self: *Esp32C6) Error![]const ScanResult {
        if (!self.isPowered()) return Error.PoweredOff;
        self.scan_count += 1;
        if (self.inject_timeout) {
            self.state = .faulted;
            self.last_fault = .scan_timeout;
            self.fault_count += 1;
            return Error.ScanTimeout;
        }
        self.state = if (self.ssid_len > 0) .connected else .idle;
        return self.scan_table[0..self.scan_len];
    }

    pub fn connect(self: *Esp32C6, target_ssid: []const u8, passphrase: []const u8) Error!void {
        if (!self.isPowered()) return Error.PoweredOff;
        if (self.inject_timeout) {
            self.state = .faulted;
            self.last_fault = .connect_timeout;
            self.fault_count += 1;
            return Error.ConnectTimeout;
        }
        if (target_ssid.len == 0 or passphrase.len < 8) return Error.AuthFailed;
        var matched_rssi: i8 = -55;
        for (self.scan_table[0..self.scan_len]) |entry| {
            if (std.mem.eql(u8, entry.ssid(), target_ssid)) {
                matched_rssi = entry.rssi_dbm;
                break;
            }
        }
        const n = @min(target_ssid.len, self.ssid_buf.len);
        @memcpy(self.ssid_buf[0..n], target_ssid[0..n]);
        self.ssid_len = n;
        self.rssi_dbm = matched_rssi;
        self.ipv4 = .{ 192, 0, 2, 42 };
        self.last_fault = .none;
        self.state = .connected;
    }

    pub fn disconnect(self: *Esp32C6) void {
        self.tls_active = false;
        self.ipv4 = .{ 0, 0, 0, 0 };
        self.ssid_len = 0;
        if (self.isPowered()) self.state = .idle;
    }

    pub fn openTlsSession(self: *Esp32C6, host: []const u8) Error!void {
        if (!self.isPowered()) return Error.PoweredOff;
        if (self.state != .connected) return Error.NotConnected;
        if (self.inject_tls_fail or host.len == 0) {
            self.last_fault = .tls_handshake_failed;
            self.fault_count += 1;
            return Error.TlsHandshakeFailed;
        }
        const n = @min(host.len, self.tls_host_buf.len);
        @memcpy(self.tls_host_buf[0..n], host[0..n]);
        self.tls_host_len = n;
        self.tls_active = true;
    }

    pub fn closeTlsSession(self: *Esp32C6) void {
        self.tls_active = false;
        self.tls_host_len = 0;
    }

    pub fn connectedSsid(self: *const Esp32C6) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn telemetry(self: *const Esp32C6) Telemetry {
        return .{
            .powered = self.isPowered(),
            .state = self.state,
            .rssi_dbm = self.rssi_dbm,
            .ipv4 = self.ipv4,
            .tls_active = self.tls_active,
            .scan_count = self.scan_count,
            .fault_kind = self.last_fault,
            .fault_count = self.fault_count,
        };
    }
};

test "ESP32-C6 scans, connects with RFC 5737 IP, opens TLS, and handles timeout/disconnect faults" {
    var wifi = Esp32C6{};
    const aps = try wifi.scan();
    try std.testing.expectEqual(@as(usize, 3), aps.len);
    try std.testing.expectEqualStrings("RA8-Lab-5G", aps[0].ssid());

    try wifi.connect("RA8-Lab-5G", "securepass123");
    try std.testing.expectEqual(WifiState.connected, wifi.state);
    try std.testing.expectEqual(@as(i8, -48), wifi.rssi_dbm);
    try std.testing.expectEqual([4]u8{ 192, 0, 2, 42 }, wifi.ipv4);

    try wifi.openTlsSession("opds.example.org");
    try std.testing.expect(wifi.tls_active);

    wifi.triggerUnexpectedDisconnect();
    try std.testing.expectEqual(WifiState.faulted, wifi.state);
    try std.testing.expectEqual(FaultKind.unexpected_disconnect, wifi.last_fault);
    try std.testing.expect(!wifi.tls_active);

    wifi.clearFault();
    wifi.setFaultKnobs(true, false);
    try std.testing.expectError(Error.ConnectTimeout, wifi.connect("RA8-Lab-5G", "securepass123"));
    wifi.clearFault();
    try wifi.connect("Library-WiFi", "securepass123");
    try std.testing.expectEqual(WifiState.connected, wifi.state);
}
