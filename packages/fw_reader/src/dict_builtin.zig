//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Compact built-in StarDict-style English and JMdict-style Japanese seed
//! dictionary tables for tests, host benchmarks, and freestanding verification.
//! Tag: [Ring 2 / App Lib] {World: NS}

const std = @import("std");
const dt = @import("dict_trie.zig");

pub const DictEntry = dt.DictEntry;
pub const Dictionary = dt.Dictionary;
pub const DictError = dt.DictError;

/// Built-in StarDict-style English vocabulary subset (32 entries).
pub const en_entries = [_]DictEntry{
    .{ .headword = "algorithm", .reading = "/al-go-rithm/", .pos = .noun, .freq_rank = 320, .gloss = "a finite sequence of rigorous instructions" },
    .{ .headword = "algorithmic", .reading = "/al-go-rith-mik/", .pos = .adjective, .freq_rank = 610, .gloss = "relating to or using an algorithm" },
    .{ .headword = "annotation", .reading = "/an-o-tay-shun/", .pos = .noun, .freq_rank = 490, .gloss = "a note or highlight added to a book" },
    .{ .headword = "architecture", .reading = "/ar-ki-tek-cher/", .pos = .noun, .freq_rank = 240, .gloss = "the conceptual structure of a system" },
    .{ .headword = "archive", .reading = "/ar-kyv/", .pos = .noun, .freq_rank = 290, .gloss = "a collection of packaged files or records" },
    .{ .headword = "bookmark", .reading = "/buk-mark/", .pos = .noun, .freq_rank = 380, .gloss = "a saved position inside a document" },
    .{ .headword = "cache", .reading = "/kash/", .pos = .noun, .freq_rank = 260, .gloss = "a fast bounded store of recently used data" },
    .{ .headword = "chapter", .reading = "/chap-ter/", .pos = .noun, .freq_rank = 140, .gloss = "a main division of a book" },
    .{ .headword = "cortex", .reading = "/kor-teks/", .pos = .noun, .freq_rank = 540, .gloss = "outer layer or Arm Cortex processor core" },
    .{ .headword = "dictionary", .reading = "/dik-shu-ner-i/", .pos = .noun, .freq_rank = 210, .gloss = "a reference list of words with definitions" },
    .{ .headword = "document", .reading = "/dok-yu-ment/", .pos = .noun, .freq_rank = 120, .gloss = "a written or illustrated work" },
    .{ .headword = "ephemeral", .reading = "/i-fem-er-al/", .pos = .adjective, .freq_rank = 420, .gloss = "lasting for a very short time" },
    .{ .headword = "filter", .reading = "/fil-ter/", .pos = .noun, .freq_rank = 230, .gloss = "a stream decoder or signal stage" },
    .{ .headword = "firmware", .reading = "/ferm-wer/", .pos = .noun, .freq_rank = 310, .gloss = "embedded software stored in non-volatile memory" },
    .{ .headword = "glyph", .reading = "/glif/", .pos = .noun, .freq_rank = 580, .gloss = "a visual representation of a character" },
    .{ .headword = "hyphenation", .reading = "/hy-fe-nay-shun/", .pos = .noun, .freq_rank = 690, .gloss = "breaking words across lines with hyphens" },
    .{ .headword = "justification", .reading = "/jus-ti-fi-kay-shun/", .pos = .noun, .freq_rank = 410, .gloss = "aligning text cleanly to both margins" },
    .{ .headword = "kerning", .reading = "/ker-ning/", .pos = .noun, .freq_rank = 730, .gloss = "spacing adjustment between adjacent glyph pairs" },
    .{ .headword = "layer", .reading = "/lay-er/", .pos = .noun, .freq_rank = 190, .gloss = "a separated foreground or background plane" },
    .{ .headword = "library", .reading = "/lai-brer-i/", .pos = .noun, .freq_rank = 180, .gloss = "a curated collection of books or modules" },
    .{ .headword = "margin", .reading = "/mar-jin/", .pos = .noun, .freq_rank = 250, .gloss = "the blank border surrounding page content" },
    .{ .headword = "page", .reading = "/payj/", .pos = .noun, .freq_rank = 80, .gloss = "one side of a leaf in a publication" },
    .{ .headword = "parse", .reading = "/pars/", .pos = .verb, .freq_rank = 340, .gloss = "analyze structured text or binary bytes" },
    .{ .headword = "read", .reading = "/ri:d/", .pos = .verb, .freq_rank = 45, .gloss = "look at and comprehend written text" },
    .{ .headword = "reader", .reading = "/ri:-der/", .pos = .noun, .freq_rank = 200, .gloss = "a person or device for reading publications" },
    .{ .headword = "render", .reading = "/ren-der/", .pos = .verb, .freq_rank = 270, .gloss = "rasterize document elements into pixels" },
    .{ .headword = "scan", .reading = "/skan/", .pos = .verb, .freq_rank = 285, .gloss = "digitize printed pages into raster images" },
    .{ .headword = "stream", .reading = "/stri:m/", .pos = .noun, .freq_rank = 175, .gloss = "a sequential flow of encoded bytes" },
    .{ .headword = "text", .reading = "/tekst/", .pos = .noun, .freq_rank = 95, .gloss = "written words forming a body of content" },
    .{ .headword = "tile", .reading = "/tyl/", .pos = .noun, .freq_rank = 360, .gloss = "a rectangular sub-region of a rendered page" },
    .{ .headword = "typography", .reading = "/ty-pog-ra-fi/", .pos = .noun, .freq_rank = 510, .gloss = "the art and technique of arranging type" },
    .{ .headword = "vector", .reading = "/vek-ter/", .pos = .noun, .freq_rank = 305, .gloss = "resolution-independent geometric path data" },
    .{ .headword = "wavelet", .reading = "/wayv-let/", .pos = .noun, .freq_rank = 780, .gloss = "localized oscillatory basis function used in IW44" },
    .{ .headword = "write", .reading = "/ryt/", .pos = .verb, .freq_rank = 60, .gloss = "record characters onto a medium" },
};

