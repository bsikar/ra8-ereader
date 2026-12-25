//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime bridges wiring:
//! - `fw_os_sync`: `SyncQueue` offline turn coalescing, `LamportClock` +
//!   `mergeAnnotations` union (never dropping highlights), `SyncScheduler`
//!   battery/thermal/DSD512 gating, and `'FBK1'` secret-excluding backup/restore.
//! - `fw_os_security`: `EncryptedSecretStore` for KOSync/OPDS credentials at
//!   rest (with explicit stack zeroization) and fail-closed `TlsPinTable` SPKI checks.
//! - `fw_os_diagnostics`: `FlightRecorder` structured event logging.

const std = @import("std");
const app_mod = @import("app.zig");
const settings_mod = @import("settings.zig");
const annotations_mod = @import("annotations.zig");
const stats_mod = @import("stats.zig");
const reader_mod = @import("reader.zig");

pub const FBK1_MAGIC = [4]u8{ 'F', 'B', 'K', '1' };
pub const FBK1_VERSION: u16 = 1;
pub const FBK1_FLAG_EXCLUDES_SECRETS: u16 = 1 << 0;

pub const CRED_KOSYNC_TOKEN: []const u8 = "reader.kosync.token";
pub const CRED_OPDS_AUTH: []const u8 = "reader.opds.auth";

pub const BackupError = error{
    BufferTooSmall,
    InvalidMagic,
    UnsupportedVersion,
    SecretsFlagMissing,
    ChecksumMismatch,
    CorruptPayload,
};

pub const BackupSummary = struct {
    bytes_written: usize = 0,
    bookmarks_count: usize = 0,
    highlights_count: usize = 0,
    excludes_secrets: bool = true,
};

pub const RestoreSummary = struct {
    settings_restored: bool = false,
    annotations_restored: bool = false,
    stats_restored: bool = false,
    position_restored: bool = false,
    excludes_secrets: bool = true,
};

/// Encodes user-safe E-Reader state (`ReaderSettings`, `AnnotationManager`,
/// `ReadingStats`, active/saved position) into a CRC-32 `'FBK1'` backup blob.
/// Explicitly excludes all credentials, KOSync tokens, OPDS passwords, and LAN PINs.
pub fn encodeFbk1Backup(app: *const app_mod.ReaderApp, out: []u8) BackupError!BackupSummary {
    if (out.len < 32) return error.BufferTooSmall;

    var set_buf: [settings_mod.ENCODED_LEN]u8 = undefined;
    const set_len = app.ctrl.settings.encode(&set_buf) catch return error.CorruptPayload;

    var ann_buf: [4096]u8 = undefined;
    const ann_len = app.ctrl.annotations.serialize(&ann_buf) catch return error.BufferTooSmall;

    var st_buf: [1024]u8 = undefined;
    const st_len = app.stats.serialize(&st_buf) catch return error.BufferTooSmall;

    const pos_opt: ?reader_mod.SavedPosition = if (app.ctrl.engine.book_open)
        app.ctrl.engine.capturePosition(app.ctrl.now_ts)
    else if (app.ctrl.saved_position_count > 0)
        app.ctrl.saved_positions[app.ctrl.saved_position_count - 1]
    else
        null;
    const pos_len: usize = if (pos_opt != null) 24 else 0;

    const set_len_u16 = std.math.cast(u16, set_len) orelse return error.CorruptPayload;
    const ann_len_u16 = std.math.cast(u16, ann_len) orelse return error.CorruptPayload;
    const st_len_u16 = std.math.cast(u16, st_len) orelse return error.CorruptPayload;
    const pos_len_u16 = std.math.cast(u16, pos_len) orelse return error.CorruptPayload;

    const header_len: usize = 16;
    const total_payload = header_len + set_len + ann_len + st_len + pos_len;
    if (out.len < 4 or total_payload > out.len - 4) return error.BufferTooSmall;

    var p: usize = 0;
    @memcpy(out[p .. p + 4], &FBK1_MAGIC);
    p += 4;
    std.mem.writeInt(u16, out[p..][0..2], FBK1_VERSION, .little);
    p += 2;
    std.mem.writeInt(u16, out[p..][0..2], FBK1_FLAG_EXCLUDES_SECRETS, .little);
    p += 2;
    std.mem.writeInt(u16, out[p..][0..2], set_len_u16, .little);
    p += 2;
    std.mem.writeInt(u16, out[p..][0..2], ann_len_u16, .little);
    p += 2;
    std.mem.writeInt(u16, out[p..][0..2], st_len_u16, .little);
    p += 2;
    std.mem.writeInt(u16, out[p..][0..2], pos_len_u16, .little);
    p += 2;

    @memcpy(out[p .. p + set_len], set_buf[0..set_len]);
    p += set_len;
    @memcpy(out[p .. p + ann_len], ann_buf[0..ann_len]);
    p += ann_len;
    @memcpy(out[p .. p + st_len], st_buf[0..st_len]);
    p += st_len;

    if (pos_opt) |pos| {
        std.mem.writeInt(u32, out[p..][0..4], pos.book_id, .little);
        std.mem.writeInt(u16, out[p + 4 ..][0..2], pos.chapter_index, .little);
        std.mem.writeInt(u16, out[p + 6 ..][0..2], pos.progress_permille, .little);
        std.mem.writeInt(u32, out[p + 8 ..][0..4], pos.page_index, .little);
        std.mem.writeInt(u32, out[p + 12 ..][0..4], pos.scroll_y_px, .little);
        std.mem.writeInt(u64, out[p + 16 ..][0..8], pos.timestamp_s, .little);
        p += 24;
    }

    const crc = ieeeCrc32(out[0..p]);
    std.mem.writeInt(u32, out[p..][0..4], crc, .little);
    p += 4;

    return .{
        .bytes_written = p,
        .bookmarks_count = app.ctrl.annotations.bookmark_count,
        .highlights_count = app.ctrl.annotations.highlight_count,
        .excludes_secrets = true,
    };
}

