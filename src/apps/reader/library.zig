//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Book shelf, grid/list layout, collections, sorting/filtering, reading
//! progress tracking, and pluggable full-text search integration contract
//! aligned with `packages/fw_library`. Pure freestanding zero-heap Zig.

const std = @import("std");

pub const MAX_BOOKS: usize = 128;
pub const MAX_COLLECTIONS: usize = 32;
pub const MAX_TITLE_LEN: usize = 96;
pub const MAX_AUTHOR_LEN: usize = 64;
pub const MAX_SERIES_LEN: usize = 64;
pub const MAX_PATH_LEN: usize = 128;
pub const MAX_COLLECTION_NAME_LEN: usize = 32;
pub const MAX_SNIPPET_LEN: usize = 96;

pub const LibraryError = error{
    LibraryFull,
    CollectionsFull,
    BookNotFound,
    CollectionNotFound,
    DuplicateBookId,
    DuplicateCollectionName,
    InvalidName,
};

pub const BookFormat = enum(u8) {
    epub = 0,
    cbz = 1,
    cbr = 2,
    manga = 3,
    longstrip = 4,
    pdf = 5,
    txt = 6,

    pub fn badge(self: BookFormat) []const u8 {
        return switch (self) {
            .epub => "EPUB",
            .cbz => "CBZ",
            .cbr => "CBR",
            .manga => "MANGA",
            .longstrip => "STRIP",
            .pdf => "PDF",
            .txt => "TXT",
        };
    }

    pub fn isImageBased(self: BookFormat) bool {
        return switch (self) {
            .cbz, .cbr, .manga, .longstrip => true,
            else => false,
        };
    }

    pub fn defaultRtl(self: BookFormat) bool {
        return self == .manga;
    }
};

pub const ViewMode = enum(u8) {
    grid = 0,
    list = 1,
};

pub const SortKey = enum(u8) {
    recent = 0,
    title_asc = 1,
    title_desc = 2,
    author_asc = 3,
    progress_desc = 4,
    added_desc = 5,
    size_desc = 6,
};

pub const ReadStatus = enum(u8) {
    unread = 0,
    reading = 1,
    finished = 2,
};

pub const FilterMode = union(enum) {
    all,
    unread,
    reading,
    finished,
    format: BookFormat,
    collection: u5,
};

