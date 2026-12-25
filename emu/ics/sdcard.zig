//! Bounded in-memory virtual microSD / SDHI1 card backing (`SD_PWR_EN` P106,
//! `SD_IO_REQ` P414, `SD_CD_N` P406, `SD_READY` P407).
//!
//! Provides 512-byte sector read/write, standard CID/CSD register arrays,
//! hot-eject safety monitoring (`SD_UNSAFE_HOT_EJECT` when removed while
//! powered/isolated-IO active), and a preloaded virtual fixture directory for
//! reader EPUB and DAP FLAC emulator tests.
const std = @import("std");

pub const sector_size: usize = 512;
pub const sector_count: usize = 128; // 64 KiB bounded in-memory backing
pub const max_fixtures: usize = 8;

pub const Error = error{
    CardAbsent,
    NotReady,
    OutOfRange,
    InvalidBufferSize,
    FixtureTableFull,
};

pub const FixtureEntry = struct {
    path_buf: [64]u8 = @splat(0),
    path_len: usize = 0,
    data: []const u8 = &.{},
    start_lba: u32 = 0,

    pub fn path(self: *const FixtureEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const Telemetry = struct {
    card_present: bool,
    sd_pwr_en: bool,
    sd_io_req: bool,
    sd_ready: bool,
    sectors_read: u32,
    sectors_written: u32,
    fixture_count: usize,
    unsafe_hot_eject_count: u32,
};

const sample_epub_header = "PK\x03\x04\x14\x00\x00\x00\x00\x00mimetypeapplication/epub+zip";
const sample_flac_header = "fLaC\x00\x00\x00\x22\x10\x00\x10\x00\x00\x00\x00\x00\x00\x00\x17\x70\x00\x00";
const sample_dcim_note = "RA8-EReader DCIM fixture directory\n";

pub const VirtualSdCard = struct {
    card_present: bool = true,
    sd_pwr_en: bool = false,
    sd_io_req: bool = false,
    write_in_progress: bool = false,

    /// Standard 16-byte SD CID & CSD v2.0 registers.
    cid: [16]u8 = .{ 0x03, 'S', 'D', 'R', 'A', '8', 'E', 'R', 0x10, 0x00, 0x01, 0x23, 0x45, 0x01, 0xAC, 0x55 },
    csd: [16]u8 = .{ 0x40, 0x0E, 0x00, 0x32, 0x5B, 0x59, 0x00, 0x00, 0x1E, 0x5B, 0x7F, 0x80, 0x0A, 0x40, 0x00, 0x01 },

    /// Bounded 64 KiB backing store (128 x 512-byte sectors).
    sectors: [sector_count][sector_size]u8 = @splat(@splat(0)),
    sectors_read: u32 = 0,
    sectors_written: u32 = 0,

    fixtures: [max_fixtures]FixtureEntry = @splat(.{}),
    fixture_count: usize = 0,

    unsafe_hot_eject_count: u32 = 0,
    unsafe_hot_eject_latched: bool = false,

    pub fn initWithFixtures() VirtualSdCard {
        var sd = VirtualSdCard{};
        sd.mountDefaultFixtures();
        return sd;
    }

    pub fn mountDefaultFixtures(self: *VirtualSdCard) void {
        self.fixture_count = 0;
        self.addFixture("/books/alice.epub", sample_epub_header, 16) catch {};
        self.addFixture("/music/test_96k.flac", sample_flac_header, 32) catch {};
        self.addFixture("/DCIM/RA8CAM/README.txt", sample_dcim_note, 48) catch {};
    }

    pub fn addFixture(self: *VirtualSdCard, fixture_path: []const u8, data: []const u8, start_lba: u32) Error!void {
        if (self.fixture_count >= self.fixtures.len) return Error.FixtureTableFull;
        if (start_lba >= sector_count) return Error.OutOfRange;
        var entry = FixtureEntry{ .data = data, .start_lba = start_lba };
        const n = @min(fixture_path.len, entry.path_buf.len);
        @memcpy(entry.path_buf[0..n], fixture_path[0..n]);
        entry.path_len = n;
        self.fixtures[self.fixture_count] = entry;
        self.fixture_count += 1;

        const copy_len = @min(data.len, sector_size);
        @memcpy(self.sectors[start_lba][0..copy_len], data[0..copy_len]);
    }

    pub fn findFixture(self: *const VirtualSdCard, fixture_path: []const u8) ?*const FixtureEntry {
        for (self.fixtures[0..self.fixture_count]) |*entry| {
            if (std.mem.eql(u8, entry.path(), fixture_path)) return entry;
        }
        return null;
    }

    pub fn setControlPins(self: *VirtualSdCard, pwr_en: bool, io_req: bool) void {
        self.sd_pwr_en = pwr_en;
        self.sd_io_req = io_req;
        if (!pwr_en or !io_req) {
            self.write_in_progress = false;
        }
    }

    /// Emulator knob: insert or hot-eject the microSD card.
    /// Ejecting while `+3V3_SD` (`SD_PWR_EN`) or `TMUX1511` (`SD_IO_REQ`) is
    /// still active flags `SD_UNSAFE_HOT_EJECT`.
    pub fn setCardPresent(self: *VirtualSdCard, present: bool) void {
        if (!present and self.card_present and (self.sd_pwr_en or self.sd_io_req or self.write_in_progress)) {
            self.unsafe_hot_eject_count +|= 1;
            self.unsafe_hot_eject_latched = true;
        }
        self.card_present = present;
        if (!present) self.write_in_progress = false;
    }

    pub fn clearFaults(self: *VirtualSdCard) void {
        self.unsafe_hot_eject_latched = false;
    }

    /// Active-low mechanical card detect `SD_CD_N` (P406): false when inserted.
    pub fn cdNPin(self: *const VirtualSdCard) bool {
        return !self.card_present;
    }

    /// `SD_READY` (P407): high when card inserted, powered, and isolation closed.
    pub fn readyPin(self: *const VirtualSdCard) bool {
        return self.card_present and self.sd_pwr_en and self.sd_io_req;
    }

    pub fn readSector(self: *VirtualSdCard, lba: u32, dst: []u8) Error!void {
        if (!self.card_present) return Error.CardAbsent;
        if (!self.readyPin()) return Error.NotReady;
        if (lba >= sector_count) return Error.OutOfRange;
        if (dst.len != sector_size) return Error.InvalidBufferSize;
        @memcpy(dst, &self.sectors[lba]);
        self.sectors_read +|= 1;
    }

    pub fn writeSector(self: *VirtualSdCard, lba: u32, src: []const u8) Error!void {
        if (!self.card_present) return Error.CardAbsent;
        if (!self.readyPin()) return Error.NotReady;
        if (lba >= sector_count) return Error.OutOfRange;
        if (src.len != sector_size) return Error.InvalidBufferSize;
        self.write_in_progress = true;
        @memcpy(&self.sectors[lba], src);
        self.sectors_written +|= 1;
        self.write_in_progress = false;
    }

    pub fn telemetry(self: *const VirtualSdCard) Telemetry {
        return .{
            .card_present = self.card_present,
            .sd_pwr_en = self.sd_pwr_en,
            .sd_io_req = self.sd_io_req,
            .sd_ready = self.readyPin(),
            .sectors_read = self.sectors_read,
            .sectors_written = self.sectors_written,
            .fixture_count = self.fixture_count,
            .unsafe_hot_eject_count = self.unsafe_hot_eject_count,
        };
    }
};

test "VirtualSdCard serves preloaded EPUB/FLAC fixtures, sector R/W, and detects unsafe hot-eject" {
    var sd = VirtualSdCard.initWithFixtures();
    try std.testing.expect(!sd.cdNPin());
    try std.testing.expect(!sd.readyPin());

    sd.setControlPins(true, true);
    try std.testing.expect(sd.readyPin());

    const epub = sd.findFixture("/books/alice.epub") orelse return error.TestUnexpectedResult;
    const flac = sd.findFixture("/music/test_96k.flac") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, epub.data, "PK"));
    try std.testing.expect(std.mem.startsWith(u8, flac.data, "fLaC"));

    var buf: [sector_size]u8 = @splat(0);
    try sd.readSector(epub.start_lba, &buf);
    try std.testing.expect(std.mem.startsWith(u8, &buf, "PK"));

    buf[0] = 0xDE;
    buf[1] = 0xAD;
    try sd.writeSector(4, &buf);
    var check: [sector_size]u8 = @splat(0);
    try sd.readSector(4, &check);
    try std.testing.expectEqual(@as(u8, 0xDE), check[0]);
    try std.testing.expectEqual(@as(u8, 0xAD), check[1]);

    // Unsafe hot-eject while powered and IO active
    sd.setCardPresent(false);
    try std.testing.expect(sd.cdNPin());
    try std.testing.expect(sd.unsafe_hot_eject_latched);
    try std.testing.expectError(Error.CardAbsent, sd.readSector(4, &check));
}

