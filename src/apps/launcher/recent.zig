//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bounded MRU recent-activity feed for the Home Launcher (recent books,
//! tracks, photos, and launched `.fwapp` modules).

const std = @import("std");

pub const max_recent_items: usize = 8;
pub const max_app_id_len: usize = 32;
pub const max_label_len: usize = 48;
pub const max_sub_len: usize = 48;

pub const ActivityKind = enum(u8) {
    app_launch,
    book_read,
    audio_play,
    photo_capture,
};

pub const RecentItem = struct {
    kind: ActivityKind = .app_launch,
    app_id_buf: [max_app_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    label_buf: [max_label_len]u8 = @splat(0),
    label_len: u8 = 0,
    subtitle_buf: [max_sub_len]u8 = @splat(0),
    subtitle_len: u8 = 0,
    timestamp_s: u64 = 0,

    pub fn appId(self: *const RecentItem) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }

    pub fn label(self: *const RecentItem) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn subtitle(self: *const RecentItem) []const u8 {
        return self.subtitle_buf[0..self.subtitle_len];
    }
};

pub const RecentActivity = struct {
    items: [max_recent_items]RecentItem = @splat(.{}),
    count: usize = 0,

    pub fn init() RecentActivity {
        return .{};
    }

    /// Inserts or promotes an activity entry to MRU index 0, deduplicating by (app_id, label).
    pub fn record(
        self: *RecentActivity,
        kind: ActivityKind,
        app_id: []const u8,
        label_str: []const u8,
        subtitle_str: []const u8,
        timestamp_s: u64,
    ) void {
        const id_key = app_id[0..@min(app_id.len, max_app_id_len)];
        const label_key = label_str[0..@min(label_str.len, max_label_len)];
        var existing_idx: ?usize = null;
        for (self.items[0..self.count], 0..) |*it, idx| {
            if (std.mem.eql(u8, it.appId(), id_key) and std.mem.eql(u8, it.label(), label_key)) {
                existing_idx = idx;
                break;
            }
        }

        const shift_end = if (existing_idx) |idx|
            idx
        else blk: {
            if (self.count < max_recent_items) {
                self.count += 1;
            }
            break :blk self.count - 1;
        };

        var i: usize = shift_end;
        while (i > 0) : (i -= 1) {
            self.items[i] = self.items[i - 1];
        }

        var item: RecentItem = .{
            .kind = kind,
            .timestamp_s = timestamp_s,
        };
        item.app_id_len = copyBounded(max_app_id_len, &item.app_id_buf, app_id);
        item.label_len = copyBounded(max_label_len, &item.label_buf, label_str);
        item.subtitle_len = copyBounded(max_sub_len, &item.subtitle_buf, subtitle_str);
        self.items[0] = item;
    }

    pub fn slice(self: *const RecentActivity) []const RecentItem {
        return self.items[0..self.count];
    }

    pub fn clear(self: *RecentActivity) void {
        self.count = 0;
    }
};

fn copyBounded(comptime N: usize, dst: *[N]u8, src: []const u8) u8 {
    const n: usize = @min(src.len, N);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

test "recent activity promotes duplicates to head and bounds capacity" {
    var rec = RecentActivity.init();
    rec.record(.book_read, "reader", "Dune", "42% - Ch. 11", 100);
    rec.record(.audio_play, "dap", "Kind of Blue", "FLAC 192kHz/24-bit", 110);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectEqualStrings("dap", rec.items[0].appId());

    // Recording same (app_id, label) promotes instead of duplicating.
    rec.record(.book_read, "reader", "Dune", "48% - Ch. 12", 120);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectEqualStrings("reader", rec.items[0].appId());
    try std.testing.expectEqualStrings("48% - Ch. 12", rec.items[0].subtitle());

    for (0..12) |idx| {
        var lbuf: [16]u8 = undefined;
        const lbl = std.fmt.bufPrint(&lbuf, "Item {d}", .{idx}) catch "";
        rec.record(.app_launch, "fwapp", lbl, "Launched", 200 + idx);
    }
    try std.testing.expectEqual(max_recent_items, rec.count);
    try std.testing.expectEqualStrings("Item 11", rec.items[0].label());
}

test "recent activity fault injection: oversized string dedup, LRU eviction, and clear" {
    var recent = RecentActivity.init();
    const long_id = ("app_").* ++ @as([40]u8, @splat('x'));
    const long_label = ("lbl_").* ++ @as([60]u8, @splat('y'));
    recent.record(.app_launch, &long_id, &long_label, "s1", 10);
    recent.record(.app_launch, &long_id, &long_label, "s2", 20);
    try std.testing.expectEqual(@as(usize, 1), recent.slice().len);
    try std.testing.expectEqualStrings("s2", recent.slice()[0].subtitle());

    for (0..max_recent_items + 4) |i| {
        var b: [16]u8 = undefined;
        const lbl = std.fmt.bufPrint(&b, "item_{d}", .{i}) catch "";
        recent.record(.book_read, "reader", lbl, "", @intCast(100 + i));
    }
    try std.testing.expectEqual(@as(usize, max_recent_items), recent.slice().len);
    try std.testing.expectEqualStrings("item_11", recent.slice()[0].label());
    recent.clear();
    try std.testing.expectEqual(@as(usize, 0), recent.slice().len);
}
