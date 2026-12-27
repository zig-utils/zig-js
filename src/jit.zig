//! Architecture-neutral foundations for the baseline native tier.
//!
//! This module owns executable mappings and their write-to-execute transition.
//! Backends emit bytes through `writableBytes`, publish once, and thereafter
//! only retain the immutable `executableBytes` view. Unsupported targets return
//! `error.UnsupportedTarget`, leaving bytecode execution unchanged.

const std = @import("std");
const builtin = @import("builtin");
const diagnostic_site = @import("diagnostic_site.zig");

const aarch64 = @import("jit/aarch64.zig");
pub const bounds_check = @import("jit/bounds_check.zig");
const code_cache = @import("jit/code_cache.zig");
pub const compile_queue = @import("jit/compile_queue.zig");
pub const cost_model = @import("jit/cost_model.zig");
pub const escape_analysis = @import("jit/escape_analysis.zig");
const executable_memory = @import("jit/executable_memory.zig");
pub const inlining = @import("jit/inlining.zig");
pub const licm = @import("jit/licm.zig");
pub const load_store_forwarding = @import("jit/load_store_forwarding.zig");
const native_observability = @import("jit/native_observability.zig");
pub const optimizer_fuzz = @import("jit/optimizer_fuzz.zig");
pub const packed_array_kernels = @import("jit/packed_array_kernels.zig");
pub const regalloc = @import("jit/regalloc.zig");
pub const representation = @import("jit/representation.zig");
pub const scalar_replacement = @import("jit/scalar_replacement.zig");
pub const soak = @import("jit/soak.zig");
pub const string_simd = @import("jit/string_simd.zig");
pub const tier_policy = @import("jit/tier_policy.zig");
pub const typed_array_simd = @import("jit/typed_array_simd.zig");

pub const CodeCache = code_cache.CodeCache;
pub const CodeCacheConfig = code_cache.Config;
pub const CodeCacheSnapshot = code_cache.Snapshot;
pub const CodeCacheEntryKind = code_cache.EntryKind;
pub const CodeCacheHandle = code_cache.Handle;
pub const CodeCacheEvictionReport = code_cache.EvictionReport;
pub const CodeCacheObservabilityBinding = code_cache.ObservabilityBinding;
pub const CodeCacheArtifactDescriptor = code_cache.ArtifactDescriptor;
pub const maxExecutableMappingBytes = executable_memory.maxMappingBytes;
pub const setMaxExecutableMappingBytes = executable_memory.setMaxMappingBytes;
pub const reclaimIdleCodeSlabs = executable_memory.reclaimIdleSlabs;

pub const NativeCodePublisher = native_observability.Publisher;
pub const NativeCodeArtifact = native_observability.Artifact;
pub const NativePcLocation = native_observability.PcLocation;
pub const NativeSourcePosition = native_observability.SourcePosition;
pub const NativeUnwindPlan = native_observability.UnwindPlan;
pub const NativeCodePublicationError = native_observability.PublishError;
pub const NativeSignalSafeBuffers = native_observability.SignalSafeBuffers;
pub const NativeSignalSafeSnapshot = native_observability.SignalSafeSnapshot;
pub const NativeSignalSafeLookupError = native_observability.SignalSafeLookupError;

/// Opt into the process-global GDB/LLDB JIT descriptor adapter. Keeping the
/// import behind a lazily analyzed function prevents the embeddable library
/// from defining that host-owned ABI unless a consumer explicitly selects it.
pub fn gdbJitPublisher() NativeCodePublisher {
    return @import("jit/gdb_jit.zig").publisher();
}

/// Owned, explicitly selected Linux perf jitdump stream. The writer creates
/// perf's executable discovery mapping and publishes exact generated ranges;
/// it is never initialized by the default embeddable library path.
pub const PerfJitDumpWriter = @import("jit/perf_jitdump.zig").Writer;
pub const PerfJitDumpStats = @import("jit/perf_jitdump.zig").Stats;

pub const GdbJitStats = native_observability.GdbJitStats;

/// Exact process-wide storage and lifecycle accounting for the opt-in adapter.
/// The snapshot is serialized with registration-list mutation.
pub fn gdbJitStats() GdbJitStats {
    return @import("jit/gdb_jit.zig").stats();
}

test {
    _ = @import("jit/bounds_check.zig");
    _ = @import("jit/code_cache.zig");
    _ = @import("jit/compile_queue.zig");
    _ = @import("jit/cost_model.zig");
    _ = @import("jit/escape_analysis.zig");
    _ = @import("jit/executable_memory.zig");
    _ = @import("jit/gdb_jit.zig");
    _ = @import("jit/inlining.zig");
    _ = @import("jit/licm.zig");
    _ = @import("jit/load_store_forwarding.zig");
    _ = @import("jit/perf_jitdump.zig");
    _ = @import("jit/compiler_x86_64.zig");
    _ = @import("jit/optimizer_fuzz.zig");
    _ = @import("jit/optimizer_x86_64.zig");
    _ = @import("jit/packed_array_kernels.zig");
    _ = @import("jit/regalloc.zig");
    _ = @import("jit/representation.zig");
    _ = @import("jit/scalar_replacement.zig");
    _ = @import("jit/soak.zig");
    _ = @import("jit/string_simd.zig");
    _ = @import("jit/tier_policy.zig");
    _ = @import("jit/typed_array_simd.zig");
}

pub const ExecutableMemoryProfile = executable_memory.Profile;
pub const ExecutableMemoryBackend = executable_memory.Backend;
pub const ExecutableMemoryTargetOs = executable_memory.TargetOs;
pub const ExecutableMemoryArchitecture = executable_memory.Architecture;
pub const ExecutableMemoryCacheSynchronization = executable_memory.CacheSynchronization;
pub const ExecutableMemoryWriteProtection = executable_memory.WriteProtection;
pub const ExecutableMemoryPatching = executable_memory.Patching;
pub const executable_memory_contract_version = executable_memory.contract_version;
pub const executable_memory_profile = executable_memory.host_profile;
pub const executable_memory_supported = executable_memory.supported;

pub fn executableMemoryProfileFor(
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
) ?ExecutableMemoryProfile {
    return executable_memory.profileFor(os, arch);
}

/// The exact public optimizer code-generation matrix. Executable-memory
/// capability is a separate, wider contract: a mapping backend cannot by
/// itself advertise an optimizer emitter.
pub const OptimizerBackend = enum {
    macos_aarch64,
};

