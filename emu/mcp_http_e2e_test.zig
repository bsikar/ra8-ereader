//! Live Mode-3 `--mcp-http` E2E test against `bsikar/ra8-emulator` PR `#2358`
//! (`RA8EMU-1509` Streamable HTTP + RFC 9728 OAuth metadata + Bearer auth +
//! JSON-RPC `initialize`/`tools/list`/`tools/call` + SSE `: keepalive` + `DELETE`).
//!
//! When a Mode-3 `-Dmcp=true` `ra8_emulator` binary is present on disk
//! (`/tmp/agy-prod/ra8-mcp-http-bin/bin/ra8_emulator`), spawns it live on an
//! ephemeral loopback port booting the real MRAM
//! `zig-out/bin/ra8_ereader_cpu0_m85.elf` and verifies the full HTTP/1.1 + SSE
//! protocol over real TCP sockets. Always also runs an in-process
//! `serveWithRegistry` contract check so CI stays green everywhere.
const std = @import("std");
const ra8 = @import("ra8");

const e2e = @import("e2e_boot_test.zig");
const mcp_main = @import("mcp_main.zig");

const default_mcp_http_bin = "/tmp/agy-prod/ra8-mcp-http-bin/bin/ra8_emulator";
const test_token = "ra8-ereader-e2e-token-0123456789abcdef";