/// Verifies and restores an `'FBK1'` backup blob into `app` without touching credentials.
pub fn decodeFbk1Backup(data: []const u8, app: *app_mod.ReaderApp) BackupError!RestoreSummary {
    if (data.len < 20) return error.CorruptPayload;
    if (!std.mem.eql(u8, data[0..4], &FBK1_MAGIC)) return error.InvalidMagic;
    if (std.mem.readInt(u16, data[4..6], .little) != FBK1_VERSION) return error.UnsupportedVersion;
    const flags = std.mem.readInt(u16, data[6..8], .little);
    if ((flags & FBK1_FLAG_EXCLUDES_SECRETS) == 0) return error.SecretsFlagMissing;

    const payload_end = data.len - 4;
    const expected_crc = std.mem.readInt(u32, data[payload_end..][0..4], .little);
    if (ieeeCrc32(data[0..payload_end]) != expected_crc) return error.ChecksumMismatch;

    const set_len: usize = std.mem.readInt(u16, data[8..10], .little);
    const ann_len: usize = std.mem.readInt(u16, data[10..12], .little);
    const st_len: usize = std.mem.readInt(u16, data[12..14], .little);
    const pos_len: usize = std.mem.readInt(u16, data[14..16], .little);
    if (pos_len != 0 and pos_len != 24) return error.CorruptPayload;
    if (16 + set_len + ann_len + st_len + pos_len != payload_end) return error.CorruptPayload;

    // Decode all sections into local temporaries first so corrupt blobs never leave partial state.
    var p: usize = 16;
    var summary = RestoreSummary{};
    var next_settings: ?settings_mod.ReaderSettings = null;
    var next_ann: ?annotations_mod.AnnotationManager = null;
    var next_stats: ?stats_mod.ReadingStats = null;
    var next_pos: ?reader_mod.SavedPosition = null;

    if (set_len > 0) {
        next_settings = settings_mod.ReaderSettings.decode(data[p .. p + set_len]) catch return error.CorruptPayload;
        p += set_len;
    }
    if (ann_len > 0) {
        next_ann = annotations_mod.AnnotationManager.deserialize(data[p .. p + ann_len]) catch return error.CorruptPayload;
        p += ann_len;
    }
    if (st_len > 0) {
        next_stats = stats_mod.ReadingStats.deserialize(data[p .. p + st_len]) catch return error.CorruptPayload;
        p += st_len;
    }
    if (pos_len == 24) {
        next_pos = reader_mod.SavedPosition{
            .book_id = std.mem.readInt(u32, data[p..][0..4], .little),
            .chapter_index = std.mem.readInt(u16, data[p + 4 ..][0..2], .little),
            .progress_permille = @min(std.mem.readInt(u16, data[p + 6 ..][0..2], .little), 1000),
            .page_index = std.mem.readInt(u32, data[p + 8 ..][0..4], .little),
            .scroll_y_px = std.mem.readInt(u32, data[p + 12 ..][0..4], .little),
            .timestamp_s = std.mem.readInt(u64, data[p + 16 ..][0..8], .little),
        };
    }

    if (next_settings) |s| {
        app.ctrl.settings = s;
        app.ctrl.frontlight_dirty = true;
        app.ctrl.cadence_dirty = true;
        summary.settings_restored = true;
    }
    if (next_ann) |a| {
        app.ctrl.annotations = a;
        summary.annotations_restored = true;
    }
    if (next_stats) |st| {
        app.stats = st;
        summary.stats_restored = true;
    }
    if (next_pos) |pos| {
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
        summary.position_restored = true;
    }
    return summary;
}

