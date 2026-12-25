//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap ZIP central directory parser and RFC 1951 raw DEFLATE
//! (stored, fixed Huffman, and dynamic Huffman) entry reader with IEEE CRC-32
//! integrity verification. Freestanding Cortex-M85 compatible.

const std = @import("std");
const epub_mod = @import("epub_adapter.zig");

pub const MAX_ZIP_ENTRIES: usize = 128;
pub const MAX_ENTRY_NAME_LEN: usize = 128;
pub const MAX_UNCOMPRESSED_ENTRY_BYTES: u32 = 8 * 1024 * 1024;
pub const MAX_COMPRESSION_RATIO: u64 = 100;
pub const ZIP_BOMB_RATIO_THRESHOLD_BYTES: u32 = 64 * 1024;
pub const MAX_DEFLATE_BLOCKS: usize = 4096;

const EOCD_SIG: u32 = 0x0605_4b50;
const CDH_SIG: u32 = 0x0201_4b50;
const LFH_SIG: u32 = 0x0403_4b50;
const MAX_BITS: usize = 15;

pub const ZipError = error{
    InvalidArchive,
    TruncatedArchive,
    ArchiveEntriesFull,
    EntryNotFound,
    UnsupportedMethod,
    OutputBufferTooSmall,
    SizeMismatch,
    CrcMismatch,
    InvalidDeflateStream,
    InvalidHuffmanTree,
    InvalidBackReference,
    ZipBombDetected,
    UnsafePath,
};

/// Returns true iff `path` is a safe relative ZIP archive path (no empty path,
/// no leading `/`, no `\`, no control/NUL bytes, and no `..` traversal segment).
pub fn isSafeZipPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var seg_start: usize = 0;
    for (path, 0..) |c, idx| {
        if (c == '\\' or c == 0 or c < 0x20 or c == 0x7F) return false;
        if (c == '/') {
            const seg = path[seg_start..idx];
            if (std.mem.eql(u8, seg, "..")) return false;
            seg_start = idx + 1;
        }
    }
    const tail = path[seg_start..];
    if (std.mem.eql(u8, tail, "..")) return false;
    return true;
}

pub const CompressionMethod = enum(u16) {
    stored = 0,
    deflate = 8,
    _,
};

