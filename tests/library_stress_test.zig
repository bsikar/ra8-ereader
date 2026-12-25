//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cross-subsystem 64-EPUB end-to-end stress suite for `bsikar/ra8-ereader`:
//! Sweeps all 64 real Git LFS EPUBs in `content/library/` through:
//! - `src/apps/reader` (`catalog_scanner`, `LibraryShelf`)
//! - `fw_drv_display` (`blit`, `thumb_grid`, `compositor`)
//! - `fw_os_sync` (`SyncQueue`, `backup_bundle` `'FBK1'`)
//! - `fw_os_security` (`KeyStore`, `sealed_backup` `'RA8B'`, `tls_pinning`)
//! proving zero panics/leaks, bounded memory, valid rendered E-Ink frames,
//! protected annotation durability, and authenticated secret-free backups.

const std = @import("std");
const reader = @import("reader");
const fw_drv_display = @import("fw_drv_display");
const fw_os_sync = @import("fw_os_sync");
const fw_os_security = @import("fw_os_security");

const blit = fw_drv_display.blit;
const compositor_mod = fw_drv_display.compositor;
const thumb_grid = fw_drv_display.thumb_grid;
const sync_queue = fw_os_sync.sync_queue;
const backup_bundle = fw_os_sync.backup_bundle;
const keystore = fw_os_security.keystore;
const encrypted_store = fw_os_security.encrypted_store;
const sealed_backup = fw_os_security.sealed_backup;
const tls_pinning = fw_os_security.tls_pinning;

const shelf_cols: u8 = 3;
const shelf_rows: u8 = 2;
const cards_per_page: usize = @as(usize, shelf_cols) * @as(usize, shelf_rows);
const viewport_w: u16 = 400;
const viewport_h: u16 = 540;
const status_bar_h: u16 = 32;
const cover_w: u16 = 32;
const cover_h: u16 = 48;

const DeterministicEntropy = struct {
    state: u64 = 0x5EED_CAFE_1234_5678,

    fn source(self: *DeterministicEntropy) encrypted_store.EntropySource {
        return .{ .ptr = self, .fill = fillImpl };
    }

    fn fillImpl(ctx: *anyopaque, dst: []u8) bool {
        const self: *DeterministicEntropy = @ptrCast(@alignCast(ctx));
        for (dst) |*b| {
            self.state = self.state *% 6364136223846793005 +% 1442695040888963407;
            b.* = @truncate(self.state >> 32);
        }
        return true;
    }
};

fn fillSyntheticCover(surface: *blit.Surface, seed: u64) void {
    var y: u16 = 0;
    while (y < surface.height) : (y += 1) {
        var x: u16 = 0;
        while (x < surface.width) : (x += 1) {
            const border = (x < 2 or y < 2 or x + 2 >= surface.width or y + 2 >= surface.height);
            const g: u4 = if (border)
                0
            else
                @truncate((@as(u64, x) *% 3 +% @as(u64, y) *% 5 +% seed) >> 2);
            surface.setPixel(x, y, g);
        }
    }
}

const ShelfDrawCtx = struct {
    grid_cfg: thumb_grid.GridConfig,
    cards: []const thumb_grid.CardMeta,
    drawn_cards: u16 = 0,
};

fn drawStatusBarLayer(_: ?*anyopaque, surface: *blit.Surface, clip: blit.Rect) void {
    surface.fillRect(clip, 1);
}

fn drawShelfViewportLayer(ctx_ptr: ?*anyopaque, surface: *blit.Surface, clip: blit.Rect) void {
    const ctx: *ShelfDrawCtx = @ptrCast(@alignCast(ctx_ptr.?));
    surface.fillRect(clip, 15);
    ctx.drawn_cards = thumb_grid.drawCardGrid(surface, ctx.grid_cfg, ctx.cards, .area_box);
}

