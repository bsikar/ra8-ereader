//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime hardware bridges wiring `libs/drivers/fw_drv_comms/` (`http_client` for
//! OPDS 1.2 Atom fetch + KOSync JSON GET/PUT, and `sdhi` hot-eject protection)
//! and `libs/drivers/fw_drv_sensors/` (`TT21100` tap/double-tap/swipe/pinch-zoom/
//! long-press gestures and `LIS2DTW12` 0/90/180/270 deg orientation layout)
//! directly into `ReaderApp`. Pure freestanding zero-heap Zig.

const std = @import("std");
const app_mod = @import("app.zig");
const sync_mod = @import("sync.zig");
const sync_proto_mod = @import("sync_protocol.zig");
const cbz_mod = @import("cbz_adapter.zig");
const settings_mod = @import("settings.zig");

pub const BridgeError = error{
    HttpStatusError,
    ResponseTooLarge,
};

pub const SdHotEjectOutcome = enum(u8) {
    unchanged = 0,
    ejected_locked = 1,
    remounted_rescan_queued = 2,
    remount_failed = 3,
};

pub const GestureOutcome = enum(u8) {
    ignored = 0,
    tapped = 1,
    zoom_toggled = 2,
    swiped = 3,
    pinch_zoomed = 4,
    dict_opened = 5,
    bookmarked = 6,
};

pub const OrientationLayout = struct {
    rotation_deg: u16,
    viewport_w: u16,
    viewport_h: u16,
    dual_spread_recommended: bool,
};

/// Comptime bridge connecting `fw_drv_comms` (`http_client` & `sdhi`) to E-Reader sync.
pub fn CommsBridge(comptime fw_drv_comms: type) type {
    return struct {
        pub const HttpClient = fw_drv_comms.HttpClient;
        pub const HttpError = fw_drv_comms.HttpError;

        /// Fetches an OPDS 1.2 Atom feed over `fw_drv_comms.HttpClient` and parses it zero-heap.
        pub fn fetchOpdsFeed(
            http: *HttpClient,
            host: []const u8,
            path: []const u8,
            auth_header: ?[]const u8,
            scratch_buf: []u8,
        ) (HttpError || sync_proto_mod.ProtocolError || BridgeError)!sync_proto_mod.OpdsFeed {
            const head = try http.sendFollowingRedirects(.{
                .method = .get,
                .host = host,
                .path = path,
                .authorization = auth_header,
            }, 3);
            if (head.status_code < 200 or head.status_code >= 300) return error.HttpStatusError;

            const body = try readFullBody(http, scratch_buf);
            return sync_proto_mod.parseOpdsAtomFeed(body);
        }

        /// Fetches a KOSync JSON progress document over `fw_drv_comms.HttpClient`.
        pub fn fetchKosyncProgress(
            http: *HttpClient,
            host: []const u8,
            path: []const u8,
            auth_header: ?[]const u8,
            scratch_buf: []u8,
        ) (HttpError || sync_proto_mod.ProtocolError || BridgeError)!sync_proto_mod.KosyncPayload {
            const head = try http.send(.{
                .method = .get,
                .host = host,
                .path = path,
                .authorization = auth_header,
            });
            if (head.status_code < 200 or head.status_code >= 300) return error.HttpStatusError;

            const body = try readFullBody(http, scratch_buf);
            return sync_proto_mod.decodeKosyncJson(body);
        }

        /// Encodes a local `ProgressSnapshot` as KOSync JSON and sends HTTP `PUT`.
        pub fn pushKosyncProgress(
            http: *HttpClient,
            host: []const u8,
            path: []const u8,
            auth_header: ?[]const u8,
            snap: sync_mod.ProgressSnapshot,
        ) (HttpError || sync_proto_mod.ProtocolError || BridgeError)!u16 {
            var body_buf: [256]u8 = undefined;
            const json_body = try sync_proto_mod.encodeKosyncJson(snap, &body_buf);

            const head = try http.send(.{
                .method = .put,
                .host = host,
                .path = path,
                .authorization = auth_header,
                .content_type = "application/json",
                .body = json_body,
            });
            if (head.status_code < 200 or head.status_code >= 300) return error.HttpStatusError;
            return head.status_code;
        }

        /// Polls `fw_drv_comms.SdhiBlockDevice` card-detect and hot-eject latch,
        /// protecting E-Reader library writes and queueing shelf rescan on re-insert.
        pub fn handleSdhiHotEject(
            comptime cache_slots: usize,
            sd: *fw_drv_comms.SdhiBlockDevice(cache_slots),
            app: *app_mod.ReaderApp,
        ) SdHotEjectOutcome {
            const present = sd.pollCardDetect();
            if (!present or sd.isHotEjectLatched()) {
                if (!app.ctrl.sync.usb_msc.isLibraryWriteLocked()) {
                    app.ctrl.onSuspend();
                    app.ctrl.sync.usb_msc.onHostMount();
                    return .ejected_locked;
                }
                return .unchanged;
            }

            if (app.ctrl.sync.usb_msc.isLibraryWriteLocked()) {
                sd.mount() catch return .remount_failed;
                app.ctrl.sync.usb_msc.onHostEject();
                return .remounted_rescan_queued;
            }
            return .unchanged;
        }

        fn readFullBody(http: *HttpClient, out: []u8) (HttpError || BridgeError)![]const u8 {
            var total: usize = 0;
            while (true) {
                if (total >= out.len) {
                    var probe: [1]u8 = undefined;
                    const extra = try http.readBody(&probe);
                    if (extra > 0) return error.ResponseTooLarge;
                    break;
                }
                const n = try http.readBody(out[total..]);
                if (n == 0) break;
                total += n;
            }
            return out[0..total];
        }
    };
}