pub fn optimizerBackend(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?OptimizerBackend {
    if (os == .macos and arch == .aarch64) return .macos_aarch64;
    return null;
}

pub const optimizer_backend = optimizerBackend(builtin.os.tag, builtin.cpu.arch);
pub const optimizer_supported = optimizer_backend != null;
/// A target is advertised only when it has a real production code generator,
/// not merely an executable-memory implementation.
pub const supported = optimizer_supported;

pub const TierState = enum(u8) { cold, compiling, ready, rejected };

/// Coarse value categories collected per function for optimizer decisions.
/// Profiles are advisory: generated code must guard every assumption derived
/// from them and deoptimize when a guard fails.
pub const ProfileValueKind = enum(u3) {
    undefined,
    null,
    boolean,
    number,
    string,
    object,
};

/// Per-function optimizer profile. Mutators accumulate observations in a
/// thread-local `Delta` and merge once per VM entry, avoiding atomic traffic in
/// hot loops while still making snapshots race-free under shared-realm JS.
pub const OptimizerProfile = struct {
    entries: std.atomic.Value(u64) = .init(0),
    branches_taken: std.atomic.Value(u64) = .init(0),
    branches_not_taken: std.atomic.Value(u64) = .init(0),
    backedges: std.atomic.Value(u64) = .init(0),
    value_kinds: std.atomic.Value(u8) = .init(0),
    first_shape: std.atomic.Value(usize) = .init(0),
    polymorphic_shapes: std.atomic.Value(bool) = .init(false),

    pub const Delta = struct {
        branches_taken: u64 = 0,
        branches_not_taken: u64 = 0,
        backedges: u64 = 0,
        value_kinds: u8 = 0,
        first_shape: usize = 0,
        polymorphic_shapes: bool = false,

        pub fn observeBranch(self: *Delta, taken: bool) void {
            if (taken) self.branches_taken +%= 1 else self.branches_not_taken +%= 1;
        }

        pub fn observeBackedge(self: *Delta) void {
            self.backedges +%= 1;
        }

        pub fn observeValue(self: *Delta, kind: ProfileValueKind) void {
            self.value_kinds |= @as(u8, 1) << @backingInt(kind);
        }

        pub fn observeShape(self: *Delta, token: usize) void {
            if (token == 0) return;
            if (self.first_shape == 0) {
                self.first_shape = token;
            } else if (self.first_shape != token) {
                self.polymorphic_shapes = true;
            }
        }
    };

    pub const Snapshot = struct {
        entries: u64,
        branches_taken: u64,
        branches_not_taken: u64,
        backedges: u64,
        value_kinds: u8,
        first_shape: usize,
        polymorphic_shapes: bool,

        pub fn sawValue(self: Snapshot, kind: ProfileValueKind) bool {
            return self.value_kinds & (@as(u8, 1) << @backingInt(kind)) != 0;
        }
    };

    pub fn observeEntry(self: *OptimizerProfile) void {
        _ = self.entries.fetchAdd(1, .monotonic);
    }

    pub fn merge(self: *OptimizerProfile, delta: Delta) void {
        if (delta.branches_taken != 0) _ = self.branches_taken.fetchAdd(delta.branches_taken, .monotonic);
        if (delta.branches_not_taken != 0) _ = self.branches_not_taken.fetchAdd(delta.branches_not_taken, .monotonic);
        if (delta.backedges != 0) _ = self.backedges.fetchAdd(delta.backedges, .monotonic);
        if (delta.value_kinds != 0) _ = self.value_kinds.fetchOr(delta.value_kinds, .monotonic);
        if (delta.first_shape != 0) self.observeShape(delta.first_shape);
        if (delta.polymorphic_shapes) self.polymorphic_shapes.store(true, .release);
    }

    pub fn snapshot(self: *const OptimizerProfile) Snapshot {
        return .{
            .entries = self.entries.load(.acquire),
            .branches_taken = self.branches_taken.load(.acquire),
            .branches_not_taken = self.branches_not_taken.load(.acquire),
            .backedges = self.backedges.load(.acquire),
            .value_kinds = self.value_kinds.load(.acquire),
            .first_shape = self.first_shape.load(.acquire),
            .polymorphic_shapes = self.polymorphic_shapes.load(.acquire),
        };
    }

    fn observeShape(self: *OptimizerProfile, token: usize) void {
        if (self.first_shape.cmpxchgStrong(0, token, .acq_rel, .acquire)) |existing| {
            if (existing != token) self.polymorphic_shapes.store(true, .release);
        }
    }
};

pub const OptimizerTierState = enum(u8) {
    cold,
    profiling,
    compiling,
    ready,
    rejected,
    invalidating,
};

/// A publication state machine distinct from the baseline `Tier`. The artifact
/// pointer is opaque here so the architecture-neutral IR can evolve without a
/// bytecode ↔ optimizer import cycle. Its owner must retain the artifact for
/// every execution lease that can observe `ready`.
pub const OptimizerTier = struct {
    state: std.atomic.Value(OptimizerTierState) = .init(.cold),
    artifact: std.atomic.Value(usize) = .init(0),
    generation: std.atomic.Value(u64) = .init(0),
    installed_compiles: std.atomic.Value(u64) = .init(0),
    publication_lock: std.atomic.Mutex = .unlocked,
    /// Entries into this chunk's optimized code, and how many of them left
    /// through a side exit or operation exception instead of completing.
    native_runs: std.atomic.Value(u64) = .init(0),
    native_exits: std.atomic.Value(u64) = .init(0),
    /// Set once the exit rate proved native code slower than bytecode for
    /// this chunk. It stays in bytecode from then on, across invalidations.
    unprofitable: std.atomic.Value(bool) = .init(false),

    /// Entries observed before the exit rate can retire an artifact.
    pub const profitability_min_runs: u64 = 16;
    /// An artifact is retired once at least one entry in this many exits:
    /// each exit reconstructs the interpreter frame and resumes in bytecode,
    /// which costs more than the native prefix saved.
    pub const profitability_exit_divisor: u64 = 4;

    pub const CompilationClaim = struct {
        generation: u64,
    };

    pub fn beginProfiling(self: *OptimizerTier) void {
        // Every VM call enters here; only the first may change the state, so
        // keep the read-modify-write off the steady-state path.
        if (self.state.load(.monotonic) != .cold) return;
        _ = self.state.cmpxchgStrong(.cold, .profiling, .acq_rel, .acquire);
    }

    pub fn claimCompilation(self: *OptimizerTier, profile: *const OptimizerProfile, threshold: u64) ?CompilationClaim {
        std.debug.assert(threshold > 0);
        self.beginProfiling();
        if (profile.entries.load(.acquire) < threshold) return null;
        return self.claimProfilingLocked();
    }

    pub fn claimOsrCompilation(self: *OptimizerTier, profile: *const OptimizerProfile, backedge_threshold: u64) ?CompilationClaim {
        std.debug.assert(backedge_threshold > 0);
        self.beginProfiling();
        if (profile.backedges.load(.acquire) < backedge_threshold) return null;
        return self.claimProfilingLocked();
    }

    fn claimProfilingLocked(self: *OptimizerTier) ?CompilationClaim {
        self.acquirePublicationLock();
        defer self.publication_lock.unlock();
        if (self.state.load(.acquire) != .profiling) return null;
        const current_generation = self.generation.load(.acquire);
        self.state.store(.compiling, .release);
        return .{ .generation = current_generation };
    }

    pub fn publishReady(self: *OptimizerTier, claim: CompilationClaim, artifact: *const anyopaque) bool {
        self.acquirePublicationLock();
        defer self.publication_lock.unlock();
        if (self.state.load(.acquire) != .compiling or self.generation.load(.acquire) != claim.generation) return false;
        self.artifact.store(@intFromPtr(artifact), .release);
        _ = self.installed_compiles.fetchAdd(1, .monotonic);
        self.state.store(.ready, .release);
        return true;
    }

    pub fn publishRejected(self: *OptimizerTier, claim: CompilationClaim) bool {
        self.acquirePublicationLock();
        defer self.publication_lock.unlock();
        if (self.state.load(.acquire) != .compiling or self.generation.load(.acquire) != claim.generation) return false;
        self.state.store(.rejected, .release);
        return true;
    }

    pub fn invalidate(self: *OptimizerTier) void {
        self.acquirePublicationLock();
        defer self.publication_lock.unlock();
        self.state.store(.invalidating, .release);
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.artifact.store(0, .release);
        self.state.store(if (self.unprofitable.load(.acquire)) .rejected else .profiling, .release);
    }

    /// Release a compilation claim only if this tier is still compiling the
    /// exact claimed generation; prevents a stale failed publication from
    /// clobbering a newer concurrent thread's `.compiling`/`.ready` state.
    pub fn invalidateClaim(self: *OptimizerTier, claim: CompilationClaim) void {
        self.acquirePublicationLock();
        defer self.publication_lock.unlock();
        if (self.state.load(.acquire) != .compiling or self.generation.load(.acquire) != claim.generation) return;
        self.state.store(.invalidating, .release);
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.artifact.store(0, .release);
        self.state.store(if (self.unprofitable.load(.acquire)) .rejected else .profiling, .release);
    }

    /// Account one entry into the published artifact. Once the exit rate
    /// crosses the profitability bound, retire it: later entries stay in
    /// bytecode, and the generation bump makes every call link drop it. The
    /// owner still retains the code for readers already inside it.
    pub fn noteNativeOutcome(self: *OptimizerTier, exited: bool) void {
        const runs = self.native_runs.fetchAdd(1, .monotonic) + 1;
        const exits = if (exited) self.native_exits.fetchAdd(1, .monotonic) + 1 else self.native_exits.load(.monotonic);
        if (!exited or runs < profitability_min_runs) return;
        if (exits *| profitability_exit_divisor < runs) return;
        self.retireUnprofitable();
    }

    fn retireUnprofitable(self: *OptimizerTier) void {
        self.acquirePublicationLock();
        defer self.publication_lock.unlock();
        if (self.unprofitable.load(.acquire)) return;
        self.unprofitable.store(true, .release);
        if (self.state.load(.acquire) != .ready) return;
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.artifact.store(0, .release);
        self.state.store(.rejected, .release);
    }

    pub fn isUnprofitable(self: *const OptimizerTier) bool {
        return self.unprofitable.load(.monotonic);
    }

    pub fn loadArtifact(self: *const OptimizerTier, comptime T: type) ?*const T {
        if (self.state.load(.acquire) != .ready) return null;
        const address = self.artifact.load(.acquire);
        if (address == 0) return null;
        return @ptrFromInt(address);
    }

    pub fn compileCount(self: *const OptimizerTier) u64 {
        return self.installed_compiles.load(.acquire);
    }

    fn acquirePublicationLock(self: *OptimizerTier) void {
        while (!self.publication_lock.tryLock()) std.atomic.spinLoopHint();
    }
};

/// Per-chunk hotness and single-writer compilation claim.
///
/// Entrants that lose the claim never wait: they continue in bytecode while
/// the winning thread compiles. Publishing `ready` or `rejected` releases all
/// compiler writes to later acquire readers.
pub const Tier = struct {
    state: std.atomic.Value(TierState) = .init(.cold),
    entries: std.atomic.Value(u32) = .init(0),
    code: std.atomic.Value(usize) = .init(0),

    pub fn observeEntry(self: *Tier, threshold: u32) bool {
        std.debug.assert(threshold > 0);
        if (self.state.load(.monotonic) != .cold) return false;
        const previous = self.entries.fetchAdd(1, .monotonic);
        if (previous < threshold - 1) return false;
        return self.state.cmpxchgStrong(.cold, .compiling, .acq_rel, .monotonic) == null;
    }

    pub fn loadState(self: *const Tier) TierState {
        return self.state.load(.acquire);
    }

    pub fn publishReady(self: *Tier, code: *CompiledCode) void {
        std.debug.assert(self.state.load(.monotonic) == .compiling);
        self.code.store(@intFromPtr(code), .release);
        self.state.store(.ready, .release);
    }

    pub fn loadCode(self: *const Tier) ?*const CompiledCode {
        if (self.state.load(.acquire) != .ready) return null;
        const addr = self.code.load(.acquire);
        if (addr == 0) return null;
        return @ptrFromInt(addr);
    }

    pub fn publishRejected(self: *Tier) void {
        std.debug.assert(self.state.load(.monotonic) == .compiling);
        self.state.store(.rejected, .release);
    }

    /// Return this tier to bytecode-only cold state. Clearing `code` and
    /// `entries` BEFORE publishing `.cold` prevents clobbering a concurrent
    /// compiler that claims `.cold` and publishes a fresh code pointer (#193).
    pub fn invalidate(self: *Tier) void {
        self.code.store(0, .release);
        self.entries.store(0, .monotonic);
        self.state.store(.cold, .release);
    }
};

pub const ExitStatus = enum(u32) {
    complete,
    side_exit,
    throw,
    stop,
    invalidated,
    operation_trap,
    operation_exception,
    finally_normal,
    finally_throw,
    finally_return,
    finally_break,
    finally_continue,
};

/// Result of one runtime-backed operation requested by optimized code. Unlike
/// `ExitStatus`, this preserves why the operation could not produce a value so
/// the generated region can choose an exceptional edge, a VM exit, or
/// invalidation without collapsing distinct observable conditions.
pub const NativeOperationStatus = enum(u32) {
    value,
    catchable_exception,
    termination,
    watchdog,
    debugger_trap,
    host_trap,
    out_of_memory,
    invalidated,
    /// A narrow speculative callback rejected its live inputs before any
    /// observable effect. Generated code may retry through the canonical
    /// runtime-operation callback; no other status permits re-execution.
    fallback,
};

/// Architecture-neutral description selected by `operation_id`. Operand
/// values occupy a contiguous scratch range. The callback writes the result to
/// `NativeFrame.operation_value_bits`; generated code owns the destination
/// scratch assignment so normal and exceptional control remain explicit.
pub const NativeOperationDescriptor = extern struct {
    bytecode_op: u16,
    first_input: u16,
    input_count: u16,
    exceptional_target: u16 = none,
    deopt_index: u16,
    step_delta: u16,
    flags: u16 = 0,
    origin: u32,
    operand_a: u32 = 0,
    operand_b: u32 = 0,
    /// Exact state after a successful callback, before the next bytecode.
    continuation_deopt_index: u16 = none,
    continuation_steps: u32 = 0,
    block_prefix_steps: u32 = 0,
    /// Number of values written to `NativeFrame.operation_result_bits` by
    /// this runtime operation. One is the ordinary scalar result; zero is a
    /// completion-only operation.
    result_count: u8 = 1,
    /// A for-in `enum_next` exception may enter an interpreter-owned cleanup
    /// block whose first operation is `enum_end_completion`. Native lowering
    /// invokes that completion-only operation before publishing the exact
    /// two-word `end_finally` state. These fields are immutable artifact
    /// metadata; `none` keeps the ordinary exceptional-edge behavior.
    exception_cleanup_operation: u16 = none,
    exception_cleanup_deopt_index: u16 = none,
    exception_cleanup_exit_ip: u32 = 0,

    pub const none = std.math.maxInt(u16);
    pub const numeric_result: u16 = 1 << 0;
    pub const literal_function_method: u16 = 1 << 1;
    pub const literal_function_anonymous: u16 = 1 << 2;
};

/// Immutable advisory shape/slot pairs copied from one warmed bytecode inline
/// cache. Shape identities are arena-stable non-GC tokens; every use must still
/// guard the receiver's live shape and slot range before touching storage.
pub const NativePropertyCache = extern struct {
    pub const empty_receiver_shape_token: usize = 1;

    shape_tokens: [4]usize = @splat(0),
    slots: [4]u32 = @splat(0),
    inherited_receiver_shape_token: usize = 0,
    inherited_holder_shape_token: usize = 0,
    inherited_slot: u32 = 0,

    pub fn lookup(self: *const NativePropertyCache, shape_token: usize) ?u32 {
        if (shape_token == 0) return null;
        for (self.shape_tokens, self.slots) |candidate, slot| {
            if (candidate == shape_token) return slot;
        }
        return null;
    }

    pub fn lookupInherited(
        self: *const NativePropertyCache,
        receiver_shape_token: usize,
        holder_shape_token: usize,
    ) ?u32 {
        if (receiver_shape_token == 0 or holder_shape_token == 0) return null;
        if (self.inherited_receiver_shape_token != receiver_shape_token or
            self.inherited_holder_shape_token != holder_shape_token)
            return null;
        return self.inherited_slot;
    }
};

/// Pointer-free proof published by the first canonical root-global lookup in
/// one artifact. `environment_token` is the release-published validity word;
/// generated readers acquire it before consuming the immutable shape/offset.
pub const NativeGlobalBindingCache = struct {
    pub const publishing_token: usize = 1;

    environment_token: std.atomic.Value(usize) = .init(0),
    shape_token: usize = 0,
    slot_byte_offset: u64 = 0,
    /// `interp.binding_cache_epoch` captured before the resolving walk so a
    /// subsequent global `let`/`const`/`class` lexical shadowing invalidates
    /// this cache without relying solely on global-object shape transitions (#175).
    binding_cache_epoch: u64 = 0,

    pub fn publish(
        self: *@This(),
        environment_token: usize,
        shape_token: usize,
        slot_byte_offset: u64,
        binding_cache_epoch: u64,
    ) bool {
        if (environment_token <= publishing_token or shape_token == 0) return false;
        if (self.environment_token.cmpxchgStrong(0, publishing_token, .acquire, .monotonic) != null)
            return false;
        self.shape_token = shape_token;
        self.slot_byte_offset = slot_byte_offset;
        self.binding_cache_epoch = binding_cache_epoch;
        self.environment_token.store(environment_token, .release);
        return true;
    }
};

/// One coherently published advisory optimizer call target. Each field is
/// atomic because readers and competing runtime linkers may access the same
/// operation concurrently; the version bracket makes the tuple indivisible.
/// The target artifact remains owned by the same execution epoch as the caller
/// and every use revalidates the callee tier generation before dispatch.
pub const NativeCallLink = struct {
    pub const Snapshot = struct {
        callee_identity: usize,
        target_generation: u64,
        target_artifact: usize,
    };

    version: std.atomic.Value(u64) = .init(0),
    callee_identity: std.atomic.Value(usize) = .init(0),
    target_generation: std.atomic.Value(u64) = .init(0),
    target_artifact: std.atomic.Value(usize) = .init(0),
    /// Stable Zig-native function address for a direct builtin call. The live
    /// callable object remains in optimizer scratch and is revalidated by the
    /// narrow callback, so this link never retains a movable GC pointer.
    native_target: std.atomic.Value(usize) = .init(0),

    pub fn lookup(self: *const NativeCallLink, callee_identity: usize) ?Snapshot {
        if (callee_identity == 0) return null;
        const before = self.version.load(.acquire);
        if (before & 1 != 0) return null;
        const snapshot = Snapshot{
            .callee_identity = self.callee_identity.load(.acquire),
            .target_generation = self.target_generation.load(.acquire),
            .target_artifact = self.target_artifact.load(.acquire),
        };
        const after = self.version.load(.acquire);
        if (before != after or after & 1 != 0 or snapshot.callee_identity != callee_identity or
            snapshot.target_artifact == 0) return null;
        return snapshot;
    }

    pub fn publish(
        self: *NativeCallLink,
        callee_identity: usize,
        target_generation: u64,
        target_artifact: usize,
    ) bool {
        if (callee_identity == 0 or target_artifact == 0) return false;
        return self.replace(callee_identity, target_generation, target_artifact);
    }

    pub fn reset(self: *NativeCallLink) bool {
        return self.replace(0, 0, 0);
    }

    pub fn nativeTarget(self: *const NativeCallLink) usize {
        return self.native_target.load(.acquire);
    }

    pub fn publishNative(self: *NativeCallLink, target: usize) bool {
        if (target == 0) return false;
        return self.native_target.swap(target, .acq_rel) != target;
    }

    pub fn resetNative(self: *NativeCallLink) bool {
        return self.native_target.swap(0, .acq_rel) != 0;
    }

    fn replace(
        self: *NativeCallLink,
        callee_identity: usize,
        target_generation: u64,
        target_artifact: usize,
    ) bool {
        const stable = self.version.load(.acquire);
        if (stable & 1 != 0 or self.version.cmpxchgStrong(stable, stable +% 1, .acq_rel, .monotonic) != null)
            return false;
        self.callee_identity.store(callee_identity, .release);
        self.target_generation.store(target_generation, .release);
        self.target_artifact.store(target_artifact, .release);
        self.version.store(stable +% 2, .release);
        return true;
    }
};

pub const NativeExceptionalTargetKind = enum(u8) { catch_, finally_ };

/// Exact bytecode continuation after a runtime operation has already raised.
/// Handler indexes address the owning artifact's recovery-handler table.
pub const NativeExceptionalTarget = extern struct {
    target_ip: u32,
    first_handler: u32,
    unwind_stack_depth: u16,
    target_stack_depth: u16,
    handler_count: u16,
    kind: NativeExceptionalTargetKind,
    reserved: u8 = 0,
};

pub const NativeOperationMetadata = struct {
    allocator: std.mem.Allocator,
    descriptors: []NativeOperationDescriptor,
    exceptional_targets: []NativeExceptionalTarget,
    operation_names: []?[]const u8,
    global_binding_caches: []NativeGlobalBindingCache,
    property_caches: []NativePropertyCache,
    /// Parser source copied into the published artifact. These parallel arrays
    /// are immutable after publication and consulted only by a throw path.
    call_sites: []diagnostic_site.CallSiteSpan,
    evaluation_sites: []diagnostic_site.EvaluationSiteSpan,
    call_links: []NativeCallLink,

    pub fn create(
        allocator: std.mem.Allocator,
        descriptors: []const NativeOperationDescriptor,
        exceptional_targets: []const NativeExceptionalTarget,
    ) std.mem.Allocator.Error!*NativeOperationMetadata {
        return createWithNames(allocator, descriptors, exceptional_targets, &.{});
    }

    pub fn createWithNames(
        allocator: std.mem.Allocator,
        descriptors: []const NativeOperationDescriptor,
        exceptional_targets: []const NativeExceptionalTarget,
        operation_names: []const ?[]const u8,
    ) std.mem.Allocator.Error!*NativeOperationMetadata {
        return createWithNamesAndPropertyCaches(
            allocator,
            descriptors,
            exceptional_targets,
            operation_names,
            &.{},
        );
    }

    pub fn createWithNamesAndPropertyCaches(
        allocator: std.mem.Allocator,
        descriptors: []const NativeOperationDescriptor,
        exceptional_targets: []const NativeExceptionalTarget,
        operation_names: []const ?[]const u8,
        property_caches: []const NativePropertyCache,
    ) std.mem.Allocator.Error!*NativeOperationMetadata {
        return createWithSideTables(
            allocator,
            descriptors,
            exceptional_targets,
            operation_names,
            property_caches,
            &.{},
            &.{},
        );
    }

    pub fn createWithSideTables(
        allocator: std.mem.Allocator,
        descriptors: []const NativeOperationDescriptor,
        exceptional_targets: []const NativeExceptionalTarget,
        operation_names: []const ?[]const u8,
        property_caches: []const NativePropertyCache,
        call_sites: []const diagnostic_site.CallSiteSpan,
        evaluation_sites: []const diagnostic_site.EvaluationSiteSpan,
    ) std.mem.Allocator.Error!*NativeOperationMetadata {
        return createWithSelectiveSideTables(
            allocator,
            descriptors,
            exceptional_targets,
            operation_names,
            property_caches,
            call_sites,
            evaluation_sites,
            true,
            true,
        );
    }

    pub fn createWithSelectiveSideTables(
        allocator: std.mem.Allocator,
        descriptors: []const NativeOperationDescriptor,
        exceptional_targets: []const NativeExceptionalTarget,
        operation_names: []const ?[]const u8,
        property_caches: []const NativePropertyCache,
        call_sites: []const diagnostic_site.CallSiteSpan,
        evaluation_sites: []const diagnostic_site.EvaluationSiteSpan,
        allocate_global_binding_caches: bool,
        allocate_call_links: bool,
    ) std.mem.Allocator.Error!*NativeOperationMetadata {
        std.debug.assert(operation_names.len == 0 or operation_names.len == descriptors.len);
        std.debug.assert(property_caches.len == 0 or property_caches.len == descriptors.len);
        std.debug.assert(call_sites.len == 0 or call_sites.len == descriptors.len);
        std.debug.assert(evaluation_sites.len == 0 or evaluation_sites.len == descriptors.len);
        const metadata = try allocator.create(NativeOperationMetadata);
        errdefer allocator.destroy(metadata);
        const owned_descriptors = try allocator.dupe(NativeOperationDescriptor, descriptors);
        errdefer allocator.free(owned_descriptors);
        const owned_targets = try allocator.dupe(NativeExceptionalTarget, exceptional_targets);
        errdefer allocator.free(owned_targets);
        const owned_global_binding_caches: []NativeGlobalBindingCache = if (allocate_global_binding_caches and descriptors.len != 0) blk: {
            const caches = try allocator.alloc(NativeGlobalBindingCache, descriptors.len);
            for (caches) |*cache| cache.* = .{};
            break :blk caches;
        } else &.{};
        errdefer if (owned_global_binding_caches.len != 0) allocator.free(owned_global_binding_caches);
        const owned_property_caches = try allocator.dupe(NativePropertyCache, property_caches);
        errdefer allocator.free(owned_property_caches);
        const owned_call_links: []NativeCallLink = if (allocate_call_links and descriptors.len != 0) blk: {
            const links = try allocator.alloc(NativeCallLink, descriptors.len);
            for (links) |*call_link| call_link.* = .{};
            break :blk links;
        } else &.{};
        errdefer if (owned_call_links.len != 0) allocator.free(owned_call_links);
        const owned_names = try allocator.alloc(?[]const u8, operation_names.len);
        var owned_name_count: usize = 0;
        errdefer {
            for (owned_names[0..owned_name_count]) |name| if (name) |bytes| allocator.free(bytes);
            if (owned_names.len != 0) allocator.free(owned_names);
        }
        for (operation_names, 0..) |name, index| {
            owned_names[index] = if (name) |bytes| try allocator.dupe(u8, bytes) else null;
            owned_name_count += 1;
        }
        const owned_call_sites = try cloneSites(diagnostic_site.CallSiteSpan, allocator, call_sites);
        errdefer freeSites(diagnostic_site.CallSiteSpan, allocator, owned_call_sites);
        const owned_evaluation_sites = try cloneSites(diagnostic_site.EvaluationSiteSpan, allocator, evaluation_sites);
        errdefer freeSites(diagnostic_site.EvaluationSiteSpan, allocator, owned_evaluation_sites);
        metadata.* = .{
            .allocator = allocator,
            .descriptors = owned_descriptors,
            .exceptional_targets = owned_targets,
            .operation_names = owned_names,
            .global_binding_caches = owned_global_binding_caches,
            .property_caches = owned_property_caches,
            .call_sites = owned_call_sites,
            .evaluation_sites = owned_evaluation_sites,
            .call_links = owned_call_links,
        };
        return metadata;
    }

    fn cloneSites(comptime Site: type, allocator: std.mem.Allocator, sites: []const Site) std.mem.Allocator.Error![]Site {
        const owned = try allocator.alloc(Site, sites.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |site| if (site.text.len != 0) allocator.free(site.text);
            if (owned.len != 0) allocator.free(owned);
        }
        for (sites, 0..) |site, index| {
            owned[index] = site;
            if (site.text.len != 0) owned[index].text = try allocator.dupe(u8, site.text);
            initialized += 1;
        }
        return owned;
    }

    fn freeSites(comptime Site: type, allocator: std.mem.Allocator, sites: []Site) void {
        for (sites) |site| if (site.text.len != 0) allocator.free(site.text);
        if (sites.len != 0) allocator.free(sites);
    }

    pub fn nameFor(self: *const NativeOperationMetadata, operation_id: usize) ?[]const u8 {
        if (self.operation_names.len != self.descriptors.len or operation_id >= self.operation_names.len)
            return null;
        return self.operation_names[operation_id];
    }

    pub fn propertyCacheFor(self: *const NativeOperationMetadata, operation_id: usize) ?*const NativePropertyCache {
        if (self.property_caches.len != self.descriptors.len or operation_id >= self.property_caches.len)
            return null;
        return &self.property_caches[operation_id];
    }

    pub fn globalBindingCacheFor(self: *const NativeOperationMetadata, operation_id: usize) ?*const NativeGlobalBindingCache {
        if (self.global_binding_caches.len != self.descriptors.len or operation_id >= self.global_binding_caches.len)
            return null;
        return &self.global_binding_caches[operation_id];
    }

    pub fn callSiteFor(self: *const NativeOperationMetadata, operation_id: usize) ?diagnostic_site.CallSiteSpan {
        if (self.call_sites.len != self.descriptors.len or operation_id >= self.call_sites.len)
            return null;
        return if (self.call_sites[operation_id].text.len == 0) null else self.call_sites[operation_id];
    }

    pub fn evaluationSiteFor(self: *const NativeOperationMetadata, operation_id: usize) ?diagnostic_site.EvaluationSiteSpan {
        if (self.evaluation_sites.len != self.descriptors.len or operation_id >= self.evaluation_sites.len)
            return null;
        return if (self.evaluation_sites[operation_id].text.len == 0) null else self.evaluation_sites[operation_id];
    }

    pub fn callLinkFor(self: *NativeOperationMetadata, operation_id: usize) ?*NativeCallLink {
        if (operation_id >= self.call_links.len) return null;
        return &self.call_links[operation_id];
    }

    pub fn destroy(self: *NativeOperationMetadata) void {
        const allocator = self.allocator;
        allocator.free(self.descriptors);
        allocator.free(self.exceptional_targets);
        if (self.global_binding_caches.len != 0) allocator.free(self.global_binding_caches);
        if (self.property_caches.len != 0) allocator.free(self.property_caches);
        if (self.call_links.len != 0) allocator.free(self.call_links);
        for (self.operation_names) |name| if (name) |bytes| allocator.free(bytes);
        if (self.operation_names.len != 0) allocator.free(self.operation_names);
        freeSites(diagnostic_site.CallSiteSpan, allocator, self.call_sites);
        freeSites(diagnostic_site.EvaluationSiteSpan, allocator, self.evaluation_sites);
        allocator.destroy(self);
    }
};

pub const numeric_scratch_capacity = 128;
/// Maximum fixed argument count unrolled by direct packed append code. Larger
/// intrinsic pushes use the narrow rooted callback without general dispatch.
pub const native_direct_append_limit = 8;

/// Stable C-compatible boundary between generated code and the Zig runtime.
/// More fields are appended as lowering grows; generated code only addresses
/// fields through backend constants derived with `@offsetOf`.
pub const NativeFrame = extern struct {
    result_bits: u64 = 0,
    exit_ip: usize = 0,
    /// Raw NaN-boxed function slots. The VM keeps the owning activation rooted
    /// for the entire native call; generated code may only access indexes that
    /// the chunk's immutable frame metadata proves in bounds.
    slots: ?[*]u64 = null,
    /// Caller-owned spill storage for the native operand stack. Baseline
    /// safepoints publish primitive spills; optimizer safepoints classify any
    /// movable candidates through the artifact's precise stack map.
    scratch: ?[*]u64 = null,
    /// Exact interpreter step counter, updated before every native safepoint
    /// and on every exit.
    steps: ?*u64 = null,
    runtime_context: ?*anyopaque = null,
    /// Optional bytecode chunk used by observation-only CPU profiling. Native
    /// checkpoint islands publish `exit_ip` before the callback, so the VM can
    /// resolve the same exact statement row as bytecode without making the
    /// compiler emit a profiler-specific path.
    profile_bytecode_context: ?*const anyopaque = null,
    /// Artifact-owned root-global proofs, one per operation descriptor. Entries
    /// contain no managed pointers and are published after canonical lookup.
    global_binding_caches: ?[*]NativeGlobalBindingCache = null,
    /// Artifact-owned call links. Native entries retain only immutable code
    /// addresses; the movable callee object always comes from rooted scratch.
    call_links: ?[*]NativeCallLink = null,
    /// Returns zero to continue or a non-zero `ExitStatus` value to leave
    /// native code after servicing budget, termination, GIL, and GC work.
    checkpoint: ?*const fn (*NativeFrame) callconv(.c) u32 = null,
    /// Full Number remainder semantics for operands outside the generated
    /// positive-small-integer fast path.
    remainder: ?*const fn (f64, f64) callconv(.c) f64 = null,
    steps_until_checkpoint: u64 = 0,
    steps_until_budget: u64 = 0,
    /// Index into the published artifact's immutable deoptimization table.
    /// Generated code sets this together with `exit_ip` before `side_exit`.
    deopt_index: usize = std.math.maxInt(usize),
    /// Owner generation checked by optimizer code before observable work.
    invalidation_generation: ?*const std.atomic.Value(u64) = null,
    expected_invalidation_generation: u64 = 0,
    /// Optional release marker emitted only by instrumented optimizer tests
    /// after a complete native loop iteration reaches its backedge.
    loop_backedge_observer: ?*std.atomic.Value(u64) = null,
    /// Optional moving-GC callback used by optimizer loop safepoints after
    /// publishing an exact deoptimization index. Unlike `checkpoint`, this
    /// does not own step-budget or termination semantics.
    moving_safepoint: ?*const fn (*NativeFrame) callconv(.c) void = null,
    /// Runtime-backed optimized operation entry. `operation_id` selects an
    /// immutable descriptor owned by the compiled artifact. On `.value`,
    /// `operation_value_bits` contains the normal result; on
    /// `.catchable_exception`, it contains the thrown value and the VM's
    /// pending exception is set. Other statuses leave it unspecified.
    operation: ?*const fn (*NativeFrame, operation_id: u32) callconv(.c) u32 = null,
    operation_context: ?*anyopaque = null,
    operation_value_bits: u64 = 0,
    /// Exact fixed-width transport for the multi-result for-in effects. The
    /// descriptor publishes how many entries are live for each operation.
    operation_result_bits: [4]u64 = @splat(0),
    /// Status-specific immutable/runtime detail, such as a trap or watchdog
    /// reason. Generated code must not interpret it unless the descriptor's
    /// operation kind defines that status.
    operation_detail: u64 = 0,
    /// Narrow, non-allocating write barrier used after generated property
    /// guards prove an existing inline data slot. The raw object/value words
    /// remain rooted in optimizer scratch for the entire callback.
    property_write_barrier: ?*const fn (object_bits: u64, value_bits: u64) callconv(.c) void = null,
    /// Read-only semantic guard for generated in-capacity dense appends. The
    /// generated path owns the barrier and mutation after this returns true.
    array_append_guard: ?*const fn (runtime_context: ?*anyopaque, object_bits: u64, callee_bits: u64, value_count: u64) callconv(.c) bool = null,
    /// Allocation-capable intrinsic-push boundary. Inputs remain in the exact
    /// operation scratch range and therefore stay rooted across growth/GC.
    array_push_grow: ?*const fn (*NativeFrame, operation_id: u32) callconv(.c) u32 = null,
    /// Exact Zig-native [[Call]] trampoline used after a stable call link is
    /// published. It may return `.fallback` only before invoking the callee.
    native_builtin_call: ?*const fn (*NativeFrame, operation_id: u32) callconv(.c) u32 = null,
    /// Stable defining-frame access, owned and traced by the published VM Exec.
    /// Generated code never interprets this pointer or retains captured Values.
    bytecode_frame: ?*anyopaque = null,
    /// Non-allocating, guarded Number access to captured cells and own data properties.
    /// False means no write occurred and the opcode must be replayed in bytecode.
    numeric_data_access: ?*const fn (*NativeFrame, operation_id: u32) callconv(.c) bool = null,
    /// Revalidate the native window only when a callback consumed child dispatch.
    continuation_checkpoint: ?*const fn (*NativeFrame, operation_id: u32) callconv(.c) bool = null,
    operation_entry_steps: u64 = 0,
    /// WithBaseObject returned alongside one exact GetValue operation.
    operation_base_bits: u64 = 0,
    /// Owning execution for retained References and declaration eligibility.
    bytecode_execution: ?*anyopaque = null,
    /// Relocatable pointers for cross-target/AOT-safe codegen (avoids baking
    /// process-local virtual addresses directly into generated machine code).
    ic_seqlock_enabled: *const anyopaque = @ptrCast(&@import("bytecode.zig").ic_seqlock_enabled),
    /// Pointer to `interp.binding_cache_epoch` (`*const std.atomic.Value(u64)`)
    /// checked by direct global-binding cache reads (#175).
    binding_cache_epoch: ?*const anyopaque = null,
    evaluate_branch_predicate: *const fn (u64, u64) callconv(.c) u64 = &evaluateBranchPredicate,
};

/// Pure ToBoolean/IsNullish for tagged branch operands. It neither allocates
/// nor invokes JavaScript; the input stays in rooted native scratch.
pub fn evaluateBranchPredicate(bits: u64, mode: u64) callconv(.c) u64 {
    const RuntimeValue = @import("value.zig").Value;
    const value_ = RuntimeValue.fromRawBits(bits);
    const result = if (mode == 0) value_.toBoolean() else value_.isNull() or value_.isUndefined();
    return RuntimeValue.boolVal(result).rawBits();
}

pub const NativeEntry = *const fn (*NativeFrame) callconv(.c) u32;

pub const CodeKind = native_observability.CodeKind;

/// Source identity captured when one native artifact is published. The owner
/// duplicates the strings only when native observability is enabled, so the
/// ordinary JIT path neither allocates nor retains profiler metadata.
pub const NativeCodeOrigin = struct {
    function_name: []const u8 = "",
    function_identity: usize = 0,
    script_id: u64 = 0,
    source_url: []const u8 = "",
    source_byte_offset: usize = 0,
    source_line: usize = 0,
    source_column: usize = 0,
    /// Optional ephemeral resolver used while an observed artifact is adopted.
    /// It exposes only explicit bytecode statement sites and is never retained.
    source_resolver_context: ?*anyopaque = null,
    bytecode_context: ?*const anyopaque = null,
    resolve_source: ?*const fn (
        context: ?*anyopaque,
        bytecode_context: ?*const anyopaque,
        bytecode_offset: u32,
    ) ?NativeSourceResolution = null,
};

pub const NativeSourceResolution = struct {
    script_id: u64,
    source_url: []const u8,
    position: native_observability.SourcePosition,
};

/// Caller-owned copy of a native-PC registry row. Returning owned strings is
/// deliberate: the executable artifact may be reclaimed as soon as the owner
/// lock is released, and exposing slices into that artifact would create the
/// stale-symbol race this registry exists to prevent.
pub const NativeCodeSnapshot = struct {
    allocator: std.mem.Allocator,
    artifact_id: u64,
    kind: CodeKind,
    pc_start: usize,
    pc_end: usize,
    retired: bool,
    symbol_name: []u8,
    function_name: []u8,
    function_identity: usize,
    script_id: u64,
    source_url: []u8,
    source_byte_offset: usize,
    source_line: usize,
    source_column: usize,
    bytecode_offset: ?u32,
    source_is_exact: bool,

    pub fn deinit(self: *NativeCodeSnapshot) void {
        self.allocator.free(self.symbol_name);
        self.allocator.free(self.function_name);
        self.allocator.free(self.source_url);
        self.* = undefined;
    }
};

const NativeCodeMetadata = struct {
    allocator: std.mem.Allocator,
    artifact_id: u64,
    pc_start: usize,
    pc_end: usize,
    symbol_name: []u8,
    function_name: []u8,
    function_identity: usize,
    script_id: u64,
    source_url: []u8,
    source_byte_offset: usize,
    source_line: usize,
    source_column: usize,
    pc_locations: []native_observability.PcLocation,
    signal_safe_registry: *native_observability.SignalSafeRegistry,
    signal_safe_registry_node: native_observability.SignalSafeRegistryNode,
    publication: ?native_observability.Publication = null,

    fn create(
        allocator: std.mem.Allocator,
        artifact_id: u64,
        kind: CodeKind,
        memory: *const CodeMemory,
        unwind: native_observability.UnwindPlan,
        origin: NativeCodeOrigin,
        pc_locations: []const native_observability.PcLocation,
        signal_safe_registry: *native_observability.SignalSafeRegistry,
        publisher: ?NativeCodePublisher,
    ) NativeCodePublicationError!*NativeCodeMetadata {
        const metadata = try allocator.create(NativeCodeMetadata);
        errdefer allocator.destroy(metadata);
        const function_name = try allocator.dupe(u8, origin.function_name);
        errdefer allocator.free(function_name);
        const source_url = try allocator.dupe(u8, origin.source_url);
        errdefer allocator.free(source_url);
        const display_name = if (origin.function_name.len == 0) "anonymous" else origin.function_name;
        const symbol_name = try std.fmt.allocPrint(
            allocator,
            "zig_js_{s}_{d}_{s}",
            .{ @tagName(kind), artifact_id, display_name },
        );
        errdefer allocator.free(symbol_name);
        const owned_pc_locations = try allocator.dupe(native_observability.PcLocation, pc_locations);
        errdefer allocator.free(owned_pc_locations);
        for (symbol_name) |*byte| {
            if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '_' and byte.* != '$') byte.* = '_';
        }
        const bytes = memory.executableBytes();
        const pc_start = @intFromPtr(bytes.ptr);
        metadata.* = .{
            .allocator = allocator,
            .artifact_id = artifact_id,
            .pc_start = pc_start,
            .pc_end = pc_start + bytes.len,
            .symbol_name = symbol_name,
            .function_name = function_name,
            .function_identity = origin.function_identity,
            .script_id = origin.script_id,
            .source_url = source_url,
            .source_byte_offset = origin.source_byte_offset,
            .source_line = origin.source_line,
            .source_column = origin.source_column,
            .pc_locations = owned_pc_locations,
            .signal_safe_registry = signal_safe_registry,
            .signal_safe_registry_node = undefined,
        };
        const artifact: native_observability.Artifact = .{
            .kind = kind,
            .pc_start = pc_start,
            .code = bytes,
            .symbol_name = symbol_name,
            .function_name = function_name,
            .function_identity = origin.function_identity,
            .script_id = origin.script_id,
            .source_url = source_url,
            .source_byte_offset = origin.source_byte_offset,
            .source_line = origin.source_line,
            .source_column = origin.source_column,
            .pc_locations = owned_pc_locations,
            .unwind = unwind,
        };
        metadata.signal_safe_registry_node = .{ .artifact_id = artifact_id, .artifact = artifact };
        signal_safe_registry.register(&metadata.signal_safe_registry_node);
        errdefer signal_safe_registry.unregister(&metadata.signal_safe_registry_node);
        if (publisher) |external| {
            metadata.publication = try external.publish(allocator, artifact);
        }
        return metadata;
    }

    fn destroy(self: *NativeCodeMetadata) void {
        const allocator = self.allocator;
        self.signal_safe_registry.unregister(&self.signal_safe_registry_node);
        if (self.publication) |*publication| publication.deinit();
        allocator.free(self.symbol_name);
        allocator.free(self.function_name);
        allocator.free(self.source_url);
        allocator.free(self.pc_locations);
        allocator.destroy(self);
    }

    fn markRetired(self: *NativeCodeMetadata) void {
        self.signal_safe_registry_node.retired.store(true, .release);
    }

    fn snapshot(
        self: *const NativeCodeMetadata,
        allocator: std.mem.Allocator,
        kind: CodeKind,
        retired: bool,
        pc: usize,
    ) std.mem.Allocator.Error!NativeCodeSnapshot {
        const symbol_name = try allocator.dupe(u8, self.symbol_name);
        errdefer allocator.free(symbol_name);
        const function_name = try allocator.dupe(u8, self.function_name);
        errdefer allocator.free(function_name);
        const source_url = try allocator.dupe(u8, self.source_url);
        var bytecode_offset: ?u32 = null;
        var source_is_exact = false;
        var source_byte_offset = self.source_byte_offset;
        var source_line = self.source_line;
        var source_column = self.source_column;
        const native_offset = pc - self.pc_start;
        // `pc_locations` is sorted by ascending `native_offset`; binary search
        // for the last entry with `location.native_offset <= native_offset`.
        var lo: usize = 0;
        var hi: usize = self.pc_locations.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.pc_locations[mid].native_offset <= native_offset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo > 0) {
            const location = self.pc_locations[lo - 1];
            bytecode_offset = location.bytecode_offset;
            source_is_exact = location.source != null;
            if (location.source) |source| {
                source_byte_offset = source.byte_offset;
                source_line = source.line;
                source_column = source.column;
            }
        }
        return .{
            .allocator = allocator,
            .artifact_id = self.artifact_id,
            .kind = kind,
            .pc_start = self.pc_start,
            .pc_end = self.pc_end,
            .retired = retired,
            .symbol_name = symbol_name,
            .function_name = function_name,
            .function_identity = self.function_identity,
            .script_id = self.script_id,
            .source_url = source_url,
            .source_byte_offset = source_byte_offset,
            .source_line = source_line,
            .source_column = source_column,
            .bytecode_offset = bytecode_offset,
            .source_is_exact = source_is_exact,
        };
    }
};

