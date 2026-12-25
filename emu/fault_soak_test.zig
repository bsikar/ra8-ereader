//! Automated dual-core virtual-twin fault-injection & soak test suite for
//! `bsikar/ra8-ereader` (`emu/` Phase 5).
//!
//! Exercises end-to-end fault injection, hardware safety interlocks, and clean
//! recovery across:
//! 1. `TPS651851` I2C NACK lockout and recovery (`pmic.nack`).
//! 2. `TMP1075` stuck-low thermal alarm -> desktop amp foldback -> recovery.
//! 3. `OPT4001` CRC fault + dark-pocket `DRV5032` Hall cover wake veto.
//! 4. `LIS2DTW12` free-fall -> high-G impact -> normal gravity recovery.
//! 5. `BQ25798` `I2C_PD_LOCAL` brownout warning via `TPS25751S` 4CC proxy.
//! 6. `XU316` host-mute + live PCM192k -> DSD512 rate switch while streaming.
//! 7. Dual-core virtual-twin multi-cycle soak + `history_frames = 240` rewind
//!    determinism (on `ra8-emulator` PR `#2359`+).
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("board.zig");
const e2e = @import("e2e_boot_test.zig");
const mcp_main = @import("mcp_main.zig");
const rewind = @import("rewind_e2e_test.zig");
const ics = board.ics;
const pins = board.pins;

fn hasFault(brd: *ra8.board.board.Board, code: []const u8) bool {
    const rep = ra8.session.custom_part.faultReport(brd);
    for (rep.faults.items()) |f| {
        if (std.mem.eql(u8, f.code, code)) return true;
    }
    return false;
}

fn riicWriteRead(brd: *ra8.board.board.Board, addr: u7, tx: []const u8, rx: []u8) !void {
    const dev = brd.wire.controller.devices.find(addr) orelse return error.DeviceNotFound;
    if (!dev.acks()) return error.Nack;
    for (tx) |b| dev.write(b);
    if (rx.len > 0) {
        const n = dev.read(rx);
        if (n != rx.len) return error.ShortRead;
    }
    dev.stop();
}

test "fault soak 1: TPS651851 NACK locks out HV refresh and recovers cleanly" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(std.testing.allocator, std.testing.io, e2e.cpu0_elf_path, e2e.cpu0_vector_vaddr, e2e.cpu0_initial_sp);
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 }, &reg, board.part_name);
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out: [128]u8 = undefined;

    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);

    var id: [1]u8 = undefined;
    try riicWriteRead(brd, ics.tps651851.address, &.{ics.tps651851.reg.revid}, &id);
    try std.testing.expectEqual(ics.tps651851.default_rev_id, id[0]);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));

    // Inject PMIC NACK -> RIIC NACKs, EPD_PWRGOOD drops LOW, refresh refuses safely.
    _ = try mounted.control("pmic.nack", "1", &out);
    try std.testing.expectError(error.Nack, riicWriteRead(brd, ics.tps651851.address, &.{ics.tps651851.reg.revid}, &id));
    try std.testing.expect(!brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    try std.testing.expect(hasFault(brd, "PMIC_I2C_NACK"));

    const ref_fail = try mounted.control("epd.refresh", "gc16", &out);
    try std.testing.expect(std.mem.indexOf(u8, ref_fail, "ok=false") != null);
    try std.testing.expect(hasFault(brd, "EPD_HV_NOT_READY"));

    // Recover from NACK -> RIIC ACKs, EPD_PWRGOOD restores, GC16 refresh succeeds.
    _ = try mounted.control("pmic.nack", "0", &out);
    _ = try mounted.control("faults.clear", "", &out);
    try riicWriteRead(brd, ics.tps651851.address, &.{ics.tps651851.reg.revid}, &id);
    try std.testing.expectEqual(ics.tps651851.default_rev_id, id[0]);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    const ref_ok = try mounted.control("epd.refresh", "gc16", &out);
    try std.testing.expect(std.mem.indexOf(u8, ref_ok, "ok=true") != null);
    try std.testing.expect(!hasFault(brd, "PMIC_I2C_NACK"));
}