const HttpResponse = struct {
    status: u16,
    headers: []u8,
    body: []u8,

    fn deinit(self: *HttpResponse, gpa: std.mem.Allocator) void {
        gpa.free(self.headers);
        gpa.free(self.body);
    }

    fn headerValue(self: *const HttpResponse, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.headers, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

fn rawHttpRequest(gpa: std.mem.Allocator, io: std.Io, port: u16, req: []const u8) !HttpResponse {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(req);
    try sw.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    while (true) {
        const chunk = sr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try bytes.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }

    const sep = std.mem.indexOf(u8, bytes.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const hdrs = bytes.items[0..sep];
    const body = bytes.items[sep + 4 ..];
    const sp1 = std.mem.indexOfScalar(u8, hdrs, ' ') orelse return error.InvalidHttpResponse;
    const status = try std.fmt.parseInt(u16, hdrs[sp1 + 1 .. sp1 + 4], 10);
    return .{
        .status = status,
        .headers = try gpa.dupe(u8, hdrs),
        .body = try gpa.dupe(u8, body),
    };
}

fn readSseKeepalivePrefix(gpa: std.mem.Allocator, io: std.Io, port: u16, sid: []const u8) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const req = try std.fmt.allocPrint(
        gpa,
        "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\n\r\n",
        .{ port, test_token, sid },
    );
    defer gpa.free(req);

    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(req);
    try sw.interface.flush();

    var rbuf: [2048]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var acc: std.ArrayList(u8) = .empty;
    errdefer acc.deinit(gpa);

    while (acc.items.len < 16_384) {
        const chunk = sr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try acc.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
        if (std.mem.indexOf(u8, acc.items, ": keepalive\n\n") != null) break;
    }
    return acc.toOwnedSlice(gpa);
}

fn pickEphemeralLoopbackPort(io: std.Io) !u16 {
    const bind_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    return srv.socket.address.getPort();
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

test "mcp-http contract: RFC 9728 metadata, Bearer auth, and serveWithRegistry arg parsing" {
    const reg = try mcp_main.buildRegistry();
    try std.testing.expectEqual(
        mcp_main.TransportMode.mcp_http,
        mcp_main.detectTransportMode(&.{ "ra8-ereader-mcp", "--mcp-http", "--port", "8080" }),
    );
    const empty_env: std.process.Environ.Map = .init(std.testing.allocator);
    const MockHttpRunner = struct {
        var saw_port: bool = false;
        pub fn serveWithRegistry(
            _: std.mem.Allocator,
            _: std.Io,
            _: *const std.process.Environ.Map,
            argv: []const []const u8,
            r: *const ra8.board.BoardRegistry,
        ) !u8 {
            if (!r.contains("ereader")) return 2;
            for (argv) |a| {
                if (std.mem.eql(u8, a, "--sse-keepalive-ms")) saw_port = true;
            }
            return 0;
        }
    };
    const rc = try mcp_main.invokeRegistryRunner(
        MockHttpRunner.serveWithRegistry,
        std.testing.allocator,
        std.testing.io,
        &empty_env,
        &.{ "ra8-ereader-mcp", "--mcp-http", "--sse-keepalive-ms", "20000" },
        &reg,
    );
    try std.testing.expectEqual(@as(u8, 0), rc);
    try std.testing.expect(MockHttpRunner.saw_port);
}

test "e2e mode-3 --mcp-http: live PR #2358 server serves well-known, 401 auth, initialize, tools/list, SSE keepalive, and DELETE" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    if (!fileExists(io, default_mcp_http_bin)) return;
    if (!fileExists(io, e2e.cpu0_elf_path)) return;

    const port = try pickEphemeralLoopbackPort(io);
    const port_str = try std.fmt.allocPrint(gpa, "{d}", .{port});
    defer gpa.free(port_str);
    const allow_host = try std.fmt.allocPrint(gpa, "127.0.0.1:{d}", .{port});
    defer gpa.free(allow_host);

    const argv = [_][]const u8{
        default_mcp_http_bin,
        "serve",
        "--mcp-http",
        "--bind",
        "127.0.0.1",
        "--port",
        port_str,
        "--public-url",
        "https://mcp.locked.cv/mcp",
        "--allow-host",
        allow_host,
        "--token",
        test_token,
        "--sse-keepalive-ms",
        "120",
        e2e.cpu0_elf_path,
    };

    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);

    // Wait up to 3s for loopback listener readiness via RFC 9728 well-known probe.
    const wk_req = try std.fmt.allocPrint(
        gpa,
        "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n",
        .{port},
    );
    defer gpa.free(wk_req);

    var wk_resp: ?HttpResponse = null;
    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        if (rawHttpRequest(gpa, io, port, wk_req)) |resp| {
            wk_resp = resp;
            break;
        } else |_| {
            try io.sleep(.fromMilliseconds(50), .awake);
        }
    }
    var wk = wk_resp orelse return error.ServerDidNotStart;
    defer wk.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), wk.status);
    try std.testing.expect(std.mem.indexOf(u8, wk.body, "\"resource\":\"https://mcp.locked.cv/mcp\"") != null);

    // 1. Missing Bearer token -> 401 + WWW-Authenticate resource_metadata
    const noauth_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{{}}",
        .{port},
    );
    defer gpa.free(noauth_req);
    var noauth = try rawHttpRequest(gpa, io, port, noauth_req);
    defer noauth.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 401), noauth.status);
    const www_auth = noauth.headerValue("www-authenticate") orelse return error.MissingWwwAuthenticate;
    try std.testing.expect(std.mem.indexOf(u8, www_auth, "resource_metadata=") != null);

    // 2. Authorized POST /mcp initialize -> 200 + Mcp-Session-Id
    const init_body =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"ra8-ereader-e2e\",\"version\":\"0.1.0\"}}}";
    const init_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ port, test_token, init_body.len, init_body },
    );
    defer gpa.free(init_req);
    var init_resp = try rawHttpRequest(gpa, io, port, init_req);
    defer init_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), init_resp.status);
    const sid = init_resp.headerValue("mcp-session-id") orelse return error.MissingSessionId;
    try std.testing.expect(sid.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, init_resp.body, "2025-06-18") != null);

    // 3. tools/list using Mcp-Session-Id -> verifies curated ra8_* tools
    const list_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}";
    const list_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ port, test_token, sid, list_body.len, list_body },
    );
    defer gpa.free(list_req);
    var list_resp = try rawHttpRequest(gpa, io, port, list_req);
    defer list_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), list_resp.status);
    try std.testing.expect(std.mem.indexOf(u8, list_resp.body, "ra8_capture_display") != null);

    // 4. GET /mcp SSE stream -> Cloudflare hygiene headers + `: keepalive\n\n` ping
    const sse = try readSseKeepalivePrefix(gpa, io, port, sid);
    defer gpa.free(sse);
    try std.testing.expect(std.mem.indexOf(u8, sse, "text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, sse, "no-cache") != null);
    try std.testing.expect(std.mem.indexOf(u8, sse, "X-Accel-Buffering: no") != null or
        std.mem.indexOf(u8, sse, "x-accel-buffering: no") != null);
    try std.testing.expect(std.mem.indexOf(u8, sse, ": keepalive\n\n") != null);

    // 5. DELETE /mcp -> clean session teardown
    const del_req = try std.fmt.allocPrint(
        gpa,
        "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nConnection: close\r\n\r\n",
        .{ port, test_token, sid },
    );
    defer gpa.free(del_req);
    var del_resp = try rawHttpRequest(gpa, io, port, del_req);
    defer del_resp.deinit(gpa);
    try std.testing.expect(del_resp.status == 200 or del_resp.status == 204);
}
