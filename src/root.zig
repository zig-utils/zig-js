//! zig-js — a homegrown JavaScript engine in pure Zig.
//!
//! Two ways to use it:
//!   1. As a Zig module (`@import("js")`): drive the engine directly via
//!      `Context.create` / `Context.evaluate`, working with `Value`.
//!   2. Through the implemented JavaScriptCore-shaped C API subset: link the
//!      static library and call the exported `JSGlobalContextCreate` /
//!      `JSEvaluateScript` / ... symbols. See `c_api.zig`.
//!
//!   3. On macOS, through the Objective-C bridge (`objc_bridge.m`), or through a
//!      revision-pinned private consumer profile (`private_abi.zig`).
//!
//! Execution runs on a tree-walking interpreter (`interpreter.zig`, the semantic
//! baseline) with a bytecode VM (`compiler.zig` + `vm.zig`) for suspend/resume,
//! deep recursion, and proper tail calls, and native baseline/optimizing tiers
//! above that (`jit.zig`). A `Context` allocates from an arena by default, or
//! from the precise tracing collector with `.enable_gc`; `.enable_threads` adds
//! GIL-free shared-realm `Thread`s. APIs are pre-stabilization.
//!
//! Docs: `docs/features/` (what is implemented), `docs/advanced/` (embedding,
//! memory/GC, tiers), `docs/architecture.md`, and `CONTRIBUTING.md`.

const std = @import("std");

// Engine core
pub const Value = @import("value.zig").Value;
pub const Object = @import("value.zig").Object;
pub const NativeFn = @import("value.zig").NativeFn;
pub const HostError = @import("value.zig").HostError;
pub const strictEquals = @import("value.zig").strictEquals;
pub const looseEquals = @import("value.zig").looseEquals;
pub const Context = @import("context.zig").Context;
pub const WasmFeatures = @import("wasm/types.zig").Features;
pub const Interpreter = @import("interpreter.zig").Interpreter;
pub const Environment = @import("interpreter.zig").Environment;
pub const BytecodeAdmissionReason = @import("interpreter.zig").BytecodeAdmissionReason;
pub const BytecodeAdmissionSnapshot = @import("interpreter.zig").BytecodeAdmissionSnapshot;
pub const ExecutionTierMetric = @import("interpreter.zig").ExecutionTierMetric;
pub const QuickBinaryMetric = @import("interpreter.zig").QuickBinaryMetric;
pub const ExecutionTierSnapshot = @import("interpreter.zig").ExecutionTierSnapshot;
pub const Lexer = @import("lexer.zig").Lexer;
pub const Parser = @import("parser.zig").Parser;
pub const JsString = @import("jsstring.zig").JsString;
pub const installGlobals = @import("interpreter.zig").installGlobals;
pub const setNative = @import("interpreter.zig").setNative;
pub const shape = @import("shape.zig");
pub const promise_profile = @import("promise_profile.zig");
pub const RuntimeThreadResourceKind = @import("runtime_threads.zig").Kind;
pub const RuntimeThreadResourceSnapshot = @import("runtime_threads.zig").ResourceSnapshot;
pub const RuntimeThreadSchedulerPriority = @import("runtime_threads.zig").Priority;
pub const RuntimeThreadSchedulerPrioritySnapshot = @import("runtime_threads.zig").PrioritySnapshot;
pub const RuntimeInternalWorkKind = @import("runtime_threads.zig").InternalWorkKind;
pub const RuntimeInternalWorkSnapshot = @import("runtime_threads.zig").InternalWorkSnapshot;
pub const RuntimeScratchKind = @import("runtime_threads.zig").ScratchKind;
pub const RuntimeScratchDomainSnapshot = @import("runtime_threads.zig").ScratchDomainSnapshot;
pub const RuntimeScratchSnapshot = @import("runtime_threads.zig").ScratchSnapshot;
pub const RuntimeScratchLimits = @import("runtime_threads.zig").ScratchLimits;
pub const RuntimeThreadSchedulerPolicy = @import("runtime_threads.zig").SchedulerPolicy;
pub const RuntimeThreadSchedulerSnapshot = @import("runtime_threads.zig").SchedulerSnapshot;
pub const RuntimeThreadSnapshot = @import("runtime_threads.zig").Snapshot;
pub const RuntimeThreadLimits = @import("runtime_threads.zig").Limits;
pub const RuntimeThreadSchedulerLimits = @import("runtime_threads.zig").SchedulerLimits;
pub const runtimeThreadSnapshot = @import("runtime_threads.zig").snapshot;
pub const setRuntimeThreadLimits = @import("runtime_threads.zig").setLimits;
pub const setRuntimeThreadSchedulerLimits = @import("runtime_threads.zig").setSchedulerLimits;
pub const setRuntimeScratchLimits = @import("runtime_threads.zig").setScratchLimits;
/// Revision-pinned private consumer ABI pieces. These are deliberately
/// separate from the stable engine `Value` representation and public C API.
pub const private_abi = @import("private_abi.zig");

