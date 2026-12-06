// FILE-SIZE-EXEMPT: (cap=2728) the wasi 0.3 fs3/sock3 host layer (+ async-lowered table + hook targets; ADR-0207 (c), M4-measured 2026-08-12); an fs3/sock3 sub-split would force pub-leak of the hook targets through hooksTable/registerP3Arms, and a sibling test file would force pub-leak of the fs3 entry points its tests drive (ADR-0099 N2), so cohesion wins. The wasi:http 0.3 host is `component_wasi_p3_http.zig`. 2026-12-05 +298 for the tests that a network check refuses 0.3 bind, listen, connect and the peers accept drops, and that UDP and name lookup refuse while one is set (#712). 2026-12-06 +144 for the tests that a network check decides 0.3 resolve-addresses (#712). 2026-12-06 +24 for the tests that 0.3 resolve-addresses gives the guest every address and writes no result when the host runs out of memory (#814).
//! WASI **0.3** (P3) host layer — fs3 / sock3 trampolines, the
//! async-lowered binding table, and the classifier's P3 arm registration
//! (ADR-0207 (c); file name reserved by ADR-0190). The http3 trampolines are
//! `component_wasi_p3_http.zig`. Depends ONLY on the substrate
//! `component_wasi_ctx.zig` and that file; the substrate reaches back into
//! both exclusively through `WasiP2Ctx.P3Hooks` (`hooksTable` below).

const std = @import("std");

const wasi_host = @import("../wasi/host.zig");
const wasi_fd = @import("../wasi/fd.zig");
const wasi_path = @import("../wasi/path.zig");
const wasi_p1 = @import("../wasi/preview1.zig");
const p2sock = @import("../wasi/p2_sockets.zig");
const adapter = @import("../wasi/adapter.zig");
const async_mod = @import("../feature/component/async.zig");
const Caller = @import("../zwasm/caller.zig").Caller;
const linker_mod = @import("../zwasm/linker.zig");
const Linker = linker_mod.Linker;
const defineMapped = linker_mod.defineFuncCtxMapped;
const Engine = @import("../zwasm/engine.zig").Engine;

const ctx_mod = @import("component_wasi_ctx.zig");
const WasiP2Ctx = ctx_mod.WasiP2Ctx;
const WasiP2Error = ctx_mod.WasiP2Error;
const Memory = ctx_mod.Memory;
const FilestatResult = ctx_mod.FilestatResult;
const ctxMemory = ctx_mod.ctxMemory;
const ctxIo = ctx_mod.ctxIo;
const ctxNetwork = ctx_mod.ctxNetwork;
const ctxTcpSocket = ctx_mod.ctxTcpSocket;
const ctxUdpSocket = ctx_mod.ctxUdpSocket;
const descriptorFilestat = ctx_mod.descriptorFilestat;
const pathFilestat = ctx_mod.pathFilestat;
const decodeIpSocketAddress = ctx_mod.decodeIpSocketAddress;
const writeIpSocketAddressResult = ctx_mod.writeIpSocketAddressResult;
const mapGuestFault = ctx_mod.mapGuestFault;
const SUBTASK_RETURNED = ctx_mod.SUBTASK_RETURNED;
const p2WaitUntil = ctx_mod.p2WaitUntil;
const p2WaitFor = ctx_mod.p2WaitFor;

const http3_host = @import("component_wasi_p3_http.zig");
const http3DropTransferredEnd = http3_host.http3DropTransferredEnd;
const http3ResolveSent = http3_host.http3ResolveSent;
const http3ClientSend = http3_host.http3ClientSend;
const pollPendingClientSends = http3_host.pollPendingClientSends;

/// The substrate→P3 hook table (ADR-0207): the fn-pointers the shared
/// engine / drop / poll paths call instead of naming P3 symbols.
pub fn hooksTable() WasiP2Ctx.P3Hooks {
    return .{
        .drop_transferred_end = http3DropTransferredEnd,
        .udp_receive_complete = sock3UdpReceiveComplete,
        .fail_file_stream = fs3FailFileStream,
        .resolve_send_future = sock3ResolveSendFuture,
        .resolve_http_sent = http3ResolveSent,
        .sock_err_code = sockErrToFs3Code,
        .dir_stream_read = fs3DirStreamRead,
    };
}

/// Install the hook table on a ctx whose components may carry P3 resources.
pub fn installP3Hooks(ctx: *WasiP2Ctx) void {
    ctx.p3_hooks = hooksTable();
}

// ============================================================
// wasi:filesystem@0.3.0 (ADR-0205 phase B)
// ============================================================
// The 0.3 descriptor surface. Async funcs arrive ASYNC-LOWERED from
// wit-bindgen guests and complete eagerly (ADR-0205 D5): flat params ≤ 4 stay
// flat (+ retptr), larger signatures spill to ONE args pointer (+ retptr);
// results always land at retptr; the trampoline returns the packed subtask
// status (eager = RETURNED). The via-stream/read-directory funcs are PLAIN
// funcs (sync-lowered) minting host-peer streams like the ADR-0190 stdio
// pattern, but against file fds at tracked positions.

/// 0.3 `error-code` variant ordinals (0.2's `would-block` was REMOVED, so the
/// generations renumber; 36 = the `other(option<string>)` catch-all).
fn errnoToFs3ErrorCode(errno: wasi_p1.Errno) u8 {
    return switch (errno) {
        .acces => 0,
        .already => 1,
        .badf => 2,
        .busy => 3,
        .deadlk => 4,
        .dquot => 5,
        .exist => 6,
        .fbig => 7,
        .ilseq => 8,
        .inprogress => 9,
        .intr => 10,
        .inval => 11,
        .io => 12,
        .isdir => 13,
        .loop => 14,
        .mlink => 15,
        .msgsize => 16,
        .nametoolong => 17,
        .nodev => 18,
        .noent => 19,
        .nolck => 20,
        .nomem => 21,
        .nospc => 22,
        .notdir => 23,
        .notempty => 24,
        .notrecoverable => 25,
        .notsup => 26,
        .notty => 27,
        .nxio => 28,
        .overflow => 29,
        .perm => 30,
        .pipe => 31,
        .rofs => 32,
        .spipe => 33,
        .txtbsy => 34,
        .xdev => 35,
        // P1's sandbox-escape errno; 0.3 names the same condition
        // `not-permitted` ("reaches a directory outside of the base
        // directory ... fails with error-code::not-permitted").
        .notcapable => 30,
        else => 36,
    };
}

/// 0.3 `descriptor-type` VARIANT ordinals (0.2 was an enum with `unknown` at
/// 0; 0.3 drops it and appends `other(option<string>)` = 7).
fn filetypeToFs3DescriptorType(ft: wasi_p1.Filetype) u8 {
    return switch (ft) {
        .block_device => 0,
        .character_device => 1,
        .directory => 2,
        .symbolic_link => 4,
        .regular_file => 5,
        .socket_dgram, .socket_stream => 6,
        else => 7,
    };
}

/// Store `result.err(error-code)` at `retptr` for a 0.3 result whose payload
/// slot sits at `payload_off` (8 for align-8 ok payloads, 4 otherwise).
/// error-code = variant{disc u8 @0, `other`'s option<string> @4 → none}.
fn writeFs3Err(mem: Memory, retptr: u32, payload_off: u32, errno: wasi_p1.Errno) WasiP2Error!void {
    try mem.write(retptr, @as(u8, 1)); // result disc: err
    try mem.write(retptr + payload_off, errnoToFs3ErrorCode(errno));
    try mem.write(retptr + payload_off + 4, @as(u8, 0)); // option<string>: none
}

/// Write a 0.3 `descriptor-type` variant (16 B, align 4) at `ptr`.
fn writeFs3DescriptorType(mem: Memory, ptr: u32, ft: wasi_p1.Filetype) WasiP2Error!void {
    try mem.write(ptr, filetypeToFs3DescriptorType(ft));
    try mem.write(ptr + 4, @as(u8, 0)); // `other`'s option<string>: none
}

/// Resolve a descriptor handle to its P1 fd (shared fs3 front-half).
fn fs3Fd(ctx: *WasiP2Ctx, handle: u32) WasiP2Error!wasi_p1.Fd {
    return @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, handle));
}

/// `[async-lower][method]descriptor.stat` (self, retptr) — store
/// `result<descriptor-stat, error-code>` in the 0.3 layout: disc@0, payload@8;
/// descriptor-stat = %type@0 (16 B variant), link-count@16, size@24, then
/// three `option<instant>` @32/56/80 (disc@0, instant{seconds s64@8, ns u32@16}).
fn fs3Stat(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const fd = try fs3Fd(ctx, self_handle);
    try writeFs3StatResult(mem, retptr, try descriptorFilestat(ctx, mem, fd));
    return SUBTASK_RETURNED;
}

fn fs3StatAt(caller: *Caller, self_handle: u32, path_flags: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const dirfd = try fs3Fd(ctx, self_handle);
    try writeFs3StatResult(mem, retptr, try pathFilestat(ctx, mem, dirfd, path_flags, path_ptr, path_len));
    return SUBTASK_RETURNED;
}

fn writeFs3StatResult(mem: Memory, retptr: u32, r: FilestatResult) WasiP2Error!void {
    switch (r) {
        .ok => |fs| {
            try mem.write(retptr, @as(u8, 0)); // result disc: ok
            const base = retptr + 8;
            try writeFs3DescriptorType(mem, base, fs.filetype);
            try mem.write(base + 16, @as(u64, fs.nlink));
            try mem.write(base + 24, @as(u64, fs.size));
            inline for (.{ .{ base + 32, fs.atim }, .{ base + 56, fs.mtim }, .{ base + 80, fs.ctim } }) |t| {
                try mem.write(t[0], @as(u8, 1)); // option disc: some
                try mem.write(t[0] + 8, @as(i64, @intCast(t[1] / std.time.ns_per_s)));
                try mem.write(t[0] + 16, @as(u32, @intCast(t[1] % std.time.ns_per_s)));
            }
        },
        .err => |errno| try writeFs3Err(mem, retptr, 8, errno),
    }
}

/// `get-type` (self, retptr) — `result<descriptor-type, error-code>`: disc@0,
/// payload@4 (align 4).
fn fs3GetType(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const fd = try fs3Fd(ctx, self_handle);
    switch (try descriptorFilestat(ctx, mem, fd)) {
        .ok => |fs| {
            try mem.write(retptr, @as(u8, 0));
            try writeFs3DescriptorType(mem, retptr + 4, fs.filetype);
        },
        .err => |errno| try writeFs3Err(mem, retptr, 4, errno),
    }
    return SUBTASK_RETURNED;
}

/// `get-flags` (self, retptr) — `result<descriptor-flags, error-code>`;
/// descriptor-flags = 6 flags → one byte (read=1, write=2,
/// mutate-directory=32). Derived from the object kind: files read+write,
/// directories read+mutate-directory (the host does not model O_RDONLY opens).
fn fs3GetFlags(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const fd = try fs3Fd(ctx, self_handle);
    switch (try descriptorFilestat(ctx, mem, fd)) {
        .ok => |fs| {
            // Reflect the open-time EFFECTIVE flags when recorded; preopens
            // and 0.2-opened descriptors derive from kind.
            const flags: u8 = if (ctx.descriptor_open_flags.get(self_handle)) |req|
                req & (1 | 2 | 32)
            else if (fs.filetype == .directory) 1 | 32 else 1 | 2;
            try mem.write(retptr, @as(u8, 0));
            try mem.write(retptr + 4, flags);
        },
        .err => |errno| try writeFs3Err(mem, retptr, 4, errno),
    }
    return SUBTASK_RETURNED;
}

/// `result<_, error-code>` writer (unit ok): disc@0, err payload@4.
fn writeFs3UnitResult(mem: Memory, retptr: u32, errno: wasi_p1.Errno) WasiP2Error!void {
    if (errno == .success) {
        try mem.write(retptr, @as(u8, 0));
    } else {
        try writeFs3Err(mem, retptr, 4, errno);
    }
}

fn fs3Sync(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3UnitResult(mem, retptr, wasi_fd.fdSync(ctx.host, try fs3Fd(ctx, self_handle)));
    return SUBTASK_RETURNED;
}

fn fs3SyncData(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3UnitResult(mem, retptr, wasi_fd.fdDatasync(ctx.host, try fs3Fd(ctx, self_handle)));
    return SUBTASK_RETURNED;
}

fn fs3SetSize(caller: *Caller, self_handle: u32, size_raw: i64, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    // A descriptor opened without WRITE must refuse resizing (WASI#712;
    // official filesystem-set-size.wasm asserts it).
    if (ctx.descriptor_open_flags.get(self_handle)) |req| {
        if (req & 2 == 0) {
            try writeFs3Err(mem, retptr, 4, .badf);
            return SUBTASK_RETURNED;
        }
    }
    try writeFs3UnitResult(mem, retptr, wasi_fd.fdFilestatSetSize(ctx.host, try fs3Fd(ctx, self_handle), @bitCast(size_raw)));
    return SUBTASK_RETURNED;
}

/// `advise` (self, offset, length, advice, retptr) — 0.3 advice ordinals
/// match P1's (normal..no-reuse).
fn fs3Advise(caller: *Caller, self_handle: u32, offset_raw: i64, len_raw: i64, advice: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const errno = wasi_fd.fdAdvise(ctx.host, try fs3Fd(ctx, self_handle), @bitCast(offset_raw), @bitCast(len_raw), @intCast(advice & 0xff));
    try writeFs3UnitResult(mem, retptr, errno);
    return SUBTASK_RETURNED;
}

fn fs3CreateDirectoryAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3UnitResult(mem, retptr, wasi_path.pathCreateDirectory(ctx.host, mem.slice(), try fs3Fd(ctx, self_handle), path_ptr, path_len));
    return SUBTASK_RETURNED;
}

fn fs3RemoveDirectoryAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3UnitResult(mem, retptr, wasi_path.pathRemoveDirectory(ctx.host, mem.slice(), try fs3Fd(ctx, self_handle), path_ptr, path_len));
    return SUBTASK_RETURNED;
}

fn fs3UnlinkFileAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3UnitResult(mem, retptr, wasi_fd.pathUnlinkFile(ctx.host, mem.slice(), try fs3Fd(ctx, self_handle), path_ptr, path_len));
    return SUBTASK_RETURNED;
}

/// `readlink-at` (self, path, retptr) → `result<string, error-code>`
/// (string align 4 → payload@4: ptr@4, len@8; target in fresh cabi_realloc
/// backing).
fn fs3ReadlinkAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const dirfd = try fs3Fd(ctx, self_handle);
    const cap: u32 = 4096;
    const buf_ptr = try ctx.reallocGuest(cap, 1);
    const used_ptr = try ctx.reallocGuest(4, 4);
    const errno = wasi_path.pathReadlink(ctx.host, mem.slice(), dirfd, path_ptr, path_len, buf_ptr, cap, used_ptr);
    if (errno != .success) {
        try writeFs3Err(mem, retptr, 4, errno);
        return SUBTASK_RETURNED;
    }
    const used = try mem.read(u32, used_ptr);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, buf_ptr);
    try mem.write(retptr + 8, used);
    return SUBTASK_RETURNED;
}

// -- spilled-args family: the Canonical ABI passes > 4-flat async-lowered
// params through ONE args pointer; layouts are the params-record layouts.

/// `open-at` args record: self@0(u32), path-flags@4(u8 flags),
/// path@8(ptr,len), open-flags@16(u8), %flags@17(u8). Result:
/// `result<own<descriptor>, error-code>` (handle@4).
fn fs3OpenAt(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self_handle = try mem.read(u32, argsptr);
    const path_ptr = try mem.read(u32, argsptr + 8);
    const path_len = try mem.read(u32, argsptr + 12);
    const open_flags = try mem.read(u8, argsptr + 16);
    const dirfd = try fs3Fd(ctx, self_handle);
    const oflags: wasi_p1.Oflags = @intCast(open_flags & 0x0F);
    // The component model has no rights: the preopen IS the sandbox. Ask for
    // everything the target type can carry and let `path_open` clamp against
    // the parent's inheriting set.
    const rights = wasi_p1.rightsForRightlessOpen(oflags);
    const scratch = try ctx.reallocGuest(4, 4);
    const errno = wasi_fd.pathOpen(ctx.host, mem.slice(), dirfd, 0, path_ptr, path_len, oflags, rights.base, rights.inheriting, 0, scratch);
    if (errno != .success) {
        try writeFs3Err(mem, retptr, 4, errno);
        return SUBTASK_RETURNED;
    }
    const opened_fd = try mem.read(u32, scratch);
    const handle = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, opened_fd);
    // The EFFECTIVE flags `get-flags` reads back (official
    // filesystem-flags-and-type.wasm): no read/write requested → READ by
    // default; CREATE/TRUNCATE imply WRITE (without implying READ).
    var dflags = try mem.read(u8, argsptr + 17);
    if (dflags & 3 == 0) dflags |= 1;
    if (open_flags & (0x1 | 0x8) != 0) dflags |= 2;
    try ctx.descriptor_open_flags.put(ctx.alloc, handle, dflags);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, handle);
    return SUBTASK_RETURNED;
}