/// Comptime bridge wiring `fw_os_sync` (`SyncQueue`, `LamportClock`, `mergeAnnotations`, `SyncScheduler`).
pub fn SyncOsBridge(comptime fw_os_sync: type) type {
    return struct {
        pub const Mutation = fw_os_sync.Mutation;
        pub const MutationKind = fw_os_sync.MutationKind;
        pub const LamportClock = fw_os_sync.LamportClock;
        pub const Annotation = fw_os_sync.Annotation;
        pub const AnnotationKind = fw_os_sync.AnnotationKind;
        pub const ConflictPolicy = fw_os_sync.ConflictPolicy;
        pub const MergeSummary = fw_os_sync.MergeSummary;
        pub const SyncScheduler = fw_os_sync.SyncScheduler;
        pub const SyncJobKind = fw_os_sync.SyncJobKind;
        pub const SystemState = fw_os_sync.SystemState;
        pub const GateDecision = fw_os_sync.GateDecision;

        /// Coalesces an offline reading page turn into `fw_os_sync.SyncQueue`.
        pub fn enqueuePageTurn(
            comptime cap: usize,
            queue: *fw_os_sync.SyncQueue(cap),
            clock: *LamportClock,
            book_id: u32,
            doc_key: []const u8,
            page_index: u32,
            progress_permille: u16,
            now_ms: u64,
        ) fw_os_sync.QueueError!fw_os_sync.EnqueueOutcome {
            const ts = clock.tick();
            var payload: [10]u8 = undefined;
            std.mem.writeInt(u32, payload[0..4], book_id, .little);
            std.mem.writeInt(u32, payload[4..8], page_index, .little);
            std.mem.writeInt(u16, payload[8..10], @min(progress_permille, 1000), .little);

            const m = try Mutation.init(.kosync_progress, doc_key, book_id, ts, now_ms, &payload);
            return queue.enqueue(m);
        }

        /// Enqueues a protected highlight/bookmark mutation (never evicted by progress deltas).
        pub fn enqueueAnnotation(
            comptime cap: usize,
            queue: *fw_os_sync.SyncQueue(cap),
            clock: *LamportClock,
            doc_key: []const u8,
            item_id: u32,
            is_highlight: bool,
            now_ms: u64,
            quote_or_label: []const u8,
        ) fw_os_sync.QueueError!fw_os_sync.EnqueueOutcome {
            const ts = clock.tick();
            const kind: MutationKind = if (is_highlight) .highlight else .bookmark;
            const n = @min(quote_or_label.len, fw_os_sync.sync_queue.max_payload_len);
            const m = try Mutation.init(kind, doc_key, item_id, ts, now_ms, quote_or_label[0..n]);
            return queue.enqueue(m);
        }

        /// Merges local `AnnotationManager` items for `book_id` with remote `fw_os_sync.Annotation`
        /// entries via union merge so distinct highlights and bookmarks are never dropped.
        pub fn mergeBookAnnotations(
            local_mgr: *const annotations_mod.AnnotationManager,
            book_id: u32,
            device_id: u32,
            lamport_ts: u64,
            remote: []const Annotation,
            policy: ConflictPolicy,
            out_merged: []Annotation,
        ) MergeSummary {
            var local_buf: [annotations_mod.MAX_BOOKMARKS + annotations_mod.MAX_HIGHLIGHTS]Annotation = undefined;
            var local_count: usize = 0;

            for (local_mgr.bookmarks[0..local_mgr.bookmark_count]) |bm| {
                if (bm.book_id != book_id) continue;
                local_buf[local_count] = .{
                    .id = bm.id,
                    .kind = .bookmark,
                    .page = bm.page_index,
                    .lamport_ts = if (bm.created_ts > 0) bm.created_ts else lamport_ts,
                    .device_id = device_id,
                    .text_hash = fnv64(bm.label()),
                };
                local_count += 1;
            }
            for (local_mgr.highlights[0..local_mgr.highlight_count]) |hl| {
                if (hl.locator.book_id != book_id) continue;
                local_buf[local_count] = .{
                    .id = hl.id,
                    .kind = .highlight,
                    .page = hl.locator.page_index,
                    .start_offset = hl.locator.start_offset,
                    .end_offset = hl.locator.end_offset,
                    .lamport_ts = if (hl.updated_ts > 0) hl.updated_ts else lamport_ts,
                    .device_id = device_id,
                    .text_hash = fnv64(hl.quote()),
                };
                local_count += 1;
            }

            return fw_os_sync.conflict.mergeAnnotations(local_buf[0..local_count], remote, policy, out_merged);
        }

        /// Evaluates battery, thermal, and DSD512 audio workload gating via `SyncScheduler`.
        pub fn gateSyncJob(
            sched: *SyncScheduler,
            job: SyncJobKind,
            state: SystemState,
        ) GateDecision {
            return sched.evaluate(job, state);
        }

        /// Loads an OPDS 1.2 Atom XML feed into `fw_os_sync.CatalogBrowser` filtered to
        /// book acquisition MIME types (`.epub`/`.cbz`/`.pdf`).
        pub fn browseOpdsCatalog(
            browser: *fw_os_sync.CatalogBrowser,
            feed_url: []const u8,
            atom_xml: []const u8,
        ) fw_os_sync.OpdsError!usize {
            try browser.navigate(feed_url);
            try browser.loadFeed(atom_xml, fw_os_sync.FormatMask.books_only);
            return browser.page.items().len;
        }

        /// Builds a strict RFC 3986 OPDS search URL (rejecting CRLF/control injection).
        pub fn buildOpdsSearchUrl(
            browser: *const fw_os_sync.CatalogBrowser,
            raw_query: []const u8,
            out: []u8,
        ) fw_os_sync.OpdsError![]const u8 {
            const tmpl = browser.page.searchTemplate() orelse return error.InvalidFeed;
            return fw_os_sync.opds_catalog.buildSearchUrl(tmpl, raw_query, out);
        }

        /// Enqueues a book acquisition entry into `fw_os_sync.DownloadQueue` with SD space guard.
        pub fn enqueueOpdsDownload(
            comptime cap: usize,
            dq: *fw_os_sync.DownloadQueue(cap),
            entry: *const fw_os_sync.CatalogEntry,
            sd_free_bytes: u64,
        ) fw_os_sync.OpdsError!u64 {
            return dq.enqueue(entry, .{ .free_bytes = sd_free_bytes });
        }

        /// Exports user-safe E-Reader state into a `fw_os_sync` `'FBK1'` `BundleWriter`
        /// archive (explicitly excluding credentials, tokens, and LAN drop PINs).
        pub fn exportFbk1Bundle(
            app: *const app_mod.ReaderApp,
            created_epoch: i64,
            device_id: u32,
            out: []u8,
        ) fw_os_sync.BackupError![]const u8 {
            var writer = try fw_os_sync.BundleWriter.init(out, created_epoch, device_id);

            var set_buf: [settings_mod.ENCODED_LEN]u8 = undefined;
            const set_len = app.ctrl.settings.encode(&set_buf) catch return error.BufferTooSmall;
            try writer.addSection(.display_prefs, "reader.settings", set_buf[0..set_len]);

            var ann_buf: [4096]u8 = undefined;
            const ann_len = app.ctrl.annotations.serialize(&ann_buf) catch return error.BufferTooSmall;
            try writer.addSection(.bookmarks, "reader.annotations", ann_buf[0..ann_len]);

            var st_buf: [1024]u8 = undefined;
            const st_len = app.stats.serialize(&st_buf) catch return error.BufferTooSmall;
            try writer.addSection(.reading_stats, "reader.stats", st_buf[0..st_len]);

            return writer.finish();
        }

        /// Verifies and restores a `fw_os_sync` `'FBK1'` `BundleReader` archive into `app`
        /// without modifying any secret store or LAN PIN state.
        pub fn importFbk1Bundle(
            archive: []const u8,
            app: *app_mod.ReaderApp,
        ) (fw_os_sync.BackupError || BackupError)!RestoreSummary {
            var reader = try fw_os_sync.BundleReader.open(archive);
            var summary = RestoreSummary{};
            while (try reader.nextSection()) |sec| {
                if (sec.kind == .display_prefs and std.mem.eql(u8, sec.key, "reader.settings")) {
                    app.ctrl.settings = settings_mod.ReaderSettings.decode(sec.payload) catch return error.CorruptPayload;
                    app.ctrl.frontlight_dirty = true;
                    app.ctrl.cadence_dirty = true;
                    summary.settings_restored = true;
                } else if (sec.kind == .bookmarks and std.mem.eql(u8, sec.key, "reader.annotations")) {
                    app.ctrl.annotations = annotations_mod.AnnotationManager.deserialize(sec.payload) catch return error.CorruptPayload;
                    summary.annotations_restored = true;
                } else if (sec.kind == .reading_stats and std.mem.eql(u8, sec.key, "reader.stats")) {
                    app.stats = stats_mod.ReadingStats.deserialize(sec.payload) catch return error.CorruptPayload;
                    summary.stats_restored = true;
                }
            }
            return summary;
        }
    };
}

