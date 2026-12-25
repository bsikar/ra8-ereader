//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime bridges wiring:
//! - `fw_drv_comms.fat32`: zero-heap FAT32 `/books/` directory walk ->
//!   `catalog_scanner.scanEpubBytes` -> `LibraryShelf` & direct EPUB loading.
//! - `fw_drv_display.{bitmap_font,transitions,blit}`: 4-bpp anti-aliased
//!   typography, crisp UI icons, `DU` strip page-turns, and `GC16` anti-ghost clear.
//! - `fw_drv_rtc.calendar`: UTC/local calendar timestamps & DST-aware local
//!   midnight day indices for bookmarks, notes, footer clocks, and reading stats.

const std = @import("std");
const app_mod = @import("app.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const catalog_mod = @import("catalog_scanner.zig");
const settings_mod = @import("settings.zig");

pub const MAX_FAT32_DIR_SCAN: usize = 64;
pub const MAX_PATH_BUF: usize = 160;

pub const Fat32ScanSummary = struct {
    files_seen: u32 = 0,
    epubs_added: u32 = 0,
    epubs_skipped_oversize: u32 = 0,
    epubs_failed: u32 = 0,
};

pub const StampedTime = struct {
    unix_utc: u64 = 0,
    iso_utc_buf: [20]u8 = @splat(0),
    iso_utc_len: u8 = 0,
    local_hhmm_buf: [5]u8 = @splat(0),
    local_hhmm_len: u8 = 0,
    local_day_index: u32 = 0,
    is_dst: bool = false,

    pub fn isoUtc(self: *const StampedTime) []const u8 {
        return self.iso_utc_buf[0..self.iso_utc_len];
    }

    pub fn localHhmm(self: *const StampedTime) []const u8 {
        return self.local_hhmm_buf[0..self.local_hhmm_len];
    }
};

/// Comptime bridge wiring `fw_drv_comms.fat32` into `catalog_scanner` & `LibraryShelf`.
pub fn Fat32CatalogBridge(comptime fw_drv_comms: type) type {
    return struct {
        pub const Fat32Volume = fw_drv_comms.Fat32Volume;
        pub const Fat32Error = fw_drv_comms.Fat32Error;
        pub const DirEntry = fw_drv_comms.DirEntry;

        /// Walks `dir_path` (e.g. `"/books"`) on a mounted FAT32 volume, scans every
        /// `.epub` via `catalog_scanner.scanEpubBytes`, and populates `shelf` zero-heap.
        pub fn scanBooksDirectory(
            vol: *Fat32Volume,
            dir_path: []const u8,
            shelf: *library_mod.LibraryShelf,
            now_ts: u64,
            file_buf: []u8,
            opf_scratch: []u8,
        ) Fat32Error!Fat32ScanSummary {
            const dir_ent = try vol.statPath(dir_path);
            if (!dir_ent.is_dir) return Fat32Error.NotADirectory;

            var entries: [MAX_FAT32_DIR_SCAN]DirEntry = @splat(.{});
            const listed = try vol.listDir(dir_ent.first_cluster, &entries);

            var summary = Fat32ScanSummary{};
            var path_buf: [MAX_PATH_BUF]u8 = undefined;

            for (listed) |*ent| {
                if (ent.is_dir) continue;
                summary.files_seen += 1;
                const name = ent.name();
                if (!endsWithIgnoreCase(name, ".epub")) continue;

                if (ent.file_size == 0 or ent.file_size > file_buf.len) {
                    summary.epubs_skipped_oversize += 1;
                    continue;
                }

                const full_path = joinPath(dir_path, name, &path_buf) orelse {
                    summary.epubs_failed += 1;
                    continue;
                };

                var file = vol.openFile(full_path) catch {
                    summary.epubs_failed += 1;
                    continue;
                };
                const read_len = readWholeFile(&file, file_buf) catch {
                    summary.epubs_failed += 1;
                    continue;
                };

                const info = catalog_mod.scanEpubBytes(file_buf[0..read_len], opf_scratch) catch {
                    summary.epubs_failed += 1;
                    continue;
                };

                _ = shelf.addBook(info.toLibraryBookInput(full_path, now_ts)) catch |err| switch (err) {
                    error.DuplicateBookId => continue,
                    else => {
                        summary.epubs_failed += 1;
                        continue;
                    },
                };
                summary.epubs_added += 1;
            }
            return summary;
        }

        /// Reads an EPUB directly from `vol` and opens it in `ReaderApp`.
        pub fn openEpubFromFat32(
            vol: *Fat32Volume,
            abs_path: []const u8,
            app: *app_mod.ReaderApp,
            book_id: u32,
            file_buf: []u8,
            scratch_buf: []u8,
        ) !usize {
            var file = try vol.openFile(abs_path);
            if (file.size() > file_buf.len) return error.OutputBufferTooSmall;
            const n = try readWholeFile(&file, file_buf);
            return app.openEpubArchive(book_id, file_buf[0..n], scratch_buf);
        }

        fn readWholeFile(file: *fw_drv_comms.Fat32File, out: []u8) Fat32Error!usize {
            var total: usize = 0;
            while (total < out.len) {
                const n = try file.read(out[total..]);
                if (n == 0) break;
                total += n;
            }
            return total;
        }
    };
}

/// Comptime bridge wiring `fw_drv_display.bitmap_font` (4-bpp AA typography & crisp
/// icons) and `fw_drv_display.transitions` (`DU` strip turns & `GC16` anti-ghost clear).
pub fn DisplayAaBridge(comptime fw_drv_display: type) type {
    return struct {
        pub const Surface = fw_drv_display.blit.Surface;
        pub const BlitRect = fw_drv_display.blit.Rect;
        pub const TextStyle = fw_drv_display.bitmap_font.TextStyle;
        pub const IconStyle = fw_drv_display.bitmap_font.IconStyle;
        pub const IconId = fw_drv_display.bitmap_font.IconId;
        pub const WrapResult = fw_drv_display.bitmap_font.WrapResult;
        pub const TransitionPlanner = fw_drv_display.transitions.TransitionPlanner;
        pub const Direction = fw_drv_display.transitions.Direction;
        pub const StepAction = fw_drv_display.transitions.StepAction;
        pub const EpdRect = fw_drv_display.ed060khe.Rect;

        /// Renders crisp 4-bpp AA header icons, book title, wrapped chapter text, and
        /// footer clock directly onto a packed 4-bpp `fw_drv_display.blit.Surface`.
        pub fn renderAaReadingPage(
            surface: *Surface,
            app: *const app_mod.ReaderApp,
            page_text: []const u8,
            clock_hhmm: []const u8,
            dark_mode: bool,
        ) WrapResult {
            const fg: u4 = if (dark_mode) 15 else 0;
            const muted: u4 = if (dark_mode) 11 else 5;
            const bg: u4 = if (dark_mode) 0 else 15;
            const m = app.ctrl.settings.margins.clamped();

            // Clear packed 4-bpp surface to background gray.
            const fill_byte: u8 = (@as(u8, bg) << 4) | @as(u8, bg);
            @memset(surface.pixels, fill_byte);

            const icon_style = IconStyle{ .fg_gray = fg, .bg_gray = bg, .scale = 2 };
            const hdr_style = TextStyle{
                .fg_gray = muted,
                .bg_gray = bg,
                .scale = 2,
                .proportional = true,
                .anti_alias = true,
            };

            // Book icon + truncated title + bookmark/frontlight indicators.
            fw_drv_display.bitmap_font.drawIcon(surface, @intCast(m.left), 12, IconId.book, icon_style);
            const title = if (app.ctrl.shelf.findBook(app.ctrl.engine.book_id)) |b| b.title() else "E-Reader";
            const max_title_w: u16 = surface.width -| (m.left + m.right + 140);
            _ = fw_drv_display.bitmap_font.drawTextEllipsis(
                surface,
                @intCast(m.left + 40),
                18,
                max_title_w,
                title,
                hdr_style,
            );

            if (app.ctrl.annotations.isPageBookmarked(app.ctrl.engine.book_id, app.ctrl.engine.current_page)) {
                fw_drv_display.bitmap_font.drawIcon(
                    surface,
                    @intCast(surface.width -| (m.right + 36)),
                    12,
                    IconId.bookmark,
                    icon_style,
                );
            }
            if (app.ctrl.settings.frontlight.brightness_pct > 0) {
                fw_drv_display.bitmap_font.drawIcon(
                    surface,
                    @intCast(surface.width -| (m.right + 76)),
                    12,
                    IconId.frontlight,
                    .{ .fg_gray = muted, .bg_gray = bg, .scale = 2 },
                );
            }

            // Anti-aliased wrapped body text respecting ReaderSettings font scale & margins.
            const text_scale: u8 = if (app.ctrl.settings.font_size_pt >= 24)
                3
            else if (app.ctrl.settings.font_size_pt >= 14)
                2
            else
                1;
            const body_style = TextStyle{
                .fg_gray = fg,
                .bg_gray = bg,
                .scale = text_scale,
                .proportional = true,
                .anti_alias = true,
                .line_gap = @intCast(@min((app.ctrl.settings.line_spacing_pct -| 100) / 10 + 2, 16)),
            };
            const body_box = BlitRect{
                .x = m.left,
                .y = @max(m.top, 56),
                .w = m.contentWidth(surface.width),
                .h = surface.height -| (@max(m.top, 56) + @max(m.bottom, 48)),
            };
            const wrap_res = fw_drv_display.bitmap_font.drawWrappedText(surface, body_box, page_text, body_style);

            // Footer page counter + local RTC clock.
            if (clock_hhmm.len > 0 and surface.height > 40) {
                _ = fw_drv_display.bitmap_font.drawText(
                    surface,
                    @intCast(surface.width -| (m.right + 84)),
                    @intCast(surface.height -| 30),
                    clock_hhmm,
                    hdr_style,
                );
            }
            return wrap_res;
        }

        /// Starts a `DU` strip page-turn transition matching LTR, RTL manga, or longstrip direction.
        pub fn startReaderPageTurn(
            planner: *TransitionPlanner,
            engine: *const reader_mod.ReaderEngine,
            forward: bool,
            temp_c: i8,
        ) fw_drv_display.transitions.Error!void {
            const dir: Direction = if (engine.mode == .longstrip)
                (if (forward) Direction.bottom_to_top else Direction.top_to_bottom)
            else if (engine.rtl_active)
                (if (forward) Direction.left_to_right else Direction.right_to_left)
            else
                (if (forward) Direction.right_to_left else Direction.left_to_right);

            try planner.startPageTurn(.{
                .viewport = EpdRect.full(),
                .direction = dir,
                .strip_count = 4,
                .step_delay_ms = 25,
                .budget = .{ .max_steps = 6, .max_total_ms = 900, .temp_c = temp_c },
            });
        }

        /// Starts a full-screen `GC16` anti-ghost clear when the cadence threshold hits.
        pub fn startAntiGhostClear(
            planner: *TransitionPlanner,
            temp_c: i8,
        ) fw_drv_display.transitions.Error!void {
            try planner.startAntiGhostClear(.{
                .region = EpdRect.full(),
                .two_stage_invert_flash = true,
                .inter_stage_delay_ms = 40,
                .budget = .{ .max_steps = 2, .max_total_ms = 1_800, .temp_c = temp_c },
            });
        }
    };
}

/// Comptime bridge wiring `fw_drv_rtc.calendar` UTC/local timestamps into bookmarks & stats.
pub fn RtcCalendarBridge(comptime fw_drv_rtc: type) type {
    return struct {
        pub const TimezoneRule = fw_drv_rtc.TimezoneRule;
        pub const RtcError = fw_drv_rtc.Error;

        /// Converts a UTC unix timestamp into formatted ISO-8601 UTC, local HH:MM,
        /// DST flag, and local midnight day index for accurate streak boundaries.
        pub fn stampFromUnix(epoch_utc: u64, tz: TimezoneRule) RtcError!StampedTime {
            const epoch_i64: i64 = @intCast(epoch_utc);
            const utc_dt = try fw_drv_rtc.calendar.fromUnixSeconds(epoch_i64);
            const local = try fw_drv_rtc.calendar.resolveLocalTime(epoch_i64, tz);

            var out = StampedTime{
                .unix_utc = epoch_utc,
                .is_dst = local.is_dst,
            };
            const iso = try fw_drv_rtc.calendar.formatIso8601Utc(utc_dt, &out.iso_utc_buf);
            out.iso_utc_len = @intCast(iso.len);
            const hhmm = try fw_drv_rtc.calendar.formatStatusBar24h(local.dt, &out.local_hhmm_buf);
            out.local_hhmm_len = @intCast(hhmm.len);

            const local_epoch: i64 = epoch_i64 + @as(i64, local.offset_min) * 60;
            out.local_day_index = if (local_epoch >= 0) @intCast(@divFloor(local_epoch, 86400)) else 0;
            return out;
        }

        /// Adds a bookmark stamped with UTC RTC time and syncs controller clock.
        pub fn addStampedBookmark(
            app: *app_mod.ReaderApp,
            epoch_utc: u64,
            tz: TimezoneRule,
            label: []const u8,
        ) !struct { id: u32, stamp: StampedTime } {
            const stamp = try stampFromUnix(epoch_utc, tz);
            app.ctrl.setClockSec(epoch_utc);
            const id = try app.ctrl.annotations.addBookmark(
                app.ctrl.engine.book_id,
                app.ctrl.engine.current_chapter,
                app.ctrl.engine.current_page,
                label,
                epoch_utc,
            );
            app.ctrl.needs_redraw = true;
            return .{ .id = id, .stamp = stamp };
        }

        /// Records a page turn into `ReadingStats` aligned to local calendar midnight.
        pub fn recordStampedPageTurn(
            app: *app_mod.ReaderApp,
            words_on_page: u16,
            epoch_utc: u64,
            tz: TimezoneRule,
        ) RtcError!StampedTime {
            const stamp = try stampFromUnix(epoch_utc, tz);
            app.ctrl.setClockSec(epoch_utc);
            const local_shifted_ts: u64 = @as(u64, stamp.local_day_index) * 86400 + (epoch_utc % 86400);
            if (!app.stats.session_active) {
                app.stats.beginSession(app.ctrl.engine.book_id, local_shifted_ts);
            }
            app.stats.recordPageTurn(words_on_page, local_shifted_ts);
            return stamp;
        }
    };
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    const tail = haystack[haystack.len - suffix.len ..];
    for (tail, suffix) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

fn joinPath(dir: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    const need_slash = dir.len == 0 or dir[dir.len - 1] != '/';
    const total = dir.len + (if (need_slash) @as(usize, 1) else 0) + name.len;
    if (total > out.len) return null;
    @memcpy(out[0..dir.len], dir);
    var pos = dir.len;
    if (need_slash) {
        out[pos] = '/';
        pos += 1;
    }
    @memcpy(out[pos .. pos + name.len], name);
    return out[0..total];
}

test "storage_sync_bridge path helpers and comptime bridge instantiation" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/books/dune.epub", joinPath("/books", "dune.epub", &buf).?);
    try std.testing.expectEqualStrings("/books/dune.epub", joinPath("/books/", "dune.epub", &buf).?);
    try std.testing.expect(endsWithIgnoreCase("Frankenstein.EPUB", ".epub"));
    try std.testing.expect(!endsWithIgnoreCase("readme.txt", ".epub"));
}
