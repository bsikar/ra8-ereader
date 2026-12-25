//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! E-Reader sync subsystem: OPDS 1.2 Atom catalog browser, Calibre/LAN drop
//! session state, KOSync reading-position conflict resolution, and USB-MSC
//! safe-eject library refresh hook. Freestanding zero-heap Zig.

const std = @import("std");

pub const MAX_OPDS_CATALOGS: usize = 8;
pub const MAX_OPDS_ENTRIES: usize = 32;
pub const MAX_NAV_DEPTH: usize = 8;
pub const MAX_URL_LEN: usize = 160;
pub const MAX_STR_LEN: usize = 96;
pub const MAX_DEVICE_NAME_LEN: usize = 32;
pub const MAX_DOC_HASH_LEN: usize = 32;
pub const MAX_LAN_DROP_QUEUE: usize = 16;
pub const MAX_PENDING_KOSYNC: usize = 16;

pub const SyncError = error{
    ListFull,
    NotFound,
    EmptyUrl,
    InvalidFeed,
    HistoryEmpty,
    HistoryFull,
    HostVolumeLocked,
};

pub const OpdsEntryKind = enum(u8) {
    navigation = 0,
    acquisition = 1,
};

pub const DownloadState = enum(u8) {
    idle = 0,
    queued = 1,
    downloading = 2,
    completed = 3,
    failed = 4,
};

