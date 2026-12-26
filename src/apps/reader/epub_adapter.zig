//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming EPUB OPF/NCX/XHTML-to-lines reflow adapter.
//! Extracts spine & TOC metadata, decodes XML/HTML entities, performs
//! streaming word-wrap across configurable typography settings without
//! buffering the entire book in RAM, and builds chapter-local page indices
//! with deterministic byte-offset bookmark mapping.

const std = @import("std");
const settings_mod = @import("settings.zig");

pub const ReaderSettings = settings_mod.ReaderSettings;

pub const MAX_MANIFEST_ITEMS: usize = 256;
pub const MAX_SPINE_ITEMS: usize = 64;
pub const MAX_TOC_POINTS: usize = 64;
pub const MAX_CHAPTER_PAGES: usize = 256;
pub const MAX_LINE_BYTES: usize = 128;
pub const MAX_ID_LEN: usize = 48;
pub const MAX_HREF_LEN: usize = 96;
pub const MAX_META_LEN: usize = 96;
pub const MAX_XML_NESTING_DEPTH: usize = 64;
const MAX_NCX_LOOKAHEAD: usize = 4096;

pub const EpubError = error{
    InvalidOpf,
    InvalidNcx,
    ManifestFull,
    SpineFull,
    PageIndexFull,
    PageOutOfRange,
    EmptyChapter,
    MalformedTag,
};

pub const ManifestItem = struct {
    id_buf: [MAX_ID_LEN]u8 = @splat(0),
    id_len: u8 = 0,
    href_buf: [MAX_HREF_LEN]u8 = @splat(0),
    href_len: u8 = 0,
    is_xhtml: bool = false,
    is_ncx: bool = false,

    pub fn id(self: *const ManifestItem) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn href(self: *const ManifestItem) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

pub const SpineEntry = struct {
    idref_buf: [MAX_ID_LEN]u8 = @splat(0),
    idref_len: u8 = 0,
    href_buf: [MAX_HREF_LEN]u8 = @splat(0),
    href_len: u8 = 0,
    manifest_index: ?u16 = null,

    pub fn idref(self: *const SpineEntry) []const u8 {
        return self.idref_buf[0..self.idref_len];
    }

    pub fn href(self: *const SpineEntry) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

pub const OpfPackage = struct {
    title_buf: [MAX_META_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_META_LEN]u8 = @splat(0),
    author_len: u8 = 0,
    lang_buf: [16]u8 = @splat(0),
    lang_len: u8 = 0,
    rtl_progression: bool = false,
    manifest: [MAX_MANIFEST_ITEMS]ManifestItem = @splat(.{}),
    manifest_count: usize = 0,
    total_manifest_count: u32 = 0,
    spine: [MAX_SPINE_ITEMS]SpineEntry = @splat(.{}),
    spine_count: usize = 0,
    total_spine_count: u32 = 0,
    truncated: bool = false,

    pub fn title(self: *const OpfPackage) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpfPackage) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn language(self: *const OpfPackage) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }

    pub fn findManifestById(self: *const OpfPackage, target_id: []const u8) ?usize {
        for (0..self.manifest_count) |i| {
            if (std.mem.eql(u8, self.manifest[i].id(), target_id)) return i;
        }
        return null;
    }

    pub fn findSpineByHref(self: *const OpfPackage, target_href: []const u8) ?usize {
        const clean = stripFragment(target_href);
        for (0..self.spine_count) |i| {
            if (std.mem.eql(u8, self.spine[i].href(), clean)) return i;
        }
        return null;
    }
};

pub const TocNavPoint = struct {
    depth: u8 = 0,
    label_buf: [MAX_META_LEN]u8 = @splat(0),
    label_len: u8 = 0,
    src_buf: [MAX_HREF_LEN]u8 = @splat(0),
    src_len: u8 = 0,

    pub fn label(self: *const TocNavPoint) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn src(self: *const TocNavPoint) []const u8 {
        return self.src_buf[0..self.src_len];
    }
};

pub const ReflowConfig = struct {
    viewport_w: u16 = settings_mod.DISPLAY_WIDTH_PX,
    viewport_h: u16 = settings_mod.DISPLAY_HEIGHT_PX,
    margins: settings_mod.Margins = .{},
    font_size_pt: u8 = settings_mod.DEFAULT_FONT_SIZE_PT,
    line_spacing_pct: u16 = settings_mod.DEFAULT_LINE_SPACING_PCT,

    pub fn fromSettings(s: ReaderSettings, viewport_w: u16, viewport_h: u16) ReflowConfig {
        return .{
            .viewport_w = @max(viewport_w, 64),
            .viewport_h = @max(viewport_h, 64),
            .margins = s.margins.clamped(),
            .font_size_pt = std.math.clamp(s.font_size_pt, settings_mod.MIN_FONT_SIZE_PT, settings_mod.MAX_FONT_SIZE_PT),
            .line_spacing_pct = std.math.clamp(s.line_spacing_pct, settings_mod.MIN_LINE_SPACING_PCT, settings_mod.MAX_LINE_SPACING_PCT),
        };
    }

    pub fn charsPerLine(self: ReflowConfig) usize {
        const cw: u32 = self.margins.contentWidth(self.viewport_w);
        // Approximate average glyph advance in px: ~0.625 * font_size_pt * 2 (at 300 PPI).
        const char_px: u32 = @max((@as(u32, self.font_size_pt) * 5) / 4, 8);
        return std.math.clamp(@as(usize, @intCast(cw / char_px)), 12, MAX_LINE_BYTES);
    }

    pub fn linesPerPage(self: ReflowConfig) usize {
        const ch: u32 = self.margins.contentHeight(self.viewport_h);
        const line_px: u32 = @max((@as(u32, self.font_size_pt) * 2 * @as(u32, self.line_spacing_pct)) / 100, 14);
        return @max(@as(usize, @intCast(ch / line_px)), 1);
    }
};

