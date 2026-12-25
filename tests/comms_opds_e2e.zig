//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end cross-library integration tests for `bsikar/ra8-ereader` wiring:
//! - `fw_drv_comms.{http_client,tls_pin,wifi_policy,fat32,fat32_atomic}`
//! - `fw_os_sync.{opds_catalog,kosync_codec,sync_journal,sync_scheduler,backup_bundle}`
//! - `fw_os_security.{tls_pinning,sealed_backup}`
//!
//! Exercises HTTP/1.1 keep-alive/chunked/smuggling refusal, 304 ETag reuse,
//! captive-portal sync gating + reconnect backoff, dual-layer SPKI TLS pinning,
//! OPDS CRLF rejection, KOSync RFC 8259 JSON + crash-safe WAL, `'FBK1'` sealed
//! AEAD backup, and atomic FAT32 write/rename/rollback on mid-write fault.

const std = @import("std");
const testing = std.testing;

const comms = @import("fw_drv_comms");
const sync = @import("fw_os_sync");
const sec = @import("fw_os_security");

/// Scripted in-memory HTTP/1.1 transport recording outbound requests and
/// replaying canned wire responses byte-for-byte.
const MockHttpTransport = struct {
    tx_buf: [2048]u8 = @splat(0),
    tx_len: usize = 0,
    rx_data: []const u8 = "",
    rx_pos: usize = 0,
    max_chunk_read: usize = 64,

    fn transport(self: *MockHttpTransport) comms.Transport {
        return .{
            .ptr = @ptrCast(self),
            .writeAll = writeAllFn,
            .readSome = readSomeFn,
        };
    }

    fn setResponse(self: *MockHttpTransport, data: []const u8) void {
        self.rx_data = data;
        self.rx_pos = 0;
    }

    fn resetTx(self: *MockHttpTransport) void {
        self.tx_len = 0;
    }

    fn txSlice(self: *const MockHttpTransport) []const u8 {
        return self.tx_buf[0..self.tx_len];
    }

    fn writeAllFn(raw: *anyopaque, bytes: []const u8) comms.HttpError!void {
        const self: *MockHttpTransport = @ptrCast(@alignCast(raw));
        if (self.tx_len + bytes.len > self.tx_buf.len) return comms.HttpError.BufferTooSmall;
        @memcpy(self.tx_buf[self.tx_len .. self.tx_len + bytes.len], bytes);
        self.tx_len += bytes.len;
    }

    fn readSomeFn(raw: *anyopaque, out: []u8) comms.HttpError!usize {
        const self: *MockHttpTransport = @ptrCast(@alignCast(raw));
        if (self.rx_pos >= self.rx_data.len) return 0;
        const avail = self.rx_data.len - self.rx_pos;
        const n = @min(@min(avail, out.len), self.max_chunk_read);
        @memcpy(out[0..n], self.rx_data[self.rx_pos .. self.rx_pos + n]);
        self.rx_pos += n;
        return n;
    }
};

