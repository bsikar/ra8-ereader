//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Lock-free, zero-heap SPSC byte-stream transport over the shared non-cacheable
//! IPC SRAM window (`0x2218_0000..0x2219_0000`) defined in `ipc_layout.zig`.
//!
//! Connects Cortex-M85 (`cpu0`, `fw_os_audio.AudioClient`) and Cortex-M33
//! (`cpu1`, `fw_os_audio.AudioDaemon`) via two independent 8 KiB rings:
//! - `M85 -> M33`: `rpc_cmd_ctrl` (`0x2218_0300`) + `rpc_m85_to_m33_ring` (`0x2218_0400`)
//! - `M33 -> M85`: `rpc_evt_ctrl` (`0x2218_0380`) + `rpc_m33_to_m85_ring` (`0x2218_2400`)

const std = @import("std");
const builtin = @import("builtin");
const ipc_layout = @import("ipc_layout.zig");

pub const ring_capacity: u32 = ipc_layout.rpc_m85_to_m33_ring.size;
pub const ring_mask: u32 = ring_capacity - 1;

comptime {
    if (ipc_layout.rpc_m85_to_m33_ring.size != ipc_layout.rpc_m33_to_m85_ring.size) {
        @compileError("M85->M33 and M33->M85 RPC rings must have equal power-of-two capacity");
    }
    if (!std.math.isPowerOfTwo(ring_capacity)) {
        @compileError("RPC ring capacity must be power-of-two");
    }
}

fn memoryBarrier() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
}

/// Single-direction SPSC byte ring backed by cacheline-separated `SpscRingCtrl`
/// and a power-of-two byte buffer.
pub const SpscRing = struct {
    ctrl: *volatile ipc_layout.SpscRingCtrl,
    buf: [*]volatile u8,
    cap: u32 = ring_capacity,

    pub fn initHardware(ctrl_addr: usize, buf_addr: usize) SpscRing {
        return .{
            .ctrl = @ptrFromInt(ctrl_addr),
            .buf = @ptrFromInt(buf_addr),
            .cap = ring_capacity,
        };
    }

    pub fn initSlice(ctrl: *ipc_layout.SpscRingCtrl, buf: []u8) SpscRing {
        return .{
            .ctrl = ctrl,
            .buf = buf.ptr,
            .cap = @intCast(buf.len),
        };
    }

    /// Reset producer/consumer indices (call once on cold boot before peers run).
    pub fn reset(self: *const SpscRing) void {
        self.ctrl.head = 0;
        self.ctrl.tail = 0;
        self.ctrl.capacity = self.cap;
        self.ctrl.dropped_frames = 0;
        self.ctrl.seq_errors = 0;
        memoryBarrier();
    }

    pub fn available(self: *const SpscRing) usize {
        const head = self.ctrl.head;
        const tail = self.ctrl.tail;
        return @intCast(head -% tail);
    }

    pub fn freeSpace(self: *const SpscRing) usize {
        const used = self.available();
        if (used >= self.cap) return 0;
        return @as(usize, self.cap) - used;
    }

    /// Write all of `bytes`, or none and return `false` if ring space is insufficient.
    pub fn writeAll(self: *const SpscRing, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        const head = self.ctrl.head;
        const tail = self.ctrl.tail;
        const used: u32 = head -% tail;
        if (used > self.cap) {
            self.ctrl.seq_errors +%= 1;
            return false;
        }
        const free: usize = @as(usize, self.cap) - @as(usize, used);
        if (bytes.len > free) {
            self.ctrl.dropped_frames +%= 1;
            return false;
        }
        const mask: u32 = self.cap - 1;
        for (bytes, 0..) |b, i| {
            const idx: usize = @intCast((head +% @as(u32, @intCast(i))) & mask);
            self.buf[idx] = b;
        }
        memoryBarrier();
        self.ctrl.head = head +% @as(u32, @intCast(bytes.len));
        memoryBarrier();
        return true;
    }

    /// Read up to `into.len` bytes from the ring; returns count copied.
    pub fn read(self: *const SpscRing, into: []u8) usize {
        if (into.len == 0) return 0;
        const head = self.ctrl.head;
        const tail = self.ctrl.tail;
        const avail_u32: u32 = head -% tail;
        if (avail_u32 == 0) return 0;
        if (avail_u32 > self.cap) {
            self.ctrl.seq_errors +%= 1;
            return 0;
        }
        memoryBarrier();
        const to_read: usize = @min(into.len, @as(usize, avail_u32));
        const mask: u32 = self.cap - 1;
        for (0..to_read) |i| {
            const idx: usize = @intCast((tail +% @as(u32, @intCast(i))) & mask);
            into[i] = self.buf[idx];
        }
        memoryBarrier();
        self.ctrl.tail = tail +% @as(u32, @intCast(to_read));
        memoryBarrier();
        return to_read;
    }
};