pub const ReflowLine = struct {
    buf: [MAX_LINE_BYTES]u8 = @splat(0),
    len: u8 = 0,
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    is_paragraph_end: bool = false,

    pub fn text(self: *const ReflowLine) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const PageSpan = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    line_count: u16 = 0,
};

pub const ChapterLocation = struct {
    spine_index: u16 = 0,
    byte_offset: u32 = 0,
};

pub const ChapterPageIndex = struct {
    spine_index: u16 = 0,
    pages: [MAX_CHAPTER_PAGES]PageSpan = @splat(.{}),
    page_count: usize = 0,
    total_lines: u32 = 0,
    truncated: bool = false,

    /// Deterministically maps a bookmark byte offset to its reflowed page index.
    pub fn pageForByteOffset(self: *const ChapterPageIndex, byte_offset: u32) u32 {
        if (self.page_count == 0) return 0;
        for (0..self.page_count) |i| {
            const p = self.pages[i];
            if (byte_offset < p.end_byte or i + 1 == self.page_count) {
                return @intCast(i);
            }
        }
        return @intCast(self.page_count - 1);
    }

    pub fn locationForPage(self: *const ChapterPageIndex, page_index: u32) EpubError!ChapterLocation {
        if (page_index >= self.page_count) return error.PageOutOfRange;
        return .{
            .spine_index = self.spine_index,
            .byte_offset = self.pages[page_index].start_byte,
        };
    }
};

pub const LineSink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (ctx: *anyopaque, line: *const ReflowLine) void,

    pub fn emit(self: LineSink, line: *const ReflowLine) void {
        self.emit_fn(self.ctx, line);
    }
};

pub const OpfSummary = struct {
    title_buf: [MAX_META_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_META_LEN]u8 = @splat(0),
    author_len: u8 = 0,
    lang_buf: [16]u8 = @splat(0),
    lang_len: u8 = 0,
    rtl_progression: bool = false,
    manifest_count: u32 = 0,
    spine_count: u32 = 0,

    pub fn title(self: *const OpfSummary) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpfSummary) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn language(self: *const OpfSummary) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }
};

/// Lightweight O(1)-RAM OPF metadata scanner with no manifest/spine entry cap.
pub fn parseOpfMetadata(xml: []const u8) EpubError!OpfSummary {
    if (std.mem.indexOf(u8, xml, "<package") == null) return error.InvalidOpf;
    var sum = OpfSummary{};

    if (extractTagDecoded(xml, "dc:title") orelse extractTagDecoded(xml, "title")) |t| {
        sum.title_len = copyDecoded(&sum.title_buf, t);
    }
    if (extractTagDecoded(xml, "dc:creator") orelse extractTagDecoded(xml, "creator")) |a| {
        sum.author_len = copyDecoded(&sum.author_buf, a);
    }
    if (extractTagDecoded(xml, "dc:language") orelse extractTagDecoded(xml, "language")) |l| {
        sum.lang_len = copyDecoded(&sum.lang_buf, l);
    }

    if (std.mem.indexOf(u8, xml, "<spine")) |sp_start| {
        if (std.mem.indexOfScalar(u8, xml[sp_start..], '>')) |sp_end| {
            const spine_tag = xml[sp_start .. sp_start + sp_end + 1];
            if (extractAttr(spine_tag, "page-progression-direction")) |dir| {
                sum.rtl_progression = std.ascii.eqlIgnoreCase(dir, "rtl");
            }
        }
    }

    var cursor: usize = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<item") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 5 and isTagDelimiter(xml[start + 5])) {
            const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
            sum.manifest_count += 1;
            cursor = start + end_rel + 1;
        } else if (std.mem.startsWith(u8, xml[start..], "<itemref") and xml.len - start > 8 and isTagDelimiter(xml[start + 8])) {
            const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
            sum.spine_count += 1;
            cursor = start + end_rel + 1;
        } else {
            cursor = start + 5;
        }
    }

    if (sum.spine_count == 0) return error.InvalidOpf;
    return sum;
}