/// Deterministic in-memory FAT32 disk with fault-injection for atomic write
/// and rollback verification.
const MockFat32Disk = struct {
    sectors: [48][comms.SECTOR_SIZE]u8 = @splat(@splat(0)),
    inserted: bool = true,
    write_protected: bool = false,
    sync_calls: u32 = 0,
    fail_write_after: ?u32 = null,
    writes_seen: u32 = 0,

    fn initFormatted() MockFat32Disk {
        var d = MockFat32Disk{};
        var bpb = &d.sectors[0];
        std.mem.writeInt(u16, bpb[11..13], 512, .little);
        bpb[13] = 1; // sectors_per_cluster
        std.mem.writeInt(u16, bpb[14..16], 2, .little); // reserved_sectors
        bpb[16] = 2; // num_fats
        std.mem.writeInt(u32, bpb[32..36], 48, .little); // total_sectors
        std.mem.writeInt(u32, bpb[36..40], 2, .little); // fat_size_sectors
        std.mem.writeInt(u32, bpb[44..48], 2, .little); // root_cluster
        bpb[510] = 0x55;
        bpb[511] = 0xAA;

        d.setFatBoth(0, 0x0FFF_FFF8);
        d.setFatBoth(1, 0x0FFF_FFFF);
        d.setFatBoth(2, 0x0FFF_FFFF);
        return d;
    }

    fn setFatBoth(self: *MockFat32Disk, cluster: u32, val: u32) void {
        const sec_off = (cluster * 4) / 512;
        const ent_off = (cluster * 4) % 512;
        std.mem.writeInt(u32, self.sectors[2 + sec_off][ent_off..][0..4], val, .little);
        std.mem.writeInt(u32, self.sectors[4 + sec_off][ent_off..][0..4], val, .little);
    }

    fn io(self: *MockFat32Disk) comms.BlockIo {
        return .{
            .ptr = @ptrCast(self),
            .isCardInserted = isInsertedFn,
            .isWriteProtected = isWriteProtectedFn,
            .readCidCsd = readCidCsdFn,
            .readSector = readSectorFn,
            .writeSector = writeSectorFn,
            .syncHardware = syncHardwareFn,
        };
    }

    fn isInsertedFn(raw: *anyopaque) bool {
        const self: *MockFat32Disk = @ptrCast(@alignCast(raw));
        return self.inserted;
    }

    fn isWriteProtectedFn(raw: *anyopaque) bool {
        const self: *MockFat32Disk = @ptrCast(@alignCast(raw));
        return self.write_protected;
    }

    fn readCidCsdFn(_: *anyopaque, cid: *[16]u8, csd: *[16]u8) comms.BusError!void {
        @memset(cid, 0);
        @memset(csd, 0);
    }

    fn readSectorFn(raw: *anyopaque, lba: u32, out: *[comms.SECTOR_SIZE]u8) comms.BusError!void {
        const self: *MockFat32Disk = @ptrCast(@alignCast(raw));
        if (lba >= self.sectors.len) return comms.BusError.OutOfRange;
        out.* = self.sectors[lba];
    }

    fn writeSectorFn(raw: *anyopaque, lba: u32, data: *const [comms.SECTOR_SIZE]u8) comms.BusError!void {
        const self: *MockFat32Disk = @ptrCast(@alignCast(raw));
        if (self.write_protected) return comms.BusError.WriteProtected;
        if (lba >= self.sectors.len) return comms.BusError.OutOfRange;
        if (self.fail_write_after) |limit| {
            if (self.writes_seen >= limit) return comms.BusError.IoError;
        }
        self.writes_seen += 1;
        self.sectors[lba] = data.*;
    }

    fn syncHardwareFn(raw: *anyopaque) comms.BusError!void {
        const self: *MockFat32Disk = @ptrCast(@alignCast(raw));
        self.sync_calls += 1;
    }
};

const DeterministicEntropy = struct {
    counter: u64 = 0x1357_9BDF_2468_ACE0,

    fn source(self: *DeterministicEntropy) sec.EntropySource {
        return .{
            .ptr = @ptrCast(self),
            .fill = fillFn,
        };
    }

    fn fillFn(ctx: *anyopaque, dst: []u8) bool {
        const self: *DeterministicEntropy = @ptrCast(@alignCast(ctx));
        for (dst) |*b| {
            self.counter = self.counter *% 6364136223846793005 +% 1442695040888963407;
            b.* = @truncate(self.counter >> 56);
        }
        return true;
    }
};

