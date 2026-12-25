//! Live `ra8p1` RIIC & GPIO board parity tests for Phase 4 virtual ICs:
//! `OPT4001` (`0x44`), `LIS2DTW12` (`0x18`), `XU316` (`0x42`), and `DRV5032`
//! Hall cover (`COVER_INT_N` `P412`), exercised through `Mounted.control`,
//! RIIC bus devices, GPIO pin levels, and `TelemetrySink` (`dropped == 0`).
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("board.zig");
const e2e = @import("e2e_boot_test.zig");
const mcp_main = @import("mcp_main.zig");
const ics = board.ics;
const pins = board.pins;

fn riicWriteRead(
    brd: *ra8.board.board.Board,
    addr: u7,
    tx: []const u8,
    rx: []u8,
) !void {
    const dev = brd.wire.controller.devices.find(addr) orelse return error.DeviceNotFound;
    if (!dev.acks()) return error.Nack;
    for (tx) |b| dev.write(b);
    if (rx.len > 0) {
        const n = dev.read(rx);
        if (n != rx.len) return error.ShortRead;
    }
    dev.stop();
}

test "Phase 4 virtual ICs (OPT4001, LIS2DTW12, XU316, Hall cover) mount on ra8p1 RIIC/GPIO with zero dropped telemetry" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out_buf: [128]u8 = undefined;

    // 1. OPT4001 (0x44): device ID + als.lux knob + 4-bit CRC over RIIC.
    var word_be: [2]u8 = undefined;
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.device_id}, &word_be);
    try std.testing.expectEqual(ics.opt4001.default_device_id_word, std.mem.readInt(u16, &word_be, .big));

    _ = try mounted.control("als.lux", "240", &out_buf);
    var res_hi: [2]u8 = undefined;
    var res_lo: [2]u8 = undefined;
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_h}, &res_hi);
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_l}, &res_lo);
    const hi = std.mem.readInt(u16, &res_hi, .big);
    const lo = std.mem.readInt(u16, &res_lo, .big);
    const exp: u4 = @truncate(hi >> 12);
    const mant: u20 = (@as(u20, hi & 0x0FFF) << 8) | ((lo >> 8) & 0xFF);
    const cnt: u4 = @truncate((lo >> 4) & 0x0F);
    const crc: u4 = @truncate(lo & 0x0F);
    try std.testing.expectEqual(ics.opt4001.computeSampleCrc(exp, mant, cnt), crc);
    try std.testing.expectEqual(@as(u32, 240), ics.opt4001.decodeMilliLux(hi, lo) / 1000);

    // 2. LIS2DTW12 (0x18): 0x44 WHO_AM_I + accel.orientation & accel.drop over RIIC.
    var id1: [1]u8 = undefined;
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.who_am_i}, &id1);
    try std.testing.expectEqual(ics.lis2dtw12.expected_who_am_i, id1[0]);

    _ = try mounted.control("accel.orientation", "landscape_cw", &out_buf);
    var axes_raw: [6]u8 = undefined;
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &axes_raw);
    const x_mg = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, axes_raw[0..2], .little), .g4);
    try std.testing.expect(x_mg >= 990 and x_mg <= 1010);

    _ = try mounted.control("accel.drop", "freefall", &out_buf);
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &axes_raw);
    const ff_x = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, axes_raw[0..2], .little), .g4);
    try std.testing.expect(ff_x < 100);
    _ = try mounted.control("accel.drop", "clear", &out_buf);

    // 3. DRV5032 Hall cover -> active-low COVER_INT_N (P412).
    try std.testing.expect(brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));
    _ = try mounted.control("cover.set", "closed", &out_buf);
    try std.testing.expect(!brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));
    _ = try mounted.control("cover.set", "open", &out_buf);
    try std.testing.expect(brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));

    // 4. XU316 (0x42): heartbeat + UAC2 stream/volume knobs + XU_INT_N (P012) over RIIC.
    var xu_id: [3]u8 = undefined;
    try riicWriteRead(brd, ics.xu316.address, &.{ics.xu316.reg.magic}, &xu_id);
    try std.testing.expectEqual(ics.xu316.expected_magic, xu_id[0]);
    try std.testing.expectEqual(ics.xu316.expected_protocol_ver, xu_id[1]);
    try std.testing.expect((xu_id[2] & ics.xu316.reg.status_ready_bit) != 0);

    _ = try mounted.control("xu316.stream", "dsd_native,dsd512", &out_buf);
    _ = try mounted.control("xu316.volume", "20,1", &out_buf);
    try std.testing.expect(!brd.pins.pinLevel(pins.xu_int_n.port, pins.xu_int_n.pin));

    try riicWriteRead(brd, ics.xu316.address, &.{ ics.xu316.reg.command, ics.xu316.reg.cmd_apply_clock }, &.{});
    (board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult).syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.xu_int_n.port, pins.xu_int_n.pin));

    // 5. Structured telemetry has all Phase 4 keys and ZERO dropped entries.
    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expectEqual(@as(u64, 240), (sinfo.telemetry.find("als", "lux") orelse return error.TestUnexpectedResult).value.uint);
    try std.testing.expectEqualStrings("landscape_cw", (sinfo.telemetry.find("accel", "orientation") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expectEqual(false, (sinfo.telemetry.find("cover", "closed") orelse return error.TestUnexpectedResult).value.boolean);
    try std.testing.expectEqual(@as(u64, 22_579_200), (sinfo.telemetry.find("xu316", "sample_rate_hz") orelse return error.TestUnexpectedResult).value.uint);
    try std.testing.expectEqual(true, (sinfo.telemetry.find("xu316", "host_muted") orelse return error.TestUnexpectedResult).value.boolean);
}

test "Board RIIC/GPIO parity: TPS651851 PWRUP standby, TPS25751S INT_MASK1/4CC/BQ25798 clamp, and U328 isolation" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;

    // 1. TPS651851 (0x68): drive PERIPH_5V_EN + EPD_WAKEUP + EPD_PWRUP via board state,
    //    verify PWRGOOD=high, then drop EPD_PWRUP=low -> HV drops cleanly while I2C stays awake.
    st.pmic.setPins(true, true, true, true);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));

    st.pmic.setPins(true, true, false, false);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(!brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    var rev: [1]u8 = undefined;
    try riicWriteRead(brd, ics.tps651851.address, &.{ics.tps651851.reg.revid}, &rev);
    try std.testing.expectEqual(ics.tps651851.default_rev_id, rev[0]);

    // 2. TPS25751S (0x20): INT_MASK1 readback + 4CC I2Cw proxy clamping BQ25798 ICHG (2560 -> 2000 mA).
    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ ics.tps25751s.reg.int_mask1, 4, 0x05, 0x00, 0x00, 0x00 }, &.{});
    var mask_rx: [5]u8 = undefined;
    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ics.tps25751s.reg.int_mask1}, &mask_rx);
    try std.testing.expectEqual(@as(u32, 0x0000_0005), std.mem.readInt(u32, mask_rx[1..5], .little));

    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{
        ics.tps25751s.reg.data1, 5, ics.bq25798.address, 3, ics.bq25798.reg.ichg_hi, 0x01, 0x00,
    }, &.{});
    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ ics.tps25751s.reg.cmd1, 4, 'I', '2', 'C', 'w' }, &.{});
    try std.testing.expectEqual(@as(u16, 2000), st.charger.ichg_limit_ma);

    // 3. Camera U328 PCA9306 isolation: accessing IMX708 (0x1A) while CAM_PWR_EN=low must NACK & flag violation.
    var imx_id: [2]u8 = undefined;
    try std.testing.expectError(error.Nack, riicWriteRead(brd, ics.camera.imx708_address, &.{ 0x00, 0x16 }, &imx_id));
    try std.testing.expect(st.cam_iso.hasViolation());
}