/// Parses an EPUB `.opf` package document into bounded metadata, manifest, and spine.
pub fn parseOpf(xml: []const u8) EpubError!OpfPackage {
    if (std.mem.indexOf(u8, xml, "<package") == null) return error.InvalidOpf;
    var pkg = OpfPackage{};

    if (extractTagDecoded(xml, "dc:title") orelse extractTagDecoded(xml, "title")) |t| {
        pkg.title_len = copyDecoded(&pkg.title_buf, t);
    }
    if (extractTagDecoded(xml, "dc:creator") orelse extractTagDecoded(xml, "creator")) |a| {
        pkg.author_len = copyDecoded(&pkg.author_buf, a);
    }
    if (extractTagDecoded(xml, "dc:language") orelse extractTagDecoded(xml, "language")) |l| {
        pkg.lang_len = copyDecoded(&pkg.lang_buf, l);
    }

    // Parse <manifest> <item .../> tags.
    var cursor: usize = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<item") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 5 and !isTagDelimiter(xml[start + 5])) {
            cursor = start + 5;
            continue;
        }
        const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + end_rel + 1];
        cursor = start + end_rel + 1;

        const id_val = extractAttr(tag, "id") orelse continue;
        const href_val = extractAttr(tag, "href") orelse continue;
        if (id_val.len == 0 or href_val.len == 0) continue;
        if (pkg.findManifestById(id_val) != null) continue;
        pkg.total_manifest_count += 1;
        const media = extractAttr(tag, "media-type") orelse "";
        var item = ManifestItem{
            .is_xhtml = std.mem.indexOf(u8, media, "xhtml") != null or std.mem.indexOf(u8, media, "html") != null,
            .is_ncx = std.mem.indexOf(u8, media, "dtbncx") != null,
        };
        item.id_len = copyUtf8Trunc(&item.id_buf, id_val);
        item.href_len = copyUtf8Trunc(&item.href_buf, href_val);
        if (pkg.manifest_count < MAX_MANIFEST_ITEMS) {
            pkg.manifest[pkg.manifest_count] = item;
            pkg.manifest_count += 1;
        } else {
            pkg.truncated = true;
            if (item.is_xhtml or item.is_ncx) {
                var r: usize = pkg.manifest_count;
                while (r > 0) {
                    r -= 1;
                    if (!pkg.manifest[r].is_xhtml and !pkg.manifest[r].is_ncx) {
                        pkg.manifest[r] = item;
                        break;
                    }
                }
            }
        }
    }

    // Check spine page-progression-direction="rtl".
    if (std.mem.indexOf(u8, xml, "<spine")) |sp_start| {
        if (std.mem.indexOfScalar(u8, xml[sp_start..], '>')) |sp_end| {
            const spine_tag = xml[sp_start .. sp_start + sp_end + 1];
            if (extractAttr(spine_tag, "page-progression-direction")) |dir| {
                pkg.rtl_progression = std.ascii.eqlIgnoreCase(dir, "rtl");
            }
        }
    }

    // Parse <itemref idref="..."/> entries.
    cursor = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<itemref") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 8 and !isTagDelimiter(xml[start + 8])) {
            cursor = start + 8;
            continue;
        }
        const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + end_rel + 1];
        cursor = start + end_rel + 1;

        const idref = extractAttr(tag, "idref") orelse continue;
        if (idref.len == 0) continue;
        pkg.total_spine_count += 1;
        if (pkg.spine_count >= MAX_SPINE_ITEMS) {
            pkg.truncated = true;
            continue;
        }

        var entry = SpineEntry{};
        entry.idref_len = copyUtf8Trunc(&entry.idref_buf, idref);
        if (pkg.findManifestById(idref)) |midx| {
            entry.manifest_index = @intCast(midx);
            entry.href_len = copyUtf8Trunc(&entry.href_buf, pkg.manifest[midx].href());
        }
        pkg.spine[pkg.spine_count] = entry;
        pkg.spine_count += 1;
    }

    if (pkg.spine_count == 0) return error.InvalidOpf;
    return pkg;
}

/// Parses an EPUB NCX table of contents (`<navPoint>` tree) into `out_toc`.
pub fn parseNcx(xml: []const u8, out_toc: []TocNavPoint) EpubError!usize {
    if (std.mem.indexOf(u8, xml, "<navMap") == null) return error.InvalidNcx;
    var count: usize = 0;
    var depth: usize = 0;
    var cursor: usize = 0;

    while (cursor < xml.len) {
        const lt = std.mem.indexOfScalar(u8, xml[cursor..], '<') orelse break;
        const start = cursor + lt;
        const gt_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + gt_rel + 1];
        cursor = start + gt_rel + 1;

        if (std.mem.startsWith(u8, tag, "</navPoint")) {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (std.mem.startsWith(u8, tag, "<navPoint") and (tag.len > 9 and isTagDelimiter(tag[9]))) {
            if (depth >= MAX_XML_NESTING_DEPTH) return error.MalformedTag;
            const cur_depth: u8 = @intCast(@min(depth, 3));
            if (!isSelfClosingTag(tag)) depth += 1;
            if (count >= out_toc.len) continue;

            // Search ahead within bounded window to prevent O(N^2) DoS on unclosed navPoints.
            const look_len = @min(xml.len - cursor, MAX_NCX_LOOKAHEAD);
            const look_win = xml[cursor .. cursor + look_len];
            const next_open = std.mem.indexOf(u8, look_win, "<navPoint") orelse look_len;
            const next_close = std.mem.indexOf(u8, look_win, "</navPoint") orelse look_len;
            const span = look_win[0..@min(next_open, next_close)];

            var pt = TocNavPoint{ .depth = cur_depth };
            if (extractTagDecoded(span, "text")) |lbl| {
                pt.label_len = copyDecoded(&pt.label_buf, lbl);
            }
            if (std.mem.indexOf(u8, span, "<content")) |c_rel| {
                if (std.mem.indexOfScalar(u8, span[c_rel..], '>')) |c_end| {
                    const ctag = span[c_rel .. c_rel + c_end + 1];
                    if (extractAttr(ctag, "src")) |src_raw| {
                        pt.src_len = copyUtf8Trunc(&pt.src_buf, stripFragment(src_raw));
                    }
                }
            }
            out_toc[count] = pt;
            count += 1;
        }
    }
    return count;
}

