// DBG-INIT-EXEMPT: no zwasm import — the engine runs in the spawned CLI, which reads ZWASM_DEBUG itself (cli/main.zig); std.process.run with no environ_map hands the child this process's environment, so a channel set on this lane reaches it.
//! The CLI's outgoing `wasi:http` client, run as the shipped binary. The CLI
//! sets `std.Options.http_disable_tls`, and unit-test binaries take their
//! `std_options` from the test runner, so only a spawned CLI runs the client
//! as built with it: there std reaches `unreachable` if asked for a TLS
//! connection. A `GET` completes; a `3xx` to an `https` location reaches the
//! guest as the response with no second connection; an `https` request is
//! refused at `handle` with no connection.
//!
//! Usage: `zig build test-cli-http-client` /
//!        `zwasm-cli-http-client <zwasm-cli> <http-get.wasm>`

const std = @import("std");
const net = std.Io.net;
const spawned_cli = @import("spawned_cli");

/// Answers every connection with `response` once the request head is in, and
/// counts the connections.
const Endpoint = struct {
    io: std.Io,
    server: net.Server,
    port: u16,
    response: []const u8,
    connections: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(self: *Endpoint, io: std.Io, response: []const u8) !void {
        const addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
        self.* = .{ .io = io, .server = try addr.listen(io, .{ .mode = .stream, .protocol = .tcp }), .port = 0, .response = response };
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *Endpoint) void {
        while (true) {
            const conn = self.server.accept(self.io) catch return;
            defer conn.close(self.io);
            if (self.stopping.load(.acquire)) return;
            _ = self.connections.fetchAdd(1, .acq_rel);
            self.answer(conn) catch {
                // The client went away; the count is what is checked.
            };
        }
    }

    fn answer(self: *Endpoint, conn: net.Stream) !void {
        var in_buf: [4096]u8 = undefined;
        var reader = conn.reader(self.io, &in_buf);
        while (std.mem.find(u8, reader.interface.buffered(), "\r\n\r\n") == null) try reader.interface.fillMore();
        var out_buf: [512]u8 = undefined;
        var writer = conn.writer(self.io, &out_buf);
        try writer.interface.writeAll(self.response);
        try writer.interface.flush();
    }

    fn stop(self: *Endpoint) void {
        self.stopping.store(true, .release);
        if (self.server.socket.address.connect(self.io, .{ .mode = .stream, .protocol = .tcp })) |s| s.close(self.io) else |_| {
            // The accept loop has returned; nothing to wake.
        }
        self.thread.join();
        self.server.deinit(self.io);
    }
};

const Case = struct {
    name: []const u8,
    /// The guest's `argv[1]`.
    mode: []const u8,
    /// `{port}` in it is replaced by a port nothing listens on.
    response: []const u8,
    stdout: []const u8,
    connections: u32,
};

const cases = [_]Case{
    .{
        .name = "get",
        .mode = "get",
        .response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi",
        .stdout = "status: 200\nbody: hi\ntrailers: Some(Ok(Ok(false)))\n",
        .connections = 1,
    },
    .{
        .name = "302 to https",
        .mode = "get",
        .response = "HTTP/1.1 302 Found\r\nLocation: https://127.0.0.1:{port}/\r\nContent-Length: 5\r\nConnection: close\r\n\r\nmoved",
        .stdout = "status: 302\nbody: moved\ntrailers: Some(Ok(Ok(false)))\n",
        .connections = 1,
    },
    .{
        .name = "https",
        .mode = "https",
        .response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .stdout = "handle: ErrorCode::HttpRequestUriInvalid\n",
        .connections = 0,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer arg_it.deinit();
    _ = arg_it.next().?;
    const cli = arg_it.next() orelse return error.MissingCliPath;
    const fixture = arg_it.next() orelse return error.MissingFixturePath;
    try spawned_cli.assertRunnerBuildMode(gpa, io, cli);

    // A port that was free a moment ago, for the `https` location.
    const closed_port = blk: {
        const addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
        var s = try addr.listen(io, .{ .mode = .stream, .protocol = .tcp });
        defer s.deinit(io);
        break :blk s.socket.address.getPort();
    };
    var port_buf: [8]u8 = undefined;
    const closed = try std.mem.print(&port_buf, "{d}", .{closed_port});

    var failed: u32 = 0;
    for (cases) |c| {
        const response = try std.mem.replaceOwned(u8, gpa, c.response, "{port}", closed);
        defer gpa.free(response);
        var ep: Endpoint = undefined;
        try ep.start(io, response);
        const env = try gpa.print("HTTP_ENDPOINT=127.0.0.1:{d}", .{ep.port});
        defer gpa.free(env);
        // The CLI and the endpoint wait on each other; a deadline makes a stall
        // a FAIL line. `run` kills the child when it returns early.
        const result = std.process.run(gpa, io, .{
            .argv = &.{ cli, "run", "--allow-network", "--env", env, fixture, c.mode },
            .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(60), .clock = .awake }) },
        }) catch |err| switch (err) {
            error.Timeout => {
                ep.stop();
                std.debug.print("http-client {s:<14} no exit within 60 s FAIL\n", .{c.name});
                failed += 1;
                continue;
            },
            else => |e| return e,
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        ep.stop();
        const exit: u8 = switch (result.term) {
            .exited => |code| code,
            else => 255,
        };
        const seen = ep.connections.load(.acquire);
        const ok = exit == 0 and std.mem.eql(u8, result.stdout, c.stdout) and result.stderr.len == 0 and seen == c.connections;
        std.debug.print("http-client {s:<14} exit {d} connections {d} stdout \"{f}\" stderr \"{f}\" {s}\n", .{
            c.name, exit, seen, std.zig.fmtString(result.stdout), std.zig.fmtString(result.stderr), if (ok) "ok" else "FAIL",
        });
        if (!ok) failed += 1;
    }
    return if (failed != 0) 1 else 0;
}
