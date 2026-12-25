//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig OPDS 1.2 Atom XML feed parser, KOSync JSON progress encode/decode
//! + conflict reconciliation, and 6-digit PIN LAN drop chunked receiver with
//! strict bounds checks, UTF-8 safe truncation, and SHA-256 verification hook.

const std = @import("std");
const sync_mod = @import("sync.zig");
const epub_mod = @import("epub_adapter.zig");

pub const MAX_FEED_ENTRIES: usize = 32;
pub const MAX_TEXT_LEN: usize = 96;
pub const MAX_URL_LEN: usize = 160;
pub const MAX_DOC_LEN: usize = 64;
pub const MAX_PROGRESS_STR_LEN: usize = 64;
pub const MAX_DEVICE_LEN: usize = 32;
pub const MAX_LAN_DROP_BYTES: u64 = 256 * 1024 * 1024;
pub const MAX_AUTH_FAILURES: u8 = 5;

pub const ProtocolError = error{
    InvalidAtomFeed,
    MalformedTag,
    InvalidJson,
    MissingField,
    OutOfRange,
    BufferTooSmall,
    InvalidPin,
    PinLockedOut,
    UnsafeFilename,
    SizeLimitExceeded,
    InvalidOffset,
    TransferNotActive,
    TransferIncomplete,
    DigestMismatch,
};

pub const OpdsFeedEntry = struct {
    kind: sync_mod.OpdsEntryKind = .navigation,
    title_buf: [MAX_TEXT_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_TEXT_LEN]u8 = @splat(0),
    author_len: u8 = 0,
    id_buf: [MAX_TEXT_LEN]u8 = @splat(0),
    id_len: u8 = 0,
    href_buf: [MAX_URL_LEN]u8 = @splat(0),
    href_len: u8 = 0,
    mime_buf: [48]u8 = @splat(0),
    mime_len: u8 = 0,
    length_bytes: u64 = 0,

    pub fn title(self: *const OpdsFeedEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpdsFeedEntry) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn id(self: *const OpdsFeedEntry) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn href(self: *const OpdsFeedEntry) []const u8 {
        return self.href_buf[0..self.href_len];
    }

    pub fn mime(self: *const OpdsFeedEntry) []const u8 {
        return self.mime_buf[0..self.mime_len];
    }
};

