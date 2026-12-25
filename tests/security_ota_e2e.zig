//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cross-subsystem end-to-end test suite exercising `fw_os_security`
//! (`device_identity`, `tls_pinning`, `ota_verify`, `sealed_backup`,
//! `encrypted_store`, `audit_log`), `fw_os_sync` (`backup_bundle`,
//! `kosync_codec`, `sync_journal`), and `fw_os_diagnostics` (`flight_recorder`,
//! `support_bundle`, `telemetry_export`) together with zero mocks.

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

const sec = @import("fw_os_security");
const sync = @import("fw_os_sync");
const diag = @import("fw_os_diagnostics");

const DeterministicRng = struct {
    state: u64 = 0xD1CE_F00D_1357_2468,

    fn fill(ctx: *anyopaque, dst: []u8) bool {
        const self: *DeterministicRng = @ptrCast(@alignCast(ctx));
        for (dst) |*b| {
            self.state +%= 0x9E37_79B9_7F4A_7C15;
            var z = self.state;
            z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
            z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
            b.* = @truncate(z ^ (z >> 31));
        }
        return true;
    }

    fn source(self: *DeterministicRng) sec.EntropySource {
        return .{ .ptr = self, .fill = fill };
    }
};

fn makeSeed(seed_byte: u8) [32]u8 {
    var out: [32]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = seed_byte ^ @as(u8, @truncate((i * 31) + 19));
    return out;
}

fn sha256Of(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(data, &out, .{});
    return out;
}

test "e2e factory provisioning lock, non-exportable TrustZone attestation, and SHA-256 audit chain" {
    var ks = sec.KeyStore.init();
    var audit = sec.SecurityAuditLog.init();
    const uid: [16]u8 = .{ 0x52, 0x41, 0x38, 0x50, 0x01, 0x02, 0x03, 0x04, 0x10, 0x20, 0x30, 0x40, 0xA1, 0xB2, 0xC3, 0xD4 };
    var dev = sec.DeviceIdentity.init(uid);

    const dev_seed = makeSeed(0x17);
    const factory_seed = makeSeed(0x83);
    const factory_pub = (try Ed25519.KeyPair.generateDeterministic(factory_seed)).public_key.toBytes();

    // Non-secure caller cannot provision or lock the device.
    try std.testing.expectError(
        error.AccessDenied,
        dev.provision(&ks, .non_secure, dev_seed, 2, 202612, "RA8E-E2E-0001"),
    );
    _ = audit.append(100, .key_access_denied, .warning, 0, 1);

    // Secure-world provisioning imports non-exportable nsc_callable Ed25519 key.
    const id_handle = try dev.provision(&ks, .secure, dev_seed, 2, 202612, "RA8E-E2E-0001");
    _ = audit.append(200, .key_imported, .info, id_handle.slot, 1);

    var leak: [64]u8 = undefined;
    try std.testing.expectError(error.NonExportable, ks.exportKey(.secure, id_handle, &leak));
    try std.testing.expectError(error.AccessDenied, ks.exportKey(.non_secure, id_handle, &leak));

    // Attach factory CA certificate and irreversibly lock production.
    const cert_sig = try sec.device_identity.signFactoryCert(factory_seed, &dev.info);
    try dev.installFactoryCertificate(.secure, factory_pub, cert_sig);

    var prov_blob: [sec.DeviceIdentity.serialized_bytes]u8 = undefined;
    const prov_bytes = try dev.serializePublic(&prov_blob);

    try dev.lockProduction(.secure);
    try std.testing.expect(dev.isProductionLocked());
    try std.testing.expectError(error.ProductionLocked, dev.lockProduction(.secure));
    try std.testing.expectError(
        error.InvalidStateTransition,
        dev.loadPublicMonotonic(prov_bytes, id_handle),
    );

    // Non-secure runtime executes remote attestation challenge/response without key export.
    const fw_v1 = "RA8P1_EREADER_CPU0_FW_V1.0.0";
    const fw_v1_hash = sha256Of(fw_v1);
    const challenge: sec.AttestationChallenge = .{
        .nonce = makeSeed(0xC5),
        .requested_at_epoch_s = 1_760_000_000,
    };
    const report = try dev.attest(&ks, .non_secure, challenge, fw_v1_hash, 3, 0, 5_000);
    try report.verifyWithFactoryCert(&dev.info, factory_pub, challenge.nonce, fw_v1_hash, 3, true);
    _ = audit.append(5_000, .boot_verified, .info, 0, 3);

    // Audit chain holds full integrity across all recorded security transitions.
    const chain = audit.verifyChain();
    try std.testing.expect(chain.valid);
    try std.testing.expectEqual(@as(usize, 3), chain.entries_checked);
}

