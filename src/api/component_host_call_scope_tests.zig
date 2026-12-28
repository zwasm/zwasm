//! Host calls while the host runs guest code to lower or lift a value: the
//! guest's `cabi_realloc` and an export's post-return (Component Model,
//! Canonical ABI: `may_leave` is false while they run). One test per caller of
//! `host_func_marshal.enterLowering`: a host call made below it is refused, the
//! counter is back at 0 after the refused or trapping run, and the next call
//! works. A single-module component imports nothing, so its two callers are
//! tested only for the counter. Fixtures: `test/component/host_call_scope*.wat`
//! (each header says what its exports do).

const std = @import("std");
const testing = std.testing;

const component = @import("component.zig");
const cwasi = @import("component_wasi_p2.zig");
const marshal = @import("../zwasm/host_func_marshal.zig");
const wasi_host = @import("../wasi/host.zig");
const Engine = @import("../zwasm/engine.zig").Engine;
const Value = @import("../zwasm.zig").Value;

const Fixture = struct {
    threaded: std.Io.Threaded,
    bytes: []u8,
    eng: Engine,
    host: wasi_host.Host,

    fn init(self: *Fixture, path: []const u8) !void {
        self.threaded = .init(testing.allocator, .{});
        errdefer self.threaded.deinit();
        const io = self.threaded.io();
        self.bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(1 << 20));
        errdefer testing.allocator.free(self.bytes);
        self.eng = try Engine.init(testing.allocator, .{});
        errdefer self.eng.deinit();
        self.host = try wasi_host.Host.init(testing.allocator);
        self.host.io = io;
    }

    fn deinit(self: *Fixture) void {
        self.host.deinit();
        self.eng.deinit();
        testing.allocator.free(self.bytes);
        self.threaded.deinit();
    }
};

fn invokeVoid(built: *cwasi.BuiltComponent, name: []const u8) !void {
    try testing.expect((try component.invokeTypedBuilt(built, name, &.{}, testing.allocator)) == null);
}

fn expectProbeOk(built: *cwasi.BuiltComponent) !void {
    const ok = (try component.invokeTypedBuilt(built, "probe", &.{}, testing.allocator)).?;
    defer ok.deinit(testing.allocator);
    try testing.expectEqualStrings("ok", ok.string);
}

test "host call scope: a WASI result's cabi_realloc may not call an import" {
    var f: Fixture = undefined;
    try f.init("test/component/host_call_scope.wasm");
    defer f.deinit();

    // Control: no arguments, so `get-arguments` lowers an empty list and the
    // armed `cabi_realloc` is not reached.
    try component.runWasiP2Main(&f.eng, testing.allocator, f.bytes, &f.host, .{});

    try f.host.setArgs(&.{"x"});
    try testing.expectError(error.HostTrap, component.runWasiP2Main(&f.eng, testing.allocator, f.bytes, &f.host, .{}));
    try testing.expect(!marshal.inLowering());

    try f.host.setArgs(&.{});
    try component.runWasiP2Main(&f.eng, testing.allocator, f.bytes, &f.host, .{});
}

test "host call scope: a post-return may not call an import" {
    var f: Fixture = undefined;
    try f.init("test/component/host_call_scope.wasm");
    defer f.deinit();
    var built = try cwasi.buildWasiP2Component(&f.eng, testing.allocator, f.bytes, &f.host, .{});
    defer built.deinit();

    try expectProbeOk(&built);
    try invokeVoid(&built, "arm");
    try testing.expectError(error.HostTrap, component.invokeTypedBuilt(&built, "probe", &.{}, testing.allocator));
    try testing.expect(!marshal.inLowering());
    try invokeVoid(&built, "disarm");
    try expectProbeOk(&built);
}

test "host call scope: an argument's cabi_realloc may not call an import" {
    var f: Fixture = undefined;
    try f.init("test/component/host_call_scope.wasm");
    defer f.deinit();
    var built = try cwasi.buildWasiP2Component(&f.eng, testing.allocator, f.bytes, &f.host, .{});
    defer built.deinit();
    const arg = [_]component.ComponentValue{.{ .string = "hi" }};

    try testing.expect((try component.invokeTypedBuilt(&built, "take", &arg, testing.allocator)) == null);
    try invokeVoid(&built, "arm");
    // The canon realloc callback reports any failure of the guest's realloc as
    // `AllocFailed`; the refusal is one.
    try testing.expectError(error.AllocFailed, component.invokeTypedBuilt(&built, "take", &arg, testing.allocator));
    try testing.expect(!marshal.inLowering());
    try invokeVoid(&built, "disarm");
    try testing.expect((try component.invokeTypedBuilt(&built, "take", &arg, testing.allocator)) == null);
}

test "host call scope: a cabi_realloc and a post-return may call the built-ins that stay in the instance" {
    var f: Fixture = undefined;
    try f.init("test/component/host_call_scope.wasm");
    defer f.deinit();
    var built = try cwasi.buildWasiP2Component(&f.eng, testing.allocator, f.bytes, &f.host, .{});
    defer built.deinit();
    const arg = [_]component.ComponentValue{.{ .string = "hi" }};

    try invokeVoid(&built, "arm-local");
    try expectProbeOk(&built);
    try testing.expect((try component.invokeTypedBuilt(&built, "take", &arg, testing.allocator)) == null);
}

test "host call scope: a graph callee's cabi_realloc may not call an import" {
    var f: Fixture = undefined;
    try f.init("test/component/host_call_scope_graph.wasm");
    defer f.deinit();
    var graph = try component.instantiateGraph(&f.eng, testing.allocator, f.bytes, .{});
    defer graph.deinit();

    var results = [_]Value{.{ .i32 = 0 }};
    try graph.invokeFlat("run", &.{.{ .i32 = 0 }}, &results);
    try testing.expectEqual(@as(i32, 7), results[0].i32);
    // The boundary reports a failed lowering into the callee as `OutOfBoundsStore`.
    try testing.expectError(error.OutOfBoundsStore, graph.invokeFlat("run", &.{.{ .i32 = 1 }}, &results));
    try testing.expect(!marshal.inLowering());
    results[0] = .{ .i32 = 0 };
    try graph.invokeFlat("run", &.{.{ .i32 = 0 }}, &results);
    try testing.expectEqual(@as(i32, 7), results[0].i32);
}

test "host call scope: a trapping cabi_realloc or post-return of a single-module component leaves the counter at 0" {
    var f: Fixture = undefined;
    try f.init("test/component/host_call_scope_single.wasm");
    defer f.deinit();
    var ci = try component.instantiate(&f.eng, testing.allocator, f.bytes, .{});
    defer ci.deinit();

    // A trapping realloc reaches the caller as `AllocFailed` (as in the
    // argument test above); a trapping post-return as its trap.
    const cases = [_]struct { arm: []const u8, err: anyerror }{
        .{ .arm = "trap-realloc", .err = error.AllocFailed },
        .{ .arm = "trap-post", .err = error.Unreachable },
    };
    for (cases) |c| {
        try ci.core.invoke(c.arm, &.{}, &.{});
        if (ci.invokeString("echo", "post-echo", "hi", testing.allocator)) |s| {
            testing.allocator.free(s);
            return error.TestExpectedError;
        } else |e| try testing.expectEqual(c.err, e);
        try testing.expect(!marshal.inLowering());
        const s = try ci.invokeString("echo", "post-echo", "hi", testing.allocator);
        defer testing.allocator.free(s);
        try testing.expectEqualStrings("hi", s);
    }
}