pub const OpdsCatalog = struct {
    name_buf: [MAX_STR_LEN]u8 = @splat(0),
    name_len: u8 = 0,
    url_buf: [MAX_URL_LEN]u8 = @splat(0),
    url_len: u8 = 0,
    requires_auth: bool = false,

    pub fn name(self: *const OpdsCatalog) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn url(self: *const OpdsCatalog) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

pub const OpdsEntry = struct {
    kind: OpdsEntryKind = .navigation,
    title_buf: [MAX_STR_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_STR_LEN]u8 = @splat(0),
    author_len: u8 = 0,
    href_buf: [MAX_URL_LEN]u8 = @splat(0),
    href_len: u8 = 0,
    mime_buf: [48]u8 = @splat(0),
    mime_len: u8 = 0,
    download_state: DownloadState = .idle,
    download_pct: u8 = 0,

    pub fn title(self: *const OpdsEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpdsEntry) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn href(self: *const OpdsEntry) []const u8 {
        return self.href_buf[0..self.href_len];
    }

    pub fn mime(self: *const OpdsEntry) []const u8 {
        return self.mime_buf[0..self.mime_len];
    }
};

pub const OpdsBrowser = struct {
    catalogs: [MAX_OPDS_CATALOGS]OpdsCatalog = @splat(.{}),
    catalog_count: usize = 0,
    feed_title_buf: [MAX_STR_LEN]u8 = @splat(0),
    feed_title_len: u8 = 0,
    entries: [MAX_OPDS_ENTRIES]OpdsEntry = @splat(.{}),
    entry_count: usize = 0,
    nav_stack: [MAX_NAV_DEPTH][MAX_URL_LEN]u8 = @splat(@splat(0)),
    nav_lens: [MAX_NAV_DEPTH]u8 = @splat(0),
    nav_depth: usize = 0,
    selected_entry: usize = 0,

    pub fn init() OpdsBrowser {
        return .{};
    }

    pub fn addCatalog(self: *OpdsBrowser, cat_name: []const u8, url_str: []const u8, requires_auth: bool) SyncError!void {
        if (url_str.len == 0) return error.EmptyUrl;
        if (self.catalog_count >= MAX_OPDS_CATALOGS) return error.ListFull;
        var c = OpdsCatalog{ .requires_auth = requires_auth };
        c.name_len = copyTrunc(&c.name_buf, cat_name);
        c.url_len = copyTrunc(&c.url_buf, url_str);
        self.catalogs[self.catalog_count] = c;
        self.catalog_count += 1;
    }

    pub fn pushUrl(self: *OpdsBrowser, url_str: []const u8) SyncError!void {
        if (url_str.len == 0) return error.EmptyUrl;
        if (self.nav_depth >= MAX_NAV_DEPTH) return error.HistoryFull;
        self.nav_lens[self.nav_depth] = copyTrunc(&self.nav_stack[self.nav_depth], url_str);
        self.nav_depth += 1;
    }

    pub fn currentUrl(self: *const OpdsBrowser) ?[]const u8 {
        if (self.nav_depth == 0 or self.nav_depth > MAX_NAV_DEPTH) return null;
        const top = self.nav_depth - 1;
        const len = @min(@as(usize, self.nav_lens[top]), MAX_URL_LEN);
        return self.nav_stack[top][0..len];
    }

    pub fn goBack(self: *OpdsBrowser) SyncError![]const u8 {
        if (self.nav_depth <= 1 or self.nav_depth > MAX_NAV_DEPTH) return error.HistoryEmpty;
        self.nav_depth -= 1;
        return self.currentUrl() orelse return error.HistoryEmpty;
    }

    pub fn feedTitle(self: *const OpdsBrowser) []const u8 {
        return self.feed_title_buf[0..self.feed_title_len];
    }

    /// Parses an OPDS 1.2 Atom XML feed slice into bounded entries without allocation.
    pub fn parseAtomFeed(self: *OpdsBrowser, xml: []const u8) SyncError!usize {
        if (std.mem.indexOf(u8, xml, "<feed") == null) return error.InvalidFeed;

        self.entry_count = 0;
        self.selected_entry = 0;

        const first_entry_pos = findTagOpen(xml, "entry", 0) orelse xml.len;
        if (extractTagText(xml[0..first_entry_pos], "title")) |ft| {
            self.feed_title_len = copyUnescapedUtf8(&self.feed_title_buf, ft);
        } else {
            self.feed_title_len = 0;
        }

        var cursor: usize = first_entry_pos;
        while (cursor < xml.len and self.entry_count < MAX_OPDS_ENTRIES) {
            const open_idx = findTagOpen(xml, "entry", cursor) orelse break;
            const close_rel = std.mem.indexOf(u8, xml[open_idx..], "</entry>") orelse break;
            const block = xml[open_idx .. open_idx + close_rel];
            cursor = open_idx + close_rel + "</entry>".len;

            var entry = OpdsEntry{};
            if (extractTagText(block, "title")) |t| {
                entry.title_len = copyUnescapedUtf8(&entry.title_buf, t);
            }
            if (extractTagText(block, "name")) |a| {
                entry.author_len = copyUnescapedUtf8(&entry.author_buf, a);
            }
            parseBestLink(block, &entry);
            self.entries[self.entry_count] = entry;
            self.entry_count += 1;
        }
        return self.entry_count;
    }

    pub fn setDownloadProgress(self: *OpdsBrowser, entry_idx: usize, state: DownloadState, pct: u8) SyncError!void {
        if (entry_idx >= self.entry_count) return error.NotFound;
        self.entries[entry_idx].download_state = state;
        self.entries[entry_idx].download_pct = @min(pct, 100);
    }
};

pub const LanDropStatus = enum(u8) {
    stopped = 0,
    listening = 1,
    receiving = 2,
    completed = 3,
    error_state = 4,
};

pub const LanDropItem = struct {
    filename_buf: [MAX_STR_LEN]u8 = @splat(0),
    filename_len: u8 = 0,
    bytes_received: u64 = 0,
    bytes_total: u64 = 0,

    pub fn filename(self: *const LanDropItem) []const u8 {
        return self.filename_buf[0..self.filename_len];
    }

    pub fn progressPercent(self: *const LanDropItem) u8 {
        if (self.bytes_total == 0) return 0;
        if (self.bytes_received >= self.bytes_total) return 100;
        const pct: u128 = (@as(u128, self.bytes_received) * 100) / @as(u128, self.bytes_total);
        return @intCast(@min(pct, 100));
    }
};

pub const LanDropSession = struct {
    status: LanDropStatus = .stopped,
    port: u16 = 8080,
    pin_code: u32 = 0,
    active_transfer: LanDropItem = .{},
    received: [MAX_LAN_DROP_QUEUE]LanDropItem = @splat(.{}),
    received_count: usize = 0,

    pub fn start(self: *LanDropSession, port: u16, pin_code: u32) void {
        self.port = if (port == 0) 8080 else port;
        self.pin_code = pin_code % 1_000_000;
        self.status = .listening;
    }

    pub fn stop(self: *LanDropSession) void {
        self.status = .stopped;
        self.active_transfer = .{};
    }

    pub fn onBeginUpload(self: *LanDropSession, filename: []const u8, total_bytes: u64) void {
        self.active_transfer = .{ .bytes_total = total_bytes };
        self.active_transfer.filename_len = copyTrunc(&self.active_transfer.filename_buf, filename);
        self.status = .receiving;
    }

    pub fn onChunkReceived(self: *LanDropSession, chunk_bytes: u64) void {
        if (self.status != .receiving) return;
        self.active_transfer.bytes_received +|= chunk_bytes;
    }

    pub fn onFinishUpload(self: *LanDropSession) SyncError!void {
        if (self.received_count >= MAX_LAN_DROP_QUEUE) return error.ListFull;
        self.received[self.received_count] = self.active_transfer;
        self.received_count += 1;
        self.active_transfer = .{};
        self.status = .completed;
    }

    pub fn drainReceived(self: *LanDropSession) usize {
        const count = self.received_count;
        self.received_count = 0;
        if (self.status == .completed) self.status = .listening;
        return count;
    }
};

pub const ProgressSnapshot = struct {
    doc_hash_buf: [MAX_DOC_HASH_LEN]u8 = @splat(0),
    doc_hash_len: u8 = 0,
    book_id: u32 = 0,
    page_index: u32 = 0,
    progress_permille: u16 = 0,
    timestamp_s: u64 = 0,
    device_buf: [MAX_DEVICE_NAME_LEN]u8 = @splat(0),
    device_len: u8 = 0,

    pub fn make(
        book_id: u32,
        doc_hash: []const u8,
        page_index: u32,
        progress_permille: u16,
        timestamp_s: u64,
        device_name: []const u8,
    ) ProgressSnapshot {
        var s = ProgressSnapshot{
            .book_id = book_id,
            .page_index = page_index,
            .progress_permille = @min(progress_permille, 1000),
            .timestamp_s = timestamp_s,
        };
        s.doc_hash_len = copyTrunc(&s.doc_hash_buf, doc_hash);
        s.device_len = copyTrunc(&s.device_buf, device_name);
        return s;
    }

    pub fn docHash(self: *const ProgressSnapshot) []const u8 {
        return self.doc_hash_buf[0..self.doc_hash_len];
    }

    pub fn deviceName(self: *const ProgressSnapshot) []const u8 {
        return self.device_buf[0..self.device_len];
    }
};

pub const ConflictPolicy = enum(u8) {
    furthest_progress = 0,
    newest_timestamp = 1,
    prefer_local = 2,
    prefer_remote = 3,
    ask_user = 4,
};

pub const UserConflictChoice = enum(u8) {
    keep_local = 0,
    use_remote = 1,
};

pub const SyncAction = enum(u8) {
    in_sync = 0,
    push_local = 1,
    pull_remote = 2,
    conflict_pending = 3,
};

pub const KosyncResolution = struct {
    action: SyncAction,
    winner: ProgressSnapshot,
};

pub const PendingConflict = struct {
    active: bool = false,
    local: ProgressSnapshot = .{},
    remote: ProgressSnapshot = .{},
};

pub const KosyncManager = struct {
    policy: ConflictPolicy = .furthest_progress,
    clock_skew_tolerance_s: u64 = 15,
    pending_conflict: PendingConflict = .{},
    dirty_queue: [MAX_PENDING_KOSYNC]ProgressSnapshot = @splat(.{}),
    dirty_count: usize = 0,

    pub fn init(policy: ConflictPolicy) KosyncManager {
        return .{ .policy = policy };
    }

    /// Queues a local reading position update (coalescing by `book_id`) for offline flush.
    pub fn enqueueLocalProgress(self: *KosyncManager, snap: ProgressSnapshot) SyncError!void {
        for (self.dirty_queue[0..self.dirty_count]) |*existing| {
            if (existing.book_id == snap.book_id) {
                existing.* = snap;
                return;
            }
        }
        if (self.dirty_count >= MAX_PENDING_KOSYNC) return error.ListFull;
        self.dirty_queue[self.dirty_count] = snap;
        self.dirty_count += 1;
    }

    /// Reconciles local vs remote KOSync reading progress according to `self.policy`.
    pub fn reconcile(self: *KosyncManager, local: ProgressSnapshot, remote: ProgressSnapshot) KosyncResolution {
        if (local.progress_permille == remote.progress_permille and local.page_index == remote.page_index) {
            self.pending_conflict.active = false;
            return .{ .action = .in_sync, .winner = local };
        }

        switch (self.policy) {
            .prefer_local => {
                self.pending_conflict.active = false;
                return .{ .action = .push_local, .winner = local };
            },
            .prefer_remote => {
                self.pending_conflict.active = false;
                return .{ .action = .pull_remote, .winner = remote };
            },
            .furthest_progress => {
                self.pending_conflict.active = false;
                if (remote.progress_permille > local.progress_permille) {
                    return .{ .action = .pull_remote, .winner = remote };
                }
                if (local.progress_permille > remote.progress_permille) {
                    return .{ .action = .push_local, .winner = local };
                }
                return if (remote.timestamp_s > local.timestamp_s)
                    .{ .action = .pull_remote, .winner = remote }
                else
                    .{ .action = .push_local, .winner = local };
            },
            .newest_timestamp => {
                const diff = absDiffU64(local.timestamp_s, remote.timestamp_s);
                if (diff <= self.clock_skew_tolerance_s) {
                    // Within clock skew window, escalate to user conflict if progress diverged.
                    self.pending_conflict = .{ .active = true, .local = local, .remote = remote };
                    return .{ .action = .conflict_pending, .winner = local };
                }
                self.pending_conflict.active = false;
                return if (remote.timestamp_s > local.timestamp_s)
                    .{ .action = .pull_remote, .winner = remote }
                else
                    .{ .action = .push_local, .winner = local };
            },
            .ask_user => {
                self.pending_conflict = .{ .active = true, .local = local, .remote = remote };
                return .{ .action = .conflict_pending, .winner = local };
            },
        }
    }

    pub fn resolvePendingConflict(self: *KosyncManager, choice: UserConflictChoice) SyncError!KosyncResolution {
        if (!self.pending_conflict.active) return error.NotFound;
        const local = self.pending_conflict.local;
        const remote = self.pending_conflict.remote;
        self.pending_conflict.active = false;
        return switch (choice) {
            .keep_local => .{ .action = .push_local, .winner = local },
            .use_remote => .{ .action = .pull_remote, .winner = remote },
        };
    }
};

pub const UsbMscState = enum(u8) {
    disconnected = 0,
    host_mounted_locked = 1,
    unmounted_needs_rescan = 2,
    scanning = 3,
    ready = 4,
};

pub const UsbRescanSummary = struct {
    added: u16 = 0,
    updated: u16 = 0,
    removed: u16 = 0,
};

pub const UsbRescanHook = struct {
    ctx: *anyopaque,
    scan_fn: *const fn (ctx: *anyopaque) UsbRescanSummary,
};

pub const UsbMscRefresh = struct {
    state: UsbMscState = .disconnected,
    last_summary: UsbRescanSummary = .{},
    rescan_count: u32 = 0,
    hook: ?UsbRescanHook = null,

    pub fn attachHook(self: *UsbMscRefresh, hook: ?UsbRescanHook) void {
        self.hook = hook;
    }

    pub fn isLibraryWriteLocked(self: *const UsbMscRefresh) bool {
        return self.state == .host_mounted_locked;
    }

    pub fn onHostMount(self: *UsbMscRefresh) void {
        self.state = .host_mounted_locked;
    }

    pub fn onHostEject(self: *UsbMscRefresh) void {
        if (self.state == .host_mounted_locked) {
            self.state = .unmounted_needs_rescan;
        }
    }

    pub fn onUsbDisconnect(self: *UsbMscRefresh) void {
        if (self.state == .host_mounted_locked) {
            self.state = .unmounted_needs_rescan;
        } else if (self.state != .unmounted_needs_rescan) {
            self.state = .disconnected;
        }
    }

    pub fn runPendingRescan(self: *UsbMscRefresh) SyncError!bool {
        if (self.state == .host_mounted_locked) return error.HostVolumeLocked;
        if (self.state != .unmounted_needs_rescan) return false;
        self.state = .scanning;
        if (self.hook) |h| {
            self.last_summary = h.scan_fn(h.ctx);
        } else {
            self.last_summary = .{};
        }
        self.rescan_count +|= 1;
        self.state = .ready;
        return true;
    }
};

pub const SyncManager = struct {
    opds: OpdsBrowser = OpdsBrowser.init(),
    lan_drop: LanDropSession = .{},
    kosync: KosyncManager = KosyncManager.init(.furthest_progress),
    usb_msc: UsbMscRefresh = .{},

    pub fn init() SyncManager {
        return .{};
    }

    pub fn onSuspend(self: *SyncManager) void {
        self.lan_drop.stop();
    }
};

fn isTagDelim(c: u8) bool {
    return c == '>' or c == '/' or c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn findTagOpen(xml: []const u8, comptime tag: []const u8, from: usize) ?usize {
    const open = "<" ++ tag;
    var cur = from;
    while (cur < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cur..], open) orelse return null;
        const idx = cur + rel;
        const after = idx + open.len;
        if (after < xml.len and isTagDelim(xml[after])) return idx;
        cur = after;
    }
    return null;
}

