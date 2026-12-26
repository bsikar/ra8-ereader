//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig board support package (`src/board/`) for the Renesas RA8P1
//! (`R7KA8P1KFLCAC#UC0`, BGA289 12x12 mm) ereader & audiophile DAP hardware.
//! Derived 100% read-only from `bsikar/ra8-hardware` (`specs/*.json`).

pub const mcu = @import("mcu.zig");
pub const dedicated = @import("dedicated.zig");
pub const pinmux = @import("pinmux.zig");
pub const clocks = @import("clocks.zig");
pub const memory_map = @import("memory_map.zig");
pub const i2c = @import("i2c.zig");
pub const gpio = @import("gpio.zig");
pub const power = @import("power.zig");
pub const tbds = @import("tbds.zig");
pub const validate = @import("validate.zig");
pub const ipc_layout = @import("ipc_layout.zig");
pub const ipc_transport = @import("ipc_transport.zig");
pub const linker_contract = @import("linker_contract.zig");
pub const linker_scripts = @import("linker_scripts.zig");
pub const hal_mmio = @import("hal_mmio.zig");
pub const startup = @import("startup.zig");
pub const clock_tree_hw = @import("clock_tree_hw.zig");
pub const sdram_ospi_init = @import("sdram_ospi_init.zig");
pub const power_modes = @import("power_modes.zig");
pub const dma_channels = @import("dma_channels.zig");
pub const bsp_bindings = @import("bsp_bindings.zig");
pub const board_selftest = @import("board_selftest.zig");
pub const bringup = @import("bringup.zig");
pub const board_init = @import("board_init.zig");
pub const deep_hardening = @import("deep_hardening.zig");

// Compile-time guarantee that every BSP table, IPC layout, partition contract,
// generated linker script, and DMA channel assignment is consistent on import.
comptime {
    @setEvalBranchQuota(250_000);
    validate.validateAll() catch |err| @compileError("ra8-ereader BSP invariant failed: " ++ @errorName(err));
    ipc_layout.validateAll() catch |err| @compileError("ra8-ereader IPC layout invariant failed: " ++ @errorName(err));
    linker_contract.validateAll() catch |err| @compileError("ra8-ereader linker contract invariant failed: " ++ @errorName(err));
    linker_scripts.validateAll() catch |err| @compileError("ra8-ereader linker script invariant failed: " ++ @errorName(err));
    dma_channels.validateAll() catch |err| @compileError("ra8-ereader DMA channel invariant failed: " ++ @errorName(err));
}

test {
    _ = mcu;
    _ = dedicated;
    _ = pinmux;
    _ = clocks;
    _ = memory_map;
    _ = i2c;
    _ = gpio;
    _ = power;
    _ = tbds;
    _ = validate;
    _ = ipc_layout;
    _ = ipc_transport;
    _ = linker_contract;
    _ = linker_scripts;
    _ = hal_mmio;
    _ = startup;
    _ = clock_tree_hw;
    _ = sdram_ospi_init;
    _ = power_modes;
    _ = dma_channels;
    _ = bsp_bindings;
    _ = board_selftest;
    _ = bringup;
    _ = board_init;
    _ = deep_hardening;
}
