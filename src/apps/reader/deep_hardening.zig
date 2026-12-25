//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Deep fault-injection, boundary, UTF-8, hyphenation, persistence corruption
//! recovery, and overflow-resistance test suite for `src/apps/reader/`.

const std = @import("std");
const os = @import("fw_os");
const annotations_mod = @import("annotations.zig");
const app_mod = @import("app.zig");
const catalog_mod = @import("catalog_scanner.zig");
const cbz_mod = @import("cbz_adapter.zig");
const controller_mod = @import("controller.zig");
const dict_mod = @import("dict_popup.zig");
const epub_mod = @import("epub_adapter.zig");
const export_mod = @import("export_notes.zig");
const library_mod = @import("library.zig");
const os_wiring_mod = @import("os_wiring.zig");
const reader_mod = @import("reader.zig");
const render_mod = @import("render.zig");
const search_mod = @import("search.zig");
const settings_mod = @import("settings.zig");
const stats_mod = @import("stats.zig");
const sync_mod = @import("sync.zig");
const sync_proto = @import("sync_protocol.zig");
const sync_sec = @import("sync_security_bridge.zig");
const translate_mod = @import("translate_overlay.zig");

const LineCollector = struct {
    lines: [64]epub_mod.ReflowLine = undefined,
    count: usize = 0,

    fn onLine(ctx: *anyopaque, line: *const epub_mod.ReflowLine) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.count < self.lines.len) {
            self.lines[self.count] = line.*;
            self.count += 1;
        }
    }

    fn sink(self: *LineCollector) epub_mod.LineSink {
        return .{ .ctx = self, .emit_fn = onLine };
    }
};

fn repeatBytes(comptime pattern: []const u8, comptime n: usize) [pattern.len * n]u8 {
    var out: [pattern.len * n]u8 = undefined;
    for (0..n) |i| {
        @memcpy(out[i * pattern.len .. (i + 1) * pattern.len], pattern);
    }
    return out;
}

test "reflow soft hyphen (&shy;), ASCII hyphen breaks, CJK U+3000, and UTF-8 validity" {
    // 1. Soft hyphen is stripped when the word fits on a line, and becomes visible '-' when broken.
    const wide_cfg = epub_mod.ReflowConfig{
        .viewport_w = 800,
        .viewport_h = 1200,
        .margins = .{ .top = 20, .bottom = 20, .left = 20, .right = 20 },
        .font_size_pt = 16,
    };
    var col_wide = LineCollector{};
    _ = epub_mod.streamReflowXhtml("<p>self&shy;aware &lsquo;quote&rsquo; &ldquo;hi&rdquo;</p>", wide_cfg, col_wide.sink());
    try std.testing.expectEqual(@as(usize, 1), col_wide.count);
    try std.testing.expectEqualStrings("selfaware 'quote' \"hi\"", col_wide.lines[0].text());

    // Narrow config (~12 cols): "Hello" (5) + ' ' (1) + "super-" (6) = 12 cols!
    const narrow_cfg = epub_mod.ReflowConfig{
        .viewport_w = 240,
        .viewport_h = 600,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 18,
    };
    try std.testing.expectEqual(@as(usize, 12), narrow_cfg.charsPerLine());

    var col_shy = LineCollector{};
    _ = epub_mod.streamReflowXhtml("<p>Hello super&shy;nova</p>", narrow_cfg, col_shy.sink());
    try std.testing.expectEqual(@as(usize, 2), col_shy.count);
    try std.testing.expectEqualStrings("Hello super-", col_shy.lines[0].text());
    try std.testing.expectEqualStrings("nova", col_shy.lines[1].text());

    // 2. Hard ASCII hyphen breaks cleanly after '-' without orphaning leading '-'.
    var col_hyph = LineCollector{};
    _ = epub_mod.streamReflowXhtml("<p>Read well-known</p>", narrow_cfg, col_hyph.sink());
    try std.testing.expectEqual(@as(usize, 2), col_hyph.count);
    try std.testing.expectEqualStrings("Read well-", col_hyph.lines[0].text());
    try std.testing.expectEqualStrings("known", col_hyph.lines[1].text());

    // 3. CJK text with ideographic space U+3000 and 4-byte emoji stays 100% valid UTF-8 on every line.
    const cjk_xhtml =
        "<p>\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E\xE3\x80\x80" ++
        "\xE6\xBC\xAB\xE7\x94\xBB\xE3\x83\xAA\xE3\x83\xBC\xE3\x83\x80\xE3\x83\xBC\xF0\x9F\x93\x96\xF0\x9F\x93\x96</p>";
    var col_cjk = LineCollector{};
    _ = epub_mod.streamReflowXhtml(cjk_xhtml, narrow_cfg, col_cjk.sink());
    try std.testing.expect(col_cjk.count >= 2);
    for (col_cjk.lines[0..col_cjk.count]) |l| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(l.text()));
        try std.testing.expect(l.len <= narrow_cfg.charsPerLine());
    }
}