test "fault soak 2: TMP1075 stuck-low thermal alarm forces desktop amp foldback and recovers" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(std.testing.allocator, std.testing.io, e2e.cpu0_elf_path, e2e.cpu0_vector_vaddr, e2e.cpu0_initial_sp);
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 }, &reg, board.part_name);
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out: [128]u8 = undefined;

    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    _ = try mounted.control("pd.contract", "15000,3000", &out);
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_out_sel, true); // 4.4mm balanced
    board.driveGpioOutput(&brd.pins, pins.audio_hp_rail_sel, true); // 12V high-Z
    board.driveGpioOutput(&brd.pins, pins.audio_desk_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, true);

    var sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqualStrings("desktop_12v", (sinfo.telemetry.find("amp", "mode") orelse return error.TestUnexpectedResult).value.text);

    // Inject TMP1075 stuck-low -> AUDIO_THERM_ALERT_N drops LOW, I2C reads 0x0000, desktop HV locks out.
    _ = try mounted.control("thermal.stuck_low", "1", &out);
    try std.testing.expect(!brd.pins.pinLevel(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin));
    var die_id: [2]u8 = undefined;
    try riicWriteRead(brd, ics.tmp1075.address, &.{ics.tmp1075.reg.die_id}, &die_id);
    try std.testing.expectEqual(@as(u16, 0x0000), std.mem.readInt(u16, &die_id, .big));
    sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqualStrings("portable_5v", (sinfo.telemetry.find("amp", "mode") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expect(hasFault(brd, "TMP1075_STUCK_LOW"));
    try std.testing.expect(hasFault(brd, "AUDIO_THERM_ALERT"));

    // Clear stuck-low + confirm safe 35 C -> AUDIO_THERM_ALERT_N releases HIGH and desktop 12V recovers.
    _ = try mounted.control("thermal.stuck_low", "0", &out);
    _ = try mounted.control("thermal.temp_mc", "35000", &out);
    try std.testing.expect(brd.pins.pinLevel(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin));
    try riicWriteRead(brd, ics.tmp1075.address, &.{ics.tmp1075.reg.die_id}, &die_id);
    try std.testing.expectEqual(ics.tmp1075.default_die_id, std.mem.readInt(u16, &die_id, .big));
    sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqualStrings("desktop_12v", (sinfo.telemetry.find("amp", "mode") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expect(!hasFault(brd, "TMP1075_STUCK_LOW"));
}

test "fault soak 3: OPT4001 CRC fault + dark-pocket Hall wake veto and LIS2DTW12 drop/impact" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(std.testing.allocator, std.testing.io, e2e.cpu0_elf_path, e2e.cpu0_vector_vaddr, e2e.cpu0_initial_sp);
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 }, &reg, board.part_name);
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out: [128]u8 = undefined;

    // Dark pocket (0 lux) + closed cover + CRC fault injected.
    _ = try mounted.control("als.lux", "0", &out);
    _ = try mounted.control("cover.set", "closed", &out);
    _ = try mounted.control("als.crc_fault", "1", &out);
    try std.testing.expect(!brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));

    var r_hi: [2]u8 = undefined;
    var r_lo: [2]u8 = undefined;
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_h}, &r_hi);
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_l}, &r_lo);
    const hi_bad = std.mem.readInt(u16, &r_hi, .big);
    const lo_bad = std.mem.readInt(u16, &r_lo, .big);
    const exp_b: u4 = @truncate(hi_bad >> 12);
    const mant_b: u20 = (@as(u20, hi_bad & 0x0FFF) << 8) | ((lo_bad >> 8) & 0xFF);
    const cnt_b: u4 = @truncate((lo_bad >> 4) & 0x0F);
    try std.testing.expect(ics.opt4001.computeSampleCrc(exp_b, mant_b, cnt_b) != @as(u4, @truncate(lo_bad & 0x0F)));

    // Cover opens inside dark pocket -> COVER_INT_N HIGH while ALS == 0 lux (pocket wake veto).
    _ = try mounted.control("cover.set", "open", &out);
    try std.testing.expect(brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));
    const dark_lux = (ra8.session.custom_part.sessionInfo(brd).telemetry.find("als", "lux") orelse return error.TestUnexpectedResult).value.uint;
    try std.testing.expect(dark_lux < 2);

    // Clear CRC fault + pull device into 250 lux light -> valid CRC & clean wake.
    _ = try mounted.control("als.crc_fault", "0", &out);
    _ = try mounted.control("als.lux", "250", &out);
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_h}, &r_hi);
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_l}, &r_lo);
    const hi_ok = std.mem.readInt(u16, &r_hi, .big);
    const lo_ok = std.mem.readInt(u16, &r_lo, .big);
    const exp_o: u4 = @truncate(hi_ok >> 12);
    const mant_o: u20 = (@as(u20, hi_ok & 0x0FFF) << 8) | ((lo_ok >> 8) & 0xFF);
    const cnt_o: u4 = @truncate((lo_ok >> 4) & 0x0F);
    try std.testing.expectEqual(ics.opt4001.computeSampleCrc(exp_o, mant_o, cnt_o), @as(u4, @truncate(lo_ok & 0x0F)));
    try std.testing.expectEqual(@as(u32, 250), ics.opt4001.decodeMilliLux(hi_ok, lo_ok) / 1000);

    // LIS2DTW12 freefall -> impact -> recovery.
    _ = try mounted.control("accel.drop", "freefall", &out);
    var st: [1]u8 = undefined;
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.status}, &st);
    try std.testing.expect((st[0] & 0x04) != 0);
    var raw: [6]u8 = undefined;
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &raw);
    const ff_x = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, raw[0..2], .little), .g4);
    try std.testing.expect(ff_x < 350);

    _ = try mounted.control("accel.drop", "impact", &out);
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &raw);
    const imp_x = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, raw[0..2], .little), .g4);
    try std.testing.expect(imp_x >= 3500);

    _ = try mounted.control("accel.drop", "clear", &out);
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &raw);
    const rest_y = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, raw[2..4], .little), .g4);
    try std.testing.expect(rest_y >= 990 and rest_y <= 1010);
}

