//! Virtual 1072x1448 16-gray E Ink Carta 1300 (`ED060KHE` / `VD1405-FOH`)
//! EPD panel and Dual-CCT (`2x TPS61165DBVR`) frontlight state.
//!
//! Stores a packed 4-bit grayscale framebuffer (`1072 * 1448 / 2 = 776,128`
//! bytes, 2 pixels per byte: high nibble = even X, low nibble = odd X),
//! tracks refresh waveform modes (`a2`, `du`, `gc4`, `gc16`, `glr16`,
//! `eclipse`), dirty bounding box, CRC-32 checksum, HV-rail-missing fault
//! counter, and dual cool/warm PWM frontlight brightness + CCT estimation.
const std = @import("std");

pub const width: u16 = 1072;
pub const height: u16 = 1448;
pub const ppi: u16 = 300;
pub const gray_levels: u16 = 16;
pub const fb_bytes: usize = (@as(usize, width) * @as(usize, height)) / 2;

pub const RefreshMode = enum(u8) {
    none = 0,
    a2 = 1,
    du = 2,
    gc4 = 3,
    gc16 = 4,
    glr16 = 5,
    eclipse = 6,
};

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn isEmpty(self: Rect) bool {
        return self.w == 0 or self.h == 0;
    }

    pub fn unionWith(self: Rect, other: Rect) Rect {
        if (self.isEmpty()) return other;
        if (other.isEmpty()) return self;
        const x0: u32 = @min(self.x, other.x);
        const y0: u32 = @min(self.y, other.y);
        const x1: u32 = @max(@as(u32, self.x) + self.w, @as(u32, other.x) + other.w);
        const y1: u32 = @max(@as(u32, self.y) + self.h, @as(u32, other.y) + other.h);
        return .{
            .x = @intCast(x0),
            .y = @intCast(y0),
            .w = @intCast(@min(x1 - x0, std.math.maxInt(u16))),
            .h = @intCast(@min(y1 - y0, std.math.maxInt(u16))),
        };
    }
};

pub const Frontlight = struct {
    /// Cool 7-LED string PWM (`FL_COOL_PWM`, P810 GTIOC10A), 0..1000 permille.
    cool_permille: u16 = 0,
    /// Warm 6-LED string PWM (`FL_WARM_PWM`, P811 GTIOC10B), 0..1000 permille.
    warm_permille: u16 = 0,

    pub fn set(self: *Frontlight, cool_permille: u16, warm_permille: u16) void {
        self.cool_permille = @min(cool_permille, 1000);
        self.warm_permille = @min(warm_permille, 1000);
    }

    pub fn enabled(self: Frontlight) bool {
        return self.cool_permille > 0 or self.warm_permille > 0;
    }

    pub fn brightnessPermille(self: Frontlight) u16 {
        return @intCast((@as(u32, self.cool_permille) + @as(u32, self.warm_permille)) / 2);
    }

    /// Estimated correlated color temperature (2700 K pure warm .. 6500 K pure cool).
    pub fn cctKelvin(self: Frontlight) u16 {
        const sum: u32 = @as(u32, self.cool_permille) + @as(u32, self.warm_permille);
        if (sum == 0) return 0;
        const cool_weight: u32 = (@as(u32, self.cool_permille) * 3800) / sum;
        return @intCast(2700 + cool_weight);
    }
};