pub const OpdsFeed = struct {
    title_buf: [MAX_TEXT_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    next_href_buf: [MAX_URL_LEN]u8 = @splat(0),
    next_href_len: u8 = 0,
    search_href_buf: [MAX_URL_LEN]u8 = @splat(0),
    search_href_len: u8 = 0,
    entries: [MAX_FEED_ENTRIES]OpdsFeedEntry = @splat(.{}),
    entry_count: usize = 0,

    pub fn title(self: *const OpdsFeed) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn nextHref(self: *const OpdsFeed) ?[]const u8 {
        if (self.next_href_len == 0) return null;
        return self.next_href_buf[0..self.next_href_len];
    }

    pub fn searchHref(self: *const OpdsFeed) ?[]const u8 {
        if (self.search_href_len == 0) return null;
        return self.search_href_buf[0..self.search_href_len];
    }
};

/// Parses an OPDS 1.2 Atom XML feed with entity unescaping and UTF-8 safe truncation.
pub fn parseOpdsAtomFeed(xml: []const u8) ProtocolError!OpdsFeed {
    const feed_start = std.mem.indexOf(u8, xml, "<feed") orelse return error.InvalidAtomFeed;
    const feed_end = std.mem.indexOf(u8, xml[feed_start..], "</feed>") orelse return error.InvalidAtomFeed;
    const body = xml[feed_start .. feed_start + feed_end];

    var feed = OpdsFeed{};
    const first_entry = findXmlTagOpen(body, "entry", 0) orelse body.len;
    const header = body[0..first_entry];

    if (extractXmlTag(header, "title")) |t| {
        feed.title_len = copyUnescapedUtf8(&feed.title_buf, t);
    }

    // Extract top-level rel="next" and rel="search" links.
    var hcur: usize = 0;
    while (findXmlTagOpen(header, "link", hcur)) |lstart| {
        const lend_rel = std.mem.indexOfScalar(u8, header[lstart..], '>') orelse return error.MalformedTag;
        const ltag = header[lstart .. lstart + lend_rel + 1];
        hcur = lstart + lend_rel + 1;

        const rel = extractXmlAttr(ltag, "rel") orelse continue;
        const href = extractXmlAttr(ltag, "href") orelse continue;
        if (std.mem.eql(u8, rel, "next")) {
            feed.next_href_len = copyUnescapedUtf8(&feed.next_href_buf, href);
        } else if (std.mem.eql(u8, rel, "search")) {
            feed.search_href_len = copyUnescapedUtf8(&feed.search_href_buf, href);
        }
    }

    // Parse <entry> blocks.
    var cursor = first_entry;
    while (cursor < body.len and feed.entry_count < MAX_FEED_ENTRIES) {
        const open_idx = findXmlTagOpen(body, "entry", cursor) orelse break;
        const close_rel = std.mem.indexOf(u8, body[open_idx..], "</entry>") orelse return error.InvalidAtomFeed;
        const block = body[open_idx .. open_idx + close_rel];
        cursor = open_idx + close_rel + "</entry>".len;

        var entry = OpdsFeedEntry{};
        if (extractXmlTag(block, "title")) |t| entry.title_len = copyUnescapedUtf8(&entry.title_buf, t);
        if (extractXmlTag(block, "name")) |a| entry.author_len = copyUnescapedUtf8(&entry.author_buf, a);
        if (extractXmlTag(block, "id")) |id_s| entry.id_len = copyUnescapedUtf8(&entry.id_buf, id_s);

        var lcur: usize = 0;
        var has_link = false;
        while (findXmlTagOpen(block, "link", lcur)) |ls| {
            const le = std.mem.indexOfScalar(u8, block[ls..], '>') orelse return error.MalformedTag;
            const ltag = block[ls .. ls + le + 1];
            lcur = ls + le + 1;

            const href = extractXmlAttr(ltag, "href") orelse continue;
            const rel = extractXmlAttr(ltag, "rel") orelse "";
            const mime = extractXmlAttr(ltag, "type") orelse "";
            const is_acq = std.mem.indexOf(u8, rel, "acquisition") != null;

            if (!has_link or is_acq) {
                entry.kind = if (is_acq) .acquisition else .navigation;
                entry.href_len = copyUnescapedUtf8(&entry.href_buf, href);
                entry.mime_len = copyUnescapedUtf8(&entry.mime_buf, mime);
                if (extractXmlAttr(ltag, "length")) |len_s| {
                    entry.length_bytes = std.fmt.parseInt(u64, len_s, 10) catch 0;
                }
                has_link = true;
                if (is_acq) break;
            }
        }

        feed.entries[feed.entry_count] = entry;
        feed.entry_count += 1;
    }

    return feed;
}

pub const KosyncPayload = struct {
    document_buf: [MAX_DOC_LEN]u8 = @splat(0),
    document_len: u8 = 0,
    progress_buf: [MAX_PROGRESS_STR_LEN]u8 = @splat(0),
    progress_len: u8 = 0,
    progress_permille: u16 = 0,
    page_index: u32 = 0,
    device_buf: [MAX_DEVICE_LEN]u8 = @splat(0),
    device_len: u8 = 0,
    timestamp_s: u64 = 0,

    pub fn document(self: *const KosyncPayload) []const u8 {
        return self.document_buf[0..self.document_len];
    }

    pub fn progressLocator(self: *const KosyncPayload) []const u8 {
        return self.progress_buf[0..self.progress_len];
    }

    pub fn device(self: *const KosyncPayload) []const u8 {
        return self.device_buf[0..self.device_len];
    }

    pub fn toSnapshot(self: *const KosyncPayload, book_id: u32) sync_mod.ProgressSnapshot {
        return sync_mod.ProgressSnapshot.make(
            book_id,
            self.document(),
            self.page_index,
            self.progress_permille,
            self.timestamp_s,
            self.device(),
        );
    }
};

/// Encodes a KOSync JSON progress payload into `out` without floats or heap allocation.
pub fn encodeKosyncJson(snap: sync_mod.ProgressSnapshot, out: []u8) ProtocolError![]const u8 {
    const pm: u16 = @min(snap.progress_permille, 1000);
    const whole: u16 = pm / 1000;
    const frac: u16 = pm % 1000;

    var pos: usize = 0;
    pos = try appendLit(out, pos, "{\"document\":\"");
    pos = try appendJsonEsc(out, pos, snap.docHash());
    pos = try appendFmt(out, pos, "\",\"progress\":\"p.{d}\",\"percentage\":{d}.{d:0>3},\"device\":\"", .{
        snap.page_index,
        whole,
        frac,
    });
    pos = try appendJsonEsc(out, pos, snap.deviceName());
    pos = try appendFmt(out, pos, "\",\"timestamp\":{d}}}", .{snap.timestamp_s});
    return out[0..pos];
}

/// Decodes a KOSync JSON progress payload strictly with bounds & range checks.
pub fn decodeKosyncJson(json: []const u8) ProtocolError!KosyncPayload {
    const trimmed = std.mem.trim(u8, json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        return error.InvalidJson;
    }

    var p = KosyncPayload{};
    const doc = extractJsonString(trimmed, "document") orelse return error.MissingField;
    if (doc.len == 0) return error.MissingField;
    p.document_len = copyJsonUnescapedUtf8(&p.document_buf, doc) catch return error.InvalidJson;

    const pct_raw = extractJsonNumber(trimmed, "percentage") orelse return error.MissingField;
    p.progress_permille = try parseUnitIntervalPermille(pct_raw);

    if (extractJsonString(trimmed, "progress")) |prog| {
        p.progress_len = copyJsonUnescapedUtf8(&p.progress_buf, prog) catch return error.InvalidJson;
        if (std.mem.startsWith(u8, p.progressLocator(), "p.")) {
            p.page_index = std.fmt.parseInt(u32, p.progressLocator()[2..], 10) catch 0;
        }
    }
    if (extractJsonString(trimmed, "device")) |dev| {
        p.device_len = copyJsonUnescapedUtf8(&p.device_buf, dev) catch return error.InvalidJson;
    }
    if (extractJsonNumber(trimmed, "timestamp")) |ts_raw| {
        p.timestamp_s = std.fmt.parseInt(u64, ts_raw, 10) catch return error.InvalidJson;
    }
    return p;
}

/// Reconciles a remote KOSync JSON payload against a local snapshot via `KosyncManager`.
pub fn reconcileKosyncJson(
    mgr: *sync_mod.KosyncManager,
    book_id: u32,
    local: sync_mod.ProgressSnapshot,
    remote_json: []const u8,
) ProtocolError!sync_mod.KosyncResolution {
    const decoded = try decodeKosyncJson(remote_json);
    const remote = decoded.toSnapshot(book_id);
    return mgr.reconcile(local, remote);
}

/// Optional external SHA-256 verification hook (e.g., RA8P1 RSIP hardware engine).
pub const Sha256Hook = struct {
    ctx: *anyopaque,
    verify_fn: *const fn (ctx: *anyopaque, computed: [32]u8, expected: [32]u8) bool,
};

pub const ReceiverState = enum(u8) {
    idle = 0,
    receiving = 1,
    verified = 2,
    locked_out = 3,
    failed = 4,
};

/// 6-digit PIN LAN drop chunked upload receiver with incremental SHA-256 verification.
pub const LanDropReceiver = struct {
    pin_code: u32 = 0,
    state: ReceiverState = .idle,
    auth_failures: u8 = 0,
    filename_buf: [MAX_TEXT_LEN]u8 = @splat(0),
    filename_len: u8 = 0,
    expected_size: u64 = 0,
    received_bytes: u64 = 0,
    expected_sha256: ?[32]u8 = null,
    computed_sha256: [32]u8 = @splat(0),
    hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    verify_hook: ?Sha256Hook = null,

    pub fn init(pin_code: u32, hook: ?Sha256Hook) LanDropReceiver {
        return .{
            .pin_code = pin_code % 1_000_000,
            .verify_hook = hook,
        };
    }

    pub fn filename(self: *const LanDropReceiver) []const u8 {
        return self.filename_buf[0..self.filename_len];
    }

    pub fn begin(
        self: *LanDropReceiver,
        supplied_pin: u32,
        raw_filename: []const u8,
        expected_size: u64,
        expected_sha256: ?[32]u8,
    ) ProtocolError!void {
        if (self.state == .locked_out or self.auth_failures >= MAX_AUTH_FAILURES) {
            self.state = .locked_out;
            return error.PinLockedOut;
        }
        if (!constTimeEqU32(supplied_pin, self.pin_code)) {
            self.auth_failures +|= 1;
            if (self.auth_failures >= MAX_AUTH_FAILURES) self.state = .locked_out;
            return error.InvalidPin;
        }
        if (!isSafeFilename(raw_filename)) return error.UnsafeFilename;
        if (expected_size == 0 or expected_size > MAX_LAN_DROP_BYTES) return error.SizeLimitExceeded;

        self.auth_failures = 0;
        self.filename_len = copyUtf8Trunc(&self.filename_buf, raw_filename);
        self.expected_size = expected_size;
        self.received_bytes = 0;
        self.expected_sha256 = expected_sha256;
        self.computed_sha256 = @splat(0);
        self.hasher = std.crypto.hash.sha2.Sha256.init(.{});
        self.state = .receiving;
    }

    pub fn feedChunk(self: *LanDropReceiver, offset: u64, chunk: []const u8) ProtocolError!u64 {
        if (self.state != .receiving) return error.TransferNotActive;
        if (offset != self.received_bytes) return error.InvalidOffset;
        if (chunk.len > self.expected_size - self.received_bytes) {
            self.state = .failed;
            return error.SizeLimitExceeded;
        }
        self.hasher.update(chunk);
        self.received_bytes += chunk.len;
        return self.received_bytes;
    }

    pub fn finish(self: *LanDropReceiver) ProtocolError![32]u8 {
        if (self.state != .receiving) return error.TransferNotActive;
        if (self.received_bytes != self.expected_size) {
            self.state = .failed;
            return error.TransferIncomplete;
        }
        self.hasher.final(&self.computed_sha256);
        if (self.expected_sha256) |exp| {
            const ok = if (self.verify_hook) |h|
                h.verify_fn(h.ctx, self.computed_sha256, exp)
            else
                constTimeEq32(self.computed_sha256, exp);
            if (!ok) {
                self.state = .failed;
                return error.DigestMismatch;
            }
        }
        self.state = .verified;
        return self.computed_sha256;
    }

    pub fn resetSession(self: *LanDropReceiver, new_pin: u32) void {
        self.pin_code = new_pin % 1_000_000;
        self.state = .idle;
        self.auth_failures = 0;
        self.received_bytes = 0;
        self.expected_size = 0;
    }
};

fn isSafeFilename(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".")) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20 or c == 0x7F) return false;
    }
    return true;
}

