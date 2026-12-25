//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Markdown and JSON export/import for E-Reader bookmarks,
//! highlights, and notes with exact UTF-8 and JSON escaping, round-trip
//! fidelity, and adversarial truncated-input safety. Freestanding Zig.

const std = @import("std");
const ann_mod = @import("annotations.zig");

pub const AnnotationManager = ann_mod.AnnotationManager;
pub const HighlightColor = ann_mod.HighlightColor;
pub const Locator = ann_mod.Locator;

pub const ExportError = error{
    BufferTooSmall,
    InvalidJson,
    InvalidMarkdown,
    StoreFull,
};

pub const ImportReport = struct {
    book_id: u32 = 0,
    bookmarks_imported: usize = 0,
    highlights_imported: usize = 0,
};

/// Exports all bookmarks, highlights, and notes for `book_id` as strict RFC 8259 JSON.
pub fn exportJson(mgr: *const AnnotationManager, book_id: u32, out: []u8) ExportError![]const u8 {
    var pos: usize = 0;
    pos = try appendFmt(out, pos, "{{\"version\":1,\"book_id\":{d},\"bookmarks\":[", .{book_id});

    var first = true;
    for (mgr.bookmarks[0..mgr.bookmark_count]) |bm| {
        if (bm.book_id != book_id) continue;
        if (!first) pos = try appendStr(out, pos, ",");
        first = false;
        pos = try appendFmt(out, pos, "{{\"ch\":{d},\"page\":{d},\"ts\":{d},\"label\":\"", .{
            bm.chapter_index,
            bm.page_index,
            bm.created_ts,
        });
        pos = try appendJsonEscaped(out, pos, bm.label());
        pos = try appendStr(out, pos, "\"}");
    }

    pos = try appendStr(out, pos, "],\"highlights\":[");
    first = true;
    for (mgr.highlights[0..mgr.highlight_count]) |hl| {
        if (hl.locator.book_id != book_id) continue;
        if (!first) pos = try appendStr(out, pos, ",");
        first = false;
        pos = try appendFmt(
            out,
            pos,
            "{{\"ch\":{d},\"page\":{d},\"start\":{d},\"end\":{d},\"color\":\"{s}\",\"ts\":{d},\"quote\":\"",
            .{
                hl.locator.chapter_index,
                hl.locator.page_index,
                hl.locator.start_offset,
                hl.locator.end_offset,
                hl.color.name(),
                hl.created_ts,
            },
        );
        pos = try appendJsonEscaped(out, pos, hl.quote());
        pos = try appendStr(out, pos, "\",\"note\":\"");
        pos = try appendJsonEscaped(out, pos, hl.note());
        pos = try appendStr(out, pos, "\"}");
    }

    pos = try appendStr(out, pos, "]}");
    return out[0..pos];
}