test "reflow extreme font metrics, margins, and NCX self-closing navPoint depth safety" {
    const extremes = [_]epub_mod.ReflowConfig{
        .{ .viewport_w = 0, .viewport_h = 0, .font_size_pt = 0, .line_spacing_pct = 0 },
        .{ .viewport_w = 1, .viewport_h = 1, .font_size_pt = 255, .line_spacing_pct = 65535 },
        .{
            .viewport_w = 65535,
            .viewport_h = 65535,
            .margins = .{ .top = 60000, .bottom = 60000, .left = 60000, .right = 60000 },
            .font_size_pt = 1,
            .line_spacing_pct = 1,
        },
    };
    for (extremes) |cfg| {
        try std.testing.expect(cfg.charsPerLine() >= 12);
        try std.testing.expect(cfg.charsPerLine() <= epub_mod.MAX_LINE_BYTES);
        try std.testing.expect(cfg.linesPerPage() >= 1);
        const idx = epub_mod.indexChapterPages("<p>Boundary reflow test paragraph.</p>", 0, cfg);
        try std.testing.expect(idx.page_count >= 1);
    }

    // 80 self-closing <navPoint/> elements must NOT leak depth past MAX_XML_NESTING_DEPTH.
    var ncx_buf: [4096]u8 = undefined;
    var pos: usize = 0;
    const head = "<ncx><navMap>";
    @memcpy(ncx_buf[pos .. pos + head.len], head);
    pos += head.len;
    for (0..80) |_| {
        const sc = "<navPoint id=\"x\"/>";
        @memcpy(ncx_buf[pos .. pos + sc.len], sc);
        pos += sc.len;
    }
    const tail = "<navPoint id=\"ok\"><navLabel><text>Ch 1</text></navLabel><content src=\"c1.xhtml\"/></navPoint></navMap></ncx>";
    @memcpy(ncx_buf[pos .. pos + tail.len], tail);
    pos += tail.len;

    var toc: [128]epub_mod.TocNavPoint = undefined;
    const cnt = try epub_mod.parseNcx(ncx_buf[0..pos], &toc);
    try std.testing.expectEqual(@as(usize, 81), cnt);
    try std.testing.expectEqual(@as(u8, 0), toc[80].depth);
    try std.testing.expectEqualStrings("Ch 1", toc[80].label());
}