fn constTimeEqU32(a: u32, b: u32) bool {
    return (a ^ b) == 0;
}

fn constTimeEq32(a: [32]u8, b: [32]u8) bool {
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= (x ^ y);
    return diff == 0;
}

fn parseUnitIntervalPermille(raw: []const u8) ProtocolError!u16 {
    if (raw.len == 0 or raw[0] == '-') return error.OutOfRange;
    if (std.mem.indexOfScalar(u8, raw, '.')) |dot| {
        const int_part = std.fmt.parseInt(u32, raw[0..dot], 10) catch return error.InvalidJson;
        if (int_part > 1) return error.OutOfRange;
        const frac_s = raw[dot + 1 ..];
        if (frac_s.len == 0) return error.InvalidJson;
        var frac_pm: u32 = 0;
        var mult: u32 = 100;
        for (frac_s) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidJson;
            if (mult > 0) {
                frac_pm += @as(u32, c - '0') * mult;
                mult /= 10;
            }
        }
        const total = int_part * 1000 + frac_pm;
        if (total > 1000) return error.OutOfRange;
        return @intCast(total);
    }
    const val = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidJson;
    if (val > 1) return error.OutOfRange;
    return @intCast(val * 1000);
}

fn findJsonValueStart(json: []const u8, comptime key: []const u8) ?usize {
    const pat = "\"" ++ key ++ "\"";
    var cur: usize = 0;
    while (cur < json.len) {
        const rel = std.mem.indexOf(u8, json[cur..], pat) orelse return null;
        var pos = cur + rel + pat.len;
        while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t' or json[pos] == '\r' or json[pos] == '\n')) : (pos += 1) {}
        if (pos < json.len and json[pos] == ':') {
            pos += 1;
            while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t' or json[pos] == '\r' or json[pos] == '\n')) : (pos += 1) {}
            return pos;
        }
        cur = cur + rel + pat.len;
    }
    return null;
}

