//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bookmarks, highlights, notes, CRC-32 binary serialization, and Markdown/JSON
//! export/import round-trip aligned with `packages/fw_library`. Freestanding Zig.

const std = @import("std");

pub const MAX_BOOKMARKS: usize = 64;
pub const MAX_HIGHLIGHTS: usize = 128;
pub const MAX_LABEL_LEN: usize = 64;
pub const MAX_QUOTE_LEN: usize = 256;
pub const MAX_NOTE_LEN: usize = 256;

pub const WIRE_MAGIC = [4]u8{ 'E', 'R', 'A', 'N' };
pub const WIRE_VERSION: u16 = 1;

pub const AnnotationError = error{
    StoreFull,
    NotFound,
    BufferTooSmall,
    InvalidMagic,
    UnsupportedVersion,
    ChecksumMismatch,
    CorruptPayload,
    InvalidJson,
};

pub const HighlightColor = enum(u8) {
    yellow = 0,
    green = 1,
    blue = 2,
    pink = 3,
    orange = 4,
    underline = 5,

    pub fn name(self: HighlightColor) []const u8 {
        return switch (self) {
            .yellow => "yellow",
            .green => "green",
            .blue => "blue",
            .pink => "pink",
            .orange => "orange",
            .underline => "underline",
        };
    }

    pub fn fromByte(b: u8) AnnotationError!HighlightColor {
        return switch (b) {
            0 => .yellow,
            1 => .green,
            2 => .blue,
            3 => .pink,
            4 => .orange,
            5 => .underline,
            else => error.CorruptPayload,
        };
    }

    pub fn fromName(s: []const u8) ?HighlightColor {
        if (std.ascii.eqlIgnoreCase(s, "yellow")) return .yellow;
        if (std.ascii.eqlIgnoreCase(s, "green")) return .green;
        if (std.ascii.eqlIgnoreCase(s, "blue")) return .blue;
        if (std.ascii.eqlIgnoreCase(s, "pink")) return .pink;
        if (std.ascii.eqlIgnoreCase(s, "orange")) return .orange;
        if (std.ascii.eqlIgnoreCase(s, "underline")) return .underline;
        return null;
    }
};

pub const Locator = struct {
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    start_offset: u32 = 0,
    end_offset: u32 = 0,
};

