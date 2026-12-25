//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bounded SD-card photo capture store and gallery browse/delete state machine
//! for the first-party rear camera app (RPi Cam 3 / IMX708 + DW9807).

const std = @import("std");
const sensor = @import("sensor.zig");

pub const max_photos: usize = 64;
pub const max_path_len: usize = 48;
pub const min_free_kb_for_capture: u32 = 2048;

pub const PhotoEntry = struct {
    id: u32 = 0,
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    width: u16 = 0,
    height: u16 = 0,
    size_kb: u32 = 0,
    ev_thirds: i8 = 0,
    flash_fired: bool = false,
    timestamp_s: u64 = 0,

    pub fn path(self: *const PhotoEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const StorageStatus = struct {
    sd_mounted: bool = true,
    free_kb: u32 = 512_000,
};

pub const CaptureError = error{
    SdNotMounted,
    StorageFull,
    GalleryFull,
};

pub const Gallery = struct {
    entries: [max_photos]PhotoEntry = @splat(.{}),
    count: usize = 0,
    next_photo_id: u32 = 1,
    selected_index: usize = 0,
    delete_confirm_pending: bool = false,
    storage: StorageStatus = .{},

    pub fn init() Gallery {
        return .{};
    }

    pub fn saveCapture(
        self: *Gallery,
        res: sensor.CaptureResolution,
        ev_thirds: i8,
        flash_fired: bool,
        timestamp_s: u64,
    ) CaptureError!*const PhotoEntry {
        if (!self.storage.sd_mounted) return error.SdNotMounted;
        const size_kb = res.estimatedJpegKb();
        if (self.storage.free_kb < min_free_kb_for_capture or self.storage.free_kb < size_kb) {
            return error.StorageFull;
        }
        if (self.count >= max_photos) return error.GalleryFull;

        const id = self.next_photo_id;
        self.next_photo_id = if (id == std.math.maxInt(u32)) 1 else id + 1;

        var entry: PhotoEntry = .{
            .id = id,
            .width = res.width(),
            .height = res.height(),
            .size_kb = size_kb,
            .ev_thirds = ev_thirds,
            .flash_fired = flash_fired,
            .timestamp_s = timestamp_s,
        };
        const formatted = std.fmt.bufPrint(&entry.path_buf, "/DCIM/RA8CAM/IMG_{d:0>4}.JPG", .{id}) catch "";
        entry.path_len = @intCast(formatted.len);

        self.entries[self.count] = entry;
        self.selected_index = self.count;
        self.count += 1;
        self.storage.free_kb -= size_kb;
        self.delete_confirm_pending = false;
        return &self.entries[self.count - 1];
    }

    pub fn current(self: *const Gallery) ?*const PhotoEntry {
        if (self.count == 0 or self.selected_index >= self.count) return null;
        return &self.entries[self.selected_index];
    }

    pub fn nextPhoto(self: *Gallery) void {
        if (self.count == 0) return;
        self.delete_confirm_pending = false;
        self.selected_index = (self.selected_index + 1) % self.count;
    }

    pub fn prevPhoto(self: *Gallery) void {
        if (self.count == 0) return;
        self.delete_confirm_pending = false;
        self.selected_index = (self.selected_index + self.count - 1) % self.count;
    }

    pub fn requestDeleteSelected(self: *Gallery) bool {
        if (self.count == 0) return false;
        self.delete_confirm_pending = true;
        return true;
    }

    pub fn cancelDelete(self: *Gallery) void {
        self.delete_confirm_pending = false;
    }

    pub fn confirmDeleteSelected(self: *Gallery) bool {
        if (!self.delete_confirm_pending or self.count == 0 or self.selected_index >= self.count) {
            return false;
        }
        const freed_kb = self.entries[self.selected_index].size_kb;
        var i = self.selected_index;
        while (i + 1 < self.count) : (i += 1) {
            self.entries[i] = self.entries[i + 1];
        }
        self.count -= 1;
        self.storage.free_kb +|= freed_kb;
        self.delete_confirm_pending = false;
        if (self.count == 0) {
            self.selected_index = 0;
        } else if (self.selected_index >= self.count) {
            self.selected_index = self.count - 1;
        }
        return true;
    }
};

test "gallery capture save to SD, error guards, browse wrap, and two-step delete" {
    var gal = Gallery.init();
    gal.storage.sd_mounted = false;
    try std.testing.expectError(error.SdNotMounted, gal.saveCapture(.binned_1536x864, 0, false, 100));

    gal.storage.sd_mounted = true;
    gal.storage.free_kb = 1000;
    try std.testing.expectError(error.StorageFull, gal.saveCapture(.binned_1536x864, 0, false, 100));

    gal.storage.free_kb = 10_000;
    const p1 = try gal.saveCapture(.binned_1536x864, 0, false, 100);
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0001.JPG", p1.path());
    const p2 = try gal.saveCapture(.full_4608x2592, 3, true, 105);
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0002.JPG", p2.path());
    try std.testing.expectEqual(@as(usize, 2), gal.count);
    try std.testing.expectEqual(@as(usize, 1), gal.selected_index);

    gal.prevPhoto();
    const cur_first = gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), cur_first.id);

    // Two-step delete refuses unconfirmed delete and reclaims space on confirm.
    try std.testing.expect(!gal.confirmDeleteSelected());
    try std.testing.expect(gal.requestDeleteSelected());
    gal.cancelDelete();
    try std.testing.expect(!gal.confirmDeleteSelected());

    const free_before = gal.storage.free_kb;
    try std.testing.expect(gal.requestDeleteSelected());
    try std.testing.expect(gal.confirmDeleteSelected());
    try std.testing.expectEqual(@as(usize, 1), gal.count);
    try std.testing.expectEqual(free_before + 220, gal.storage.free_kb);
    const cur_second = gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), cur_second.id);
}