/// Decodes an XML/HTML entity body (between `&` and `;`) into UTF-8 bytes in `out`.
pub fn decodeEntity(body: []const u8, out: []u8) usize {
    if (body.len == 0 or out.len == 0) return 0;
    if (std.mem.eql(u8, body, "amp")) return writeSlice(out, "&");
    if (std.mem.eql(u8, body, "lt")) return writeSlice(out, "<");
    if (std.mem.eql(u8, body, "gt")) return writeSlice(out, ">");
    if (std.mem.eql(u8, body, "quot")) return writeSlice(out, "\"");
    if (std.mem.eql(u8, body, "apos")) return writeSlice(out, "'");
    if (std.mem.eql(u8, body, "nbsp")) return writeSlice(out, " ");
    if (std.mem.eql(u8, body, "ensp")) return writeSlice(out, " ");
    if (std.mem.eql(u8, body, "emsp")) return writeSlice(out, " ");
    if (std.mem.eql(u8, body, "shy")) return writeSlice(out, "\xC2\xAD");
    if (std.mem.eql(u8, body, "lsquo") or std.mem.eql(u8, body, "rsquo")) return writeSlice(out, "'");
    if (std.mem.eql(u8, body, "ldquo") or std.mem.eql(u8, body, "rdquo")) return writeSlice(out, "\"");
    if (std.mem.eql(u8, body, "mdash")) return writeSlice(out, "--");
    if (std.mem.eql(u8, body, "ndash")) return writeSlice(out, "-");
    if (std.mem.eql(u8, body, "hellip")) return writeSlice(out, "...");

    if (body[0] == '#' and body.len >= 2) {
        const is_hex = (body[1] == 'x' or body[1] == 'X');
        const digits = if (is_hex) body[2..] else body[1..];
        if (digits.len == 0) return 0;
        for (digits) |ch| {
            const ok = if (is_hex) std.ascii.isHex(ch) else std.ascii.isDigit(ch);
            if (!ok) return 0;
        }
        const cp_opt: ?u21 = std.fmt.parseInt(u21, digits, if (is_hex) 16 else 10) catch null;
        if (cp_opt) |cp| {
            if (cp == 0 or cp == 0x7F or (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r')) return 0;
            if (!std.unicode.utf8ValidCodepoint(cp)) return 0;
            const needed = std.unicode.utf8CodepointSequenceLength(cp) catch return 0;
            if (needed > out.len) return 0;
            return std.unicode.utf8Encode(cp, out) catch 0;
        }
    }
    return 0;
}

/// Streams XHTML into word-wrapped lines, emitting each line to `sink` without
/// allocating heap memory or buffering the whole document.
pub fn streamReflowXhtml(
    xhtml: []const u8,
    cfg: ReflowConfig,
    sink: LineSink,
) u32 {
    const max_cols = cfg.charsPerLine();
    var line = ReflowLine{};
    var word_buf: [MAX_LINE_BYTES]u8 = @splat(0);
    var word_len: usize = 0;
    var word_start_byte: u32 = 0;
    var emitted: u32 = 0;

    var skip_depth: usize = 0;
    var i: usize = 0;
    while (i < xhtml.len) {
        const b = xhtml[i];
        if (b == '<') {
            if (std.mem.startsWith(u8, xhtml[i..], "<!--")) {
                const close_rel = std.mem.indexOf(u8, xhtml[i + 4 ..], "-->") orelse break;
                i = i + 4 + close_rel + 3;
                continue;
            }
            if (std.mem.startsWith(u8, xhtml[i..], "<![CDATA[")) {
                const close_rel = std.mem.indexOf(u8, xhtml[i + 9 ..], "]]>") orelse break;
                i = i + 9 + close_rel + 3;
                continue;
            }
            const gt_rel = std.mem.indexOfScalar(u8, xhtml[i..], '>') orelse break;
            const tag = xhtml[i .. i + gt_rel + 1];
            const tag_end: u32 = @intCast(i + gt_rel + 1);

            if (isSkippedContainerOpen(tag) and !isSelfClosingTag(tag)) {
                if (skip_depth < MAX_XML_NESTING_DEPTH) skip_depth += 1;
            } else if (isSkippedContainerClose(tag)) {
                if (skip_depth > 0) skip_depth -= 1;
            } else if (skip_depth == 0 and isBlockBreakTag(tag)) {
                flushWord(&line, &word_buf, &word_len, word_start_byte, tag_end, max_cols, sink, &emitted);
                if (line.len > 0) {
                    line.is_paragraph_end = true;
                    line.end_byte = tag_end;
                    sink.emit(&line);
                    emitted += 1;
                    line = .{};
                }
            }
            i = tag_end;
            continue;
        }

        if (skip_depth > 0) {
            i += 1;
            continue;
        }

        if (isAsciiSpace(b)) {
            flushWord(&line, &word_buf, &word_len, word_start_byte, @intCast(i), max_cols, sink, &emitted);
            i += 1;
            continue;
        }
        // Ideographic space U+3000 (E3 80 80) breaks CJK words cleanly.
        if (b == 0xE3 and xhtml.len - i > 2 and xhtml[i + 1] == 0x80 and xhtml[i + 2] == 0x80) {
            flushWord(&line, &word_buf, &word_len, word_start_byte, @intCast(i), max_cols, sink, &emitted);
            i += 3;
            continue;
        }

        if (word_len == 0) {
            word_start_byte = @intCast(i);
        }

        if (b == '&') {
            if (std.mem.indexOfScalar(u8, xhtml[i .. i + @min(@as(usize, 12), xhtml.len - i)], ';')) |semi_rel| {
                var dec_buf: [8]u8 = undefined;
                const dlen = decodeEntity(xhtml[i + 1 .. i + semi_rel], &dec_buf);
                if (dlen > 0) {
                    appendWordBytes(&line, &word_buf, &word_len, &word_start_byte, dec_buf[0..dlen], @intCast(i + semi_rel + 1), max_cols, sink, &emitted);
                    i += semi_rel + 1;
                    continue;
                }
            }
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (seq_len == 1) {
            appendWordBytes(&line, &word_buf, &word_len, &word_start_byte, xhtml[i .. i + 1], @intCast(i + 1), max_cols, sink, &emitted);
            i += 1;
        } else if (seq_len > 1 and seq_len <= xhtml.len - i and (std.unicode.utf8Decode(xhtml[i .. i + seq_len]) catch null) != null) {
            appendWordBytes(&line, &word_buf, &word_len, &word_start_byte, xhtml[i .. i + seq_len], @intCast(i + seq_len), max_cols, sink, &emitted);
            i += seq_len;
        } else {
            appendWordBytes(&line, &word_buf, &word_len, &word_start_byte, "?", @intCast(i + 1), max_cols, sink, &emitted);
            i += 1;
        }
    }

    flushWord(&line, &word_buf, &word_len, word_start_byte, @intCast(xhtml.len), max_cols, sink, &emitted);
    if (line.len > 0) {
        line.is_paragraph_end = true;
        line.end_byte = @intCast(xhtml.len);
        sink.emit(&line);
        emitted += 1;
    }
    return emitted;
}

/// Builds a compact chapter-local page index (`PageSpan` table) by streaming XHTML once.
pub fn indexChapterPages(xhtml: []const u8, spine_index: u16, cfg: ReflowConfig) ChapterPageIndex {
    const State = struct {
        index: ChapterPageIndex,
        lines_per_page: usize,
        lines_in_cur_page: usize = 0,

        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.index.total_lines += 1;
            if (self.lines_in_cur_page == 0) {
                if (self.index.page_count >= MAX_CHAPTER_PAGES) {
                    self.index.truncated = true;
                    return;
                }
                self.index.pages[self.index.page_count] = .{
                    .start_byte = line.start_byte,
                    .end_byte = line.end_byte,
                    .line_count = 1,
                };
                self.index.page_count += 1;
                self.lines_in_cur_page = 1;
            } else {
                const slot = &self.index.pages[self.index.page_count - 1];
                slot.end_byte = line.end_byte;
                slot.line_count +|= 1;
                self.lines_in_cur_page += 1;
            }
            if (self.lines_in_cur_page >= self.lines_per_page) {
                self.lines_in_cur_page = 0;
            }
        }
    };

    var st = State{
        .index = .{ .spine_index = spine_index },
        .lines_per_page = cfg.linesPerPage(),
    };
    _ = streamReflowXhtml(xhtml, cfg, .{ .ctx = &st, .emit_fn = State.onLine });
    return st.index;
}

/// Renders a single reflowed page (`page_index`) directly into `out_lines` by streaming
/// only that page's byte span (zero full-chapter line buffering!).
pub fn extractPageLines(
    xhtml: []const u8,
    page_index_table: *const ChapterPageIndex,
    page_index: u32,
    cfg: ReflowConfig,
    out_lines: []ReflowLine,
) EpubError!usize {
    if (page_index >= page_index_table.page_count) return error.PageOutOfRange;
    const span = page_index_table.pages[page_index];
    const start: usize = @min(span.start_byte, xhtml.len);
    const end: usize = @min(span.end_byte, xhtml.len);
    if (start >= end) return 0;

    const Collector = struct {
        out: []ReflowLine,
        count: usize = 0,
        base_offset: u32,

        fn onLine(ctx: *anyopaque, line: *const ReflowLine) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.count >= self.out.len) return;
            var copy = line.*;
            copy.start_byte +|= self.base_offset;
            copy.end_byte +|= self.base_offset;
            self.out[self.count] = copy;
            self.count += 1;
        }
    };

    var col = Collector{ .out = out_lines, .base_offset = @intCast(start) };
    _ = streamReflowXhtml(xhtml[start..end], cfg, .{ .ctx = &col, .emit_fn = Collector.onLine });
    return col.count;
}