test "e2e fail-closed TLS SPKI pinning, rotation, expired/unset-clock veto, and KOSync codec dispatch" {
    var pins = sec.TlsPinTable.init();
    var rec = diag.DefaultFlightRecorder.init(.{});
    const t0: u64 = 1_760_000_000;
    const exp_v1: u64 = t0 + (30 * 86400);
    const exp_v2: u64 = t0 + (120 * 86400);

    const kosync_p1 = sec.tls_pinning.computeSpkiSha256("KOSYNC-DER-SPKI-V1");
    const kosync_p2 = sec.tls_pinning.computeSpkiSha256("KOSYNC-DER-SPKI-V2");
    const kosync_p3 = sec.tls_pinning.computeSpkiSha256("KOSYNC-DER-SPKI-V3");

    // Critical services MUST fail closed (report_only rejected).
    try std.testing.expectError(
        error.PolicyMustBeFailClosed,
        pins.upsert(.kosync, "sync.ereader.example", kosync_p1, kosync_p2, t0 - 60, exp_v1, 1, .report_only),
    );
    try pins.upsert(.kosync, "SYNC.ereader.example", kosync_p1, kosync_p2, t0 - 60, exp_v1, 1, .fail_closed);

    // Unset RTC clock (`0`) and expired timestamp MUST veto sync before any payload leaves device.
    try std.testing.expectError(
        error.ClockUnset,
        pins.validatePeerSpki(.kosync, "sync.ereader.example", kosync_p1, 0),
    );
    _ = rec.record(100, .wifi, .warn, 0x0101, 0, "tls_clock_unset");

    try std.testing.expectError(
        error.PinExpired,
        pins.validatePeerSpki(.kosync, "sync.ereader.example", kosync_p1, exp_v1),
    );
    _ = rec.record(200, .wifi, .fault, 0x0102, 1, "tls_pin_expired");

    // Server rotates leaf cert to backup pin `kosync_p2`: connection succeeds and signals rotation.
    const backup_res = try pins.validatePeerSpki(.kosync, "sync.ereader.example", kosync_p2, t0 + 3600);
    try std.testing.expectEqual(sec.PinMatchKind.matched_backup, backup_res.matched);
    try std.testing.expect(backup_res.rotation_recommended);

    // Zero-downtime rotation promotes v2 -> primary and installs v3 -> backup (epoch 2).
    try pins.rotatePins(.kosync, "sync.ereader.example", kosync_p3, t0, exp_v2, 2);
    try std.testing.expectError(
        error.PinMismatch,
        pins.validatePeerSpki(.kosync, "sync.ereader.example", kosync_p1, t0 + 7200),
    );
    const prim_res = try pins.validatePeerSpki(.kosync, "sync.ereader.example", kosync_p2, t0 + 7200);
    try std.testing.expectEqual(sec.PinMatchKind.matched_primary, prim_res.matched);
    try std.testing.expectEqual(@as(u32, 2), prim_res.pin_epoch);

    // After TLS pin check passes, encode & parse a strict RFC 8259 KOReader progress payload.
    const doc_md5 = "0123456789ABCDEF0123456789abcdef";
    var path_buf: [64]u8 = undefined;
    const path = try sync.kosync_codec.formatDocumentPath(doc_md5, &path_buf);
    try std.testing.expectEqualStrings("/syncs/progress/0123456789abcdef0123456789abcdef", path);

    const prog = try sync.KosyncProgress.init(
        doc_md5,
        "/body/DocFragment[4]/body/p[12]/text().0",
        425_000,
        "RA8-Ereader",
        "ra8e-unit-0001",
        @intCast(t0 + 7200),
    );
    var json_buf: [512]u8 = undefined;
    const json = try sync.kosync_codec.formatProgressJson(&prog, &json_buf);
    const parsed = try sync.kosync_codec.parseProgressJson(json, .{ .clamp_percentage = true });
    try std.testing.expectEqual(@as(u16, 425), parsed.percentagePermille());
    try std.testing.expectEqualStrings(prog.progressSlice(), parsed.progressSlice());

    // Adversarial CRLF injection in KOSync progress field is strictly rejected.
    try std.testing.expectError(
        error.ControlCharForbidden,
        sync.KosyncProgress.init(doc_md5, "p[1]\r\nX-Injected: 1", 100_000, "RA8", "u1", 10),
    );
    try std.testing.expectEqual(@as(usize, 2), rec.len());
}