pub const NativePcMapMetadata = struct {
    allocator: std.mem.Allocator,
    entries: []native_observability.PcLocation,

    pub fn destroy(self: *NativePcMapMetadata) void {
        const allocator = self.allocator;
        allocator.free(self.entries);
        allocator.destroy(self);
    }
};

/// Compare two allocators without reading `.ptr` on stateless global stdlib
/// allocators (`smp_allocator`, `page_allocator`, `c_allocator`), whose `.ptr`
/// is initialized to `undefined` (#1266).
pub fn allocatorsEqual(a: std.mem.Allocator, b: std.mem.Allocator) bool {
    if (a.vtable != b.vtable) return false;
    if (a.vtable == std.heap.smp_allocator.vtable) return true;
    if (a.vtable == std.heap.page_allocator.vtable) return true;
    if (builtin.link_libc and a.vtable == std.heap.c_allocator.vtable) return true;
    return a.ptr == b.ptr;
}

/// Compilation-local builder for sorted PC-change rows. Callers leave it
/// disabled unless the owning Context opted into native observability.
pub const NativePcMapBuilder = struct {
    allocator: std.mem.Allocator,
    enabled: bool,
    entries: std.ArrayListUnmanaged(native_observability.PcLocation) = .empty,

    pub fn init(allocator: std.mem.Allocator, enabled: bool) NativePcMapBuilder {
        return .{ .allocator = allocator, .enabled = enabled };
    }

    pub fn deinit(self: *NativePcMapBuilder) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn mark(self: *NativePcMapBuilder, native_offset: usize, bytecode_offset: ?usize) !void {
        if (!self.enabled) return;
        const native = std.math.cast(u32, native_offset) orelse return error.UnsupportedChunk;
        const bytecode = if (bytecode_offset) |offset|
            std.math.cast(u32, offset) orelse return error.UnsupportedChunk
        else
            null;
        if (self.entries.items.len != 0) {
            const last = &self.entries.items[self.entries.items.len - 1];
            std.debug.assert(native >= last.native_offset);
            if (native == last.native_offset) {
                last.* = .{ .native_offset = native, .bytecode_offset = bytecode };
                return;
            }
            if (last.bytecode_offset == bytecode) return;
        }
        try self.entries.append(self.allocator, .{
            .native_offset = native,
            .bytecode_offset = bytecode,
        });
    }

    pub fn finish(self: *NativePcMapBuilder) !?*NativePcMapMetadata {
        return self.finishWithAllocator(self.allocator);
    }

    /// Transfer the finished map to its long-lived owner without forcing the
    /// compilation-local builder to use that owner's allocator. Native
    /// compilation scratch can therefore be bounded independently from
    /// metadata retained by a published artifact.
    pub fn finishWithAllocator(
        self: *NativePcMapBuilder,
        persistent_allocator: std.mem.Allocator,
    ) !?*NativePcMapMetadata {
        if (!self.enabled or self.entries.items.len == 0) return null;
        const metadata = try persistent_allocator.create(NativePcMapMetadata);
        errdefer persistent_allocator.destroy(metadata);
        const entries = if (allocatorsEqual(self.allocator, persistent_allocator))
            try self.entries.toOwnedSlice(self.allocator)
        else
            try persistent_allocator.dupe(native_observability.PcLocation, self.entries.items);
        metadata.* = .{
            .allocator = persistent_allocator,
            .entries = entries,
        };
        return metadata;
    }
};

const PreparedNativePcLocations = struct {
    allocator: ?std.mem.Allocator = null,
    entries: []native_observability.PcLocation = &.{},

    fn create(
        allocator: std.mem.Allocator,
        enabled: bool,
        map: ?*const NativePcMapMetadata,
        origin: NativeCodeOrigin,
    ) std.mem.Allocator.Error!PreparedNativePcLocations {
        if (!enabled) return .{};
        const raw = map orelse return .{};
        const entries = try allocator.dupe(native_observability.PcLocation, raw.entries);
        errdefer allocator.free(entries);
        if (origin.resolve_source) |resolve| for (entries) |*entry| {
            const bytecode = entry.bytecode_offset orelse continue;
            const source = resolve(origin.source_resolver_context, origin.bytecode_context, bytecode) orelse continue;
            // One bytecode chunk has one script identity. Refuse cross-script
            // attribution instead of silently borrowing a URL from either side.
            if (source.script_id != origin.script_id or
                !std.mem.eql(u8, source.source_url, origin.source_url)) continue;
            entry.source = source.position;
        };
        return .{ .allocator = allocator, .entries = entries };
    }

    fn deinit(self: *PreparedNativePcLocations) void {
        if (self.allocator) |allocator| allocator.free(self.entries);
        self.* = .{};
    }
};

pub const RecoverySource = enum(u8) { frame_slot, scratch_slot, constant };

pub const RecoveryValue = struct {
    source: RecoverySource,
    index: u8 = 0,
    bits: u64 = 0,

    pub fn materialize(self: RecoveryValue, frame_slots: []const u64, scratch_slots: []const u64) ?u64 {
        return switch (self.source) {
            .frame_slot => if (self.index < frame_slots.len) frame_slots[self.index] else null,
            .scratch_slot => if (self.index < scratch_slots.len) scratch_slots[self.index] else null,
            .constant => self.bits,
        };
    }
};

pub const DeoptPointKind = enum(u8) { block_entry, branch, return_, throw_, finally_dispatch, abrupt_return, abrupt_jump, call, effect, edge, continuation };

pub const DeoptPoint = struct {
    kind: DeoptPointKind,
    exit_ip: u32,
    first_value: u32,
    local_count: u16,
    stack_count: u16,
    first_handler: u32 = 0,
    handler_count: u16 = 0,
    accumulator: RecoveryValue,
    preserve_locals: bool = false,
};

/// One immutable catch/finally record in outer-to-inner order. The VM rebuilds
/// its private handler representation transactionally during deoptimization.
pub const RecoveryHandler = struct {
    catch_ip: u32 = none,
    finally_ip: u32 = none,
    stack_depth: u16,
    environment_depth: u16 = 0,
    class_strict_depth: u16 = 0,

    pub const none = std.math.maxInt(u32);
};

/// Immutable reconstruction table owned by one published native artifact.
/// Values are stored in locals-then-operand-stack order for each point.
pub const DeoptMetadata = struct {
    allocator: std.mem.Allocator,
    points: []DeoptPoint,
    values: []RecoveryValue,
    handlers: []RecoveryHandler,

    pub fn create(
        allocator: std.mem.Allocator,
        points: []const DeoptPoint,
        values: []const RecoveryValue,
        handlers: []const RecoveryHandler,
    ) std.mem.Allocator.Error!*DeoptMetadata {
        const metadata = try allocator.create(DeoptMetadata);
        errdefer allocator.destroy(metadata);
        const owned_points = try allocator.dupe(DeoptPoint, points);
        errdefer allocator.free(owned_points);
        const owned_values = try allocator.dupe(RecoveryValue, values);
        errdefer allocator.free(owned_values);
        const owned_handlers = try allocator.dupe(RecoveryHandler, handlers);
        metadata.* = .{
            .allocator = allocator,
            .points = owned_points,
            .values = owned_values,
            .handlers = owned_handlers,
        };
        return metadata;
    }

    pub fn destroy(self: *DeoptMetadata) void {
        const allocator = self.allocator;
        allocator.free(self.points);
        allocator.free(self.values);
        allocator.free(self.handlers);
        allocator.destroy(self);
    }
};

/// Precise movable-root candidates at one optimizer recovery/safepoint record.
/// Bit `n` names a boxed frame or scratch slot whose runtime tag may identify a
/// movable cell; the collector validates that tag. Unlisted words are proven
/// primitive for this record.
pub const StackMap = struct {
    deopt_index: u16,
    frame_pointer_slots: u64 = 0,
    scratch_pointer_slots: u128 = 0,
    /// Live fixed-width callback results before publication into scratch.
    operation_result_pointer_slots: u4 = 0,
};

pub const StackMapMetadata = struct {
    allocator: std.mem.Allocator,
    maps: []StackMap,

    pub fn create(allocator: std.mem.Allocator, maps: []const StackMap) std.mem.Allocator.Error!*StackMapMetadata {
        const metadata = try allocator.create(StackMapMetadata);
        errdefer allocator.destroy(metadata);
        metadata.* = .{ .allocator = allocator, .maps = try allocator.dupe(StackMap, maps) };
        return metadata;
    }

    pub fn destroy(self: *StackMapMetadata) void {
        const allocator = self.allocator;
        allocator.free(self.maps);
        allocator.destroy(self);
    }

    pub fn forDeopt(self: *const StackMapMetadata, deopt_index: usize) ?StackMap {
        if (deopt_index < self.maps.len and self.maps[deopt_index].deopt_index == deopt_index)
            return self.maps[deopt_index];
        for (self.maps) |map| if (map.deopt_index == deopt_index) return map;
        return null;
    }
};

/// One running native invocation exposed to the precise collector. Generated
/// code must publish a valid deopt/safepoint index before a callback can make
/// this descriptor visible to root tracing; an unset or malformed map is not
/// safe to inspect and therefore fails closed.
pub const ActiveNativeRoots = struct {
    previous: ?*const ActiveNativeRoots = null,
    frame: *NativeFrame,
    stack_maps: *const StackMapMetadata,
    frame_slot_count: u8,
    scratch_slot_count: u8,

    pub fn currentMap(self: ActiveNativeRoots) ?StackMap {
        if (self.frame_slot_count > 64 or self.scratch_slot_count > numeric_scratch_capacity) return null;
        const map = self.stack_maps.forDeopt(self.frame.deopt_index) orelse return null;
        if (map.frame_pointer_slots & ~frameSlotMask(self.frame_slot_count) != 0 or
            map.scratch_pointer_slots & ~scratchSlotMask(self.scratch_slot_count) != 0)
            return null;
        if ((map.frame_pointer_slots != 0 and self.frame.slots == null) or
            (map.scratch_pointer_slots != 0 and self.frame.scratch == null))
            return null;
        return map;
    }

    fn frameSlotMask(count: u8) u64 {
        return if (count == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(count)) - 1;
    }

    fn scratchSlotMask(count: u8) u128 {
        return if (count == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(count)) - 1;
    }
};

pub const OsrImportSource = enum(u8) { frame_slot, stack_slot, frame_location };

/// One exact VM value imported into an optimizer SSA scratch slot on OSR entry.
pub const OsrImport = struct {
    source: OsrImportSource,
    source_index: u16,
    destination: u8,
};

/// Eligibility is intentionally exact. A different IP, stack shape, handler
/// depth, or accumulator must continue in bytecode rather than guessing state.
pub const OsrEntry = struct {
    entry_ip: u32,
    first_import: u32,
    local_count: u16,
    stack_count: u16,
    handler_count: u16 = 0,
    accumulator_bits: u64,
};

