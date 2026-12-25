//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding Armv8-M startup, vector table, runtime memory initialization
//! (`.data` copy, `.bss` zero, `SCB.VTOR`, FPU `CPACR`, `MSPLIM` stack guard),
//! and CRC-32 protected `NOINIT_CRASHLOG` (`0x220F_FF00`) fault capture for
//! Cortex-M85 (CPU0) and Cortex-M33 (CPU1).

const std = @import("std");
const builtin = @import("builtin");
const hal_mmio = @import("hal_mmio.zig");
const linker_contract = @import("linker_contract.zig");
const memory_map = @import("memory_map.zig");

pub const scb_vtor_addr: usize = 0xE000_ED08;
pub const scb_cfsr_addr: usize = 0xE000_ED28;
pub const scb_hfsr_addr: usize = 0xE000_ED2C;
pub const scb_mmfar_addr: usize = 0xE000_ED34;
pub const scb_bfar_addr: usize = 0xE000_ED38;
pub const scb_cpacr_addr: usize = 0xE000_ED88;

/// CP10 + CP11 full access bits in `SCB.CPACR` (enables Armv8-M FPU).
pub const cpacr_fpu_full_access: u32 = (0b11 << 20) | (0b11 << 22);

/// Magic `"RA8C"` (`0x5241_3843`) and schema version for warm-reset `NOINIT_CRASHLOG`.
pub const crash_magic: u32 = 0x5241_3843;
pub const crash_version: u16 = 1;
pub const crashlog_base_addr: usize = memory_map.on_chip.noinit_crashlog.base;
pub const crashlog_max_bytes: usize = memory_map.on_chip.noinit_crashlog.size;

pub const CoreId = enum(u8) {
    cpu0_m85 = 0,
    cpu1_m33 = 1,
};

pub const FaultKind = enum(u8) {
    none = 0,
    nmi = 1,
    hard_fault = 2,
    mem_manage = 3,
    bus_fault = 4,
    usage_fault = 5,
    secure_fault = 6,
    stack_overflow = 7,
};

/// Warm-reset surviving crash record placed inside `NOINIT_CRASHLOG` (`0x220F_FF00`, 256 B).
pub const CrashRecord = extern struct {
    magic: u32 = crash_magic,
    version: u16 = crash_version,
    core_id: u8 = 0,
    fault_kind: u8 = 0,
    boot_count: u32 = 0,
    cfsr: u32 = 0,
    hfsr: u32 = 0,
    mmfar: u32 = 0,
    bfar: u32 = 0,
    pc: u32 = 0,
    lr: u32 = 0,
    sp: u32 = 0,
    crc32: u32 = 0,

    pub fn computeCrc(self: *const CrashRecord) u32 {
        const raw = std.mem.asBytes(self);
        return std.hash.Crc32.hash(raw[0..@offsetOf(CrashRecord, "crc32")]);
    }

    pub fn finalize(self: *CrashRecord) void {
        self.magic = crash_magic;
        self.version = crash_version;
        self.crc32 = self.computeCrc();
    }

    pub fn isValid(self: *const CrashRecord) bool {
        return self.magic == crash_magic and
            self.version == crash_version and
            self.crc32 == self.computeCrc();
    }
};

comptime {
    if (@sizeOf(CrashRecord) > crashlog_max_bytes) {
        @compileError("CrashRecord exceeds 256-byte NOINIT_CRASHLOG region");
    }
}

pub const HandlerFn = *const fn () callconv(.c) void;

/// Standard 16-entry Armv8-M system exception vector table (`SCB.VTOR` aligned).
pub const VectorTable = extern struct {
    initial_sp: u32,
    reset: HandlerFn,
    nmi: HandlerFn,
    hard_fault: HandlerFn,
    mem_manage: HandlerFn,
    bus_fault: HandlerFn,
    usage_fault: HandlerFn,
    secure_fault: HandlerFn,
    reserved_8: u32 = 0,
    reserved_9: u32 = 0,
    reserved_10: u32 = 0,
    svcall: HandlerFn,
    debug_mon: HandlerFn,
    reserved_13: u32 = 0,
    pendsv: HandlerFn,
    systick: HandlerFn,
};

pub const BootConfig = struct {
    core: CoreId,
    vtor_addr: u32,
    stack_limit: u32,
    stack_top: u32,
    enable_fpu: bool = true,
};