/// One decoded `new-timestamp` (24 B variant, align 8: disc@0, instant@8).
const Fs3NewTimestamp = struct { ns: u64, set: bool, now: bool };

fn readFs3NewTimestamp(mem: Memory, ptr: u32) WasiP2Error!Fs3NewTimestamp {
    const disc = try mem.read(u8, ptr);
    return switch (disc) {
        0 => .{ .ns = 0, .set = false, .now = false }, // no-change
        1 => .{ .ns = 0, .set = false, .now = true }, // now
        else => blk: {
            const secs = try mem.read(i64, ptr + 8);
            const nanos = try mem.read(u32, ptr + 16);
            // Pre-epoch instants clamp to 0 (P1 timestamps are unsigned ns).
            const total: u64 = if (secs < 0) 0 else @as(u64, @intCast(secs)) *| std.time.ns_per_s +| nanos;
            break :blk .{ .ns = total, .set = true, .now = false };
        },
    };
}

fn fs3FstflagsOf(atim: Fs3NewTimestamp, mtim: Fs3NewTimestamp) wasi_p1.Fstflags {
    var f: u16 = 0;
    if (atim.set) f |= 1; // ATIM
    if (atim.now) f |= 2; // ATIM_NOW
    if (mtim.set) f |= 4; // MTIM
    if (mtim.now) f |= 8; // MTIM_NOW
    return @bitCast(f);
}

/// `set-times` args record: self@0, atim new-timestamp@8, mtim@32.
fn fs3SetTimes(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self_handle = try mem.read(u32, argsptr);
    const atim = try readFs3NewTimestamp(mem, argsptr + 8);
    const mtim = try readFs3NewTimestamp(mem, argsptr + 32);
    const errno = wasi_fd.fdFilestatSetTimes(ctx.host, try fs3Fd(ctx, self_handle), atim.ns, mtim.ns, fs3FstflagsOf(atim, mtim));
    try writeFs3UnitResult(mem, retptr, errno);
    return SUBTASK_RETURNED;
}

/// `set-times-at` args record: self@0, path-flags@4(u8), path@8(8),
/// atim@16(24, align 8), mtim@40(24).
fn fs3SetTimesAt(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self_handle = try mem.read(u32, argsptr);
    const path_flags = try mem.read(u8, argsptr + 4);
    const path_ptr = try mem.read(u32, argsptr + 8);
    const path_len = try mem.read(u32, argsptr + 12);
    const atim = try readFs3NewTimestamp(mem, argsptr + 16);
    const mtim = try readFs3NewTimestamp(mem, argsptr + 40);
    const errno = wasi_path.pathFilestatSetTimes(ctx.host, mem.slice(), try fs3Fd(ctx, self_handle), path_flags, path_ptr, path_len, atim.ns, mtim.ns, fs3FstflagsOf(atim, mtim));
    try writeFs3UnitResult(mem, retptr, errno);
    return SUBTASK_RETURNED;
}

/// `rename-at` args record: self@0, old-path@4(8), new-descriptor@12(u32),
/// new-path@16(8).
fn fs3RenameAt(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self_handle = try mem.read(u32, argsptr);
    const old_ptr = try mem.read(u32, argsptr + 4);
    const old_len = try mem.read(u32, argsptr + 8);
    const new_desc = try mem.read(u32, argsptr + 12);
    const new_ptr = try mem.read(u32, argsptr + 16);
    const new_len = try mem.read(u32, argsptr + 20);
    const errno = wasi_path.pathRename(ctx.host, mem.slice(), try fs3Fd(ctx, self_handle), old_ptr, old_len, try fs3Fd(ctx, new_desc), new_ptr, new_len);
    try writeFs3UnitResult(mem, retptr, errno);
    return SUBTASK_RETURNED;
}

/// `symlink-at` args record: self@0, old-path@4(8), new-path@12(8).
fn fs3SymlinkAt(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self_handle = try mem.read(u32, argsptr);
    const old_ptr = try mem.read(u32, argsptr + 4);
    const old_len = try mem.read(u32, argsptr + 8);
    const new_ptr = try mem.read(u32, argsptr + 12);
    const new_len = try mem.read(u32, argsptr + 16);
    const errno = wasi_path.pathSymlink(ctx.host, mem.slice(), old_ptr, old_len, try fs3Fd(ctx, self_handle), new_ptr, new_len);
    try writeFs3UnitResult(mem, retptr, errno);
    return SUBTASK_RETURNED;
}

/// `link-at` args record: self@0, old-path-flags@4(u8), old-path@8(8),
/// new-descriptor@16(u32), new-path@20(8).
fn fs3LinkAt(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self_handle = try mem.read(u32, argsptr);
    const old_flags = try mem.read(u8, argsptr + 4);
    const old_ptr = try mem.read(u32, argsptr + 8);
    const old_len = try mem.read(u32, argsptr + 12);
    const new_desc = try mem.read(u32, argsptr + 16);
    const new_ptr = try mem.read(u32, argsptr + 20);
    const new_len = try mem.read(u32, argsptr + 24);
    const errno = wasi_path.pathLink(ctx.host, mem.slice(), try fs3Fd(ctx, self_handle), old_flags, old_ptr, old_len, try fs3Fd(ctx, new_desc), new_ptr, new_len);
    try writeFs3UnitResult(mem, retptr, errno);
    return SUBTASK_RETURNED;
}

/// `is-same-object` (self, other, retptr) → bool (no error case): P1 dev+ino
/// equality.
fn fs3IsSameObject(caller: *Caller, self_handle: u32, other_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const a = try descriptorFilestat(ctx, mem, try fs3Fd(ctx, self_handle));
    const b = try descriptorFilestat(ctx, mem, try fs3Fd(ctx, other_handle));
    const same = switch (a) {
        .ok => |fa| switch (b) {
            .ok => |fb| fa.dev == fb.dev and fa.ino == fb.ino,
            .err => false,
        },
        .err => false,
    };
    try mem.write(retptr, @as(u8, @intFromBool(same)));
    return SUBTASK_RETURNED;
}

/// `metadata-hash` family → `result<metadata-hash-value{lower,upper},
/// error-code>` (payload@8). The hash is `ctx_mod.metadataHash`, shared
/// with the 0.2 host.
fn writeFs3HashResult(mem: Memory, retptr: u32, r: FilestatResult) WasiP2Error!void {
    switch (r) {
        .ok => |fs| {
            const hv = ctx_mod.metadataHash(fs);
            try mem.write(retptr, @as(u8, 0));
            try mem.write(retptr + 8, hv[0]);
            try mem.write(retptr + 16, hv[1]);
        },
        .err => |errno| try writeFs3Err(mem, retptr, 8, errno),
    }
}

fn fs3MetadataHash(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3HashResult(mem, retptr, try descriptorFilestat(ctx, mem, try fs3Fd(ctx, self_handle)));
    return SUBTASK_RETURNED;
}

fn fs3MetadataHashAt(caller: *Caller, self_handle: u32, path_flags: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeFs3HashResult(mem, retptr, try pathFilestat(ctx, mem, try fs3Fd(ctx, self_handle), path_flags, path_ptr, path_len));
    return SUBTASK_RETURNED;
}

// -- via-stream data plane (plain funcs, sync-lowered) --

/// `read-via-stream` (self, offset, retptr) → tuple<stream<u8>,
/// future<result<_,error-code>>> (stream handle@retptr, future@retptr+4):
/// the host is the stream's WRITER, supplying bytes preread from the file at
/// the tracked position (ADR-0190 pattern on a positional fd).
fn fs3ReadViaStream(caller: *Caller, self_handle: u32, offset_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const fd = try fs3Fd(ctx, self_handle);
    const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    try ctx.host_file_streams.put(ctx.alloc, (try ctx.streams.get(pair.readable)).shared, .{ .fd = fd, .pos = @bitCast(offset_raw), .result_future = fut.readable });
    try ctx.host_result_futures.put(ctx.alloc, fut.readable, null);
    try mem.write(retptr, pair.readable);
    try mem.write(retptr + 4, fut.readable);
}

/// `write-via-stream` (self, data readable-stream, offset) → future handle:
/// the guest hands over the READABLE end of its data stream; the host drains
/// it as a positional file sink.
fn fs3WriteViaStream(caller: *Caller, self_handle: u32, data_handle: u32, offset_raw: i64) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const fd = try fs3Fd(ctx, self_handle);
    return fs3RegisterFileSink(ctx, .{ .fd = fd, .pos = @bitCast(offset_raw) }, data_handle);
}

/// `append-via-stream` (self, data) → future handle: each copy, including a
/// write the guest parked before the sink existed, writes at the file's end
/// as of that copy, so an append role never reads its `pos`.
fn fs3AppendViaStream(caller: *Caller, self_handle: u32, data_handle: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const fd = try fs3Fd(ctx, self_handle);
    return fs3RegisterFileSink(ctx, .{ .fd = fd, .pos = 0, .append = true }, data_handle);
}

fn fs3RegisterFileSink(ctx: *WasiP2Ctx, sink: WasiP2Ctx.FileStreamRole, data_handle: u32) WasiP2Error!u32 {
    // Copy the shared id out BEFORE minting the future pair — the mint grows
    // the end table and invalidates `get`'s pointer.
    const shared_id = blk: {
        const end = try ctx.streams.get(data_handle);
        if (end.kind != .stream) return WasiP2Error.InvalidHandle;
        break :blk end.shared;
    };
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    var role = sink;
    role.result_future = fut.readable;
    try ctx.host_file_streams.put(ctx.alloc, shared_id, role);
    try ctx.host_result_futures.put(ctx.alloc, fut.readable, null);
    try fs3DrainParkedWrite(ctx, shared_id);
    return fut.readable;
}

/// A writer PARKED on this stream before the host role existed
/// (`futures::join!` ordering): drain its recorded span into the file now and
/// deliver its STREAM_WRITE completion event.
fn fs3DrainParkedWrite(ctx: *WasiP2Ctx, shared_id: u32) WasiP2Error!void {
    const sh = try ctx.shared.get(shared_id);
    const pending = switch (sh.*) {
        .stream => |*st| st.pending orelse return,
        .future, .subtask => return,
    };
    if (pending.side != .writable) return;
    const pw = ctx.pending_writes.get(pending.waitable) orelse return;
    const role = ctx.host_file_streams.getPtr(shared_id) orelse return;
    const mem = try ctx.memory();
    const bytes = try mem.sliceAt(pw.ptr, try ctx_mod.streamSpan(pw.count, pw.elem_size));
    const errno = if (role.append)
        wasi_fd.appendSlice(ctx.host, role.fd, bytes)
    else
        wasi_fd.pwriteSlice(ctx.host, role.fd, bytes, role.pos);
    const writer = try ctx.streams.get(pending.waitable);
    if (errno != .success) {
        _ = try fs3FailFileStream(ctx, writer, role, errno);
        return;
    }
    role.pos += bytes.len;
    writer.state = .idle;
    writer.setPendingEvent(.{ .code = .stream_write, .index = pending.waitable, .payload = (async_mod.ReturnCode{ .completed = @intCast(pw.count) }).encode() });
    switch (sh.*) {
        .stream => |*st| st.pending = null,
        .future, .subtask => {},
    }
    _ = ctx.pending_writes.remove(pending.waitable);
}

/// A file via-stream copy failed: record the 0.3 error-code on the stream's
/// result future, close the stream (DROPPED), and report the drop to the
/// caller — the guest then reads the error from the future.
fn fs3FailFileStream(ctx: *WasiP2Ctx, end: *async_mod.StreamFutureEnd, role: *WasiP2Ctx.FileStreamRole, errno: wasi_p1.Errno) WasiP2Error!u32 {
    if (role.result_future != 0) {
        if (ctx.host_result_futures.getPtr(role.result_future)) |v| v.* = errnoToFs3ErrorCode(errno);
    }
    switch ((try ctx.shared.get(end.shared)).*) {
        .stream => |*sh_s| sh_s.dropped = true,
        .future, .subtask => return WasiP2Error.InvalidHandle,
    }
    end.state = .done;
    return (async_mod.ReturnCode{ .dropped = 0 }).encode();
}

test "D-444 II: fs3FailFileStream — drops the shared stream + resolves the role future" {
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();

    const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    try ctx.host_result_futures.put(ctx.alloc, fut.readable, null);
    const end = try ctx.streams.get(pair.readable);
    var role: WasiP2Ctx.FileStreamRole = .{ .fd = 3, .pos = 0, .result_future = fut.readable };

    const rc = try fs3FailFileStream(&ctx, end, &role, .badf);
    try testing.expectEqual((async_mod.ReturnCode{ .dropped = 0 }).encode(), rc);
    try testing.expectEqual(@as(?u8, 2), ctx.host_result_futures.get(fut.readable).?); // badf → ordinal 2
    try testing.expectEqual(async_mod.CopyState.done, end.state);
    try testing.expect((try ctx.shared.get(end.shared)).stream.dropped);
    // A future-kind end is a caller bug, not a stream failure.
    const fut_end = try ctx.streams.get(fut.readable);
    try testing.expectError(WasiP2Error.InvalidHandle, fs3FailFileStream(&ctx, fut_end, &role, .badf));
}

/// `read-directory` (self, retptr) → tuple<stream<directory-entry>, future>:
/// register a P1 readdir cursor under the stream's shared id; the stream-read
/// path marshals `directory-entry` records (24 B, align 4: %type@0 (16),
/// name string@16 (ptr,len)) with names in fresh cabi_realloc backings.
fn fs3ReadDirectory(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const fd = try fs3Fd(ctx, self_handle);
    const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    const state_index: u32 = @intCast(ctx.dir_streams.items.len);
    ctx.dir_streams.append(ctx.alloc, .{ .fd = fd, .cookie = 0 }) catch return WasiP2Error.OutOfMemory;
    try ctx.host_dir_streams.put(ctx.alloc, (try ctx.streams.get(pair.readable)).shared, state_index);
    try ctx.host_result_futures.put(ctx.alloc, fut.readable, null);
    try mem.write(retptr, pair.readable);
    try mem.write(retptr + 4, fut.readable);
}

