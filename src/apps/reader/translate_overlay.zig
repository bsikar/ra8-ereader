//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Offline Ethos-U55 NPU manga translation bubble overlay state machine.
//! Manages toggle state, source/target language selection, confidence badges,
//! per-bubble original-text peek, and graceful fallback when the NPU is
//! unavailable, thermal-throttled, or missing language packs.

const std = @import("std");

pub const MAX_BUBBLES: usize = 32;
pub const MAX_SOURCE_TEXT_LEN: usize = 128;
pub const MAX_TRANSLATED_TEXT_LEN: usize = 192;
pub const MAX_STATUS_MSG_LEN: usize = 96;

pub const Language = enum(u8) {
    auto = 0,
    ja = 1,
    ko = 2,
    zh_hans = 3,
    zh_hant = 4,
    en = 5,
    es = 6,
    fr = 7,
    de = 8,

    pub fn isoCode(self: Language) []const u8 {
        return switch (self) {
            .auto => "auto",
            .ja => "ja",
            .ko => "ko",
            .zh_hans => "zh-Hans",
            .zh_hant => "zh-Hant",
            .en => "en",
            .es => "es",
            .fr => "fr",
            .de => "de",
        };
    }

    pub fn displayName(self: Language) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .ja => "Japanese",
            .ko => "Korean",
            .zh_hans => "Chinese (Simp)",
            .zh_hant => "Chinese (Trad)",
            .en => "English",
            .es => "Spanish",
            .fr => "French",
            .de => "German",
        };
    }
};

pub const NpuAvailability = enum(u8) {
    available = 0,
    busy = 1,
    thermal_throttled = 2,
    model_missing = 3,
    unavailable = 4,
};

pub const OverlayStatus = enum(u8) {
    disabled = 0,
    idle = 1,
    detecting_bubbles = 2,
    translating = 3,
    ready = 4,
    fallback_no_npu = 5,
    fallback_thermal = 6,
    fallback_model_missing = 7,
    error_recoverable = 8,

    pub fn isFallback(self: OverlayStatus) bool {
        return switch (self) {
            .fallback_no_npu, .fallback_thermal, .fallback_model_missing => true,
            else => false,
        };
    }
};

pub const ConfidenceBadge = enum(u8) {
    low = 0,
    medium = 1,
    high = 2,

    pub fn fromPercent(pct: u8) ConfidenceBadge {
        if (pct >= 85) return .high;
        if (pct >= 60) return .medium;
        return .low;
    }

    pub fn label(self: ConfidenceBadge) []const u8 {
        return switch (self) {
            .high => "HIGH",
            .medium => "MED",
            .low => "LOW",
        };
    }
};

pub const RenderStyle = enum(u8) {
    opaque_white_fill = 0,
    bordered_callout = 1,
    translucent_badge = 2,
};

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn contains(self: Rect, px: u16, py: u16) bool {
        if (self.w == 0 or self.h == 0) return false;
        const x1: u32 = @as(u32, self.x) + @as(u32, self.w);
        const y1: u32 = @as(u32, self.y) + @as(u32, self.h);
        return px >= self.x and @as(u32, px) < x1 and py >= self.y and @as(u32, py) < y1;
    }
};

pub const TranslatedBubble = struct {
    id: u16 = 0,
    box: Rect = .{},
    source_buf: [MAX_SOURCE_TEXT_LEN]u8 = @splat(0),
    source_len: u8 = 0,
    translated_buf: [MAX_TRANSLATED_TEXT_LEN]u8 = @splat(0),
    translated_len: u8 = 0,
    confidence_pct: u8 = 0,
    vertical_source: bool = true,
    show_original: bool = false,

    pub fn sourceText(self: *const TranslatedBubble) []const u8 {
        return self.source_buf[0..self.source_len];
    }

    pub fn translatedText(self: *const TranslatedBubble) []const u8 {
        return self.translated_buf[0..self.translated_len];
    }

    pub fn activeText(self: *const TranslatedBubble) []const u8 {
        return if (self.show_original) self.sourceText() else self.translatedText();
    }

    pub fn badge(self: *const TranslatedBubble) ConfidenceBadge {
        return ConfidenceBadge.fromPercent(self.confidence_pct);
    }
};

pub const TranslateJobRequest = struct {
    book_id: u32,
    page_index: u32,
    source_lang: Language,
    target_lang: Language,
};

pub const PollOutcome = union(enum) {
    pending_detect,
    pending_translate: u8,
    completed: usize,
    failed,
};

