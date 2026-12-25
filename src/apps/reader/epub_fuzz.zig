//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Adversarial EPUB/ZIP/OPF/NCX/XHTML/OPDS/JSON hardening helpers and
//! deterministic fuzz & regression test suite. Production helpers are pure
//! freestanding zero-heap Zig (Cortex-M85 safe).

const std = @import("std");
const zip_mod = @import("zip_reader.zig");
const epub_mod = @import("epub_adapter.zig");
const catalog_mod = @import("catalog_scanner.zig");
const cbz_mod = @import("cbz_adapter.zig");
const reader_mod = @import("reader.zig");
const search_mod = @import("search.zig");
const sync_proto = @import("sync_protocol.zig");
const export_mod = @import("export_notes.zig");
const ann_mod = @import("annotations.zig");

pub const HardeningPolicy = struct {
    max_entry_uncompressed_bytes: u32 = zip_mod.MAX_UNCOMPRESSED_ENTRY_BYTES,
    max_compression_ratio: u64 = zip_mod.MAX_COMPRESSION_RATIO,
    max_zip_files: u32 = 2048,
};

pub const SecurityAuditError = zip_mod.ZipError || error{
    TooManyArchiveFiles,
    PolicyLimitExceeded,
};

/// Validates an EPUB/CBZ ZIP archive's Central Directory against path traversal,
/// file-count DoS, and truncated/overflowing header bounds in O(1) RAM.
pub fn auditZipArchive(data: []const u8, policy: HardeningPolicy) SecurityAuditError!zip_mod.CentralDirSummary {
    const summary = try zip_mod.inspectCentralDir(data);
    if (summary.file_count > policy.max_zip_files) return error.TooManyArchiveFiles;
    return summary;
}

/// Validates a single ZIP entry's declared sizes and compression ratio against `policy`.
pub fn validateEntryLimits(entry: *const zip_mod.ZipEntry, policy: HardeningPolicy) SecurityAuditError!void {
    if (!zip_mod.isSafeZipPath(entry.name())) return error.UnsafePath;
    if (entry.uncompressed_size > policy.max_entry_uncompressed_bytes) {
        return error.ZipBombDetected;
    }
    if (entry.method == .deflate and entry.uncompressed_size > 0) {
        if (entry.compressed_size == 0) return error.ZipBombDetected;
        if (entry.uncompressed_size > zip_mod.ZIP_BOMB_RATIO_THRESHOLD_BYTES and
            @as(u64, entry.uncompressed_size) > @as(u64, entry.compressed_size) * policy.max_compression_ratio)
        {
            return error.ZipBombDetected;
        }
    }
}