/// Comptime bridge wiring `fw_os_security` (`EncryptedSecretStore` + fail-closed `TlsPinTable`).
pub fn SecurityBridge(comptime fw_os_security: type) type {
    return struct {
        pub const KeyStore = fw_os_security.KeyStore;
        pub const CallerContext = fw_os_security.CallerContext;
        pub const KeyHandle = fw_os_security.KeyHandle;
        pub const EntropySource = fw_os_security.EntropySource;
        pub const EncryptedSecretStore = fw_os_security.EncryptedSecretStore;
        pub const SecretStoreError = fw_os_security.SecretStoreError;

        /// Encrypts and stores a KOSync or OPDS credential at rest (XChaCha20-Poly1305 AEAD).
        pub fn storeSyncCredential(
            store: *EncryptedSecretStore,
            ks: *KeyStore,
            caller: CallerContext,
            key_handle: KeyHandle,
            key_epoch: u32,
            entropy: EntropySource,
            cred_name: []const u8,
            secret_plaintext: []const u8,
        ) SecretStoreError!void {
            try store.put(ks, caller, key_handle, key_epoch, entropy, cred_name, secret_plaintext);
        }

        /// Decrypts a KOSync or OPDS credential into caller-owned `out`.
        pub fn loadSyncCredential(
            store: *EncryptedSecretStore,
            ks: *KeyStore,
            caller: CallerContext,
            key_handle: KeyHandle,
            cred_name: []const u8,
            out: []u8,
        ) SecretStoreError![]const u8 {
            return store.get(ks, caller, key_handle, cred_name, out);
        }

        /// Fail-closed TLS SPKI pin check for OPDS/KOSync hosts (compiled when `TlsPinTable` is present).
        pub fn verifyPeerSpki(
            pins: *fw_os_security.TlsPinTable,
            service: fw_os_security.ServiceKind,
            host: []const u8,
            peer_spki_sha256: [32]u8,
            now_unix_s: u64,
        ) fw_os_security.PinError!fw_os_security.PinValidationResult {
            return pins.validatePeerSpki(service, host, peer_spki_sha256, now_unix_s);
        }
    };
}