test "E2E HTTP/1.1 keep-alive chunked OPDS feed, 304 ETag reuse, and TE smuggling refusal" {
    const feed_chunk_a =
        "<feed xmlns=\"http://www.w3.org/2005/Atom\">" ++
        "<title>RA8 Shelf</title>" ++
        "<link rel=\"search\" href=\"/opds/search?q={searchTerms}\"/>" ++
        "<link rel=\"next\" href=\"/opds/books?p=2\"/>";
    const feed_chunk_b =
        "<entry><id>u1</id><title>Dune</title><author><name>Frank Herbert</name></author>" ++
        "<link rel=\"http://opds-spec.org/acquisition\" type=\"application/epub+zip\" href=\"/dl/dune.epub\" length=\"2048000\"/></entry>" ++
        "<entry><id>u2</id><title>Legacy Mobi</title>" ++
        "<link rel=\"http://opds-spec.org/acquisition\" type=\"application/x-mobipocket-ebook\" href=\"/dl/old.mobi\" length=\"1000\"/></entry>" ++
        "</feed>";

    var resp1_buf: [1536]u8 = undefined;
    const resp1 = try std.fmt.bufPrint(
        &resp1_buf,
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/atom+xml\r\n" ++
            "ETag: \"opds-v42\"\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "Connection: keep-alive\r\n" ++
            "\r\n" ++
            "{x}\r\n{s}\r\n" ++
            "{x}\r\n{s}\r\n" ++
            "0\r\n\r\n",
        .{ feed_chunk_a.len, feed_chunk_a, feed_chunk_b.len, feed_chunk_b },
    );

    var wire = MockHttpTransport{};
    wire.setResponse(resp1);
    var client = comms.HttpClient.init(wire.transport());

    // 1. Stream chunked OPDS feed over keep-alive HTTP/1.1.
    const head1 = try client.send(.{
        .method = .get,
        .host = "opds.library.example",
        .path = "/opds/books?p=1",
    });
    try testing.expectEqual(@as(u16, 200), head1.status_code);
    try testing.expect(head1.chunked);
    try testing.expectEqualStrings("\"opds-v42\"", head1.etag());

    var body_buf: [1024]u8 = undefined;
    var body_len: usize = 0;
    while (true) {
        const n = try client.readBody(body_buf[body_len..]);
        if (n == 0) break;
        body_len += n;
    }
    try testing.expect(client.canReuseConnection());

    // Parse streamed XML with fw_os_sync.opds_catalog.
    const page = try sync.opds_catalog.parseOpdsFeed(body_buf[0..body_len], sync.FormatMask.all);
    try testing.expectEqualStrings("RA8 Shelf", page.titleSlice());
    try testing.expectEqual(@as(usize, 1), page.entry_count);
    try testing.expectEqual(@as(usize, 1), page.filtered_out_count);
    try testing.expectEqualStrings("Dune", page.entries[0].titleSlice());
    const next_href = page.nextHref() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/opds/books?p=2", next_href);

    // 2. Reuse the same keep-alive socket for conditional GET -> 304 Not Modified.
    wire.resetTx();
    wire.setResponse(
        "HTTP/1.1 304 Not Modified\r\n" ++
            "ETag: \"opds-v42\"\r\n" ++
            "Connection: keep-alive\r\n" ++
            "\r\n",
    );
    const cond = try client.sendConditional(.{
        .method = .get,
        .host = "opds.library.example",
        .path = "/opds/books?p=1",
    }, head1.etag());
    try testing.expectEqual(comms.ConditionalStatus.not_modified, cond.status);
    try testing.expect(std.mem.indexOf(u8, wire.txSlice(), "If-None-Match: \"opds-v42\"\r\n") != null);
    try testing.expect(client.canReuseConnection());

    // 3. Smuggled duplicate Transfer-Encoding + Content-Length must fail closed.
    wire.setResponse(
        "HTTP/1.1 200 OK\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "Content-Length: 5\r\n" ++
            "\r\n" ++
            "5\r\nhello\r\n0\r\n\r\n",
    );
    try testing.expectError(
        comms.HttpError.SmugglingDetected,
        client.send(.{ .method = .get, .host = "opds.library.example", .path = "/evil" }),
    );
    try testing.expect(!client.canReuseConnection());
}

