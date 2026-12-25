//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Wi-Fi (ESP32-C6 via fw_c6link) and Bluetooth (FSC-BT1058) settings state
//! machines for the first-party System Settings app.

const std = @import("std");

pub const max_wifi_aps: usize = 16;
pub const max_bt_devices: usize = 16;
pub const max_ssid_len: usize = 32;
pub const max_name_len: usize = 40;
pub const max_ip_len: usize = 20;

pub const WifiSecurity = enum(u8) {
    open,
    wpa2,
    wpa3,

    pub fn label(self: WifiSecurity) []const u8 {
        return switch (self) {
            .open => "Open",
            .wpa2 => "WPA2",
            .wpa3 => "WPA3",
        };
    }
};

pub const WifiState = enum(u8) {
    off,
    disconnected,
    scanning,
    connecting,
    connected,
    auth_failed,
};

pub const WifiAp = struct {
    ssid_buf: [max_ssid_len]u8 = @splat(0),
    ssid_len: u8 = 0,
    rssi_dbm: i8 = -70,
    channel: u8 = 1,
    security: WifiSecurity = .wpa2,
    saved: bool = false,

    pub fn ssid(self: *const WifiAp) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn signalBars(self: *const WifiAp) u8 {
        if (self.rssi_dbm >= -55) return 4;
        if (self.rssi_dbm >= -67) return 3;
        if (self.rssi_dbm >= -78) return 2;
        if (self.rssi_dbm >= -88) return 1;
        return 0;
    }
};

pub const WifiSettings = struct {
    enabled: bool = false,
    state: WifiState = .off,
    aps: [max_wifi_aps]WifiAp = @splat(.{}),
    ap_count: usize = 0,
    selected_index: usize = 0,
    connected_ssid_buf: [max_ssid_len]u8 = @splat(0),
    connected_ssid_len: u8 = 0,
    ipv4_buf: [max_ip_len]u8 = @splat(0),
    ipv4_len: u8 = 0,
    connected_rssi_dbm: i8 = 0,

    pub fn init() WifiSettings {
        return .{};
    }

    pub fn setEnabled(self: *WifiSettings, on: bool) void {
        self.enabled = on;
        if (!on) {
            self.state = .off;
            self.connected_ssid_len = 0;
            self.ipv4_len = 0;
            self.connected_rssi_dbm = 0;
        } else if (self.state == .off) {
            self.state = .disconnected;
        }
    }

    pub fn startScan(self: *WifiSettings) bool {
        if (!self.enabled) return false;
        self.state = .scanning;
        return true;
    }

    pub fn clearScanResults(self: *WifiSettings) void {
        self.ap_count = 0;
        self.selected_index = 0;
    }

    pub fn addScanResult(
        self: *WifiSettings,
        ssid_str: []const u8,
        rssi_dbm: i8,
        channel: u8,
        security: WifiSecurity,
        saved: bool,
    ) error{ScanListFull}!void {
        if (self.ap_count >= max_wifi_aps) return error.ScanListFull;
        var ap: WifiAp = .{
            .rssi_dbm = rssi_dbm,
            .channel = channel,
            .security = security,
            .saved = saved,
        };
        ap.ssid_len = copyBounded(max_ssid_len, &ap.ssid_buf, ssid_str);
        self.aps[self.ap_count] = ap;
        self.ap_count += 1;
        if (self.state == .scanning) {
            self.state = if (self.connected_ssid_len > 0 and self.ipv4_len > 0) .connected else .disconnected;
        }
    }

    pub fn connectSelected(self: *WifiSettings) bool {
        if (!self.enabled or self.ap_count == 0 or self.selected_index >= self.ap_count) return false;
        self.state = .connecting;
        const ap = &self.aps[self.selected_index];
        self.connected_ssid_len = copyBounded(max_ssid_len, &self.connected_ssid_buf, ap.ssid());
        self.connected_rssi_dbm = ap.rssi_dbm;
        return true;
    }

    pub fn onConnected(self: *WifiSettings, ip_str: []const u8) void {
        if (!self.enabled or self.state != .connecting) return;
        self.state = .connected;
        self.ipv4_len = copyBounded(max_ip_len, &self.ipv4_buf, ip_str);
        if (self.selected_index < self.ap_count) {
            self.aps[self.selected_index].saved = true;
        }
    }

    pub fn onAuthFailed(self: *WifiSettings) void {
        if (!self.enabled) return;
        self.state = .auth_failed;
        self.connected_ssid_len = 0;
        self.ipv4_len = 0;
        self.connected_rssi_dbm = 0;
    }

    pub fn disconnect(self: *WifiSettings) void {
        if (!self.enabled) return;
        self.state = .disconnected;
        self.connected_ssid_len = 0;
        self.ipv4_len = 0;
        self.connected_rssi_dbm = 0;
    }

    pub fn forgetSelected(self: *WifiSettings) void {
        if (self.selected_index >= self.ap_count) return;
        const target = &self.aps[self.selected_index];
        target.saved = false;
        if (std.mem.eql(u8, target.ssid(), self.connectedSsid())) {
            self.disconnect();
        }
    }

    pub fn connectedSsid(self: *const WifiSettings) []const u8 {
        return self.connected_ssid_buf[0..self.connected_ssid_len];
    }

    pub fn ipv4(self: *const WifiSettings) []const u8 {
        return self.ipv4_buf[0..self.ipv4_len];
    }
};

