//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Top-level E-Reader application controller coordinating the book shelf,
//! document reader state machine, annotations, offline Ethos-U55 translation
//! overlay, OPDS/LAN/KOSync/USB-MSC sync, and reader settings.

const std = @import("std");
const settings_mod = @import("settings.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const annotations_mod = @import("annotations.zig");
const translate_mod = @import("translate_overlay.zig");
const sync_mod = @import("sync.zig");

pub const ReaderSettings = settings_mod.ReaderSettings;
pub const LibraryShelf = library_mod.LibraryShelf;
pub const BookFormat = library_mod.BookFormat;
pub const ReaderEngine = reader_mod.ReaderEngine;
pub const DocumentFormat = reader_mod.DocumentFormat;
pub const RefreshHint = reader_mod.RefreshHint;
pub const HardwareButton = reader_mod.HardwareButton;
pub const SwipeDirection = reader_mod.SwipeDirection;
pub const ReaderAction = reader_mod.ReaderAction;
pub const SavedPosition = reader_mod.SavedPosition;
pub const AnnotationManager = annotations_mod.AnnotationManager;
pub const HighlightColor = annotations_mod.HighlightColor;
pub const TranslateOverlay = translate_mod.TranslateOverlay;
pub const OverlayStatus = translate_mod.OverlayStatus;
pub const SyncManager = sync_mod.SyncManager;
pub const ProgressSnapshot = sync_mod.ProgressSnapshot;
pub const SyncAction = sync_mod.SyncAction;
pub const UserConflictChoice = sync_mod.UserConflictChoice;

pub const MAX_SAVED_POSITIONS: usize = library_mod.MAX_BOOKS;

pub const Screen = enum(u8) {
    library = 0,
    reading = 1,
    toc = 2,
    annotations = 3,
    sync = 4,
    settings = 5,
    kosync_conflict = 6,
};

pub const ControllerError = error{
    BookNotFound,
    NoBookOpen,
    LibraryLockedByUsb,
    NoPendingConflict,
};

pub const ReaderController = struct {
    screen: Screen = .library,
    settings: ReaderSettings = ReaderSettings.defaults(),
    shelf: LibraryShelf = LibraryShelf.init(),
    engine: ReaderEngine = ReaderEngine.init(),
    annotations: AnnotationManager = AnnotationManager.init(),
    translate: TranslateOverlay = TranslateOverlay.init(null),
    sync: SyncManager = SyncManager.init(),

    saved_positions: [MAX_SAVED_POSITIONS]SavedPosition = @splat(.{}),
    saved_position_count: usize = 0,

    needs_redraw: bool = true,
    pending_refresh: RefreshHint = .gc16_full,
    frontlight_dirty: bool = true,
    cadence_dirty: bool = true,
    settings_dirty: bool = false,
    now_ts: u64 = 0,

    pub fn init() ReaderController {
        return .{};
    }

    pub fn setClockSec(self: *ReaderController, ts_sec: u64) void {
        self.now_ts = ts_sec;
    }

    pub fn setViewport(self: *ReaderController, width: u16, height: u16) void {
        self.engine.viewport_w = @max(width, 1);
        self.engine.viewport_h = @max(height, 1);
    }

    pub fn navigate(self: *ReaderController, next_screen: Screen) void {
        if (self.screen != next_screen) {
            self.screen = next_screen;
            self.markDirty(.gc16_full);
        }
    }

    pub fn openBookById(self: *ReaderController, book_id: u32) ControllerError!void {
        if (self.sync.usb_msc.isLibraryWriteLocked()) return error.LibraryLockedByUsb;
        const book = self.shelf.findBook(book_id) orelse return error.BookNotFound;

        const prev_pos = self.findSavedPosition(book_id);
        self.engine.openBook(.{
            .book_id = book.id,
            .format = mapBookFormat(book.format),
            .total_pages = book.total_pages,
            .rtl_override = book.rtl_override,
            .resume_pos = prev_pos,
        }, self.settings);

        self.screen = .reading;
        _ = self.translate.onPageChanged(book.id, self.engine.current_page);
        self.markDirty(.gc16_full);
    }

    pub fn closeCurrentBook(self: *ReaderController) void {
        if (self.engine.closeBook(self.now_ts)) |pos| {
            self.persistPosition(pos);
        }
        self.translate.onSuspend();
        self.screen = .library;
        self.markDirty(.gc16_full);
    }

    pub fn handleTap(self: *ReaderController, x: u16, y: u16) bool {
        switch (self.screen) {
            .reading => {
                if (self.translate.tapBubbleAt(x, y) != null) {
                    self.markDirty(.du_fast);
                    return true;
                }
                const action = self.engine.handleTap(x, y, self.settings);
                self.afterReaderAction(action);
                return action != .none;
            },
            .library => {
                return self.handleLibraryTap(x, y);
            },
            .toc => {
                const row: usize = y / 72;
                if (row < self.engine.toc_count) {
                    _ = self.engine.jumpToToc(row) catch return false;
                    self.screen = .reading;
                    self.afterReaderAction(.page_changed);
                    return true;
                }
                return false;
            },
            .kosync_conflict => {
                const choice: UserConflictChoice = if (x < self.engine.viewport_w / 2)
                    .keep_local
                else
                    .use_remote;
                _ = self.resolveKosyncConflict(choice) catch return false;
                return true;
            },
            else => {
                self.markDirty(.du_fast);
                return true;
            },
        }
    }

    pub fn handleDoubleTap(self: *ReaderController, x: u16, y: u16) bool {
        if (self.screen != .reading) return false;
        const action = self.engine.handleDoubleTap(x, y);
        self.afterReaderAction(action);
        return action != .none;
    }

    pub fn handleSwipe(self: *ReaderController, dir: SwipeDirection) bool {
        if (self.screen != .reading) return false;
        const action = self.engine.handleSwipe(dir, self.settings);
        self.afterReaderAction(action);
        return action != .none;
    }

    pub fn handlePinch(self: *ReaderController, scale_permille: u16) bool {
        if (self.screen != .reading or !self.engine.book_open) return false;
        const target_pct: u16 = @intCast(std.math.clamp(
            (@as(u32, self.engine.zoom.scale_pct) * @as(u32, @max(scale_permille, 100))) / 1000,
            reader_mod.MIN_ZOOM_PCT,
            reader_mod.MAX_ZOOM_PCT,
        ));
        self.engine.zoom.setScale(target_pct, self.engine.viewport_w, self.engine.viewport_h);
        self.markDirty(.du_fast);
        return true;
    }

    pub fn handleButton(self: *ReaderController, btn: HardwareButton) bool {
        switch (self.screen) {
            .reading => {
                const action = self.engine.handleHardwareButton(btn, self.settings);
                if (action == .translate_toggled) {
                    _ = self.translate.toggle(self.engine.book_id, self.engine.current_page);
                    self.markDirty(.du_fast);
                    return true;
                }
                if (action == .exit_to_library) {
                    self.closeCurrentBook();
                    return true;
                }
                self.afterReaderAction(action);
                return action != .none;
            },
            .toc, .annotations, .sync, .settings => {
                if (btn == .back) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                return false;
            },
            .kosync_conflict => {
                if (btn == .back) {
                    _ = self.resolveKosyncConflict(.keep_local) catch {};
                    return true;
                }
                return false;
            },
            .library => {
                if (btn == .page_next) {
                    self.shelf.page_index +|= 1;
                    self.markDirty(.du_fast);
                    return true;
                }
                if (btn == .page_prev and self.shelf.page_index > 0) {
                    self.shelf.page_index -= 1;
                    self.markDirty(.du_fast);
                    return true;
                }
                return false;
            },
        }
    }

    pub fn toggleCurrentPageBookmark(self: *ReaderController, label_text: []const u8) ControllerError!bool {
        if (!self.engine.book_open) return error.NoBookOpen;
        const added = self.annotations.toggleBookmark(
            self.engine.book_id,
            self.engine.current_chapter,
            self.engine.current_page,
            label_text,
            self.now_ts,
        ) catch return error.NoBookOpen;
        self.markDirty(.du_fast);
        return added;
    }

    pub fn toggleTranslateOverlay(self: *ReaderController) OverlayStatus {
        const st = self.translate.toggle(self.engine.book_id, self.engine.current_page);
        self.markDirty(.du_fast);
        return st;
    }

    /// Reconciles remote KOSync position against local state; opens conflict modal if needed.
    pub fn applyRemoteKosync(self: *ReaderController, remote: ProgressSnapshot) SyncAction {
        const local_pos = self.findSavedPosition(remote.book_id) orelse SavedPosition{
            .book_id = remote.book_id,
        };
        const local = ProgressSnapshot.make(
            remote.book_id,
            remote.docHash(),
            local_pos.page_index,
            local_pos.progress_permille,
            local_pos.timestamp_s,
            "ereader",
        );
        const res = self.sync.kosync.reconcile(local, remote);
        switch (res.action) {
            .pull_remote => self.applyWinningSnapshot(res.winner),
            .conflict_pending => {
                self.screen = .kosync_conflict;
                self.markDirty(.gc16_full);
            },
            .in_sync, .push_local => {},
        }
        return res.action;
    }

    pub fn resolveKosyncConflict(self: *ReaderController, choice: UserConflictChoice) ControllerError!SyncAction {
        const res = self.sync.kosync.resolvePendingConflict(choice) catch return error.NoPendingConflict;
        if (res.action == .pull_remote) {
            self.applyWinningSnapshot(res.winner);
        }
        self.screen = if (self.engine.book_open) .reading else .library;
        self.markDirty(.gc16_full);
        return res.action;
    }

    pub fn updateFrontlightPreset(self: *ReaderController, preset: settings_mod.FrontlightPreset) void {
        self.settings.frontlight.applyPreset(preset);
        self.frontlight_dirty = true;
        self.settings_dirty = true;
        self.markDirty(.du_fast);
    }

    pub fn updateGc16Cadence(self: *ReaderController, cadence: u8) void {
        self.settings.setGc16Cadence(cadence);
        self.cadence_dirty = true;
        self.settings_dirty = true;
    }

    /// Periodic tick for polling offline Ethos-U55 translation and USB-MSC rescans.
    pub fn onTick(self: *ReaderController, dt_ms: u32) void {
        _ = dt_ms;
        const prev_ov = self.translate.status;
        if (prev_ov == .detecting_bubbles or prev_ov == .translating) {
            const next_ov = self.translate.poll();
            if (next_ov != prev_ov) {
                self.markDirty(if (next_ov == .ready) .gc16_full else .du_fast);
            }
        }
        if (self.sync.usb_msc.state == .unmounted_needs_rescan) {
            if (self.sync.usb_msc.runPendingRescan() catch false) {
                self.markDirty(.gc16_full);
            }
        }
    }

    pub fn onSuspend(self: *ReaderController) void {
        if (self.engine.book_open and self.engine.progress_dirty) {
            const pos = self.engine.capturePosition(self.now_ts);
            self.persistPosition(pos);
            self.engine.markProgressSaved();
        }
        self.translate.onSuspend();
        self.sync.onSuspend();
    }

    pub fn onResume(self: *ReaderController) void {
        self.frontlight_dirty = true;
        self.cadence_dirty = true;
        if (self.screen == .reading and self.engine.book_open and self.translate.enabled and self.translate.status == .idle) {
            _ = self.translate.requestPage(self.engine.book_id, self.engine.current_page);
        }
        self.markDirty(.gc16_full);
    }

    pub fn takePendingRefresh(self: *ReaderController) RefreshHint {
        if (!self.needs_redraw) return .none;
        const hint = self.pending_refresh;
        self.needs_redraw = false;
        self.pending_refresh = .none;
        return hint;
    }

    pub fn findSavedPosition(self: *const ReaderController, book_id: u32) ?SavedPosition {
        for (self.saved_positions[0..self.saved_position_count]) |pos| {
            if (pos.book_id == book_id) return pos;
        }
        return null;
    }

    fn afterReaderAction(self: *ReaderController, action: ReaderAction) void {
        if (action == .none) return;
        if (self.engine.progress_dirty) {
            const pos = self.engine.capturePosition(self.now_ts);
            self.persistPosition(pos);
            self.engine.markProgressSaved();
        }
        if (action == .page_changed) {
            _ = self.translate.onPageChanged(self.engine.book_id, self.engine.current_page);
        }
        self.markDirty(self.engine.last_refresh_hint);
    }

    fn handleLibraryTap(self: *ReaderController, x: u16, y: u16) bool {
        if (self.shelf.book_count == 0) return false;
        var indices: [library_mod.MAX_BOOKS]usize = undefined;
        const visible = self.shelf.queryShelf("", &indices);
        if (visible == 0) return false;

        const metrics = self.shelf.layoutMetrics(self.engine.viewport_w, self.engine.viewport_h);
        const col: usize = @min(x / @max(metrics.cell_width_px, 1), metrics.columns - 1);
        const row: usize = y / @max(metrics.cell_height_px, 1);
        const page_off = std.math.mul(usize, self.shelf.page_index, metrics.items_per_page) catch return false;
        const row_off = std.math.mul(usize, row, metrics.columns) catch return false;
        const slot = std.math.add(usize, page_off, row_off +| col) catch return false;
        if (slot >= visible) return false;

        const book_id = self.shelf.books[indices[slot]].id;
        self.openBookById(book_id) catch return false;
        return true;
    }

    fn persistPosition(self: *ReaderController, pos: SavedPosition) void {
        _ = self.shelf.updateProgress(pos.book_id, pos.page_index, self.engine.total_pages, pos.timestamp_s) catch {};
        var updated = false;
        for (self.saved_positions[0..self.saved_position_count]) |*slot| {
            if (slot.book_id == pos.book_id) {
                slot.* = pos;
                updated = true;
                break;
            }
        }
        if (!updated and self.saved_position_count < MAX_SAVED_POSITIONS) {
            self.saved_positions[self.saved_position_count] = pos;
            self.saved_position_count += 1;
        }

        const snap = ProgressSnapshot.make(
            pos.book_id,
            "",
            pos.page_index,
            pos.progress_permille,
            pos.timestamp_s,
            "ereader",
        );
        self.sync.kosync.enqueueLocalProgress(snap) catch {};
    }

    fn applyWinningSnapshot(self: *ReaderController, win: ProgressSnapshot) void {
        const total = if (self.shelf.findBook(win.book_id)) |b| b.total_pages else self.engine.total_pages;
        _ = self.shelf.updateProgress(win.book_id, win.page_index, total, win.timestamp_s) catch {};
        if (self.engine.book_open and self.engine.book_id == win.book_id) {
            _ = self.engine.jumpToPage(
                @min(win.page_index, self.engine.total_pages - 1),
                false,
                self.settings,
            ) catch {};
        }
        const pos = SavedPosition{
            .book_id = win.book_id,
            .page_index = win.page_index,
            .progress_permille = win.progress_permille,
            .timestamp_s = win.timestamp_s,
        };
        var found = false;
        for (self.saved_positions[0..self.saved_position_count]) |*slot| {
            if (slot.book_id == pos.book_id) {
                slot.* = pos;
                found = true;
                break;
            }
        }
        if (!found and self.saved_position_count < MAX_SAVED_POSITIONS) {
            self.saved_positions[self.saved_position_count] = pos;
            self.saved_position_count += 1;
        }
        self.markDirty(.gc16_full);
    }

    fn markDirty(self: *ReaderController, hint: RefreshHint) void {
        self.needs_redraw = true;
        if (@backingInt(hint) > @backingInt(self.pending_refresh)) {
            self.pending_refresh = hint;
        }
    }
};

fn mapBookFormat(fmt: BookFormat) DocumentFormat {
    return switch (fmt) {
        .epub => .epub,
        .cbz => .cbz,
        .cbr => .cbr,
        .manga => .manga,
        .longstrip => .longstrip,
        .pdf => .pdf,
        .txt => .txt,
    };
}

test "controller end-to-end shelf open, turn pages, bookmark, suspend, and resume" {
    var ctrl = ReaderController.init();
    ctrl.setClockSec(2000);
    _ = try ctrl.shelf.addBook(.{
        .id = 101,
        .title = "Berserk Vol 1",
        .author = "Kentaro Miura",
        .format = .manga,
        .total_pages = 220,
    });

    try ctrl.openBookById(101);
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expect(ctrl.engine.rtl_active);

    // RTL manga left-tap advances to page 1 and persists to shelf + KOSync queue.
    try std.testing.expect(ctrl.handleTap(120, 700));
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);
    try std.testing.expectEqual(@as(u32, 1), ctrl.shelf.findBook(101).?.current_page);
    try std.testing.expectEqual(@as(usize, 1), ctrl.sync.kosync.dirty_count);

    // Bookmark current page.
    try std.testing.expect(try ctrl.toggleCurrentPageBookmark("Opening panel"));
    try std.testing.expect(ctrl.annotations.isPageBookmarked(101, 1));

    // Close and reopen restores page 1.
    ctrl.setClockSec(2050);
    ctrl.closeCurrentBook();
    try std.testing.expectEqual(Screen.library, ctrl.screen);

    try ctrl.openBookById(101);
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);
}

