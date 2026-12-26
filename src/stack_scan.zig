//! Conservative native-stack root scanning for mid-script GC (issue #1 Phase 7,
//! docs/threads/P7-gc-design.md, M1 item (a)).
//!
//! The precise tracing GC (`gc.zig` + `../zig-gc`) can mark every heap reference
//! it knows about, but a *running* tree-walker holds live `Value`s as ordinary
//! Zig locals and machine registers that a precise collector cannot see. Until
//! now collection was therefore only sound at quiescent points (the top of
//! `evaluate`, microtask boundaries) where the native stack holds no mutator
//! `Value`s. This module lifts that restriction for the **collecting thread**:
//! it spills callee-saved registers, captures the current stack pointer, and
//! conservatively marks every machine word in the live stack range that points
//! into a managed GC cell (`zig-gc`'s `Visitor.markConservativeWord`). A `Value`
//! has a tag above its pointer, so each word is unboxed first: the collector
//! knows plain addresses only.
//!
//! Over-scanning is safe — a stale word that happens to point at an otherwise
//! dead cell merely retains it for one extra cycle (a bounded false retention,
//! standard for conservative roots). Under-scanning frees live objects, so the
//! scanned range must cover every native frame that can hold a `Value`: from
//! the current SP up to the outermost JS-execution frame, captured by `enter()`.
//!
//! Scope: the collecting thread scans its own live stack (`scan`), and any peer
//! shared-realm `Thread` that has parked at a GIL checkpoint publishes its
//! frozen range so the collector can root it too (`beginPark` / `scanRecord`,
//! walked via `gil.park_records`). Each thread's range is clamped to its OS
//! stack bounds (`registerThreadBounds`) so the conservative pass never reads
//! outside the real stack mapping. Mid-script collection still requires every
//! peer to be parked (`Context.collectMidScript`); the non-blocking
//! safepoint protocol for *running* parallel mutators is M3
//! (`root_handshake.zig`).

const std = @import("std");
const builtin = @import("builtin");
const NanBox = @import("nanbox.zig").NanBox;

/// High address (outermost JS frame) of the current thread's live stack region,
/// captured by `enter()` at the realm's execution entry points. `null` means no
/// scan boundary is registered, so `scan()` is a no-op and collection falls back
/// to its quiescent-only behavior — the safe default for any thread or entry
/// path that has not opted in.
threadlocal var stack_high: ?usize = null;

/// Whether this build target has a register-spill + SP-capture implementation.
/// On unsupported targets `scan()` refuses to run (returns false) so the engine
/// keeps mid-script collection disabled rather than risk missing a live `Value`
/// stranded in a callee-saved register.
pub const supported = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be, .x86_64 => true,
    else => false,
};

/// The current thread's OS stack bounds, discovered once via the platform
/// threading API: `base` is the highest address (the stack base; the stack
/// grows down from here) and `limit` is the lowest mapped address. `0` means
/// "not discovered yet" or "unavailable on this platform". Recorded lazily by
/// `enter()`, so every thread that runs JS — the main thread via `evaluate`, a
/// spawned `Thread` via `threadMain` — publishes its bounds the first time it
/// becomes a scan participant, without any extra wiring at the spawn sites.
///
/// Bounds make conservative scanning *safe* and more *complete* for arbitrary
/// native frames (issue #1, the Layer-C "per-thread stack-bound registration"
/// blocker in docs/threads/limits.md):
///   - Safety: the scan range is clamped to `[limit, base]`, so a stale or
///     unusual frame address can never make the scan read memory
///     outside the real stack mapping (which would fault or mark garbage).
///   - Completeness: a thread parked with no JS-entry frame registered
///     (`stack_high == null`) is scanned from its current SP up to the true
///     stack base instead of yielding an empty range, so native frames between
///     JS invocations still root their live cells.
threadlocal var os_stack_base: usize = 0;
threadlocal var os_stack_limit: usize = 0;

const StackBounds = struct { base: usize, limit: usize };