/// Builds a minimal synthetic 1-entry ZIP archive in `out` for deterministic adversarial testing.
fn buildSyntheticZip(
    out: []u8,
    name: []const u8,
    method: u16,
    comp_payload: []const u8,
    claimed_comp_size: u32,
    claimed_uncomp_size: u32,
    claimed_crc: u32,
    lfh_offset_override: ?u32,
) usize {
    var pos: usize = 0;
    // Local File Header (30 + name.len + comp_payload.len)
    std.mem.writeInt(u32, out[pos..][0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, out[pos + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], method, .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 12 ..][0..2], 0, .little);
    std.mem.writeInt(u32, out[pos + 14 ..][0..4], claimed_crc, .little);
    std.mem.writeInt(u32, out[pos + 18 ..][0..4], claimed_comp_size, .little);
    std.mem.writeInt(u32, out[pos + 22 ..][0..4], claimed_uncomp_size, .little);
    std.mem.writeInt(u16, out[pos + 26 ..][0..2], @intCast(name.len), .little);
    std.mem.writeInt(u16, out[pos + 28 ..][0..2], 0, .little);
    pos += 30;
    @memcpy(out[pos .. pos + name.len], name);
    pos += name.len;
    @memcpy(out[pos .. pos + comp_payload.len], comp_payload);
    pos += comp_payload.len;

    const cd_offset: u32 = @intCast(pos);
    // Central Directory Header (46 + name.len)
    std.mem.writeInt(u32, out[pos..][0..4], 0x0201_4b50, .little);
    std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, out[pos + 6 ..][0..2], 20, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], method, .little);
    std.mem.writeInt(u16, out[pos + 12 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 14 ..][0..2], 0, .little);
    std.mem.writeInt(u32, out[pos + 16 ..][0..4], claimed_crc, .little);
    std.mem.writeInt(u32, out[pos + 20 ..][0..4], claimed_comp_size, .little);
    std.mem.writeInt(u32, out[pos + 24 ..][0..4], claimed_uncomp_size, .little);
    std.mem.writeInt(u16, out[pos + 28 ..][0..2], @intCast(name.len), .little);
    std.mem.writeInt(u16, out[pos + 30 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 32 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 34 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 36 ..][0..2], 0, .little);
    std.mem.writeInt(u32, out[pos + 38 ..][0..4], 0, .little);
    std.mem.writeInt(u32, out[pos + 42 ..][0..4], lfh_offset_override orelse 0, .little);
    pos += 46;
    @memcpy(out[pos .. pos + name.len], name);
    pos += name.len;

    const cd_size: u32 = @intCast(pos - cd_offset);
    // EOCD (22 bytes)
    std.mem.writeInt(u32, out[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, out[pos + 4 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, out[pos + 12 ..][0..4], cd_size, .little);
    std.mem.writeInt(u32, out[pos + 16 ..][0..4], cd_offset, .little);
    std.mem.writeInt(u16, out[pos + 20 ..][0..2], 0, .little);
    pos += 22;
    return pos;
}

const SplitMix64 = struct {
    state: u64,
    fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9E37_79B9_7F4A_7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
        return z ^ (z >> 31);
    }
    fn nextByte(self: *SplitMix64) u8 {
        return @truncate(self.next());
    }
};

