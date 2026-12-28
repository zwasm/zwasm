//! Stop-the-world mark-sweep collector — β must-ship per
//! ADR-0115 §10 (10.G op_gc cycle 26 first cut).
//!
//! Implements the `Collector` vtable from `collector_iface.zig`
//! over the per-Store `Heap` slab + ObjectHeader / ArrayHeader
//! layouts from ADR-0116 §3a (cycle 19-20 substrate).
//!
//! ## Phases
//!
//! 1. **Mark**: invoke `walkRootsFn` with `markFromRoot`. For each
//!    root GcRef, set the ObjectHeader's mark bit. (Recursive
//!    tracing of payload reftype slots defers — this cut marks
//!    only directly-rooted objects; transitive trace lands once
//!    payload-slot iteration via TypeInfo materialises into the
//!    sweep walker. β must-ship: roots are enough to demonstrate
//!    the mark+sweep cycle is wired.)
//!
//! 2. **Sweep**: walk the heap from offset 2 (skipping null_ref).
//!    Decode each ObjectHeader → step over by header_size +
//!    payload_size (struct) OR array_header_size +
//!    length*element_size (array). Reset mark bits (clear
//!    the high bit of ObjectHeader.info) for next cycle. Count
//!    survivors + dead bytes; emit stats via the returned
//!    `SweepStats`. True reclamation (free-list reuse or
//!    compaction) defers to Phase 11 per ADR-0115 §10 closing
//!    note; this cut maintains the bump-cursor model so dead
//!    bytes leak until process exit.
//!
//! ## Mark bit encoding (ADR-0116 §3a)
//!
//! `ObjectHeader.info` is a u32. The low 31 bits hold the
//! typeidx (≤ 2^31 declared types — Wasm modules have far fewer).
//! Bit 31 (`mark_bit_mask`) is the mark phase indicator: set
//! during mark, cleared during sweep.
//!
//! ## TypeInfo dependency
//!
//! Per-object size decode reads `TypeInfo.kind` + the per-kind
//! size (StructInfo.payload_size for struct; ArrayHeader.length
//! * ArrayInfo.element.size for array). The collector takes a
//! `*const GcTypeInfos` at init so it can resolve typeidx →
//! per-kind info during sweep.
//!
//! Zone 1 (`src/feature/gc/`).

const std = @import("std");

const heap_mod = @import("heap.zig");
const iface = @import("collector_iface.zig");
const type_info_mod = @import("type_info.zig");
const runtime_mod = @import("../../runtime/runtime.zig");
const stack_limit = @import("../../platform/stack_limit.zig");

const Heap = heap_mod.Heap;
const GcRef = heap_mod.GcRef;
const Collector = iface.Collector;
const RootCallback = iface.RootCallback;
const ObjectHeader = type_info_mod.ObjectHeader;
const ArrayHeader = type_info_mod.ArrayHeader;
const GcTypeInfos = type_info_mod.GcTypeInfos;

const header_size: u32 = @sizeOf(ObjectHeader);
const array_header_size: u32 = @sizeOf(ArrayHeader);

/// Mark phase bit — high bit of ObjectHeader.info. Set during
/// mark, cleared during sweep. Typeidx occupies the low 31 bits.
pub const mark_bit_mask: u32 = 0x8000_0000;

/// Per-collection stats. Returned by `collect()` so callers /
/// tests can observe behaviour.
pub const SweepStats = struct {
    /// Objects walked during sweep (= total live objects in slab).
    objects_seen: u32 = 0,
    /// Objects with mark bit set (= marked live by roots).
    survivors: u32 = 0,
    /// Bytes occupied by unreachable objects (would be reclaimable
    /// under a compacting Phase 11 collector). Not freed this cut.
    dead_bytes: u32 = 0,
};

/// Reports one value a holder keeps. `walkRootsImpl` passes each value
/// through the object-start check, so a holder can report every slot
/// as it is, funcrefs and nulls included.
pub const ReportFn = *const fn (report_ctx: *anyopaque, value: u64) void;

/// A holder of references outside the native stack that a collection must
/// walk when no `Runtime` describes it (ADR-0160): the JIT's globals,
/// tables, element segments and caught exceptions. Zone 1 names no engine
/// type, so the engine passes its own state as `ctx` and a `walk` over it.
pub const RootSource = struct {
    ctx: *anyopaque,
    walk: *const fn (ctx: *anyopaque, report: ReportFn, report_ctx: *anyopaque) void,
};

