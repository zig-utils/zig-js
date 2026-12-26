//! Architecture-neutral JavaScript optimizing-tier Program IR (#483 / #484 / #494).
//!
//! Shared between the portable SSA lowering (`optimizer_compiler.zig`), the
//! metadata/CFG verifier (`optimizer_program_verify.zig`), the AArch64 backend,
//! and the x86-64 backend (`optimizer_x86_64.zig`) without pulling in the
//! tree-walker interpreter (`interpreter.zig`).

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../bytecode.zig");
const jit = @import("../jit.zig");
const optimizer = @import("optimizer.zig");
const program_verification = @import("optimizer_program_verify.zig");

pub const OperationKind = enum {
    copy,
    argument,
    frame_slot,
    constant,
    add,
    sub,
    mul,
    div,
    mod,
    lt,
    le,
    gt,
    ge,
    eq,
    neq,
    runtime_operation,
    runtime_result,
    runtime_base,
    branch_predicate,
};

pub const Operation = struct {
    kind: OperationKind,
    destination: u8,
    block: u32,
    lhs: u8 = 0,
    rhs: u8 = 0,
    immediate: u64 = 0,
    /// Exact originating bytecode, or null for synthetic edge/register moves.
    origin: ?u32 = null,
};

pub const BranchSelection = struct {
    condition: u8,
    false_result: u8,
    true_result: u8,
    false_block: u32,
    true_block: u32,
    origin: u32,
    false_return_origin: u32,
    true_return_origin: u32,
    merge_block: ?u32 = null,
    entry_steps: u12 = 0,
    false_steps: u12 = 0,
    true_steps: u12 = 0,
    merge_steps: u12 = 0,
    per_arm_steps: bool = false,
};

pub const SideExitBranch = struct {
    condition: u8,
    entry_deopt_index: ?u16 = null,
    false_deopt_index: u16,
    true_deopt_index: u16,
    false_steps: u12,
    true_steps: u12,
    backedge_steps: u12 = 0,
    loop_prefix_steps: u12 = 0,
    true_block: ?u32 = null,
    origin: u32,
};

pub const SideExit = struct {
    deopt_index: u16,
    steps: u12,
};

pub const LoopBranch = struct {
    entry_block: u32,
    condition: u8,
    false_block: u32,
    true_block: u32,
    /// Shared join, or null when both arms independently backedge.
    merge_block: ?u32,
    /// Emit the shared join in each selected arm. False when the join is the
    /// next branch entry and therefore executes once after the machine join.
    emit_merge: bool,
    terminal: bool,
    false_steps: u12,
    true_steps: u12,
    origin: u32,
};

pub const LoopExitGuard = struct {
    entry_block: u32,
    condition: u8,
    exit_block: u32,
    exit_from: u32,
    exit_on_true: bool,
    exit_deopt_index: u16 = 0,
    exit_steps: u12,
    origin: u32,
};

pub const LoopLatchGuard = struct {
    entry_block: u32,
    condition: u8,
    latch_block: u32,
    latch_from: u32,
    operations_block: u32,
    backedge_on_true: bool,
    backedge_steps: u12,
    origin: u32,
};

pub const LoopRegionTargetKind = enum(u8) { block, header, exit };

pub const LoopRegionTarget = struct {
    kind: LoopRegionTargetKind,
    block: u32,
    operations_block: u32 = optimizer.Block.none,
    deopt_index: u16 = 0,
    moving_safepoint: bool = false,
    safepoint_deopt_index: u16 = 0,
};

pub const LoopRegionBlock = struct {
    block: u32,
    condition: u8 = 0,
    successor_count: u8,
    steps: u12,
    runtime_steps: u12 = 0,
    entry_deopt_index: u16 = 0,
    condition_origin: ?u32 = null,
    successors: [2]LoopRegionTarget = @splat(.{ .kind = .block, .block = optimizer.Block.none }),
};

