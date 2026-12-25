//! Feasycom FSC-BT1058 (QCC5181) virtual Bluetooth Audio Sink UART AT stub
//! wired to RA8P1 `SCI5_C` (`BT_UART_TX/RX/RTS/CTS`, `BT_PWR_EN`,
//! `BT_RESET_N`, `BT_SYS_CTRL`).
//!
//! Enforces the >= 100 ms `BT_SYS_CTRL` power-on delay and handles core
//! Feasycom AT commands (`AT`, `AT+VER`, `AT+NAME`, `AT+DEVSTAT`,
//! `AT+A2DPSTAT`, `AT+A2DPRES`, `AT+A2DPCFG`, `AT+I2SCFG`, media controls).
const std = @import("std");

pub const sci_channel: usize = 5;
pub const min_sys_ctrl_delay_ns: u64 = 100_000_000;

pub const A2dpState = enum(u8) {
    disconnected = 1,
    connecting = 2,
    connected = 3,
    streaming = 4,
};

pub const Telemetry = struct {
    powered: bool,
    ready: bool,
    a2dp_native_rate: bool,
    a2dp_state: A2dpState,
    sample_rate_hz: u32,
    command_count: u32,
    seq_violation_count: u32,
};

pub const FscBt1058 = struct {
    pwr_en: bool = true,
    reset_n: bool = true,
    sys_ctrl: bool = true,
    powered_since_ns: u64 = 0,
    seq_violation_count: u32 = 0,

    a2dp_native_rate: bool = false, // HW default AT+A2DPRES=1 (fixed 48k); 0 = native
    a2dp_state: A2dpState = .disconnected,
    sample_rate_hz: u32 = 48_000,
    i2s_cfg: u8 = 0,
    name_buf: [32]u8 = initName("RA8-EReader-BT"),
    name_len: usize = 14,
    command_count: u32 = 0,

    rx_line: [96]u8 = @splat(0),
    rx_len: usize = 0,
    rx_overflow: bool = false,
    tx_buf: [160]u8 = @splat(0),
    tx_len: usize = 0,

    fn initName(comptime s: []const u8) [32]u8 {
        var out: [32]u8 = @splat(0);
        @memcpy(out[0..s.len], s);
        return out;
    }

    pub fn setControlPins(self: *FscBt1058, pwr_en: bool, reset_n: bool, sys_ctrl: bool, now_ns: u64) void {
        if (pwr_en and !self.pwr_en) {
            self.powered_since_ns = now_ns;
        }
        if (sys_ctrl and !self.sys_ctrl) {
            if (!pwr_en or (now_ns -| self.powered_since_ns) < min_sys_ctrl_delay_ns) {
                self.seq_violation_count += 1;
            }
        }
        self.pwr_en = pwr_en;
        self.reset_n = reset_n;
        self.sys_ctrl = sys_ctrl;
        if (!pwr_en or !reset_n) {
            self.rx_len = 0;
            self.rx_overflow = false;
            self.tx_len = 0;
        }
    }

    pub fn isReady(self: *const FscBt1058) bool {
        return self.pwr_en and self.reset_n and self.sys_ctrl;
    }

    pub fn setStreamState(self: *FscBt1058, state: A2dpState, sample_rate_hz: u32) void {
        self.a2dp_state = state;
        self.sample_rate_hz = if (self.a2dp_native_rate) sample_rate_hz else 48_000;
    }

    /// Feed a single UART TX byte from RA8P1 SCI5 and return any immediate reply slice.
    pub fn feedByte(self: *FscBt1058, byte: u8) []const u8 {
        if (!self.isReady()) return &.{};
        if (byte == '\r' or byte == '\n') {
            if (self.rx_overflow) {
                self.rx_len = 0;
                self.rx_overflow = false;
                return "\r\nERROR\r\n";
            }
            if (self.rx_len == 0) return &.{};
            const cmd = self.rx_line[0..self.rx_len];
            self.rx_len = 0;
            return self.handleCommand(cmd);
        }
        if (self.rx_len < self.rx_line.len) {
            self.rx_line[self.rx_len] = byte;
            self.rx_len += 1;
        } else {
            self.rx_overflow = true;
        }
        return &.{};
    }

    pub fn feedSlice(self: *FscBt1058, bytes: []const u8, out: []u8) usize {
        var written: usize = 0;
        for (bytes) |b| {
            const reply = self.feedByte(b);
            if (reply.len > 0 and written + reply.len <= out.len) {
                @memcpy(out[written .. written + reply.len], reply);
                written += reply.len;
            }
        }
        return written;
    }

    pub fn sciFeedThunk(ctx: *anyopaque, byte: u8) []const u8 {
        const self: *FscBt1058 = @ptrCast(@alignCast(ctx));
        return self.feedByte(byte);
    }

    fn replyFmt(self: *FscBt1058, comptime fmt: []const u8, args: anytype) []const u8 {
        const slice = std.fmt.bufPrint(&self.tx_buf, fmt, args) catch return "\r\nERROR\r\n";
        self.tx_len = slice.len;
        return slice;
    }

    fn handleCommand(self: *FscBt1058, raw: []const u8) []const u8 {
        const cmd = std.mem.trim(u8, raw, " \t\r\n");
        self.command_count += 1;
        if (std.mem.eql(u8, cmd, "AT")) {
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+VER")) {
            return self.replyFmt("\r\n+VER=FSC-BT1058,QCC5181,V1.4.2\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+NAME")) {
            return self.replyFmt("\r\n+NAME={s}\r\nOK\r\n", .{self.name_buf[0..self.name_len]});
        }
        if (std.mem.startsWith(u8, cmd, "AT+NAME=")) {
            const val = cmd["AT+NAME=".len..];
            const n = @min(val.len, self.name_buf.len);
            @memcpy(self.name_buf[0..n], val[0..n]);
            self.name_len = n;
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPRES")) {
            const flag: u8 = if (self.a2dp_native_rate) 0 else 1;
            return self.replyFmt("\r\n+A2DPRES={d}\r\nOK\r\n", .{flag});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPRES=0")) {
            self.a2dp_native_rate = true;
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPRES=1")) {
            self.a2dp_native_rate = false;
            self.sample_rate_hz = 48_000;
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPSTAT")) {
            return self.replyFmt("\r\n+A2DPSTAT={d}\r\nOK\r\n", .{@backingInt(self.a2dp_state)});
        }
        if (std.mem.eql(u8, cmd, "AT+DEVSTAT")) {
            return self.replyFmt("\r\n+DEVSTAT=1\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+A2DPCFG")) {
            return self.replyFmt("\r\n+A2DPCFG=1F\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+I2SCFG")) {
            return self.replyFmt("\r\n+I2SCFG={d}\r\nOK\r\n", .{self.i2s_cfg});
        }
        if (std.mem.startsWith(u8, cmd, "AT+I2SCFG=")) {
            self.i2s_cfg = std.fmt.parseInt(u8, cmd["AT+I2SCFG=".len..], 10) catch return self.replyFmt("\r\nERROR\r\n", .{});
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        if (std.mem.eql(u8, cmd, "AT+PLAYPAUSE") or
            std.mem.eql(u8, cmd, "AT+FORWARD") or
            std.mem.eql(u8, cmd, "AT+BACKWARD") or
            std.mem.eql(u8, cmd, "AT+REBOOT"))
        {
            return self.replyFmt("\r\nOK\r\n", .{});
        }
        return self.replyFmt("\r\nERROR\r\n", .{});
    }

    pub fn telemetry(self: *const FscBt1058) Telemetry {
        return .{
            .powered = self.pwr_en,
            .ready = self.isReady(),
            .a2dp_native_rate = self.a2dp_native_rate,
            .a2dp_state = self.a2dp_state,
            .sample_rate_hz = self.sample_rate_hz,
            .command_count = self.command_count,
            .seq_violation_count = self.seq_violation_count,
        };
    }
};

test "FSC-BT1058 answers AT commands and enforces 100ms SYS_CTRL sequencing" {
    var bt = FscBt1058{};
    bt.setControlPins(false, false, false, 0);
    bt.setControlPins(true, true, false, 10_000_000);
    // Asserting SYS_CTRL after only 20 ms violates the 100 ms power-on spec
    bt.setControlPins(true, true, true, 30_000_000);
    try std.testing.expectEqual(@as(u32, 1), bt.seq_violation_count);

    var out: [128]u8 = undefined;
    const n1 = bt.feedSlice("AT+VER\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n1], "FSC-BT1058") != null);

    const n2 = bt.feedSlice("AT+A2DPRES=0\r\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out[0..n2], "OK") != null);
    bt.setStreamState(.streaming, 96_000);
    try std.testing.expectEqual(@as(u32, 96_000), bt.telemetry().sample_rate_hz);
}

test "FSC-BT1058 rejects overlong AT lines with ERROR and recovers for next command" {
    var bt = FscBt1058{};
    bt.setControlPins(true, true, false, 0);
    bt.setControlPins(true, true, true, 120_000_000);
    try std.testing.expectEqual(@as(u32, 0), bt.seq_violation_count);

    var long_cmd: [120]u8 = @splat('A');
    long_cmd[0] = 'A';
    long_cmd[1] = 'T';
    long_cmd[118] = '\r';
    long_cmd[119] = '\n';

    var out: [64]u8 = undefined;
    const n1 = bt.feedSlice(&long_cmd, &out);
    try std.testing.expectEqualStrings("\r\nERROR\r\n", out[0..n1]);

    // Subsequent normal AT command succeeds cleanly.
    const n2 = bt.feedSlice("AT\r\n", &out);
    try std.testing.expectEqualStrings("\r\nOK\r\n", out[0..n2]);
}