test "fault soak 4: BQ25798 I2C_PD_LOCAL brownout warning and XU316 live host-mute + rate switch" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(std.testing.allocator, std.testing.io, e2e.cpu0_elf_path, e2e.cpu0_vector_vaddr, e2e.cpu0_initial_sp);
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 }, &reg, board.part_name);
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    var out: [128]u8 = undefined;

    // BQ25798 (0x6B) must NOT be directly mounted on host RIIC; reachable only via TPS25751S 0x20 proxy.
    try std.testing.expect(brd.wire.controller.devices.find(ics.bq25798.address) == null);
    var part: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try st.pd_a.proxyReadReg(ics.bq25798.address, ics.bq25798.reg.part_info, &part));
    try std.testing.expectEqual(ics.bq25798.default_part_info, part[0]);

    // Step PD down to disconnect + sag 2S pack to 6.3 V under heavy load -> brownout warning!
    _ = try mounted.control("pd.contract", "0,0", &out);
    _ = try mounted.control("battery.set", "4,6300,-2400", &out);
    var flt: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try st.pd_a.proxyReadReg(ics.bq25798.address, ics.bq25798.reg.fault_status0, &flt));
    try std.testing.expect((flt[0] & 0x08) != 0);
    try std.testing.expect(hasFault(brd, "CHARGER_BROWNOUT_WARNING"));

    // Restore PD 15V/3A + pack 7.6V -> brownout clears cleanly.
    _ = try mounted.control("pd.contract", "15000,3000", &out);
    _ = try mounted.control("battery.set", "50,7600,1200", &out);
    try std.testing.expect(!hasFault(brd, "CHARGER_BROWNOUT_WARNING"));

    // XU316 live host-mute + PCM192k -> DSD512 rate switch while streaming + ES9039Q2M 0xE0 lock check.
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    _ = try mounted.control("xu316.stream", "pcm_32,pcm_192k", &out);
    try riicWriteRead(brd, ics.xu316.address, &.{ ics.xu316.reg.command, ics.xu316.reg.cmd_usb_dac_active }, &.{});
    try riicWriteRead(brd, ics.xu316.address, &.{ ics.xu316.reg.command, ics.xu316.reg.cmd_apply_clock }, &.{});
    _ = try mounted.control("xu316.volume", "16,1", &out);
    try std.testing.expect(!brd.pins.pinLevel(pins.xu_int_n.port, pins.xu_int_n.pin));

    _ = try mounted.control("xu316.stream", "dsd_native,dsd512", &out);
    var xu_st: [1]u8 = undefined;
    try riicWriteRead(brd, ics.xu316.address, &.{ics.xu316.reg.status}, &xu_st);
    try std.testing.expect((xu_st[0] & ics.xu316.reg.status_host_muted_bit) != 0);
    try std.testing.expect((xu_st[0] & ics.xu316.reg.status_clock_locked_bit) == 0);

    try riicWriteRead(brd, ics.xu316.address, &.{ ics.xu316.reg.command, ics.xu316.reg.cmd_apply_clock }, &.{});
    try riicWriteRead(brd, ics.xu316.address, &.{ics.xu316.reg.status}, &xu_st);
    try std.testing.expect((xu_st[0] & ics.xu316.reg.status_clock_locked_bit) != 0);

    // Program ES9039Q2M into native DSD and confirm 0xE0 reports locked | dsd_detected.
    try riicWriteRead(brd, ics.es9039q2m.address, &.{ ics.es9039q2m.reg.sys_config, 0x03 }, &.{});
    try riicWriteRead(brd, ics.es9039q2m.address, &.{ ics.es9039q2m.reg.sys_mode_config, 0x83 }, &.{});
    var dac_st: [1]u8 = undefined;
    try riicWriteRead(brd, ics.es9039q2m.address, &.{ics.es9039q2m.reg.status_read}, &dac_st);
    try std.testing.expectEqual(@as(u8, 0x09), dac_st[0]);
}