test "E2E captive-portal sync gating with SyncScheduler and Wi-Fi reconnect backoff" {
    var wire = MockHttpTransport{};
    var client = comms.HttpClient.init(wire.transport());
    var portal = comms.CaptivePortalFsm.init(.{
        .probe_host = "connectivity.example.org",
        .probe_path = "/generate_204",
        .expected_status = 204,
        .reprobe_interval_ms = 15_000,
    });
    var sched = sync.SyncScheduler.init(.{});

    // Hotel Wi-Fi redirects probe -> portal detected -> background sync deferred.
    wire.setResponse(
        "HTTP/1.1 302 Found\r\n" ++
            "Location: http://portal.hotel.example/login\r\n" ++
            "Content-Length: 0\r\n" ++
            "Connection: close\r\n" ++
            "\r\n",
    );
    const st1 = portal.runProbe(&client, 1_000);
    try testing.expectEqual(comms.PortalState.portal_detected, st1);
    try testing.expect(!portal.isSyncAllowed());
    try testing.expectEqualStrings("http://portal.hotel.example/login", portal.portalUrl());

    const gate_blocked = sched.evaluate(.kosync_delta, .{
        .battery_pct = 85,
        .wifi_connected = portal.isSyncAllowed(),
        .wifi_just_woke = true,
        .pending_kosync_deltas = 3,
        .now_ms = 1_500,
    });
    try testing.expectEqual(sync.GateAction.defer_job, gate_blocked.action);
    try testing.expectEqual(sync.GateReason.no_wifi, gate_blocked.reason);

    // After user signs into captive portal, re-probe returns 204 -> sync unlocked!
    client.resetConnection();
    wire.setResponse("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n");
    const st2 = portal.runProbe(&client, 20_000);
    try testing.expectEqual(comms.PortalState.portal_authenticated, st2);
    try testing.expect(portal.isSyncAllowed());

    const gate_ok = sched.evaluate(.kosync_delta, .{
        .battery_pct = 85,
        .wifi_connected = portal.isSyncAllowed(),
        .wifi_just_woke = true,
        .pending_kosync_deltas = 3,
        .now_ms = 20_500,
    });
    try testing.expectEqual(sync.GateAction.run_batched, gate_ok.action);
    try testing.expectEqual(@as(u8, 3), gate_ok.recommended_batch_limit);

    // Wi-Fi reconnect backoff grows monotonically and resets after stable dwell.
    var backoff = comms.ReconnectBackoff.init(.{
        .base_ms = 1_000,
        .max_ms = 16_000,
        .stable_reset_ms = 30_000,
        .jitter_pct = 0,
    });
    const w1 = backoff.recordDisconnect(10_000, .link_lost);
    const w2 = backoff.recordFailure(11_000);
    try testing.expect(w2 >= w1);
    try testing.expect(!backoff.canAttempt(11_500));
    backoff.recordConnected(20_000);
    try testing.expect(!backoff.tickStable(40_000));
    try testing.expect(backoff.tickStable(55_000));
}

test "E2E dual-layer SPKI TLS pinning fail-closed enforcement across security and comms" {
    const primary_spki = sec.tls_pinning.computeSpkiSha256("RA8-OPDS-PRIMARY-SPKI-V1");
    const backup_spki = sec.tls_pinning.computeSpkiSha256("RA8-OPDS-BACKUP-SPKI-V2");
    const next_backup = sec.tls_pinning.computeSpkiSha256("RA8-OPDS-BACKUP-SPKI-V3");
    const attacker_spki = sec.tls_pinning.computeSpkiSha256("MITM-ROGUE-SPKI");

    // Layer 1: fw_os_security.TlsPinTable (epoch + expiry + mandatory fail-closed).
    var table = sec.TlsPinTable.init();
    try table.upsert(
        .opds,
        "opds.library.example",
        primary_spki,
        backup_spki,
        1_700_000_000,
        1_900_000_000,
        1,
        .fail_closed,
    );

    const now_s: u64 = 1_798_070_400;
    const ok_res = try table.validatePeerSpki(.opds, "opds.library.example", primary_spki, now_s);
    try testing.expectEqual(sec.PinMatchKind.matched_primary, ok_res.matched);
    try testing.expectError(
        sec.PinError.PinMismatch,
        table.validatePeerSpki(.opds, "opds.library.example", attacker_spki, now_s),
    );

    // Zero-downtime rotation promotes backup -> primary and rejects epoch rollback.
    try table.rotatePins(.opds, "opds.library.example", next_backup, 1_750_000_000, 1_950_000_000, 2);
    const rot_res = try table.validatePeerSpki(.opds, "opds.library.example", backup_spki, now_s);
    try testing.expectEqual(sec.PinMatchKind.matched_primary, rot_res.matched);
    try testing.expectError(
        sec.PinError.EpochRollback,
        table.rotatePins(.opds, "opds.library.example", primary_spki, 1_750_000_000, 1_950_000_000, 1),
    );

    // Layer 2: fw_drv_comms.PinStore wired onto HttpClient fails closed on MITM SPKI.
    var store = comms.PinStore.init(.{ .require_pin_for_all_hosts = true });
    try store.addPin("opds.library.example", .spki_sha256, backup_spki, false);
    try store.addPin("opds.library.example", .spki_sha256, next_backup, true);

    var wire = MockHttpTransport{};
    var client = comms.HttpClient.init(wire.transport());
    client.setPinVerifier(store.verifier());

    try client.verifyPeerPin("opds.library.example", 443, .spki_sha256, &backup_spki);
    try testing.expectError(
        comms.HttpError.TlsPinRejected,
        client.verifyPeerPin("opds.library.example", 443, .spki_sha256, &attacker_spki),
    );
    try testing.expect(!client.canReuseConnection());
}