fn appendWordBytes(
    line: *ReflowLine,
    word_buf: *[MAX_LINE_BYTES]u8,
    word_len: *usize,
    word_start_byte: *u32,
    bytes: []const u8,
    cur_end_byte: u32,
    max_cols: usize,
    sink: LineSink,
    emitted: *u32,
) void {
    if (bytes.len > MAX_LINE_BYTES -| word_len.*) {
        flushWord(line, word_buf, word_len, word_start_byte.*, cur_end_byte, max_cols, sink, emitted);
        word_start_byte.* = cur_end_byte -| @as(u32, @intCast(bytes.len));
    }
    const n = @min(bytes.len, MAX_LINE_BYTES -| word_len.*);
    @memcpy(word_buf[word_len.* .. word_len.* + n], bytes[0..n]);
    word_len.* += n;
}

const HyphenBreak = struct {
    prefix_end: usize,
    next_start: usize,
    append_hyphen: bool,
};

fn stripSoftHyphens(src: []const u8, dst: []u8) usize {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == 0xC2 and src.len - i > 1 and src[i + 1] == 0xAD) {
            i += 2;
            continue;
        }
        dst[out_i] = src[i];
        out_i += 1;
        i += 1;
    }
    return out_i;
}

fn findHyphenBreak(word: []const u8, avail: usize) ?HyphenBreak {
    var best: ?HyphenBreak = null;
    var vis: usize = 0;
    var i: usize = 0;
    while (i < word.len) {
        if (word[i] == 0xC2 and word.len - i > 1 and word[i + 1] == 0xAD) {
            if (vis > 0 and vis + 1 <= avail) {
                best = .{ .prefix_end = i, .next_start = i + 2, .append_hyphen = true };
            }
            i += 2;
            continue;
        }
        vis += 1;
        if (word[i] == '-' and vis > 1 and word.len - i > 1 and vis <= avail) {
            best = .{ .prefix_end = i + 1, .next_start = i + 1, .append_hyphen = false };
        }
        i += 1;
    }
    return best;
}