pub const ZipEntry = struct {
    name_buf: [MAX_ENTRY_NAME_LEN]u8 = @splat(0),
    name_len: u16 = 0,
    method: CompressionMethod = .stored,
    crc32: u32 = 0,
    compressed_size: u32 = 0,
    uncompressed_size: u32 = 0,
    local_header_offset: u32 = 0,

    pub fn name(self: *const ZipEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn isDirectory(self: *const ZipEntry) bool {
        return self.name_len > 0 and self.name_buf[self.name_len - 1] == '/';
    }
};

pub const ZipArchive = struct {
    entries: [MAX_ZIP_ENTRIES]ZipEntry = @splat(.{}),
    entry_count: usize = 0,
    central_dir_offset: u32 = 0,
    central_dir_size: u32 = 0,
    total_file_count: u32 = 0,
    truncated_entries: bool = false,

    /// Parses the ZIP End-of-Central-Directory and Central Directory headers.
    pub fn parse(data: []const u8) ZipError!ZipArchive {
        const eocd = try locateEocd(data);
        const total_entries: usize = readU16Le(data, eocd + 10);
        const cd_size: u32 = readU32Le(data, eocd + 12);
        const cd_offset: u32 = readU32Le(data, eocd + 16);

        if (@as(u64, cd_offset) + @as(u64, cd_size) > @as(u64, eocd)) {
            return error.TruncatedArchive;
        }

        var archive = ZipArchive{
            .central_dir_offset = cd_offset,
            .central_dir_size = cd_size,
        };

        var cur: u64 = cd_offset;
        const cd_end: u64 = @as(u64, cd_offset) + @as(u64, cd_size);
        var seen: usize = 0;

        while (cur < cd_end and seen < total_entries) : (seen += 1) {
            if (cur + 46 > cd_end) return error.TruncatedArchive;
            const cur_idx: usize = @intCast(cur);
            if (readU32Le(data, cur_idx) != CDH_SIG) return error.InvalidArchive;

            const method_raw = readU16Le(data, cur_idx + 10);
            const crc = readU32Le(data, cur_idx + 16);
            const comp_sz = readU32Le(data, cur_idx + 20);
            const uncomp_sz = readU32Le(data, cur_idx + 24);
            const name_len: u64 = readU16Le(data, cur_idx + 28);
            const extra_len: u64 = readU16Le(data, cur_idx + 30);
            const comment_len: u64 = readU16Le(data, cur_idx + 32);
            const lfh_off = readU32Le(data, cur_idx + 42);

            const rec_end: u64 = cur + 46 + name_len + extra_len + comment_len;
            if (rec_end > cd_end) return error.TruncatedArchive;

            const name_start: usize = cur_idx + 46;
            const name_slice = data[name_start .. name_start + @as(usize, @intCast(name_len))];
            cur = rec_end;

            if (!isSafeZipPath(name_slice)) return error.UnsafePath;

            // Skip explicit directory records so bounded slot capacity stays available for files.
            if (name_slice.len > 0 and name_slice[name_slice.len - 1] == '/') continue;
            archive.total_file_count += 1;
            if (archive.entry_count >= MAX_ZIP_ENTRIES) {
                archive.truncated_entries = true;
                continue;
            }

            var entry = ZipEntry{
                .method = @fromBackingInt(@intCast(method_raw)),
                .crc32 = crc,
                .compressed_size = comp_sz,
                .uncompressed_size = uncomp_sz,
                .local_header_offset = lfh_off,
            };
            if (name_slice.len > MAX_ENTRY_NAME_LEN) {
                archive.truncated_entries = true;
            }
            const copy_n = @min(name_slice.len, MAX_ENTRY_NAME_LEN);
            @memcpy(entry.name_buf[0..copy_n], name_slice[0..copy_n]);
            entry.name_len = @intCast(copy_n);
            archive.entries[archive.entry_count] = entry;
            archive.entry_count += 1;
        }

        return archive;
    }

    pub fn findEntry(self: *const ZipArchive, target_name: []const u8) ?*const ZipEntry {
        for (0..self.entry_count) |i| {
            if (std.mem.eql(u8, self.entries[i].name(), target_name)) {
                return &self.entries[i];
            }
        }
        return null;
    }

    /// Reads and decompresses `entry` into `out_buf`, verifying exact size and IEEE CRC-32.
    pub fn readEntry(
        self: *const ZipArchive,
        archive_bytes: []const u8,
        entry: *const ZipEntry,
        out_buf: []u8,
    ) ZipError![]const u8 {
        _ = self;
        if (entry.uncompressed_size > MAX_UNCOMPRESSED_ENTRY_BYTES) {
            return error.ZipBombDetected;
        }
        if (entry.method == .deflate and entry.uncompressed_size > 0) {
            if (entry.compressed_size == 0) return error.ZipBombDetected;
            if (entry.uncompressed_size > ZIP_BOMB_RATIO_THRESHOLD_BYTES and
                @as(u64, entry.uncompressed_size) > @as(u64, entry.compressed_size) * MAX_COMPRESSION_RATIO)
            {
                return error.ZipBombDetected;
            }
        }

        const archive_len: u64 = archive_bytes.len;
        const lfh_off: u64 = entry.local_header_offset;
        if (lfh_off + 30 > archive_len) return error.TruncatedArchive;
        const lfh_idx: usize = @intCast(lfh_off);
        if (readU32Le(archive_bytes, lfh_idx) != LFH_SIG) return error.InvalidArchive;

        const name_len: u64 = readU16Le(archive_bytes, lfh_idx + 26);
        const extra_len: u64 = readU16Le(archive_bytes, lfh_idx + 28);
        const data_start_u64: u64 = lfh_off + 30 + name_len + extra_len;
        const comp_end_u64: u64 = data_start_u64 + @as(u64, entry.compressed_size);
        if (comp_end_u64 > archive_len) return error.TruncatedArchive;

        if (@as(u64, entry.uncompressed_size) > @as(u64, out_buf.len)) return error.OutputBufferTooSmall;
        const data_start: usize = @intCast(data_start_u64);
        const comp_end: usize = @intCast(comp_end_u64);
        const payload = archive_bytes[data_start..comp_end];

        const out_len: usize = switch (entry.method) {
            .stored => blk: {
                if (payload.len != entry.uncompressed_size) return error.SizeMismatch;
                @memcpy(out_buf[0..payload.len], payload);
                break :blk payload.len;
            },
            .deflate => try inflateRaw(payload, out_buf[0..entry.uncompressed_size]),
            else => return error.UnsupportedMethod,
        };

        if (out_len != entry.uncompressed_size) return error.SizeMismatch;
        const actual_crc = ieeeCrc32(out_buf[0..out_len]);
        if (actual_crc != entry.crc32) return error.CrcMismatch;
        return out_buf[0..out_len];
    }

    pub fn readEntryByName(
        self: *const ZipArchive,
        archive_bytes: []const u8,
        entry_name: []const u8,
        out_buf: []u8,
    ) ZipError![]const u8 {
        if (self.findEntry(entry_name)) |entry| {
            return self.readEntry(archive_bytes, entry, out_buf);
        }
        if (self.truncated_entries) {
            return readEntryByNameStreaming(archive_bytes, entry_name, out_buf);
        }
        return error.EntryNotFound;
    }
};

pub const CentralDirSummary = struct {
    central_dir_offset: u32 = 0,
    central_dir_size: u32 = 0,
    total_records: u32 = 0,
    file_count: u32 = 0,
};

/// Inspects the ZIP EOCD and Central Directory in O(1) RAM (no entry array cap).
pub fn inspectCentralDir(data: []const u8) ZipError!CentralDirSummary {
    const eocd = try locateEocd(data);
    const total_entries: usize = readU16Le(data, eocd + 10);
    const cd_size: u32 = readU32Le(data, eocd + 12);
    const cd_offset: u32 = readU32Le(data, eocd + 16);
    if (@as(u64, cd_offset) + @as(u64, cd_size) > @as(u64, eocd)) return error.TruncatedArchive;

    var cur: u64 = cd_offset;
    const cd_end: u64 = @as(u64, cd_offset) + @as(u64, cd_size);
    var seen: u32 = 0;
    var files: u32 = 0;

    while (cur < cd_end and seen < total_entries) : (seen += 1) {
        if (cur + 46 > cd_end) return error.TruncatedArchive;
        const cur_idx: usize = @intCast(cur);
        if (readU32Le(data, cur_idx) != CDH_SIG) return error.InvalidArchive;
        const name_len: u64 = readU16Le(data, cur_idx + 28);
        const extra_len: u64 = readU16Le(data, cur_idx + 30);
        const comment_len: u64 = readU16Le(data, cur_idx + 32);
        const rec_end: u64 = cur + 46 + name_len + extra_len + comment_len;
        if (rec_end > cd_end) return error.TruncatedArchive;
        const name_slice = data[cur_idx + 46 .. cur_idx + 46 + @as(usize, @intCast(name_len))];
        if (!isSafeZipPath(name_slice)) return error.UnsafePath;
        if (name_slice.len == 0 or name_slice[name_slice.len - 1] != '/') files += 1;
        cur = rec_end;
    }

    return .{
        .central_dir_offset = cd_offset,
        .central_dir_size = cd_size,
        .total_records = seen,
        .file_count = files,
    };
}

/// Scans the ZIP Central Directory in O(1) RAM to locate a single entry by exact path.
pub fn findEntryStreaming(data: []const u8, target_name: []const u8) ZipError!ZipEntry {
    if (!isSafeZipPath(target_name)) return error.UnsafePath;
    const eocd = try locateEocd(data);
    const total_entries: usize = readU16Le(data, eocd + 10);
    const cd_size: u32 = readU32Le(data, eocd + 12);
    const cd_offset: u32 = readU32Le(data, eocd + 16);
    if (@as(u64, cd_offset) + @as(u64, cd_size) > @as(u64, eocd)) return error.TruncatedArchive;

    var cur: u64 = cd_offset;
    const cd_end: u64 = @as(u64, cd_offset) + @as(u64, cd_size);
    var seen: usize = 0;
    while (cur < cd_end and seen < total_entries) : (seen += 1) {
        if (cur + 46 > cd_end) return error.TruncatedArchive;
        const cur_idx: usize = @intCast(cur);
        if (readU32Le(data, cur_idx) != CDH_SIG) return error.InvalidArchive;

        const method_raw = readU16Le(data, cur_idx + 10);
        const crc = readU32Le(data, cur_idx + 16);
        const comp_sz = readU32Le(data, cur_idx + 20);
        const uncomp_sz = readU32Le(data, cur_idx + 24);
        const name_len: u64 = readU16Le(data, cur_idx + 28);
        const extra_len: u64 = readU16Le(data, cur_idx + 30);
        const comment_len: u64 = readU16Le(data, cur_idx + 32);
        const lfh_off = readU32Le(data, cur_idx + 42);
        const rec_end: u64 = cur + 46 + name_len + extra_len + comment_len;
        if (rec_end > cd_end) return error.TruncatedArchive;

        const name_slice = data[cur_idx + 46 .. cur_idx + 46 + @as(usize, @intCast(name_len))];
        if (std.mem.eql(u8, name_slice, target_name)) {
            var entry = ZipEntry{
                .method = @fromBackingInt(@intCast(method_raw)),
                .crc32 = crc,
                .compressed_size = comp_sz,
                .uncompressed_size = uncomp_sz,
                .local_header_offset = lfh_off,
            };
            const copy_n = @min(name_slice.len, MAX_ENTRY_NAME_LEN);
            @memcpy(entry.name_buf[0..copy_n], name_slice[0..copy_n]);
            entry.name_len = @intCast(copy_n);
            return entry;
        }
        cur = rec_end;
    }
    return error.EntryNotFound;
}

/// Reads and verifies an entry by path without allocating or storing a full entry table.
pub fn readEntryByNameStreaming(
    archive_bytes: []const u8,
    entry_name: []const u8,
    out_buf: []u8,
) ZipError![]const u8 {
    const entry = try findEntryStreaming(archive_bytes, entry_name);
    var dummy = ZipArchive{};
    return dummy.readEntry(archive_bytes, &entry, out_buf);
}

fn locateEocd(data: []const u8) ZipError!usize {
    if (data.len < 22) return error.TruncatedArchive;
    const max_search: usize = @min(data.len, 22 + 65535);
    const search_start: usize = data.len - max_search;
    var pos: usize = data.len - 22;
    while (true) {
        if (readU32Le(data, pos) == EOCD_SIG) {
            const comment_len = readU16Le(data, pos + 20);
            if (data.len - pos - 22 == comment_len) return pos;
        }
        if (pos == search_start) break;
        pos -= 1;
    }
    return error.InvalidArchive;
}

/// Extracts the OPF `full-path` from EPUB `META-INF/container.xml`, rejecting traversal paths.
pub fn extractContainerRootfile(container_xml: []const u8) ?[]const u8 {
    const key = "full-path=\"";
    if (std.mem.indexOf(u8, container_xml, key)) |pos| {
        const s = pos + key.len;
        const e = std.mem.indexOfScalar(u8, container_xml[s..], '"') orelse return null;
        const candidate = container_xml[s .. s + e];
        return if (isSafeZipPath(candidate)) candidate else null;
    }
    const key_sq = "full-path='";
    if (std.mem.indexOf(u8, container_xml, key_sq)) |pos| {
        const s = pos + key_sq.len;
        const e = std.mem.indexOfScalar(u8, container_xml[s..], '\'') orelse return null;
        const candidate = container_xml[s .. s + e];
        return if (isSafeZipPath(candidate)) candidate else null;
    }
    return null;
}

/// Joins an OPF directory prefix (e.g. `epub/content.opf` -> `epub/`) with a relative href.
pub fn resolveOpfHref(opf_path: []const u8, href: []const u8, out: []u8) ?[]const u8 {
    if (!isSafeZipPath(href)) return null;
    const dir_end: usize = if (std.mem.lastIndexOfScalar(u8, opf_path, '/')) |slash| slash + 1 else 0;
    const prefix = opf_path[0..dir_end];
    if (href.len > out.len or prefix.len > out.len - href.len) return null;
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len .. prefix.len + href.len], href);
    const joined = out[0 .. prefix.len + href.len];
    return if (isSafeZipPath(joined)) joined else null;
}

