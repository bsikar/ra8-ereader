//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding zero-heap bridge wiring the imported `packages/fw_library`
//! full-text `SearchIndex` and `packages/fw_reader` `dict_trie.Dictionary`
//! into `LibraryShelf.FullTextSearchProvider` and `DictPopup.DictBackend`.

const std = @import("std");
const fw_library = @import("fw_library");
const fw_reader = @import("fw_reader");
const library = @import("library.zig");
const dict_popup = @import("dict_popup.zig");

/// Adapts a caller-owned `fw_library.SearchIndex` + `TextSource` + `QueryScratch`
/// into the `LibraryShelf.FullTextSearchProvider` vtable with zero heap allocation.
pub const LibrarySearchAdapter = struct {
    index: *const fw_library.SearchIndex,
    text_source: fw_library.TextSource,
    scratch: *fw_library.QueryScratch,

    pub fn provider(self: *LibrarySearchAdapter) library.FullTextSearchProvider {
        return .{
            .ctx = self,
            .query_fn = queryImpl,
        };
    }

    fn queryImpl(ctx: *anyopaque, q: []const u8, out: []library.SearchHit) usize {
        const self: *LibrarySearchAdapter = @ptrCast(@alignCast(ctx));
        if (out.len == 0) return 0;
        var raw_hits: [32]fw_library.SearchHit = undefined;
        const limit = @min(out.len, raw_hits.len);
        const summary = fw_library.search(
            self.index,
            self.text_source,
            q,
            .{ .mode = .all_terms },
            self.scratch,
            raw_hits[0..limit],
        ) catch return 0;

        const n = @min(summary.hits_found, limit);
        for (0..n) |i| {
            const h = raw_hits[i];
            out[i] = .{
                .book_id = h.book_id,
                .chapter = h.chapter_idx,
                .page = h.page_idx,
                .byte_offset = h.page_offset,
                .score = h.score,
                .from_full_text = true,
            };
        }
        return n;
    }
};

/// Adapts a `fw_reader.dict_trie.Dictionary` (`RAD1` prefix trie) into the
/// `DictPopup.DictBackend` vtable with zero heap allocation.
pub const ReaderDictAdapter = struct {
    dict: *const fw_reader.dict_trie.Dictionary,

    pub fn backend(self: *ReaderDictAdapter) dict_popup.DictBackend {
        return .{
            .ctx = self,
            .lookup_fn = lookupImpl,
        };
    }

    fn mapPos(pos: fw_reader.dict_trie.PartOfSpeech) dict_popup.PartOfSpeech {
        return switch (pos) {
            .noun => .noun,
            .verb => .verb,
            .adjective => .adjective,
            .adverb => .adverb,
            else => .unknown,
        };
    }

    fn lookupImpl(ctx: *anyopaque, normalized_word: []const u8) ?dict_popup.DictEntry {
        const self: *ReaderDictAdapter = @ptrCast(@alignCast(ctx));
        var def: fw_reader.dict_trie.Definition = .{};
        if (!self.dict.lookupTap(normalized_word, &def)) return null;
        const matched = normalized_word[0..@min(def.matched_len, normalized_word.len)];
        const head = if (matched.len > 0) matched else normalized_word;
        return dict_popup.DictEntry.fromSlices(head, mapPos(def.pos), def.gloss, def.matched_len != normalized_word.len);
    }
};

test "LibrarySearchAdapter bridges fw_library.SearchIndex to LibraryShelf" {
    var backing: [16 * 1024]u8 = @splat(0xFF);
    var st = fw_library.SliceStorage.initErased(&backing, 4096);
    var idx = try fw_library.SearchIndex.format(st.storage());
    var ws: fw_library.CompactWorkspace = .{};
    ws.reset();

    const text = "Renesas Cortex-M85 embedded reader full text search engine.";
    _ = try idx.addPage(&ws, 7, 1, 3, 0, 0, text);
    try idx.flushWorkspace(&ws);

    const src = fw_library.SliceTextSource{ .data = text };
    var scratch: fw_library.QueryScratch = .{};
    var adapter = LibrarySearchAdapter{
        .index = &idx,
        .text_source = src.textSource(),
        .scratch = &scratch,
    };

    var shelf = library.LibraryShelf{};
    shelf.attachSearchProvider(adapter.provider());

    var hits: [8]library.SearchHit = undefined;
    const count = shelf.searchAll("embedded", &hits);
    try std.testing.expect(count >= 1);
    try std.testing.expectEqual(@as(u32, 7), hits[0].book_id);
    try std.testing.expect(hits[0].from_full_text);
}

test "ReaderDictAdapter bridges fw_reader built-in RAD1 dictionary to DictPopup" {
    var blob: [8192]u8 = @splat(0);
    const len = try fw_reader.dict_builtin.buildBuiltinEnglish(&blob);
    const en_dict = try fw_reader.dict_trie.Dictionary.open(blob[0..len]);
    var adapter = ReaderDictAdapter{ .dict = &en_dict };
    const entry = adapter.backend().lookup("libraries") orelse return error.TestUnexpectedResult;
    try std.testing.expect(entry.found);
    try std.testing.expect(entry.headword().len > 0);
    try std.testing.expect(entry.definition().len > 0);
}
