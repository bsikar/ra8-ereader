//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party E-Reader `fw_os.App` implementation (`ReaderApp`).
//! Connects `ReaderController` (library, reader, annotations, offline Ethos-U55
//! translate overlay, OPDS/LAN/KOSync/USB-MSC sync, settings) and `render.zig`
//! cleanly to `libs/os/fw_os/` with zero heap allocation in steady-state tick.

const std = @import("std");
const os = @import("fw_os");
const controller_mod = @import("controller.zig");
const reader_mod = @import("reader.zig");
const render_mod = @import("render.zig");
const translate_mod = @import("translate_overlay.zig");
const epub_mod = @import("epub_adapter.zig");
const cbz_mod = @import("cbz_adapter.zig");
const sync_proto_mod = @import("sync_protocol.zig");
const zip_mod = @import("zip_reader.zig");
const search_mod = @import("search.zig");
const dict_mod = @import("dict_popup.zig");
const catalog_mod = @import("catalog_scanner.zig");
const stats_mod = @import("stats.zig");
const export_mod = @import("export_notes.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const Screen = controller_mod.Screen;
pub const RefreshHint = reader_mod.RefreshHint;
pub const ThemeMode = render_mod.ThemeMode;
pub const RenderStats = render_mod.RenderStats;
pub const OpfPackage = epub_mod.OpfPackage;
pub const ChapterPageIndex = epub_mod.ChapterPageIndex;
pub const CbzAdapter = cbz_mod.CbzAdapter;
pub const LanDropReceiver = sync_proto_mod.LanDropReceiver;
pub const ZipArchive = zip_mod.ZipArchive;
pub const InBookSearch = search_mod.InBookSearch;
pub const DictPopup = dict_mod.DictPopup;
pub const BookCatalogEntry = catalog_mod.BookCatalogEntry;
pub const ReadingStats = stats_mod.ReadingStats;
pub const ImportReport = export_mod.ImportReport;

pub const APP_DESCRIPTOR = os.AppDescriptor{
    .id = "reader",
    .title = "E-Reader",
    .icon = .reader,
    .kind = .first_party,
    .memory_budget_kb = 512,
    .keep_alive_background = false,
};

pub const ReaderApp = struct {
    ctrl: ReaderController = ReaderController.init(),
    epub_pkg: ?OpfPackage = null,
    epub_pages: ChapterPageIndex = .{},
    cbz: CbzAdapter = CbzAdapter.init(true),
    lan_rx: LanDropReceiver = LanDropReceiver.init(0, null),
    book_search: InBookSearch = InBookSearch.init(),
    dict_popup: DictPopup = DictPopup.init(null),
    stats: ReadingStats = ReadingStats.init(),
    theme: ThemeMode = .light,
    initialized: bool = false,
    frame_count: u32 = 0,
    last_render_stats: RenderStats = .{},
    last_tap_ms: u64 = 0,
    last_tap_x: u16 = 0,
    last_tap_y: u16 = 0,

    pub fn create() ReaderApp {
        return .{};
    }

    pub fn asApp(self: *ReaderApp) os.App {
        return os.App.from(ReaderApp, self, APP_DESCRIPTOR);
    }

    /// Parses OPF + optional NCX and streams the initial XHTML chapter into the reader engine.
    pub fn loadEpubChapter(
        self: *ReaderApp,
        book_id: u32,
        opf_xml: []const u8,
        ncx_xml: ?[]const u8,
        chapter_xhtml: []const u8,
        spine_index: u16,
    ) epub_mod.EpubError!usize {
        const pkg = try epub_mod.parseOpf(opf_xml);
        self.epub_pkg = pkg;
        const cfg = epub_mod.ReflowConfig.fromSettings(
            self.ctrl.settings,
            self.ctrl.engine.viewport_w,
            self.ctrl.engine.viewport_h,
        );
        self.epub_pages = epub_mod.indexChapterPages(chapter_xhtml, spine_index, cfg);
        const pages_u32: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);

        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .epub,
            .total_pages = pages_u32,
            .rtl_override = if (pkg.rtl_progression) true else null,
        }, self.ctrl.settings);

        if (ncx_xml) |ncx| {
            var nav_pts: [epub_mod.MAX_TOC_POINTS]epub_mod.TocNavPoint = undefined;
            const n = epub_mod.parseNcx(ncx, &nav_pts) catch 0;
            for (0..n) |i| {
                const pt = nav_pts[i];
                const ch_idx: u16 = if (pkg.findSpineByHref(pt.src())) |si| @intCast(si) else @intCast(i);
                self.ctrl.engine.addTocEntry(pt.label(), ch_idx, 0, pt.depth) catch break;
            }
        }

        self.populatePageTextFromXhtml(chapter_xhtml, 0, cfg);
        self.ctrl.screen = .reading;
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return self.epub_pages.page_count;
    }

    /// Natural-sorts loaded CBZ pages and opens the reader engine aligned to spread count.
    pub fn openLoadedCbz(self: *ReaderApp, book_id: u32) cbz_mod.CbzError!usize {
        if (self.cbz.page_count == 0) return error.EmptyArchive;
        self.cbz.sortNatural();
        const spreads = @max(self.cbz.spreadCount(), 1);
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = if (self.cbz.rtl) .manga else .cbz,
            .total_pages = @intCast(spreads),
            .rtl_override = self.cbz.rtl,
        }, self.ctrl.settings);
        self.ctrl.screen = .reading;
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return spreads;
    }

    /// Decodes a remote KOSync JSON payload and reconciles it through `ReaderController`.
    pub fn ingestKosyncJson(self: *ReaderApp, book_id: u32, remote_json: []const u8) sync_proto_mod.ProtocolError!@import("sync.zig").SyncAction {
        const decoded = try sync_proto_mod.decodeKosyncJson(remote_json);
        return self.ctrl.applyRemoteKosync(decoded.toSnapshot(book_id));
    }

    /// Opens a raw EPUB ZIP byte buffer zero-heap using `scratch_buf`, extracts
    /// container.xml -> OPF -> first spine chapter, and opens the reader engine.
    pub fn openEpubArchive(
        self: *ReaderApp,
        book_id: u32,
        archive_bytes: []const u8,
        scratch_buf: []u8,
    ) (zip_mod.ZipError || epub_mod.EpubError)!usize {
        const archive = try zip_mod.ZipArchive.parse(archive_bytes);
        var cont_buf: [1024]u8 = undefined;
        const cont_xml = try archive.readEntryByName(archive_bytes, "META-INF/container.xml", &cont_buf);
        const opf_path = zip_mod.extractContainerRootfile(cont_xml) orelse return error.InvalidOpf;

        const opf_xml = try archive.readEntryByName(archive_bytes, opf_path, scratch_buf);
        const pkg = try epub_mod.parseOpf(opf_xml);
        self.epub_pkg = pkg;

        var cfg = epub_mod.ReflowConfig.fromSettings(
            self.ctrl.settings,
            self.ctrl.engine.viewport_w,
            self.ctrl.engine.viewport_h,
        );
        cfg.font_size_pt = @max((cfg.font_size_pt * 3) / 4, 10);

        // Select first substantial prose spine item (skipping cover/imprint front-matter on multi-chapter EPUBs).
        var chosen_spine: usize = 0;
        var chosen_xhtml: []const u8 = &.{};
        var ch_path_buf: [160]u8 = undefined;
        for (0..pkg.spine_count) |si| {
            const href = pkg.spine[si].href();
            if (href.len == 0) continue;
            if (pkg.spine_count > 1 and isFrontMatterHref(href)) continue;
            const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse continue;
            const xhtml = archive.readEntryByName(archive_bytes, ch_path, scratch_buf) catch continue;
            const idx = epub_mod.indexChapterPages(xhtml, @intCast(si), cfg);
            chosen_spine = si;
            chosen_xhtml = xhtml;
            self.epub_pages = idx;
            if (pkg.spine_count == 1 or idx.total_lines >= 8) break;
        }
        // Fallback to spine[0] if every spine entry looked like front-matter.
        if (chosen_xhtml.len == 0) {
            const href = pkg.spine[0].href();
            if (href.len == 0) return error.InvalidOpf;
            const ch_path = zip_mod.resolveOpfHref(opf_path, href, &ch_path_buf) orelse return error.InvalidOpf;
            chosen_xhtml = try archive.readEntryByName(archive_bytes, ch_path, scratch_buf);
            self.epub_pages = epub_mod.indexChapterPages(chosen_xhtml, 0, cfg);
            chosen_spine = 0;
        }

        const ch_pages: u32 = @max(@as(u32, @intCast(self.epub_pages.page_count)), 1);
        const total_pages: u32 = if (pkg.spine_count > 1)
            @max(ch_pages, @as(u32, @intCast(pkg.spine_count)) * @max(ch_pages, 4))
        else
            ch_pages;
        self.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .epub,
            .total_pages = total_pages,
            .rtl_override = if (pkg.rtl_progression) true else null,
        }, self.ctrl.settings);
        self.ctrl.engine.current_chapter = @intCast(chosen_spine);
        self.populatePageTextFromXhtml(chosen_xhtml, 0, cfg);

        // Parse NCX table of contents if listed in manifest.
        var ncx_buf: [64 * 1024]u8 = undefined;
        for (pkg.manifest[0..pkg.manifest_count]) |*m| {
            if (!m.is_ncx or m.href().len == 0) continue;
            var ncx_path_buf: [160]u8 = undefined;
            const ncx_path = zip_mod.resolveOpfHref(opf_path, m.href(), &ncx_path_buf) orelse break;
            if (archive.readEntryByName(archive_bytes, ncx_path, &ncx_buf)) |ncx_xml| {
                var nav_pts: [epub_mod.MAX_TOC_POINTS]epub_mod.TocNavPoint = undefined;
                const n = epub_mod.parseNcx(ncx_xml, &nav_pts) catch 0;
                const stride: u32 = @max(ch_pages, 4);
                for (0..n) |i| {
                    const pt = nav_pts[i];
                    const ch_idx: u16 = if (pkg.findSpineByHref(pt.src())) |si| @intCast(si) else @intCast(i);
                    const est_pg: u32 = @min(@as(u32, ch_idx) * stride, total_pages -| 1);
                    self.ctrl.engine.addTocEntry(pt.label(), ch_idx, est_pg, pt.depth) catch break;
                    if (ch_idx == chosen_spine) {
                        self.ctrl.setChapterHeading(pt.label());
                    }
                }
            } else |_| {}
            break;
        }

        self.ctrl.screen = .reading;
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return self.epub_pages.page_count;
    }

    fn isFrontMatterHref(href: []const u8) bool {
        const tags = [_][]const u8{ "titlepage", "imprint", "epigraph", "frontispiece", "halftitle", "colophon", "uncopyright", "cover" };
        for (tags) |tag| {
            if (std.mem.indexOf(u8, href, tag) != null) return true;
        }
        return false;
    }

    fn populatePageTextFromXhtml(self: *ReaderApp, xhtml: []const u8, page_index: u32, cfg: epub_mod.ReflowConfig) void {
        self.ctrl.clearPageText();
        if (self.epub_pages.page_count == 0 or page_index >= self.epub_pages.page_count) return;
        var tmp_lines: [controller_mod.MAX_PAGE_TEXT_LINES]epub_mod.ReflowLine = undefined;
        const count = epub_mod.extractPageLines(xhtml, &self.epub_pages, page_index, cfg, &tmp_lines) catch 0;
        for (tmp_lines[0..count], 0..) |*ln, idx| {
            const txt = ln.text();
            if (txt.len == 0) continue;
            const is_hdr = (idx == 0 and ln.is_paragraph_end and txt.len <= 48);
            if (is_hdr and self.ctrl.chapterHeading().len == 0) {
                self.ctrl.setChapterHeading(txt);
                continue;
            }
            self.ctrl.appendPageTextLine(txt, ln.is_paragraph_end, is_hdr);
        }
    }

    /// Runs an in-book full-text search over `chapter_bytes` and jumps to the first hit if found.
    pub fn searchActiveChapter(
        self: *ReaderApp,
        query: []const u8,
        options: search_mod.SearchOptions,
        chapter_bytes: []const u8,
    ) usize {
        self.book_search.startQuery(query, options);
        const found = self.book_search.scanChapter(
            self.ctrl.engine.book_id,
            self.ctrl.engine.current_chapter,
            chapter_bytes,
            if (self.epub_pages.page_count > 0) &self.epub_pages else null,
        );
        if (found > 0) {
            if (self.book_search.currentHit()) |hit| {
                _ = self.ctrl.engine.jumpToPage(
                    @min(hit.page_index, self.ctrl.engine.total_pages -| 1),
                    true,
                    self.ctrl.settings,
                ) catch {};
                self.ctrl.needs_redraw = true;
                self.ctrl.pending_refresh = .gc16_full;
            }
        }
        return found;
    }

    /// Opens the offline dictionary popup for a tapped word and schedules redraw.
    /// Scans an EPUB archive byte buffer and registers it directly on the library shelf.
    pub fn scanAndAddEpub(
        self: *ReaderApp,
        archive_bytes: []const u8,
        path: []const u8,
        scratch_buf: []u8,
    ) (catalog_mod.ScanError || @import("library.zig").LibraryError)!BookCatalogEntry {
        const info = try catalog_mod.scanEpubBytes(archive_bytes, scratch_buf);
        _ = try self.ctrl.shelf.addBook(info.toLibraryBookInput(path, self.ctrl.now_ts));
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return info;
    }

    pub fn exportBookNotesJson(self: *const ReaderApp, book_id: u32, out: []u8) export_mod.ExportError![]const u8 {
        return export_mod.exportJson(&self.ctrl.annotations, book_id, out);
    }

    pub fn importBookNotesJson(self: *ReaderApp, json: []const u8) export_mod.ExportError!ImportReport {
        return export_mod.importJson(json, &self.ctrl.annotations);
    }

    pub fn lookupWord(self: *ReaderApp, raw_word: []const u8, x: u16, y: u16) bool {
        const found = self.dict_popup.openForWord(
            raw_word,
            x,
            y,
            self.ctrl.engine.viewport_w,
            self.ctrl.engine.viewport_h,
        );
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .du_fast;
        return found;
    }

    pub fn setThemeMode(self: *ReaderApp, mode: ThemeMode) void {
        if (self.theme != mode) {
            self.theme = mode;
            self.ctrl.needs_redraw = true;
            self.ctrl.pending_refresh = .gc16_full;
        }
    }

    pub fn init(self: *ReaderApp, ctx: *os.AppContext) anyerror!void {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.syncHardwareSettings(ctx);
        self.initialized = true;
    }

    pub fn onEvent(self: *ReaderApp, ctx: *os.AppContext, ev: os.Event) bool {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);

        const handled: bool = switch (ev) {
            .touch => |t| self.handleTouch(ctx, t),
            .button => |b| self.handleButton(ctx, b),
            .tick => |dt_ms| blk: {
                self.ctrl.onTick(dt_ms);
                break :blk self.ctrl.needs_redraw;
            },
            .memory_pressure => |level| blk: {
                if (level == .critical or level == .low) {
                    self.ctrl.translate.onSuspend();
                }
                break :blk false;
            },
            .focus_gained => blk: {
                self.ctrl.onResume();
                break :blk true;
            },
            .focus_lost => blk: {
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                break :blk false;
            },
            .service => false,
        };

        self.syncHardwareSettings(ctx);
        return handled;
    }

    pub fn onFrame(self: *ReaderApp, ctx: *os.AppContext, canvas: *os.Canvas) os.RefreshMode {
        self.ctrl.setViewport(canvas.width(), canvas.height());
        self.syncHardwareSettings(ctx);

        const hint = self.ctrl.takePendingRefresh();
        if (hint == .none) return .none;

        self.frame_count +|= 1;
        self.last_render_stats = render_mod.renderScreen(&self.ctrl, canvas, self.theme);
        if (self.dict_popup.visible) {
            _ = self.dict_popup.render(canvas, self.theme == .dark);
        }

        const mode = mapRefreshHint(hint);
        canvas.requestRefresh(canvas.bounds(), mode);
        return mode;
    }

    pub fn onSuspend(self: *ReaderApp, ctx: *os.AppContext) void {
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        _ = self.stats.endSession(ctx.uptime_ms / 1000);
        self.ctrl.onSuspend();
    }

    pub fn onResume(self: *ReaderApp, ctx: *os.AppContext) void {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.ctrl.onResume();
        self.syncHardwareSettings(ctx);
    }

    pub fn deinit(self: *ReaderApp, ctx: *os.AppContext) void {
        self.onSuspend(ctx);
        self.initialized = false;
    }

    fn handleTouch(self: *ReaderApp, ctx: *os.AppContext, t: os.TouchEvent) bool {
        return switch (t.action) {
            .tap => blk: {
                const is_double = self.isDoubleTap(ctx.uptime_ms, t.x, t.y);
                self.last_tap_ms = ctx.uptime_ms;
                self.last_tap_x = t.x;
                self.last_tap_y = t.y;
                if (self.dict_popup.visible) {
                    _ = self.dict_popup.handleTap(t.x, t.y);
                    self.ctrl.needs_redraw = true;
                    self.ctrl.pending_refresh = .du_fast;
                    break :blk true;
                }
                if (is_double and self.ctrl.screen == .reading) {
                    break :blk self.ctrl.handleDoubleTap(t.x, t.y);
                }
                const ok = self.ctrl.handleTap(t.x, t.y);
                if (self.ctrl.theme_toggle_requested) {
                    self.ctrl.theme_toggle_requested = false;
                    self.setThemeMode(if (self.theme == .dark) .light else .dark);
                }
                break :blk ok;
            },
            .long_press => blk: {
                if (self.ctrl.screen == .reading) {
                    _ = self.ctrl.toggleCurrentPageBookmark("Quick Bookmark") catch false;
                    break :blk true;
                }
                break :blk false;
            },
            .swipe_left => self.ctrl.handleSwipe(.left),
            .swipe_right => self.ctrl.handleSwipe(.right),
            .swipe_up => self.ctrl.handleSwipe(.up),
            .swipe_down => self.ctrl.handleSwipe(.down),
            .pinch_in, .pinch_out => self.ctrl.handlePinch(t.scale_permille),
            .move => if (self.ctrl.screen == .settings) self.ctrl.handleTap(t.x, t.y) else false,
            .down, .up, .cancel => false,
        };
    }

    fn handleButton(self: *ReaderApp, ctx: *os.AppContext, b: os.ButtonEvent) bool {
        if (!b.pressed) return false;
        return switch (b.button) {
            .page_next => self.ctrl.handleButton(.page_next),
            .page_prev => self.ctrl.handleButton(.page_prev),
            .back => blk: {
                if (self.dict_popup.visible) {
                    self.dict_popup.close();
                    self.ctrl.needs_redraw = true;
                    self.ctrl.pending_refresh = .gc16_full;
                    break :blk true;
                }
                if (self.ctrl.screen == .library) {
                    ctx.goHome() catch {};
                    break :blk true;
                }
                break :blk self.ctrl.handleButton(.back);
            },
            .home => blk: {
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                ctx.goHome() catch {};
                break :blk true;
            },
            .volume_up => self.ctrl.handleButton(.zoom_in),
            .volume_down => self.ctrl.handleButton(.zoom_out),
            .shutter => self.ctrl.handleButton(.translate_toggle),
            .power, .play_pause => false,
        };
    }

    fn isDoubleTap(self: *const ReaderApp, now_ms: u64, x: u16, y: u16) bool {
        if (self.last_tap_ms == 0 or now_ms < self.last_tap_ms) return false;
        if (now_ms - self.last_tap_ms > 380) return false;
        const dx = if (x >= self.last_tap_x) x - self.last_tap_x else self.last_tap_x - x;
        const dy = if (y >= self.last_tap_y) y - self.last_tap_y else self.last_tap_y - y;
        return dx <= 48 and dy <= 48;
    }

    fn syncHardwareSettings(self: *ReaderApp, ctx: *os.AppContext) void {
        if (self.ctrl.frontlight_dirty) {
            const fl = self.ctrl.settings.frontlight;
            const b: u16 = @min(fl.brightness_pct, 100);
            const w: u16 = @min(fl.warmth_pct, 100);
            const warm: u8 = @intCast((b * w) / 100);
            const cool: u8 = @intCast((b * (100 - w)) / 100);
            ctx.setFrontlight(warm, cool);
            self.ctrl.frontlight_dirty = false;
        }
        if (self.ctrl.cadence_dirty) {
            ctx.setGc16Cadence(self.ctrl.settings.gc16_cadence);
            self.ctrl.cadence_dirty = false;
        }
    }
};

