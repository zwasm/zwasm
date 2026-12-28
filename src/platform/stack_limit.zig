//! Cross-platform thread-stack-limit query for the JIT-prologue
//! stack-probe (ADR-0105 D1).
//!
//! Returns the lowest stack-address the JIT body should treat as
//! safe to operate above, plus the chosen `STACK_GUARD_HEADROOM`
//! margin. The JIT prologue (cycle 2) emits `cmp sp, stack_limit
//! + b.ls stack_overflow_trap_stub` — when SP descends below this
//! threshold the function traps cleanly via the existing trap-
//! stub path BEFORE the OS-level guard page faults.
//!
//! Per-platform syscall:
//!
//! - macOS: `pthread_get_stackaddr_np` + `pthread_get_stacksize_np`.
//!   The address returned is the high-end of the stack region; the
//!   low-end (where overflow happens) is `addr - size`.
//! - Linux (glibc): `pthread_getattr_np` + `pthread_attr_getstack`.
//!   Returns `(low-end, size)` directly. `pthread_attr_destroy`
//!   releases the attr struct.
//! - Linux (musl / other libc): a thread other than the main one uses
//!   `pthread_getattr_np` as on glibc (#533); `libzwasm.a` leaves it for the
//!   embedder's libc. The main thread takes the stack top from the `[stack]`
//!   mapping in `/proc/self/maps` and the overflow low-end as
//!   `top - RLIMIT_STACK` (what glibc reports for it), via raw
//!   `std.os.linux.*` syscalls, and degrades to the `disabled` sentinel when
//!   `/proc` is absent or the stack rlimit is unbounded.
//! - Windows: `GetCurrentThreadStackLimits(low, high)` (Win 8+).
//!   Returns the low and high stack bounds for the current thread.
//!
//! All three return 0 ("stack-probe disabled" sentinel) on syscall
//! failure — the prologue interprets 0 as "always pass" since SP
//! is always > 0, so the runtime gracefully degrades to the
//! pre-probe behaviour. Per `.claude/rules/platform_panic_vs_error.md`
//! @panic is reserved for genuinely unreachable platforms; we
//! prefer graceful disable here so an unsupported host can still
//! run code that doesn't recurse deeply.
//!
//! libc symbols added to ADR-0070 necessary-category at this
//! commit (cycle 1 of ADR-0105 implementation). See
//! `.dev/decisions/0070_libc_boundary.md` Revision history.
//!
//! Zone 0 (`src/platform/`).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

/// Headroom kept above the actual stack low-end for trap-stub
/// epilogue, signal-handler frame, and recovery state. Per
/// ADR-0105 D6 — initial conservative value; tunable per amend.
///
/// R3 cycle 6 (2026-05-23): Win64 path bumped to 1 MiB
/// experimentally. Mac+Linux runaway test trapped at 16 KiB
/// successfully; Win64 runaway crashed STACK_OVERFLOW (exit 253)
/// despite probe + stack_limit being correctly written (via_off
/// cross-check passed in cycle 4). One remaining hypothesis is a
/// Win64 commit-pattern early-overflow where the OS raises
/// `EXCEPTION_STACK_OVERFLOW` BEFORE SP descends to `low + 16K`.
/// A 1 MiB headroom would make the probe fire WELL before any
/// Windows commit boundary. If the probe still doesn't fire at
/// 1 MiB, the bug is in the probe instruction stream execution
/// itself (not stack-limit value).
pub const STACK_GUARD_HEADROOM: usize = if (builtin.os.tag == .windows)
    1024 * 1024
else
    16 * 1024;

/// Largest frame an x86_64 JIT function may have without a prologue stack
/// probe; the rule is at the probe in `x86_64/emit.zig` and in the ADR-0105
/// amendment (#495). Fixed, not this build's headroom, because an AOT
/// artifact runs under its target's: the assert keeps it at half of every
/// OS's headroom, each checked in its own build.
pub const LEAF_FRAME_MAX: usize = 8 * 1024;