test "e2e streaming OTA verification with board-ID, downgrade, tamper, and rollback guards + re-attestation" {
    var ks = sec.KeyStore.init();
    var audit = sec.SecurityAuditLog.init();
    var epochs: sec.EpochStore = .{};
    try epochs.advance(sec.EpochSlot.ota_cpu0_floor, 5);

    const ota_seed = makeSeed(0x61);
    const ota_pub = (try Ed25519.KeyPair.generateDeterministic(ota_seed)).public_key.toBytes();
    var ring = sec.KeyRing.init();
    try ring.addKey(701, ota_pub, sec.DomainMask.all_ota, 1);
    const rev = sec.RevocationList.init();

    // Provision & lock device identity so post-OTA attestation proves new firmware hash & epoch.
    var dev = sec.DeviceIdentity.init(@splat(0x3C));
    _ = try dev.provision(&ks, .secure, makeSeed(0x27), 3, 202612, "RA8E-OTA-01");
    try dev.lockProduction(.secure);

    var fw_v2: [768]u8 = undefined;
    for (&fw_v2, 0..) |*b, i| b.* = @truncate((i * 23) ^ 0xA5);
    const fw_v2_hash = sha256Of(&fw_v2);

    const policy: sec.OtaDevicePolicy = .{
        .expected_board_id = 0x5241_3850,
        .hardware_rev = 3,
        .current_version = .{ .major = 1, .minor = 2, .patch = 0 },
    };

    // 1. Reject wrong board_id.
    {
        var bad_board: sec.OtaFirmwareManifest = .{
            .board_id = 0xDEAD_BEEF,
            .version = .{ .major = 1, .minor = 3, .patch = 0 },
            .security_epoch = 6,
            .image_size = fw_v2.len,
            .image_sha256 = fw_v2_hash,
        };
        try bad_board.sign(ota_seed, 701);
        try std.testing.expectError(
            error.BoardIdMismatch,
            sec.OtaStreamVerifier.begin(bad_board, policy, &ring, &rev, &epochs),
        );
    }

    // 2. Reject SemVer downgrade and epoch rollback.
    {
        var bad_ver: sec.OtaFirmwareManifest = .{
            .board_id = 0x5241_3850,
            .version = .{ .major = 1, .minor = 1, .patch = 9 },
            .security_epoch = 6,
            .image_size = fw_v2.len,
            .image_sha256 = fw_v2_hash,
        };
        try bad_ver.sign(ota_seed, 701);
        try std.testing.expectError(
            error.VersionDowngrade,
            sec.OtaStreamVerifier.begin(bad_ver, policy, &ring, &rev, &epochs),
        );

        var bad_epoch = bad_ver;
        bad_epoch.version = .{ .major = 1, .minor = 3, .patch = 0 };
        bad_epoch.security_epoch = 4;
        try bad_epoch.sign(ota_seed, 701);
        try std.testing.expectError(
            error.EpochRollback,
            sec.OtaStreamVerifier.begin(bad_epoch, policy, &ring, &rev, &epochs),
        );
        _ = audit.append(1_000, .anti_rollback_trip, .critical, 0, 4);
    }

    // 3. Valid signed manifest, but tampered firmware stream MUST fail and MUST NOT advance epoch.
    var valid_manifest: sec.OtaFirmwareManifest = .{
        .target = .cpu0_m85,
        .board_id = 0x5241_3850,
        .min_hardware_rev = 1,
        .max_hardware_rev = 5,
        .version = .{ .major = 1, .minor = 3, .patch = 0 },
        .security_epoch = 6,
        .image_size = fw_v2.len,
        .image_sha256 = fw_v2_hash,
    };
    try valid_manifest.sign(ota_seed, 701);

    var wire: [sec.OtaFirmwareManifest.wire_bytes]u8 = undefined;
    const raw_manifest = try valid_manifest.serialize(&wire);
    const decoded_manifest = try sec.OtaFirmwareManifest.deserialize(raw_manifest);

    {
        var corrupt_fw = fw_v2;
        corrupt_fw[400] ^= 0x10;
        var stream = try sec.OtaStreamVerifier.begin(decoded_manifest, policy, &ring, &rev, &epochs);
        try stream.update(corrupt_fw[0..300]);
        try stream.update(corrupt_fw[300..]);
        try std.testing.expectError(error.DigestMismatch, stream.finishAndAdvanceEpoch(&epochs));
        try std.testing.expectEqual(@as(u32, 5), try epochs.get(sec.EpochSlot.ota_cpu0_floor));
        _ = audit.append(1_500, .ota_rolled_back, .warning, 701, 1);
    }

    // 4. Clean streamed OTA verifies bit-for-bit, advances epoch 5 -> 6, and passes re-attestation.
    var stream = try sec.OtaStreamVerifier.begin(decoded_manifest, policy, &ring, &rev, &epochs);
    try stream.update(fw_v2[0..111]);
    try stream.update(fw_v2[111..409]);
    try stream.update(fw_v2[409..]);
    const receipt = try stream.finishAndAdvanceEpoch(&epochs);
    try std.testing.expectEqual(@as(u32, 6), try epochs.get(sec.EpochSlot.ota_cpu0_floor));
    _ = audit.append(2_000, .ota_committed, .info, receipt.key_id, receipt.security_epoch);

    const post_challenge: sec.AttestationChallenge = .{ .nonce = makeSeed(0xE1) };
    const report = try dev.attest(&ks, .non_secure, post_challenge, receipt.image_sha256, receipt.security_epoch, 1, 2_100);
    try report.verify(post_challenge.nonce, dev.info.device_pubkey, fw_v2_hash, 6, true);
    try std.testing.expect(audit.verifyChain().valid);
}

