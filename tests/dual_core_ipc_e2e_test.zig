// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cross-subsystem dual-core IPC, power/bus safety, audio foldback/transition,
//! monotonic SNTP streak protection, and atomic FAT32 crash-rollback E2E suite.
//!
//! Exercises `src/board/` together with real `fw_drv_power`, `fw_drv_audio`,
//! `fw_drv_rtc`, and `fw_drv_comms` from `bsikar/ra8-firmware`.

const std = @import("std");
const testing = std.testing;
const board = @import("board");
const power = @import("fw_drv_power");
const audio = @import("fw_drv_audio");
const rtc = @import("fw_drv_rtc");
const comms = @import("fw_drv_comms");

const ipc_layout = board.ipc_layout;
const bsp = board.bsp_bindings;
const hal_mmio = board.hal_mmio;
const board_i2c = board.i2c;
const pinmux = board.pinmux;

const frame_magic: u16 = 0xA855;
const frame_header_len: u32 = 12; // magic(2) + opcode(1) + flags(1) + seq(2) + len(2) + crc32(4)
const max_frame_payload: usize = 128;

const IpcOpcode = enum(u8) {
    ping = 0x01,
    audio_thermal_foldback = 0x10,
    audio_rate_switch = 0x11,
    power_brownout_alert = 0x20,
    rtc_streak_sync = 0x30,
    storage_commit_ack = 0x40,
};

const RingError = error{
    RingFull,
    PayloadTooLarge,
    Empty,
    BadMagic,
    TruncatedFrame,
    CrcMismatch,
    SequenceError,
};

const DecodedFrame = struct {
    opcode: IpcOpcode,
    flags: u8,
    seq: u16,
    payload: [max_frame_payload]u8 = @splat(0),
    payload_len: usize = 0,
};

const FramedSpscRing = struct {
    ctrl: ipc_layout.SpscRingCtrl = .{ .capacity = ipc_layout.rpc_m85_to_m33_ring.size },
    buf: [ipc_layout.rpc_m85_to_m33_ring.size]u8 = @splat(0),
    next_tx_seq: u16 = 0,
    expected_rx_seq: u16 = 0,

    fn mask(self: *const FramedSpscRing) u32 {
        return self.ctrl.capacity - 1;
    }

    fn usedBytes(self: *const FramedSpscRing) u32 {
        return self.ctrl.head -% self.ctrl.tail;
    }

    fn freeBytes(self: *const FramedSpscRing) u32 {
        return self.ctrl.capacity -| self.usedBytes();
    }

    fn writeWrapped(self: *FramedSpscRing, start_pos: u32, data: []const u8) void {
        const m = self.mask();
        var pos = start_pos;
        for (data) |byte| {
            self.buf[pos & m] = byte;
            pos +%= 1;
        }
    }

    fn readWrapped(self: *const FramedSpscRing, start_pos: u32, out: []u8) void {
        const m = self.mask();
        var pos = start_pos;
        for (out) |*slot| {
            slot.* = self.buf[pos & m];
            pos +%= 1;
        }
    }

    fn pushFrame(self: *FramedSpscRing, opcode: IpcOpcode, flags: u8, payload: []const u8) RingError!u16 {
        if (payload.len > max_frame_payload) return error.PayloadTooLarge;
        const total_len: u32 = @intCast(frame_header_len + payload.len);
        if (total_len > self.freeBytes()) {
            self.ctrl.dropped_frames +|= 1;
            return error.RingFull;
        }

        const seq = self.next_tx_seq;
        var hdr: [frame_header_len]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], frame_magic, .little);
        hdr[2] = @backingInt(opcode);
        hdr[3] = flags;
        std.mem.writeInt(u16, hdr[4..6], seq, .little);
        std.mem.writeInt(u16, hdr[6..8], @intCast(payload.len), .little);

        var crc = std.hash.Crc32.init();
        crc.update(hdr[0..8]);
        crc.update(payload);
        std.mem.writeInt(u32, hdr[8..12], crc.final(), .little);

        const pos = self.ctrl.head;
        self.writeWrapped(pos, &hdr);
        self.writeWrapped(pos +% frame_header_len, payload);
        self.ctrl.head = pos +% total_len;
        self.next_tx_seq +%= 1;
        return seq;
    }

    fn popFrame(self: *FramedSpscRing) RingError!DecodedFrame {
        const avail = self.usedBytes();
        if (avail == 0) return error.Empty;
        if (avail < frame_header_len) {
            self.ctrl.dropped_frames +|= 1;
            self.ctrl.tail = self.ctrl.head;
            return error.TruncatedFrame;
        }

        var hdr: [frame_header_len]u8 = undefined;
        self.readWrapped(self.ctrl.tail, &hdr);

        const magic = std.mem.readInt(u16, hdr[0..2], .little);
        if (magic != frame_magic) {
            self.ctrl.dropped_frames +|= 1;
            self.ctrl.tail = self.ctrl.head;
            return error.BadMagic;
        }

        const payload_len: usize = std.mem.readInt(u16, hdr[6..8], .little);
        const total_len: u32 = @intCast(frame_header_len + payload_len);
        if (payload_len > max_frame_payload or total_len > avail) {
            self.ctrl.dropped_frames +|= 1;
            self.ctrl.tail = self.ctrl.head;
            return error.TruncatedFrame;
        }

        var out = DecodedFrame{
            .opcode = std.enums.fromInt(IpcOpcode, hdr[2]) orelse {
                self.ctrl.dropped_frames +|= 1;
                self.ctrl.tail = self.ctrl.tail +% total_len;
                return error.BadMagic;
            },
            .flags = hdr[3],
            .seq = std.mem.readInt(u16, hdr[4..6], .little),
            .payload_len = payload_len,
        };
        self.readWrapped(self.ctrl.tail +% frame_header_len, out.payload[0..payload_len]);
        self.ctrl.tail = self.ctrl.tail +% total_len;

        const stored_crc = std.mem.readInt(u32, hdr[8..12], .little);
        var calc = std.hash.Crc32.init();
        calc.update(hdr[0..8]);
        calc.update(out.payload[0..payload_len]);
        if (calc.final() != stored_crc) {
            self.ctrl.dropped_frames +|= 1;
            return error.CrcMismatch;
        }

        if (out.seq != self.expected_rx_seq) {
            self.ctrl.seq_errors +|= 1;
            self.expected_rx_seq = out.seq +% 1;
            return error.SequenceError;
        }
        self.expected_rx_seq +%= 1;
        return out;
    }
};

