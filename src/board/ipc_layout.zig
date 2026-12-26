//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cortex-M85 (CPU0) <-> Cortex-M33 (CPU1) shared-SRAM IPC mailbox, `fw_rpc`
//! SPSC ring layout, and Armv8-M PMSAv8 non-cacheable MPU region descriptors.
//!
//! Placed in upper on-chip SRAM (`0x2218_0000..0x2219_0000`, 64 KiB) strictly
//! disjoint from `SRAM_CPU0` (`0x2200_0000`), `NOINIT_CRASHLOG` (`0x220F_FF00`),
//! `.fwapp` sandbox SRAM (`0x2210_0000..0x2218_0000`), and `SRAM_CPU1` (`0x2219_0000`).

const std = @import("std");
const memory_map = @import("memory_map.zig");

/// Cortex-M85 D-Cache line size and Armv8-M PMSAv8 MPU base/limit granularity.
pub const cacheline_bytes: u32 = 32;
pub const pmsav8_granularity_bytes: u32 = 32;

/// Mailbox magic (`"RA8I"` = `0x5241_3849`) and ABI version.
pub const mailbox_magic: u32 = 0x5241_3849;
pub const mailbox_version: u16 = 1;

/// Shared IPC SRAM region bounds (64 KiB directly below `SRAM_CPU1`).
pub const region_base: u32 = 0x2218_0000;
pub const region_size: u32 = 64 * 1024;
pub const region_end_exclusive: u32 = region_base + region_size;

pub const SubRegion = struct {
    name: []const u8,
    base: u32,
    size: u32,
    require_power_of_two: bool = false,

    pub fn endExclusive(self: SubRegion) u64 {
        return @as(u64, self.base) + @as(u64, self.size);
    }

    pub fn overlaps(a: SubRegion, b: SubRegion) bool {
        return @as(u64, a.base) < b.endExclusive() and @as(u64, b.base) < a.endExclusive();
    }
};

/// Dedicated cacheline-separated mailbox control block (`256 B` = 8 cachelines).
/// Line 0: M85 -> M33 state/magic/version/doorbell.
/// Line 1: M33 -> M85 ready/state/doorbell/fault flags.
pub const mailbox_header: SubRegion = .{
    .name = "IPC_MAILBOX_HEADER",
    .base = region_base + 0x0000,
    .size = 256,
};

/// Lock-free single-writer (CPU1 M33) / multi-reader (CPU0 M85) SeqLock audio snapshot (`512 B`).
pub const seqlock_audio_snapshot: SubRegion = .{
    .name = "IPC_SEQLOCK_AUDIO_SNAPSHOT",
    .base = region_base + 0x0100,
    .size = 512,
};

/// SPSC control block for `M85 -> M33` `fw_rpc` command ring (`128 B`: separate head/tail lines).
pub const rpc_cmd_ctrl: SubRegion = .{
    .name = "IPC_RPC_CMD_CTRL",
    .base = region_base + 0x0300,
    .size = 128,
};

/// SPSC control block for `M33 -> M85` `fw_rpc` event/response ring (`128 B`: separate head/tail lines).
pub const rpc_evt_ctrl: SubRegion = .{
    .name = "IPC_RPC_EVT_CTRL",
    .base = region_base + 0x0380,
    .size = 128,
};

/// Power-of-two `8 KiB` SPSC payload ring for `M85 -> M33` `fw_rpc` commands.
pub const rpc_m85_to_m33_ring: SubRegion = .{
    .name = "IPC_RPC_M85_TO_M33_RING",
    .base = region_base + 0x0400,
    .size = 8 * 1024,
    .require_power_of_two = true,
};

/// Power-of-two `8 KiB` SPSC payload ring for `M33 -> M85` `fw_rpc` responses & events.
pub const rpc_m33_to_m85_ring: SubRegion = .{
    .name = "IPC_RPC_M33_TO_M85_RING",
    .base = region_base + 0x2400,
    .size = 8 * 1024,
    .require_power_of_two = true,
};

/// Power-of-two `32 KiB` non-cacheable shared PCM staging ring (M85 storage/net -> M33 audio DSP).
pub const audio_pcm_staging_ring: SubRegion = .{
    .name = "IPC_AUDIO_PCM_STAGING_RING",
    .base = region_base + 0x4400,
    .size = 32 * 1024,
    .require_power_of_two = true,
};

/// Reserved expansion tail (`15 KiB`) to fill exact 64 KiB IPC window cleanly.
pub const reserved_tail: SubRegion = .{
    .name = "IPC_RESERVED_TAIL",
    .base = region_base + 0xC400,
    .size = 15 * 1024,
};