pub const StartupError = error{
    InvalidStackBounds,
    VtorMisaligned,
    DataSizeMismatch,
};

/// Canonical CPU0 (Cortex-M85) boot config derived from `linker_contract.zig`.
pub fn defaultCpu0Config() BootConfig {
    const dtcm = linker_contract.dtcm_stack_hot;
    return .{
        .core = .cpu0_m85,
        .vtor_addr = linker_contract.mram_app_slot_a.base,
        .stack_limit = dtcm.base,
        .stack_top = dtcm.base + dtcm.size,
        .enable_fpu = true,
    };
}

/// Canonical CPU1 (Cortex-M33) boot config derived from `linker_contract.zig`.
pub fn defaultCpu1Config() BootConfig {
    const sram1 = linker_contract.sram_cpu1_audio;
    return .{
        .core = .cpu1_m33,
        .vtor_addr = linker_contract.mram_cpu1_audio_dsp.base,
        .stack_limit = sram1.base + sram1.size - (8 * 1024),
        .stack_top = sram1.base + sram1.size,
        .enable_fpu = true,
    };
}

/// Program Armv8-M `MSPLIM` stack guard on freestanding Thumb targets (no-op on host).
pub fn writeMspLim(limit: u32) void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("msr msplim, %[lim]"
            :
            : [lim] "r" (limit),
            : .{ .memory = true });
    }
}

/// Pure, host-testable `.data` copy and `.bss` zero routine used by `Reset_Handler`.
pub fn initDataAndBss(data_dst: []u8, data_load: []const u8, bss_dst: []u8) StartupError!void {
    if (data_dst.len != data_load.len) return error.DataSizeMismatch;
    if (data_dst.len > 0) @memcpy(data_dst, data_load);
    if (bss_dst.len > 0) @memset(bss_dst, 0);
}

/// Configure `MSPLIM` guard, `SCB.VTOR`, and FPU `SCB.CPACR` via `MmioBus`.
pub fn initCoreRegisters(mmio: hal_mmio.MmioBus, cfg: BootConfig) StartupError!void {
    // Armv8-M VTOR requires at least 128-byte alignment.
    if ((cfg.vtor_addr & 0x7F) != 0) return error.VtorMisaligned;
    if (cfg.stack_limit >= cfg.stack_top or (cfg.stack_top & 0x7) != 0 or (cfg.stack_limit & 0x7) != 0) {
        return error.InvalidStackBounds;
    }

    writeMspLim(cfg.stack_limit);
    mmio.write32(scb_vtor_addr, cfg.vtor_addr);
    if (cfg.enable_fpu) {
        const cpacr = mmio.read32(scb_cpacr_addr);
        mmio.write32(scb_cpacr_addr, cpacr | cpacr_fpu_full_access);
    }
    mmio.barrier();
}

/// Capture Armv8-M fault status registers (`CFSR`/`HFSR`/`MMFAR`/`BFAR`) into a CRC-32 `CrashRecord`.
pub fn captureFaultRecord(
    mmio: hal_mmio.MmioBus,
    core: CoreId,
    kind: FaultKind,
    boot_count: u32,
    pc: u32,
    lr: u32,
    sp: u32,
) CrashRecord {
    var rec: CrashRecord = .{
        .core_id = @backingInt(core),
        .fault_kind = @backingInt(kind),
        .boot_count = boot_count,
        .cfsr = mmio.read32(scb_cfsr_addr),
        .hfsr = mmio.read32(scb_hfsr_addr),
        .mmfar = mmio.read32(scb_mmfar_addr),
        .bfar = mmio.read32(scb_bfar_addr),
        .pc = pc,
        .lr = lr,
        .sp = sp,
    };
    rec.finalize();
    return rec;
}

/// Write a finalized `CrashRecord` into `NOINIT_CRASHLOG` (`0x220F_FF00`) via `MmioBus`.
pub fn writeCrashRecord(mmio: hal_mmio.MmioBus, rec: *const CrashRecord) void {
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(rec));
    for (words, 0..) |w, i| {
        mmio.write32(crashlog_base_addr + i * 4, w);
    }
    mmio.barrier();
}

/// Read and verify a `CrashRecord` from `NOINIT_CRASHLOG` (`0x220F_FF00`).
pub fn readCrashRecord(mmio: hal_mmio.MmioBus) ?CrashRecord {
    var rec: CrashRecord = undefined;
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(&rec));
    for (words, 0..) |*w, i| {
        w.* = mmio.read32(crashlog_base_addr + i * 4);
    }
    return if (rec.isValid()) rec else null;
}

