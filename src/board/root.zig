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

// Compile-time guarantee that every BSP table is consistent whenever imported.
comptime {
    @setEvalBranchQuota(100_000);
    validate.validateAll() catch |err| @compileError("ra8-ereader BSP invariant failed: " ++ @errorName(err));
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
}