test "ZIP hardening rejects zip bombs, 32-bit offset overflows, path traversal, and deflate block floods" {
    var zip_buf: [512]u8 = @splat(0);
    var out_buf: [256]u8 = undefined;

    // 1. Zip bomb exceeding MAX_UNCOMPRESSED_ENTRY_BYTES (e.g. 64 MiB declared).
    const z1_len = buildSyntheticZip(&zip_buf, "bomb.xhtml", 8, "abc", 3, 64 * 1024 * 1024, 0, null);
    const a1 = try zip_mod.ZipArchive.parse(zip_buf[0..z1_len]);
    try std.testing.expectError(error.ZipBombDetected, a1.readEntryByName(zip_buf[0..z1_len], "bomb.xhtml", &out_buf));

    // 2. Zip bomb exceeding 100:1 compression ratio above 64 KiB (512 KiB from 100 bytes).
    const z2_len = buildSyntheticZip(&zip_buf, "ratio.xhtml", 8, "abc", 100, 512 * 1024, 0, null);
    const a2 = try zip_mod.ZipArchive.parse(zip_buf[0..z2_len]);
    try std.testing.expectError(error.ZipBombDetected, a2.readEntryByName(zip_buf[0..z2_len], "ratio.xhtml", &out_buf));

    // 3. Zero-compressed-size DEFLATE claiming non-zero uncompressed output.
    const z3_len = buildSyntheticZip(&zip_buf, "zero.xhtml", 8, "", 0, 128, 0, null);
    const a3 = try zip_mod.ZipArchive.parse(zip_buf[0..z3_len]);
    try std.testing.expectError(error.ZipBombDetected, a3.readEntryByName(zip_buf[0..z3_len], "zero.xhtml", &out_buf));

    // 4. 32-bit wraparound local_header_offset = 0xFFFF_FFF0 (would overflow u32 on Cortex-M85!).
    const z4_len = buildSyntheticZip(&zip_buf, "wrap.xhtml", 0, "hi", 2, 2, zip_mod.ieeeCrc32("hi"), 0xFFFF_FFF0);
    const a4 = try zip_mod.ZipArchive.parse(zip_buf[0..z4_len]);
    try std.testing.expectError(error.TruncatedArchive, a4.readEntryByName(zip_buf[0..z4_len], "wrap.xhtml", &out_buf));

    // 5. Zip-Slip path traversal rejected in Central Directory, container.xml, and resolveOpfHref.
    const bad_paths = [_][]const u8{ "../evil.xhtml", "OEBPS/../../etc/passwd", "/abs/path.opf", "dir\\win.opf", "bad\x00name" };
    for (bad_paths) |bp| {
        try std.testing.expect(!zip_mod.isSafeZipPath(bp));
        const zl = buildSyntheticZip(&zip_buf, bp, 0, "x", 1, 1, zip_mod.ieeeCrc32("x"), null);
        try std.testing.expectError(error.UnsafePath, zip_mod.ZipArchive.parse(zip_buf[0..zl]));
        try std.testing.expectError(error.UnsafePath, auditZipArchive(zip_buf[0..zl], .{}));
    }
    try std.testing.expect(zip_mod.extractContainerRootfile("<rootfile full-path=\"../escape.opf\"/>") == null);
    var href_out: [64]u8 = undefined;
    try std.testing.expect(zip_mod.resolveOpfHref("OEBPS/content.opf", "../outside.xhtml", &href_out) == null);

    // 6. DEFLATE empty-stored-block flood (> MAX_DEFLATE_BLOCKS) rejected cleanly.
    const n_blocks = zip_mod.MAX_DEFLATE_BLOCKS + 8;
    const flood = try std.testing.allocator.alloc(u8, n_blocks * 5);
    defer std.testing.allocator.free(flood);
    for (0..n_blocks) |bi| {
        flood[bi * 5 + 0] = 0x00; // bfinal=0, btype=0
        flood[bi * 5 + 1] = 0x00; // len=0
        flood[bi * 5 + 2] = 0x00;
        flood[bi * 5 + 3] = 0xFF; // nlen=0xFFFF
        flood[bi * 5 + 4] = 0xFF;
    }
    try std.testing.expectError(error.ZipBombDetected, zip_mod.inflateRaw(flood, &out_buf));

    // 7. DEFLATE invalid back-reference distance before output start (fixed Huffman: sym 257 len=3, dist=1 at out_pos=0).
    // Fixed Huffman: sym 257 is 7-bit code 0000001 (LSB-first: 0x40), followed by dist 0 (5 bits 00000).
    const bad_backref = [_]u8{ 0x03, 0x00, 0x00, 0x00 };
    _ = zip_mod.inflateRaw(&bad_backref, &out_buf) catch |err| {
        try std.testing.expect(err == error.InvalidBackReference or err == error.InvalidDeflateStream or err == error.InvalidHuffmanTree);
    };
}