/// Pure-Zig zero-heap RFC 1951 raw DEFLATE decompressor.
pub fn inflateRaw(src: []const u8, out: []u8) ZipError!usize {
    var br = BitReader{ .src = src };
    var out_pos: usize = 0;
    var block_count: usize = 0;

    while (true) {
        block_count += 1;
        if (block_count > MAX_DEFLATE_BLOCKS) return error.ZipBombDetected;
        const bfinal = try br.readBits(1);
        const btype = try br.readBits(2);

        switch (btype) {
            0 => {
                br.alignToByte();
                const len = try br.readU16Le();
                const nlen = try br.readU16Le();
                if (len != ~nlen) return error.InvalidDeflateStream;
                if (br.byte_pos > src.len or len > src.len - br.byte_pos) return error.InvalidDeflateStream;
                if (out_pos > out.len or len > out.len - out_pos) return error.OutputBufferTooSmall;
                @memcpy(out[out_pos .. out_pos + len], src[br.byte_pos .. br.byte_pos + len]);
                br.byte_pos += len;
                out_pos += len;
            },
            1 => {
                var lit_lens: [288]u8 = undefined;
                for (0..144) |i| lit_lens[i] = 8;
                for (144..256) |i| lit_lens[i] = 9;
                for (256..280) |i| lit_lens[i] = 7;
                for (280..288) |i| lit_lens[i] = 8;
                var dist_lens: [32]u8 = @splat(5);

                var lit_tree: HuffmanTree(288) = .{};
                var dist_tree: HuffmanTree(32) = .{};
                try lit_tree.build(&lit_lens);
                try dist_tree.build(&dist_lens);
                out_pos = try decodeHuffmanBlock(&br, &lit_tree, &dist_tree, out, out_pos);
            },
            2 => {
                const hlit: usize = (try br.readBits(5)) + 257;
                const hdist: usize = (try br.readBits(5)) + 1;
                const hclen: usize = (try br.readBits(4)) + 4;
                if (hlit > 286 or hdist > 30) return error.InvalidDeflateStream;

                const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
                var cl_lens: [19]u8 = @splat(0);
                for (0..hclen) |i| {
                    cl_lens[order[i]] = @intCast(try br.readBits(3));
                }
                var cl_tree: HuffmanTree(19) = .{};
                try cl_tree.build(&cl_lens);

                var lengths: [286 + 30]u8 = @splat(0);
                const total = hlit + hdist;
                var idx: usize = 0;
                while (idx < total) {
                    const sym = try cl_tree.decode(&br);
                    if (sym < 16) {
                        lengths[idx] = @intCast(sym);
                        idx += 1;
                    } else if (sym == 16) {
                        if (idx == 0) return error.InvalidHuffmanTree;
                        const rep: usize = 3 + (try br.readBits(2));
                        if (rep > total - idx) return error.InvalidHuffmanTree;
                        const prev = lengths[idx - 1];
                        @memset(lengths[idx .. idx + rep], prev);
                        idx += rep;
                    } else if (sym == 17) {
                        const rep: usize = 3 + (try br.readBits(3));
                        if (rep > total - idx) return error.InvalidHuffmanTree;
                        @memset(lengths[idx .. idx + rep], 0);
                        idx += rep;
                    } else if (sym == 18) {
                        const rep: usize = 11 + (try br.readBits(7));
                        if (rep > total - idx) return error.InvalidHuffmanTree;
                        @memset(lengths[idx .. idx + rep], 0);
                        idx += rep;
                    } else {
                        return error.InvalidHuffmanTree;
                    }
                }

                if (lengths[256] == 0) return error.InvalidHuffmanTree;
                var lit_tree: HuffmanTree(288) = .{};
                var dist_tree: HuffmanTree(32) = .{};
                try lit_tree.build(lengths[0..hlit]);
                try dist_tree.build(lengths[hlit .. hlit + hdist]);
                out_pos = try decodeHuffmanBlock(&br, &lit_tree, &dist_tree, out, out_pos);
            },
            else => return error.InvalidDeflateStream,
        }

        if (bfinal != 0) break;
    }

    return out_pos;
}

