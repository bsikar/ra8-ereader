//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Home Launcher application registry combining core first-party apps
//! (E-Reader, Music/DAP, Camera, Settings) with discovered third-party
//! `.fwapp` MPU-sandboxed applications, signature policy, and grid pagination.

const std = @import("std");

pub const max_apps: usize = 32;
pub const max_id_len: usize = 32;
pub const max_title_len: usize = 32;
pub const max_ver_len: usize = 16;

pub const AppKind = enum(u8) {
    first_party,
    third_party_fwapp,
};

pub const TileIcon = enum(u16) {
    none = 0,
    launcher = 1,
    reader = 2,
    music = 3,
    camera = 4,
    settings = 5,
    third_party = 6,
    folder = 7,
    book = 8,
    audio = 9,
    custom = 10,
};

pub const AppEntry = struct {
    id_buf: [max_id_len]u8 = @splat(0),
    id_len: u8 = 0,
    title_buf: [max_title_len]u8 = @splat(0),
    title_len: u8 = 0,
    ver_buf: [max_ver_len]u8 = @splat(0),
    ver_len: u8 = 0,
    icon: TileIcon = .third_party,
    kind: AppKind = .third_party_fwapp,
    mpu_sandboxed: bool = true,
    signature_verified: bool = true,
    storage_kb: u32 = 0,
    launch_count: u32 = 0,
    pinned: bool = false,

    pub fn id(self: *const AppEntry) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn title(self: *const AppEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn version(self: *const AppEntry) []const u8 {
        return self.ver_buf[0..self.ver_len];
    }
};

pub const FwappDescriptor = struct {
    id: []const u8,
    title: []const u8,
    version: []const u8 = "1.0.0",
    icon: TileIcon = .third_party,
    signature_verified: bool = true,
    storage_kb: u32 = 64,
};

pub const RegistryError = error{
    RegistryFull,
    DuplicateId,
    InvalidId,
    UnsignedRejected,
    CoreAppProtected,
    NotFound,
};

pub const AppRegistry = struct {
    entries: [max_apps]AppEntry = @splat(.{}),
    count: usize = 0,
    allow_unsigned_dev_apps: bool = false,
    grid_cols: u8 = 3,
    grid_rows: u8 = 3,
    page_index: usize = 0,
    selected_index: usize = 0,

    pub fn initWithFirstParty() AppRegistry {
        var reg: AppRegistry = .{};
        reg.addFirstParty("reader", "E-Reader", "1.0.0", .reader);
        reg.addFirstParty("dap", "Music", "1.0.0", .music);
        reg.addFirstParty("camera", "Camera", "1.0.0", .camera);
        reg.addFirstParty("settings", "Settings", "1.0.0", .settings);
        return reg;
    }

    pub fn itemsPerPage(self: *const AppRegistry) usize {
        return @as(usize, self.grid_cols) * @as(usize, self.grid_rows);
    }

    pub fn pageCount(self: *const AppRegistry) usize {
        const per_page = self.itemsPerPage();
        if (per_page == 0 or self.count == 0) return 1;
        return (self.count + per_page - 1) / per_page;
    }

    pub fn registerFwapp(self: *AppRegistry, desc: FwappDescriptor) RegistryError!void {
        if (desc.id.len == 0) return error.InvalidId;
        if (!desc.signature_verified and !self.allow_unsigned_dev_apps) {
            return error.UnsignedRejected;
        }
        const id_key = desc.id[0..@min(desc.id.len, max_id_len)];
        if (self.findIndex(id_key) != null) return error.DuplicateId;
        if (self.count >= max_apps) return error.RegistryFull;

        var entry: AppEntry = .{
            .icon = desc.icon,
            .kind = .third_party_fwapp,
            .mpu_sandboxed = true,
            .signature_verified = desc.signature_verified,
            .storage_kb = desc.storage_kb,
            .pinned = false,
        };
        entry.id_len = copyBounded(max_id_len, &entry.id_buf, desc.id);
        entry.title_len = copyBounded(max_title_len, &entry.title_buf, desc.title);
        entry.ver_len = copyBounded(max_ver_len, &entry.ver_buf, desc.version);
        self.entries[self.count] = entry;
        self.count += 1;
    }

    pub fn unregisterFwapp(self: *AppRegistry, app_id: []const u8) RegistryError!void {
        const idx = self.findIndex(app_id) orelse return error.NotFound;
        if (self.entries[idx].kind == .first_party) return error.CoreAppProtected;

        var i = idx;
        while (i + 1 < self.count) : (i += 1) {
            self.entries[i] = self.entries[i + 1];
        }
        self.count -= 1;
        if (self.count == 0) {
            self.selected_index = 0;
            self.page_index = 0;
        } else {
            if (self.selected_index >= self.count) self.selected_index = self.count - 1;
            if (self.page_index >= self.pageCount()) self.page_index = self.pageCount() - 1;
        }
    }

    pub fn findIndex(self: *const AppRegistry, app_id: []const u8) ?usize {
        for (self.entries[0..self.count], 0..) |*e, idx| {
            if (std.mem.eql(u8, e.id(), app_id)) return idx;
        }
        return null;
    }

    pub fn find(self: *const AppRegistry, app_id: []const u8) ?*const AppEntry {
        const idx = self.findIndex(app_id) orelse return null;
        return &self.entries[idx];
    }

    pub fn recordLaunch(self: *AppRegistry, app_id: []const u8) ?*const AppEntry {
        const idx = self.findIndex(app_id) orelse return null;
        self.entries[idx].launch_count +|= 1;
        return &self.entries[idx];
    }

    pub fn pageSlice(self: *const AppRegistry) []const AppEntry {
        const per_page = self.itemsPerPage();
        const start = @min(self.page_index *| per_page, self.count);
        const end = @min(start + per_page, self.count);
        return self.entries[start..end];
    }

    pub fn nextPage(self: *AppRegistry) void {
        if (self.page_index + 1 < self.pageCount()) {
            self.page_index += 1;
            self.selected_index = self.page_index * self.itemsPerPage();
        }
    }

    pub fn prevPage(self: *AppRegistry) void {
        if (self.page_index > 0) {
            self.page_index -= 1;
            self.selected_index = self.page_index * self.itemsPerPage();
        }
    }

    pub fn thirdPartyCount(self: *const AppRegistry) usize {
        var n: usize = 0;
        for (self.entries[0..self.count]) |*e| {
            if (e.kind == .third_party_fwapp) n += 1;
        }
        return n;
    }

    fn addFirstParty(self: *AppRegistry, app_id: []const u8, title_str: []const u8, ver: []const u8, icon: TileIcon) void {
        if (self.count >= max_apps) return;
        var entry: AppEntry = .{
            .icon = icon,
            .kind = .first_party,
            .mpu_sandboxed = false,
            .signature_verified = true,
            .pinned = true,
        };
        entry.id_len = copyBounded(max_id_len, &entry.id_buf, app_id);
        entry.title_len = copyBounded(max_title_len, &entry.title_buf, title_str);
        entry.ver_len = copyBounded(max_ver_len, &entry.ver_buf, ver);
        self.entries[self.count] = entry;
        self.count += 1;
    }
};

fn copyBounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n: usize = @min(src.len, N);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

test "launcher registry ships 4 core apps, enforces fwapp signature policy, and protects core apps" {
    var reg = AppRegistry.initWithFirstParty();
    try std.testing.expectEqual(@as(usize, 4), reg.count);
    try std.testing.expectEqualStrings("reader", reg.entries[0].id());
    try std.testing.expectEqualStrings("dap", reg.entries[1].id());
    try std.testing.expectEqualStrings("camera", reg.entries[2].id());
    try std.testing.expectEqualStrings("settings", reg.entries[3].id());

    // Unsigned third-party .fwapp is rejected unless dev mode enabled.
    try std.testing.expectError(error.UnsignedRejected, reg.registerFwapp(.{
        .id = "sketch",
        .title = "Sketchpad",
        .signature_verified = false,
    }));

    try reg.registerFwapp(.{
        .id = "chess.fwapp",
        .title = "E-Ink Chess",
        .version = "0.9.1",
        .signature_verified = true,
        .storage_kb = 180,
    });
    try std.testing.expectEqual(@as(usize, 1), reg.thirdPartyCount());
    const chess = reg.find("chess.fwapp") orelse return error.TestUnexpectedResult;
    try std.testing.expect(chess.mpu_sandboxed);

    try std.testing.expectError(error.CoreAppProtected, reg.unregisterFwapp("reader"));
    try reg.unregisterFwapp("chess.fwapp");
    try std.testing.expectEqual(@as(usize, 0), reg.thirdPartyCount());
}

test "launcher registry pagination across >9 apps and dev-mode unsigned fwapp policy" {
    var reg = AppRegistry.initWithFirstParty();
    reg.allow_unsigned_dev_apps = true;
    for (0..7) |i| {
        var id_buf: [16]u8 = undefined;
        const app_id = std.fmt.bufPrint(&id_buf, "app{d}.fwapp", .{i}) catch "";
        try reg.registerFwapp(.{
            .id = app_id,
            .title = app_id,
            .signature_verified = false,
        });
    }
    try std.testing.expectEqual(@as(usize, 11), reg.count);
    try std.testing.expectEqual(@as(usize, 2), reg.pageCount());
    try std.testing.expectEqual(@as(usize, 9), reg.pageSlice().len);
    reg.nextPage();
    try std.testing.expectEqual(@as(usize, 1), reg.page_index);
    try std.testing.expectEqual(@as(usize, 2), reg.pageSlice().len);
    reg.prevPage();
    try std.testing.expectEqual(@as(usize, 0), reg.page_index);
}

test "launcher registry fault injection: truncated ID dedup, full registry, launch wrap, and zero grid" {
    var reg = AppRegistry.initWithFirstParty();
    const long_a = @as([max_id_len]u8, @splat('a')) ++ ("_one").*;
    const long_b = @as([max_id_len]u8, @splat('a')) ++ ("_two").*;
    try reg.registerFwapp(.{ .id = &long_a, .title = "Long A", .signature_verified = true });
    try std.testing.expectError(error.DuplicateId, reg.registerFwapp(.{ .id = &long_b, .title = "Long B", .signature_verified = true }));
    try std.testing.expectError(error.NotFound, reg.unregisterFwapp("missing.fwapp"));
    try std.testing.expect(reg.recordLaunch("missing.fwapp") == null);

    // Launch count saturates at maxInt(u32).
    reg.entries[0].launch_count = std.math.maxInt(u32);
    const launched_reader = reg.recordLaunch("reader") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.math.maxInt(u32), launched_reader.launch_count);

    // Zero grid dimensions and huge page_index remain safe.
    reg.grid_cols = 0;
    try std.testing.expectEqual(@as(usize, 1), reg.pageCount());
    reg.page_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 0), reg.pageSlice().len);
    reg.grid_cols = 3;
    reg.page_index = 0;

    // Fill to max_apps and assert RegistryFull.
    var n: usize = 0;
    while (reg.count < max_apps) : (n += 1) {
        var id_buf: [16]u8 = undefined;
        const app_id = std.fmt.bufPrint(&id_buf, "fill_{d}", .{n}) catch "";
        try reg.registerFwapp(.{ .id = app_id, .title = app_id, .signature_verified = true });
    }
    try std.testing.expectError(error.RegistryFull, reg.registerFwapp(.{ .id = "overflow", .title = "Over", .signature_verified = true }));
}

test "app registry rejects empty fwapp id" {
    var reg = AppRegistry.initWithFirstParty();
    try std.testing.expectError(error.InvalidId, reg.registerFwapp(.{
        .id = "",
        .title = "Empty",
        .signature_verified = true,
    }));
    try std.testing.expectEqual(@as(usize, 4), reg.count);
}