pub const Collection = struct {
    id: u5 = 0,
    active: bool = false,
    name_buf: [MAX_COLLECTION_NAME_LEN]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn name(self: *const Collection) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const BookEntry = struct {
    id: u32 = 0,
    title_buf: [MAX_TITLE_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_AUTHOR_LEN]u8 = @splat(0),
    author_len: u8 = 0,
    series_buf: [MAX_SERIES_LEN]u8 = @splat(0),
    series_len: u8 = 0,
    series_index: u16 = 0,
    path_buf: [MAX_PATH_LEN]u8 = @splat(0),
    path_len: u8 = 0,
    format: BookFormat = .epub,
    file_size_bytes: u64 = 0,
    total_pages: u32 = 1,
    current_page: u32 = 0,
    progress_permille: u16 = 0,
    last_opened_ts: u64 = 0,
    added_ts: u64 = 0,
    collection_mask: u32 = 0,
    rtl_override: ?bool = null,
    content_hash: [16]u8 = @splat(0),

    pub fn title(self: *const BookEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const BookEntry) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn series(self: *const BookEntry) []const u8 {
        return self.series_buf[0..self.series_len];
    }

    pub fn path(self: *const BookEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn progressPercent(self: *const BookEntry) u8 {
        const clamped: u16 = @min(self.progress_permille, 1000);
        return @intCast(clamped / 10);
    }

    pub fn readStatus(self: *const BookEntry) ReadStatus {
        if (self.progress_permille == 0 and self.current_page == 0) return .unread;
        if (self.progress_permille >= 995) return .finished;
        return .reading;
    }

    pub fn inCollection(self: *const BookEntry, collection_id: u5) bool {
        return (self.collection_mask & (@as(u32, 1) << collection_id)) != 0;
    }

    pub fn effectiveRtl(self: *const BookEntry, settings_rtl_default: bool) bool {
        if (self.rtl_override) |ov| return ov;
        if (self.format.defaultRtl()) return true;
        return settings_rtl_default;
    }
};

pub const BookInput = struct {
    id: u32,
    title: []const u8,
    author: []const u8 = "Unknown",
    series: []const u8 = "",
    series_index: u16 = 0,
    path: []const u8 = "",
    format: BookFormat = .epub,
    file_size_bytes: u64 = 0,
    total_pages: u32 = 1,
    added_ts: u64 = 0,
    rtl_override: ?bool = null,
    content_hash: [16]u8 = @splat(0),
};

pub const SearchHit = struct {
    book_id: u32 = 0,
    chapter: u16 = 0,
    page: u32 = 0,
    byte_offset: u32 = 0,
    score: u16 = 0,
    from_full_text: bool = false,
    snippet_buf: [MAX_SNIPPET_LEN]u8 = @splat(0),
    snippet_len: u8 = 0,

    pub fn snippet(self: *const SearchHit) []const u8 {
        return self.snippet_buf[0..self.snippet_len];
    }
};

/// Integration contract for plugging `packages/fw_library` `SearchIndex` into the shelf.
pub const FullTextSearchProvider = struct {
    ctx: *anyopaque,
    query_fn: *const fn (ctx: *anyopaque, query: []const u8, out: []SearchHit) usize,

    pub fn query(self: FullTextSearchProvider, q: []const u8, out: []SearchHit) usize {
        return self.query_fn(self.ctx, q, out);
    }
};

pub const LayoutMetrics = struct {
    columns: u8,
    rows_per_page: u8,
    items_per_page: u16,
    cell_width_px: u16,
    cell_height_px: u16,
};

pub const LibraryShelf = struct {
    books: [MAX_BOOKS]BookEntry = @splat(.{}),
    book_count: usize = 0,
    collections: [MAX_COLLECTIONS]Collection = @splat(.{}),
    view_mode: ViewMode = .grid,
    grid_columns: u8 = 3,
    sort_key: SortKey = .recent,
    filter: FilterMode = .all,
    page_index: usize = 0,
    selected_index: usize = 0,
    search_provider: ?FullTextSearchProvider = null,

    pub fn init() LibraryShelf {
        return .{};
    }

    pub fn attachSearchProvider(self: *LibraryShelf, provider: ?FullTextSearchProvider) void {
        self.search_provider = provider;
    }

    pub fn addBook(self: *LibraryShelf, input: BookInput) LibraryError!*BookEntry {
        if (self.findBookIndex(input.id) != null) return error.DuplicateBookId;
        if (self.book_count >= MAX_BOOKS) return error.LibraryFull;

        var entry = BookEntry{
            .id = input.id,
            .series_index = input.series_index,
            .format = input.format,
            .file_size_bytes = input.file_size_bytes,
            .total_pages = @max(input.total_pages, 1),
            .added_ts = input.added_ts,
            .rtl_override = input.rtl_override,
            .content_hash = input.content_hash,
        };
        entry.title_len = copyTrunc(&entry.title_buf, input.title);
        entry.author_len = copyTrunc(&entry.author_buf, input.author);
        entry.series_len = copyTrunc(&entry.series_buf, input.series);
        entry.path_len = copyTrunc(&entry.path_buf, input.path);

        self.books[self.book_count] = entry;
        const slot = &self.books[self.book_count];
        self.book_count += 1;
        return slot;
    }

    pub fn removeBook(self: *LibraryShelf, book_id: u32) LibraryError!void {
        const idx = self.findBookIndex(book_id) orelse return error.BookNotFound;
        var i = idx;
        while (i + 1 < self.book_count) : (i += 1) {
            self.books[i] = self.books[i + 1];
        }
        self.book_count -= 1;
        self.books[self.book_count] = .{};
        if (self.book_count == 0) {
            self.selected_index = 0;
            self.page_index = 0;
        } else if (self.selected_index >= self.book_count) {
            self.selected_index = self.book_count - 1;
        }
    }

    pub fn findBook(self: *const LibraryShelf, book_id: u32) ?*const BookEntry {
        const idx = self.findBookIndex(book_id) orelse return null;
        return &self.books[idx];
    }

    pub fn findBookMut(self: *LibraryShelf, book_id: u32) ?*BookEntry {
        const idx = self.findBookIndex(book_id) orelse return null;
        return &self.books[idx];
    }

    pub fn updateProgress(
        self: *LibraryShelf,
        book_id: u32,
        current_page: u32,
        total_pages: u32,
        opened_ts: u64,
    ) LibraryError!u16 {
        const book = self.findBookMut(book_id) orelse return error.BookNotFound;
        const denom = @max(total_pages, 1);
        book.total_pages = denom;
        book.current_page = @min(current_page, denom - 1);
        book.last_opened_ts = opened_ts;

        const permille: u16 = if (denom <= 1)
            1000
        else
            @intCast(@min(((@as(u64, book.current_page) + 1) * 1000) / @as(u64, denom), 1000));
        book.progress_permille = permille;
        return permille;
    }

    pub fn createCollection(self: *LibraryShelf, col_name: []const u8) LibraryError!u5 {
        const trimmed = std.mem.trim(u8, col_name, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidName;
        for (self.collections) |c| {
            if (c.active and asciiEqlIgnoreCase(c.name(), trimmed)) {
                return error.DuplicateCollectionName;
            }
        }
        for (&self.collections, 0..) |*c, idx| {
            if (!c.active) {
                const id: u5 = @intCast(idx);
                c.* = .{ .id = id, .active = true };
                c.name_len = copyTrunc(&c.name_buf, trimmed);
                return id;
            }
        }
        return error.CollectionsFull;
    }

    pub fn deleteCollection(self: *LibraryShelf, collection_id: u5) LibraryError!void {
        if (!self.collections[collection_id].active) return error.CollectionNotFound;
        self.collections[collection_id] = .{};
        const clear_mask = ~(@as(u32, 1) << collection_id);
        for (self.books[0..self.book_count]) |*b| {
            b.collection_mask &= clear_mask;
        }
        switch (self.filter) {
            .collection => |cid| {
                if (cid == collection_id) self.filter = .all;
            },
            else => {},
        }
    }

    pub fn assignToCollection(self: *LibraryShelf, book_id: u32, collection_id: u5, member: bool) LibraryError!void {
        if (!self.collections[collection_id].active) return error.CollectionNotFound;
        const book = self.findBookMut(book_id) orelse return error.BookNotFound;
        const bit: u32 = @as(u32, 1) << collection_id;
        if (member) {
            book.collection_mask |= bit;
        } else {
            book.collection_mask &= ~bit;
        }
    }

    pub fn setViewMode(self: *LibraryShelf, mode: ViewMode) void {
        self.view_mode = mode;
        self.page_index = 0;
    }

    pub fn setSortKey(self: *LibraryShelf, key: SortKey) void {
        self.sort_key = key;
        self.page_index = 0;
    }

    pub fn setFilter(self: *LibraryShelf, filter: FilterMode) void {
        self.filter = filter;
        self.page_index = 0;
        self.selected_index = 0;
    }

    pub fn layoutMetrics(self: *const LibraryShelf, viewport_w: u16, viewport_h: u16) LayoutMetrics {
        if (self.view_mode == .list) {
            const row_h: u16 = 112;
            const rows: u8 = @intCast(std.math.clamp(viewport_h / row_h, 1, 255));
            return .{
                .columns = 1,
                .rows_per_page = rows,
                .items_per_page = rows,
                .cell_width_px = viewport_w,
                .cell_height_px = row_h,
            };
        }
        const cols: u8 = std.math.clamp(self.grid_columns, 2, 4);
        const cell_w: u16 = @max(viewport_w / cols, 1);
        const raw_h: u32 = (@as(u32, cell_w) * 145) / 100;
        const cell_h: u16 = @intCast(@min(raw_h, @as(u32, viewport_h)));
        const rows: u8 = @intCast(std.math.clamp(viewport_h / @max(cell_h, 1), 1, 255));
        return .{
            .columns = cols,
            .rows_per_page = rows,
            .items_per_page = @as(u16, cols) * @as(u16, rows),
            .cell_width_px = cell_w,
            .cell_height_px = cell_h,
        };
    }

    /// Populates `out_indices` with indices into `self.books` matching the
    /// active filter and optional metadata query, sorted by `self.sort_key`.
    pub fn queryShelf(self: *const LibraryShelf, text_filter: []const u8, out_indices: []usize) usize {
        var count: usize = 0;
        const trimmed = std.mem.trim(u8, text_filter, " \t\r\n");

        for (0..self.book_count) |idx| {
            const b = &self.books[idx];
            if (!matchesFilter(b, self.filter)) continue;
            if (trimmed.len > 0 and !matchesMetadata(b, trimmed)) continue;
            if (count < out_indices.len) {
                out_indices[count] = idx;
                count += 1;
            }
        }

        sortIndices(self, out_indices[0..count]);
        return count;
    }

    /// Runs full-text search via attached `fw_library` provider (if any) and
    /// supplements with metadata matches (title/author/series) without duplicates.
    pub fn searchAll(self: *const LibraryShelf, q: []const u8, out_hits: []SearchHit) usize {
        const trimmed = std.mem.trim(u8, q, " \t\r\n");
        if (trimmed.len == 0 or out_hits.len == 0) return 0;

        var count: usize = 0;
        if (self.search_provider) |prov| {
            count = @min(prov.query(trimmed, out_hits), out_hits.len);
        }

        for (0..self.book_count) |idx| {
            if (count >= out_hits.len) break;
            const b = &self.books[idx];
            if (!matchesMetadata(b, trimmed)) continue;
            if (hasHitForBook(out_hits[0..count], b.id)) continue;

            var hit = SearchHit{
                .book_id = b.id,
                .chapter = 0,
                .page = b.current_page,
                .score = 100,
                .from_full_text = false,
            };
            hit.snippet_len = copyTrunc(&hit.snippet_buf, b.title());
            out_hits[count] = hit;
            count += 1;
        }
        return count;
    }

    fn findBookIndex(self: *const LibraryShelf, book_id: u32) ?usize {
        for (0..self.book_count) |i| {
            if (self.books[i].id == book_id) return i;
        }
        return null;
    }
};

fn matchesFilter(b: *const BookEntry, filter: FilterMode) bool {
    return switch (filter) {
        .all => true,
        .unread => b.readStatus() == .unread,
        .reading => b.readStatus() == .reading,
        .finished => b.readStatus() == .finished,
        .format => |fmt| b.format == fmt,
        .collection => |cid| b.inCollection(cid),
    };
}

fn matchesMetadata(b: *const BookEntry, needle: []const u8) bool {
    return containsIgnoreCase(b.title(), needle) or
        containsIgnoreCase(b.author(), needle) or
        containsIgnoreCase(b.series(), needle);
}

fn hasHitForBook(hits: []const SearchHit, book_id: u32) bool {
    for (hits) |h| {
        if (h.book_id == book_id) return true;
    }
    return false;
}

fn sortIndices(shelf: *const LibraryShelf, indices: []usize) void {
    var i: usize = 1;
    while (i < indices.len) : (i += 1) {
        const key_idx = indices[i];
        var j: usize = i;
        while (j > 0 and comesBefore(shelf, key_idx, indices[j - 1])) : (j -= 1) {
            indices[j] = indices[j - 1];
        }
        indices[j] = key_idx;
    }
}

fn comesBefore(shelf: *const LibraryShelf, a_idx: usize, b_idx: usize) bool {
    const a = &shelf.books[a_idx];
    const b = &shelf.books[b_idx];
    return switch (shelf.sort_key) {
        .recent => if (a.last_opened_ts != b.last_opened_ts)
            a.last_opened_ts > b.last_opened_ts
        else
            a.added_ts > b.added_ts,
        .title_asc => compareIgnoreCase(a.title(), b.title()) == .lt,
        .title_desc => compareIgnoreCase(a.title(), b.title()) == .gt,
        .author_asc => blk: {
            const cmp = compareIgnoreCase(a.author(), b.author());
            break :blk if (cmp != .eq) cmp == .lt else compareIgnoreCase(a.title(), b.title()) == .lt;
        },
        .progress_desc => if (a.progress_permille != b.progress_permille)
            a.progress_permille > b.progress_permille
        else
            compareIgnoreCase(a.title(), b.title()) == .lt,
        .added_desc => a.added_ts > b.added_ts,
        .size_desc => a.file_size_bytes > b.file_size_bytes,
    };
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

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn compareIgnoreCase(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const la = std.ascii.toLower(a[i]);
        const lb = std.ascii.toLower(b[i]);
        if (la < lb) return .lt;
        if (la > lb) return .gt;
    }
    return std.math.order(a.len, b.len);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (asciiEqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "library shelf filtering, collections, and sorting" {
    var shelf = LibraryShelf.init();
    _ = try shelf.addBook(.{
        .id = 1,
        .title = "Dune",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 400,
        .added_ts = 100,
        .file_size_bytes = 900_000,
    });
    _ = try shelf.addBook(.{
        .id = 2,
        .title = "Akira Vol 1",
        .author = "Katsuhiro Otomo",
        .series = "Akira",
        .series_index = 1,
        .format = .manga,
        .total_pages = 360,
        .added_ts = 200,
        .file_size_bytes = 120_000_000,
    });
    _ = try shelf.addBook(.{
        .id = 3,
        .title = "A Wizard of Earthsea",
        .author = "Ursula K. Le Guin",
        .format = .epub,
        .total_pages = 200,
        .added_ts = 150,
        .file_size_bytes = 500_000,
    });

    const p1 = try shelf.updateProgress(1, 199, 400, 500);
    try std.testing.expectEqual(@as(u16, 500), p1);
    try std.testing.expectEqual(@as(u8, 50), shelf.findBook(1).?.progressPercent());
    try std.testing.expectEqual(ReadStatus.reading, shelf.findBook(1).?.readStatus());

    _ = try shelf.updateProgress(3, 199, 200, 450);
    try std.testing.expectEqual(ReadStatus.finished, shelf.findBook(3).?.readStatus());

    var out: [16]usize = undefined;
    var n = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u32, 1), shelf.books[out[0]].id);
    try std.testing.expectEqual(@as(u32, 3), shelf.books[out[1]].id);
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[2]].id);

    shelf.setSortKey(.title_asc);
    n = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(u32, 3), shelf.books[out[0]].id);
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[1]].id);
    try std.testing.expectEqual(@as(u32, 1), shelf.books[out[2]].id);

    const scifi = try shelf.createCollection("Sci-Fi");
    try shelf.assignToCollection(1, scifi, true);
    try shelf.assignToCollection(2, scifi, true);
    shelf.setFilter(.{ .collection = scifi });
    n = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(usize, 2), n);

    shelf.setFilter(.{ .format = .manga });
    n = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[0]].id);
    try std.testing.expect(shelf.books[out[0]].effectiveRtl(false));

    shelf.setFilter(.{ .collection = scifi });
    try shelf.deleteCollection(scifi);
    try std.testing.expectEqual(FilterMode.all, shelf.filter);
}