/// Immutable loop-entry table prepared from optimizer SSA. Backends may only
/// advertise an entry after they can consume every import in its selected row.
pub const OsrMetadata = struct {
    allocator: std.mem.Allocator,
    entries: []OsrEntry,
    imports: []OsrImport,

    pub fn create(
        allocator: std.mem.Allocator,
        entries: []const OsrEntry,
        imports: []const OsrImport,
    ) std.mem.Allocator.Error!*OsrMetadata {
        const metadata = try allocator.create(OsrMetadata);
        errdefer allocator.destroy(metadata);
        const owned_entries = try allocator.dupe(OsrEntry, entries);
        errdefer allocator.free(owned_entries);
        const owned_imports = try allocator.dupe(OsrImport, imports);
        metadata.* = .{ .allocator = allocator, .entries = owned_entries, .imports = owned_imports };
        return metadata;
    }

    pub fn destroy(self: *OsrMetadata) void {
        const allocator = self.allocator;
        allocator.free(self.entries);
        allocator.free(self.imports);
        allocator.destroy(self);
    }

    pub fn findEntry(
        self: *const OsrMetadata,
        entry_ip: usize,
        local_count: usize,
        stack_count: usize,
        handler_count: usize,
        accumulator_bits: u64,
    ) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (entry.entry_ip == entry_ip and entry.local_count == local_count and
                entry.stack_count == stack_count and entry.handler_count == handler_count and
                entry.accumulator_bits == accumulator_bits)
                return index;
        }
        return null;
    }

    pub fn prepareScratch(
        self: *const OsrMetadata,
        entry_index: usize,
        frame_slots: []const u64,
        operand_stack: []const u64,
        scratch: []u64,
    ) bool {
        if (entry_index >= self.entries.len) return false;
        const entry = self.entries[entry_index];
        if (frame_slots.len != entry.local_count or operand_stack.len != entry.stack_count) return false;
        const first: usize = entry.first_import;
        const count: usize = entry.local_count + entry.stack_count;
        if (first > self.imports.len or count > self.imports.len - first) return false;
        for (self.imports[first .. first + count]) |import| {
            if (import.destination >= scratch.len) return false;
            switch (import.source) {
                .frame_slot, .frame_location => if (import.source_index >= frame_slots.len) return false,
                .stack_slot => if (import.source_index >= operand_stack.len) return false,
            }
        }
        for (self.imports[first .. first + count]) |import| {
            scratch[import.destination] = switch (import.source) {
                .frame_slot => frame_slots[import.source_index],
                .frame_location => import.source_index,
                .stack_slot => operand_stack[import.source_index],
            };
        }
        return true;
    }
};

pub const CompiledCode = struct {
    memory: CodeMemory,
    entry: NativeEntry,
    /// Per-artifact invalidation cell. Generated code compares this value with
    /// the immutable expected generation in its NativeFrame, so retiring one
    /// shape-dependent artifact does not force unrelated native code to exit.
    artifact_generation: std.atomic.Value(u64) = .init(0),
    baseline_tier: ?*Tier = null,
    optimizer_tier: ?*OptimizerTier = null,
    kind: CodeKind = .baseline,
    /// Fixed dispatch count for leaf entries, or the maximum managed quantum
    /// required before a side-exit/OSR region may begin native work.
    bytecode_steps: u32 = 0,
    /// Additional worst-case steps needed only if a throwing `enum_next`
    /// executes its `enum_end_completion` cleanup path.
    enum_cleanup_steps: u32 = 0,
    /// Numeric/control entries update the interpreter counter themselves and
    /// call the runtime exactly at bytecode checkpoint boundaries.
    manages_steps: bool = false,
    frame_slots: u32 = 0,
    required_numeric_slots: u64 = 0,
    /// Parameter slots that must contain canonical non-negative u32 Numbers.
    /// The VM checks this before native step accounting or slot mutation, so a
    /// failed speculative integer entry restarts safely at bytecode IP zero.
    required_u32_slots: u64 = 0,
    max_stack_depth: u8 = 0,
    deopt: ?*DeoptMetadata = null,
    stack_maps: ?*StackMapMetadata = null,
    osr: ?*OsrMetadata = null,
    native_operations: ?*NativeOperationMetadata = null,
    /// Number of emitted runtime operations that had no inline direct fast path
    /// and unconditionally call into `nativeOperationDispatch`.
    unlowered_runtime_operations: u32 = 0,
    /// Immutable admission ruling: activation-eliding entry has no callee
    /// receiver/new-target context and must refuse before executing any effect.
    requires_activation_context: bool = false,
    requires_frame_context: bool = false,
    requires_execution_context: bool = false,
    canonical_locals: bool = false,
    /// Borrowed source identity; the owning Chunk outlives its artifact.
    canonical_chunk: ?*const anyopaque = null,
    /// Machine-frame facts emitted by codegen and consumed only by an opt-in
    /// external publisher. `.none` adds no publication work on the default path.
    unwind: native_observability.UnwindPlan = .none,
    /// Present only when compilation was requested by an observability-enabled
    /// owner. Entries contain exact codegen offsets but no borrowed VM state.
    native_pc_map: ?*NativePcMapMetadata = null,
    /// False for an artifact that may only be entered through an exact OSR row.
    entry_enabled: bool = true,
    invalidation_generation: ?*const std.atomic.Value(u64) = null,
    expected_invalidation_generation: u64 = 0,
    /// A side exit may have executed observable bytecode and must resume from
    /// `deopt`; direct/restart-only entry paths reject such artifacts.
    has_side_exits: bool = false,
    has_continuation_exits: bool = false,
    continuation_only_exits: bool = false,
    /// Present only for owners created with native observability enabled. Its
    /// lifetime is exactly the executable mapping's lifetime, including epochs
    /// retained by in-flight native readers.
    native_code_metadata: ?*NativeCodeMetadata = null,

    pub fn deinit(self: *CompiledCode) void {
        // Publication backends must unregister before the executable address can
        // be reused. The owned metadata boundary preserves that ordering even
        // though the crash-path registry is scoped to this Owner.
        if (self.native_code_metadata) |metadata| metadata.destroy();
        self.memory.deinit();
        if (self.deopt) |metadata| metadata.destroy();
        if (self.stack_maps) |metadata| metadata.destroy();
        if (self.osr) |metadata| metadata.destroy();
        if (self.native_operations) |metadata| metadata.destroy();
        if (self.native_pc_map) |metadata| metadata.destroy();
        self.* = undefined;
    }

    pub fn run(self: *const CompiledCode, frame: *NativeFrame) ExitStatus {
        return @fromBackingInt(@intCast(self.entry(frame)));
    }
};

const ExecutionEpoch = struct {
    active: std.atomic.Value(usize) = .init(0),
    retired: bool = false,
    codes: std.ArrayListUnmanaged(*CompiledCode) = .empty,
};

pub const OwnerStats = struct {
    live_artifacts: usize,
    live_bytes: usize,
    retired_artifacts: usize,
    retired_bytes: usize,
    reclaimed_artifacts: usize,
    reclaimed_bytes: usize,
    shape_invalidation_events: u64,
    shape_retired_artifacts: u64,
    shape_survivor_artifacts: u64,
    shape_retired_bytes: u64,
    full_invalidation_events: u64,
    unknown_shape_invalidation_events: u64,
    shape_fallback_events: u64,
};