pub const MarkSweepCollector = struct {
    heap: *Heap,
    gc_type_infos: *const GcTypeInfos,
    /// Latest sweep statistics. Updated each `collectFn` call.
    last_stats: SweepStats = .{},
    /// Runtime back-pointer for root enumeration (cycle 27).
    /// `walkRootsImpl` casts this to `*runtime.Runtime` to scan
    /// the operand stack + frame locals + globals + tables + element
    /// segments + exception payloads. Held as
    /// `?*anyopaque` so this Zone 1 file doesn't import the
    /// Runtime concrete type (avoids zone-import cycle —
    /// runtime.zig already references collector via Heap chain).
    runtime: ?*anyopaque = null,
    /// Conservative native-stack scan toggle (§15.1 / ADR-0128 §2).
    /// Default FALSE preserves the interp-only rooting path (cycle-26+
    /// β tests + every non-JIT caller). A heap-pressure collection
    /// trigger that can fire while a JIT frame is live opts this in —
    /// JIT frames hold GcRefs in native regs/stack that the interp
    /// walk in `walkRootsImpl` cannot see. The scan only ever marks
    /// VALIDATED object starts (see `scanNativeStackRoots`), so an
    /// interior / garbage stack word can never corrupt payload bytes.
    scan_native_stack: bool = false,
    /// The JIT's holders (ADR-0160), walked after the native stack. Null
    /// on the interpreter, whose holders `walkRootsImpl` reads from `runtime`.
    holders: ?RootSource = null,
    /// Set true when a collection cannot mark every reachable object — an
    /// allocation failure building the start set or growing `mark_work`, an
    /// undecodable header, or a native-stack scan with no known stack top.
    /// Reclamation is live (ADR-0147), so an incomplete mark MUST NOT sweep:
    /// `runCollection` frees nothing and clears the mark bits the partial mark
    /// set, the heap grows one cycle, and the next collection retries (where
    /// the stack top is never known, no collection frees). `runCollection` resets it, so a collector reused
    /// for the next collection starts complete.
    mark_incomplete: bool = false,
    /// Explicit mark work list — objects whose mark bit is set but whose
    /// payload reftype slots have not been traced yet (see `markFromRoot`).
    /// A field, not a local, so one buffer is reused across the many
    /// per-root callbacks of a single collection; allocated from
    /// `heap.scratch` and freed when the collection ends (`runCollection`).
    /// Each object is pushed at most once (the mark bit guards the push),
    /// so the length is bounded by the live object count — at most
    /// `heap.cursor` / the minimum object size (a 0-payload struct,
    /// `header_size` bytes), and `heap.cursor` is in turn bounded by the
    /// 4 GiB GcRef span (`Heap.max_size`). Each entry is one 4-byte GcRef.
    mark_work: std.ArrayList(GcRef) = .empty,

    pub fn init(heap: *Heap, gti: *const GcTypeInfos) MarkSweepCollector {
        return .{ .heap = heap, .gc_type_infos = gti };
    }

    /// Free the mark work list's backing buffer, for a mark that ran
    /// without a following `collect`. Each collection driver in
    /// `root_scope.zig` calls this when the collection returns.
    pub fn deinit(self: *MarkSweepCollector) void {
        self.mark_work.deinit(self.heap.scratch);
    }

    /// Bind a Runtime back-pointer for root enumeration. Caller
    /// passes `@ptrCast(rt)` after init. Optional — without this,
    /// `walkRootsImpl` is a no-op (cycle-26 β behaviour preserved
    /// for tests that exercise sweep without root binding).
    pub fn bindRuntime(self: *MarkSweepCollector, rt: *anyopaque) void {
        self.runtime = rt;
    }

    pub fn collector(self: *MarkSweepCollector) Collector {
        return .{
            .allocObjectFn = allocObjectImpl,
            .collectFn = collectImpl,
            .walkRootsFn = walkRootsImpl,
            .ctx = @ptrCast(self),
        };
    }

    fn allocObjectImpl(ctx: *anyopaque, size: u32) ?GcRef {
        const self: *MarkSweepCollector = @ptrCast(@alignCast(ctx));
        return self.heap.allocate(size) catch null;
    }

    /// Mark `ref` and every GC object transitively reachable from it,
    /// setting each object's mark bit (cycle 28). Iterative: reachable
    /// references are pushed onto the explicit `mark_work` list and marked
    /// AT PUSH TIME, then traced in a loop, so the native-stack depth is
    /// bounded regardless of the object graph's depth — a long chain of
    /// references no longer recurses one native frame per object.
    ///
    /// Each object enters the work list at most once: the mark bit is set
    /// before the push and re-checked for every candidate, so a reference
    /// that is already marked (including a back-edge of a cycle) is never
    /// pushed again, which is what terminates cycles. Conservative scan
    /// within each marked object — any payload slot whose declared valtype
    /// is a heap reftype (per `isHeapReftype`) is probed via `followSlot`'s
    /// cheap filters and pushed. If the work list cannot grow,
    /// `mark_incomplete` is set and the sweep is skipped (see `markAndPush`).
    pub fn markFromRoot(self: *MarkSweepCollector, ref: GcRef) void {
        if (self.mark_incomplete) return; // an earlier walk already gave up
        self.markAndPush(ref);
        while (self.mark_work.pop()) |obj| self.traceObject(obj);
    }

    /// Set `ref`'s mark bit and push it onto the work list, unless it is
    /// null, out of range, or already marked (so each object is pushed at
    /// most once). On an allocation failure growing the list, set
    /// `mark_incomplete` — the mark bit is already set, so the object is
    /// retained; the collection then skips the sweep (`runCollection`),
    /// since with live reclamation (ADR-0147) an incomplete mark must not
    /// free a live object. Over-retains, never frees a live object.
    fn markAndPush(self: *MarkSweepCollector, ref: GcRef) void {
        if (ref == heap_mod.null_ref) return;
        if (ref + header_size > self.heap.bytes.len) return; // defensive
        var hdr: ObjectHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr)[0..header_size], self.heap.bytes[ref .. ref + header_size]);
        if ((hdr.info & mark_bit_mask) != 0) return; // already marked → don't re-push
        hdr.info |= mark_bit_mask;
        @memcpy(self.heap.bytes[ref .. ref + header_size], std.mem.asBytes(&hdr)[0..header_size]);
        self.mark_work.append(self.heap.scratch, ref) catch {
            self.mark_incomplete = true; // OOM growing the work list → don't sweep
        };
    }

    /// Trace the payload reftype slots of the already-marked object at
    /// `ref`, pushing each referenced object onto the work list. Called
    /// only from `markFromRoot`'s drain loop, so it never recurses.
    fn traceObject(self: *MarkSweepCollector, ref: GcRef) void {
        if (ref + header_size > self.heap.bytes.len) return; // defensive
        var hdr: ObjectHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr)[0..header_size], self.heap.bytes[ref .. ref + header_size]);
        const typeidx = hdr.info & ~mark_bit_mask;
        switch (hdr.kind) {
            .struct_ => self.traceStructPayload(ref, typeidx),
            .array => self.traceArrayPayload(ref, typeidx),
        }
    }

    fn traceStructPayload(self: *MarkSweepCollector, ref: u32, typeidx: u32) void {
        if (typeidx >= self.gc_type_infos.struct_infos.len) return;
        const si = self.gc_type_infos.struct_infos[typeidx] orelse return;
        var i: u32 = 0;
        while (i < si.type_info.field_count) : (i += 1) {
            const field = si.fields[i];
            if (!isHeapReftype(field.valtype_byte)) continue;
            self.followSlot(ref + header_size + field.offset);
        }
    }

    fn traceArrayPayload(self: *MarkSweepCollector, ref: u32, typeidx: u32) void {
        if (typeidx >= self.gc_type_infos.array_infos.len) return;
        const ai = self.gc_type_infos.array_infos[typeidx] orelse return;
        if (!isHeapReftype(ai.element.valtype_byte)) return;
        if (ref + array_header_size > self.heap.bytes.len) return;
        var ahdr: ArrayHeader = undefined;
        @memcpy(std.mem.asBytes(&ahdr)[0..array_header_size], self.heap.bytes[ref .. ref + array_header_size]);
        var i: u32 = 0;
        while (i < ahdr.length) : (i += 1) {
            self.followSlot(ref + array_header_size + i * ai.element.size);
        }
    }

    /// Read 8-byte payload slot, probe as GcRef per cheap filters
    /// (non-null, low-bit-0, in [min_align, cursor), aligned), then
    /// mark-and-push via `markAndPush` (no recursion — the drain loop
    /// in `markFromRoot` traces it later). This path follows a DECLARED
    /// reftype slot, whose value is a real GcRef or null, so it is
    /// not start-checked like the conservative root walk.
    fn followSlot(self: *MarkSweepCollector, slot_off: u32) void {
        if (slot_off + 8 > self.heap.bytes.len) return;
        var slot_bytes: [8]u8 = undefined;
        @memcpy(&slot_bytes, self.heap.bytes[slot_off .. slot_off + 8]);
        const slot: u64 = std.mem.readInt(u64, &slot_bytes, .little);
        if (slot == 0) return;
        if ((slot & 1) != 0) return;
        if (slot < heap_mod.Heap.min_align or slot >= self.heap.cursor) return;
        if ((slot % heap_mod.Heap.min_align) != 0) return;
        self.markAndPush(@intCast(slot));
    }

    fn collectImpl(ctx: *anyopaque) void {
        const self: *MarkSweepCollector = @ptrCast(@alignCast(ctx));
        self.runCollection();
    }

    /// Enumerate the real object starts in ascending offset order — one
    /// bump-heap walk (the heap emits objects sorted, so the result is sorted
    /// for `markIfObjectStart`'s binary search). This is the conservative root
    /// set BOTH the native-stack scan and the operand/locals/globals walk
    /// validate against: a value reported as a root must equal one of these,
    /// never an object interior. On an undecodable header or an allocation
    /// failure the walk stops and sets `mark_incomplete`, so `runCollection`
    /// skips the sweep rather than free on an incomplete mark (ADR-0147).
    fn collectObjectStarts(self: *MarkSweepCollector, out: *std.ArrayList(GcRef)) void {
        const cursor = self.heap.cursor;
        if (cursor <= heap_mod.Heap.min_align) return; // empty heap
        var off: u32 = heap_mod.null_ref + heap_mod.Heap.min_align;
        while (off < cursor) {
            if (off + header_size > self.heap.bytes.len) break;
            var hdr: ObjectHeader = undefined;
            @memcpy(std.mem.asBytes(&hdr)[0..header_size], self.heap.bytes[off .. off + header_size]);
            const typeidx = hdr.info & ~mark_bit_mask;
            const obj_size = self.objectSizeAt(off, hdr, typeidx);
            if (obj_size == 0) {
                self.mark_incomplete = true; // undecodable header → don't sweep
                return;
            }
            out.append(self.heap.scratch, off) catch {
                self.mark_incomplete = true; // OOM building the start set → don't sweep
                return;
            };
            off = std.mem.alignForward(u32, off + obj_size, heap_mod.Heap.min_align);
        }
    }

    /// Walks the heap from `null_ref + 2` (the lowest possible
    /// non-null GcRef per Heap.allocate's min_align=2). Reads
    /// each ObjectHeader, decodes object size, advances cursor.
    /// Used by sweep + reachable to enumerate live objects.
    fn runCollection(self: *MarkSweepCollector) void {
        // Mark phase is driven externally — caller invokes
        // `walkRoots(markFromRoot, ...)` BEFORE collect().
        // collect() runs the sweep phase only.
        //
        // After an incomplete mark (`mark_incomplete`) the walk frees nothing
        // and only clears the mark bits it finds. The clearing is required: a
        // bit left set reads as "already traced" to the next collection's
        // `markAndPush`, which would not trace what that object references.
        const sweep = !self.mark_incomplete;
        var stats: SweepStats = .{};
        // Rebuild the reclamation free-list from scratch each sweep
        // (ADR-0147): "dead" is recomputed every cycle, so a slot the
        // mark phase conservatively retained is simply not re-added.
        if (sweep) self.heap.free_list.clearRetainingCapacity();
        var cursor: u32 = heap_mod.null_ref + heap_mod.Heap.min_align;
        // The Heap's bump cursor records the high-water mark; objects
        // exist in [min_align, heap.cursor).
        while (cursor < self.heap.cursor) {
            if (cursor + header_size > self.heap.bytes.len) break;
            var hdr: ObjectHeader = undefined;
            @memcpy(std.mem.asBytes(&hdr)[0..header_size], self.heap.bytes[cursor .. cursor + header_size]);
            const typeidx = hdr.info & ~mark_bit_mask;
            const marked = (hdr.info & mark_bit_mask) != 0;
            const obj_size = self.objectSizeAt(cursor, hdr, typeidx);
            if (obj_size == 0) break; // defensive — malformed header

            stats.objects_seen += 1;
            if (marked) {
                stats.survivors += 1;
                // Clear mark bit for next cycle.
                hdr.info &= ~mark_bit_mask;
                @memcpy(self.heap.bytes[cursor .. cursor + header_size], std.mem.asBytes(&hdr)[0..header_size]);
            } else if (sweep) {
                stats.dead_bytes += obj_size;
                // Reclaim: record the dead slot for exact-size reuse
                // (ADR-0147). External list → the slot keeps its header,
                // so the walk stays valid until `allocate` reuses it.
                self.heap.free_list.append(self.heap.parent, .{ .offset = cursor, .size = obj_size }) catch {
                    // EXEMPT-FALLBACK: OOM enqueuing a dead slot → it just
                    // isn't reused this cycle (cursor grows instead). Safe:
                    // never frees a live object; reclaim is best-effort (ADR-0147).
                    self.heap.reclaim_oom_count +%= 1;
                };
            }
            cursor = std.mem.alignForward(u32, cursor + obj_size, heap_mod.Heap.min_align);
        }
        self.last_stats = if (sweep) stats else .{};
        self.mark_incomplete = false;
        self.mark_work.clearAndFree(self.heap.scratch);
    }

    /// Decode the byte size of the object at `off` whose header
    /// is `hdr` and whose typeidx (low 31 bits) is `typeidx`.
    fn objectSizeAt(self: *MarkSweepCollector, off: u32, hdr: ObjectHeader, typeidx: u32) u32 {
        return switch (hdr.kind) {
            .struct_ => blk: {
                if (typeidx >= self.gc_type_infos.struct_infos.len) break :blk 0;
                const si = self.gc_type_infos.struct_infos[typeidx] orelse break :blk 0;
                break :blk header_size + si.payload_size;
            },
            .array => blk: {
                if (typeidx >= self.gc_type_infos.array_infos.len) break :blk 0;
                const ai = self.gc_type_infos.array_infos[typeidx] orelse break :blk 0;
                if (off + array_header_size > self.heap.bytes.len) break :blk 0;
                var ahdr: ArrayHeader = undefined;
                @memcpy(std.mem.asBytes(&ahdr)[0..array_header_size], self.heap.bytes[off .. off + array_header_size]);
                break :blk array_header_size + ahdr.length * @as(u32, ai.element.size);
            },
        };
    }

    /// Conservative root walker (cycle 27). Builds the live object-start
    /// set once, then enumerates the native stack, the `holders` source, and
    /// Runtime's operand stack + per-frame locals + globals + tables + live
    /// element segments + exception payloads; a `Value` slot is reported as
    /// a root only when `v.ref` EQUALS a real object start (via
    /// `markIfObjectStart`), the same check the native-stack scan applies. A non-start in-range value — an i32 /
    /// i64 a guest placed in a slot — is not reported, so `markFromRoot`
    /// never sets a mark bit inside an object or traces its bytes as a header.
    ///
    /// **Conservative**: a non-pointer integer that happens to equal a live
    /// object's start is still treated as a root, keeping that object alive.
    /// Such a false positive over-retains but never corrupts, acceptable per
    /// ADR-0116 §1 (precise tracing needs per-slot type tracking the
    /// validator drops at runtime).
    ///
    /// Returns silently if none of `scan_native_stack`, `holders` and a bound
    /// Runtime gives it roots (cycle-26 β tests exercise sweep-without-roots).
    fn walkRootsImpl(ctx: *anyopaque, root_callback: RootCallback, root_ctx: *anyopaque) void {
        const self: *MarkSweepCollector = @ptrCast(@alignCast(ctx));
        if (!self.scan_native_stack and self.holders == null and self.runtime == null) return;
        // An empty heap has no object starts, so the scan needs no stack top.
        const has_objects = self.heap.cursor > heap_mod.Heap.min_align;
        const stack_high = if (self.scan_native_stack and has_objects) stack_limit.nativeStackHigh() else 0;
        self.walkRootsTo(stack_high, root_callback, root_ctx);
    }

    /// `walkRootsImpl` with the native stack's top given (`stack_high`).
    fn walkRootsTo(self: *MarkSweepCollector, stack_high: usize, root_callback: RootCallback, root_ctx: *anyopaque) void {
        // The conservative root set BOTH walks validate against: the real
        // object starts, ascending. A value reported as a root but not equal to
        // a start would, through `markFromRoot`, set a mark bit inside an object
        // and trace its raw bytes as a header. The native-stack scan has always
        // rejected non-starts (`markIfObjectStart`); the operand/locals/globals
        // walk below now does the same against the same set, built once here.
        var starts = std.ArrayList(GcRef).empty;
        defer starts.deinit(self.heap.scratch);
        self.collectObjectStarts(&starts);

        // Conservative native-stack scan FIRST — runtime-independent so it
        // covers JIT frames (which hold GcRefs the interp walk cannot see) and
        // runs even when no Runtime is bound.
        if (self.scan_native_stack and
            !scanNativeStackRoots(starts.items, stack_high, root_callback, root_ctx))
        {
            self.mark_incomplete = true; // JIT-held roots unseen → don't sweep
        }

        if (self.holders) |src| {
            var sink: HolderSink = .{ .starts = starts.items, .cb = root_callback, .cb_ctx = root_ctx };
            src.walk(src.ctx, HolderSink.report, @ptrCast(&sink));
        }

        const rt_opaque = self.runtime orelse return;
        const rt = @as(*runtime_mod.Runtime, @ptrCast(@alignCast(rt_opaque)));

        // Operand stack.
        var i: u32 = 0;
        while (i < rt.operand_len) : (i += 1) {
            markIfObjectStart(rt.operand_buf[i].ref, starts.items, root_callback, root_ctx);
        }
        // Per-frame locals.
        var f: u32 = 0;
        while (f < rt.frame_len) : (f += 1) {
            for (rt.frameAt(f).locals) |v| {
                markIfObjectStart(v.ref, starts.items, root_callback, root_ctx);
            }
        }
        // Globals (pointers to slots in globals_storage OR
        // imported globals).
        for (rt.globals) |gptr| {
            markIfObjectStart(gptr.*.ref, starts.items, root_callback, root_ctx);
        }
        // Tables, imported ones included (they alias the exporter's entries).
        for (rt.tables) |t| {
            for (t.refs) |v| markIfObjectStart(v.ref, starts.items, root_callback, root_ctx);
        }
        // Element segments not yet dropped: `table.init` / `array.new_elem`
        // can still copy their objects out.
        for (rt.elems, 0..) |seg, si| {
            if (si < rt.elem_dropped.len and rt.elem_dropped[si]) continue;
            for (seg) |v| markIfObjectStart(v.ref, starts.items, root_callback, root_ctx);
        }
        // Payloads of exceptions an exnref was made for. An exnref names an
        // `Exception` outside the GC heap, so no walk above reaches what it
        // holds. `live_exceptions` keeps every throw until the Runtime ends;
        // one caught without a reference has its payload on the operand stack
        // already, so only `exnref_made` ones are walked (as the JIT keeps only
        // those, in `EhReifyCtx`).
        for (rt.live_exceptions.items) |exc| {
            if (!exc.exnref_made) continue;
            for (exc.payload[0..@min(exc.payload_len, exc.payload.len)]) |v| {
                markIfObjectStart(v.ref, starts.items, root_callback, root_ctx);
            }
        }
    }

    /// Carries one collection's start set and callback to a `RootSource`.
    const HolderSink = struct {
        starts: []const GcRef,
        cb: RootCallback,
        cb_ctx: *anyopaque,

        fn report(ctx: *anyopaque, value: u64) void {
            const self: *const HolderSink = @ptrCast(@alignCast(ctx));
            markIfObjectStart(value, self.starts, self.cb, self.cb_ctx);
        }
    };

    /// Conservative native-stack root scan (§15.1 / ADR-0128 §2). A
    /// non-moving collector that may run while a JIT frame is live must
    /// treat the native call stack as a root set: a GcRef can sit only
    /// in a callee-saved register spilled to the stack, invisible to the
    /// interp walk. JSC-Riptide-style conservative scan — NOT precise
    /// stack maps (ADR-0128 §2: non-moving needs only this).
    ///
    /// Correctness: `markFromRoot` sets the mark bit + traces payload
    /// UNCONDITIONALLY, so marking an interior pointer or a garbage
    /// look-alike would corrupt payload bytes / panic on a bogus
    /// ObjectKind. So it marks only stack words that exactly equal a real
    /// object start in `starts` (enumerated once by the caller). False
    /// positives (a non-pointer integer equal to a live object's offset)
    /// over-retain but never corrupt, per ADR-0116 §1.
    ///
    /// Returns false, scanning nothing, when `high` (the thread's stack top,
    /// 0 if unknown) is not above this frame. The caller must then not sweep:
    /// a reference only a JIT frame holds would be freed.
    fn scanNativeStackRoots(starts: []const GcRef, high: usize, cb: RootCallback, cb_ctx: *anyopaque) bool {
        if (starts.len == 0) return true;
        // Walk the native stack word-aligned from this frame up to the
        // thread's stack base; mark any word naming a real object start.
        // Check the full machine word AND its low 32 bits (a 64-bit
        // register may hold a zero-extended u32 ref).
        const word_size = @sizeOf(usize);
        var addr: usize = std.mem.alignForward(usize, @frameAddress(), @alignOf(usize));
        if (high <= addr) return false;
        while (addr + word_size <= high) : (addr += word_size) {
            const word = @as(*const usize, @ptrFromInt(addr)).*;
            markIfObjectStart(@as(u64, word), starts, cb, cb_ctx);
            if (word_size > 4) markIfObjectStart(@as(u64, word & 0xFFFF_FFFF), starts, cb, cb_ctx);
        }
        return true;
    }

    /// Mark `r` iff it exactly equals one of the ascending `starts`
    /// (a real object start). Binary search → O(log objects) per word.
    /// Rejects null / i31-tagged / out-of-u32-range up front.
    fn markIfObjectStart(r: u64, starts: []const GcRef, cb: RootCallback, cb_ctx: *anyopaque) void {
        if (r == 0 or (r & 1) != 0 or r > std.math.maxInt(GcRef)) return;
        const ref: GcRef = @intCast(r);
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const s = starts[mid];
            if (s == ref) {
                cb(cb_ctx, ref);
                return;
            }
            if (s < ref) lo = mid + 1 else hi = mid;
        }
    }
};