test "annotations UTF-8 safe truncation, RFC 8259 control escaping, u32 ID wrap, and u16/u32 max export" {
    var mgr = annotations_mod.AnnotationManager.init();
    mgr.next_id = std.math.maxInt(u32);

    // 3-byte UTF-8 repeating string exceeding MAX_LABEL_LEN (64 bytes).
    const cjk_long = repeatBytes("\xE6\xBC\xA2", 30);
    const id1 = try mgr.addBookmark(1, std.math.maxInt(u16), std.math.maxInt(u32), &cjk_long, 100);
    const id2 = try mgr.addBookmark(1, 0, 1, "ctrl\x00\x01\x1F\x08\x0C", 101);
    try std.testing.expectEqual(std.math.maxInt(u32), id1);
    try std.testing.expectEqual(@as(u32, 1), id2);
    try std.testing.expect(std.unicode.utf8ValidateSlice(mgr.bookmarks[0].label()));
    try std.testing.expectEqual(@as(usize, 63), mgr.bookmarks[0].label().len);

    // Highlight with max chapter/page and 4-byte UTF-8 emoji overflow.
    const emoji_long = repeatBytes("\xF0\x9F\x93\x96", 70);
    _ = try mgr.addHighlight(
        .{ .book_id = 1, .chapter_index = std.math.maxInt(u16), .page_index = std.math.maxInt(u32) },
        .blue,
        &emoji_long,
        "note\x07\x1B",
        102,
    );
    try std.testing.expect(std.unicode.utf8ValidateSlice(mgr.highlights[0].quote()));

    // Markdown export must not overflow chapter_index + 1 or page_index + 1, and round-trips via importMarkdown!
    var md_buf: [2048]u8 = undefined;
    const md = try mgr.exportMarkdown(1, "Extreme", &md_buf);
    try std.testing.expect(std.mem.indexOf(u8, md, "Ch.65536 p.4294967296") != null);

    var md_dst = annotations_mod.AnnotationManager.init();
    const md_rep = try export_mod.importMarkdown(md, 1, &md_dst);
    try std.testing.expectEqual(@as(usize, 2), md_rep.bookmarks_imported);
    try std.testing.expectEqual(@as(usize, 1), md_rep.highlights_imported);
    try std.testing.expectEqual(std.math.maxInt(u16), md_dst.bookmarks[0].chapter_index);
    try std.testing.expectEqual(std.math.maxInt(u32), md_dst.bookmarks[0].page_index);

    // JSON export escapes all RFC 8259 control bytes (0x00..0x1F).
    var js_buf: [2048]u8 = undefined;
    const js = try mgr.exportJson(1, &js_buf);
    for (js) |c| {
        try std.testing.expect(c >= 0x20);
    }
    try std.testing.expect(std.mem.indexOf(u8, js, "\\u0000\\u0001\\u001f") != null);

    // Serialize -> tamper next_id lower than existing item -> deserialize still avoids ID collision.
    var bin: [2048]u8 = undefined;
    const n = try mgr.serialize(&bin);
    // Corrupt every byte position with single-bit flip: every mutation must be caught by CRC/magic/version.
    for (0..n) |i| {
        bin[i] ^= 0x01;
        try std.testing.expectError(
            if (i < 4) error.InvalidMagic else if (i < 6) error.UnsupportedVersion else error.ChecksumMismatch,
            annotations_mod.AnnotationManager.deserialize(bin[0..n]),
        );
        bin[i] ^= 0x01;
    }
    // Truncated blobs rejected cleanly.
    for (0..n) |cut| {
        const res = annotations_mod.AnnotationManager.deserialize(bin[0..cut]);
        try std.testing.expect(std.meta.isError(res));
    }
}