test "EPUB XML/NCX/XHTML/pagination/CBZ/JSON hardening fixes prevent panics, O(N^2) DoS, and overflows" {
    // 1. Deeply nested NCX (> MAX_XML_NESTING_DEPTH) rejected cleanly without O(N^2) DoS.
    var ncx_buf: [4096]u8 = undefined;
    var npos: usize = 0;
    const hdr = "<ncx><navMap>";
    @memcpy(ncx_buf[npos .. npos + hdr.len], hdr);
    npos += hdr.len;
    for (0..epub_mod.MAX_XML_NESTING_DEPTH + 4) |_| {
        const open = "<navPoint id=\"n\"><navLabel><text>X</text></navLabel>";
        @memcpy(ncx_buf[npos .. npos + open.len], open);
        npos += open.len;
    }
    var toc: [16]epub_mod.TocNavPoint = undefined;
    try std.testing.expectError(error.MalformedTag, epub_mod.parseNcx(ncx_buf[0..npos], &toc));

    // 2. HTML comments with '>' inside, CDATA, malformed numeric entities, and unterminated comment.
    const tricky_xhtml =
        \\<html><body>
        \\<!-- <p>hidden > secret</p> -->
        \\<![CDATA[ignored > cdata]]>
        \\<p>Visible &#0; &#1; &#xD800; &#99999999999; &amp; &; text</p>
        \\<!-- unterminated comment with > at end
    ;
    const pidx = epub_mod.indexChapterPages(tricky_xhtml, 0, .{});
    try std.testing.expectEqual(@as(usize, 1), pidx.page_count);
    var lines: [8]epub_mod.ReflowLine = undefined;
    const lc = try epub_mod.extractPageLines(tricky_xhtml, &pidx, 0, .{}, &lines);
    try std.testing.expect(lc >= 1);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text(), "hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text(), "Visible") != null);

    // 3. Inverted PageSpan (start_byte > end_byte) returns 0 instead of slicing panic!
    var bad_pidx = epub_mod.ChapterPageIndex{ .page_count = 1 };
    bad_pidx.pages[0] = .{ .start_byte = 100, .end_byte = 10, .line_count = 1 };
    try std.testing.expectEqual(@as(usize, 0), try epub_mod.extractPageLines(tricky_xhtml, &bad_pidx, 0, .{}, &lines));

    // 4. Extreme zero-dimension ReflowConfig does not divide-by-zero or panic.
    const zero_cfg = epub_mod.ReflowConfig{
        .viewport_w = 0,
        .viewport_h = 0,
        .font_size_pt = 0,
        .line_spacing_pct = 0,
    };
    try std.testing.expect(zero_cfg.charsPerLine() >= 12);
    try std.testing.expect(zero_cfg.linesPerPage() >= 1);
    _ = epub_mod.indexChapterPages(tricky_xhtml, 0, zero_cfg);

    // 5. extractAttr boundary check (android:id must not shadow id).
    const opf_attr =
        \\<package><metadata><dc:title>T</dc:title></metadata>
        \\<manifest><item android:id="wrong" id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="ch1"/></spine></package>
    ;
    const pkg = try epub_mod.parseOpf(opf_attr);
    try std.testing.expectEqualStrings("ch1", pkg.manifest[0].id());
    try std.testing.expectEqualStrings("ch1.xhtml", pkg.spine[0].href());

    // 6. Search ignores HTML comments containing '>' and search term.
    var srch = search_mod.InBookSearch.init();
    srch.startQuery("secret", .{});
    try std.testing.expectEqual(@as(usize, 0), srch.scanChapter(1, 0, tricky_xhtml, &pidx));

    // 7. CBZ minimap huge pan overflow regression & arbitrary-length natural sort.
    const huge_zoom = reader_mod.ZoomState{ .scale_pct = 200, .pan_x = 10_000_000, .pan_y = 10_000_000 };
    const nv = cbz_mod.CbzAdapter.normalizedMinimapViewport(huge_zoom, 1072, 1448);
    try std.testing.expect(nv.x_pm + nv.w_pm <= 1000);
    try std.testing.expect(nv.y_pm + nv.h_pm <= 1000);

    var cbz = cbz_mod.CbzAdapter.init(true);
    try cbz.addPage("img_99999999999999999999999991.jpg", 0, 10, 100, 140);
    try cbz.addPage("img_2.jpg", 0, 10, 100, 140);
    try cbz.addPage("img_99999999999999999999999992.jpg", 0, 10, 100, 140);
    cbz.sortNatural();
    try std.testing.expectEqualStrings("img_2.jpg", cbz.pages[0].name());
    try std.testing.expectEqualStrings("img_99999999999999999999999991.jpg", cbz.pages[1].name());
    try std.testing.expectEqualStrings("img_99999999999999999999999992.jpg", cbz.pages[2].name());

    // 8. export_notes JSON u16 ch overflow + unclosed array regressions.
    var mgr = ann_mod.AnnotationManager.init();
    try std.testing.expectError(error.InvalidJson, export_mod.importJson("{\"book_id\":1,\"bookmarks\":[{\"ch\":999999,\"page\":1,\"label\":\"x\"}]}", &mgr));
    try std.testing.expectError(error.InvalidJson, export_mod.importJson("{\"book_id\":1,\"bookmarks\":[{\"ch\":0,\"page\":1}", &mgr));

    // 9. OPDS self-closing <title/> skipped cleanly before real <title>.
    const opds = "<feed><title/><title>Real Feed</title></feed>";
    const feed = try sync_proto.parseOpdsAtomFeed(opds);
    try std.testing.expectEqualStrings("Real Feed", feed.title());
}

