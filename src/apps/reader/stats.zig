//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap reading session timer, rolling WPM estimator, daily reading-goal
//! progress, streak tracker, book completion ETA, and CRC-32 serializable
//! snapshot. Freestanding Cortex-M85 compatible.

const std = @import("std");

pub const MAX_WPM_SAMPLES: usize = 16;
pub const MAX_DAILY_LOG: usize = 30;
pub const DEFAULT_GOAL_MINUTES: u16 = 30;
pub const DEFAULT_WPM: u16 = 220;
pub const MIN_VALID_WPM: u16 = 40;
pub const MAX_VALID_WPM: u16 = 1200;
pub const MAX_PAGE_TURN_DT_S: u32 = 300;

pub const STATS_MAGIC = [4]u8{ 'E', 'R', 'S', 'S' };
pub const STATS_VERSION: u16 = 1;

pub const StatsError = error{
    BufferTooSmall,
    InvalidMagic,
    UnsupportedVersion,
    ChecksumMismatch,
    CorruptPayload,
};

pub const WpmSample = struct {
    words: u32 = 0,
    elapsed_s: u32 = 0,
};

pub const DailyReading = struct {
    day_index: u32 = 0,
    seconds_read: u32 = 0,
    pages_read: u32 = 0,
};

pub const SessionSummary = struct {
    book_id: u32 = 0,
    duration_s: u32 = 0,
    pages_turned: u32 = 0,
    words_read: u32 = 0,
    session_wpm: u16 = DEFAULT_WPM,
};

