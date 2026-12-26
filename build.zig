// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

const std = @import("std");
const linker_scripts = @import("src/board/linker_scripts.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Optional local checkout roots for multi-repo development (before upstream
    // PRs merge onto ra8-firmware / ra8-emulator dev branches).
    const fw_root = b.option([]const u8, "fw-root", "Path to local bsikar/ra8-firmware checkout with libs/{core,os,drivers,boards,hal,codecs,net,security}/");
    const with_emu = b.option(bool, "with-emu", "Enable ra8-emulator CustomPart/BoardRegistry integration & MCP targets") orelse false;

    // Resolve reusable ra8-firmware libs from -Dfw-root when provided, or fall
    // back to the pinned .ra8_firmware dependency in build.zig.zon so standalone
    // `zig build freestanding` and `zig build test` always build the full stack.
    const fw_dep = if (fw_root == null)
        b.lazyDependency("ra8_firmware", .{}) orelse return
    else
        null;
    const fw_rpc_dep = b.lazyDependency("fw_rpc", .{}) orelse return;
    const fw_rpc_mod = fw_rpc_dep.module("fw_rpc");

    const build_options = b.addOptions();
    build_options.addOption(bool, "has_fw_libs", true);
    const opts_mod = build_options.createModule();

    const test_step = b.step("test", "Run host unit and integration tests for ra8-ereader");

    // Standalone tests (always available without external checkouts).
    const standalone_roots = [_][]const u8{
        "src/board/root.zig",
        "src/apps/dap/root.zig",
        "src/apps/camera/root.zig",
        "src/apps/settings/root.zig",
        "src/apps/launcher/root.zig",
        "emu/ics/root.zig",
        "emu/epd_panel.zig",
    };
    for (standalone_roots) |root_path| {
        const mod = b.createModule(.{
            .root_source_file = b.path(root_path),
            .target = target,
            .optimize = optimize,
        });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    }

    // Imported standalone zero-dep book packages (fw_library, fw_reader).
    const fw_library_mod = b.createModule(.{
        .root_source_file = b.path("packages/fw_library/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const fw_reader_mod = b.createModule(.{
        .root_source_file = b.path("packages/fw_reader/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fw_library_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fw_reader_mod })).step);
    const fw_library_suite_mod = b.createModule(.{
        .root_source_file = b.path("packages/fw_library/tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fw_library", .module = fw_library_mod }},
    });
    const fw_reader_suite_mod = b.createModule(.{
        .root_source_file = b.path("packages/fw_reader/tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fw_reader", .module = fw_reader_mod }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fw_library_suite_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fw_reader_suite_mod })).step);

    const fw_library_fs_mod = b.createModule(.{
        .root_source_file = b.path("packages/fw_library/src/root.zig"),
    });
    const fw_reader_fs_mod = b.createModule(.{
        .root_source_file = b.path("packages/fw_reader/src/root.zig"),
    });

    // Wire all 12 reusable firmware libraries from -Dfw-root or pinned .ra8_firmware.
    const FwPathHelper = struct {
        fn resolve(builder: *std.Build, local_root: ?[]const u8, dep: ?*std.Build.Dependency, rel: []const u8) std.Build.LazyPath {
            if (local_root) |fw| {
                return .{ .cwd_relative = builder.pathJoin(&.{ fw, rel }) };
            }
            return dep.?.path(rel);
        }
    };
    const fw_audio_dsp_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_audio/src/dsp/root.zig"),
    });
    const fw_audio_lossless_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_audio/src/lossless/root.zig"),
    });
    const fw_audio_lossy_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_audio/src/lossy/root.zig"),
    });
    const fw_os_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os/src/fw_os.zig"),
    });
    const fw_os_audio_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_audio/src/root.zig"),
        .imports = &.{
            .{ .name = "fw_rpc", .module = fw_rpc_mod },
            .{ .name = "fw_audio_dsp", .module = fw_audio_dsp_mod },
            .{ .name = "fw_audio_lossless", .module = fw_audio_lossless_mod },
            .{ .name = "fw_audio_lossy", .module = fw_audio_lossy_mod },
        },
    });
    const fw_os_security_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_security/src/root.zig"),
    });
    const fw_os_sync_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_sync/src/root.zig"),
    });
    const fw_os_diagnostics_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_diagnostics/src/root.zig"),
    });
    const fw_drv_audio_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_audio/src/root.zig"),
    });
    const fw_drv_display_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_display/src/root.zig"),
    });
    const fw_drv_power_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_power/src/root.zig"),
    });
    const fw_drv_camera_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_camera/src/root.zig"),
    });
    const fw_drv_sensors_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_sensors/src/root.zig"),
    });
    const fw_drv_comms_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_comms/src/root.zig"),
    });
    const fw_drv_rtc_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_rtc/src/root.zig"),
    });

    {

        // Reader app unit tests (depends on fw_os + imported fw_library & fw_reader).
        const reader_mod = b.createModule(.{
            .root_source_file = b.path("src/apps/reader/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fw_os", .module = fw_os_mod.? },
                .{ .name = "fw_library", .module = fw_library_mod },
                .{ .name = "fw_reader", .module = fw_reader_mod },
            },
        });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = reader_mod })).step);

        // Cross-subsystem E2E suites covering all 12 reusable libs, BSP, and apps.
        const board_e2e_mod = b.createModule(.{
            .root_source_file = b.path("src/board/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        const launcher_e2e_mod = b.createModule(.{
            .root_source_file = b.path("src/apps/launcher/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        const e2e_specs = [_]struct { path: []const u8, imports: []const std.Build.Module.Import }{
            .{
                .path = "tests/security_ota_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_os_security", .module = fw_os_security_mod.? },
                    .{ .name = "fw_os_sync", .module = fw_os_sync_mod.? },
                    .{ .name = "fw_os_diagnostics", .module = fw_os_diagnostics_mod.? },
                },
            },
            .{
                .path = "tests/library_stress.zig",
                .imports = &.{
                    .{ .name = "reader", .module = reader_mod },
                    .{ .name = "fw_drv_display", .module = fw_drv_display_mod.? },
                    .{ .name = "fw_os_sync", .module = fw_os_sync_mod.? },
                    .{ .name = "fw_os_security", .module = fw_os_security_mod.? },
                },
            },
            .{
                .path = "tests/ui_shell_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_os", .module = fw_os_mod.? },
                    .{ .name = "fw_drv_display", .module = fw_drv_display_mod.? },
                    .{ .name = "launcher", .module = launcher_e2e_mod },
                },
            },
            .{
                .path = "tests/media_dsp_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_drv_audio", .module = fw_drv_audio_mod.? },
                    .{ .name = "fw_drv_camera", .module = fw_drv_camera_mod.? },
                    .{ .name = "fw_drv_display", .module = fw_drv_display_mod.? },
                },
            },
            .{
                .path = "tests/comms_opds_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_drv_comms", .module = fw_drv_comms_mod.? },
                    .{ .name = "fw_os_sync", .module = fw_os_sync_mod.? },
                    .{ .name = "fw_os_security", .module = fw_os_security_mod.? },
                },
            },
            .{
                .path = "tests/dual_core_ipc_e2e.zig",
                .imports = &.{
                    .{ .name = "board", .module = board_e2e_mod },
                    .{ .name = "fw_drv_power", .module = fw_drv_power_mod.? },
                    .{ .name = "fw_drv_audio", .module = fw_drv_audio_mod.? },
                    .{ .name = "fw_drv_rtc", .module = fw_drv_rtc_mod.? },
                    .{ .name = "fw_drv_comms", .module = fw_drv_comms_mod.? },
                },
            },
            .{
                .path = "tests/power_thermal_e2e.zig",
                .imports = &.{
                    .{ .name = "board", .module = board_e2e_mod },
                    .{ .name = "fw_drv_power", .module = fw_drv_power_mod.? },
                    .{ .name = "fw_os_diagnostics", .module = fw_os_diagnostics_mod.? },
                    .{ .name = "fw_drv_rtc", .module = fw_drv_rtc_mod.? },
                },
            },
        };
        for (e2e_specs) |spec| {
            const e2e_mod = b.createModule(.{
                .root_source_file = b.path(spec.path),
                .target = target,
                .optimize = optimize,
                .imports = spec.imports,
            });
            test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = e2e_mod })).step);
        }
    }

    const cpu0_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });
    const cpu1_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });

    if (fw_os_mod) |os_m| {
        cpu0_mod.addImport("fw_os", os_m);
        cpu0_mod.addImport("fw_library", fw_library_mod);
        cpu0_mod.addImport("fw_reader", fw_reader_mod);
        cpu0_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu0_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu0_mod.addImport("fw_os_security", fw_os_security_mod.?);
        cpu0_mod.addImport("fw_os_sync", fw_os_sync_mod.?);
        cpu0_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
        cpu0_mod.addImport("fw_drv_audio", fw_drv_audio_mod.?);
        cpu0_mod.addImport("fw_drv_display", fw_drv_display_mod.?);
        cpu0_mod.addImport("fw_drv_power", fw_drv_power_mod.?);
        cpu0_mod.addImport("fw_drv_camera", fw_drv_camera_mod.?);
        cpu0_mod.addImport("fw_drv_sensors", fw_drv_sensors_mod.?);
        cpu0_mod.addImport("fw_drv_comms", fw_drv_comms_mod.?);
        cpu0_mod.addImport("fw_drv_rtc", fw_drv_rtc_mod.?);

        cpu1_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu1_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu1_mod.addImport("fw_drv_audio", fw_drv_audio_mod.?);
        cpu1_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
    }

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cpu0_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cpu1_mod })).step);

    // Freestanding Cortex-M85 (cpu0) & Cortex-M33 (cpu1) compile verification.
    const m85_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },
        .cpu_features_sub = std.Target.arm.featureSet(&.{ .mve, .mve_fp }),
    });
    const m33_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
    });
    const cpu0_m85_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = m85_target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });
    const cpu1_m33_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = m33_target,
        .optimize = .ReleaseSmall,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });
    if (fw_os_mod) |os_m| {
        cpu0_m85_mod.addImport("fw_os", os_m);
        cpu0_m85_mod.addImport("fw_library", fw_library_fs_mod);
        cpu0_m85_mod.addImport("fw_reader", fw_reader_fs_mod);
        cpu0_m85_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu0_m85_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu0_m85_mod.addImport("fw_os_security", fw_os_security_mod.?);
        cpu0_m85_mod.addImport("fw_os_sync", fw_os_sync_mod.?);
        cpu0_m85_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
        cpu0_m85_mod.addImport("fw_drv_audio", fw_drv_audio_mod.?);
        cpu0_m85_mod.addImport("fw_drv_display", fw_drv_display_mod.?);
        cpu0_m85_mod.addImport("fw_drv_power", fw_drv_power_mod.?);
        cpu0_m85_mod.addImport("fw_drv_camera", fw_drv_camera_mod.?);
        cpu0_m85_mod.addImport("fw_drv_sensors", fw_drv_sensors_mod.?);
        cpu0_m85_mod.addImport("fw_drv_comms", fw_drv_comms_mod.?);
        cpu0_m85_mod.addImport("fw_drv_rtc", fw_drv_rtc_mod.?);

        cpu1_m33_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu1_m33_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu1_m33_mod.addImport("fw_drv_audio", fw_drv_audio_mod.?);
        cpu1_m33_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
    }
    const ld_files = b.addWriteFiles();
    const cpu0_ld = ld_files.add("ra8p1_cpu0_m85.ld", linker_scripts.ra8p1_cpu0_m85_ld);
    const cpu1_ld = ld_files.add("ra8p1_cpu1_m33.ld", linker_scripts.ra8p1_cpu1_m33_ld);

    const cpu0_elf = b.addExecutable(.{
        .name = "ra8_ereader_cpu0_m85.elf",
        .root_module = cpu0_m85_mod,
    });
    cpu0_elf.entry = .{ .symbol_name = "_start" };
    cpu0_elf.setLinkerScript(cpu0_ld);
    cpu0_elf.link_gc_sections = true;
    cpu0_elf.link_function_sections = true;
    cpu0_elf.link_data_sections = true;
    const cpu1_elf = b.addExecutable(.{
        .name = "ra8_ereader_cpu1_m33.elf",
        .root_module = cpu1_m33_mod,
    });
    cpu1_elf.entry = .{ .symbol_name = "_start" };
    cpu1_elf.setLinkerScript(cpu1_ld);
    cpu1_elf.link_gc_sections = true;
    cpu1_elf.link_function_sections = true;
    cpu1_elf.link_data_sections = true;
    const fs_step = b.step("freestanding", "Build freestanding Cortex-M85 (cpu0) and Cortex-M33 (cpu1) ELFs");
    fs_step.dependOn(&b.addInstallArtifact(cpu0_elf, .{}).step);
    fs_step.dependOn(&b.addInstallArtifact(cpu1_elf, .{}).step);

    // Optional custom ra8-emulator BoardRegistry / MCP wiring (use with Zig 0.17.0 --fork).
    if (with_emu) {
        const emu_optimize = if (optimize == .debug) .fast else optimize;
        const ra8_dep = b.lazyDependency("ra8_emulator", .{
            .target = target,
            .optimize = emu_optimize,
        });
        if (ra8_dep) |dep| {
            const ra8_mod = dep.module("ra8");
            const emu_root_mod = b.createModule(.{
                .root_source_file = b.path("emu/root.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "ra8", .module = ra8_mod }},
            });
            const mcp_mod = b.createModule(.{
                .root_source_file = b.path("emu/mcp_main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "ra8", .module = ra8_mod }},
            });

            const test_emu = b.step("test-emu", "Run custom ereader emulator board integration tests");
            test_emu.dependOn(fs_step);
            test_emu.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = emu_root_mod })).step);
            test_emu.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mcp_mod })).step);

            const mcp_exe = b.addExecutable(.{
                .name = "ra8-ereader-mcp",
                .root_module = mcp_mod,
            });
            b.installArtifact(mcp_exe);

            const mcp_step = b.step("mcp", "Run ra8-ereader MCP server (stdio)");
            mcp_step.dependOn(&b.addRunArtifact(mcp_exe).step);

            const mcp_http_step = b.step("mcp-http", "Run ra8-ereader MCP server (--mcp-http)");
            const run_mcp_http = b.addRunArtifact(mcp_exe);
            run_mcp_http.addArg("--mcp-http");
            mcp_http_step.dependOn(&run_mcp_http.step);
        }
    }

    const fmt_check = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("src"),
            b.path("emu"),
            b.path("tests"),
            b.path("packages"),
            b.path("tools"),
        },
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "Check Zig formatting");
    fmt_step.dependOn(&fmt_check.step);
}
