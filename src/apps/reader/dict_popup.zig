//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap offline dictionary popup for tapped words in the E-Reader.
//! Features a compact freestanding built-in lexicon, morphological inflection
//! stemmer fallback, pluggable external `DictBackend` vtable (StarDict /
//! `packages/fw_reader` trie), word lookup history stack, and smart viewport-clamped
//! popup layout with `fw_os.Canvas` rendering.

const std = @import("std");
const os = @import("fw_os");

pub const MAX_WORD_LEN: usize = 48;
pub const MAX_DEF_LEN: usize = 192;
pub const MAX_HISTORY: usize = 8;

pub const PartOfSpeech = enum(u8) {
    unknown = 0,
    noun = 1,
    verb = 2,
    adjective = 3,
    adverb = 4,
    conjunction = 5,

    pub fn abbrev(self: PartOfSpeech) []const u8 {
        return switch (self) {
            .unknown => "",
            .noun => "n.",
            .verb => "v.",
            .adjective => "adj.",
            .adverb => "adv.",
            .conjunction => "conj.",
        };
    }
};

pub const DictEntry = struct {
    headword_buf: [MAX_WORD_LEN]u8 = @splat(0),
    headword_len: u8 = 0,
    pos: PartOfSpeech = .unknown,
    def_buf: [MAX_DEF_LEN]u8 = @splat(0),
    def_len: u8 = 0,
    found: bool = false,
    was_stemmed: bool = false,

    pub fn headword(self: *const DictEntry) []const u8 {
        return self.headword_buf[0..self.headword_len];
    }

    pub fn definition(self: *const DictEntry) []const u8 {
        return self.def_buf[0..self.def_len];
    }

    pub fn fromSlices(word: []const u8, pos: PartOfSpeech, def: []const u8, stemmed: bool) DictEntry {
        var e = DictEntry{
            .pos = pos,
            .found = true,
            .was_stemmed = stemmed,
        };
        e.headword_len = copyTrunc(&e.headword_buf, word);
        e.def_len = copyTrunc(&e.def_buf, def);
        return e;
    }
};

/// External dictionary backend vtable (for StarDict or `packages/fw_reader` `dict_trie`).
pub const DictBackend = struct {
    ctx: *anyopaque,
    lookup_fn: *const fn (ctx: *anyopaque, normalized_word: []const u8) ?DictEntry,

    pub fn lookup(self: DictBackend, word: []const u8) ?DictEntry {
        return self.lookup_fn(self.ctx, word);
    }
};

const BuiltinLexiconItem = struct {
    word: []const u8,
    pos: PartOfSpeech,
    def: []const u8,
};

/// Compact sorted freestanding built-in fallback dictionary.
const BUILTIN_LEXICON = [_]BuiltinLexiconItem{
    .{ .word = "alacrity", .pos = .noun, .def = "Brisk and cheerful readiness." },
    .{ .word = "ardor", .pos = .noun, .def = "Enthusiasm, passion, or intense warmth of feeling." },
    .{ .word = "chasm", .pos = .noun, .def = "A deep fissure or gorge in the earth or rock." },
    .{ .word = "countenance", .pos = .noun, .def = "A person's face or facial expression." },
    .{ .word = "daunt", .pos = .verb, .def = "To make someone feel intimidated or apprehensive." },
    .{ .word = "ephemeral", .pos = .adjective, .def = "Lasting for a very short time." },
    .{ .word = "glacier", .pos = .noun, .def = "A slowly moving mass or river of compacted snow and ice." },
    .{ .word = "labyrinth", .pos = .noun, .def = "A complicated irregular network of passages or paths." },
    .{ .word = "melancholy", .pos = .noun, .def = "A feeling of pensive sadness, typically with no obvious cause." },
    .{ .word = "monster", .pos = .noun, .def = "An imaginary or extraordinary creature inspiring fear or awe." },
    .{ .word = "oblivion", .pos = .noun, .def = "The state of being unaware or forgotten." },
    .{ .word = "peril", .pos = .noun, .def = "Serious and immediate danger." },
    .{ .word = "resolve", .pos = .verb, .def = "To settle or find a firm solution to a problem or decision." },
    .{ .word = "solitude", .pos = .noun, .def = "The state or situation of being alone." },
    .{ .word = "tempest", .pos = .noun, .def = "A violent windy storm." },
    .{ .word = "verdant", .pos = .adjective, .def = "Green with grass or other rich vegetation." },
    .{ .word = "wander", .pos = .verb, .def = "To walk or move in a leisurely, casual, or aimless way." },
    .{ .word = "zeal", .pos = .noun, .def = "Great energy or enthusiasm in pursuit of a cause." },
};