pub const subregions: [8]SubRegion = .{
    mailbox_header,
    seqlock_audio_snapshot,
    rpc_cmd_ctrl,
    rpc_evt_ctrl,
    rpc_m85_to_m33_ring,
    rpc_m33_to_m85_ring,
    audio_pcm_staging_ring,
    reserved_tail,
};

/// Cacheline-separated SPSC ring control block placed in `rpc_cmd_ctrl` / `rpc_evt_ctrl`.
/// Producer writes only `head` (offset 0); consumer writes only `tail` (offset 32).
pub const SpscRingCtrl = extern struct {
    head: u32 align(32) = 0,
    _pad0: [28]u8 = @splat(0),
    tail: u32 align(32) = 0,
    _pad1: [28]u8 = @splat(0),
    capacity: u32 align(32) = 0,
    dropped_frames: u32 = 0,
    seq_errors: u32 = 0,
    _pad2: [20]u8 = @splat(0),
    _reserved: [32]u8 align(32) = @splat(0),
};

/// Cacheline-separated boot & doorbell mailbox header placed at `mailbox_header.base`.
/// ABI-stable little-endian audio state mirror at `mailbox_header.base + 0x80`
/// (cacheline 4, strictly inside the 256-byte `IPC_MAILBOX_HEADER` window).
/// Written by CPU1 (`AudioDaemon`) alongside `SharedSnapshot` (`0x2218_0100`)
/// for target-independent host/emulator inspection.
pub const audio_mirror_offset: u32 = 0x80;
pub const AudioIpcMirror = extern struct {
    magic: u32 = mailbox_magic,
    snapshot_seq: u32 = 0,
    playback_state: u8 = 0,
    output_route: u8 = 0,
    amp_mode: u8 = 0,
    eq_preset: u8 = 0,
    volume_half_db: i16 = -40,
    active_faults: u16 = 0,
    underrun_count: u32 = 0,
    frames_rendered: u32 = 0,
    rpc_peer_ready: u32 = 0,
    watchdog_faulted: u32 = 0,
};

pub const MailboxHeader = extern struct {
    // Cacheline 0: written exclusively by CPU0 (Cortex-M85).
    magic: u32 align(32) = mailbox_magic,
    version: u16 = mailbox_version,
    cpu0_state: u16 = 0,
    cpu0_doorbell: u32 = 0,
    cpu0_heartbeat_ms: u32 = 0,
    _pad0: [16]u8 = @splat(0),

    // Cacheline 1: written exclusively by CPU1 (Cortex-M33).
    cpu1_magic_ack: u32 align(32) = 0,
    cpu1_ready: u16 = 0,
    cpu1_fault_code: u16 = 0,
    cpu1_doorbell: u32 = 0,
    cpu1_heartbeat_ms: u32 = 0,
    _pad1: [16]u8 = @splat(0),
};

/// Armv8-M PMSAv8 MPU shareability field (`RBAR.SH[4:3]`).
pub const Shareability = enum(u2) {
    non_shareable = 0b00,
    outer_shareable = 0b10,
    inner_shareable = 0b11,
};

/// Armv8-M PMSAv8 MPU access permissions (`RBAR.AP[2:1]`).
pub const AccessPerm = enum(u2) {
    rw_priv_only = 0b00,
    rw_any = 0b01,
    ro_priv_only = 0b10,
    ro_any = 0b11,
};

/// MAIR attribute value for Normal Memory, Outer & Inner Non-Cacheable (`0x44`).
pub const mair_normal_non_cacheable: u8 = 0x44;

/// Armv8-M PMSAv8 MPU region descriptor (32-byte base and limit granularity).
pub const Pmsav8Region = struct {
    region_index: u8,
    base: u32,
    size: u32,
    shareability: Shareability,
    access: AccessPerm,
    execute_never: bool,
    mair_attr_index: u3,
    enabled: bool = true,

    pub fn isValid(self: Pmsav8Region) bool {
        if (self.size == 0) return false;
        if (self.base % pmsav8_granularity_bytes != 0) return false;
        if (self.size % pmsav8_granularity_bytes != 0) return false;
        const end: u64 = @as(u64, self.base) + @as(u64, self.size);
        if (end > (@as(u64, 1) << 32)) return false;
        return true;
    }

    /// Encode Armv8-M `MPU_RBAR` (`BASE[31:5] | SH[4:3] | AP[2:1] | XN[0]`).
    pub fn rbar(self: Pmsav8Region) u32 {
        return (self.base & 0xFFFF_FFE0) |
            (@as(u32, @backingInt(self.shareability)) << 3) |
            (@as(u32, @backingInt(self.access)) << 1) |
            @as(u32, @intFromBool(self.execute_never));
    }

    /// Encode Armv8-M `MPU_RLAR` (`LIMIT[31:5] | AttrIndx[3:1] | EN[0]`).
    pub fn rlar(self: Pmsav8Region) u32 {
        const end: u64 = @as(u64, self.base) + @as(u64, self.size);
        const limit_inclusive: u32 = if (end == 0) 0 else @intCast(@min(end - 1, std.math.maxInt(u32)));
        return (limit_inclusive & 0xFFFF_FFE0) |
            (@as(u32, self.mair_attr_index) << 1) |
            @as(u32, @intFromBool(self.enabled));
    }
};