const BoardMockMmio = struct {
    port_in: [16]u32 = @splat(0),
    tx_bytes: [64]u8 = @splat(0),
    tx_len: usize = 0,
    rx_byte: u8 = 0x5A,

    fn bus(self: *BoardMockMmio) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = onBarrier,
        };
    }

    fn setPinHigh(self: *BoardMockMmio, port: board.mcu.PortId, high: bool) void {
        const bit: u32 = @as(u32, 1) << port.pin;
        if (high) {
            self.port_in[port.bank] |= bit;
        } else {
            self.port_in[port.bank] &= ~bit;
        }
    }

    fn r8(raw: *anyopaque, addr: usize) u8 {
        const self: *BoardMockMmio = @ptrCast(@alignCast(raw));
        for (0..3) |ch| {
            const base = hal_mmio.riic.base(@intCast(ch)) orelse continue;
            if (addr == base + hal_mmio.riic.off_iccr2) return 0x00;
            if (addr == base + hal_mmio.riic.off_icsr2) return hal_mmio.riic.icsr2_tdre;
            if (addr == base + hal_mmio.riic.off_icdrr) return self.rx_byte;
        }
        return 0;
    }

    fn w8(raw: *anyopaque, addr: usize, val: u8) void {
        const self: *BoardMockMmio = @ptrCast(@alignCast(raw));
        for (0..3) |ch| {
            const base = hal_mmio.riic.base(@intCast(ch)) orelse continue;
            if (addr == base + hal_mmio.riic.off_icdrt) {
                if (self.tx_len < self.tx_bytes.len) {
                    self.tx_bytes[self.tx_len] = val;
                    self.tx_len += 1;
                }
            }
        }
    }

    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }

    fn w16(_: *anyopaque, _: usize, _: u16) void {}

    fn r32(raw: *anyopaque, addr: usize) u32 {
        const self: *BoardMockMmio = @ptrCast(@alignCast(raw));
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            return self.port_in[bank];
        }
        return 0;
    }

    fn w32(_: *anyopaque, _: usize, _: u32) void {}

    fn onBarrier(_: *anyopaque) void {}
};

