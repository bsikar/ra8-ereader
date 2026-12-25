// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) firmware entrypoint for the RA8P1 E-Reader and DAP.

const std = @import("std");

pub const firmware_name = "ra8-ereader";
pub const firmware_version = "0.1.0";

pub fn main() void {}

test "firmware identity metadata" {
    try std.testing.expectEqualStrings("ra8-ereader", firmware_name);
    try std.testing.expectEqualStrings("0.1.0", firmware_version);
}