fn extractTagText(xml: []const u8, comptime tag: []const u8) ?[]const u8 {
    const close = "</" ++ tag ++ ">";
    var cur: usize = 0;
    while (findTagOpen(xml, tag, cur)) |start_idx| {
        const gt_rel = std.mem.indexOfScalar(u8, xml[start_idx..], '>') orelse return null;
        if (gt_rel > 0 and xml[start_idx + gt_rel - 1] == '/') {
            cur = start_idx + gt_rel + 1;
            continue;
        }
        const content_start = start_idx + gt_rel + 1;
        const end_rel = std.mem.indexOf(u8, xml[content_start..], close) orelse return null;
        return std.mem.trim(u8, xml[content_start .. content_start + end_rel], " \t\r\n");
    }
    return null;
}

fn parseBestLink(block: []const u8, entry: *OpdsEntry) void {
    var cursor: usize = 0;
    var found_any = false;
    while (findTagOpen(block, "link", cursor)) |start| {
        const rel_end = std.mem.indexOfScalar(u8, block[start..], '>') orelse break;
        const tag = block[start .. start + rel_end + 1];
        cursor = start + rel_end + 1;

        const href = extractAttr(tag, "href") orelse continue;
        const rel = extractAttr(tag, "rel") orelse "";
        const mime = extractAttr(tag, "type") orelse "";
        const is_acq = std.mem.indexOf(u8, rel, "acquisition") != null;

        if (!found_any or is_acq) {
            entry.kind = if (is_acq) .acquisition else .navigation;
            entry.href_len = copyUnescapedUtf8(&entry.href_buf, href);
            entry.mime_len = copyUnescapedUtf8(&entry.mime_buf, mime);
            found_any = true;
            if (is_acq) break;
        }
    }
}

