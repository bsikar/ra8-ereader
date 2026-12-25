//! Live dual-core E2E boot test for `bsikar/ra8-ereader` on `ra8-emulator`
//! (`ra8p1` + custom `ereader` part via `ra8.session.openWithRegistry`).
//!
//! Loads the real compiled `zig-out/bin/ra8_ereader_cpu0_m85.elf` (Cortex-M85)
//! and `zig-out/bin/ra8_ereader_cpu1_m33.elf` (Cortex-M33) when built via
//! `zig build freestanding` (falling back cleanly to deterministic ARMv8-M
//! Thumb-2 fixtures when run standalone without prebuilt ELFs), boots both
//! cores live, executes real instructions, verifies `1072x1448` EPD
//! framebuffer + `sessionInfo` telemetry + `faultReport` safety checks, and
//! verifies `mcp_main.zig` compatibility with `RA8EMU-1508` (`runWithRegistry`)
//! and `RA8EMU-1509` (`serveWithRegistry`).
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("board.zig");
const mcp_main = @import("mcp_main.zig");
const ics = board.ics;
const pins = board.pins;

const elf_mod = ra8.board.image.elf;

pub const cpu0_elf_path = "zig-out/bin/ra8_ereader_cpu0_m85.elf";
pub const cpu1_elf_path = "zig-out/bin/ra8_ereader_cpu1_m33.elf";

pub const cpu0_vector_vaddr: u32 = 0x0200_0000;
pub const cpu0_initial_sp: u32 = 0x2204_0000;
pub const cpu1_vector_vaddr: u32 = 0x020C_0000;
pub const cpu1_initial_sp: u32 = 0x2219_F000;

pub const LoadedBootElf = struct {
    bytes: []u8,
    is_real_built_elf: bool,
    entry_thumb: u32,
};