/// Built-in JMdict-style Japanese vocabulary subset (24 entries).
pub const ja_entries = [_]DictEntry{
    .{ .headword = "\xe6\x9c\xac", .reading = "\xe3\x81\xbb\xe3\x82\x93", .pos = .noun, .freq_rank = 15, .gloss = "book; volume" },
    .{ .headword = "\xe8\xaa\xad\xe6\x9b\xb8", .reading = "\xe3\x81\xa9\xe3\x81\x8f\xe3\x81\x97\xe3\x82\x87", .pos = .noun, .freq_rank = 120, .gloss = "reading (books)" },
    .{ .headword = "\xe5\x9b\xb3\xe6\x9b\xb8\xe9\xa4\xa8", .reading = "\xe3\x81\xa8\xe3\x81\x97\xe3\x82\x87\xe3\x81\x8b\xe3\x82\x93", .pos = .noun, .freq_rank = 145, .gloss = "library" },
    .{ .headword = "\xe6\x96\x87\xe5\xad\xa6", .reading = "\xe3\x81\xb6\xe3\x82\x93\xe3\x81\x8c\xe3\x81\x8f", .pos = .noun, .freq_rank = 170, .gloss = "literature" },
    .{ .headword = "\xe5\xb0\x8f\xe8\xaa\xac", .reading = "\xe3\x81\x97\xe3\x82\x87\xe3\x81\x86\xe3\x81\x9b\xe3\x81\xa4", .pos = .noun, .freq_rank = 130, .gloss = "novel; story" },
    .{ .headword = "\xe6\xbc\xab\xe7\x94\xbb", .reading = "\xe3\x81\xbe\xe3\x82\x93\xe3\x81\x8c", .pos = .noun, .freq_rank = 110, .gloss = "manga; comic" },
    .{ .headword = "\xe8\xbe\x9e\xe6\x9b\xb8", .reading = "\xe3\x81\x98\xe3\x81\x97\xe3\x82\x87", .pos = .noun, .freq_rank = 160, .gloss = "dictionary" },
    .{ .headword = "\xe7\xb8\xa6\xe6\x9b\xb8\xe3\x81\x8d", .reading = "\xe3\x81\x9f\xe3\x81\xa6\xe3\x81\x8c\xe3\x81\x8d", .pos = .noun, .freq_rank = 420, .gloss = "vertical writing (vertical-rl)" },
    .{ .headword = "\xe6\x8c\xaf\xe3\x82\x8a\xe4\xbb\xae\xe5\x90\x8d", .reading = "\xe3\x81\xb5\xe3\x82\x8a\xe3\x81\x8c\xe3\x81\xaa", .pos = .noun, .freq_rank = 460, .gloss = "furigana; ruby reading aid" },
    .{ .headword = "\xe7\xa6\x81\xe5\x89\x87\xe5\x87\xa6\xe7\x90\x86", .reading = "\xe3\x81\x8d\xe3\x82\x93\xe3\x81\x9d\xe3\x81\x8f\xe3\x81\x97\xe3\x82\x87\xe3\x82\x8a", .pos = .noun, .freq_rank = 680, .gloss = "kinsoku shori line-breaking rules" },
    .{ .headword = "\xe6\x97\xa5\xe6\x9c\xac", .reading = "\xe3\x81\xab\xe3\x81\xbb\xe3\x82\x93", .pos = .noun, .freq_rank = 20, .gloss = "Japan" },
    .{ .headword = "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", .reading = "\xe3\x81\xab\xe3\x81\xbb\xe3\x82\x93\xe3\x81\x94", .pos = .noun, .freq_rank = 65, .gloss = "Japanese language" },
    .{ .headword = "\xe6\x96\x87\xe5\xad\x97", .reading = "\xe3\x82\x82\xe3\x81\x98", .pos = .noun, .freq_rank = 95, .gloss = "character; letter; glyph" },
    .{ .headword = "\xe6\xbc\xa2\xe5\xad\x97", .reading = "\xe3\x81\x8b\xe3\x82\x93\xe3\x81\x98", .pos = .noun, .freq_rank = 105, .gloss = "kanji; Chinese characters" },
    .{ .headword = "\xe9\xa0\x81", .reading = "\xe3\x83\x9a\xe3\x83\xbc\xe3\x82\xb8", .pos = .noun, .freq_rank = 180, .gloss = "page" },
    .{ .headword = "\xe7\xab\xa0", .reading = "\xe3\x81\x97\xe3\x82\x87\xe3\x81\x86", .pos = .noun, .freq_rank = 190, .gloss = "chapter; section" },
    .{ .headword = "\xe6\xa0\x9e", .reading = "\xe3\x81\x97\xe3\x81\x8a\xe3\x82\x8a", .pos = .noun, .freq_rank = 380, .gloss = "bookmark" },
    .{ .headword = "\xe8\xaa\xad\xe3\x82\x80", .reading = "\xe3\x82\x88\xe3\x82\x80", .pos = .verb, .freq_rank = 85, .gloss = "to read" },
    .{ .headword = "\xe6\x9b\xb8\xe3\x81\x8f", .reading = "\xe3\x81\x8b\xe3\x81\x8f", .pos = .verb, .freq_rank = 75, .gloss = "to write" },
    .{ .headword = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", .reading = "\xe3\x81\x9f\xe3\x81\xb9\xe3\x82\x8b", .pos = .verb, .freq_rank = 90, .gloss = "to eat" },
    .{ .headword = "\xe8\xa6\x8b\xe3\x82\x8b", .reading = "\xe3\x81\xbf\xe3\x82\x8b", .pos = .verb, .freq_rank = 50, .gloss = "to see; to look at" },
    .{ .headword = "\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", .reading = "\xe3\x81\x86\xe3\x81\xa4\xe3\x81\x8f\xe3\x81\x97\xe3\x81\x84", .pos = .adjective, .freq_rank = 140, .gloss = "beautiful" },
    .{ .headword = "\xe9\x80\x9f\xe3\x81\x84", .reading = "\xe3\x81\xaf\xe3\x82\x84\xe3\x81\x84", .pos = .adjective, .freq_rank = 155, .gloss = "fast; quick" },
    .{ .headword = "\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d", .reading = "\xe3\x81\xa7\xe3\x82\x93\xe3\x81\x97\xe3\x81\x97\xe3\x82\x87\xe3\x81\x9b\xe3\x81\x8d", .pos = .noun, .freq_rank = 340, .gloss = "e-book; electronic publication" },
};

/// Build the built-in English `RAD1` image into `out_blob`.
pub fn buildBuiltinEnglish(out_blob: []u8) DictError!usize {
    var builder: dt.TrieBuilder(256, 4096) = .{};
    return builder.build(.en, true, &en_entries, out_blob);
}

/// Build the built-in Japanese `RAD1` image into `out_blob`.
pub fn buildBuiltinJapanese(out_blob: []u8) DictError!usize {
    var builder: dt.TrieBuilder(256, 4096) = .{};
    return builder.build(.ja, false, &ja_entries, out_blob);
}

test "buildBuiltinEnglish and buildBuiltinJapanese open and resolve entries" {
    var en_blob: [8192]u8 = @splat(0);
    const en_len = try buildBuiltinEnglish(&en_blob);
    const en_dict = try Dictionary.open(en_blob[0..en_len]);

    var ja_blob: [8192]u8 = @splat(0);
    const ja_len = try buildBuiltinJapanese(&ja_blob);
    const ja_dict = try Dictionary.open(ja_blob[0..ja_len]);

    var def: dt.Definition = .{};
    try std.testing.expect(en_dict.lookupTap("Typography!", &def));
    try std.testing.expectEqualStrings("the art and technique of arranging type", def.gloss);

    try std.testing.expect(ja_dict.lookupTap("\xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d\xe3\x82\x92\xe8\xaa\xad\xe3\x82\x80", &def));
    try std.testing.expectEqualStrings("\xe3\x81\xa7\xe3\x82\x93\xe3\x81\x97\xe3\x81\x97\xe3\x82\x87\xe3\x81\x9b\xe3\x81\x8d", def.reading);
}