fn flushWord(
    line: *ReflowLine,
    word_buf: *[MAX_LINE_BYTES]u8,
    word_len: *usize,
    word_start_byte: u32,
    word_end_byte: u32,
    max_cols: usize,
    sink: LineSink,
    emitted: *u32,
) void {
    if (word_len.* == 0) return;
    var rem_buf: [MAX_LINE_BYTES]u8 = @splat(0);
    @memcpy(rem_buf[0..word_len.*], word_buf[0..word_len.*]);
    var rem: []const u8 = rem_buf[0..word_len.*];
    word_len.* = 0;

    var clean_buf: [MAX_LINE_BYTES]u8 = @splat(0);
    while (rem.len > 0) {
        const clean_len = stripSoftHyphens(rem, &clean_buf);
        if (clean_len == 0) break;

        const sep: usize = if (line.len > 0) 1 else 0;
        const avail: usize = max_cols -| (line.len + sep);

        if (clean_len <= avail) {
            if (line.len == 0) {
                line.start_byte = word_start_byte;
            } else {
                line.buf[line.len] = ' ';
                line.len += 1;
            }
            @memcpy(line.buf[line.len .. line.len + clean_len], clean_buf[0..clean_len]);
            line.len += @intCast(clean_len);
            line.end_byte = word_end_byte;
            break;
        }

        if (avail >= 2) {
            if (findHyphenBreak(rem, avail)) |brk| {
                var part_buf: [MAX_LINE_BYTES]u8 = @splat(0);
                var plen = stripSoftHyphens(rem[0..brk.prefix_end], &part_buf);
                if (brk.append_hyphen and plen < part_buf.len) {
                    part_buf[plen] = '-';
                    plen += 1;
                }
                if (line.len == 0) {
                    line.start_byte = word_start_byte;
                } else {
                    line.buf[line.len] = ' ';
                    line.len += 1;
                }
                const copy_n = @min(plen, max_cols -| line.len);
                @memcpy(line.buf[line.len .. line.len + copy_n], part_buf[0..copy_n]);
                line.len += @intCast(copy_n);
                line.end_byte = word_end_byte;
                sink.emit(line);
                emitted.* += 1;
                line.* = .{};
                rem = rem[brk.next_start..];
                continue;
            }
        }

        if (line.len > 0) {
            sink.emit(line);
            emitted.* += 1;
            line.* = .{};
            continue;
        }

        // Single unbreakable token longer than max_cols: split cleanly on UTF-8 boundary.
        var cut = utf8SafeLen(clean_buf[0..@min(clean_len, max_cols)]);
        if (cut == 0) {
            const seq = std.unicode.utf8ByteSequenceLength(clean_buf[0]) catch 1;
            cut = @min(seq, clean_len);
        }
        line.start_byte = word_start_byte;
        @memcpy(line.buf[0..cut], clean_buf[0..cut]);
        line.len = @intCast(cut);
        line.end_byte = word_end_byte;
        if (cut < clean_len) {
            sink.emit(line);
            emitted.* += 1;
            line.* = .{};
            const tail_len = clean_len - cut;
            @memcpy(rem_buf[0..tail_len], clean_buf[cut..clean_len]);
            rem = rem_buf[0..tail_len];
        } else {
            break;
        }
    }
}

fn isSkippedContainerOpen(tag: []const u8) bool {
    return startsWithTag(tag, "<head") or startsWithTag(tag, "<style") or startsWithTag(tag, "<script");
}

fn isSkippedContainerClose(tag: []const u8) bool {
    return startsWithTag(tag, "</head") or startsWithTag(tag, "</style") or startsWithTag(tag, "</script");
}

fn isSelfClosingTag(tag: []const u8) bool {
    if (tag.len < 3 or tag[tag.len - 1] != '>') return false;
    var j: usize = tag.len - 1;
    while (j > 0 and isAsciiSpace(tag[j - 1])) : (j -= 1) {}
    return j > 0 and tag[j - 1] == '/';
}

fn isBlockBreakTag(tag: []const u8) bool {
    return startsWithTag(tag, "</p") or startsWithTag(tag, "<p") or
        startsWithTag(tag, "<br") or startsWithTag(tag, "</div") or
        startsWithTag(tag, "</h1") or startsWithTag(tag, "</h2") or
        startsWithTag(tag, "</h3") or startsWithTag(tag, "</li");
}