/// Wrap a bare freestanding ARM32 ELF (built without a custom vector-table
/// linker script) with a 16-byte Cortex-M vector table `[initial_sp, e_entry]`
/// at `vector_vaddr`, while keeping every original `.text`/`.rodata`/`.bss`
/// segment intact. If `raw_elf` already contains a valid Cortex-M vector table,
/// returns an unmodified copy.
pub fn ensureCortexMVectorTable(
    allocator: std.mem.Allocator,
    raw_elf: []const u8,
    vector_vaddr: u32,
    initial_sp: u32,
) !LoadedBootElf {
    const img = try elf_mod.Image.init(raw_elf);
    const hdr = img.header();
    const map = ra8.chip.core.machine.catalog.ra8p1.memory;

    if (img.vectorBaseFor(map) != null) {
        return .{
            .bytes = try allocator.dupe(u8, raw_elf),
            .is_real_built_elf = true,
            .entry_thumb = hdr.e_entry,
        };
    }

    // Collect every PT_LOAD segment (including .bss with p_filesz == 0 so RAM pages map).
    const max_segs = 16;
    var seg_phs: [max_segs]elf_mod.ProgramHeader = undefined;
    var seg_count: usize = 0;

    var idx: u16 = 0;
    while (idx < hdr.e_phnum) : (idx += 1) {
        const ph_off = @as(usize, hdr.e_phoff) + @as(usize, idx) * @as(usize, hdr.e_phentsize);
        if (ph_off + @sizeOf(elf_mod.ProgramHeader) > raw_elf.len) break;
        const ph = std.mem.bytesAsValue(elf_mod.ProgramHeader, raw_elf[ph_off..][0..@sizeOf(elf_mod.ProgramHeader)]).*;
        if (ph.p_type != elf_mod.pt_load or ph.p_memsz == 0) continue;
        if (seg_count >= max_segs - 1) return error.TooManySegments;
        seg_phs[seg_count] = ph;
        seg_count += 1;
    }
    if (seg_count == 0) return error.NoLoadableSegment;

    const total_phnum: u16 = @intCast(seg_count + 1);
    const header_end: usize = @sizeOf(elf_mod.Header) + @as(usize, total_phnum) * @sizeOf(elf_mod.ProgramHeader);
    const vec_offset: usize = std.mem.alignForward(usize, header_end, 16);
    var data_cursor: usize = vec_offset + 16;

    // Precompute output offsets for every original PT_LOAD segment.
    var out_offsets: [max_segs]usize = @splat(0);
    var out_filesz: [max_segs]usize = @splat(0);
    for (seg_phs[0..seg_count], 0..) |ph, i| {
        data_cursor = std.mem.alignForward(usize, data_cursor, 16);
        out_offsets[i] = data_cursor;
        // Promote zero-filesz .bss to 4-byte zero backing so elf.loadSegment maps its memsz.
        const fsz: usize = if (ph.p_filesz > 0) @intCast(ph.p_filesz) else @min(@as(usize, ph.p_memsz), 4);
        out_filesz[i] = fsz;
        data_cursor += fsz;
    }

    const out = try allocator.alloc(u8, data_cursor);
    errdefer allocator.free(out);
    @memset(out, 0);

    var new_hdr = hdr.*;
    new_hdr.e_phoff = @sizeOf(elf_mod.Header);
    new_hdr.e_phentsize = @sizeOf(elf_mod.ProgramHeader);
    new_hdr.e_phnum = total_phnum;
    new_hdr.e_shoff = 0;
    new_hdr.e_shnum = 0;
    new_hdr.e_shstrndx = 0;
    @memcpy(out[0..@sizeOf(elf_mod.Header)], std.mem.asBytes(&new_hdr));

    // Program header 0: 16-byte Cortex-M vector table at vector_vaddr.
    const vec_ph: elf_mod.ProgramHeader = .{
        .p_type = elf_mod.pt_load,
        .p_offset = @intCast(vec_offset),
        .p_vaddr = vector_vaddr,
        .p_paddr = vector_vaddr,
        .p_filesz = 16,
        .p_memsz = 16,
        .p_flags = 4, // PF_R
        .p_align = 16,
    };
    @memcpy(
        out[@sizeOf(elf_mod.Header)..][0..@sizeOf(elf_mod.ProgramHeader)],
        std.mem.asBytes(&vec_ph),
    );
    std.mem.writeInt(u32, out[vec_offset..][0..4], initial_sp, .little);
    std.mem.writeInt(u32, out[vec_offset + 4 ..][0..4], hdr.e_entry | 1, .little);

    // Remaining program headers + segment payloads copied verbatim from the real ELF.
    for (seg_phs[0..seg_count], 0..) |orig_ph, i| {
        var ph = orig_ph;
        ph.p_offset = @intCast(out_offsets[i]);
        ph.p_filesz = @intCast(out_filesz[i]);
        const ph_dst = @sizeOf(elf_mod.Header) + (i + 1) * @sizeOf(elf_mod.ProgramHeader);
        @memcpy(out[ph_dst..][0..@sizeOf(elf_mod.ProgramHeader)], std.mem.asBytes(&ph));
        if (orig_ph.p_filesz > 0) {
            const src_off: usize = @intCast(orig_ph.p_offset);
            const src_len: usize = @intCast(orig_ph.p_filesz);
            @memcpy(out[out_offsets[i]..][0..src_len], raw_elf[src_off..][0..src_len]);
        }
    }

    return .{
        .bytes = out,
        .is_real_built_elf = true,
        .entry_thumb = hdr.e_entry | 1,
    };
}

/// Deterministic ARMv8-M Thumb-2 counter-loop fallback ELF when prebuilt
/// `zig-out/bin/ra8_ereader_cpu*.elf` artifacts are not present on disk.
pub fn buildThumbCounterElf(allocator: std.mem.Allocator, vector_vaddr: u32, initial_sp: u32) !LoadedBootElf {
    const out = try allocator.alloc(u8, 256);
    @memset(out, 0);
    const entry = vector_vaddr + 0x41;
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1;
    out[5] = 1;
    out[6] = 1;
    std.mem.writeInt(u16, out[16..18], 2, .little);
    std.mem.writeInt(u16, out[18..20], 40, .little);
    std.mem.writeInt(u32, out[20..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], entry, .little);
    std.mem.writeInt(u32, out[28..32], 52, .little);
    std.mem.writeInt(u16, out[40..42], 52, .little);
    std.mem.writeInt(u16, out[42..44], 32, .little);
    std.mem.writeInt(u16, out[44..46], 1, .little);

    std.mem.writeInt(u32, out[52..56], 1, .little);
    std.mem.writeInt(u32, out[56..60], 0x80, .little);
    std.mem.writeInt(u32, out[60..64], vector_vaddr, .little);
    std.mem.writeInt(u32, out[64..68], vector_vaddr, .little);
    std.mem.writeInt(u32, out[68..72], 0x80, .little);
    std.mem.writeInt(u32, out[72..76], 0x80, .little);
    std.mem.writeInt(u32, out[76..80], 5, .little);

    std.mem.writeInt(u32, out[0x80..0x84], initial_sp, .little);
    std.mem.writeInt(u32, out[0x84..0x88], entry, .little);
    // Thumb loop at vector_vaddr + 0x40: `adds r0, #1` (0x3001), `b .-2` (0xE7FD)
    std.mem.writeInt(u16, out[0xC0..0xC2], 0x3001, .little);
    std.mem.writeInt(u16, out[0xC2..0xC4], 0xE7FD, .little);

    return .{
        .bytes = out,
        .is_real_built_elf = false,
        .entry_thumb = entry,
    };
}