const BitReader = struct {
    src: []const u8,
    byte_pos: usize = 0,
    bit_buf: u64 = 0,
    bit_count: u6 = 0,

    fn readBits(self: *BitReader, count: u5) ZipError!u32 {
        if (count == 0) return 0;
        while (self.bit_count < count) {
            if (self.byte_pos >= self.src.len) return error.InvalidDeflateStream;
            self.bit_buf |= @as(u64, self.src[self.byte_pos]) << self.bit_count;
            self.byte_pos += 1;
            self.bit_count += 8;
        }
        const mask: u64 = (@as(u64, 1) << count) - 1;
        const val: u32 = @intCast(self.bit_buf & mask);
        self.bit_buf >>= count;
        self.bit_count -= count;
        return val;
    }

    fn alignToByte(self: *BitReader) void {
        const drop: u6 = self.bit_count & 7;
        if (drop > 0) {
            self.bit_buf >>= drop;
            self.bit_count -= drop;
        }
        // Rewind any whole buffered bytes back into byte_pos.
        while (self.bit_count >= 8) {
            self.byte_pos -|= 1;
            self.bit_count -= 8;
        }
        self.bit_buf = 0;
        self.bit_count = 0;
    }

    fn readU16Le(self: *BitReader) ZipError!u16 {
        if (self.byte_pos > self.src.len or self.src.len - self.byte_pos < 2) return error.InvalidDeflateStream;
        const v = std.mem.readInt(u16, self.src[self.byte_pos..][0..2], .little);
        self.byte_pos += 2;
        return v;
    }
};