const PowerLossFat32Disk = struct {
    sectors: [32][comms.SECTOR_SIZE]u8 = @splat(@splat(0)),
    inserted: bool = true,
    write_protected: bool = false,
    sync_calls: u32 = 0,
    writes_seen: u32 = 0,
    fail_write_after: ?u32 = null,
    corrupt_read_lba: ?u32 = null,

    fn initFormatted() PowerLossFat32Disk {
        var d = PowerLossFat32Disk{};
        var bpb = &d.sectors[0];
        std.mem.writeInt(u16, bpb[11..13], 512, .little);
        bpb[13] = 1;
        std.mem.writeInt(u16, bpb[14..16], 2, .little);
        bpb[16] = 2;
        std.mem.writeInt(u32, bpb[32..36], 32, .little);
        std.mem.writeInt(u32, bpb[36..40], 2, .little);
        std.mem.writeInt(u32, bpb[44..48], 2, .little);
        bpb[510] = 0x55;
        bpb[511] = 0xAA;
        d.setFatBoth(0, 0x0FFF_FFF8);
        d.setFatBoth(1, 0x0FFF_FFFF);
        d.setFatBoth(2, 0x0FFF_FFFF);
        return d;
    }

    fn setFatBoth(self: *PowerLossFat32Disk, cluster: u32, val: u32) void {
        const sec_off = (cluster * 4) / 512;
        const ent_off = (cluster * 4) % 512;
        std.mem.writeInt(u32, self.sectors[2 + sec_off][ent_off..][0..4], val, .little);
        std.mem.writeInt(u32, self.sectors[4 + sec_off][ent_off..][0..4], val, .little);
    }

    fn io(self: *PowerLossFat32Disk) comms.BlockIo {
        return .{
            .ptr = @ptrCast(self),
            .isCardInserted = isInsertedFn,
            .isWriteProtected = isWriteProtectedFn,
            .readCidCsd = readCidCsdFn,
            .readSector = readSectorFn,
            .writeSector = writeSectorFn,
            .syncHardware = syncHardwareFn,
        };
    }

    fn isInsertedFn(raw: *anyopaque) bool {
        const self: *PowerLossFat32Disk = @ptrCast(@alignCast(raw));
        return self.inserted;
    }

    fn isWriteProtectedFn(raw: *anyopaque) bool {
        const self: *PowerLossFat32Disk = @ptrCast(@alignCast(raw));
        return self.write_protected;
    }

    fn readCidCsdFn(_: *anyopaque, cid: *[16]u8, csd: *[16]u8) comms.BusError!void {
        @memset(cid, 0);
        @memset(csd, 0);
    }

    fn readSectorFn(raw: *anyopaque, lba: u32, out: *[comms.SECTOR_SIZE]u8) comms.BusError!void {
        const self: *PowerLossFat32Disk = @ptrCast(@alignCast(raw));
        if (lba >= self.sectors.len) return comms.BusError.OutOfRange;
        out.* = self.sectors[lba];
        if (self.corrupt_read_lba) |bad_lba| {
            if (lba == bad_lba) out[5] ^= 0x80;
        }
    }

    fn writeSectorFn(raw: *anyopaque, lba: u32, data: *const [comms.SECTOR_SIZE]u8) comms.BusError!void {
        const self: *PowerLossFat32Disk = @ptrCast(@alignCast(raw));
        if (self.write_protected) return comms.BusError.WriteProtected;
        if (lba >= self.sectors.len) return comms.BusError.OutOfRange;
        if (self.fail_write_after) |limit| {
            if (self.writes_seen >= limit) return comms.BusError.IoError;
        }
        self.writes_seen += 1;
        self.sectors[lba] = data.*;
    }

    fn syncHardwareFn(raw: *anyopaque) comms.BusError!void {
        const self: *PowerLossFat32Disk = @ptrCast(@alignCast(raw));
        self.sync_calls += 1;
    }
};

test "E2E 1: dual-core IPC mailbox/ring wrap framing and CRC-32 torn-frame rejection" {
    try ipc_layout.validateAll();
    try testing.expectEqual(@as(u32, 0x5241_3849), ipc_layout.mailbox_magic);
    try testing.expect(ipc_layout.cpu0_ipc_mpu_region.execute_never);
    try testing.expect(ipc_layout.cpu1_ipc_mpu_region.execute_never);

    var mbox = ipc_layout.MailboxHeader{};
    mbox.cpu0_state = 1;
    mbox.cpu0_doorbell +%= 1;
    mbox.cpu1_magic_ack = ipc_layout.mailbox_magic;
    mbox.cpu1_ready = 1;
    try testing.expectEqual(mbox.magic, mbox.cpu1_magic_ack);

    var cmd_ring = FramedSpscRing{};
    var evt_ring = FramedSpscRing{};

    // Force head/tail close to the 8 KiB ring boundary to verify wrap-around framing.
    cmd_ring.ctrl.head = ipc_layout.rpc_m85_to_m33_ring.size - 10;
    cmd_ring.ctrl.tail = cmd_ring.ctrl.head;

    const payload = "FOLD_TO_PORTABLE:52500mC";
    const s0 = try cmd_ring.pushFrame(.audio_thermal_foldback, 0x01, payload);
    try testing.expectEqual(@as(u16, 0), s0);
    const rx0 = try cmd_ring.popFrame();
    try testing.expectEqual(IpcOpcode.audio_thermal_foldback, rx0.opcode);
    try testing.expectEqualStrings(payload, rx0.payload[0..rx0.payload_len]);

    // Torn-frame / bit-flip CRC-32 rejection across wrapped payload bytes.
    _ = try cmd_ring.pushFrame(.audio_rate_switch, 0x00, "DSD256");
    const corrupt_pos = (cmd_ring.ctrl.tail +% frame_header_len +% 2) & cmd_ring.mask();
    cmd_ring.buf[corrupt_pos] ^= 0x01;
    try testing.expectError(error.CrcMismatch, cmd_ring.popFrame());
    try testing.expectEqual(@as(u32, 1), cmd_ring.ctrl.dropped_frames);

    // Truncated torn write (producer died mid-header): rejected cleanly and ring resets tail.
    cmd_ring.ctrl.head = cmd_ring.ctrl.tail +% 5;
    try testing.expectError(error.TruncatedFrame, cmd_ring.popFrame());
    try testing.expectEqual(@as(u32, 2), cmd_ring.ctrl.dropped_frames);
    try testing.expectEqual(cmd_ring.ctrl.head, cmd_ring.ctrl.tail);

    // Event ring M33 -> M85 round-trip works cleanly after recovery.
    _ = try evt_ring.pushFrame(.storage_commit_ack, 0x02, "OK");
    const ev = try evt_ring.popFrame();
    try testing.expectEqual(IpcOpcode.storage_commit_ack, ev.opcode);
    try testing.expectEqualStrings("OK", ev.payload[0..ev.payload_len]);
}

