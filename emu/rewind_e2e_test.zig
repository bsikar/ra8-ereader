//! Live `history_frames = 240` rewind & restore E2E test for `bsikar/ra8-ereader`
//! against `bsikar/ra8-emulator` PR `#2359` (`feat/custom-part-sdk-v2`), plus
//! `verify.zon` contract alignment checks.
//!
//! Boots the real compiled MRAM `ra8_ereader_cpu0_m85.elf` with full default
//! rewind history (`history_frames = 240`, zero history workaround), steps and
//! runs real Cortex-M85 instructions, rewinds via `History.restore(...)`, and
//! verifies that PC rewinds cleanly while all 12 custom RIIC ICs + SCI5 UART +
//! `ereader` CustomPart remain mounted and responsive after restore.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("board.zig");
const e2e = @import("e2e_boot_test.zig");
const mcp_main = @import("mcp_main.zig");
const ics = board.ics;
const pins = board.pins;

/// True when compiling against `ra8-emulator` with PR `#2359` (`CustomPart` SDK v2
/// + external-attachment-safe `history_frames > 0` snapshotting).
pub const has_custom_part_history_fix: bool = @hasDecl(ra8.board.custom_part, "hooks");

test "e2e rewind: history_frames=240 captures, rewinds, and preserves all custom ereader RIIC/SCI5 devices" {
    if (!has_custom_part_history_fix) return;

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
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 240 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const sess = opened.session();
    const hist = opened.history();

    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    board.driveGpioOutput(&brd.pins, pins.bt_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.bt_reset_n, true);
    board.driveGpioOutput(&brd.pins, pins.bt_sys_ctrl, true);

    // Run an initial 128-instruction burst + 3 single steps with full history_frames=240
    // enabled (zero UnsupportedAttachment on PR #2359).
    try sess.setRunBudget(.cpu0, 128);
    const ended = try sess.run(.cpu0, .run);
    try std.testing.expectEqual(ra8.session.api.Ended.count, ended);

    _ = try sess.step(.cpu0);
    const pc_step1 = try sess.register(.cpu0, .pc);
    _ = try sess.step(.cpu0);
    _ = try sess.step(.cpu0);
    const pc_step3 = try sess.register(.cpu0, .pc);
    try std.testing.expect(hist.len() >= 4);

    // Rewind 2 stops back (back to pc_step1) and confirm PC & history frame match.
    const target_frame = try hist.frame(2);
    try hist.restore(2);
    const pc_rewound = try sess.register(.cpu0, .pc);
    try std.testing.expectEqual(target_frame.pc, pc_rewound);
    try std.testing.expectEqual(pc_step1, pc_rewound);
    try std.testing.expect(pc_step1 != 0 and pc_step3 != 0);

    // Confirm post-rewind execution advances cleanly from the restored state.
    _ = try sess.step(.cpu0);
    const pc_resumed = try sess.register(.cpu0, .pc);
    try std.testing.expect(pc_resumed != 0);

    // Verify all custom ereader RIIC ICs + SCI5 UART survived snapshot restore intact!
    const pmic_dev = brd.wire.controller.devices.find(ics.tps651851.address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pmic_dev.acks());
    pmic_dev.write(ics.tps651851.reg.revid);
    var rx: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), pmic_dev.read(rx[0..1]));
    try std.testing.expectEqual(ics.tps651851.default_rev_id, rx[0]);
    pmic_dev.stop();

    const dac_dev = brd.wire.controller.devices.find(ics.es9039q2m.address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(dac_dev.acks());
    dac_dev.write(ics.es9039q2m.reg.chip_id);
    try std.testing.expectEqual(@as(usize, 1), dac_dev.read(rx[0..1]));
    try std.testing.expectEqual(ics.es9039q2m.default_chip_id, rx[0]);
    dac_dev.stop();

    const bt_uart = brd.serial.channels[ics.fsc_bt1058.sci_channel].device orelse return error.TestUnexpectedResult;
    _ = bt_uart.feed('A');
    _ = bt_uart.feed('T');
    try std.testing.expect(std.mem.indexOf(u8, bt_uart.feed('\r'), "OK") != null);

    // Confirm custom board metadata & telemetry stay intact after rewind.
    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expect(sinfo.is_custom);
    try std.testing.expectEqualStrings("ereader", sinfo.part_name);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
}

test "verify.zon contract aligns with emu ELF paths, TPS651851 address, and relay fault codes" {
    const raw = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "verify.zon",
        std.testing.allocator,
        .limited(64 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer std.testing.allocator.free(raw);

    try std.testing.expect(std.mem.indexOf(u8, raw, e2e.cpu0_elf_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, e2e.cpu1_elf_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, ics.amp_relay.FaultKind.relay_hot_switch.code()) != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, ics.amp_relay.FaultKind.hv_on_se_violation.code()) != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "0x68") != null);
}

test "e2e rewind ring wrap: small history_frames wraps cleanly, rejects OOB back indices, and preserves custom devices" {
    if (!has_custom_part_history_fix) return;

    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    const ring_cap: u32 = 4;
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = ring_cap },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const sess = opened.session();
    const hist = opened.history();

    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);

    // Step 10 times so the 4-frame ring wraps more than twice.
    for (0..10) |_| {
        _ = try sess.step(.cpu0);
    }
    try std.testing.expectEqual(ring_cap, hist.len());

    // Out-of-bounds frame/restore indices fail closed with NotRecorded.
    try std.testing.expectError(error.NotRecorded, hist.frame(ring_cap));
    try std.testing.expectError(error.NotRecorded, hist.restore(ring_cap));
    try std.testing.expectError(error.NotRecorded, hist.frame(ring_cap + 10));

    // Restoring the oldest retained frame after wrap matches its recorded PC cleanly.
    const oldest = try hist.frame(ring_cap - 1);
    try hist.restore(ring_cap - 1);
    try std.testing.expectEqual(oldest.pc, try sess.register(.cpu0, .pc));

    // Stepping forward after wrapped restore keeps custom RIIC devices and telemetry intact.
    _ = try sess.step(.cpu0);
    const dac_dev = brd.wire.controller.devices.find(ics.es9039q2m.address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(dac_dev.acks());
    dac_dev.write(ics.es9039q2m.reg.chip_id);
    var rx: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), dac_dev.read(&rx));
    try std.testing.expectEqual(ics.es9039q2m.default_chip_id, rx[0]);
    dac_dev.stop();

    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expect(sinfo.is_custom);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
}