/// Context-owned lifetime registry for immutable compiled mappings. Adoption is
/// serialized because different shared-realm chunks can tier concurrently.
/// Invalidation rotates the execution epoch and retires the prior generation;
/// exact retirement preserves unrelated artifacts across rotations, so retired
/// mappings wait for the older-reader frontier whenever survivors crossed it.
pub const Owner = struct {
    pub const Options = struct {
        native_observability: bool = false,
        native_code_publisher: ?NativeCodePublisher = null,
    };

    allocator: ?std.mem.Allocator = null,
    native_observability: bool = false,
    native_code_publisher: ?NativeCodePublisher = null,
    signal_safe_registry: std.atomic.Value(usize) = .init(0),
    /// Protected by `lock`; zero is reserved for artifacts without metadata.
    next_native_artifact_id: u64 = 1,
    lock: std.atomic.Mutex = .unlocked,
    codes: std.ArrayListUnmanaged(*CompiledCode) = .empty,
    tiers: std.ArrayListUnmanaged(*Tier) = .empty,
    optimizer_tiers: std.ArrayListUnmanaged(*OptimizerTier) = .empty,
    active_compilations: std.atomic.Value(usize) = .init(0),
    current_execution_epoch: std.atomic.Value(usize) = .init(0),
    initial_execution_epoch: ExecutionEpoch = .{},
    execution_epochs: std.ArrayListUnmanaged(*ExecutionEpoch) = .empty,
    /// Protected by `lock`. Once an artifact survives an epoch rotation, any
    /// later retirement of that artifact must wait for every older epoch that
    /// could still have entered it, not merely the epoch receiving its mapping.
    retirement_requires_global_quiescence: bool = false,
    invalidating: std.atomic.Value(bool) = .init(false),
    invalidation_generation: std.atomic.Value(u64) = .init(0),
    live_artifacts: std.atomic.Value(usize) = .init(0),
    live_bytes: std.atomic.Value(usize) = .init(0),
    retired_artifacts: std.atomic.Value(usize) = .init(0),
    retired_bytes: std.atomic.Value(usize) = .init(0),
    reclaimed_artifacts: std.atomic.Value(usize) = .init(0),
    reclaimed_bytes: std.atomic.Value(usize) = .init(0),
    /// Lifetime attribution for precise shape-scoped retirement (#471).
    shape_invalidation_events: std.atomic.Value(u64) = .init(0),
    shape_retired_artifacts: std.atomic.Value(u64) = .init(0),
    shape_survivor_artifacts: std.atomic.Value(u64) = .init(0),
    shape_retired_bytes: std.atomic.Value(u64) = .init(0),
    full_invalidation_events: std.atomic.Value(u64) = .init(0),
    unknown_shape_invalidation_events: std.atomic.Value(u64) = .init(0),
    shape_fallback_events: std.atomic.Value(u64) = .init(0),
    /// Lifetime count of optimizing-tier publications, kept apart from
    /// `live_artifacts` (which also counts baseline code) and never reset by
    /// `clear`. Promotion evidence for a PR-249 case has to show the optimizing
    /// tier actually ran, and a jettison would otherwise erase the proof — a
    /// case that compiled and was immediately invalidated still exercised the
    /// tier (#429).
    optimizer_publications: std.atomic.Value(u64) = .init(0),
    /// Lifetime baseline publications, paired with optimizer_publications for
    /// opt-in execution attribution. This changes only at code publication.
    baseline_publications: std.atomic.Value(u64) = .init(0),
    /// Lifetime counts of optimizer call-link publication and reset, on the
    /// same footing and for the same reason as `optimizer_publications`: a
    /// PR-249 witness whose premise is concurrent slow-path call linking cannot
    /// be promoted on a green assertion, because the identical script passes
    /// with every call going through canonical dispatch (#429). Both events are
    /// per-link transitions, not per-call, so counting them costs nothing on
    /// the hit path — the hit counter stays test-only for exactly that reason.
    optimizer_call_link_publications: std.atomic.Value(u64) = .init(0),
    optimizer_call_link_resets: std.atomic.Value(u64) = .init(0),
    /// Shape tokens every published artifact speculates on, summarized as a
    /// saturating bit filter (#457). A named-property mutation consults it
    /// before firing a Class-A stop: a shape no artifact speculates on cannot
    /// invalidate a published assumption, so jettisoning for it throws away
    /// correct code and every warmed tier behind it for nothing. Membership
    /// costs one relaxed load on the mutation path.
    ///
    /// The filter only ever over-approximates. A hash collision, an unknown
    /// shape, and a shapeless receiver all report "may invalidate", which is
    /// exactly today's unconditional behavior — there is no path that reports
    /// "cannot invalidate" for a shape some artifact actually guards on.
    ///
    /// This is sound because published property caches are the optimizer's
    /// whole shape-dependency surface: an operation whose cache stayed empty
    /// goes through the runtime ABI and re-reads the live object, and call
    /// links revalidate against the callee's tier generation rather than a
    /// shape. Publishing a new kind of shape-dependent heap fact (#433's
    /// property IC records) must register it in `watchPublishedShapes` too.
    watched_shape_filter: [4]std.atomic.Value(u64) = @splat(.init(0)),
    /// Counts threads currently in the release-to-reclaim handoff window so
    /// `Owner.deinit` cannot destroy `Owner` storage after `epoch.active` drops
    /// to 0 while a releasing thread is about to call `reclaimRetiredEpochs()`.
    active_reclaimers: std.atomic.Value(usize) = .init(0),

    /// Shape identities are arena-stable pointers whose low bits are alignment
    /// zeros, so fold the whole token before selecting a bit.
    fn shapeFilterBit(token: usize) struct { word: usize, mask: u6 } {
        var hash = token;
        hash ^= hash >> 33;
        hash *%= 0xff51afd7ed558ccd;
        hash ^= hash >> 29;
        return .{ .word = (hash >> 6) & 3, .mask = @intCast(hash & 63) };
    }

    /// Record one shape this owner's published code speculates on.
    pub fn watchShapeToken(self: *Owner, token: usize) void {
        if (token == 0) return;
        const bit = shapeFilterBit(token);
        _ = self.watched_shape_filter[bit.word].fetchOr(@as(u64, 1) << bit.mask, .release);
    }

    /// Whether any compilation is currently in flight. Mutators must still
    /// trigger shape invalidation while a compilation is active so pending
    /// compiles cannot publish stale shape assumptions.
    pub fn hasActiveCompilations(self: *const Owner) bool {
        return self.active_compilations.load(.acquire) != 0;
    }

    /// Whether mutating an object with this shape could invalidate a published
    /// or in-flight assumption. Zero means no object was available and remains
    /// conservative; active compilations and in-progress invalidations also
    /// remain conservative until settled.
    pub fn shapeMayInvalidate(self: *const Owner, token: usize) bool {
        if (token == 0 or
            self.active_compilations.load(.acquire) != 0 or
            self.invalidating.load(.acquire))
        {
            return true;
        }
        const bit = shapeFilterBit(token);
        return (self.watched_shape_filter[bit.word].load(.acquire) & (@as(u64, 1) << bit.mask)) != 0;
    }

    fn clearWatchedShapes(self: *Owner) void {
        for (&self.watched_shape_filter) |*word| word.store(0, .release);
    }

    fn accumulateWatchedShapeToken(filter: *[4]u64, token: usize) void {
        if (token == 0) return;
        const bit = shapeFilterBit(token);
        filter[bit.word] |= @as(u64, 1) << bit.mask;
    }

    /// Atomically publish the exact survivor watched-shape Bloom filter without
    /// ever passing through an intermediate all-zero state visible to concurrent
    /// `parallel_js` mutators (#232).
    fn rebuildWatchedShapesLocked(self: *Owner) void {
        var filter: [4]u64 = @splat(0);
        for (self.codes.items) |code| {
            const operations = code.native_operations orelse continue;
            for (operations.property_caches) |cache| {
                for (cache.shape_tokens) |token| accumulateWatchedShapeToken(&filter, token);
                accumulateWatchedShapeToken(&filter, cache.inherited_receiver_shape_token);
                accumulateWatchedShapeToken(&filter, cache.inherited_holder_shape_token);
            }
            for (operations.global_binding_caches) |*gcache| {
                if (gcache.environment_token.load(.acquire) > NativeGlobalBindingCache.publishing_token) {
                    accumulateWatchedShapeToken(&filter, gcache.shape_token);
                }
            }
        }
        for (&self.watched_shape_filter, 0..) |*word, idx| {
            word.store(filter[idx], .release);
        }
    }

    pub const AdoptError = NativeCodePublicationError || error{ Invalidated, NativeArtifactIdExhausted };

    pub const Compilation = struct {
        owner: *Owner,

        pub fn release(self: *Compilation) void {
            _ = self.owner.active_compilations.fetchSub(1, .release);
            self.* = undefined;
        }
    };

    pub const OptimizerCompilation = struct {
        owner: *Owner,
        claim: OptimizerTier.CompilationClaim,

        pub fn release(self: *OptimizerCompilation) void {
            _ = self.owner.active_compilations.fetchSub(1, .release);
            self.* = undefined;
        }
    };

    pub const Execution = struct {
        owner: *Owner,
        epoch: *ExecutionEpoch,

        pub fn token(self: *const Execution) usize {
            return @intFromPtr(self.epoch);
        }

        pub fn release(self: *Execution) void {
            const owner = self.owner;
            const epoch = self.epoch;
            self.* = undefined;
            // Pin `active_reclaimers` BEFORE releasing the epoch count so
            // `Owner.deinit()` waits for any opportunistic reclaimer to finish
            // before resetting `Owner` storage.
            _ = owner.active_reclaimers.fetchAdd(1, .acq_rel);
            defer _ = owner.active_reclaimers.fetchSub(1, .acq_rel);
            if (epoch.active.fetchSub(1, .acq_rel) == 1 and !owner.invalidating.load(.acquire))
                owner.reclaimRetiredEpochs();
        }
    };

    pub fn init(allocator: std.mem.Allocator) Owner {
        return .{ .allocator = allocator };
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, options: Options) Owner {
        return .{
            .allocator = allocator,
            .native_observability = options.native_observability or options.native_code_publisher != null,
            .native_code_publisher = options.native_code_publisher,
        };
    }

    pub fn nativeObservabilityEnabled(self: *const Owner) bool {
        return self.native_observability;
    }

    pub fn nativeCodePublisher(self: *const Owner) ?NativeCodePublisher {
        return self.native_code_publisher;
    }

    /// Resolve an observed generated PC without locks, allocation, or borrowed
    /// result storage. The caller owns every returned string buffer.
    pub fn lookupNativeCodeSignalSafe(
        self: *Owner,
        pc: usize,
        buffers: NativeSignalSafeBuffers,
    ) NativeSignalSafeLookupError!?NativeSignalSafeSnapshot {
        const registry_address = self.signal_safe_registry.load(.acquire);
        if (registry_address == 0) return null;
        const registry: *native_observability.SignalSafeRegistry = @ptrFromInt(registry_address);
        return registry.lookup(pc, buffers);
    }

    /// Atomically adopt a mapping, register its tier for later invalidation,
    /// and publish the ready entry. Publication under the owner lock closes the
    /// race where code deletion could otherwise miss a just-compiled tier.
    pub fn adoptAndPublish(self: *Owner, tier: *Tier, compiled: CompiledCode) AdoptError!*CompiledCode {
        return self.adoptAndPublishObserved(tier, compiled, .{});
    }

    pub fn adoptAndPublishObserved(
        self: *Owner,
        tier: *Tier,
        compiled: CompiledCode,
        origin: NativeCodeOrigin,
    ) AdoptError!*CompiledCode {
        var published = false;
        errdefer if (!published) tier.invalidate();
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = try allocator.create(CompiledCode);
        errdefer allocator.destroy(owned);
        var pc_locations = try PreparedNativePcLocations.create(
            allocator,
            self.native_observability,
            compiled.native_pc_map,
            origin,
        );
        defer pc_locations.deinit();

        // Reserve artifact ID and registry pointer under `self.lock`, then
        // create/publish external native observability metadata OUTSIDE `self.lock`
        // so `gdb_jit`/`perf_jitdump` I/O and global locks never run under the spinlock.
        const obs_prep = try self.prepareNativeCodeMetadata(allocator);
        const metadata = if (obs_prep) |prep|
            try NativeCodeMetadata.create(
                allocator,
                prep.artifact_id,
                compiled.kind,
                &compiled.memory,
                compiled.unwind,
                origin,
                pc_locations.entries,
                prep.registry,
                prep.publisher,
            )
        else
            null;
        errdefer if (metadata) |value| value.destroy();

        self.acquireLock();
        defer self.lock.unlock();
        if (self.invalidating.load(.acquire)) {
            return error.Invalidated;
        }
        try self.codes.ensureUnusedCapacity(allocator, 1);
        try self.tiers.ensureUnusedCapacity(allocator, 1);
        owned.* = compiled;
        owned.native_code_metadata = metadata;
        owned.artifact_generation.store(0, .monotonic);
        owned.baseline_tier = tier;
        owned.optimizer_tier = null;
        owned.invalidation_generation = &owned.artifact_generation;
        owned.expected_invalidation_generation = 0;
        self.codes.appendAssumeCapacity(owned);
        self.tiers.appendAssumeCapacity(tier);
        tier.publishReady(owned);
        published = true;
        self.accountPublished(owned);
        return owned;
    }

    /// Adopt and publish one immutable optimizer artifact under the same owner
    /// lease as baseline code. Owner→tier lock ordering is shared with `clear`,
    /// so deletion cannot miss or overtake a successful publication.
    pub fn adoptOptimizerAndPublish(
        self: *Owner,
        tier: *OptimizerTier,
        claim: OptimizerTier.CompilationClaim,
        compiled: CompiledCode,
    ) AdoptError!*CompiledCode {
        return self.adoptOptimizerAndPublishObserved(tier, claim, compiled, .{});
    }

    pub fn adoptOptimizerAndPublishObserved(
        self: *Owner,
        tier: *OptimizerTier,
        claim: OptimizerTier.CompilationClaim,
        compiled: CompiledCode,
        origin: NativeCodeOrigin,
    ) AdoptError!*CompiledCode {
        var published = false;
        errdefer if (!published) tier.invalidateClaim(claim);
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = try allocator.create(CompiledCode);
        errdefer allocator.destroy(owned);
        var pc_locations = try PreparedNativePcLocations.create(
            allocator,
            self.native_observability,
            compiled.native_pc_map,
            origin,
        );
        defer pc_locations.deinit();

        const obs_prep = try self.prepareNativeCodeMetadata(allocator);
        const metadata = if (obs_prep) |prep|
            try NativeCodeMetadata.create(
                allocator,
                prep.artifact_id,
                compiled.kind,
                &compiled.memory,
                compiled.unwind,
                origin,
                pc_locations.entries,
                prep.registry,
                prep.publisher,
            )
        else
            null;
        errdefer if (metadata) |value| value.destroy();

        self.acquireLock();
        defer self.lock.unlock();
        if (self.invalidating.load(.acquire)) {
            return error.Invalidated;
        }
        try self.codes.ensureUnusedCapacity(allocator, 1);
        try self.optimizer_tiers.ensureUnusedCapacity(allocator, 1);
        owned.* = compiled;
        owned.native_code_metadata = metadata;
        owned.artifact_generation.store(0, .monotonic);
        owned.baseline_tier = null;
        owned.optimizer_tier = tier;
        owned.invalidation_generation = &owned.artifact_generation;
        owned.expected_invalidation_generation = 0;
        if (!tier.publishReady(claim, owned)) return error.Invalidated;
        published = true;
        self.codes.appendAssumeCapacity(owned);
        self.optimizer_tiers.appendAssumeCapacity(tier);
        self.accountPublished(owned);
        return owned;
    }

    /// Resolve one generated PC against both live and lease-retained artifacts.
    /// The half-open range rejects a return address exactly at the next mapping,
    /// and the owned result remains valid after concurrent epoch reclamation.
    pub fn lookupNativeCode(
        self: *Owner,
        allocator: std.mem.Allocator,
        pc: usize,
    ) std.mem.Allocator.Error!?NativeCodeSnapshot {
        if (!self.native_observability or self.allocator == null) return null;
        self.acquireLock();
        defer self.lock.unlock();
        if (try lookupNativeCodeList(self.codes.items, allocator, pc, false)) |snapshot| return snapshot;
        if (try lookupNativeCodeList(self.initial_execution_epoch.codes.items, allocator, pc, true)) |snapshot| return snapshot;
        for (self.execution_epochs.items) |epoch| {
            if (try lookupNativeCodeList(epoch.codes.items, allocator, pc, true)) |snapshot| return snapshot;
        }
        return null;
    }

    /// Protect one outer VM execution, amortizing invalidation synchronization
    /// across every native entry it performs. Nested VM calls inherit the same
    /// lease through `Interpreter.jit_execution_depth`.
    pub fn enterExecution(self: *Owner) ?Execution {
        if (!self.executionPermitted()) return null;
        const epoch = self.currentExecutionEpoch();
        // `.seq_cst` pairs with `reclaimDetachedChunkTiers` link scrubbing +
        // epoch active checks to prevent StoreLoad UAF reordering.
        _ = epoch.active.fetchAdd(1, .seq_cst);
        if (!self.executionPermitted() or
            self.current_execution_epoch.load(.seq_cst) != @intFromPtr(epoch))
        {
            _ = self.active_reclaimers.fetchAdd(1, .acq_rel);
            defer _ = self.active_reclaimers.fetchSub(1, .acq_rel);
            if (epoch.active.fetchSub(1, .acq_rel) == 1 and !self.invalidating.load(.acquire))
                self.reclaimRetiredEpochs();
            return null;
        }
        return .{ .owner = self, .epoch = epoch };
    }

    /// Native entry and OSR polls use this even while an outer execution lease
    /// remains active. Once invalidation starts, the lease keeps mappings alive
    /// but no later poll may enter code compiled from the retired generation.
    pub fn executionPermitted(self: *const Owner) bool {
        return !self.invalidating.load(.acquire);
    }

    pub fn executionTokenPermitted(self: *const Owner, token: usize) bool {
        return token != 0 and !self.invalidating.load(.acquire) and
            self.current_execution_epoch.load(.acquire) == token;
    }

    /// Claim compilation as an owner operation so invalidation cannot finish
    /// while a pre-existing compiler is still capable of publishing code.
    pub fn claimCompilation(self: *Owner, tier: *Tier, threshold: u32) ?Compilation {
        // Every bytecode call reaches here; a chunk that already published or
        // rejected its baseline tier must not pay the claim's two atomics.
        if (tier.loadState() != .cold) return null;
        if (self.invalidating.load(.acquire)) return null;
        _ = self.active_compilations.fetchAdd(1, .acquire);
        if (self.invalidating.load(.acquire) or !tier.observeEntry(threshold)) {
            _ = self.active_compilations.fetchSub(1, .release);
            return null;
        }
        return .{ .owner = self };
    }

    pub fn claimOptimizerCompilation(
        self: *Owner,
        tier: *OptimizerTier,
        profile: *const OptimizerProfile,
        threshold: u64,
    ) ?OptimizerCompilation {
        // Likewise skip the claim for a ready/rejected tier, and for a
        // profiling one still below the threshold.
        switch (tier.state.load(.monotonic)) {
            .cold, .profiling => {},
            else => return null,
        }
        if (profile.entries.load(.monotonic) < threshold) {
            tier.beginProfiling();
            return null;
        }
        if (self.invalidating.load(.acquire)) return null;
        _ = self.active_compilations.fetchAdd(1, .acquire);
        if (self.invalidating.load(.acquire)) {
            _ = self.active_compilations.fetchSub(1, .release);
            return null;
        }
        const claim = tier.claimCompilation(profile, threshold) orelse {
            _ = self.active_compilations.fetchSub(1, .release);
            return null;
        };
        return .{ .owner = self, .claim = claim };
    }

    pub fn claimOptimizerOsrCompilation(
        self: *Owner,
        tier: *OptimizerTier,
        profile: *const OptimizerProfile,
        backedge_threshold: u64,
    ) ?OptimizerCompilation {
        switch (tier.state.load(.monotonic)) {
            .cold, .profiling => {},
            else => return null,
        }
        if (profile.backedges.load(.monotonic) < backedge_threshold) {
            tier.beginProfiling();
            return null;
        }
        if (self.invalidating.load(.acquire)) return null;
        _ = self.active_compilations.fetchAdd(1, .acquire);
        if (self.invalidating.load(.acquire)) {
            _ = self.active_compilations.fetchSub(1, .release);
            return null;
        }
        const claim = tier.claimOsrCompilation(profile, backedge_threshold) orelse {
            _ = self.active_compilations.fetchSub(1, .release);
            return null;
        };
        return .{ .owner = self, .claim = claim };
    }

    /// Jettison every published tier and rotate the execution epoch. Existing
    /// readers retain only the detached generation; later readers enter the
    /// fresh epoch and cannot postpone reclamation of the retired mappings.
    pub fn clear(self: *Owner) void {
        if (self.allocator == null) return;
        self.beginInvalidation();
        while (self.active_compilations.load(.acquire) != 0) std.Thread.yield() catch {};

        self.acquireLock();
        const old_epoch = self.currentExecutionEpochLocked();
        const new_epoch = self.createExecutionEpochLocked() catch {
            self.lock.unlock();
            self.clearAfterReadersRetire();
            return;
        };
        self.rotateAllLocked(old_epoch, new_epoch);
        self.lock.unlock();
        self.invalidating.store(false, .release);
        self.reclaimRetiredEpochs();
    }

    /// Retire only artifacts whose immutable property-cache metadata names the
    /// exact pre-transition shape. The saturating owner filter remains the
    /// cheap mutation-path precheck; this locked scan removes its false
    /// positives and partitions executable lifetime by artifact (#471).
    /// Mutations without an object token retain the conservative full-owner
    /// stop; shapeless receivers use the explicit empty-receiver token.
    pub fn clearShape(self: *Owner, shape_token: usize) bool {
        if (shape_token == 0) {
            const had_artifacts = self.hasPublishedArtifacts();
            if (had_artifacts) {
                _ = self.unknown_shape_invalidation_events.fetchAdd(1, .monotonic);
                self.clear();
            }
            return had_artifacts;
        }
        const allocator = self.allocator orelse return false;
        // Pre-scan published artifacts before asserting the realm-wide
        // invalidation barrier so Bloom false positives from unrelated shapes
        // do not stall mutators when no compilation is in flight.
        if (self.active_compilations.load(.acquire) == 0) {
            self.acquireLock();
            var any_affected = false;
            for (self.codes.items) |code| if (codeWatchesShape(code, shape_token)) {
                any_affected = true;
                break;
            };
            const no_in_flight = self.active_compilations.load(.acquire) == 0;
            self.lock.unlock();
            if (!any_affected and no_in_flight) return false;
        }
        self.beginInvalidation();
        while (self.active_compilations.load(.acquire) != 0) std.Thread.yield() catch {};

        self.acquireLock();
        var affected_count: usize = 0;
        for (self.codes.items) |code| if (codeWatchesShape(code, shape_token)) {
            affected_count += 1;
        };
        if (affected_count == 0) {
            self.lock.unlock();
            self.invalidating.store(false, .release);
            return false;
        }

        const old_epoch = self.currentExecutionEpochLocked();
        const new_epoch = self.createExecutionEpochLocked() catch {
            self.lock.unlock();
            _ = self.shape_fallback_events.fetchAdd(1, .monotonic);
            // Keep publication and native entry closed across the fallback.
            // Reopening before a second `clear` could execute the exact stale
            // shape assumption whose targeted retirement failed to allocate.
            self.clearAfterReadersRetire();
            return true;
        };
        std.debug.assert(!old_epoch.retired and old_epoch.codes.items.len == 0);
        var retired_codes: std.ArrayListUnmanaged(*CompiledCode) = .empty;
        retired_codes.ensureTotalCapacity(allocator, affected_count) catch {
            _ = self.shape_fallback_events.fetchAdd(1, .monotonic);
            self.rotateAllLocked(old_epoch, new_epoch);
            self.lock.unlock();
            self.invalidating.store(false, .release);
            self.reclaimRetiredEpochs();
            return true;
        };

        var survivor_count: usize = 0;
        for (self.codes.items) |code| {
            if (codeWatchesShape(code, shape_token)) {
                _ = code.artifact_generation.fetchAdd(1, .acq_rel);
                if (code.native_code_metadata) |metadata| metadata.markRetired();
                if (code.baseline_tier) |tier| tier.invalidate();
                if (code.optimizer_tier) |tier| tier.invalidate();
                retired_codes.appendAssumeCapacity(code);
            } else {
                self.codes.items[survivor_count] = code;
                survivor_count += 1;
            }
        }
        self.codes.items.len = survivor_count;
        compactReadyTiers(&self.tiers);
        compactReadyOptimizerTiers(&self.optimizer_tiers);
        self.rebuildWatchedShapesLocked();

        old_epoch.codes = retired_codes;
        old_epoch.retired = true;
        const retired_size = codeListBytes(old_epoch.codes.items);
        _ = self.live_artifacts.fetchSub(affected_count, .monotonic);
        _ = self.live_bytes.fetchSub(retired_size, .monotonic);
        _ = self.retired_artifacts.fetchAdd(affected_count, .monotonic);
        _ = self.retired_bytes.fetchAdd(retired_size, .monotonic);
        _ = self.shape_invalidation_events.fetchAdd(1, .monotonic);
        _ = self.shape_retired_artifacts.fetchAdd(affected_count, .monotonic);
        _ = self.shape_survivor_artifacts.fetchAdd(survivor_count, .monotonic);
        _ = self.shape_retired_bytes.fetchAdd(retired_size, .monotonic);
        self.retirement_requires_global_quiescence =
            self.retirement_requires_global_quiescence or survivor_count != 0;
        self.recordInvalidation();
        self.current_execution_epoch.store(@intFromPtr(new_epoch), .release);
        self.lock.unlock();
        self.invalidating.store(false, .release);
        self.reclaimRetiredEpochs();
        return true;
    }

    /// Unregister and reclaim any baseline/optimizer artifacts belonging to a
    /// GC-collected dynamic-code `Chunk` (`OwnedCodeArena` finalizer, #1143).
    /// Safe only once the owning chunk is unreachable from every live thread,
    /// closure, activation, and call link.
    pub fn reclaimDetachedChunkTiers(self: *Owner, baseline_tier: *Tier, optimizer_tier: *OptimizerTier) void {
        const allocator = self.allocator orelse return;
        // Serialize against `clearAfterReadersRetire`, `deinit`, and concurrent
        // invalidations/publications so epoch retirement cannot race or deadlock.
        self.beginInvalidation();
        var invalidation_released = false;
        defer if (!invalidation_released) self.invalidating.store(false, .release);

        var should_reclaim_epochs = false;
        var deferred_destroy: std.ArrayListUnmanaged(*CompiledCode) = .empty;
        var deferred_destroy_bytes: usize = 0;
        var must_drain_before_destroy = false;
        {
            self.acquireLock();
            defer self.lock.unlock();

            var kept_tiers: usize = 0;
            for (self.tiers.items) |tier| {
                if (tier != baseline_tier) {
                    self.tiers.items[kept_tiers] = tier;
                    kept_tiers += 1;
                }
            }
            self.tiers.items.len = kept_tiers;

            var kept_opt_tiers: usize = 0;
            for (self.optimizer_tiers.items) |tier| {
                if (tier != optimizer_tier) {
                    self.optimizer_tiers.items[kept_opt_tiers] = tier;
                    kept_opt_tiers += 1;
                }
            }
            self.optimizer_tiers.items.len = kept_opt_tiers;

            // Count matching artifacts and pre-reserve `detached` BEFORE mutating
            // `self.codes` so OOM can never free live code immediately.
            var match_count: usize = 0;
            for (self.codes.items) |code| {
                if (code.baseline_tier == baseline_tier or code.optimizer_tier == optimizer_tier) {
                    match_count += 1;
                }
            }

            var detached: std.ArrayListUnmanaged(*CompiledCode) = .empty;
            const detached_reserved = if (match_count != 0) blk: {
                detached.ensureTotalCapacity(allocator, match_count) catch break :blk false;
                break :blk true;
            } else true;

            if (!detached_reserved) {
                // OOM reserving `detached`: scrub all matching links/tiers and
                // drain all active execution epochs OUTSIDE `self.lock`, then
                // reclaim matching artifacts safely in-place without freeing live code.
                for (self.codes.items) |code| {
                    if (code.baseline_tier == baseline_tier or code.optimizer_tier == optimizer_tier) {
                        _ = code.artifact_generation.fetchAdd(1, .seq_cst);
                        if (code.native_code_metadata) |metadata| metadata.markRetired();
                        for (self.codes.items) |survivor| {
                            const ops = survivor.native_operations orelse continue;
                            for (ops.call_links) |*link| {
                                if (link.target_artifact.load(.acquire) == @intFromPtr(code)) {
                                    _ = link.reset();
                                }
                            }
                        }
                    }
                }
                self.lock.unlock();
                while (!self.allExecutionEpochsIdle()) std.Thread.yield() catch {};
                self.acquireLock();
                var kept_oom: usize = 0;
                var removed_oom_count: usize = 0;
                var removed_oom_bytes: usize = 0;
                for (self.codes.items) |code| {
                    if (code.baseline_tier == baseline_tier or code.optimizer_tier == optimizer_tier) {
                        code.baseline_tier = null;
                        code.optimizer_tier = null;
                        removed_oom_count += 1;
                        removed_oom_bytes += code.memory.mapping.len;
                        code.deinit();
                        allocator.destroy(code);
                    } else {
                        self.codes.items[kept_oom] = code;
                        kept_oom += 1;
                    }
                }
                self.codes.items.len = kept_oom;
                if (removed_oom_count != 0) {
                    _ = self.live_artifacts.fetchSub(removed_oom_count, .monotonic);
                    _ = self.live_bytes.fetchSub(removed_oom_bytes, .monotonic);
                    _ = self.reclaimed_artifacts.fetchAdd(removed_oom_count, .monotonic);
                    _ = self.reclaimed_bytes.fetchAdd(removed_oom_bytes, .monotonic);
                    self.rebuildWatchedShapesLocked();
                }
                for (self.initial_execution_epoch.codes.items) |code| {
                    if (code.baseline_tier == baseline_tier) code.baseline_tier = null;
                    if (code.optimizer_tier == optimizer_tier) code.optimizer_tier = null;
                }
                for (self.execution_epochs.items) |epoch| {
                    for (epoch.codes.items) |code| {
                        if (code.baseline_tier == baseline_tier) code.baseline_tier = null;
                        if (code.optimizer_tier == optimizer_tier) code.optimizer_tier = null;
                    }
                }
                return;
            }

            var kept_codes: usize = 0;
            var removed_bytes: usize = 0;
            for (self.codes.items) |code| {
                if (code.baseline_tier == baseline_tier or code.optimizer_tier == optimizer_tier) {
                    _ = code.artifact_generation.fetchAdd(1, .seq_cst);
                    if (code.native_code_metadata) |metadata| metadata.markRetired();
                    code.baseline_tier = null;
                    code.optimizer_tier = null;
                    removed_bytes += code.memory.mapping.len;
                    detached.appendAssumeCapacity(code);
                } else {
                    self.codes.items[kept_codes] = code;
                    kept_codes += 1;
                }
            }
            self.codes.items.len = kept_codes;

            // Scrub any surviving `NativeCallLink` pointing to a detached artifact (#192).
            if (detached.items.len != 0) {
                for (self.codes.items) |survivor| {
                    const ops = survivor.native_operations orelse continue;
                    for (ops.call_links) |*link| {
                        const target = link.target_artifact.load(.seq_cst);
                        if (target == 0) continue;
                        for (detached.items) |dead| {
                            if (target == @intFromPtr(dead)) {
                                _ = link.reset();
                                break;
                            }
                        }
                    }
                }
            }

            // Scrub stale tier pointers on any retired artifacts awaiting epoch
            // reclamation so `clear`/`deinit` never dereference freed chunk memory.
            for (self.initial_execution_epoch.codes.items) |code| {
                if (code.baseline_tier == baseline_tier) code.baseline_tier = null;
                if (code.optimizer_tier == optimizer_tier) code.optimizer_tier = null;
            }
            for (self.execution_epochs.items) |epoch| {
                for (epoch.codes.items) |code| {
                    if (code.baseline_tier == baseline_tier) code.baseline_tier = null;
                    if (code.optimizer_tier == optimizer_tier) code.optimizer_tier = null;
                }
            }

            const removed_count = detached.items.len;
            if (removed_count != 0) {
                _ = self.live_artifacts.fetchSub(removed_count, .monotonic);
                _ = self.live_bytes.fetchSub(removed_bytes, .monotonic);
                self.rebuildWatchedShapesLocked();

                // `.seq_cst` loads pair with `enterExecution`'s `.seq_cst` increment
                // so no concurrent reader can observe a scrubbed link after we observe active == 0.
                var any_active = self.initial_execution_epoch.active.load(.seq_cst) != 0;
                if (!any_active) {
                    for (self.execution_epochs.items) |epoch| {
                        if (epoch.active.load(.seq_cst) != 0) {
                            any_active = true;
                            break;
                        }
                    }
                }
                if (any_active) {
                    const old_epoch = self.currentExecutionEpochLocked();
                    if (self.createExecutionEpochLocked()) |new_epoch| {
                        old_epoch.codes = detached;
                        old_epoch.retired = true;
                        _ = self.retired_artifacts.fetchAdd(removed_count, .monotonic);
                        _ = self.retired_bytes.fetchAdd(removed_bytes, .monotonic);
                        self.retirement_requires_global_quiescence =
                            self.retirement_requires_global_quiescence or kept_codes != 0;
                        self.current_execution_epoch.store(@intFromPtr(new_epoch), .seq_cst);
                        should_reclaim_epochs = true;
                    } else |_| {
                        // OOM creating a fresh epoch: drop `self.lock` BEFORE waiting
                        // for active readers to drain so readers cannot deadlock on `self.lock`.
                        deferred_destroy = detached;
                        deferred_destroy_bytes = removed_bytes;
                        must_drain_before_destroy = true;
                    }
                } else {
                    deferred_destroy = detached;
                    deferred_destroy_bytes = removed_bytes;
                }
            } else {
                detached.deinit(allocator);
            }
        }
        if (must_drain_before_destroy) {
            while (!self.allExecutionEpochsIdle()) std.Thread.yield() catch {};
        }
        if (deferred_destroy.items.len != 0) {
            const count = deferred_destroy.items.len;
            for (deferred_destroy.items) |code| {
                code.deinit();
                allocator.destroy(code);
            }
            deferred_destroy.deinit(allocator);
            _ = self.reclaimed_artifacts.fetchAdd(count, .monotonic);
            _ = self.reclaimed_bytes.fetchAdd(deferred_destroy_bytes, .monotonic);
        }
        self.invalidating.store(false, .release);
        invalidation_released = true;
        if (should_reclaim_epochs) self.reclaimRetiredEpochs();
    }

    pub fn deinit(self: *Owner) void {
        const allocator = self.allocator orelse return;
        self.beginInvalidation();
        while (self.active_compilations.load(.acquire) != 0 or
            !self.allExecutionEpochsIdle() or
            self.active_reclaimers.load(.acquire) != 0)
            std.Thread.yield() catch {};
        self.acquireLock();
        for (self.tiers.items) |tier| tier.invalidate();
        for (self.optimizer_tiers.items) |tier| tier.invalidate();
        self.destroyCodeListLocked(&self.codes, false);
        self.destroyCodeListLocked(&self.initial_execution_epoch.codes, true);
        for (self.execution_epochs.items) |epoch| {
            self.destroyCodeListLocked(&epoch.codes, true);
            allocator.destroy(epoch);
        }
        self.codes.deinit(allocator);
        self.tiers.deinit(allocator);
        self.optimizer_tiers.deinit(allocator);
        self.execution_epochs.deinit(allocator);
        const signal_safe_registry = self.signal_safe_registry.load(.monotonic);
        if (signal_safe_registry != 0) {
            const registry: *native_observability.SignalSafeRegistry = @ptrFromInt(signal_safe_registry);
            allocator.destroy(registry);
        }
        self.lock.unlock();
        self.* = .{};
    }

    pub fn stats(self: *const Owner) OwnerStats {
        return .{
            .live_artifacts = self.live_artifacts.load(.acquire),
            .live_bytes = self.live_bytes.load(.acquire),
            .retired_artifacts = self.retired_artifacts.load(.acquire),
            .retired_bytes = self.retired_bytes.load(.acquire),
            .reclaimed_artifacts = self.reclaimed_artifacts.load(.acquire),
            .reclaimed_bytes = self.reclaimed_bytes.load(.acquire),
            .shape_invalidation_events = self.shape_invalidation_events.load(.acquire),
            .shape_retired_artifacts = self.shape_retired_artifacts.load(.acquire),
            .shape_survivor_artifacts = self.shape_survivor_artifacts.load(.acquire),
            .shape_retired_bytes = self.shape_retired_bytes.load(.acquire),
            .full_invalidation_events = self.full_invalidation_events.load(.acquire),
            .unknown_shape_invalidation_events = self.unknown_shape_invalidation_events.load(.acquire),
            .shape_fallback_events = self.shape_fallback_events.load(.acquire),
        };
    }

    pub fn hasPublishedArtifacts(self: *const Owner) bool {
        return self.live_artifacts.load(.acquire) != 0;
    }

    fn acquireLock(self: *Owner) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    const PreparedNativeMetadata = struct {
        artifact_id: u64,
        registry: *native_observability.SignalSafeRegistry,
        publisher: ?native_observability.Publisher,
    };

    fn prepareNativeCodeMetadata(
        self: *Owner,
        allocator: std.mem.Allocator,
    ) AdoptError!?PreparedNativeMetadata {
        if (!self.native_observability) return null;
        self.acquireLock();
        defer self.lock.unlock();
        if (self.invalidating.load(.acquire)) return error.Invalidated;
        const artifact_id = self.next_native_artifact_id;
        if (artifact_id == std.math.maxInt(u64)) return error.NativeArtifactIdExhausted;
        const signal_safe_registry_address = self.signal_safe_registry.load(.monotonic);
        const signal_safe_registry = if (signal_safe_registry_address != 0)
            @as(*native_observability.SignalSafeRegistry, @ptrFromInt(signal_safe_registry_address))
        else registry: {
            const value = try allocator.create(native_observability.SignalSafeRegistry);
            value.* = .{};
            self.signal_safe_registry.store(@intFromPtr(value), .release);
            break :registry value;
        };
        self.next_native_artifact_id = artifact_id + 1;
        return .{
            .artifact_id = artifact_id,
            .registry = signal_safe_registry,
            .publisher = self.native_code_publisher,
        };
    }

    fn currentExecutionEpoch(self: *Owner) *ExecutionEpoch {
        const address = self.current_execution_epoch.load(.acquire);
        if (address != 0) return @ptrFromInt(address);
        self.acquireLock();
        defer self.lock.unlock();
        return self.currentExecutionEpochLocked();
    }

    fn currentExecutionEpochLocked(self: *Owner) *ExecutionEpoch {
        const address = self.current_execution_epoch.load(.monotonic);
        if (address != 0) return @ptrFromInt(address);
        const epoch = &self.initial_execution_epoch;
        self.current_execution_epoch.store(@intFromPtr(epoch), .release);
        return epoch;
    }

    fn createExecutionEpochLocked(self: *Owner) std.mem.Allocator.Error!*ExecutionEpoch {
        const current = self.current_execution_epoch.load(.monotonic);
        // Reuse an idle, non-retired epoch struct (including the embedded
        // `initial_execution_epoch`) so `ExecutionEpoch` storage stays alive
        // until `Owner.deinit()` while keeping `execution_epochs.len` bounded.
        if (@intFromPtr(&self.initial_execution_epoch) != current and
            !self.initial_execution_epoch.retired and
            self.initial_execution_epoch.codes.items.len == 0 and
            self.initial_execution_epoch.active.load(.acquire) == 0)
        {
            return &self.initial_execution_epoch;
        }
        for (self.execution_epochs.items) |existing| {
            if (@intFromPtr(existing) != current and
                !existing.retired and
                existing.codes.items.len == 0 and
                existing.active.load(.acquire) == 0)
            {
                return existing;
            }
        }
        const allocator = self.allocator.?;
        const epoch = try allocator.create(ExecutionEpoch);
        errdefer allocator.destroy(epoch);
        epoch.* = .{};
        try self.execution_epochs.append(allocator, epoch);
        return epoch;
    }

    fn allExecutionEpochsIdle(self: *Owner) bool {
        self.acquireLock();
        defer self.lock.unlock();
        if (self.initial_execution_epoch.active.load(.acquire) != 0) return false;
        for (self.execution_epochs.items) |epoch|
            if (epoch.active.load(.acquire) != 0) return false;
        return true;
    }

    fn rotateAllLocked(self: *Owner, old_epoch: *ExecutionEpoch, new_epoch: *ExecutionEpoch) void {
        std.debug.assert(!old_epoch.retired and old_epoch.codes.items.len == 0);
        self.recordInvalidation();
        _ = self.full_invalidation_events.fetchAdd(1, .monotonic);
        for (self.codes.items) |code| {
            _ = code.artifact_generation.fetchAdd(1, .acq_rel);
            if (code.native_code_metadata) |metadata| metadata.markRetired();
        }
        for (self.tiers.items) |tier| tier.invalidate();
        self.tiers.clearRetainingCapacity();
        for (self.optimizer_tiers.items) |tier| tier.invalidate();
        self.optimizer_tiers.clearRetainingCapacity();
        // Nothing speculates on any shape once every tier is jettisoned, so the
        // filter starts empty again instead of carrying retired dependencies.
        self.clearWatchedShapes();
        old_epoch.codes = self.codes;
        old_epoch.retired = true;
        self.codes = .empty;
        const retired_count = old_epoch.codes.items.len;
        const retired_size = codeListBytes(old_epoch.codes.items);
        _ = self.live_artifacts.fetchSub(retired_count, .monotonic);
        _ = self.live_bytes.fetchSub(retired_size, .monotonic);
        _ = self.retired_artifacts.fetchAdd(retired_count, .monotonic);
        _ = self.retired_bytes.fetchAdd(retired_size, .monotonic);
        self.current_execution_epoch.store(@intFromPtr(new_epoch), .release);
    }

    fn clearAfterReadersRetire(self: *Owner) void {
        self.acquireLock();
        self.recordInvalidation();
        _ = self.full_invalidation_events.fetchAdd(1, .monotonic);
        for (self.codes.items) |code| {
            _ = code.artifact_generation.fetchAdd(1, .acq_rel);
            if (code.native_code_metadata) |metadata| metadata.markRetired();
        }
        self.lock.unlock();
        while (!self.allExecutionEpochsIdle()) std.Thread.yield() catch {};
        self.acquireLock();
        for (self.tiers.items) |tier| tier.invalidate();
        self.tiers.clearRetainingCapacity();
        for (self.optimizer_tiers.items) |tier| tier.invalidate();
        self.optimizer_tiers.clearRetainingCapacity();
        self.clearWatchedShapes();
        self.destroyCodeListLocked(&self.codes, false);
        self.lock.unlock();
        self.invalidating.store(false, .release);
        self.reclaimRetiredEpochs();
    }

    fn reclaimRetiredEpochs(self: *Owner) void {
        if (self.allocator == null) return;
        self.acquireLock();
        defer self.lock.unlock();
        const current = self.current_execution_epoch.load(.monotonic);
        if (self.retirement_requires_global_quiescence) {
            if (@intFromPtr(&self.initial_execution_epoch) != current and
                self.initial_execution_epoch.active.load(.acquire) != 0)
                return;
            for (self.execution_epochs.items) |epoch|
                if (@intFromPtr(epoch) != current and epoch.active.load(.acquire) != 0) return;
            // No reader can newly enter a non-current epoch. All artifacts that
            // crossed an earlier rotation are therefore behind the frontier.
            self.retirement_requires_global_quiescence = false;
        }
        if (self.initial_execution_epoch.retired and
            self.initial_execution_epoch.active.load(.acquire) == 0)
        {
            self.destroyCodeListLocked(&self.initial_execution_epoch.codes, true);
            self.initial_execution_epoch.retired = false;
        }
        for (self.execution_epochs.items) |epoch| {
            if (@intFromPtr(epoch) != current and epoch.retired and epoch.active.load(.acquire) == 0) {
                self.destroyCodeListLocked(&epoch.codes, true);
                epoch.retired = false;
            }
        }
    }

    fn destroyCodeListLocked(self: *Owner, list: *std.ArrayListUnmanaged(*CompiledCode), retired: bool) void {
        const allocator = self.allocator.?;
        const count = list.items.len;
        const bytes = codeListBytes(list.items);
        for (list.items) |code| {
            code.deinit();
            allocator.destroy(code);
        }
        list.deinit(allocator);
        list.* = .empty;
        if (retired) {
            _ = self.retired_artifacts.fetchSub(count, .monotonic);
            _ = self.retired_bytes.fetchSub(bytes, .monotonic);
        } else {
            _ = self.live_artifacts.fetchSub(count, .monotonic);
            _ = self.live_bytes.fetchSub(bytes, .monotonic);
        }
        _ = self.reclaimed_artifacts.fetchAdd(count, .monotonic);
        _ = self.reclaimed_bytes.fetchAdd(bytes, .monotonic);
    }

    fn accountPublished(self: *Owner, code: *const CompiledCode) void {
        _ = self.live_artifacts.fetchAdd(1, .monotonic);
        _ = self.live_bytes.fetchAdd(code.memory.mapping.len, .monotonic);
        if (code.kind == .optimizer)
            _ = self.optimizer_publications.fetchAdd(1, .monotonic)
        else
            _ = self.baseline_publications.fetchAdd(1, .monotonic);
        self.watchPublishedShapes(code);
    }

    /// How many baseline-tier artifacts this owner has ever published.
    pub fn baselinePublications(self: *const Owner) u64 {
        return self.baseline_publications.load(.acquire);
    }

    /// How many optimizing-tier artifacts this owner has ever published.
    pub fn optimizerPublications(self: *const Owner) u64 {
        return self.optimizer_publications.load(.acquire);
    }

    /// A call-link tuple was published coherently for a still-current target.
    pub fn recordCallLinkPublication(self: *Owner) void {
        _ = self.optimizer_call_link_publications.fetchAdd(1, .monotonic);
    }

    /// A published tuple was rejected at revalidation and cleared, which is the
    /// stale-target half of the writer/writer contract.
    pub fn recordCallLinkReset(self: *Owner) void {
        _ = self.optimizer_call_link_resets.fetchAdd(1, .monotonic);
    }

    pub fn optimizerCallLinkPublications(self: *const Owner) u64 {
        return self.optimizer_call_link_publications.load(.acquire);
    }

    pub fn optimizerCallLinkResets(self: *const Owner) u64 {
        return self.optimizer_call_link_resets.load(.acquire);
    }

    /// Register every shape a freshly published artifact speculates on, so a
    /// later mutation can tell whether it could invalidate this code (#457).
    /// Property caches are the optimizer's whole heap-fact surface today; an
    /// artifact without native operations simply speculates on no shape.
    fn watchPublishedShapes(self: *Owner, code: *const CompiledCode) void {
        const operations = code.native_operations orelse return;
        for (operations.property_caches) |cache| {
            for (cache.shape_tokens) |token| self.watchShapeToken(token);
            self.watchShapeToken(cache.inherited_receiver_shape_token);
            self.watchShapeToken(cache.inherited_holder_shape_token);
        }
        for (operations.global_binding_caches) |*gcache| {
            if (gcache.environment_token.load(.acquire) > NativeGlobalBindingCache.publishing_token) {
                self.watchShapeToken(gcache.shape_token);
            }
        }
    }

    fn beginInvalidation(self: *Owner) void {
        while (self.invalidating.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
            while (self.invalidating.load(.acquire)) std.Thread.yield() catch {};
        }
    }

    fn recordInvalidation(self: *Owner) void {
        _ = self.invalidation_generation.fetchAdd(1, .acq_rel);
    }
};