test "E2E 2: BQ25798 TPS25751S 4CC proxy routing and PCA9306 isolator veto" {
    var mmio = BoardMockMmio{};
    var pwr_bus = bsp.HardwareRiicBus.init(mmio.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    var sens_bus = bsp.HardwareRiicBus.init(mmio.bus(), .i2c_sens) orelse return error.TestUnexpectedResult;

    // Safety invariant: direct MCU I2C access to private BQ25798 (0x6B) is strictly forbidden.
    try testing.expectError(error.ProxyRequired, pwr_bus.checkAccessPolicy(board_i2c.addr.bq25798));
    try testing.expectError(error.ProxyRequired, pwr_bus.write(board_i2c.addr.bq25798, &.{0x00}));

    // Safety invariant: PCA9306 isolator blocks ES9039Q2M (0x48) & TPS651851 (0x68) while rails are OFF.
    try testing.expectError(error.IsolatorDisabled, sens_bus.checkAccessPolicy(board_i2c.addr.es9039q2m));
    try testing.expectError(error.IsolatorDisabled, pwr_bus.checkAccessPolicy(board_i2c.addr.tps651851));

    // Enabling AUDIO_DIG_EN opens U404/U424 PCA9306 for ES9039Q2M while PERIPH_5V_EN remains vetoed.
    const audio_en_pin = (pinmux.findBySignal("AUDIO_DIG_EN") orelse return error.TestUnexpectedResult).port;
    const periph_5v_pin = (pinmux.findBySignal("PERIPH_5V_EN") orelse return error.TestUnexpectedResult).port;
    mmio.setPinHigh(audio_en_pin, true);
    try sens_bus.checkAccessPolicy(board_i2c.addr.es9039q2m);
    try testing.expectError(error.IsolatorDisabled, pwr_bus.checkAccessPolicy(board_i2c.addr.tps651851));

    mmio.setPinHigh(periph_5v_pin, true);
    try pwr_bus.checkAccessPolicy(board_i2c.addr.tps651851);

    // Board TPS25751ProxyI2cBus routes BQ25798 via TPS25751S 0x20 CMD1/DATA1 and rejects stray targets.
    var board_proxy = bsp.Tps25751ProxyI2cBus.init(&pwr_bus);
    try testing.expectError(error.Nack, board_proxy.write(board_i2c.addr.es9039q2m, &.{0x01}));
    try board_proxy.write(board_i2c.addr.bq25798, &.{ 0x10, 0xAA });
    try testing.expect(mmio.tx_len >= 10);

    // Full fw_drv_power TPS25751S -> BQ25798 4CC proxy telemetry verification.
    var i2c_mock = power.mock.MockI2c{};
    var private_chg = power.mock.MockI2cDevice{ .addr = power.bq25798.default_addr, .present = true };
    private_chg.setReg8(power.bq25798.reg.part_info, (@as(u8, power.bq25798.part_number_bq25798) << 3) | 0x01);
    private_chg.setReg16Be(power.bq25798.reg.vbus_adc, 20_000);
    private_chg.setReg16Be(power.bq25798.reg.vbat_adc, 7_820);
    private_chg.setReg16Be(power.bq25798.reg.vsys_adc, 7_900);
    private_chg.setReg16Be(power.bq25798.reg.ibat_adc, 1_450);

    const pd_dev = i2c_mock.addDevice(power.tps25751s.default_addr_port_a);
    pd_dev.block_mode = true;
    pd_dev.proxy_target = &private_chg;
    pd_dev.setBlock(power.tps25751s.reg.mode, "APP ");
    pd_dev.setBlock(power.tps25751s.reg.power_status, &.{ 0x03 | (0x02 << 2), 0x00 });
    var pdo_buf: [6]u8 = @splat(0);
    std.mem.writeInt(u32, pdo_buf[0..4], power.tps25751s.Pdo.encodeFixed(20_000, 3_000), .little);
    pd_dev.setBlock(power.tps25751s.reg.active_contract_pdo, &pdo_buf);
    var rdo_buf: [6]u8 = @splat(0);
    std.mem.writeInt(u32, rdo_buf[0..4], power.tps25751s.Rdo.encodeFixed(4, 3_000, 3_000, false), .little);
    pd_dev.setBlock(power.tps25751s.reg.active_contract_rdo, &rdo_buf);
    const zero_ev: [11]u8 = @splat(0);
    pd_dev.setBlock(power.tps25751s.reg.int_event1, &zero_ev);
    pd_dev.setBlock(power.tps25751s.reg.liquid_detection, &.{ 0x00, 0x00 });

    var clk = power.mock.MockClock{};
    var pd = try power.Tps25751s.init(i2c_mock.interface(), power.tps25751s.default_addr_port_a, null, null);
    var pd_proxy = pd.i2cProxy(clk.interface());
    var ce_pin = power.mock.MockGpio{ .level = .high };
    const chg = power.Bq25798.init(pd_proxy.interface(), power.bq25798.default_addr, ce_pin.interface());
    const dev_rev = try chg.verifyPartId();
    try testing.expectEqual(@as(u3, 1), dev_rev);
    const telem = try chg.readAdc();
    try testing.expectEqual(@as(u16, 20_000), telem.vbus_mv);
    try testing.expectEqual(@as(u16, 7_820), telem.vbat_mv);
}

test "E2E 3: thermal/brownout audio foldback over IPC and mute-to-silence before sample-rate swap" {
    var pwr_i2c = power.mock.MockI2c{};
    const tmp_dev = pwr_i2c.addDevice(power.tmp1075.default_addr);
    tmp_dev.word16_mode = true;
    tmp_dev.word16_big_endian = true;
    tmp_dev.setReg16Be(power.tmp1075.reg.die_id, 0x7500);
    tmp_dev.setReg16Be(power.tmp1075.reg.temp, try power.tmp1075.encodeTempRaw(52_500));

    const tmp = power.Tmp1075.init(pwr_i2c.interface(), power.tmp1075.default_addr, null);
    const temp_mc = try tmp.readTempMilliC();
    try testing.expectEqual(@as(i32, 52_500), temp_mc);

    const brownout_contract = power.tps25751s.Contract{
        .voltage_mv = 5_000,
        .current_ma = 1_500,
        .power_mw = 7_500,
        .desktop_amp_capable = false,
    };
    var thermal_policy = try power.tmp1075.ThermalPolicy.init(.{});
    _ = thermal_policy.evaluate(temp_mc);
    try testing.expect(!power.desktopAmpAllowed(brownout_contract, thermal_policy));

    // CPU0 sends foldback IPC command to CPU1 over framed SPSC ring.
    var cmd_ring = FramedSpscRing{};
    var cmd_payload: [4]u8 = undefined;
    std.mem.writeInt(i32, &cmd_payload, temp_mc, .little);
    _ = try cmd_ring.pushFrame(.audio_thermal_foldback, 0x01, &cmd_payload);
    const rx = try cmd_ring.popFrame();
    const rx_temp_mc = std.mem.readInt(i32, rx.payload[0..4], .little);

    // CPU1 advances AmpProtectionFsm: folds back desktop HV -> portable, then mutes on 62 C critical.
    var prot = try audio.AmpProtectionFsm.init(.{});
    const act_fold = prot.step(.{
        .now_ms = 1_000,
        .board_temp_mc = rx_temp_mc,
        .mode = .desktop_12v0,
    });
    try testing.expectEqual(audio.amp_protection.ProtectionAction.foldback_portable, act_fold);
    try testing.expect(!prot.allowsDesktopHv());

    const act_crit = prot.step(.{
        .now_ms = 2_000,
        .board_temp_mc = 62_000,
        .mode = .portable,
    });
    try testing.expectEqual(audio.amp_protection.ProtectionAction.emergency_mute_off, act_crit);
    try testing.expectEqual(audio.amp_protection.ProtectionState.cooling_down, prot.state);

    // CPU1 RateTransitionFsm strictly ramps output to exact digital silence before ES9039Q2M swap.
    var aclk = audio.mock.MockClock{};
    var ai2c = audio.mock.MockI2cBus{};
    const dac_dev = ai2c.addDevice(audio.es9039q2m.default_i2c_addr) orelse return error.TestUnexpectedResult;
    dac_dev.regs[audio.es9039q2m.reg.chip_id_read] = audio.es9039q2m.expected_chip_id;
    dac_dev.on_write = struct {
        fn cb(d: *audio.mock.MockI2cBus.Device, r: u8, val: u8) void {
            if (r == audio.es9039q2m.reg.system_config and (val & audio.es9039q2m.reg.sys_soft_reset_bit) != 0) {
                d.regs[r] = val & ~audio.es9039q2m.reg.sys_soft_reset_bit;
            } else if (r == audio.es9039q2m.reg.data_path_config) {
                d.regs[audio.es9039q2m.reg.status_read] = audio.es9039q2m.reg.status_locked_bit | audio.es9039q2m.reg.status_dsd_bit;
            }
        }
    }.cb;

    var dac = try audio.Es9039q2m.init(ai2c.i2cBus(), aclk.clock(), .{});
    try dac.unmute();

    var rtfsm = audio.RateTransitionFsm.init(.{
        .fade_out_samples = 32,
        .post_switch_dwell_samples = 8,
        .fade_in_samples = 32,
    }, 0);
    rtfsm.requestSwitch(.{
        .mode = .dsd_native,
        .rate = .dsd256,
        .depth = .bits_32,
        .filter = .minimum_phase_slow,
        .target_atten_half_db = 12,
    });

    var frames: [96]audio.biquad_eq.StereoFrame = undefined;
    for (0..frames.len) |i| {
        const s: i32 = if ((i & 1) == 0) 200_000 else -200_000;
        frames[i] = .{ .left = s, .right = s };
    }
    try rtfsm.processBlock(&frames, &dac);

    try testing.expectEqual(audio.transition_ramp.TransitionPhase.idle, rtfsm.phase);
    try testing.expectEqual(@as(u32, 1), rtfsm.switches_completed);
    try testing.expectEqual(@as(u32, 0), rtfsm.reconfig_while_nonzero_violations);
    try testing.expectEqual(audio.es9039q2m.SampleRate.dsd256, dac.sample_rate);
    for (32..40) |i| {
        try testing.expectEqual(@as(i32, 0), frames[i].left);
        try testing.expectEqual(@as(i32, 0), frames[i].right);
    }
}

test "E2E 4: SNTP backward-skew reading-streak protection and VBATT backup CRC persistence" {
    var rtc_regs = rtc.mock.MockRtcRegs{};
    var sysc_regs = rtc.mock.MockSyscRegs{};
    var rclk = rtc.mock.MockClock{};

    var drv = rtc.Ra8Rtc.initHandle(rtc_regs.busView(), sysc_regs.busView(), rclk.clock(), .{});
    _ = try drv.init();

    var guard = rtc.MonotonicSntpGuard.init(.{});
    const zone = rtc.DstZone.us_eastern;

    // Initial valid UTC time right before US DST fall-back (2026-11-01T05:30:00Z).
    const t0_utc: i64 = 1_793_511_000;
    const d0 = try guard.applySntpSample(&drv, .{ .server_epoch_utc = t0_utc, .stratum = 2 }, zone);
    try testing.expectEqual(rtc.SntpAction.initial_step, d0.action);
    try testing.expectEqual(t0_utc, d0.streak_epoch_after);
    const baseline_day = d0.streak_day_after;

    // Moderate backward SNTP skew (-45 s): absorbed via RADJ backward slew, never steps streak back.
    const d1 = try guard.applySntpSample(&drv, .{ .server_epoch_utc = t0_utc - 45, .stratum = 2 }, zone);
    try testing.expectEqual(rtc.SntpAction.slew_backward, d1.action);
    try testing.expectEqual(t0_utc, d1.wall_after_utc);
    try testing.expect(d1.applied_trim_ppm_tenths < 0);
    try testing.expect(d1.streak_epoch_after >= d0.streak_epoch_after);
    try testing.expect(d1.streak_day_after >= baseline_day);

    // Rogue large backward jump (-2 hours) and invalid stratum: rejected cleanly.
    const d2 = try guard.applySntpSample(&drv, .{ .server_epoch_utc = t0_utc - 7_200, .stratum = 2 }, zone);
    try testing.expectEqual(rtc.SntpAction.rejected_implausible, d2.action);
    try testing.expectEqual(t0_utc, d2.streak_epoch_after);

    const d3 = try guard.applySntpSample(&drv, .{ .server_epoch_utc = t0_utc + 10, .stratum = 0 }, zone);
    try testing.expectEqual(rtc.SntpAction.rejected_stratum, d3.action);

    // Persist monotonic streak floor into VBATT backup SRAM with CRC-32 and verify reload.
    var store = rtc.BackupSramStore.init(sysc_regs.busView());
    _ = try store.save(.{
        .streak_epoch_sec = guard.streak_epoch_sec,
        .streak_day_index = guard.streak_day_index,
        .tz_std_offset_min = zone.std_offset_min,
        .tz_profile = zone.profile,
        .tz_dst_delta_min = zone.dst_delta_min,
    });
    const loaded = try store.load();
    try testing.expectEqual(rtc.BackupReadStatus.ok, loaded.status);
    try testing.expectEqual(guard.streak_epoch_sec, loaded.payload.streak_epoch_sec);
    try testing.expectEqual(guard.streak_day_index, loaded.payload.streak_day_index);

    // Notify CPU1 via IPC event ring of updated monotonic streak epoch.
    var evt_ring = FramedSpscRing{};
    var streak_msg: [12]u8 = undefined;
    std.mem.writeInt(i64, streak_msg[0..8], loaded.payload.streak_epoch_sec, .little);
    std.mem.writeInt(u32, streak_msg[8..12], loaded.payload.streak_day_index, .little);
    _ = try evt_ring.pushFrame(.rtc_streak_sync, 0x00, &streak_msg);
    const ev = try evt_ring.popFrame();
    try testing.expectEqual(loaded.payload.streak_epoch_sec, std.mem.readInt(i64, ev.payload[0..8], .little));
}

test "E2E 5: atomic FAT32 temp-file rollback and orphan cleanup on brownout power loss" {
    var disk = PowerLossFat32Disk.initFormatted();
    var vol = try comms.Fat32Volume.mount(disk.io(), .{ .enforce_min_fat32_clusters = false });

    // Commit v1 reading-streak file (700 B -> 2 clusters) with verified CRC-32.
    var v1_data: [700]u8 = undefined;
    for (&v1_data, 0..) |*b, i| b.* = @intCast((i * 19 + 7) & 0xFF);
    const v1_crc = std.hash.Crc32.hash(&v1_data);

    var w1 = try comms.AtomicFileWriter.begin(&vol, "/", "STREAK.BIN", 1);
    try w1.write(&v1_data);
    const r1 = try w1.commit(.{ .expected_crc32 = v1_crc, .verify_readback = true });
    try testing.expectEqual(v1_crc, r1.crc32);
    const free_after_v1 = try comms.fat32_atomic.countFreeClusters(&vol);

    // 2a. Stage v2 (1200 B -> 3 clusters), cut power mid-write after 4 sector writes, then roll back via abort().
    var v2_data: [1200]u8 = @splat(0xCC);
    disk.writes_seen = 0;
    disk.fail_write_after = 4;

    var w2 = try comms.AtomicFileWriter.begin(&vol, "/", "STREAK.BIN", 2);
    try testing.expectError(error.IoFailed, w2.write(&v2_data));
    disk.fail_write_after = null;
    w2.abort();
    try testing.expectEqual(free_after_v1, try comms.fat32_atomic.countFreeClusters(&vol));

    // 2b. Hard sudden power loss leaving an uncommitted ~TMP0003.TMP on disk (no abort() called):
    //     on cold reboot, cleanupOrphanTemps removes the orphan entry and preserves v1 STREAK.BIN.
    _ = try comms.AtomicFileWriter.begin(&vol, "/", "STREAK.BIN", 3);
    var vol_reboot = try comms.Fat32Volume.mount(disk.io(), .{ .enforce_min_fat32_clusters = false });
    const cleaned = try comms.fat32_atomic.cleanupOrphanTemps(&vol_reboot, "/");
    try testing.expectEqual(@as(u32, 1), cleaned);

    // Original v1 STREAK.BIN must be 100% intact with identical CRC-32 and zero leaked clusters!
    try testing.expectEqual(v1_crc, try comms.fat32_atomic.verifyFileCrc32(&vol_reboot, "/STREAK.BIN"));
    try testing.expectEqual(free_after_v1, try comms.fat32_atomic.countFreeClusters(&vol_reboot));
    try testing.expectEqualSlices(u8, &disk.sectors[2], &disk.sectors[4]);

    var dir_entries: [8]comms.DirEntry = undefined;
    const listed = try vol_reboot.listDir(vol_reboot.bpb.root_cluster, &dir_entries);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("STREAK.BIN", listed[0].name());

    // Silent read-back bit-flip during commit triggers CrcMismatch rollback leaving v1 intact.
    var w3 = try comms.AtomicFileWriter.begin(&vol_reboot, "/", "STREAK.BIN", 4);
    try w3.write(&v2_data);
    disk.corrupt_read_lba = try vol_reboot.bpb.clusterToLba(w3.first_cluster);
    try testing.expectError(error.CrcMismatch, w3.commit(.{ .verify_readback = true }));
    disk.corrupt_read_lba = null;

    try testing.expectEqual(v1_crc, try comms.fat32_atomic.verifyFileCrc32(&vol_reboot, "/STREAK.BIN"));
    try testing.expectEqual(free_after_v1, try comms.fat32_atomic.countFreeClusters(&vol_reboot));
}

test "E2E 6: IPC ring full drop accounting, u32 head/tail wraparound, sequence gap recovery, and unknown opcode" {
    var ring = FramedSpscRing{};

    // 1. Oversized payload rejected before touching ring state.
    var huge: [max_frame_payload + 1]u8 = @splat(0xEE);
    try testing.expectError(RingError.PayloadTooLarge, ring.pushFrame(.ping, 0, &huge));
    try testing.expectEqual(@as(u32, 0), ring.usedBytes());

    // 2. Fill 8 KiB ring until RingFull, verify dropped_frames increments, then drain and recover.
    const chunk: [64]u8 = @splat(0x42);
    var pushed: usize = 0;
    while (true) {
        _ = ring.pushFrame(.ping, 0, &chunk) catch |err| {
            try testing.expectEqual(RingError.RingFull, err);
            break;
        };
        pushed += 1;
    }
    try testing.expect(pushed > 0);
    try testing.expectEqual(@as(u32, 1), ring.ctrl.dropped_frames);
    for (0..pushed) |_| {
        const fr = try ring.popFrame();
        try testing.expectEqual(IpcOpcode.ping, fr.opcode);
    }
    try testing.expectError(RingError.Empty, ring.popFrame());

    // 3. u32 head/tail counter wraparound across 0xFFFF_FFFF -> 0x0000_0000.
    ring.ctrl.head = std.math.maxInt(u32) - 15;
    ring.ctrl.tail = ring.ctrl.head;
    const seq_wrap = try ring.pushFrame(.audio_rate_switch, 1, "wrap-across-u32-boundary");
    try testing.expect(ring.ctrl.head < 64);
    const popped_wrap = try ring.popFrame();
    try testing.expectEqual(seq_wrap, popped_wrap.seq);
    try testing.expectEqualStrings("wrap-across-u32-boundary", popped_wrap.payload[0..popped_wrap.payload_len]);

    // 4. Sequence gap records seq_errors and resyncs expected_rx_seq for subsequent clean frames.
    ring.next_tx_seq +%= 3;
    _ = try ring.pushFrame(.audio_thermal_foldback, 0, "gap");
    try testing.expectError(RingError.SequenceError, ring.popFrame());
    try testing.expectEqual(@as(u32, 1), ring.ctrl.seq_errors);
    _ = try ring.pushFrame(.audio_thermal_foldback, 0, "resynced");
    const resynced = try ring.popFrame();
    try testing.expectEqualStrings("resynced", resynced.payload[0..resynced.payload_len]);

    // 5. Unknown opcode in framed header rejected cleanly with dropped_frames accounting.
    const pos = ring.ctrl.head;
    var bad_hdr: [frame_header_len]u8 = @splat(0);
    std.mem.writeInt(u16, bad_hdr[0..2], frame_magic, .little);
    bad_hdr[2] = 0xFE; // invalid opcode
    std.mem.writeInt(u16, bad_hdr[4..6], ring.next_tx_seq, .little);
    std.mem.writeInt(u16, bad_hdr[6..8], 0, .little);
    ring.writeWrapped(pos, &bad_hdr);
    ring.ctrl.head = pos +% frame_header_len;
    const drops_before = ring.ctrl.dropped_frames;
    try testing.expectError(RingError.BadMagic, ring.popFrame());
    try testing.expectEqual(drops_before + 1, ring.ctrl.dropped_frames);
}

test "E2E dual-core IPC 256-frame wrap burst with interleaved CRC faults and thermal policy sweep" {
    var ring = FramedSpscRing{};
    var thermal_policy = try power.tmp1075.ThermalPolicy.init(.{});
    const pd_contract = power.tps25751s.Contract{
        .voltage_mv = 15_000,
        .current_ma = 2_000,
        .power_mw = 30_000,
        .desktop_amp_capable = true,
    };

    var delivered: u32 = 0;
    var crc_faults: u32 = 0;
    var seq_resyncs: u32 = 0;
    var expect_seq_gap = false;
    var saw_desktop_lockout = false;
    var i: u32 = 0;
    while (i < 256) : (i += 1) {
        // Sweep board temperature up into hot desktop-amp lockout (54 C) and back down across hysteresis.
        const temp_mc: i32 = if (i < 128)
            35_000 + @as(i32, @intCast(i * 150))
        else
            54_200 - @as(i32, @intCast((i - 128) * 150));
        const tier = thermal_policy.evaluate(temp_mc);
        const desktop_ok = power.desktopAmpAllowed(pd_contract, thermal_policy);
        if (!desktop_ok) saw_desktop_lockout = true;

        var payload: [10]u8 = undefined;
        std.mem.writeInt(u32, payload[0..4], i, .little);
        std.mem.writeInt(i32, payload[4..8], temp_mc, .little);
        payload[8] = @backingInt(tier);
        payload[9] = if (desktop_ok) 1 else 0;

        const pos_before = ring.ctrl.head;
        const tx_seq = try ring.pushFrame(.audio_thermal_foldback, payload[8], &payload);

        // Inject deterministic 1-bit payload corruption every 17th frame.
        if ((i % 17) == 5) {
            const corrupt_idx: usize = @intCast((pos_before +% frame_header_len +% 2) & ring.mask());
            ring.buf[corrupt_idx] ^= 0x04;
            try testing.expectError(RingError.CrcMismatch, ring.popFrame());
            crc_faults += 1;
            expect_seq_gap = true;
            continue;
        }

        if (expect_seq_gap) {
            // Next valid frame after a dropped CRC frame triggers sequence resync.
            try testing.expectError(RingError.SequenceError, ring.popFrame());
            seq_resyncs += 1;
            expect_seq_gap = false;
            continue;
        }

        const rx = try ring.popFrame();
        try testing.expectEqual(IpcOpcode.audio_thermal_foldback, rx.opcode);
        try testing.expectEqual(tx_seq, rx.seq);
        try testing.expectEqual(@as(usize, 10), rx.payload_len);
        try testing.expectEqual(i, std.mem.readInt(u32, rx.payload[0..4], .little));
        try testing.expectEqual(temp_mc, std.mem.readInt(i32, rx.payload[4..8], .little));
        delivered += 1;
    }

    try testing.expect(saw_desktop_lockout);
    try testing.expectEqual(@as(u32, 15), crc_faults);
    try testing.expectEqual(@as(u32, 15), seq_resyncs);
    try testing.expectEqual(@as(u32, 226), delivered);
    try testing.expectEqual(crc_faults, ring.ctrl.dropped_frames);
    try testing.expectEqual(seq_resyncs, ring.ctrl.seq_errors);
    try testing.expectEqual(ring.ctrl.head, ring.ctrl.tail);

    // Final cooled temperature recovers normal tier and restores desktop amp eligibility.
    const cool_tier = thermal_policy.evaluate(32_000);
    try testing.expectEqual(power.tmp1075.ThermalTier.normal, cool_tier);
    try testing.expect(power.desktopAmpAllowed(pd_contract, thermal_policy));

    // Critical over-temperature spike latches critical_shutdown even after cooling back down.
    try testing.expectEqual(power.tmp1075.ThermalTier.critical_shutdown, thermal_policy.evaluate(80_000));
    try testing.expectEqual(power.tmp1075.ThermalTier.critical_shutdown, thermal_policy.evaluate(30_000));
    try testing.expect(!power.desktopAmpAllowed(pd_contract, thermal_policy));
}