/// True iff the declared valtype byte is a heap-allocating reftype
/// per the Wasm 3.0 GC hierarchy. Excludes i31ref (low-bit-1
/// tagged per ADR-0116 §6 — no heap allocation) and externref
/// (no heap object owned by the GC; host-side ref).
///
/// ADR-0123 Cycle 2: ValType is no longer `enum(u8)` so we can't
/// `@enumFromInt(valtype_byte)`. Switch directly on the spec-pinned
/// byte values per Wasm 3.0 §5.3.1.
fn isHeapReftype(valtype_byte: u8) bool {
    return switch (valtype_byte) {
        0x70 => true, // funcref
        0x6E => true, // anyref
        0x6D => true, // eqref
        0x6B => true, // structref
        0x6A => true, // arrayref
        else => false, // numeric / v128 / externref / i31ref / typed refs
    };
}

// ============================================================
// Tests
// ============================================================

const testing = std.testing;
const sections = @import("../../parse/sections.zig");

fn buildArenaedHeap(arena: *std.heap.ArenaAllocator, body: []const u8) !struct {
    heap: *Heap,
    gti: GcTypeInfos,
} {
    const a = arena.allocator();
    var types = try sections.decodeTypes(testing.allocator, body);
    defer types.deinit();
    const gti = try type_info_mod.materialiseGcTypes(a, types);
    const heap = try a.create(Heap);
    heap.* = Heap.init(a, testing.allocator);
    return .{ .heap = heap, .gti = gti };
}