/// Bidirectional shared-SRAM RPC byte channel for either `cpu0` or `cpu1`.
pub const SharedRpcChannel = struct {
    tx: SpscRing,
    rx: SpscRing,

    pub fn cpu0Hardware() SharedRpcChannel {
        return .{
            .tx = SpscRing.initHardware(ipc_layout.rpc_cmd_ctrl.base, ipc_layout.rpc_m85_to_m33_ring.base),
            .rx = SpscRing.initHardware(ipc_layout.rpc_evt_ctrl.base, ipc_layout.rpc_m33_to_m85_ring.base),
        };
    }

    pub fn cpu1Hardware() SharedRpcChannel {
        return .{
            .tx = SpscRing.initHardware(ipc_layout.rpc_evt_ctrl.base, ipc_layout.rpc_m33_to_m85_ring.base),
            .rx = SpscRing.initHardware(ipc_layout.rpc_cmd_ctrl.base, ipc_layout.rpc_m85_to_m33_ring.base),
        };
    }

    pub fn resetBoth(self: *const SharedRpcChannel) void {
        self.tx.reset();
        self.rx.reset();
    }

    pub fn send(self: *const SharedRpcChannel, bytes: []const u8) bool {
        return self.tx.writeAll(bytes);
    }

    pub fn receive(self: *const SharedRpcChannel, into: []u8) usize {
        return self.rx.read(into);
    }

    pub fn poll(self: *const SharedRpcChannel) usize {
        return self.rx.available();
    }
};

/// Host/test loopback pair backed by stack/static storage matching hardware ring layout.
pub const LoopbackPair = struct {
    cmd_ctrl: ipc_layout.SpscRingCtrl = .{},
    evt_ctrl: ipc_layout.SpscRingCtrl = .{},
    cmd_buf: [ring_capacity]u8 = @splat(0),
    evt_buf: [ring_capacity]u8 = @splat(0),

    pub fn init(self: *LoopbackPair) void {
        self.cmd_ctrl = .{ .capacity = ring_capacity };
        self.evt_ctrl = .{ .capacity = ring_capacity };
    }

    pub fn cpu0Channel(self: *LoopbackPair) SharedRpcChannel {
        return .{
            .tx = SpscRing.initSlice(&self.cmd_ctrl, &self.cmd_buf),
            .rx = SpscRing.initSlice(&self.evt_ctrl, &self.evt_buf),
        };
    }

    pub fn cpu1Channel(self: *LoopbackPair) SharedRpcChannel {
        return .{
            .tx = SpscRing.initSlice(&self.evt_ctrl, &self.evt_buf),
            .rx = SpscRing.initSlice(&self.cmd_ctrl, &self.cmd_buf),
        };
    }
};

test "SharedRpcChannel transfers bidirectional byte streams with wraparound and backpressure" {
    var pair: LoopbackPair = .{};
    pair.init();
    const c0 = pair.cpu0Channel();
    const c1 = pair.cpu1Channel();

    try std.testing.expectEqual(@as(usize, 0), c0.poll());
    try std.testing.expectEqual(@as(usize, 0), c1.poll());

    try std.testing.expect(c0.send("hello-cpu1"));
    try std.testing.expectEqual(@as(usize, 10), c1.poll());

    var rx_buf: [32]u8 = undefined;
    const n1 = c1.receive(&rx_buf);
    try std.testing.expectEqualStrings("hello-cpu1", rx_buf[0..n1]);
    try std.testing.expectEqual(@as(usize, 0), c1.poll());

    try std.testing.expect(c1.send("ack-cpu0"));
    const n0 = c0.receive(&rx_buf);
    try std.testing.expectEqualStrings("ack-cpu0", rx_buf[0..n0]);

    // Verify wraparound across 8 KiB ring boundary.
    var chunk: [256]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate(i ^ 0x5A);
    var out: [256]u8 = undefined;
    var round: usize = 0;
    while (round < 40) : (round += 1) {
        try std.testing.expect(c0.send(&chunk));
        const got = c1.receive(&out);
        try std.testing.expectEqual(@as(usize, 256), got);
        try std.testing.expectEqualSlices(u8, &chunk, &out);
    }

    // Backpressure: filling past capacity fails atomically without partial write.
    var big: [4096]u8 = @splat(0xAA);
    try std.testing.expect(c0.send(&big));
    try std.testing.expect(c0.send(&big));
    try std.testing.expect(!c0.send("overflow"));
    try std.testing.expectEqual(@as(u32, 1), pair.cmd_ctrl.dropped_frames);
}