pub const DictPopup = struct {
    visible: bool = false,
    query_buf: [MAX_WORD_LEN]u8 = @splat(0),
    query_len: u8 = 0,
    entry: DictEntry = .{},
    bounds: os.Rect = os.Rect.init(0, 0, 0, 0),
    history: [MAX_HISTORY][MAX_WORD_LEN]u8 = @splat(@splat(0)),
    history_lens: [MAX_HISTORY]u8 = @splat(0),
    history_depth: usize = 0,
    backend: ?DictBackend = null,

    pub fn init(backend: ?DictBackend) DictPopup {
        return .{ .backend = backend };
    }

    pub fn setBackend(self: *DictPopup, backend: ?DictBackend) void {
        self.backend = backend;
    }

    pub fn queryWord(self: *const DictPopup) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    /// Looks up `raw_word` (normalizing case/punctuation and trying stems) and
    /// opens the popup anchored safely inside `(viewport_w, viewport_h)`.
    pub fn openForWord(
        self: *DictPopup,
        raw_word: []const u8,
        anchor_x: u16,
        anchor_y: u16,
        viewport_w: u16,
        viewport_h: u16,
    ) bool {
        var norm_buf: [MAX_WORD_LEN]u8 = @splat(0);
        const norm = normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return false;

        if (self.visible and self.query_len > 0 and !std.mem.eql(u8, self.queryWord(), norm)) {
            self.pushHistory(self.queryWord());
        }

        self.query_len = copyTrunc(&self.query_buf, norm);
        self.entry = self.lookupWithStemming(norm);
        self.bounds = computePopupRect(anchor_x, anchor_y, viewport_w, viewport_h);
        self.visible = true;
        return self.entry.found;
    }

    pub fn historyBack(self: *DictPopup) bool {
        if (self.history_depth == 0) return false;
        self.history_depth -= 1;
        const prev = self.history[self.history_depth][0..self.history_lens[self.history_depth]];
        self.query_len = copyTrunc(&self.query_buf, prev);
        self.entry = self.lookupWithStemming(self.queryWord());
        self.visible = true;
        return true;
    }

    pub fn close(self: *DictPopup) void {
        self.visible = false;
        self.history_depth = 0;
    }

    /// Returns true if `(x, y)` lies outside the popup and dismisses it cleanly.
    pub fn handleTap(self: *DictPopup, x: u16, y: u16) bool {
        if (!self.visible) return false;
        const inside = x >= self.bounds.x and
            @as(u32, x) < @as(u32, self.bounds.x) + @as(u32, self.bounds.w) and
            y >= self.bounds.y and
            @as(u32, y) < @as(u32, self.bounds.y) + @as(u32, self.bounds.h);
        if (!inside) {
            self.close();
            return true;
        }
        return true;
    }

    /// Renders the dictionary popup card onto `canvas` with zero OOB draws.
    pub fn render(self: *const DictPopup, canvas: *os.Canvas, dark_mode: bool) bool {
        if (!self.visible or self.bounds.w < 48 or self.bounds.h < 48) return false;
        const r = self.bounds.clampTo(canvas.width(), canvas.height());
        if (r.w < 48 or r.h < 48) return false;

        const bg: os.Gray = if (dark_mode) os.BLACK else os.WHITE;
        const fg: os.Gray = if (dark_mode) os.WHITE else os.BLACK;
        const muted: os.Gray = if (dark_mode) os.LIGHT_GRAY else os.DARK_GRAY;
        const header_bg: os.Gray = if (dark_mode) os.DARK_GRAY else os.LIGHT_GRAY;

        canvas.fillRect(r, bg);
        canvas.strokeRect(r, 3, fg);
        canvas.fillRect(os.Rect.init(r.x + 3, r.y + 3, r.w -| 6, 44), header_bg);
        canvas.drawHLine(r.x + 3, r.y + 47, r.w -| 6, fg);

        var hdr_buf: [80]u8 = undefined;
        const hdr = if (self.entry.found)
            std.fmt.bufPrint(&hdr_buf, "{s} ({s})", .{
                self.entry.headword(),
                self.entry.pos.abbrev(),
            }) catch self.entry.headword()
        else
            self.queryWord();

        const max_hdr_chars: usize = (r.w -| 28) / 12;
        const hdr_end = utf8SafeLen(hdr[0..@min(hdr.len, max_hdr_chars)]);
        canvas.drawText(r.x + 14, r.y + 16, hdr[0..hdr_end], fg, 2);

        const body = if (self.entry.found) self.entry.definition() else "NO DEFINITION FOUND";
        const max_body_chars: usize = @max((r.w -| 28) / 12, 1);
        var y: u16 = r.y + 62;
        var off: usize = 0;
        while (off < body.len and @as(u32, y) + 18 < @as(u32, r.y) + @as(u32, r.h) -| 10) {
            while (off < body.len and body[off] == ' ') : (off += 1) {}
            if (off >= body.len) break;
            const raw_end = @min(off + max_body_chars, body.len);
            var end = off + utf8SafeLen(body[off..raw_end]);
            if (end < body.len and body[end] != ' ') {
                if (std.mem.lastIndexOfScalar(u8, body[off..end], ' ')) |sp| {
                    if (sp > 0) end = off + sp;
                }
            }
            if (end <= off) {
                const seq = std.unicode.utf8ByteSequenceLength(body[off]) catch 1;
                end = @min(off + seq, body.len);
            }
            canvas.drawText(r.x + 14, y, body[off..end], if (self.entry.found) fg else muted, 2);
            off = end;
            y +|= 22;
        }
        return true;
    }

    fn lookupWithStemming(self: *const DictPopup, norm: []const u8) DictEntry {
        if (self.lookupExact(norm)) |hit| return hit;

        // Morphological inflection fallback (-ies -> -y, -es, -s, -ing, -ed, -er, -est, -ly).
        var stem_buf: [MAX_WORD_LEN]u8 = @splat(0);
        if (norm.len > 4 and std.mem.endsWith(u8, norm, "ies")) {
            const base = norm.len - 3;
            @memcpy(stem_buf[0..base], norm[0..base]);
            stem_buf[base] = 'y';
            if (self.lookupExact(stem_buf[0 .. base + 1])) |hit| return markStemmed(hit);
        }

        const suffixes = [_][]const u8{ "ing", "ed", "es", "s", "er", "est", "ly" };
        for (suffixes) |suf| {
            if (norm.len > suf.len + 2 and std.mem.endsWith(u8, norm, suf)) {
                const stem = norm[0 .. norm.len - suf.len];
                if (self.lookupExact(stem)) |hit| return markStemmed(hit);
                // Try restoring silent 'e' (e.g., "resolving" -> "resolve", "resolved" -> "resolve").
                if (stem.len + 1 <= stem_buf.len) {
                    @memcpy(stem_buf[0..stem.len], stem);
                    stem_buf[stem.len] = 'e';
                    if (self.lookupExact(stem_buf[0 .. stem.len + 1])) |hit| return markStemmed(hit);
                }
            }
        }

        var miss = DictEntry{ .found = false };
        miss.headword_len = copyTrunc(&miss.headword_buf, norm);
        return miss;
    }

    fn lookupExact(self: *const DictPopup, word: []const u8) ?DictEntry {
        if (self.backend) |b| {
            if (b.lookup(word)) |hit| return hit;
        }
        // Binary search over sorted BUILTIN_LEXICON.
        var lo: usize = 0;
        var hi: usize = BUILTIN_LEXICON.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, word, BUILTIN_LEXICON[mid].word)) {
                .eq => {
                    const item = BUILTIN_LEXICON[mid];
                    return DictEntry.fromSlices(item.word, item.pos, item.def, false);
                },
                .lt => hi = mid,
                .gt => lo = mid + 1,
            }
        }
        return null;
    }

    fn pushHistory(self: *DictPopup, word: []const u8) void {
        if (self.history_depth < MAX_HISTORY) {
            self.history_lens[self.history_depth] = copyTrunc(&self.history[self.history_depth], word);
            self.history_depth += 1;
            return;
        }
        for (0..MAX_HISTORY - 1) |i| {
            self.history[i] = self.history[i + 1];
            self.history_lens[i] = self.history_lens[i + 1];
        }
        self.history_lens[MAX_HISTORY - 1] = copyTrunc(&self.history[MAX_HISTORY - 1], word);
    }
};