pub const Bookmark = struct {
    id: u32 = 0,
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    created_ts: u64 = 0,
    label_buf: [MAX_LABEL_LEN]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn label(self: *const Bookmark) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

pub const Highlight = struct {
    id: u32 = 0,
    locator: Locator = .{},
    color: HighlightColor = .yellow,
    created_ts: u64 = 0,
    updated_ts: u64 = 0,
    quote_buf: [MAX_QUOTE_LEN]u8 = @splat(0),
    quote_len: u16 = 0,
    note_buf: [MAX_NOTE_LEN]u8 = @splat(0),
    note_len: u16 = 0,

    pub fn quote(self: *const Highlight) []const u8 {
        return self.quote_buf[0..self.quote_len];
    }

    pub fn note(self: *const Highlight) []const u8 {
        return self.note_buf[0..self.note_len];
    }
};

pub const AnnotationManager = struct {
    bookmarks: [MAX_BOOKMARKS]Bookmark = @splat(.{}),
    bookmark_count: usize = 0,
    highlights: [MAX_HIGHLIGHTS]Highlight = @splat(.{}),
    highlight_count: usize = 0,
    next_id: u32 = 1,
    dirty: bool = false,

    pub fn init() AnnotationManager {
        return .{};
    }

    pub fn addBookmark(
        self: *AnnotationManager,
        book_id: u32,
        chapter_index: u16,
        page_index: u32,
        label_text: []const u8,
        ts: u64,
    ) AnnotationError!u32 {
        if (self.bookmark_count >= MAX_BOOKMARKS) return error.StoreFull;
        const id = self.allocNextId();

        var bm = Bookmark{
            .id = id,
            .book_id = book_id,
            .chapter_index = chapter_index,
            .page_index = page_index,
            .created_ts = ts,
        };
        bm.label_len = copyTruncU8(&bm.label_buf, label_text);
        self.bookmarks[self.bookmark_count] = bm;
        self.bookmark_count += 1;
        self.dirty = true;
        return id;
    }

    /// Toggles a bookmark on `(book_id, page_index)`. Returns `true` if added, `false` if removed.
    pub fn toggleBookmark(
        self: *AnnotationManager,
        book_id: u32,
        chapter_index: u16,
        page_index: u32,
        label_text: []const u8,
        ts: u64,
    ) AnnotationError!bool {
        for (0..self.bookmark_count) |i| {
            const bm = &self.bookmarks[i];
            if (bm.book_id == book_id and bm.page_index == page_index) {
                try self.removeBookmark(bm.id);
                return false;
            }
        }
        _ = try self.addBookmark(book_id, chapter_index, page_index, label_text, ts);
        return true;
    }

    pub fn isPageBookmarked(self: *const AnnotationManager, book_id: u32, page_index: u32) bool {
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id == book_id and bm.page_index == page_index) return true;
        }
        return false;
    }

    pub fn removeBookmark(self: *AnnotationManager, id: u32) AnnotationError!void {
        for (0..self.bookmark_count) |i| {
            if (self.bookmarks[i].id == id) {
                var j = i;
                while (j + 1 < self.bookmark_count) : (j += 1) {
                    self.bookmarks[j] = self.bookmarks[j + 1];
                }
                self.bookmark_count -= 1;
                self.bookmarks[self.bookmark_count] = .{};
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn addHighlight(
        self: *AnnotationManager,
        locator: Locator,
        color: HighlightColor,
        quote_text: []const u8,
        note_text: []const u8,
        ts: u64,
    ) AnnotationError!u32 {
        if (self.highlight_count >= MAX_HIGHLIGHTS) return error.StoreFull;
        const id = self.allocNextId();

        var hl = Highlight{
            .id = id,
            .locator = locator,
            .color = color,
            .created_ts = ts,
            .updated_ts = ts,
        };
        hl.quote_len = copyTruncU16(&hl.quote_buf, quote_text);
        hl.note_len = copyTruncU16(&hl.note_buf, note_text);
        self.highlights[self.highlight_count] = hl;
        self.highlight_count += 1;
        self.dirty = true;
        return id;
    }

    pub fn updateHighlightNote(
        self: *AnnotationManager,
        id: u32,
        new_note: []const u8,
        color: ?HighlightColor,
        ts: u64,
    ) AnnotationError!void {
        for (self.highlights[0..self.highlight_count]) |*hl| {
            if (hl.id == id) {
                @memset(&hl.note_buf, 0);
                hl.note_len = copyTruncU16(&hl.note_buf, new_note);
                if (color) |c| hl.color = c;
                hl.updated_ts = ts;
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn removeHighlight(self: *AnnotationManager, id: u32) AnnotationError!void {
        for (0..self.highlight_count) |i| {
            if (self.highlights[i].id == id) {
                var j = i;
                while (j + 1 < self.highlight_count) : (j += 1) {
                    self.highlights[j] = self.highlights[j + 1];
                }
                self.highlight_count -= 1;
                self.highlights[self.highlight_count] = .{};
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn bookmarksForBook(self: *const AnnotationManager, book_id: u32, out_indices: []usize) usize {
        var n: usize = 0;
        for (0..self.bookmark_count) |i| {
            if (self.bookmarks[i].book_id == book_id and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    pub fn highlightsForBook(self: *const AnnotationManager, book_id: u32, out_indices: []usize) usize {
        var n: usize = 0;
        for (0..self.highlight_count) |i| {
            if (self.highlights[i].locator.book_id == book_id and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    pub fn highlightsOnPage(self: *const AnnotationManager, book_id: u32, page_index: u32, out_indices: []usize) usize {
        var n: usize = 0;
        for (0..self.highlight_count) |i| {
            const loc = self.highlights[i].locator;
            if (loc.book_id == book_id and loc.page_index == page_index and n < out_indices.len) {
                out_indices[n] = i;
                n += 1;
            }
        }
        return n;
    }

    /// Serializes all bookmarks and highlights into a deterministic CRC-32-protected binary blob.
    pub fn serialize(self: *const AnnotationManager, out: []u8) AnnotationError!usize {
        if (self.bookmark_count > MAX_BOOKMARKS or self.highlight_count > MAX_HIGHLIGHTS) return error.StoreFull;
        const bm_count_u16 = std.math.cast(u16, self.bookmark_count) orelse return error.StoreFull;
        const hl_count_u16 = std.math.cast(u16, self.highlight_count) orelse return error.StoreFull;

        var pos: usize = 0;
        try ensureRoom(out, pos, 14);
        @memcpy(out[pos .. pos + 4], &WIRE_MAGIC);
        pos += 4;
        std.mem.writeInt(u16, out[pos..][0..2], WIRE_VERSION, .little);
        pos += 2;
        std.mem.writeInt(u32, out[pos..][0..4], self.next_id, .little);
        pos += 4;
        std.mem.writeInt(u16, out[pos..][0..2], bm_count_u16, .little);
        pos += 2;
        std.mem.writeInt(u16, out[pos..][0..2], hl_count_u16, .little);
        pos += 2;

        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            const rec_len = 23 + @as(usize, bm.label_len);
            try ensureRoom(out, pos, rec_len);
            std.mem.writeInt(u32, out[pos..][0..4], bm.id, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], bm.book_id, .little);
            pos += 4;
            std.mem.writeInt(u16, out[pos..][0..2], bm.chapter_index, .little);
            pos += 2;
            std.mem.writeInt(u32, out[pos..][0..4], bm.page_index, .little);
            pos += 4;
            std.mem.writeInt(u64, out[pos..][0..8], bm.created_ts, .little);
            pos += 8;
            out[pos] = bm.label_len;
            pos += 1;
            @memcpy(out[pos .. pos + bm.label_len], bm.label());
            pos += bm.label_len;
        }

        for (self.highlights[0..self.highlight_count]) |hl| {
            const rec_len = 43 + @as(usize, hl.quote_len) + @as(usize, hl.note_len);
            try ensureRoom(out, pos, rec_len);
            std.mem.writeInt(u32, out[pos..][0..4], hl.id, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], hl.locator.book_id, .little);
            pos += 4;
            std.mem.writeInt(u16, out[pos..][0..2], hl.locator.chapter_index, .little);
            pos += 2;
            std.mem.writeInt(u32, out[pos..][0..4], hl.locator.page_index, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], hl.locator.start_offset, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], hl.locator.end_offset, .little);
            pos += 4;
            out[pos] = @backingInt(hl.color);
            pos += 1;
            std.mem.writeInt(u64, out[pos..][0..8], hl.created_ts, .little);
            pos += 8;
            std.mem.writeInt(u64, out[pos..][0..8], hl.updated_ts, .little);
            pos += 8;
            std.mem.writeInt(u16, out[pos..][0..2], hl.quote_len, .little);
            pos += 2;
            std.mem.writeInt(u16, out[pos..][0..2], hl.note_len, .little);
            pos += 2;
            @memcpy(out[pos .. pos + hl.quote_len], hl.quote());
            pos += hl.quote_len;
            @memcpy(out[pos .. pos + hl.note_len], hl.note());
            pos += hl.note_len;
        }

        try ensureRoom(out, pos, 4);
        const crc = ieeeCrc32(out[0..pos]);
        std.mem.writeInt(u32, out[pos..][0..4], crc, .little);
        pos += 4;
        return pos;
    }

    pub fn deserialize(data: []const u8) AnnotationError!AnnotationManager {
        if (data.len < 18) return error.CorruptPayload;
        if (!std.mem.eql(u8, data[0..4], &WIRE_MAGIC)) return error.InvalidMagic;
        const ver = std.mem.readInt(u16, data[4..6], .little);
        if (ver != WIRE_VERSION) return error.UnsupportedVersion;

        const payload_end = data.len - 4;
        const expected_crc = std.mem.readInt(u32, data[payload_end..][0..4], .little);
        if (ieeeCrc32(data[0..payload_end]) != expected_crc) return error.ChecksumMismatch;

        var mgr = AnnotationManager.init();
        var pos: usize = 6;
        mgr.next_id = @max(std.mem.readInt(u32, data[pos..][0..4], .little), 1);
        pos += 4;
        const bm_count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        const hl_count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;

        if (bm_count > MAX_BOOKMARKS or hl_count > MAX_HIGHLIGHTS) return error.StoreFull;

        for (0..bm_count) |i| {
            if (payload_end - pos < 23) return error.CorruptPayload;
            var bm = Bookmark{
                .id = std.mem.readInt(u32, data[pos..][0..4], .little),
                .book_id = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little),
                .chapter_index = std.mem.readInt(u16, data[pos + 8 ..][0..2], .little),
                .page_index = std.mem.readInt(u32, data[pos + 10 ..][0..4], .little),
                .created_ts = std.mem.readInt(u64, data[pos + 14 ..][0..8], .little),
            };
            const llen = data[pos + 22];
            pos += 23;
            if (llen > MAX_LABEL_LEN or llen > payload_end - pos) return error.CorruptPayload;
            @memcpy(bm.label_buf[0..llen], data[pos .. pos + llen]);
            bm.label_len = llen;
            pos += llen;
            mgr.bookmarks[i] = bm;
            if (bm.id >= mgr.next_id) {
                mgr.next_id = if (bm.id == std.math.maxInt(u32)) 1 else bm.id + 1;
            }
        }
        mgr.bookmark_count = bm_count;

        for (0..hl_count) |i| {
            if (payload_end - pos < 43) return error.CorruptPayload;
            var hl = Highlight{
                .id = std.mem.readInt(u32, data[pos..][0..4], .little),
                .locator = .{
                    .book_id = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little),
                    .chapter_index = std.mem.readInt(u16, data[pos + 8 ..][0..2], .little),
                    .page_index = std.mem.readInt(u32, data[pos + 10 ..][0..4], .little),
                    .start_offset = std.mem.readInt(u32, data[pos + 14 ..][0..4], .little),
                    .end_offset = std.mem.readInt(u32, data[pos + 18 ..][0..4], .little),
                },
                .color = try HighlightColor.fromByte(data[pos + 22]),
                .created_ts = std.mem.readInt(u64, data[pos + 23 ..][0..8], .little),
                .updated_ts = std.mem.readInt(u64, data[pos + 31 ..][0..8], .little),
            };
            const qlen = std.mem.readInt(u16, data[pos + 39 ..][0..2], .little);
            const nlen = std.mem.readInt(u16, data[pos + 41 ..][0..2], .little);
            pos += 43;
            if (qlen > MAX_QUOTE_LEN or nlen > MAX_NOTE_LEN) return error.CorruptPayload;
            if (@as(usize, qlen) + @as(usize, nlen) > payload_end - pos) return error.CorruptPayload;
            @memcpy(hl.quote_buf[0..qlen], data[pos .. pos + qlen]);
            hl.quote_len = qlen;
            pos += qlen;
            @memcpy(hl.note_buf[0..nlen], data[pos .. pos + nlen]);
            hl.note_len = nlen;
            pos += nlen;
            mgr.highlights[i] = hl;
            if (hl.id >= mgr.next_id) {
                mgr.next_id = if (hl.id == std.math.maxInt(u32)) 1 else hl.id + 1;
            }
        }
        mgr.highlight_count = hl_count;

        if (pos != payload_end) return error.CorruptPayload;
        mgr.dirty = false;
        return mgr;
    }

    /// Exports bookmarks and highlights for `book_id` to clean Markdown in `out`.
    pub fn exportMarkdown(
        self: *const AnnotationManager,
        book_id: u32,
        book_title: []const u8,
        out: []u8,
    ) AnnotationError![]const u8 {
        var pos: usize = 0;
        pos = try appendFmt(out, pos, "# {s}\n\n## Bookmarks\n", .{book_title});
        var bm_found = false;
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id != book_id) continue;
            bm_found = true;
            pos = try appendFmt(out, pos, "- Ch.{d} p.{d}: {s}\n", .{
                @as(u32, bm.chapter_index) + 1,
                @as(u64, bm.page_index) + 1,
                bm.label(),
            });
        }
        if (!bm_found) {
            pos = try appendStr(out, pos, "- (none)\n");
        }

        pos = try appendStr(out, pos, "\n## Highlights\n");
        var hl_found = false;
        for (self.highlights[0..self.highlight_count]) |hl| {
            if (hl.locator.book_id != book_id) continue;
            hl_found = true;
            pos = try appendFmt(out, pos, "> {s}\n- [{s}] Ch.{d} p.{d}\n", .{
                hl.quote(),
                hl.color.name(),
                @as(u32, hl.locator.chapter_index) + 1,
                @as(u64, hl.locator.page_index) + 1,
            });
            if (hl.note_len > 0) {
                pos = try appendFmt(out, pos, "- Note: {s}\n", .{hl.note()});
            }
            pos = try appendStr(out, pos, "\n");
        }
        if (!hl_found) {
            pos = try appendStr(out, pos, "- (none)\n");
        }
        return out[0..pos];
    }

    /// Exports bookmarks and highlights for `book_id` as JSON into `out`.
    pub fn exportJson(self: *const AnnotationManager, book_id: u32, out: []u8) AnnotationError![]const u8 {
        var pos: usize = 0;
        pos = try appendFmt(out, pos, "{{\"book_id\":{d},\"bookmarks\":[", .{book_id});
        var first = true;
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.book_id != book_id) continue;
            if (!first) pos = try appendStr(out, pos, ",");
            first = false;
            pos = try appendFmt(out, pos, "{{\"id\":{d},\"ch\":{d},\"page\":{d},\"label\":\"", .{
                bm.id,
                bm.chapter_index,
                bm.page_index,
            });
            pos = try appendJsonEscaped(out, pos, bm.label());
            pos = try appendStr(out, pos, "\"}");
        }
        pos = try appendStr(out, pos, "],\"highlights\":[");
        first = true;
        for (self.highlights[0..self.highlight_count]) |hl| {
            if (hl.locator.book_id != book_id) continue;
            if (!first) pos = try appendStr(out, pos, ",");
            first = false;
            pos = try appendFmt(out, pos, "{{\"id\":{d},\"ch\":{d},\"page\":{d},\"color\":\"{s}\",\"quote\":\"", .{
                hl.id,
                hl.locator.chapter_index,
                hl.locator.page_index,
                hl.color.name(),
            });
            pos = try appendJsonEscaped(out, pos, hl.quote());
            pos = try appendStr(out, pos, "\",\"note\":\"");
            pos = try appendJsonEscaped(out, pos, hl.note());
            pos = try appendStr(out, pos, "\"}");
        }
        pos = try appendStr(out, pos, "]}");
        return out[0..pos];
    }

    fn allocNextId(self: *AnnotationManager) u32 {
        var candidate: u32 = if (self.next_id == 0) 1 else self.next_id;
        var tries: usize = 0;
        while (tries < MAX_BOOKMARKS + MAX_HIGHLIGHTS + 2) : (tries += 1) {
            if (!self.idInUse(candidate)) break;
            candidate = if (candidate == std.math.maxInt(u32)) 1 else candidate + 1;
        }
        self.next_id = if (candidate == std.math.maxInt(u32)) 1 else candidate + 1;
        return candidate;
    }

    fn idInUse(self: *const AnnotationManager, id: u32) bool {
        for (self.bookmarks[0..self.bookmark_count]) |bm| {
            if (bm.id == id) return true;
        }
        for (self.highlights[0..self.highlight_count]) |hl| {
            if (hl.id == id) return true;
        }
        return false;
    }
};

fn ensureRoom(buf: []const u8, pos: usize, needed: usize) AnnotationError!void {
    if (pos > buf.len or needed > buf.len - pos) return error.BufferTooSmall;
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

fn copyTruncU8(dst: []u8, src: []const u8) u8 {
    const n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn copyTruncU16(dst: []u8, src: []const u8) u16 {
    const n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn appendStr(out: []u8, pos: usize, s: []const u8) AnnotationError!usize {
    try ensureRoom(out, pos, s.len);
    @memcpy(out[pos .. pos + s.len], s);
    return pos + s.len;
}

fn appendFmt(out: []u8, pos: usize, comptime fmt: []const u8, args: anytype) AnnotationError!usize {
    const slice = std.fmt.bufPrint(out[pos..], fmt, args) catch return error.BufferTooSmall;
    return pos + slice.len;
}

fn appendJsonEscaped(out: []u8, start_pos: usize, s: []const u8) AnnotationError!usize {
    var pos = start_pos;
    for (s) |ch| {
        switch (ch) {
            '"' => pos = try appendStr(out, pos, "\\\""),
            '\\' => pos = try appendStr(out, pos, "\\\\"),
            '\n' => pos = try appendStr(out, pos, "\\n"),
            '\r' => pos = try appendStr(out, pos, "\\r"),
            '\t' => pos = try appendStr(out, pos, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                pos = try appendFmt(out, pos, "\\u00{x:0>2}", .{ch});
            },
            else => {
                try ensureRoom(out, pos, 1);
                out[pos] = ch;
                pos += 1;
            },
        }
    }
    return pos;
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

test "bookmark toggle and highlight CRUD" {
    var mgr = AnnotationManager.init();
    const added = try mgr.toggleBookmark(7, 2, 18, "Turning point", 1000);
    try std.testing.expect(added);
    try std.testing.expect(mgr.isPageBookmarked(7, 18));

    const removed = try mgr.toggleBookmark(7, 2, 18, "Turning point", 1005);
    try std.testing.expect(!removed);
    try std.testing.expect(!mgr.isPageBookmarked(7, 18));

    const hl_id = try mgr.addHighlight(
        .{ .book_id = 7, .chapter_index = 2, .page_index = 18, .start_offset = 10, .end_offset = 54 },
        .yellow,
        "Fear is the mind-killer.",
        "Litany",
        1010,
    );
    try mgr.updateHighlightNote(hl_id, "Litany against fear", .blue, 1020);

    var idxs: [8]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), mgr.highlightsOnPage(7, 18, &idxs));
    try std.testing.expectEqual(HighlightColor.blue, mgr.highlights[idxs[0]].color);
    try std.testing.expectEqualStrings("Litany against fear", mgr.highlights[idxs[0]].note());

    try mgr.removeHighlight(hl_id);
    try std.testing.expectEqual(@as(usize, 0), mgr.highlightsOnPage(7, 18, &idxs));
}

test "annotations binary serialize/deserialize round-trip and CRC check" {
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(42, 1, 5, "Intro", 5000);
    _ = try mgr.addBookmark(42, 4, 88, "Climax", 5500);
    _ = try mgr.addHighlight(
        .{ .book_id = 42, .chapter_index = 4, .page_index = 88, .start_offset = 100, .end_offset = 140 },
        .pink,
        "The sleeper must awaken.",
        "Key motif",
        5600,
    );

    var wire: [2048]u8 = undefined;
    const len = try mgr.serialize(&wire);

    const restored = try AnnotationManager.deserialize(wire[0..len]);
    try std.testing.expectEqual(mgr.bookmark_count, restored.bookmark_count);
    try std.testing.expectEqual(mgr.highlight_count, restored.highlight_count);
    try std.testing.expectEqual(mgr.next_id, restored.next_id);
    try std.testing.expectEqualStrings("Climax", restored.bookmarks[1].label());
    try std.testing.expectEqualStrings("The sleeper must awaken.", restored.highlights[0].quote());
    try std.testing.expectEqualStrings("Key motif", restored.highlights[0].note());
    try std.testing.expectEqual(HighlightColor.pink, restored.highlights[0].color);

    wire[len / 2] ^= 0x80;
    try std.testing.expectError(error.ChecksumMismatch, AnnotationManager.deserialize(wire[0..len]));
}

test "annotations markdown and json export" {
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(3, 0, 9, "Chapter \"One\"", 100);
    _ = try mgr.addHighlight(
        .{ .book_id = 3, .chapter_index = 0, .page_index = 9, .start_offset = 0, .end_offset = 20 },
        .green,
        "Line 1\nLine 2",
        "Check \"quote\"",
        120,
    );

    var md_buf: [1024]u8 = undefined;
    const md = try mgr.exportMarkdown(3, "Sample Book", &md_buf);
    try std.testing.expect(std.mem.indexOf(u8, md, "# Sample Book") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "[green] Ch.1 p.10") != null);

    var json_buf: [1024]u8 = undefined;
    const js = try mgr.exportJson(3, &json_buf);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"book_id\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "Line 1\\nLine 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "Check \\\"quote\\\"") != null);
}

test "annotations multi-book isolation, empty export, and error handling" {
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(1, 0, 2, "Book1 BM", 10);
    _ = try mgr.addBookmark(2, 1, 8, "Book2 BM", 20);
    _ = try mgr.addHighlight(.{ .book_id = 1, .chapter_index = 0, .page_index = 2 }, .orange, "Quote1", "", 30);

    var idxs: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), mgr.bookmarksForBook(1, &idxs));
    try std.testing.expectEqual(@as(usize, 1), mgr.highlightsForBook(1, &idxs));
    try std.testing.expectEqual(@as(usize, 0), mgr.highlightsForBook(2, &idxs));

    try std.testing.expectError(error.NotFound, mgr.removeBookmark(999));
    try std.testing.expectError(error.NotFound, mgr.removeHighlight(999));
    try std.testing.expectError(error.NotFound, mgr.updateHighlightNote(999, "x", null, 0));

    var md_buf: [256]u8 = undefined;
    const md = try mgr.exportMarkdown(99, "Empty Book", &md_buf);
    try std.testing.expect(std.mem.indexOf(u8, md, "- (none)") != null);

    var tiny: [8]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, mgr.serialize(&tiny));
    try std.testing.expectError(error.CorruptPayload, AnnotationManager.deserialize(&tiny));
}