/// Optional hardware NPU backend vtable (Ethos-U55 / `libs/core/fw_translate`).
pub const NpuBackend = struct {
    ctx: *anyopaque,
    availability_fn: *const fn (ctx: *anyopaque, src: Language, dst: Language) NpuAvailability,
    submit_fn: *const fn (ctx: *anyopaque, req: TranslateJobRequest) bool,
    poll_fn: *const fn (ctx: *anyopaque, out_bubbles: []TranslatedBubble) PollOutcome,
    cancel_fn: *const fn (ctx: *anyopaque) void,

    pub fn availability(self: NpuBackend, src: Language, dst: Language) NpuAvailability {
        return self.availability_fn(self.ctx, src, dst);
    }

    pub fn submit(self: NpuBackend, req: TranslateJobRequest) bool {
        return self.submit_fn(self.ctx, req);
    }

    pub fn poll(self: NpuBackend, out_bubbles: []TranslatedBubble) PollOutcome {
        return self.poll_fn(self.ctx, out_bubbles);
    }

    pub fn cancel(self: NpuBackend) void {
        self.cancel_fn(self.ctx);
    }
};

pub const TranslateOverlay = struct {
    enabled: bool = false,
    source_lang: Language = .ja,
    target_lang: Language = .en,
    render_style: RenderStyle = .opaque_white_fill,
    show_confidence_badges: bool = true,
    status: OverlayStatus = .disabled,
    progress_pct: u8 = 0,
    active_book_id: u32 = 0,
    active_page_index: u32 = 0,
    bubbles: [MAX_BUBBLES]TranslatedBubble = @splat(.{}),
    bubble_count: usize = 0,
    status_msg_buf: [MAX_STATUS_MSG_LEN]u8 = @splat(0),
    status_msg_len: u8 = 0,
    backend: ?NpuBackend = null,

    pub fn init(backend: ?NpuBackend) TranslateOverlay {
        return .{ .backend = backend };
    }

    pub fn setBackend(self: *TranslateOverlay, backend: ?NpuBackend) void {
        self.backend = backend;
    }

    pub fn statusMessage(self: *const TranslateOverlay) []const u8 {
        return self.status_msg_buf[0..self.status_msg_len];
    }

    pub fn setLanguages(self: *TranslateOverlay, source: Language, target: Language) void {
        const resolved_target: Language = if (target == .auto) .en else target;
        const changed = self.source_lang != source or self.target_lang != resolved_target;
        self.source_lang = source;
        self.target_lang = resolved_target;
        if (changed and self.enabled) {
            self.clearBubbles();
            _ = self.requestPage(self.active_book_id, self.active_page_index);
        }
    }

    pub fn toggle(self: *TranslateOverlay, book_id: u32, page_index: u32) OverlayStatus {
        return self.setEnabled(!self.enabled, book_id, page_index);
    }

    pub fn setEnabled(self: *TranslateOverlay, enable: bool, book_id: u32, page_index: u32) OverlayStatus {
        self.enabled = enable;
        if (!enable) {
            if (self.backend) |b| b.cancel();
            self.clearBubbles();
            self.status = .disabled;
            self.progress_pct = 0;
            self.setStatusMsg("Translation overlay off");
            return self.status;
        }
        return self.requestPage(book_id, page_index);
    }

    /// Invalidates cached bubbles on page change and starts an NPU pass if enabled.
    pub fn onPageChanged(self: *TranslateOverlay, book_id: u32, page_index: u32) OverlayStatus {
        if (self.active_book_id == book_id and self.active_page_index == page_index and self.status == .ready) {
            return self.status;
        }
        self.active_book_id = book_id;
        self.active_page_index = page_index;
        self.clearBubbles();
        if (!self.enabled) {
            self.status = .disabled;
            return self.status;
        }
        return self.requestPage(book_id, page_index);
    }

    pub fn requestPage(self: *TranslateOverlay, book_id: u32, page_index: u32) OverlayStatus {
        self.active_book_id = book_id;
        self.active_page_index = page_index;
        self.clearBubbles();
        self.progress_pct = 0;

        if (!self.enabled) {
            self.status = .disabled;
            return self.status;
        }

        const backend = self.backend orelse {
            self.status = .fallback_no_npu;
            self.setStatusMsg("Offline NPU unavailable; showing original manga");
            return self.status;
        };

        switch (backend.availability(self.source_lang, self.target_lang)) {
            .available => {},
            .busy => {
                self.status = .detecting_bubbles;
                self.setStatusMsg("NPU busy; queued page");
                return self.status;
            },
            .thermal_throttled => {
                self.status = .fallback_thermal;
                self.setStatusMsg("NPU paused (thermal limit); showing original");
                return self.status;
            },
            .model_missing => {
                self.status = .fallback_model_missing;
                self.setStatusMsg("Language pack not installed for selected pair");
                return self.status;
            },
            .unavailable => {
                self.status = .fallback_no_npu;
                self.setStatusMsg("Ethos-U55 offline; showing original manga");
                return self.status;
            },
        }

        const submitted = backend.submit(.{
            .book_id = book_id,
            .page_index = page_index,
            .source_lang = self.source_lang,
            .target_lang = self.target_lang,
        });
        if (!submitted) {
            self.status = .error_recoverable;
            self.setStatusMsg("Failed to start NPU translation job");
            return self.status;
        }

        self.status = .detecting_bubbles;
        self.setStatusMsg("Detecting speech bubbles...");
        return self.status;
    }

    pub fn poll(self: *TranslateOverlay) OverlayStatus {
        if (!self.enabled) return self.status;
        if (self.status != .detecting_bubbles and self.status != .translating) return self.status;
        const backend = self.backend orelse {
            self.status = .fallback_no_npu;
            self.setStatusMsg("Offline NPU unavailable; showing original manga");
            return self.status;
        };

        switch (backend.poll(&self.bubbles)) {
            .pending_detect => {
                self.status = .detecting_bubbles;
                self.progress_pct = 20;
            },
            .pending_translate => |pct| {
                self.status = .translating;
                self.progress_pct = @min(pct, 99);
                self.setStatusMsg("Translating bubbles on Ethos-U55...");
            },
            .completed => |count| {
                self.bubble_count = @min(count, MAX_BUBBLES);
                for (self.bubbles[0..self.bubble_count]) |*b| {
                    b.confidence_pct = @min(b.confidence_pct, 100);
                }
                self.status = .ready;
                self.progress_pct = 100;
                self.setStatusMsg("Translation ready");
            },
            .failed => {
                self.clearBubbles();
                self.status = .error_recoverable;
                self.progress_pct = 0;
                self.setStatusMsg("Translation failed; tap to retry");
            },
        }
        return self.status;
    }

    /// Cancels in-flight NPU work cleanly when the app suspends.
    pub fn onSuspend(self: *TranslateOverlay) void {
        if (self.status == .detecting_bubbles or self.status == .translating) {
            if (self.backend) |b| b.cancel();
            self.status = .idle;
            self.progress_pct = 0;
        }
    }

    /// Hit-tests `(x, y)` against ready bubbles and toggles original-text peek.
    /// Returns the tapped bubble index if a bubble was hit.
    pub fn tapBubbleAt(self: *TranslateOverlay, x: u16, y: u16) ?usize {
        if (!self.enabled or self.status != .ready) return null;
        for (0..self.bubble_count) |i| {
            if (self.bubbles[i].box.contains(x, y)) {
                self.bubbles[i].show_original = !self.bubbles[i].show_original;
                return i;
            }
        }
        return null;
    }

    pub fn meanConfidencePct(self: *const TranslateOverlay) u8 {
        if (self.bubble_count == 0) return 0;
        var sum: u32 = 0;
        for (self.bubbles[0..self.bubble_count]) |b| {
            sum += b.confidence_pct;
        }
        return @intCast(sum / @as(u32, @intCast(self.bubble_count)));
    }

    pub fn makeBubble(
        id: u16,
        box: Rect,
        src: []const u8,
        dst: []const u8,
        confidence_pct: u8,
        vertical_source: bool,
    ) TranslatedBubble {
        var b = TranslatedBubble{
            .id = id,
            .box = box,
            .confidence_pct = @min(confidence_pct, 100),
            .vertical_source = vertical_source,
        };
        const sn = utf8SafeLen(src[0..@min(src.len, MAX_SOURCE_TEXT_LEN)]);
        @memcpy(b.source_buf[0..sn], src[0..sn]);
        b.source_len = @intCast(sn);
        const dn = utf8SafeLen(dst[0..@min(dst.len, MAX_TRANSLATED_TEXT_LEN)]);
        @memcpy(b.translated_buf[0..dn], dst[0..dn]);
        b.translated_len = @intCast(dn);
        return b;
    }

    fn clearBubbles(self: *TranslateOverlay) void {
        self.bubble_count = 0;
    }

    fn setStatusMsg(self: *TranslateOverlay, msg: []const u8) void {
        const n = utf8SafeLen(msg[0..@min(msg.len, MAX_STATUS_MSG_LEN)]);
        @memcpy(self.status_msg_buf[0..n], msg[0..n]);
        self.status_msg_len = @intCast(n);
    }
};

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