test "MarkSweepCollector: sweep over empty heap → 0 stats (10.G op_gc cycle 26)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.collector().collect();
    try testing.expectEqual(@as(u32, 0), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 0), c.last_stats.survivors);
    try testing.expectEqual(@as(u32, 0), c.last_stats.dead_bytes);
}

test "MarkSweepCollector: 2 struct allocs + 1 root → survivors=1, dead=struct_payload+header (10.G op_gc cycle 26)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // struct { i32 var } → payload_size = 8; alloc size = header(8) + 8 = 16.
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    // Manually allocate two objects with the right header shape so
    // sweep can decode them. Use Heap.allocate + write header by hand.
    const sz: u32 = header_size + 8;
    const ref1 = try env.heap.allocate(sz);
    const hdr1: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref1 .. ref1 + header_size], std.mem.asBytes(&hdr1)[0..header_size]);
    const ref2 = try env.heap.allocate(sz);
    const hdr2: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref2 .. ref2 + header_size], std.mem.asBytes(&hdr2)[0..header_size]);

    // Mark only the first object as root.
    c.markFromRoot(ref1);
    c.collector().collect();

    try testing.expectEqual(@as(u32, 2), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 1), c.last_stats.survivors);
    try testing.expectEqual(sz, c.last_stats.dead_bytes);
}

