//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap in-book full-text search engine over raw XHTML or plain text
//! chapters. Strips tags and decodes common HTML entities on the fly, maps
//! byte offsets to reflowed pages via `ChapterPageIndex`, and extracts
//! UTF-8-safe context snippets with highlight spans.

const std = @import("std");
const epub_mod = @import("epub_adapter.zig");
const library_mod = @import("library.zig");

pub const MAX_HITS: usize = 64;
pub const MAX_QUERY_LEN: usize = 64;
pub const MAX_SNIPPET_LEN: usize = 96;

pub const SearchOptions = struct {
    case_sensitive: bool = false,
    whole_word: bool = false,
    strip_html: bool = true,
};

pub const InBookHit = struct {
    book_id: u32 = 0,
    spine_index: u16 = 0,
    page_index: u32 = 0,
    byte_offset: u32 = 0,
    match_len: u16 = 0,
    match_start_in_snippet: u8 = 0,
    snippet_buf: [MAX_SNIPPET_LEN]u8 = @splat(0),
    snippet_len: u8 = 0,

    pub fn snippet(self: *const InBookHit) []const u8 {
        return self.snippet_buf[0..self.snippet_len];
    }
};

pub const InBookSearch = struct {
    query_buf: [MAX_QUERY_LEN]u8 = @splat(0),
    query_len: u8 = 0,
    options: SearchOptions = .{},
    hits: [MAX_HITS]InBookHit = @splat(.{}),
    hit_count: usize = 0,
    active_hit: usize = 0,
    truncated: bool = false,

    pub fn init() InBookSearch {
        return .{};
    }

    pub fn clear(self: *InBookSearch) void {
        self.query_len = 0;
        self.hit_count = 0;
        self.active_hit = 0;
        self.truncated = false;
    }

    pub fn queryText(self: *const InBookSearch) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn startQuery(self: *InBookSearch, query: []const u8, options: SearchOptions) void {
        self.clear();
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        const n = utf8SafeLen(trimmed[0..@min(trimmed.len, MAX_QUERY_LEN)]);
        @memcpy(self.query_buf[0..n], trimmed[0..n]);
        self.query_len = @intCast(n);
        self.options = options;
    }

    /// Scans `chapter_bytes` (XHTML or plain text) and appends matching hits into `self.hits`.
    /// Returns the number of newly added hits for this chapter.
    pub fn scanChapter(
        self: *InBookSearch,
        book_id: u32,
        spine_index: u16,
        chapter_bytes: []const u8,
        page_index_opt: ?*const epub_mod.ChapterPageIndex,
    ) usize {
        const needle = self.queryText();
        if (needle.len == 0 or chapter_bytes.len == 0) return 0;

        var added: usize = 0;
        // Rolling normalized window for streaming tag-stripped matching (zero heap!).
        var ring_bytes: [MAX_QUERY_LEN + 64]u8 = @splat(0);
        var ring_offsets: [MAX_QUERY_LEN + 64]u32 = @splat(0);
        var ring_len: usize = 0;

        var skip_depth: usize = 0;
        var last_was_space = true;
        var prev_boundary_ok = true;
        var i: usize = 0;

        while (i < chapter_bytes.len) {
            const b = chapter_bytes[i];

            if (self.options.strip_html and b == '<') {
                if (std.mem.startsWith(u8, chapter_bytes[i..], "<!--")) {
                    const close_rel = std.mem.indexOf(u8, chapter_bytes[i + 4 ..], "-->") orelse break;
                    i = i + 4 + close_rel + 3;
                    continue;
                }
                const gt = std.mem.indexOfScalar(u8, chapter_bytes[i..], '>') orelse break;
                const tag = chapter_bytes[i .. i + gt + 1];
                if (isSkipOpen(tag) and !isSelfClosingTag(tag)) {
                    skip_depth +|= 1;
                } else if (isSkipClose(tag)) {
                    if (skip_depth > 0) skip_depth -= 1;
                } else if (skip_depth == 0 and isBlockTag(tag) and !last_was_space) {
                    pushRing(&ring_bytes, &ring_offsets, &ring_len, ' ', @intCast(i));
                    last_was_space = true;
                }
                i += gt + 1;
                continue;
            }

            if (skip_depth > 0) {
                i += 1;
                continue;
            }

            const src_off: u32 = @intCast(i);
            var dec_buf: [8]u8 = undefined;
            var chunk: []const u8 = chapter_bytes[i .. i + 1];
            var step: usize = 1;

            if (self.options.strip_html and b == '&') {
                if (std.mem.indexOfScalar(u8, chapter_bytes[i..@min(i + 12, chapter_bytes.len)], ';')) |semi| {
                    const dlen = epub_mod.decodeEntity(chapter_bytes[i + 1 .. i + semi], &dec_buf);
                    if (dlen > 0) {
                        chunk = dec_buf[0..dlen];
                        step = semi + 1;
                    }
                }
            }
            i += step;

            for (chunk) |ch| {
                const norm: u8 = if (isAsciiSpace(ch)) ' ' else ch;
                if (norm == ' ' and last_was_space) continue;
                last_was_space = (norm == ' ');
                pushRing(&ring_bytes, &ring_offsets, &ring_len, norm, src_off);

                if (ring_len >= needle.len) {
                    const cand_start = ring_len - needle.len;
                    if (sliceMatches(ring_bytes[cand_start..ring_len], needle, self.options.case_sensitive)) {
                        const left_ok = if (!self.options.whole_word) true else blk: {
                            if (cand_start == 0) break :blk prev_boundary_ok;
                            break :blk !isWordChar(ring_bytes[cand_start - 1]);
                        };
                        const right_ok = if (!self.options.whole_word) true else blk: {
                            const next_byte = peekNextPlainByte(chapter_bytes, i, self.options.strip_html);
                            break :blk if (next_byte) |nb| !isWordChar(nb) else true;
                        };

                        if (left_ok and right_ok) {
                            if (self.hit_count >= MAX_HITS) {
                                self.truncated = true;
                                return added;
                            }
                            const match_off = ring_offsets[cand_start];
                            const pg: u32 = if (page_index_opt) |pidx| pidx.pageForByteOffset(match_off) else 0;
                            var hit = InBookHit{
                                .book_id = book_id,
                                .spine_index = spine_index,
                                .page_index = pg,
                                .byte_offset = match_off,
                                .match_len = @intCast(needle.len),
                            };
                            buildSnippet(chapter_bytes, match_off, needle.len, self.options.strip_html, &hit);
                            self.hits[self.hit_count] = hit;
                            self.hit_count += 1;
                            added += 1;
                        }
                    }
                }
                if (ring_len == ring_bytes.len) {
                    prev_boundary_ok = !isWordChar(ring_bytes[0]);
                }
            }
        }
        return added;
    }

    pub fn currentHit(self: *const InBookSearch) ?*const InBookHit {
        if (self.hit_count == 0 or self.active_hit >= self.hit_count) return null;
        return &self.hits[self.active_hit];
    }

    pub fn nextHit(self: *InBookSearch) ?*const InBookHit {
        if (self.hit_count == 0) return null;
        self.active_hit = (self.active_hit + 1) % self.hit_count;
        return &self.hits[self.active_hit];
    }

    pub fn prevHit(self: *InBookSearch) ?*const InBookHit {
        if (self.hit_count == 0) return null;
        self.active_hit = if (self.active_hit == 0) self.hit_count - 1 else self.active_hit - 1;
        return &self.hits[self.active_hit];
    }

    /// Exports current in-book search hits into `library.SearchHit` records.
    pub fn exportToLibraryHits(self: *const InBookSearch, out: []library_mod.SearchHit) usize {
        const count = @min(self.hit_count, out.len);
        for (0..count) |idx| {
            const src = &self.hits[idx];
            var dst = library_mod.SearchHit{
                .book_id = src.book_id,
                .chapter = src.spine_index,
                .page = src.page_index,
                .byte_offset = src.byte_offset,
                .score = 1000 -| @as(u16, @intCast(idx)),
                .from_full_text = true,
            };
            const sn = @min(src.snippet_len, library_mod.MAX_SNIPPET_LEN);
            @memcpy(dst.snippet_buf[0..sn], src.snippet_buf[0..sn]);
            dst.snippet_len = @intCast(sn);
            out[idx] = dst;
        }
        return count;
    }
};