test "VirtualSdCard rejects OOB sectors, bad buffer sizes, unready states, and saturates counters" {
    var sd = VirtualSdCard{};
    var sector: [sector_size]u8 = @splat(0x55);
    var bad_buf: [64]u8 = @splat(0);

    try std.testing.expectError(Error.NotReady, sd.readSector(0, &sector));
    try std.testing.expectError(Error.NotReady, sd.writeSector(0, &sector));

    sd.setControlPins(true, true);
    try std.testing.expectError(Error.OutOfRange, sd.readSector(sector_count, &sector));
    try std.testing.expectError(Error.OutOfRange, sd.writeSector(sector_count, &sector));
    try std.testing.expectError(Error.InvalidBufferSize, sd.readSector(0, &bad_buf));
    try std.testing.expectError(Error.InvalidBufferSize, sd.writeSector(0, &bad_buf));

    sd.sectors_read = std.math.maxInt(u32);
    sd.sectors_written = std.math.maxInt(u32);
    try sd.writeSector(0, &sector);
    try sd.readSector(0, &sector);
    try std.testing.expectEqual(std.math.maxInt(u32), sd.sectors_written);
    try std.testing.expectEqual(std.math.maxInt(u32), sd.sectors_read);

    // Unsafe hot-eject saturates counter and makes subsequent I/O return CardAbsent.
    sd.unsafe_hot_eject_count = std.math.maxInt(u32);
    sd.setCardPresent(false);
    try std.testing.expectEqual(std.math.maxInt(u32), sd.unsafe_hot_eject_count);
    try std.testing.expectError(Error.CardAbsent, sd.readSector(0, &sector));
}