fn markCallbackForTest(ctx: *anyopaque, root: GcRef) void {
    const c: *MarkSweepCollector = @ptrCast(@alignCast(ctx));
    c.markFromRoot(root);
}

fn headerIsMarked(heap: *Heap, ref: GcRef) bool {
    var hdr: ObjectHeader = undefined;
    @memcpy(std.mem.asBytes(&hdr)[0..header_size], heap.bytes[ref .. ref + header_size]);
    return (hdr.info & mark_bit_mask) != 0;
}

test "MarkSweepCollector: native-stack scan marks a stack-held GcRef only when enabled (§15.1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    defer c.deinit();
    const sz: u32 = header_size + 8;
    // Padding objects push the target's offset higher (less likely to
    // collide with an unrelated stack word) and exercise the heap walk
    // that builds the object-start set.
    var pad: u32 = 0;
    while (pad < 8) : (pad += 1) {
        const pr = try env.heap.allocate(sz);
        const ph: ObjectHeader = .{ .kind = .struct_, .info = 0 };
        @memcpy(env.heap.bytes[pr .. pr + header_size], std.mem.asBytes(&ph)[0..header_size]);
    }
    const ref = try env.heap.allocate(sz);
    const h: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref .. ref + header_size], std.mem.asBytes(&h)[0..header_size]);

    // Hold the ref on the native stack (several copies → robust to the
    // exact slot the scan lands on); `doNotOptimizeAway(&…)` forces it
    // to memory rather than a register so the scan can see it.
    var stack_slots: [4]GcRef = .{ ref, ref, ref, ref };
    std.mem.doNotOptimizeAway(&stack_slots);

    // Flag OFF + no Runtime bound → walkRoots is a no-op; not marked.
    c.scan_native_stack = false;
    c.collector().walkRoots(markCallbackForTest, &c);
    try testing.expect(!headerIsMarked(env.heap, ref));

    // Flag ON → the conservative scan finds the stack-held ref + marks it.
    c.scan_native_stack = true;
    c.collector().walkRoots(markCallbackForTest, &c);
    std.mem.doNotOptimizeAway(&stack_slots);
    try testing.expect(headerIsMarked(env.heap, ref));
}

test "MarkSweepCollector: a native-stack scan with no known stack top frees nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    defer c.deinit();
    const sz: u32 = header_size + 8;
    for (0..4) |_| {
        const r = try env.heap.allocate(sz);
        const h: ObjectHeader = .{ .kind = .struct_, .info = 0 };
        @memcpy(env.heap.bytes[r .. r + header_size], std.mem.asBytes(&h)[0..header_size]);
    }

    c.scan_native_stack = true;
    c.walkRootsTo(0, markCallbackForTest, &c);
    try testing.expect(c.mark_incomplete);
    c.collector().collect();
    try testing.expectEqual(@as(usize, 0), env.heap.free_list.items.len);
    try testing.expect(!c.mark_incomplete);
}

test "reclamation: sweep frees dead slots (not live), allocate reuses them, cursor bounded (§15.1 chunk 2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 }; // struct { i32 } → payload 8
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    const sz: u32 = header_size + 8;
    var refs: [10]u32 = undefined;
    for (&refs) |*r| {
        r.* = try env.heap.allocate(sz);
        const hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
        @memcpy(env.heap.bytes[r.* .. r.* + header_size], std.mem.asBytes(&hdr)[0..header_size]);
    }
    const cursor_after_allocs = env.heap.cursor;

    // Mark only refs[0] as a root; the other 9 are dead. Sweep frees the
    // 9 dead slots (the live one is NOT enqueued) — proves live exclusion.
    c.markFromRoot(refs[0]);
    c.collector().collect();
    try testing.expectEqual(@as(u32, 1), c.last_stats.survivors);
    try testing.expectEqual(@as(u64, 9 * sz), env.heap.reclaimableBytes());

    // Allocate 9 more same-size objects → all reuse freed slots, so the
    // cursor does NOT grow and the free-list drains to empty.
    for (0..9) |_| _ = try env.heap.allocate(sz);
    try testing.expectEqual(cursor_after_allocs, env.heap.cursor);
    try testing.expectEqual(@as(u64, 0), env.heap.reclaimableBytes());

    // Free-list now empty → the next allocation falls back to bump.
    _ = try env.heap.allocate(sz);
    try testing.expect(env.heap.cursor > cursor_after_allocs);
}