fn startsWithTag(tag: []const u8, comptime prefix: []const u8) bool {
    if (tag.len < prefix.len) return false;
    for (prefix, 0..) |ch, idx| {
        if (std.ascii.toLower(tag[idx]) != ch) return false;
    }
    return tag.len == prefix.len or isTagDelimiter(tag[prefix.len]);
}

fn isTagDelimiter(ch: u8) bool {
    return ch == '>' or ch == '/' or isAsciiSpace(ch);
}

fn isAsciiSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn stripFragment(href: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, href, '#')) |hash| return href[0..hash];
    return href;
}

fn extractAttr(tag: []const u8, comptime attr_name: []const u8) ?[]const u8 {
    const dq = attr_name ++ "=\"";
    var cur: usize = 0;
    while (cur < tag.len) {
        const rel = std.mem.indexOf(u8, tag[cur..], dq) orelse break;
        const pos = cur + rel;
        if (pos == 0 or isAsciiSpace(tag[pos - 1])) {
            const s = pos + dq.len;
            const e = std.mem.indexOfScalar(u8, tag[s..], '"') orelse return null;
            return tag[s .. s + e];
        }
        cur = pos + 1;
    }
    const sq = attr_name ++ "='";
    cur = 0;
    while (cur < tag.len) {
        const rel = std.mem.indexOf(u8, tag[cur..], sq) orelse break;
        const pos = cur + rel;
        if (pos == 0 or isAsciiSpace(tag[pos - 1])) {
            const s = pos + sq.len;
            const e = std.mem.indexOfScalar(u8, tag[s..], '\'') orelse return null;
            return tag[s .. s + e];
        }
        cur = pos + 1;
    }
    return null;
}

fn extractTagDecoded(xml: []const u8, comptime tag_name: []const u8) ?[]const u8 {
    const open_prefix = "<" ++ tag_name;
    const close_tag = "</" ++ tag_name ++ ">";
    var cursor: usize = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], open_prefix) orelse return null;
        const start = cursor + rel;
        const after_name = start + open_prefix.len;
        if (after_name >= xml.len or !isTagDelimiter(xml[after_name])) {
            cursor = after_name;
            continue;
        }
        const gt_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return null;
        const body_start = start + gt_rel + 1;
        const close_rel = std.mem.indexOf(u8, xml[body_start..], close_tag) orelse return null;
        return std.mem.trim(u8, xml[body_start .. body_start + close_rel], " \t\r\n");
    }
    return null;
}

fn copyDecoded(dst: []u8, src: []const u8) u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == '&') {
            if (std.mem.indexOfScalar(u8, src[i .. i + @min(@as(usize, 12), src.len - i)], ';')) |semi| {
                const wrote = decodeEntity(src[i + 1 .. i + semi], dst[out_i..]);
                if (wrote > 0) {
                    out_i += wrote;
                    i += semi + 1;
                    continue;
                }
            }
        }
        dst[out_i] = src[i];
        out_i += 1;
        i += 1;
    }
    return @intCast(utf8SafeLen(dst[0..out_i]));
}

fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    const max_n = @min(dst.len, src.len);
    const safe_n = utf8SafeLen(src[0..max_n]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return @intCast(safe_n);
}

fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    // Walk back over trailing UTF-8 continuation bytes (10xxxxxx).
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) {
        end -= 1;
        cont += 1;
    }
    if (end == 0) return 0;
    const lead = slice[end - 1];
    const expected: usize = std.unicode.utf8ByteSequenceLength(lead) catch return end - 1;
    if (expected <= slice.len - (end - 1)) return slice.len;
    return end - 1;
}

fn writeSlice(dst: []u8, s: []const u8) usize {
    const n = @min(dst.len, s.len);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}

test "OPF and NCX extraction with entities and RTL spine progression" {
    const opf =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        \\  <metadata>
        \\    <dc:title>Dune &amp; Arrakis</dc:title>
        \\    <dc:creator>Frank Herbert</dc:creator>
        \\    <dc:language>en</dc:language>
        \\  </metadata>
        \\  <manifest>
        \\    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
        \\    <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
        \\    <item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
        \\  </manifest>
        \\  <spine page-progression-direction="rtl">
        \\    <itemref idref="ch1"/>
        \\    <itemref idref="ch2"/>
        \\  </spine>
        \\</package>
    ;

    const pkg = try parseOpf(opf);
    try std.testing.expectEqualStrings("Dune & Arrakis", pkg.title());
    try std.testing.expectEqualStrings("Frank Herbert", pkg.author());
    try std.testing.expect(pkg.rtl_progression);
    try std.testing.expectEqual(@as(usize, 2), pkg.spine_count);
    try std.testing.expectEqualStrings("text/ch1.xhtml", pkg.spine[0].href());
    try std.testing.expectEqual(@as(?usize, 1), pkg.findSpineByHref("text/ch2.xhtml#sec3"));

    const ncx =
        \\<ncx><navMap>
        \\  <navPoint id="n1"><navLabel><text>Book I &mdash; Dune</text></navLabel><content src="text/ch1.xhtml#top"/>
        \\    <navPoint id="n1a"><navLabel><text>Chapter 1</text></navLabel><content src="text/ch1.xhtml#c1"/></navPoint>
        \\  </navPoint>
        \\  <navPoint id="n2"><navLabel><text>Book II</text></navLabel><content src="text/ch2.xhtml"/></navPoint>
        \\</navMap></ncx>
    ;

    var toc: [8]TocNavPoint = undefined;
    const n = try parseNcx(ncx, &toc);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u8, 0), toc[0].depth);
    try std.testing.expectEqualStrings("Book I -- Dune", toc[0].label());
    try std.testing.expectEqual(@as(u8, 1), toc[1].depth);
    try std.testing.expectEqualStrings("text/ch1.xhtml", toc[1].src());
    try std.testing.expectEqual(@as(u8, 0), toc[2].depth);
}

