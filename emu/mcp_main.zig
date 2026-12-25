//! Ergonomic MCP server entrypoint (`zig build mcp` / `zig build mcp-http`)
//! for `bsikar/ra8-ereader`.
//!
//! Registers the custom `ereader` board part in `ra8.board.BoardRegistry` and
//! forwards straight to `ra8.mcp.runWithRegistry` (stdio) or
//! `ra8.serve.serveWithRegistry` (`--mcp-http`), with a built-in diagnostic
//! probe/JSON serializer fallback when running against an `ra8-emulator` build
//! prior to the MCP runner merge.
const std = @import("std");
const ra8 = @import("ra8");

pub const board = @import("board.zig");
pub const epd_panel = board.epd_panel;
pub const ics = board.ics;
pub const scenarios = @import("scenarios.zig");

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

pub fn dispatchWithRegistry(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    registry: *const ra8.board.BoardRegistry,
) !void {
    const mode = detectTransportMode(argv);
    switch (mode) {
        .mcp_http => {
            if (@hasDecl(ra8, "serve") and @hasDecl(ra8.serve, "serveWithRegistry")) {
                return ra8.serve.serveWithRegistry(allocator, io, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "runWithRegistry")) {
                return ra8.mcp.runWithRegistry(allocator, io, argv, registry);
            }
            return runRegistryProbe(allocator, io, registry, "mcp-http");
        },
        .stdio => {
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "runWithRegistry")) {
                return ra8.mcp.runWithRegistry(allocator, io, argv, registry);
            }
            return runRegistryProbe(allocator, io, registry, "stdio");
        },
        .probe => return runRegistryProbe(allocator, io, registry, "probe"),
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

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const registry = try buildRegistry();
    try dispatchWithRegistry(allocator, io, argv, &registry);
}

test "mcp_main builds BoardRegistry with ereader and detects stdio vs mcp-http modes" {
    const reg = try buildRegistry();
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.contains("ereader"));
    try std.testing.expectEqualStrings("ra8p1", reg.find("ereader").?.base_mcu);

    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{"ra8-ereader-mcp"}));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-ereader-mcp", "--mcp-http" }));
    try std.testing.expectEqual(TransportMode.probe, detectTransportMode(&.{ "ra8-ereader-mcp", "--probe" }));
}

test {
    std.testing.refAllDecls(@This());
}