comptime {
    std.debug.assert(2 * LEAF_FRAME_MAX <= STACK_GUARD_HEADROOM);
}

/// Interpreter native-recursion headroom (D-288 / ADR-0167). The
/// interp recurses on the host stack per wasm call (`mvp.invoke`,
/// ~8 KiB/frame) and checks `@frameAddress()` against
/// `computeStackLimit(INTERP_STACK_HEADROOM)` at each `invoke` to trap
/// `CallStackExhausted` BEFORE a SEGV. Unlike the JIT probe — which
/// rides Windows' guard-page/SEH machinery and so reserves the full
/// 1 MiB SEH-unwind window — the interp check is an EXPLICIT compare
/// (no guard page, no SEH), so it needs only enough margin to cover
/// the native growth BETWEEN two consecutive `invoke` checks (a few
/// frames: invoke + dispatch loop + the call handler). 128 KiB is
/// platform-independent and comfortably exceeds that. On every default
/// stack this check binds before `Runtime.max_frame_depth` does.
pub const INTERP_STACK_HEADROOM: usize = 128 * 1024;

/// Per-thread cache of `computeStackLimit(INTERP_STACK_HEADROOM)`. The
/// limit is a property of the thread's stack, so it is cached per thread,
/// never on a Runtime that several threads may call into. The query is
/// costly (glibc's `pthread_getattr_np` parses `/proc/self/maps` for the
/// main thread), hence computed once per thread.
threadlocal var interp_limit_cache: ?usize = null;

/// The interp deep-recursion limit for the CALLING thread, computed on
/// its first use on that thread. `disabled` (0) when unsupported.
pub fn interpStackLimitForCurrentThread() usize {
    if (interp_limit_cache) |l| return l;
    const l = computeStackLimit(INTERP_STACK_HEADROOM);
    interp_limit_cache = l;
    return l;
}

/// Sentinel returned when the per-platform query fails OR the
/// platform isn't supported. The JIT prologue treats `0` as
/// "always pass" (SP > 0 always), gracefully disabling the probe.
pub const disabled: usize = 0;

/// Compute the stack-limit threshold for the current thread.
/// Add `headroom` to the actual stack low-end so the trap-stub
/// has room to run after the probe fires.
///
/// Returns `disabled` (= 0) on platforms without a supported
/// query OR when the per-platform call fails.
pub fn computeStackLimit(headroom: usize) usize {
    if (comptime builtin.os.tag == .macos) {
        return computeMacos(headroom);
    } else if (comptime builtin.os.tag == .linux) {
        return computeLinux(headroom);
    } else if (comptime builtin.os.tag == .windows) {
        return computeWindows(headroom);
    } else {
        return disabled;
    }
}

// ============================================================
// macOS
// ============================================================

extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;
extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;

fn computeMacos(headroom: usize) usize {
    const self = std.c.pthread_self();
    const high_opt = pthread_get_stackaddr_np(self);
    const high_ptr = high_opt orelse return disabled;
    const high = @intFromPtr(high_ptr);
    const size = pthread_get_stacksize_np(self);
    if (size == 0 or size > high) return disabled;
    return high - size + headroom;
}

// ============================================================
// Linux (glibc + musl/other fallback)
// ============================================================

const StackBounds = struct { low: usize, high: usize };

/// The `[stack]` range from `/proc/self/maps`. The kernel labels only the MAIN
/// thread's stack `[stack]`, so on any other thread this is still the main
/// thread's range: call it only when `isMainThread()`. Uses raw
/// `std.os.linux.*` syscalls (no allocator, no `std.Io` — Zig 0.16 routes file
/// IO through `std.Io` which a leaf query cannot take; these wrappers are off
/// the ADR-0070 libc boundary) so it stays valid here.
fn procStackBounds() ?StackBounds {
    const linux = std.os.linux;
    const open_rc = linux.openat(linux.AT.FDCWD, "/proc/self/maps", .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(open_rc)) < 0) return null;
    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);
    const FdSource = struct {
        fd: linux.fd_t,
        fn read(src: @This(), dest: []u8) isize {
            return @bitCast(linux.read(src.fd, dest.ptr, dest.len));
        }
    };
    return scanMapsForStack(FdSource{ .fd = fd });
}