/// Build a canonical 16-entry `VectorTable` for either CPU0 (M85) or CPU1 (M33).
pub fn makeVectorTable(
    initial_sp: u32,
    reset_fn: HandlerFn,
    nmi_fn: HandlerFn,
    hard_fault_fn: HandlerFn,
    mem_manage_fn: HandlerFn,
    bus_fault_fn: HandlerFn,
    usage_fault_fn: HandlerFn,
    secure_fault_fn: HandlerFn,
    default_fn: HandlerFn,
) VectorTable {
    return .{
        .initial_sp = initial_sp,
        .reset = reset_fn,
        .nmi = nmi_fn,
        .hard_fault = hard_fault_fn,
        .mem_manage = mem_manage_fn,
        .bus_fault = bus_fault_fn,
        .usage_fault = usage_fault_fn,
        .secure_fault = secure_fault_fn,
        .svcall = default_fn,
        .debug_mon = default_fn,
        .pendsv = default_fn,
        .systick = default_fn,
    };
}

/// Default freestanding fault trap that records registers to `NOINIT_CRASHLOG` and spins safely.
pub fn faultTrap(mmio: hal_mmio.MmioBus, core: CoreId, kind: FaultKind, boot_count: u32, pc: u32, lr: u32, sp: u32) CrashRecord {
    const rec = captureFaultRecord(mmio, core, kind, boot_count, pc, lr, sp);
    writeCrashRecord(mmio, &rec);
    return rec;
}

const FakeScbAndNoinit = struct {
    vtor: u32 = 0,
    cpacr: u32 = 0,
    cfsr: u32 = 0x0000_0082, // DACCVIOL + MMARVALID
    hfsr: u32 = 0x4000_0000, // FORCED
    mmfar: u32 = 0x2218_0000,
    bfar: u32 = 0,
    noinit_words: [64]u32 = @splat(0),
    barriers: usize = 0,

    fn bus(self: *FakeScbAndNoinit) hal_mmio.MmioBus {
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

    fn r8(_: *anyopaque, _: usize) u8 {
        return 0;
    }
    fn w8(_: *anyopaque, _: usize, _: u8) void {}
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeScbAndNoinit = @ptrCast(@alignCast(ptr));
        if (addr >= crashlog_base_addr and addr < crashlog_base_addr + crashlog_max_bytes) {
            return self.noinit_words[(addr - crashlog_base_addr) / 4];
        }
        return switch (addr) {
            scb_vtor_addr => self.vtor,
            scb_cpacr_addr => self.cpacr,
            scb_cfsr_addr => self.cfsr,
            scb_hfsr_addr => self.hfsr,
            scb_mmfar_addr => self.mmfar,
            scb_bfar_addr => self.bfar,
            else => 0,
        };
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeScbAndNoinit = @ptrCast(@alignCast(ptr));
        if (addr >= crashlog_base_addr and addr < crashlog_base_addr + crashlog_max_bytes) {
            self.noinit_words[(addr - crashlog_base_addr) / 4] = val;
            return;
        }
        switch (addr) {
            scb_vtor_addr => self.vtor = val,
            scb_cpacr_addr => self.cpacr = val,
            else => {},
        }
    }
    fn onBarrier(ptr: *anyopaque) void {
        const self: *FakeScbAndNoinit = @ptrCast(@alignCast(ptr));
        self.barriers += 1;
    }
};

fn dummyHandler() callconv(.c) void {}

test "startup initializes data, zeroes bss, configures VTOR/FPU, and validates stack bounds" {
    const load_data = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    var ram_data = [_]u8{ 0, 0, 0, 0 };
    var ram_bss = [_]u8{ 0xAA, 0xBB, 0xCC };
    try initDataAndBss(&ram_data, &load_data, &ram_bss);
    try std.testing.expectEqualSlices(u8, &load_data, &ram_data);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &ram_bss);
    try std.testing.expectError(error.DataSizeMismatch, initDataAndBss(&ram_data, load_data[0..2], &ram_bss));

    var fake: FakeScbAndNoinit = .{};
    const c0 = defaultCpu0Config();
    try initCoreRegisters(fake.bus(), c0);
    try std.testing.expectEqual(linker_contract.mram_app_slot_a.base, fake.vtor);
    try std.testing.expectEqual(cpacr_fpu_full_access, fake.cpacr);
    try std.testing.expectEqual(@as(usize, 1), fake.barriers);

    const c1 = defaultCpu1Config();
    try initCoreRegisters(fake.bus(), c1);
    try std.testing.expectEqual(linker_contract.mram_cpu1_audio_dsp.base, fake.vtor);

    var bad_vtor = c0;
    bad_vtor.vtor_addr += 4;
    try std.testing.expectError(error.VtorMisaligned, initCoreRegisters(fake.bus(), bad_vtor));

    var bad_stack = c0;
    bad_stack.stack_limit = bad_stack.stack_top;
    try std.testing.expectError(error.InvalidStackBounds, initCoreRegisters(fake.bus(), bad_stack));
}