/// Imports bookmarks and highlights from JSON produced by `exportJson` into `mgr`.
pub fn importJson(json: []const u8, mgr: *AnnotationManager) ExportError!ImportReport {
    const trimmed = std.mem.trim(u8, json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        return error.InvalidJson;
    }

    const book_id = parseJsonU32(trimmed, "book_id") orelse return error.InvalidJson;
    var report = ImportReport{ .book_id = book_id };

    if (try extractJsonArray(trimmed, "bookmarks")) |bm_arr| {
        var cur: usize = 0;
        while (nextJsonObject(bm_arr, &cur)) |obj| {
            const ch_u32 = parseJsonU32(obj, "ch") orelse return error.InvalidJson;
            if (ch_u32 > std.math.maxInt(u16)) return error.InvalidJson;
            const ch: u16 = @intCast(ch_u32);
            const pg: u32 = parseJsonU32(obj, "page") orelse return error.InvalidJson;
            const ts: u64 = parseJsonU64(obj, "ts") orelse 0;
            const raw_lbl = extractJsonStringRaw(obj, "label") orelse "";
            var lbl_buf: [ann_mod.MAX_LABEL_LEN]u8 = undefined;
            const lbl = try unescapeJsonString(raw_lbl, &lbl_buf);
            _ = mgr.addBookmark(book_id, ch, pg, lbl, ts) catch return error.StoreFull;
            report.bookmarks_imported += 1;
        }
        if (!isOnlyWhitespaceAndCommas(bm_arr[cur..])) return error.InvalidJson;
    }

    if (try extractJsonArray(trimmed, "highlights")) |hl_arr| {
        var cur: usize = 0;
        while (nextJsonObject(hl_arr, &cur)) |obj| {
            const ch_u32 = parseJsonU32(obj, "ch") orelse return error.InvalidJson;
            if (ch_u32 > std.math.maxInt(u16)) return error.InvalidJson;
            const ch: u16 = @intCast(ch_u32);
            const pg: u32 = parseJsonU32(obj, "page") orelse return error.InvalidJson;
            const start_off: u32 = parseJsonU32(obj, "start") orelse 0;
            const end_off: u32 = parseJsonU32(obj, "end") orelse 0;
            const ts: u64 = parseJsonU64(obj, "ts") orelse 0;
            const color_raw = extractJsonStringRaw(obj, "color") orelse "yellow";
            const color = HighlightColor.fromName(color_raw) orelse .yellow;
            const raw_quote = extractJsonStringRaw(obj, "quote") orelse return error.InvalidJson;
            const raw_note = extractJsonStringRaw(obj, "note") orelse "";

            var q_buf: [ann_mod.MAX_QUOTE_LEN]u8 = undefined;
            var n_buf: [ann_mod.MAX_NOTE_LEN]u8 = undefined;
            const q = try unescapeJsonString(raw_quote, &q_buf);
            const n = try unescapeJsonString(raw_note, &n_buf);

            _ = mgr.addHighlight(
                .{
                    .book_id = book_id,
                    .chapter_index = ch,
                    .page_index = pg,
                    .start_offset = start_off,
                    .end_offset = end_off,
                },
                color,
                q,
                n,
                ts,
            ) catch return error.StoreFull;
            report.highlights_imported += 1;
        }
        if (!isOnlyWhitespaceAndCommas(hl_arr[cur..])) return error.InvalidJson;
    }

    return report;
}

/// Exports bookmarks and highlights for `book_id` as structured Markdown.
pub fn exportMarkdown(
    mgr: *const AnnotationManager,
    book_id: u32,
    book_title: []const u8,
    out: []u8,
) ExportError![]const u8 {
    return mgr.exportMarkdown(book_id, book_title, out) catch return error.BufferTooSmall;
}

/// Imports structured Markdown notes (produced by `exportMarkdown`) into `mgr`.
pub fn importMarkdown(md: []const u8, book_id: u32, mgr: *AnnotationManager) ExportError!ImportReport {
    var report = ImportReport{ .book_id = book_id };
    var section: enum { none, bookmarks, highlights } = .none;

    var pending_quote: [ann_mod.MAX_QUOTE_LEN]u8 = @splat(0);
    var pending_quote_len: usize = 0;
    var pending_hl_id: ?u32 = null;

    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        if (std.mem.eql(u8, line, "## Bookmarks")) {
            section = .bookmarks;
            pending_hl_id = null;
            continue;
        }
        if (std.mem.eql(u8, line, "## Highlights")) {
            section = .highlights;
            pending_hl_id = null;
            continue;
        }

        switch (section) {
            .bookmarks => {
                if (std.mem.startsWith(u8, line, "- Ch.")) {
                    const parsed = parseChPage(line[5..]) orelse continue;
                    const label = if (std.mem.indexOf(u8, line, ": ")) |col| line[col + 2 ..] else "";
                    _ = mgr.addBookmark(book_id, parsed.ch, parsed.page, label, 0) catch return error.StoreFull;
                    report.bookmarks_imported += 1;
                }
            },
            .highlights => {
                if (std.mem.startsWith(u8, line, "> ")) {
                    const q = line[2..];
                    const n = @min(q.len, pending_quote.len);
                    const safe = utf8SafeLen(q[0..n]);
                    @memcpy(pending_quote[0..safe], q[0..safe]);
                    pending_quote_len = safe;
                    pending_hl_id = null;
                } else if (std.mem.startsWith(u8, line, "- [") and pending_quote_len > 0) {
                    const close_br = std.mem.indexOfScalar(u8, line, ']') orelse continue;
                    const color = HighlightColor.fromName(line[3..close_br]) orelse .yellow;
                    const ch_pos = std.mem.indexOf(u8, line[close_br..], "Ch.") orelse continue;
                    const parsed = parseChPage(line[close_br + ch_pos + 3 ..]) orelse continue;
                    const hl_id = mgr.addHighlight(
                        .{ .book_id = book_id, .chapter_index = parsed.ch, .page_index = parsed.page },
                        color,
                        pending_quote[0..pending_quote_len],
                        "",
                        0,
                    ) catch return error.StoreFull;
                    pending_hl_id = hl_id;
                    pending_quote_len = 0;
                    report.highlights_imported += 1;
                } else if (std.mem.startsWith(u8, line, "- Note: ")) {
                    if (pending_hl_id) |hid| {
                        mgr.updateHighlightNote(hid, line[8..], null, 0) catch {};
                    }
                }
            },
            .none => {},
        }
    }
    return report;
}

