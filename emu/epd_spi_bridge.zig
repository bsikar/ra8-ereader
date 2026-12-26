//! Lightweight SPI1 guest-to-EPD bridge (`0x4035_C100`).
//! Decodes RLE-compressed 4-bit gray4 frame streams written by CPU0 firmware
//! directly into `EpdPanel.staging` and commits refreshes gated by `TPS651851`.
const epd_panel = @import("epd_panel.zig");

pub const EpdSpiBridge = struct {
    pub const cmd_begin_frame: u8 = 0xF1;
    pub const cmd_rle_run: u8 = 0xF2;
    pub const cmd_lit_run: u8 = 0xF3;
    pub const cmd_commit: u8 = 0xF4;

    const ParseState = enum(u8) {
        idle,
        rle_count,
        rle_value,
        lit_count,
        lit_bytes,
        commit_mode,
    };

    state: ParseState = .idle,
    cursor: usize = 0,
    pending_count: usize = 0,
    frames_received: u32 = 0,

    fn decodeMode(raw: u8) epd_panel.RefreshMode {
        return switch (raw) {
            1 => .a2,
            2 => .du,
            3 => .gc4,
            4 => .gc16,
            5 => .glr16,
            6 => .eclipse,
            else => .gc16,
        };
    }

    pub fn onByte(self: *EpdSpiBridge, panel: *epd_panel.EpdPanel, hv_ok: bool, byte: u8) u8 {
        switch (self.state) {
            .idle => switch (byte) {
                cmd_begin_frame => {
                    self.cursor = 0;
                    return 0xA1;
                },
                cmd_rle_run => {
                    self.state = .rle_count;
                    return 0xA2;
                },
                cmd_lit_run => {
                    self.state = .lit_count;
                    return 0xA3;
                },
                cmd_commit => {
                    self.state = .commit_mode;
                    return 0xA4;
                },
                else => return 0x00,
            },
            .rle_count => {
                self.pending_count = @as(usize, byte) + 1;
                self.state = .rle_value;
                return 0x00;
            },
            .rle_value => {
                const avail = panel.staging.len -| self.cursor;
                const n = @min(self.pending_count, avail);
                if (n > 0) {
                    @memset(panel.staging[self.cursor .. self.cursor + n], byte);
                    self.cursor += n;
                }
                self.pending_count = 0;
                self.state = .idle;
                return 0x00;
            },
            .lit_count => {
                self.pending_count = @as(usize, byte) + 1;
                self.state = .lit_bytes;
                return 0x00;
            },
            .lit_bytes => {
                if (self.cursor < panel.staging.len) {
                    panel.staging[self.cursor] = byte;
                    self.cursor += 1;
                }
                self.pending_count -= 1;
                if (self.pending_count == 0) {
                    self.state = .idle;
                }
                return 0x00;
            },
            .commit_mode => {
                self.state = .idle;
                panel.dirty = .{ .x = 0, .y = 0, .w = epd_panel.width, .h = epd_panel.height };
                if (panel.commitRefresh(decodeMode(byte), hv_ok)) {
                    self.frames_received +|= 1;
                    return 0x01;
                }
                return 0xFF;
            },
        }
    }
};