/// Bind one ASYNC-lowered host import (`canon lower ... async`): the timer
/// waits (genuinely async) + the wasi:filesystem@0.3.0 async funcs
/// (async-EAGER per ADR-0205 D5; flat params ≤ 4 stay flat + retptr, larger
/// signatures spill to one args-ptr + retptr; each returns the packed subtask
/// status). Any op outside this table completes eagerly through its SYNC
/// trampoline only — an async lower of it is unreached by the conformance
/// corpus, so reject until its phase (C sockets / D http) binds it.
pub fn defineAsyncLoweredOp(lk: *Linker, ns: []const u8, name: []const u8, op: adapter.P2Op, ctx: *WasiP2Ctx) !void {
    const binds = .{
        .{ adapter.P2Op.clocks_wait_until, fn (*Caller, i64) WasiP2Error!u32, p2WaitUntil },
        .{ adapter.P2Op.clocks_wait_for, fn (*Caller, i64) WasiP2Error!u32, p2WaitFor },
        .{ adapter.P2Op.fs3_stat, fn (*Caller, u32, u32) WasiP2Error!u32, fs3Stat },
        .{ adapter.P2Op.fs3_get_type, fn (*Caller, u32, u32) WasiP2Error!u32, fs3GetType },
        .{ adapter.P2Op.fs3_get_flags, fn (*Caller, u32, u32) WasiP2Error!u32, fs3GetFlags },
        .{ adapter.P2Op.fs3_sync, fn (*Caller, u32, u32) WasiP2Error!u32, fs3Sync },
        .{ adapter.P2Op.fs3_sync_data, fn (*Caller, u32, u32) WasiP2Error!u32, fs3SyncData },
        .{ adapter.P2Op.fs3_metadata_hash, fn (*Caller, u32, u32) WasiP2Error!u32, fs3MetadataHash },
        .{ adapter.P2Op.fs3_set_size, fn (*Caller, u32, i64, u32) WasiP2Error!u32, fs3SetSize },
        .{ adapter.P2Op.fs3_advise, fn (*Caller, u32, i64, i64, u32, u32) WasiP2Error!u32, fs3Advise },
        .{ adapter.P2Op.fs3_stat_at, fn (*Caller, u32, u32, u32, u32, u32) WasiP2Error!u32, fs3StatAt },
        .{ adapter.P2Op.fs3_metadata_hash_at, fn (*Caller, u32, u32, u32, u32, u32) WasiP2Error!u32, fs3MetadataHashAt },
        .{ adapter.P2Op.fs3_create_directory_at, fn (*Caller, u32, u32, u32, u32) WasiP2Error!u32, fs3CreateDirectoryAt },
        .{ adapter.P2Op.fs3_remove_directory_at, fn (*Caller, u32, u32, u32, u32) WasiP2Error!u32, fs3RemoveDirectoryAt },
        .{ adapter.P2Op.fs3_unlink_file_at, fn (*Caller, u32, u32, u32, u32) WasiP2Error!u32, fs3UnlinkFileAt },
        .{ adapter.P2Op.fs3_readlink_at, fn (*Caller, u32, u32, u32, u32) WasiP2Error!u32, fs3ReadlinkAt },
        .{ adapter.P2Op.fs3_is_same_object, fn (*Caller, u32, u32, u32) WasiP2Error!u32, fs3IsSameObject },
        .{ adapter.P2Op.fs3_open_at, fn (*Caller, u32, u32) WasiP2Error!u32, fs3OpenAt },
        .{ adapter.P2Op.fs3_set_times, fn (*Caller, u32, u32) WasiP2Error!u32, fs3SetTimes },
        .{ adapter.P2Op.fs3_set_times_at, fn (*Caller, u32, u32) WasiP2Error!u32, fs3SetTimesAt },
        .{ adapter.P2Op.fs3_rename_at, fn (*Caller, u32, u32) WasiP2Error!u32, fs3RenameAt },
        .{ adapter.P2Op.fs3_symlink_at, fn (*Caller, u32, u32) WasiP2Error!u32, fs3SymlinkAt },
        .{ adapter.P2Op.fs3_link_at, fn (*Caller, u32, u32) WasiP2Error!u32, fs3LinkAt },
        .{ adapter.P2Op.sock3_tcp_connect, fn (*Caller, u32, u32) WasiP2Error!u32, sock3TcpConnect },
        .{ adapter.P2Op.sock3_udp_send, fn (*Caller, u32, u32) WasiP2Error!u32, sock3UdpSend },
        .{ adapter.P2Op.sock3_udp_receive, fn (*Caller, u32, u32) WasiP2Error!u32, sock3UdpReceive },
        .{ adapter.P2Op.sock3_resolve_addresses, fn (*Caller, u32, u32, u32) WasiP2Error!u32, sock3ResolveAddresses },
        .{ adapter.P2Op.http3_client_send, fn (*Caller, u32, u32) WasiP2Error!u32, http3ClientSend },
    };
    inline for (binds) |b| {
        if (op == b[0]) return defineMapped(lk, ns, name, ctx, b[1], b[2], mapGuestFault);
    }
    return error.UnsupportedWasiImport;
}

test "D-444 II: defineAsyncLoweredOp — binds table ops, rejects async-lowering a sync-only op" {
    const testing = std.testing;
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var lk = eng.linker();
    defer lk.deinit();

    try defineAsyncLoweredOp(&lk, "wasi:clocks/monotonic-clock@0.3.0", "wait-until", .clocks_wait_until, &ctx);
    // An op outside the async table must be rejected, not silently sync-bound
    // (the fallthrough the classifier's negative path relies on).
    try testing.expectError(error.UnsupportedWasiImport, defineAsyncLoweredOp(&lk, "wasi:random/random@0.2.3", "get-random-bytes", .random_get_bytes, &ctx));
}

/// Read up to `count` `directory-entry` records from the P1 readdir cursor at
/// `dir_streams[state_index]` into guest memory at `ptr` (record = 24 B,
/// align 4: %type variant@0 (16), name string@16 (ptr@16, len@20); names land
/// in fresh cabi_realloc backings). P1's synthetic "."/".." are skipped.
/// Exhaustion with nothing read = the stream closes (DROPPED), so the guest
/// never spins on 0-entry completions.
fn fs3DirStreamRead(ctx: *WasiP2Ctx, state_index: u32, end: *async_mod.StreamFutureEnd, ptr: u32, count: u32) WasiP2Error!u32 {
    if (state_index >= ctx.dir_streams.items.len) return WasiP2Error.InvalidHandle;
    const state = &ctx.dir_streams.items[state_index];
    const mem = try ctx.memory();
    const buf_len: u32 = 4096;
    const buf_ptr = try ctx.reallocGuest(buf_len, 8);
    const used_ptr = try ctx.reallocGuest(4, 4);
    var filled: u32 = 0;
    outer: while (filled < count) {
        const errno = wasi_fd.fdReaddir(ctx.host, mem.slice(), state.fd, buf_ptr, buf_len, state.cookie, used_ptr);
        if (errno != .success) return WasiP2Error.WriteFailed;
        const used = try mem.read(u32, used_ptr);
        if (used < 24) break :outer; // stream end
        const d_next = try mem.read(u64, buf_ptr);
        const d_namlen = try mem.read(u32, buf_ptr + 16);
        const d_type = try mem.read(u8, buf_ptr + 20);
        if (used < 24 + d_namlen) return WasiP2Error.ReadFailed; // the name outgrew the 4 KiB scratch
        state.cookie = d_next;
        const name = try mem.sliceAt(buf_ptr + 24, d_namlen);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const name_ptr = if (d_namlen == 0) 0 else try ctx.reallocGuest(d_namlen, 1);
        if (d_namlen != 0) {
            const dest = try mem.sliceAt(name_ptr, d_namlen);
            // Re-slice the source: reallocGuest may have moved/grown memory.
            const src = try mem.sliceAt(buf_ptr + 24, d_namlen);
            @memcpy(dest, src);
        }
        const rec = ptr + filled * 24;
        const p1_ft: wasi_p1.Filetype = @fromBackingInt(@intCast(d_type));
        try writeFs3DescriptorType(mem, rec, p1_ft);
        try mem.write(rec + 16, name_ptr);
        try mem.write(rec + 20, d_namlen);
        filled += 1;
    }
    if (filled == 0) {
        switch ((try ctx.shared.get(end.shared)).*) {
            .stream => |*s| s.dropped = true,
            .future, .subtask => return WasiP2Error.InvalidHandle,
        }
        end.state = .done;
        return (async_mod.ReturnCode{ .dropped = 0 }).encode();
    }
    return (async_mod.ReturnCode{ .completed = @intCast(filled) }).encode();
}

// ============================================================
// wasi:sockets@0.3.0 (ADR-0205 phase C)
// ============================================================
// The 0.3 socket surface: `tcp-socket`/`udp-socket` resources on the CM-async
// data plane. Sync plain funcs (create/bind/listen/receive/getters/setters)
// bind directly; `tcp.connect` + `udp.send`/`udp.receive` arrive ASYNC-LOWERED
// and complete eagerly (blocking on the loopback-class targets the corpus
// exercises); `tcp.listen`/`send`/`receive` mint host SOCKET stream peers
// (accept / tx / rx) like the fs3 file peers.

/// 0.3 `wasi:sockets/types` `error-code` variant ordinals (0.2's `unknown`/
/// `would-block` removed; `other(option<string>)` = 14 is the catch-all).
fn sockErrToFs3Code(e: anyerror) u8 {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => 0,
        error.OptionUnsupported, error.SocketModeUnsupported, error.Unsupported => 1,
        error.InvalidArgument, error.FamilyMismatch => 2,
        error.OutOfMemory, error.SystemResources => 3,
        error.Timeout, error.ConnectionTimedOut, error.WouldBlock => 4,
        error.InvalidState, error.NotInProgress, error.AlreadyBound, error.AlreadyListening, error.AlreadyConnected, error.NotConnected => 5,
        error.AddressNotAvailable, error.AddressUnavailable => 6,
        error.AddressInUse => 7,
        error.NetworkUnreachable, error.HostUnreachable, error.NetworkDown => 8,
        error.ConnectionRefused => 9,
        error.BrokenPipe => 10,
        error.ConnectionResetByPeer => 11,
        error.ConnectionAborted => 12,
        error.MessageTooBig, error.MessageOversize => 13,
        else => 14,
    };
}

test "D-444 II: sockErrToFs3Code — every 0.3 error-code ordinal, incl. the catch-all" {
    const cases = [_]struct { e: anyerror, code: u8 }{
        .{ .e = error.AccessDenied, .code = 0 },
        .{ .e = error.PermissionDenied, .code = 0 },
        .{ .e = error.Unsupported, .code = 1 },
        .{ .e = error.InvalidArgument, .code = 2 },
        .{ .e = error.FamilyMismatch, .code = 2 },
        .{ .e = error.OutOfMemory, .code = 3 },
        .{ .e = error.Timeout, .code = 4 },
        .{ .e = error.WouldBlock, .code = 4 },
        .{ .e = error.InvalidState, .code = 5 },
        .{ .e = error.AlreadyBound, .code = 5 },
        .{ .e = error.NotConnected, .code = 5 },
        .{ .e = error.AddressNotAvailable, .code = 6 },
        .{ .e = error.AddressInUse, .code = 7 },
        .{ .e = error.NetworkUnreachable, .code = 8 },
        .{ .e = error.HostUnreachable, .code = 8 },
        .{ .e = error.ConnectionRefused, .code = 9 },
        .{ .e = error.BrokenPipe, .code = 10 },
        .{ .e = error.ConnectionResetByPeer, .code = 11 },
        .{ .e = error.ConnectionAborted, .code = 12 },
        .{ .e = error.MessageTooBig, .code = 13 },
        .{ .e = error.Unexpected, .code = 14 }, // catch-all `other`
    };
    for (cases) |c| try std.testing.expectEqual(c.code, sockErrToFs3Code(c.e));
}

/// `result.err(error-code)` for a 0.3 sockets result whose payload slot sits
/// at `payload_off` (the error-code variant: disc u8, `other`'s
/// option<string> at +4 → none).
fn writeSock3Err(mem: Memory, retptr: u32, payload_off: u32, e: anyerror) WasiP2Error!void {
    // A host without `io` is the embedder's fault, not an error-code.
    if (e == error.NoHostIo) return WasiP2Error.NoHostIo;
    try mem.write(retptr, @as(u8, 1));
    try mem.write(retptr + payload_off, sockErrToFs3Code(e));
    try mem.write(retptr + payload_off + 4, @as(u8, 0));
}

fn writeSock3UnitResult(mem: Memory, retptr: u32, err: ?anyerror) WasiP2Error!void {
    if (err) |e| return writeSock3Err(mem, retptr, 4, e);
    try mem.write(retptr, @as(u8, 0));
}

/// `[static]tcp-socket.create` (family, retptr) → result<own, error-code>.
fn sock3TcpCreate(caller: *Caller, family: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const nio = ctxNetwork(ctx) catch |e| return writeSock3Err(mem, retptr, 4, e);
    if (family > 1) return writeSock3Err(mem, retptr, 4, error.InvalidArgument);
    const idx: u32 = @intCast(ctx.tcp_sockets.items.len);
    ctx.tcp_sockets.append(ctx.alloc, p2sock.TcpSocket.create(nio, @fromBackingInt(@intCast(family)))) catch return WasiP2Error.OutOfMemory;
    const handle = try ctx.resources.new(WasiP2Ctx.TCP_SOCKET_RT, idx);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, handle);
}

fn sock3TcpSelf(ctx: *WasiP2Ctx, self: u32) WasiP2Error!*p2sock.TcpSocket {
    return ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
}

/// `tcp.bind` (self, disc, p0..p10, retptr) — the 0.3 one-shot bind (the 0.2
/// start/finish pair collapsed).
fn sock3TcpBind(caller: *Caller, self: u32, disc: u32, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32, p5: u32, p6: u32, p7: u32, p8: u32, p9: u32, p10: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3TcpSelf(ctx, self);
    const nio = ctxNetwork(ctx) catch |e| return writeSock3UnitResult(mem, retptr, e);
    const addr = decodeIpSocketAddress(disc, .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10 }) orelse
        return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    // As in 0.2, a host without io fails to the embedder before the address
    // is judged.
    _ = nio.io() catch |e| return writeSock3UnitResult(mem, retptr, e);
    p2sock.checkTcpBindAddress(addr) catch |e| return writeSock3UnitResult(mem, retptr, e);
    sock.startBind(nio, addr) catch |e| return writeSock3UnitResult(mem, retptr, e);
    sock.finishBind() catch |e| return writeSock3UnitResult(mem, retptr, e);
    sock.bindNow(nio) catch |e| return writeSock3UnitResult(mem, retptr, e);
    try writeSock3UnitResult(mem, retptr, null);
}

/// `[async-lower]tcp.connect` — spilled args (self@0, addr variant@4: disc
/// u8@+4, payload@+8). Completes eagerly (a blocking loopback-class connect).
fn sock3TcpConnect(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self = try mem.read(u32, argsptr);
    const addr = (try readSock3AddrVariant(mem, argsptr + 4)) orelse {
        try writeSock3UnitResult(mem, retptr, error.InvalidArgument);
        return SUBTASK_RETURNED;
    };
    const sock = try sock3TcpSelf(ctx, self);
    const nio = ctxNetwork(ctx) catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    // The grant, then io, then the address form, as in 0.2.
    _ = nio.io() catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    p2sock.checkTcpRemoteAddress(addr) catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    // Explicitly bound (the 0.3 `bind` → `connect` transition) takes the
    // raw bound-connect composition; everything else the std connect.
    if (sock.state == .bound) {
        sock.connectFromBound(nio, addr) catch |e| {
            try writeSock3UnitResult(mem, retptr, e);
            return SUBTASK_RETURNED;
        };
    } else sock.startConnect(nio, addr) catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    sock.finishConnect() catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    try writeSock3UnitResult(mem, retptr, null);
    return SUBTASK_RETURNED;
}

/// An in-memory `ip-socket-address` variant (disc u8@0, payload@4; ipv4
/// record port u16@0 + 4 bytes; ipv6 port@0, flow u32@4, 8×u16 segments@8,
/// scope@24).
fn readSock3AddrVariant(mem: Memory, base: u32) WasiP2Error!?std.Io.net.IpAddress {
    const disc = try mem.read(u8, base);
    const pay = base + 4;
    switch (disc) {
        0 => {
            const port = try mem.read(u16, pay);
            return .{ .ip4 = .{ .port = port, .bytes = .{
                try mem.read(u8, pay + 2),
                try mem.read(u8, pay + 3),
                try mem.read(u8, pay + 4),
                try mem.read(u8, pay + 5),
            } } };
        },
        1 => {
            const port = try mem.read(u16, pay);
            const flow = try mem.read(u32, pay + 4);
            var bytes: [16]u8 = undefined;
            for (0..8) |i| {
                const seg = try mem.readElem(u16, pay + 8, @intCast(i));
                bytes[i * 2] = @intCast(seg >> 8);
                bytes[i * 2 + 1] = @truncate(seg);
            }
            return .{ .ip6 = .{ .port = port, .bytes = bytes, .flow = flow } };
        },
        else => return null,
    }
}

/// `tcp.listen` (self, retptr) → result<stream<tcp-socket>, error-code>: mint
/// the accept stream (host ACCEPT peer keyed by its shared id).
fn sock3TcpListen(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const rep = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self);
    {
        const sock = try ctxTcpSocket(ctx, rep);
        const nio = ctxNetwork(ctx) catch |e| return writeSock3Err(mem, retptr, 4, e);
        sock.listenNow(nio) catch |e| return writeSock3Err(mem, retptr, 4, e);
    }
    const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    try ctx.host_accept_streams.put(ctx.alloc, (try ctx.streams.get(pair.readable)).shared, rep);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, pair.readable);
}

/// `tcp.send` (self, data readable-stream) → future handle: the host drains
/// the guest's stream into the connected socket.
fn sock3TcpSend(caller: *Caller, self: u32, data_handle: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const rep = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self);
    const shared_id = blk: {
        const end = try ctx.streams.get(data_handle);
        if (end.kind != .stream) return WasiP2Error.InvalidHandle;
        break :blk end.shared;
    };
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    if ((try ctxTcpSocket(ctx, rep)).state != .connected) {
        // Not connected → err(invalid-state) future (official
        // sockets-tcp-send test_connected_state; mirrors receive).
        try ctx.host_result_futures.put(ctx.alloc, fut.readable, sockErrToFs3Code(error.InvalidState));
        return fut.readable;
    }
    // NOT eager: the future resolves at tx-drop / drain-error time
    // (sock3ResolveSendFuture) — the guest awaits it before writing under
    // `futures::join!`, so an eager ok would hide later drain failures
    // (official sockets-tcp-receive test_drop_read_half).
    try ctx.host_tcp_tx.put(ctx.alloc, shared_id, .{ .rep = rep, .fut = fut.readable });
    try sock3DrainParkedTcpWrite(ctx, shared_id);
    return fut.readable;
}