fn extractJsonString(json: []const u8, comptime key: []const u8) ?[]const u8 {
    var pos = findJsonValueStart(json, key) orelse return null;
    if (pos >= json.len or json[pos] != '"') return null;
    pos += 1;
    const start = pos;
    while (pos < json.len) : (pos += 1) {
        if (json[pos] == '\\') {
            if (json.len - pos <= 1) return null;
            pos += 1;
            continue;
        }
        if (json[pos] == '"') return json[start..pos];
    }
    return null;
}

fn extractJsonNumber(json: []const u8, comptime key: []const u8) ?[]const u8 {
    var pos = findJsonValueStart(json, key) orelse return null;
    const start = pos;
    while (pos < json.len) : (pos += 1) {
        const c = json[pos];
        if (!std.ascii.isDigit(c) and c != '.' and c != '-') break;
    }
    if (pos == start) return null;
    return json[start..pos];
}

fn copyJsonUnescapedUtf8(dst: []u8, src: []const u8) ProtocolError!u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '\\') {
            if (src.len - i < 2) return error.InvalidJson;
            const esc = src[i + 1];
            if (esc == 'u') {
                if (src.len - i < 6) return error.InvalidJson;
                const cp = std.fmt.parseInt(u21, src[i + 2 .. i + 6], 16) catch return error.InvalidJson;
                if (!std.unicode.utf8ValidCodepoint(cp)) return error.InvalidJson;
                const need = std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidJson;
                if (need <= dst.len - out_i) {
                    out_i += std.unicode.utf8Encode(cp, dst[out_i..]) catch return error.InvalidJson;
                }
                i += 6;
                continue;
            }
            const ch: u8 = switch (esc) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 0x08,
                'f' => 0x0C,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.InvalidJson,
            };
            if (out_i < dst.len) {
                dst[out_i] = ch;
                out_i += 1;
            }
            i += 2;
            continue;
        }
        if (out_i < dst.len) {
            dst[out_i] = src[i];
            out_i += 1;
        }
        i += 1;
    }
    return @intCast(utf8SafeLen(dst[0..out_i]));
}