test "deterministic PRNG fuzzing across ZIP, DEFLATE, OPF, NCX, XHTML, OPDS, JSON, and real EPUB mutations" {
    var rng = SplitMix64{ .state = 0xDEAD_BEEF_CAFE_BABE };
    var fuzz_buf: [512]u8 = undefined;
    var out_buf: [512]u8 = undefined;
    var toc_buf: [16]epub_mod.TocNavPoint = undefined;
    var mgr = ann_mod.AnnotationManager.init();

    // 256 deterministic random/structured fuzz inputs across every reader parser.
    for (0..256) |iter| {
        const len: usize = @as(usize, @intCast(rng.next() % fuzz_buf.len));
        for (0..len) |j| {
            // Mix XML/JSON/ZIP delimiters with arbitrary bytes to exercise deep parser states.
            const r = rng.nextByte();
            fuzz_buf[j] = if ((iter & 1) == 0 and (r & 3) == 0)
                "<>\"'&;/\\{}[]:0123456789PK\x05\x06\x01\x02\x03\x04"[r % 29]
            else
                r;
        }
        const slice = fuzz_buf[0..len];

        _ = zip_mod.ZipArchive.parse(slice) catch {};
        _ = zip_mod.inspectCentralDir(slice) catch {};
        _ = zip_mod.inflateRaw(slice, &out_buf) catch {};
        _ = epub_mod.parseOpf(slice) catch {};
        _ = epub_mod.parseOpfMetadata(slice) catch {};
        _ = epub_mod.parseNcx(slice, &toc_buf) catch {};
        _ = epub_mod.indexChapterPages(slice, 0, .{});
        _ = sync_proto.parseOpdsAtomFeed(slice) catch {};
        _ = sync_proto.decodeKosyncJson(slice) catch {};
        mgr = ann_mod.AnnotationManager.init();
        _ = export_mod.importJson(slice, &mgr) catch {};
        mgr = ann_mod.AnnotationManager.init();
        _ = export_mod.importMarkdown(slice, 1, &mgr) catch {};
    }

    // Real-EPUB corpus bit-flip and truncation fuzzing (128 deterministic mutations, zero panics).
    const orig = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/A Doll's House - Henrik Ibsen.epub",
        std.testing.allocator,
        .limited(4 * 1024 * 1024),
    );
    defer std.testing.allocator.free(orig);

    const scratch = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(scratch);
    const mutated = try std.testing.allocator.dupe(u8, orig);
    defer std.testing.allocator.free(mutated);

    for (0..128) |m| {
        @memcpy(mutated, orig);
        const mode = m & 3;
        if (mode == 0) {
            // Truncation at EOCD / Central Directory / Local Header boundary.
            const cut: usize = @as(usize, @intCast(rng.next() % orig.len));
            _ = catalog_mod.scanEpubBytes(mutated[0..cut], scratch) catch {};
        } else {
            // Multi-byte bit flips concentrated in header, tail EOCD, and random interior.
            for (0..6) |_| {
                const idx: usize = switch (mode) {
                    1 => @intCast(rng.next() % @min(orig.len, 256)),
                    2 => orig.len - 1 - @as(usize, @intCast(rng.next() % @min(orig.len, 512))),
                    else => @intCast(rng.next() % orig.len),
                };
                mutated[idx] ^= @as(u8, 1) << @as(u3, @truncate(rng.next()));
            }
            _ = catalog_mod.scanEpubBytes(mutated, scratch) catch {};
        }
    }
}