fn extractAttr(tag: []const u8, comptime attr_name: []const u8) ?[]const u8 {
    const quotes = [_]u8{ '"', '\'' };
    for (quotes) |q| {
        var cur: usize = 0;
        while (cur < tag.len) {
            const rel = std.mem.indexOf(u8, tag[cur..], attr_name) orelse break;
            const pos = cur + rel;
            const before_ok = pos > 0 and (tag[pos - 1] == ' ' or tag[pos - 1] == '\t' or tag[pos - 1] == '\r' or tag[pos - 1] == '\n');
            const after = pos + attr_name.len;
            if (before_ok and tag.len - after >= 2 and tag[after] == '=' and tag[after + 1] == q) {
                const val_start = after + 2;
                const end_rel = std.mem.indexOfScalar(u8, tag[val_start..], q) orelse return null;
                return tag[val_start .. val_start + end_rel];
            }
            cur = after;
        }
    }
    return null;
}

fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) {
        end -= 1;
        cont += 1;
    }
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    if (expected <= slice.len - (end - 1)) return slice.len;
    return end - 1;
}

fn copyUnescapedUtf8(dst: []u8, src: []const u8) u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == '&') {
            if (std.mem.startsWith(u8, src[i..], "&amp;")) {
                dst[out_i] = '&';
                out_i += 1;
                i += 5;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&lt;")) {
                dst[out_i] = '<';
                out_i += 1;
                i += 4;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&gt;")) {
                dst[out_i] = '>';
                out_i += 1;
                i += 4;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&quot;")) {
                dst[out_i] = '"';
                out_i += 1;
                i += 6;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&apos;")) {
                dst[out_i] = '\'';
                out_i += 1;
                i += 6;
                continue;
            }
        }
        dst[out_i] = src[i];
        out_i += 1;
        i += 1;
    }
    return @intCast(utf8SafeLen(dst[0..out_i]));
}

