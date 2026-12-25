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

fn flagTakesValue(arg: []const u8) bool {
    const value_flags = [_][]const u8{
        "--bind",
        "--port",
        "--public-url",
        "--allow-host",
        "--token",
        "--sse-keepalive-ms",
        "--elf",
        "--board",
        "--part",
        "--config",
        "--log-level",
        "--origin",
    };
    for (value_flags) |flag| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

pub fn detectTransportMode(argv: []const []const u8) TransportMode {
    if (argv.len <= 1) return .stdio;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (flagTakesValue(arg)) {
            i += 1;
            continue;
        }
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

pub fn formatProbeJson(
    allocator: std.mem.Allocator,
    registry: *const ra8.board.BoardRegistry,
    mode_label: []const u8,
) ![]u8 {
    const part = registry.find(board_part_name) orelse return error.UnknownPart;
    const ProbePanel = struct {
        width: u32,
        height: u32,
        gray_levels: u32,
    };
    const ProbePayload = struct {
        mode: []const u8,
        registered: usize,
        part: []const u8,
        base_mcu: []const u8,
        panel: ?ProbePanel,
    };
    const payload: ProbePayload = .{
        .mode = mode_label,
        .registered = registry.count(),
        .part = part.name,
        .base_mcu = part.base_mcu,
        .panel = if (part.panel_dims) |pd| .{
            .width = pd.width,
            .height = pd.height,
            .gray_levels = pd.gray_levels,
        } else null,
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(payload, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn runRegistryProbe(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *const ra8.board.BoardRegistry,
    mode_label: []const u8,
) !void {
    const line = try formatProbeJson(allocator, registry, mode_label);
    defer allocator.free(line);
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout_writer.interface.writeAll(line);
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
    const part = reg.find("ereader") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ra8p1", part.base_mcu);

    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{"ra8-ereader-mcp"}));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-ereader-mcp", "--mcp-http" }));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-ereader-mcp", "serve" }));
    try std.testing.expectEqual(TransportMode.probe, detectTransportMode(&.{ "ra8-ereader-mcp", "--probe" }));
}

test {
    std.testing.refAllDecls(@This());
}

test "detectTransportMode handles empty argv, value-taking flags, and -- separator safely" {
    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{}));
    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{"ra8-ereader-mcp"}));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-ereader-mcp", "--http" }));
    try std.testing.expectEqual(TransportMode.probe, detectTransportMode(&.{ "ra8-ereader-mcp", "--info" }));

    // Values passed to value-taking flags must not hijack transport mode detection.
    try std.testing.expectEqual(
        TransportMode.stdio,
        detectTransportMode(&.{ "ra8-ereader-mcp", "--token", "serve", "--elf", "--probe" }),
    );
    try std.testing.expectEqual(
        TransportMode.mcp_http,
        detectTransportMode(&.{ "ra8-ereader-mcp", "--token", "--probe", "--mcp-http" }),
    );
    // Arguments after POSIX `--` end-of-options separator are positional, not mode flags.
    try std.testing.expectEqual(
        TransportMode.stdio,
        detectTransportMode(&.{ "ra8-ereader-mcp", "--", "--mcp-http", "--probe" }),
    );
    // Trailing value flag with missing argument does not overrun argv.
    try std.testing.expectEqual(
        TransportMode.stdio,
        detectTransportMode(&.{ "ra8-ereader-mcp", "--token" }),
    );
}

test "formatProbeJson emits valid escaped RFC 8259 JSON and handles empty registry or null panel" {
    const gpa = std.testing.allocator;

    // Missing ereader registration fails closed with error.UnknownPart.
    const empty_reg = ra8.board.BoardRegistry.init();
    try std.testing.expectError(error.UnknownPart, formatProbeJson(gpa, &empty_reg, "probe"));

    // Valid ereader registration serializes and round-trips cleanly via std.json.
    const reg = try buildRegistry();
    const json_line = try formatProbeJson(gpa, &reg, "probe\"quoted\\");
    defer gpa.free(json_line);
    try std.testing.expect(json_line.len > 0 and json_line[json_line.len - 1] == '\n');

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_line, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("probe\"quoted\\", (root.get("mode") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqual(@as(i64, 1), (root.get("registered") orelse return error.TestUnexpectedResult).integer);
    try std.testing.expectEqualStrings("ereader", (root.get("part") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("ra8p1", (root.get("base_mcu") orelse return error.TestUnexpectedResult).string);
    const panel = (root.get("panel") orelse return error.TestUnexpectedResult).object;
    try std.testing.expectEqual(@as(i64, 1072), (panel.get("width") orelse return error.TestUnexpectedResult).integer);
    try std.testing.expectEqual(@as(i64, 1448), (panel.get("height") orelse return error.TestUnexpectedResult).integer);
    try std.testing.expectEqual(@as(i64, 16), (panel.get("gray_levels") orelse return error.TestUnexpectedResult).integer);

    // Null panel_dims emits `"panel":null` cleanly without panicking.
    var headless_reg = ra8.board.BoardRegistry.init();
    var headless_part = (reg.find(board_part_name) orelse return error.TestUnexpectedResult).*;
    headless_part.panel_dims = null;
    try headless_reg.register(&headless_part);
    const headless_json = try formatProbeJson(gpa, &headless_reg, "probe");
    defer gpa.free(headless_json);
    var parsed_headless = try std.json.parseFromSlice(std.json.Value, gpa, headless_json, .{});
    defer parsed_headless.deinit();
    try std.testing.expect((parsed_headless.value.object.get("panel") orelse return error.TestUnexpectedResult) == .null);
}

test "invokeRegistryRunner bridges both 4-arg void and 5-arg u8 runners and propagates errors" {
    const reg = try buildRegistry();
    const empty_env: std.process.Environ.Map = .init(std.testing.allocator);

    const Runners = struct {
        fn run4(_: std.mem.Allocator, _: std.Io, _: []const []const u8, r: *const ra8.board.BoardRegistry) !void {
            if (!r.contains("ereader")) return error.UnexpectedMissing;
        }
        fn run5Code(
            _: std.mem.Allocator,
            _: std.Io,
            _: *const std.process.Environ.Map,
            _: []const []const u8,
            _: *const ra8.board.BoardRegistry,
        ) !u8 {
            return 42;
        }
        fn run4Fail(_: std.mem.Allocator, _: std.Io, _: []const []const u8, _: *const ra8.board.BoardRegistry) !void {
            return error.RunnerBoom;
        }
    };

    try std.testing.expectEqual(
        @as(u8, 0),
        try invokeRegistryRunner(Runners.run4, std.testing.allocator, std.testing.io, &empty_env, &.{"bin"}, &reg),
    );
    try std.testing.expectEqual(
        @as(u8, 42),
        try invokeRegistryRunner(Runners.run5Code, std.testing.allocator, std.testing.io, &empty_env, &.{"bin"}, &reg),
    );
    try std.testing.expectError(
        error.RunnerBoom,
        invokeRegistryRunner(Runners.run4Fail, std.testing.allocator, std.testing.io, &empty_env, &.{"bin"}, &reg),
    );
}