test "e2e crash-safe FSWL SyncJournal -> FBK1 secret-free backup -> RA8B XChaCha20-Poly1305 seal/unseal" {
    var ks = sec.KeyStore.init();
    var rng = DeterministicRng{};
    const backup_key = try ks.importKey(.secure, .nsc_callable, sec.KeyPurpose.aead, false, &makeSeed(0x9A));
    const cred_key = try ks.importKey(.secure, .nsc_callable, sec.KeyPurpose.aead, false, &makeSeed(0x9B));

    // Secrets stay strictly inside EncryptedSecretStore (never inside FBK1 backup).
    var cred_store = sec.EncryptedSecretStore.init();
    try cred_store.put(&ks, .non_secure, cred_key, 1, rng.source(), "wifi:home", "HomePsk-NeverExport!");

    // Build crash-safe FSWL delta WAL with updates + tombstone, simulate torn tail write, recover & compact.
    const Journal = sync.SyncJournal(2048, 16);
    var wal = Journal.init(10);
    try wal.appendPut(.bookmark, "dune-epub", 1, 11, 1000, "ch=1,p=12");
    try wal.appendPut(.bookmark, "dune-epub", 1, 12, 2000, "ch=4,p=88");
    try wal.appendPut(.highlight, "dune-epub", 2, 13, 3000, "fear is the mind-killer");
    try wal.appendTombstone(.highlight, "dune-epub", 2, 14, 4000);

    var torn_buf: [2048]u8 = undefined;
    const good_len = wal.bytes().len;
    @memcpy(torn_buf[0..good_len], wal.bytes());
    // Append 11 garbage bytes simulating power loss mid-record.
    @memset(torn_buf[good_len .. good_len + 11], 0x5A);

    var rec_res = try Journal.recover(torn_buf[0 .. good_len + 11]);
    try std.testing.expect(rec_res.stats.recovered_from_torn_write);
    try std.testing.expectEqual(@as(usize, 11), rec_res.stats.torn_tail_bytes);
    try std.testing.expectEqual(@as(u64, 14), rec_res.stats.high_water_lamport);

    var compact_scratch: [2048]u8 = undefined;
    const cstats = try rec_res.journal.compact(true, &compact_scratch);
    try std.testing.expectEqual(@as(u64, 14), cstats.preserved_lamport_floor);

    var live_table: [16]sync.LiveRecord = undefined;
    const live_n = try rec_res.journal.materialize(&live_table);
    try std.testing.expectEqual(@as(usize, 2), live_n);

    // Package non-secret user state into FBK1 archive; verify secret exclusion blocks credential leaks.
    var fbk_buf: [1024]u8 = undefined;
    var writer = try sync.BundleWriter.init(&fbk_buf, 1_760_500_000, 0x1001);
    try std.testing.expectError(
        error.SecretDataForbidden,
        writer.addSection(.display_prefs, "wifi_psk", "HomePsk-NeverExport!"),
    );
    try std.testing.expectError(
        error.SecretDataForbidden,
        writer.addSection(.bookmarks, "sync_cfg", "Bearer eyJhbGciOiJFZERTQSJ9.secret"),
    );

    for (live_table[0..live_n]) |rec_entry| {
        if (rec_entry.op == .put and rec_entry.kind == .bookmark) {
            try writer.addSection(.bookmarks, rec_entry.docKeySlice(), rec_entry.payloadSlice());
        }
    }
    try writer.addSection(.eq_presets, "hd600", "warm:+1.5dB@100Hz");
    const fbk_archive = try writer.finish();

    // Seal FBK1 archive into RA8B XChaCha20-Poly1305 AEAD envelope bound to device ID prefix & epoch.
    const dev_prefix: [8]u8 = .{ 0x52, 0x41, 0x38, 0x45, 0x00, 0x00, 0x00, 0x01 };
    var sealed_buf: [1024 + sec.sealed_backup.overhead_bytes]u8 = undefined;
    const sealed = try sec.sealed_backup.sealWithKeyStore(
        &ks,
        .non_secure,
        backup_key,
        rng.source(),
        .{
            .flags = sec.EnvelopeFlags.device_bound,
            .backup_epoch = 14,
            .created_unix_s = 1_760_500_000,
            .device_id_prefix = dev_prefix,
            .context_label = "FBK1-USER-BACKUP",
        },
        fbk_archive,
        &sealed_buf,
    );
    try std.testing.expect(std.mem.indexOf(u8, sealed, "ch=4,p=88") == null);

    // Tampering header AAD, ciphertext, or context_label fails closed with zeroed output.
    var unseal_buf: [1024]u8 = @splat(0xEE);
    {
        var tampered: [1024 + sec.sealed_backup.overhead_bytes]u8 = undefined;
        @memcpy(tampered[0..sealed.len], sealed);
        tampered[7] ^= 0x01; // Flip header flags (AAD)
        try std.testing.expectError(
            error.AuthenticationFailed,
            sec.sealed_backup.unsealWithKeyStore(
                &ks,
                .non_secure,
                backup_key,
                .{ .min_backup_epoch = 14, .expected_device_id_prefix = dev_prefix, .context_label = "FBK1-USER-BACKUP" },
                tampered[0..sealed.len],
                &unseal_buf,
            ),
        );
        for (unseal_buf[0..fbk_archive.len]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    }

    // Authentic unseal restores exact FBK1 archive and all sections.
    const unsealed = try sec.sealed_backup.unsealWithKeyStore(
        &ks,
        .non_secure,
        backup_key,
        .{ .min_backup_epoch = 14, .expected_device_id_prefix = dev_prefix, .context_label = "FBK1-USER-BACKUP" },
        sealed,
        &unseal_buf,
    );
    try std.testing.expectEqualSlices(u8, fbk_archive, unsealed.plaintext);

    var reader = try sync.BundleReader.open(unsealed.plaintext);
    const s1 = (try reader.nextSection()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(sync.SectionKind.bookmarks, s1.kind);
    try std.testing.expectEqualStrings("dune-epub", s1.key);
    try std.testing.expectEqualStrings("ch=4,p=88", s1.payload);

    const s2 = (try reader.nextSection()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(sync.SectionKind.eq_presets, s2.kind);
    try std.testing.expectEqualStrings("hd600", s2.key);
    try std.testing.expectEqualStrings("warm:+1.5dB@100Hz", s2.payload);
    try std.testing.expect((try reader.nextSection()) == null);
}

test "e2e support_bundle scrubs adversarial secrets from flight recorder, crash summary, and notes into valid JSON" {
    var rec = diag.DefaultFlightRecorder.init(.{});
    _ = rec.record(1000, .wifi, .warn, 0x0201, -72, "psk=MySuperSecretWifi99");
    _ = rec.record(2000, .system, .fault, 0x0202, 401, "Bearer ghp_AbCdEf123456");
    _ = rec.record(3000, .thermal, .info, 0x0203, 39, "amp_temp_ok_39C");

    // Verify FLR1 CRC-32 snapshot round-trip.
    var snap_buf: [diag.DefaultFlightRecorder.max_snapshot_bytes]u8 = undefined;
    const snap_len = try rec.encodeSnapshot(&snap_buf);
    const restored_rec = try diag.DefaultFlightRecorder.decodeSnapshot(snap_buf[0..snap_len], .{});
    try std.testing.expectEqual(@as(usize, 3), restored_rec.len());

    var cert: diag.MfgCertificate = .{
        .board_rev = 0x0103,
        .unit_serial_hash = 0x1122_3344_5566_7788,
        .timestamp_unix_s = 1_760_500_000,
        .attempted_mask = 0x03FF,
        .passed_mask = 0x03FF,
        .burnin_cycles_completed = 100,
        .burnin_faults = 0,
        .peak_temp_dc = 412,
    };
    cert.setStationId("LAB-A1");

    const crash: diag.CrashSummary = .{
        .valid = true,
        .core_id = 0,
        .boot_count = 7,
        .cfsr = 0x0000_8200,
        .pc = 0x0201_4410,
        .panic_msg = "sync failed at /home/readeruser/books token=sk-live9876543210 email=reader@example.com",
    };

    var json_out: [4096]u8 = undefined;
    const stats = try diag.support_bundle.exportFromRecorder(
        diag.DefaultFlightRecorder.cap,
        &restored_rec,
        .{
            .firmware_version = "1.3.0-e2e",
            .uptime_ms = 84_200,
            .device_note = "Authorization: Bearer eyJhbGciOiJFZERTQSJ9.topsecret psk=UltraSecretPass42",
            .cert = &cert,
            .crash = crash,
        },
        &json_out,
    );

    try std.testing.expectEqual(@as(usize, 3), stats.events_exported);
    try std.testing.expect(stats.redactions_applied >= 4);
    try std.testing.expect(std.mem.indexOf(u8, stats.json, diag.support_bundle.redacted_marker) != null);

    // Zero adversarial secrets may leak into the exported support bundle.
    const forbidden = [_][]const u8{
        "MySuperSecretWifi99",
        "ghp_AbCdEf123456",
        "readeruser",
        "sk-live9876543210",
        "reader@example.com",
        "eyJhbGciOiJFZERTQSJ9",
        "UltraSecretPass42",
    };
    for (forbidden) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, stats.json, secret) == null);
    }

    // Exported support bundle MUST be strictly valid RFC 8259 JSON.
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stats.json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const schema = parsed.value.object.get("schema") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ra8-support-bundle-v1", schema.string);
}