fn lookupNativeCodeList(
    codes: []const *CompiledCode,
    allocator: std.mem.Allocator,
    pc: usize,
    retired: bool,
) std.mem.Allocator.Error!?NativeCodeSnapshot {
    for (codes) |code| {
        const metadata = code.native_code_metadata orelse continue;
        if (pc >= metadata.pc_start and pc < metadata.pc_end)
            return try metadata.snapshot(allocator, code.kind, retired, pc);
    }
    return null;
}

fn codeWatchesShape(code: *const CompiledCode, shape_token: usize) bool {
    const operations = code.native_operations orelse return false;
    for (operations.property_caches) |cache| {
        for (cache.shape_tokens) |token| if (token == shape_token) return true;
        if (cache.inherited_receiver_shape_token == shape_token or
            cache.inherited_holder_shape_token == shape_token)
            return true;
    }
    for (operations.global_binding_caches) |*gcache| {
        if (gcache.environment_token.load(.acquire) > NativeGlobalBindingCache.publishing_token and
            gcache.shape_token == shape_token)
        {
            return true;
        }
    }
    return false;
}

fn compactReadyTiers(tiers: *std.ArrayListUnmanaged(*Tier)) void {
    var survivor_count: usize = 0;
    for (tiers.items) |tier| if (tier.loadState() == .ready) {
        tiers.items[survivor_count] = tier;
        survivor_count += 1;
    };
    tiers.items.len = survivor_count;
}

fn compactReadyOptimizerTiers(tiers: *std.ArrayListUnmanaged(*OptimizerTier)) void {
    var survivor_count: usize = 0;
    for (tiers.items) |tier| if (tier.state.load(.acquire) == .ready) {
        tiers.items[survivor_count] = tier;
        survivor_count += 1;
    };
    tiers.items.len = survivor_count;
}

fn codeListBytes(codes: []const *CompiledCode) usize {
    var total: usize = 0;
    for (codes) |code| total += code.memory.mapping.len;
    return total;
}

pub const CodeMemory = executable_memory.Memory;

/// Compile the smallest real native entry: publish one exact NaN-boxed word as
/// a completed result. This is the backend/ABI bring-up primitive used before
/// bytecode lowering; it deliberately knows nothing about source text.
pub fn compileConstantEntry(result_bits: u64) !CompiledCode {
    return compileConstantEntryWithPcMap(result_bits, null);
}

/// Observed variant of the leaf bring-up primitive. The store completes the
/// folded constant load; status publication and return belong to the exact
/// bytecode exit selected by the architecture-neutral compiler.
pub fn compileConstantEntryObserved(result_bits: u64, exit_bytecode_offset: usize) !CompiledCode {
    return compileConstantEntryWithPcMap(result_bits, exit_bytecode_offset);
}

fn compileConstantEntryWithPcMap(result_bits: u64, exit_bytecode_offset: ?usize) !CompiledCode {
    if (!supported) return error.UnsupportedTarget;
    if (builtin.cpu.arch == .x86_64) {
        return @import("jit/compiler_x86_64.zig").compileConstantEntry(result_bits, exit_bytecode_offset);
    }
    if (builtin.cpu.arch != .aarch64) return error.UnsupportedTarget;

    var memory = try CodeMemory.init(32);
    errdefer memory.deinit();
    var assembler = aarch64.Assembler.init(memory.writableBytes());
    var pc_map = NativePcMapBuilder.init(std.heap.smp_allocator, exit_bytecode_offset != null);
    defer pc_map.deinit();
    try pc_map.mark(0, 0);
    try assembler.movImmediate64(1, result_bits);
    try assembler.store64(1, 0, @offsetOf(NativeFrame, "result_bits"));
    if (exit_bytecode_offset) |bytecode| try pc_map.mark(assembler.position(), bytecode);
    try assembler.movImmediate32(0, @backingInt(ExitStatus.complete));
    try assembler.ret();
    try memory.publish(assembler.bytes().len);
    const native_pc_map = try pc_map.finishWithAllocator(std.heap.smp_allocator);
    errdefer if (native_pc_map) |metadata| metadata.destroy();

    const entry: NativeEntry = @ptrCast(@alignCast(memory.executableBytes().ptr));
    return .{
        .memory = memory,
        .entry = entry,
        .unwind = .aarch64_leaf,
        .native_pc_map = native_pc_map,
    };
}

test "CodeMemory rejects empty mappings" {
    if (!executable_memory_supported) return error.SkipZigTest;
    try std.testing.expectError(error.InvalidCapacity, CodeMemory.init(0));
}

test "optimizer backend matrix declares only macOS AArch64" {
    try std.testing.expectEqual(
        OptimizerBackend.macos_aarch64,
        optimizerBackend(.macos, .aarch64).?,
    );
    try std.testing.expect(optimizerBackend(.macos, .x86_64) == null);
    try std.testing.expect(optimizerBackend(.ios, .aarch64) == null);
    try std.testing.expect(optimizerBackend(.linux, .aarch64) == null);
    try std.testing.expect(optimizerBackend(.linux, .x86_64) == null);
    try std.testing.expectEqual(optimizer_backend != null, optimizer_supported);
    try std.testing.expectEqual(optimizer_supported, supported);
    try std.testing.expect(executable_memory.profileFor(.linux, .aarch64) != null);
    try std.testing.expect(executable_memory.profileFor(.linux, .x86_64) != null);
}

test "Tier claims compilation exactly at its hot threshold" {
    var tier = Tier{};
    try std.testing.expect(!tier.observeEntry(3));
    try std.testing.expect(!tier.observeEntry(3));
    try std.testing.expect(tier.observeEntry(3));
    try std.testing.expectEqual(TierState.compiling, tier.loadState());
    try std.testing.expect(!tier.observeEntry(3));
    var code: CompiledCode = undefined;
    tier.publishReady(&code);
    try std.testing.expectEqual(TierState.ready, tier.loadState());
    try std.testing.expectEqual(&code, tier.loadCode().?);
}

test "Tier caches an unsupported compilation" {
    var tier = Tier{};
    try std.testing.expect(tier.observeEntry(1));
    tier.publishRejected();
    try std.testing.expectEqual(TierState.rejected, tier.loadState());
    try std.testing.expect(!tier.observeEntry(1));
}

test "Tier permits one concurrent compiler" {
    if (builtin.single_threaded) return error.SkipZigTest;

    const Shared = struct {
        tier: Tier = .{},
        claims: std.atomic.Value(u32) = .init(0),

        fn enter(shared: *@This()) void {
            var i: u32 = 0;
            while (i < 1000) : (i += 1) {
                if (shared.tier.observeEntry(32)) _ = shared.claims.fetchAdd(1, .monotonic);
            }
        }
    };

    var shared = Shared{};
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Shared.enter, .{&shared});
    for (&threads) |*thread| thread.join();

    try std.testing.expectEqual(@as(u32, 1), shared.claims.load(.monotonic));
    try std.testing.expectEqual(TierState.compiling, shared.tier.loadState());
    shared.tier.publishRejected();
}

test "optimizer profiles merge race-free per-entry deltas" {
    if (builtin.single_threaded) return error.SkipZigTest;

    const Shared = struct {
        profile: OptimizerProfile = .{},

        fn observe(shared: *@This(), shape: usize) void {
            for (0..1000) |_| {
                shared.profile.observeEntry();
                var delta = OptimizerProfile.Delta{};
                delta.observeBranch(true);
                delta.observeBranch(false);
                delta.observeBackedge();
                delta.observeValue(.number);
                delta.observeShape(shape);
                shared.profile.merge(delta);
            }
        }
    };

    var shared = Shared{};
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, Shared.observe, .{ &shared, index + 1 });
    }
    for (&threads) |*thread| thread.join();

    const snapshot = shared.profile.snapshot();
    try std.testing.expectEqual(@as(u64, 4000), snapshot.entries);
    try std.testing.expectEqual(@as(u64, 4000), snapshot.branches_taken);
    try std.testing.expectEqual(@as(u64, 4000), snapshot.branches_not_taken);
    try std.testing.expectEqual(@as(u64, 4000), snapshot.backedges);
    try std.testing.expect(snapshot.sawValue(.number));
    try std.testing.expect(snapshot.polymorphic_shapes);
}