test "reclamation alloc-loop: periodic collection keeps cursor bounded (§15.1 chunk 2 exit)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 }; // struct { i32 } → payload 8
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    const sz: u32 = header_size + 8;
    // Allocate 200 transient same-size objects; collect (sweep-only, no
    // roots → all dead) every 10. Without reclamation the cursor would
    // reach ~200*sz; with exact-size reuse each batch recycles the prior
    // batch's freed slots, so the live span never exceeds one batch.
    var i: u32 = 0;
    while (i < 200) : (i += 1) {
        const ref = try env.heap.allocate(sz);
        const hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
        @memcpy(env.heap.bytes[ref .. ref + header_size], std.mem.asBytes(&hdr)[0..header_size]);
        if ((i + 1) % 10 == 0) c.collector().collect();
    }
    // Bounded near one batch (10*sz) + slack, NOT the 200*sz a leak gives.
    try testing.expect(env.heap.cursor <= heap_mod.Heap.min_align + 15 * sz);
}

test "MarkSweepCollector: array object size decoded from ArrayHeader.length (10.G op_gc cycle 26)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // array<i32 var>; element size = 8 per slot.
    const body = [_]u8{ 0x01, 0x5E, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    const length: u32 = 4;
    const total: u32 = array_header_size + length * 8;
    const ref = try env.heap.allocate(total);
    const ahdr: ArrayHeader = .{
        .header = .{ .kind = .array, .info = 0 },
        .length = length,
    };
    @memcpy(env.heap.bytes[ref .. ref + array_header_size], std.mem.asBytes(&ahdr)[0..array_header_size]);

    // Don't mark → dead.
    c.collector().collect();
    try testing.expectEqual(@as(u32, 1), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 0), c.last_stats.survivors);
    try testing.expectEqual(total, c.last_stats.dead_bytes);
}

test "MarkSweepCollector: mark bit cleared after sweep (10.G op_gc cycle 26)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    const ref = try env.heap.allocate(header_size + 8);
    const hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref .. ref + header_size], std.mem.asBytes(&hdr)[0..header_size]);

    c.markFromRoot(ref);
    // Verify mark bit set before sweep.
    var pre: ObjectHeader = undefined;
    @memcpy(std.mem.asBytes(&pre)[0..header_size], env.heap.bytes[ref .. ref + header_size]);
    try testing.expect((pre.info & mark_bit_mask) != 0);

    c.collector().collect();
    var post: ObjectHeader = undefined;
    @memcpy(std.mem.asBytes(&post)[0..header_size], env.heap.bytes[ref .. ref + header_size]);
    try testing.expectEqual(@as(u32, 0), post.info & mark_bit_mask);
    // Typeidx (low 31 bits) preserved.
    try testing.expectEqual(@as(u32, 0), post.info);
}

test "MarkSweepCollector: allocObject delegates to Heap.allocate (10.G op_gc cycle 26)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    const col = c.collector();
    const ref = col.allocObject(16) orelse return error.UnexpectedAllocFail;
    try testing.expect(ref >= 2);
    try testing.expect(ref % 2 == 0);
}

test "MarkSweepCollector.walkRoots: enumerates operand-stack GcRefs (10.G op_gc cycle 27)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);
    const a = arena.allocator();
    const rt = try a.create(runtime_mod.Runtime);
    rt.* = runtime_mod.Runtime.init(a);

    // Allocate 2 objects so the heap cursor advances.
    const sz: u32 = header_size + 8;
    const ref1 = try env.heap.allocate(sz);
    const hdr1: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref1 .. ref1 + header_size], std.mem.asBytes(&hdr1)[0..header_size]);
    const ref2 = try env.heap.allocate(sz);
    const hdr2: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref2 .. ref2 + header_size], std.mem.asBytes(&hdr2)[0..header_size]);

    // Push ref1 (not ref2) onto operand stack as a Value.ref.
    try rt.pushOperand(.{ .ref = @as(u64, ref1) });

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.bindRuntime(@ptrCast(rt));

    // Collected via the vtable: walkRoots → markFromRoot → collect.
    const Collected = struct {
        var seen: [16]GcRef = undefined;
        var seen_len: usize = 0;
        fn cb(_: *anyopaque, ref: GcRef) void {
            if (seen_len < seen.len) {
                seen[seen_len] = ref;
                seen_len += 1;
            }
        }
    };
    Collected.seen_len = 0;
    const col = c.collector();
    col.walkRoots(Collected.cb, @ptrCast(rt));
    try testing.expectEqual(@as(usize, 1), Collected.seen_len);
    try testing.expectEqual(ref1, Collected.seen[0]);
}

test "MarkSweepCollector.walkRoots: an exception's payload is a root only once an exnref was made for it (ADR-0160)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);
    const a = arena.allocator();
    const rt = try a.create(runtime_mod.Runtime);
    rt.* = runtime_mod.Runtime.init(a);

    const sz: u32 = header_size + 8;
    const hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    const kept = try env.heap.allocate(sz);
    @memcpy(env.heap.bytes[kept .. kept + header_size], std.mem.asBytes(&hdr)[0..header_size]);
    const dropped = try env.heap.allocate(sz);
    @memcpy(env.heap.bytes[dropped .. dropped + header_size], std.mem.asBytes(&hdr)[0..header_size]);

    // `throwOp` keeps every throw in `live_exceptions`. One was caught by
    // `catch_ref` (exnref made); the other by a plain `catch`, which moved
    // its payload to the operand stack, where the program then dropped it.
    const with_ref = try a.create(runtime_mod.Exception);
    with_ref.* = runtime_mod.Exception.init(0, &.{.{ .ref = @as(u64, kept) }});
    with_ref.exnref_made = true;
    const without_ref = try a.create(runtime_mod.Exception);
    without_ref.* = runtime_mod.Exception.init(0, &.{.{ .ref = @as(u64, dropped) }});
    try rt.live_exceptions.append(a, with_ref);
    try rt.live_exceptions.append(a, without_ref);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    defer c.deinit();
    c.bindRuntime(@ptrCast(rt));
    c.collector().walkRoots(markCallbackForTest, &c);
    try testing.expect(headerIsMarked(env.heap, kept));
    try testing.expect(!headerIsMarked(env.heap, dropped));
}

