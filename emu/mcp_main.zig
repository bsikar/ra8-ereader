// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Custom ereader virtual board MCP entrypoint (plugs into ra8-emulator BoardRegistry).

const std = @import("std");

pub const board_part_name = "ereader";

pub fn main() void {}

test "custom board part name" {
    try std.testing.expectEqualStrings("ereader", board_part_name);
}