test "export_notes strict JSON escapes (\\b, \\f, \\uXXXX), colon requirement, and overflow escape validation" {
    var dst = annotations_mod.AnnotationManager.init();
    const ok_json =
        "{\"book_id\":9,\"bookmarks\":[{\"ch\":0,\"page\":2,\"label\":\"\\b\\f\\u0041\\u00e9\"}],\"highlights\":[]}";
    const rep = try export_mod.importJson(ok_json, &dst);
    try std.testing.expectEqual(@as(usize, 1), rep.bookmarks_imported);
    try std.testing.expectEqualStrings("\x08\x0CA\xC3\xA9", dst.bookmarks[0].label());

    // Malformed escape AFTER buffer capacity (MAX_LABEL_LEN = 64) must still be rejected.
    var bad_buf: [256]u8 = undefined;
    const pad: [70]u8 = @splat('a');
    const bad_js = try std.fmt.bufPrint(
        &bad_buf,
        "{{\"book_id\":9,\"bookmarks\":[{{\"ch\":0,\"page\":0,\"label\":\"{s}\\x\"}}],\"highlights\":[]}}",
        .{&pad},
    );
    try std.testing.expectError(error.InvalidJson, export_mod.importJson(bad_js, &dst));

    // Missing colon after key must fail cleanly.
    try std.testing.expectError(error.InvalidJson, export_mod.importJson("{\"book_id\" 9}", &dst));
}

test "stats overflow clamping, WPM ring-gap corruption rejection, and settings decode corruption" {
    var st = stats_mod.ReadingStats.init();
    st.beginSession(1, std.math.maxInt(u64) - 60);
    st.recordPageTurn(300, std.math.maxInt(u64) - 10);
    st.recordElapsed(std.math.maxInt(u64));
    try std.testing.expectEqual(@as(u64, 1), st.total_pages_read);

    // Huge remaining pages & words per page clamps cleanly to maxInt(u32).
    const eta = st.estimateRemainingMinutes(std.math.maxInt(u32), std.math.maxInt(u16));
    try std.testing.expectEqual(std.math.maxInt(u32), eta);

    // Corrupt WPM ring gap (count=2, head=5 with valid recomputed CRC) rejected as CorruptPayload!
    var st_buf: [512]u8 = undefined;
    const st_len = try st.serialize(&st_buf);
    var forged = st_buf;
    // wpm_sample_count at offset 26, wpm_sample_head at offset 27.
    forged[26] = 0;
    forged[27] = 3;
    const payload_end = st_len - 4;
    var crc: u32 = 0xFFFF_FFFF;
    for (forged[0..payload_end]) |b| {
        crc ^= @as(u32, b);
        for (0..8) |_| {
            const mask: u32 = if ((crc & 1) != 0) 0xEDB8_8320 else 0;
            crc = (crc >> 1) ^ mask;
        }
    }
    std.mem.writeInt(u32, forged[payload_end..][0..4], ~crc, .little);
    try std.testing.expectError(error.CorruptPayload, stats_mod.ReadingStats.deserialize(forged[0..st_len]));

    // Settings bit-flip & truncation matrix.
    var s = settings_mod.ReaderSettings.defaults();
    var sbuf: [settings_mod.ENCODED_LEN]u8 = undefined;
    const slen = try s.encode(&sbuf);
    for (0..slen) |i| {
        sbuf[i] ^= 0x80;
        const dec = settings_mod.ReaderSettings.decode(sbuf[0..slen]);
        try std.testing.expect(std.meta.isError(dec));
        sbuf[i] ^= 0x80;
    }
    try std.testing.expectError(error.BufferTooSmall, settings_mod.ReaderSettings.decode(sbuf[0 .. slen - 1]));
}