test "optimizer tier publishes only installed artifacts and counts recompiles" {
    var profile = OptimizerProfile{};
    var tier = OptimizerTier{};
    var first_plan: u8 = 1;
    var second_plan: u8 = 2;

    profile.observeEntry();
    try std.testing.expect(tier.claimCompilation(&profile, 2) == null);
    profile.observeEntry();
    const stale_claim = tier.claimCompilation(&profile, 2) orelse return error.TestUnexpectedResult;
    tier.invalidate();
    try std.testing.expect(!tier.publishReady(stale_claim, &first_plan));
    try std.testing.expectEqual(@as(u64, 0), tier.compileCount());

    const first_claim = tier.claimCompilation(&profile, 2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(tier.publishReady(first_claim, &first_plan));
    try std.testing.expectEqual(&first_plan, tier.loadArtifact(u8).?);
    try std.testing.expectEqual(@as(u64, 1), tier.compileCount());

    tier.invalidate();
    try std.testing.expect(tier.loadArtifact(u8) == null);
    const second_claim = tier.claimCompilation(&profile, 2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(tier.publishReady(second_claim, &second_plan));
    try std.testing.expectEqual(&second_plan, tier.loadArtifact(u8).?);
    try std.testing.expectEqual(@as(u64, 2), tier.compileCount());

    tier.invalidate();
    const rejected_claim = tier.claimCompilation(&profile, 2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(tier.publishRejected(rejected_claim));
    try std.testing.expect(tier.claimCompilation(&profile, 2) == null);
    try std.testing.expectEqual(OptimizerTierState.rejected, tier.state.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), tier.generation.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), tier.compileCount());
}

test "optimizer tier retires an exit-heavy artifact for good" {
    var tier: OptimizerTier = .{};
    var profile: OptimizerProfile = .{};
    var artifact: u8 = 0;
    profile.observeEntry();
    const claim = tier.claimCompilation(&profile, 1) orelse return error.TestUnexpectedResult;
    try std.testing.expect(tier.publishReady(claim, &artifact));
    const generation = tier.generation.load(.acquire);

    // Completions alone never retire, and exits below the bound keep it.
    for (0..OptimizerTier.profitability_min_runs * 2) |_| tier.noteNativeOutcome(false);
    tier.noteNativeOutcome(true);
    try std.testing.expect(tier.loadArtifact(u8) == &artifact);
    try std.testing.expect(!tier.isUnprofitable());

    // Exits reaching one entry in `profitability_exit_divisor` retire it.
    while (!tier.isUnprofitable()) tier.noteNativeOutcome(true);
    try std.testing.expect(tier.loadArtifact(u8) == null);
    try std.testing.expectEqual(OptimizerTierState.rejected, tier.state.load(.acquire));
    try std.testing.expect(tier.generation.load(.acquire) != generation);
    const runs = tier.native_runs.load(.acquire);
    try std.testing.expect(tier.native_exits.load(.acquire) * OptimizerTier.profitability_exit_divisor >= runs);

    // A later invalidation must not reopen profiling for a retired chunk.
    tier.invalidate();
    try std.testing.expectEqual(OptimizerTierState.rejected, tier.state.load(.acquire));
    for (0..4) |_| profile.observeEntry();
    try std.testing.expect(tier.claimCompilation(&profile, 1) == null);
}

test "optimizer publication and invalidation races converge" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var profile = OptimizerProfile{};
    profile.observeEntry();
    var tier = OptimizerTier{};
    const claim = tier.claimCompilation(&profile, 1) orelse return error.TestUnexpectedResult;
    var plan: u8 = 1;
    const Shared = struct {
        tier: *OptimizerTier,
        claim: OptimizerTier.CompilationClaim,
        plan: *u8,
        start: std.atomic.Value(bool) = .init(false),
        published: std.atomic.Value(bool) = .init(false),

        fn awaitStart(shared: *@This()) void {
            while (!shared.start.load(.acquire)) std.atomic.spinLoopHint();
        }

        fn publish(shared: *@This()) void {
            shared.awaitStart();
            shared.published.store(shared.tier.publishReady(shared.claim, shared.plan), .release);
        }

        fn invalidate(shared: *@This()) void {
            shared.awaitStart();
            shared.tier.invalidate();
        }
    };
    var shared = Shared{ .tier = &tier, .claim = claim, .plan = &plan };
    var publisher = try std.Thread.spawn(.{}, Shared.publish, .{&shared});
    var invalidator = try std.Thread.spawn(.{}, Shared.invalidate, .{&shared});
    shared.start.store(true, .release);
    publisher.join();
    invalidator.join();

    try std.testing.expectEqual(OptimizerTierState.profiling, tier.state.load(.acquire));
    try std.testing.expect(tier.loadArtifact(u8) == null);
    try std.testing.expect(tier.compileCount() == 0 or tier.compileCount() == 1);
    try std.testing.expectEqual(shared.published.load(.acquire), tier.compileCount() == 1);
}

test "optimizer call-link writer writer and reader reset stay coherent" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var link = NativeCallLink{};
    const Shared = struct {
        link: *NativeCallLink,
        start: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(u32) = .init(0),
        tuple_failed: std.atomic.Value(bool) = .init(false),
        native_failed: std.atomic.Value(bool) = .init(false),

        fn awaitStart(shared: *@This()) void {
            while (!shared.start.load(.acquire)) std.atomic.spinLoopHint();
        }

        fn publish(shared: *@This(), callee: usize) void {
            shared.awaitStart();
            for (0..20_000) |_| {
                const generation: u64 = if (callee == 1) 11 else 22;
                const artifact: usize = if (callee == 1) 111 else 222;
                _ = shared.link.publish(callee, generation, artifact);
            }
            _ = shared.done.fetchAdd(1, .release);
        }

        fn reset(shared: *@This()) void {
            shared.awaitStart();
            for (0..20_000) |_| {
                _ = shared.link.reset();
            }
            _ = shared.done.fetchAdd(1, .release);
        }

        fn read(shared: *@This()) void {
            shared.awaitStart();
            while (shared.done.load(.acquire) != 5) {
                if (shared.link.lookup(1)) |snapshot| {
                    if (snapshot.target_generation != 11 or snapshot.target_artifact != 111)
                        shared.tuple_failed.store(true, .release);
                }
                if (shared.link.lookup(2)) |snapshot| {
                    if (snapshot.target_generation != 22 or snapshot.target_artifact != 222)
                        shared.tuple_failed.store(true, .release);
                }
                const native_target = shared.link.nativeTarget();
                if (native_target != 0 and native_target != 333 and native_target != 444)
                    shared.native_failed.store(true, .release);
            }
        }

        fn publishNative(shared: *@This(), target: usize) void {
            shared.awaitStart();
            for (0..20_000) |_| _ = shared.link.publishNative(target);
            _ = shared.done.fetchAdd(1, .release);
        }
    };
    var shared = Shared{ .link = &link };
    var first = try std.Thread.spawn(.{}, Shared.publish, .{ &shared, @as(usize, 1) });
    var second = try std.Thread.spawn(.{}, Shared.publish, .{ &shared, @as(usize, 2) });
    var resetter = try std.Thread.spawn(.{}, Shared.reset, .{&shared});
    var first_native = try std.Thread.spawn(.{}, Shared.publishNative, .{ &shared, @as(usize, 333) });
    var second_native = try std.Thread.spawn(.{}, Shared.publishNative, .{ &shared, @as(usize, 444) });
    var reader = try std.Thread.spawn(.{}, Shared.read, .{&shared});
    shared.start.store(true, .release);
    first.join();
    second.join();
    resetter.join();
    first_native.join();
    second_native.join();
    reader.join();

    try std.testing.expect(!shared.tuple_failed.load(.acquire));
    try std.testing.expect(!shared.native_failed.load(.acquire));
    while (!link.publish(1, 11, 111)) std.atomic.spinLoopHint();
    const snapshot = link.lookup(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 11), snapshot.target_generation);
    try std.testing.expectEqual(@as(usize, 111), snapshot.target_artifact);
    const native_target = link.nativeTarget();
    try std.testing.expect(native_target == 333 or native_target == 444);
}

test "native operation ABI preserves value exception and trap outcomes" {
    const Stub = struct {
        fn invoke(frame: *NativeFrame, operation_id: u32) callconv(.c) u32 {
            frame.operation_value_bits = operation_id;
            frame.operation_detail = operation_id + 1;
            return @backingInt(if (operation_id == 7)
                NativeOperationStatus.catchable_exception
            else
                NativeOperationStatus.value);
        }
    };
    var frame = NativeFrame{ .operation = Stub.invoke };
    const callback = frame.operation.?;
    try std.testing.expectEqual(
        @backingInt(NativeOperationStatus.value),
        callback(&frame, 3),
    );
    try std.testing.expectEqual(@as(u64, 3), frame.operation_value_bits);
    try std.testing.expectEqual(@as(u64, 4), frame.operation_detail);
    try std.testing.expectEqual(
        @backingInt(NativeOperationStatus.catchable_exception),
        callback(&frame, 7),
    );
    const descriptor = NativeOperationDescriptor{
        .bytecode_op = 9,
        .first_input = 2,
        .input_count = 3,
        .deopt_index = 4,
        .step_delta = 5,
        .origin = 17,
    };
    try std.testing.expectEqual(@as(u16, 9), descriptor.bytecode_op);
    try std.testing.expectEqual(@as(u16, 2), descriptor.first_input);
    try std.testing.expectEqual(@as(u16, 3), descriptor.input_count);
    try std.testing.expectEqual(NativeOperationDescriptor.none, descriptor.exceptional_target);
    try std.testing.expectEqual(@as(u16, 4), descriptor.deopt_index);
    try std.testing.expectEqual(@as(u16, 5), descriptor.step_delta);
    try std.testing.expectEqual(@as(u32, 17), descriptor.origin);
    const exceptional_target = NativeExceptionalTarget{
        .target_ip = 23,
        .first_handler = 1,
        .unwind_stack_depth = 2,
        .target_stack_depth = 3,
        .handler_count = 1,
        .kind = .catch_,
    };
    const metadata = try NativeOperationMetadata.create(
        std.testing.allocator,
        &.{descriptor},
        &.{exceptional_target},
    );
    defer metadata.destroy();
    try std.testing.expectEqualSlices(
        NativeOperationDescriptor,
        &.{descriptor},
        metadata.descriptors,
    );
    try std.testing.expectEqualSlices(
        NativeExceptionalTarget,
        &.{exceptional_target},
        metadata.exceptional_targets,
    );
    inline for (@typeInfo(NativeOperationStatus).@"enum".field_values, 0..) |value, ordinal| {
        try std.testing.expectEqual(ordinal, value);
    }
    try std.testing.expect(@offsetOf(NativeFrame, "operation") > @offsetOf(NativeFrame, "moving_safepoint"));
}

test "native operation metadata owns diagnostic source side tables" {
    const descriptor = NativeOperationDescriptor{
        .bytecode_op = 1,
        .first_input = 0,
        .input_count = 1,
        .deopt_index = 0,
        .step_delta = 1,
        .origin = 2,
    };
    var call_text = [_]u8{ 'o', '.', 'm', '(', ')' };
    var evaluation_text = [_]u8{ 'o', '.', 'm' };
    const metadata = try NativeOperationMetadata.createWithSideTables(
        std.testing.allocator,
        &.{descriptor},
        &.{},
        &.{},
        &.{},
        &.{.{ .text = &call_text, .callee_len = 3 }},
        &.{.{ .text = &evaluation_text }},
    );
    defer metadata.destroy();

    call_text[0] = 'x';
    evaluation_text[0] = 'x';
    const call_site = metadata.callSiteFor(0) orelse return error.TestUnexpectedResult;
    const evaluation_site = metadata.evaluationSiteFor(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("o.m()", call_site.text);
    try std.testing.expectEqual(@as(u32, 3), call_site.callee_len);
    try std.testing.expectEqualStrings("o.m", evaluation_site.text);
    try std.testing.expect(call_site.text.ptr != call_text[0..].ptr);
    try std.testing.expect(evaluation_site.text.ptr != evaluation_text[0..].ptr);
    try std.testing.expect(metadata.callSiteFor(1) == null);
    try std.testing.expect(metadata.evaluationSiteFor(1) == null);
}

test "native entry publishes an exact result word through the stable ABI" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const expected: u64 = 0x7ff8_1234_5678_9abc;
    var compiled = try compileConstantEntry(expected);
    defer compiled.deinit();
    var frame = NativeFrame{};
    try std.testing.expectEqual(ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(expected, frame.result_bits);
    try std.testing.expectEqual(@as(usize, 0), frame.exit_ip);
}

test "Owner releases adopted executable mappings" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    _ = try owner.adoptAndPublish(&tier, try compileConstantEntry(0x1234));
    compilation.release();
    var execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
    defer execution.release();
    const code = tier.loadCode() orelse return error.TestUnexpectedResult;
    var frame = NativeFrame{};
    try std.testing.expectEqual(ExitStatus.complete, code.run(&frame));
    try std.testing.expectEqual(@as(u64, 0x1234), frame.result_bits);
}