fn markStemmed(entry: DictEntry) DictEntry {
    var out = entry;
    out.was_stemmed = true;
    return out;
}

fn normalizeWord(raw: []const u8, out: []u8) []const u8 {
    var s: usize = 0;
    var e: usize = raw.len;
    while (s < e and !std.ascii.isAlphabetic(raw[s])) : (s += 1) {}
    while (e > s and !std.ascii.isAlphabetic(raw[e - 1])) : (e -= 1) {}
    const n = @min(e - s, out.len);
    for (0..n) |i| {
        out[i] = std.ascii.toLower(raw[s + i]);
    }
    return out[0..n];
}

fn computePopupRect(anchor_x: u16, anchor_y: u16, vp_w: u16, vp_h: u16) os.Rect {
    const pw: u16 = @min(vp_w -| 48, 640);
    const ph: u16 = @min(vp_h -| 48, 220);
    if (pw == 0 or ph == 0) return os.Rect.init(0, 0, 0, 0);

    const half_w: u16 = pw / 2;
    const raw_x: u16 = if (anchor_x > half_w) anchor_x - half_w else 24;
    const max_x: u16 = @max(vp_w -| (pw +| 24), 24);
    const x: u16 = std.math.clamp(raw_x, 24, max_x);

    const max_y: u16 = vp_h -| (ph +| 24);
    const raw_y: u16 = if (anchor_y > ph +| 40)
        anchor_y - (ph +| 24)
    else
        anchor_y +| 28;
    const y: u16 = @min(raw_y, max_y);

    return os.Rect.init(x, y, pw, ph);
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

fn copyTrunc(dst: []u8, src: []const u8) u8 {
    const n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

test "dict_popup exact lookup, stemming, punctuation strip, history, and external backend" {
    var popup = DictPopup.init(null);

    // Punctuation + uppercase normalization -> exact hit.
    try std.testing.expect(popup.openForWord("\"Solitude,\"", 500, 600, 1072, 1448));
    try std.testing.expect(popup.visible);
    try std.testing.expectEqualStrings("solitude", popup.entry.headword());
    try std.testing.expect(!popup.entry.was_stemmed);

    // Stemmed inflections: "monsters" -> "monster", "wandering" -> "wander", "resolved" -> "resolve".
    try std.testing.expect(popup.openForWord("Monsters!", 500, 600, 1072, 1448));
    try std.testing.expectEqualStrings("monster", popup.entry.headword());
    try std.testing.expect(popup.entry.was_stemmed);

    try std.testing.expect(popup.openForWord("resolving", 500, 600, 1072, 1448));
    try std.testing.expectEqualStrings("resolve", popup.entry.headword());
    try std.testing.expect(popup.entry.was_stemmed);

    // History back steps through "monsters" -> "solitude".
    try std.testing.expect(popup.historyBack());
    try std.testing.expectEqualStrings("monster", popup.entry.headword());
    try std.testing.expect(popup.historyBack());
    try std.testing.expectEqualStrings("solitude", popup.entry.headword());

    // Miss returns graceful not-found state.
    try std.testing.expect(!popup.openForWord("qwertyxyz", 100, 100, 1072, 1448));
    try std.testing.expect(popup.visible);
    try std.testing.expect(!popup.entry.found);

    // External backend overrides built-in lexicon.
    const MockDict = struct {
        fn lookup(_: *anyopaque, word: []const u8) ?DictEntry {
            if (std.mem.eql(u8, word, "melange")) {
                return DictEntry.fromSlices("melange", .noun, "The geriatric spice of Arrakis.", false);
            }
            return null;
        }
    };
    var dummy: u8 = 0;
    popup.setBackend(.{ .ctx = &dummy, .lookup_fn = MockDict.lookup });
    try std.testing.expect(popup.openForWord("melange", 200, 1200, 1072, 1448));
    try std.testing.expectEqualStrings("melange", popup.entry.headword());

    // Tap outside dismisses popup.
    try std.testing.expect(popup.handleTap(1, 1));
    try std.testing.expect(!popup.visible);
}

test "dict_popup renders cleanly inside 1072x1448 fw_os.Canvas without OOB draws" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb);

    var dirty = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var canvas = os.Canvas{
        .pixels = fb,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dirty,
    };
    canvas.clear(os.WHITE);

    var popup = DictPopup.init(null);
    _ = popup.openForWord("glacier", 980, 1380, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT);
    try std.testing.expect(@as(u32, popup.bounds.x) + @as(u32, popup.bounds.w) <= os.DISPLAY_WIDTH);
    try std.testing.expect(@as(u32, popup.bounds.y) + @as(u32, popup.bounds.h) <= os.DISPLAY_HEIGHT);
    try std.testing.expect(popup.render(&canvas, false));
}