test "MarkSweepCollector.walkRoots: filters i31-tagged + null + out-of-range (10.G op_gc cycle 27)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);
    const a = arena.allocator();
    const rt = try a.create(runtime_mod.Runtime);
    rt.* = runtime_mod.Runtime.init(a);

    // Push a real ref + 3 non-ref junk values that should be filtered.
    const sz: u32 = header_size + 8;
    const ref1 = try env.heap.allocate(sz);
    const hdr1: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref1 .. ref1 + header_size], std.mem.asBytes(&hdr1)[0..header_size]);

    try rt.pushOperand(.{ .ref = @as(u64, ref1) });
    try rt.pushOperand(.{ .ref = 0 }); // null
    try rt.pushOperand(.{ .ref = 0x4242_4243 }); // odd → i31-tagged
    try rt.pushOperand(.{ .ref = 0xDEAD_BEEF_DEAD_BEEF }); // way out of range

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.bindRuntime(@ptrCast(rt));

    const Collected = struct {
        var seen: [16]GcRef = undefined;
        var seen_len: usize = 0;
        fn cb(_: *anyopaque, ref: GcRef) void {
            if (seen_len < seen.len) {
                seen[seen_len] = ref;
                seen_len += 1;
            }
        }
    };
    Collected.seen_len = 0;
    c.collector().walkRoots(Collected.cb, @ptrCast(rt));
    try testing.expectEqual(@as(usize, 1), Collected.seen_len);
    try testing.expectEqual(ref1, Collected.seen[0]);
}

test "MarkSweepCollector.walkRoots: an even in-range value that is not an object start is not reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);
    const a = arena.allocator();
    const rt = try a.create(runtime_mod.Runtime);
    rt.* = runtime_mod.Runtime.init(a);

    // Two live objects so an interior offset is in range and 2-aligned.
    const sz: u32 = header_size + 8;
    const ref1 = try env.heap.allocate(sz);
    const hdr1: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref1 .. ref1 + header_size], std.mem.asBytes(&hdr1)[0..header_size]);
    const ref2 = try env.heap.allocate(sz);
    const hdr2: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref2 .. ref2 + header_size], std.mem.asBytes(&hdr2)[0..header_size]);

    // A real root plus two offsets that pass the cheap filters
    // (even, in [min_align, cursor), 2-aligned) but are NOT object starts: the
    // middle of ref1's header and ref1's payload start. The operand walk must
    // filter them exactly as the native-stack scan does (markIfObjectStart),
    // so marking never writes into an object interior.
    try rt.pushOperand(.{ .ref = @as(u64, ref1) });
    try rt.pushOperand(.{ .ref = @as(u64, ref1) + 2 });
    try rt.pushOperand(.{ .ref = @as(u64, ref1) + header_size });

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.bindRuntime(@ptrCast(rt));

    const Collected = struct {
        var seen: [16]GcRef = undefined;
        var seen_len: usize = 0;
        fn cb(_: *anyopaque, ref: GcRef) void {
            if (seen_len < seen.len) {
                seen[seen_len] = ref;
                seen_len += 1;
            }
        }
    };
    Collected.seen_len = 0;
    c.collector().walkRoots(Collected.cb, @ptrCast(rt));
    try testing.expectEqual(@as(usize, 1), Collected.seen_len);
    try testing.expectEqual(ref1, Collected.seen[0]);
}

test "MarkSweepCollector: rt.globals reftype value reported as root (10.G op_gc cycle 27)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);
    const a = arena.allocator();
    const rt = try a.create(runtime_mod.Runtime);
    rt.* = runtime_mod.Runtime.init(a);

    const sz: u32 = header_size + 8;
    const ref1 = try env.heap.allocate(sz);
    const hdr1: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[ref1 .. ref1 + header_size], std.mem.asBytes(&hdr1)[0..header_size]);

    // Synthesise a 1-global runtime: globals_storage[0] holds the
    // ref Value; globals[0] points at it.
    const storage = try a.alloc(runtime_mod.Value, 1);
    storage[0] = .{ .ref = @as(u64, ref1) };
    const ptrs = try a.alloc(*runtime_mod.Value, 1);
    ptrs[0] = &storage[0];
    rt.globals = ptrs;
    rt.globals_storage = storage;

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.bindRuntime(@ptrCast(rt));

    const Collected = struct {
        var seen: [16]GcRef = undefined;
        var seen_len: usize = 0;
        fn cb(_: *anyopaque, ref: GcRef) void {
            if (seen_len < seen.len) {
                seen[seen_len] = ref;
                seen_len += 1;
            }
        }
    };
    Collected.seen_len = 0;
    c.collector().walkRoots(Collected.cb, @ptrCast(rt));
    try testing.expectEqual(@as(usize, 1), Collected.seen_len);
    try testing.expectEqual(ref1, Collected.seen[0]);
}

test "MarkSweepCollector: transitive trace via struct field (10.G op_gc cycle 28)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // struct { anyref var } — single reftype field (heap reftype per isHeapReftype).
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x6E, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    // Allocate "child" struct first, then "parent" struct holding child's ref.
    const sz: u32 = header_size + 8;
    const child_ref = try env.heap.allocate(sz);
    const child_hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[child_ref .. child_ref + header_size], std.mem.asBytes(&child_hdr)[0..header_size]);

    const parent_ref = try env.heap.allocate(sz);
    const parent_hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[parent_ref .. parent_ref + header_size], std.mem.asBytes(&parent_hdr)[0..header_size]);
    // Parent's field 0 holds child_ref.
    var slot: [8]u8 = undefined;
    std.mem.writeInt(u64, &slot, @as(u64, child_ref), .little);
    @memcpy(env.heap.bytes[parent_ref + header_size .. parent_ref + header_size + 8], &slot);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    // Mark only the parent; child should be marked transitively.
    c.markFromRoot(parent_ref);
    c.collector().collect();

    // Both survived → survivors=2, dead_bytes=0.
    try testing.expectEqual(@as(u32, 2), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 2), c.last_stats.survivors);
    try testing.expectEqual(@as(u32, 0), c.last_stats.dead_bytes);
}

test "MarkSweepCollector: transitive trace via array element (10.G op_gc cycle 28)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // array<anyref var>
    const body = [_]u8{ 0x01, 0x5E, 0x6E, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    // Allocate child struct (no struct typedef in module — fake it with typeidx=0 but ai resolves array_infos[0]).
    // Use array typedef for both: parent is array of 1 element holding child's GcRef.
    const child_sz: u32 = array_header_size + 8;
    const child_ref = try env.heap.allocate(child_sz);
    const child_ahdr: ArrayHeader = .{
        .header = .{ .kind = .array, .info = 0 },
        .length = 1,
    };
    @memcpy(env.heap.bytes[child_ref .. child_ref + array_header_size], std.mem.asBytes(&child_ahdr)[0..array_header_size]);

    const parent_ref = try env.heap.allocate(child_sz);
    const parent_ahdr: ArrayHeader = .{
        .header = .{ .kind = .array, .info = 0 },
        .length = 1,
    };
    @memcpy(env.heap.bytes[parent_ref .. parent_ref + array_header_size], std.mem.asBytes(&parent_ahdr)[0..array_header_size]);
    // Parent's element 0 holds child_ref.
    var slot: [8]u8 = undefined;
    std.mem.writeInt(u64, &slot, @as(u64, child_ref), .little);
    @memcpy(env.heap.bytes[parent_ref + array_header_size .. parent_ref + array_header_size + 8], &slot);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.markFromRoot(parent_ref);
    c.collector().collect();

    try testing.expectEqual(@as(u32, 2), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 2), c.last_stats.survivors);
}

