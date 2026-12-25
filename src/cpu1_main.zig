// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M33 (cpu1) audiophile audio daemon entrypoint.

const std = @import("std");

pub const daemon_core = "cortex-m33";

pub fn main() void {}

test "cpu1 daemon metadata" {
    try std.testing.expectEqualStrings("cortex-m33", daemon_core);
}