fn isXmlTagDelim(c: u8) bool {
    return c == '>' or c == '/' or c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn findXmlTagOpen(xml: []const u8, comptime tag: []const u8, from: usize) ?usize {
    const open = "<" ++ tag;
    var cur = from;
    while (cur < xml.len) {
        const lt_rel = std.mem.indexOfScalar(u8, xml[cur..], '<') orelse return null;
        const pos = cur + lt_rel;
        if (std.mem.startsWith(u8, xml[pos..], "<!--")) {
            const close_rel = std.mem.indexOf(u8, xml[pos + 4 ..], "-->") orelse return null;
            cur = pos + 4 + close_rel + 3;
            continue;
        }
        if (std.mem.startsWith(u8, xml[pos..], open)) {
            const after = pos + open.len;
            if (after < xml.len and isXmlTagDelim(xml[after])) return pos;
        }
        cur = pos + 1;
    }
    return null;
}

fn extractXmlTag(xml: []const u8, comptime tag: []const u8) ?[]const u8 {
    const close = "</" ++ tag ++ ">";
    var cur: usize = 0;
    while (findXmlTagOpen(xml, tag, cur)) |start| {
        const gt = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return null;
        if (gt > 0 and xml[start + gt - 1] == '/') {
            cur = start + gt + 1;
            continue;
        }
        const body = start + gt + 1;
        const end = std.mem.indexOf(u8, xml[body..], close) orelse return null;
        return std.mem.trim(u8, xml[body .. body + end], " \t\r\n");
    }
    return null;
}

fn extractXmlAttr(tag: []const u8, comptime attr: []const u8) ?[]const u8 {
    const quotes = [_]u8{ '"', '\'' };
    for (quotes) |q| {
        var cur: usize = 0;
        while (cur < tag.len) {
            const rel = std.mem.indexOf(u8, tag[cur..], attr) orelse break;
            const pos = cur + rel;
            const before_ok = pos > 0 and (tag[pos - 1] == ' ' or tag[pos - 1] == '\t' or tag[pos - 1] == '\r' or tag[pos - 1] == '\n');
            const after = pos + attr.len;
            if (before_ok and tag.len - after >= 2 and tag[after] == '=' and tag[after + 1] == q) {
                const s = after + 2;
                const e = std.mem.indexOfScalar(u8, tag[s..], q) orelse return null;
                return tag[s .. s + e];
            }
            cur = after;
        }
    }
    return null;
}

fn copyUnescapedUtf8(dst: []u8, src: []const u8) u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == '&') {
            if (std.mem.indexOfScalar(u8, src[i .. i + @min(@as(usize, 12), src.len - i)], ';')) |semi| {
                var dec: [8]u8 = undefined;
                const dlen = epub_mod.decodeEntity(src[i + 1 .. i + semi], &dec);
                if (dlen > 0) {
                    const copy_n = @min(dlen, dst.len - out_i);
                    @memcpy(dst[out_i .. out_i + copy_n], dec[0..copy_n]);
                    out_i += copy_n;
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
    const n = @min(dst.len, src.len);
    const safe = utf8SafeLen(src[0..n]);
    @memcpy(dst[0..safe], src[0..safe]);
    return @intCast(safe);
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

fn appendLit(out: []u8, pos: usize, lit: []const u8) ProtocolError!usize {
    if (pos > out.len or lit.len > out.len - pos) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + lit.len], lit);
    return pos + lit.len;
}

fn appendFmt(out: []u8, pos: usize, comptime fmt: []const u8, args: anytype) ProtocolError!usize {
    const s = std.fmt.bufPrint(out[pos..], fmt, args) catch return error.BufferTooSmall;
    return pos + s.len;
}

fn appendJsonEsc(out: []u8, start_pos: usize, s: []const u8) ProtocolError!usize {
    var pos = start_pos;
    for (s) |c| {
        switch (c) {
            '"' => pos = try appendLit(out, pos, "\\\""),
            '\\' => pos = try appendLit(out, pos, "\\\\"),
            '\n' => pos = try appendLit(out, pos, "\\n"),
            '\r' => pos = try appendLit(out, pos, "\\r"),
            '\t' => pos = try appendLit(out, pos, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                pos = try appendFmt(out, pos, "\\u00{x:0>2}", .{c});
            },
            else => {
                if (pos >= out.len) return error.BufferTooSmall;
                out[pos] = c;
                pos += 1;
            },
        }
    }
    return pos;
}

test "OPDS 1.2 Atom XML feed parser handles pagination, entities, and malformed input" {
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom">
        \\  <title>Sci-Fi &amp; Fantasy</title>
        \\  <link rel="next" href="/opds?page=2"/>
        \\  <link rel="search" href="/opds/search?q={searchTerms}"/>
        \\  <entry>
        \\    <id>urn:book:1</id>
        \\    <title>Left Hand &amp; Darkness</title>
        \\    <author><name>Ursula K. Le Guin</name></author>
        \\    <link rel="http://opds-spec.org/acquisition" href="/dl/lhd.epub" type="application/epub+zip" length="512000"/>
        \\  </entry>
        \\</feed>
    ;

    const feed = try parseOpdsAtomFeed(xml);
    try std.testing.expectEqualStrings("Sci-Fi & Fantasy", feed.title());
    try std.testing.expectEqualStrings("/opds?page=2", feed.nextHref() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("/opds/search?q={searchTerms}", feed.searchHref() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(usize, 1), feed.entry_count);
    try std.testing.expectEqualStrings("Left Hand & Darkness", feed.entries[0].title());
    try std.testing.expectEqual(@as(u64, 512000), feed.entries[0].length_bytes);

    // Truncated / malformed XML rejected cleanly.
    try std.testing.expectError(error.InvalidAtomFeed, parseOpdsAtomFeed("<feed><title>Unclosed"));
    try std.testing.expectError(error.MalformedTag, parseOpdsAtomFeed("<feed><link rel=\"next\" href=\"/x\"</feed>"));
}

test "KOSync JSON encode/decode round-trip, conflict resolution, and adversarial inputs" {
    const orig = sync_mod.ProgressSnapshot.make(7, "doc_hash_abc123", 42, 475, 1700001234, "ereader-p1");
    var buf: [256]u8 = undefined;
    const encoded = try encodeKosyncJson(orig, &buf);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"percentage\":0.475") != null);

    const decoded = try decodeKosyncJson(encoded);
    try std.testing.expectEqualStrings("doc_hash_abc123", decoded.document());
    try std.testing.expectEqual(@as(u16, 475), decoded.progress_permille);
    try std.testing.expectEqual(@as(u32, 42), decoded.page_index);
    try std.testing.expectEqual(@as(u64, 1700001234), decoded.timestamp_s);

    var mgr = sync_mod.KosyncManager.init(.furthest_progress);
    const local_behind = sync_mod.ProgressSnapshot.make(7, "doc_hash_abc123", 10, 120, 1700001000, "ereader-p1");
    const res = try reconcileKosyncJson(&mgr, 7, local_behind, encoded);
    try std.testing.expectEqual(sync_mod.SyncAction.pull_remote, res.action);
    try std.testing.expectEqual(@as(u32, 42), res.winner.page_index);

    // Adversarial JSON cases.
    try std.testing.expectError(error.InvalidJson, decodeKosyncJson("{\"document\":\"a\""));
    try std.testing.expectError(error.MissingField, decodeKosyncJson("{\"percentage\":0.5}"));
    try std.testing.expectError(error.OutOfRange, decodeKosyncJson("{\"document\":\"x\",\"percentage\":1.5}"));
    try std.testing.expectError(error.OutOfRange, decodeKosyncJson("{\"document\":\"x\",\"percentage\":-0.1}"));
}