test "library full-text search contract merges provider hits with metadata" {
    const MockFts = struct {
        fn query(_: *anyopaque, q: []const u8, out: []SearchHit) usize {
            if (!containsIgnoreCase("spice melange", q)) return 0;
            if (out.len == 0) return 0;
            var hit = SearchHit{
                .book_id = 10,
                .chapter = 3,
                .page = 42,
                .byte_offset = 1024,
                .score = 950,
                .from_full_text = true,
            };
            hit.snippet_len = copyTrunc(&hit.snippet_buf, "He who controls the spice...");
            out[0] = hit;
            return 1;
        }
    };

    var shelf = LibraryShelf.init();
    _ = try shelf.addBook(.{ .id = 10, .title = "Dune", .author = "Frank Herbert" });
    _ = try shelf.addBook(.{ .id = 11, .title = "Spice Trade History", .author = "A. Historian" });

    var dummy: u8 = 0;
    shelf.attachSearchProvider(.{ .ctx = &dummy, .query_fn = MockFts.query });

    var hits: [8]SearchHit = undefined;
    const count = shelf.searchAll("spice", &hits);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(hits[0].from_full_text);
    try std.testing.expectEqual(@as(u32, 10), hits[0].book_id);
    try std.testing.expectEqual(@as(u32, 42), hits[0].page);
    try std.testing.expect(!hits[1].from_full_text);
    try std.testing.expectEqual(@as(u32, 11), hits[1].book_id);
}