test "MarkSweepCollector: cycle in struct refs terminates (10.G op_gc cycle 28)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x6E, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    const sz: u32 = header_size + 8;
    const a_ref = try env.heap.allocate(sz);
    const a_hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[a_ref .. a_ref + header_size], std.mem.asBytes(&a_hdr)[0..header_size]);
    const b_ref = try env.heap.allocate(sz);
    const b_hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[b_ref .. b_ref + header_size], std.mem.asBytes(&b_hdr)[0..header_size]);
    // a.field0 = b; b.field0 = a → cycle.
    var slot_a: [8]u8 = undefined;
    std.mem.writeInt(u64, &slot_a, @as(u64, b_ref), .little);
    @memcpy(env.heap.bytes[a_ref + header_size .. a_ref + header_size + 8], &slot_a);
    var slot_b: [8]u8 = undefined;
    std.mem.writeInt(u64, &slot_b, @as(u64, a_ref), .little);
    @memcpy(env.heap.bytes[b_ref + header_size .. b_ref + header_size + 8], &slot_b);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.markFromRoot(a_ref); // would loop forever without the mark-bit push guard
    c.collector().collect();

    try testing.expectEqual(@as(u32, 2), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 2), c.last_stats.survivors);
}

test "MarkSweepCollector: i32 field NOT traced as reftype (10.G op_gc cycle 28)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // struct { i32 var } — non-reftype field; the slot's u64 value
    // happens to fall in heap range but should NOT be followed.
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    const sz: u32 = header_size + 8;
    const survivor_ref = try env.heap.allocate(sz);
    const survivor_hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[survivor_ref .. survivor_ref + header_size], std.mem.asBytes(&survivor_hdr)[0..header_size]);

    const decoy_ref = try env.heap.allocate(sz);
    const decoy_hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
    @memcpy(env.heap.bytes[decoy_ref .. decoy_ref + header_size], std.mem.asBytes(&decoy_hdr)[0..header_size]);

    // survivor.field0 = decoy_ref as if it were a heap address;
    // because the field's valtype is i32 (non-reftype), trace
    // should NOT follow.
    var slot: [8]u8 = undefined;
    std.mem.writeInt(u64, &slot, @as(u64, decoy_ref), .little);
    @memcpy(env.heap.bytes[survivor_ref + header_size .. survivor_ref + header_size + 8], &slot);

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.markFromRoot(survivor_ref);
    c.collector().collect();

    // Only survivor marked; decoy is dead.
    try testing.expectEqual(@as(u32, 2), c.last_stats.objects_seen);
    try testing.expectEqual(@as(u32, 1), c.last_stats.survivors);
    try testing.expectEqual(sz, c.last_stats.dead_bytes);
}

test "MarkSweepCollector: a mark the work list cannot finish frees nothing and leaves no mark bit set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // struct { anyref } — refs[2] holds refs[1], which holds refs[0].
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x6E, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    env.heap.scratch = failing.allocator();

    const sz: u32 = header_size + 8;
    var refs: [3]GcRef = undefined;
    var prev: GcRef = heap_mod.null_ref;
    for (&refs) |*r| {
        r.* = try env.heap.allocate(sz);
        const hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
        @memcpy(env.heap.bytes[r.* .. r.* + header_size], std.mem.asBytes(&hdr)[0..header_size]);
        var slot: [8]u8 = undefined;
        std.mem.writeInt(u64, &slot, @as(u64, prev), .little);
        @memcpy(env.heap.bytes[r.* + header_size .. r.* + header_size + 8], &slot);
        prev = r.*;
    }

    // The work list's first allocation fails: the head is marked, nothing traced.
    failing.fail_index = failing.alloc_index;
    var c = MarkSweepCollector.init(env.heap, &env.gti);
    c.markFromRoot(refs[2]);
    try testing.expect(c.mark_incomplete);
    c.collector().collect();
    // refs[0] and refs[1] are unmarked but live: no slot may be reused.
    try testing.expectEqual(@as(usize, 0), env.heap.free_list.items.len);
    for (refs) |r| try testing.expect(!headerIsMarked(env.heap, r));

    // So the next collection, on the same collector, traces the whole chain,
    // not stopping at a header still marked from the incomplete one.
    failing.fail_index = std.math.maxInt(usize);
    c.markFromRoot(refs[2]);
    c.collector().collect();
    try testing.expectEqual(@as(u32, 3), c.last_stats.survivors);
}

test "MarkSweepCollector: marking a long chain does not recurse on the native stack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // struct { anyref } — one reftype field, so a node links to the next.
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x6E, 0x01 };
    const env = try buildArenaedHeap(&arena, &body);

    const n: u32 = 50000;
    const sz: u32 = header_size + 8;
    var prev: u32 = heap_mod.null_ref; // first node's field 0 is null
    var head: u32 = heap_mod.null_ref;
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const ref = try env.heap.allocate(sz);
        const hdr: ObjectHeader = .{ .kind = .struct_, .info = 0 };
        @memcpy(env.heap.bytes[ref .. ref + header_size], std.mem.asBytes(&hdr)[0..header_size]);
        var slot: [8]u8 = undefined;
        std.mem.writeInt(u64, &slot, @as(u64, prev), .little);
        @memcpy(env.heap.bytes[ref + header_size .. ref + header_size + 8], &slot);
        prev = ref;
        head = ref;
    }

    var c = MarkSweepCollector.init(env.heap, &env.gti);
    const Ctx = struct { c: *MarkSweepCollector, head: GcRef };
    var ctx = Ctx{ .c = &c, .head = head };
    const Run = struct {
        fn go(x: *Ctx) void {
            x.c.markFromRoot(x.head);
        }
    };
    // A pinned 1 MiB stack: a recursive mark (≥3 native frames per node, so
    // ≥3 MiB for n here) overflows it regardless of the process's `ulimit -s`;
    // the iterative mark marks all n nodes in O(1) native frames. 1 MiB clears
    // the test binary's static-TLS floor on every supported host.
    const t = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Run.go, .{&ctx});
    t.join();

    c.collector().collect();
    try testing.expectEqual(n, c.last_stats.objects_seen);
    try testing.expectEqual(n, c.last_stats.survivors);
}