/// Comptime bridge wiring `fw_os_diagnostics.FlightRecorder` structured event logging.
pub fn DiagnosticsBridge(comptime fw_os_diagnostics: type) type {
    return struct {
        pub fn logBookOpened(
            comptime cap: usize,
            rec: *fw_os_diagnostics.flight_recorder.FlightRecorder(cap),
            ts_ms: u64,
            book_id: u32,
        ) void {
            _ = rec.record(ts_ms, .system, .info, 0x0101, @intCast(book_id & 0x7FFF_FFFF), "reader.book_open");
        }

        pub fn logEpdRefresh(
            comptime cap: usize,
            rec: *fw_os_diagnostics.flight_recorder.FlightRecorder(cap),
            ts_ms: u64,
            is_gc16: bool,
            page_index: u32,
        ) void {
            const tag = if (is_gc16) "reader.epd_gc16" else "reader.epd_du";
            _ = rec.record(ts_ms, .epd_refresh, .info, 0x0102, @intCast(page_index & 0x7FFF_FFFF), tag);
        }

        pub fn logSyncGate(
            comptime cap: usize,
            rec: *fw_os_diagnostics.flight_recorder.FlightRecorder(cap),
            ts_ms: u64,
            deferred: bool,
            reason_code: u16,
        ) void {
            const sev: fw_os_diagnostics.flight_recorder.Severity = if (deferred) .warn else .info;
            _ = rec.record(ts_ms, .wifi, sev, reason_code, if (deferred) 1 else 0, "reader.sync_gate");
        }

        pub fn logSecurityPinFailure(
            comptime cap: usize,
            rec: *fw_os_diagnostics.flight_recorder.FlightRecorder(cap),
            ts_ms: u64,
            err_code: u16,
        ) void {
            _ = rec.record(ts_ms, .wifi, .fault, err_code, -1, "reader.tls_pin_fail");
        }
    };
}