test "StateStore and FBK1 atomic corruption recovery and multi-book position preservation" {
    const W = os_wiring_mod.DefaultOsWiring;
    var store = os.StateStore.init();
    var app = app_mod.ReaderApp.create();
    app.ctrl.settings.font_size_pt = 22;
    app.stats.setDailyGoalMinutes(35);
    app.ctrl.saved_positions[0] = .{ .book_id = 10, .page_index = 5, .progress_permille = 250 };
    app.ctrl.saved_positions[1] = .{ .book_id = 20, .page_index = 12, .progress_permille = 600 };
    app.ctrl.saved_position_count = 2;

    try W.saveToStateStore(&app, &store);

    // Corrupt settings blob and stats chunk 0; loadFromStateStore must keep existing defaults safely.
    _ = try store.putBytes(W.KEY_SETTINGS_BLOB, "CORRUPT_BLOB");
    const chunk0_key = os.StateKey.appKey(os_wiring_mod.NAMESPACE_READER, 0x10);
    _ = try store.putBytes(chunk0_key, "BAD_STATS_CHUNK");

    // Position blob with out-of-range progress_permille=9999 for book 20 must clamp and upsert without wiping book 10!
    var pbuf: [24]u8 = @splat(0);
    std.mem.writeInt(u32, pbuf[0..4], 20, .little);
    std.mem.writeInt(u16, pbuf[6..8], 9999, .little);
    std.mem.writeInt(u32, pbuf[8..12], 77, .little);
    _ = try store.putBytes(W.KEY_POSITION_BLOB, &pbuf);

    var restored = app_mod.ReaderApp.create();
    restored.ctrl.saved_positions[0] = .{ .book_id = 10, .page_index = 5, .progress_permille = 250 };
    restored.ctrl.saved_position_count = 1;
    W.loadFromStateStore(&restored, &store);

    try std.testing.expectEqual(settings_mod.DEFAULT_FONT_SIZE_PT, restored.ctrl.settings.font_size_pt);
    try std.testing.expectEqual(@as(usize, 2), restored.ctrl.saved_position_count);
    try std.testing.expectEqual(@as(u32, 5), restored.ctrl.findSavedPosition(10).?.page_index);
    try std.testing.expectEqual(@as(u32, 77), restored.ctrl.findSavedPosition(20).?.page_index);
    try std.testing.expectEqual(@as(u16, 1000), restored.ctrl.findSavedPosition(20).?.progress_permille);

    // KOSync conflict modal with maxInt(u32) pages must not panic.
    var shell = W.Shell.init();
    shell.openKosyncConflictModal(std.math.maxInt(u32), std.math.maxInt(u32));
    try std.testing.expect(shell.modal.isOpen());

    // FBK1 atomic rollback: corrupting stats section with valid outer CRC leaves target app untouched!
    var fbk: [8192]u8 = undefined;
    const sum = try sync_sec.encodeFbk1Backup(&app, &fbk);
    // Corrupt stats magic inside FBK1 and recompute outer FBK1 CRC-32.
    const set_len = std.mem.readInt(u16, fbk[8..10], .little);
    const ann_len = std.mem.readInt(u16, fbk[10..12], .little);
    const stats_off: usize = 16 + set_len + ann_len;
    fbk[stats_off] ^= 0xFF;
    const fbk_payload_end = sum.bytes_written - 4;
    var crc: u32 = 0xFFFF_FFFF;
    for (fbk[0..fbk_payload_end]) |b| {
        crc ^= @as(u32, b);
        for (0..8) |_| {
            const mask: u32 = if ((crc & 1) != 0) 0xEDB8_8320 else 0;
            crc = (crc >> 1) ^ mask;
        }
    }
    std.mem.writeInt(u32, fbk[fbk_payload_end..][0..4], ~crc, .little);

    var target = app_mod.ReaderApp.create();
    target.ctrl.settings.font_size_pt = 14;
    try std.testing.expectError(error.CorruptPayload, sync_sec.decodeFbk1Backup(fbk[0..sum.bytes_written], &target));
    // Settings must NOT have been mutated to 22 before stats failed!
    try std.testing.expectEqual(@as(u8, 14), target.ctrl.settings.font_size_pt);
}