// macOS / BSD expose the base (highest) address and the size directly. On
// Darwin libSystem is always linked, so these resolve without an explicit
// `linkLibC`. The Linux path is gated on `link_libc` because the freestanding
// `std.Thread` build has no libc to resolve `pthread_getattr_np` against.
extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;
extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;
extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstack(attr: *const std.c.pthread_attr_t, addr: *?*anyopaque, size: *usize) c_int;
extern "c" fn pthread_attr_destroy(attr: *std.c.pthread_attr_t) c_int;
extern "kernel32" fn GetCurrentThreadStackLimits(low_limit: *usize, high_limit: *usize) callconv(.winapi) void;

/// Query the running thread's OS stack bounds, or `null` if the platform does
/// not expose them. Only the branch matching `builtin.os.tag` is compiled, so
/// platform-specific externs are never referenced on other targets.
fn queryOsBounds() ?StackBounds {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => {
            const self = std.c.pthread_self();
            const base = @intFromPtr(pthread_get_stackaddr_np(self) orelse return null);
            const size = pthread_get_stacksize_np(self);
            if (base == 0 or size == 0 or size > base) return null;
            return .{ .base = base, .limit = base - size };
        },
        .linux => {
            if (!builtin.link_libc) return null;
            var attr: std.c.pthread_attr_t = undefined;
            if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return null;
            defer _ = pthread_attr_destroy(&attr);
            var addr: ?*anyopaque = null;
            var size: usize = 0;
            if (pthread_attr_getstack(&attr, &addr, &size) != 0) return null;
            // Linux reports the *lowest* address; the base is `addr + size`.
            const low = @intFromPtr(addr orelse return null);
            if (low == 0 or size == 0) return null;
            return .{ .base = low + size, .limit = low };
        },
        .windows => {
            var low: usize = 0;
            var high: usize = 0;
            GetCurrentThreadStackLimits(&low, &high);
            if (low == 0 or high <= low) return null;
            return .{ .base = high, .limit = low };
        },
        else => return null,
    }
}

/// Discover and record this thread's OS stack bounds. Idempotent and cheap
/// after the first successful call (the platform query is skipped once `base`
/// is known). Safe to call from any thread that may become a GC scan
/// participant; a platform without bounds support leaves the fields `0` and the
/// scanner falls back to its frame-address-only behavior.
pub fn registerThreadBounds() void {
    if (os_stack_base != 0) return;
    if (queryOsBounds()) |b| {
        os_stack_limit = b.limit;
        // Publish `base` last: a non-zero `base` is the "bounds ready" flag.
        @atomicStore(usize, &os_stack_base, b.base, .release);
    }
}

/// Clamp a `[lo, high]` conservative-scan range to the thread's known OS stack
/// bounds. A `high` of 0 with known bounds falls back to the stack base so a
/// frame-less parked thread still scans its native frames. Returns the clamped
/// pair; when no bounds are known the range is returned unchanged.
fn clampToBounds(lo: usize, high: usize) struct { lo: usize, high: usize } {
    const base = os_stack_base;
    if (base == 0) return .{ .lo = lo, .high = high };
    var h = if (high == 0) base else high;
    if (h > base) h = base;
    var l = lo;
    if (l < os_stack_limit) l = os_stack_limit;
    return .{ .lo = l, .high = h };
}

/// Register the current frame as the high boundary of the stack region to scan.
/// Call at the outermost JS-execution entry on a thread (`evaluate`,
/// `evaluateModule`, a spawned `Thread`'s body) so every nested interpreter
/// frame falls inside `[sp, stack_high]` at collection time. Returns the prior
/// boundary; pass it to `leave()` so nested entry points restore it.
///
/// `frame_addr` should be `@frameAddress()` of the entry function — a high
/// address on the (downward-growing) native stack that stays valid for the
/// lifetime of that call, i.e. for as long as any nested frame can run JS.
pub fn enter(frame_addr: usize) ?usize {
    // Lazily record this thread's OS stack bounds the first time it becomes a
    // scan participant. `enter()` is the one call every JS-running thread makes
    // at its outermost frame, so no extra wiring is needed at the spawn sites.
    registerThreadBounds();
    const prev = stack_high;
    // On downward-growing stacks, a reentrant `enter()` has a lower frame
    // address than the outer entry. Keep the highest (outermost) boundary so
    // nested JS invocations never exclude outer frames from root scanning.
    if (prev == null or frame_addr > prev.?) stack_high = frame_addr;
    return prev;
}