fn fnv64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (bytes) |b| {
        h ^= @as(u64, b);
        h *%= 0x0000_0100_0000_01b3;
    }
    return h;
}

fn ieeeCrc32(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (bytes) |b| {
        crc ^= @as(u32, b);
        for (0..8) |_| {
            const mask: u32 = if ((crc & 1) != 0) 0xEDB8_8320 else 0;
            crc = (crc >> 1) ^ mask;
        }
    }
    return ~crc;
}

test "FBK1 backup/restore round-trip excludes LAN PIN and secrets while preserving reader state" {
    var app = app_mod.ReaderApp.create();
    app.ctrl.settings.font_family = .dyslexic;
    app.ctrl.settings.font_size_pt = 20;
    app.ctrl.settings.rtl_default = true;

    // Populate sensitive LAN PIN (must NOT appear in FBK1 backup).
    app.ctrl.sync.lan_drop.start(8080, 987654);
    app.lan_rx.resetSession(987654);

    _ = try app.ctrl.shelf.addBook(.{ .id = 33, .title = "Dracula", .format = .epub, .total_pages = 120 });
    try app.ctrl.openBookById(33);
    _ = try app.ctrl.engine.jumpToPage(44, false, app.ctrl.settings);
    _ = try app.ctrl.annotations.addBookmark(33, 2, 44, "Castle", 12345);
    _ = try app.ctrl.annotations.addHighlight(.{ .book_id = 33, .chapter_index = 2, .page_index = 44 }, .pink, "Listen to them.", "Iconic", 12346);
    app.stats.setDailyGoalMinutes(45);

    var fbk: [8192]u8 = undefined;
    const sum = try encodeFbk1Backup(&app, &fbk);
    try std.testing.expect(sum.excludes_secrets);
    try std.testing.expectEqual(@as(usize, 1), sum.bookmarks_count);
    try std.testing.expectEqual(@as(usize, 1), sum.highlights_count);

    // Verify 987654 PIN does not leak in ASCII or little-endian u32 inside FBK1 blob.
    try std.testing.expect(std.mem.indexOf(u8, fbk[0..sum.bytes_written], "987654") == null);
    var pin_le: [4]u8 = undefined;
    std.mem.writeInt(u32, &pin_le, 987654, .little);
    try std.testing.expect(std.mem.indexOf(u8, fbk[0..sum.bytes_written], &pin_le) == null);

    var restored = app_mod.ReaderApp.create();
    const res = try decodeFbk1Backup(fbk[0..sum.bytes_written], &restored);
    try std.testing.expect(res.settings_restored);
    try std.testing.expect(res.annotations_restored);
    try std.testing.expect(res.stats_restored);
    try std.testing.expect(res.position_restored);
    try std.testing.expectEqual(settings_mod.FontFamily.dyslexic, restored.ctrl.settings.font_family);
    try std.testing.expectEqual(@as(u16, 45), restored.stats.daily_goal_minutes);
    const saved_pos = restored.ctrl.findSavedPosition(33) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 44), saved_pos.page_index);
    try std.testing.expectEqual(@as(u32, 0), restored.ctrl.sync.lan_drop.pin_code);

    // Tampered FBK1 fails CRC-32 check cleanly.
    fbk[24] ^= 0x55;
    try std.testing.expectError(error.ChecksumMismatch, decodeFbk1Backup(fbk[0..sum.bytes_written], &restored));
}