test "annotations ensureRoom overflow safety and valid-CRC truncated record rejection" {
    const buf: [16]u8 = @splat(0);
    // Large needed or pos past len must reject via BufferTooSmall without wrapping pos + needed.
    try std.testing.expectError(error.BufferTooSmall, ensureRoom(&buf, 8, std.math.maxInt(usize)));
    try std.testing.expectError(error.BufferTooSmall, ensureRoom(&buf, 20, 1));
    try ensureRoom(&buf, 16, 0);

    // Corrupted counts > MAX rejected before u16 cast in serialize.
    var bad_mgr = AnnotationManager.init();
    bad_mgr.bookmark_count = MAX_BOOKMARKS + 1;
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.StoreFull, bad_mgr.serialize(&out));

    // Valid-CRC frame claiming 1 bookmark with truncated payload rejected as CorruptPayload.
    var trunc_bm: [22]u8 = @splat(0);
    @memcpy(trunc_bm[0..4], &WIRE_MAGIC);
    std.mem.writeInt(u16, trunc_bm[4..6], WIRE_VERSION, .little);
    std.mem.writeInt(u32, trunc_bm[6..10], 1, .little);
    std.mem.writeInt(u16, trunc_bm[10..12], 1, .little);
    std.mem.writeInt(u32, trunc_bm[18..22], ieeeCrc32(trunc_bm[0..18]), .little);
    try std.testing.expectError(error.CorruptPayload, AnnotationManager.deserialize(&trunc_bm));

    // Valid-CRC frame claiming 1 highlight with truncated payload rejected as CorruptPayload.
    var trunc_hl: [22]u8 = @splat(0);
    @memcpy(trunc_hl[0..4], &WIRE_MAGIC);
    std.mem.writeInt(u16, trunc_hl[4..6], WIRE_VERSION, .little);
    std.mem.writeInt(u32, trunc_hl[6..10], 1, .little);
    std.mem.writeInt(u16, trunc_hl[12..14], 1, .little);
    std.mem.writeInt(u32, trunc_hl[18..22], ieeeCrc32(trunc_hl[0..18]), .little);
    try std.testing.expectError(error.CorruptPayload, AnnotationManager.deserialize(&trunc_hl));
}