/// Restore the boundary saved by a matching `enter()`.
pub fn leave(prev: ?usize) void {
    stack_high = prev;
}

/// Whether a scan boundary is currently registered on this thread.
pub fn active() bool {
    return stack_high != null;
}

/// A parked thread's published conservative-scan range, so a *different* thread
/// holding the GIL can root the parked thread's native stack + callee-saved
/// registers during a mid-script collection (issue #1 Phase 7, the multi-thread
/// safepoint protocol). Each thread owns one of these as a threadlocal and
/// registers its address with the `Gil` (see `gil.zig`); the collector walks the
/// registry. `parked` gates whether the range is meaningful. All fields are
/// written before the parking thread releases the GIL and read after the
/// collector acquires it, so the GIL mutex supplies the happens-before edge.
pub const ParkScan = struct {
    parked: bool = false,
    lo: usize = 0,
    high: usize = 0,
    regs: [spill_count]usize = @splat(0),
};

threadlocal var tl_park: ParkScan = .{};

/// This thread's park record (stable address for the thread's lifetime).
pub fn parkRecord() *ParkScan {
    return &tl_park;
}

/// Publish this thread's live stack range + spilled callee-saved registers and
/// mark it parked, immediately before releasing the GIL to block. The collector
/// scans `[lo, high]` plus `regs`. A no-op-ish publish (empty range) is fine when
/// no boundary is registered — the collector just finds nothing.
///
/// Must be `inline` so `spillRegisters` and `currentSp()` capture the caller's
/// live callee-saved registers and stack frame rather than an ephemeral callee
/// frame that pops before the caller blocks.
pub inline fn beginPark() void {
    // Ensure OS stack bounds are populated even for embedder/worker threads
    // that park before entering JS via `enter()`.
    registerThreadBounds();
    spillRegisters(&tl_park.regs);
    const sp = currentSp();
    // Clamp to the OS stack bounds: defends the collector against a wild `high`
    // and, when this thread parked with no JS-entry frame, falls back to the
    // real stack base instead of publishing an empty `[sp, sp]` range.
    const r = clampToBounds(sp, stack_high orelse 0);
    tl_park.lo = r.lo;
    tl_park.high = if (r.high == 0) sp else r.high;
    @atomicStore(bool, &tl_park.parked, true, .release);
}

/// Mark this thread no longer parked, immediately after reacquiring the GIL.
pub fn endPark() void {
    @atomicStore(bool, &tl_park.parked, false, .release);
}

/// Whether the given (other thread's) record is currently parked.
pub fn isParked(rec: *const ParkScan) bool {
    return @atomicLoad(bool, &rec.parked, .acquire);
}

/// Conservatively mark a parked thread's published stack range + registers.
/// Mirrors `scan()` but operates on a foreign, frozen stack (the parked thread
/// cannot run until the collecting thread releases the GIL).
pub fn scanRecord(rec: *const ParkScan, v: anytype) void {
    for (rec.regs) |word| markWord(v, word);
    if (rec.high <= rec.lo) return;
    const wsz = @sizeOf(usize);
    const lo = std.mem.alignForward(usize, rec.lo, wsz);
    if (lo >= rec.high) return;
    markWords(v, @ptrFromInt(lo), (rec.high - lo) / wsz);
}

inline fn markWord(v: anytype, word: usize) void {
    v.markConservativeWord(NanBox.conservativeAddress(word));
}

fn markWords(v: anytype, start: [*]const usize, count: usize) void {
    for (start[0..count]) |word| markWord(v, word);
}

/// Callee-saved general-purpose + FP/SIMD registers per target ABI. A live
/// `Value` word can sit in a GPR or FP/SIMD callee-saved register (`d8–d15` on
/// AArch64, `xmm6–xmm15` on Win64 x86-64) across collection, so we spill all of
/// them into the buffer and mark them explicitly (#500 / #1252 / #150).
pub const spill_count: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => 11 + 8, // x19–x28, x29 (fp), d8–d15
    .x86_64 => if (builtin.os.tag == .windows) 8 + 20 else 6, // Win64 adds rdi, rsi, xmm6–xmm15 (10 * 16B = 20 usize)
    else => 1,
};