test "LAN drop 6-digit PIN receiver enforces auth lockout, path safety, chunk bounds, and SHA-256" {
    const payload = "EPUB_MOCK_PAYLOAD_DATA_FOR_SHA256_CHECK";
    var expected_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &expected_hash, .{});

    var rx = LanDropReceiver.init(654321, null);

    // Reject path traversal filenames.
    try std.testing.expectError(error.UnsafeFilename, rx.begin(654321, "../evil.epub", payload.len, expected_hash));
    try std.testing.expectError(error.UnsafeFilename, rx.begin(654321, "dir/book.epub", payload.len, expected_hash));

    // Reject wrong PIN and lock out after MAX_AUTH_FAILURES.
    for (0..MAX_AUTH_FAILURES - 1) |_| {
        try std.testing.expectError(error.InvalidPin, rx.begin(111111, "book.epub", payload.len, expected_hash));
    }
    try std.testing.expectError(error.InvalidPin, rx.begin(111111, "book.epub", payload.len, expected_hash));
    try std.testing.expectError(error.PinLockedOut, rx.begin(654321, "book.epub", payload.len, expected_hash));

    // Reset session and perform valid chunked upload.
    rx.resetSession(654321);
    try rx.begin(654321, "dune.epub", payload.len, expected_hash);
    try std.testing.expectError(error.InvalidOffset, rx.feedChunk(5, payload[0..5]));
    _ = try rx.feedChunk(0, payload[0..16]);
    _ = try rx.feedChunk(16, payload[16..]);
    const digest = try rx.finish();
    try std.testing.expectEqualSlices(u8, &expected_hash, &digest);
    try std.testing.expectEqual(ReceiverState.verified, rx.state);

    // Digest mismatch fails cleanly.
    var bad_hash = expected_hash;
    bad_hash[0] ^= 0xFF;
    try rx.begin(654321, "bad.epub", payload.len, bad_hash);
    _ = try rx.feedChunk(0, payload);
    try std.testing.expectError(error.DigestMismatch, rx.finish());
    try std.testing.expectEqual(ReceiverState.failed, rx.state);
}

test "sync_protocol subtraction-safe JSON/XML escape bounds and encode buffer guard" {
    var dst2: [2]u8 = undefined;
    try std.testing.expectError(error.InvalidJson, copyJsonUnescapedUtf8(&dst2, "x\\"));
    try std.testing.expectError(error.InvalidJson, copyJsonUnescapedUtf8(&dst2, "\\u12"));
    const n2 = try copyJsonUnescapedUtf8(&dst2, "\\u00E9");
    try std.testing.expectEqualStrings("\xC3\xA9", dst2[0..n2]);
    var dst1: [1]u8 = undefined;
    const n1 = try copyJsonUnescapedUtf8(&dst1, "\\u00E9");
    try std.testing.expectEqual(@as(u8, 0), n1);

    try std.testing.expect(extractXmlAttr("<link href", "href") == null);
    try std.testing.expect(extractXmlAttr("<link href=", "href") == null);

    const snap = sync_mod.ProgressSnapshot.make(1, "doc", 1, 500, 100, "dev");
    var tiny: [12]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, encodeKosyncJson(snap, &tiny));
}