test "E2E OPDS CRLF search rejection, KOSync RFC 8259 HTTP sync, and crash-safe WAL recovery" {
    // 1. OPDS search URL builder blocks CRLF injection.
    var url_buf: [256]u8 = undefined;
    const safe_url = try sync.opds_catalog.buildSearchUrl("/opds/search?q={searchTerms}", "sci-fi & dune", &url_buf);
    try testing.expectEqualStrings("/opds/search?q=sci-fi%20%26%20dune", safe_url);
    try testing.expectError(
        sync.OpdsError.UnsafeQuery,
        sync.opds_catalog.buildSearchUrl("/opds/search?q={searchTerms}", "dune\r\nX-Inject: 1", &url_buf),
    );

    // 2. Format strict RFC 8259 KOSync JSON and send over HTTP/1.1 PUT.
    const md5 = "0123456789abcdef0123456789abcdef";
    const prog = try sync.KosyncProgress.init(md5, "/body/DocFragment[3]/p[8]", 345_000, "RA8-Ereader", "ra8-01", 1_798_070_400);
    var json_buf: [256]u8 = undefined;
    const body = try sync.kosync_codec.formatProgressJson(&prog, &json_buf);

    var path_buf: [64]u8 = undefined;
    const doc_path = try sync.kosync_codec.formatDocumentPath(md5, &path_buf);
    try testing.expectEqualStrings("/syncs/progress/0123456789abcdef0123456789abcdef", doc_path);

    var wire = MockHttpTransport{};
    wire.setResponse("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\n{}");
    var client = comms.HttpClient.init(wire.transport());
    const put_head = try client.send(.{
        .method = .put,
        .host = "sync.koreader.example",
        .path = "/syncs/progress",
        .content_type = "application/json",
        .body = body,
    });
    try testing.expectEqual(@as(u16, 200), put_head.status_code);
    try testing.expect(std.mem.indexOf(u8, wire.txSlice(), "\"percentage\":0.345000") != null);

    // 3. Persist KOSync delta to crash-safe CRC-32 WAL and recover across torn tail.
    const Wal = sync.SyncJournal(1024, 8);
    var wal = Wal.init(10);
    const parsed = try sync.kosync_codec.parseProgressJson(body, .{});
    try wal.appendPut(.kosync_progress, parsed.documentSlice(), 0, 11, 1_000, parsed.progressSlice());
    const committed_len = wal.len;
    try wal.appendPut(.highlight, parsed.documentSlice(), 7, 12, 2_000, "unflushed_tail");

    const torn_len = committed_len + (wal.len - committed_len) / 2;
    const rec = try Wal.recover(wal.storage[0..torn_len]);
    try testing.expect(rec.stats.recovered_from_torn_write);
    try testing.expectEqual(@as(u32, 1), rec.stats.valid_records);
    try testing.expectEqual(@as(u64, 11), rec.stats.high_water_lamport);
}