inline fn spillRegisters(buf: *[spill_count]usize) void {
    switch (builtin.cpu.arch) {
        .aarch64, .aarch64_be => asm volatile (
            \\stp x19, x20, [%[b], #0]
            \\stp x21, x22, [%[b], #16]
            \\stp x23, x24, [%[b], #32]
            \\stp x25, x26, [%[b], #48]
            \\stp x27, x28, [%[b], #64]
            \\str x29, [%[b], #80]
            \\stp d8, d9, [%[b], #88]
            \\stp d10, d11, [%[b], #104]
            \\stp d12, d13, [%[b], #120]
            \\stp d14, d15, [%[b], #136]
            :
            : [b] "r" (buf),
            : .{ .memory = true }),
        // Spill each callee-saved register to a memory output (a per-register
        // `=m` slot, so the source registers are never clobbered mid-sequence),
        // then copy into `buf`. On Windows x64 (`builtin.os.tag == .windows`),
        // `rdi`, `rsi`, and `xmm6–xmm15` are also callee-saved (#500 / #1252 / #150).
        .x86_64 => {
            var r0: usize = undefined;
            var r1: usize = undefined;
            var r2: usize = undefined;
            var r3: usize = undefined;
            var r4: usize = undefined;
            var r5: usize = undefined;
            if (comptime builtin.os.tag == .windows) {
                var r6: usize = undefined;
                var r7: usize = undefined;
                var xmm_buf: [20]usize align(16) = undefined;
                asm volatile (
                    \\movq %%rbx, %[r0]
                    \\movq %%rbp, %[r1]
                    \\movq %%r12, %[r2]
                    \\movq %%r13, %[r3]
                    \\movq %%r14, %[r4]
                    \\movq %%r15, %[r5]
                    \\movq %%rdi, %[r6]
                    \\movq %%rsi, %[r7]
                    \\movdqu %%xmm6, 0(%[xb])
                    \\movdqu %%xmm7, 16(%[xb])
                    \\movdqu %%xmm8, 32(%[xb])
                    \\movdqu %%xmm9, 48(%[xb])
                    \\movdqu %%xmm10, 64(%[xb])
                    \\movdqu %%xmm11, 80(%[xb])
                    \\movdqu %%xmm12, 96(%[xb])
                    \\movdqu %%xmm13, 112(%[xb])
                    \\movdqu %%xmm14, 128(%[xb])
                    \\movdqu %%xmm15, 144(%[xb])
                    : [r0] "=m" (r0),
                      [r1] "=m" (r1),
                      [r2] "=m" (r2),
                      [r3] "=m" (r3),
                      [r4] "=m" (r4),
                      [r5] "=m" (r5),
                      [r6] "=m" (r6),
                      [r7] "=m" (r7),
                    : [xb] "r" (&xmm_buf),
                    : .{ .memory = true });
                buf[0] = r0;
                buf[1] = r1;
                buf[2] = r2;
                buf[3] = r3;
                buf[4] = r4;
                buf[5] = r5;
                buf[6] = r6;
                buf[7] = r7;
                @memcpy(buf[8..28], &xmm_buf);
            } else {
                asm volatile (
                    \\movq %%rbx, %[r0]
                    \\movq %%rbp, %[r1]
                    \\movq %%r12, %[r2]
                    \\movq %%r13, %[r3]
                    \\movq %%r14, %[r4]
                    \\movq %%r15, %[r5]
                    : [r0] "=m" (r0),
                      [r1] "=m" (r1),
                      [r2] "=m" (r2),
                      [r3] "=m" (r3),
                      [r4] "=m" (r4),
                      [r5] "=m" (r5),
                    :
                    : .{ .memory = true });
                buf[0] = r0;
                buf[1] = r1;
                buf[2] = r2;
                buf[3] = r3;
                buf[4] = r4;
                buf[5] = r5;
            }
        },
        else => buf[0] = 0,
    }
}

inline fn currentSp() usize {
    return switch (builtin.cpu.arch) {
        .aarch64, .aarch64_be => asm volatile ("mov %[o], sp"
            : [o] "=r" (-> usize),
        ),
        .x86_64 => asm volatile ("movq %%rsp, %[o]"
            : [o] "=r" (-> usize),
        ),
        else => @intFromPtr(@as(*const u8, @ptrCast(&stack_high))),
    };
}

/// True when the current native stack pointer is within `margin` bytes of this
/// thread's registered OS stack limit — i.e. a few more native frames could
/// run off the end and fault the guard page. The interpreter's call guard uses
/// this to throw `RangeError: Maximum call stack size exceeded` *before* the
/// tree-walker's native recursion overflows, turning a process-killing
/// segfault into a catchable JS error on whichever thread is recursing.
///
/// Returns false when bounds are unknown (no `registerThreadBounds` yet) or the
/// target is unsupported, so the caller's logical depth counter stays the sole
/// guard there. Because each JS call uses only a handful of small native frames
/// in a normal build, the depth counter is reached long before the stack nears
/// its limit; this check only bites when frames are unusually large (e.g. a
/// ThreadSanitizer build, deep host callbacks), exactly where the fixed depth
/// limit would otherwise let the native stack overflow first.
pub fn nearLimit(margin: usize) bool {
    if (!supported) return false;
    const limit = os_stack_limit;
    if (limit == 0) return false;
    const sp = currentSp();
    // Downward-growing stack: the closer `sp` is to `limit`, the less headroom.
    return sp <= limit +| margin;
}

/// Recursion over source nesting shallower than this never probes the stack,
/// so ordinary code pays one comparison per level (#934).
pub const nesting_check_floor: usize = 32;

/// Stack held in reserve when a walker refuses to recurse deeper: enough to
/// unwind and raise the error. Matches the interpreter's call guard, with the
/// same wider margin for ThreadSanitizer's larger frames.
pub const nesting_redzone: usize = if (builtin.sanitize_thread) 1 << 20 else 1 << 18;

/// Past the floor a walker probes only at multiples of this depth, because the
/// probe reads a thread-local. A walker descends one level at a time, so it
/// passes every multiple on the way down and runs fewer levels unprobed than
/// the floor already allows.
pub const nesting_probe_interval: usize = 8;

comptime {
    std.debug.assert(std.math.isPowerOfTwo(nesting_probe_interval));
    std.debug.assert(nesting_check_floor % nesting_probe_interval == 0);
    std.debug.assert(conservative_nesting_depth % nesting_probe_interval == 0);
}

/// Where this thread's stack bounds are unknown, the depth a walker stops at
/// instead of probing. Sized so even a Debug build on a 1 MiB stack -- the
/// smallest default a supported host gives a thread -- stops before
/// overflowing, since nothing else protects it there.
pub const conservative_nesting_depth: usize = 256;

/// Whether a walker already `depth` levels into a recursion that follows source
/// nesting must stop before the native stack overflows (#934). Deeply nested
/// source segfaulted the process; walkers use this to fail with
/// `error.StackExhausted` instead, which JavaScript sees as the same catchable
/// `RangeError` as runaway call recursion.
///
/// The probe is the stack pointer against this thread's real bounds, not a
/// fixed depth, because the stack a level costs varies by walker, by build mode
/// and by thread: a fixed limit safe for all of them would reject valid code.
pub fn nestingExhausted(depth: usize) bool {
    if (depth < nesting_check_floor or depth & (nesting_probe_interval - 1) != 0) return false;
    const limit = if (supported) os_stack_limit else 0;
    if (limit == 0) return depth >= conservative_nesting_depth;
    return currentSp() <= limit +| nesting_redzone;
}

/// Bytes a walker may descend below the frame that began it where this
/// thread's stack bounds are unknown: the byte form of
/// `conservative_nesting_depth`, for walkers that compare stack addresses
/// rather than count levels.
pub const conservative_nesting_bytes: usize = 1 << 18;

/// The stack address at or below which a recursive walker on this thread must
/// stop descending: the stack limit plus `nesting_redzone`. A walker reads it
/// once when it begins, so each level costs one comparison with
/// `stackAddress()` instead of a thread-local read. Without known bounds the
/// floor sits `conservative_nesting_bytes` below the caller. Only meaningful on
/// the thread that computed it.
pub fn nestingStackFloor() usize {
    registerThreadBounds();
    const limit = if (supported) os_stack_limit else 0;
    if (limit != 0) return limit +| nesting_redzone;
    return stackAddress() -| conservative_nesting_bytes;
}

/// The current stack position, comparable with `nestingStackFloor()`.
pub inline fn stackAddress() usize {
    return if (supported) currentSp() else @frameAddress();
}

/// Whether `nearLimit` can actually protect this thread — i.e. the target is
/// supported and the OS stack bounds were registered. When false, the native
/// stack-pointer probe is blind, so the caller must fall back to a conservative
/// logical call-depth cap rather than trusting a large one.
pub fn boundsKnown() bool {
    return supported and os_stack_limit != 0;
}

/// Conservatively mark the current thread's live stack as GC roots, using
/// `v.markConservativeWord` from the `zig-gc` `Visitor`. Returns false (a
/// no-op) when no boundary is registered or the target is unsupported — the
/// caller treats that as "stack roots unavailable" and must not collect while
/// the native stack holds live `Value`s.
///
/// Callee-saved registers are spilled into a local buffer that lives within the
/// scanned range, and caller-saved registers holding live values across the
/// collection call are spilled to the stack by the ABI, so both are covered.
pub fn scan(v: anytype) bool {
    // Route through a `noinline` trampoline so the compiler flushes all
    // caller-saved registers to the stack before `spillRegisters` + stack scan.
    return @call(.never_inline, scanNoInline, .{v});
}

fn scanNoInline(v: anytype) bool {
    if (!supported) return false;
    // A scan needs an upper bound: either the registered JS-entry frame or, for
    // a thread with no frame registered, the OS stack base. With neither, fall
    // back to quiescent-only behavior.
    if (stack_high == null and os_stack_base == 0) return false;

    // Force callee-saved registers onto the stack and mark them directly
    // (mirroring `scanRecord`), so even red-zone or frame-layout optimizations
    // cannot skip a spilled callee-saved root.
    var regs: [spill_count]usize = undefined;
    spillRegisters(&regs);
    for (regs) |word_val| markWord(v, word_val);

    // Real current stack pointer: the lowest live address. Everything from here
    // up to `high` is a live frame (downward-growing stacks: aarch64/x86_64).
    const sp = currentSp();
    const clamped = clampToBounds(sp, stack_high orelse 0);
    const lo_raw = clamped.lo;
    const high = clamped.high;
    if (sp == 0 or high == 0 or lo_raw >= high) {
        std.mem.doNotOptimizeAway(&regs);
        return true;
    }

    // Word-align the low bound; `markConservativeWord` reads each slot as a
    // `usize`, so the start must be `@alignOf(usize)`-aligned.
    const word = @sizeOf(usize);
    const lo = std.mem.alignForward(usize, lo_raw, word);
    if (lo >= high) {
        std.mem.doNotOptimizeAway(&regs);
        return true;
    }
    markWords(v, @ptrFromInt(lo), (high - lo) / word);

    // Keep the spill buffer materialized until after the scan reads it.
    std.mem.doNotOptimizeAway(&regs);
    return true;
}

test "stack_scan: enter/leave nest and restore" {
    try std.testing.expect(!active());
    var anchor: usize = undefined;
    const prev = enter(@intFromPtr(&anchor));
    try std.testing.expect(active());
    try std.testing.expect(prev == null);
    leave(prev);
    try std.testing.expect(!active());
}

test "stack_scan: OS bounds contain the live frame" {
    // Skip on platforms where bounds discovery is unavailable.
    registerThreadBounds();
    if (os_stack_base == 0) return error.SkipZigTest;
    try std.testing.expect(os_stack_limit < os_stack_base);
    var anchor: usize = undefined;
    const frame = @intFromPtr(&anchor);
    try std.testing.expect(frame >= os_stack_limit);
    try std.testing.expect(frame < os_stack_base);
    // The current SP is also inside the bounds and below the frame address.
    if (supported) {
        const sp = currentSp();
        try std.testing.expect(sp >= os_stack_limit and sp < os_stack_base);
        try std.testing.expect(sp <= frame);
    }
}

test "stack_scan: clampToBounds is a no-op for an in-range range but caps a wild high" {
    registerThreadBounds();
    if (os_stack_base == 0) return error.SkipZigTest;
    const base = os_stack_base;
    const limit = os_stack_limit;
    // In-range range passes through unchanged.
    const mid = limit + (base - limit) / 2;
    const ok = clampToBounds(mid, base - 16);
    try std.testing.expectEqual(mid, ok.lo);
    try std.testing.expectEqual(base - 16, ok.high);
    // A high above the base is capped to the base; a lo below the limit is
    // raised to the limit — the conservative pass can then never read outside
    // the real stack mapping.
    const wild = clampToBounds(limit -% 4096, base + 4096);
    try std.testing.expectEqual(limit, wild.lo);
    try std.testing.expectEqual(base, wild.high);
    // A zero high (no JS-entry frame) falls back to the stack base.
    const frameless = clampToBounds(mid, 0);
    try std.testing.expectEqual(base, frameless.high);
}

test "stack_scan: park publishes a bounded, non-empty range" {
    registerThreadBounds();
    if (os_stack_base == 0) return error.SkipZigTest;
    var anchor: usize = undefined;
    const saved = enter(@intFromPtr(&anchor));
    defer leave(saved);
    beginPark();
    defer endPark();
    const rec = parkRecord();
    try std.testing.expect(isParked(rec));
    try std.testing.expect(rec.lo >= os_stack_limit);
    try std.testing.expect(rec.high <= os_stack_base);
    try std.testing.expect(rec.high > rec.lo);
}

test "stack_scan: ABI spill_count covers every callee-saved GPR and scan marks spilled registers (#500 / #1252)" {
    const expected_spills: usize = switch (builtin.cpu.arch) {
        .aarch64, .aarch64_be => 11,
        .x86_64 => if (builtin.os.tag == .windows) 8 else 6,
        else => 1,
    };
    try std.testing.expectEqual(expected_spills, spill_count);

    var anchor: usize = 0x1234_5678;
    const saved = enter(@intFromPtr(&anchor));
    defer leave(saved);

    const Counter = struct {
        words: usize = 0,
        pub fn markConservativeWord(self: *@This(), _: usize) void {
            self.words += 1;
        }
    };
    var counter = Counter{};
    const ran = scan(&counter);
    if (supported) {
        try std.testing.expect(ran);
        // The registers, and at least the frame that holds `anchor`.
        try std.testing.expect(counter.words > spill_count);
    }
}

test "stack_scan: a value that is live only in boxed form is a root" {
    const Finder = struct {
        address: usize,
        found: usize = 0,
        pub fn markConservativeWord(self: *@This(), word: usize) void {
            if (word == self.address) self.found += 1;
        }
    };
    // No cell has these addresses; the scan only compares words.
    const address: usize = 0x1234_5678_9ab0;
    const cell: *anyopaque = @ptrFromInt(address);
    for ([_]NanBox{ NanBox.encodeObject(cell), NanBox.encodeString(cell) }) |boxed| {
        var record: ParkScan = .{ .parked = true };
        record.regs[0] = boxed.bits();
        var in_register: Finder = .{ .address = address };
        scanRecord(&record, &in_register);
        try std.testing.expectEqual(@as(usize, 1), in_register.found);

        const frame = [_]usize{ 7, boxed.bits(), address + 8 };
        record = .{ .parked = true, .lo = @intFromPtr(&frame), .high = @intFromPtr(&frame) + @sizeOf(@TypeOf(frame)) };
        var on_stack: Finder = .{ .address = address };
        scanRecord(&record, &on_stack);
        try std.testing.expectEqual(@as(usize, 1), on_stack.found);
    }
    // Words that are no pointers stay as they are.
    for ([_]usize{ 0, address, NanBox.encodeUndefined().bits(), NanBox.encodeBool(true).bits(), NanBox.encodeNumber(-1.5).bits() }) |word|
        try std.testing.expectEqual(word, NanBox.conservativeAddress(word));
}