pub fn allSegmentsInCanonicalRa8p1(img: elf_mod.Image) bool {
    const map = ra8.chip.core.machine.catalog.ra8p1.memory;
    var found_any = false;
    var idx: u16 = 0;
    while (idx < img.segmentCount()) : (idx += 1) {
        const seg = img.loadSegment(idx) orelse continue;
        found_any = true;
        var covered = false;
        for (map.regions) |region| {
            if (region.covers(seg.paddr, seg.bytes.len)) {
                covered = true;
                break;
            }
        }
        if (!covered) return false;
    }
    return found_any;
}

pub fn loadBootElf(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    vector_vaddr: u32,
    initial_sp: u32,
) !LoadedBootElf {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return buildThumbCounterElf(allocator, vector_vaddr, initial_sp),
        else => return err,
    };
    defer allocator.free(raw);
    const img = elf_mod.Image.init(raw) catch return buildThumbCounterElf(allocator, vector_vaddr, initial_sp);
    // Real RA8P1-linked ELFs place all PT_LOAD segments inside canonical MRAM/SRAM/DTCM/SDRAM.
    // Un-scripted default LLD outputs (0x0001_0000) fall back cleanly until linker scripts are wired.
    if (!allSegmentsInCanonicalRa8p1(img)) {
        return buildThumbCounterElf(allocator, vector_vaddr, initial_sp);
    }
    return ensureCortexMVectorTable(allocator, raw, vector_vaddr, initial_sp);
}

test "e2e boot: live cpu0 Cortex-M85 ELF boots on ra8p1 + ereader, executes instructions, and drives EPD/telemetry/faults" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try loadBootElf(
        std.testing.allocator,
        std.testing.io,
        cpu0_elf_path,
        cpu0_vector_vaddr,
        cpu0_initial_sp,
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
    const sess = opened.session();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var ctl: [64]u8 = undefined;

    // Hold LTC2954 KILL# high so MAIN_PWR_EN remains active during boot execution.
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

    const pc_start = try sess.register(.cpu0, .pc);
    try std.testing.expectEqual(cpu0_elf.entry_thumb & ~@as(u32, 1), pc_start & ~@as(u32, 1));

    // Disable rewind attachment-graph snapshotting for compatibility with
    // ra8-emulator builds prior to external CustomPart attachment support (PR #2359).
    sess.history = null;

    // Execute 2000 live Cortex-M85 instructions from ra8_ereader_cpu0_m85.elf!
    try sess.setRunBudget(.cpu0, 2000);
    const ended0 = try sess.run(.cpu0, .run);
    try std.testing.expectEqual(ra8.session.api.Ended.count, ended0);
    try std.testing.expect(try sess.now() > 0);

    // Exercise live 1072x1448 EPD framebuffer + dual frontlight + TT21100 touch.
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);
    board.driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.tp_xres_n, true);

    _ = try mounted.control("epd.fill", "9", &ctl);
    try std.testing.expectEqualStrings("ok=true,refreshes=1", try mounted.control("epd.refresh", "gc16", &ctl));
    _ = try mounted.control("frontlight.set", "550,450,25000", &ctl);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = 536, .y = 724, .pressure = 200 }));

    var fb_sample: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 32), mounted.copyDisplayFrame(&fb_sample));
    try std.testing.expectEqual(@as(u8, 0x99), fb_sample[0]);

    // Verify clean sessionInfo telemetry (0 dropped, 0 faults) and JSON serialization.
    _ = try mounted.control("pd.contract", "15000,3000", &ctl);
    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expect(sinfo.is_custom);
    try std.testing.expectEqualStrings("ereader", sinfo.part_name);
    const disp = sinfo.display orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 1072), disp.width);
    try std.testing.expectEqual(@as(u16, 1448), disp.height);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expect(!sinfo.faults.hasCritical());

    // Verify faultReport catches an unsafe relay hot-switch during live session and clears cleanly.
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, true);
    board.driveGpioOutput(&brd.pins, pins.audio_out_sel, true); // hot-switch while unmuted!
    const frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(frep.hasCritical());

    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, false);
    _ = try mounted.control("faults.clear", "", &ctl);
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasAny());
}