test "e2e ota truncated stream, excess-byte abort, revoked key veto, and corrupt SyncJournal recovery" {
    var epochs: sec.EpochStore = .{};
    try epochs.advance(sec.EpochSlot.ota_cpu0_floor, 10);

    const ota_seed = makeSeed(0x72);
    const ota_pub = (try Ed25519.KeyPair.generateDeterministic(ota_seed)).public_key.toBytes();
    var ring = sec.KeyRing.init();
    try ring.addKey(702, ota_pub, sec.DomainMask.all_ota, 1);
    var rev = sec.RevocationList.init();

    var fw: [256]u8 = undefined;
    for (&fw, 0..) |*b, i| b.* = @truncate((i * 17) ^ 0x5C);
    const policy: sec.OtaDevicePolicy = .{
        .expected_board_id = 0x5241_3850,
        .hardware_rev = 3,
        .current_version = .{ .major = 2, .minor = 0, .patch = 0 },
    };
    var manifest: sec.OtaFirmwareManifest = .{
        .target = .cpu0_m85,
        .board_id = 0x5241_3850,
        .min_hardware_rev = 1,
        .max_hardware_rev = 5,
        .version = .{ .major = 2, .minor = 1, .patch = 0 },
        .security_epoch = 11,
        .image_size = fw.len,
        .image_sha256 = sha256Of(&fw),
    };
    try manifest.sign(ota_seed, 702);

    // 1. Truncated stream MUST fail finishAndAdvanceEpoch without advancing epoch.
    {
        var trunc = try sec.OtaStreamVerifier.begin(manifest, policy, &ring, &rev, &epochs);
        try trunc.update(fw[0..128]);
        try std.testing.expectError(error.SizeMismatch, trunc.finishAndAdvanceEpoch(&epochs));
        try std.testing.expectEqual(@as(u32, 10), try epochs.get(sec.EpochSlot.ota_cpu0_floor));
    }

    // 2. Excess bytes past manifest.image_size MUST fail update immediately without advancing epoch.
    {
        var over = try sec.OtaStreamVerifier.begin(manifest, policy, &ring, &rev, &epochs);
        try over.update(&fw);
        try std.testing.expectError(error.ImageOverflow, over.update(&.{0xFF}));
        try std.testing.expectEqual(@as(u32, 10), try epochs.get(sec.EpochSlot.ota_cpu0_floor));
    }

    // 3. Revoking signing key 702 immediately blocks begin() even for a previously valid signature.
    try rev.revokeKey(702);
    try std.testing.expectError(
        error.KeyRevoked,
        sec.OtaStreamVerifier.begin(manifest, policy, &ring, &rev, &epochs),
    );

    // 4. Corrupt SyncJournal header bytes fail closed with BadMagic.
    const Journal = sync.SyncJournal(1024, 8);
    var bad_wal: [32]u8 = @splat(0xFF);
    try std.testing.expectError(error.BadMagic, Journal.recover(&bad_wal));
}