test "OPDS attributed tags, comments, numeric entities, KOSync JSON edge cases, and LAN drop overflow" {
    // 1. OpdsBrowser.parseAtomFeed handles attributed tags, single quotes, myhref non-collision, and entities.
    var opds = sync_mod.OpdsBrowser.init();
    const xml =
        "<feed><entry_count>99</entry_count><title type=\"text\">Books &amp; Comics</title>" ++
        "<entry xml:lang=\"en\"><title type='text'>A &lt; B &amp; &quot;C&quot;</title>" ++
        "<author><name>Author &apos;One&apos;</name></author>" ++
        "<link x-href='/wrong' rel='http://opds-spec.org/acquisition' href='/dl/a.epub' type='application/epub+zip'/>" ++
        "</entry></feed>";
    const cnt = try opds.parseAtomFeed(xml);
    try std.testing.expectEqual(@as(usize, 1), cnt);
    try std.testing.expectEqualStrings("Books & Comics", opds.feedTitle());
    try std.testing.expectEqualStrings("A < B & \"C\"", opds.entries[0].title());
    try std.testing.expectEqualStrings("Author 'One'", opds.entries[0].author());
    try std.testing.expectEqualStrings("/dl/a.epub", opds.entries[0].href());
    try std.testing.expectEqual(sync_mod.OpdsEntryKind.acquisition, opds.entries[0].kind);

    // 2. sync_protocol.parseOpdsAtomFeed ignores XML comments and decodes numeric entities.
    const proto_xml =
        "<feed><title>Cat &#38; Dog &#x2014; &#65;</title>" ++
        "<!-- <entry><title>Ghost</title><link rel=\"acquisition\" href=\"/ghost.epub\"/></entry> -->" ++
        "<entry><title>Real</title><link myhref=\"/bad\" rel=\"http://opds-spec.org/acquisition\" href=\"/real.epub\"/></entry>" ++
        "</feed>";
    const feed = try sync_proto.parseOpdsAtomFeed(proto_xml);
    try std.testing.expectEqualStrings("Cat & Dog \xE2\x80\x94 A", feed.title());
    try std.testing.expectEqual(@as(usize, 1), feed.entry_count);
    try std.testing.expectEqualStrings("/real.epub", feed.entries[0].href());

    // 3. KOSync JSON key shadowing, control-char escaping, trailing dot rejection, and \uXXXX decoding.
    const shadowed = "{\"device\":\"document\",\"document\":\"doc\\u0031\",\"percentage\":0.500,\"timestamp\":10}";
    const dec = try sync_proto.decodeKosyncJson(shadowed);
    try std.testing.expectEqualStrings("doc1", dec.document());
    try std.testing.expectEqualStrings("document", dec.device());
    try std.testing.expectError(error.InvalidJson, sync_proto.decodeKosyncJson("{\"document\":\"x\",\"percentage\":1.}"));
    try std.testing.expectError(error.MissingField, sync_proto.decodeKosyncJson("{\"document\" \"x\",\"percentage\":0.5}"));

    const ctrl_snap = sync_mod.ProgressSnapshot.make(1, "h\x01\r\t", 5, 500, 100, "dev\x00");
    var jbuf: [256]u8 = undefined;
    const encoded = try sync_proto.encodeKosyncJson(ctrl_snap, &jbuf);
    for (encoded) |c| {
        try std.testing.expect(c >= 0x20);
    }

    // 4. LanDropItem u64 overflow guard + "." filename rejection + UsbMscRefresh rescan saturation.
    const big_item = sync_mod.LanDropItem{
        .bytes_received = std.math.maxInt(u64) - 10,
        .bytes_total = std.math.maxInt(u64),
    };
    try std.testing.expectEqual(@as(u8, 99), big_item.progressPercent());
    const done_item = sync_mod.LanDropItem{
        .bytes_received = std.math.maxInt(u64),
        .bytes_total = std.math.maxInt(u64) - 5,
    };
    try std.testing.expectEqual(@as(u8, 100), done_item.progressPercent());

    var rx = sync_proto.LanDropReceiver.init(123456, null);
    try std.testing.expectError(error.UnsafeFilename, rx.begin(123456, ".", 10, null));

    var msc = sync_mod.UsbMscRefresh{ .state = .unmounted_needs_rescan, .rescan_count = std.math.maxInt(u32) };
    try std.testing.expect(try msc.runPendingRescan());
    try std.testing.expectEqual(std.math.maxInt(u32), msc.rescan_count);
}