test "FBK1 encode exact buffer boundary and decode malformed header validation" {
    var app = app_mod.ReaderApp.create();
    var fbk: [8192]u8 = undefined;
    const sum = try encodeFbk1Backup(&app, &fbk);

    // One byte short of total frame fails cleanly; exact size succeeds.
    try std.testing.expectError(error.BufferTooSmall, encodeFbk1Backup(&app, fbk[0 .. sum.bytes_written - 1]));
    var exact_buf: [8192]u8 = undefined;
    const exact = try encodeFbk1Backup(&app, exact_buf[0..sum.bytes_written]);
    try std.testing.expectEqual(sum.bytes_written, exact.bytes_written);

    // Crafted FBK1 frame with valid CRC but invalid pos_len (12 != 0 && != 24) fails CorruptPayload.
    var bad_pos: [32]u8 = @splat(0);
    @memcpy(bad_pos[0..4], &FBK1_MAGIC);
    std.mem.writeInt(u16, bad_pos[4..6], FBK1_VERSION, .little);
    std.mem.writeInt(u16, bad_pos[6..8], FBK1_FLAG_EXCLUDES_SECRETS, .little);
    std.mem.writeInt(u16, bad_pos[14..16], 12, .little);
    std.mem.writeInt(u32, bad_pos[28..32], ieeeCrc32(bad_pos[0..28]), .little);
    try std.testing.expectError(error.CorruptPayload, decodeFbk1Backup(&bad_pos, &app));

    // Missing EXCLUDES_SECRETS flag rejected cleanly.
    var no_flag: [20]u8 = @splat(0);
    @memcpy(no_flag[0..4], &FBK1_MAGIC);
    std.mem.writeInt(u16, no_flag[4..6], FBK1_VERSION, .little);
    std.mem.writeInt(u32, no_flag[16..20], ieeeCrc32(no_flag[0..16]), .little);
    try std.testing.expectError(error.SecretsFlagMissing, decodeFbk1Backup(&no_flag, &app));
}