/// Comptime bridge connecting `fw_drv_sensors` (`TT21100` gestures & `LIS2DTW12`
/// 0/90/180/270 deg orientation) directly to `ReaderApp`.
pub fn SensorsBridge(comptime fw_drv_sensors: type) type {
    return struct {
        pub const GestureEvent = fw_drv_sensors.tt21100.GestureEvent;
        pub const Orientation = fw_drv_sensors.accel.Orientation;

        /// Translates a `TT21100` hardware gesture into E-Reader page turn, zoom,
        /// or offline dictionary popup / bookmark action.
        pub fn routeTouchGesture(
            gesture: GestureEvent,
            app: *app_mod.ReaderApp,
            tapped_word: ?[]const u8,
        ) GestureOutcome {
            switch (gesture.kind) {
                .none, .palm_suppressed => return .ignored,
                .tap => {
                    if (app.dict_popup.visible) {
                        _ = app.dict_popup.handleTap(gesture.x, gesture.y);
                        app.ctrl.needs_redraw = true;
                        return .tapped;
                    }
                    _ = app.ctrl.handleTap(gesture.x, gesture.y);
                    return .tapped;
                },
                .double_tap => {
                    _ = app.ctrl.handleDoubleTap(gesture.x, gesture.y);
                    return .zoom_toggled;
                },
                .swipe_left => {
                    _ = app.ctrl.handleSwipe(.left);
                    return .swiped;
                },
                .swipe_right => {
                    _ = app.ctrl.handleSwipe(.right);
                    return .swiped;
                },
                .swipe_up => {
                    _ = app.ctrl.handleSwipe(.up);
                    return .swiped;
                },
                .swipe_down => {
                    _ = app.ctrl.handleSwipe(.down);
                    return .swiped;
                },
                .pinch_zoom => {
                    _ = app.ctrl.handlePinch(gesture.scale_permille);
                    return .pinch_zoomed;
                },
                .long_press => {
                    if (tapped_word) |w| {
                        _ = app.lookupWord(w, gesture.x, gesture.y);
                        return .dict_opened;
                    }
                    _ = app.ctrl.toggleCurrentPageBookmark("Long-Press Bookmark") catch return .ignored;
                    return .bookmarked;
                },
                .edge_swipe_top => {
                    app.ctrl.engine.hud_visible = true;
                    app.ctrl.needs_redraw = true;
                    return .swiped;
                },
                .edge_swipe_bottom => {
                    app.ctrl.engine.hud_visible = false;
                    app.ctrl.needs_redraw = true;
                    return .swiped;
                },
                .edge_swipe_left => {
                    _ = app.ctrl.handleSwipe(.right);
                    return .swiped;
                },
                .edge_swipe_right => {
                    _ = app.ctrl.handleSwipe(.left);
                    return .swiped;
                },
            }
        }

        /// Applies `LIS2DTW12` 0/90/180/270 deg orientation to E-Reader viewport
        /// dimensions and recommends dual-page manga spread in landscape modes.
        pub fn applyOrientation(
            orient: Orientation,
            app: *app_mod.ReaderApp,
            panel_w: u16,
            panel_h: u16,
        ) OrientationLayout {
            const deg = orient.rotationDeg();
            const is_landscape = (deg == 90 or deg == 270);
            const vp_w: u16 = if (is_landscape) panel_h else panel_w;
            const vp_h: u16 = if (is_landscape) panel_w else panel_h;

            app.ctrl.setViewport(vp_w, vp_h);
            app.cbz.setSpreadMode(if (is_landscape) .dual_auto else .single);
            app.ctrl.needs_redraw = true;
            app.ctrl.pending_refresh = .gc16_full;

            return .{
                .rotation_deg = deg,
                .viewport_w = vp_w,
                .viewport_h = vp_h,
                .dual_spread_recommended = is_landscape,
            };
        }
    };
}