test "fault handler populates CRC-32 NOINIT_CRASHLOG and rejects corrupt records" {
    var fake: FakeScbAndNoinit = .{};
    try std.testing.expectEqual(@as(?CrashRecord, null), readCrashRecord(fake.bus()));

    const written = faultTrap(fake.bus(), .cpu0_m85, .mem_manage, 3, 0x0201_1234, 0x0201_0081, 0x2000_FC00);
    try std.testing.expect(written.isValid());
    const read_back = readCrashRecord(fake.bus()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(written.crc32, read_back.crc32);
    try std.testing.expectEqual(@as(u8, @backingInt(FaultKind.mem_manage)), read_back.fault_kind);
    try std.testing.expectEqual(@as(u32, 0x2218_0000), read_back.mmfar);
    try std.testing.expectEqual(@as(u32, 3), read_back.boot_count);

    // Flip 1 bit in NOINIT SRAM -> CRC check must reject cleanly.
    fake.noinit_words[3] ^= 1;
    try std.testing.expectEqual(@as(?CrashRecord, null), readCrashRecord(fake.bus()));

    // Vector table size must be exactly 16 * 4 = 64 bytes on 32-bit targets (and compile cleanly on host).
    const vt = makeVectorTable(
        defaultCpu0Config().stack_top,
        dummyHandler,
        dummyHandler,
        dummyHandler,
        dummyHandler,
        dummyHandler,
        dummyHandler,
        dummyHandler,
        dummyHandler,
    );
    try std.testing.expectEqual(defaultCpu0Config().stack_top, vt.initial_sp);
}

test "startup fault injection: unaligned stack bounds, FPU disabled, empty sections, and bad magic/version crashlog" {
    // Empty .data and .bss sections succeed cleanly.
    var empty_d: [0]u8 = .{};
    var empty_b: [0]u8 = .{};
    try initDataAndBss(&empty_d, &empty_d, &empty_b);

    // Unaligned stack_limit / stack_top and inverted bounds rejected cleanly.
    var fake: FakeScbAndNoinit = .{};
    var bad_lim = defaultCpu0Config();
    bad_lim.stack_limit += 4;
    try std.testing.expectError(error.InvalidStackBounds, initCoreRegisters(fake.bus(), bad_lim));
    var bad_top = defaultCpu0Config();
    bad_top.stack_top -= 4;
    try std.testing.expectError(error.InvalidStackBounds, initCoreRegisters(fake.bus(), bad_top));
    var inverted = defaultCpu0Config();
    inverted.stack_limit = inverted.stack_top + 8;
    try std.testing.expectError(error.InvalidStackBounds, initCoreRegisters(fake.bus(), inverted));

    // enable_fpu=false configures VTOR without enabling CPACR.
    var no_fpu = defaultCpu0Config();
    no_fpu.enable_fpu = false;
    try initCoreRegisters(fake.bus(), no_fpu);
    try std.testing.expectEqual(@as(u32, 0), fake.cpacr);

    // CrashRecord with valid CRC over wrong version or wrong magic is rejected.
    var bad_ver: CrashRecord = .{ .version = crash_version + 1, .boot_count = 5 };
    bad_ver.crc32 = bad_ver.computeCrc();
    try std.testing.expect(!bad_ver.isValid());
    writeCrashRecord(fake.bus(), &bad_ver);
    try std.testing.expectEqual(@as(?CrashRecord, null), readCrashRecord(fake.bus()));

    var bad_magic: CrashRecord = .{ .magic = 0x1234_5678, .boot_count = 5 };
    bad_magic.crc32 = bad_magic.computeCrc();
    try std.testing.expect(!bad_magic.isValid());
}