test "64-EPUB library E2E sweep across reader, display compositor/thumb_grid, sync, and sealed backup" {
    const alloc = std.testing.allocator;

    var lib_dir = try std.Io.Dir.cwd().openDir(std.testing.io, "content/library", .{ .iterate = true });
    defer lib_dir.close(std.testing.io);

    // Bounded 128 KiB O(1)-RAM OPF scratch reused across all 64 real EPUBs.
    const scratch = try alloc.alloc(u8, 128 * 1024);
    defer alloc.free(scratch);

    var shelf = reader.LibraryShelf{};
    var catalog_entries: [64]reader.BookCatalogEntry = undefined;
    var book_count: usize = 0;
    var total_archive_bytes: u64 = 0;

    var queue = sync_queue.SyncQueue(128).init(.{});

    // Heap-allocate the large backup/envelope buffers via testing.allocator to
    // keep stack usage bounded and verify zero leaks on teardown.
    const fbk_buf = try alloc.alloc(u8, 32 * 1024);
    defer alloc.free(fbk_buf);
    var bundle_writer = try backup_bundle.BundleWriter.init(fbk_buf, 1_766_620_000, 0x0101_0042);

    var it = lib_dir.iterate();
    while (try it.next(std.testing.io)) |dirent| {
        if (!std.mem.endsWith(u8, dirent.name, ".epub")) continue;
        try std.testing.expect(book_count < 64);

        const raw = try lib_dir.readFileAlloc(
            std.testing.io,
            dirent.name,
            alloc,
            .limited(16 * 1024 * 1024),
        );
        defer alloc.free(raw);
        total_archive_bytes += raw.len;

        const info = try reader.catalog_scanner.scanEpubBytes(raw, scratch);
        try std.testing.expect(info.title().len > 0);
        try std.testing.expect(info.author().len > 0);
        try std.testing.expect(info.spine_count >= 1);
        try std.testing.expect(info.zip_file_count >= 3);
        try std.testing.expect(info.book_id_64 != 0);

        for (catalog_entries[0..book_count]) |prev| {
            try std.testing.expect(prev.book_id_64 != info.book_id_64);
        }
        catalog_entries[book_count] = info;

        var path_buf: [128]u8 = undefined;
        const vpath = std.fmt.bufPrint(&path_buf, "/books/b{d:0>3}.epub", .{book_count}) catch unreachable;
        const added = try shelf.addBook(info.toLibraryBookInput(vpath, 1_766_600_000 + book_count));
        try std.testing.expectEqual(info.bookId32(), added.id);

        // Enqueue offline KOSync progress + coalesced page turn + protected bookmark.
        var doc_key_buf: [24]u8 = undefined;
        const doc_key = std.fmt.bufPrint(&doc_key_buf, "epub-{x:0>16}", .{info.book_id_64}) catch unreachable;
        var prog_buf: [48]u8 = undefined;
        const prog_1 = std.fmt.bufPrint(&prog_buf, "ch=1;pg=1/{d}", .{info.spine_count}) catch unreachable;
        const m1 = try sync_queue.Mutation.init(.kosync_progress, doc_key, 0, book_count * 2 + 1, 1_000 + book_count, prog_1);
        _ = try queue.enqueue(m1);

        const prog_2 = std.fmt.bufPrint(&prog_buf, "ch=1;pg=2/{d}", .{info.spine_count}) catch unreachable;
        const m2 = try sync_queue.Mutation.init(.kosync_progress, doc_key, 0, book_count * 2 + 2, 2_000 + book_count, prog_2);
        const out_coal = try queue.enqueue(m2);
        try std.testing.expect(out_coal.coalesced);

        if (book_count < 32) {
            const bm = try sync_queue.Mutation.init(.bookmark, doc_key, 1, book_count * 2 + 3, 3_000 + book_count, "ch1:p2");
            _ = try queue.enqueue(bm);
        }

        // Pack non-secret bookmark/stats metadata for all 64 books into 'FBK1' backup (64 sections max).
        var sec_key_buf: [32]u8 = undefined;
        const sec_key = std.fmt.bufPrint(&sec_key_buf, "book_{d:0>2}_{x:0>8}", .{ book_count, info.bookId32() }) catch unreachable;
        var sec_val_buf: [64]u8 = undefined;
        const sec_val = std.fmt.bufPrint(
            &sec_val_buf,
            "spine={d};files={d};rtl={d}",
            .{ info.spine_count, info.zip_file_count, @as(u8, if (info.rtl_progression) 1 else 0) },
        ) catch unreachable;
        try bundle_writer.addSection(.bookmarks, sec_key, sec_val);

        book_count += 1;
    }

    try std.testing.expectEqual(@as(usize, 64), book_count);
    try std.testing.expectEqual(@as(usize, 64), shelf.book_count);
    try std.testing.expect(total_archive_bytes > 20 * 1024 * 1024);

    // Verify SyncQueue coalesced all 64 progress turns and retained 64 progress + 32 bookmarks = 96 entries.
    try std.testing.expectEqual(@as(usize, 96), queue.count());
    try std.testing.expectEqual(@as(usize, 32), queue.protectedCount());
    try std.testing.expectEqual(@as(u64, 64), queue.coalesced_count);

    // Round-trip SyncQueue CRC-32 persistence.
    const q_wire = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(q_wire);
    const q_serialized = try queue.serialize(q_wire);
    const q_restored = try sync_queue.SyncQueue(128).deserialize(q_serialized, .{});
    try std.testing.expectEqual(@as(usize, 96), q_restored.count());
    try std.testing.expectEqual(@as(usize, 32), q_restored.protectedCount());

    // Render all 64 scanned books across 11 pages of 3x2 cards via fw_drv_display compositor + thumb_grid.
    const fb_bytes = try alloc.alloc(u8, blit.packedStride(viewport_w) * viewport_h);
    defer alloc.free(fb_bytes);
    @memset(fb_bytes, 0xFF);
    var front = try blit.Surface.init(fb_bytes, viewport_w, viewport_h);

    const cover_stride = blit.packedStride(cover_w);
    const cover_pool = try alloc.alloc(u8, cards_per_page * cover_stride * cover_h);
    defer alloc.free(cover_pool);

    const grid_cfg = thumb_grid.GridConfig{
        .bounds = .{ .x = 8, .y = status_bar_h + 8, .w = viewport_w - 16, .h = viewport_h - status_bar_h - 16 },
        .columns = shelf_cols,
        .rows = shelf_rows,
        .gap_x = 10,
        .gap_y = 10,
        .pad = 4,
        .caption_height = 14,
    };

    var comp = compositor_mod.Compositor{};
    var draw_ctx = ShelfDrawCtx{ .grid_cfg = grid_cfg, .cards = &.{} };
    try comp.addLayer(.{
        .id = 1,
        .role = .app_viewport,
        .bounds = .{ .x = 0, .y = status_bar_h, .w = viewport_w, .h = viewport_h - status_bar_h },
        .ctx = &draw_ctx,
        .draw_fn = drawShelfViewportLayer,
    });
    try comp.addLayer(.{
        .id = 2,
        .role = .status_bar,
        .bounds = .{ .x = 0, .y = 0, .w = viewport_w, .h = status_bar_h },
        .draw_fn = drawStatusBarLayer,
    });

    var total_cards_rendered: usize = 0;
    var page_crcs: [12]u32 = @splat(0);
    var page_idx: usize = 0;
    var offset: usize = 0;
    while (offset < book_count) : ({
        offset += cards_per_page;
        page_idx += 1;
    }) {
        const count_this_page = @min(cards_per_page, book_count - offset);
        var thumb_surfs: [cards_per_page]blit.Surface = undefined;
        var card_metas: [cards_per_page]thumb_grid.CardMeta = undefined;

        for (0..count_this_page) |slot| {
            const bk = &catalog_entries[offset + slot];
            const slice_start = slot * cover_stride * cover_h;
            const slice_end = slice_start + cover_stride * cover_h;
            thumb_surfs[slot] = try blit.Surface.init(cover_pool[slice_start..slice_end], cover_w, cover_h);
            fillSyntheticCover(&thumb_surfs[slot], bk.book_id_64);
            card_metas[slot] = .{
                .title = bk.title(),
                .thumb = &thumb_surfs[slot],
                .progress_permille = @intCast(((offset + slot) * 15) % 1001),
                .unread = ((offset + slot) % 4) == 0,
                .selected = (slot == 0),
            };
        }

        draw_ctx.cards = card_metas[0..count_this_page];
        draw_ctx.drawn_cards = 0;
        comp.full_damage = true;
        const res = comp.compose(&front);
        try std.testing.expectEqual(@as(u16, @intCast(count_this_page)), draw_ctx.drawn_cards);
        try std.testing.expect(res.drawn_layers == 2);
        try std.testing.expect(res.surface_crc32 != 0);
        page_crcs[page_idx] = res.surface_crc32;
        total_cards_rendered += draw_ctx.drawn_cards;
    }

    try std.testing.expectEqual(@as(usize, 64), total_cards_rendered);
    try std.testing.expectEqual(@as(usize, 11), page_idx);
    try std.testing.expect(page_crcs[0] != page_crcs[1]);

    // Verify Dark-mode single-pass inversion and card hit-testing on the last page.
    comp.theme = .dark;
    const dark_res = comp.compose(&front);
    try std.testing.expect(dark_res.dark_inverted);
    try std.testing.expect(dark_res.surface_crc32 != page_crcs[page_idx - 1]);
    const lay0 = thumb_grid.cardLayout(grid_cfg, 0).?;
    try std.testing.expectEqual(
        @as(?u16, 0),
        thumb_grid.hitTestCard(grid_cfg, lay0.card_rect.x + 4, lay0.card_rect.y + 4),
    );

    // Finalize 'FBK1' backup and seal inside 'RA8B' XChaCha20-Poly1305 envelope via TrustZone KeyStore.
    const fbk_archive = try bundle_writer.finish();
    var ks = keystore.KeyStore.init();
    const raw_key: [32]u8 = @splat(0xA5);
    const key_handle = try ks.importKey(
        .secure,
        .nsc_callable,
        keystore.KeyPurpose.aead,
        false,
        &raw_key,
    );

    var entropy = DeterministicEntropy{};
    const device_prefix = [_]u8{ 0x52, 0x41, 0x38, 0x50, 0x01, 0x01, 0x00, 0x42 };
    const env_buf = try alloc.alloc(u8, sealed_backup.sealedSize(fbk_archive.len));
    defer alloc.free(env_buf);

    const envelope = try sealed_backup.sealWithKeyStore(
        &ks,
        .non_secure,
        key_handle,
        entropy.source(),
        .{
            .backup_epoch = 7,
            .created_unix_s = 1_766_620_000,
            .device_id_prefix = device_prefix,
            .context_label = "RA8-LIB64-BACKUP",
        },
        fbk_archive,
        env_buf,
    );

    const hdr = try sealed_backup.inspectHeader(envelope);
    try std.testing.expectEqual(@as(u32, 7), hdr.backup_epoch);
    try std.testing.expectEqual(@as(u32, @intCast(fbk_archive.len)), hdr.payload_len);

    // Unseal and verify every single one of the 64 'FBK1' book sections round-trips intact.
    const plain_buf = try alloc.alloc(u8, fbk_archive.len);
    defer alloc.free(plain_buf);
    const unsealed = try sealed_backup.unsealWithKeyStore(
        &ks,
        .non_secure,
        key_handle,
        .{
            .min_backup_epoch = 7,
            .expected_device_id_prefix = device_prefix,
            .context_label = "RA8-LIB64-BACKUP",
        },
        envelope,
        plain_buf,
    );
    try std.testing.expectEqualSlices(u8, fbk_archive, unsealed.plaintext);

    var reader_fbk = try backup_bundle.BundleReader.open(unsealed.plaintext);
    var sec_count: usize = 0;
    while (try reader_fbk.nextSection()) |sec| {
        try std.testing.expectEqual(backup_bundle.SectionKind.bookmarks, sec.kind);
        try std.testing.expect(std.mem.startsWith(u8, sec.key, "book_"));
        try std.testing.expect(std.mem.indexOf(u8, sec.payload, "spine=") != null);
        sec_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 64), sec_count);

    // Adversarial checks: rollback rejection, ciphertext tamper rejection, and secret exclusion.
    try std.testing.expectError(
        error.EpochRollback,
        sealed_backup.unsealWithKeyStore(
            &ks,
            .non_secure,
            key_handle,
            .{ .min_backup_epoch = 8, .context_label = "RA8-LIB64-BACKUP" },
            envelope,
            plain_buf,
        ),
    );
    env_buf[env_buf.len - 1] ^= 0x01;
    try std.testing.expectError(
        error.AuthenticationFailed,
        sealed_backup.unsealWithKeyStore(
            &ks,
            .non_secure,
            key_handle,
            .{ .min_backup_epoch = 7, .context_label = "RA8-LIB64-BACKUP" },
            env_buf,
            plain_buf,
        ),
    );

    var bad_fbk: [256]u8 = undefined;
    var bad_w = try backup_bundle.BundleWriter.init(&bad_fbk, 1, 1);
    try std.testing.expectError(
        error.SecretDataForbidden,
        bad_w.addSection(.bookmarks, "wifi_psk", "psk=DoNotBackupMe"),
    );
    ks.zeroizeAll();
}