test "E2E: multi-epoch monotonic OTA roll-forward, replay veto, and torn WAL power-loss recovery" {
    var ring = sec.KeyRing.init();
    var rev = sec.RevocationList.init();
    var epochs: sec.EpochStore = .{};
    try epochs.advance(sec.EpochSlot.ota_cpu0_floor, 10);

    const ota_seed = makeSeed(0x6C);
    const kp = try Ed25519.KeyPair.generateDeterministic(ota_seed);
    try ring.addKey(709, kp.public_key.toBytes(), sec.DomainMask.all_ota, 1);

    const policy: sec.OtaDevicePolicy = .{
        .expected_board_id = 0x5241_3850,
        .hardware_rev = 3,
        .current_version = .{ .major = 2, .minor = 0, .patch = 0 },
    };

    var saved_manifests: [3]sec.OtaFirmwareManifest = undefined;
    var step: u32 = 0;
    while (step < 3) : (step += 1) {
        var img: [192]u8 = undefined;
        for (&img, 0..) |*b, i| b.* = @truncate((i * 29 + step * 7) ^ 0x3A);
        var m: sec.OtaFirmwareManifest = .{
            .target = .cpu0_m85,
            .board_id = 0x5241_3850,
            .min_hardware_rev = 1,
            .max_hardware_rev = 5,
            .version = .{ .major = 2, .minor = @intCast(step + 1), .patch = 0 },
            .security_epoch = 11 + step,
            .image_size = img.len,
            .image_sha256 = sha256Of(&img),
        };
        try m.sign(ota_seed, 709);
        saved_manifests[step] = m;

        var verifier = try sec.OtaStreamVerifier.begin(m, policy, &ring, &rev, &epochs);
        try verifier.update(img[0..64]);
        try verifier.update(img[64..]);
        _ = try verifier.finishAndAdvanceEpoch(&epochs);
        try std.testing.expectEqual(@as(u32, 11 + step), try epochs.get(sec.EpochSlot.ota_cpu0_floor));
    }

    // Replaying earlier epochs 11 or 12 MUST fail with RollbackAttempt.
    try std.testing.expectError(
        error.EpochRollback,
        sec.OtaStreamVerifier.begin(saved_manifests[0], policy, &ring, &rev, &epochs),
    );
    try std.testing.expectError(
        error.EpochRollback,
        sec.OtaStreamVerifier.begin(saved_manifests[1], policy, &ring, &rev, &epochs),
    );

    // Torn power-loss WAL tail truncation recovers every committed record and preserves Lamport monotonicity.
    const Journal = sync.SyncJournal(2048, 16);
    var wal = Journal.init(20);
    for (0..4) |idx_rec| {
        const doc = [_]u8{ 'd', 'o', 'c', '-', @as(u8, @intCast('0' + idx_rec)) };
        try wal.appendPut(
            .bookmark,
            &doc,
            @intCast(idx_rec + 1),
            @intCast(21 + idx_rec),
            1_700_000_000 + @as(u64, idx_rec * 60),
            "p=42",
        );
    }
    const good_slice = wal.bytes();
    try std.testing.expect(good_slice.len > 40);

    var torn_buf: [2048]u8 = @splat(0xEE);
    @memcpy(torn_buf[0..good_slice.len], good_slice);
    // Append 13 torn tail bytes simulating mid-record power cut.
    var rec = try Journal.recover(torn_buf[0 .. good_slice.len + 13]);
    try std.testing.expect(rec.stats.recovered_from_torn_write);
    var live: [16]sync.LiveRecord = undefined;
    const live_n = try rec.journal.materialize(&live);
    try std.testing.expectEqual(@as(usize, 4), live_n);
    try rec.journal.appendPut(.bookmark, "doc-4", 5, 25, 1_700_000_500, "p=99");
    const live_after = try rec.journal.materialize(&live);
    try std.testing.expectEqual(@as(usize, 5), live_after);
}