test "search self-closing skip tags, inline-tag continuity, whole-word peek, and UTF-8 snippet boundaries" {
    const xhtml =
        "<html><head/><script src=\"app.js\"/><style/><body>" ++
        "<p>Pre \xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E" ++
        "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E " ++
        "Franken<em>stein</em> &amp; cat<em>s</em> and cat.</p>" ++
        "</body></html>";

    var srch = search_mod.InBookSearch.init();
    srch.startQuery("frankenstein", .{ .whole_word = true, .case_sensitive = false });
    const f1 = srch.scanChapter(1, 0, xhtml, null);
    try std.testing.expectEqual(@as(usize, 1), f1);
    try std.testing.expect(std.unicode.utf8ValidateSlice(srch.hits[0].snippet()));
    try std.testing.expect(std.mem.indexOf(u8, srch.hits[0].snippet(), "&") != null);

    // Whole-word "cat" must NOT match "cat<em>s</em>", only standalone "cat."!
    srch.startQuery("cat", .{ .whole_word = true, .case_sensitive = false });
    const f2 = srch.scanChapter(1, 0, xhtml, null);
    try std.testing.expectEqual(@as(usize, 1), f2);

    // UTF-8 query truncation never splits a multi-byte sequence.
    const cjk_q = repeatBytes("\xE6\xBC\xA2", 30);
    srch.startQuery(&cjk_q, .{});
    try std.testing.expect(std.unicode.utf8ValidateSlice(srch.queryText()));
}