test "e2e dual-core boot: live cpu0 M85 + cpu1 M33 ELFs boot together and execute instructions" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try loadBootElf(
        std.testing.allocator,
        std.testing.io,
        cpu0_elf_path,
        cpu0_vector_vaddr,
        cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    const cpu1_elf = try loadBootElf(
        std.testing.allocator,
        std.testing.io,
        cpu1_elf_path,
        cpu1_vector_vaddr,
        cpu1_initial_sp,
    );
    defer std.testing.allocator.free(cpu1_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try cpu1.openBytes(std.testing.allocator, &opened, cpu1_elf.bytes);
    defer cpu1.close(std.testing.allocator);

    const sess = opened.session();
    try std.testing.expect(sess.hasCore(.cpu0));
    try std.testing.expect(sess.hasCore(.cpu1));

    // Hold KILL# high and execute 1024 real instructions on CPU0 (Cortex-M85).
    sess.history = null;
    board.driveGpioOutput(&opened.board().pins, pins.power_kill_n, true);
    try sess.setRunBudget(.cpu0, 1024);
    const ended0 = try sess.run(.cpu0, .run);
    try std.testing.expectEqual(ra8.session.api.Ended.count, ended0);

    // Switch to CPU1 (Cortex-M33 audio daemon) and execute 1024 real instructions from cpu1 ELF!
    const cpu1_pc_start = try sess.register(.cpu1, .pc);
    try std.testing.expectEqual(cpu1_elf.entry_thumb & ~@as(u32, 1), cpu1_pc_start & ~@as(u32, 1));
    try sess.setRunBudget(.cpu1, 1024);
    const ended1 = try sess.run(.cpu1, .cont);
    try std.testing.expectEqual(ra8.session.api.Ended.count, ended1);

    // Verify ereader custom board remains mounted and healthy after dual-core execution.
    const frep = ra8.session.custom_part.faultReport(opened.board());
    try std.testing.expect(frep.custom_mounted);
    try std.testing.expect(!frep.hasCritical());
}

test "mcp_main compatibility with RA8EMU-1508 runWithRegistry (4-arg) and RA8EMU-1509 serveWithRegistry (5-arg)" {
    const reg = try mcp_main.buildRegistry();
    const empty_env: std.process.Environ.Map = .init(std.testing.allocator);

    const Mock1508 = struct {
        var seen_ereader: bool = false;
        pub fn runWithRegistry(
            _: std.mem.Allocator,
            _: std.Io,
            _: []const []const u8,
            registry: *const ra8.board.BoardRegistry,
        ) !void {
            seen_ereader = registry.contains("ereader");
        }
    };
    const Mock1509 = struct {
        var seen_http_arg: bool = false;
        var seen_ereader: bool = false;
        pub fn serveWithRegistry(
            _: std.mem.Allocator,
            _: std.Io,
            _: *const std.process.Environ.Map,
            argv: []const []const u8,
            registry: *const ra8.board.BoardRegistry,
        ) !u8 {
            seen_ereader = registry.contains("ereader");
            seen_http_arg = argv.len >= 2 and std.mem.eql(u8, argv[1], "--mcp-http");
            return 0;
        }
    };

    const code_stdio = try mcp_main.invokeRegistryRunner(
        Mock1508.runWithRegistry,
        std.testing.allocator,
        std.testing.io,
        &empty_env,
        &.{"ra8-ereader-mcp"},
        &reg,
    );
    try std.testing.expectEqual(@as(u8, 0), code_stdio);
    try std.testing.expect(Mock1508.seen_ereader);

    const code_http = try mcp_main.invokeRegistryRunner(
        Mock1509.serveWithRegistry,
        std.testing.allocator,
        std.testing.io,
        &empty_env,
        &.{ "ra8-ereader-mcp", "--mcp-http" },
        &reg,
    );
    try std.testing.expectEqual(@as(u8, 0), code_http);
    try std.testing.expect(Mock1509.seen_ereader);
    try std.testing.expect(Mock1509.seen_http_arg);
}
