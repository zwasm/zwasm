//! ADR-0242 D10's two-process test: one process counts and saves, a fresh
//! one restores and keeps counting, so nothing of the first process (its
//! addresses, its compiled code) can carry the state across.
//!
//!   zwasm-snapshot-host save   <interp|jit> <counter.wasm> <file>
//!     runs `wizer-initialize` (count = 5) and `next` twice, then saves.
//!   zwasm-snapshot-host resume <interp|jit> <counter.wasm> <file>
//!     restores into a new instance and prints what `next` returns (8).

const std = @import("std");
const zwasm = @import("zwasm");

const EngineKind = @FieldType(zwasm.Module.InstantiateOpts, "engine");

pub fn main(init: std.process.Init) !void {
    zwasm.support.dbg.initFromEnv(init.environ_map.get("ZWASM_DEBUG"));
    const io = init.io;
    const gpa = init.gpa;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.Usage;
    const kind = std.meta.stringToEnum(EngineKind, args.next() orelse return error.Usage) orelse return error.Usage;
    const wasm_path = args.next() orelse return error.Usage;
    const file_path = args.next() orelse return error.Usage;

    const cwd = std.Io.Dir.cwd();
    const wasm = try cwd.readFileAlloc(io, wasm_path, gpa, .limited(1 << 20));
    defer gpa.free(wasm);

    var eng = try zwasm.Engine.init(gpa, .{});
    defer eng.deinit();
    var mod = try eng.compile(wasm);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = kind });
    defer inst.deinit();
    // A JIT that declined would fall back to the interpreter and still count.
    if (inst.engine() != kind) return error.EngineNotUsed;

    if (std.mem.eql(u8, mode, "save")) {
        try inst.invoke("wizer-initialize", &.{}, &.{});
        for (0..2) |_| _ = try next(&inst);
        const file = try inst.saveSnapshot(gpa);
        defer gpa.free(file);
        try cwd.writeFile(io, .{ .sub_path = file_path, .data = file });
    } else if (std.mem.eql(u8, mode, "resume")) {
        const file = try cwd.readFileAlloc(io, file_path, gpa, .limited(1 << 30));
        defer gpa.free(file);
        try inst.restoreSnapshot(file);
        var buf: [64]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
        try stdout.interface.print("{d}\n", .{try next(&inst)});
        try stdout.interface.flush();
    } else return error.Usage;
}

fn next(inst: *zwasm.Instance) !i32 {
    var out = [_]zwasm.Value{.{ .i32 = 0 }};
    try inst.invoke("next", &.{}, &out);
    return out[0].i32;
}