/// Resolve a `tcp.send` result future (ok = null / err = 0.3 error-code).
/// The send future is NOT eager — the guest usually awaits it BEFORE the
/// data stream is written+dropped (`futures::join!`), so the outcome lands
/// here at drain-error / tx-drop time: record it for a not-yet-issued read,
/// and complete an already-parked read in place (marshal + FUTURE_READ
/// event). First resolution wins (a drain error is not overwritten by the
/// ok of the subsequent drop).
fn sock3ResolveSendFuture(ctx: *WasiP2Ctx, fut_handle: u32, outcome: ?u8) WasiP2Error!void {
    const gop = try ctx.host_result_futures.getOrPut(ctx.alloc, fut_handle);
    if (gop.found_existing) return;
    gop.value_ptr.* = outcome;
    const pr = ctx.pending_reads.get(fut_handle) orelse return;
    const end = ctx.streams.get(fut_handle) catch return;
    const mem = try ctx.memory();
    if (outcome) |code| {
        const buf = try mem.sliceAt(pr.ptr, 9);
        buf[0] = 1;
        buf[4] = code;
        buf[8] = 0;
    } else {
        const buf = try mem.sliceAt(pr.ptr, 1);
        buf[0] = 0;
    }
    end.state = .done;
    end.setPendingEvent(.{ .code = .future_read, .index = fut_handle, .payload = (async_mod.ReturnCode{ .completed = 0 }).encode() });
    _ = ctx.pending_reads.remove(fut_handle);
}

test "D-444 II: sock3ResolveSendFuture — first outcome wins; no parked read = record only" {
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();

    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    // No parked read: the outcome is recorded for the later future-read...
    try sock3ResolveSendFuture(&ctx, fut.readable, 9); // connection-refused
    try std.testing.expectEqual(@as(?u8, 9), ctx.host_result_futures.get(fut.readable).?);
    try testing.expectEqual(async_mod.CopyState.idle, (try ctx.streams.get(fut.readable)).state);
    // ...and a second resolution never overwrites the first (drain-error vs
    // late-success races collapse to first-wins).
    try sock3ResolveSendFuture(&ctx, fut.readable, null);
    try testing.expectEqual(@as(?u8, 9), ctx.host_result_futures.get(fut.readable).?);
}

/// A writer parked before `tcp.send` registered the socket sink: drain now.
fn sock3DrainParkedTcpWrite(ctx: *WasiP2Ctx, shared_id: u32) WasiP2Error!void {
    const sh = try ctx.shared.get(shared_id);
    const pending = switch (sh.*) {
        .stream => |*st| st.pending orelse return,
        .future, .subtask => return,
    };
    if (pending.side != .writable) return;
    const pw = ctx.pending_writes.get(pending.waitable) orelse return;
    const role = ctx.host_tcp_tx.get(shared_id) orelse return;
    const mem = try ctx.memory();
    const bytes = try mem.sliceAt(pw.ptr, try ctx_mod.streamSpan(pw.count, pw.elem_size));
    const sock = try ctxTcpSocket(ctx, role.rep);
    const io = try ctxIo(ctx);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = sock.send(io, bytes[off..]) catch |e| {
            try sock3ResolveSendFuture(ctx, role.fut, sockErrToFs3Code(e));
            break;
        };
        if (n == 0) break;
        off += n;
    }
    const writer = try ctx.streams.get(pending.waitable);
    writer.state = .idle;
    writer.setPendingEvent(.{ .code = .stream_write, .index = pending.waitable, .payload = (async_mod.ReturnCode{ .completed = @intCast(pw.count) }).encode() });
    switch (sh.*) {
        .stream => |*st| st.pending = null,
        .future, .subtask => {},
    }
    _ = ctx.pending_writes.remove(pending.waitable);
}

/// `tcp.receive` (self, retptr) → tuple<stream<u8>, future<...>>: the host
/// supplies bytes recv'd from the connected socket.
fn sock3TcpReceive(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const rep = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self);
    const sockp = try ctxTcpSocket(ctx, rep);
    const usable = sockp.state == .connected and !sockp.rx_taken;
    const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    if (usable) {
        sockp.rx_taken = true;
        try ctx.host_tcp_rx.put(ctx.alloc, (try ctx.streams.get(pair.readable)).shared, rep);
        try ctx.host_result_futures.put(ctx.alloc, fut.readable, null);
    } else {
        // Not connected (or `receive` already taken — it is single-shot) →
        // err(invalid-state) future + an immediately-closed stream
        // (official sockets-tcp-receive test_connected_state /
        // test_multiple_receive).
        try ctx.host_result_futures.put(ctx.alloc, fut.readable, sockErrToFs3Code(error.InvalidState));
        switch ((try ctx.shared.get((try ctx.streams.get(pair.readable)).shared)).*) {
            .stream => |*st| st.dropped = true,
            else => {},
        }
    }
    try mem.write(retptr, pair.readable);
    try mem.write(retptr + 4, fut.readable);
}

fn sock3TcpLocalAddress(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3TcpSelf(ctx, self);
    const addr = sock.localAddress() catch |e| return writeSock3Err(mem, retptr, 4, e);
    try writeIpSocketAddressResult(mem, retptr, addr);
}

fn sock3TcpRemoteAddress(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3TcpSelf(ctx, self);
    const addr = sock.remoteAddress() catch |e| return writeSock3Err(mem, retptr, 4, e);
    try writeIpSocketAddressResult(mem, retptr, addr);
}

fn sock3TcpIsListening(caller: *Caller, self: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const sock = try sock3TcpSelf(ctx, self);
    return @intFromBool(sock.state == .listening);
}

fn sock3TcpFamily(caller: *Caller, self: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const sock = try sock3TcpSelf(ctx, self);
    return @backingInt(sock.family);
}

fn sock3TcpSetBacklog(caller: *Caller, self: u32, value: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3TcpSelf(ctx, self);
    if (value == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    sock.setListenBacklog(value) catch |e| return writeSock3UnitResult(mem, retptr, e);
    try writeSock3UnitResult(mem, retptr, null);
}

// -- TCP option getters/setters (stored-value model; the OS socket is lazy,
// so options are recorded with the spec's clamp-permitting semantics) --

fn writeSock3OkU8(mem: Memory, retptr: u32, v: u8) WasiP2Error!void {
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, v);
}

fn writeSock3OkU32(mem: Memory, retptr: u32, v: u32) WasiP2Error!void {
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, v);
}

fn writeSock3OkU64(mem: Memory, retptr: u32, v: u64) WasiP2Error!void {
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 8, v);
}

fn sock3TcpKaEnabledGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU8(mem, retptr, @intFromBool((try sock3TcpSelf(ctx, self)).opt_keep_alive));
}

fn sock3TcpKaEnabledSet(caller: *Caller, self: u32, value: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    (try sock3TcpSelf(ctx, self)).opt_keep_alive = value != 0;
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3TcpKaIdleGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU64(mem, retptr, (try sock3TcpSelf(ctx, self)).opt_ka_idle_ns);
}

fn sock3TcpKaIdleSet(caller: *Caller, self: u32, value_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const v: u64 = @bitCast(value_raw);
    if (v == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    // Clamp to whole seconds ≥ 1 (TCP_KEEPIDLE granularity) — read-back may
    // differ from the set value per the WIT contract.
    (try sock3TcpSelf(ctx, self)).opt_ka_idle_ns = @max(v - v % std.time.ns_per_s, std.time.ns_per_s);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3TcpKaIntervalGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU64(mem, retptr, (try sock3TcpSelf(ctx, self)).opt_ka_interval_ns);
}

fn sock3TcpKaIntervalSet(caller: *Caller, self: u32, value_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const v: u64 = @bitCast(value_raw);
    if (v == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3TcpSelf(ctx, self)).opt_ka_interval_ns = @max(v - v % std.time.ns_per_s, std.time.ns_per_s);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3TcpKaCountGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU32(mem, retptr, (try sock3TcpSelf(ctx, self)).opt_ka_count);
}

fn sock3TcpKaCountSet(caller: *Caller, self: u32, value: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    if (value == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3TcpSelf(ctx, self)).opt_ka_count = value;
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3TcpHopGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU8(mem, retptr, (try sock3TcpSelf(ctx, self)).opt_hop_limit);
}

fn sock3TcpHopSet(caller: *Caller, self: u32, value: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    if (value == 0 or value > 255) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3TcpSelf(ctx, self)).opt_hop_limit = @intCast(value);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3TcpRcvbufGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU64(mem, retptr, (try sock3TcpSelf(ctx, self)).opt_rcvbuf);
}

fn sock3TcpRcvbufSet(caller: *Caller, self: u32, value_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const v: u64 = @bitCast(value_raw);
    if (v == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3TcpSelf(ctx, self)).opt_rcvbuf = @min(v, 8 << 20); // clamp to 8 MiB
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3TcpSndbufGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU64(mem, retptr, (try sock3TcpSelf(ctx, self)).opt_sndbuf);
}

fn sock3TcpSndbufSet(caller: *Caller, self: u32, value_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const v: u64 = @bitCast(value_raw);
    if (v == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3TcpSelf(ctx, self)).opt_sndbuf = @min(v, 8 << 20);
    try writeSock3UnitResult(mem, retptr, null);
}

// -- UDP --

fn sock3UdpCreate(caller: *Caller, family: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const nio = ctxNetwork(ctx) catch |e| return writeSock3Err(mem, retptr, 4, e);
    if (family > 1) return writeSock3Err(mem, retptr, 4, error.InvalidArgument);
    const idx: u32 = @intCast(ctx.udp_sockets.items.len);
    ctx.udp_sockets.append(ctx.alloc, p2sock.UdpSocket.create(nio, @fromBackingInt(@intCast(family)))) catch return WasiP2Error.OutOfMemory;
    const handle = try ctx.resources.new(WasiP2Ctx.UDP_SOCKET3_RT, idx);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, handle);
}

fn sock3UdpSelf(ctx: *WasiP2Ctx, self: u32) WasiP2Error!*p2sock.UdpSocket {
    return ctxUdpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.UDP_SOCKET3_RT, self));
}

fn sock3UdpBind(caller: *Caller, self: u32, disc: u32, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32, p5: u32, p6: u32, p7: u32, p8: u32, p9: u32, p10: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3UdpSelf(ctx, self);
    const nio = ctxNetwork(ctx) catch |e| return writeSock3UnitResult(mem, retptr, e);
    const addr = decodeIpSocketAddress(disc, .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10 }) orelse
        return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    if (p2sock.isMulticastOrBroadcast(addr) or p2sock.isV4MappedV6(addr) or p2sock.isV4CompatibleV6(addr))
        return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    sock.bind(nio, addr) catch |e| return writeSock3UnitResult(mem, retptr, e);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3UdpConnect(caller: *Caller, self: u32, disc: u32, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32, p5: u32, p6: u32, p7: u32, p8: u32, p9: u32, p10: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3UdpSelf(ctx, self);
    const nio = ctxNetwork(ctx) catch |e| return writeSock3UnitResult(mem, retptr, e);
    const addr = decodeIpSocketAddress(disc, .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10 }) orelse
        return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    if (p2sock.isMulticastOrBroadcast(addr) or p2sock.isAnyAddr(addr) or p2sock.isV4MappedV6(addr) or
        p2sock.isV4CompatibleV6(addr) or addr.getPort() == 0)
        return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    sock.connect(nio, addr) catch |e| return writeSock3UnitResult(mem, retptr, e);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3UdpDisconnect(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3UdpSelf(ctx, self);
    sock.disconnect(try ctxIo(ctx)) catch |e| return writeSock3UnitResult(mem, retptr, e);
    try writeSock3UnitResult(mem, retptr, null);
}

/// Structural equality of two socket addresses (port + raw address bytes).
fn sock3AddrEql(a: std.Io.net.IpAddress, b: std.Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| switch (b) {
            .ip4 => |y| x.port == y.port and std.mem.eql(u8, &x.bytes, &y.bytes),
            .ip6 => false,
        },
        .ip6 => |x| switch (b) {
            .ip6 => |y| x.port == y.port and std.mem.eql(u8, &x.bytes, &y.bytes),
            .ip4 => false,
        },
    };
}

/// `[async-lower]udp.send` — spilled args: self@0, data list@4 (ptr,len),
/// remote option<ip-socket-address>@12 (disc u8@12, addr variant@16).
fn sock3UdpSend(caller: *Caller, argsptr: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const self = try mem.read(u32, argsptr);
    const data_ptr = try mem.read(u32, argsptr + 4);
    const data_len = try mem.read(u32, argsptr + 8);
    const has_remote = (try mem.read(u8, argsptr + 12)) != 0;
    const sock = try sock3UdpSelf(ctx, self);
    const nio = ctxNetwork(ctx) catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    const dest: std.Io.net.IpAddress = blk: {
        if (has_remote) {
            const a = (try readSock3AddrVariant(mem, argsptr + 16)) orelse {
                try writeSock3UnitResult(mem, retptr, error.InvalidArgument);
                return SUBTASK_RETURNED;
            };
            break :blk a;
        }
        break :blk sock.remote orelse {
            try writeSock3UnitResult(mem, retptr, error.InvalidArgument);
            return SUBTASK_RETURNED;
        };
    };
    // Pre-OS validation — an EINVAL sendto is an errnoBug PANIC in the
    // pinned stdlib, so the invalid-argument classes never reach the OS:
    // family mismatch / unspecified ip / port 0 / IPv4-mapped or -compatible,
    // and a connected socket only sends to its own remote.
    if (has_remote) {
        const fam_ok = switch (dest) {
            .ip4 => sock.family == .ipv4,
            .ip6 => sock.family == .ipv6,
        };
        const port_zero = switch (dest) {
            .ip4 => |a| a.port == 0,
            .ip6 => |a| a.port == 0,
        };
        if (!fam_ok or port_zero or p2sock.isAnyAddr(dest) or p2sock.isV4MappedV6(dest) or p2sock.isV4CompatibleV6(dest)) {
            try writeSock3UnitResult(mem, retptr, error.InvalidArgument);
            return SUBTASK_RETURNED;
        }
        if (sock.remote) |r| if (!sock3AddrEql(dest, r)) {
            try writeSock3UnitResult(mem, retptr, error.InvalidArgument);
            return SUBTASK_RETURNED;
        };
    }
    const bytes = try mem.sliceAt(data_ptr, data_len);
    sock.sendTo(nio, dest, bytes) catch |e| {
        try writeSock3UnitResult(mem, retptr, e);
        return SUBTASK_RETURNED;
    };
    try writeSock3UnitResult(mem, retptr, null);
    return SUBTASK_RETURNED;
}

/// `[async-lower]udp.receive` (self, retptr) →
/// result<tuple<list<u8>, ip-socket-address>, error-code>: ok payload@4 =
/// list (ptr,len)@4..12 + address variant@12 (disc u8@12, case record@16).
fn sock3UdpReceive(caller: *Caller, self: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const rep = try ctx.resources.rep(WasiP2Ctx.UDP_SOCKET3_RT, self);
    const sock = try ctxUdpSocket(ctx, rep);
    if (sock.socket == null) {
        // Unbound → invalid-state (official udp-receive test_not_bound).
        try writeSock3Err(mem, retptr, 4, error.InvalidState);
        return SUBTASK_RETURNED;
    }
    // Refused before parking, so an empty queue does not wait for a datagram.
    wasi_host.refuseUnwired(ctx.host) catch |e| {
        try writeSock3Err(mem, retptr, 4, e);
        return SUBTASK_RETURNED;
    };
    if (sock.readyIn() catch false) {
        try sock3UdpReceiveComplete(ctx, rep, retptr);
        return SUBTASK_RETURNED;
    }
    // No datagram queued → park as a subtask waitable (the timer pattern):
    // `pollBlockedUdpReceives` completes it at readiness. Receiving eagerly
    // here would block the whole runtime and starve the guest's own
    // sending task (official udp-receive test_receive_data joins both).
    const h = try ctx.streams.add(.{
        .kind = .subtask,
        .side = .readable,
        .elem_type = null,
        .subtask_state = .started,
    });
    try ctx.blocked_udp_receives.put(ctx.alloc, h, .{ .rep = rep, .retptr = retptr });
    return @backingInt(async_mod.SubtaskState.started) | (h << 4);
}