test "translate overlay graceful fallback when NPU is absent or throttled" {
    var ov = TranslateOverlay.init(null);
    try std.testing.expectEqual(OverlayStatus.disabled, ov.status);

    const st = ov.toggle(1, 0);
    try std.testing.expectEqual(OverlayStatus.fallback_no_npu, st);
    try std.testing.expect(st.isFallback());
    try std.testing.expect(ov.statusMessage().len > 0);

    const MockThermal = struct {
        mode: NpuAvailability = .thermal_throttled,
        fn avail(ctx: *anyopaque, _: Language, _: Language) NpuAvailability {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.mode;
        }
        fn submit(_: *anyopaque, _: TranslateJobRequest) bool {
            return false;
        }
        fn poll(_: *anyopaque, _: []TranslatedBubble) PollOutcome {
            return .failed;
        }
        fn cancel(_: *anyopaque) void {}
    };

    var thermal = MockThermal{};
    ov.setBackend(.{
        .ctx = &thermal,
        .availability_fn = MockThermal.avail,
        .submit_fn = MockThermal.submit,
        .poll_fn = MockThermal.poll,
        .cancel_fn = MockThermal.cancel,
    });

    try std.testing.expectEqual(OverlayStatus.fallback_thermal, ov.requestPage(1, 2));
    thermal.mode = .model_missing;
    try std.testing.expectEqual(OverlayStatus.fallback_model_missing, ov.requestPage(1, 3));
}