/// Per-thread cache of the main thread's stack top from `procStackBounds`.
/// The top does not move for the thread's lifetime, and reading the listing
/// costs a syscall per window with the stack the read needs, on every JIT entry
/// and GC scan otherwise. 0 = not read yet; a failed read is not cached.
threadlocal var main_stack_top_cache: usize = 0;

/// The main thread's stack top (`procStackBounds().high`), cached per thread.
fn mainStackTop() ?usize {
    if (main_stack_top_cache != 0) return main_stack_top_cache;
    const b = procStackBounds() orelse return null;
    main_stack_top_cache = b.high;
    return b.high;
}

/// Read a maps listing from `source` (`read([]u8) isize`, 0 at the end, < 0 on
/// error) to its end and return the last `[stack]` range. The listing is read
/// whole: its length grows with the process's mappings and `[stack]` is near
/// the end, so any cap loses it in a process that maps enough. A line longer
/// than the window is skipped; a `[stack]` line is far shorter.
fn scanMapsForStack(source: anytype) ?StackBounds {
    var buf: [2 * 1024]u8 = undefined;
    var len: usize = 0;
    var skipping = false; // inside a line that did not fit the window
    var found: ?StackBounds = null;
    while (true) {
        // An empty slice would read 0 and end the scan early.
        std.debug.assert(len < buf.len);
        const n = source.read(buf[len..]);
        if (n < 0) return null;
        len += @intCast(n);
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, buf[0..len], start, '\n')) |nl| {
            if (!skipping) {
                if (parseMapsLineStack(buf[start..nl])) |b| found = b;
            }
            skipping = false;
            start = nl + 1;
        }
        if (n == 0) {
            if (!skipping) {
                if (parseMapsLineStack(buf[start..len])) |b| found = b;
            }
            return found;
        }
        if (start == 0 and len == buf.len) {
            skipping = true;
            len = 0;
        } else {
            std.mem.copyForwards(u8, buf[0 .. len - start], buf[start..len]);
            len -= start;
        }
    }
}

/// Pure parse of `/proc/self/maps` text: the last `[stack]` mapping's range.
fn parseProcMapsStack(content: []const u8) ?StackBounds {
    var found: ?StackBounds = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (parseMapsLineStack(line)) |b| found = b;
    }
    return found;
}

/// The `low-high` range of one maps line whose pathname is exactly `[stack]`.
/// A line is `low-high perms offset dev inode`, then the pathname after
/// padding; comparing the whole field keeps a file whose path contains
/// `[stack]` from being taken for the stack.
fn parseMapsLineStack(line: []const u8) ?StackBounds {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    const range = fields.next() orelse return null;
    for (0..4) |_| _ = fields.next() orelse return null;
    if (!std.mem.eql(u8, fields.rest(), "[stack]")) return null;
    const dash = std.mem.findScalar(u8, range, '-') orelse return null;
    const low = std.fmt.parseInt(usize, range[0..dash], 16) catch return null;
    const high = std.fmt.parseInt(usize, range[dash + 1 ..], 16) catch return null;
    if (high <= low) return null;
    return .{ .low = low, .high = high };
}