fn HuffmanTree(comptime MAX_SYMS: usize) type {
    return struct {
        counts: [MAX_BITS + 1]u16 = @splat(0),
        symbols: [MAX_SYMS]u16 = @splat(0),

        const Self = @This();

        fn build(self: *Self, lengths: []const u8) ZipError!void {
            self.counts = @splat(0);
            for (lengths) |l| {
                if (l > MAX_BITS) return error.InvalidHuffmanTree;
                self.counts[l] += 1;
            }
            if (self.counts[0] == lengths.len) return;

            var left: i32 = 1;
            for (1..MAX_BITS + 1) |bits| {
                left <<= 1;
                left -= @as(i32, self.counts[bits]);
                if (left < 0) return error.InvalidHuffmanTree;
            }

            var offsets: [MAX_BITS + 1]u16 = @splat(0);
            var sum: u16 = 0;
            for (1..MAX_BITS + 1) |bits| {
                offsets[bits] = sum;
                sum += self.counts[bits];
            }

            for (lengths, 0..) |l, sym| {
                if (l != 0) {
                    self.symbols[offsets[l]] = @intCast(sym);
                    offsets[l] += 1;
                }
            }
        }

        fn decode(self: *const Self, br: *BitReader) ZipError!u16 {
            var code: i32 = 0;
            var first: i32 = 0;
            var index: usize = 0;
            for (1..MAX_BITS + 1) |bits| {
                code |= @intCast(try br.readBits(1));
                const count: i32 = self.counts[bits];
                if (code - count < first) {
                    const slot: usize = index + @as(usize, @intCast(code - first));
                    if (slot >= MAX_SYMS) return error.InvalidHuffmanTree;
                    return self.symbols[slot];
                }
                index += @as(usize, @intCast(count));
                first += count;
                first <<= 1;
                code <<= 1;
            }
            return error.InvalidHuffmanTree;
        }
    };
}