/// The receive proper: recvfrom into a fresh guest buffer + marshal the
/// `result<tuple<list<u8>, ip-socket-address>, _>` ok payload at `retptr`.
/// Shared by the eager (data already queued) and parked-completion paths.
fn sock3UdpReceiveComplete(ctx: *WasiP2Ctx, rep: u32, retptr: u32) WasiP2Error!void {
    const mem = try ctx.memory();
    // A check set while the receive was parked. The datagram stays queued.
    wasi_host.refuseUnwired(ctx.host) catch |e| return writeSock3Err(mem, retptr, 4, e);
    const sock = try ctxUdpSocket(ctx, rep);
    const buf_ptr = try ctx.reallocGuest(65536, 1);
    const buf = try mem.sliceAt(buf_ptr, 65536);
    const r = sock.receiveFrom(try ctxIo(ctx), buf) catch |e| {
        return writeSock3Err(mem, retptr, 4, e);
    };
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, buf_ptr);
    try mem.write(retptr + 8, @as(u32, @intCast(r.n)));
    switch (r.from) {
        .ip4 => |a| {
            try mem.write(retptr + 12, @as(u8, 0));
            try mem.write(retptr + 16, a.port);
            for (a.bytes, 0..) |b, i| try mem.write(retptr + 18 + @as(u32, @intCast(i)), b);
        },
        .ip6 => |a| {
            try mem.write(retptr + 12, @as(u8, 1));
            try mem.write(retptr + 16, a.port);
            try mem.write(retptr + 20, a.flow);
            for (0..8) |i| {
                const seg: u16 = (@as(u16, a.bytes[i * 2]) << 8) | a.bytes[i * 2 + 1];
                try mem.writeElem(retptr + 24, @intCast(i), seg);
            }
            try mem.write(retptr + 40, @as(u32, 0)); // scope-id
        },
    }
}

fn sock3UdpLocalAddress(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3UdpSelf(ctx, self);
    const addr = sock.localAddress() catch |e| return writeSock3Err(mem, retptr, 4, e);
    try writeIpSocketAddressResult(mem, retptr, addr);
}

fn sock3UdpRemoteAddress(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try sock3UdpSelf(ctx, self);
    const addr = sock.remoteAddress() catch |e| return writeSock3Err(mem, retptr, 4, e);
    try writeIpSocketAddressResult(mem, retptr, addr);
}

fn sock3UdpFamily(caller: *Caller, self: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const sock = try sock3UdpSelf(ctx, self);
    return @backingInt(sock.family);
}

fn sock3UdpHopGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU8(mem, retptr, (try sock3UdpSelf(ctx, self)).opt_hop_limit);
}

fn sock3UdpHopSet(caller: *Caller, self: u32, value: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    if (value == 0 or value > 255) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3UdpSelf(ctx, self)).opt_hop_limit = @intCast(value);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3UdpRcvbufGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU64(mem, retptr, (try sock3UdpSelf(ctx, self)).opt_rcvbuf);
}

fn sock3UdpRcvbufSet(caller: *Caller, self: u32, value_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const v: u64 = @bitCast(value_raw);
    if (v == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3UdpSelf(ctx, self)).opt_rcvbuf = @min(v, 8 << 20);
    try writeSock3UnitResult(mem, retptr, null);
}

fn sock3UdpSndbufGet(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    try writeSock3OkU64(mem, retptr, (try sock3UdpSelf(ctx, self)).opt_sndbuf);
}

fn sock3UdpSndbufSet(caller: *Caller, self: u32, value_raw: i64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const v: u64 = @bitCast(value_raw);
    if (v == 0) return writeSock3UnitResult(mem, retptr, error.InvalidArgument);
    (try sock3UdpSelf(ctx, self)).opt_sndbuf = @min(v, 8 << 20);
    try writeSock3UnitResult(mem, retptr, null);
}

/// `[async-lower]ip-name-lookup.resolve-addresses` (name ptr, len, retptr):
/// IP literals parse locally per the WIT; a name is asked of the host's
/// network check, then looked up (`p2_sockets.resolveAddresses`), and every
/// address goes to the guest. A host allocation failure writes no result.
fn sock3ResolveAddresses(caller: *Caller, name_ptr: u32, name_len: u32, retptr: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const name = try mem.sliceAt(name_ptr, name_len);
    var addrs: std.ArrayList(std.Io.net.IpAddress) = .empty;
    defer addrs.deinit(ctx.alloc);
    const resolved = blk: {
        const nio = ctxNetwork(ctx) catch |e| break :blk e;
        break :blk p2sock.resolveAddresses(nio, name, ctx.alloc, &addrs);
    };
    resolved catch |e| {
        // ip-name-lookup has its OWN error-code variant (ordinals per its
        // WIT declaration order; `other(option<string>)` = 5, none).
        const code: u8 = switch (e) {
            error.NoHostIo => return WasiP2Error.NoHostIo,
            error.OutOfMemory => return WasiP2Error.OutOfMemory,
            error.AccessDenied => 0,
            error.InvalidName => 1,
            error.NameUnresolvable => 2,
            error.TemporaryResolverFailure => 3,
            error.PermanentResolverFailure => 4,
            error.ResolverFailure, error.Canceled => 5,
        };
        try mem.write(retptr, @as(u8, 1));
        try mem.write(retptr + 4, code);
        try mem.write(retptr + 8, @as(u8, 0));
        return SUBTASK_RETURNED;
    };
    // ok: list<ip-address>; ip-address variant = disc u8@0, payload@2
    // (ipv4 4×u8 / ipv6 8×u16-le) → elem size 18 align 2.
    const n = addrs.items.len;
    const base = try ctx.reallocGuestArray(n, 18, 2);
    for (addrs.items, 0..) |a, i| {
        const elem_ptr = base + @as(u32, @intCast(i * 18));
        switch (a) {
            .ip4 => |v| {
                try mem.write(elem_ptr, @as(u8, 0));
                for (v.bytes, 0..) |b, j| try mem.write(elem_ptr + 2 + @as(u32, @intCast(j)), b);
            },
            .ip6 => |v| {
                try mem.write(elem_ptr, @as(u8, 1));
                for (0..8) |j| {
                    const seg: u16 = (@as(u16, v.bytes[j * 2]) << 8) | v.bytes[j * 2 + 1];
                    try mem.writeElem(elem_ptr + 2, @intCast(j), seg);
                }
            },
        }
    }
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, base);
    try mem.write(retptr + 8, @as(u32, @intCast(n)));
    return SUBTASK_RETURNED;
}

/// The classifier's P3 arms (ADR-0207): bind the sync-lowered
/// wasi:{filesystem,sockets,http}@0.3.0 plain funcs. Returns false for a
/// non-P3 op (the caller's exhaustive P2 switch handles it).
pub fn registerP3Arms(lk: *Linker, module: []const u8, name: []const u8, op: adapter.P2Op, ctx: *WasiP2Ctx) !bool {
    switch (op) {
        // wasi:sockets@0.3.0 plain funcs (sync-lowered by wit-bindgen).
        .sock3_tcp_create => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpCreate, mapGuestFault),
        .sock3_tcp_bind => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, sock3TcpBind, mapGuestFault),
        .sock3_tcp_listen => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpListen, mapGuestFault),
        .sock3_tcp_send => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!u32, sock3TcpSend, mapGuestFault),
        .sock3_tcp_receive => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpReceive, mapGuestFault),
        .sock3_tcp_local_addr => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpLocalAddress, mapGuestFault),
        .sock3_tcp_remote_addr => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpRemoteAddress, mapGuestFault),
        .sock3_tcp_is_listening => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, sock3TcpIsListening, mapGuestFault),
        .sock3_tcp_family => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, sock3TcpFamily, mapGuestFault),
        .sock3_tcp_set_backlog => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, sock3TcpSetBacklog, mapGuestFault),
        .sock3_tcp_ka_enabled_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpKaEnabledGet, mapGuestFault),
        .sock3_tcp_ka_enabled_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, sock3TcpKaEnabledSet, mapGuestFault),
        .sock3_tcp_ka_idle_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpKaIdleGet, mapGuestFault),
        .sock3_tcp_ka_idle_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, sock3TcpKaIdleSet, mapGuestFault),
        .sock3_tcp_ka_interval_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpKaIntervalGet, mapGuestFault),
        .sock3_tcp_ka_interval_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, sock3TcpKaIntervalSet, mapGuestFault),
        .sock3_tcp_ka_count_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpKaCountGet, mapGuestFault),
        .sock3_tcp_ka_count_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, sock3TcpKaCountSet, mapGuestFault),
        .sock3_tcp_hop_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpHopGet, mapGuestFault),
        .sock3_tcp_hop_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, sock3TcpHopSet, mapGuestFault),
        .sock3_tcp_rcvbuf_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpRcvbufGet, mapGuestFault),
        .sock3_tcp_rcvbuf_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, sock3TcpRcvbufSet, mapGuestFault),
        .sock3_tcp_sndbuf_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3TcpSndbufGet, mapGuestFault),
        .sock3_tcp_sndbuf_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, sock3TcpSndbufSet, mapGuestFault),
        .sock3_udp_create => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpCreate, mapGuestFault),
        .sock3_udp_bind => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, sock3UdpBind, mapGuestFault),
        .sock3_udp_connect => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, sock3UdpConnect, mapGuestFault),
        .sock3_udp_disconnect => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpDisconnect, mapGuestFault),
        .sock3_udp_local_addr => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpLocalAddress, mapGuestFault),
        .sock3_udp_remote_addr => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpRemoteAddress, mapGuestFault),
        .sock3_udp_family => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, sock3UdpFamily, mapGuestFault),
        .sock3_udp_hop_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpHopGet, mapGuestFault),
        .sock3_udp_hop_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, sock3UdpHopSet, mapGuestFault),
        .sock3_udp_rcvbuf_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpRcvbufGet, mapGuestFault),
        .sock3_udp_rcvbuf_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, sock3UdpRcvbufSet, mapGuestFault),
        .sock3_udp_sndbuf_get => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, sock3UdpSndbufGet, mapGuestFault),
        .sock3_udp_sndbuf_set => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, sock3UdpSndbufSet, mapGuestFault),
        // The async-func sockets surface (connect / udp send / udp receive /
        // resolve-addresses) arrives ASYNC-lowered — sync lowers unreached.
        .sock3_tcp_connect, .sock3_udp_send, .sock3_udp_receive, .sock3_resolve_addresses => return error.UnsupportedWasiImport,
        // wasi:http@0.3.0 (component_wasi_p3_http.zig); client.send arrives
        // ASYNC-lowered, so a sync lower of it is unreached.
        .http3_fields_new, .http3_fields_from_list, .http3_fields_get, .http3_fields_has, .http3_fields_set, .http3_fields_delete, .http3_fields_get_and_delete, .http3_fields_append, .http3_fields_copy_all, .http3_fields_clone, .http3_request_new, .http3_request_get_method, .http3_request_set_method, .http3_request_get_pwq, .http3_request_set_pwq, .http3_request_get_scheme, .http3_request_set_scheme, .http3_request_get_authority, .http3_request_set_authority, .http3_request_get_options, .http3_request_get_headers, .http3_response_new, .http3_response_get_status, .http3_response_set_status, .http3_response_get_headers, .http3_reqopts_new, .http3_reqopts_connect_get, .http3_reqopts_connect_set, .http3_reqopts_first_byte_get, .http3_reqopts_first_byte_set, .http3_reqopts_between_bytes_get, .http3_reqopts_between_bytes_set, .http3_reqopts_clone, .http3_request_consume_body, .http3_response_consume_body, .http3_client_send => try http3_host.defineHttp3Op(lk, module, name, op, ctx),
        // wasi:filesystem@0.3.0 plain funcs (sync-lowered by wit-bindgen).
        .fs3_read_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, i64, u32) WasiP2Error!void, fs3ReadViaStream, mapGuestFault),
        .fs3_write_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, i64) WasiP2Error!u32, fs3WriteViaStream, mapGuestFault),
        .fs3_append_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!u32, fs3AppendViaStream, mapGuestFault),
        .fs3_read_directory => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, fs3ReadDirectory, mapGuestFault),
        // The fs3 async-func surface arrives ASYNC-lowered (defineAsyncLoweredOp);
        // a sync lower of it is unreached by the conformance corpus — fail loudly.
        .fs3_stat, .fs3_stat_at, .fs3_get_type, .fs3_get_flags, .fs3_set_times, .fs3_set_times_at, .fs3_set_size, .fs3_advise, .fs3_sync, .fs3_sync_data, .fs3_open_at, .fs3_create_directory_at, .fs3_remove_directory_at, .fs3_unlink_file_at, .fs3_readlink_at, .fs3_rename_at, .fs3_symlink_at, .fs3_link_at, .fs3_is_same_object, .fs3_metadata_hash, .fs3_metadata_hash_at => return error.UnsupportedWasiImport,
        // Every non-P3 op belongs to the facade classifier; listing the
        // tags (not `else`) keeps this switch compile-time exhaustive too.
        .cli_get_stdout, .cli_get_stderr, .cli_get_stdin, .cli_stdout_write_via_stream, .cli_stderr_write_via_stream, .cli_stdin_read_via_stream, .out_stream_write, .out_stream_blocking_write_and_flush, .out_stream_blocking_flush, .out_stream_drop, .in_stream_read, .in_stream_blocking_read, .in_stream_drop, .cli_exit, .cli_exit_with_code, .clocks_wall_now, .clocks_monotonic_now, .clocks_system_now, .clocks_system_get_resolution, .clocks_monotonic_get_resolution, .clocks_wall_resolution, .clocks_wait_until, .clocks_wait_for, .random_get_bytes, .fs_descriptor_read, .fs_descriptor_write, .fs_descriptor_open_at, .fs_descriptor_sync, .fs_descriptor_stat, .fs_descriptor_get_type, .fs_descriptor_drop, .fs_get_directories, .poll_pollable_ready, .poll_pollable_block, .poll_poll, .in_stream_subscribe, .out_stream_subscribe, .clocks_subscribe_instant, .clocks_subscribe_duration, .cli_get_environment, .cli_get_arguments, .cli_initial_cwd, .cli_get_terminal_stdin, .cli_get_terminal_stdout, .cli_get_terminal_stderr, .out_stream_check_write, .random_get_u64, .random_insecure_get_bytes, .random_insecure_get_u64, .random_insecure_seed, .fs_descriptor_stat_at, .fs_descriptor_create_directory_at, .fs_descriptor_link_at, .fs_descriptor_readlink_at, .fs_descriptor_remove_directory_at, .fs_descriptor_rename_at, .fs_descriptor_symlink_at, .fs_descriptor_sync_data, .fs_descriptor_unlink_file_at, .fs_descriptor_read_directory, .fs_dir_entry_stream_read, .fs_dir_entry_stream_drop, .io_resource_drop, .fs_read_via_stream, .fs_write_via_stream, .fs_append_via_stream, .fs_stub_get_flags, .fs_filesystem_error_code, .fs_descriptor_metadata_hash, .fs_descriptor_metadata_hash_at, .sock_instance_network, .sock_create_tcp, .sock_tcp_start_bind, .sock_tcp_finish_bind, .sock_tcp_start_connect, .sock_tcp_finish_connect, .sock_tcp_subscribe, .sock_tcp_shutdown, .sock_tcp_is_listening, .sock_tcp_drop, .sock_tcp_start_listen, .sock_tcp_finish_listen, .sock_tcp_accept, .sock_tcp_local_address, .sock_tcp_remote_address, .sock_tcp_set_backlog, .sock_stub_unit2, .sock_stub_unit3i, .sock_stub_unit3l, .sock_stub_unit15, .sock_stub_val1, .sock_stub_val4, .sock_stub_val8, .sock_stub_val15_4, .sock_stub_resolve, .sock_stub_recv, .sock_stub_send, .sock_stub_subscribe, .http2_fields_from_list, .http2_fields_set, .http2_fields_delete, .http2_fields_append, .http2_outgoing_request_new, .http2_outgoing_request_body, .http2_reqopts_connect_set, .http2_reqopts_first_byte_set, .http2_reqopts_between_bytes_set, .http2_outgoing_body_write, .http2_outgoing_body_finish, .http2_handle, .http2_future_subscribe, .http2_future_response_get, .http2_incoming_response_consume, .http2_incoming_body_stream, .http2_incoming_body_finish, .http2_future_trailers_get, .http2_http_error_code => return false,
    }
    return true;
}

