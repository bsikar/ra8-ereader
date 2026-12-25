//! Ergonomic MCP server entrypoint (`zig build mcp` / `zig build mcp-http`)
//! for `bsikar/ra8-ereader`.
//!
//! Registers the custom `ereader` board part in `ra8.board.BoardRegistry` and
//! forwards straight to `RA8EMU-1508` (`runWithRegistry`) for stdio or
//! `RA8EMU-1509` (`serveWithRegistry`) for `--mcp-http` (supporting both the
//! 4-arg `ra8.session.custom_part.RunnerFn` signature and the 5-arg
//! `RA8EMU-1509` `(gpa, io, env, argv, registry) !u8` signature), with a
//! built-in diagnostic `--probe` JSON fallback for pre-MCP emulator builds.
const std = @import("std");
const ra8 = @import("ra8");

pub const board = @import("board.zig");
pub const epd_panel = board.epd_panel;
pub const ics = board.ics;
pub const scenarios = @import("scenarios.zig");
pub const driver_parity_test = @import("driver_parity_test.zig");
pub const e2e_boot_test = @import("e2e_boot_test.zig");
pub const rewind_e2e_test = @import("rewind_e2e_test.zig");
pub const mcp_http_e2e_test = @import("mcp_http_e2e_test.zig");
pub const fault_soak_test = @import("fault_soak_test.zig");

pub const board_part_name = board.part_name;

pub const TransportMode = enum {
    stdio,
    mcp_http,
    probe,
};

pub fn buildRegistry() !ra8.board.BoardRegistry {
    var registry = ra8.board.BoardRegistry.init();
    try board.register(&registry);
    return registry;
}

pub fn detectTransportMode(argv: []const []const u8) TransportMode {
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--mcp-http") or
            std.mem.eql(u8, arg, "--http") or
            std.mem.eql(u8, arg, "serve"))
        {
            return .mcp_http;
        }
        if (std.mem.eql(u8, arg, "--probe") or std.mem.eql(u8, arg, "--info")) {
            return .probe;
        }
    }
    return .stdio;
}

/// Comptime-polymorphic bridge supporting both:
/// - 4-arg `RunnerFn` / `RA8EMU-1508` `runWithRegistry(gpa, io, argv, registry) !void`
/// - 5-arg `RA8EMU-1509` `serveWithRegistry(gpa, io, env, argv, registry) !u8`
pub fn invokeRegistryRunner(
    comptime runner_fn: anytype,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    registry: *const ra8.board.BoardRegistry,
) !u8 {
    const fn_info = @typeInfo(@TypeOf(runner_fn)).@"fn";
    const result = switch (fn_info.param_types.len) {
        4 => try runner_fn(allocator, io, argv, registry),
        5 => try runner_fn(allocator, io, env, argv, registry),
        else => @compileError("unsupported registry runner signature"),
    };
    return switch (@TypeOf(result)) {
        void => 0,
        u8 => result,
        else => @compileError("unsupported registry runner return type"),
    };
}

pub fn dispatchWithRegistry(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    registry: *const ra8.board.BoardRegistry,
) !u8 {
    const mode = detectTransportMode(argv);
    switch (mode) {
        .mcp_http => {
            if (@hasDecl(ra8, "serve") and @hasDecl(ra8.serve, "serveWithRegistry")) {
                return invokeRegistryRunner(ra8.serve.serveWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "serveWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.serveWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "http_cli") and @hasDecl(ra8.mcp.http_cli, "serveWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.http_cli.serveWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "runWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.runWithRegistry, allocator, io, env, argv, registry);
            }
            try runRegistryProbe(allocator, io, registry, "mcp-http");
            return 0;
        },
        .stdio => {
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "runWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.runWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "cli") and @hasDecl(ra8.mcp.cli, "runWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.cli.runWithRegistry, allocator, io, env, argv, registry);
            }
            try runRegistryProbe(allocator, io, registry, "stdio");
            return 0;
        },
        .probe => {
            try runRegistryProbe(allocator, io, registry, "probe");
            return 0;
        },
    }
}

fn runRegistryProbe(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *const ra8.board.BoardRegistry,
    mode_label: []const u8,
) !void {
    const part = registry.find(board_part_name) orelse return error.UnknownPart;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.print(
        "{{\"mode\":\"{s}\",\"registered\":{d},\"part\":\"{s}\",\"base_mcu\":\"{s}\",\"panel\":{{\"width\":{d},\"height\":{d},\"gray_levels\":{d}}}}}\n",
        .{
            mode_label,
            registry.count(),
            part.name,
            part.base_mcu,
            part.panel_dims.?.width,
            part.panel_dims.?.height,
            part.panel_dims.?.gray_levels,
        },
    );
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout_writer.interface.writeAll(out.written());
    try stdout_writer.interface.flush();
}

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const registry = try buildRegistry();
    return dispatchWithRegistry(allocator, io, init.environ_map, argv, &registry);
}

test "mcp_main builds BoardRegistry with ereader and detects stdio vs mcp-http modes" {
    const reg = try buildRegistry();
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.contains("ereader"));
    try std.testing.expectEqualStrings("ra8p1", reg.find("ereader").?.base_mcu);

    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{"ra8-ereader-mcp"}));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-ereader-mcp", "--mcp-http" }));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-ereader-mcp", "serve" }));
    try std.testing.expectEqual(TransportMode.probe, detectTransportMode(&.{ "ra8-ereader-mcp", "--probe" }));
}

test {
    std.testing.refAllDecls(@This());
}