test "camera gallery fault injection: unmounted SD, storage full, gallery full, delete guards, and u32 bounds" {
    var gal = Gallery.init();
    // Empty gallery operations stay safe.
    try std.testing.expect(gal.current() == null);
    gal.nextPhoto();
    gal.prevPhoto();
    try std.testing.expect(!gal.requestDeleteSelected());
    try std.testing.expect(!gal.confirmDeleteSelected());

    // Unmounted SD and StorageFull boundaries (including 2048 < 2200 full-res JPEG).
    gal.storage.sd_mounted = false;
    try std.testing.expectError(error.SdNotMounted, gal.saveCapture(.binned_1536x864, 0, false, 1));
    gal.storage.sd_mounted = true;
    gal.storage.free_kb = min_free_kb_for_capture - 1;
    try std.testing.expectError(error.StorageFull, gal.saveCapture(.binned_1536x864, 0, false, 1));
    gal.storage.free_kb = min_free_kb_for_capture;
    try std.testing.expectError(error.StorageFull, gal.saveCapture(.full_4608x2592, 0, false, 1));

    // Photo ID wrap at maxInt(u32) and free_kb saturation on delete.
    gal.storage.free_kb = std.math.maxInt(u32);
    gal.next_photo_id = std.math.maxInt(u32);
    const saved = try gal.saveCapture(.binned_1536x864, 0, false, 10);
    try std.testing.expectEqual(std.math.maxInt(u32), saved.id);
    try std.testing.expectEqual(@as(u32, 1), gal.next_photo_id);
    gal.storage.free_kb = std.math.maxInt(u32) - 10;
    try std.testing.expect(!gal.confirmDeleteSelected());
    try std.testing.expect(gal.requestDeleteSelected());
    try std.testing.expect(gal.confirmDeleteSelected());
    try std.testing.expectEqual(std.math.maxInt(u32), gal.storage.free_kb);
    try std.testing.expectEqual(@as(usize, 0), gal.count);

    // Fill gallery to max_photos and verify GalleryFull.
    gal.storage.free_kb = 512_000;
    for (0..max_photos) |i| {
        _ = try gal.saveCapture(.binned_1536x864, 0, false, @intCast(i));
    }
    try std.testing.expectError(error.GalleryFull, gal.saveCapture(.binned_1536x864, 0, false, 999));
}