/// Soft `RLIMIT_STACK` for the current process, or `null` if unbounded
/// (`RLIM_INFINITY`) or the query fails. The main-thread stack grows on
/// demand DOWN to this limit, so the true overflow low-end is
/// `stack_top - RLIMIT_STACK` — NOT the currently-mapped `[stack]` low,
/// which only reflects pages faulted in so far. This mirrors what glibc's
/// own `pthread_getattr_np` computes for the main thread (top minus the
/// stack rlimit); using the live mapping low instead would trap valid deep
/// recursion prematurely.
fn linuxStackRlimit() ?usize {
    const linux = std.os.linux;
    var rl: linux.rlimit = undefined;
    const rc = linux.getrlimit(.STACK, &rl);
    if (@as(isize, @bitCast(rc)) < 0) return null;
    if (rl.cur == linux.RLIM.INFINITY or rl.cur == 0) return null;
    return @intCast(rl.cur);
}

const PthreadAttr = extern struct {
    // glibc pthread_attr_t is opaque-by-size (56 bytes on
    // x86_64 glibc). Zig's `std.c.pthread_attr_t` would normally
    // surface this but is not exposed on all platforms; use a
    // raw byte buffer big enough for the ABI.
    _opaque: [64]u8 align(8),
};

extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *PthreadAttr) c_int;
extern "c" fn pthread_attr_getstack(attr: *const PthreadAttr, stackaddr: *?*anyopaque, stacksize: *usize) c_int;
extern "c" fn pthread_attr_destroy(attr: *PthreadAttr) c_int;

/// The calling thread's stack range as libc records it.
fn pthreadStackBounds() ?StackBounds {
    var attr: PthreadAttr = .{ ._opaque = @splat(0) };
    if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return null;
    defer _ = pthread_attr_destroy(&attr);
    var low_opt: ?*anyopaque = null;
    var size: usize = 0;
    if (pthread_attr_getstack(&attr, &low_opt, &size) != 0) return null;
    const low = @intFromPtr(low_opt orelse return null);
    if (size == 0) return null;
    return .{ .low = low, .high = low + size };
}

fn isMainThread() bool {
    return std.os.linux.gettid() == std.os.linux.getpid();
}

fn computeLinux(headroom: usize) usize {
    if (comptime !builtin.abi.isGnu()) {
        if (isMainThread()) {
            // musl's `pthread_getattr_np` gives the main thread only the
            // extent mapped so far, not its limit.
            // True low = top - RLIMIT_STACK. Disabled if either is
            // unavailable — the prologue then relies on the OS guard page.
            const top = mainStackTop() orelse return disabled;
            const rlimit = linuxStackRlimit() orelse return disabled;
            if (rlimit >= top) return disabled;
            return top - rlimit + headroom;
        }
    }
    const t = pthreadStackBounds() orelse return disabled;
    return t.low + headroom;
}

// ============================================================
// Windows
// ============================================================

extern "kernel32" fn GetCurrentThreadStackLimits(low: *usize, high: *usize) callconv(.winapi) void;

fn computeWindows(headroom: usize) usize {
    var low: usize = 0;
    var high: usize = 0;
    GetCurrentThreadStackLimits(&low, &high);
    if (low == 0 or high <= low) return disabled;
    return low + headroom;
}

// ============================================================
// Native-stack HIGH end (for the §15.1 conservative GC root scan)
// ============================================================

/// Top-of-stack address of the current thread — the upper bound for
/// the conservative GC native-stack scan (ADR-0128 §2 / §15.1): the
/// scan walks `[current SP, nativeStackHigh())` for words that look
/// like live `GcRef`s and conservatively marks them, covering refs
/// held in JIT/host native frames that the precise interp root walk
/// does not see. Reuses the same per-platform pthread/TIB queries as
/// `computeStackLimit` (which returns the LOW limit). Returns `0` on
/// query failure / unsupported platform; the collector then frees
/// nothing that cycle (`scanNativeStackRoots`).
pub fn nativeStackHigh() usize {
    if (comptime builtin.os.tag == .macos) {
        const high_opt = pthread_get_stackaddr_np(std.c.pthread_self());
        return @intFromPtr(high_opt orelse return 0);
    } else if (comptime builtin.os.tag == .linux) {
        if (comptime !builtin.abi.isGnu()) {
            if (isMainThread()) {
                return mainStackTop() orelse 0;
            }
        }
        const t = pthreadStackBounds() orelse return 0;
        return t.high;
    } else if (comptime builtin.os.tag == .windows) {
        var low: usize = 0;
        var high: usize = 0;
        GetCurrentThreadStackLimits(&low, &high);
        return high;
    } else {
        return 0;
    }
}

