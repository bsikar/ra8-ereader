//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime `fw_os` UI primitives (`ListView`, `GridView`, `ModalDialog`,
//! `ToastQueue`, `VirtualKeyboard` for search query & 6-digit LAN PIN entry)
//! and `fw_os.StateStore` persistence (namespace `0x50`) for E-Reader theme,
//! typography, margins, RTL default, reading position, and `ReadingStats`
//! CRC-32 snapshot. Zero heap allocation, Cortex-M85 freestanding safe.

const std = @import("std");
const default_fw_os = @import("fw_os");
const app_mod = @import("app.zig");
const controller_mod = @import("controller.zig");
const settings_mod = @import("settings.zig");
const reader_mod = @import("reader.zig");
const stats_mod = @import("stats.zig");
const sync_mod = @import("sync.zig");

pub const NAMESPACE_READER: u8 = 0x50;
pub const LOCAL_SETTINGS_BLOB: u8 = 0x01;
pub const LOCAL_POSITION_BLOB: u8 = 0x02;
pub const LOCAL_THEME_DARK: u8 = 0x03;
pub const LOCAL_STATS_META: u8 = 0x10;
pub const LOCAL_STATS_CHUNK_BASE: u8 = 0x11;
pub const MAX_STATS_CHUNKS: usize = 8;
pub const POSITION_BLOB_LEN: usize = 24;

pub const KeyboardPurpose = enum(u8) {
    none = 0,
    search_query = 1,
    lan_drop_pin = 2,
};

pub const ModalPurpose = enum(u8) {
    none = 0,
    kosync_conflict = 1,
    usb_eject_notice = 2,
};