test "library grid and list view layout metrics" {
    var shelf = LibraryShelf.init();
    shelf.setViewMode(.grid);
    shelf.grid_columns = 3;
    const grid = shelf.layoutMetrics(1072, 1280);
    try std.testing.expectEqual(@as(u8, 3), grid.columns);
    try std.testing.expect(grid.items_per_page >= 6);

    shelf.setViewMode(.list);
    const list = shelf.layoutMetrics(1072, 1280);
    try std.testing.expectEqual(@as(u8, 1), list.columns);
    try std.testing.expectEqual(@as(u16, 1072), list.cell_width_px);
    try std.testing.expect(list.rows_per_page >= 10);
}

test "library edge cases: duplicates, removal, text filter, and all sort keys" {
    var shelf = LibraryShelf.init();
    _ = try shelf.addBook(.{ .id = 1, .title = "Beta", .author = "Zed", .added_ts = 10, .file_size_bytes = 200, .total_pages = 100 });
    try std.testing.expectError(error.DuplicateBookId, shelf.addBook(.{ .id = 1, .title = "Dup" }));
    _ = try shelf.addBook(.{ .id = 2, .title = "Alpha", .author = "Amy", .added_ts = 30, .file_size_bytes = 500, .total_pages = 100 });
    _ = try shelf.addBook(.{ .id = 3, .title = "Gamma", .author = "Bob", .added_ts = 20, .file_size_bytes = 100, .total_pages = 100 });

    _ = try shelf.updateProgress(1, 49, 100, 100);
    _ = try shelf.updateProgress(3, 99, 100, 200);

    var out: [8]usize = undefined;
    shelf.setSortKey(.title_desc);
    try std.testing.expectEqual(@as(usize, 3), shelf.queryShelf("", &out));
    try std.testing.expectEqual(@as(u32, 3), shelf.books[out[0]].id);

    shelf.setSortKey(.author_asc);
    _ = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[0]].id);

    shelf.setSortKey(.progress_desc);
    _ = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(u32, 3), shelf.books[out[0]].id);

    shelf.setSortKey(.added_desc);
    _ = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[0]].id);

    shelf.setSortKey(.size_desc);
    _ = shelf.queryShelf("", &out);
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[0]].id);

    // Status filters and text filter
    shelf.setFilter(.unread);
    try std.testing.expectEqual(@as(usize, 1), shelf.queryShelf("", &out));
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[0]].id);

    shelf.setFilter(.all);
    try std.testing.expectEqual(@as(usize, 1), shelf.queryShelf("amy", &out));
    try std.testing.expectEqual(@as(u32, 2), shelf.books[out[0]].id);

    // Collection error cases
    try std.testing.expectError(error.InvalidName, shelf.createCollection("   "));
    _ = try shelf.createCollection("Favorites");
    try std.testing.expectError(error.DuplicateCollectionName, shelf.createCollection("favorites"));

    // Removal
    try shelf.removeBook(2);
    try std.testing.expectEqual(@as(usize, 2), shelf.book_count);
    try std.testing.expectError(error.BookNotFound, shelf.removeBook(2));
}