test "fault soak 5: dual-core soak cycles + history_frames=240 rewind determinism" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(std.testing.allocator, std.testing.io, e2e.cpu0_elf_path, e2e.cpu0_vector_vaddr, e2e.cpu0_initial_sp);
    defer std.testing.allocator.free(cpu0_elf.bytes);
    const cpu1_elf = try e2e.loadBootElf(std.testing.allocator, std.testing.io, e2e.cpu1_elf_path, e2e.cpu1_vector_vaddr, e2e.cpu1_initial_sp);
    defer std.testing.allocator.free(cpu1_elf.bytes);

    // A. Dual-core virtual-twin multi-cycle fault/recovery soak.
    {
        var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 }, &reg, board.part_name);
        defer opened.deinit();

        var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
        try cpu1.openBytes(std.testing.allocator, &opened, cpu1_elf.bytes);
        defer cpu1.close(std.testing.allocator);

        const brd = opened.board();
        const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
        const sess = opened.session();
        var out: [128]u8 = undefined;
        board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

        var cycle: usize = 0;
        while (cycle < 8) : (cycle += 1) {
            _ = try mounted.control("pmic.nack", "1", &out);
            _ = try mounted.control("thermal.stuck_low", "1", &out);
            _ = try mounted.control("als.crc_fault", "1", &out);
            _ = try mounted.control("accel.drop", "freefall", &out);
            _ = try mounted.control("cover.set", "closed", &out);
            _ = try mounted.control("xu316.stream", "dsd_native,dsd512", &out);

            try sess.setRunBudget(.cpu0, 32);
            try sess.setRunBudget(.cpu1, 32);
            const cmd: ra8.session.api.Run = if (cycle == 0) .run else .cont;
            _ = try sess.run(.cpu0, cmd);
            _ = try sess.run(.cpu1, .cont);

            _ = try mounted.control("faults.clear", "", &out);
            _ = try mounted.control("cover.set", "open", &out);
            _ = try mounted.control("pd.contract", "15000,3000", &out);
            _ = try mounted.control("battery.set", "80,7850,500", &out);

            const sinfo = ra8.session.custom_part.sessionInfo(brd);
            try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
            try std.testing.expectEqual(@as(usize, 0), ra8.session.custom_part.faultReport(brd).faults.items().len);
        }
    }

    // B. history_frames=240 deterministic repeated rewind across multiple stops (PR #2359+).
    if (!rewind.has_custom_part_history_fix) return;

    var opened_h = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 240 }, &reg, board.part_name);
    defer opened_h.deinit();

    const brd_h = opened_h.board();
    const sess_h = opened_h.session();
    const hist = opened_h.history();
    board.driveGpioOutput(&brd_h.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd_h.pins, pins.epd_wakeup, true);

    try sess_h.setRunBudget(.cpu0, 64);
    try std.testing.expectEqual(ra8.session.api.Ended.count, try sess_h.run(.cpu0, .run));
    const pc0 = try sess_h.register(.cpu0, .pc);
    _ = try sess_h.step(.cpu0);
    const pc1 = try sess_h.register(.cpu0, .pc);
    _ = try sess_h.step(.cpu0);
    const pc2 = try sess_h.register(.cpu0, .pc);
    _ = try sess_h.step(.cpu0);
    try std.testing.expect(hist.len() >= 4);

    // Deterministic multi-stop rewind: 3 -> 1 -> 3 must land on identical PCs every time.
    try hist.restore(3);
    try std.testing.expectEqual(pc0, try sess_h.register(.cpu0, .pc));
    try hist.restore(1);
    try std.testing.expectEqual(pc2, try sess_h.register(.cpu0, .pc));
    try hist.restore(3);
    try std.testing.expectEqual(pc0, try sess_h.register(.cpu0, .pc));

    // Replaying one step forward from pc0 must deterministically reproduce pc1!
    _ = try sess_h.step(.cpu0);
    try std.testing.expectEqual(pc1, try sess_h.register(.cpu0, .pc));

    // All Phase 4/5 RIIC devices stay alive after repeated rewinds.
    var rev: [1]u8 = undefined;
    try riicWriteRead(brd_h, ics.tps651851.address, &.{ics.tps651851.reg.revid}, &rev);
    try std.testing.expectEqual(ics.tps651851.default_rev_id, rev[0]);
    try riicWriteRead(brd_h, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.who_am_i}, &rev);
    try std.testing.expectEqual(ics.lis2dtw12.expected_who_am_i, rev[0]);
    try riicWriteRead(brd_h, ics.xu316.address, &.{ics.xu316.reg.magic}, &rev);
    try std.testing.expectEqual(ics.xu316.expected_magic, rev[0]);
}