test "adversarial EPUB3 entities, self-closing skipped containers, deeply nested XHTML, and malformed UTF-8" {
    // 1. Strict XML 1.0 numeric entity validation rejects signs, underscores, empty hex, surrogates, and control chars.
    var ent_out: [8]u8 = undefined;
    const bad_entities = [_][]const u8{
        "",       "#",      "#x",       "#X",
        "#+65",   "#-65",   "#6_5",     "#x+41",
        "#x4_1",  "#0",     "#x1F",     "#x7F",
        "#xD800", "#xDFFF", "#x110000", "unknown",
    };
    for (bad_entities) |ent| {
        try std.testing.expectEqual(@as(usize, 0), epub_mod.decodeEntity(ent, &ent_out));
    }
    try std.testing.expectEqual(@as(usize, 1), epub_mod.decodeEntity("#x41", &ent_out));
    try std.testing.expectEqual(@as(u8, 'A'), ent_out[0]);
    try std.testing.expectEqual(@as(usize, 3), epub_mod.decodeEntity("#x2014", &ent_out));
    try std.testing.expect(std.unicode.utf8ValidateSlice(ent_out[0..3]));

    // 2. Self-closing <script/> / <style/> / <head/> must NOT swallow the remaining chapter text.
    const self_closing_xhtml = "<html><head/><script src=\"reader.js\"/><style/><body><p>Body survives self-closing tags.</p></body></html>";
    const sc_idx = epub_mod.indexChapterPages(self_closing_xhtml, 0, .{});
    try std.testing.expectEqual(@as(usize, 1), sc_idx.page_count);
    var sc_lines: [8]epub_mod.ReflowLine = undefined;
    const sc_cnt = try epub_mod.extractPageLines(self_closing_xhtml, &sc_idx, 0, .{}, &sc_lines);
    try std.testing.expect(sc_cnt >= 1);
    try std.testing.expectEqualStrings("Body survives self-closing tags.", sc_lines[0].text());

    // 3. Malformed UTF-8 lead bytes before `<p>` must NOT swallow tags and output stays valid UTF-8.
    const bad_utf8_xhtml = "<html><body><p>pre\xE2<p>after\x80\xC0\xAFok</p></body></html>";
    const u_idx = epub_mod.indexChapterPages(bad_utf8_xhtml, 0, .{});
    try std.testing.expectEqual(@as(usize, 1), u_idx.page_count);
    var u_lines: [8]epub_mod.ReflowLine = undefined;
    const u_cnt = try epub_mod.extractPageLines(bad_utf8_xhtml, &u_idx, 0, .{}, &u_lines);
    try std.testing.expect(u_cnt >= 2);
    for (u_lines[0..u_cnt]) |l| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(l.text()));
    }
    try std.testing.expect(std.mem.indexOf(u8, u_lines[1].text(), "after") != null);

    // 4. Deeply nested XHTML (128 levels of <div><span>) reflows cleanly in O(N) time without stack overflow.
    var nested_buf: [4096]u8 = undefined;
    var npos: usize = 0;
    for (0..128) |_| {
        const open = "<div><span>";
        @memcpy(nested_buf[npos .. npos + open.len], open);
        npos += open.len;
    }
    const core_txt = "Deep Leaf";
    @memcpy(nested_buf[npos .. npos + core_txt.len], core_txt);
    npos += core_txt.len;
    for (0..128) |_| {
        const close = "</span></div>";
        @memcpy(nested_buf[npos .. npos + close.len], close);
        npos += close.len;
    }
    const n_idx = epub_mod.indexChapterPages(nested_buf[0..npos], 0, .{});
    try std.testing.expectEqual(@as(usize, 1), n_idx.page_count);
    const n_cnt = try epub_mod.extractPageLines(nested_buf[0..npos], &n_idx, 0, .{}, &u_lines);
    try std.testing.expectEqual(@as(usize, 1), n_cnt);
    try std.testing.expectEqualStrings("Deep Leaf", u_lines[0].text());
}

