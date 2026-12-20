//! A GDB remote stub over zwasm's interpreter that LLDB's Wasm plugin
//! (`process connect --plugin wasm`) can drive: breakpoints, single-step, a
//! backtrace, locals, globals, memory, and a stop where the guest traps.
//! A test harness for ADR-0240's debugger, not a supported tool: it uses only
//! `Engine.attachDebugger` and the `Engine.debug*` reads.
//!
//! LLDB reads the module bytes through `m` and decodes the name section and
//! DWARF itself; the stub serves sites and values.
//!
//! Scope: one thread, an `(i32) -> i32` export. LLDB's module ids are the
//! instances in the order the debugger first saw them, so module 0 is the one
//! the export belongs to; the library list names only it.
//!
//! Usage: zwasm-gdbstub <module.wasm> <export> <i32 arg> <port>

const std = @import("std");
const zwasm = @import("zwasm");
const Io = std.Io;
const net = std.Io.net;

const Engine = zwasm.Engine;
const Site = Engine.DebugSite;
const Verdict = Engine.DebugVerdict;

/// LLDB's Wasm address: a 2-bit kind at bit 62 (0 = memory, 1 = code), a
/// 30-bit module id at bit 32, and a 32-bit offset.
const code_kind: u64 = 1 << 62;
const memory_kind: u64 = 0;

fn address(kind: u64, module_id: u32, offset: u32) u64 {
    return kind | @as(u64, module_id) << 32 | offset;
}

const triple_hex = "7761736d33322d756e6b6e6f776e2d756e6b6e6f776e2d7761736d"; // wasm32-unknown-unknown-wasm

const Resume = enum { cont, step, kill };