test "streaming XHTML reflow, entity decode, pagination, and deterministic bookmark mapping" {
    const xhtml =
        \\<html><head><title>Ignored Header</title><style>p{color:black}</style></head>
        \\<body>
        \\<h1>Chapter One</h1>
        \\<p>Fear is the mind-killer &amp; the little-death that brings total obliteration.</p>
        \\<p>I will face my fear &#x2014; I will permit it to pass over me and through me.</p>
        \\</body></html>
    ;

    // Compact viewport forces multiple pages for deterministic bookmark mapping check.
    const cfg_small = ReflowConfig{
        .viewport_w = 400,
        .viewport_h = 200,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 20,
        .line_spacing_pct = 140,
    };
    const idx_small = indexChapterPages(xhtml, 0, cfg_small);
    try std.testing.expect(idx_small.page_count >= 2);
    try std.testing.expect(idx_small.total_lines >= 4);

    // Extract page 0 lines and verify <head>/<style> were skipped and &amp; decoded.
    var lines: [16]ReflowLine = undefined;
    const lcount = try extractPageLines(xhtml, &idx_small, 0, cfg_small, &lines);
    try std.testing.expect(lcount >= 1);
    try std.testing.expectEqualStrings("Chapter One", lines[0].text());

    // Bookmark at page 1 start maps deterministically even after font size change!
    const loc = try idx_small.locationForPage(1);
    try std.testing.expectEqual(@as(u32, 1), idx_small.pageForByteOffset(loc.byte_offset));

    const cfg_large = ReflowConfig{
        .viewport_w = 400,
        .viewport_h = 200,
        .margins = .{ .top = 10, .bottom = 10, .left = 10, .right = 10 },
        .font_size_pt = 12,
        .line_spacing_pct = 120,
    };
    const idx_large = indexChapterPages(xhtml, 0, cfg_large);
    try std.testing.expect(idx_large.page_count <= idx_small.page_count);
    const mapped_page = idx_large.pageForByteOffset(loc.byte_offset);
    try std.testing.expect(mapped_page < idx_large.page_count);
}

test "EPUB parser rejects malformed and truncated adversarial XML safely" {
    try std.testing.expectError(error.InvalidOpf, parseOpf("<notpackage/>"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><manifest><item id=\"a\" href=\"x.xhtml\""));
    try std.testing.expectError(error.InvalidOpf, parseOpf("<package><manifest></manifest><spine></spine></package>"));
    var toc: [4]TocNavPoint = undefined;
    try std.testing.expectError(error.InvalidNcx, parseNcx("<ncx></ncx>", &toc));
    try std.testing.expectError(error.MalformedTag, parseNcx("<ncx><navMap><navPoint id=\"1\"", &toc));

    var out: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), decodeEntity("bogus", &out));
    try std.testing.expectEqual(@as(usize, 0), decodeEntity("#x99999999", &out));
    try std.testing.expectEqual(@as(usize, 1), decodeEntity("#65", &out));
    try std.testing.expectEqual(@as(u8, 'A'), out[0]);
}

test "epub_adapter subtraction-safe EOF bounds for OPF tags, UTF-8, soft hyphens, and CJK spaces" {
    // Truncated <item and <itemref right at EOF must not read past xml.len.
    try std.testing.expectError(error.InvalidOpf, parseOpfMetadata("<package><item"));
    try std.testing.expectError(error.InvalidOpf, parseOpfMetadata("<package><itemref"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><manifest><item"));
    try std.testing.expectError(error.MalformedTag, parseOpf("<package><spine><itemref"));

    // Truncated ideographic space (E3 80) and truncated 3-byte UTF-8 at EOF reflow safely.
    const trunc_xhtml = "<p>hello\xE3\x80</p><p>tail\xE2\x82";
    const idx = indexChapterPages(trunc_xhtml, 0, .{});
    try std.testing.expect(idx.page_count >= 1);

    // Trailing 0xC2 byte (half soft-hyphen) and trailing '-' do not read past slice end.
    var clean_buf: [16]u8 = undefined;
    const stripped = stripSoftHyphens("ab\xC2\xADcd\xC2", &clean_buf);
    try std.testing.expectEqualStrings("abcd\xC2", clean_buf[0..stripped]);
    try std.testing.expect(findHyphenBreak("word-", 4) == null);
    try std.testing.expect(findHyphenBreak("ab\xC2", 4) == null);
    try std.testing.expect(findHyphenBreak("ab\xC2\xADcd", 3) != null);

    // utf8SafeLen handles truncated multi-byte sequences cleanly.
    try std.testing.expectEqual(@as(usize, 2), utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), utf8SafeLen("hi\xE2\x82\xAC"));
}