pub const ReadingStats = struct {
    daily_goal_minutes: u16 = DEFAULT_GOAL_MINUTES,
    longest_streak_days: u16 = 0,
    total_seconds_read: u64 = 0,
    total_pages_read: u64 = 0,

    // Active reading session state.
    session_active: bool = false,
    session_book_id: u32 = 0,
    session_last_ts: u64 = 0,
    session_elapsed_s: u32 = 0,
    session_pages: u32 = 0,
    session_words: u32 = 0,

    // Rolling WPM sample ring.
    wpm_samples: [MAX_WPM_SAMPLES]WpmSample = @splat(.{}),
    wpm_sample_count: u8 = 0,
    wpm_sample_head: u8 = 0,

    // Rolling 30-day log sorted chronologically (newest at end).
    days: [MAX_DAILY_LOG]DailyReading = @splat(.{}),
    day_count: u8 = 0,

    pub fn init() ReadingStats {
        return .{};
    }

    pub fn setDailyGoalMinutes(self: *ReadingStats, minutes: u16) void {
        self.daily_goal_minutes = std.math.clamp(minutes, 1, 600);
    }

    pub fn beginSession(self: *ReadingStats, book_id: u32, now_ts: u64) void {
        if (self.session_active) {
            _ = self.endSession(now_ts);
        }
        self.session_active = true;
        self.session_book_id = book_id;
        self.session_last_ts = now_ts;
        self.session_elapsed_s = 0;
        self.session_pages = 0;
        self.session_words = 0;
    }

    /// Records a page turn inside the active session, clamping idle gaps cleanly.
    pub fn recordPageTurn(self: *ReadingStats, words_on_page: u16, now_ts: u64) void {
        if (!self.session_active) return;
        const raw_dt: u64 = if (now_ts >= self.session_last_ts) now_ts - self.session_last_ts else 0;
        const dt_s: u32 = @intCast(@min(raw_dt, MAX_PAGE_TURN_DT_S));
        self.session_last_ts = now_ts;

        self.session_elapsed_s +|= dt_s;
        self.session_pages +|= 1;
        self.session_words +|= words_on_page;
        self.total_seconds_read +|= dt_s;
        self.total_pages_read +|= 1;

        if (dt_s >= 3 and words_on_page >= 15) {
            const inst_wpm = (@as(u64, words_on_page) * 60) / @as(u64, dt_s);
            if (inst_wpm >= MIN_VALID_WPM and inst_wpm <= MAX_VALID_WPM) {
                self.pushWpmSample(words_on_page, dt_s);
            }
        }

        const day_idx: u32 = @intCast(@min(now_ts / 86400, std.math.maxInt(u32)));
        self.addDailyReading(day_idx, dt_s, 1);
    }

    /// Accumulates reading time (e.g. from periodic tick or pause) without a page turn.
    pub fn recordElapsed(self: *ReadingStats, now_ts: u64) void {
        if (!self.session_active) return;
        const raw_dt: u64 = if (now_ts >= self.session_last_ts) now_ts - self.session_last_ts else 0;
        const dt_s: u32 = @intCast(@min(raw_dt, MAX_PAGE_TURN_DT_S));
        self.session_last_ts = now_ts;
        if (dt_s == 0) return;

        self.session_elapsed_s +|= dt_s;
        self.total_seconds_read +|= dt_s;
        const day_idx: u32 = @intCast(@min(now_ts / 86400, std.math.maxInt(u32)));
        self.addDailyReading(day_idx, dt_s, 0);
    }

    pub fn endSession(self: *ReadingStats, now_ts: u64) SessionSummary {
        if (!self.session_active) return .{};
        self.recordElapsed(now_ts);
        const wpm: u16 = if (self.session_elapsed_s > 0 and self.session_words > 0)
            @intCast(std.math.clamp((@as(u64, self.session_words) * 60) / @as(u64, self.session_elapsed_s), MIN_VALID_WPM, MAX_VALID_WPM))
        else
            self.rollingWpm();

        const summary = SessionSummary{
            .book_id = self.session_book_id,
            .duration_s = self.session_elapsed_s,
            .pages_turned = self.session_pages,
            .words_read = self.session_words,
            .session_wpm = wpm,
        };
        self.session_active = false;
        return summary;
    }

    /// Computes rolling words-per-minute across recent valid page turns.
    pub fn rollingWpm(self: *const ReadingStats) u16 {
        if (self.wpm_sample_count == 0) return DEFAULT_WPM;
        var sum_words: u64 = 0;
        var sum_sec: u64 = 0;
        for (self.wpm_samples[0..self.wpm_sample_count]) |s| {
            sum_words += s.words;
            sum_sec += s.elapsed_s;
        }
        if (sum_sec == 0) return DEFAULT_WPM;
        const wpm = (sum_words * 60) / sum_sec;
        return @intCast(std.math.clamp(wpm, MIN_VALID_WPM, MAX_VALID_WPM));
    }

    /// Estimates remaining minutes to finish a book given remaining pages & words/page.
    pub fn estimateRemainingMinutes(self: *const ReadingStats, remaining_pages: u32, avg_words_per_page: u16) u32 {
        if (remaining_pages == 0 or avg_words_per_page == 0) return 0;
        const wpm: u64 = @max(self.rollingWpm(), MIN_VALID_WPM);
        const total_words: u64 = @as(u64, remaining_pages) * @as(u64, avg_words_per_page);
        const mins: u64 = (total_words +| (wpm - 1)) / wpm;
        return @intCast(@min(mins, std.math.maxInt(u32)));
    }

    pub fn secondsReadOnDay(self: *const ReadingStats, day_index: u32) u32 {
        for (self.days[0..self.day_count]) |d| {
            if (d.day_index == day_index) return d.seconds_read;
        }
        return 0;
    }

    /// Returns daily goal completion in 0..1000 permille for `today_day_index`.
    pub fn dailyGoalPermille(self: *const ReadingStats, today_day_index: u32) u16 {
        const goal_s: u64 = @as(u64, @max(self.daily_goal_minutes, 1)) * 60;
        const read_s: u64 = self.secondsReadOnDay(today_day_index);
        return @intCast(@min((read_s * 1000) / goal_s, 1000));
    }

    /// Computes active consecutive-day streak meeting `daily_goal_minutes`.
    /// If today's goal is not met yet, counts backward starting from yesterday.
    pub fn currentStreakDays(self: *const ReadingStats, today_day_index: u32) u16 {
        const goal_s: u32 = @as(u32, @max(self.daily_goal_minutes, 1)) * 60;
        var day: u32 = today_day_index;
        if (self.secondsReadOnDay(day) < goal_s) {
            if (day == 0) return 0;
            day -= 1;
        }
        var streak: u16 = 0;
        while (self.secondsReadOnDay(day) >= goal_s) {
            streak += 1;
            if (day == 0 or streak >= MAX_DAILY_LOG) break;
            day -= 1;
        }
        return streak;
    }

    /// Serializes stats snapshot into a CRC-32-protected binary record.
    pub fn serialize(self: *const ReadingStats, out: []u8) StatsError!usize {
        const needed: usize = 30 + @as(usize, self.wpm_sample_count) * 8 + @as(usize, self.day_count) * 12 + 4;
        if (out.len < needed) return error.BufferTooSmall;

        var pos: usize = 0;
        @memcpy(out[pos .. pos + 4], &STATS_MAGIC);
        pos += 4;
        std.mem.writeInt(u16, out[pos..][0..2], STATS_VERSION, .little);
        pos += 2;
        std.mem.writeInt(u16, out[pos..][0..2], self.daily_goal_minutes, .little);
        pos += 2;
        std.mem.writeInt(u16, out[pos..][0..2], self.longest_streak_days, .little);
        pos += 2;
        std.mem.writeInt(u64, out[pos..][0..8], self.total_seconds_read, .little);
        pos += 8;
        std.mem.writeInt(u64, out[pos..][0..8], self.total_pages_read, .little);
        pos += 8;
        out[pos] = self.wpm_sample_count;
        pos += 1;
        out[pos] = self.wpm_sample_head;
        pos += 1;
        out[pos] = self.day_count;
        pos += 1;
        out[pos] = 0;
        pos += 1;

        for (self.wpm_samples[0..self.wpm_sample_count]) |s| {
            std.mem.writeInt(u32, out[pos..][0..4], s.words, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], s.elapsed_s, .little);
            pos += 4;
        }
        for (self.days[0..self.day_count]) |d| {
            std.mem.writeInt(u32, out[pos..][0..4], d.day_index, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], d.seconds_read, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], d.pages_read, .little);
            pos += 4;
        }

        const crc = ieeeCrc32(out[0..pos]);
        std.mem.writeInt(u32, out[pos..][0..4], crc, .little);
        pos += 4;
        return pos;
    }

    pub fn deserialize(data: []const u8) StatsError!ReadingStats {
        if (data.len < 34) return error.CorruptPayload;
        if (!std.mem.eql(u8, data[0..4], &STATS_MAGIC)) return error.InvalidMagic;
        const ver = std.mem.readInt(u16, data[4..6], .little);
        if (ver != STATS_VERSION) return error.UnsupportedVersion;

        const payload_end = data.len - 4;
        const expected_crc = std.mem.readInt(u32, data[payload_end..][0..4], .little);
        if (ieeeCrc32(data[0..payload_end]) != expected_crc) return error.ChecksumMismatch;

        var st = ReadingStats.init();
        st.daily_goal_minutes = std.math.clamp(std.mem.readInt(u16, data[6..8], .little), 1, 600);
        st.longest_streak_days = std.mem.readInt(u16, data[8..10], .little);
        st.total_seconds_read = std.mem.readInt(u64, data[10..18], .little);
        st.total_pages_read = std.mem.readInt(u64, data[18..26], .little);
        st.wpm_sample_count = data[26];
        st.wpm_sample_head = data[27];
        st.day_count = data[28];

        if (st.wpm_sample_count > MAX_WPM_SAMPLES or st.day_count > MAX_DAILY_LOG) {
            return error.CorruptPayload;
        }
        if (st.wpm_sample_head >= MAX_WPM_SAMPLES) return error.CorruptPayload;
        if (st.wpm_sample_count < MAX_WPM_SAMPLES and st.wpm_sample_head != st.wpm_sample_count) {
            return error.CorruptPayload;
        }

        const expected_len: usize = 30 + @as(usize, st.wpm_sample_count) * 8 + @as(usize, st.day_count) * 12;
        if (expected_len != payload_end) return error.CorruptPayload;

        var pos: usize = 30;
        for (0..st.wpm_sample_count) |i| {
            st.wpm_samples[i] = .{
                .words = std.mem.readInt(u32, data[pos..][0..4], .little),
                .elapsed_s = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little),
            };
            pos += 8;
        }
        for (0..st.day_count) |i| {
            st.days[i] = .{
                .day_index = std.mem.readInt(u32, data[pos..][0..4], .little),
                .seconds_read = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little),
                .pages_read = std.mem.readInt(u32, data[pos + 8 ..][0..4], .little),
            };
            pos += 12;
        }
        return st;
    }

    fn pushWpmSample(self: *ReadingStats, words: u32, elapsed_s: u32) void {
        self.wpm_samples[self.wpm_sample_head] = .{ .words = words, .elapsed_s = elapsed_s };
        self.wpm_sample_head = @intCast((@as(usize, self.wpm_sample_head) + 1) % MAX_WPM_SAMPLES);
        if (self.wpm_sample_count < MAX_WPM_SAMPLES) {
            self.wpm_sample_count += 1;
        }
    }

    fn addDailyReading(self: *ReadingStats, day_index: u32, add_sec: u32, add_pages: u32) void {
        for (self.days[0..self.day_count]) |*d| {
            if (d.day_index == day_index) {
                d.seconds_read +|= add_sec;
                d.pages_read +|= add_pages;
                const streak = self.currentStreakDays(day_index);
                if (streak > self.longest_streak_days) self.longest_streak_days = streak;
                return;
            }
        }
        if (self.day_count < MAX_DAILY_LOG) {
            self.days[self.day_count] = .{
                .day_index = day_index,
                .seconds_read = add_sec,
                .pages_read = add_pages,
            };
            self.day_count += 1;
        } else {
            for (0..MAX_DAILY_LOG - 1) |i| {
                self.days[i] = self.days[i + 1];
            }
            self.days[MAX_DAILY_LOG - 1] = .{
                .day_index = day_index,
                .seconds_read = add_sec,
                .pages_read = add_pages,
            };
        }
        const streak = self.currentStreakDays(day_index);
        if (streak > self.longest_streak_days) self.longest_streak_days = streak;
    }
};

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