fn decodeHuffmanBlock(
    br: *BitReader,
    lit_tree: *const HuffmanTree(288),
    dist_tree: *const HuffmanTree(32),
    out: []u8,
    start_pos: usize,
) ZipError!usize {
    const len_base = [29]u16{
        3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
        31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    };
    const len_extra = [29]u5{
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
        2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    };
    const dist_base = [30]u16{
        1,    2,    3,    4,    5,    7,    9,    13,    17,    25,
        33,   49,   65,   97,   129,  193,  257,  385,   513,   769,
        1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    };
    const dist_extra = [30]u5{
        0, 0, 0,  0,  1,  1,  2,  2,  3,  3,
        4, 4, 5,  5,  6,  6,  7,  7,  8,  8,
        9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    };

    var out_pos = start_pos;
    while (true) {
        const sym = try lit_tree.decode(br);
        if (sym < 256) {
            if (out_pos >= out.len) return error.OutputBufferTooSmall;
            out[out_pos] = @intCast(sym);
            out_pos += 1;
        } else if (sym == 256) {
            break;
        } else {
            if (sym > 285) return error.InvalidDeflateStream;
            const li: usize = sym - 257;
            const match_len: usize = @as(usize, len_base[li]) + @as(usize, @intCast(try br.readBits(len_extra[li])));

            const dsym = try dist_tree.decode(br);
            if (dsym >= 30) return error.InvalidDeflateStream;
            const dist: usize = @as(usize, dist_base[dsym]) + @as(usize, @intCast(try br.readBits(dist_extra[dsym])));
            if (dist == 0 or dist > out_pos) return error.InvalidBackReference;
            if (out_pos > out.len or match_len > out.len - out_pos) return error.OutputBufferTooSmall;

            for (0..match_len) |_| {
                out[out_pos] = out[out_pos - dist];
                out_pos += 1;
            }
        }
    }
    return out_pos;
}

fn readU16Le(data: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, data[off..][0..2], .little);
}

fn readU32Le(data: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, data[off..][0..4], .little);
}

pub fn ieeeCrc32(bytes: []const u8) u32 {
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

test "zip_reader parses and inflates real Project Gutenberg EPUBs from content/library" {
    const cases = [_]struct {
        path: []const u8,
        expected_title_substr: []const u8,
    }{
        .{ .path = "content/library/A Doll's House - Henrik Ibsen.epub", .expected_title_substr = "Doll" },
        .{ .path = "content/library/Frankenstein - Mary Shelley.epub", .expected_title_substr = "Frankenstein" },
        .{ .path = "content/library/Dracula - Bram Stoker.epub", .expected_title_substr = "Dracula" },
    };

    const scratch = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(scratch);

    for (cases) |tc| {
        const raw = try std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            tc.path,
            std.testing.allocator,
            .limited(4 * 1024 * 1024),
        );
        defer std.testing.allocator.free(raw);

        const archive = try ZipArchive.parse(raw);
        try std.testing.expect(archive.entry_count >= 5);

        // 1. STORED entry: mimetype
        var mime_buf: [64]u8 = undefined;
        const mime = try archive.readEntryByName(raw, "mimetype", &mime_buf);
        try std.testing.expectEqualStrings("application/epub+zip", mime);

        // 2. DEFLATE entry: META-INF/container.xml
        var cont_buf: [1024]u8 = undefined;
        const cont_xml = try archive.readEntryByName(raw, "META-INF/container.xml", &cont_buf);
        const opf_path = extractContainerRootfile(cont_xml) orelse return error.TestUnexpectedResult;

        // 3. DEFLATE entry: OPF package + epub_adapter.parseOpf
        const opf_xml = try archive.readEntryByName(raw, opf_path, scratch);
        const pkg = try epub_mod.parseOpf(opf_xml);
        try std.testing.expect(std.mem.indexOf(u8, pkg.title(), tc.expected_title_substr) != null);
        try std.testing.expect(pkg.spine_count >= 3);

        // 4. Inflate a real chapter XHTML from spine and reflow it cleanly!
        var ch_path_buf: [160]u8 = undefined;
        const ch_path = resolveOpfHref(opf_path, pkg.spine[0].href(), &ch_path_buf) orelse return error.TestUnexpectedResult;
        const ch_xhtml = try archive.readEntryByName(raw, ch_path, scratch);
        try std.testing.expect(ch_xhtml.len > 64);

        const page_idx = epub_mod.indexChapterPages(ch_xhtml, 0, .{});
        try std.testing.expect(page_idx.page_count >= 1);
    }
}

test "zip_reader stored/deflate edge cases and adversarial rejection" {
    // Stored DEFLATE block (BTYPE=0): bfinal=1, btype=0, len=5, nlen=~5, "hello"
    const stored_block = [_]u8{ 0x01, 0x05, 0x00, 0xFA, 0xFF, 'h', 'e', 'l', 'l', 'o' };
    var out: [16]u8 = undefined;
    const n = try inflateRaw(&stored_block, &out);
    try std.testing.expectEqualStrings("hello", out[0..n]);

    // Bad NLEN rejected
    const bad_nlen = [_]u8{ 0x01, 0x05, 0x00, 0x00, 0x00, 'h', 'e', 'l', 'l', 'o' };
    try std.testing.expectError(error.InvalidDeflateStream, inflateRaw(&bad_nlen, &out));

    // Reserved BTYPE=3 rejected
    const bad_btype = [_]u8{0x07};
    try std.testing.expectError(error.InvalidDeflateStream, inflateRaw(&bad_btype, &out));

    // Output buffer too small rejected
    var tiny: [2]u8 = undefined;
    try std.testing.expectError(error.OutputBufferTooSmall, inflateRaw(&stored_block, &tiny));

    // Truncated/invalid ZIP archives rejected cleanly
    try std.testing.expectError(error.TruncatedArchive, ZipArchive.parse("PK\x05\x06"));
    const junk: [64]u8 = @splat(0xAA);
    try std.testing.expectError(error.InvalidArchive, ZipArchive.parse(&junk));
}

