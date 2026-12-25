// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const cpu0_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const cpu1_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const emu_mod = b.createModule(.{
        .root_source_file = b.path("emu/mcp_main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run host unit tests for ra8-ereader");
    for ([_]*std.Build.Module{ cpu0_mod, cpu1_mod, emu_mod }) |mod| {
        const t = b.addTest(.{ .root_module = mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    const fmt_check = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("src"),
            b.path("emu"),
        },
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "Check Zig formatting");
    fmt_step.dependOn(&fmt_check.step);
}
