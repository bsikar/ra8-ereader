//! Root namespace for `bsikar/ra8-ereader/emu/`.
const std = @import("std");

pub const board = @import("board.zig");
pub const driver_parity = @import("driver_parity.zig");
pub const e2e_boot = @import("e2e_boot.zig");
pub const epd_panel = @import("epd_panel.zig");
pub const fault_soak = @import("fault_soak.zig");
pub const ics = @import("ics/root.zig");
pub const mcp_http_e2e = @import("mcp_http_e2e.zig");
pub const mcp_main = @import("mcp_main.zig");
pub const rewind_e2e = @import("rewind_e2e.zig");
pub const scenarios = @import("scenarios.zig");

test {
    std.testing.refAllDecls(@This());
}