pub fn OsWiring(comptime fw_os: type) type {
    return struct {
        pub const StateKey = fw_os.state_store_mod.StateKey;
        pub const StateStore = fw_os.state_store_mod.StateStore;
        pub const Theme = fw_os.ui.Theme;
        pub const ListView = fw_os.ui.ListView;
        pub const GridView = fw_os.ui.GridView;
        pub const ModalDialog = fw_os.ui.ModalDialog;
        pub const ToastQueue = fw_os.ui.ToastQueue;
        pub const VirtualKeyboard = fw_os.ui.VirtualKeyboard;

        pub const KEY_SETTINGS_BLOB: u16 = StateKey.appKey(NAMESPACE_READER, LOCAL_SETTINGS_BLOB);
        pub const KEY_POSITION_BLOB: u16 = StateKey.appKey(NAMESPACE_READER, LOCAL_POSITION_BLOB);
        pub const KEY_THEME_DARK: u16 = StateKey.appKey(NAMESPACE_READER, LOCAL_THEME_DARK);
        pub const KEY_STATS_META: u16 = StateKey.appKey(NAMESPACE_READER, LOCAL_STATS_META);

        pub const Shell = struct {
            shelf_grid: GridView = .{ .columns = 3, .cell_height = 320 },
            shelf_list: ListView = .{ .row_height = 112 },
            modal: ModalDialog = .{},
            modal_purpose: ModalPurpose = .none,
            toasts: ToastQueue = .{},
            keyboard: VirtualKeyboard = .{},
            keyboard_purpose: KeyboardPurpose = .none,
            last_search_buf: [64]u8 = @splat(0),
            last_search_len: u8 = 0,

            pub fn init() Shell {
                return .{};
            }

            pub fn lastSearchQuery(self: *const Shell) []const u8 {
                return self.last_search_buf[0..self.last_search_len];
            }

            pub fn syncShelfViews(self: *Shell, shelf_count: usize, viewport: fw_os.Rect) void {
                self.shelf_grid.item_count = shelf_count;
                self.shelf_grid.clampScroll(viewport);
                self.shelf_list.item_count = shelf_count;
                self.shelf_list.clampScroll(viewport);
            }

            pub fn hitTestShelf(self: *const Shell, app: *const app_mod.ReaderApp, viewport: fw_os.Rect, x: u16, y: u16) ?usize {
                return if (app.ctrl.shelf.view_mode == .grid)
                    self.shelf_grid.hitTest(viewport, x, y)
                else
                    self.shelf_list.hitTest(viewport, x, y);
            }

            pub fn openSearchKeyboard(self: *Shell, initial: []const u8) void {
                self.keyboard_purpose = .search_query;
                self.keyboard.openFor("Search", initial, .{
                    .max_len = 64,
                    .password_mask = false,
                    .validator = null,
                });
            }

            pub fn openLanPinKeyboard(self: *Shell) void {
                self.keyboard_purpose = .lan_drop_pin;
                self.keyboard.openFor("LAN 6-Digit PIN", "", .{
                    .max_len = 6,
                    .password_mask = false,
                    .validator = validateSixDigitPin,
                });
            }

            pub fn openKosyncConflictModal(self: *Shell, local_page: u32, remote_page: u32) void {
                var body_buf: [128]u8 = undefined;
                const body = std.fmt.bufPrint(&body_buf, "Local p.{d} vs Remote p.{d}", .{
                    @as(u64, local_page) + 1,
                    @as(u64, remote_page) + 1,
                }) catch "Progress differs across devices";
                const opts = [_][]const u8{ "Keep Local", "Use Remote" };
                self.modal.openChoice("KOSync Conflict", body, &opts);
                self.modal_purpose = .kosync_conflict;
            }

            pub fn pushToast(self: *Shell, msg: []const u8, duration_ms: u32) bool {
                return self.toasts.push(msg, duration_ms);
            }

            /// Handles virtual keyboard submit/cancel and wires results into `ReaderApp`.
            pub fn handleKeyboardEvent(self: *Shell, app: *app_mod.ReaderApp, ev: fw_os.ui.KeyboardEvent) bool {
                switch (ev) {
                    .submitted => {
                        const entered = self.keyboard.text();
                        switch (self.keyboard_purpose) {
                            .search_query => {
                                const n = @min(entered.len, self.last_search_buf.len);
                                @memcpy(self.last_search_buf[0..n], entered[0..n]);
                                self.last_search_len = @intCast(n);
                                _ = self.toasts.push("Search updated", 2000);
                            },
                            .lan_drop_pin => {
                                if (std.fmt.parseInt(u32, entered, 10)) |pin| {
                                    app.ctrl.sync.lan_drop.start(app.ctrl.sync.lan_drop.port, pin);
                                    app.lan_rx.resetSession(pin);
                                    _ = self.toasts.push("LAN Drop PIN set", 2000);
                                } else |_| {
                                    _ = self.toasts.push("Invalid PIN", 2000);
                                }
                            },
                            .none => {},
                        }
                        self.keyboard.close();
                        self.keyboard_purpose = .none;
                        app.ctrl.needs_redraw = true;
                        return true;
                    },
                    .cancelled => {
                        self.keyboard.close();
                        self.keyboard_purpose = .none;
                        app.ctrl.needs_redraw = true;
                        return true;
                    },
                    .changed, .invalid_input => {
                        app.ctrl.needs_redraw = true;
                        return true;
                    },
                    .none => return false,
                }
            }

            /// Routes a `ModalDialog` choice result cleanly into `ReaderApp`.
            pub fn handleModalResult(self: *Shell, app: *app_mod.ReaderApp, res: fw_os.ui.ModalResult) bool {
                switch (res) {
                    .none => return false,
                    .choice => |idx| {
                        if (self.modal_purpose == .kosync_conflict) {
                            const choice: sync_mod.UserConflictChoice = if (idx == 0) .keep_local else .use_remote;
                            _ = app.ctrl.resolveKosyncConflict(choice) catch {};
                            _ = self.toasts.push(if (idx == 0) "Kept local page" else "Synced remote page", 2000);
                        }
                        self.modal_purpose = .none;
                        app.ctrl.needs_redraw = true;
                        return true;
                    },
                    .ok => {
                        self.modal_purpose = .none;
                        app.ctrl.needs_redraw = true;
                        return true;
                    },
                    .cancel => {
                        if (self.modal_purpose == .kosync_conflict) {
                            _ = app.ctrl.resolveKosyncConflict(.keep_local) catch {};
                        }
                        self.modal_purpose = .none;
                        app.ctrl.needs_redraw = true;
                        return true;
                    },
                }
            }

            pub fn tick(self: *Shell, dt_ms: u32) bool {
                return self.toasts.tick(dt_ms);
            }

            /// Renders active `fw_os.ui` overlays (scrollbars, modal, keyboard, toast).
            pub fn renderOverlays(self: *const Shell, app: *const app_mod.ReaderApp, canvas: *fw_os.Canvas) fw_os.RefreshMode {
                const theme = if (app.theme == .dark) Theme.dark() else Theme.light();
                const vp = canvas.bounds();
                var mode: fw_os.RefreshMode = .none;

                if (app.ctrl.screen == .library) {
                    if (app.ctrl.shelf.view_mode == .grid) {
                        self.shelf_grid.renderScrollbar(canvas, vp, &theme);
                    } else {
                        self.shelf_list.renderScrollbar(canvas, vp, &theme);
                    }
                }
                if (self.modal.isOpen()) {
                    mode = mergeRefresh(mode, self.modal.render(canvas, &theme));
                }
                if (self.keyboard.isOpen()) {
                    mode = mergeRefresh(mode, self.keyboard.render(canvas, &theme));
                }
                if (self.toasts.current() != null) {
                    mode = mergeRefresh(mode, self.toasts.render(canvas, &theme));
                }
                return mode;
            }
        };

        /// Persists theme, typography/margins/RTL settings, reading position, and
        /// CRC-32 `ReadingStats` snapshot into `fw_os.StateStore` (namespace `0x50`).
        pub fn saveToStateStore(app: *const app_mod.ReaderApp, store: *StateStore) fw_os.Error!void {
            // 1. Theme & OS-shared keys.
            _ = try store.putBool(KEY_THEME_DARK, app.theme == .dark);
            _ = try store.putU32(StateKey.THEME_MODE, @backingInt(app.theme));
            _ = try store.putU32(StateKey.EPD_GC16_CADENCE, app.ctrl.settings.gc16_cadence);

            // 2. Full ReaderSettings CRC-32 blob (32 bytes <= 64).
            var set_buf: [settings_mod.ENCODED_LEN]u8 = undefined;
            const set_len = app.ctrl.settings.encode(&set_buf) catch return fw_os.Error.InvalidOperation;
            _ = try store.putBytes(KEY_SETTINGS_BLOB, set_buf[0..set_len]);

            // 3. Active or last-saved reading position (24 bytes <= 64).
            const pos_opt: ?reader_mod.SavedPosition = if (app.ctrl.engine.book_open)
                app.ctrl.engine.capturePosition(app.ctrl.now_ts)
            else if (app.ctrl.saved_position_count > 0)
                app.ctrl.saved_positions[app.ctrl.saved_position_count - 1]
            else
                null;

            if (pos_opt) |pos| {
                var pbuf: [POSITION_BLOB_LEN]u8 = undefined;
                encodePosition(pos, &pbuf);
                _ = try store.putBytes(KEY_POSITION_BLOB, &pbuf);
                _ = try store.putU32(StateKey.READER_LAST_BOOK, pos.book_id);
                _ = try store.putU32(StateKey.READER_LAST_PAGE, pos.page_index);
            }

            // 4. ReadingStats CRC-32 snapshot chunked across 64-byte StateStore values.
            var st_buf: [MAX_STATS_CHUNKS * fw_os.state_store_mod.MAX_VALUE_LEN]u8 = undefined;
            const st_len = app.stats.serialize(&st_buf) catch return fw_os.Error.BufferTooSmall;
            const max_val = fw_os.state_store_mod.MAX_VALUE_LEN;
            const chunk_count: usize = (st_len + max_val - 1) / max_val;
            if (chunk_count > MAX_STATS_CHUNKS) return fw_os.Error.BufferTooSmall;

            var meta: [4]u8 = undefined;
            std.mem.writeInt(u16, meta[0..2], @intCast(st_len), .little);
            meta[2] = @intCast(chunk_count);
            meta[3] = 0;
            _ = try store.putBytes(KEY_STATS_META, &meta);

            for (0..chunk_count) |ci| {
                const start = ci * max_val;
                const end = @min(start + max_val, st_len);
                const key = StateKey.appKey(NAMESPACE_READER, LOCAL_STATS_CHUNK_BASE + @as(u8, @intCast(ci)));
                _ = try store.putBytes(key, st_buf[start..end]);
            }
        }

        /// Restores persisted theme, typography/margins/RTL settings, reading position,
        /// and CRC-32 `ReadingStats` snapshot from `fw_os.StateStore`.
        pub fn loadFromStateStore(app: *app_mod.ReaderApp, store: *const StateStore) void {
            if (store.getBool(KEY_THEME_DARK)) |is_dark| {
                app.setThemeMode(if (is_dark) .dark else .light);
            }
            if (store.getBytes(KEY_SETTINGS_BLOB)) |raw| {
                if (settings_mod.ReaderSettings.decode(raw)) |decoded| {
                    app.ctrl.settings = decoded;
                    app.ctrl.frontlight_dirty = true;
                    app.ctrl.cadence_dirty = true;
                } else |_| {}
            }
            if (store.getBytes(KEY_POSITION_BLOB)) |raw| {
                if (raw.len == POSITION_BLOB_LEN) {
                    var pos = decodePosition(raw);
                    pos.progress_permille = @min(pos.progress_permille, 1000);
                    var updated = false;
                    for (app.ctrl.saved_positions[0..app.ctrl.saved_position_count]) |*slot| {
                        if (slot.book_id == pos.book_id) {
                            slot.* = pos;
                            updated = true;
                            break;
                        }
                    }
                    if (!updated) {
                        if (app.ctrl.saved_position_count < app.ctrl.saved_positions.len) {
                            app.ctrl.saved_positions[app.ctrl.saved_position_count] = pos;
                            app.ctrl.saved_position_count += 1;
                        } else {
                            app.ctrl.saved_positions[0] = pos;
                        }
                    }
                }
            }
            if (store.getBytes(KEY_STATS_META)) |meta| {
                if (meta.len == 4) {
                    const st_len: usize = std.mem.readInt(u16, meta[0..2], .little);
                    const chunk_count: usize = meta[2];
                    const max_val = fw_os.state_store_mod.MAX_VALUE_LEN;
                    if (chunk_count > 0 and chunk_count <= MAX_STATS_CHUNKS and st_len <= MAX_STATS_CHUNKS * max_val) {
                        var st_buf: [MAX_STATS_CHUNKS * fw_os.state_store_mod.MAX_VALUE_LEN]u8 = undefined;
                        var pos: usize = 0;
                        var ok = true;
                        for (0..chunk_count) |ci| {
                            const key = StateKey.appKey(NAMESPACE_READER, LOCAL_STATS_CHUNK_BASE + @as(u8, @intCast(ci)));
                            const chunk = store.getBytes(key) orelse {
                                ok = false;
                                break;
                            };
                            if (pos + chunk.len > st_buf.len) {
                                ok = false;
                                break;
                            }
                            @memcpy(st_buf[pos .. pos + chunk.len], chunk);
                            pos += chunk.len;
                        }
                        if (ok and pos == st_len) {
                            if (stats_mod.ReadingStats.deserialize(st_buf[0..st_len])) |restored| {
                                app.stats = restored;
                            } else |_| {}
                        }
                    }
                }
            }
        }
    };
}