test "CommsBridge and SensorsBridge comptime contract self-test with mock driver types" {
    const MockComms = struct {
        pub const HttpError = error{IoFailed};
        pub const Method = enum { get, put };
        pub const Header = struct { name: []const u8, value: []const u8 };
        pub const ByteRange = struct { start: u64, end: u64 };
        pub const Request = struct {
            method: Method = .get,
            host: []const u8,
            path: []const u8 = "/",
            headers: []const Header = &.{},
            range: ?ByteRange = null,
            authorization: ?[]const u8 = null,
            content_type: ?[]const u8 = null,
            body: []const u8 = "",
        };
        pub const ResponseHead = struct { status_code: u16 = 200 };
        pub const HttpClient = struct {
            payload: []const u8,
            pos: usize = 0,
            last_method: Method = .get,
            last_body_len: usize = 0,

            pub fn send(self: *HttpClient, req: Request) HttpError!ResponseHead {
                self.last_method = req.method;
                self.last_body_len = req.body.len;
                self.pos = 0;
                return .{ .status_code = 200 };
            }
            pub fn sendFollowingRedirects(self: *HttpClient, req: Request, _: u8) HttpError!ResponseHead {
                return self.send(req);
            }
            pub fn readBody(self: *HttpClient, out: []u8) HttpError!usize {
                if (self.pos >= self.payload.len) return 0;
                const n = @min(out.len, self.payload.len - self.pos);
                @memcpy(out[0..n], self.payload[self.pos .. self.pos + n]);
                self.pos += n;
                return n;
            }
        };
        pub fn SdhiBlockDevice(comptime _: usize) type {
            return struct {
                present: bool = true,
                latched: bool = false,
                mounted_calls: u32 = 0,
                pub fn pollCardDetect(self: *@This()) bool {
                    return self.present;
                }
                pub fn isHotEjectLatched(self: *const @This()) bool {
                    return self.latched;
                }
                pub fn mount(self: *@This()) error{IoFailed}!void {
                    self.latched = false;
                    self.mounted_calls += 1;
                }
            };
        }
    };

    const MockSensors = struct {
        pub const tt21100 = struct {
            pub const GestureKind = enum(u8) {
                none,
                tap,
                double_tap,
                long_press,
                pinch_zoom,
                edge_swipe_top,
                edge_swipe_bottom,
                edge_swipe_left,
                edge_swipe_right,
                swipe_left,
                swipe_right,
                swipe_up,
                swipe_down,
                palm_suppressed,
            };
            pub const GestureEvent = struct {
                kind: GestureKind = .none,
                x: u16 = 0,
                y: u16 = 0,
                dx: i16 = 0,
                dy: i16 = 0,
                scale_permille: u16 = 1000,
            };
        };
        pub const accel = struct {
            pub const Orientation = enum(u2) {
                portrait = 0,
                landscape_cw = 1,
                portrait_inv = 2,
                landscape_ccw = 3,
                pub fn rotationDeg(self: Orientation) u16 {
                    return switch (self) {
                        .portrait => 0,
                        .landscape_cw => 90,
                        .portrait_inv => 180,
                        .landscape_ccw => 270,
                    };
                }
            };
        };
    };

    const CB = CommsBridge(MockComms);
    const SB = SensorsBridge(MockSensors);

    // 1. OPDS Atom fetch
    var opds_http = MockComms.HttpClient{
        .payload = "<feed><title>Cloud Shelf</title><entry><title>Dune</title><link rel=\"http://opds-spec.org/acquisition\" href=\"/dune.epub\"/></entry></feed>",
    };
    var scratch: [1024]u8 = undefined;
    const feed = try CB.fetchOpdsFeed(&opds_http, "opds.example.com", "/root.xml", null, &scratch);
    try std.testing.expectEqualStrings("Cloud Shelf", feed.title());
    try std.testing.expectEqual(@as(usize, 1), feed.entry_count);

    // 2. KOSync GET + PUT
    var ko_http = MockComms.HttpClient{
        .payload = "{\"document\":\"h1\",\"progress\":\"p.55\",\"percentage\":0.550,\"device\":\"tablet\",\"timestamp\":9000}",
    };
    const remote = try CB.fetchKosyncProgress(&ko_http, "sync.example.com", "/syncs/progress/h1", "Bearer tok", &scratch);
    try std.testing.expectEqual(@as(u32, 55), remote.page_index);
    const put_status = try CB.pushKosyncProgress(&ko_http, "sync.example.com", "/syncs/progress", "Bearer tok", remote.toSnapshot(1));
    try std.testing.expectEqual(@as(u16, 200), put_status);
    try std.testing.expectEqual(MockComms.Method.put, ko_http.last_method);
    try std.testing.expect(ko_http.last_body_len > 20);

    // 3. SDHI hot-eject protection + remount rescan
    var app = app_mod.ReaderApp.create();
    var sd = MockComms.SdhiBlockDevice(4){};
    sd.present = false;
    sd.latched = true;
    try std.testing.expectEqual(SdHotEjectOutcome.ejected_locked, CB.handleSdhiHotEject(4, &sd, &app));
    try std.testing.expect(app.ctrl.sync.usb_msc.isLibraryWriteLocked());
    sd.present = true;
    sd.latched = false;
    try std.testing.expectEqual(SdHotEjectOutcome.remounted_rescan_queued, CB.handleSdhiHotEject(4, &sd, &app));
    try std.testing.expectEqual(sync_mod.UsbMscState.unmounted_needs_rescan, app.ctrl.sync.usb_msc.state);

    // 4. TT21100 gestures -> page turn, pinch zoom, long-press dict popup
    _ = try app.ctrl.shelf.addBook(.{ .id = 1, .title = "Frankenstein", .format = .epub, .total_pages = 80 });
    try app.ctrl.openBookById(1);
    try std.testing.expectEqual(GestureOutcome.swiped, SB.routeTouchGesture(.{ .kind = .swipe_left }, &app, null));
    try std.testing.expectEqual(@as(u32, 1), app.ctrl.engine.current_page);
    try std.testing.expectEqual(GestureOutcome.pinch_zoomed, SB.routeTouchGesture(.{ .kind = .pinch_zoom, .scale_permille = 1600 }, &app, null));
    try std.testing.expectEqual(@as(u16, 160), app.ctrl.engine.zoom.scale_pct);
    try std.testing.expectEqual(GestureOutcome.dict_opened, SB.routeTouchGesture(.{ .kind = .long_press, .x = 400, .y = 500 }, &app, "glacier"));
    try std.testing.expect(app.dict_popup.visible);

    // 5. LIS2DTW12 0/90/180/270 deg orientation switches viewport & CBZ spread mode!
    const l90 = SB.applyOrientation(.landscape_cw, &app, settings_mod.DISPLAY_WIDTH_PX, settings_mod.DISPLAY_HEIGHT_PX);
    try std.testing.expectEqual(@as(u16, 90), l90.rotation_deg);
    try std.testing.expectEqual(@as(u16, 1448), l90.viewport_w);
    try std.testing.expectEqual(@as(u16, 1072), l90.viewport_h);
    try std.testing.expect(l90.dual_spread_recommended);
    try std.testing.expectEqual(cbz_mod.SpreadMode.dual_auto, app.cbz.spread_mode);

    const p180 = SB.applyOrientation(.portrait_inv, &app, settings_mod.DISPLAY_WIDTH_PX, settings_mod.DISPLAY_HEIGHT_PX);
    try std.testing.expectEqual(@as(u16, 180), p180.rotation_deg);
    try std.testing.expectEqual(@as(u16, 1072), p180.viewport_w);
    try std.testing.expect(!p180.dual_spread_recommended);
    try std.testing.expectEqual(cbz_mod.SpreadMode.single, app.cbz.spread_mode);
}