test "0.3 append-via-stream: two append sinks on one file each write at the end the other left" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "abc" });
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    const dirfd = try host.addPreopen(tmp.dir.handle, "/w");
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();

    // A module exporting one page of memory and a bump cabi_realloc stands in
    // for the guest's.
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x01\x09\x01\x60\x04\x7f\x7f\x7f\x7f\x01\x7f\x03\x02\x01\x00\x05\x03\x01\x00\x01\x06\x07\x01\x7f\x01\x41\x80\x08\x0b\x07\x19\x02\x06memory\x02\x00\x0ccabi_realloc\x00\x00\x0a\x0d\x01\x0b\x00\x23\x00\x23\x00\x20\x03j\x24\x00\x0b");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    ctx.realloc_instance = &inst;
    const bytes = (try ctx.memory()).slice();

    @memcpy(bytes[0..7], "log.txt");
    try testing.expectEqual(wasi_p1.Errno.success, wasi_fd.pathOpen(&host, bytes, dirfd, 0, 0, 7, 0, wasi_p1.RIGHTS_FD_WRITE | wasi_p1.RIGHTS_FD_SEEK | wasi_p1.RIGHTS_FD_FILESTAT_GET, 0, 0, 8));
    const desc = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, std.mem.readInt(u32, bytes[8..12], .little));
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    // Both sinks register while the file holds "abc".
    var guest_ends: [2]u32 = undefined;
    for (&guest_ends) |*w| {
        const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
        _ = try fs3AppendViaStream(&caller, desc, pair.readable);
        w.* = pair.writable;
    }

    var abc: ctx_mod.AsyncBuiltinCtx = .{ .ctx = &ctx, .type_index = 0 };
    var copy_caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &abc };
    @memcpy(bytes[16..18], "XY");
    _ = try ctx_mod.p2StreamFutureCopy(&copy_caller, guest_ends[0], 16, 1);
    _ = try ctx_mod.p2StreamFutureCopy(&copy_caller, guest_ends[1], 17, 1);
    const got = try tmp.dir.readFileAlloc(io, "log.txt", testing.allocator, .limited(16));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("abcXY", got);
}

test "0.3 append-via-stream: a write parked before the sink registers lands at the file's end" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "abc" });
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    const dirfd = try host.addPreopen(tmp.dir.handle, "/w");
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x01\x09\x01\x60\x04\x7f\x7f\x7f\x7f\x01\x7f\x03\x02\x01\x00\x05\x03\x01\x00\x01\x06\x07\x01\x7f\x01\x41\x80\x08\x0b\x07\x19\x02\x06memory\x02\x00\x0ccabi_realloc\x00\x00\x0a\x0d\x01\x0b\x00\x23\x00\x23\x00\x20\x03j\x24\x00\x0b");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    ctx.realloc_instance = &inst;
    const bytes = (try ctx.memory()).slice();

    @memcpy(bytes[0..7], "log.txt");
    try testing.expectEqual(wasi_p1.Errno.success, wasi_fd.pathOpen(&host, bytes, dirfd, 0, 0, 7, 0, wasi_p1.RIGHTS_FD_WRITE | wasi_p1.RIGHTS_FD_SEEK | wasi_p1.RIGHTS_FD_FILESTAT_GET, 0, 0, 8));
    const desc = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, std.mem.readInt(u32, bytes[8..12], .little));
    const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);

    var abc: ctx_mod.AsyncBuiltinCtx = .{ .ctx = &ctx, .type_index = 0 };
    var copy_caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &abc };
    bytes[16] = 'X';
    try testing.expectEqual((async_mod.ReturnCode{ .blocked = {} }).encode(), try ctx_mod.p2StreamFutureCopy(&copy_caller, pair.writable, 16, 1));
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    _ = try fs3AppendViaStream(&caller, desc, pair.readable);
    const got = try tmp.dir.readFileAlloc(io, "log.txt", testing.allocator, .limited(16));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("abcX", got);
}

test "0.3 open-at: a path whose symlink leads above the preopen is refused" {
    // The 0.3 entries the guest reaches: symlink-at plants `up -> .` (inside
    // the preopen, so allowed), and open-at of `up/../outside.txt` is
    // err(not-permitted), since `..` from the root `up` names leaves the
    // preopen. Skipped where the host denies unprivileged symlink creation
    // (Windows without Developer Mode).
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try tmp.dir.createDir(io, "pre", std.Io.File.Permissions.default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "OUTSIDE" });
    var pre = try tmp.dir.openDir(io, "pre", .{ .iterate = true });
    defer pre.close(io);
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    const dirfd = try host.addPreopen(pre.handle, "/");
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x01\x09\x01\x60\x04\x7f\x7f\x7f\x7f\x01\x7f\x03\x02\x01\x00\x05\x03\x01\x00\x01\x06\x07\x01\x7f\x01\x41\x80\x08\x0b\x07\x19\x02\x06memory\x02\x00\x0ccabi_realloc\x00\x00\x0a\x0d\x01\x0b\x00\x23\x00\x23\x00\x20\x03j\x24\x00\x0b");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    ctx.realloc_instance = &inst;
    const bytes = (try ctx.memory()).slice();
    const desc = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, dirfd);
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };

    // Strings at 0x100 / 0x110 / 0x120; args records at 0x200; results at 0x300.
    @memcpy(bytes[0x100..][0..1], ".");
    @memcpy(bytes[0x110..][0..2], "up");
    @memcpy(bytes[0x120..][0..17], "up/../outside.txt");
    // symlink-at: self@0, old-path@4(8), new-path@12(8).
    std.mem.writeInt(u32, bytes[0x200..][0..4], desc, .little);
    std.mem.writeInt(u32, bytes[0x204..][0..4], 0x100, .little);
    std.mem.writeInt(u32, bytes[0x208..][0..4], 1, .little);
    std.mem.writeInt(u32, bytes[0x20c..][0..4], 0x110, .little);
    std.mem.writeInt(u32, bytes[0x210..][0..4], 2, .little);
    _ = try fs3SymlinkAt(&caller, 0x200, 0x300);
    if (@import("builtin").os.tag == .windows and bytes[0x300] != 0 and bytes[0x304] == errnoToFs3ErrorCode(.acces))
        return @import("../test_support/skip.zig").phaseEnd(.win64);
    try testing.expectEqual(@as(u8, 0), bytes[0x300]);

    // open-at: self@0, path-flags@4, path@8(8), open-flags@16, flags@17.
    @memset(bytes[0x200..0x220], 0);
    std.mem.writeInt(u32, bytes[0x200..][0..4], desc, .little);
    std.mem.writeInt(u32, bytes[0x208..][0..4], 0x120, .little);
    std.mem.writeInt(u32, bytes[0x20c..][0..4], 17, .little);
    bytes[0x211] = 1; // read
    _ = try fs3OpenAt(&caller, 0x200, 0x300);
    try testing.expectEqual(@as(u8, 1), bytes[0x300]);
    try testing.expectEqual(errnoToFs3ErrorCode(.notcapable), bytes[0x304]);
}

test "without the network grant, each 0.3 op that reaches the network answers access-denied" {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x05\x03\x01\x00\x01\x07\x0a\x01\x06memory\x02\x00");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    const mem = try ctx.memory();
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };

    try sock3TcpCreate(&caller, 0, 32);
    try sock3UdpCreate(&caller, 0, 48);
    // The sockets the other ops need are created under a grant, then it is revoked.
    host.allow_network = true;
    try sock3TcpCreate(&caller, 0, 0);
    const tcp = try mem.read(u32, 4);
    try sock3UdpCreate(&caller, 0, 0);
    const udp = try mem.read(u32, 4);
    host.allow_network = false;
    // 127.0.0.1:9 flat (p0 = port, p1..p4 = octets); one 16-byte result slot per op.
    try sock3TcpBind(&caller, tcp, 0, 9, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 64);
    try sock3TcpListen(&caller, tcp, 80);
    try sock3UdpBind(&caller, udp, 0, 9, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 96);
    try sock3UdpConnect(&caller, udp, 0, 9, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 112);
    // Spilled connect args: self@0, ip-socket-address variant@4 (port@8, octets@10).
    try mem.write(@as(u32, 512), tcp);
    try mem.write(@as(u32, 520), @as(u16, 9));
    for ([_]u8{ 127, 0, 0, 1 }, 0..) |b, i| try mem.write(@as(u32, @intCast(522 + i)), b);
    _ = try sock3TcpConnect(&caller, 512, 128);
    // Spilled send args: self@0, data ptr@4, len@8, no remote@12.
    try mem.write(@as(u32, 576), udp);
    _ = try sock3UdpSend(&caller, 576, 144);
    @memcpy(mem.slice()[640..649], "localhost");
    _ = try sock3ResolveAddresses(&caller, 640, 9, 160);
    var r: u32 = 32;
    while (r <= 160) : (r += 16) {
        try testing.expectEqual(@as(u8, 1), try mem.read(u8, r));
        try testing.expectEqual(@as(u8, 0), try mem.read(u8, r + 4)); // access-denied
    }
    // A request sent without the grant stays denied when the grant arrives
    // before its exchange runs.
    const req_rep = try ctx.addHttpRequest(.{ .headers_rep = 0 });
    _ = try http3ClientSend(&caller, try ctx.resources.new(WasiP2Ctx.HTTP_REQUEST_RT, req_rep), 192);
    host.allow_network = true;
    _ = try pollPendingClientSends(&ctx);
    try testing.expectEqual(@as(u8, 1), try mem.read(u8, 192));
    try testing.expectEqual(@as(u8, 15), try mem.read(u8, 200)); // HTTP-request-denied

    try sock3TcpBind(&caller, tcp, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 64);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 64));
}

test "with the network grant and no Host.io, 0.3 tcp.connect, tcp.bind and resolve-addresses fail to the embedder, not the guest" {
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.allow_network = true;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x05\x03\x01\x00\x01\x07\x0a\x01\x06memory\x02\x00");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    const mem = try ctx.memory();
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };

    // [static]tcp-socket.create reads no io, so it succeeds.
    try sock3TcpCreate(&caller, 0, 0);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 0));
    const tcp = try mem.read(u32, 4);
    // Spilled connect args: self@0, ip-socket-address variant@4 (port@8, octets@10).
    try mem.write(@as(u32, 512), tcp);
    try mem.write(@as(u32, 520), @as(u16, 9));
    for ([_]u8{ 127, 0, 0, 1 }, 0..) |b, i| try mem.write(@as(u32, @intCast(522 + i)), b);
    try mem.write(@as(u32, 64), @as(u8, 0xAA));
    try testing.expectError(error.NoHostIo, sock3TcpConnect(&caller, 512, 64));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 64));
    try testing.expectError(error.NoHostIo, sock3TcpBind(&caller, tcp, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 64));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 64));
    try testing.expectEqual(p2sock.TcpState.unbound, (try sock3TcpSelf(&ctx, tcp)).state);
    @memcpy(mem.slice()[640..649], "127.0.0.1");
    try testing.expectError(error.NoHostIo, sock3ResolveAddresses(&caller, 640, 9, 64));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 64));
    // An address `wasi:sockets` calls invalid does not hide the missing io.
    try testing.expectError(error.NoHostIo, sock3CallFlat(sock3TcpBind, &caller, tcp, try std.Io.net.IpAddress.parse("224.0.0.1", 0), 64));
    try sock3WriteAddrVariant(mem, 516, try std.Io.net.IpAddress.parse("0.0.0.0", 9));
    try testing.expectError(error.NoHostIo, sock3TcpConnect(&caller, 512, 64));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 64));
    // Nor the missing grant.
    host.allow_network = false;
    _ = try sock3TcpConnect(&caller, 512, 64);
    try testing.expectEqualSlices(u8, &.{ 1, sockErrToFs3Code(error.AccessDenied) }, &.{ try mem.read(u8, 64), try mem.read(u8, 68) });
}

test "after the network grant is revoked, what was opened while it held keeps working on 0.3" {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    host.allow_network = true;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    // Two pages of memory and a `cabi_realloc` that answers 1024, for UDP receive's buffer.
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00" ++
        "\x01\x09\x01\x60\x04\x7f\x7f\x7f\x7f\x01\x7f" ++
        "\x03\x02\x01\x00" ++
        "\x05\x03\x01\x00\x02" ++
        "\x07\x19\x02\x06memory\x02\x00\x0ccabi_realloc\x00\x00" ++
        "\x0a\x07\x01\x05\x00\x41\x80\x08\x0b");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    ctx.realloc_instance = &inst;
    installP3Hooks(&ctx);
    const mem = try ctx.memory();
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    var abc: ctx_mod.AsyncBuiltinCtx = .{ .ctx = &ctx, .type_index = 0 };
    var copy_caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &abc };
    const completed = struct {
        fn n(rc: u32, want: u28) !void {
            try testing.expectEqual((async_mod.ReturnCode{ .completed = want }).encode(), rc);
        }
    }.n;

    // Under the grant: a listener on 127.0.0.1:0, a client connected to it,
    // and two bound UDP sockets.
    try sock3TcpCreate(&caller, 0, 0);
    const listener = try mem.read(u32, 4);
    try sock3TcpBind(&caller, listener, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 16);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
    const port = (try (try sock3TcpSelf(&ctx, listener)).localAddress()).getPort();
    try sock3TcpListen(&caller, listener, 32);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 32));
    const accepts = try mem.read(u32, 36);
    try sock3TcpCreate(&caller, 0, 0);
    const client = try mem.read(u32, 4);
    try mem.write(@as(u32, 512), client);
    try mem.write(@as(u32, 520), port);
    for ([_]u8{ 127, 0, 0, 1 }, 0..) |b, i| try mem.write(@as(u32, @intCast(522 + i)), b);
    _ = try sock3TcpConnect(&caller, 512, 48);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 48));
    try sock3UdpCreate(&caller, 0, 0);
    const udp_rx = try mem.read(u32, 4);
    try sock3UdpBind(&caller, udp_rx, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 64);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 64));
    const udp_port = (try (try sock3UdpSelf(&ctx, udp_rx)).localAddress()).getPort();
    try sock3UdpCreate(&caller, 0, 0);
    const udp_tx = try mem.read(u32, 4);
    try (try sock3UdpSelf(&ctx, udp_tx)).sendTo(try host.network(), .{ .ip4 = std.Io.net.Ip4Address.loopback(udp_port) }, "dgram");

    host.allow_network = false;

    // accept
    var attempts: u32 = 0;
    while (!(try (try sock3TcpSelf(&ctx, listener)).ready(p2sock.POLL_IN)) and attempts < 500) : (attempts += 1)
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    try completed(try ctx_mod.p2StreamFutureCopy(&copy_caller, accepts, 600, 1), 1);
    const accepted = try mem.read(u32, 600);
    // TCP send (client) and receive (accepted)
    const tx = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    _ = try sock3TcpSend(&caller, client, tx.readable);
    try sock3TcpReceive(&caller, accepted, 80);
    const rx = try mem.read(u32, 80);
    @memcpy(try mem.sliceAt(256, 4), "ping");
    try completed(try ctx_mod.p2StreamFutureCopy(&copy_caller, tx.writable, 256, 4), 4);
    attempts = 0;
    while (!(try (try sock3TcpSelf(&ctx, accepted)).ready(p2sock.POLL_IN)) and attempts < 500) : (attempts += 1)
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    try completed(try ctx_mod.p2StreamFutureCopy(&copy_caller, rx, 300, 16), 4);
    try testing.expectEqualStrings("ping", try mem.sliceAt(300, 4));
    // shutdown: dropping the send stream shuts the client's write half, and
    // the accepted side reads the FIN
    try ctx_mod.p2StreamFutureDrop(&copy_caller, tx.writable);
    attempts = 0;
    while (!(try (try sock3TcpSelf(&ctx, accepted)).ready(p2sock.POLL_IN)) and attempts < 500) : (attempts += 1)
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    try testing.expectEqual((async_mod.ReturnCode{ .dropped = 0 }).encode(), try ctx_mod.p2StreamFutureCopy(&copy_caller, rx, 300, 16));
    // UDP receive
    attempts = 0;
    while (!(try (try sock3UdpSelf(&ctx, udp_rx)).readyIn()) and attempts < 500) : (attempts += 1)
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    try testing.expectEqual(SUBTASK_RETURNED, try sock3UdpReceive(&caller, udp_rx, 96));
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 96));
    try testing.expectEqualStrings("dgram", try mem.sliceAt(try mem.read(u32, 100), try mem.read(u32, 104)));
}

/// The flat `ip-socket-address` (disc, p0..p10) of `addr`, the shape
/// `decodeIpSocketAddress` reads.
fn sock3FlatAddr(addr: std.Io.net.IpAddress) struct { disc: u32, p: [11]u32 } {
    var p: [11]u32 = @splat(0);
    switch (addr) {
        .ip4 => |a| {
            p[0] = a.port;
            for (a.bytes, 1..) |b, i| p[i] = b;
            return .{ .disc = 0, .p = p };
        },
        .ip6 => |a| {
            p[0] = a.port;
            p[1] = a.flow;
            for (0..8) |i| p[2 + i] = @as(u32, a.bytes[2 * i]) << 8 | a.bytes[2 * i + 1];
            return .{ .disc = 1, .p = p };
        },
    }
}

/// `sock3TcpBind`, `sock3UdpBind` or `sock3UdpConnect` with `addr` flat.
fn sock3CallFlat(f: anytype, caller: *Caller, self: u32, addr: std.Io.net.IpAddress, retptr: u32) !void {
    const a = sock3FlatAddr(addr);
    try f(caller, self, a.disc, a.p[0], a.p[1], a.p[2], a.p[3], a.p[4], a.p[5], a.p[6], a.p[7], a.p[8], a.p[9], a.p[10], retptr);
}