/// Canonical PMSAv8 MPU descriptor for CPU0 (Cortex-M85) viewing the 64 KiB IPC SRAM.
pub const cpu0_ipc_mpu_region: Pmsav8Region = .{
    .region_index = 4,
    .base = region_base,
    .size = region_size,
    .shareability = .outer_shareable,
    .access = .rw_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

/// Canonical PMSAv8 MPU descriptor for CPU1 (Cortex-M33) viewing the 64 KiB IPC SRAM.
pub const cpu1_ipc_mpu_region: Pmsav8Region = .{
    .region_index = 4,
    .base = region_base,
    .size = region_size,
    .shareability = .outer_shareable,
    .access = .rw_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

/// Optional strict read-only M85 view of the M33-owned SeqLock audio snapshot subregion.
pub const cpu0_snapshot_ro_mpu_region: Pmsav8Region = .{
    .region_index = 5,
    .base = seqlock_audio_snapshot.base,
    .size = seqlock_audio_snapshot.size,
    .shareability = .outer_shareable,
    .access = .ro_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

pub const LayoutError = error{
    NotCachelineAligned,
    NotPowerOfTwo,
    ZeroSize,
    OutOfParentBounds,
    SubRegionOverlap,
    ParentSizeMismatch,
    OverlapsOtherPhysicalRegion,
    InvalidMpuDescriptor,
    StructLayoutMismatch,
};

pub fn validateSubRegions(parent_base: u32, parent_size: u32, list: []const SubRegion) LayoutError!void {
    if (parent_size == 0) return error.ZeroSize;
    if (parent_base % pmsav8_granularity_bytes != 0 or parent_size % pmsav8_granularity_bytes != 0) {
        return error.NotCachelineAligned;
    }
    const parent_end: u64 = @as(u64, parent_base) + @as(u64, parent_size);
    if (parent_end > (@as(u64, 1) << 32)) return error.OutOfParentBounds;
    var total: u64 = 0;
    for (list, 0..) |r, i| {
        if (r.size == 0) return error.ZeroSize;
        if (r.base % cacheline_bytes != 0 or r.size % cacheline_bytes != 0) {
            return error.NotCachelineAligned;
        }
        if (r.require_power_of_two and !std.math.isPowerOfTwo(r.size)) {
            return error.NotPowerOfTwo;
        }
        if (@as(u64, r.base) < parent_base or r.endExclusive() > parent_end) {
            return error.OutOfParentBounds;
        }
        for (list[i + 1 ..]) |other| {
            if (r.overlaps(other)) return error.SubRegionOverlap;
        }
        total += r.size;
    }
    if (total != parent_size) return error.ParentSizeMismatch;
}

pub fn validateAll() LayoutError!void {
    try validateSubRegions(region_base, region_size, &subregions);

    // Ensure shared IPC region never overlaps any fixed physical region in memory_map.zig.
    const ipc_mem: memory_map.Region = .{
        .name = "SRAM_IPC_MAILBOX",
        .base = region_base,
        .size = region_size,
        .access = .rw,
        .kind = .internal_sram,
    };
    for (memory_map.physical_regions) |phys| {
        if (ipc_mem.overlaps(phys)) return error.OverlapsOtherPhysicalRegion;
    }

    // Verify extern struct ABI alignments & bounds.
    if (@sizeOf(SpscRingCtrl) != rpc_cmd_ctrl.size or @sizeOf(SpscRingCtrl) != rpc_evt_ctrl.size) {
        return error.StructLayoutMismatch;
    }
    if (@offsetOf(SpscRingCtrl, "head") != 0 or @offsetOf(SpscRingCtrl, "tail") != cacheline_bytes) {
        return error.StructLayoutMismatch;
    }
    if (@sizeOf(MailboxHeader) > mailbox_header.size or
        @offsetOf(MailboxHeader, "cpu1_magic_ack") != cacheline_bytes)
    {
        return error.StructLayoutMismatch;
    }

    // Verify PMSAv8 MPU descriptors are strictly valid and non-executable.
    const mpu_regions = [_]Pmsav8Region{
        cpu0_ipc_mpu_region,
        cpu1_ipc_mpu_region,
        cpu0_snapshot_ro_mpu_region,
    };
    for (mpu_regions) |m| {
        if (!m.isValid() or !m.execute_never) return error.InvalidMpuDescriptor;
    }
}

comptime {
    validateAll() catch |err| @compileError("ipc_layout invariant failed: " ++ @errorName(err));
}

test "ipc layout comptime and runtime validation passes with exact PMSAv8 encodings" {
    try validateAll();
    try std.testing.expectEqual(@as(u32, 0x2218_0011), cpu0_ipc_mpu_region.rbar());
    try std.testing.expectEqual(@as(u32, 0x2218_FFE3), cpu0_ipc_mpu_region.rlar());
    try std.testing.expectEqual(cpu0_ipc_mpu_region.rbar(), cpu1_ipc_mpu_region.rbar());
    try std.testing.expectEqual(cpu0_ipc_mpu_region.rlar(), cpu1_ipc_mpu_region.rlar());
    try std.testing.expectEqual(@as(u32, 0x2218_0115), cpu0_snapshot_ro_mpu_region.rbar());
    try std.testing.expectEqual(@as(u32, 0x2218_02E3), cpu0_snapshot_ro_mpu_region.rlar());
}

test "ipc negative checks reject unaligned, non-power-of-two, overlapping, and OOB subregions" {
    const unaligned = [_]SubRegion{.{ .name = "BAD", .base = region_base + 16, .size = region_size }};
    try std.testing.expectError(error.NotCachelineAligned, validateSubRegions(region_base, region_size, &unaligned));

    const bad_pow2 = [_]SubRegion{.{ .name = "BAD_RING", .base = region_base, .size = 96, .require_power_of_two = true }};
    try std.testing.expectError(error.NotPowerOfTwo, validateSubRegions(region_base, 96, &bad_pow2));

    const overlap = [_]SubRegion{
        .{ .name = "A", .base = region_base, .size = 64 },
        .{ .name = "B", .base = region_base + 32, .size = 64 },
    };
    try std.testing.expectError(error.SubRegionOverlap, validateSubRegions(region_base, 128, &overlap));

    const oob = [_]SubRegion{.{ .name = "OOB", .base = region_base + 64, .size = 64 }};
    try std.testing.expectError(error.OutOfParentBounds, validateSubRegions(region_base, 64, &oob));

    const bad_mpu: Pmsav8Region = .{
        .region_index = 4,
        .base = region_base + 4,
        .size = 64,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    };
    try std.testing.expect(!bad_mpu.isValid());
}

test "ipc_layout fault injection: zero size, parent mismatch, 4GiB wraparound, and safe rlar bounds" {
    const empty: [0]SubRegion = .{};
    try std.testing.expectError(error.ZeroSize, validateSubRegions(region_base, 0, &empty));
    try std.testing.expectError(error.OutOfParentBounds, validateSubRegions(0xFFFF_FFE0, 64, &empty));
    try std.testing.expectError(error.ParentSizeMismatch, validateSubRegions(region_base, 64, &empty));

    const zero_sub = [_]SubRegion{.{ .name = "Z", .base = region_base, .size = 0 }};
    try std.testing.expectError(error.ZeroSize, validateSubRegions(region_base, 64, &zero_sub));

    const underfilled = [_]SubRegion{.{ .name = "HALF", .base = region_base, .size = 32 }};
    try std.testing.expectError(error.ParentSizeMismatch, validateSubRegions(region_base, 64, &underfilled));

    // Invalid Pmsav8Region descriptors (zero size, 4 GiB wrap) are rejected by isValid and never panic in rlar().
    const zero_mpu: Pmsav8Region = .{
        .region_index = 4,
        .base = 0,
        .size = 0,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    };
    try std.testing.expect(!zero_mpu.isValid());
    try std.testing.expectEqual(@as(u32, 0x0000_0003), zero_mpu.rlar());

    const wrap_mpu: Pmsav8Region = .{
        .region_index = 4,
        .base = 0xFFFF_FFE0,
        .size = 64,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    };
    try std.testing.expect(!wrap_mpu.isValid());
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFE3), wrap_mpu.rlar());
}