// Agent/threading infrastructure ($262.agent, Atomics waiter table). Conformance
// runners use `Context.TestingOptions.main_can_block` to model [[CanBlock]].
pub const agent = @import("agent.zig");
// Worker agents: one Context per OS thread, postMessage over the
// structured-clone wire format, cooperative terminate.
pub const Worker = @import("worker.zig").Worker;
pub const worker_channel = @import("worker_channel.zig");
// Shared-realm Thread API internals.
pub const jsthread = @import("jsthread.zig");

// Bytecode pipeline (tier-1 VM): compiler lowers the AST, vm executes it.
pub const bytecode = @import("bytecode.zig");
pub const bytecode_artifact = @import("bytecode_artifact.zig");
pub const bytecode_superops = @import("bytecode_superops.zig");
pub const gc_parallel_sweep = @import("gc_parallel_sweep.zig");
pub const gc_survival_policy = @import("gc_survival_policy.zig");
pub const intl_tz_cache = if (@import("engine_options").enable_intl) @import("intl_tz_cache.zig") else struct {};
pub const module_graph = @import("module_graph.zig");
pub const realm_snapshot = @import("realm_snapshot.zig");
pub const runtime_soak = @import("runtime_soak.zig");
pub const Compiler = @import("compiler.zig").Compiler;
pub const vm = @import("vm.zig");
pub const jit = @import("jit.zig");

// JavaScriptCore-shaped C API subset (re-exported for documentation / direct use).
pub const c_api = @import("c_api.zig");

// The precise-GC binding (issue #1 Phase 7). Opt-in contexts allocate heap
// cells through it; see docs/threads/P7-gc-design.md.
pub const gc = @import("gc.zig");
pub const gc_relocation = @import("gc_relocation.zig");
pub const strcell = @import("strcell.zig");

/// Convenience: evaluate a snippet in a throwaway context, returning the
/// completion value. The caller owns nothing — the context is destroyed, so
/// only copy out primitives (numbers/booleans). For strings/objects, drive a
/// `Context` directly.
pub fn evalNumber(source: []const u8) !f64 {
    const ctx = try Context.create(std.heap.page_allocator);
    defer ctx.destroy();
    const v = try ctx.evaluate(source);
    return v.toNumber();
}

test {
    // Pull in every module so `zig build test` runs their inline tests.
    _ = @import("value.zig");
    _ = @import("shape.zig");
    _ = @import("shared_buffer.zig");
    _ = @import("agent.zig");
    _ = @import("structured_clone.zig");
    _ = @import("worker.zig");
    _ = @import("worker_channel.zig");
    _ = @import("gil.zig");
    _ = @import("jsthread.zig");
    _ = @import("promise_profile.zig");
    _ = @import("jsstring.zig");
    _ = @import("lexer.zig");
    _ = @import("ast.zig");
    _ = @import("parser.zig");
    _ = @import("interpreter.zig");
    _ = @import("webidl.zig");
    _ = @import("web_encoding.zig");
    _ = @import("web_events.zig");
    _ = @import("web_form_data.zig");
    _ = @import("web_headers.zig");
    _ = @import("web_url.zig");
    _ = @import("builtins.zig");
    _ = @import("unicode_normalize.zig");
    _ = @import("bytecode.zig");
    _ = @import("artifact_format.zig");
    _ = @import("bytecode_artifact.zig");
    _ = @import("bytecode_superops.zig");
    _ = @import("gc_parallel_sweep.zig");
    _ = @import("gc_survival_policy.zig");
    if (@import("engine_options").enable_intl) {
        _ = @import("intl_tz_cache.zig");
    }
    _ = @import("module_graph.zig");
    _ = @import("realm_snapshot.zig");
    _ = @import("runtime_soak.zig");
    _ = @import("compiler.zig");
    _ = @import("vm.zig");
    _ = @import("jit.zig");
    _ = @import("jit/x86_64.zig");
    _ = @import("jit/backend_contract.zig");
    _ = @import("jit/tier_policy.zig");
    _ = @import("jit/optimizer.zig");
    _ = @import("jit/optimizer_compiler.zig");
    _ = @import("context.zig");
    _ = @import("c_api.zig");
    _ = @import("gc.zig");
    _ = @import("gc_relocation.zig");
    _ = @import("nanbox.zig");
    _ = @import("strcell.zig");
    _ = @import("date_parse.zig");
    _ = @import("text_codec.zig");
    _ = @import("valuebox.zig");
    _ = @import("value_nb.zig");
    _ = @import("root_handshake.zig");
    _ = @import("parallel_lock.zig");
    _ = @import("runtime_threads.zig");
    _ = @import("private_abi.zig");
    if (@import("engine_options").enable_wasm) {
        _ = @import("wasm/decode.zig");
        _ = @import("wasm/exec.zig");
        _ = @import("wasm/baseline.zig");
        _ = @import("wasm/baseline_x86_64.zig");
        _ = @import("wasm/aot.zig");
        _ = @import("wasm/fuzz.zig");
        _ = @import("wasm/soak.zig");
        _ = @import("wasm/types.zig");
        _ = @import("wasm/validate.zig");
        _ = @import("wasm/api.zig");
        _ = @import("wasm/worker_integration.zig");
    }
}

test "evalNumber convenience" {
    try std.testing.expectEqual(@as(f64, 6), try evalNumber("2 * 3"));
}