test "E2E secret-free FBK1 backup -> RA8B AEAD envelope -> atomic FAT32 commit and rollback" {
    // 1. Build secret-free FBK1 archive (adversarial secret rejected).
    var fbk_buf: [512]u8 = undefined;
    var bw = try sync.BundleWriter.init(&fbk_buf, 1_798_070_400, 0x5241_0001);
    try testing.expectError(
        sync.BackupError.SecretDataForbidden,
        bw.addSection(.power_prefs, "WiFi_PSK", "secret-passphrase"),
    );
    try bw.addSection(.bookmarks, "dune.epub", "ch=4,page=88");
    try bw.addSection(.eq_presets, "hd650", "+1.0,0,0,+0.5,0");
    const fbk_bytes = try bw.finish();

    // 2. Seal FBK1 inside XChaCha20-Poly1305 RA8B AEAD envelope.
    var rng = DeterministicEntropy{};
    const raw_key: [32]u8 = @splat(0x42);
    const dev_prefix: [8]u8 = "RA8P1-01".*;
    var sealed_buf: [768]u8 = undefined;
    const envelope = try sec.sealed_backup.sealWithRawKey(
        raw_key,
        rng.source(),
        .{
            .flags = sec.EnvelopeFlags.device_bound,
            .backup_epoch = 3,
            .created_unix_s = 1_798_070_400,
            .device_id_prefix = dev_prefix,
            .context_label = "RA8-BACKUP-V1",
        },
        fbk_bytes,
        &sealed_buf,
    );

    // 3. Atomically write sealed backup to FAT32 with read-back CRC-32 verification.
    var disk = MockFat32Disk.initFormatted();
    var vol = try comms.Fat32Volume.mount(disk.io(), .{ .enforce_min_fat32_clusters = false });
    const expected_crc = std.hash.Crc32.hash(envelope);

    var writer = try comms.AtomicFileWriter.begin(&vol, "/", "BACKUP.RA8", 1);
    try writer.write(envelope);
    const receipt = try writer.commit(.{
        .expected_crc32 = expected_crc,
        .verify_readback = true,
    });
    try testing.expectEqual(@as(u32, @intCast(envelope.len)), receipt.bytes_written);
    try testing.expectEqual(expected_crc, receipt.crc32);
    try testing.expect(disk.sync_calls >= 1);

    // 4. Read back from FAT32 -> unseal AEAD -> parse FBK1 sections.
    var file = try vol.openFile("/BACKUP.RA8");
    var read_buf: [768]u8 = undefined;
    const read_n = try file.read(&read_buf);
    try testing.expectEqual(envelope.len, read_n);

    var plain_buf: [512]u8 = undefined;
    const unsealed = try sec.sealed_backup.unsealWithRawKey(
        raw_key,
        .{
            .min_backup_epoch = 3,
            .expected_device_id_prefix = dev_prefix,
            .context_label = "RA8-BACKUP-V1",
        },
        read_buf[0..read_n],
        &plain_buf,
    );
    var br = try sync.BundleReader.open(unsealed.plaintext);
    try testing.expectEqual(@as(u16, 2), br.header.section_count);
    const s1 = (try br.nextSection()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("dune.epub", s1.key);

    // Tampering with ciphertext fails AEAD authentication and scrubs output buffer.
    read_buf[sec.sealed_backup.header_bytes + 4] ^= 0xFF;
    try testing.expectError(
        sec.SealedBackupError.AuthenticationFailed,
        sec.sealed_backup.unsealWithRawKey(
            raw_key,
            .{
                .min_backup_epoch = 3,
                .expected_device_id_prefix = dev_prefix,
                .context_label = "RA8-BACKUP-V1",
            },
            read_buf[0..read_n],
            &plain_buf,
        ),
    );

    // 5. Simulate mid-write fault during replacement -> rollback keeps v1 intact!
    const free_before_fault = try comms.fat32_atomic.countFreeClusters(&vol);
    disk.fail_write_after = disk.writes_seen + 1;
    var w2 = try comms.AtomicFileWriter.begin(&vol, "/", "BACKUP.RA8", 2);
    var big_v2: [1200]u8 = @splat(0xAB);
    const write_res = w2.write(&big_v2);
    try testing.expectError(comms.AtomicError.IoFailed, write_res);

    // Clear injected fault, abort writer, sweep orphans -> original BACKUP.RA8 untouched!
    disk.fail_write_after = null;
    w2.abort();
    _ = try comms.fat32_atomic.cleanupOrphanTemps(&vol, "/");
    const live_crc = try comms.fat32_atomic.verifyFileCrc32(&vol, "/BACKUP.RA8");
    try testing.expectEqual(expected_crc, live_crc);
    const free_after_rollback = try comms.fat32_atomic.countFreeClusters(&vol);
    try testing.expectEqual(free_before_fault, free_after_rollback);
}

test "E2E corrupt/truncated HTTP responses and malformed OPDS XML feed recovery" {
    var wire = MockHttpTransport{};
    var client = comms.HttpClient.init(wire.transport());

    // 1. Malformed HTTP status line fails cleanly, marks connection non-reusable, and rejects reuse.
    wire.setResponse("GARBAGE_NOT_HTTP\r\n\r\n");
    try testing.expectError(
        comms.HttpError.MalformedStatusLine,
        client.send(.{ .method = .get, .host = "opds.library.example", .path = "/bad" }),
    );
    try testing.expect(!client.canReuseConnection());
    try testing.expectError(
        comms.HttpError.ConnectionClosed,
        client.send(.{ .method = .get, .host = "opds.library.example", .path = "/after-fault" }),
    );

    // 2. Truncated chunked body on a fresh client fails readBody cleanly.
    var client2 = comms.HttpClient.init(wire.transport());
    wire.setResponse(
        "HTTP/1.1 200 OK\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "\r\n" ++
            "20\r\nshort",
    );
    _ = try client2.send(.{ .method = .get, .host = "opds.library.example", .path = "/trunc" });
    var buf: [128]u8 = undefined;
    const first_read = try client2.readBody(&buf);
    try testing.expectEqualStrings("short", buf[0..first_read]);
    try testing.expectError(comms.HttpError.UnexpectedEof, client2.readBody(&buf));

    // 3. Empty/malformed OPDS XML returns zero entries without panicking, then valid feed recovers.
    const corrupt_page = try sync.opds_catalog.parseOpdsFeed("<feed><entry><title>Broken", sync.FormatMask.all);
    try testing.expectEqual(@as(usize, 0), corrupt_page.entry_count);

    const good_xml =
        "<feed><title>Recovered</title>" ++
        "<entry><id>ok1</id><title>Foundation</title>" ++
        "<link rel=\"http://opds-spec.org/acquisition\" type=\"application/epub+zip\" href=\"/dl/f.epub\" length=\"1024\"/></entry>" ++
        "</feed>";
    const ok_page = try sync.opds_catalog.parseOpdsFeed(good_xml, sync.FormatMask.all);
    try testing.expectEqual(@as(usize, 1), ok_page.entry_count);
    try testing.expectEqualStrings("Foundation", ok_page.entries[0].titleSlice());
}

test "E2E Wi-Fi disconnect storm backoff/captive gating and LanDrop PIN lockout/truncated upload abort" {
    // 1. ReconnectBackoff exponential saturation + stable-link reset under 10-drop disconnect storm.
    var backoff = comms.wifi_policy.ReconnectBackoff.init(.{
        .base_ms = 500,
        .max_ms = 8_000,
        .max_attempts = 10,
        .stable_reset_ms = 5_000,
        .jitter_seed = 0x5EED,
    });
    var portal = comms.wifi_policy.CaptivePortalFsm.init(.{});

    var now_ms: u64 = 1_000;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const wait = backoff.recordDisconnect(now_ms, .link_lost);
        portal.resetOnLinkDown();
        try testing.expect(!portal.isSyncAllowed());
        try testing.expect(wait <= 8_000);
        try testing.expect(!backoff.canAttempt(now_ms));
        now_ms += wait + 1;
        if (i + 1 < 10) {
            try testing.expect(backoff.canAttempt(now_ms));
        } else {
            try testing.expect(!backoff.canAttempt(now_ms));
        }
    }
    try testing.expect(backoff.isExhausted());

    // Recover link -> captive redirect still blocks sync -> 204 online unlocks sync -> stable resets backoff.
    backoff.reset();
    _ = backoff.recordDisconnect(now_ms, .link_lost);
    now_ms += 1_000;
    backoff.recordConnected(now_ms);
    var redirect_head = comms.http_client.ResponseHead{ .status_code = 302 };
    const loc = "http://portal.example.invalid/login";
    @memcpy(redirect_head.location_buf[0..loc.len], loc);
    redirect_head.location_len = loc.len;
    _ = portal.evaluateResponse(redirect_head, "", false);
    try testing.expectEqual(comms.wifi_policy.PortalState.portal_detected, portal.state);
    try testing.expect(!portal.isSyncAllowed());

    _ = portal.evaluateResponse(.{ .status_code = 204 }, "", true);
    try testing.expectEqual(comms.wifi_policy.PortalState.portal_authenticated, portal.state);
    try testing.expect(portal.isSyncAllowed());
    try testing.expect(backoff.tickStable(now_ms + 6_000));
    try testing.expect(!backoff.isExhausted());

    // 2. LanDropServer brute-force PIN lockout (429) -> rotatePin recovery + truncated upload sink.abort().
    const TestSink = struct {
        begins: u32 = 0,
        bytes: u64 = 0,
        finishes: u32 = 0,
        aborts: u32 = 0,
        fn beginFn(ptr: *anyopaque, _: []const u8, _: u64) comms.lan_server.LanServerError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.begins += 1;
        }
        fn writeFn(ptr: *anyopaque, chunk: []const u8) comms.lan_server.LanServerError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.bytes += chunk.len;
        }
        fn finishFn(ptr: *anyopaque, _: *const [32]u8, _: u64) comms.lan_server.LanServerError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.finishes += 1;
        }
        fn abortFn(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.aborts += 1;
        }
        fn iface(self: *@This()) comms.lan_server.UploadSink {
            return .{
                .ptr = @ptrCast(self),
                .begin = beginFn,
                .writeChunk = writeFn,
                .finish = finishFn,
                .abort = abortFn,
            };
        }
    };

    var srv = try comms.lan_server.LanDropServer.init(.{
        .pin = "654321".*,
        .max_upload_bytes = 4096,
        .max_failed_attempts = 3,
    });
    var sink = TestSink{};
    var wire = MockHttpTransport{};

    const bad_pin_req =
        "POST /upload HTTP/1.1\r\n" ++
        "Host: 192.0.2.10\r\n" ++
        "X-Pin: 000000\r\n" ++
        "X-Filename: book.epub\r\n" ++
        "Content-Length: 4\r\n" ++
        "\r\nDATA";

    for (0..3) |_| {
        wire.tx_len = 0;
        wire.setResponse(bad_pin_req);
        try testing.expectError(
            comms.lan_server.LanServerError.Unauthorized,
            srv.handleConnection(wire.transport(), sink.iface()),
        );
        try testing.expect(std.mem.indexOf(u8, wire.tx_buf[0..wire.tx_len], "401") != null);
    }
    try testing.expect(srv.isLockedOut());

    // Even the previously valid PIN is rejected with 429 while locked out.
    const good_old_pin_req =
        "POST /upload HTTP/1.1\r\n" ++
        "Host: 192.0.2.10\r\n" ++
        "X-Pin: 654321\r\n" ++
        "X-Filename: book.epub\r\n" ++
        "Content-Length: 4\r\n" ++
        "\r\nDATA";
    wire.tx_len = 0;
    wire.setResponse(good_old_pin_req);
    try testing.expectError(
        comms.lan_server.LanServerError.PinLockedOut,
        srv.handleConnection(wire.transport(), sink.iface()),
    );
    try testing.expect(std.mem.indexOf(u8, wire.tx_buf[0..wire.tx_len], "429") != null);

    // Rotate PIN clears lockout; truncated upload body MUST trigger sink.abort() and never finish().
    try srv.rotatePin("987654".*);
    try testing.expect(!srv.isLockedOut());
    const trunc_req =
        "POST /upload HTTP/1.1\r\n" ++
        "Host: 192.0.2.10\r\n" ++
        "X-Pin: 987654\r\n" ++
        "X-Filename: cut.epub\r\n" ++
        "Content-Length: 32\r\n" ++
        "\r\nPARTIAL";
    wire.tx_len = 0;
    wire.setResponse(trunc_req);
    try testing.expectError(
        comms.lan_server.LanServerError.TruncatedUpload,
        srv.handleConnection(wire.transport(), sink.iface()),
    );
    try testing.expectEqual(@as(u32, 1), sink.begins);
    try testing.expectEqual(@as(u32, 0), sink.finishes);
    try testing.expectEqual(@as(u32, 1), sink.aborts);
}