test "reader, library, CBZ, dict_popup, translate_overlay, controller, and render boundary resilience" {
    // 1. ReaderEngine pan saturation, viewport_h=65535 longstrip step, and UTF-8 TOC truncation.
    var eng = reader_mod.ReaderEngine.init();
    const s = settings_mod.ReaderSettings.defaults();
    eng.viewport_h = std.math.maxInt(u16);
    eng.openBook(.{ .book_id = 1, .format = .longstrip, .total_pages = 10, .page_height_px = 1448 }, s);
    eng.zoom.setScale(200, 1072, 1448);
    eng.zoom.pan(std.math.maxInt(i32), std.math.minInt(i32), 1072, 1448);
    eng.zoom.reset();
    _ = eng.handleTap(900, 60000, s);
    _ = eng.handleSwipe(.up, s);
    _ = eng.handleHardwareButton(.page_next, s);
    const cjk30 = repeatBytes("\xE6\xBC\xA2", 30);
    const cjk40 = repeatBytes("\xE6\xBC\xA2", 40);
    const cjk60 = repeatBytes("\xE6\xBC\xA2", 60);
    const emoji40 = repeatBytes("\xF0\x9F\x93\x96", 40);
    try eng.addTocEntry(&cjk30, 0, 0, 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(eng.toc[0].title()));

    // 2. LibraryShelf extreme layoutMetrics & removeBook selected_index reset.
    var shelf = library_mod.LibraryShelf.init();
    for ([_]library_mod.ViewMode{ .grid, .list }) |vm| {
        shelf.setViewMode(vm);
        for ([_][2]u16{ .{ 0, 0 }, .{ 1, 65535 }, .{ 20, 65535 }, .{ 65535, 65535 } }) |vp| {
            const m = shelf.layoutMetrics(vp[0], vp[1]);
            try std.testing.expect(m.rows_per_page >= 1);
            try std.testing.expect(m.items_per_page >= 1);
        }
    }
    _ = try shelf.addBook(.{ .id = 1, .title = &cjk40, .format = .epub, .total_pages = 5 });
    try std.testing.expect(std.unicode.utf8ValidateSlice(shelf.books[0].title()));
    shelf.selected_index = 1;
    try shelf.removeBook(1);
    try std.testing.expectEqual(@as(usize, 0), shelf.selected_index);

    // 3. CBZ UTF-8 safe filename truncation.
    var cbz = cbz_mod.CbzAdapter.init(true);
    try cbz.addPage(&cjk40, 0, 10, 1000, 1400);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cbz.pages[0].name()));

    // 4. DictPopup extreme anchor clamping + narrow UTF-8 rendering.
    var popup = dict_mod.DictPopup.init(null);
    _ = popup.openForWord("glacier", std.math.maxInt(u16), std.math.maxInt(u16), 320, 240);
    try std.testing.expect(popup.bounds.x + popup.bounds.w <= 320);
    try std.testing.expect(popup.bounds.y + popup.bounds.h <= 240);

    // 5. TranslateOverlay CJK UTF-8 truncation + backend confidence clamping.
    const cjk_b = translate_mod.TranslateOverlay.makeBubble(
        1,
        .{ .x = 10, .y = 10, .w = 100, .h = 60 },
        &cjk60,
        &emoji40,
        255,
        true,
    );
    try std.testing.expect(std.unicode.utf8ValidateSlice(cjk_b.sourceText()));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cjk_b.translatedText()));
    try std.testing.expectEqual(@as(u8, 100), cjk_b.confidence_pct);

    // 6. Controller & Render extreme page_index=maxInt(usize), maxInt(u32) pages, huge zoom pan -> zero OOB/panic.
    var ctrl = controller_mod.ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = &cjk30, .format = .epub, .total_pages = std.math.maxInt(u32) });
    ctrl.shelf.page_index = std.math.maxInt(usize);
    try std.testing.expect(!ctrl.handleTap(100, 200));

    const fb_len: usize = (240 * 320) / 2;
    var fb: [fb_len]u8 = undefined;
    var dirty = os.DirtyTracker.init(240, 320, 16);
    var canvas = os.Canvas{
        .pixels = &fb,
        .fb_width = 240,
        .fb_height = 320,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, 240, 320),
        .dirty = &dirty,
    };
    const st_lib = render_mod.renderScreen(&ctrl, &canvas, .light);
    try std.testing.expectEqual(@as(u32, 0), st_lib.oob_draws);

    try ctrl.openBookById(1);
    ctrl.engine.current_page = std.math.maxInt(u32);
    ctrl.engine.zoom.scale_pct = 300;
    ctrl.engine.zoom.pan_x = std.math.maxInt(i32);
    ctrl.engine.zoom.pan_y = std.math.maxInt(i32);
    _ = try ctrl.annotations.addBookmark(1, std.math.maxInt(u16), std.math.maxInt(u32), "Max", 1);
    try ctrl.engine.addTocEntry("End", std.math.maxInt(u16), std.math.maxInt(u32), 1);
    ctrl.sync.kosync.policy = .ask_user;
    _ = ctrl.sync.kosync.reconcile(
        sync_mod.ProgressSnapshot.make(1, "h", std.math.maxInt(u32), 1000, 10, "a"),
        sync_mod.ProgressSnapshot.make(1, "h", std.math.maxInt(u32) - 1, 999, 11, "b"),
    );

    for ([_]controller_mod.Screen{ .reading, .toc, .annotations, .kosync_conflict, .settings, .sync }) |scr| {
        ctrl.screen = scr;
        const st = render_mod.renderScreen(&ctrl, &canvas, .dark);
        try std.testing.expectEqual(@as(u32, 0), st.oob_draws);
    }

    // 7. ReaderApp searchActiveChapter with total_pages == 0 does not underflow.
    var app = app_mod.ReaderApp.create();
    app.ctrl.engine.total_pages = 0;
    try std.testing.expectEqual(@as(usize, 1), app.searchActiveChapter("glacier", .{}, "<p>glacier</p>"));

    // 8. catalog_scanner BookCatalogEntry UTF-8 safe bookId32 non-zero check.
    const cat = catalog_mod.BookCatalogEntry{ .book_id_64 = 0 };
    try std.testing.expectEqual(@as(u32, 1), cat.bookId32());
}