pub const EpdPanel = struct {
    /// Staging buffer written by firmware/host prior to waveform commit.
    staging: []u8,
    /// Visible glass state committed by `commitRefresh`.
    visible: []u8,
    dirty: Rect = .{},
    last_dirty: Rect = .{},
    last_mode: RefreshMode = .none,
    refresh_count: u32 = 0,
    partial_refresh_count: u32 = 0,
    full_refresh_count: u32 = 0,
    hv_not_ready_faults: u32 = 0,
    frontlight: Frontlight = .{},

    pub fn init(allocator: std.mem.Allocator) !EpdPanel {
        const staging = try allocator.alloc(u8, fb_bytes);
        errdefer allocator.free(staging);
        const visible = try allocator.alloc(u8, fb_bytes);
        @memset(staging, 0xFF); // EPD white (gray 15)
        @memset(visible, 0xFF);
        return .{
            .staging = staging,
            .visible = visible,
        };
    }

    pub fn deinit(self: *EpdPanel, allocator: std.mem.Allocator) void {
        allocator.free(self.staging);
        allocator.free(self.visible);
    }

    pub fn clear(self: *EpdPanel, gray: u4) void {
        const packed_byte: u8 = (@as(u8, gray) << 4) | @as(u8, gray);
        @memset(self.staging, packed_byte);
        self.dirty = .{ .x = 0, .y = 0, .w = width, .h = height };
    }

    pub fn setPixel(self: *EpdPanel, x: u16, y: u16, gray: u4) void {
        if (x >= width or y >= height) return;
        const px_idx: usize = @as(usize, y) * width + x;
        const byte_idx = px_idx >> 1;
        if ((px_idx & 1) == 0) {
            self.staging[byte_idx] = (self.staging[byte_idx] & 0x0F) | (@as(u8, gray) << 4);
        } else {
            self.staging[byte_idx] = (self.staging[byte_idx] & 0xF0) | @as(u8, gray);
        }
        self.dirty = self.dirty.unionWith(.{ .x = x, .y = y, .w = 1, .h = 1 });
    }

    pub fn getVisiblePixel(self: *const EpdPanel, x: u16, y: u16) u4 {
        if (x >= width or y >= height) return 15;
        const px_idx: usize = @as(usize, y) * width + x;
        const byte_val = self.visible[px_idx >> 1];
        return if ((px_idx & 1) == 0) @truncate(byte_val >> 4) else @truncate(byte_val & 0x0F);
    }

    pub fn fillRect(self: *EpdPanel, rect: Rect, gray: u4) void {
        if (rect.isEmpty()) return;
        const x1 = @min(@as(u32, rect.x) + rect.w, width);
        const y1 = @min(@as(u32, rect.y) + rect.h, height);
        var y: u32 = rect.y;
        while (y < y1) : (y += 1) {
            var x: u32 = rect.x;
            while (x < x1) : (x += 1) {
                self.setPixel(@intCast(x), @intCast(y), gray);
            }
        }
    }

    pub fn writePackedGray4(self: *EpdPanel, src: []const u8) usize {
        const n = @min(src.len, self.staging.len);
        @memcpy(self.staging[0..n], src[0..n]);
        self.dirty = .{ .x = 0, .y = 0, .w = width, .h = height };
        return n;
    }

    pub fn copyVisibleFrame(self: *const EpdPanel, dst: []u8) usize {
        const n = @min(dst.len, self.visible.len);
        @memcpy(dst[0..n], self.visible[0..n]);
        return n;
    }

    /// Commit staged pixels onto the visible EPD glass using `mode`.
    /// Requires `pmic_hv_ready` (TPS651851 PWRGOOD + VCOM active); if false,
    /// records an HV-not-ready fault and leaves the visible glass unchanged.
    pub fn commitRefresh(self: *EpdPanel, mode: RefreshMode, pmic_hv_ready: bool) bool {
        if (mode == .none) return true;
        if (!pmic_hv_ready) {
            self.hv_not_ready_faults +|= 1;
            return false;
        }
        if (self.dirty.isEmpty()) {
            self.dirty = .{ .x = 0, .y = 0, .w = width, .h = height };
        }
        const x0: usize = @min(@as(usize, self.dirty.x), width);
        const y0: usize = @min(@as(usize, self.dirty.y), height);
        const x1: usize = @min(@as(usize, self.dirty.x) + self.dirty.w, width);
        const y1: usize = @min(@as(usize, self.dirty.y) + self.dirty.h, height);

        if (x0 == 0 and y0 == 0 and x1 == width and y1 == height) {
            @memcpy(self.visible, self.staging);
            self.full_refresh_count +|= 1;
        } else if (x0 < x1 and y0 < y1) {
            var y = y0;
            while (y < y1) : (y += 1) {
                const row_start_byte = (y * width + x0) >> 1;
                const row_end_byte = (y * width + x1 + 1) >> 1;
                @memcpy(self.visible[row_start_byte..row_end_byte], self.staging[row_start_byte..row_end_byte]);
            }
            self.partial_refresh_count +|= 1;
        } else {
            self.partial_refresh_count +|= 1;
        }

        self.last_dirty = self.dirty;
        self.dirty = .{};
        self.last_mode = mode;
        self.refresh_count +|= 1;
        return true;
    }

    pub fn visibleCrc32(self: *const EpdPanel) u32 {
        return std.hash.Crc32.hash(self.visible);
    }
};