test "zip_reader fault injection: corrupt archives, traversal paths, crc/size mismatch, and invalid deflate" {
    // Truncated and signature-less archives.
    try std.testing.expectError(error.TruncatedArchive, ZipArchive.parse("short"));
    const zeros: [32]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArchive, ZipArchive.parse(&zeros));

    // Unsafe path rejection matrix.
    try std.testing.expect(!isSafeZipPath(""));
    try std.testing.expect(!isSafeZipPath("/etc/passwd"));
    try std.testing.expect(!isSafeZipPath("../escape.txt"));
    try std.testing.expect(!isSafeZipPath("dir/../escape.txt"));
    try std.testing.expect(!isSafeZipPath("dir\\win.txt"));
    try std.testing.expect(!isSafeZipPath("bad\x00name.txt"));
    try std.testing.expect(!isSafeZipPath("ctrl\x1fname.txt"));
    try std.testing.expect(isSafeZipPath("OEBPS/ch01.xhtml"));

    // OPF href resolution guards against traversal and undersized buffer.
    var small_out: [8]u8 = undefined;
    try std.testing.expect(resolveOpfHref("OEBPS/content.opf", "../evil.xhtml", &small_out) == null);
    try std.testing.expect(resolveOpfHref("OEBPS/content.opf", "chapter01.xhtml", &small_out) == null);

    // Build a valid stored single-entry ZIP and inject faults into it.
    const long_name_arr = ("a/").* ++ @as([130]u8, @splat('x')) ++ (".txt").*;
    const long_name: []const u8 = &long_name_arr;
    const body = "hello";
    const crc = ieeeCrc32(body);
    var zip_buf: [512]u8 = @splat(0);
    var pos: usize = 0;
    // Local file header
    std.mem.writeInt(u32, zip_buf[pos..][0..4], LFH_SIG, .little);
    std.mem.writeInt(u16, zip_buf[pos + 8 ..][0..2], 0, .little);
    std.mem.writeInt(u32, zip_buf[pos + 14 ..][0..4], crc, .little);
    std.mem.writeInt(u32, zip_buf[pos + 18 ..][0..4], body.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 22 ..][0..4], body.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 26 ..][0..2], long_name.len, .little);
    @memcpy(zip_buf[pos + 30 .. pos + 30 + long_name.len], long_name);
    @memcpy(zip_buf[pos + 30 + long_name.len .. pos + 30 + long_name.len + body.len], body);
    const cd_off: u32 = @intCast(30 + long_name.len + body.len);
    pos = cd_off;
    // Central directory header
    std.mem.writeInt(u32, zip_buf[pos..][0..4], CDH_SIG, .little);
    std.mem.writeInt(u16, zip_buf[pos + 10 ..][0..2], 0, .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], crc, .little);
    std.mem.writeInt(u32, zip_buf[pos + 20 ..][0..4], body.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 24 ..][0..4], body.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 28 ..][0..2], long_name.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 42 ..][0..4], 0, .little);
    @memcpy(zip_buf[pos + 46 .. pos + 46 + long_name.len], long_name);
    const cd_size: u32 = @intCast(46 + long_name.len);
    pos += cd_size;
    // EOCD
    std.mem.writeInt(u32, zip_buf[pos..][0..4], EOCD_SIG, .little);
    std.mem.writeInt(u16, zip_buf[pos + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, zip_buf[pos + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, zip_buf[pos + 12 ..][0..4], cd_size, .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], cd_off, .little);
    const zip_len = pos + 22;

    // Long filename (>128B) sets truncated_entries and resolves via streaming fallback.
    const parsed = try ZipArchive.parse(zip_buf[0..zip_len]);
    try std.testing.expect(parsed.truncated_entries);
    var out_buf: [16]u8 = undefined;
    const extracted = try parsed.readEntryByName(zip_buf[0..zip_len], long_name, &out_buf);
    try std.testing.expectEqualStrings(body, extracted);

    // Output buffer too small rejected cleanly.
    var tiny_out: [2]u8 = undefined;
    try std.testing.expectError(error.OutputBufferTooSmall, parsed.readEntryByName(zip_buf[0..zip_len], long_name, &tiny_out));

    // Corrupt body byte -> CrcMismatch.
    var corrupt = zip_buf;
    corrupt[30 + long_name.len] ^= 0xFF;
    try std.testing.expectError(error.CrcMismatch, parsed.readEntryByName(corrupt[0..zip_len], long_name, &out_buf));

    // Corrupt LFH signature -> InvalidArchive.
    var bad_lfh = zip_buf;
    bad_lfh[0] = 0;
    try std.testing.expectError(error.InvalidArchive, parsed.readEntryByName(bad_lfh[0..zip_len], long_name, &out_buf));

    // Unsupported compression method (99) rejected cleanly.
    var bad_method = parsed.entries[0];
    bad_method.method = @fromBackingInt(99);
    try std.testing.expectError(error.UnsupportedMethod, parsed.readEntry(zip_buf[0..zip_len], &bad_method, &out_buf));

    // Zip bomb guards: uncompressed > MAX or zero compressed deflate size.
    var bomb = parsed.entries[0];
    bomb.uncompressed_size = MAX_UNCOMPRESSED_ENTRY_BYTES + 1;
    try std.testing.expectError(error.ZipBombDetected, parsed.readEntry(zip_buf[0..zip_len], &bomb, &out_buf));
    var zero_comp = parsed.entries[0];
    zero_comp.method = .deflate;
    zero_comp.compressed_size = 0;
    zero_comp.uncompressed_size = 32;
    try std.testing.expectError(error.ZipBombDetected, parsed.readEntry(zip_buf[0..zip_len], &zero_comp, &out_buf));

    // Raw DEFLATE fault injection: invalid btype=3, bad stored LEN/~NLEN, truncated stream.
    try std.testing.expectError(error.InvalidDeflateStream, inflateRaw(&.{0b0000_0111}, &out_buf));
    try std.testing.expectError(error.InvalidDeflateStream, inflateRaw(&.{ 0x01, 0x04, 0x00, 0x00, 0x00 }, &out_buf));
    try std.testing.expectError(error.InvalidDeflateStream, inflateRaw(&.{}, &out_buf));
}