test "translate overlay NPU lifecycle, confidence badges, and bubble peek" {
    const MockNpu = struct {
        step: u8 = 0,
        cancelled: u32 = 0,

        fn avail(_: *anyopaque, _: Language, _: Language) NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.step = 0;
            return true;
        }
        fn poll(ctx: *anyopaque, out: []TranslatedBubble) PollOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.step += 1;
            if (self.step == 1) return .{ .pending_translate = 60 };
            out[0] = TranslateOverlay.makeBubble(
                1,
                .{ .x = 120, .y = 200, .w = 240, .h = 160 },
                "Nani?!",
                "What?!",
                92,
                true,
            );
            out[1] = TranslateOverlay.makeBubble(
                2,
                .{ .x = 600, .y = 400, .w = 200, .h = 120 },
                "Ikuzo!",
                "Let's go!",
                74,
                true,
            );
            return .{ .completed = 2 };
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancelled += 1;
        }
    };

    var npu = MockNpu{};
    var ov = TranslateOverlay.init(.{
        .ctx = &npu,
        .availability_fn = MockNpu.avail,
        .submit_fn = MockNpu.submit,
        .poll_fn = MockNpu.poll,
        .cancel_fn = MockNpu.cancel,
    });

    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.toggle(9, 4));
    try std.testing.expectEqual(OverlayStatus.translating, ov.poll());
    try std.testing.expectEqual(@as(u8, 60), ov.progress_pct);
    try std.testing.expectEqual(OverlayStatus.ready, ov.poll());
    try std.testing.expectEqual(@as(usize, 2), ov.bubble_count);
    try std.testing.expectEqual(ConfidenceBadge.high, ov.bubbles[0].badge());
    try std.testing.expectEqual(ConfidenceBadge.medium, ov.bubbles[1].badge());
    try std.testing.expectEqual(@as(u8, 83), ov.meanConfidencePct());

    // Tap inside first bubble toggles peek original.
    try std.testing.expectEqualStrings("What?!", ov.bubbles[0].activeText());
    try std.testing.expectEqual(@as(?usize, 0), ov.tapBubbleAt(180, 260));
    try std.testing.expectEqualStrings("Nani?!", ov.bubbles[0].activeText());
    try std.testing.expectEqual(@as(?usize, null), ov.tapBubbleAt(10, 10));

    // Page turn invalidates and requests fresh pass.
    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.onPageChanged(9, 5));
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    // Suspend cancels active NPU job.
    ov.onSuspend();
    try std.testing.expectEqual(@as(u32, 1), npu.cancelled);
    try std.testing.expectEqual(OverlayStatus.idle, ov.status);
}

test "translate overlay language change, disable cleanup, and failure recovery" {
    const FailingNpu = struct {
        fail_submit: bool = true,
        cancels: u32 = 0,
        submits: u32 = 0,

        fn avail(_: *anyopaque, _: Language, _: Language) NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.submits += 1;
            return !self.fail_submit;
        }
        fn poll(_: *anyopaque, _: []TranslatedBubble) PollOutcome {
            return .failed;
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancels += 1;
        }
    };

    var npu = FailingNpu{};
    var ov = TranslateOverlay.init(.{
        .ctx = &npu,
        .availability_fn = FailingNpu.avail,
        .submit_fn = FailingNpu.submit,
        .poll_fn = FailingNpu.poll,
        .cancel_fn = FailingNpu.cancel,
    });

    try std.testing.expectEqual(OverlayStatus.error_recoverable, ov.setEnabled(true, 1, 0));
    npu.fail_submit = false;
    ov.setLanguages(.ko, .auto);
    try std.testing.expectEqual(Language.en, ov.target_lang);
    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.status);
    try std.testing.expectEqual(OverlayStatus.error_recoverable, ov.poll());

    try std.testing.expectEqual(OverlayStatus.disabled, ov.setEnabled(false, 1, 0));
    try std.testing.expectEqual(@as(u32, 1), npu.cancels);
}