test "TlsPinning enforces fail-closed OPDS/KOSync/OTA rules, rotation, and serialization" {
    var table = tls_pinning.TlsPinTable.init();
    const p1 = tls_pinning.computeSpkiSha256("opds-primary-spki-v1");
    const b1 = tls_pinning.computeSpkiSha256("opds-backup-spki-v2");
    const b2 = tls_pinning.computeSpkiSha256("opds-backup-spki-v3");
    const rogue = tls_pinning.computeSpkiSha256("rogue-mitm-spki");

    // Critical services MUST refuse report_only / non-fail-closed policy.
    try std.testing.expectError(
        error.PolicyMustBeFailClosed,
        table.upsert(.opds, "books.example.org", p1, b1, 1_700_000_000, 1_800_000_000, 1, .report_only),
    );

    try table.upsert(.opds, "books.example.org", p1, b1, 1_700_000_000, 1_800_000_000, 1, .fail_closed);
    try table.upsert(.kosync, "sync.example.org", p1, b1, 1_700_000_000, 1_800_000_000, 1, .fail_closed);
    try table.upsert(.ota, "ota.example.org", p1, b1, 1_700_000_000, 1_800_000_000, 1, .fail_closed);

    // Fail-closed on unset clock, unpinned host, rogue SPKI, and expired timestamp.
    try std.testing.expectError(error.ClockUnset, table.validatePeerSpki(.opds, "books.example.org", p1, 0));
    try std.testing.expectError(error.HostNotPinned, table.validatePeerSpki(.opds, "evil.example.org", p1, 1_750_000_000));
    try std.testing.expectError(error.PinMismatch, table.validatePeerSpki(.kosync, "sync.example.org", rogue, 1_750_000_000));
    try std.testing.expectError(error.PinExpired, table.validatePeerSpki(.ota, "ota.example.org", p1, 1_850_000_000));

    // Primary and backup pins validate cleanly; zero-downtime rotation promotes backup -> primary.
    const v1 = try table.validatePeerSpki(.opds, "books.example.org", p1, 1_750_000_000);
    try std.testing.expectEqual(tls_pinning.PinMatchKind.matched_primary, v1.matched);

    try table.rotatePins(.opds, "books.example.org", b2, 1_750_000_000, 1_900_000_000, 2);
    try std.testing.expectError(error.PinMismatch, table.validatePeerSpki(.opds, "books.example.org", p1, 1_760_000_000));
    const v2 = try table.validatePeerSpki(.opds, "books.example.org", b1, 1_760_000_000);
    try std.testing.expectEqual(tls_pinning.PinMatchKind.matched_primary, v2.matched);

    // Persistence round-trip preserves rotated pins.
    var wire: [4096]u8 = undefined;
    const blob = try table.serialize(&wire);
    var reloaded = try tls_pinning.TlsPinTable.deserialize(blob);
    try std.testing.expectEqual(@as(usize, 3), reloaded.count());
    const v3 = try reloaded.validatePeerSpki(.opds, "books.example.org", b2, 1_760_000_000);
    try std.testing.expectEqual(tls_pinning.PinMatchKind.matched_backup, v3.matched);
}