const ChPage = struct { ch: u16, page: u32 };

fn parseChPage(s: []const u8) ?ChPage {
    const p_pos = std.mem.indexOf(u8, s, " p.") orelse return null;
    const ch_1 = std.fmt.parseInt(u32, s[0..p_pos], 10) catch return null;
    const rest = s[p_pos + 3 ..];
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
    if (end == 0) return null;
    const pg_1 = std.fmt.parseInt(u64, rest[0..end], 10) catch return null;
    const ch_0 = ch_1 -| 1;
    const pg_0 = pg_1 -| 1;
    if (ch_0 > std.math.maxInt(u16) or pg_0 > std.math.maxInt(u32)) return null;
    return .{
        .ch = @intCast(ch_0),
        .page = @intCast(pg_0),
    };
}

fn appendStr(out: []u8, pos: usize, s: []const u8) ExportError!usize {
    if (pos > out.len or s.len > out.len - pos) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + s.len], s);
    return pos + s.len;
}

fn appendFmt(out: []u8, pos: usize, comptime fmt: []const u8, args: anytype) ExportError!usize {
    const slice = std.fmt.bufPrint(out[pos..], fmt, args) catch return error.BufferTooSmall;
    return pos + slice.len;
}

fn appendJsonEscaped(out: []u8, start_pos: usize, s: []const u8) ExportError!usize {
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
                if (pos >= out.len) return error.BufferTooSmall;
                out[pos] = ch;
                pos += 1;
            },
        }
    }
    return pos;
}

fn unescapeJsonString(raw: []const u8, out: []u8) ExportError![]const u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            if (raw.len - i < 2) return error.InvalidJson;
            switch (raw[i + 1]) {
                '"' => {
                    if (out_i < out.len) {
                        out[out_i] = '"';
                        out_i += 1;
                    }
                    i += 2;
                },
                '\\' => {
                    if (out_i < out.len) {
                        out[out_i] = '\\';
                        out_i += 1;
                    }
                    i += 2;
                },
                '/' => {
                    if (out_i < out.len) {
                        out[out_i] = '/';
                        out_i += 1;
                    }
                    i += 2;
                },
                'b' => {
                    if (out_i < out.len) {
                        out[out_i] = 0x08;
                        out_i += 1;
                    }
                    i += 2;
                },
                'f' => {
                    if (out_i < out.len) {
                        out[out_i] = 0x0C;
                        out_i += 1;
                    }
                    i += 2;
                },
                'n' => {
                    if (out_i < out.len) {
                        out[out_i] = '\n';
                        out_i += 1;
                    }
                    i += 2;
                },
                'r' => {
                    if (out_i < out.len) {
                        out[out_i] = '\r';
                        out_i += 1;
                    }
                    i += 2;
                },
                't' => {
                    if (out_i < out.len) {
                        out[out_i] = '\t';
                        out_i += 1;
                    }
                    i += 2;
                },
                'u' => {
                    if (raw.len - i < 6) return error.InvalidJson;
                    const cp = std.fmt.parseInt(u21, raw[i + 2 .. i + 6], 16) catch return error.InvalidJson;
                    if (!std.unicode.utf8ValidCodepoint(cp)) return error.InvalidJson;
                    const need = std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidJson;
                    if (need <= out.len - out_i) {
                        out_i += std.unicode.utf8Encode(cp, out[out_i..]) catch return error.InvalidJson;
                    }
                    i += 6;
                },
                else => return error.InvalidJson,
            }
            continue;
        }
        if (out_i < out.len) {
            out[out_i] = raw[i];
            out_i += 1;
        }
        i += 1;
    }
    return out[0..utf8SafeLen(out[0..out_i])];
}