const Stub = struct {
    r: *Io.Reader,
    w: *Io.Writer,
    eng: *Engine,
    name: []const u8,
    token: u64 = 0,
    no_ack: bool = false,
    /// LLDB is waiting for a stop reply to its last continue or step.
    running: bool = false,
    stop_next: bool = true,
    /// Breakpoints, as code addresses.
    bps: [64]u64 = undefined,
    n_bps: usize = 0,
    cur_addr: u64 = code_kind,
    /// Instance ids by LLDB module id.
    ids: [16]u64 = undefined,
    n_ids: u32 = 0,

    fn moduleId(s: *Stub, instance_id: u64) ?u32 {
        for (s.ids[0..s.n_ids], 0..) |id, i| if (id == instance_id) return @intCast(i);
        if (s.n_ids == s.ids.len) return null;
        s.ids[s.n_ids] = instance_id;
        s.n_ids += 1;
        return s.n_ids - 1;
    }

    fn instanceId(s: *Stub, module_id: u64) ?u64 {
        return if (module_id < s.n_ids) s.ids[module_id] else null;
    }

    /// The code address frame `k` reports: the innermost frame's instruction,
    /// and for a caller the return address, the instruction after its call,
    /// as wasmtime reports them. LLDB's unwinder stops on an address inside
    /// an instruction.
    fn frameAddr(s: *Stub, k: u32) ?u64 {
        const site = s.eng.debugFrame(k) orelse return null;
        const m = s.moduleId(site.instance_id) orelse return null;
        if (k == 0) return address(code_kind, m, site.module_offset);
        const bytes = s.eng.debugModuleBytes(.{ .id = site.instance_id }) orelse return null;
        return address(code_kind, m, afterCall(bytes, site.module_offset) orelse return null);
    }

    fn send(s: *Stub, data: []const u8) !void {
        var sum: u8 = 0;
        for (data) |c| sum +%= c;
        var tail: [3]u8 = undefined;
        _ = try std.mem.print(&tail, "#{x:0>2}", .{sum});
        try s.w.writeAll("$");
        try s.w.writeAll(data);
        try s.w.writeAll(&tail);
        try s.w.flush();
    }

    /// Read one packet body into `buf`; acks it unless no-ack mode is on.
    fn recv(s: *Stub, buf: []u8) ![]const u8 {
        while (true) {
            const c = try s.r.takeByte();
            if (c == '$') break; // '+', '-' and ^C are ignored
        }
        var n: usize = 0;
        while (true) {
            const c = try s.r.takeByte();
            if (c == '#') break;
            if (n == buf.len) return error.PacketTooLong;
            buf[n] = c;
            n += 1;
        }
        _ = try s.r.takeByte();
        _ = try s.r.takeByte();
        if (!s.no_ack) {
            try s.w.writeAll("+");
            try s.w.flush();
        }
        return buf[0..n];
    }

    /// A stop reply carrying the pc (register 0, eight bytes little-endian),
    /// so LLDB matches the stop to its breakpoint site instead of a bare SIGTRAP.
    fn sendStop(s: *Stub, reason: []const u8) !void {
        var buf: [320]u8 = undefined;
        try s.send(try std.mem.print(&buf, "T05thread:1;00:{x:0>16};{s}", .{ @byteSwap(s.cur_addr), reason }));
    }

    fn serve(s: *Stub) !Resume {
        var in_buf: [4096]u8 = undefined;
        var out: [1 << 17]u8 = undefined;
        while (true) {
            const p = try s.recv(&in_buf);
            if (std.mem.eql(u8, p, "QStartNoAckMode")) {
                try s.send("OK");
                s.no_ack = true;
            } else if (std.mem.startsWith(u8, p, "qSupported")) {
                // PacketSize is hex: 0x1000 bytes, the size of `in_buf`.
                try s.send("PacketSize=1000;QStartNoAckMode+;qXfer:libraries:read+;swbreak+;vContSupported+");
            } else if (std.mem.eql(u8, p, "qHostInfo")) {
                try s.send("triple:" ++ triple_hex ++ ";endian:little;ptrsize:4;");
            } else if (std.mem.eql(u8, p, "qProcessInfo")) {
                try s.send("pid:1;triple:" ++ triple_hex ++ ";endian:little;ptrsize:4;");
            } else if (std.mem.eql(u8, p, "?")) {
                try s.sendStop("");
            } else if (std.mem.eql(u8, p, "qfThreadInfo")) {
                try s.send("m1");
            } else if (std.mem.eql(u8, p, "qsThreadInfo")) {
                try s.send("l");
            } else if (std.mem.eql(u8, p, "qC")) {
                try s.send("QC1");
            } else if (std.mem.startsWith(u8, p, "H") or
                std.mem.startsWith(u8, p, "QThreadSuffixSupported") or
                std.mem.startsWith(u8, p, "QListThreadsInStopReply") or
                std.mem.startsWith(u8, p, "QEnableErrorStrings"))
            {
                try s.send("OK");
            } else if (std.mem.eql(u8, p, "qRegisterInfo0")) {
                try s.send("name:pc;alt-name:pc;bitsize:64;offset:0;encoding:uint;format:hex;set:General Purpose Registers;gcc:16;dwarf:16;generic:pc;");
            } else if (std.mem.startsWith(u8, p, "qRegisterInfo")) {
                try s.send("E45");
            } else if (std.mem.startsWith(u8, p, "p0") or std.mem.eql(u8, p, "g")) {
                var hex: [16]u8 = undefined;
                try s.send(try std.mem.print(&hex, "{x:0>16}", .{@byteSwap(s.cur_addr)}));
            } else if (std.mem.startsWith(u8, p, "qXfer:libraries:read::")) {
                try s.libraries(p["qXfer:libraries:read::".len..], &out);
            } else if (std.mem.startsWith(u8, p, "m")) {
                try s.readMemory(p[1..], &out);
            } else if (std.mem.startsWith(u8, p, "qWasmCallStack")) {
                var w: Io.Writer = .fixed(&out);
                var k: u32 = 0;
                while (s.frameAddr(k)) |a| : (k += 1) try w.print("{x:0>16}", .{@byteSwap(a)});
                try s.send(w.buffered());
            } else if (std.mem.startsWith(u8, p, "qWasmLocal:")) {
                try s.readLocal(p["qWasmLocal:".len..], &out);
            } else if (std.mem.startsWith(u8, p, "qWasmGlobal:")) {
                try s.readGlobal(p["qWasmGlobal:".len..], &out);
            } else if (std.mem.startsWith(u8, p, "Z0,") or std.mem.startsWith(u8, p, "z0,")) {
                const rest = p[3..];
                const comma = std.mem.findScalar(u8, rest, ',') orelse rest.len;
                const addr = std.fmt.parseInt(u64, rest[0..comma], 16) catch {
                    try s.send("E01");
                    continue;
                };
                if (p[0] == 'Z') {
                    if (s.n_bps == s.bps.len) {
                        try s.send("E0E");
                        continue;
                    }
                    s.bps[s.n_bps] = addr;
                    s.n_bps += 1;
                } else if (std.mem.findScalar(u64, s.bps[0..s.n_bps], addr)) |i| {
                    s.bps[i] = s.bps[s.n_bps - 1];
                    s.n_bps -= 1;
                }
                try s.send("OK");
            } else if (std.mem.eql(u8, p, "vCont?")) {
                try s.send("vCont;c;C;s;S");
            } else if (std.mem.startsWith(u8, p, "vCont;s") or std.mem.eql(u8, p, "s")) {
                s.running = true;
                return .step;
            } else if (std.mem.startsWith(u8, p, "vCont;c") or std.mem.eql(u8, p, "c")) {
                s.running = true;
                return .cont;
            } else if (std.mem.eql(u8, p, "k")) {
                try s.send("X09");
                return .kill;
            } else if (std.mem.startsWith(u8, p, "D")) {
                try s.send("OK");
                s.n_bps = 0;
                return .cont;
            } else {
                try s.send("");
            }
        }
    }

    fn libraries(s: *Stub, args: []const u8, out: []u8) !void {
        const comma = std.mem.findScalar(u8, args, ',') orelse return s.send("E01");
        const off = std.fmt.parseInt(usize, args[0..comma], 16) catch return s.send("E01");
        if (off > 0) return s.send("l");
        // Written in decimal, as wasmtime does: bare digits are read as decimal.
        try s.send(try std.mem.print(out, "l<library-list><library name=\"{s}\"><section address=\"{d}\"/></library></library-list>", .{ s.name, address(code_kind, 0, 0) }));
    }

    fn readMemory(s: *Stub, args: []const u8, out: []u8) !void {
        const comma = std.mem.findScalar(u8, args, ',') orelse return s.send("E01");
        const addr = std.fmt.parseInt(u64, args[0..comma], 16) catch return s.send("E01");
        const len = std.fmt.parseInt(usize, args[comma + 1 ..], 16) catch return s.send("E01");
        const kind = addr & (3 << 62);
        const id = s.instanceId((addr >> 32) & 0x3fff_ffff) orelse return s.send("E03");
        const off: usize = @truncate(addr & 0xffff_ffff);
        // Code addresses read the module bytes (LLDB's source of DWARF and
        // names); memory addresses read the instance's linear memory.
        const found: ?[]const u8 = switch (kind) {
            code_kind => s.eng.debugModuleBytes(.{ .id = id }),
            memory_kind => s.eng.debugMemory(.{ .id = id }),
            else => null,
        };
        const src = found orelse return s.send("E03");
        if (off >= src.len) return s.send("E03");
        const n = @min(len, src.len - off, out.len / 2);
        try s.send(try std.mem.print(out, "{x}", .{src[off .. off + n]}));
    }

    /// `frame;index` — the form LLDB sends for qWasmLocal / qWasmGlobal.
    fn frameAndIndex(args: []const u8) ?struct { frame: u32, index: u32 } {
        const semi = std.mem.findScalar(u8, args, ';') orelse return null;
        return .{
            .frame = std.fmt.parseInt(u32, args[0..semi], 10) catch return null,
            .index = std.fmt.parseInt(u32, args[semi + 1 ..], 10) catch return null,
        };
    }

    fn readLocal(s: *Stub, args: []const u8, out: []u8) !void {
        const fi = frameAndIndex(args) orelse return s.send("E01");
        const v = s.eng.debugLocal(fi.frame, fi.index) orelse return s.send("E03");
        var bytes: [16]u8 = undefined;
        const n: usize = switch (v) {
            .i32 => |x| put(&bytes, x),
            .i64 => |x| put(&bytes, x),
            .f32 => |x| put(&bytes, x),
            .f64 => |x| put(&bytes, x),
            .v128 => |x| put(&bytes, x),
            .funcref, .externref => |x| put(&bytes, @as(u64, x orelse 0)),
        };
        try s.send(try std.mem.print(out, "{x}", .{bytes[0..n]}));
    }

    fn readGlobal(s: *Stub, args: []const u8, out: []u8) !void {
        const fi = frameAndIndex(args) orelse return s.send("E01");
        const site = s.eng.debugFrame(fi.frame) orelse return s.send("E03");
        const g = s.eng.debugGlobal(.{ .id = site.instance_id }, fi.index) orelse return s.send("E03");
        // The slot carries no type, so this sends its low 8 bytes: an i32,
        // i64, f32 or f64 is in them, a v128 is cut.
        var bytes: [16]u8 = undefined;
        _ = put(&bytes, g);
        try s.send(try std.mem.print(out, "{x}", .{bytes[0..8]}));
    }
};