pub const BtCodec = enum(u8) {
    sbc,
    aac,
    aptx,
    aptx_hd,
    ldac,

    pub fn label(self: BtCodec) []const u8 {
        return switch (self) {
            .sbc => "SBC",
            .aac => "AAC",
            .aptx => "aptX",
            .aptx_hd => "aptX HD",
            .ldac => "LDAC",
        };
    }
};

pub const BtPairState = enum(u8) {
    discovered,
    pairing,
    paired,
    connected,
};

pub const BtDevice = struct {
    id: u32 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    preferred_codec: BtCodec = .ldac,
    state: BtPairState = .discovered,
    battery_pct: ?u8 = null,

    pub fn name(self: *const BtDevice) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const BluetoothSettings = struct {
    enabled: bool = false,
    discovering: bool = false,
    devices: [max_bt_devices]BtDevice = @splat(.{}),
    device_count: usize = 0,
    selected_index: usize = 0,
    active_codec: BtCodec = .ldac,

    pub fn init() BluetoothSettings {
        return .{};
    }

    pub fn setEnabled(self: *BluetoothSettings, on: bool) void {
        self.enabled = on;
        if (!on) {
            self.discovering = false;
            for (self.devices[0..self.device_count]) |*dev| {
                if (dev.state == .connected) {
                    dev.state = .paired;
                } else if (dev.state == .pairing) {
                    dev.state = .discovered;
                }
            }
        }
    }

    pub fn setDiscovering(self: *BluetoothSettings, active: bool) bool {
        if (!self.enabled) return false;
        self.discovering = active;
        return true;
    }

    pub fn addDevice(
        self: *BluetoothSettings,
        id: u32,
        name_str: []const u8,
        codec: BtCodec,
        state: BtPairState,
    ) error{ DeviceListFull, DuplicateId }!void {
        for (self.devices[0..self.device_count]) |*d| {
            if (d.id == id) return error.DuplicateId;
        }
        if (self.device_count >= max_bt_devices) return error.DeviceListFull;
        if (state == .connected) {
            for (self.devices[0..self.device_count]) |*existing| {
                if (existing.state == .connected) existing.state = .paired;
            }
            self.active_codec = codec;
        }
        var dev: BtDevice = .{
            .id = id,
            .preferred_codec = codec,
            .state = state,
        };
        dev.name_len = copyBounded(max_name_len, &dev.name_buf, name_str);
        self.devices[self.device_count] = dev;
        self.device_count += 1;
    }

    pub fn beginPairSelected(self: *BluetoothSettings) bool {
        if (!self.enabled or self.selected_index >= self.device_count) return false;
        self.devices[self.selected_index].state = .pairing;
        return true;
    }

    pub fn completePairAndConnect(self: *BluetoothSettings, device_id: u32, negotiated_codec: BtCodec, battery_pct: ?u8) bool {
        if (!self.enabled) return false;
        var target_idx: ?usize = null;
        for (self.devices[0..self.device_count], 0..) |*dev, idx| {
            if (dev.id == device_id) {
                target_idx = idx;
                break;
            }
        }
        const idx = target_idx orelse return false;
        for (self.devices[0..self.device_count], 0..) |*dev, i| {
            if (i == idx) {
                dev.state = .connected;
                dev.preferred_codec = negotiated_codec;
                dev.battery_pct = if (battery_pct) |pct| @min(pct, 100) else null;
                self.active_codec = negotiated_codec;
            } else if (dev.state == .connected) {
                dev.state = .paired;
            }
        }
        return true;
    }

    pub fn onDisconnected(self: *BluetoothSettings, device_id: u32) bool {
        for (self.devices[0..self.device_count]) |*dev| {
            if (dev.id == device_id) {
                if (dev.state == .connected) {
                    dev.state = .paired;
                    return true;
                }
                if (dev.state == .pairing) {
                    dev.state = .discovered;
                    return true;
                }
                return false;
            }
        }
        return false;
    }

    pub fn unpairSelected(self: *BluetoothSettings) bool {
        if (self.selected_index >= self.device_count) return false;
        var i = self.selected_index;
        while (i + 1 < self.device_count) : (i += 1) {
            self.devices[i] = self.devices[i + 1];
        }
        self.device_count -= 1;
        if (self.device_count == 0) {
            self.selected_index = 0;
        } else if (self.selected_index >= self.device_count) {
            self.selected_index = self.device_count - 1;
        }
        return true;
    }

    pub fn connectedDevice(self: *const BluetoothSettings) ?*const BtDevice {
        for (self.devices[0..self.device_count]) |*dev| {
            if (dev.state == .connected) return dev;
        }
        return null;
    }
};

fn copyBounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n: usize = @min(src.len, N);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

test "wifi esp32-c6 scan, connect, forget, and radio off cleanup" {
    var wifi = WifiSettings.init();
    try std.testing.expect(!wifi.startScan());

    wifi.setEnabled(true);
    try std.testing.expect(wifi.startScan());
    try wifi.addScanResult("LibraryGuest", -52, 6, .wpa3, false);
    try std.testing.expectEqual(@as(u8, 4), wifi.aps[0].signalBars());

    try std.testing.expect(wifi.connectSelected());
    try std.testing.expectEqual(WifiState.connecting, wifi.state);
    wifi.onConnected("192.0.2.44");
    try std.testing.expectEqual(WifiState.connected, wifi.state);
    try std.testing.expectEqualStrings("LibraryGuest", wifi.connectedSsid());
    try std.testing.expectEqualStrings("192.0.2.44", wifi.ipv4());
    try std.testing.expect(wifi.aps[0].saved);

    wifi.forgetSelected();
    try std.testing.expectEqual(WifiState.disconnected, wifi.state);
    try std.testing.expect(!wifi.aps[0].saved);

    wifi.setEnabled(false);
    try std.testing.expectEqual(WifiState.off, wifi.state);
}

test "bluetooth fsc-bt1058 pairing, single active connection, codec tracking, and unpair" {
    var bt = BluetoothSettings.init();
    bt.setEnabled(true);
    try std.testing.expect(bt.setDiscovering(true));
    try bt.addDevice(1, "Focal Bathys", .aptx_hd, .discovered);
    try bt.addDevice(2, "Sony WH-1000XM5", .ldac, .paired);

    try std.testing.expect(bt.beginPairSelected());
    try std.testing.expectEqual(BtPairState.pairing, bt.devices[0].state);
    try std.testing.expect(bt.completePairAndConnect(1, .aptx_hd, 85));
    const connected_focal = bt.connectedDevice() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Focal Bathys", connected_focal.name());

    // Connecting second device demotes first cleanly to .paired.
    try std.testing.expect(bt.completePairAndConnect(2, .ldac, 90));
    try std.testing.expectEqual(BtPairState.paired, bt.devices[0].state);
    try std.testing.expectEqual(BtPairState.connected, bt.devices[1].state);
    try std.testing.expectEqual(BtCodec.ldac, bt.active_codec);

    bt.selected_index = 1;
    try std.testing.expect(bt.unpairSelected());
    try std.testing.expectEqual(@as(usize, 1), bt.device_count);
    try std.testing.expect(bt.connectedDevice() == null);
}

test "connectivity fault injection: scan/device limits, stray wifi callbacks, unknown BT ID, and pairing abort" {
    // Wi-Fi: stray onConnected ignored when not connecting, ScanListFull enforced, oversized SSID truncated.
    var wifi = WifiSettings.init();
    wifi.setEnabled(true);
    const long_ssid: [60]u8 = @splat('S');
    try wifi.addScanResult(&long_ssid, -95, 11, .open, false);
    try std.testing.expectEqual(@as(usize, max_ssid_len), wifi.aps[0].ssid().len);
    try std.testing.expectEqual(@as(u8, 0), wifi.aps[0].signalBars());
    wifi.onConnected("198.51.100.10");
    try std.testing.expectEqual(WifiState.disconnected, wifi.state);
    try std.testing.expect(!wifi.aps[0].saved);
    try std.testing.expect(wifi.connectSelected());
    wifi.onAuthFailed();
    try std.testing.expectEqual(WifiState.auth_failed, wifi.state);
    try std.testing.expectEqual(@as(usize, 0), wifi.connectedSsid().len);
    for (1..max_wifi_aps) |_| {
        try wifi.addScanResult("AP", -60, 1, .wpa2, false);
    }
    try std.testing.expectError(error.ScanListFull, wifi.addScanResult("Over", -60, 1, .wpa2, false));

    // Bluetooth: unknown completePairAndConnect preserves active headset; radio off reverts .pairing -> .discovered.
    var bt = BluetoothSettings.init();
    try std.testing.expect(!bt.setDiscovering(true));
    bt.setEnabled(true);
    try bt.addDevice(10, "Primary", .ldac, .paired);
    try bt.addDevice(20, "Candidate", .aac, .discovered);
    try std.testing.expectError(error.DuplicateId, bt.addDevice(10, "Dup", .sbc, .discovered));
    try std.testing.expect(bt.completePairAndConnect(10, .ldac, 80));
    try std.testing.expect(!bt.completePairAndConnect(999, .sbc, null));
    try std.testing.expectEqual(BtPairState.connected, bt.devices[0].state);

    bt.selected_index = 1;
    try std.testing.expect(bt.beginPairSelected());
    try std.testing.expectEqual(BtPairState.pairing, bt.devices[1].state);
    bt.setEnabled(false);
    try std.testing.expectEqual(BtPairState.paired, bt.devices[0].state);
    try std.testing.expectEqual(BtPairState.discovered, bt.devices[1].state);

    bt.setEnabled(true);
    for (2..max_bt_devices) |i| {
        try bt.addDevice(@intCast(100 + i), "Dev", .sbc, .discovered);
    }
    try std.testing.expectError(error.DeviceListFull, bt.addDevice(9999, "Over", .sbc, .discovered));
}

test "connectivity disconnect storms preserve wifi ipv4/rssi and single-connected BT invariants" {
    var wifi = WifiSettings.init();
    wifi.setEnabled(true);
    try wifi.addScanResult("CafeNet", -58, 6, .wpa2, false);

    // Scan initiated mid-connecting (no IPv4 yet) must NOT falsely report .connected.
    try std.testing.expect(wifi.connectSelected());
    try std.testing.expectEqual(WifiState.connecting, wifi.state);
    try std.testing.expect(wifi.startScan());
    try wifi.addScanResult("CafeNet", -57, 6, .wpa2, false);
    try std.testing.expectEqual(WifiState.disconnected, wifi.state);

    // 30-cycle Wi-Fi auth-fail / connect / disconnect storm never leaks stale RSSI or IP.
    var cycle: usize = 0;
    while (cycle < 30) : (cycle += 1) {
        try std.testing.expect(wifi.connectSelected());
        if ((cycle % 3) == 0) {
            wifi.onAuthFailed();
            try std.testing.expectEqual(WifiState.auth_failed, wifi.state);
            try std.testing.expectEqual(@as(i8, 0), wifi.connected_rssi_dbm);
            try std.testing.expectEqualStrings("", wifi.connectedSsid());
            try std.testing.expectEqualStrings("", wifi.ipv4());
        } else {
            wifi.onConnected("192.0.2.77");
            try std.testing.expectEqual(WifiState.connected, wifi.state);
            wifi.disconnect();
            try std.testing.expectEqual(WifiState.disconnected, wifi.state);
            try std.testing.expectEqual(@as(i8, 0), wifi.connected_rssi_dbm);
        }
    }

    // BT single-connected invariant across addDevice, connect, battery clamp, and disconnect storm.
    var bt = BluetoothSettings.init();
    bt.setEnabled(true);
    try bt.addDevice(1, "Headphones-A", .ldac, .connected);
    try bt.addDevice(2, "IEM-B", .aptx_hd, .connected);
    var connected_count: usize = 0;
    for (bt.devices[0..bt.device_count]) |d| {
        if (d.state == .connected) connected_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), connected_count);
    const connected_iem = bt.connectedDevice() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), connected_iem.id);
    try std.testing.expectEqual(BtCodec.aptx_hd, bt.active_codec);

    for (0..25) |i| {
        const target: u32 = if ((i % 2) == 0) 1 else 2;
        try std.testing.expect(bt.completePairAndConnect(target, .ldac, 250));
        const connected_dev = bt.connectedDevice() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?u8, 100), connected_dev.battery_pct);
        try std.testing.expect(bt.onDisconnected(target));
        try std.testing.expect(bt.connectedDevice() == null);
        try std.testing.expect(!bt.onDisconnected(target));
    }
}