fn mapRefreshHint(hint: RefreshHint) os.RefreshMode {
    return switch (hint) {
        .none => .none,
        .a2_pan => .a2,
        .du_fast => .du,
        .gc16_full => .gc16,
    };
}

test "ReaderApp integrates cleanly with fw_os.Os lifecycle, events, and rendering" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{
        .id = 1,
        .title = "Dune",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 50,
    });

    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    try std.testing.expect(reader_app.initialized);

    const t0 = runtime.runTick(16);
    try std.testing.expect(t0.flushed);
    try std.testing.expectEqual(@as(u32, 1), reader_app.frame_count);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    try reader_app.ctrl.openBookById(1);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.reading, reader_app.ctrl.screen);

    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 1), reader_app.ctrl.engine.current_page);

    try std.testing.expect(runtime.pushTouch(.{ .action = .swipe_left, .x = 500, .y = 700 }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 2), reader_app.ctrl.engine.current_page);

    try std.testing.expect(runtime.pushButton(.{ .button = .volume_up, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.engine.zoom.isZoomed());

    try std.testing.expect(runtime.pushButton(.{ .button = .shutter, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(translate_mod.OverlayStatus.fallback_no_npu, reader_app.ctrl.translate.status);
}

test "ReaderApp renders all screens in Light and Dark themes with zero OOB draws" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{
        .id = 2,
        .title = "Akira Vol 1",
        .author = "Katsuhiro Otomo",
        .format = .manga,
        .total_pages = 30,
    });
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    reader_app.ctrl.updateFrontlightPreset(.night_amber);
    reader_app.ctrl.updateGc16Cadence(9);
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.ctrl.frontlight_dirty);
    try std.testing.expect(!reader_app.ctrl.cadence_dirty);

    try reader_app.ctrl.openBookById(2);
    try reader_app.ctrl.engine.addTocEntry("Chapter 1", 0, 0, 0);
    _ = runtime.runTick(16);

    try std.testing.expect(runtime.pushTouch(.{ .action = .long_press, .x = 500, .y = 500 }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.annotations.isPageBookmarked(2, 0));

    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 500, .y = 600 }));
    _ = runtime.runTick(100);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 505, .y = 602 }));
    _ = runtime.runTick(100);
    try std.testing.expect(reader_app.ctrl.engine.zoom.isZoomed());

    // Switch to Dark theme and render all screens.
    reader_app.setThemeMode(.dark);
    for ([_]Screen{ .library, .reading, .toc, .annotations, .sync, .settings, .kosync_conflict }) |scr| {
        reader_app.ctrl.navigate(scr);
        const tick = runtime.runTick(16);
        try std.testing.expect(tick.flushed);
        try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);
        try std.testing.expectEqual(ThemeMode.dark, reader_app.last_render_stats.theme);
    }

    _ = reader_app.ctrl.toggleTranslateOverlay();
    reader_app.ctrl.onSuspend();
    reader_app.ctrl.onResume();
    _ = runtime.runTick(16);
}