fn pushRing(bytes: []u8, offsets: []u32, len: *usize, b: u8, off: u32) void {
    if (len.* < bytes.len) {
        bytes[len.*] = b;
        offsets[len.*] = off;
        len.* += 1;
        return;
    }
    const keep = bytes.len - 1;
    std.mem.copyForwards(u8, bytes[0..keep], bytes[1..]);
    std.mem.copyForwards(u32, offsets[0..keep], offsets[1..]);
    bytes[keep] = b;
    offsets[keep] = off;
}

fn buildSnippet(src: []const u8, match_off: u32, match_len: usize, strip_html: bool, hit: *InBookHit) void {
    if (match_off >= src.len) return;
    var start_scan: usize = if (match_off > 32) @as(usize, match_off) - 32 else 0;
    // Advance past any orphan UTF-8 continuation bytes so snippet starts on a valid codepoint.
    while (start_scan < match_off and (src[start_scan] & 0xC0) == 0x80) : (start_scan += 1) {}
    const end_u64: u64 = @as(u64, match_off) + @as(u64, match_len) + 56;
    const end_scan: usize = @intCast(@min(end_u64, @as(u64, src.len)));
    var out_i: usize = 0;
    var last_space = true;
    var match_marked = false;
    var i: usize = start_scan;

    while (i < end_scan and out_i < MAX_SNIPPET_LEN) {
        if (!match_marked and i >= match_off) {
            hit.match_start_in_snippet = @intCast(out_i);
            match_marked = true;
        }
        const b = src[i];
        if (strip_html and b == '<') {
            if (std.mem.startsWith(u8, src[i..end_scan], "<!--")) {
                const close_rel = std.mem.indexOf(u8, src[i + 4 .. end_scan], "-->") orelse break;
                i = i + 4 + close_rel + 3;
                continue;
            }
            const gt = std.mem.indexOfScalar(u8, src[i..end_scan], '>') orelse break;
            const tag = src[i .. i + gt + 1];
            if (isBlockTag(tag) and !last_space and out_i < MAX_SNIPPET_LEN) {
                hit.snippet_buf[out_i] = ' ';
                out_i += 1;
                last_space = true;
            }
            i += gt + 1;
            continue;
        }
        if (strip_html and b == '&') {
            if (std.mem.indexOfScalar(u8, src[i..@min(i + 12, end_scan)], ';')) |semi| {
                var dec_buf: [8]u8 = undefined;
                const dlen = epub_mod.decodeEntity(src[i + 1 .. i + semi], &dec_buf);
                if (dlen > 0) {
                    const copy_n = @min(dlen, MAX_SNIPPET_LEN - out_i);
                    @memcpy(hit.snippet_buf[out_i .. out_i + copy_n], dec_buf[0..copy_n]);
                    out_i += copy_n;
                    last_space = (dec_buf[copy_n - 1] == ' ');
                    i += semi + 1;
                    continue;
                }
            }
        }
        if (isAsciiSpace(b)) {
            if (!last_space) {
                hit.snippet_buf[out_i] = ' ';
                out_i += 1;
                last_space = true;
            }
            i += 1;
            continue;
        }
        hit.snippet_buf[out_i] = b;
        out_i += 1;
        last_space = false;
        i += 1;
    }
    hit.snippet_len = @intCast(utf8SafeLen(hit.snippet_buf[0..out_i]));
}