test "zip_reader BitReader alignToByte underflow guard, readU16Le bounds, and match_len overflow check" {
    // Direct alignToByte with byte_pos == 0 and buffered bits must saturate cleanly without underflow.
    var br_under = BitReader{ .src = "ab", .byte_pos = 0, .bit_buf = 0xABCD, .bit_count = 16 };
    br_under.alignToByte();
    try std.testing.expectEqual(@as(usize, 0), br_under.byte_pos);
    try std.testing.expectEqual(@as(u6, 0), br_under.bit_count);
    try std.testing.expectEqual(@as(u64, 0), br_under.bit_buf);

    // readU16Le rejects byte_pos at EOF, 1 byte before EOF, and past EOF without overflow.
    var br_eof = BitReader{ .src = "x", .byte_pos = 0 };
    try std.testing.expectError(error.InvalidDeflateStream, br_eof.readU16Le());
    var br_past = BitReader{ .src = "xy", .byte_pos = 5 };
    try std.testing.expectError(error.InvalidDeflateStream, br_past.readU16Le());

    // Fixed-Huffman DEFLATE stream: literal 'A' followed by (len=4, dist=1) -> "AAAAA" (5 bytes).
    // Verify exact 5-byte output succeeds and 4-byte output rejects via OutputBufferTooSmall.
    // BFINAL=1 (1b), BTYPE=01 (2b), lit 'A'=65 (8b rev 0x71->0b01110001 => 0b10001110),
    // len=4 sym=258 (7b code 0000010 rev => 0100000), dist=1 sym=0 (5b 00000), EOB=256 (7b 0000000).
    // Bit stream LSB-first:
    // bits 0..2:   1, 1, 0
    // bits 3..10:  'A' (65 + 48 = 113 = 0b01110001, MSB-first -> LSB-first: 0,1,1,1,0,0,0,1)
    // bits 11..17: sym 258 (code 2 = 0b0000010, MSB-first -> LSB-first: 0,0,0,0,0,1,0)
    // bits 18..22: dist 0 (0,0,0,0,0)
    // bits 23..29: EOB 256 (0,0,0,0,0,0,0)
    const fixed_rle = [_]u8{
        0b0111_0011, // bits 0..7:  1,1,0, 0,1,1,1,0
        0b0000_0100, // bits 8..15: 0,0,1, 0,0,0,0,0
        0b0000_0001, // bits 16..23: 1,0, 0,0,0,0,0, 0
        0b0000_0000, // bits 24..31: 0,0,0,0,0,0,0,0
    };
    var exact_out: [5]u8 = undefined;
    const inflated_n = try inflateRaw(&fixed_rle, &exact_out);
    try std.testing.expectEqualStrings("AAAAA", exact_out[0..inflated_n]);

    var short_out: [4]u8 = undefined;
    try std.testing.expectError(error.OutputBufferTooSmall, inflateRaw(&fixed_rle, &short_out));
}