test "Bounded-memory SyncQueue preserves all protected annotations under 64-book eviction pressure" {
    var q = sync_queue.SyncQueue(32).init(.{});

    // Enqueue 16 protected user highlights/bookmarks first.
    for (0..16) |i| {
        var key_buf: [24]u8 = undefined;
        const k = std.fmt.bufPrint(&key_buf, "prot-book-{d:0>2}", .{i}) catch unreachable;
        const kind: sync_queue.MutationKind = if (i % 2 == 0) .highlight else .user_note;
        const m = try sync_queue.Mutation.init(kind, k, @intCast(i), i + 1, 1_000 + i, "keep-me");
        const res = try q.enqueue(m);
        try std.testing.expect(!res.coalesced);
    }

    // Flood 64 distinct non-protected progress updates through a 32-slot queue.
    for (0..64) |i| {
        var key_buf: [24]u8 = undefined;
        const k = std.fmt.bufPrint(&key_buf, "prog-book-{d:0>2}", .{i}) catch unreachable;
        const m = try sync_queue.Mutation.init(.kosync_progress, k, 0, 100 + i, 2_000 + i, "pg=5");
        _ = try q.enqueue(m);
    }

    // Ring must stay bounded at capacity 32, evict only progress entries, and retain 100% of 16 protected annotations.
    try std.testing.expectEqual(@as(usize, 32), q.count());
    try std.testing.expectEqual(@as(usize, 16), q.protectedCount());
    try std.testing.expectEqual(@as(u32, 48), q.evicted_count);
}