// ============================================================
// Diagnostic
// ============================================================

/// ADR-0105 R3 diagnostic: per-call stderr report of the
/// JIT-prologue stack-probe context (`stack_limit` value, current
/// approximate SP, margin) on Win64. Other hosts fire once per
/// thread to avoid spamming the spec runner stdout. Permanent per
/// `.claude/rules/extended_challenge.md` Step 5 — multi-cycle
/// Win64 stack-probe investigation needs per-fixture evidence
/// (margin at `assert_exhaustion runaway` specifically vs initial
/// thread entry).
threadlocal var diag_seen: bool = false;

pub fn diagOnce(stack_limit_value: usize) void {
    diagOnceRaw(stack_limit_value, null, 0);
}

/// R3 cycle 4 variant: cross-checks `*(rt + off)` (= what the JIT
/// probe reads) against the direct `stack_limit_value` (= what
/// `invokeAndCheck` just wrote via field syntax). If they disagree
/// on Win64, `stack_limit_off` is wrong relative to the actual
/// extern-struct layout.
pub fn diagOnceWithRt(rt_ptr: *const anyopaque, stack_limit_off: usize, stack_limit_value: usize) void {
    diagOnceRaw(stack_limit_value, rt_ptr, stack_limit_off);
}

fn diagOnceRaw(stack_limit_value: usize, rt_ptr: ?*const anyopaque, stack_limit_off: usize) void {
    // Leftover Win64 stack-probe investigation print (D-245). Gated behind the
    // `-Dtrace-stackprobe` build option (default false; ADR-0164 B / D-292) so
    // even Debug `zig build test` stderr is clean — it fired once per process on
    // the first JIT call, polluting every test's output. D-279 Win64 work
    // re-enables via `-Dtrace-stackprobe=true`.
    if (comptime !build_options.trace_stackprobe) return;
    // Once per thread on all hosts. Cycle 3's "per call on Win64"
    // override was retired after R3 cycle 6 root-cause (Windows
    // commit-pattern early-overflow) — no longer need to flood
    // stderr per fixture; the once-flag is sufficient evidence.
    if (diag_seen) return;
    diag_seen = true;
    var sp: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        sp = asm volatile ("mov %%rsp, %[sp]"
            : [sp] "=r" (-> usize),
        );
    } else if (comptime builtin.cpu.arch == .aarch64) {
        sp = asm volatile ("mov %[sp], sp"
            : [sp] "=r" (-> usize),
        );
    }
    const margin: usize = if (stack_limit_value > 0 and sp >= stack_limit_value)
        sp - stack_limit_value
    else
        0;
    var via_off_value: usize = 0;
    if (rt_ptr) |p| {
        const base: [*]const u8 = @ptrCast(p);
        const slot: *const usize = @ptrCast(@alignCast(base + stack_limit_off));
        via_off_value = slot.*;
    }
    std.debug.print(
        "[stack_probe] stack_limit=0x{x} sp=0x{x} margin=0x{x} via_off=0x{x} off={d} rt=0x{x} os={s} arch={s}\n",
        .{
            stack_limit_value,
            sp,
            margin,
            via_off_value,
            stack_limit_off,
            if (rt_ptr) |p| @intFromPtr(p) else 0,
            @tagName(builtin.os.tag),
            @tagName(builtin.cpu.arch),
        },
    );
}

// ============================================================
// Tests
// ============================================================

const testing = std.testing;