/// `addr` as the in-memory `ip-socket-address` variant `readSock3AddrVariant` reads.
fn sock3WriteAddrVariant(mem: Memory, base: u32, addr: std.Io.net.IpAddress) !void {
    switch (addr) {
        .ip4 => |a| {
            try mem.write(base, @as(u8, 0));
            try mem.write(base + 4, a.port);
            for (a.bytes, 0..) |b, i| try mem.write(base + 6 + @as(u32, @intCast(i)), b);
        },
        .ip6 => |a| {
            try mem.write(base, @as(u8, 1));
            try mem.write(base + 4, a.port);
            try mem.write(base + 8, a.flow);
            for (0..8) |i| try mem.write(base + 12 + 2 * @as(u32, @intCast(i)), @as(u16, a.bytes[2 * i]) << 8 | a.bytes[2 * i + 1]);
        },
    }
}

/// One row of an address-form table: whether the result at `retptr` is
/// `err(invalid-argument)`. Prints the form when not.
fn sock3ExpectInvalidArgument(mem: Memory, retptr: u32, form: []const u8, port: u16) !bool {
    const disc = try mem.read(u8, retptr);
    const code = try mem.read(u8, retptr + 4);
    if (disc == 1 and code == sockErrToFs3Code(error.InvalidArgument)) return true;
    std.debug.print("{s} port {d}: result {d}, code {d}; want err(invalid-argument)\n", .{ form, port, disc, code });
    return false;
}

const Sock3Form = struct { text: []const u8, port_zero: bool = false };
const sock3_tcp_bind_forms = [_]Sock3Form{ .{ .text = "::ffff:127.0.0.1" }, .{ .text = "::7f00:1" }, .{ .text = "224.0.0.1" }, .{ .text = "ff02::1" }, .{ .text = "255.255.255.255" } };
const sock3_tcp_remote_forms = sock3_tcp_bind_forms ++ [_]Sock3Form{ .{ .text = "0.0.0.0" }, .{ .text = "::" }, .{ .text = "127.0.0.1", .port_zero = true } };
const sock3_udp_bind_forms = [_]Sock3Form{ .{ .text = "::ffff:127.0.0.1" }, .{ .text = "::7f00:1" }, .{ .text = "224.0.0.1" }, .{ .text = "255.255.255.255" } };
const sock3_udp_remote_forms = sock3_udp_bind_forms ++ [_]Sock3Form{ .{ .text = "0.0.0.0" }, .{ .text = "::" }, .{ .text = "127.0.0.1", .port_zero = true } };

/// Runs `body` in the rig of the grant tests above, with the grant held, a
/// Threaded io, and the `cabi_realloc` UDP receive's buffer needs.
fn withSock3Rig(body: fn (*Caller, *WasiP2Ctx, Memory, std.Io) anyerror!void) !void {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    host.allow_network = true;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    // Two pages of memory and a `cabi_realloc` that answers 1024.
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00" ++
        "\x01\x09\x01\x60\x04\x7f\x7f\x7f\x7f\x01\x7f" ++
        "\x03\x02\x01\x00" ++
        "\x05\x03\x01\x00\x02" ++
        "\x07\x19\x02\x06memory\x02\x00\x0ccabi_realloc\x00\x00" ++
        "\x0a\x07\x01\x05\x00\x41\x80\x08\x0b");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    ctx.realloc_instance = &inst;
    installP3Hooks(&ctx);
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    try body(&caller, &ctx, try ctx.memory(), threaded.io());
}

/// A new 0.3 socket of `addr`'s family; `create` is `sock3TcpCreate` or `sock3UdpCreate`.
fn sock3New(create: anytype, caller: *Caller, mem: Memory, addr: std.Io.net.IpAddress) !u32 {
    try create(caller, if (addr == .ip4) 0 else 1, 0);
    try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 0));
    return mem.read(u32, 4);
}

test "0.3 tcp bind answers invalid-argument for each address form wasi:sockets calls invalid" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, _: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var all_refused = true;
            for (sock3_tcp_bind_forms) |row| {
                const addr = try std.Io.net.IpAddress.parse(row.text, 0);
                try sock3CallFlat(sock3TcpBind, caller, try sock3New(sock3TcpCreate, caller, mem, addr), addr, 16);
                if (!try sock3ExpectInvalidArgument(mem, 16, row.text, 0)) all_refused = false;
            }
            try std.testing.expect(all_refused);
            for ([_][]const u8{ "127.0.0.1", "::1" }) |form| {
                const addr = try std.Io.net.IpAddress.parse(form, 0);
                try sock3CallFlat(sock3TcpBind, caller, try sock3New(sock3TcpCreate, caller, mem, addr), addr, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            }
        }
    }.body);
}

test "0.3 tcp connect answers invalid-argument for each address form wasi:sockets calls invalid" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            // A listener per family on loopback; the forms use the IPv4 one's port.
            var ports: [2]u16 = undefined;
            for ([_][]const u8{ "127.0.0.1", "::1" }, 0..) |form, i| {
                const addr = try std.Io.net.IpAddress.parse(form, 0);
                const h = try sock3New(sock3TcpCreate, caller, mem, addr);
                try sock3CallFlat(sock3TcpBind, caller, h, addr, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
                try sock3TcpListen(caller, h, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
                ports[i] = (try (try sock3TcpSelf(ctx, h)).localAddress()).getPort();
            }
            var all_refused = true;
            for (sock3_tcp_remote_forms) |row| {
                const port: u16 = if (row.port_zero) 0 else ports[0];
                const addr = try std.Io.net.IpAddress.parse(row.text, port);
                try mem.write(@as(u32, 512), try sock3New(sock3TcpCreate, caller, mem, addr));
                try sock3WriteAddrVariant(mem, 516, addr);
                _ = try sock3TcpConnect(caller, 512, 16);
                if (!try sock3ExpectInvalidArgument(mem, 16, row.text, port)) all_refused = false;
            }
            try std.testing.expect(all_refused);
            for ([_][]const u8{ "127.0.0.1", "::1" }, 0..) |form, i| {
                const addr = try std.Io.net.IpAddress.parse(form, ports[i]);
                try mem.write(@as(u32, 512), try sock3New(sock3TcpCreate, caller, mem, addr));
                try sock3WriteAddrVariant(mem, 516, addr);
                _ = try sock3TcpConnect(caller, 512, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            }
        }
    }.body);
}

test "0.3 udp bind answers invalid-argument for each address form wasi:sockets calls invalid" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, _: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var all_refused = true;
            for (sock3_udp_bind_forms) |row| {
                const addr = try std.Io.net.IpAddress.parse(row.text, 0);
                try sock3CallFlat(sock3UdpBind, caller, try sock3New(sock3UdpCreate, caller, mem, addr), addr, 16);
                if (!try sock3ExpectInvalidArgument(mem, 16, row.text, 0)) all_refused = false;
            }
            try std.testing.expect(all_refused);
            for ([_][]const u8{ "127.0.0.1", "::1" }) |form| {
                const addr = try std.Io.net.IpAddress.parse(form, 0);
                try sock3CallFlat(sock3UdpBind, caller, try sock3New(sock3UdpCreate, caller, mem, addr), addr, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            }
        }
    }.body);
}

test "0.3 udp connect answers invalid-argument for each address form wasi:sockets calls invalid" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, _: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var all_refused = true;
            for (sock3_udp_remote_forms) |row| {
                const port: u16 = if (row.port_zero) 0 else 9;
                const addr = try std.Io.net.IpAddress.parse(row.text, port);
                try sock3CallFlat(sock3UdpConnect, caller, try sock3New(sock3UdpCreate, caller, mem, addr), addr, 16);
                if (!try sock3ExpectInvalidArgument(mem, 16, row.text, port)) all_refused = false;
            }
            try std.testing.expect(all_refused);
            for ([_][]const u8{ "127.0.0.1", "::1" }) |form| {
                const addr = try std.Io.net.IpAddress.parse(form, 9);
                try sock3CallFlat(sock3UdpConnect, caller, try sock3New(sock3UdpCreate, caller, mem, addr), addr, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            }
        }
    }.body);
}

test "0.3 udp send answers invalid-argument for each address form wasi:sockets calls invalid, and none reaches a receiver" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            // A receiver on 127.0.0.1:Q, and a sender per family: IPv6 bound to [::]:0.
            const lo4 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            const rx = try sock3New(sock3UdpCreate, caller, mem, lo4);
            try sock3CallFlat(sock3UdpBind, caller, rx, lo4, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            const q = (try (try sock3UdpSelf(ctx, rx)).localAddress()).getPort();
            const tx4 = try sock3New(sock3UdpCreate, caller, mem, lo4);
            const any6 = try std.Io.net.IpAddress.parse("::", 0);
            const tx6 = try sock3New(sock3UdpCreate, caller, mem, any6);
            try sock3CallFlat(sock3UdpBind, caller, tx6, any6, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));

            @memcpy(try mem.sliceAt(256, 3), "bad");
            @memcpy(try mem.sliceAt(260, 3), "ctl");
            var all_refused = true;
            for ([_]Sock3Form{ .{ .text = "::ffff:127.0.0.1" }, .{ .text = "::7f00:1" }, .{ .text = "0.0.0.0" }, .{ .text = "127.0.0.1", .port_zero = true } }) |row| {
                const port: u16 = if (row.port_zero) 0 else q;
                const addr = try std.Io.net.IpAddress.parse(row.text, port);
                // Spilled send args: self@0, data ptr@4, len@8, has-remote@12, remote@16.
                try mem.write(@as(u32, 512), if (addr == .ip4) tx4 else tx6);
                try mem.write(@as(u32, 516), @as(u32, 256));
                try mem.write(@as(u32, 520), @as(u32, 3));
                try mem.write(@as(u32, 524), @as(u8, 1));
                try sock3WriteAddrVariant(mem, 528, addr);
                _ = try sock3UdpSend(caller, 512, 16);
                if (!try sock3ExpectInvalidArgument(mem, 16, row.text, port)) all_refused = false;
            }
            try std.testing.expect(all_refused);

            // The control goes last: a refused datagram that got through would be read first.
            try mem.write(@as(u32, 512), tx4);
            try mem.write(@as(u32, 516), @as(u32, 260));
            try sock3WriteAddrVariant(mem, 528, try std.Io.net.IpAddress.parse("127.0.0.1", q));
            _ = try sock3UdpSend(caller, 512, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            const sock = try sock3UdpSelf(ctx, rx);
            var attempts: u32 = 0;
            while (!(try sock.readyIn())) : (attempts += 1) {
                if (attempts == 500) return error.Timeout;
                try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
            }
            var buf: [8]u8 = undefined;
            const got = try sock.receiveFrom(io, &buf);
            try std.testing.expectEqualStrings("ctl", buf[0..got.n]);
        }
    }.body);
}

/// Whether the 0.3 result at `retptr` is `err(e)`. Prints it when not.
fn sock3ExpectErr(mem: Memory, retptr: u32, e: anyerror) !void {
    const disc = try mem.read(u8, retptr);
    const code = try mem.read(u8, retptr + 4);
    if (disc == 1 and code == sockErrToFs3Code(e)) return;
    std.debug.print("result {d}, code {d}; want err({t})\n", .{ disc, code, e });
    return error.TestExpectedEqual;
}

/// A 0.3 listener on 127.0.0.1, its port and its accept stream.
fn sock3Listener(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory) !struct { handle: u32, port: u16, accepts: u32 } {
    const lo0 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const h = try sock3New(sock3TcpCreate, caller, mem, lo0);
    try sock3CallFlat(sock3TcpBind, caller, h, lo0, 16);
    try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
    try sock3TcpListen(caller, h, 16);
    try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
    return .{ .handle = h, .port = (try (try sock3TcpSelf(ctx, h)).localAddress()).getPort(), .accepts = try mem.read(u32, 20) };
}

/// Peers connected to 127.0.0.1:`port` from a host with no check, so they ask nothing.
const Sock3Peers = struct {
    plain: wasi_host.Host,
    socks: [max_peers]p2sock.TcpSocket = undefined,
    n: usize = 0,

    const max_peers = p2sock.max_refused_per_call + 2;

    fn init(io: std.Io) Sock3Peers {
        return .{ .plain = .{ .alloc = std.testing.allocator, .allow_network = true, .io = io } };
    }

    fn deinit(self: *Sock3Peers) void {
        for (self.socks[0..self.n]) |*sock| sock.deinit(self.plain.io.?);
    }

    /// Connects one more peer and answers its local port.
    fn connect(self: *Sock3Peers, port: u16) !u16 {
        const nio = try self.plain.network();
        self.socks[self.n] = p2sock.TcpSocket.create(nio, .ipv4);
        self.n += 1;
        const sock = &self.socks[self.n - 1];
        try sock.startConnect(nio, try std.Io.net.IpAddress.parse("127.0.0.1", port));
        try sock.finishConnect();
        return (try sock.localAddress()).getPort();
    }
};

fn sock3WaitReadable(sock: *p2sock.TcpSocket, io: std.Io) !void {
    var attempts: u32 = 0;
    while (!(try sock.ready(p2sock.POLL_IN))) : (attempts += 1) {
        if (attempts == 1000) return error.Timeout;
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
}

/// The remote port of the 0.3 socket whose handle the accept stream wrote at `at`.
fn sock3AcceptedPort(ctx: *WasiP2Ctx, mem: Memory, at: u32) !u16 {
    return (try (try sock3TcpSelf(ctx, try mem.read(u32, at))).remoteAddress()).getPort();
}

test "with a network check set, 0.3 bind and listen it refuses answer access-denied, and the socket keeps its state" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            const lo0 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .tcp_bind }} };
            ctx.host.network_check = policy.check();
            const a = try sock3New(sock3TcpCreate, caller, mem, lo0);
            try sock3CallFlat(sock3TcpBind, caller, a, lo0, 16);
            try sock3ExpectErr(mem, 16, error.AccessDenied);
            try std.testing.expectEqual(p2sock.TcpState.unbound, (try sock3TcpSelf(ctx, a)).state);
            try policy.expectCalls(&.{.{ .use = .tcp_bind, .text = "127.0.0.1" }});

            // listen on a bound socket asks with the port bind resolved.
            policy = .{ .refuse = &.{.{ .use = .tcp_listen }} };
            const b = try sock3New(sock3TcpCreate, caller, mem, lo0);
            try sock3CallFlat(sock3TcpBind, caller, b, lo0, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            try sock3TcpListen(caller, b, 16);
            try sock3ExpectErr(mem, 16, error.AccessDenied);
            const sock = try sock3TcpSelf(ctx, b);
            try std.testing.expectEqual(p2sock.TcpState.bound, sock.state);
            const port = (try sock.localAddress()).getPort();
            try policy.expectCalls(&.{ .{ .use = .tcp_bind, .text = "127.0.0.1" }, .{ .use = .tcp_listen, .text = "127.0.0.1", .port = port } });
            try p2sock.expectNotListening(io, try std.Io.net.IpAddress.parse("127.0.0.1", port));
        }
    }.body);
}

test "with a network check set, a 0.3 listen on an unbound socket asks tcp_bind and tcp_listen with the wildcard before any OS call" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            const lo0 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            var policy: wasi_host.TestPolicy = .{};
            ctx.host.network_check = policy.check();
            const want = [_]wasi_host.TestPolicy.Want{ .{ .use = .tcp_bind, .text = "0.0.0.0" }, .{ .use = .tcp_listen, .text = "0.0.0.0" } };
            const ok = try sock3New(sock3TcpCreate, caller, mem, lo0);
            try sock3TcpListen(caller, ok, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            try policy.expectCalls(&want);

            for ([_]wasi_host.NetworkUse{ .tcp_bind, .tcp_listen }, 1..) |use, n| {
                policy = .{ .refuse = &.{.{ .use = use }} };
                const h = try sock3New(sock3TcpCreate, caller, mem, lo0);
                try sock3TcpListen(caller, h, 16);
                try sock3ExpectErr(mem, 16, error.AccessDenied);
                try std.testing.expectEqual(p2sock.TcpState.unbound, (try sock3TcpSelf(ctx, h)).state);
                try sock3TcpLocalAddress(caller, h, 32);
                try sock3ExpectErr(mem, 32, error.InvalidState);
                try policy.expectCalls(want[0..n]);
            }
        }
    }.body);
}