pub const DefaultOsWiring = OsWiring(default_fw_os);

fn validateSixDigitPin(text: []const u8) bool {
    if (text.len != 6) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn encodePosition(pos: reader_mod.SavedPosition, out: *[POSITION_BLOB_LEN]u8) void {
    std.mem.writeInt(u32, out[0..4], pos.book_id, .little);
    std.mem.writeInt(u16, out[4..6], pos.chapter_index, .little);
    std.mem.writeInt(u16, out[6..8], pos.progress_permille, .little);
    std.mem.writeInt(u32, out[8..12], pos.page_index, .little);
    std.mem.writeInt(u32, out[12..16], pos.scroll_y_px, .little);
    std.mem.writeInt(u64, out[16..24], pos.timestamp_s, .little);
}

fn decodePosition(raw: []const u8) reader_mod.SavedPosition {
    return .{
        .book_id = std.mem.readInt(u32, raw[0..4], .little),
        .chapter_index = std.mem.readInt(u16, raw[4..6], .little),
        .progress_permille = std.mem.readInt(u16, raw[6..8], .little),
        .page_index = std.mem.readInt(u32, raw[8..12], .little),
        .scroll_y_px = std.mem.readInt(u32, raw[12..16], .little),
        .timestamp_s = std.mem.readInt(u64, raw[16..24], .little),
    };
}

fn mergeRefresh(a: default_fw_os.RefreshMode, b: default_fw_os.RefreshMode) default_fw_os.RefreshMode {
    return if (@backingInt(b) > @backingInt(a)) b else a;
}

test "OsWiring StateStore persistence round-trip across mount/commit in namespace 0x50" {
    const W = DefaultOsWiring;
    var mem = default_fw_os.state_store_mod.MemorySlotStorage{};
    var store = W.StateStore.init();

    var app = app_mod.ReaderApp.create();
    app.setThemeMode(.dark);
    app.ctrl.settings.font_family = .cjk_mincho;
    app.ctrl.settings.font_size_pt = 22;
    app.ctrl.settings.setUniformMargins(64);
    app.ctrl.settings.rtl_default = true;
    app.ctrl.settings.setGc16Cadence(8);
    app.ctrl.setClockSec(500 * 86400);

    _ = try app.ctrl.shelf.addBook(.{ .id = 77, .title = "Akira", .format = .manga, .total_pages = 200 });
    try app.ctrl.openBookById(77);
    _ = try app.ctrl.engine.jumpToPage(42, false, app.ctrl.settings);

    app.stats.setDailyGoalMinutes(25);
    app.stats.beginSession(77, 500 * 86400);
    app.stats.recordPageTurn(250, 500 * 86400 + 60);
    _ = app.stats.endSession(500 * 86400 + 60);

    try W.saveToStateStore(&app, &store);
    _ = try store.commit(mem.storage());

    // Remount fresh StateStore from dual-slot memory storage and restore into fresh ReaderApp!
    var store2 = W.StateStore.init();
    const report = store2.mount(mem.storage());
    try std.testing.expect(report.slot_a_valid or report.slot_b_valid);

    var restored = app_mod.ReaderApp.create();
    W.loadFromStateStore(&restored, &store2);

    try std.testing.expectEqual(app_mod.ThemeMode.dark, restored.theme);
    try std.testing.expectEqual(settings_mod.FontFamily.cjk_mincho, restored.ctrl.settings.font_family);
    try std.testing.expectEqual(@as(u8, 22), restored.ctrl.settings.font_size_pt);
    try std.testing.expectEqual(@as(u16, 64), restored.ctrl.settings.margins.left);
    try std.testing.expect(restored.ctrl.settings.rtl_default);
    try std.testing.expectEqual(@as(u32, 42), restored.ctrl.findSavedPosition(77).?.page_index);
    try std.testing.expectEqual(@as(u16, 25), restored.stats.daily_goal_minutes);
    try std.testing.expectEqual(@as(u64, 1), restored.stats.total_pages_read);
}

test "OsWiring UI primitives: GridView/ListView, VirtualKeyboard search+PIN, ModalDialog, ToastQueue" {
    const W = DefaultOsWiring;
    var app = app_mod.ReaderApp.create();
    var shell = W.Shell.init();
    const vp = default_fw_os.Rect.init(0, 0, default_fw_os.DISPLAY_WIDTH, default_fw_os.DISPLAY_HEIGHT);

    shell.syncShelfViews(12, vp);
    try std.testing.expect(shell.hitTestShelf(&app, vp, 80, 80) != null);

    // Search keyboard submission.
    shell.openSearchKeyboard("dun");
    try std.testing.expect(shell.keyboard.insertChar('e'));
    const sub_ev = shell.keyboard.submit();
    try std.testing.expect(shell.handleKeyboardEvent(&app, sub_ev));
    try std.testing.expectEqualStrings("dune", shell.lastSearchQuery());
    try std.testing.expect(shell.toasts.current() != null);

    // 6-digit PIN validator rejects short PIN and accepts valid 6 digits.
    shell.openLanPinKeyboard();
    for ("123") |c| _ = shell.keyboard.insertChar(c);
    try std.testing.expectEqual(default_fw_os.ui.KeyboardEvent.invalid_input, shell.keyboard.submit());
    for ("456") |c| _ = shell.keyboard.insertChar(c);
    try std.testing.expect(shell.handleKeyboardEvent(&app, shell.keyboard.submit()));
    try std.testing.expectEqual(@as(u32, 123456), app.ctrl.sync.lan_drop.pin_code);
    try std.testing.expectEqual(@as(u32, 123456), app.lan_rx.pin_code);

    // KOSync conflict modal routes choice to ReaderController.
    app.ctrl.sync.kosync.policy = .ask_user;
    _ = try app.ctrl.shelf.addBook(.{ .id = 5, .title = "Dune", .format = .epub, .total_pages = 300 });
    try app.ctrl.openBookById(5);
    _ = app.ctrl.applyRemoteKosync(sync_mod.ProgressSnapshot.make(5, "h5", 90, 300, 9999, "tablet"));
    shell.openKosyncConflictModal(0, 90);
    try std.testing.expect(shell.modal.isOpen());
    try std.testing.expect(shell.handleModalResult(&app, .{ .choice = 1 }));
    try std.testing.expectEqual(@as(u32, 90), app.ctrl.engine.current_page);

    // Render overlays onto real 1072x1448 canvas cleanly.
    const fb_len: usize = (@as(usize, default_fw_os.DISPLAY_WIDTH) * @as(usize, default_fw_os.DISPLAY_HEIGHT)) / 2;
    const fb = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb);
    var dirty = default_fw_os.DirtyTracker.init(default_fw_os.DISPLAY_WIDTH, default_fw_os.DISPLAY_HEIGHT, 16);
    var canvas = default_fw_os.Canvas{
        .pixels = fb,
        .fb_width = default_fw_os.DISPLAY_WIDTH,
        .fb_height = default_fw_os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &dirty,
    };
    _ = shell.renderOverlays(&app, &canvas);
    try std.testing.expect(shell.tick(2500));
}