test "reading stats session WPM, ETA, daily goal, and multi-day streak" {
    var st = ReadingStats.init();
    st.setDailyGoalMinutes(10); // 600s/day

    // Day 100: 10 minutes reading at 300 WPM (250 words / 50s per page x 12 pages)
    const day100: u64 = 100 * 86400;
    st.beginSession(1, day100);
    for (1..13) |i| {
        st.recordPageTurn(250, day100 + @as(u64, @intCast(i)) * 50);
    }
    const sum1 = st.endSession(day100 + 600);
    try std.testing.expectEqual(@as(u32, 12), sum1.pages_turned);
    try std.testing.expectEqual(@as(u16, 300), st.rollingWpm());
    try std.testing.expectEqual(@as(u16, 1000), st.dailyGoalPermille(100));
    try std.testing.expectEqual(@as(u16, 1), st.currentStreakDays(100));

    // Day 101: another 10 minutes -> streak becomes 2!
    const day101: u64 = 101 * 86400;
    st.beginSession(1, day101);
    for (1..13) |i| {
        st.recordPageTurn(250, day101 + @as(u64, @intCast(i)) * 50);
    }
    _ = st.endSession(day101 + 600);
    try std.testing.expectEqual(@as(u16, 2), st.currentStreakDays(101));
    // Day 102 morning (not yet read today) still keeps active 2-day streak from yesterday!
    try std.testing.expectEqual(@as(u16, 2), st.currentStreakDays(102));
    // Day 103 (missed day 102) resets streak to 0.
    try std.testing.expectEqual(@as(u16, 0), st.currentStreakDays(103));
    try std.testing.expectEqual(@as(u16, 2), st.longest_streak_days);

    // Book ETA: 60 remaining pages * 300 words / 300 WPM = 60 minutes.
    try std.testing.expectEqual(@as(u32, 60), st.estimateRemainingMinutes(60, 300));
}