fn buildMultiEntryStoredZip(out: []u8, entries: []const struct { name: []const u8, body: []const u8 }) usize {
    var pos: usize = 0;
    var lfh_offsets: [8]u32 = @splat(0);
    for (entries, 0..) |e, idx| {
        lfh_offsets[idx] = @intCast(pos);
        const crc = reader.zip_reader.ieeeCrc32(e.body);
        std.mem.writeInt(u32, out[pos..][0..4], 0x0403_4b50, .little);
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 6 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 8 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 10 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 12 ..][0..2], 0, .little);
        std.mem.writeInt(u32, out[pos + 14 ..][0..4], crc, .little);
        std.mem.writeInt(u32, out[pos + 18 ..][0..4], @intCast(e.body.len), .little);
        std.mem.writeInt(u32, out[pos + 22 ..][0..4], @intCast(e.body.len), .little);
        std.mem.writeInt(u16, out[pos + 26 ..][0..2], @intCast(e.name.len), .little);
        std.mem.writeInt(u16, out[pos + 28 ..][0..2], 0, .little);
        pos += 30;
        @memcpy(out[pos .. pos + e.name.len], e.name);
        pos += e.name.len;
        @memcpy(out[pos .. pos + e.body.len], e.body);
        pos += e.body.len;
    }

    const cd_offset: u32 = @intCast(pos);
    for (entries, 0..) |e, idx| {
        const crc = reader.zip_reader.ieeeCrc32(e.body);
        std.mem.writeInt(u32, out[pos..][0..4], 0x0201_4b50, .little);
        std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 6 ..][0..2], 20, .little);
        std.mem.writeInt(u16, out[pos + 8 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 10 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 12 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 14 ..][0..2], 0, .little);
        std.mem.writeInt(u32, out[pos + 16 ..][0..4], crc, .little);
        std.mem.writeInt(u32, out[pos + 20 ..][0..4], @intCast(e.body.len), .little);
        std.mem.writeInt(u32, out[pos + 24 ..][0..4], @intCast(e.body.len), .little);
        std.mem.writeInt(u16, out[pos + 28 ..][0..2], @intCast(e.name.len), .little);
        std.mem.writeInt(u16, out[pos + 30 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 32 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 34 ..][0..2], 0, .little);
        std.mem.writeInt(u16, out[pos + 36 ..][0..2], 0, .little);
        std.mem.writeInt(u32, out[pos + 38 ..][0..4], 0, .little);
        std.mem.writeInt(u32, out[pos + 42 ..][0..4], lfh_offsets[idx], .little);
        pos += 46;
        @memcpy(out[pos .. pos + e.name.len], e.name);
        pos += e.name.len;
    }

    const cd_size: u32 = @intCast(pos - cd_offset);
    std.mem.writeInt(u32, out[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, out[pos + 4 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], @intCast(entries.len), .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], @intCast(entries.len), .little);
    std.mem.writeInt(u32, out[pos + 12 ..][0..4], cd_size, .little);
    std.mem.writeInt(u32, out[pos + 16 ..][0..4], cd_offset, .little);
    std.mem.writeInt(u16, out[pos + 20 ..][0..2], 0, .little);
    pos += 22;
    return pos;
}