test "EpdPanel drives 1072x1448 16-gray framebuffer, enforces HV readiness, and tracks frontlight" {
    var panel = try EpdPanel.init(std.testing.allocator);
    defer panel.deinit(std.testing.allocator);

    panel.fillRect(.{ .x = 100, .y = 200, .w = 64, .h = 32 }, 4);
    try std.testing.expectEqual(@as(u4, 15), panel.getVisiblePixel(110, 210));

    // Refresh without HV rails fails cleanly and increments fault counter
    try std.testing.expect(!panel.commitRefresh(.gc16, false));
    try std.testing.expectEqual(@as(u32, 1), panel.hv_not_ready_faults);
    try std.testing.expectEqual(@as(u4, 15), panel.getVisiblePixel(110, 210));

    // Refresh with HV ready commits the dirty rectangle
    try std.testing.expect(panel.commitRefresh(.gc16, true));
    try std.testing.expectEqual(@as(u4, 4), panel.getVisiblePixel(110, 210));
    try std.testing.expectEqual(@as(u32, 1), panel.refresh_count);
    try std.testing.expectEqual(@as(u32, 1), panel.partial_refresh_count);

    panel.frontlight.set(750, 250);
    try std.testing.expect(panel.frontlight.enabled());
    try std.testing.expectEqual(@as(u16, 500), panel.frontlight.brightnessPermille());
    try std.testing.expectEqual(@as(u16, 5550), panel.frontlight.cctKelvin());
}

test "EpdPanel Rect.unionWith and commitRefresh handle u16 overflow, OOB dirty rects, and counter saturation" {
    const a: Rect = .{ .x = 60000, .y = 60000, .w = 10000, .h = 10000 };
    const b: Rect = .{ .x = 65000, .y = 65000, .w = 5000, .h = 5000 };
    const u = a.unionWith(b);
    try std.testing.expectEqual(@as(u16, 60000), u.x);
    try std.testing.expectEqual(@as(u16, 10000), u.w);

    const wide = (Rect{ .x = 0, .y = 0, .w = 60000, .h = 10 }).unionWith(.{ .x = 60000, .y = 0, .w = 60000, .h = 10 });
    try std.testing.expectEqual(std.math.maxInt(u16), wide.w);

    var panel = try EpdPanel.init(std.testing.allocator);
    defer panel.deinit(std.testing.allocator);

    // Zero-length copies and RefreshMode.none are clean no-ops.
    var empty: [0]u8 = .{};
    try std.testing.expectEqual(@as(usize, 0), panel.writePackedGray4(&empty));
    try std.testing.expectEqual(@as(usize, 0), panel.copyVisibleFrame(&empty));
    try std.testing.expect(panel.commitRefresh(.none, false));
    try std.testing.expectEqual(@as(u32, 0), panel.hv_not_ready_faults);

    // Corrupted OOB dirty rectangle does not panic on commitRefresh.
    panel.dirty = .{ .x = width + 50, .y = height + 50, .w = 20, .h = 20 };
    try std.testing.expect(panel.commitRefresh(.a2, true));
    try std.testing.expect(panel.dirty.isEmpty());

    // Counters saturate at maxInt(u32) without integer overflow panics.
    panel.hv_not_ready_faults = std.math.maxInt(u32);
    try std.testing.expect(!panel.commitRefresh(.gc16, false));
    try std.testing.expectEqual(std.math.maxInt(u32), panel.hv_not_ready_faults);

    panel.refresh_count = std.math.maxInt(u32);
    panel.full_refresh_count = std.math.maxInt(u32);
    panel.clear(0x7);
    try std.testing.expect(panel.commitRefresh(.gc16, true));
    try std.testing.expectEqual(std.math.maxInt(u32), panel.refresh_count);
    try std.testing.expectEqual(std.math.maxInt(u32), panel.full_refresh_count);
}