test "with a network check set, a 0.3 connect from a bound socket it refuses leaves the socket bound, and a later allowed one connects from the same port" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            // The listener is the host's own, so it asks nothing.
            var plain: wasi_host.Host = .{ .alloc = std.testing.allocator, .allow_network = true, .io = io };
            const pnio = try plain.network();
            var listener = p2sock.TcpSocket.create(pnio, .ipv4);
            defer listener.deinit(io);
            try listener.startBind(pnio, try std.Io.net.IpAddress.parse("127.0.0.1", 0));
            try listener.finishBind();
            try listener.startListen(pnio);
            try listener.finishListen();
            const target = try listener.localAddress();

            var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .tcp_connect }} };
            ctx.host.network_check = policy.check();
            const lo0 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            const h = try sock3New(sock3TcpCreate, caller, mem, lo0);
            try sock3CallFlat(sock3TcpBind, caller, h, lo0, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            const sock = try sock3TcpSelf(ctx, h);
            const local = (try sock.localAddress()).getPort();
            try mem.write(@as(u32, 512), h);
            try sock3WriteAddrVariant(mem, 516, target);
            _ = try sock3TcpConnect(caller, 512, 16);
            try sock3ExpectErr(mem, 16, error.AccessDenied);
            try std.testing.expectEqual(p2sock.TcpState.bound, sock.state);
            try std.testing.expect(!try listener.ready(p2sock.POLL_IN));
            try policy.expectCalls(&.{ .{ .use = .tcp_bind, .text = "127.0.0.1" }, .{ .use = .tcp_connect, .text = "127.0.0.1", .port = target.getPort() } });

            policy.refuse = &.{};
            _ = try sock3TcpConnect(caller, 512, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            try sock3WaitReadable(&listener, io);
            var accepted = try listener.accept(io, &plain);
            defer accepted.deinit(io);
            try std.testing.expectEqual(local, (try accepted.remoteAddress()).getPort());
        }
    }.body);
}

test "with a network check set, a 0.3 accept stream drops the peers it refuses, read at once or parked" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            var abc: ctx_mod.AsyncBuiltinCtx = .{ .ctx = ctx, .type_index = 0 };
            var copy_caller: Caller = .{ .rt = caller.rt, .host_data = &abc };
            const l = try sock3Listener(caller, ctx, mem);
            var peers: Sock3Peers = .init(io);
            defer peers.deinit();
            var rules: [2]wasi_host.TestPolicy.Rule = undefined;
            var policy: wasi_host.TestPolicy = .{ .refuse = rules[0..1] };
            ctx.host.network_check = policy.check();

            // Read at once: A refused, B allowed, one element.
            rules[0] = .{ .use = .tcp_accept, .port = try peers.connect(l.port) };
            const b = try peers.connect(l.port);
            try sock3WaitReadable(try sock3TcpSelf(ctx, l.handle), io);
            try std.testing.expectEqual((async_mod.ReturnCode{ .completed = 1 }).encode(), try ctx_mod.p2StreamFutureCopy(&copy_caller, l.accepts, 600, 4));
            try std.testing.expectEqual(b, try sock3AcceptedPort(ctx, mem, 600));

            // Parked first, then A and B connect: completes with B alone.
            try std.testing.expectEqual((async_mod.ReturnCode{ .blocked = {} }).encode(), try ctx_mod.p2StreamFutureCopy(&copy_caller, l.accepts, 600, 4));
            rules[1] = .{ .use = .tcp_accept, .port = try peers.connect(l.port) };
            policy.refuse = &rules;
            const b2 = try peers.connect(l.port);
            try sock3WaitReadable(try sock3TcpSelf(ctx, l.handle), io);
            _ = try ctx.pollBlockedSockets();
            const ev = (try ctx.streams.get(l.accepts)).takePendingEvent().?;
            try std.testing.expectEqual((async_mod.ReturnCode{ .completed = 1 }).encode(), ev.payload);
            try std.testing.expectEqual(b2, try sock3AcceptedPort(ctx, mem, 600));
        }
    }.body);
}

test "with a network check set, a parked 0.3 accept stays parked past max_refused_per_call refused peers, and the next round delivers the allowed one" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            var abc: ctx_mod.AsyncBuiltinCtx = .{ .ctx = ctx, .type_index = 0 };
            var copy_caller: Caller = .{ .rt = caller.rt, .host_data = &abc };
            const l = try sock3Listener(caller, ctx, mem);
            try std.testing.expectEqual((async_mod.ReturnCode{ .blocked = {} }).encode(), try ctx_mod.p2StreamFutureCopy(&copy_caller, l.accepts, 600, 4));

            var peers: Sock3Peers = .init(io);
            defer peers.deinit();
            var rules: [p2sock.max_refused_per_call + 1]wasi_host.TestPolicy.Rule = undefined;
            for (&rules) |*r| r.* = .{ .use = .tcp_accept, .port = try peers.connect(l.port) };
            const allowed = try peers.connect(l.port);
            var policy: wasi_host.TestPolicy = .{ .refuse = &rules };
            ctx.host.network_check = policy.check();

            try sock3WaitReadable(try sock3TcpSelf(ctx, l.handle), io);
            _ = try ctx.pollBlockedSockets();
            try std.testing.expect((try ctx.streams.get(l.accepts)).takePendingEvent() == null);
            try std.testing.expectEqual(@as(usize, p2sock.max_refused_per_call), policy.count);
            _ = try ctx.pollBlockedSockets();
            const ev = (try ctx.streams.get(l.accepts)).takePendingEvent().?;
            try std.testing.expectEqual((async_mod.ReturnCode{ .completed = 1 }).encode(), ev.payload);
            try std.testing.expectEqual(allowed, try sock3AcceptedPort(ctx, mem, 600));
        }
    }.body);
}

test "while a network check is set, 0.3 UDP is refused, even when the check would allow it" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            const lo0 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            const rx = try sock3New(sock3UdpCreate, caller, mem, lo0);
            try sock3CallFlat(sock3UdpBind, caller, rx, lo0, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            const rx_sock = try sock3UdpSelf(ctx, rx);
            const q = (try rx_sock.localAddress()).getPort();
            var policy: wasi_host.TestPolicy = .{};
            // An empty queue is refused at once, not parked until a datagram arrives.
            ctx.host.network_check = policy.check();
            try std.testing.expectEqual(SUBTASK_RETURNED, try sock3UdpReceive(caller, rx, 96));
            try sock3ExpectErr(mem, 96, error.AccessDenied);
            try std.testing.expectEqual(@as(u32, 0), ctx.blocked_udp_receives.count());
            // A receive parked before the check is set is refused when it
            // completes, and the datagram stays queued.
            ctx.host.network_check = null;
            const parked = try sock3UdpReceive(caller, rx, 200);
            try std.testing.expect(parked != SUBTASK_RETURNED);
            ctx.host.network_check = policy.check();
            var plain: wasi_host.Host = .{ .alloc = std.testing.allocator, .allow_network = true, .io = io };
            var tx = p2sock.UdpSocket.create(try plain.network(), .ipv4);
            defer tx.deinit(io);
            try tx.sendTo(try plain.network(), try std.Io.net.IpAddress.parse("127.0.0.1", q), "dgram");
            var attempts: u32 = 0;
            while (!(try rx_sock.readyIn())) : (attempts += 1) {
                if (attempts == 1000) return error.Timeout;
                try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
            }
            try std.testing.expect(try ctx.pollBlockedUdpReceives());
            const ev = (try ctx.streams.get(parked >> 4)).takePendingEvent().?;
            try std.testing.expectEqual(@as(u32, @backingInt(async_mod.SubtaskState.returned)), ev.payload);
            try sock3ExpectErr(mem, 200, error.AccessDenied);
            try std.testing.expect(try rx_sock.readyIn());
            ctx.host.network_check = null;
            @memcpy(try mem.sliceAt(256, 3), "out");

            for ([_]?wasi_host.NetworkCheck{ policy.check(), null }) |check| {
                ctx.host.network_check = check;
                const want_err: ?anyerror = if (check == null) null else error.AccessDenied;
                const u = try sock3New(sock3UdpCreate, caller, mem, lo0);
                try sock3CallFlat(sock3UdpBind, caller, u, lo0, 32);
                const c = try sock3New(sock3UdpCreate, caller, mem, lo0);
                try sock3CallFlat(sock3UdpConnect, caller, c, try std.Io.net.IpAddress.parse("127.0.0.1", q), 48);
                // Spilled send args: self@0, data ptr@4, len@8, has-remote@12, remote@16.
                try mem.write(@as(u32, 512), try sock3New(sock3UdpCreate, caller, mem, lo0));
                try mem.write(@as(u32, 516), @as(u32, 256));
                try mem.write(@as(u32, 520), @as(u32, 3));
                try mem.write(@as(u32, 524), @as(u8, 1));
                try sock3WriteAddrVariant(mem, 528, try std.Io.net.IpAddress.parse("127.0.0.1", 9));
                _ = try sock3UdpSend(caller, 512, 64);
                try std.testing.expectEqual(SUBTASK_RETURNED, try sock3UdpReceive(caller, rx, 96));
                // The refused receive left the datagram queued for the allowed one.
                if (want_err == null) try std.testing.expectEqualStrings("dgram", try mem.sliceAt(try mem.read(u32, 100), try mem.read(u32, 104)));
                for ([_]u32{ 32, 48, 64, 96 }) |r| {
                    if (want_err) |e| try sock3ExpectErr(mem, r, e) else try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, r));
                }
            }
            try std.testing.expectEqual(@as(usize, 0), policy.count);
        }
    }.body);
}

/// Writes `name` at 2048 and runs 0.3 resolve-addresses into the result at 160.
fn sock3Resolve(caller: *Caller, mem: Memory, name: []const u8) !void {
    @memcpy(try mem.sliceAt(2048, @intCast(name.len)), name);
    try std.testing.expectEqual(SUBTASK_RETURNED, try sock3ResolveAddresses(caller, 2048, @intCast(name.len), 160));
}

/// Fails unless the lookup at 160 answered err with ip-name-lookup's `code`
/// (access-denied = 0, invalid-argument = 1).
fn sock3ExpectLookupErr(mem: Memory, code: u8) !void {
    const disc = try mem.read(u8, 160);
    const got = try mem.read(u8, 164);
    if (disc == 1 and got == code) return;
    std.debug.print("result {d}, code {d}; want err({d})\n", .{ disc, got, code });
    return error.TestExpectedEqual;
}

/// The address count of the ok lookup at 160.
fn sock3LookupCount(mem: Memory) !u32 {
    const disc = try mem.read(u8, 160);
    if (disc != 0) {
        std.debug.print("result {d}, code {d}; want ok\n", .{ disc, try mem.read(u8, 164) });
        return error.TestExpectedEqual;
    }
    return mem.read(u32, 168);
}

test "with a network check set, 0.3 resolve-addresses asks name_lookup with the name, and a name it refuses answers access-denied without a query" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            // A query of `.invalid` answers name-unresolvable, never access-denied.
            // `2130706433` is a name to `IpAddress.parse`, which a resolver may read as an address.
            for ([_][]const u8{ "localhost", "zwasm-gamma.invalid", "2130706433" }) |name| {
                var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .name_lookup }} };
                ctx.host.network_check = policy.check();
                try sock3Resolve(caller, mem, name);
                try sock3ExpectLookupErr(mem, 0);
                try policy.expectCalls(&.{.{ .use = .name_lookup, .text = name }});
            }
        }
    }.body);
}

test "0.3 resolve-addresses gives the guest all of a name's 33 addresses (#814)" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            const fake: p2sock.TestLookup = .init(io, 33);
            ctx.host.io = fake.io();
            defer ctx.host.io = io;
            try sock3Resolve(caller, mem, "many.test");
            try std.testing.expectEqual(@as(u32, 33), try sock3LookupCount(mem));
            const base = try mem.read(u32, 164);
            for (0..33) |i| {
                const elem: u32 = base + @as(u32, @intCast(i * 18));
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, elem));
                try std.testing.expectEqualSlices(u8, &p2sock.TestLookup.nth(@intCast(i)).ip4.bytes, try mem.sliceAt(elem + 2, 4));
            }
        }
    }.body);
}

test "0.3 resolve-addresses, out of host memory mid-answer, writes no result and has drained the lookup (#814)" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, io: std.Io) anyerror!void {
            const fake: p2sock.TestLookup = .init(io, 40);
            ctx.host.io = fake.io();
            defer ctx.host.io = io;
            const saved = ctx.alloc;
            defer ctx.alloc = saved;
            // The first append allocates; growing the list cannot remap and fails to allocate.
            var failing: std.testing.FailingAllocator = .init(saved, .{ .fail_index = 1, .resize_fail_index = 0 });
            ctx.alloc = failing.allocator();
            @memset(try mem.sliceAt(160, 12), 0xAA);
            @memcpy(try mem.sliceAt(2048, 9), "many.test");
            try std.testing.expectError(WasiP2Error.OutOfMemory, sock3ResolveAddresses(caller, 2048, 9, 160));
            try std.testing.expect(failing.has_induced_failure);
            for (try mem.sliceAt(160, 12)) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
            try std.testing.expect(p2sock.TestLookup.done.isSet());
        }
    }.body);
}

test "with a network check that refuses every name, 0.3 resolve-addresses answers an IP literal without asking" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .name_lookup }} };
            ctx.host.network_check = policy.check();
            for ([_][]const u8{ "127.0.0.1", "::1" }, [_]u8{ 0, 1 }) |name, family| {
                try sock3Resolve(caller, mem, name);
                try std.testing.expectEqual(@as(u32, 1), try sock3LookupCount(mem));
                try std.testing.expectEqual(family, try mem.read(u8, try mem.read(u32, 164)));
            }
            try policy.expectCalls(&.{});
        }
    }.body);
}

test "with a network check set, 0.3 resolve-addresses answers invalid-argument for a name it cannot look up, without asking" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var policy: wasi_host.TestPolicy = .{};
            ctx.host.network_check = policy.check();
            // Four 63-byte labels: valid but for the length, 255 bytes.
            var long: [255]u8 = @splat('a');
            for ([_]usize{ 63, 127, 191 }) |i| long[i] = '.';
            for ([_][]const u8{ "a..b", &long }) |name| {
                try sock3Resolve(caller, mem, name);
                try sock3ExpectLookupErr(mem, 1);
            }
            try policy.expectCalls(&.{});
        }
    }.body);
}

test "with a network check set, the name 0.3 resolve-addresses hands it is a host copy, not guest memory" {
    try withSock3Rig(struct {
        const Probe = struct {
            guest: []const u8,
            asked: usize = 0,
            in_guest: bool = false,
            fn decide(c: ?*anyopaque, _: wasi_host.NetworkUse, target: wasi_host.NetworkTarget) bool {
                const self: *@This() = @ptrCast(@alignCast(c.?));
                const at = @intFromPtr(target.name.ptr);
                const lo = @intFromPtr(self.guest.ptr);
                self.asked += 1;
                self.in_guest = at >= lo and at < lo + self.guest.len;
                return false;
            }
        };
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var probe: Probe = .{ .guest = mem.slice() };
            ctx.host.network_check = .{ .ctx = &probe, .func = Probe.decide };
            try sock3Resolve(caller, mem, "localhost");
            try sock3ExpectLookupErr(mem, 0);
            try std.testing.expectEqual(@as(usize, 1), probe.asked);
            try std.testing.expect(!probe.in_guest);
        }
    }.body);
}

test "with a network check that allows it, 0.3 resolve-addresses looks localhost up" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            var policy: wasi_host.TestPolicy = .{};
            ctx.host.network_check = policy.check();
            try sock3Resolve(caller, mem, "localhost");
            try std.testing.expect(try sock3LookupCount(mem) >= 1);
            try policy.expectCalls(&.{.{ .use = .name_lookup, .text = "localhost" }});
        }
    }.body);
}

test "with a network check set, 0.3 resolve-addresses asks with the name lower-cased, without a trailing dot" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            for ([_][]const u8{ "LOCALHOST", "Localhost." }) |name| {
                var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .name_lookup }} };
                ctx.host.network_check = policy.check();
                try sock3Resolve(caller, mem, name);
                try sock3ExpectLookupErr(mem, 0);
                try policy.expectCalls(&.{.{ .use = .name_lookup, .text = "localhost" }});
            }
        }
    }.body);
}

test "a network check that refuses a name refuses it with a trailing dot" {
    try withSock3Rig(struct {
        const Exact = struct {
            fn decide(_: ?*anyopaque, _: wasi_host.NetworkUse, target: wasi_host.NetworkTarget) bool {
                return !std.mem.eql(u8, target.name, "localhost");
            }
        };
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            ctx.host.network_check = .{ .ctx = null, .func = Exact.decide };
            try sock3Resolve(caller, mem, "localhost.");
            try sock3ExpectLookupErr(mem, 0);
        }
    }.body);
}

test "with no network check, 0.3 resolve-addresses looks up an upper-case localhost" {
    try withSock3Rig(struct {
        fn body(caller: *Caller, _: *WasiP2Ctx, mem: Memory, _: std.Io) anyerror!void {
            // Where std resolves (musl Linux, Windows) its localhost rule, which
            // follows the hosts file, compares bytes.
            try sock3Resolve(caller, mem, "LOCALHOST");
            try std.testing.expect(try sock3LookupCount(mem) >= 1);
        }
    }.body);
}