/// The module offset after the call at `off`: `call`, `call_ref` (one LEB128
/// immediate) or `call_indirect` (two). A caller's frame is at one of these,
/// or at their tail forms, which nest when the callee is in another instance
/// (#538).
fn afterCall(bytes: []const u8, off: u32) ?u32 {
    if (off >= bytes.len) return null;
    const leb_count: u32 = switch (bytes[off]) {
        0x10, 0x12, 0x14, 0x15 => 1,
        0x11, 0x13 => 2,
        else => return null,
    };
    var p = off + 1;
    for (0..leb_count) |_| {
        while (p < bytes.len and bytes[p] & 0x80 != 0) p += 1;
        p += 1;
    }
    return if (p <= bytes.len) p else null;
}

fn put(buf: *[16]u8, x: anytype) usize {
    const T = @TypeOf(x);
    std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), buf[0..@sizeOf(T)], @bitCast(x), .little);
    return @sizeOf(T);
}

fn onInstruction(ctx: ?*anyopaque, site: Site) Verdict {
    const s: *Stub = @ptrCast(@alignCast(ctx.?));
    const m = s.moduleId(site.instance_id) orelse return .run;
    const addr = address(code_kind, m, site.module_offset);
    if (!s.stop_next and std.mem.findScalar(u64, s.bps[0..s.n_bps], addr) == null) return .run;
    s.stop_next = false;
    s.cur_addr = addr;
    if (s.running) {
        s.running = false;
        s.sendStop("swbreak:;") catch |e| return abandon(s, "stop reply", e);
    }
    const action = s.serve() catch |e| return abandon(s, "serving a stop", e);
    switch (action) {
        .cont => {},
        .step => s.stop_next = true,
        // ADR-0240 D9: detach and abort; no callback follows.
        .kill => {
            s.eng.detachDebugger(s.token);
            return .abort;
        },
    }
    return .run;
}