/// Byte offsets required by backend-neutral direct global-binding cache reads
/// (`bc.Op.load_var`) without forcing x86-64 codegen to import `interpreter.zig`.
pub const GlobalBindingLayout = struct {
    interpreter_env_offset: i32,
    interpreter_global_object_offset: i32,
    environment_realm_global_offset: i32,
};

pub const FinallyDispatch = struct {
    deopt_index: u16,
    completion_value: u8,
    completion_kind: u8,
    steps: u12,
};

pub const Program = struct {
    allocator: std.mem.Allocator,
    operations: []Operation,
    result: u8,
    completion_origin: ?u32 = null,
    branch: ?BranchSelection,
    side_exit: ?SideExit,
    side_exit_branch: ?SideExitBranch,
    finally_dispatch: ?FinallyDispatch = null,
    global_binding_layout: ?GlobalBindingLayout = null,
    loop_exit_guards: []LoopExitGuard = &.{},
    loop_latch_guards: []LoopLatchGuard = &.{},
    loop_branches: []LoopBranch = &.{},
    loop_region_blocks: []LoopRegionBlock = &.{},
    loop_region_entry_operations_block: u32 = optimizer.Block.none,
    loop_region_header_steps: u12 = 0,
    loop_region_header_runtime_steps: u12 = 0,
    loop_region_dynamic_checks: bool = false,
    scratch_slots: u8,
    frame_slots: u32,
    canonical_locals: bool = false,
    required_numeric_slots: u64,
    bytecode_steps: u32,
    enum_cleanup_steps: u32 = 0,
    deopt_points: []jit.DeoptPoint,
    deopt_values: []jit.RecoveryValue,
    deopt_handlers: []jit.RecoveryHandler,
    stack_maps: []jit.StackMap,
    native_operations: []jit.NativeOperationDescriptor = &.{},
    native_exceptional_targets: []jit.NativeExceptionalTarget = &.{},
    native_operation_names: []?[]const u8 = &.{},
    native_property_caches: []jit.NativePropertyCache = &.{},
    native_call_sites: []bc.CallSiteSpan = &.{},
    native_evaluation_sites: []bc.EvaluationSiteSpan = &.{},
    osr: ?*jit.OsrMetadata = null,
    execution_block: u32 = 0,
    entry_enabled: bool = true,
    observe_loop_backedges: bool = false,
    deterministic_path: bool = false,

    pub fn verify(self: *const Program) program_verification.Error!void {
        return program_verification.verify(self);
    }

    pub fn verifyForTesting(self: *const Program) void {
        if (builtin.is_test) self.verify() catch |err|
            std.debug.panic("optimizer native metadata verification failed: {s}", .{@errorName(err)});
    }

    pub fn deinit(self: *Program) void {
        self.allocator.free(self.operations);
        self.allocator.free(self.deopt_points);
        self.allocator.free(self.deopt_values);
        self.allocator.free(self.deopt_handlers);
        self.allocator.free(self.stack_maps);
        if (self.native_operations.len != 0) self.allocator.free(self.native_operations);
        if (self.native_exceptional_targets.len != 0) self.allocator.free(self.native_exceptional_targets);
        if (self.native_operation_names.len != 0) self.allocator.free(self.native_operation_names);
        if (self.native_property_caches.len != 0) self.allocator.free(self.native_property_caches);
        if (self.native_call_sites.len != 0) self.allocator.free(self.native_call_sites);
        if (self.native_evaluation_sites.len != 0) self.allocator.free(self.native_evaluation_sites);
        if (self.loop_exit_guards.len != 0) self.allocator.free(self.loop_exit_guards);
        if (self.loop_latch_guards.len != 0) self.allocator.free(self.loop_latch_guards);
        if (self.loop_branches.len != 0) self.allocator.free(self.loop_branches);
        if (self.loop_region_blocks.len != 0) self.allocator.free(self.loop_region_blocks);
        if (self.osr) |metadata| metadata.destroy();
        self.* = undefined;
    }
};