test "computeStackLimit: returns non-zero on supported hosts (Mac / Linux / Windows)" {
    const limit = computeStackLimit(STACK_GUARD_HEADROOM);
    if (builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .windows) {
        // The current call's SP must be above the limit (otherwise the
        // caller would have overflowed already). Probes the same
        // invariant the JIT prologue will rely on.
        try testing.expect(limit > 0);
        const sp_probe: usize = @intFromPtr(&limit); // a local's address is on the stack
        try testing.expect(sp_probe > limit);
    } else {
        // Unsupported platforms return the `disabled` sentinel.
        try testing.expectEqual(disabled, limit);
    }
}

test "STACK_GUARD_HEADROOM: 16 KiB per ADR-0105 D6 initial value (1 MiB on Win64 per R3 cycle 6)" {
    const expected: usize = if (builtin.os.tag == .windows) 1024 * 1024 else 16 * 1024;
    try testing.expectEqual(expected, STACK_GUARD_HEADROOM);
}

test "parseProcMapsStack: extracts the [stack] range (musl/non-glibc Linux fallback)" {
    // Abridged real `/proc/self/maps`; `[stack]` is the last mapping.
    const maps =
        \\55a3e6a00000-55a3e6a01000 r--p 00000000 fe:01 12345  /app/bin
        \\7ffd2c3e0000-7ffd2c401000 rw-p 00000000 00:00 0     [stack]
        \\
    ;
    const b = parseProcMapsStack(maps) orelse return error.NoStackMapping;
    try testing.expectEqual(@as(usize, 0x7ffd2c3e0000), b.low);
    try testing.expectEqual(@as(usize, 0x7ffd2c401000), b.high);
}

test "parseProcMapsStack: returns null when no [stack] mapping is present" {
    const maps = "55a3e6a00000-55a3e6a01000 r--p 00000000 fe:01 12345  /app/bin\n";
    try testing.expectEqual(@as(?StackBounds, null), parseProcMapsStack(maps));
}

test "parseProcMapsStack: a file whose path contains [stack] is not the stack" {
    const maps =
        \\7ffd2c3e0000-7ffd2c401000 rw-p 00000000 00:00 0     [stack]
        \\7f0000000000-7f0000001000 r--p 00000000 fe:01 99     /tmp/x [stack]
        \\7f0000001000-7f0000002000 r--p 00000000 fe:01 98     /tmp/[stack]
        \\
    ;
    const b = parseProcMapsStack(maps) orelse return error.NoStackMapping;
    try testing.expectEqual(@as(usize, 0x7ffd2c3e0000), b.low);
}

test "scanMapsForStack: reads past 64 KiB, across reads, past a line longer than its window" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        try text.print(testing.allocator, "{x:0>12}-{x:0>12} ---p 00000000 00:00 0\n", .{ 0x100000000 + i * 0x2000, 0x100001000 + i * 0x2000 });
    }
    try text.appendSlice(testing.allocator, "7f0000000000-7f0000001000 r--p 00000000 fe:01 7     /");
    try text.appendNTimes(testing.allocator, 'a', 20 * 1024);
    try text.appendSlice(testing.allocator, "\n7ffd2c3e0000-7ffd2c401000 rw-p 00000000 00:00 0     [stack]\n");
    try text.appendSlice(testing.allocator, "ffffffffff600000-ffffffffff601000 --xp 00000000 00:00 0     [vsyscall]\n");
    try testing.expect(text.items.len > 64 * 1024);

    const Chunked = struct {
        data: []const u8,
        pos: *usize,
        fn read(src: @This(), dest: []u8) isize {
            const n = @min(dest.len, 1000, src.data.len - src.pos.*);
            @memcpy(dest[0..n], src.data[src.pos.*..][0..n]);
            src.pos.* += n;
            return @intCast(n);
        }
    };
    var pos: usize = 0;
    const b = scanMapsForStack(Chunked{ .data = text.items, .pos = &pos }) orelse return error.NoStackMapping;
    try testing.expectEqual(@as(usize, 0x7ffd2c3e0000), b.low);
    try testing.expectEqual(@as(usize, 0x7ffd2c401000), b.high);
}