fn peekNextPlainByte(src: []const u8, start: usize, strip_html: bool) ?u8 {
    var i = start;
    while (i < src.len) {
        if (strip_html and src[i] == '<') {
            if (std.mem.startsWith(u8, src[i..], "<!--")) {
                const close_rel = std.mem.indexOf(u8, src[i + 4 ..], "-->") orelse return null;
                i = i + 4 + close_rel + 3;
                continue;
            }
            const gt = std.mem.indexOfScalar(u8, src[i..], '>') orelse return null;
            const tag = src[i .. i + gt + 1];
            i += gt + 1;
            if (isBlockTag(tag)) return ' ';
            continue;
        }
        return src[i];
    }
    return null;
}

fn sliceMatches(a: []const u8, b: []const u8, case_sensitive: bool) bool {
    if (a.len != b.len) return false;
    if (case_sensitive) return std.mem.eql(u8, a, b);
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isSelfClosingTag(tag: []const u8) bool {
    return tag.len >= 2 and tag[tag.len - 2] == '/';
}

fn isBlockTag(tag: []const u8) bool {
    const names = [_][]const u8{
        "<p",       "</p",       "<br",  "<div", "</div",       "<li",          "</li",
        "<h1",      "</h1",      "<h2",  "</h2", "<h3",         "</h3",         "<h4",
        "</h4",     "<h5",       "</h5", "<h6",  "</h6",        "<tr",          "</tr",
        "<td",      "</td",      "<th",  "</th", "<blockquote", "</blockquote", "<hr",
        "<section", "</section",
    };
    inline for (names) |nm| {
        if (startsWithTag(tag, nm)) return true;
    }
    return false;
}

fn isSkipOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script");
}