/// Stop where the guest traps. The controller calls this once per failure,
/// at the frame that began the trace, with the frames still there.
fn onTrap(ctx: ?*anyopaque, site: Site, err: anyerror) void {
    const s: *Stub = @ptrCast(@alignCast(ctx.?));
    const m = s.moduleId(site.instance_id) orelse return;
    s.cur_addr = address(code_kind, m, site.module_offset);
    if (!s.running) return;
    s.running = false;
    stopAtTrap(s, err) catch |e| {
        _ = abandon(s, "trap stop", e);
    };
}

fn stopAtTrap(s: *Stub, err: anyerror) !void {
    var msg_buf: [96]u8 = undefined;
    var reason_buf: [256]u8 = undefined;
    // The message the CLI and the C API give for the same trap.
    const trap_surface = zwasm.api.trap_surface;
    const msg = try std.mem.print(&msg_buf, "trap: {s}", .{trap_surface.trapMessageFor(trap_surface.mapInterpTrap(err))});
    try s.sendStop(try std.mem.print(&reason_buf, "reason:exception;description:{x};", .{msg}));
    // The guest cannot resume past a trap: continue, step and kill all end it.
    _ = try s.serve();
}

/// The connection failed: drop the debugger and end the guest.
fn abandon(s: *Stub, what: []const u8, err: anyerror) Verdict {
    std.debug.print("gdbstub: {s} failed: {s}; abandoning the session\n", .{ what, @errorName(err) });
    s.eng.detachDebugger(s.token);
    return .abort;
}