test "Adversarial synthetic EPUB3 archives fail closed on corrupt ZIP/container/OPF and recover cleanly on valid UTF-8 RTL EPUB3" {
    var zip_buf: [4096]u8 = @splat(0);
    var scratch: [4096]u8 = undefined;

    // 1. Zip-slip rootfile path inside META-INF/container.xml fails closed.
    const z_slip_len = buildMultiEntryStoredZip(&zip_buf, &.{
        .{ .name = "META-INF/container.xml", .body = "<container><rootfiles><rootfile full-path=\"../escape.opf\"/></rootfiles></container>" },
    });
    try std.testing.expectError(error.MissingRootfile, reader.catalog_scanner.scanEpubBytes(zip_buf[0..z_slip_len], &scratch));

    // 2. Valid container pointing to missing OPF fails closed with EntryNotFound.
    const z_miss_len = buildMultiEntryStoredZip(&zip_buf, &.{
        .{ .name = "META-INF/container.xml", .body = "<container><rootfiles><rootfile full-path=\"OEBPS/missing.opf\"/></rootfiles></container>" },
    });
    try std.testing.expectError(error.EntryNotFound, reader.catalog_scanner.scanEpubBytes(zip_buf[0..z_miss_len], &scratch));

    // 3. OPF with empty spine fails closed with InvalidOpf.
    const z_empty_spine = buildMultiEntryStoredZip(&zip_buf, &.{
        .{ .name = "META-INF/container.xml", .body = "<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>" },
        .{ .name = "OEBPS/content.opf", .body = "<package><metadata><dc:title>NoSpine</dc:title></metadata><manifest/><spine/></package>" },
    });
    try std.testing.expectError(error.InvalidOpf, reader.catalog_scanner.scanEpubBytes(zip_buf[0..z_empty_spine], &scratch));

    // 4. Valid synthetic EPUB3 with entities, RTL progression, and chapters scans cleanly into LibraryShelf.
    const valid_opf =
        "<package version=\"3.0\"><metadata>" ++
        "<dc:title>Waves &amp; Light &#x2014; Vol. 1</dc:title>" ++
        "<dc:creator>Ada Lovelace</dc:creator>" ++
        "<dc:language>ja</dc:language>" ++
        "</metadata><manifest>" ++
        "<item id=\"c1\" href=\"ch1.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "</manifest><spine page-progression-direction=\"rtl\"><itemref idref=\"c1\"/></spine></package>";
    const z_ok_len = buildMultiEntryStoredZip(&zip_buf, &.{
        .{ .name = "mimetype", .body = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .body = "<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>" },
        .{ .name = "OEBPS/content.opf", .body = valid_opf },
        .{ .name = "OEBPS/ch1.xhtml", .body = "<html><head/><script src=\"x.js\"/><body><p>Hello EPUB3</p></body></html>" },
    });
    const info = try reader.catalog_scanner.scanEpubBytes(zip_buf[0..z_ok_len], &scratch);
    try std.testing.expectEqualStrings("Waves & Light \xE2\x80\x94 Vol. 1", info.title());
    try std.testing.expectEqualStrings("Ada Lovelace", info.author());
    try std.testing.expect(info.rtl_progression);
    try std.testing.expectEqual(@as(u32, 1), info.spine_count);
    try std.testing.expectEqual(@as(u32, 4), info.zip_file_count);

    var shelf = reader.LibraryShelf{};
    const added = try shelf.addBook(info.toLibraryBookInput("/books/synth.epub", 1_766_700_000));
    try std.testing.expectEqual(info.bookId32(), added.id);
    try std.testing.expectEqual(@as(usize, 1), shelf.book_count);
}