fn isSkipClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script");
}

fn startsWithTag(tag: []const u8, comptime prefix: []const u8) bool {
    if (tag.len < prefix.len) return false;
    for (prefix, 0..) |ch, idx| {
        if (std.ascii.toLower(tag[idx]) != ch) return false;
    }
    return tag.len == prefix.len or tag[prefix.len] == '>' or tag[prefix.len] == '/' or isAsciiSpace(tag[prefix.len]);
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
    if ((end - 1) + expected <= slice.len) return slice.len;
    return end - 1;
}

test "in-book search strips HTML, decodes entities, honors whole-word, and maps pages" {
    const xhtml =
        \\<html><head><title>monster ignored</title></head>
        \\<body>
        \\<p>The monster &amp; monsters walked across Geneva.</p>
        \\<p>Another Monster appeared near the glacier.</p>
        \\</body></html>
    ;

    const page_idx = epub_mod.indexChapterPages(xhtml, 2, .{});
    var search = InBookSearch.init();

    // Whole-word case-insensitive search matches "monster" and "Monster", skips "monsters" and <head>.
    search.startQuery("monster", .{ .whole_word = true, .case_sensitive = false });
    const found = search.scanChapter(7, 2, xhtml, &page_idx);
    try std.testing.expectEqual(@as(usize, 2), found);
    try std.testing.expectEqual(@as(u16, 2), search.hits[0].spine_index);
    try std.testing.expect(search.hits[0].snippet().len > 0);
    try std.testing.expect(std.mem.indexOf(u8, search.hits[0].snippet(), "monster") != null);

    // Navigation cursor wraps cleanly.
    try std.testing.expectEqual(search.hits[0].byte_offset, search.currentHit().?.byte_offset);
    try std.testing.expectEqual(search.hits[1].byte_offset, search.nextHit().?.byte_offset);
    try std.testing.expectEqual(search.hits[0].byte_offset, search.nextHit().?.byte_offset);
    try std.testing.expectEqual(search.hits[1].byte_offset, search.prevHit().?.byte_offset);

    // Export to library.SearchHit contract.
    var lib_hits: [4]library_mod.SearchHit = undefined;
    try std.testing.expectEqual(@as(usize, 2), search.exportToLibraryHits(&lib_hits));
    try std.testing.expect(lib_hits[0].from_full_text);
    try std.testing.expectEqual(@as(u32, 7), lib_hits[0].book_id);
}

test "in-book search runs directly over real inflated Frankenstein EPUB chapter" {
    const zip_mod = @import("zip_reader.zig");
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "content/library/Frankenstein - Mary Shelley.epub",
        std.testing.allocator,
        .limited(4 * 1024 * 1024),
    );
    defer std.testing.allocator.free(raw);

    const scratch = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(scratch);

    const archive = try zip_mod.ZipArchive.parse(raw);
    var cont_buf: [1024]u8 = undefined;
    const cont = try archive.readEntryByName(raw, "META-INF/container.xml", &cont_buf);
    const opf_path = zip_mod.extractContainerRootfile(cont).?;
    const opf = try archive.readEntryByName(raw, opf_path, scratch);
    const pkg = try epub_mod.parseOpf(opf);

    var search = InBookSearch.init();
    search.startQuery("Geneva", .{ .whole_word = true, .case_sensitive = false });

    var total_hits: usize = 0;
    var path_buf: [160]u8 = undefined;
    const limit = @min(pkg.spine_count, 8);
    for (0..limit) |si| {
        const ch_path = zip_mod.resolveOpfHref(opf_path, pkg.spine[si].href(), &path_buf) orelse continue;
        const xhtml = archive.readEntryByName(raw, ch_path, scratch) catch continue;
        const pidx = epub_mod.indexChapterPages(xhtml, @intCast(si), .{});
        total_hits += search.scanChapter(1, @intCast(si), xhtml, &pidx);
    }
    try std.testing.expect(total_hits >= 1);
    try std.testing.expect(search.currentHit() != null);
}
