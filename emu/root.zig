//! Root namespace for `bsikar/ra8-ereader/emu/`.
const std = @import("std");

pub const board = @import("board.zig");
pub const e2e_boot_test = @import("e2e_boot_test.zig");
pub const epd_panel = @import("epd_panel.zig");
pub const ics = @import("ics/root.zig");
pub const mcp_main = @import("mcp_main.zig");
pub const scenarios = @import("scenarios.zig");

test {
    std.testing.refAllDecls(@This());
}