test "adversarial OPF duplicate manifest IDs, invalid spine refs, zero-byte and huge-page-count chapters" {
    // 1. 70 duplicate manifest IDs must not evict real chapters; invalid/dangling spine idrefs leave manifest_index null.
    var opf_buf: [8192]u8 = undefined;
    var pos: usize = 0;
    const pre = "<package><metadata><dc:title>DupTest</dc:title></metadata><manifest>";
    @memcpy(opf_buf[pos .. pos + pre.len], pre);
    pos += pre.len;
    for (0..70) |_| {
        const dup = "<item id=\"dup\" href=\"dup.xhtml\" media-type=\"application/xhtml+xml\"/>";
        @memcpy(opf_buf[pos .. pos + dup.len], dup);
        pos += dup.len;
    }
    const tail =
        "<item id=\"\" href=\"empty.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"real1\" href=\"ch1.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "</manifest><spine>" ++
        "<itemref_bogus idref=\"dup\"/>" ++
        "<itemref idref=\"\"/>" ++
        "<itemref idref=\"missing_id\"/>" ++
        "<itemref idref=\"real1\"/>" ++
        "</spine></package>";
    @memcpy(opf_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    const pkg = try epub_mod.parseOpf(opf_buf[0..pos]);
    try std.testing.expectEqual(@as(usize, 2), pkg.manifest_count);
    try std.testing.expect(!pkg.truncated);
    try std.testing.expectEqual(@as(usize, 2), pkg.spine_count);
    try std.testing.expectEqual(@as(?u16, null), pkg.spine[0].manifest_index);
    try std.testing.expectEqualStrings("", pkg.spine[0].href());
    try std.testing.expect(pkg.spine[1].manifest_index != null);
    try std.testing.expectEqualStrings("ch1.xhtml", pkg.spine[1].href());

    // 2. Zero-byte and whitespace/tag-only chapters produce 0 pages and return PageOutOfRange cleanly.
    const empty_idx = epub_mod.indexChapterPages("", 0, .{});
    try std.testing.expectEqual(@as(usize, 0), empty_idx.page_count);
    try std.testing.expectEqual(@as(u32, 0), empty_idx.pageForByteOffset(0));
    try std.testing.expectError(error.PageOutOfRange, empty_idx.locationForPage(0));

    const ws_idx = epub_mod.indexChapterPages("<html><body><p>   \t\r\n  </p></body></html>", 0, .{});
    try std.testing.expectEqual(@as(usize, 0), ws_idx.page_count);

    // 3. Huge chapter exceeding MAX_CHAPTER_PAGES truncates deterministically without OOB writes.
    const big_p = "<p>Alpha beta gamma delta epsilon zeta eta theta iota kappa.</p>";
    const reps: usize = 350;
    const huge_xhtml = try std.testing.allocator.alloc(u8, big_p.len * reps);
    defer std.testing.allocator.free(huge_xhtml);
    for (0..reps) |r| {
        @memcpy(huge_xhtml[r * big_p.len .. (r + 1) * big_p.len], big_p);
    }
    const tiny_page_cfg = epub_mod.ReflowConfig{
        .viewport_w = 240,
        .viewport_h = 80,
        .margins = .{ .top = 4, .bottom = 4, .left = 4, .right = 4 },
        .font_size_pt = 24,
        .line_spacing_pct = 150,
    };
    const huge_idx = epub_mod.indexChapterPages(huge_xhtml, 0, tiny_page_cfg);
    try std.testing.expect(huge_idx.truncated);
    try std.testing.expectEqual(epub_mod.MAX_CHAPTER_PAGES, huge_idx.page_count);
    try std.testing.expectEqual(
        @as(u32, @intCast(epub_mod.MAX_CHAPTER_PAGES - 1)),
        huge_idx.pageForByteOffset(@intCast(huge_xhtml.len)),
    );
}