pub fn main(init: std.process.Init) !void {
    zwasm.support.dbg.initFromEnv(init.environ_map.get("ZWASM_DEBUG"));
    const io = init.io;
    const gpa = init.gpa;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.Usage;
    const export_name = args.next() orelse return error.Usage;
    const arg0 = try std.fmt.parseInt(i32, args.next() orelse return error.Usage, 10);
    const port = try std.fmt.parseInt(u16, args.next() orelse return error.Usage, 10);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
    defer gpa.free(bytes);

    var eng = try Engine.init(gpa, .{});
    defer eng.deinit();
    var mod = try eng.compile(bytes);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .interp, .fuel = .unmetered });
    defer inst.deinit();
    // `typedFunc` resolves the export only when called, after LLDB has
    // connected; a wrong name or type would drop LLDB without a reply.
    const sig = inst.exportFuncSig(export_name) orelse return error.ExportNotFound;
    if (sig.params.len != 1 or sig.params[0] != .i32 or sig.results.len != 1 or sig.results[0] != .i32)
        return error.ExportNotI32ToI32;

    var addr = try net.IpAddress.parse("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.debug.print("gdbstub: listening; in LLDB: process connect --plugin wasm connect://127.0.0.1:{d}\n", .{port});
    const stream = try server.accept(io);
    defer stream.close(io);

    var rbuf: [8192]u8 = undefined;
    var wbuf: [1 << 17]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);

    var stub: Stub = .{
        .r = &sr.interface,
        .w = &sw.interface,
        .eng = &eng,
        .name = std.Io.Dir.path.basename(path),
    };
    stub.token = try eng.attachDebugger(&stub, .{ .on_instruction = onInstruction, .on_trap = onTrap });
    defer eng.detachDebugger(stub.token);

    const func = inst.typedFunc(fn (i32) i32, export_name);
    var exit_buf: [8]u8 = undefined;
    const exit_packet = if (func.call(.{arg0})) |result| blk: {
        std.debug.print("gdbstub: {s}({d}) = {d}\n", .{ export_name, arg0, result });
        // GDB exit status is one byte; report the result's low byte.
        break :blk try std.mem.print(&exit_buf, "W{x:0>2}", .{@as(u8, @truncate(@as(u32, @bitCast(result))))});
    } else |err| blk: {
        std.debug.print("gdbstub: guest ended with {s}\n", .{@errorName(err)});
        break :blk "X05"; // terminated by the SIGTRAP the trap stop reported
    };
    if (stub.running) try stub.send(exit_packet);
}