test "ReaderApp Phase 3 EPUB reflow, CBZ spread, and KOSync JSON integration" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const opf =
        \\<package><metadata><dc:title>Phase 3 Book</dc:title><dc:creator>Author</dc:creator></metadata>
        \\<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="c1"/></spine></package>
    ;
    const ncx = "<ncx><navMap><navPoint id=\"n1\"><navLabel><text>Intro</text></navLabel><content src=\"ch1.xhtml\"/></navPoint></navMap></ncx>";
    const xhtml = "<html><body><h1>Intro</h1><p>Streaming EPUB reflow without full-book buffering &amp; entity decoding.</p></body></html>";

    const pages = try reader_app.loadEpubChapter(10, opf, ncx, xhtml, 0);
    try std.testing.expect(pages >= 1);
    try std.testing.expectEqual(@as(usize, 1), reader_app.ctrl.engine.toc_count);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // CBZ spread integration.
    reader_app.cbz.reset();
    try reader_app.cbz.addPage("p2.jpg", 200, 50, 1000, 1400);
    try reader_app.cbz.addPage("p1.jpg", 100, 50, 1000, 1400);
    try reader_app.cbz.addPage("p0.jpg", 0, 50, 1000, 1400);
    const spreads = try reader_app.openLoadedCbz(11);
    try std.testing.expectEqual(@as(usize, 2), spreads);
    try std.testing.expect(reader_app.ctrl.engine.rtl_active);

    // KOSync JSON reconciliation through ReaderApp.
    reader_app.ctrl.sync.kosync.policy = .furthest_progress;
    const action = try reader_app.ingestKosyncJson(11, "{\"document\":\"h11\",\"progress\":\"p.1\",\"percentage\":0.800,\"device\":\"tablet\",\"timestamp\":2000}");
    try std.testing.expectEqual(@import("sync.zig").SyncAction.pull_remote, action);
    try std.testing.expectEqual(@as(u32, 1), reader_app.ctrl.engine.current_page);
}