fn extractJsonArray(json: []const u8, comptime key: []const u8) ExportError!?[]const u8 {
    const pat = "\"" ++ key ++ "\"";
    var pos = std.mem.indexOf(u8, json, pat) orelse return null;
    pos += pat.len;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t' or json[pos] == ':')) : (pos += 1) {}
    if (pos >= json.len or json[pos] != '[') return error.InvalidJson;
    const start = pos + 1;
    var depth: usize = 1;
    var in_str = false;
    var i = start;
    while (i < json.len) : (i += 1) {
        if (in_str) {
            if (json[i] == '\\') {
                if (json.len - i <= 1) break;
                i += 1;
                continue;
            }
            if (json[i] == '"') in_str = false;
            continue;
        }
        switch (json[i]) {
            '"' => in_str = true,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return json[start..i];
            },
            else => {},
        }
    }
    return error.InvalidJson;
}

fn nextJsonObject(arr: []const u8, cursor: *usize) ?[]const u8 {
    var i = cursor.*;
    while (i < arr.len and (arr[i] == ' ' or arr[i] == '\t' or arr[i] == '\r' or arr[i] == '\n' or arr[i] == ',')) : (i += 1) {}
    if (i >= arr.len or arr[i] != '{') return null;
    const start = i;
    var depth: usize = 0;
    var in_str = false;
    while (i < arr.len) : (i += 1) {
        if (in_str) {
            if (arr[i] == '\\') {
                if (arr.len - i <= 1) break;
                i += 1;
                continue;
            }
            if (arr[i] == '"') in_str = false;
            continue;
        }
        switch (arr[i]) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) {
                    cursor.* = i + 1;
                    return arr[start .. i + 1];
                }
            },
            else => {},
        }
    }
    return null;
}

fn findKeyValueStart(obj: []const u8, comptime key: []const u8) ?usize {
    const pat = "\"" ++ key ++ "\"";
    var cur: usize = 0;
    while (cur < obj.len) {
        const rel = std.mem.indexOf(u8, obj[cur..], pat) orelse return null;
        var pos = cur + rel + pat.len;
        while (pos < obj.len and (obj[pos] == ' ' or obj[pos] == '\t' or obj[pos] == '\r' or obj[pos] == '\n')) : (pos += 1) {}
        if (pos < obj.len and obj[pos] == ':') {
            pos += 1;
            while (pos < obj.len and (obj[pos] == ' ' or obj[pos] == '\t' or obj[pos] == '\r' or obj[pos] == '\n')) : (pos += 1) {}
            return pos;
        }
        cur = cur + rel + pat.len;
    }
    return null;
}

fn extractJsonStringRaw(obj: []const u8, comptime key: []const u8) ?[]const u8 {
    var pos = findKeyValueStart(obj, key) orelse return null;
    if (pos >= obj.len or obj[pos] != '"') return null;
    pos += 1;
    const start = pos;
    while (pos < obj.len) : (pos += 1) {
        if (obj[pos] == '\\') {
            if (obj.len - pos <= 1) return null;
            pos += 1;
            continue;
        }
        if (obj[pos] == '"') return obj[start..pos];
    }
    return null;
}

fn parseJsonU32(obj: []const u8, comptime key: []const u8) ?u32 {
    const v = parseJsonU64(obj, key) orelse return null;
    if (v > std.math.maxInt(u32)) return null;
    return @intCast(v);
}

fn parseJsonU64(obj: []const u8, comptime key: []const u8) ?u64 {
    var pos = findKeyValueStart(obj, key) orelse return null;
    const start = pos;
    while (pos < obj.len and std.ascii.isDigit(obj[pos])) : (pos += 1) {}
    if (pos == start) return null;
    return std.fmt.parseInt(u64, obj[start..pos], 10) catch null;
}