test "nativeStackHigh: top-of-stack is above the current frame on supported hosts" {
    const high = nativeStackHigh();
    if (high == 0) return; // unsupported / query failed — the collector then frees nothing
    const sp = @frameAddress();
    // Stack grows down: the top (high) sits above the current frame.
    try testing.expect(high > sp);
    // Sanity: the span from here to the top is a bounded stack, not a
    // wild value (< 1 GiB — typical thread stacks are 512 KiB–8 MiB).
    try testing.expect(high - sp < (1 << 30));
    // And it must sit above `computeStackLimit`'s low-end limit.
    const limit = computeStackLimit(0);
    if (limit != disabled) try testing.expect(high > limit);
}

test "computeStackLimit and nativeStackHigh: a spawned thread gets its own stack's bounds (#533)" {
    const here_limit = computeStackLimit(0);
    if (here_limit == disabled) return;
    const Probe = struct {
        limit: usize = 0,
        high: usize = 0,
        frame: usize = 0,
        fn run(p: *@This()) void {
            p.frame = @frameAddress();
            p.limit = computeStackLimit(0);
            p.high = nativeStackHigh();
        }
    };
    inline for (.{ 2 << 20, 64 << 20 }) |size| {
        var p: Probe = .{};
        const t = try std.Thread.spawn(.{ .stack_size = size }, Probe.run, .{&p});
        t.join();
        try testing.expect(p.limit != disabled);
        try testing.expect(p.limit < p.frame and p.frame < p.high);
        // The thread's own range: most of `size` below the entry frame, the
        // top just above it. The main thread's would put both far away.
        try testing.expect(p.frame - p.limit > size / 2);
        try testing.expect(p.high - p.frame < 16 << 20);
        try testing.expect(p.limit != here_limit);
        const here_frame = @frameAddress();
        try testing.expect(!(p.limit <= here_frame and here_frame < p.high));
    }
}

test "computeStackLimit and nativeStackHigh: on non-glibc Linux the main thread keeps the [stack] + RLIMIT_STACK answer" {
    if (comptime builtin.os.tag != .linux or builtin.abi.isGnu()) return;
    if (!isMainThread()) return;
    const b = procStackBounds() orelse return;
    const rlimit = linuxStackRlimit() orelse return;
    if (rlimit >= b.high) return;
    try testing.expectEqual(b.high - rlimit, computeStackLimit(0));
    try testing.expectEqual(b.high, nativeStackHigh());
}

test "computeStackLimit and nativeStackHigh: the main thread keeps its bounds when /proc/self/maps is longer than 64 KiB" {
    if (builtin.os.tag != .linux) return;
    if (!isMainThread()) return;
    const want_limit = computeStackLimit(0);
    const want_high = nativeStackHigh();
    const want_top = (procStackBounds() orelse return).high;
    if (want_limit == disabled or want_high == 0) return;

    // Pages with alternating protections never merge, so each is its own
    // mapping line (~50 bytes): 4096 of them make the listing ~200 KiB.
    const linux = std.os.linux;
    const page = std.heap.pageSize();
    const n: usize = 4096;
    const rc = linux.mmap(null, n * page, .{ .READ = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (@as(isize, @bitCast(rc)) < 0) return;
    defer _ = linux.munmap(@ptrFromInt(rc), n * page);
    var i: usize = 0;
    while (i < n) : (i += 2) {
        if (@as(isize, @bitCast(linux.mprotect(@ptrFromInt(rc + i * page), page, .{}))) < 0) return;
    }

    const b = procStackBounds() orelse return error.NoStackMapping;
    try testing.expectEqual(want_top, b.high);
    main_stack_top_cache = 0; // so the two below read the listing, not the cache
    try testing.expectEqual(want_high, nativeStackHigh());
    try testing.expectEqual(want_limit, computeStackLimit(0));
}