test "controller KOSync conflict modal and USB-MSC write lock" {
    var ctrl = ReaderController.init();
    ctrl.sync.kosync.policy = .ask_user;
    _ = try ctrl.shelf.addBook(.{ .id = 5, .title = "Dune", .format = .epub, .total_pages = 400 });

    // USB host mount blocks opening books until ejected.
    ctrl.sync.usb_msc.onHostMount();
    try std.testing.expectError(error.LibraryLockedByUsb, ctrl.openBookById(5));
    ctrl.sync.usb_msc.onHostEject();
    ctrl.onTick(16);
    try std.testing.expectEqual(sync_mod.UsbMscState.ready, ctrl.sync.usb_msc.state);

    try ctrl.openBookById(5);
    const remote = ProgressSnapshot.make(5, "hash5", 120, 300, 3000, "phone");
    try std.testing.expectEqual(SyncAction.conflict_pending, ctrl.applyRemoteKosync(remote));
    try std.testing.expectEqual(Screen.kosync_conflict, ctrl.screen);

    // Tap right half accepts remote progress.
    try std.testing.expect(ctrl.handleTap(900, 700));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 120), ctrl.engine.current_page);
}

test "controller grid tap, TOC tap, pinch zoom, and NPU tick/suspend/resume" {
    const MockNpu = struct {
        polls: u8 = 0,
        cancels: u8 = 0,
        fn avail(_: *anyopaque, _: translate_mod.Language, _: translate_mod.Language) translate_mod.NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: translate_mod.TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.polls = 0;
            return true;
        }
        fn poll(ctx: *anyopaque, out: []translate_mod.TranslatedBubble) translate_mod.PollOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.polls += 1;
            out[0] = TranslateOverlay.makeBubble(1, .{ .x = 50, .y = 50, .w = 100, .h = 80 }, "Hi", "Hello", 90, false);
            return .{ .completed = 1 };
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancels += 1;
        }
    };

    var npu = MockNpu{};
    var ctrl = ReaderController.init();
    ctrl.translate.setBackend(.{
        .ctx = &npu,
        .availability_fn = MockNpu.avail,
        .submit_fn = MockNpu.submit,
        .poll_fn = MockNpu.poll,
        .cancel_fn = MockNpu.cancel,
    });
    _ = try ctrl.shelf.addBook(.{ .id = 77, .title = "Tap Open", .format = .cbz, .total_pages = 40 });

    // Library tap on first grid cell opens book 77.
    try std.testing.expect(ctrl.handleTap(80, 80));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 77), ctrl.engine.book_id);

    // TOC navigation via screen tap.
    try ctrl.engine.addTocEntry("Ch 1", 0, 0, 0);
    try ctrl.engine.addTocEntry("Ch 2", 1, 20, 0);
    ctrl.navigate(.toc);
    try std.testing.expect(ctrl.handleTap(200, 80));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 20), ctrl.engine.current_page);

    // Pinch zoom and double-tap reset.
    try std.testing.expect(ctrl.handlePinch(1500));
    try std.testing.expectEqual(@as(u16, 150), ctrl.engine.zoom.scale_pct);
    try std.testing.expect(ctrl.handleDoubleTap(400, 400));
    try std.testing.expect(!ctrl.engine.zoom.isZoomed());

    // NPU translate toggle + tick -> ready.
    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ctrl.toggleTranslateOverlay());
    ctrl.onTick(16);
    try std.testing.expectEqual(OverlayStatus.ready, ctrl.translate.status);
    try std.testing.expectEqual(@as(usize, 1), ctrl.translate.bubble_count);

    // Settings updates mark hardware flags dirty.
    ctrl.frontlight_dirty = false;
    ctrl.cadence_dirty = false;
    ctrl.updateFrontlightPreset(.night_amber);
    ctrl.updateGc16Cadence(8);
    try std.testing.expect(ctrl.frontlight_dirty);
    try std.testing.expect(ctrl.cadence_dirty);

    // Suspend & resume clean lifecycle.
    ctrl.onSuspend();
    ctrl.onResume();
    try std.testing.expectEqual(RefreshHint.gc16_full, ctrl.takePendingRefresh());
    try std.testing.expectEqual(RefreshHint.none, ctrl.takePendingRefresh());
}