test "native PC registry follows live and retired executable lifetime" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var owner = Owner.initWithOptions(std.testing.allocator, .{ .native_observability = true });
    defer owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    const code = try owner.adoptAndPublishObserved(
        &tier,
        try compileConstantEntry(0x501),
        .{
            .function_name = "hot loop",
            .function_identity = 0x1234,
            .script_id = 17,
            .source_url = "fixture.js",
            .source_byte_offset = 41,
            .source_line = 4,
            .source_column = 9,
        },
    );
    compilation.release();
    const bytes = code.memory.executableBytes();
    const pc_start = @intFromPtr(bytes.ptr);
    const pc_end = pc_start + bytes.len;

    var live = (try owner.lookupNativeCode(std.testing.allocator, pc_start)) orelse
        return error.TestUnexpectedResult;
    defer live.deinit();
    try std.testing.expectEqual(@as(u64, 1), live.artifact_id);
    try std.testing.expectEqual(CodeKind.baseline, live.kind);
    try std.testing.expectEqual(pc_start, live.pc_start);
    try std.testing.expectEqual(pc_end, live.pc_end);
    try std.testing.expect(!live.retired);
    try std.testing.expectEqualStrings("zig_js_baseline_1_hot_loop", live.symbol_name);
    try std.testing.expectEqualStrings("hot loop", live.function_name);
    try std.testing.expectEqual(@as(usize, 0x1234), live.function_identity);
    try std.testing.expectEqual(@as(u64, 17), live.script_id);
    try std.testing.expectEqualStrings("fixture.js", live.source_url);
    try std.testing.expectEqual(@as(usize, 41), live.source_byte_offset);
    try std.testing.expectEqual(@as(usize, 4), live.source_line);
    try std.testing.expectEqual(@as(usize, 9), live.source_column);
    try std.testing.expect((try owner.lookupNativeCode(std.testing.allocator, pc_end)) == null);
    var signal_symbol: [64]u8 = undefined;
    var signal_function: [64]u8 = undefined;
    var signal_source: [64]u8 = undefined;
    const signal_live = (try owner.lookupNativeCodeSignalSafe(pc_start, .{
        .symbol_name = &signal_symbol,
        .function_name = &signal_function,
        .source_url = &signal_source,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!signal_live.retired);

    var execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
    owner.clear();
    var retired = (try owner.lookupNativeCode(std.testing.allocator, pc_start)) orelse
        return error.TestUnexpectedResult;
    defer retired.deinit();
    try std.testing.expect(retired.retired);
    try std.testing.expectEqual(live.artifact_id, retired.artifact_id);
    const signal_retired = (try owner.lookupNativeCodeSignalSafe(pc_start, .{
        .symbol_name = &signal_symbol,
        .function_name = &signal_function,
        .source_url = &signal_source,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expect(signal_retired.retired);
    execution.release();
    try std.testing.expect((try owner.lookupNativeCode(std.testing.allocator, pc_start)) == null);
    try std.testing.expect((try owner.lookupNativeCodeSignalSafe(pc_start, .{
        .symbol_name = &signal_symbol,
        .function_name = &signal_function,
        .source_url = &signal_source,
    })) == null);
    // Both snapshots are owned copies and remain valid after mapping reclamation.
    try std.testing.expectEqualStrings("hot loop", live.function_name);
    try std.testing.expectEqualStrings(live.symbol_name, retired.symbol_name);

    var profile = OptimizerProfile{};
    profile.observeEntry();
    var optimizer_tier = OptimizerTier{};
    var optimizer_compilation = owner.claimOptimizerCompilation(&optimizer_tier, &profile, 1) orelse
        return error.TestUnexpectedResult;
    var optimizer_compiled = try compileConstantEntry(0x503);
    optimizer_compiled.kind = .optimizer;
    const optimizer_code = try owner.adoptOptimizerAndPublishObserved(
        &optimizer_tier,
        optimizer_compilation.claim,
        optimizer_compiled,
        .{ .function_name = "optimized" },
    );
    optimizer_compilation.release();
    var optimized = (try owner.lookupNativeCode(
        std.testing.allocator,
        @intFromPtr(optimizer_code.memory.executableBytes().ptr),
    )) orelse return error.TestUnexpectedResult;
    defer optimized.deinit();
    try std.testing.expectEqual(@as(u64, 2), optimized.artifact_id);
    try std.testing.expectEqual(CodeKind.optimizer, optimized.kind);
    try std.testing.expectEqualStrings("zig_js_optimizer_2_optimized", optimized.symbol_name);
}

test "disabled native observability retains no artifact metadata" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    const code = try owner.adoptAndPublishObserved(
        &tier,
        try compileConstantEntry(0x502),
        .{ .function_name = "must not be retained", .source_url = "disabled.js" },
    );
    compilation.release();
    try std.testing.expect(code.native_code_metadata == null);
    try std.testing.expectEqual(@as(usize, 0), owner.signal_safe_registry.load(.acquire));
    const pc = @intFromPtr(code.memory.executableBytes().ptr);
    try std.testing.expect((try owner.lookupNativeCode(std.testing.allocator, pc)) == null);
    var symbol_buffer: [64]u8 = undefined;
    var function_buffer: [64]u8 = undefined;
    var source_buffer: [64]u8 = undefined;
    try std.testing.expect((try owner.lookupNativeCodeSignalSafe(pc, .{
        .symbol_name = &symbol_buffer,
        .function_name = &function_buffer,
        .source_url = &source_buffer,
    })) == null);
}

test "native publisher and lookup receive exact PC source rows" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const Capture = struct {
        published: bool = false,
        unpublished: bool = false,
        failed: bool = false,

        const Self = @This();

        const Token = struct {
            allocator: std.mem.Allocator,
            capture: *Self,
        };

        fn publish(
            context: ?*anyopaque,
            allocator: std.mem.Allocator,
            artifact: NativeCodeArtifact,
        ) NativeCodePublicationError!?*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.published = true;
            if (artifact.pc_locations.len != 3 or
                artifact.pc_locations[0].native_offset != 0 or
                artifact.pc_locations[0].bytecode_offset != null or
                artifact.pc_locations[1].native_offset != 4 or
                artifact.pc_locations[1].bytecode_offset != 7 or
                artifact.pc_locations[1].source == null or
                artifact.pc_locations[1].source.?.line != 9 or
                artifact.pc_locations[2].native_offset != 8 or
                artifact.pc_locations[2].bytecode_offset != null)
                self.failed = true;
            const token = try allocator.create(Token);
            token.* = .{ .allocator = allocator, .capture = self };
            return token;
        }

        fn unpublish(_: ?*anyopaque, token_ptr: *anyopaque) void {
            const token: *Token = @ptrCast(@alignCast(token_ptr));
            token.capture.unpublished = true;
            token.allocator.destroy(token);
        }

        fn resolve(_: ?*anyopaque, _: ?*const anyopaque, bytecode_offset: u32) ?NativeSourceResolution {
            if (bytecode_offset != 7) return null;
            return .{
                .script_id = 51,
                .source_url = "publisher.js",
                .position = .{ .byte_offset = 81, .line = 9, .column = 5 },
            };
        }
    };

    var capture = Capture{};
    var owner = Owner.initWithOptions(std.testing.allocator, .{
        .native_code_publisher = .{
            .context = &capture,
            .publish_fn = Capture.publish,
            .unpublish_fn = Capture.unpublish,
        },
    });
    defer if (owner.allocator != null) owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    var compiled = try compileConstantEntry(0x505);
    errdefer compiled.deinit();
    var map = NativePcMapBuilder.init(std.testing.allocator, true);
    defer map.deinit();
    try map.mark(0, null);
    try map.mark(4, 7);
    try map.mark(8, null);
    compiled.native_pc_map = try map.finish();
    const code = try owner.adoptAndPublishObserved(&tier, compiled, .{
        .function_name = "publisherFixture",
        .script_id = 51,
        .source_url = "publisher.js",
        .source_byte_offset = 3,
        .source_line = 2,
        .source_column = 1,
        .resolve_source = Capture.resolve,
    });
    compilation.release();
    try std.testing.expect(capture.published);
    try std.testing.expect(!capture.failed);

    const pc_start = @intFromPtr(code.memory.executableBytes().ptr);
    var exact = (try owner.lookupNativeCode(std.testing.allocator, pc_start + 4)) orelse
        return error.TestUnexpectedResult;
    defer exact.deinit();
    try std.testing.expectEqual(@as(?u32, 7), exact.bytecode_offset);
    try std.testing.expect(exact.source_is_exact);
    try std.testing.expectEqual(@as(usize, 81), exact.source_byte_offset);
    try std.testing.expectEqual(@as(usize, 9), exact.source_line);
    try std.testing.expectEqual(@as(usize, 5), exact.source_column);

    var signal_symbol: [64]u8 = undefined;
    var signal_function: [64]u8 = undefined;
    var signal_source: [64]u8 = undefined;
    const signal_exact = (try owner.lookupNativeCodeSignalSafe(pc_start + 4, .{
        .symbol_name = &signal_symbol,
        .function_name = &signal_function,
        .source_url = &signal_source,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), signal_exact.artifact_id);
    try std.testing.expectEqual(CodeKind.baseline, signal_exact.kind);
    try std.testing.expectEqual(@as(usize, 4), signal_exact.native_offset);
    try std.testing.expectEqualStrings("zig_js_baseline_1_publisherFixture", signal_exact.symbol_name);
    try std.testing.expectEqualStrings("publisherFixture", signal_exact.function_name);
    try std.testing.expectEqualStrings("publisher.js", signal_exact.source_url);
    try std.testing.expectEqual(@as(?u32, 7), signal_exact.bytecode_offset);
    try std.testing.expect(signal_exact.source_is_exact);
    try std.testing.expectEqual(@as(usize, 81), signal_exact.source_byte_offset);
    try std.testing.expectEqual(@as(usize, 9), signal_exact.source_line);
    try std.testing.expectEqual(@as(usize, 5), signal_exact.source_column);
    var short_symbol: [1]u8 = undefined;
    try std.testing.expectError(error.NativeIdentityBufferTooSmall, owner.lookupNativeCodeSignalSafe(pc_start + 4, .{
        .symbol_name = &short_symbol,
        .function_name = &signal_function,
        .source_url = &signal_source,
    }));

    var plumbing = (try owner.lookupNativeCode(std.testing.allocator, pc_start + 8)) orelse
        return error.TestUnexpectedResult;
    defer plumbing.deinit();
    try std.testing.expect(plumbing.bytecode_offset == null);
    try std.testing.expect(!plumbing.source_is_exact);
    try std.testing.expectEqual(@as(usize, 3), plumbing.source_byte_offset);
    try std.testing.expectEqual(@as(usize, 2), plumbing.source_line);

    owner.deinit();
    try std.testing.expect(capture.unpublished);
    try std.testing.expect((try owner.lookupNativeCodeSignalSafe(pc_start + 4, .{
        .symbol_name = &signal_symbol,
        .function_name = &signal_function,
        .source_url = &signal_source,
    })) == null);
}

test "signal-safe registry publishes its first artifact atomically" {
    if (!supported or builtin.cpu.arch != .aarch64 or builtin.single_threaded) return error.SkipZigTest;

    var owner = Owner.initWithOptions(std.testing.allocator, .{ .native_observability = true });
    defer owner.deinit();
    var compiled = try compileConstantEntry(0x503);
    var compiled_owned = true;
    errdefer if (compiled_owned) compiled.deinit();
    const pc = @intFromPtr(compiled.memory.executableBytes().ptr);

    const Shared = struct {
        owner: *Owner,
        pc: usize,
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),
        missing_seen: std.atomic.Value(usize) = .init(0),
        artifact_seen: std.atomic.Value(usize) = .init(0),

        fn lookup(shared: *@This()) void {
            var symbol_buffer: [64]u8 = undefined;
            var function_buffer: [64]u8 = undefined;
            var source_buffer: [1]u8 = undefined;
            while (!shared.stop.load(.acquire)) {
                const snapshot = shared.owner.lookupNativeCodeSignalSafe(shared.pc, .{
                    .symbol_name = &symbol_buffer,
                    .function_name = &function_buffer,
                    .source_url = &source_buffer,
                }) catch {
                    shared.failed.store(true, .release);
                    return;
                };
                if (snapshot) |value| {
                    if (value.artifact_id != 1 or
                        !std.mem.eql(u8, value.function_name, "firstPublication"))
                        shared.failed.store(true, .release);
                    _ = shared.artifact_seen.fetchAdd(1, .monotonic);
                } else {
                    _ = shared.missing_seen.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    var shared = Shared{ .owner = &owner, .pc = pc };
    var thread = try std.Thread.spawn(.{}, Shared.lookup, .{&shared});
    var thread_joined = false;
    defer if (!thread_joined) {
        shared.stop.store(true, .release);
        thread.join();
    };
    while (shared.missing_seen.load(.acquire) == 0 and !shared.failed.load(.acquire))
        std.atomic.spinLoopHint();

    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    defer compilation.release();
    _ = try owner.adoptAndPublishObserved(&tier, compiled, .{ .function_name = "firstPublication" });
    compiled_owned = false;
    while (shared.artifact_seen.load(.acquire) == 0 and !shared.failed.load(.acquire))
        std.atomic.spinLoopHint();
    shared.stop.store(true, .release);
    thread.join();
    thread_joined = true;

    try std.testing.expect(!shared.failed.load(.acquire));
    try std.testing.expect(shared.missing_seen.load(.acquire) != 0);
    try std.testing.expect(shared.artifact_seen.load(.acquire) != 0);
}

test "native PC lookup serializes with epoch reclamation" {
    if (!supported or builtin.cpu.arch != .aarch64 or builtin.single_threaded) return error.SkipZigTest;

    var owner = Owner.initWithOptions(std.testing.allocator, .{ .native_observability = true });
    defer owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    const code = try owner.adoptAndPublishObserved(
        &tier,
        try compileConstantEntry(0x504),
        .{ .function_name = "retirementRace" },
    );
    compilation.release();
    const pc = @intFromPtr(code.memory.executableBytes().ptr);
    var execution = owner.enterExecution() orelse return error.TestUnexpectedResult;

    const Shared = struct {
        owner: *Owner,
        pc: usize,
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),
        live_seen: std.atomic.Value(usize) = .init(0),
        retired_seen: std.atomic.Value(usize) = .init(0),
        missing_seen: std.atomic.Value(usize) = .init(0),
        signal_seen: std.atomic.Value(usize) = .init(0),
        signal_missing_seen: std.atomic.Value(usize) = .init(0),

        fn lookup(shared: *@This()) void {
            var symbol_buffer: [64]u8 = undefined;
            var function_buffer: [64]u8 = undefined;
            var source_buffer: [1]u8 = undefined;
            while (!shared.stop.load(.acquire)) {
                const signal_snapshot = shared.owner.lookupNativeCodeSignalSafe(shared.pc, .{
                    .symbol_name = &symbol_buffer,
                    .function_name = &function_buffer,
                    .source_url = &source_buffer,
                }) catch {
                    shared.failed.store(true, .release);
                    return;
                };
                if (signal_snapshot) |snapshot| {
                    if (snapshot.artifact_id != 1 or
                        !std.mem.eql(u8, snapshot.function_name, "retirementRace"))
                        shared.failed.store(true, .release);
                    _ = shared.signal_seen.fetchAdd(1, .monotonic);
                } else {
                    _ = shared.signal_missing_seen.fetchAdd(1, .monotonic);
                }
                var snapshot = shared.owner.lookupNativeCode(std.heap.page_allocator, shared.pc) catch {
                    shared.failed.store(true, .release);
                    return;
                } orelse {
                    _ = shared.missing_seen.fetchAdd(1, .monotonic);
                    continue;
                };
                if (snapshot.artifact_id != 1 or
                    !std.mem.eql(u8, snapshot.function_name, "retirementRace"))
                {
                    shared.failed.store(true, .release);
                }
                if (snapshot.retired)
                    _ = shared.retired_seen.fetchAdd(1, .monotonic)
                else
                    _ = shared.live_seen.fetchAdd(1, .monotonic);
                snapshot.deinit();
            }
        }
    };
    var shared = Shared{ .owner = &owner, .pc = pc };
    var thread = try std.Thread.spawn(.{}, Shared.lookup, .{&shared});
    while (shared.live_seen.load(.acquire) == 0 and !shared.failed.load(.acquire)) std.atomic.spinLoopHint();
    owner.clear();
    while (shared.retired_seen.load(.acquire) == 0 and !shared.failed.load(.acquire)) std.atomic.spinLoopHint();
    execution.release();
    while ((shared.missing_seen.load(.acquire) == 0 or shared.signal_missing_seen.load(.acquire) == 0) and
        !shared.failed.load(.acquire)) std.atomic.spinLoopHint();
    shared.stop.store(true, .release);
    thread.join();

    try std.testing.expect(!shared.failed.load(.acquire));
    try std.testing.expect(shared.live_seen.load(.acquire) != 0);
    try std.testing.expect(shared.retired_seen.load(.acquire) != 0);
    try std.testing.expect(shared.missing_seen.load(.acquire) != 0);
    try std.testing.expect(shared.signal_seen.load(.acquire) != 0);
    try std.testing.expect(shared.signal_missing_seen.load(.acquire) != 0);
}

test "Owner adopts and invalidates optimizer artifacts under one lease" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var profile = OptimizerProfile{};
    profile.observeEntry();
    var tier = OptimizerTier{};
    var compilation = owner.claimOptimizerCompilation(&tier, &profile, 1) orelse return error.TestUnexpectedResult;
    var compiled = try compileConstantEntry(0x4321);
    compiled.kind = .optimizer;
    _ = try owner.adoptOptimizerAndPublish(&tier, compilation.claim, compiled);
    compilation.release();
    try std.testing.expectEqual(CodeKind.optimizer, tier.loadArtifact(CompiledCode).?.kind);
    try std.testing.expectEqual(@as(u64, 1), tier.compileCount());

    owner.clear();
    try std.testing.expectEqual(OptimizerTierState.profiling, tier.state.load(.acquire));
    try std.testing.expect(tier.loadArtifact(CompiledCode) == null);
    try std.testing.expectEqual(@as(usize, 0), owner.codes.items.len);
    try std.testing.expectEqual(@as(usize, 0), owner.optimizer_tiers.items.len);
}

test "Owner shape invalidation retires affected artifact and preserves survivor" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const Helper = struct {
        fn compileWithShape(shape_token: usize, result: u64) !CompiledCode {
            var compiled = try compileConstantEntry(result);
            errdefer compiled.deinit();
            const descriptors = [_]NativeOperationDescriptor{.{
                .bytecode_op = 0,
                .first_input = 0,
                .input_count = 0,
                .deopt_index = 0,
                .step_delta = 0,
                .origin = 0,
            }};
            var cache = NativePropertyCache{};
            cache.shape_tokens[0] = shape_token;
            compiled.native_operations = try NativeOperationMetadata.createWithNamesAndPropertyCaches(
                std.testing.allocator,
                &descriptors,
                &.{},
                &.{},
                &.{cache},
            );
            compiled.kind = .optimizer;
            return compiled;
        }
    };

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var first_profile = OptimizerProfile{};
    first_profile.observeEntry();
    var first_tier = OptimizerTier{};
    var first_compilation = owner.claimOptimizerCompilation(&first_tier, &first_profile, 1) orelse
        return error.TestUnexpectedResult;
    const first = try owner.adoptOptimizerAndPublish(
        &first_tier,
        first_compilation.claim,
        try Helper.compileWithShape(0x1000, 0x1111),
    );
    first_compilation.release();

    var second_profile = OptimizerProfile{};
    second_profile.observeEntry();
    var second_tier = OptimizerTier{};
    var second_compilation = owner.claimOptimizerCompilation(&second_tier, &second_profile, 1) orelse
        return error.TestUnexpectedResult;
    const second = try owner.adoptOptimizerAndPublish(
        &second_tier,
        second_compilation.claim,
        try Helper.compileWithShape(0x2000, 0x2222),
    );
    second_compilation.release();

    var old_execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
    var old_execution_released = false;
    errdefer if (!old_execution_released) old_execution.release();
    try std.testing.expect(owner.clearShape(0x1000));
    try std.testing.expect(first_tier.loadArtifact(CompiledCode) == null);
    try std.testing.expectEqual(second, second_tier.loadArtifact(CompiledCode).?);
    try std.testing.expectEqual(@as(u64, 1), first.artifact_generation.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), second.artifact_generation.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), owner.codes.items.len);
    try std.testing.expectEqual(@as(usize, 1), owner.optimizer_tiers.items.len);

    var stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.live_artifacts);
    try std.testing.expectEqual(@as(usize, 1), stats.retired_artifacts);
    try std.testing.expectEqual(@as(u64, 1), stats.shape_invalidation_events);
    try std.testing.expectEqual(@as(u64, 1), stats.shape_retired_artifacts);
    try std.testing.expectEqual(@as(u64, 1), stats.shape_survivor_artifacts);
    try std.testing.expect(stats.shape_retired_bytes > 0);

    var new_execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
    var frame = NativeFrame{};
    try std.testing.expectEqual(ExitStatus.complete, second.run(&frame));
    try std.testing.expectEqual(@as(u64, 0x2222), frame.result_bits);
    new_execution.release();

    // The survivor crossed the first epoch boundary. Retiring it into the next
    // epoch must not reclaim its mapping while the older execution can still
    // be inside that same artifact.
    try std.testing.expect(owner.clearShape(0x2000));
    stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.live_artifacts);
    try std.testing.expectEqual(@as(usize, 2), stats.retired_artifacts);
    try std.testing.expectEqual(@as(usize, 0), stats.reclaimed_artifacts);

    old_execution_released = true;
    old_execution.release();
    stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.retired_artifacts);
    try std.testing.expectEqual(@as(usize, 2), stats.reclaimed_artifacts);
}

test "Owner rejects a compiler publishing across an epoch rotation" {
    if (!supported or builtin.cpu.arch != .aarch64 or builtin.single_threaded) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    var compiled = try compileConstantEntry(0x4567);

    const Shared = struct {
        owner: *Owner,
        started: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),

        fn clear(shared: *@This()) void {
            shared.started.store(true, .release);
            shared.owner.clear();
            shared.finished.store(true, .release);
        }
    };
    var shared = Shared{ .owner = &owner };
    var thread = try std.Thread.spawn(.{}, Shared.clear, .{&shared});
    while (!shared.started.load(.acquire)) std.atomic.spinLoopHint();
    while (owner.executionPermitted()) std.atomic.spinLoopHint();

    try std.testing.expectError(error.Invalidated, owner.adoptAndPublish(&tier, compiled));
    compiled.deinit();
    try std.testing.expect(!shared.finished.load(.acquire));
    compilation.release();
    thread.join();

    try std.testing.expect(shared.finished.load(.acquire));
    try std.testing.expectEqual(TierState.cold, tier.loadState());
    try std.testing.expect(tier.loadCode() == null);
    const stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.live_artifacts);
    try std.testing.expectEqual(@as(usize, 0), stats.retired_artifacts);
}

test "Owner teardown waits for active compilation and execution" {
    if (!supported or builtin.cpu.arch != .aarch64 or builtin.single_threaded) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    var published_tier = Tier{};
    var publication = owner.claimCompilation(&published_tier, 1) orelse
        return error.TestUnexpectedResult;
    _ = try owner.adoptAndPublish(&published_tier, try compileConstantEntry(0x7123));
    publication.release();
    var execution = owner.enterExecution() orelse return error.TestUnexpectedResult;

    var compiling_tier = Tier{};
    var compilation = owner.claimCompilation(&compiling_tier, 1) orelse
        return error.TestUnexpectedResult;
    const Shared = struct {
        owner: *Owner,
        started: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),

        fn teardown(shared: *@This()) void {
            shared.started.store(true, .release);
            shared.owner.deinit();
            shared.finished.store(true, .release);
        }
    };
    var shared = Shared{ .owner = &owner };
    var thread = try std.Thread.spawn(.{}, Shared.teardown, .{&shared});
    while (!shared.started.load(.acquire)) std.atomic.spinLoopHint();
    while (owner.executionPermitted()) std.atomic.spinLoopHint();
    try std.testing.expect(!shared.finished.load(.acquire));

    compilation.release();
    std.Thread.yield() catch {};
    try std.testing.expect(!shared.finished.load(.acquire));
    execution.release();
    thread.join();

    try std.testing.expect(shared.finished.load(.acquire));
    try std.testing.expect(owner.allocator == null);
    try std.testing.expectEqual(TierState.cold, published_tier.loadState());
    try std.testing.expect(published_tier.loadCode() == null);
}

test "Owner retires invalidated artifacts by execution epoch" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var tier = Tier{};
    var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    _ = try owner.adoptAndPublish(&tier, try compileConstantEntry(0x5678));
    compilation.release();
    var execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
    const code = tier.loadCode() orelse return error.TestUnexpectedResult;
    var frame = NativeFrame{};
    try std.testing.expectEqual(ExitStatus.complete, code.run(&frame));
    try std.testing.expectEqual(@as(u64, 0x5678), frame.result_bits);

    const Shared = struct {
        owner: *Owner,
        started: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),

        fn clear(shared: *@This()) void {
            shared.started.store(true, .release);
            shared.owner.clear();
            shared.finished.store(true, .release);
        }
    };
    var shared = Shared{ .owner = &owner };
    var thread = try std.Thread.spawn(.{}, Shared.clear, .{&shared});
    while (!shared.started.load(.acquire)) std.atomic.spinLoopHint();
    thread.join();

    try std.testing.expect(shared.finished.load(.acquire));
    try std.testing.expectEqual(TierState.cold, tier.loadState());
    try std.testing.expect(tier.loadCode() == null);
    try std.testing.expectEqual(@as(usize, 0), owner.codes.items.len);
    try std.testing.expectEqual(@as(usize, 0), owner.tiers.items.len);
    var stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.live_artifacts);
    try std.testing.expectEqual(@as(usize, 1), stats.retired_artifacts);
    try std.testing.expect(stats.retired_bytes > 0);

    var second_compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
    _ = try owner.adoptAndPublish(&tier, try compileConstantEntry(0x6789));
    second_compilation.release();
    var second_execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
    const second_code = tier.loadCode() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ExitStatus.complete, second_code.run(&frame));
    try std.testing.expectEqual(@as(u64, 0x6789), frame.result_bits);

    execution.release();
    stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.live_artifacts);
    try std.testing.expectEqual(@as(usize, 0), stats.retired_artifacts);
    try std.testing.expectEqual(@as(usize, 1), stats.reclaimed_artifacts);
    try std.testing.expect(stats.reclaimed_bytes > 0);

    owner.clear();
    stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.retired_artifacts);
    second_execution.release();
    stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.retired_artifacts);
    try std.testing.expectEqual(@as(usize, 2), stats.reclaimed_artifacts);
}

test "Owner retirement churn keeps executable memory at steady state" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var tier = Tier{};
    const rounds = 32;
    for (0..rounds) |round| {
        var compilation = owner.claimCompilation(&tier, 1) orelse return error.TestUnexpectedResult;
        _ = try owner.adoptAndPublish(&tier, try compileConstantEntry(round));
        compilation.release();
        var execution = owner.enterExecution() orelse return error.TestUnexpectedResult;
        owner.clear();
        var stats = owner.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.live_artifacts);
        try std.testing.expectEqual(@as(usize, 1), stats.retired_artifacts);
        execution.release();
        stats = owner.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.retired_artifacts);
        try std.testing.expectEqual(round + 1, stats.reclaimed_artifacts);
        try std.testing.expect(owner.execution_epochs.items.len <= 1);
    }
    const stats = owner.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), stats.retired_bytes);
    try std.testing.expect(stats.reclaimed_bytes >= rounds * 16);
}

test "CodeMemory publishes and executes native code" {
    if (!executable_memory_supported) return error.SkipZigTest;

    const machine_code = switch (builtin.cpu.arch) {
        // mov w0, #42; ret
        .aarch64 => [_]u8{ 0x40, 0x05, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6 },
        // mov eax, 42; ret
        .x86_64 => [_]u8{ 0xb8, 0x2a, 0x00, 0x00, 0x00, 0xc3 },
        else => unreachable,
    };

    var memory = try CodeMemory.init(machine_code.len);
    defer memory.deinit();
    @memcpy(memory.writableBytes()[0..machine_code.len], &machine_code);
    try memory.publish(machine_code.len);

    const NativeFn = *const fn () callconv(.c) u32;
    const entry: NativeFn = @ptrCast(@alignCast(memory.executableBytes().ptr));
    try std.testing.expectEqual(@as(u32, 42), entry());
}

test "NativePcMapBuilder.finishWithAllocator handles stateless allocators without UB (#1266)" {
    // Stateful builder -> stateless persistent allocator (`smp_allocator`).
    {
        var builder = NativePcMapBuilder.init(std.testing.allocator, true);
        defer builder.deinit();
        try builder.mark(0, null);
        try builder.mark(16, 4);
        try builder.mark(32, 8);
        const meta = (try builder.finishWithAllocator(std.heap.smp_allocator)) orelse
            return error.TestUnexpectedResult;
        defer meta.destroy();
        try std.testing.expectEqual(@as(usize, 3), meta.entries.len);
        try std.testing.expectEqual(@as(?u32, 4), meta.entries[1].bytecode_offset);
    }

    // Stateless builder -> same stateless persistent allocator (`smp_allocator` == `smp_allocator`).
    {
        var builder = NativePcMapBuilder.init(std.heap.smp_allocator, true);
        defer builder.deinit();
        try builder.mark(0, null);
        try builder.mark(12, 2);
        const meta = (try builder.finishWithAllocator(std.heap.smp_allocator)) orelse
            return error.TestUnexpectedResult;
        defer meta.destroy();
        try std.testing.expectEqual(@as(usize, 2), meta.entries.len);
        try std.testing.expectEqual(@as(?u32, 2), meta.entries[1].bytecode_offset);
    }

    try std.testing.expect(allocatorsEqual(std.heap.smp_allocator, std.heap.smp_allocator));
    try std.testing.expect(allocatorsEqual(std.heap.page_allocator, std.heap.page_allocator));
    try std.testing.expect(!allocatorsEqual(std.testing.allocator, std.heap.smp_allocator));
    try std.testing.expect(!allocatorsEqual(std.heap.smp_allocator, std.heap.page_allocator));
    try std.testing.expect(allocatorsEqual(std.testing.allocator, std.testing.allocator));
}