fn isOnlyWhitespaceAndCommas(s: []const u8) bool {
    for (s) |c| {
        if (c != ' ' and c != '\t' and c != '\r' and c != '\n' and c != ',') return false;
    }
    return true;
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

test "export_notes JSON round-trip preserves quotes, newlines, backslashes, and UTF-8" {
    var src = AnnotationManager.init();
    _ = try src.addBookmark(12, 2, 14, "Scene \"Two\" \\ Act 1", 5000);
    _ = try src.addHighlight(
        .{ .book_id = 12, .chapter_index = 2, .page_index = 14, .start_offset = 10, .end_offset = 80 },
        .blue,
        "Line A\nLine \"B\" \\ Cafe\xc3\xa9",
        "Check\tthis note",
        5100,
    );

    var buf: [2048]u8 = undefined;
    const js = try exportJson(&src, 12, &buf);

    var dst = AnnotationManager.init();
    const rep = try importJson(js, &dst);
    try std.testing.expectEqual(@as(u32, 12), rep.book_id);
    try std.testing.expectEqual(@as(usize, 1), rep.bookmarks_imported);
    try std.testing.expectEqual(@as(usize, 1), rep.highlights_imported);

    try std.testing.expectEqualStrings("Scene \"Two\" \\ Act 1", dst.bookmarks[0].label());
    try std.testing.expectEqualStrings("Line A\nLine \"B\" \\ Cafe\xc3\xa9", dst.highlights[0].quote());
    try std.testing.expectEqualStrings("Check\tthis note", dst.highlights[0].note());
    try std.testing.expectEqual(HighlightColor.blue, dst.highlights[0].color);
    try std.testing.expectEqual(@as(u32, 10), dst.highlights[0].locator.start_offset);
}

test "export_notes Markdown round-trip and adversarial truncated JSON rejection" {
    var src = AnnotationManager.init();
    _ = try src.addBookmark(5, 1, 22, "Arrival", 100);
    _ = try src.addHighlight(
        .{ .book_id = 5, .chapter_index = 3, .page_index = 77 },
        .green,
        "Beware; for I am fearless, and therefore powerful.",
        "Classic line",
        200,
    );

    var md_buf: [1024]u8 = undefined;
    const md = try exportMarkdown(&src, 5, "Frankenstein", &md_buf);

    var dst = AnnotationManager.init();
    const rep = try importMarkdown(md, 5, &dst);
    try std.testing.expectEqual(@as(usize, 1), rep.bookmarks_imported);
    try std.testing.expectEqual(@as(usize, 1), rep.highlights_imported);
    try std.testing.expectEqualStrings("Arrival", dst.bookmarks[0].label());
    try std.testing.expectEqual(@as(u16, 1), dst.bookmarks[0].chapter_index);
    try std.testing.expectEqual(@as(u32, 22), dst.bookmarks[0].page_index);
    try std.testing.expectEqual(HighlightColor.green, dst.highlights[0].color);
    try std.testing.expectEqualStrings("Classic line", dst.highlights[0].note());

    // Adversarial truncated/malformed JSON rejected cleanly.
    var bad = AnnotationManager.init();
    try std.testing.expectError(error.InvalidJson, importJson("{", &bad));
    try std.testing.expectError(error.InvalidJson, importJson("{\"book_id\":5,\"bookmarks\":[{\"ch\":0", &bad));
    try std.testing.expectError(error.InvalidJson, importJson("{\"book_id\":5,\"highlights\":[{\"ch\":0,\"page\":1,\"quote\":\"bad\\x\"}]}", &bad));
}

test "export_notes subtraction-safe JSON escape bounds and buffer-too-small rejection" {
    var out_small: [2]u8 = undefined;
    // Trailing backslash and truncated \uXXXX escape rejected cleanly.
    try std.testing.expectError(error.InvalidJson, unescapeJsonString("abc\\", &out_small));
    try std.testing.expectError(error.InvalidJson, unescapeJsonString("\\u12", &out_small));

    // Exact 2-byte UTF-8 \u00E9 fits in 2 bytes, skipped safely in 1-byte buffer.
    const exact = try unescapeJsonString("\\u00E9", &out_small);
    try std.testing.expectEqualStrings("\xC3\xA9", exact);
    var out_one: [1]u8 = undefined;
    const clipped = try unescapeJsonString("\\u00E9", &out_one);
    try std.testing.expectEqualStrings("", clipped);

    // Undersized export buffer fails cleanly via BufferTooSmall.
    var mgr = AnnotationManager.init();
    _ = try mgr.addBookmark(1, 0, 1, "Short", 10);
    var tiny: [8]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, exportJson(&mgr, 1, &tiny));
}