fn copyTrunc(dst: []u8, src: []const u8) u8 {
    const n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn absDiffU64(a: u64, b: u64) u64 {
    return if (a >= b) a - b else b - a;
}

test "OPDS 1.2 Atom feed parsing and navigation history" {
    var opds = OpdsBrowser.init();
    try opds.addCatalog("Public Catalog", "https://opds.example.com/root.xml", false);
    try opds.pushUrl("https://opds.example.com/root.xml");
    try opds.pushUrl("https://opds.example.com/scifi.xml");

    const sample_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom">
        \\  <title>Sci-Fi Shelf</title>
        \\  <entry>
        \\    <title>New Releases</title>
        \\    <link rel="subsection" href="/opds/new" type="application/atom+xml"/>
        \\  </entry>
        \\  <entry>
        \\    <title>Dune</title>
        \\    <author><name>Frank Herbert</name></author>
        \\    <link rel="http://opds-spec.org/acquisition" href="/books/dune.epub" type="application/epub+zip"/>
        \\  </entry>
        \\</feed>
    ;

    const count = try opds.parseAtomFeed(sample_xml);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("Sci-Fi Shelf", opds.feedTitle());

    try std.testing.expectEqual(OpdsEntryKind.navigation, opds.entries[0].kind);
    try std.testing.expectEqualStrings("/opds/new", opds.entries[0].href());

    try std.testing.expectEqual(OpdsEntryKind.acquisition, opds.entries[1].kind);
    try std.testing.expectEqualStrings("Dune", opds.entries[1].title());
    try std.testing.expectEqualStrings("Frank Herbert", opds.entries[1].author());
    try std.testing.expectEqualStrings("application/epub+zip", opds.entries[1].mime());

    try opds.setDownloadProgress(1, .downloading, 65);
    try std.testing.expectEqual(@as(u8, 65), opds.entries[1].download_pct);

    const prev = try opds.goBack();
    try std.testing.expectEqualStrings("https://opds.example.com/root.xml", prev);
}

test "KOSync conflict resolution across all policies" {
    const local = ProgressSnapshot.make(1, "deadbeef01", 40, 200, 1000, "ereader-main");
    const remote_ahead = ProgressSnapshot.make(1, "deadbeef01", 90, 450, 995, "tablet-sync");

    var furthest = KosyncManager.init(.furthest_progress);
    const r1 = furthest.reconcile(local, remote_ahead);
    try std.testing.expectEqual(SyncAction.pull_remote, r1.action);
    try std.testing.expectEqual(@as(u32, 90), r1.winner.page_index);

    // Same position reports in_sync.
    const r_same = furthest.reconcile(local, local);
    try std.testing.expectEqual(SyncAction.in_sync, r_same.action);

    // Newest timestamp within clock skew triggers conflict prompt.
    var newest = KosyncManager.init(.newest_timestamp);
    const r_skew = newest.reconcile(local, remote_ahead);
    try std.testing.expectEqual(SyncAction.conflict_pending, r_skew.action);
    try std.testing.expect(newest.pending_conflict.active);

    const resolved = try newest.resolvePendingConflict(.use_remote);
    try std.testing.expectEqual(SyncAction.pull_remote, resolved.action);
    try std.testing.expectEqual(@as(u16, 450), resolved.winner.progress_permille);
    try std.testing.expect(!newest.pending_conflict.active);

    // Timestamp outside skew window picks strictly newer timestamp.
    const remote_much_newer = ProgressSnapshot.make(1, "deadbeef01", 10, 50, 5000, "tablet-sync");
    const r_new = newest.reconcile(local, remote_much_newer);
    try std.testing.expectEqual(SyncAction.pull_remote, r_new.action);
    try std.testing.expectEqual(@as(u32, 10), r_new.winner.page_index);

    // Offline dirty queue coalesces repeated updates for the same book.
    try newest.enqueueLocalProgress(local);
    try newest.enqueueLocalProgress(ProgressSnapshot.make(1, "deadbeef01", 45, 225, 1100, "ereader-main"));
    try std.testing.expectEqual(@as(usize, 1), newest.dirty_count);
    try std.testing.expectEqual(@as(u32, 45), newest.dirty_queue[0].page_index);
}

test "LAN drop session and USB-MSC safe-eject refresh hook" {
    var sync = SyncManager.init();
    sync.lan_drop.start(8080, 123456);
    try std.testing.expectEqual(LanDropStatus.listening, sync.lan_drop.status);
    sync.lan_drop.onBeginUpload("volume1.cbz", 1000);
    sync.lan_drop.onChunkReceived(500);
    try std.testing.expectEqual(@as(u8, 50), sync.lan_drop.active_transfer.progressPercent());
    sync.lan_drop.onChunkReceived(500);
    try sync.lan_drop.onFinishUpload();
    try std.testing.expectEqual(@as(usize, 1), sync.lan_drop.drainReceived());

    const MockScanner = struct {
        fn scan(_: *anyopaque) UsbRescanSummary {
            return .{ .added = 3, .updated = 1, .removed = 0 };
        }
    };
    var dummy: u8 = 0;
    sync.usb_msc.attachHook(.{ .ctx = &dummy, .scan_fn = MockScanner.scan });
    sync.usb_msc.onHostMount();
    try std.testing.expect(sync.usb_msc.isLibraryWriteLocked());
    try std.testing.expectError(error.HostVolumeLocked, sync.usb_msc.runPendingRescan());

    sync.usb_msc.onHostEject();
    try std.testing.expect(!sync.usb_msc.isLibraryWriteLocked());
    try std.testing.expect(try sync.usb_msc.runPendingRescan());
    try std.testing.expectEqual(@as(u16, 3), sync.usb_msc.last_summary.added);
    try std.testing.expectEqual(@as(u32, 1), sync.usb_msc.rescan_count);
    try std.testing.expectEqual(UsbMscState.ready, sync.usb_msc.state);
}

test "sync error paths, prefer_local/remote policies, and USB disconnect" {
    var opds = OpdsBrowser.init();
    try std.testing.expectError(error.EmptyUrl, opds.addCatalog("Bad", "", false));
    try std.testing.expectError(error.InvalidFeed, opds.parseAtomFeed("<html>not atom</html>"));
    try std.testing.expectError(error.HistoryEmpty, opds.goBack());

    const local = ProgressSnapshot.make(2, "abc", 15, 300, 500, "local");
    const remote = ProgressSnapshot.make(2, "abc", 40, 800, 600, "remote");

    var pref_local = KosyncManager.init(.prefer_local);
    try std.testing.expectEqual(SyncAction.push_local, pref_local.reconcile(local, remote).action);

    var pref_remote = KosyncManager.init(.prefer_remote);
    try std.testing.expectEqual(SyncAction.pull_remote, pref_remote.reconcile(local, remote).action);

    try std.testing.expectError(error.NotFound, pref_remote.resolvePendingConflict(.keep_local));

    var sync = SyncManager.init();
    sync.lan_drop.start(0, 9_123_456);
    try std.testing.expectEqual(@as(u16, 8080), sync.lan_drop.port);
    try std.testing.expectEqual(@as(u32, 123_456), sync.lan_drop.pin_code);
    sync.onSuspend();
    try std.testing.expectEqual(LanDropStatus.stopped, sync.lan_drop.status);

    sync.usb_msc.onHostMount();
    sync.usb_msc.onUsbDisconnect();
    try std.testing.expectEqual(UsbMscState.unmounted_needs_rescan, sync.usb_msc.state);
}

test "sync OpdsBrowser goBack/currentUrl bounds and extractAttr EOF safety" {
    var opds = OpdsBrowser.init();
    try opds.pushUrl("https://opds.example.com/a");
    try std.testing.expectError(error.HistoryEmpty, opds.goBack());

    // Corrupted nav_depth exceeding MAX_NAV_DEPTH fails closed without panic/OOB.
    opds.nav_depth = MAX_NAV_DEPTH + 3;
    try std.testing.expect(opds.currentUrl() == null);
    try std.testing.expectError(error.HistoryEmpty, opds.goBack());

    // Truncated XML attribute right at end of tag returns null cleanly.
    try std.testing.expect(extractAttr("<link href", "href") == null);
    try std.testing.expect(extractAttr("<link href=", "href") == null);
    try std.testing.expectEqualStrings("/ok", extractAttr("<link href=\"/ok\"/>", "href") orelse return error.TestUnexpectedResult);
}