test "reading stats CRC-32 serialize/deserialize round-trip and corruption check" {
    var st = ReadingStats.init();
    st.setDailyGoalMinutes(20);
    const base_ts: u64 = 200 * 86400;
    st.beginSession(9, base_ts);
    st.recordPageTurn(240, base_ts + 60);
    st.recordPageTurn(260, base_ts + 120);
    _ = st.endSession(base_ts + 120);

    var buf: [1024]u8 = undefined;
    const len = try st.serialize(&buf);
    const restored = try ReadingStats.deserialize(buf[0..len]);

    try std.testing.expectEqual(st.daily_goal_minutes, restored.daily_goal_minutes);
    try std.testing.expectEqual(st.total_seconds_read, restored.total_seconds_read);
    try std.testing.expectEqual(st.total_pages_read, restored.total_pages_read);
    try std.testing.expectEqual(st.rollingWpm(), restored.rollingWpm());
    try std.testing.expectEqual(st.day_count, restored.day_count);

    // Bit flip caught by CRC-32.
    buf[len / 2] ^= 0x04;
    try std.testing.expectError(error.ChecksumMismatch, ReadingStats.deserialize(buf[0..len]));
    try std.testing.expectError(error.CorruptPayload, ReadingStats.deserialize(buf[0..10]));
}