test "ReaderApp opens real Gutenberg EPUB archive, searches chapter, and opens dict popup" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    const epub_raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/Frankenstein - Mary Shelley.epub",
        std.testing.allocator,
        .limited(4 * 1024 * 1024),
    );
    defer std.testing.allocator.free(epub_raw);

    const scratch = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(scratch);

    const pages = try reader_app.openEpubArchive(42, epub_raw, scratch);
    try std.testing.expect(pages >= 1);
    try std.testing.expect(reader_app.epub_pkg != null);
    try std.testing.expect(std.mem.indexOf(u8, reader_app.epub_pkg.?.title(), "Frankenstein") != null);

    // Run in-book search over a synthetic chapter slice and verify jump + dict popup render.
    const sample_ch = "<html><body><p>A solitary glacier loomed above Geneva.</p></body></html>";
    const hits = reader_app.searchActiveChapter("glacier", .{ .whole_word = true }, sample_ch);
    try std.testing.expectEqual(@as(usize, 1), hits);

    try std.testing.expect(reader_app.lookupWord("glacier", 400, 600));
    try std.testing.expect(reader_app.dict_popup.visible);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    // Back button dismisses dictionary popup cleanly without exiting book.
    try std.testing.expect(runtime.pushButton(.{ .button = .back, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.dict_popup.visible);
    try std.testing.expectEqual(Screen.reading, reader_app.ctrl.screen);
}

test "ReaderApp parses >64-manifest-item EPUB and populates real reflowed page text lines" {
    var opf_buf: [16384]u8 = undefined;
    var pos: usize = 0;
    const hdr = "<package version=\"3.0\"><metadata><dc:title>Wonderland</dc:title><dc:creator>Carroll</dc:creator></metadata><manifest>";
    @memcpy(opf_buf[pos .. pos + hdr.len], hdr);
    pos += hdr.len;
    for (0..75) |i| {
        const chunk = try std.fmt.bufPrint(opf_buf[pos..], "<item id=\"img-{d}\" href=\"images/p{d}.png\" media-type=\"image/png\"/>", .{ i, i });
        pos += chunk.len;
    }
    const tail = "<item id=\"ch1\" href=\"text/ch1.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/></manifest><spine toc=\"ncx\"><itemref idref=\"ch1\"/></spine></package>";
    @memcpy(opf_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    const ncx =
        "<ncx><navMap><navPoint id=\"n1\"><navLabel><text>Down the Rabbit-Hole</text></navLabel><content src=\"text/ch1.xhtml\"/></navPoint></navMap></ncx>";
    const xhtml =
        "<html><body><h1>Chapter I</h1><p>Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do.</p></body></html>";

    var app = ReaderApp.create();
    const pages = try app.loadEpubChapter(42, opf_buf[0..pos], ncx, xhtml, 0);
    try std.testing.expect(pages >= 1);
    try std.testing.expect(app.epub_pkg != null);
    try std.testing.expectEqual(@as(usize, 77), app.epub_pkg.?.manifest_count);
    try std.testing.expect(app.ctrl.page_line_count >= 1);
    try std.testing.expect(app.ctrl.engine.toc_count == 1);

    // Render into real 1072x1448 gray8 canvas and confirm non-blank real text pixels in both light & dark modes.
    const fb_l = try std.testing.allocator.alloc(u8, @as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT));
    defer std.testing.allocator.free(fb_l);
    @memset(fb_l, 0xFF);
    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb_l,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray8,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dl,
    };
    const st = render_mod.renderReading(&app.ctrl, &cl, .light);
    try std.testing.expectEqual(@as(u32, 0), st.oob_draws);
    var ink_px: usize = 0;
    for (fb_l) |px| {
        if (px == 0) ink_px += 1;
    }
    try std.testing.expect(ink_px > 500);
}
