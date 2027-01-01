//! The zig-js *binding* for the `zig-gc` precise tracing collector (issue #1
//! Phase 7; design in docs/threads/P7-gc-design.md). The collector
//! (`../zig-gc`) owns the mechanism; this file is the policy: how to enumerate
//! roots, how to trace each engine cell kind, and what to do when a cell dies.
//!
//! **Status: M1 — opt-in quiescent collection.** `Context.Options.enable_gc`
//! routes heap cells through `zig-gc`, and `Context.collectGarbage()` runs a
//! precise mark-sweep at quiescent points. Arbitrary mid-script collection and
//! some remaining side-storage migrations are still future work.
//!
//! Tracing surface and root set are derived from a full audit of the heap; see
//! the cell-kind table in P7-gc-design.md. Cells whose references all live in
//! `value.zig` (Object's own slots/proto/accessors) are traced here directly;
//! the type-erased side-cells (`js_func`→Function, `gen`→Generator, …) are cast
//! back to their concrete types and traced by the helpers below.

const std = @import("std");
const builtin = @import("builtin");
const engine_options = @import("engine_options");
const gc = @import("gc");
const value = @import("value.zig");
const ast = @import("ast.zig");
const interp = @import("interpreter.zig");
const promise = @import("promise.zig");
const vm = @import("vm.zig");
const jit = @import("jit.zig");
const bytecode = @import("bytecode.zig");
const ContextMod = @import("context.zig");
const jsthread = @import("jsthread.zig");
const wasm_api = if (engine_options.enable_wasm) @import("wasm/api.zig") else struct {};
const gc_runtime = @import("gc_runtime.zig");
const gc_relocation = @import("gc_relocation.zig");
const stack_scan = @import("stack_scan.zig");
const agent = @import("agent.zig");
const strcell = @import("strcell.zig");

const Value = value.Value;
const Object = value.Object;
const Shape = @import("shape.zig").Shape;
const Environment = interp.Environment;
const StringCell = strcell.StringCell;

var object_batch_cells_for_testing: std.atomic.Value(u64) = .init(0);
var string_batch_cells_for_testing: std.atomic.Value(u64) = .init(0);
var relocation_verifications_for_testing: std.atomic.Value(u64) = .init(0);
var plain_object_finalizer_skips_for_testing: std.atomic.Value(u64) = .init(0);

pub fn objectBatchCellsForTesting() u64 {
    return object_batch_cells_for_testing.load(.monotonic);
}

pub fn stringBatchCellsForTesting() u64 {
    return string_batch_cells_for_testing.load(.monotonic);
}

pub fn relocationVerificationsForTesting() u64 {
    return relocation_verifications_for_testing.load(.monotonic);
}

pub fn plainObjectFinalizerSkipsForTesting() u64 {
    return plain_object_finalizer_skips_for_testing.load(.monotonic);
}

/// The engine's GC cell taxonomy. Each `Heap.create(T, kind)` tags its cell so
/// `trace`/`finalize` dispatch without RTTI. AST nodes, bytecode chunks, and
/// `Shape`s are immutable and arena-permanent — they are *not* GC cells and
/// never appear here.
pub const CellKind = enum {
    object,
    string,
    environment,
    function,
    bound_fn,
    promise,
    generator,
    iter_helper,
    module_ns,
    frame,
};

/// Mark a `Value` if it carries a heap reference. Objects always use the heap
/// in GC mode. Strings carry immutable ownership metadata because static,
/// arena, and intern-table cells intentionally coexist with managed cells.
pub inline fn markValue(v: anytype, val: Value) void {
    if (val.isObject()) {
        v.mark(val.asObj());
    } else if (val.isString()) {
        const cell = val.asStringCell();
        const include_unmanaged = comptime @hasDecl(@TypeOf(v.*), "includeUnmanagedStrings");
        if (cell.isGcManaged() or (include_unmanaged and v.includeUnmanagedStrings()))
            v.mark(@constCast(cell));
    }
}

inline fn markCellEdge(v: anytype, comptime method: []const u8, label: anytype, cell: anytype) void {
    if (comptime @hasDecl(@TypeOf(v.*), method)) {
        @call(.always_inline, @field(@TypeOf(v.*), method), .{ v, label, cell });
    } else {
        v.mark(cell);
    }
}

pub inline fn markValueProperty(v: anytype, name: []const u8, val: Value) void {
    if (val.isObject()) {
        markCellEdge(v, "markProperty", name, val.asObj());
    } else if (val.isString()) {
        const cell = val.asStringCell();
        const include_unmanaged = comptime @hasDecl(@TypeOf(v.*), "includeUnmanagedStrings");
        if (cell.isGcManaged() or (include_unmanaged and v.includeUnmanagedStrings()))
            markCellEdge(v, "markProperty", name, @constCast(cell));
    }
}

pub inline fn markValueIndex(v: anytype, index: usize, val: Value) void {
    if (val.isObject()) {
        markCellEdge(v, "markIndex", index, val.asObj());
    } else if (val.isString()) {
        const cell = val.asStringCell();
        const include_unmanaged = comptime @hasDecl(@TypeOf(v.*), "includeUnmanagedStrings");
        if (cell.isGcManaged() or (include_unmanaged and v.includeUnmanagedStrings()))
            markCellEdge(v, "markIndex", index, @constCast(cell));
    }
}

pub inline fn markValueVariable(v: anytype, name: []const u8, val: Value) void {
    if (val.isObject()) {
        markCellEdge(v, "markVariable", name, val.asObj());
    } else if (val.isString()) {
        const cell = val.asStringCell();
        const include_unmanaged = comptime @hasDecl(@TypeOf(v.*), "includeUnmanagedStrings");
        if (cell.isGcManaged() or (include_unmanaged and v.includeUnmanagedStrings()))
            markCellEdge(v, "markVariable", name, @constCast(cell));
    }
}

pub inline fn markValueInternal(v: anytype, name: []const u8, val: Value) void {
    if (val.isObject()) {
        markCellEdge(v, "markInternal", name, val.asObj());
    } else if (val.isString()) {
        const cell = val.asStringCell();
        const include_unmanaged = comptime @hasDecl(@TypeOf(v.*), "includeUnmanagedStrings");
        if (cell.isGcManaged() or (include_unmanaged and v.includeUnmanagedStrings()))
            markCellEdge(v, "markInternal", name, @constCast(cell));
    }
}

inline fn markInternal(v: anytype, name: []const u8, cell: anytype) void {
    markCellEdge(v, "markInternal", name, cell);
}

inline fn markValueOpt(v: anytype, val: ?Value) void {
    if (val) |x| markValue(v, x);
}

inline fn markWeakObject(v: anytype, slot: *std.atomic.Value(?*anyopaque)) void {
    v.markWeakAtomic(slot);
}

inline fn markManaged(v: anytype, cell: anytype) void {
    const Cell = @TypeOf(cell.*);
    if (Cell == interp.Environment or Cell == vm.Frame) {
        if (cell.gc_managed) v.mark(cell);
        return;
    }
    if (Cell == promise.Promise) {
        if (cell.gc_owned) v.mark(cell);
        return;
    }
    @compileError("markManaged requires explicit ownership metadata for " ++ @typeName(Cell));
}

inline fn traceEnvIfUnmanaged(v: anytype, env: *Environment) void {
    markManaged(v, env);
    if (!env.gc_managed) traceEnv(env, v);
}

inline fn hasObjectBacking(flags: value.ObjectBackingFlags) bool {
    return flags.storage_state or
        flags.cold or
        flags.slots or
        flags.elements_state or
        flags.elements or
        flags.accessors or
        flags.key_order or
        flags.attrs or
        flags.holes or
        flags.collection_state or
        flags.weak_entries or
        flags.coll_index or
        flags.finalization_records or
        flags.typed_array or
        flags.data_view or
        flags.temporal or
        flags.intl_locale or
        flags.intl_number_format or
        flags.intl_date_time_format or
        flags.intl_collator or
        flags.intl_display_names or
        flags.intl_relative_time_format or
        flags.intl_list_format or
        flags.intl_segmenter or
        flags.intl_plural_rules or
        flags.intl_duration_format or
        flags.arg_map_names or
        flags.arg_map_values or
        flags.arg_map_severed;
}

// ---- Per-kind tracers (public so a test binding can reuse them) -----------

/// Trace every strong reference out of an `Object`. WeakRef and WeakMap/WeakSet
/// keys are registered as weak edges so collection clears them when the target
/// is otherwise unreachable.
pub fn traceObject(o: *Object, v: anytype) void {
    // Single-word pointer fields. `proto` is the one that a *reachable* object's
    // mutator can rewrite post-creation (a `setPrototypeOf` reparent, which also
    // fires the insertion barrier to shade the new target); under a concurrent
    // mark we read it with a relaxed atomic load to be race-free per the memory
    // model (a plain mov on x86_64/arm64). The reparent sites pair this with an
    // atomic store. The construction link and proxy sidecar edges are written only at
    // creation, before the cell is published to the marker (the born-grey
    // hand-off establishes happens-before), so their payload reads are safe.
    // The cold pointer itself can also be installed lazily on an already-live
    // object, so snapshot it and all rare GC edges under `backing_lock`.
    const concurrent = if (@hasDecl(@TypeOf(v.*), "concurrent")) v.concurrent() else false;
    markInternal(v, "[[Prototype]]", if (concurrent) @atomicLoad(?*Object, &o.proto, .monotonic) else o.proto);
    const cold = o.traceColdSnapshot(concurrent);
    v.mark(cold.ctor_ref);
    v.mark(cold.proxy_target);
    v.mark(cold.proxy_handler);

    // Growable storage (slots/accessors behind `property_lock`, elements behind
    // `elements_lock`): under a *concurrent* mark (M3) the marker must read it
    // under the same lock the mutator takes, or a concurrent append/realloc
    // tears the slice. Under stop-the-world (M1) / GIL-held incremental (M2)
    // marking the world is quiescent during the read, so we skip the lock.
    if (concurrent) o.lockProperties();
    const wants_property_names = comptime blk: {
        const V = @TypeOf(v.*);
        break :blk @hasDecl(V, "wants_property_names") and V.wants_property_names;
    };
    if (wants_property_names) {
        const slots = o.slotsItems();
        if (slots.len <= 256) {
            var visited: [4]u64 = @splat(0);
            var shape = o.shape;
            while (shape) |current| : (shape = current.parent) {
                if (current.name) |property_name| {
                    const idx = current.slot;
                    if (idx < slots.len) {
                        const word = idx >> 6;
                        const bit = @as(u64, 1) << @intCast(idx & 63);
                        if ((visited[word] & bit) == 0) {
                            visited[word] |= bit;
                            const slot = slots[idx];
                            if (slot.isObject() or slot.isString()) {
                                markValueProperty(v, property_name, slot);
                            }
                        }
                    }
                }
            }
            for (slots, 0..) |slot, idx| {
                if (!slot.isObject() and !slot.isString()) continue;
                const word = idx >> 6;
                const bit = @as(u64, 1) << @intCast(idx & 63);
                if ((visited[word] & bit) == 0) markValue(v, slot);
            }
        } else {
            // Single O(depth) walk using a heap-allocated bitset, falling back
            // to unnamed marking only on OOM so heap snapshots never go O(N^2).
            const words_len = (slots.len + 63) / 64;
            const temp_alloc = temporaryAllocator(std.heap.page_allocator);
            if (temp_alloc.alloc(u64, words_len)) |visited| {
                defer temp_alloc.free(visited);
                @memset(visited, 0);
                var shape = o.shape;
                while (shape) |current| : (shape = current.parent) {
                    if (current.name) |property_name| {
                        const idx = current.slot;
                        if (idx < slots.len) {
                            const word = idx >> 6;
                            const bit = @as(u64, 1) << @intCast(idx & 63);
                            if ((visited[word] & bit) == 0) {
                                visited[word] |= bit;
                                const slot = slots[idx];
                                if (slot.isObject() or slot.isString()) {
                                    markValueProperty(v, property_name, slot);
                                }
                            }
                        }
                    }
                }
                for (slots, 0..) |slot, idx| {
                    if (!slot.isObject() and !slot.isString()) continue;
                    const word = idx >> 6;
                    const bit = @as(u64, 1) << @intCast(idx & 63);
                    if ((visited[word] & bit) == 0) markValue(v, slot);
                }
            } else |_| {
                for (slots) |slot| markValue(v, slot);
            }
        }
    } else {
        for (o.slotsItems()) |slot| markValue(v, slot);
    }
    if (o.accessorsMap()) |acc| {
        var it = acc.valueIterator();
        while (it.next()) |a| {
            markValueOpt(v, a.get);
            markValueOpt(v, a.set);
            v.mark(a.descriptor_cell);
        }
    }
    if (o.privateElements()) |pe| {
        var it = pe.valueIterator();
        while (it.next()) |elem| switch (elem.*) {
            .field => |val| markValue(v, val),
            .method => |val| markValue(v, val),
            .accessor => |a| {
                markValueOpt(v, a.get);
                markValueOpt(v, a.set);
            },
        };
    }
    if (o.cApiObjectOwner()) |owner| {
        var it = owner.custom_accessor_cells.valueIterator();
        while (it.next()) |cell| v.mark(cell.*);
    }
    if (concurrent) o.unlockProperties();

    if (o.is_weak and (o.is_map or o.is_set)) {
        // Weak collections register no interior weak slots here — keys are weak
        // (their liveness is read by `isLive` in the world-stopped finish pass,
        // `pruneDeadWeakEntries`) and values are ephemeron edges marked in
        // `traceObjectEphemeron` (also at finish). So `weak_entries` is never
        // read during the (possibly concurrent) mark — nothing tears against a
        // mutator append, and no `&entry.key` can dangle when the buffer grows.
    } else {
        const elements_locked = if (concurrent) o.lockElements() else false;
        for (o.elementsItems(), 0..) |el, index| markValueIndex(v, index, el);
        o.unlockElements(elements_locked);
    }
    markValueOpt(v, cold.boxed_primitive);
    markValueOpt(v, cold.async_context_callback);
    markValueOpt(v, cold.async_context);
    markValueOpt(v, cold.collection_iterator_source);
    markValueOpt(v, cold.intl_locale_value);
    markValueOpt(v, cold.getter_setter_getter);
    markValueOpt(v, cold.getter_setter_setter);
    if (cold.weak_ref_target_slot) |slot| markWeakObject(v, slot); // stable cold-slot address
    if (o.behavior.is_finalization_registry) {
        if (cold.cold) |state| {
            markValue(v, state.finalization_callback);
            // Only `held` is a strong edge (mark it by value under the entry-storage
            // lock so a concurrent append can't tear the read). target/token are
            // weak — their liveness is decided by `isLive` at finish, not registered.
            const elements_locked = if (concurrent) o.lockElements() else false;
            if (state.finalization_records) |records|
                for (records.list.items) |*record| {
                    if (record.taken) continue;
                    markValue(v, record.held);
                };
            o.unlockElements(elements_locked);
        }
    }

    // Type-erased side-cells.
    // A JS function lives in its function object's own cell (`allocClosure`),
    // so tracing the object traces the function's edges.
    if (cold.js_function) |p| traceFunction(@as(*interp.Function, @ptrCast(@alignCast(p))), v);
    if (cold.bound_function) |p| v.mark(@as(*interp.Interpreter.BoundFn, @ptrCast(@alignCast(p))));
    if (cold.promise_data) |p| v.mark(@as(*promise.Promise, @ptrCast(@alignCast(p))));
    if (cold.generator) |p| v.mark(@as(*vm.Generator, @ptrCast(@alignCast(p))));
    if (cold.iterator_helper) |p| v.mark(@as(*value.IterHelper, @ptrCast(@alignCast(p))));
    if (cold.module_ns) |p| v.mark(@as(*interp.ModuleNs, @ptrCast(@alignCast(p))));
    if (cold.arg_map_env) |p| v.mark(@as(*interp.Environment, @ptrCast(@alignCast(p))));
    if (cold.cold) |state| {
        if (state.native_realm.load(.acquire)) |realm|
            markManaged(v, @as(*Environment, @ptrCast(@alignCast(realm))));
        // Once an arguments index is severed, the exotic object no longer owns
        // that cell edge. A live VM frame deliberately overlaps all of its cells
        // so concurrent severing cannot fall between the two root scans.
        for (state.arg_map_values, 0..) |*cell, index|
            if (index < state.arg_map_severed.len and !state.arg_map_severed[index].load(.acquire))
                markValueInternal(v, "mapped arguments parameter cell", .{ .bits = cell.load(.acquire) });
    }
    promise.traceNativePrivateData(o, v);
    interp.traceNativePrivateData(o, v);
    jsthread.traceNativePrivateData(o, v);
    vm.traceNativePrivateData(o, v);
    if (engine_options.enable_wasm) wasm_api.traceNativePrivateData(o, v);
    // The viewed ArrayBuffer object keeps a TypedArray/DataView's storage alive.
    if (cold.typed_array) |ta| markInternal(v, "[[ViewedArrayBuffer]]", ta.buffer);
    if (cold.data_view) |dv| markInternal(v, "[[ViewedArrayBuffer]]", dv.buffer);
    // WebAssembly JS API rare-state edges (issue #141): the JS wrapper objects
    // keep their linked Module/exports/buffer/owner objects alive. The native
    // payload memory is registry-owned; live exception and GC-reference
    // wrappers trace the JavaScript values reachable through that memory.
    v.mark(cold.wasm.module_obj);
    for (cold.wasm.import_vals) |import_val| markValue(v, import_val);
    for (cold.wasm.table_refs) |*ref| markValue(v, .{ .bits = @constCast(ref).load(.acquire) });
    for (cold.wasm.global_refs) |ref| markValue(v, .{ .bits = ref.load(.acquire) });
    if (cold.wasm.global_ref) |ref| markValue(v, .{ .bits = ref.load(.acquire) });
    if (cold.wasm.exception) |exception| traceWasmException(v, exception);
    v.mark(cold.wasm.exports_obj);
    v.mark(cold.wasm.buffer_obj);
    v.mark(cold.wasm.owner_obj);
    if (cold.wasm.gc_ref) |reference| {
        const Marker = struct {
            fn mark(raw: *anyopaque, child: Value) void {
                const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
                markValue(visitor, child);
            }
        };
        reference.trace(reference, @ptrCast(v), Marker.mark);
    }
    if (cold.wasm.gc_trace) |trace| if (cold.wasm.gc_trace_context) |trace_context| {
        const Marker = struct {
            fn mark(raw: *anyopaque, child: Value) void {
                const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
                markValue(visitor, child);
            }
        };
        trace(trace_context, @ptrCast(v), Marker.mark);
    };
}

/// Rewrite the hot Object graph and property backing stores. Relocation is a
/// world-stopped commit: the backing, property, and element containers cannot
/// grow while this runs, and taking their mutator locks would be both redundant
/// and unsafe if a parked thread owned one. Weak collection elements are not
/// ordinary strong edges and are handled by #345 after weak liveness is final.
pub fn relocateObjectProperties(o: *Object, v: anytype) void {
    gc_relocation.rewriteOptionalSlot(v, Object, &o.proto);
    for (o.slotsItems()) |*slot| gc_relocation.rewriteValueSlot(v, slot);
    if (o.accessorsMap()) |accessors| {
        var it = accessors.valueIterator();
        while (it.next()) |accessor| {
            gc_relocation.rewriteOptionalValueSlot(v, &accessor.get);
            gc_relocation.rewriteOptionalValueSlot(v, &accessor.set);
            gc_relocation.rewriteOptionalSlot(v, Object, &accessor.descriptor_cell);
        }
    }
    if (o.privateElements()) |elements| {
        var it = elements.valueIterator();
        while (it.next()) |elem| switch (elem.*) {
            .field => |*val| gc_relocation.rewriteValueSlot(v, val),
            .method => |*val| gc_relocation.rewriteValueSlot(v, val),
            .accessor => |*a| {
                gc_relocation.rewriteOptionalValueSlot(v, &a.get);
                gc_relocation.rewriteOptionalValueSlot(v, &a.set);
            },
        };
    }
    if (o.cApiObjectOwner()) |owner| {
        var it = owner.custom_accessor_cells.valueIterator();
        while (it.next()) |cell|
            gc_relocation.rewriteRequiredSlot(v, Object, cell);
        if (owner.hooks) |hooks| if (hooks.relocated) |moved| moved(owner, o);
    }
    if (!(o.is_weak and (o.is_map or o.is_set)))
        for (o.elementsItems()) |*element| gc_relocation.rewriteValueSlot(v, element);
}

/// Rewrite the actual cold/rare union storage, never `TraceColdSnapshot` (which
/// is a by-value marker view). Weak/finalization and native/Wasm callbacks have
/// ordered semantics and remain isolated for #345.
pub fn relocateObjectRareStrong(o: *Object, v: anytype) void {
    if (o.behavior.is_getter_setter and !o.behavior.is_custom_getter_setter) {
        gc_relocation.rewriteValueSlot(v, &o.inline_slots[0]);
        gc_relocation.rewriteValueSlot(v, &o.inline_slots[1]);
    }
    if (o.private_data_tag == .promise)
        gc_relocation.rewriteOptionalSlot(v, anyopaque, &o.private_data);
    const cold = o.coldState() orelse return;
    if (cold.native_realm.load(.acquire)) |realm| {
        const environment: *Environment = @ptrCast(@alignCast(realm));
        if (environment.gc_managed) {
            gc_relocation.rewriteAtomicPointerSlot(v, &cold.native_realm);
            // Older built-ins also carry their defining environment as callback
            // data. Mirror the single rewritten pointer so `o.private_data` is
            // never relocated a second time in `interp.relocateNativePrivateData` (#137).
            if (o.private_data == realm) o.private_data = cold.native_realm.load(.acquire);
        }
    }
    gc_relocation.rewriteOptionalSlot(v, anyopaque, &cold.arg_map_env);
    for (cold.arg_map_values, 0..) |*cell, index|
        if (index < cold.arg_map_severed.len and !cold.arg_map_severed[index].load(.acquire))
            gc_relocation.rewriteAtomicValueSlot(v, cell);
    switch (cold.rare_tag.load(.acquire)) {
        .boxed_primitive => gc_relocation.rewriteValueSlot(v, &cold.rare.boxed_primitive.value),
        .module_ns => gc_relocation.rewriteOptionalSlot(v, anyopaque, &cold.rare.module_ns.ptr),
        .generator => gc_relocation.rewriteOptionalSlot(v, anyopaque, &cold.rare.generator.ptr),
        .iter_helper => gc_relocation.rewriteOptionalSlot(v, value.IterHelper, &cold.rare.iter_helper.ptr),
        .collection_iterator => gc_relocation.rewriteValueSlot(v, &cold.rare.collection_iterator.source),
        .bound_function => gc_relocation.rewriteOptionalSlot(v, anyopaque, &cold.rare.bound_function.ptr),
        .async_context_frame => {
            gc_relocation.rewriteValueSlot(v, &cold.rare.async_context_frame.callback);
            gc_relocation.rewriteValueSlot(v, &cold.rare.async_context_frame.context);
        },
        .proxy => {
            gc_relocation.rewriteAtomicOptionalSlot(v, Object, &cold.rare.proxy.target);
            gc_relocation.rewriteAtomicOptionalSlot(v, Object, &cold.rare.proxy.handler);
        },
        .buffer_view => {
            if (cold.rare.buffer_view.typed_array) |typed|
                gc_relocation.rewriteRequiredSlot(v, Object, &typed.buffer);
            if (cold.rare.buffer_view.data_view) |data_view|
                gc_relocation.rewriteRequiredSlot(v, Object, &data_view.buffer);
        },
        .intl_locale => if (cold.rare.intl_locale.ptr) |data|
            gc_relocation.rewriteValueSlot(v, &data.locale),
        .promise => gc_relocation.rewriteOptionalSlot(v, anyopaque, &cold.rare.promise.ptr),
        .constructor => gc_relocation.rewriteOptionalSlot(v, Object, &cold.rare.constructor.ptr),
        .js_function => if (cold.rare.js_function.ptr != null) {
            // The function moved with its object's cell; `o` is the copy.
            const function = closureFunction(o);
            cold.rare.js_function.ptr = @ptrCast(function);
            relocateFunction(function, v);
        },
        .none,
        .primitive,
        .error_state,
        .date,
        .weak_ref,
        .host_callback,
        .intl_number_format,
        .intl_date_time_format,
        .intl_collator,
        .intl_display_names,
        .intl_relative_time_format,
        .intl_list_format,
        .intl_segmenter,
        .intl_plural_rules,
        .intl_duration_format,
        .temporal,
        .sparse_array,
        .regex,
        .wasm_module,
        .wasm_instance,
        .wasm_memory,
        .wasm_table,
        .wasm_global,
        .wasm_function,
        .wasm_tag,
        .wasm_exception,
        .wasm_gc_ref,
        => {},
    }
}

test "Object property relocation covers inline external accessor and dense storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_shape = try Shape.createRoot(allocator);
    var old_objects: [16]Object = undefined;
    var new_objects: [16]Object = undefined;

    var external = Object{ .proto = &old_objects[5] };
    for ([_][]const u8{ "a", "b", "c", "d", "e" }, 0..) |name, index|
        try external.setOwn(allocator, root_shape, name, Value.obj(&old_objects[index]));
    try external.appendElement(allocator, Value.obj(&old_objects[6]));
    try external.appendElement(allocator, Value.obj(&old_objects[7]));
    try external.setAccessor(
        allocator,
        "accessor",
        Value.obj(&old_objects[8]),
        Value.obj(&old_objects[9]),
    );
    _ = external.installAccessorDescriptorCell(
        "accessor",
        Value.obj(&old_objects[8]),
        Value.obj(&old_objects[9]),
        &old_objects[10],
    );
    const Owner = value.CApiObjectOwner;
    const finishOwner = struct {
        fn finish(_: *Owner) void {}
    }.finish;
    var owner = Owner{
        .allocator = allocator,
        .class_ref = null,
        .finish_fn = finishOwner,
    };
    try external.setCApiObjectOwner(allocator, &owner);
    _ = try external.installCustomAccessorDescriptorCell("custom", &old_objects[11]);

    var inline_shape = Shape{
        .parent = null,
        .name = "b",
        .slot = 1,
        .deleted = false,
        .count = 2,
        .live_count = 2,
        .depth = 2,
        .owner = root_shape.owner,
    };
    var inline_object = Object{
        .shape = &inline_shape,
        .proto = &old_objects[14],
    };
    inline_object.inline_slots[0] = Value.obj(&old_objects[12]);
    inline_object.inline_slots[1] = Value.obj(&old_objects[13]);

    var weak_map = Object{ .is_weak = true, .is_map = true };
    try weak_map.appendElement(allocator, Value.obj(&old_objects[15]));

    const external_shape = external.shape;
    const external_storage = external.storageState();
    const accessor_storage = external.accessorsMap();
    const element_storage = external.elementsState();
    const inline_shape_pointer = inline_object.shape;

    const Plan = struct {
        old_objects: *[16]Object,
        new_objects: *[16]Object,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            return old;
        }
    };
    const plan = Plan{ .old_objects = &old_objects, .new_objects = &new_objects };
    relocateObjectProperties(&external, &plan);
    relocateObjectProperties(&inline_object, &plan);
    relocateObjectProperties(&weak_map, &plan);

    try std.testing.expectEqual(&new_objects[5], external.proto.?);
    for (external.slotsItems(), 0..) |slot, index|
        try std.testing.expectEqual(&new_objects[index], slot.asObj());
    try std.testing.expectEqual(&new_objects[6], external.elementsItems()[0].asObj());
    try std.testing.expectEqual(&new_objects[7], external.elementsItems()[1].asObj());
    const accessor = external.getAccessor("accessor").?;
    try std.testing.expectEqual(&new_objects[8], accessor.get.?.asObj());
    try std.testing.expectEqual(&new_objects[9], accessor.set.?.asObj());
    try std.testing.expectEqual(&new_objects[10], accessor.descriptor_cell.?);
    try std.testing.expectEqual(&new_objects[11], external.customAccessorDescriptorCell("custom").?);
    try std.testing.expectEqual(&new_objects[14], inline_object.proto.?);
    try std.testing.expectEqual(&new_objects[12], inline_object.slotsItems()[0].asObj());
    try std.testing.expectEqual(&new_objects[13], inline_object.slotsItems()[1].asObj());
    try std.testing.expectEqual(&old_objects[15], weak_map.elementsItems()[0].asObj());
    try std.testing.expectEqual(external_shape, external.shape);
    try std.testing.expectEqual(external_storage, external.storageState());
    try std.testing.expectEqual(accessor_storage, external.accessorsMap());
    try std.testing.expectEqual(element_storage, external.elementsState());
    try std.testing.expectEqual(&owner, external.cApiObjectOwner().?);
    try std.testing.expectEqual(inline_shape_pointer, inline_object.shape);
}

test "Object rare strong relocation mutates every active managed payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var old_objects: [8]Object = undefined;
    var new_objects: [8]Object = undefined;
    var rare_objects: [14]Object = undefined;
    for (&rare_objects) |*object| object.* = .{};
    var old_environment: Environment = undefined;
    var new_environment: Environment = undefined;
    var old_module_namespace: interp.ModuleNs = undefined;
    var new_module_namespace: interp.ModuleNs = undefined;
    var old_generator: vm.Generator = undefined;
    var new_generator: vm.Generator = undefined;
    var old_helper: value.IterHelper = undefined;
    var new_helper: value.IterHelper = undefined;
    var old_bound: interp.Interpreter.BoundFn = undefined;
    var new_bound: interp.Interpreter.BoundFn = undefined;
    var old_promise: promise.Promise = undefined;
    var new_promise: promise.Promise = undefined;
    var old_function: interp.Function = undefined;
    var new_function: interp.Function = undefined;

    try rare_objects[0].setBoxedPrimitive(allocator, Value.obj(&old_objects[0]));
    rare_objects[0].coldState().?.arg_map_env = @ptrCast(&old_environment);
    try rare_objects[1].setModuleNs(allocator, @ptrCast(&old_module_namespace));
    try rare_objects[2].setGenerator(allocator, @ptrCast(&old_generator));
    try rare_objects[3].setIteratorHelper(allocator, &old_helper);
    try rare_objects[4].setBoundFunction(allocator, @ptrCast(&old_bound));
    try rare_objects[5].setProxyState(allocator, &old_objects[1], &old_objects[2], false);
    var array_buffer: value.ArrayBufferData = undefined;
    var typed_array = value.TypedArrayData{
        .buffer = &old_objects[3],
        .byte_offset = 0,
        .length = 0,
        .kind = .u8,
    };
    var data_view = value.DataViewData{
        .buffer = &old_objects[4],
        .byte_offset = 0,
        .byte_length = 0,
    };
    try rare_objects[6].setArrayBuffer(allocator, &array_buffer);
    try rare_objects[6].setTypedArray(allocator, &typed_array);
    try rare_objects[6].setDataView(allocator, &data_view);
    try rare_objects[7].setPromiseData(allocator, @ptrCast(&old_promise));
    try rare_objects[8].setCtorRef(allocator, &old_objects[5]);
    rare_objects[10].setGetterSetterCellData(.ordinary(
        Value.obj(&old_objects[6]),
        Value.obj(&old_objects[7]),
    ));
    try rare_objects[11].setAsyncContextFrame(
        allocator,
        Value.obj(&old_objects[0]),
        Value.obj(&old_objects[7]),
    );
    try rare_objects[12].setPromiseData(allocator, @ptrCast(&old_promise));
    try rare_objects[12].spillPromiseData(allocator);
    try rare_objects[13].initCollectionIterator(allocator, Value.obj(&old_objects[2]), 2);

    const Plan = struct {
        old_objects: *[8]Object,
        new_objects: *[8]Object,
        old_environment: *Environment,
        new_environment: *Environment,
        old_module_namespace: *interp.ModuleNs,
        new_module_namespace: *interp.ModuleNs,
        old_generator: *vm.Generator,
        new_generator: *vm.Generator,
        old_helper: *value.IterHelper,
        new_helper: *value.IterHelper,
        old_bound: *interp.Interpreter.BoundFn,
        new_bound: *interp.Interpreter.BoundFn,
        old_promise: *promise.Promise,
        new_promise: *promise.Promise,
        old_function: *interp.Function,
        new_function: *interp.Function,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            inline for (.{
                .{ self.old_environment, self.new_environment },
                .{ self.old_module_namespace, self.new_module_namespace },
                .{ self.old_generator, self.new_generator },
                .{ self.old_helper, self.new_helper },
                .{ self.old_bound, self.new_bound },
                .{ self.old_promise, self.new_promise },
                .{ self.old_function, self.new_function },
            }) |pair|
                if (old == @as(*anyopaque, @ptrCast(pair[0]))) return @ptrCast(pair[1]);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_environment = &old_environment,
        .new_environment = &new_environment,
        .old_module_namespace = &old_module_namespace,
        .new_module_namespace = &new_module_namespace,
        .old_generator = &old_generator,
        .new_generator = &new_generator,
        .old_helper = &old_helper,
        .new_helper = &new_helper,
        .old_bound = &old_bound,
        .new_bound = &new_bound,
        .old_promise = &old_promise,
        .new_promise = &new_promise,
        .old_function = &old_function,
        .new_function = &new_function,
    };
    for (&rare_objects) |*object| relocateObjectRareStrong(object, &plan);

    try std.testing.expectEqual(&new_objects[0], rare_objects[0].boxedPrimitive().?.asObj());
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&new_environment)), rare_objects[0].coldState().?.arg_map_env);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_module_namespace)), rare_objects[1].moduleNs().?);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_generator)), rare_objects[2].generator().?);
    try std.testing.expectEqual(&new_helper, rare_objects[3].iteratorHelper().?);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_bound)), rare_objects[4].boundFunction().?);
    try std.testing.expectEqual(&new_objects[1], rare_objects[5].proxyTarget().?);
    try std.testing.expectEqual(&new_objects[2], rare_objects[5].proxyHandler().?);
    try std.testing.expectEqual(&array_buffer, rare_objects[6].arrayBuffer().?);
    try std.testing.expectEqual(&new_objects[3], rare_objects[6].typedArray().?.buffer);
    try std.testing.expectEqual(&new_objects[4], rare_objects[6].dataView().?.buffer);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_promise)), rare_objects[7].promiseData().?);
    try std.testing.expect(rare_objects[7].storageState() == null);
    try std.testing.expectEqual(&new_objects[5], rare_objects[8].ctorRef().?);
    const getter_setter = rare_objects[10].getterSetterCellData().?;
    try std.testing.expectEqual(&new_objects[6], getter_setter.getterValue().?.asObj());
    try std.testing.expectEqual(&new_objects[7], getter_setter.setterValue().?.asObj());
    const async_context_frame = rare_objects[11].asyncContextFrame().?;
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_promise)), rare_objects[12].promiseData().?);
    try std.testing.expect(rare_objects[12].coldState().?.hasRare(.promise));
    try std.testing.expectEqual(&new_objects[0], async_context_frame.callback.asObj());
    try std.testing.expectEqual(&new_objects[7], async_context_frame.context.asObj());
    try std.testing.expectEqual(&new_objects[2], rare_objects[13].collectionIteratorState().?.source.asObj());
}

test "a Function relocates and traces with its function object's cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var old_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var new_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var body: ast.Node = .undefined_lit;
    const closure = try allocClosure(allocator);
    closure.function.* = .{ .params = &.{}, .body = &body, .is_expr_body = true, .closure = &old_environment, .obj = closure.object };
    try closure.object.setJsFunction(allocator, @ptrCast(closure.function));
    try std.testing.expectEqual(closure.object, functionCell(closure.function));
    try std.testing.expectEqual(closure.function, closureFunction(closure.object));

    // A moving collection copies the whole cell and rewrites the copy.
    var moved: ClosureCell = @as(*ClosureCell, @ptrCast(closure.object)).*;
    const moved_object: *Object = @ptrCast(&moved);
    const Plan = struct {
        old_object: *Object,
        new_object: *Object,
        old_environment: *Environment,
        new_environment: *Environment,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            if (old == @as(*anyopaque, @ptrCast(self.old_object))) return @ptrCast(self.new_object);
            if (old == @as(*anyopaque, @ptrCast(self.old_environment))) return @ptrCast(self.new_environment);
            return old;
        }
    };
    const plan = Plan{
        .old_object = closure.object,
        .new_object = moved_object,
        .old_environment = &old_environment,
        .new_environment = &new_environment,
    };
    relocateObjectRareStrong(moved_object, &plan);
    const moved_function = closureFunction(moved_object);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(moved_function)), moved_object.jsFunction().?);
    try std.testing.expectEqual(&new_environment, moved_function.closure);
    try std.testing.expectEqual(moved_object, moved_function.obj.?);

    var function_slot = closure.function;
    rewriteFunctionSlot(&plan, &function_slot);
    try std.testing.expectEqual(moved_function, function_slot);
}

test "Wasm relocation: Object rare state rewrites every JavaScript-bearing slot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var old_objects: [19]Object = undefined;
    var new_objects: [19]Object = undefined;
    var wrappers: [8]Object = undefined;
    for (&wrappers) |*wrapper| wrapper.* = .{};

    var instance_imports = [_]Value{Value.obj(&old_objects[1])};
    var instance_global = value.WasmGlobalRefCell{ .bits = std.atomic.Value(u64).init(Value.obj(&old_objects[3]).rawBits()) };
    var instance_global_refs = [_]*value.WasmGlobalRefCell{&instance_global};
    var instance_hidden = Value.obj(&old_objects[4]);
    const HiddenRoots = struct {
        fn trace(raw: *anyopaque, visitor: *anyopaque, mark: value.WasmGcMarkValueFn) void {
            const slot: *Value = @ptrCast(@alignCast(raw));
            mark(visitor, slot.*);
        }

        fn relocate(raw: *anyopaque, visitor: *anyopaque, rewrite: value.WasmGcRewriteValueFn) void {
            const slot: *Value = @ptrCast(@alignCast(raw));
            rewrite(visitor, slot);
        }
    };
    var instance_gc = value.WasmInstanceGcState{
        .global_refs = &instance_global_refs,
        .context = &instance_hidden,
        .trace = HiddenRoots.trace,
        .relocate = HiddenRoots.relocate,
    };
    const instance = try wrappers[0].wasmInstanceState(allocator);
    instance.module_obj = &old_objects[0];
    instance.import_vals = &instance_imports;
    instance.exports_obj = &old_objects[2];
    instance.gc_state = &instance_gc;

    const memory = try wrappers[1].wasmMemoryState(allocator);
    memory.buffer_obj = &old_objects[5];
    memory.owner_obj = &old_objects[6];

    var table_ref = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(Value.obj(&old_objects[7]).rawBits())};
    const table = try wrappers[2].wasmTableState(allocator);
    table.refs = &table_ref;
    table.owner_obj = &old_objects[8];

    var global_ref = value.WasmGlobalRefCell{ .bits = std.atomic.Value(u64).init(Value.obj(&old_objects[9]).rawBits()) };
    const global = try wrappers[3].wasmGlobalState(allocator);
    global.ref = &global_ref;
    global.owner_obj = &old_objects[10];
    (try wrappers[4].wasmFunctionState(allocator)).owner_obj = &old_objects[11];
    (try wrappers[5].wasmTagState(allocator)).owner_obj = &old_objects[12];

    var payload_values = [_]Value{Value.obj(&old_objects[13])};
    var exception_payload = [_]value.WasmSlot{.{ .externref = Value.obj(&old_objects[14]) }};
    var exception_externrefs = [_]Value{Value.obj(&old_objects[14])};
    var dummy_tag: u8 = 0;
    var dummy_owner: u8 = 0;
    var exception = value.WasmException{
        .tag = &dummy_tag,
        .payload = &exception_payload,
        .externrefs = &exception_externrefs,
        .owner = &dummy_owner,
        .wrapper = .init(&old_objects[15]),
        .js_exception = Value.obj(&old_objects[16]),
        .is_js_exception = true,
    };
    const exception_state = try wrappers[6].wasmExceptionState(allocator);
    exception_state.exception = &exception;
    exception_state.payload_values = &payload_values;
    exception_state.owner_obj = &old_objects[17];

    var aggregate_hidden = Value.obj(&old_objects[18]);
    const Aggregate = struct {
        fn trace(reference: *value.WasmGcRef, visitor: *anyopaque, mark: value.WasmGcMarkValueFn) void {
            const slot: *Value = @ptrCast(@alignCast(reference.context));
            mark(visitor, slot.*);
        }

        fn relocate(reference: *value.WasmGcRef, visitor: *anyopaque, rewrite: value.WasmGcRewriteValueFn) void {
            const slot: *Value = @ptrCast(@alignCast(reference.context));
            rewrite(visitor, slot);
        }
    };
    var aggregate = value.WasmGcRef{
        .context = &aggregate_hidden,
        .trace = Aggregate.trace,
        .relocate = Aggregate.relocate,
    };
    (try wrappers[7].wasmGcReferenceState(allocator)).reference = &aggregate;

    const Plan = struct {
        old_objects: *[19]Object,
        new_objects: *[19]Object,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            return old;
        }
    };
    const plan = Plan{ .old_objects = &old_objects, .new_objects = &new_objects };
    for (&wrappers) |*wrapper| relocateObjectWasmState(wrapper, &plan);

    try std.testing.expectEqual(&new_objects[0], instance.module_obj.?);
    try std.testing.expectEqual(&new_objects[1], instance_imports[0].asObj());
    try std.testing.expectEqual(&new_objects[2], instance.exports_obj.?);
    try std.testing.expectEqual(&new_objects[3], Value.fromRawBits(instance_global.load(.acquire)).asObj());
    try std.testing.expectEqual(&new_objects[4], instance_hidden.asObj());
    try std.testing.expectEqual(&new_objects[5], memory.buffer_obj.?);
    try std.testing.expectEqual(&new_objects[6], memory.owner_obj.?);
    try std.testing.expectEqual(&new_objects[7], Value.fromRawBits(table_ref[0].load(.acquire)).asObj());
    try std.testing.expectEqual(&new_objects[8], table.owner_obj.?);
    try std.testing.expectEqual(&new_objects[9], Value.fromRawBits(global_ref.load(.acquire)).asObj());
    try std.testing.expectEqual(&new_objects[10], global.owner_obj.?);
    try std.testing.expectEqual(&new_objects[11], wrappers[4].wasmFunction().?.owner_obj.?);
    try std.testing.expectEqual(&new_objects[12], wrappers[5].wasmTag().?.owner_obj.?);
    try std.testing.expectEqual(&new_objects[13], payload_values[0].asObj());
    try std.testing.expectEqual(&new_objects[14], exception_payload[0].externref.asObj());
    try std.testing.expectEqual(&new_objects[14], exception_externrefs[0].asObj());
    try std.testing.expectEqual(&new_objects[15], exception.wrapper.load(.acquire).?);
    try std.testing.expectEqual(&new_objects[16], exception.js_exception.asObj());
    try std.testing.expectEqual(&new_objects[17], exception_state.owner_obj.?);
    try std.testing.expectEqual(&new_objects[18], aggregate_hidden.asObj());
}

fn traceWasmException(v: anytype, exception: *const value.WasmException) void {
    const Marker = struct {
        fn mark(raw: *anyopaque, child: Value) void {
            const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
            markValue(visitor, child);
        }
    };
    if (exception.wrapper.load(.acquire)) |wrapper| v.mark(wrapper);
    if (exception.is_js_exception) markValue(v, exception.js_exception);
    for (exception.externrefs) |root| markValue(v, root);
    for (exception.payload) |slot| switch (slot) {
        .externref, .hostref => |root| markValue(v, root),
        .gcref => |reference| if (reference) |root| root.trace(root, @ptrCast(v), Marker.mark),
        .externalized_gcref => |root| root.trace(root, @ptrCast(v), Marker.mark),
        .exnref => |nested| if (nested) |child| traceWasmException(v, child),
        .numeric, .vector, .funcref, .i31ref, .externalized_i31 => {},
    };
}

inline fn relocateWasmGcRef(v: anytype, reference: *value.WasmGcRef, rewrite_fn: value.WasmGcRewriteValueFn) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (reference.gc_relocate_epoch == epoch) return;
        reference.gc_relocate_epoch = epoch;
    }
    reference.relocate(reference, @ptrCast(@constCast(v)), rewrite_fn);
}

inline fn relocateWasmGlobalRefCell(v: anytype, cell: *value.WasmGlobalRefCell) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (cell.gc_relocate_epoch == epoch) return;
        cell.gc_relocate_epoch = epoch;
    }
    gc_relocation.rewriteAtomicValueSlot(v, &cell.bits);
}

fn relocateWasmException(v: anytype, exception: *value.WasmException) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (exception.gc_relocate_epoch == epoch) return;
        exception.gc_relocate_epoch = epoch;
    }
    const Rewriter = struct {
        fn rewrite(raw: *anyopaque, slot: *Value) void {
            const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
            gc_relocation.rewriteValueSlot(visitor, slot);
        }
    };
    if (exception.wrapper.load(.acquire)) |wrapper| {
        var wrapped = Value.obj(wrapper);
        gc_relocation.rewriteValueSlot(v, &wrapped);
        exception.wrapper.store(wrapped.asObj(), .release);
    }
    if (exception.is_js_exception)
        gc_relocation.rewriteValueSlot(v, &exception.js_exception);
    for (@constCast(exception.externrefs)) |*root|
        gc_relocation.rewriteValueSlot(v, root);
    for (@constCast(exception.payload)) |*slot| switch (slot.*) {
        .externref, .hostref => |*root| gc_relocation.rewriteValueSlot(v, root),
        .gcref => |reference| if (reference) |root|
            relocateWasmGcRef(v, root, Rewriter.rewrite),
        .externalized_gcref => |root| relocateWasmGcRef(v, root, Rewriter.rewrite),
        .exnref => |nested| if (nested) |child| relocateWasmException(v, child),
        .numeric, .vector, .funcref, .i31ref, .externalized_i31 => {},
    };
}

pub fn relocateObjectWasmState(o: *Object, v: anytype) void {
    const cold = o.coldState() orelse return;
    const epoch = current_relocate_epoch;
    const Rewriter = struct {
        fn rewrite(raw: *anyopaque, slot: *Value) void {
            const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
            gc_relocation.rewriteValueSlot(visitor, slot);
        }
    };
    switch (cold.rare_tag.load(.acquire)) {
        .wasm_instance => {
            const state = &cold.rare.wasm_instance;
            gc_relocation.rewriteOptionalSlot(v, Object, &state.module_obj);
            for (@constCast(state.import_vals)) |*import_value|
                gc_relocation.rewriteValueSlot(v, import_value);
            gc_relocation.rewriteOptionalSlot(v, Object, &state.exports_obj);
            if (state.gc_state) |gc_state| {
                if (epoch == 0 or gc_state.gc_relocate_epoch != epoch) {
                    if (epoch != 0) gc_state.gc_relocate_epoch = epoch;
                    for (gc_state.global_refs) |reference|
                        relocateWasmGlobalRefCell(v, reference);
                    if (gc_state.relocate) |relocate| if (gc_state.context) |context|
                        relocate(context, @ptrCast(@constCast(v)), Rewriter.rewrite);
                }
            }
        },
        .wasm_memory => {
            const state = &cold.rare.wasm_memory;
            gc_relocation.rewriteOptionalSlot(v, Object, &state.buffer_obj);
            gc_relocation.rewriteOptionalSlot(v, Object, &state.owner_obj);
            if (state.gc_state) |gc_state| {
                if (epoch == 0 or gc_state.gc_relocate_epoch != epoch) {
                    if (epoch != 0) gc_state.gc_relocate_epoch = epoch;
                    if (gc_state.relocate) |relocate| if (gc_state.context) |context|
                        relocate(context, @ptrCast(@constCast(v)), Rewriter.rewrite);
                }
            }
        },
        .wasm_table => {
            const state = &cold.rare.wasm_table;
            for (@constCast(state.refs)) |*reference|
                gc_relocation.rewriteAtomicValueSlot(v, reference);
            gc_relocation.rewriteOptionalSlot(v, Object, &state.owner_obj);
            if (state.gc_state) |gc_state| {
                if (epoch == 0 or gc_state.gc_relocate_epoch != epoch) {
                    if (epoch != 0) gc_state.gc_relocate_epoch = epoch;
                    if (gc_state.relocate) |relocate| if (gc_state.context) |context|
                        relocate(context, @ptrCast(@constCast(v)), Rewriter.rewrite);
                }
            }
        },
        .wasm_global => {
            const state = &cold.rare.wasm_global;
            if (state.ref) |reference|
                relocateWasmGlobalRefCell(v, reference);
            gc_relocation.rewriteOptionalSlot(v, Object, &state.owner_obj);
            if (state.gc_state) |gc_state| {
                if (epoch == 0 or gc_state.gc_relocate_epoch != epoch) {
                    if (epoch != 0) gc_state.gc_relocate_epoch = epoch;
                    if (gc_state.relocate) |relocate| if (gc_state.context) |context|
                        relocate(context, @ptrCast(@constCast(v)), Rewriter.rewrite);
                }
            }
        },
        .wasm_function => gc_relocation.rewriteOptionalSlot(v, Object, &cold.rare.wasm_function.owner_obj),
        .wasm_tag => gc_relocation.rewriteOptionalSlot(v, Object, &cold.rare.wasm_tag.owner_obj),
        .wasm_exception => {
            const state = &cold.rare.wasm_exception;
            for (@constCast(state.payload_values)) |*payload|
                gc_relocation.rewriteValueSlot(v, payload);
            if (state.exception) |exception| relocateWasmException(v, exception);
            gc_relocation.rewriteOptionalSlot(v, Object, &state.owner_obj);
        },
        .wasm_gc_ref => if (cold.rare.wasm_gc_ref.reference) |reference|
            relocateWasmGcRef(v, reference, Rewriter.rewrite),
        .none,
        .primitive,
        .error_state,
        .date,
        .module_ns,
        .weak_ref,
        .host_callback,
        .boxed_primitive,
        .generator,
        .iter_helper,
        .collection_iterator,
        .bound_function,
        .async_context_frame,
        .proxy,
        .buffer_view,
        .intl_locale,
        .intl_number_format,
        .intl_date_time_format,
        .intl_collator,
        .intl_display_names,
        .intl_relative_time_format,
        .intl_list_format,
        .intl_segmenter,
        .intl_plural_rules,
        .intl_duration_format,
        .temporal,
        .promise,
        .constructor,
        .sparse_array,
        .js_function,
        .regex,
        .wasm_module,
        => {},
    }
}

pub fn traceObjectEphemeron(o: *Object, v: anytype) void {
    if (!(o.is_weak and o.is_map)) return;
    const collection = o.collectionState() orelse return;
    for (collection.weak_entries.items) |entry| {
        if (v.isMarked(entry.key)) markValue(v, entry.value);
    }
}

/// World-stopped finish pass (afterWeak): drop weak entries whose key died and
/// mark finalization records whose target died as ready. Liveness is read
/// directly from `heap.isLive` (the mark bit) rather than from a pre-registered
/// interior weak slot — so this is correct even when the mark ran concurrently
/// with a mutator that grew `weak_entries`/`finalization_records`. Behaviorally
/// identical to the old markWeak-then-null-then-prune for the stop-the-world and
/// GIL-held paths (a dead key/target is exactly an unmarked managed cell).
pub fn pruneDeadWeakEntries(o: *Object, heap: anytype) bool {
    if (!(o.is_weak and (o.is_map or o.is_set)) and !o.behavior.is_finalization_registry) return false;
    const elements_locked_1 = o.lockElements();
    defer o.unlockElements(elements_locked_1);

    var cleanup_ready = false;
    if (o.is_weak and (o.is_map or o.is_set)) {
        const collection = o.collectionState() orelse return false;
        var i: usize = 0;
        while (i < collection.weak_entries.items.len) {
            if (!heap.isLive(collection.weak_entries.items[i].key)) {
                o.weakEntrySwapRemoveAtUnlocked(i);
            } else {
                i += 1;
            }
        }
        o.maybeCompactWeakEntriesAfterPrune();
    }
    if (o.behavior.is_finalization_registry) {
        const cold = o.coldState() orelse return cleanup_ready;
        const records = cold.finalization_records orelse return cleanup_ready;
        for (records.list.items, 0..) |*record, index| {
            // A taken cell is a tombstone awaiting compaction, not a cell.
            if (record.taken) continue;
            // Once a record is ready, its target may have been swept in an
            // earlier cycle; never ask the heap about that stale pointer again.
            if (!record.ready and !heap.isLive(record.target)) {
                record.ready = true;
                record.target = null;
                records.noteReady(index);
                cleanup_ready = true;
            }
            // A dead unregister token can never match a future unregister; drop it.
            if (record.token != null and !heap.isLive(record.token)) record.token = null;
        }
    }
    return cleanup_ready;
}

/// Run after weak clearing/pruning and sweep, before old live payloads are
/// released. Every remaining weak key/target/token is live; ready finalization
/// targets are null so a swept address is never offered to the forwarding map.
pub fn relocateObjectWeakState(o: *Object, v: anytype) void {
    const cold = o.coldState() orelse return;
    if (cold.hasRare(.weak_ref))
        gc_relocation.rewriteAtomicPointerSlot(v, &cold.rare.weak_ref.target);
    if (o.is_weak and (o.is_map or o.is_set)) {
        // The authoritative index is keyed by relocation-stable cell identity,
        // so only the weak entry pointer/value edges need rewriting.
        if (cold.collection_state.load(.acquire)) |collection| {
            for (collection.weak_entries.items) |*entry| {
                gc_relocation.rewriteOptionalSlot(v, anyopaque, &entry.key);
                gc_relocation.rewriteValueSlot(v, &entry.value);
            }
        }
    }
    if (!o.behavior.is_finalization_registry) return;
    gc_relocation.rewriteValueSlot(v, &cold.finalization_callback);
    if (cold.finalization_records) |records| for (records.list.items) |*record| {
        if (record.taken) continue;
        if (record.ready) {
            // A ready record's target was swept before relocation.
            record.target = null;
        } else {
            gc_relocation.rewriteOptionalSlot(v, anyopaque, &record.target);
        }
        gc_relocation.rewriteValueSlot(v, &record.held);
        gc_relocation.rewriteOptionalSlot(v, anyopaque, &record.token);
    };
}

pub fn relocateObjectNativePrivateData(o: *Object, v: anytype) void {
    if (o.private_data_tag == .abort_signal) {
        ContextMod.Context.relocateAbortSignalNativeState(o);
        return;
    }
    promise.relocateNativePrivateData(o, v);
    interp.relocateNativePrivateData(o, v);
    jsthread.relocateNativePrivateData(o, v);
    vm.relocateNativePrivateData(o, v);
    if (engine_options.enable_wasm) wasm_api.relocateNativePrivateData(o, v);
}

/// Complete Object-cell rewrite in the same semantic layers as `traceObject`.
/// Weak pruning runs before the collector enters relocation, so the weak pass
/// only rewrites live targets (or already-cleared finalization targets).
pub fn relocateObject(o: *Object, v: anytype) void {
    relocateObjectProperties(o, v);
    relocateObjectRareStrong(o, v);
    relocateObjectWeakState(o, v);
    relocateObjectNativePrivateData(o, v);
    relocateObjectWasmState(o, v);
}

/// StringCell payloads contain bytes/ownership metadata but no managed edge.
pub fn relocateString(_: *StringCell, _: anytype) void {}

test "weak and finalization relocation never resolves dead targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var old_objects: [10]Object = undefined;
    var new_objects: [10]Object = undefined;

    var weak_ref = Object{ .behavior = .{ .is_weak_ref = true } };
    try weak_ref.setWeakRefTarget(allocator, &old_objects[0]);
    var weak_map = Object{ .is_weak = true, .is_map = true };
    try weak_map.weakEntrySet(
        allocator,
        @ptrCast(&old_objects[1]),
        Value.obj(&old_objects[2]),
    );
    try std.testing.expect(weak_map.collectionState().?.weak_index.count() > 0);

    var registry = Object{ .behavior = .{ .is_finalization_registry = true } };
    try registry.finRecordAppend(allocator, .{
        .target = @ptrCast(&old_objects[3]),
        .held = Value.obj(&old_objects[4]),
        .token = @ptrCast(&old_objects[5]),
    });
    try registry.finRecordAppend(allocator, .{
        .target = @ptrCast(&old_objects[6]),
        .held = Value.obj(&old_objects[7]),
        .token = @ptrCast(&old_objects[8]),
    });
    registry.coldState().?.finalization_callback = Value.obj(&old_objects[9]);

    const Liveness = struct {
        dead_target: *Object,
        dead_token: *Object,

        pub fn isLive(self: *const @This(), cell: ?*anyopaque) bool {
            const pointer = cell orelse return false;
            return pointer != @as(*anyopaque, @ptrCast(self.dead_target)) and
                pointer != @as(*anyopaque, @ptrCast(self.dead_token));
        }
    };
    const liveness = Liveness{
        .dead_target = &old_objects[6],
        .dead_token = &old_objects[8],
    };
    try std.testing.expect(pruneDeadWeakEntries(&registry, &liveness));
    const records = registry.coldState().?.finalization_records.?;
    try std.testing.expect(!records.list.items[0].ready);
    try std.testing.expect(records.list.items[1].ready);
    try std.testing.expectEqual(@as(?*anyopaque, null), records.list.items[1].target);
    try std.testing.expectEqual(@as(?*anyopaque, null), records.list.items[1].token);

    const Plan = struct {
        old_objects: *[10]Object,
        new_objects: *[10]Object,
        forbidden: *Object,
        resolved_forbidden: bool = false,

        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            if (old == @as(*anyopaque, @ptrCast(self.forbidden))) {
                self.resolved_forbidden = true;
                return @ptrCast(&self.new_objects[6]);
            }
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            return old;
        }
    };
    var plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .forbidden = &old_objects[6],
    };
    relocateObjectWeakState(&weak_ref, &plan);
    relocateObjectWeakState(&weak_map, &plan);
    relocateObjectWeakState(&registry, &plan);

    try std.testing.expectEqual(&new_objects[0], weak_ref.weakRefTarget().?);
    const weak_entry = weak_map.collectionState().?.weak_entries.items[0];
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_objects[1])), weak_entry.key.?);
    try std.testing.expectEqual(&new_objects[2], weak_entry.value.asObj());
    try std.testing.expectEqual(@as(usize, 1), weak_map.collectionState().?.weak_index.count());
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_objects[3])), records.list.items[0].target.?);
    try std.testing.expectEqual(&new_objects[4], records.list.items[0].held.asObj());
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_objects[5])), records.list.items[0].token.?);
    try std.testing.expectEqual(@as(?*anyopaque, null), records.list.items[1].target);
    try std.testing.expectEqual(&new_objects[7], records.list.items[1].held.asObj());
    try std.testing.expectEqual(@as(?*anyopaque, null), records.list.items[1].token);
    try std.testing.expectEqual(&new_objects[9], registry.finalizationCallback().asObj());
    try std.testing.expect(!plan.resolved_forbidden);
}

pub fn traceEnv(e: *Environment, v: anytype) void {
    // `vars`/`disposables`/`aliases` are mutated by binding writes. Concurrent
    // tracing arms the Context handshake before reaching here: pre-existing
    // private writes have drained and later writers take this same lock, so a
    // `put` rehash or append cannot tear iteration. A cached uncaptured block
    // Environment can replace its parent while a concurrent marker is active,
    // so every edge reset before reuse is read under the same lock.
    const concurrent = if (@hasDecl(@TypeOf(v.*), "concurrent")) v.concurrent() else false;
    if (concurrent) e.lockBindingsForTrace();
    if (e.activation) |*activation| {
        if (activation.frame.owner) |owner| markManaged(v, owner);
        if (activation.frame.mapped_arguments) |arguments| v.mark(arguments);
        for (activation.bindings) |binding|
            markValueInternal(v, "direct-eval VM activation binding", activation.frame.read(binding.slot));
    }
    if (e.direct_eval_forward_target) |target| markManaged(v, target);
    if (e.realm_global) |global| v.mark(global);
    var vit = e.vars.iterator();
    while (vit.next()) |entry| markValueVariable(v, entry.key_ptr.*, entry.value_ptr.*);
    for (e.disposables.items) |d| {
        markValue(v, d.value);
        markValue(v, d.method);
    }
    if (e.dispose_pending) |pending| markValue(v, pending);
    var ait = e.aliases.valueIterator();
    while (ait.next()) |a| markManaged(v, a.env);
    if (e.object_proto_intrinsic) |o| v.mark(o);
    if (e.realm_intrinsics) |intrinsics| {
        for (intrinsics.errors.constructors) |slot| if (slot) |o| v.mark(o);
        for (intrinsics.errors.prototypes) |slot| if (slot) |o| v.mark(o);
        if (intrinsics.array_constructor) |o| v.mark(o);
        if (intrinsics.array_prototype) |o| v.mark(o);
        for (intrinsics.named) |entry| {
            if (entry.object) |o| v.mark(o);
            if (entry.prototype) |o| v.mark(o);
        }
    }
    if (e.parent) |p| markManaged(v, p);
    if (e.with_object) |o| v.mark(o);
    if (e.class_outer_code_owner) |o| v.mark(o);
    if (concurrent) e.unlockBindingsForTrace();
}

/// Thread-local active relocation pass epoch populated by `Binding.relocateRoots`
/// and `Binding.relocateCell` from the per-`Binding` monotonic counter so
/// concurrent `Context`s never race and dedup stays active across both roots
/// and cell relocation (#131).
threadlocal var current_relocate_epoch: u64 = 0;

inline fn relocateImportMetaSlot(slot: *interp.ImportMetaSlot, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (slot.gc_relocate_epoch == epoch) return;
        slot.gc_relocate_epoch = epoch;
    }
    gc_relocation.rewriteAtomicOptionalSlot(v, Object, &slot.obj);
}

inline fn relocateThisCell(cell: *interp.ThisCell, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (cell.gc_relocate_epoch == epoch) return;
        cell.gc_relocate_epoch = epoch;
    }
    gc_relocation.rewriteAtomicValueSlot(v, &cell.value_bits);
}

/// Relocation is committed only while every mutator is stopped, so the
/// arena/backing-owned hash tables and disposable list are stable and must not
/// take `binding_lock` while their payload slots are rewritten.
pub fn relocateEnv(e: *Environment, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (e.gc_relocate_epoch == epoch) return;
        e.gc_relocate_epoch = epoch;
    }
    if (e.activation) |*activation| {
        if (activation.frame.owner) |owner| {
            relocateCapturedFrame(owner, v);
            gc_relocation.rewriteOptionalSlot(v, Object, &activation.frame.mapped_arguments);
            const owner_frame: *vm.Frame = @ptrCast(@alignCast(owner));
            // `relocateCapturedFrame` already rewrote `owner_frame.slots` for
            // all captured slots; when `activation.frame.slots` aliases
            // `owner_frame.slots`, also rewrite any uncaptured direct-eval
            // slots (guarded by `gc_relocate_uncaptured_epoch` so a live owning
            // `Exec` never double-relocates them).
            if (activation.frame.slots.ptr != owner_frame.slots.ptr) {
                for (activation.bindings) |binding| {
                    if (binding.slot < activation.frame.slots.len)
                        gc_relocation.rewriteValueSlot(v, &activation.frame.slots[binding.slot]);
                }
            } else if (epoch == 0 or owner_frame.gc_relocate_uncaptured_epoch != epoch) {
                if (epoch != 0) owner_frame.gc_relocate_uncaptured_epoch = epoch;
                if (owner_frame.capture_layout) |layout| {
                    for (layout.uncaptured_slots) |slot_index| {
                        if (slot_index < owner_frame.slots.len)
                            gc_relocation.rewriteValueSlot(v, &owner_frame.slots[slot_index]);
                    }
                }
            }
        } else {
            gc_relocation.rewriteOptionalSlot(v, Object, &activation.frame.mapped_arguments);
            for (activation.bindings) |binding| {
                if (binding.slot < activation.frame.slots.len)
                    gc_relocation.rewriteValueSlot(v, &activation.frame.slots[binding.slot]);
            }
        }
    }
    gc_relocation.rewriteOptionalSlot(v, Environment, &e.direct_eval_forward_target);
    gc_relocation.rewriteOptionalSlot(v, Object, &e.realm_global);
    var values = e.vars.valueIterator();
    while (values.next()) |slot| gc_relocation.rewriteValueSlot(v, slot);
    for (e.disposables.items) |*disposable| {
        gc_relocation.rewriteValueSlot(v, &disposable.value);
        gc_relocation.rewriteValueSlot(v, &disposable.method);
    }
    gc_relocation.rewriteOptionalValueSlot(v, &e.dispose_pending);
    var aliases = e.aliases.valueIterator();
    while (aliases.next()) |alias|
        gc_relocation.rewriteRequiredSlot(v, Environment, &alias.env);
    gc_relocation.rewriteOptionalSlot(v, Object, &e.object_proto_intrinsic);
    if (e.realm_intrinsics) |intrinsics| {
        for (&intrinsics.errors.constructors) |*slot| gc_relocation.rewriteOptionalSlot(v, Object, slot);
        for (&intrinsics.errors.prototypes) |*slot| gc_relocation.rewriteOptionalSlot(v, Object, slot);
        gc_relocation.rewriteOptionalSlot(v, Object, &intrinsics.array_constructor);
        gc_relocation.rewriteOptionalSlot(v, Object, &intrinsics.array_prototype);
        for (&intrinsics.named) |*entry| {
            gc_relocation.rewriteOptionalSlot(v, Object, &entry.object);
            gc_relocation.rewriteOptionalSlot(v, Object, &entry.prototype);
        }
    }
    gc_relocation.rewriteOptionalSlot(v, Environment, &e.parent);
    gc_relocation.rewriteOptionalSlot(v, Object, &e.with_object);
    gc_relocation.rewriteOptionalSlot(v, Object, &e.class_outer_code_owner);
}

test "realm error intrinsics trace and relocate every private identity" {
    const count = interp.ErrorIntrinsics.names.len;
    var old_objects: [count * 2]Object = undefined;
    var new_objects: [count * 2]Object = undefined;
    var intrinsics = interp.ErrorIntrinsics{};
    for (0..count) |index| {
        intrinsics.constructors[index] = &old_objects[index];
        intrinsics.prototypes[index] = &old_objects[count + index];
    }
    var realm_intrinsics = interp.RealmIntrinsics{ .errors = intrinsics };
    var environment = Environment{ .arena = std.testing.allocator, .realm_intrinsics = &realm_intrinsics };
    const Visitor = struct {
        old: *[count * 2]Object,
        new: *[count * 2]Object,
        seen: [count * 2]bool = @splat(false),
        pub fn concurrent(_: *@This()) bool {
            return false;
        }
        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected cell pointer"),
            };
            for (self.old, 0..) |*object, index|
                if (@intFromPtr(object) == @intFromPtr(cell)) {
                    self.seen[index] = true;
                };
        }
        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object))) return @ptrCast(&self.new[index]);
            return old;
        }
    };
    var visitor = Visitor{ .old = &old_objects, .new = &new_objects };
    traceEnv(&environment, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(seen);
    relocateEnv(&environment, &visitor);
    for (0..count) |index| {
        try std.testing.expectEqual(&new_objects[index], realm_intrinsics.errors.constructors[index].?);
        try std.testing.expectEqual(&new_objects[count + index], realm_intrinsics.errors.prototypes[index].?);
    }
}

test "constructor prototype realms trace and relocate all named identities" {
    const count = interp.RealmIntrinsics.names.len;
    var old_objects: [count * 2]Object = undefined;
    var new_objects: [count * 2]Object = undefined;
    var intrinsics = interp.RealmIntrinsics{};
    for (&intrinsics.named, 0..) |*entry, i|
        entry.* = .{ .object = &old_objects[i], .prototype = &old_objects[count + i] };
    var environment = Environment{ .arena = std.testing.allocator, .realm_intrinsics = &intrinsics };
    const Visitor = struct {
        old: *[count * 2]Object,
        new: *[count * 2]Object,
        seen: [count * 2]bool = @splat(false),
        pub fn concurrent(_: *@This()) bool {
            return false;
        }
        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected pointer"),
            };
            for (self.old, 0..) |*object, i| if (@intFromPtr(cell) == @intFromPtr(object)) {
                self.seen[i] = true;
            };
        }
        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, i| if (old == @as(*anyopaque, @ptrCast(object))) return @ptrCast(&self.new[i]);
            return old;
        }
    };
    var visitor = Visitor{ .old = &old_objects, .new = &new_objects };
    traceEnv(&environment, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(seen);
    relocateEnv(&environment, &visitor);
    for (intrinsics.named, 0..) |entry, i| {
        try std.testing.expectEqual(&new_objects[i], entry.object.?);
        try std.testing.expectEqual(&new_objects[count + i], entry.prototype.?);
    }
}

test "constructor prototype realms trace only managed native environments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var old = Environment{ .arena = arena.allocator(), .gc_managed = true };
    var replacement = Environment{ .arena = arena.allocator(), .gc_managed = true };
    var host_data: u8 = 0;
    var ctor = Object{ .native_ctor = true, .private_data = &host_data };
    try ctor.setNativeRealm(arena.allocator(), &old);
    const Visitor = struct {
        old: *Environment,
        new: *Environment,
        marked: bool = false,
        pub fn concurrent(_: *@This()) bool {
            return false;
        }
        pub fn markWeak(_: *@This(), _: *?*anyopaque) void {}
        pub fn markWeakAtomic(_: *@This(), _: *std.atomic.Value(?*anyopaque)) void {}
        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected pointer"),
            };
            if (@intFromPtr(cell) == @intFromPtr(self.old)) self.marked = true;
        }
        pub fn resolve(self: *@This(), cell: *anyopaque) *anyopaque {
            return if (cell == @as(*anyopaque, @ptrCast(self.old))) @ptrCast(self.new) else cell;
        }
    };
    var visitor = Visitor{ .old = &old, .new = &replacement };
    traceObject(&ctor, &visitor);
    try std.testing.expect(visitor.marked);
    relocateObjectRareStrong(&ctor, &visitor);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&replacement)), ctor.nativeRealm().?);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&host_data)), ctor.private_data.?);
    ctor.coldState().?.native_realm.store(&old, .release);
    ctor.private_data = &old;
    relocateObjectRareStrong(&ctor, &visitor);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&replacement)), ctor.private_data.?);
    old.gc_managed = false;
    ctor.coldState().?.native_realm.store(&old, .release);
    visitor.marked = false;
    traceObject(&ctor, &visitor);
    relocateObjectRareStrong(&ctor, &visitor);
    try std.testing.expect(!visitor.marked);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&old)), ctor.nativeRealm().?);
}

test "realm array intrinsics trace and relocate both private identities" {
    var old_objects: [2]Object = .{ .{}, .{} };
    var new_objects: [2]Object = .{ .{}, .{} };
    var intrinsics = interp.RealmIntrinsics{
        .array_constructor = &old_objects[0],
        .array_prototype = &old_objects[1],
    };
    var environment = Environment{ .arena = std.testing.allocator, .realm_intrinsics = &intrinsics };
    const Visitor = struct {
        old: *[2]Object,
        new: *[2]Object,
        seen: [2]bool = .{ false, false },
        pub fn concurrent(_: *@This()) bool {
            return false;
        }
        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected cell pointer"),
            };
            for (self.old, 0..) |*object, index|
                if (@intFromPtr(object) == @intFromPtr(cell)) {
                    self.seen[index] = true;
                };
        }
        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object))) return @ptrCast(&self.new[index]);
            return old;
        }
    };
    var visitor = Visitor{ .old = &old_objects, .new = &new_objects };
    traceEnv(&environment, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(seen);
    relocateEnv(&environment, &visitor);
    try std.testing.expectEqual(&new_objects[0], intrinsics.array_constructor.?);
    try std.testing.expectEqual(&new_objects[1], intrinsics.array_prototype.?);
}

test "Environment relocation rewrites every managed binding slot" {
    var old_objects: [7]Object = undefined;
    var new_objects: [7]Object = undefined;
    var old_environments = [_]Environment{
        .{ .arena = std.testing.allocator, .gc_managed = true },
        .{ .arena = std.testing.allocator, .gc_managed = true },
    };
    var new_environments = [_]Environment{
        .{ .arena = std.testing.allocator, .gc_managed = true },
        .{ .arena = std.testing.allocator, .gc_managed = true },
    };
    var environment = Environment{
        .arena = std.testing.allocator,
        .bindings_allocator = std.testing.allocator,
        .realm_global = &old_objects[6],
        .dispose_pending = Value.obj(&old_objects[3]),
        .object_proto_intrinsic = &old_objects[4],
        .parent = &old_environments[0],
        .with_object = &old_objects[5],
    };
    defer environment.finalizeOwnedBindingStorage();
    try environment.put("binding", Value.obj(&old_objects[0]));
    const binding_context = environment.bindingHashContext().?;
    try std.testing.expectEqual(&old_objects[0], environment.vars.get(binding_context, "binding").?.asObj());
    try environment.disposables.append(std.testing.allocator, .{
        .value = Value.obj(&old_objects[1]),
        .method = Value.obj(&old_objects[2]),
        .is_async = true,
    });
    try environment.putAlias("imported", &old_environments[1], "exported");
    environment.direct_eval_forward_target = &old_environments[1];
    environment.gc_managed = true;

    const Plan = struct {
        old_objects: *[7]Object,
        new_objects: *[7]Object,
        old_environments: *[2]Environment,
        new_environments: *[2]Environment,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            for (self.old_environments, 0..) |*candidate, index|
                if (old == @as(*anyopaque, @ptrCast(candidate)))
                    return @ptrCast(&self.new_environments[index]);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_environments = &old_environments,
        .new_environments = &new_environments,
    };
    relocateEnv(&environment, &plan);

    try std.testing.expectEqual(binding_context.seed, environment.bindingHashContext().?.seed);
    try std.testing.expectEqual(&new_objects[0], environment.vars.get(binding_context, "binding").?.asObj());
    try std.testing.expectEqual(&new_objects[1], environment.disposables.items[0].value.asObj());
    try std.testing.expectEqual(&new_objects[2], environment.disposables.items[0].method.asObj());
    try std.testing.expect(environment.disposables.items[0].is_async);
    try std.testing.expectEqual(&new_objects[3], environment.dispose_pending.?.asObj());
    try std.testing.expectEqual(&new_objects[4], environment.object_proto_intrinsic.?);
    try std.testing.expectEqual(&new_environments[1], environment.direct_eval_forward_target.?);
    try std.testing.expectEqual(&new_environments[0], environment.parent.?);
    const alias = environment.aliases.get(environment.bindingHashContext(), "imported").?;
    try std.testing.expectEqual(&new_environments[1], alias.env);
    try std.testing.expectEqualStrings("exported", alias.name);
    try std.testing.expectEqual(&new_objects[5], environment.with_object.?);
    try std.testing.expectEqual(&new_objects[6], environment.realm_global.?);
}

test "Environment relocation rewrites live direct eval activation slots" {
    var old_object: Object = undefined;
    var new_object: Object = undefined;
    var slots = [_]Value{Value.obj(&old_object)};
    var escaped: std.atomic.Value(bool) = .init(true);
    var slot_lock: std.atomic.Mutex = .unlocked;
    const bindings = [_]bytecode.DirectEvalBinding{.{
        .name = "live",
        .slot = 0,
        .lexical = false,
        .immutable = false,
        .tdz_checked = false,
        .mapped_parameter = false,
    }};
    var environment = Environment{
        .arena = std.testing.allocator,
        .gc_managed = true,
        .activation = .{
            .frame = .{
                .slots = &slots,
                .mapped_arguments = null,
                .mapped_parameter_indices = &.{},
                .escaped = &escaped,
                .slot_lock = &slot_lock,
            },
            .bindings = &bindings,
        },
    };

    const Plan = struct {
        old: *Object,
        new: *Object,

        pub fn resolve(self: *const @This(), candidate: *anyopaque) *anyopaque {
            if (candidate == @as(*anyopaque, @ptrCast(self.old))) return @ptrCast(self.new);
            return candidate;
        }
    };
    const plan = Plan{ .old = &old_object, .new = &new_object };
    relocateEnv(&environment, &plan);

    try std.testing.expectEqual(&new_object, slots[0].asObj());
    try std.testing.expectEqual(&new_object, environment.get("live").?.asObj());
}

fn finalizeEnv(e: *Environment) void {
    e.finalizeOwnedBindingStorage();
}

fn finalizeObjectBacking(o: *Object, a: std.mem.Allocator) usize {
    var released: usize = 0;
    const storage = o.storageState().?;
    const flags = storage.loadBackingFlags();

    if (flags.slots) {
        if (o.slotsState()) |state| {
            state.list.deinit(a);
            a.destroy(state);
            storage.slots.store(null, .release);
        }
        released += 1;
    }
    if (flags.elements) {
        o.elementsState().?.list.deinit(a);
        o.elementsState().?.list = .empty;
        released += 1;
    }
    if (flags.elements_state) {
        a.destroy(o.elementsState().?);
        storage.elements.store(null, .release);
        released += 1;
    }
    if (flags.accessors) {
        if (o.accessorsMap()) |acc| {
            var it = acc.keyIterator();
            while (it.next()) |key| a.free(key.*);
            acc.deinit(a);
            a.destroy(acc);
            o.coldState().?.accessors.store(null, .monotonic);
        }
        released += 1;
    }
    // `private_brands` and `private_elements` reuse the "accessors" backing
    // (see Object.addPrivateBrand / putPrivateElementUnlocked) with owned key
    // copies so branded instances stay valid after a class code arena dies.
    if (o.privateBrands()) |pb| {
        var it = pb.keyIterator();
        while (it.next()) |key| a.free(key.*);
        pb.deinit(a);
        a.destroy(pb);
        o.clearPrivateBrands();
    }
    if (o.privateElements()) |pe| {
        var it = pe.keyIterator();
        while (it.next()) |key| a.free(key.*);
        pe.deinit(a);
        a.destroy(pe);
        o.clearPrivateElements();
    }
    if (flags.key_order) {
        if (o.keyOrder()) |ord| {
            for (ord.items) |entry| if (entry.owned) a.free(entry.key);
            ord.deinit(a);
            a.destroy(ord);
            o.coldState().?.key_order.store(null, .monotonic);
        }
        released += 1;
    }
    if (flags.attrs) {
        // A shared preset (`adoptSharedFunctionAttrs`) is process-owned.
        if (o.attrsMap()) |attrs| if (!attrs.isShared()) {
            var it = attrs.keyIterator();
            while (it.next()) |key| a.free(key.*);
            attrs.deinit(a);
            a.destroy(attrs);
            o.coldState().?.attrs = null;
        };
        released += 1;
    }
    if (flags.holes) {
        if (o.holesMap()) |holes| {
            holes.index.deinit(a);
            a.destroy(holes);
            o.clearHolesMap();
        }
        released += 1;
    }
    if (flags.weak_entries) {
        if (o.collectionState()) |collection| {
            collection.weak_entries.deinit(a);
            collection.weak_entries = .empty;
            collection.weak_index.deinit(a);
            collection.weak_index = .empty;
        }
        released += 1;
    }
    if (flags.coll_index) {
        if (o.collectionState()) |collection| {
            collection.coll_index.deinit(a);
            collection.coll_index = .empty;
            collection.coll_next.deinit(a);
            collection.coll_next = .empty;
            collection.coll_serials.deinit(a);
            collection.coll_serials = .empty;
        }
        released += 1;
    }
    if (flags.collection_state) {
        const cold = o.coldState().?;
        if (cold.collection_state.swap(null, .acq_rel)) |collection| {
            a.destroy(collection);
        }
        released += 1;
    }
    if (flags.finalization_records) {
        if (o.coldState().?.finalization_records) |records| {
            records.list.deinit(a);
            a.destroy(records);
            o.coldState().?.finalization_records = null;
        }
        released += 1;
    }
    if (flags.typed_array) {
        if (o.typedArray()) |ta| {
            a.destroy(ta);
            o.clearTypedArray();
        }
        released += 1;
    }
    if (flags.data_view) {
        if (o.dataView()) |dv| {
            a.destroy(dv);
            o.clearDataView();
        }
        released += 1;
    }
    if (flags.temporal) {
        if (o.temporalData()) |t| {
            a.destroy(t);
            o.clearTemporalData();
        }
        released += 1;
    }
    if (flags.intl_locale) {
        if (o.intlLocaleData()) |data| {
            a.destroy(data);
            o.clearIntlLocaleData();
        }
        released += 1;
    }
    if (flags.intl_number_format) {
        if (o.intlNumberFormatData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlNumberFormatData();
        }
        released += 1;
    }
    if (flags.intl_date_time_format) {
        if (o.intlDateTimeFormatData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlDateTimeFormatData();
        }
        released += 1;
    }
    if (flags.intl_collator) {
        if (o.intlCollatorData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlCollatorData();
        }
        released += 1;
    }
    if (flags.intl_display_names) {
        if (o.intlDisplayNamesData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlDisplayNamesData();
        }
        released += 1;
    }
    if (flags.intl_relative_time_format) {
        if (o.intlRelativeTimeFormatData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlRelativeTimeFormatData();
        }
        released += 1;
    }
    if (flags.intl_list_format) {
        if (o.intlListFormatData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlListFormatData();
        }
        released += 1;
    }
    if (flags.intl_segmenter) {
        if (o.intlSegmenterData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlSegmenterData();
        }
        released += 1;
    }
    if (flags.intl_plural_rules) {
        if (o.intlPluralRulesData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlPluralRulesData();
        }
        released += 1;
    }
    if (flags.intl_duration_format) {
        if (o.intlDurationFormatData()) |data| {
            data.deinit(a);
            a.destroy(data);
            o.clearIntlDurationFormatData();
        }
        released += 1;
    }
    if (flags.arg_map_names) {
        const cold = o.coldState().?;
        if (cold.arg_map_names_owned_strings) {
            for (cold.arg_map_names) |nm| if (nm.len != 0) a.free(nm);
            cold.arg_map_names_owned_strings = false;
        }
        a.free(cold.arg_map_names);
        cold.arg_map_names = &.{};
        released += 1;
    }
    if (flags.arg_map_values) {
        a.free(o.coldState().?.arg_map_values);
        o.coldState().?.arg_map_values = &.{};
        released += 1;
    }
    if (flags.arg_map_severed) {
        a.free(o.coldState().?.arg_map_severed);
        o.coldState().?.arg_map_severed = &.{};
        released += 1;
    }
    if (flags.cold) {
        const cold = o.coldState().?;
        if (cold.hasRare(.regex) and cold.rare.regex.owned) {
            if (cold.rare.regex.source.len > 0) a.free(cold.rare.regex.source);
            if (cold.rare.regex.flags.len > 0) a.free(cold.rare.regex.flags);
            cold.rare.regex = .{};
        }
        if (o.is_symbol and cold.hasRare(.primitive) and cold.rare.primitive.symbol.description_owned) {
            // A zero-length description is still a distinct allocation-free
            // slice; `free` of an empty slice is a no-op.
            if (cold.rare.primitive.symbol.description.get()) |description| a.free(description);
            cold.rare.primitive.symbol.description = .{};
            cold.rare.primitive.symbol.description_owned = false;
        }
        if (o.is_bigint and cold.hasRare(.primitive) and cold.rare.primitive.bigint.text_owned) {
            if (cold.rare.primitive.bigint.text.get()) |text| a.free(text);
            cold.rare.primitive.bigint.text = .{};
            cold.rare.primitive.bigint.text_owned = false;
        }
        if (cold.hasRare(.error_state)) {
            if (cold.rare.error_state.name_owned) {
                if (cold.rare.error_state.name.len != 0) a.free(cold.rare.error_state.name);
                cold.rare.error_state.name = "";
                cold.rare.error_state.name_owned = false;
            }
            if (cold.rare.error_state.retired) |retired| {
                cold.rare.error_state.retired = null;
                var retired_name = retired.names;
                while (retired_name) |node| {
                    const next = node.next;
                    if (node.bytes.len != 0) a.free(node.bytes);
                    a.destroy(node);
                    retired_name = next;
                }
                var retired_stack = retired.stacks;
                while (retired_stack) |stack| {
                    const next = stack.retired_next;
                    if (stack.text_storage.len != 0) a.free(stack.text_storage);
                    if (stack.frames.len != 0) a.free(stack.frames);
                    a.destroy(stack);
                    retired_stack = next;
                }
                a.destroy(retired);
            }
            if (cold.rare.error_state.stack_owned) {
                if (cold.rare.error_state.stack) |stack| {
                    if (stack.text_storage.len != 0) a.free(stack.text_storage);
                    if (stack.frames.len != 0) a.free(stack.frames);
                    a.destroy(stack);
                }
                cold.rare.error_state.stack = null;
                cold.rare.error_state.stack_owned = false;
            }
        }
        a.destroy(cold);
        storage.cold.store(null, .release);
        released += 1;
    }

    if (flags.storage_state) {
        o.storage.store(null, .release);
        storage.owner_allocator.destroy(storage);
        released += 1;
    }
    return released;
}

/// The visitor's stamp for the current stop-the-world minor trace, or zero
/// whenever containers must be traced on every visit.
inline fn minorTraceEpoch(v: anytype) u64 {
    if (comptime !@hasDecl(@TypeOf(v.*), "minorTraceEpoch")) return 0;
    return v.minorTraceEpoch();
}

/// Frames and constant pools reached through Functions are shared: every
/// closure of an activation walks the same frame chain (a bundle's top-level
/// frame holds thousands of slots), and every closure of a template traces the
/// same constant pools. Visiting each once per minor trace attempt keeps a
/// minor proportional to the distinct containers rather than to closures times
/// container size. The graph cannot change during a stop-the-world minor and
/// marking is idempotent, so a later visit within the attempt marks nothing new.
///
/// A skipped visit must still report what the first one found, though: a
/// Function is an owner-barriered kind, and zig-gc keeps an old one carded only
/// while its trace observes an edge to a cell that stays young
/// (`Visitor.young_edge`). The stamp therefore packs the attempt's epoch with
/// that observation in its low bit. Epochs come from one process-wide counter,
/// so a stamp left by another heap's attempt never matches.
inline fn minorTraceStamp(stamp: *const u64, epoch: u64) ?bool {
    // Atomic only because a chunk can be shared by heaps collecting on other
    // threads.
    const current = @atomicLoad(u64, stamp, .monotonic);
    if (current >> 1 != epoch) return null;
    return current & 1 != 0;
}

inline fn storeMinorTraceStamp(stamp: *u64, epoch: u64, young: bool) void {
    @atomicStore(u64, stamp, (epoch << 1) | @intFromBool(young), .monotonic);
}

inline fn visitorYoungEdge(v: anytype) bool {
    if (comptime !@hasField(@TypeOf(v.*), "young_edge")) return false;
    return v.young_edge;
}

inline fn setVisitorYoungEdge(v: anytype, young: bool) void {
    if (comptime !@hasField(@TypeOf(v.*), "young_edge")) return;
    v.young_edge = young;
}

/// Bytecode storage is arena-owned, but constants emitted through `Value.strAlloc`
/// and object-valued constants still belong to the managed heap. Nested function
/// templates are not cells yet, so their chunks must be reached through the
/// owning chunk as well.
pub fn traceChunk(chunk: *const bytecode.Chunk, v: anytype) void {
    const stamp: *u64 = @constCast(&chunk.gc_minor_trace_epoch);
    const epoch = minorTraceEpoch(v);
    if (epoch == 0) {
        for (chunk.consts.items) |constant| markValue(v, constant);
        for (chunk.fns.items) |template|
            if (@import("compiler.zig").templateSnapshot(template).chunk) |nested| traceChunk(nested, v);
        return;
    }
    if (minorTraceStamp(stamp, epoch)) |young| {
        if (young) setVisitorYoungEdge(v, true);
        return;
    }
    const outer_young = visitorYoungEdge(v);
    // Claim pessimistically; the observation replaces it once traced.
    storeMinorTraceStamp(stamp, epoch, true);
    setVisitorYoungEdge(v, false);
    for (chunk.consts.items) |constant| markValue(v, constant);
    for (chunk.fns.items) |template|
        if (@import("compiler.zig").templateSnapshot(template).chunk) |nested| traceChunk(nested, v);
    const young = visitorYoungEdge(v);
    storeMinorTraceStamp(stamp, epoch, young);
    setVisitorYoungEdge(v, outer_young or young);
}

pub fn relocateChunk(chunk: *bytecode.Chunk, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (chunk.gc_relocate_epoch == epoch) return;
        chunk.gc_relocate_epoch = epoch;
    }
    for (chunk.consts.items) |*constant|
        gc_relocation.rewriteValueSlot(v, constant);
    for (chunk.fns.items) |template|
        if (@import("compiler.zig").templateSnapshot(template).chunk) |nested| relocateChunk(nested, v);
}

/// A VM closure keeps its lexical bindings in the defining activation's
/// address-pinned `Frame`, not in the Function cell itself. The frame may
/// outlive that activation and can be shared by several closures, so its slots
/// are a precise Function edge and concurrent tracing must serialize with
/// `load_upval` / `store_upval` through the frame slot lock.
fn traceCapturedFrame(raw: ?*anyopaque, v: anytype) void {
    const first: *vm.Frame = if (raw) |pointer| @ptrCast(@alignCast(pointer)) else return;
    const lock_slots = if (comptime @hasDecl(@TypeOf(v.*), "concurrent")) v.concurrent() else false;
    var retained: ?*vm.Frame = first;
    while (retained) |current| : (retained = current.parent) markManaged(v, current);
    const epoch = minorTraceEpoch(v);
    if (epoch == 0) {
        var frame: ?*vm.Frame = first;
        while (frame) |current| : (frame = current.parent) {
            current.gc_function_traced.store(true, .monotonic);
            if (!frameTracesItself(current, lock_slots)) traceCapturedFrameContents(current, v, lock_slots);
        }
        return;
    }
    // First pass: trace each unclaimed frame, leaving its own young-edge
    // observation in its stamp. A claimed frame's whole parent chain was walked
    // by the visit that claimed it, and its stamp already holds the answer for
    // that chain, so the walk stops there.
    const outer_young = visitorYoungEdge(v);
    var stop: ?*vm.Frame = null;
    var tail_young = false;
    var young_frames: usize = 0;
    var frame: ?*vm.Frame = first;
    while (frame) |current| : (frame = current.parent) {
        if (minorTraceStamp(&current.gc_minor_trace_epoch, epoch)) |young| {
            stop = current;
            tail_young = young;
            break;
        }
        current.gc_function_traced.store(true, .monotonic);
        setVisitorYoungEdge(v, false);
        traceCapturedFrameContents(current, v, lock_slots);
        const own_young = visitorYoungEdge(v);
        if (own_young) young_frames += 1;
        storeMinorTraceStamp(&current.gc_minor_trace_epoch, epoch, own_young);
    }
    // Second pass: replace each frame's own observation with its chain's, so
    // a closure that later reaches any of them inherits the full answer.
    var remaining = young_frames;
    frame = first;
    while (frame) |current| : (frame = current.parent) {
        if (current == stop) break;
        const own_young = minorTraceStamp(&current.gc_minor_trace_epoch, epoch).?;
        storeMinorTraceStamp(&current.gc_minor_trace_epoch, epoch, remaining > 0 or tail_young);
        if (own_young) remaining -= 1;
    }
    setVisitorYoungEdge(v, outer_young or young_frames > 0 or tail_young);
}

/// Whether marking `frame` is enough for what it holds to be marked too, by
/// `traceFrame`, once in a full cycle. Every closure of an activation reaches
/// the same chain, so visiting the slots from each of them costs the closures
/// of a module times its variables. A frame the collector does not own has
/// nobody else to visit it, and `traceFrame` leaves a private one alone while
/// other threads run.
inline fn frameTracesItself(frame: *const vm.Frame, concurrent: bool) bool {
    return frame.gc_managed and (!concurrent or frame.escaped.load(.acquire));
}

fn traceCapturedFrameContents(current: *vm.Frame, v: anytype, lock_slots: bool) void {
    if (current.closure_environment) |environment| markManaged(v, environment);
    if (current.direct_eval_environment.load(.acquire)) |environment| markManaged(v, environment);
    if (current.direct_eval_parameter_environment.load(.acquire)) |environment| markManaged(v, environment);
    traceFrameMappedParameters(current, v);
    const held = current.lockSlots(lock_slots);
    var slots = current.liveSlots(false);
    while (slots.next()) |slot| markValueInternal(v, "captured VM frame slot", slot.*);
    current.unlockSlots(held);
}

/// Stores through upvalues and eval views use the managed Frame as their
/// exact owner. Legacy arena/fixture frames retain the traced-capturer target
/// barrier because they have no collector-owned header.
pub inline fn barrierFrameStore(frame: *vm.Frame, stored: Value) void {
    if (frame.gc_managed) {
        barrierValueFromManaged(frame, stored);
    } else if (frame.gc_function_traced.load(.monotonic)) barrierValue(stored);
}

/// Active frame roots cover ordinary local/native stores. Before an escaped
/// frame loses that publication, transfer every retained edge to its cell's
/// owner barrier, including old-to-young edges created while it was active.
pub fn barrierReleasedFrame(frame: *vm.Frame) void {
    if (!frame.escaped.load(.acquire)) return;
    if (!frame.gc_managed and !frame.gc_function_traced.load(.monotonic)) return;
    const owner: ?*anyopaque = if (frame.gc_managed) @ptrCast(frame) else null;
    if (frame.parent) |parent| if (parent.gc_managed) barrierCellFrom(owner, parent);
    if (frame.closure_environment) |environment| if (environment.gc_managed) barrierCellFrom(owner, environment);
    if (frame.direct_eval_environment.load(.acquire)) |environment| if (environment.gc_managed) barrierCellFrom(owner, environment);
    if (frame.direct_eval_parameter_environment.load(.acquire)) |environment| if (environment.gc_managed) barrierCellFrom(owner, environment);
    if (frame.mapped_arguments) |arguments| barrierCellFrom(owner, arguments);
    const parallel = bytecode.ic_seqlock_enabled.load(.monotonic);
    var slots = frame.liveSlots(false);
    while (slots.next()) |slot| {
        const held = frame.lockSlots(parallel);
        const stored = slot.*;
        frame.unlockSlots(held);
        barrierValueFrom(owner, stored);
    }
}

/// Private frames are reachable only through their owner's published Exec or
/// cleared activation pool. Those roots scan live children at each safepoint;
/// a marker must not independently read lock-free local/native writes or pool
/// resets. Escape is monotonic release-publication of immutable frame metadata.
/// Escaped slots then use the same lock as upvalue and eval-view stores.
fn traceFrame(frame: *vm.Frame, visitor: anytype) void {
    if (visitor.concurrent() and !frame.escaped.load(.acquire)) return;
    if (frame.parent) |parent| markManaged(visitor, parent);
    traceCapturedFrameContents(frame, visitor, visitor.concurrent());
}

/// Owner barrier for a Function field written after creation.
pub inline fn barrierFunctionEdge(function: *interp.Function, cell: ?*value.Object) void {
    barrierCellFrom(@ptrCast(functionCell(function)), if (cell) |object| @ptrCast(object) else null);
}

/// Owner barrier for an Environment edge written onto a Function after creation.
pub inline fn barrierFunctionEnvEdge(function: *interp.Function, env: ?*Environment) void {
    barrierCellFrom(@ptrCast(functionCell(function)), if (env) |e| if (e.gc_managed) @ptrCast(e) else null else null);
}

/// Have the next minor cycle trace `function` if it is already old, for
/// edges added through containers it owns (a freshly compiled chunk).
pub inline fn rememberFunction(function: *interp.Function) void {
    barrierWeak(@ptrCast(functionCell(function)));
}

/// Barrier every GC-managed constant inside a freshly compiled chunk (and any
/// nested compiled chunks) so minor GC traces and promotes them even when the
/// shared FnTemplate is attached to an already-tenured enclosing function and
/// the triggering ephemeral closure does not survive until the next cycle.
pub fn barrierChunkConstants(chunk: *const bytecode.Chunk) void {
    for (chunk.consts.items) |constant| barrierValue(constant);
    for (chunk.fns.items) |template|
        if (@import("compiler.zig").templateSnapshot(template).chunk) |nested|
            barrierChunkConstants(nested);
}

/// Code attached to a function that may already be old: one that was collected
/// around while its body compiled.
pub fn rememberFunctionCode(function: *interp.Function, chunk: *const bytecode.Chunk) void {
    rememberFunction(function);
    barrierChunkConstants(chunk);
}

pub fn barrierChunkConstantsFrom(owner: *Object, chunk: *const bytecode.Chunk) void {
    for (chunk.consts.items) |constant| barrierValueFrom(owner, constant);
    for (chunk.fns.items) |template|
        if (@import("compiler.zig").templateSnapshot(template).chunk) |nested|
            barrierChunkConstantsFrom(owner, nested);
}

/// Relocation runs after every realm mutator has parked, so the same captured
/// frame chain is stable and must be rewritten without taking mutator locks.
/// Uses two per-frame epochs (`gc_relocate_epoch` for shared/captured fields
/// and `gc_relocate_uncaptured_epoch` for owner-only uncaptured slots) so
/// captured-view and owning-Exec visits in any order rewrite every slot once (#135).
fn relocateFrameChain(head: ?*vm.Frame, owner_exec: ?*const vm.Exec, v: anytype) void {
    const epoch = current_relocate_epoch;
    var frame = head;
    while (frame) |current| : (frame = current.parent) {
        const owns_frame = if (owner_exec) |exec| exec.ownsFrame(current) else false;
        const need_common = epoch == 0 or current.gc_relocate_epoch != epoch;
        const need_uncaptured = owns_frame and (epoch == 0 or current.gc_relocate_uncaptured_epoch != epoch);
        if (!need_common and !need_uncaptured) {
            // Parents may still have unvisited uncaptured slots when `owner_exec != null`.
            if (owner_exec == null) break;
            continue;
        }
        if (need_common) {
            if (epoch != 0) current.gc_relocate_epoch = epoch;
            gc_relocation.rewriteOptionalSlot(v, Environment, &current.closure_environment);
            gc_relocation.rewriteAtomicOptionalSlot(v, Environment, &current.direct_eval_environment);
            gc_relocation.rewriteAtomicOptionalSlot(v, Environment, &current.direct_eval_parameter_environment);
            if (current.closure_environment) |env| if (!env.gc_managed) relocateEnv(env, v);
            if (current.direct_eval_environment.load(.acquire)) |env| if (!env.gc_managed) relocateEnv(env, v);
            if (current.direct_eval_parameter_environment.load(.acquire)) |env| if (!env.gc_managed) relocateEnv(env, v);
            relocateFrameMappedParameters(current, v);
            var captured_slots = current.liveSlots(false);
            while (captured_slots.next()) |slot| gc_relocation.rewriteValueSlot(v, slot);
        }
        if (need_uncaptured) {
            if (epoch != 0) current.gc_relocate_uncaptured_epoch = epoch;
            if (current.capture_layout) |layout| {
                for (layout.uncaptured_slots) |slot_index| {
                    if (slot_index < current.slots.len)
                        gc_relocation.rewriteValueSlot(v, &current.slots[slot_index]);
                }
            }
        }
    }
}

fn relocateCapturedFrame(raw: ?*anyopaque, v: anytype) void {
    const frame: ?*vm.Frame = if (raw) |pointer| @ptrCast(@alignCast(pointer)) else null;
    relocateFrameChain(frame, null, v);
}

/// The arguments object owns every unsevered cell edge. A live frame marks all
/// of its mapped cells as well: that overlap closes the concurrent hand-off race
/// where severing could otherwise happen between the frame and object scans.
/// World-stopped relocation below can use the exact severed complement.
fn traceFrameMappedParameters(frame: *vm.Frame, v: anytype) void {
    const arguments = frame.mapped_arguments orelse return;
    v.mark(arguments);
    const cold = arguments.coldState() orelse return;
    for (frame.mapped_parameter_indices) |argument_index| {
        if (argument_index == std.math.maxInt(u32)) continue;
        const index: usize = @intCast(argument_index);
        if (index >= cold.arg_map_values.len) continue;
        markValueInternal(v, "live VM parameter cell", .{ .bits = cold.arg_map_values[index].load(.acquire) });
    }
}

fn relocateFrameMappedParameters(frame: *vm.Frame, v: anytype) void {
    gc_relocation.rewriteOptionalSlot(v, Object, &frame.mapped_arguments);
    const arguments = frame.mapped_arguments orelse return;
    const cold = arguments.coldState() orelse return;
    for (frame.mapped_parameter_indices) |argument_index| {
        if (argument_index == std.math.maxInt(u32)) continue;
        const index: usize = @intCast(argument_index);
        if (index >= cold.arg_map_values.len or index >= cold.arg_map_severed.len) continue;
        if (!cold.arg_map_severed[index].load(.acquire)) continue;
        gc_relocation.rewriteAtomicValueSlot(v, &cold.arg_map_values[index]);
    }
}

pub fn traceFunction(f: *interp.Function, v: anytype) void {
    markManaged(v, f.closure);
    if (f.fallback_closure.load(.acquire)) |fallback| markManaged(v, fallback);
    v.mark(f.realm_global);
    v.mark(f.home_object);
    v.mark(f.super_ctor);
    v.mark(f.derived_constructor);
    if (f.class_env) |ce| markManaged(v, ce);
    v.mark(f.code_owner);
    v.mark(f.obj);
    if (f.import_meta_slot) |slot| if (slot.load()) |o| v.mark(o);
    markValue(v, f.arrow_this);
    markValue(v, f.arrow_new_target);
    markValue(v, f.name_owner);
    if (f.this_cell) |cell| markValue(v, cell.value());
    for (f.with_stack) |object| v.mark(object);
    traceCapturedFrame(f.frame, v);
    if (f.compiledChunk()) |chunk| traceChunk(chunk, v);
    if (f.generatorChunk()) |chunk| traceChunk(chunk, v);
    if (f.asyncChunk()) |chunk| traceChunk(chunk, v);
    // `params`/`body`/`source` and the chunk containers are arena/AST-owned;
    // only the managed Values held by chunk constant pools need tracing.
}

/// Rewrite the same complete Function edge set that `traceFunction` marks.
/// The Function cell moves; its import-meta slot, shared this cell, and
/// with-stack storage are arena-owned containers with managed payloads.
pub fn relocateFunction(f: *interp.Function, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (f.gc_relocate_epoch == epoch) return;
        f.gc_relocate_epoch = epoch;
    }
    gc_relocation.rewriteRequiredSlot(v, Environment, &f.closure);
    gc_relocation.rewriteAtomicOptionalSlot(v, Environment, &f.fallback_closure);
    gc_relocation.rewriteOptionalSlot(v, Object, &f.realm_global);
    gc_relocation.rewriteOptionalSlot(v, Object, &f.home_object);
    gc_relocation.rewriteOptionalSlot(v, Object, &f.super_ctor);
    gc_relocation.rewriteOptionalSlot(v, Object, &f.derived_constructor);
    gc_relocation.rewriteOptionalSlot(v, Environment, &f.class_env);
    gc_relocation.rewriteOptionalSlot(v, Object, &f.code_owner);
    gc_relocation.rewriteOptionalSlot(v, Object, &f.obj);
    if (f.import_meta_slot) |slot| relocateImportMetaSlot(slot, v);
    gc_relocation.rewriteValueSlot(v, &f.arrow_this);
    gc_relocation.rewriteValueSlot(v, &f.arrow_new_target);
    gc_relocation.rewriteValueSlot(v, &f.name_owner);
    if (f.this_cell) |cell| relocateThisCell(cell, v);
    for (f.with_stack) |*object|
        gc_relocation.rewriteRequiredSlot(v, Object, object);
    relocateCapturedFrame(f.frame, v);
    if (f.compiledChunk()) |chunk| relocateChunk(chunk, v);
    if (f.generatorChunk()) |chunk| relocateChunk(chunk, v);
    if (f.asyncChunk()) |chunk| relocateChunk(chunk, v);
}

test "lexical slot lifetimes: active owners and captured views trace and relocate matching edges" {
    var old_objects: [3]Object = undefined;
    var new_objects: [3]Object = undefined;
    var slots: [3]Value = undefined;
    var owner_chunk = bytecode.Chunk.init(std.testing.allocator);
    owner_chunk.frame_capture_layout.uncaptured_slots = &.{1};
    var other_chunk = bytecode.Chunk.init(std.testing.allocator);
    var frame = vm.Frame{ .slots = &slots, .parent = null, .capture_layout = &owner_chunk.frame_capture_layout };
    const Visitor = struct {
        objects: *[3]Object,
        seen: [3]bool = @splat(false),

        fn concurrent(_: *const @This()) bool {
            return false;
        }
        fn mark(self: *@This(), maybe_cell: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe_cell))) {
                .optional => maybe_cell orelse return,
                .pointer => maybe_cell,
                else => @compileError("expected pointer"),
            };
            for (self.objects, 0..) |*object, index|
                if (@intFromPtr(cell) == @intFromPtr(object)) {
                    self.seen[index] = true;
                };
        }
    };
    const Plan = struct {
        old: *[3]Object,
        new: *[3]Object,
        seen: [3]bool = @splat(false),

        pub fn resolve(self: *@This(), pointer: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, index| {
                if (pointer == @as(*anyopaque, @ptrCast(object))) {
                    self.seen[index] = true;
                    return @ptrCast(&self.new[index]);
                }
            }
            return pointer;
        }
    };
    // A Frame-cell walk, its own running Exec, and an env-mode Exec retaining
    // that same parent must agree between marking and relocation. In particular,
    // the env-mode Exec cannot claim ownership merely because frame is non-null,
    // nor can a recursive call claim an ancestor that shares its same Chunk.
    for (0..4) |path| {
        for (&slots, &old_objects) |*slot, *object| slot.* = Value.obj(object);
        var visitor = Visitor{ .objects = &old_objects };
        var plan = Plan{ .old = &old_objects, .new = &new_objects };
        if (path == 0) {
            traceFrame(&frame, &visitor);
            relocateCapturedFrame(&frame, &plan);
        } else {
            var recursive_frame = vm.Frame{ .slots = &.{}, .parent = &frame, .capture_layout = &owner_chunk.frame_capture_layout };
            var exec = vm.Exec{
                .frame = if (path == 3) &recursive_frame else &frame,
                .chunk = if (path == 2) &other_chunk else &owner_chunk,
            };
            traceExecRoots(&exec, &visitor);
            relocateExecRoots(&exec, &plan);
        }
        const expected = [3]bool{ true, path == 1, true };
        try std.testing.expectEqual(expected, visitor.seen);
        try std.testing.expectEqual(expected, plan.seen);
        for (slots, 0..) |slot, index|
            try std.testing.expectEqual(if (expected[index]) &new_objects[index] else &old_objects[index], slot.asObj());
    }
}

test "Function marking and relocation cover every managed field" {
    var old_environment = Environment{
        .arena = std.testing.allocator,
        .gc_managed = true,
    };
    var new_environment = Environment{
        .arena = std.testing.allocator,
        .gc_managed = true,
    };
    var old_objects: [16]Object = undefined;
    var new_objects: [16]Object = undefined;
    var body: ast.Node = .undefined_lit;
    var import_meta = interp.ImportMetaSlot.init(&old_objects[4]);
    var this_cell = interp.ThisCell.init(Value.obj(&old_objects[7]), true);
    var with_stack = [_]*Object{ &old_objects[8], &old_objects[9] };
    var plain_constants = [_]Value{Value.obj(&old_objects[10])};
    var generator_constants = [_]Value{Value.obj(&old_objects[11])};
    var async_constants = [_]Value{Value.obj(&old_objects[12])};
    var plain_chunk = bytecode.Chunk.init(std.testing.allocator);
    plain_chunk.consts = .fromOwnedSlice(&plain_constants);
    var generator_chunk = bytecode.Chunk.init(std.testing.allocator);
    generator_chunk.consts = .fromOwnedSlice(&generator_constants);
    var async_chunk = bytecode.Chunk.init(std.testing.allocator);
    async_chunk.consts = .fromOwnedSlice(&async_constants);
    var parent_frame_slots = [_]Value{Value.obj(&old_objects[13])};
    var parent_frame = vm.Frame{ .slots = &parent_frame_slots, .parent = null };
    var captured_frame_slots = [_]Value{Value.obj(&old_objects[14])};
    var captured_frame = vm.Frame{
        .slots = &captured_frame_slots,
        .parent = &parent_frame,
        .closure_environment = &old_environment,
    };
    var function = interp.Function{
        .params = &.{},
        .body = &body,
        .is_expr_body = true,
        .closure = &old_environment,
        .realm_global = &old_objects[0],
        .home_object = &old_objects[1],
        .super_ctor = &old_objects[2],
        .derived_constructor = &old_objects[15],
        .obj = &old_objects[3],
        .import_meta_slot = &import_meta,
        .arrow_this = Value.obj(&old_objects[5]),
        .arrow_new_target = Value.obj(&old_objects[6]),
        .this_cell = &this_cell,
        .with_stack = &with_stack,
        .frame = &captured_frame,
        .chunk = &plain_chunk,
        .gen_chunk = &generator_chunk,
        .async_chunk = &async_chunk,
    };

    const TraceVisitor = struct {
        seen: std.AutoHashMap(usize, void),

        fn mark(self: *@This(), maybe_cell: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe_cell))) {
                .optional => maybe_cell orelse return,
                .pointer => maybe_cell,
                else => @compileError("Function trace test expects a cell pointer"),
            };
            self.seen.put(@intFromPtr(cell), {}) catch @panic("trace test allocation failed");
        }
    };
    var trace = TraceVisitor{ .seen = .init(std.testing.allocator) };
    defer trace.seen.deinit();
    traceFunction(&function, &trace);
    try std.testing.expect(trace.seen.contains(@intFromPtr(&old_environment)));
    for (&old_objects) |*object|
        try std.testing.expect(trace.seen.contains(@intFromPtr(object)));
    try std.testing.expectEqual(@as(usize, 17), trace.seen.count());

    const Plan = struct {
        old_environment: *Environment,
        new_environment: *Environment,
        old_objects: *[16]Object,
        new_objects: *[16]Object,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            if (old == @as(*anyopaque, @ptrCast(self.old_environment)))
                return @ptrCast(self.new_environment);
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            return old;
        }
    };
    const plan = Plan{
        .old_environment = &old_environment,
        .new_environment = &new_environment,
        .old_objects = &old_objects,
        .new_objects = &new_objects,
    };
    relocateFunction(&function, &plan);

    try std.testing.expectEqual(&new_environment, function.closure);
    try std.testing.expectEqual(&new_objects[0], function.realm_global.?);
    try std.testing.expectEqual(&new_objects[1], function.home_object.?);
    try std.testing.expectEqual(&new_objects[2], function.super_ctor.?);
    try std.testing.expectEqual(&new_objects[15], function.derived_constructor.?);
    try std.testing.expectEqual(&new_objects[3], function.obj.?);
    try std.testing.expectEqual(&new_objects[4], import_meta.load().?);
    try std.testing.expectEqual(&new_objects[5], function.arrow_this.asObj());
    try std.testing.expectEqual(&new_objects[6], function.arrow_new_target.asObj());
    try std.testing.expectEqual(&new_objects[7], this_cell.value().asObj());
    try std.testing.expectEqual(&new_objects[8], with_stack[0]);
    try std.testing.expectEqual(&new_objects[9], with_stack[1]);
    try std.testing.expectEqual(&new_objects[10], plain_constants[0].asObj());
    try std.testing.expectEqual(&new_objects[11], generator_constants[0].asObj());
    try std.testing.expectEqual(&new_objects[12], async_constants[0].asObj());
    try std.testing.expectEqual(&new_objects[13], parent_frame_slots[0].asObj());
    try std.testing.expectEqual(&new_objects[14], captured_frame_slots[0].asObj());
    try std.testing.expectEqual(&new_environment, captured_frame.closure_environment.?);
    // Old Functions are owner-barriered: minor cycles do not rescan them, and
    // tracing one flags every frame of its captured chain for the frame
    // barriers that replace that rescan.
    try std.testing.expect(!Binding.traceOldOnMinor(.function));
    try std.testing.expect(captured_frame.gc_function_traced.load(.monotonic));
    try std.testing.expect(parent_frame.gc_function_traced.load(.monotonic));
}

test "closures sharing a managed frame leave its slots to the frame's own trace" {
    var objects: [2]Object = undefined;
    var outer_slots = [_]Value{Value.obj(&objects[0])};
    var inner_slots = [_]Value{Value.obj(&objects[1])};
    var outer = vm.Frame{ .slots = &outer_slots, .parent = null, .gc_managed = true };
    var inner = vm.Frame{ .slots = &inner_slots, .parent = &outer, .gc_managed = true };
    outer.escaped.store(true, .release);
    inner.escaped.store(true, .release);
    const Visitor = struct {
        frames: [2]*vm.Frame,
        objects: *[2]Object,
        frame_marks: [2]usize = @splat(0),
        object_marks: [2]usize = @splat(0),
        other_threads: bool = false,

        fn concurrent(self: *const @This()) bool {
            return self.other_threads;
        }
        fn mark(self: *@This(), maybe_cell: anytype) void {
            const cell: *anyopaque = switch (@typeInfo(@TypeOf(maybe_cell))) {
                .optional => @ptrCast(maybe_cell orelse return),
                else => @ptrCast(maybe_cell),
            };
            for (self.frames, &self.frame_marks) |frame, *marks| {
                if (cell == @as(*anyopaque, @ptrCast(frame))) marks.* += 1;
            }
            for (self.objects, &self.object_marks) |*object, *marks| {
                if (cell == @as(*anyopaque, @ptrCast(object))) marks.* += 1;
            }
        }
    };
    const fresh = Visitor{ .frames = .{ &outer, &inner }, .objects = &objects };

    // Two closures, then the two frames they led to.
    var visitor = fresh;
    traceCapturedFrame(&inner, &visitor);
    traceCapturedFrame(&inner, &visitor);
    try std.testing.expectEqual([2]usize{ 2, 2 }, visitor.frame_marks);
    try std.testing.expectEqual([2]usize{ 0, 0 }, visitor.object_marks);
    traceFrame(&inner, &visitor);
    traceFrame(&outer, &visitor);
    try std.testing.expectEqual([2]usize{ 1, 1 }, visitor.object_marks);

    // `traceFrame` skips a private frame while other threads run.
    outer.escaped.store(false, .release);
    visitor = fresh;
    visitor.other_threads = true;
    traceCapturedFrame(&inner, &visitor);
    try std.testing.expectEqual([2]usize{ 1, 0 }, visitor.object_marks);

    // Nobody else visits a frame the collector does not own.
    outer.gc_managed = false;
    inner.gc_managed = false;
    visitor = fresh;
    traceCapturedFrame(&inner, &visitor);
    try std.testing.expectEqual([2]usize{ 0, 0 }, visitor.frame_marks);
    try std.testing.expectEqual([2]usize{ 1, 1 }, visitor.object_marks);
}

pub fn traceBoundFn(b: *interp.Interpreter.BoundFn, v: anytype) void {
    markValue(v, b.target);
    markValue(v, b.this);
    for (b.args) |a| markValue(v, a);
}

pub fn relocateBoundFn(b: *interp.Interpreter.BoundFn, v: anytype) void {
    gc_relocation.rewriteValueSlot(v, &b.target);
    gc_relocation.rewriteValueSlot(v, &b.this);
    for (@constCast(b.args)) |*argument|
        gc_relocation.rewriteValueSlot(v, argument);
}

pub fn tracePromise(p: *promise.Promise, v: anytype) void {
    p.lockState();
    defer p.unlockState();
    markValue(v, p.value);
    if (p.wrapper) |wrapper| v.mark(wrapper);
    if (!p.rejection_linked.load(.acquire))
        if (p.awaiting_activation_or_rejection_link.awaiting_async_activation) |activation|
            v.mark(@as(*vm.Generator, @ptrCast(@alignCast(activation))));
    if (p.async_forward_to) |forward| markManaged(v, forward);
    if (p.reactions_inline) |pair| {
        traceReaction(pair.fulfill, v);
        traceReaction(pair.reject, v);
    }
    for (p.reactions.items) |pair| {
        traceReaction(pair.fulfill, v);
        traceReaction(pair.reject, v);
    }
}

inline fn traceReaction(r: promise.Reaction, v: anytype) void {
    markValueOpt(v, r.handler());
    markValue(v, r.async_context);
    markValueOpt(v, r.extraArgument());
    if (r.retained_async_activation) |activation|
        v.mark(@as(*vm.Generator, @ptrCast(@alignCast(activation))));
    switch (r.flags.target_kind) {
        .detached => {},
        .promise => if (r.target.promise) |result| markManaged(v, result),
        .capability => {
            markValue(v, r.target.capability.resolve);
            markValue(v, r.target.capability.reject);
        },
    }
}

inline fn relocateReaction(r: *promise.Reaction, v: anytype) void {
    if (r.handlerSlot()) |slot| gc_relocation.rewriteValueSlot(v, slot);
    gc_relocation.rewriteValueSlot(v, &r.async_context);
    if (r.extraArgumentSlot()) |slot| gc_relocation.rewriteValueSlot(v, slot);
    gc_relocation.rewriteOptionalSlot(v, anyopaque, &r.retained_async_activation);
    switch (r.flags.target_kind) {
        .detached => {},
        .promise => gc_relocation.rewriteOptionalSlot(v, promise.Promise, &r.target.promise),
        .capability => {
            gc_relocation.rewriteValueSlot(v, &r.target.capability.resolve);
            gc_relocation.rewriteValueSlot(v, &r.target.capability.reject);
        },
    }
}

/// Promise relocation happens after all mutators are stopped. Taking the
/// Promise state lock here could deadlock on a parked owner and is unnecessary:
/// the state and both reaction buffers are stable for the entire commit.
pub fn relocatePromise(p: *promise.Promise, v: anytype) void {
    gc_relocation.rewriteValueSlot(v, &p.value);
    gc_relocation.rewriteOptionalSlot(v, Object, &p.wrapper);
    // Context owns the queue root; a linked Promise owns and relocates its
    // realm-lock-protected intrusive successor while mutators are stopped.
    if (p.rejection_linked.load(.monotonic)) {
        gc_relocation.rewriteOptionalSlot(
            v,
            promise.Promise,
            &p.awaiting_activation_or_rejection_link.rejection_next,
        );
    } else {
        gc_relocation.rewriteOptionalSlot(
            v,
            anyopaque,
            &p.awaiting_activation_or_rejection_link.awaiting_async_activation,
        );
    }
    gc_relocation.rewriteOptionalSlot(v, promise.Promise, &p.async_forward_to);
    if (p.reactions_inline) |*pair| {
        relocateReaction(&pair.fulfill, v);
        relocateReaction(&pair.reject, v);
    }
    for (p.reactions.items) |*pair| {
        relocateReaction(&pair.fulfill, v);
        relocateReaction(&pair.reject, v);
    }
}

test "Promise relocation rewrites inline and overflow reaction graphs" {
    var old_objects: [14]Object = undefined;
    var new_objects: [14]Object = undefined;
    var old_promises: [4]promise.Promise = .{ .{}, .{}, .{}, .{} };
    var new_promises: [4]promise.Promise = .{ .{}, .{}, .{}, .{} };
    var old_generators: [5]vm.Generator = undefined;
    var new_generators: [5]vm.Generator = undefined;
    var overflow = [_]promise.ReactionPair{.{
        .fulfill = promise.Reaction.initPromise(Value.obj(&old_objects[8]), &old_promises[2])
            .withAsyncActivation(&old_generators[3])
            .withExtraArgument(Value.obj(&old_objects[9])),
        .reject = promise.Reaction.initCapability(Value.obj(&old_objects[10]), Value.obj(&old_objects[12]), Value.obj(&old_objects[13]))
            .withAsyncActivation(&old_generators[4])
            .withExtraArgument(Value.obj(&old_objects[11])),
    }};
    var state = promise.Promise{
        .value = Value.obj(&old_objects[0]),
        .wrapper = &old_objects[1],
        .awaiting_activation_or_rejection_link = .{ .awaiting_async_activation = &old_generators[0] },
        .async_forward_to = &old_promises[0],
        .reactions_inline = .{
            .fulfill = promise.Reaction.initPromise(Value.obj(&old_objects[2]), &old_promises[1])
                .withAsyncActivation(&old_generators[1])
                .withExtraArgument(Value.obj(&old_objects[3])),
            .reject = promise.Reaction.initCapability(Value.obj(&old_objects[4]), Value.obj(&old_objects[6]), Value.obj(&old_objects[7]))
                .withAsyncActivation(&old_generators[2])
                .withExtraArgument(Value.obj(&old_objects[5])),
        },
        .reactions = .fromOwnedSlice(&overflow),
    };

    const Plan = struct {
        old_objects: *[14]Object,
        new_objects: *[14]Object,
        old_promises: *[4]promise.Promise,
        new_promises: *[4]promise.Promise,
        old_generators: *[5]vm.Generator,
        new_generators: *[5]vm.Generator,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            for (self.old_promises, 0..) |*candidate, index|
                if (old == @as(*anyopaque, @ptrCast(candidate)))
                    return @ptrCast(&self.new_promises[index]);
            for (self.old_generators, 0..) |*candidate, index|
                if (old == @as(*anyopaque, @ptrCast(candidate)))
                    return @ptrCast(&self.new_generators[index]);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_promises = &old_promises,
        .new_promises = &new_promises,
        .old_generators = &old_generators,
        .new_generators = &new_generators,
    };
    relocatePromise(&state, &plan);

    try std.testing.expectEqual(&new_objects[0], state.value.asObj());
    try std.testing.expectEqual(&new_objects[1], state.wrapper.?);
    try std.testing.expectEqual(
        @as(*anyopaque, @ptrCast(&new_generators[0])),
        state.awaiting_activation_or_rejection_link.awaiting_async_activation.?,
    );
    try std.testing.expectEqual(&new_promises[0], state.async_forward_to.?);
    const fulfill_inline = state.reactions_inline.?.fulfill;
    try std.testing.expectEqual(&new_objects[2], fulfill_inline.handler().?.asObj());
    try std.testing.expectEqual(&new_objects[3], fulfill_inline.extraArgument().?.asObj());
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_generators[1])), fulfill_inline.retained_async_activation.?);
    try std.testing.expectEqual(&new_promises[1], fulfill_inline.resultPromise().?);
    const reject_inline = state.reactions_inline.?.reject;
    try std.testing.expectEqual(&new_objects[4], reject_inline.handler().?.asObj());
    try std.testing.expectEqual(&new_objects[5], reject_inline.extraArgument().?.asObj());
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_generators[2])), reject_inline.retained_async_activation.?);
    try std.testing.expectEqual(&new_objects[6], reject_inline.capability().?.resolve.asObj());
    try std.testing.expectEqual(&new_objects[7], reject_inline.capability().?.reject.asObj());
    try std.testing.expectEqual(&new_objects[8], overflow[0].fulfill.handler().?.asObj());
    try std.testing.expectEqual(&new_objects[9], overflow[0].fulfill.extraArgument().?.asObj());
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_generators[3])), overflow[0].fulfill.retained_async_activation.?);
    try std.testing.expectEqual(&new_promises[2], overflow[0].fulfill.resultPromise().?);
    try std.testing.expectEqual(&new_objects[10], overflow[0].reject.handler().?.asObj());
    try std.testing.expectEqual(&new_objects[11], overflow[0].reject.extraArgument().?.asObj());
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&new_generators[4])), overflow[0].reject.retained_async_activation.?);
    try std.testing.expectEqual(&new_objects[12], overflow[0].reject.capability().?.resolve.asObj());
    try std.testing.expectEqual(&new_objects[13], overflow[0].reject.capability().?.reject.asObj());

    var linked = promise.Promise{
        .state = .rejected,
        .awaiting_activation_or_rejection_link = .{ .rejection_next = &old_promises[3] },
        .rejection_linked = .init(true),
    };
    relocatePromise(&linked, &plan);
    try std.testing.expectEqual(
        &new_promises[3],
        linked.awaiting_activation_or_rejection_link.rejection_next.?,
    );
}

inline fn traceMicrotask(mt: promise.Microtask, v: anytype) void {
    markValue(v, mt.async_context);
    switch (mt.kind) {
        .reaction => {
            traceReaction(mt.payload.reaction.reaction, v);
            markValue(v, mt.payload.reaction.argument);
        },
        .settlement_batch => if (mt.payload.promise) |p| markManaged(v, p),
        .transferred_batch => traceTransferredMicrotasks(mt.payload.transfer, v),
        .thenable => {
            markValue(v, mt.payload.thenable.thenable);
            markValue(v, mt.payload.thenable.then_fn);
            if (mt.payload.thenable.promise) |p| markManaged(v, p);
        },
        .callback => markValue(v, mt.payload.callback),
        .native_callback, .engine_failure => {},
        .job => {
            markValue(v, mt.payload.job.callee);
            markValue(v, mt.payload.job.first);
            markValue(v, mt.payload.job.second);
        },
        .next_tick => {
            markValue(v, mt.payload.next_tick.callee);
            for (mt.payload.next_tick.args()) |argument| markValue(v, argument);
        },
    }
}

inline fn relocateMicrotask(mt: *promise.Microtask, v: anytype) void {
    gc_relocation.rewriteValueSlot(v, &mt.async_context);
    switch (mt.kind) {
        .reaction => {
            relocateReaction(&mt.payload.reaction.reaction, v);
            gc_relocation.rewriteValueSlot(v, &mt.payload.reaction.argument);
        },
        .settlement_batch => gc_relocation.rewriteOptionalSlot(v, promise.Promise, &mt.payload.promise),
        .transferred_batch => relocateTransferredMicrotasks(mt.payload.transfer, v),
        .thenable => {
            gc_relocation.rewriteValueSlot(v, &mt.payload.thenable.thenable);
            gc_relocation.rewriteValueSlot(v, &mt.payload.thenable.then_fn);
            gc_relocation.rewriteOptionalSlot(v, promise.Promise, &mt.payload.thenable.promise);
        },
        .callback => gc_relocation.rewriteValueSlot(v, &mt.payload.callback),
        .native_callback, .engine_failure => {},
        .job => {
            gc_relocation.rewriteValueSlot(v, &mt.payload.job.callee);
            gc_relocation.rewriteValueSlot(v, &mt.payload.job.first);
            gc_relocation.rewriteValueSlot(v, &mt.payload.job.second);
        },
        .next_tick => {
            gc_relocation.rewriteValueSlot(v, &mt.payload.next_tick.callee);
            for (mt.payload.next_tick.argsMut()) |*argument|
                gc_relocation.rewriteValueSlot(v, argument);
        },
    }
}

fn traceTransferredMicrotasks(transfer: *promise.MicrotaskTransfer, v: anytype) void {
    std.debug.assert(transfer.state == .queued);
    for (transfer.pendingItems()) |task| {
        std.debug.assert(task.kind != .transferred_batch);
        traceMicrotask(task, v);
    }
}

fn relocateTransferredMicrotasks(transfer: *promise.MicrotaskTransfer, v: anytype) void {
    std.debug.assert(transfer.state == .queued);
    for (transfer.pendingItems()) |*task| {
        std.debug.assert(task.kind != .transferred_batch);
        relocateMicrotask(task, v);
    }
}

/// Publish the outgoing roots of moved arena backing while its destination
/// queue is locked. The same lock makes a newly starting root scan observe the
/// descriptor if marking starts after this check.
pub fn barrierMicrotasks(tasks: []const promise.Microtask) void {
    const raw = active_heap orelse return;
    const heap: *Heap = @ptrCast(@alignCast(raw));
    if (!heap.marking.load(.acquire)) return;
    var visitor = RootPublishVisitor{};
    for (tasks) |task| {
        std.debug.assert(task.kind != .transferred_batch);
        traceMicrotask(task, &visitor);
    }
}

fn traceOuterMicrotaskRoots(first: ?*interp.MicrotaskRootFrame, v: anytype) void {
    var outer_microtasks = first;
    while (outer_microtasks) |roots| : (outer_microtasks = roots.parent) {
        if (roots.current) |mt| traceMicrotask(mt, v);
        for (roots.pending) |mt| traceMicrotask(mt, v);
    }
}

pub fn traceGenerator(g: *vm.Generator, v: anytype) void {
    traceChunk(g.chunk, v);
    traceEnvIfUnmanaged(v, g.env);
    for (g.exec.stack.items) |s| markValue(v, s);
    markValue(v, g.exec.acc);
    for (g.exec.scratch) |s| markValue(v, s);
    if (g.exec.parameter_rest_arguments) |arguments|
        for (arguments) |argument| markValue(v, argument);
    for (g.exec.binding_references) |reference| switch (reference) {
        .environment => |environment| traceEnvIfUnmanaged(v, environment),
        .with_object, .global_object => |object| v.mark(object),
        .empty, .static, .unresolvable => {},
    };
    for (g.exec.handlers.items) |handler| {
        if (handler.environment) |environment| traceEnvIfUnmanaged(v, environment);
        v.mark(handler.code_owner);
    }
    var frame = g.exec.frame;
    while (frame) |current| : (frame = current.parent) {
        markManaged(v, current);
        if (current.closure_environment) |environment| traceEnvIfUnmanaged(v, environment);
        if (current.direct_eval_environment.load(.acquire)) |environment| traceEnvIfUnmanaged(v, environment);
        if (current.direct_eval_parameter_environment.load(.acquire)) |environment| traceEnvIfUnmanaged(v, environment);
        traceFrameMappedParameters(current, v);
        var slots = current.liveSlots(g.exec.ownsFrame(current));
        while (slots.next()) |slot| markValue(v, slot.*);
    }
    markValue(v, g.this_value);
    markValue(v, g.new_target);
    if (g.this_cell) |cell| markValue(v, cell.value());
    v.mark(g.home_object);
    v.mark(g.super_ctor);
    v.mark(g.code_owner);
    if (g.import_meta_slot) |slot| v.mark(slot.load());
    v.mark(g.result);
    if (g.async_parent_promise) |parent| markManaged(v, parent);
    for (g.pendingRequests()) |req| {
        markValue(v, req.value);
        v.mark(req.result);
    }
}

/// Relocation remains world-stopped even though concurrent marking can trace a
/// safely suspended activation under its resume/request locks.
pub fn relocateGenerator(g: *vm.Generator, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (g.gc_relocate_epoch == epoch) return;
        g.gc_relocate_epoch = epoch;
    }
    relocateChunk(g.chunk, v);
    gc_relocation.rewriteRequiredSlot(v, Environment, &g.env);
    if (!g.env.gc_managed) relocateEnv(g.env, v);
    for (g.exec.stack.items) |*slot| gc_relocation.rewriteValueSlot(v, slot);
    gc_relocation.rewriteValueSlot(v, &g.exec.acc);
    for (g.exec.scratch) |*slot| gc_relocation.rewriteValueSlot(v, slot);
    if (g.exec.parameter_rest_arguments) |arguments|
        for (arguments) |*argument| gc_relocation.rewriteValueSlot(v, argument);
    for (g.exec.binding_references) |*reference| switch (reference.*) {
        .environment => |*environment| {
            gc_relocation.rewriteRequiredSlot(v, Environment, environment);
            if (!environment.*.gc_managed) relocateEnv(environment.*, v);
        },
        .with_object, .global_object => |*object| gc_relocation.rewriteRequiredSlot(v, Object, object),
        .empty, .static, .unresolvable => {},
    };
    for (g.exec.handlers.items) |*handler| {
        gc_relocation.rewriteOptionalSlot(v, interp.Environment, &handler.environment);
        if (handler.environment) |env| if (!env.gc_managed) relocateEnv(env, v);
        gc_relocation.rewriteOptionalSlot(v, Object, &handler.code_owner);
    }
    relocateFrameChain(g.exec.frame, &g.exec, v);
    gc_relocation.rewriteValueSlot(v, &g.this_value);
    gc_relocation.rewriteValueSlot(v, &g.new_target);
    if (g.this_cell) |cell| relocateThisCell(cell, v);
    gc_relocation.rewriteOptionalSlot(v, Object, &g.home_object);
    gc_relocation.rewriteOptionalSlot(v, Object, &g.super_ctor);
    gc_relocation.rewriteOptionalSlot(v, Object, &g.code_owner);
    if (g.import_meta_slot) |slot| relocateImportMetaSlot(slot, v);
    gc_relocation.rewriteOptionalSlot(v, Object, &g.result);
    gc_relocation.rewriteOptionalSlot(v, promise.Promise, &g.async_parent_promise);
    for (@constCast(g.pendingRequests())) |*request| {
        gc_relocation.rewriteValueSlot(v, &request.value);
        gc_relocation.rewriteRequiredSlot(v, Object, &request.result);
    }
}

fn finalizeGenerator(g: *vm.Generator, a: std.mem.Allocator, live: *usize) void {
    const flags = g.backing_flags;
    var released: usize = 0;
    if (flags.stack) {
        g.exec.stack.deinit(a);
        g.exec.stack = .empty;
        released += 1;
    }
    if (flags.handlers) {
        g.exec.handlers.deinit(a);
        g.exec.handlers = .empty;
        released += 1;
    }
    if (flags.requests) {
        g.requests.deinit(a);
        g.requests = .empty;
        g.requests_head = 0;
        released += 1;
    }
    if (flags.scratch) {
        if (g.exec.scratch.len > 0) a.free(g.exec.scratch);
        g.exec.scratch = &.{};
        released += 1;
    }
    if (flags.binding_references) {
        if (g.exec.binding_references.len > 0) a.free(g.exec.binding_references);
        g.exec.binding_references = &.{};
        released += 1;
    }
    if (flags.annex_b_enabled) {
        if (g.exec.annex_b_enabled.len > 0) a.free(g.exec.annex_b_enabled);
        g.exec.annex_b_enabled = &.{};
        released += 1;
    }
    if (released > 0) {
        _ = @atomicRmw(usize, live, .Sub, released, .monotonic);
    }
    if (g.this_cell) |tc| {
        tc.release(a);
        g.this_cell = null;
    }
    g.backing_flags = .{};
    g.backing_allocator = null;
    g.backing_stores_live = null;
}

pub fn traceIterHelper(h: *value.IterHelper, v: anytype) void {
    const lock_state = v.concurrent();
    if (lock_state) h.lockState();
    defer if (lock_state) h.unlockState();
    markValue(v, h.src);
    markValue(v, h.next_method);
    markValue(v, h.func);
    markValueOpt(v, h.inner);
    markValue(v, h.inner_next);
    markValue(v, h.padding);
}

pub fn relocateIterHelper(h: *value.IterHelper, v: anytype) void {
    gc_relocation.rewriteValueSlot(v, &h.src);
    gc_relocation.rewriteValueSlot(v, &h.next_method);
    gc_relocation.rewriteValueSlot(v, &h.func);
    gc_relocation.rewriteOptionalValueSlot(v, &h.inner);
    gc_relocation.rewriteValueSlot(v, &h.inner_next);
    gc_relocation.rewriteValueSlot(v, &h.padding);
}

test "Generator and IteratorHelper marking and relocation cover every managed slot" {
    var old_objects: [20]Object = undefined;
    var new_objects: [20]Object = undefined;
    var old_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var new_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var old_promise = promise.Promise{ .gc_owned = true };
    var new_promise = promise.Promise{ .gc_owned = true };
    var chunk = bytecode.Chunk.init(std.testing.allocator);
    var stack = [_]Value{
        Value.obj(&old_objects[0]),
        Value.obj(&old_objects[1]),
    };
    var parent_frame_slots = [_]Value{Value.obj(&old_objects[3])};
    var child_frame_slots = [_]Value{Value.obj(&old_objects[4])};
    var parent_frame = vm.Frame{ .slots = &parent_frame_slots, .parent = null };
    var child_frame = vm.Frame{
        .slots = &child_frame_slots,
        .parent = &parent_frame,
        .closure_environment = &old_environment,
    };
    var handlers = [_]vm.Handler{.{
        .catch_pc = 1,
        .stack_depth = 0,
        .environment = &old_environment,
    }};
    var import_meta = interp.ImportMetaSlot.init(&old_objects[8]);
    var requests = [_]vm.AsyncGenRequest{
        .{ .kind = .send, .value = Value.obj(&old_objects[10]), .result = &old_objects[11] },
        .{ .kind = .return_, .value = Value.obj(&old_objects[12]), .result = &old_objects[13] },
    };
    var generator = vm.Generator{
        .chunk = &chunk,
        .exec = .{
            .stack = .{ .items = &stack, .capacity = stack.len },
            .acc = Value.obj(&old_objects[2]),
            .frame = &child_frame,
            .handlers = .fromOwnedSlice(&handlers),
        },
        .env = &old_environment,
        .this_value = Value.obj(&old_objects[5]),
        .home_object = &old_objects[6],
        .super_ctor = &old_objects[7],
        .import_meta_slot = &import_meta,
        .result = &old_objects[9],
        .async_parent_promise = &old_promise,
        .requests = .fromOwnedSlice(&requests),
    };
    var helper = value.IterHelper{
        .src = Value.obj(&old_objects[14]),
        .next_method = Value.obj(&old_objects[15]),
        .kind = .map,
        .func = Value.obj(&old_objects[16]),
        .inner = Value.obj(&old_objects[17]),
        .inner_next = Value.obj(&old_objects[18]),
        .padding = Value.obj(&old_objects[19]),
    };

    const TraceVisitor = struct {
        seen: std.AutoHashMap(usize, void),

        fn mark(self: *@This(), maybe_cell: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe_cell))) {
                .optional => maybe_cell orelse return,
                .pointer => maybe_cell,
                else => @compileError("Generator trace test expects a cell pointer"),
            };
            self.seen.put(@intFromPtr(cell), {}) catch @panic("trace test allocation failed");
        }
    };
    var trace = TraceVisitor{ .seen = .init(std.testing.allocator) };
    defer trace.seen.deinit();
    traceGenerator(&generator, &trace);
    try std.testing.expect(trace.seen.contains(@intFromPtr(&old_environment)));
    try std.testing.expect(trace.seen.contains(@intFromPtr(&old_promise)));
    for (old_objects[0..14]) |*object|
        try std.testing.expect(trace.seen.contains(@intFromPtr(object)));
    try std.testing.expectEqual(@as(usize, 16), trace.seen.count());

    const Plan = struct {
        old_objects: *[20]Object,
        new_objects: *[20]Object,
        old_environment: *Environment,
        new_environment: *Environment,
        old_promise: *promise.Promise,
        new_promise: *promise.Promise,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            if (old == @as(*anyopaque, @ptrCast(self.old_environment)))
                return @ptrCast(self.new_environment);
            if (old == @as(*anyopaque, @ptrCast(self.old_promise)))
                return @ptrCast(self.new_promise);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_environment = &old_environment,
        .new_environment = &new_environment,
        .old_promise = &old_promise,
        .new_promise = &new_promise,
    };
    relocateGenerator(&generator, &plan);
    relocateIterHelper(&helper, &plan);

    try std.testing.expectEqual(&new_environment, generator.env);
    try std.testing.expectEqual(&new_environment, generator.exec.handlers.items[0].environment.?);
    try std.testing.expectEqual(&new_objects[0], stack[0].asObj());
    try std.testing.expectEqual(&new_objects[1], stack[1].asObj());
    try std.testing.expectEqual(&new_objects[2], generator.exec.acc.asObj());
    try std.testing.expectEqual(&new_objects[3], parent_frame_slots[0].asObj());
    try std.testing.expectEqual(&new_objects[4], child_frame_slots[0].asObj());
    try std.testing.expectEqual(&new_environment, child_frame.closure_environment.?);
    try std.testing.expectEqual(&new_objects[5], generator.this_value.asObj());
    try std.testing.expectEqual(&new_objects[6], generator.home_object.?);
    try std.testing.expectEqual(&new_objects[7], generator.super_ctor.?);
    try std.testing.expectEqual(&new_objects[8], import_meta.load().?);
    try std.testing.expectEqual(&new_objects[9], generator.result.?);
    try std.testing.expectEqual(&new_promise, generator.async_parent_promise.?);
    try std.testing.expectEqual(&new_objects[10], requests[0].value.asObj());
    try std.testing.expectEqual(&new_objects[11], requests[0].result);
    try std.testing.expectEqual(&new_objects[12], requests[1].value.asObj());
    try std.testing.expectEqual(&new_objects[13], requests[1].result);
    try std.testing.expectEqual(&new_objects[14], helper.src.asObj());
    try std.testing.expectEqual(&new_objects[15], helper.next_method.asObj());
    try std.testing.expectEqual(&new_objects[16], helper.func.asObj());
    try std.testing.expectEqual(&new_objects[17], helper.inner.?.asObj());
    try std.testing.expectEqual(&new_objects[18], helper.inner_next.asObj());
    try std.testing.expectEqual(&new_objects[19], helper.padding.asObj());
}

pub fn traceModuleNs(m: *interp.ModuleNs, v: anytype) void {
    for (m.envs) |e| v.mark(e);
}

pub fn relocateModuleNs(m: *interp.ModuleNs, v: anytype) void {
    for (m.envs) |*environment|
        gc_relocation.rewriteRequiredSlot(v, Environment, environment);
}

test "BoundFunction and module namespace relocation rewrites every managed slot" {
    var old_objects: [4]Object = undefined;
    var new_objects: [4]Object = undefined;
    var old_environments = [_]Environment{
        .{ .arena = std.testing.allocator, .gc_managed = true },
        .{ .arena = std.testing.allocator, .gc_managed = true },
    };
    var new_environments = [_]Environment{
        .{ .arena = std.testing.allocator, .gc_managed = true },
        .{ .arena = std.testing.allocator, .gc_managed = true },
    };
    var bound_arguments = [_]Value{
        Value.obj(&old_objects[2]),
        Value.obj(&old_objects[3]),
    };
    var bound = interp.Interpreter.BoundFn{
        .target = Value.obj(&old_objects[0]),
        .this = Value.obj(&old_objects[1]),
        .args = &bound_arguments,
    };
    var namespace_environments = [_]*Environment{
        &old_environments[0],
        &old_environments[1],
    };
    var namespace_names = [_][]const u8{ "first", "second" };
    var namespace_locals = [_][]const u8{ "localFirst", "localSecond" };
    var namespace = interp.ModuleNs{
        .names = &namespace_names,
        .envs = &namespace_environments,
        .locals = &namespace_locals,
        .tag_key = "Symbol.toStringTag",
        .deferred = true,
        .defer_module = @ptrFromInt(@alignOf(usize)),
    };
    const names_pointer = namespace.names.ptr;
    const locals_pointer = namespace.locals.ptr;
    const deferred_module = namespace.defer_module;

    const Plan = struct {
        old_objects: *[4]Object,
        new_objects: *[4]Object,
        old_environments: *[2]Environment,
        new_environments: *[2]Environment,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            for (self.old_environments, 0..) |*environment, index|
                if (old == @as(*anyopaque, @ptrCast(environment)))
                    return @ptrCast(&self.new_environments[index]);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_environments = &old_environments,
        .new_environments = &new_environments,
    };
    relocateBoundFn(&bound, &plan);
    relocateModuleNs(&namespace, &plan);

    try std.testing.expectEqual(&new_objects[0], bound.target.asObj());
    try std.testing.expectEqual(&new_objects[1], bound.this.asObj());
    try std.testing.expectEqual(&new_objects[2], bound_arguments[0].asObj());
    try std.testing.expectEqual(&new_objects[3], bound_arguments[1].asObj());
    try std.testing.expectEqual(&new_environments[0], namespace_environments[0]);
    try std.testing.expectEqual(&new_environments[1], namespace_environments[1]);
    try std.testing.expectEqual(names_pointer, namespace.names.ptr);
    try std.testing.expectEqual(locals_pointer, namespace.locals.ptr);
    try std.testing.expectEqual(deferred_module, namespace.defer_module);
}

pub fn traceModuleGraph(cache: *ContextMod.Context.ModuleCache, v: anytype) void {
    var it = cache.valueIterator();
    while (it.next()) |mp| {
        const m = mp.*;
        v.mark(m.env);
        if (m.ns) |ns| v.mark(ns);
        if (m.deferred_ns) |ns| v.mark(ns);
        if (m.import_meta_slot.load()) |o| v.mark(o);
        if (m.eval_error) |err| markValue(v, err);
        if (m.completion_promise) |completion| markManaged(v, completion);
        for (m.dynamic_waiters.items) |waiter| {
            markManaged(v, waiter.capability);
            v.mark(waiter.namespace);
        }
    }
}

pub fn relocateModuleGraph(cache: *ContextMod.Context.ModuleCache, v: anytype) void {
    const epoch = current_relocate_epoch;
    var it = cache.valueIterator();
    while (it.next()) |module_pointer| {
        const module = module_pointer.*;
        if (epoch != 0) {
            if (module.gc_relocate_epoch == epoch) continue;
            module.gc_relocate_epoch = epoch;
        }
        gc_relocation.rewriteRequiredSlot(v, Environment, &module.env);
        if (!module.env.gc_managed) relocateEnv(module.env, v);
        gc_relocation.rewriteOptionalSlot(v, Object, &module.ns);
        gc_relocation.rewriteOptionalSlot(v, Object, &module.deferred_ns);
        relocateImportMetaSlot(&module.import_meta_slot, v);
        gc_relocation.rewriteOptionalValueSlot(v, &module.eval_error);
        gc_relocation.rewriteOptionalSlot(v, promise.Promise, &module.completion_promise);
        for (module.dynamic_waiters.items) |*waiter| {
            gc_relocation.rewriteRequiredSlot(v, promise.Promise, &waiter.capability);
            gc_relocation.rewriteRequiredSlot(v, Object, &waiter.namespace);
        }
    }
}

test "realm root relocation rewrites microtask variants and module graph" {
    var old_objects: [16]Object = undefined;
    var new_objects: [16]Object = undefined;
    var old_promises: [4]promise.Promise = .{ .{}, .{}, .{}, .{} };
    var new_promises: [4]promise.Promise = .{ .{}, .{}, .{}, .{} };
    var old_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var new_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var next_tick_args = [_]Value{ Value.obj(&old_objects[9]), Value.obj(&old_objects[10]) };
    var tasks = [_]promise.Microtask{
        promise.Microtask.initReaction(
            promise.Reaction.initPromise(Value.obj(&old_objects[0]), &old_promises[0]),
            Value.obj(&old_objects[1]),
            true,
        ),
        promise.Microtask.initThenable(Value.obj(&old_objects[2]), Value.obj(&old_objects[3]), &old_promises[1]),
        promise.Microtask.initCallback(Value.obj(&old_objects[4])),
        promise.Microtask.initJob(Value.obj(&old_objects[5]), Value.obj(&old_objects[6]), Value.obj(&old_objects[7])),
        promise.Microtask.initNextTick(Value.undef(), Value.obj(&old_objects[8]), &next_tick_args, false),
    };

    var module = ContextMod.Context.Module{
        .path = "entry.js",
        .items = &.{},
        .env = &old_environment,
        .ns = &old_objects[11],
        .deferred_ns = &old_objects[12],
        .import_meta_slot = interp.ImportMetaSlot.init(&old_objects[13]),
        .eval_error = Value.obj(&old_objects[14]),
        .completion_promise = &old_promises[2],
    };
    defer module.dynamic_waiters.deinit(std.testing.allocator);
    try module.dynamic_waiters.append(std.testing.allocator, .{
        .capability = &old_promises[3],
        .namespace = &old_objects[15],
    });
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root_shape = try Shape.createRoot(shape_arena.allocator());
    var modules: ContextMod.Context.ModuleCache = .{};
    defer modules.deinit(std.testing.allocator);
    try modules.put(std.testing.allocator, root_shape, "entry.js", &module);

    const Plan = struct {
        old_objects: *[16]Object,
        new_objects: *[16]Object,
        old_promises: *[4]promise.Promise,
        new_promises: *[4]promise.Promise,
        old_environment: *Environment,
        new_environment: *Environment,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            for (self.old_promises, 0..) |*state, index|
                if (old == @as(*anyopaque, @ptrCast(state)))
                    return @ptrCast(&self.new_promises[index]);
            if (old == @as(*anyopaque, @ptrCast(self.old_environment)))
                return @ptrCast(self.new_environment);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_promises = &old_promises,
        .new_promises = &new_promises,
        .old_environment = &old_environment,
        .new_environment = &new_environment,
    };
    for (&tasks) |*task| relocateMicrotask(task, &plan);
    relocateModuleGraph(&modules, &plan);

    try std.testing.expectEqual(&new_objects[0], tasks[0].payload.reaction.reaction.handler().?.asObj());
    try std.testing.expectEqual(&new_promises[0], tasks[0].payload.reaction.reaction.resultPromise().?);
    try std.testing.expectEqual(&new_objects[1], tasks[0].payload.reaction.argument.asObj());
    try std.testing.expectEqual(&new_objects[2], tasks[1].payload.thenable.thenable.asObj());
    try std.testing.expectEqual(&new_objects[3], tasks[1].payload.thenable.then_fn.asObj());
    try std.testing.expectEqual(&new_promises[1], tasks[1].payload.thenable.promise.?);
    try std.testing.expectEqual(&new_objects[4], tasks[2].payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[5], tasks[3].payload.job.callee.asObj());
    try std.testing.expectEqual(&new_objects[6], tasks[3].payload.job.first.asObj());
    try std.testing.expectEqual(&new_objects[7], tasks[3].payload.job.second.asObj());
    try std.testing.expectEqual(&new_objects[8], tasks[4].payload.next_tick.callee.asObj());
    try std.testing.expectEqual(&new_objects[9], next_tick_args[0].asObj());
    try std.testing.expectEqual(&new_objects[10], next_tick_args[1].asObj());
    try std.testing.expectEqual(&new_environment, module.env);
    try std.testing.expectEqual(&new_objects[11], module.ns.?);
    try std.testing.expectEqual(&new_objects[12], module.deferred_ns.?);
    try std.testing.expectEqual(&new_objects[13], module.import_meta_slot.load().?);
    try std.testing.expectEqual(&new_objects[14], module.eval_error.?.asObj());
    try std.testing.expectEqual(&new_promises[2], module.completion_promise.?);
    try std.testing.expectEqual(&new_promises[3], module.dynamic_waiters.items[0].capability);
    try std.testing.expectEqual(&new_objects[15], module.dynamic_waiters.items[0].namespace);
}

fn traceExecRoots(exec: *vm.Exec, v: anytype) void {
    if (exec.chunk) |chunk| traceChunk(chunk, v);
    for (exec.stack.items) |s| markValueInternal(v, "interpreter VM operand stack", s);
    markValueInternal(v, "interpreter VM accumulator", exec.acc);
    // #706 activation-local program scratch: same arena-backed precise-root
    // story as the operand stack above.
    for (exec.scratch) |s| markValueInternal(v, "interpreter VM activation scratch", s);
    if (exec.parameter_rest_arguments) |arguments|
        for (arguments) |argument| markValueInternal(v, "interpreter VM pending rest arguments", argument);
    for (exec.binding_references) |reference| switch (reference) {
        .environment => |environment| traceEnvIfUnmanaged(v, environment),
        .with_object, .global_object => |object| v.mark(object),
        .empty, .static, .unresolvable => {},
    };
    for (exec.handlers.items) |handler| {
        if (handler.environment) |environment| traceEnvIfUnmanaged(v, environment);
        v.mark(handler.code_owner);
    }
    v.mark(exec.saved_call_state.home_object);
    v.mark(exec.saved_call_state.super_ctor);
    v.mark(exec.saved_call_state.current_code_owner);
    if (exec.saved_call_state.pending_field_env) |fe| traceEnvIfUnmanaged(v, fe);
    markValue(v, exec.saved_this);
    markValue(v, exec.saved_nt);
    v.mark(exec.saved_global);
    v.mark(exec.saved_call_state.import_meta_obj);
    v.mark(exec.saved_active_function);
    if (exec.saved_call_state.import_meta_slot) |slot| v.mark(slot.load());
    if (exec.saved_this_cell) |cell| markValue(v, cell.value());
    for ([_]?*Environment{ exec.saved_env, exec.debug_environment }) |maybe_env| if (maybe_env) |env| {
        markManaged(v, env);
        traceEnv(env, v);
    };
    // Mark each frame header and directly scan active slots. Private local and
    // native stores are covered by Exec root publication rather than per-store
    // barriers; independently queued private-cell tracing skips those writes.
    // Parent frames can be escaped into a running peer, so their slot reads use
    // the same escaped-frame lock as upvalue writes during concurrent tracing.
    const lock_slots = v.concurrent();
    var fr: ?*vm.Frame = exec.frame;
    while (fr) |f| : (fr = f.parent) {
        markManaged(v, f);
        if (f.closure_environment) |environment| traceEnvIfUnmanaged(v, environment);
        if (f.direct_eval_environment.load(.acquire)) |environment| traceEnvIfUnmanaged(v, environment);
        if (f.direct_eval_parameter_environment.load(.acquire)) |environment| traceEnvIfUnmanaged(v, environment);
        traceFrameMappedParameters(f, v);
        const held = f.lockSlots(lock_slots);
        var slots = f.liveSlots(exec.ownsFrame(f));
        while (slots.next()) |slot| markValueInternal(v, "interpreter VM frame slot", slot.*);
        f.unlockSlots(held);
    }
}

fn traceActiveNativeRoots(machine: *interp.Interpreter, v: anytype) void {
    if (machine.gc_native_roots) |*first| {
        var current: ?*const jit.ActiveNativeRoots = first;
        while (current) |active| : (current = active.previous) {
            if (active.frame.bytecode_execution) |raw|
                traceExecRoots(@ptrCast(@alignCast(raw)), v);
            const map = active.currentMap() orelse continue;
            if (active.frame.slots) |slots| {
                var candidates = map.frame_pointer_slots;
                while (candidates != 0) {
                    const slot: u6 = @intCast(@ctz(candidates));
                    markValue(v, Value.fromRawBits(slots[slot]));
                    candidates &= candidates - 1;
                }
            }
            var results = map.operation_result_pointer_slots;
            while (results != 0) {
                const slot: u2 = @intCast(@ctz(results));
                markValue(v, Value.fromRawBits(active.frame.operation_result_bits[slot]));
                results &= results - 1;
            }
            if (active.frame.scratch) |scratch| {
                var candidates = map.scratch_pointer_slots;
                while (candidates != 0) {
                    const slot: u7 = @intCast(@ctz(candidates));
                    markValue(v, Value.fromRawBits(scratch[slot]));
                    candidates &= candidates - 1;
                }
            }
        }
    }
}

fn relocateExecRoots(exec: *vm.Exec, v: anytype) void {
    const epoch = current_relocate_epoch;
    if (epoch != 0) {
        if (exec.gc_relocate_epoch == epoch) return;
        exec.gc_relocate_epoch = epoch;
    }
    if (exec.chunk) |chunk| relocateChunk(chunk, v);
    for (exec.stack.items) |*slot| gc_relocation.rewriteValueSlot(v, slot);
    gc_relocation.rewriteValueSlot(v, &exec.acc);
    for (exec.scratch) |*slot| gc_relocation.rewriteValueSlot(v, slot);
    if (exec.parameter_rest_arguments) |arguments|
        for (arguments) |*argument| gc_relocation.rewriteValueSlot(v, argument);
    for (exec.binding_references) |*reference| switch (reference.*) {
        .environment => |*environment| {
            gc_relocation.rewriteRequiredSlot(v, Environment, environment);
            if (!environment.*.gc_managed) relocateEnv(environment.*, v);
        },
        .with_object, .global_object => |*object| gc_relocation.rewriteRequiredSlot(v, Object, object),
        .empty, .static, .unresolvable => {},
    };
    for (exec.handlers.items) |*handler| {
        gc_relocation.rewriteOptionalSlot(v, interp.Environment, &handler.environment);
        if (handler.environment) |env| if (!env.gc_managed) relocateEnv(env, v);
        gc_relocation.rewriteOptionalSlot(v, Object, &handler.code_owner);
    }
    gc_relocation.rewriteOptionalSlot(v, Object, &exec.saved_call_state.home_object);
    gc_relocation.rewriteOptionalSlot(v, Object, &exec.saved_call_state.super_ctor);
    gc_relocation.rewriteOptionalSlot(v, Object, &exec.saved_call_state.current_code_owner);
    gc_relocation.rewriteOptionalSlot(v, Environment, &exec.saved_call_state.pending_field_env);
    if (exec.saved_call_state.pending_field_env) |env| if (!env.gc_managed) relocateEnv(env, v);
    gc_relocation.rewriteValueSlot(v, &exec.saved_this);
    gc_relocation.rewriteValueSlot(v, &exec.saved_nt);
    gc_relocation.rewriteOptionalSlot(v, Object, &exec.saved_global);
    gc_relocation.rewriteOptionalSlot(v, Object, &exec.saved_call_state.import_meta_obj);
    gc_relocation.rewriteOptionalSlot(v, Object, &exec.saved_active_function);
    gc_relocation.rewriteOptionalSlot(v, Environment, &exec.saved_env);
    if (exec.saved_env) |env| if (!env.gc_managed) relocateEnv(env, v);
    gc_relocation.rewriteOptionalSlot(v, Environment, &exec.debug_environment);
    if (exec.debug_environment) |env| if (!env.gc_managed) relocateEnv(env, v);
    if (exec.saved_call_state.import_meta_slot) |slot| relocateImportMetaSlot(slot, v);
    if (exec.saved_this_cell) |cell| relocateThisCell(cell, v);
    relocateFrameChain(exec.frame, exec, v);
}

fn relocateActiveNativeRoots(machine: *interp.Interpreter, v: anytype) void {
    if (machine.gc_native_roots) |*first| {
        var current: ?*const jit.ActiveNativeRoots = first;
        while (current) |active| : (current = active.previous) {
            if (active.frame.bytecode_execution) |raw|
                relocateExecRoots(@ptrCast(@alignCast(raw)), v);
            const map = active.currentMap() orelse continue;
            // When `bytecode_frame != null`, `active.frame.slots` aliases the
            // bytecode Frame's slots already relocated by `relocateExecRoots`.
            if (active.frame.bytecode_frame == null) if (active.frame.slots) |slots| {
                var candidates = map.frame_pointer_slots;
                while (candidates != 0) {
                    const slot: u6 = @intCast(@ctz(candidates));
                    const value_slot: *Value = @ptrCast(@alignCast(&slots[slot]));
                    gc_relocation.rewriteValueSlot(v, value_slot);
                    candidates &= candidates - 1;
                }
            };
            var results = map.operation_result_pointer_slots;
            while (results != 0) {
                const slot: u2 = @intCast(@ctz(results));
                const value_slot: *Value = @ptrCast(@alignCast(&active.frame.operation_result_bits[slot]));
                gc_relocation.rewriteValueSlot(v, value_slot);
                results &= results - 1;
            }
            if (active.frame.scratch) |scratch| {
                var candidates = map.scratch_pointer_slots;
                while (candidates != 0) {
                    const slot: u7 = @intCast(@ctz(candidates));
                    const value_slot: *Value = @ptrCast(@alignCast(&scratch[slot]));
                    gc_relocation.rewriteValueSlot(v, value_slot);
                    candidates &= candidates - 1;
                }
            }
        }
    }
}

pub fn traceInterpreterRoots(machine: *interp.Interpreter, v: anytype) void {
    markManaged(v, machine.env);
    traceEnv(machine.env, v);
    // Async functions have no JavaScript generator wrapper: during their
    // initial synchronous drive this exact interpreter publication is the only
    // owner of the Generator cell itself. `running`/the native borrow pins its
    // address, while this edge keeps the payload and all of its children live.
    var active_generator = machine.gc_active_generators;
    while (active_generator) |root| : (active_generator = root.previous)
        v.mark(@as(*vm.Generator, @ptrCast(@alignCast(root.generator))));
    var tree_call = machine.gc_tree_call_roots;
    while (tree_call) |call| : (tree_call = call.previous) {
        v.mark(functionCell(call.function));
        traceFunction(call.function, v);
        for ([_]?*Environment{ call.environment, call.caller_environment }) |maybe_env| if (maybe_env) |env| {
            markManaged(v, env);
            traceEnv(env, v);
        };
        markValue(v, call.caller_return);
        markValue(v, call.caller_this);
        markValue(v, call.caller_new_target);
        markValue(v, call.callee_this);
        markValue(v, call.callee_new_target);
        v.mark(call.caller_home);
        v.mark(call.caller_super);
        v.mark(call.caller_global);
        v.mark(call.caller_import_meta);
        v.mark(call.caller_function);
        v.mark(call.caller_code_owner);
        if (call.caller_pending_field_env) |fe| traceEnvIfUnmanaged(v, fe);
        if (call.caller_this_cell) |cell| markValue(v, cell.value());
    }
    var operand_roots = machine.gc_operand_roots;
    while (operand_roots) |operands| : (operand_roots = operands.previous)
        for (operands.values) |operand| markValue(v, operand);
    // The legacy RegExp statics borrow these strings' bytes (see `RegExpLegacy`).
    markValue(v, machine.re_legacy.input_owner);
    markValue(v, machine.re_legacy.match_owner);
    // A tree tail call is prepared after its owning call's root record has been
    // published, but is consumed after that record is retired. Keep the pending
    // [[Call]] inputs live across that handoff (including a callee that triggers
    // collection before reading its arguments).
    if (machine.tree_tail_call) |tail| {
        markValue(v, tail.callee);
        for (tail.args) |argument| markValue(v, argument);
        markValue(v, tail.this_value);
    }
    // Active VM operand stacks: arena-backed, so their live `Value`s are
    // invisible to both the precise object graph and the conservative native
    // stack scan. The VM flushes `acc`/`ip` into each `Exec` at the safepoint
    // before collecting, so these reads are current.
    vm.traceActivationPool(machine.vm_activation_free, v);
    for (machine.gc_execs.items) |exec| traceExecRoots(exec, v);
    for (machine.gc_binding_reference_roots.items) |reference| switch (reference) {
        .environment => |environment| traceEnvIfUnmanaged(v, environment),
        .with_object, .global_object => |object| v.mark(object),
        .empty, .static, .unresolvable => {},
    };
    traceActiveNativeRoots(machine, v);
    for (machine.gc_wasm_roots.items) |roots| traceWasmExecutionRoots(roots, v);
    if (machine.microtasks) |q| {
        machine.lockMicrotasks();
        for (q.pendingItems()) |mt| traceMicrotask(mt, v);
        machine.unlockMicrotasks();
    }
    if (machine.next_ticks) |q| {
        machine.lockJobQueue(q);
        for (q.pendingItems()) |mt| traceMicrotask(mt, v);
        machine.unlockJobQueue(q);
    }
    if (machine.current_microtask) |mt| traceMicrotask(mt, v);
    for (machine.current_microtask_batch) |mt| traceMicrotask(mt, v);
    traceOuterMicrotaskRoots(machine.outer_microtask_roots, v);
    var uncaught_roots = machine.uncaught_exception_roots;
    while (uncaught_roots) |roots| : (uncaught_roots = roots.parent)
        markValue(v, roots.exception.*);
    var cleanup_roots = machine.finalization_cleanup_roots;
    while (cleanup_roots) |roots| : (cleanup_roots = roots.parent) {
        markValue(v, roots.registry);
        markValue(v, roots.callback);
        markValue(v, roots.held[0]);
    }
    var hold_job_roots = machine.current_hold_job_roots;
    while (hold_job_roots) |roots| : (hold_job_roots = roots.parent)
        for (roots.jobs) |job| jsthread.traceHoldJobRoot(job, v);
    if (machine.async_waiters) |waiters| {
        machine.lockRealm();
        defer machine.unlockRealm();
        for (waiters.items) |aw| markValue(v, aw.promise);
    }
    if (machine.async_waiter_completion) |completion| markValue(v, completion.promise);
    var stf_trace = machine.stack_trace_call_frame;
    while (stf_trace) |frame| : (stf_trace = frame.caller) {
        if (frame.code_owner) |owner| v.mark(owner);
    }
    jsthread.tracePropAsyncRoots(machine.current_prop_async_roots, v);
    // NOTE: the shared realm `finalization_cleanup_jobs` is intentionally NOT
    // traced here. Unlike the per-thread lists above, every interpreter's
    // `finalization_cleanup_jobs` aliases the one Context-owned queue, which the
    // collector already traces under `realm_lock` in `Binding.traceRoots` at
    // begin + every `concurrentMarkRound` re-scan + finish. Reading it here (off
    // the collector thread, at a mutator's publish safepoint) took no lock and
    // raced `drainFinalizationCleanupJobs`'s clear — a crash the parallel marker
    // only reaches once collections actually converge. See `Binding.traceRoots`.
    for (machine.gc_env_roots.items) |env| {
        markManaged(v, env);
        traceEnv(env, v);
    }
    if (machine.reusable_block_env) |env| {
        markManaged(v, env);
        traceEnv(env, v);
    }
    if (machine.reusable_call_env) |env| {
        markManaged(v, env);
        traceEnv(env, v);
    }
    for (machine.gc_temp_roots.items) |root| markValue(v, root);
    for (machine.gc_temp_promise_roots.items) |root| markManaged(v, root);
    for (machine.gc_object_reserve.items) |object| v.mark(object);
    for (machine.gc_string_reserve.items) |string| v.mark(string);
    var literal_it = machine.string_literal_cache.valueIterator();
    while (literal_it.next()) |literal| markValue(v, literal.*);
    var template_it = machine.template_cache.valueIterator();
    while (template_it.next()) |template| markValue(v, template.*);
    if (machine.tdz_marker) |o| v.mark(o);
    if (machine.global_object) |o| v.mark(o);
    var sym_it = machine.symbols.valueIterator();
    while (sym_it.next()) |sym| v.mark(sym.*);
    if (machine.call_state.import_meta_slot) |slot| {
        if (slot.load()) |o| v.mark(o);
    }
    if (machine.call_state.import_meta_obj) |o| v.mark(o);
    v.mark(machine.call_state.current_code_owner);
    markValue(v, machine.ret_value);
    markValue(v, machine.this_value);
    markValue(v, machine.exception);
    markValue(v, machine.embedder_async_context);
    markValue(v, machine.out_of_memory_exception);
    markValue(v, machine.new_target);
    if (machine.this_cell) |cell| markValue(v, cell.value());
    if (machine.active_native) |o| v.mark(o);
    if (machine.active_function) |o| v.mark(o);
    var call_frame = machine.active_call_frame;
    while (call_frame) |fr| : (call_frame = fr.caller) {
        v.mark(fr.func_obj);
        if (fr.arguments) |args| markValue(v, args);
        if (fr.lazy_func) |function| v.mark(functionCell(function));
        if (fr.lazy_env) |env| traceEnvIfUnmanaged(v, env);
        if (fr.lazy_vm_frame) |frame| traceCapturedFrame(frame, v);
        // Tree-walker frames read their snapshot from `gc_temp_roots`; VM
        // frames own a stable activation-local copy that must be traced here.
        if (fr.lazy_args_root == null)
            for (fr.lazy_args) |argument| markValue(v, argument);
    }
    // Inspector frames point at the real lexical environments and `this`
    // values used by suspended execution. Keep every caller scope alive during
    // the synchronous paused callback, including closure calls whose caller
    // environment is not in the callee's lexical parent chain.
    var debug_frame = machine.debug_call_frame;
    while (debug_frame) |fr| : (debug_frame = fr.caller) {
        markManaged(v, fr.environment);
        traceEnv(fr.environment, v);
        markValue(v, fr.this_value);
    }
    if (machine.debug_top_level_environment) |env| {
        markManaged(v, env);
        traceEnv(env, v);
    }
    if (machine.call_state.home_object) |o| v.mark(o);
    if (machine.call_state.super_ctor) |o| v.mark(o);
    if (machine.call_state.pending_field_env) |fe| traceEnvIfUnmanaged(v, fe);
    for (machine.with_stack.items) |o| v.mark(o);
}

/// Mutating companion to `traceInterpreterRoots`. The collector calls this
/// only after all interpreters have published and parked, so queue/frame/root
/// containers are stable and no mutator lock is taken here.
pub fn relocateInterpreterRoots(machine: *interp.Interpreter, v: anytype) void {
    relocateInterpreterRootsWithContext(machine, v, null);
}

fn relocateInterpreterRootsWithContext(machine: *interp.Interpreter, v: anytype, owner_ctx: ?*ContextMod.Context) void {
    gc_relocation.rewriteRequiredSlot(v, Environment, &machine.env);
    relocateEnv(machine.env, v);
    // The active Generator payload is address-pinned; `relocateGenerator` is
    // epoch-deduplicated so both root and cell relocation rewrite it once (#133).
    var active_generator = machine.gc_active_generators;
    while (active_generator) |root| : (active_generator = root.previous)
        relocateGenerator(@ptrCast(@alignCast(root.generator)), v);
    var tree_call = machine.gc_tree_call_roots;
    while (tree_call) |call| : (tree_call = call.previous) {
        rewriteFunctionSlot(v, &call.function);
        relocateFunction(call.function, v);
        gc_relocation.rewriteOptionalSlot(v, Environment, &call.environment);
        if (call.environment) |env| if (!env.gc_managed) relocateEnv(env, v);
        gc_relocation.rewriteRequiredSlot(v, Environment, &call.caller_environment);
        if (!call.caller_environment.gc_managed) relocateEnv(call.caller_environment, v);
        gc_relocation.rewriteValueSlot(v, &call.caller_return);
        gc_relocation.rewriteValueSlot(v, &call.caller_this);
        gc_relocation.rewriteValueSlot(v, &call.caller_new_target);
        gc_relocation.rewriteValueSlot(v, &call.callee_this);
        gc_relocation.rewriteValueSlot(v, &call.callee_new_target);
        gc_relocation.rewriteOptionalSlot(v, Object, &call.caller_home);
        gc_relocation.rewriteOptionalSlot(v, Object, &call.caller_super);
        gc_relocation.rewriteOptionalSlot(v, Object, &call.caller_global);
        gc_relocation.rewriteOptionalSlot(v, Object, &call.caller_import_meta);
        gc_relocation.rewriteOptionalSlot(v, Object, &call.caller_function);
        gc_relocation.rewriteOptionalSlot(v, Object, &call.caller_code_owner);
        gc_relocation.rewriteOptionalSlot(v, Environment, &call.caller_pending_field_env);
        if (call.caller_pending_field_env) |env| if (!env.gc_managed) relocateEnv(env, v);
        if (call.caller_this_cell) |cell| relocateThisCell(cell, v);
    }
    var operand_roots = machine.gc_operand_roots;
    while (operand_roots) |operands| : (operand_roots = operands.previous)
        for (operands.values) |*operand| gc_relocation.rewriteValueSlot(v, operand);
    gc_relocation.rewriteValueSlot(v, &machine.re_legacy.input_owner);
    gc_relocation.rewriteValueSlot(v, &machine.re_legacy.match_owner);
    vm.relocateActivationPool(machine.vm_activation_free, v);
    for (machine.gc_execs.items) |exec| relocateExecRoots(exec, v);
    if (machine.tree_tail_call) |*tail| {
        gc_relocation.rewriteValueSlot(v, &tail.callee);
        for (@constCast(tail.args)) |*argument| gc_relocation.rewriteValueSlot(v, argument);
        gc_relocation.rewriteValueSlot(v, &tail.this_value);
    }
    for (machine.gc_binding_reference_roots.items) |*reference| switch (reference.*) {
        .environment => |*environment| {
            gc_relocation.rewriteRequiredSlot(v, Environment, environment);
            if (!environment.*.gc_managed) relocateEnv(environment.*, v);
        },
        .with_object, .global_object => |*object| gc_relocation.rewriteRequiredSlot(v, Object, object),
        .empty, .static, .unresolvable => {},
    };
    relocateActiveNativeRoots(machine, v);
    for (machine.gc_wasm_roots.items) |roots| relocateWasmExecutionRoots(roots, v);
    // Skip queues aliasing the owning Context's queues (already relocated by
    // `relocateContextRoots`) to prevent double relocation (#132).
    if (machine.microtasks) |queue|
        if (owner_ctx == null or queue != &owner_ctx.?.microtasks)
            for (@constCast(queue.pendingItems())) |*task| relocateMicrotask(task, v);
    if (machine.next_ticks) |queue|
        if (owner_ctx == null or queue != &owner_ctx.?.next_ticks)
            for (@constCast(queue.pendingItems())) |*task| relocateMicrotask(task, v);
    if (machine.current_microtask) |*task| relocateMicrotask(task, v);
    for (@constCast(machine.current_microtask_batch)) |*task| relocateMicrotask(task, v);
    var outer_microtasks = machine.outer_microtask_roots;
    while (outer_microtasks) |roots| : (outer_microtasks = roots.parent) {
        if (roots.current) |*task| relocateMicrotask(task, v);
        for (roots.pending) |*task| relocateMicrotask(task, v);
    }
    var uncaught_roots = machine.uncaught_exception_roots;
    while (uncaught_roots) |roots| : (uncaught_roots = roots.parent)
        gc_relocation.rewriteValueSlot(v, roots.exception);
    var cleanup_roots = machine.finalization_cleanup_roots;
    while (cleanup_roots) |roots| : (cleanup_roots = roots.parent) {
        gc_relocation.rewriteValueSlot(v, &roots.registry);
        gc_relocation.rewriteValueSlot(v, &roots.callback);
        gc_relocation.rewriteValueSlot(v, &roots.held[0]);
    }
    var hold_job_roots = machine.current_hold_job_roots;
    while (hold_job_roots) |roots| : (hold_job_roots = roots.parent)
        for (roots.jobs) |job| jsthread.relocateHoldJobRoot(job, v);
    if (machine.async_waiters) |waiters|
        if (owner_ctx == null or waiters != &owner_ctx.?.async_waiters)
            for (waiters.items) |*waiter| gc_relocation.rewriteValueSlot(v, &waiter.promise);
    if (machine.async_waiter_completion) |*completion|
        gc_relocation.rewriteValueSlot(v, &completion.promise);
    var stf_reloc = machine.stack_trace_call_frame;
    while (stf_reloc) |frame| : (stf_reloc = frame.caller) {
        gc_relocation.rewriteOptionalSlot(v, value.Object, &frame.code_owner);
    }
    jsthread.relocatePropAsyncRoots(machine.current_prop_async_roots, v);
    for (machine.gc_env_roots.items) |*environment| {
        gc_relocation.rewriteRequiredSlot(v, Environment, environment);
        relocateEnv(environment.*, v);
    }
    if (machine.reusable_block_env != null) {
        gc_relocation.rewriteOptionalSlot(v, Environment, &machine.reusable_block_env);
        relocateEnv(machine.reusable_block_env.?, v);
    }
    if (machine.reusable_call_env != null) {
        gc_relocation.rewriteOptionalSlot(v, Environment, &machine.reusable_call_env);
        relocateEnv(machine.reusable_call_env.?, v);
    }
    for (machine.gc_temp_roots.items) |*root| gc_relocation.rewriteValueSlot(v, root);
    for (machine.gc_temp_promise_roots.items) |*root|
        gc_relocation.rewriteRequiredSlot(v, promise.Promise, root);
    for (machine.gc_object_reserve.items) |*object|
        gc_relocation.rewriteRequiredSlot(v, Object, object);
    for (machine.gc_string_reserve.items) |*string|
        gc_relocation.rewriteRequiredSlot(v, StringCell, string);
    var literal_it = machine.string_literal_cache.valueIterator();
    while (literal_it.next()) |literal| gc_relocation.rewriteValueSlot(v, literal);
    var template_it = machine.template_cache.valueIterator();
    while (template_it.next()) |template| gc_relocation.rewriteValueSlot(v, template);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.tdz_marker);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.global_object);
    var symbol_it = machine.symbols.valueIterator();
    while (symbol_it.next()) |symbol|
        gc_relocation.rewriteRequiredSlot(v, Object, symbol);
    if (machine.call_state.import_meta_slot) |slot| relocateImportMetaSlot(slot, v);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.call_state.import_meta_obj);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.call_state.current_code_owner);
    gc_relocation.rewriteValueSlot(v, &machine.ret_value);
    gc_relocation.rewriteValueSlot(v, &machine.this_value);
    gc_relocation.rewriteValueSlot(v, &machine.exception);
    gc_relocation.rewriteValueSlot(v, &machine.embedder_async_context);
    gc_relocation.rewriteValueSlot(v, &machine.out_of_memory_exception);
    gc_relocation.rewriteValueSlot(v, &machine.new_target);
    if (machine.this_cell) |cell| relocateThisCell(cell, v);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.active_native);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.active_function);
    var call_frame = machine.active_call_frame;
    while (call_frame) |frame| : (call_frame = frame.caller) {
        gc_relocation.rewriteRequiredSlot(v, Object, &frame.func_obj);
        gc_relocation.rewriteOptionalValueSlot(v, &frame.arguments);
        if (frame.lazy_func) |*function| rewriteFunctionSlot(v, function);
        gc_relocation.rewriteOptionalSlot(v, Environment, &frame.lazy_env);
        if (frame.lazy_env) |env| if (!env.gc_managed) relocateEnv(env, v);
        gc_relocation.rewriteOptionalSlot(v, vm.Frame, &frame.lazy_vm_frame);
        if (frame.lazy_vm_frame) |lazy_frame| relocateCapturedFrame(lazy_frame, v);
        if (frame.lazy_args_root == null)
            for (@constCast(frame.lazy_args)) |*argument|
                gc_relocation.rewriteValueSlot(v, argument);
    }
    var debug_frame = machine.debug_call_frame;
    while (debug_frame) |frame| : (debug_frame = frame.caller) {
        gc_relocation.rewriteRequiredSlot(v, Environment, &frame.environment);
        relocateEnv(frame.environment, v);
        gc_relocation.rewriteValueSlot(v, &frame.this_value);
    }
    gc_relocation.rewriteOptionalSlot(v, Environment, &machine.debug_top_level_environment);
    if (machine.debug_top_level_environment) |environment| relocateEnv(environment, v);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.call_state.home_object);
    gc_relocation.rewriteOptionalSlot(v, Object, &machine.call_state.super_ctor);
    gc_relocation.rewriteOptionalSlot(v, Environment, &machine.call_state.pending_field_env);
    if (machine.call_state.pending_field_env) |env| if (!env.gc_managed) relocateEnv(env, v);
    for (machine.with_stack.items) |*object|
        gc_relocation.rewriteRequiredSlot(v, Object, object);
}

test "tree call roots trace and rewrite suspended caller state" {
    var old_envs: [2]Environment = @splat(.{ .arena = std.testing.allocator, .gc_managed = true });
    var new_envs = old_envs;
    var old_objects: [10]Object = @splat(.{});
    var new_objects = old_objects;
    var body: ast.Node = .undefined_lit;
    // A Function lives in its function object's cell; the cell is what moves.
    var old_closure_cell: ClosureCell = undefined;
    var new_closure_cell: ClosureCell = undefined;
    const old_function = closureFunction(@ptrCast(&old_closure_cell));
    old_function.* = interp.Function{ .params = &.{}, .body = &body, .is_expr_body = true, .closure = &old_envs[0] };
    new_closure_cell = old_closure_cell;
    const new_function = closureFunction(@ptrCast(&new_closure_cell));
    var caller_cell = interp.ThisCell.init(Value.obj(&old_objects[8]), true);
    var active_cell = interp.ThisCell.init(Value.obj(&old_objects[9]), true);
    var roots = interp.TreeCallRoots{
        .previous = null,
        .function = old_function,
        .environment = &old_envs[0],
        .caller_environment = &old_envs[1],
        .caller_return = Value.obj(&old_objects[0]),
        .caller_this = Value.obj(&old_objects[1]),
        .caller_home = &old_objects[2],
        .caller_super = &old_objects[3],
        .caller_new_target = Value.obj(&old_objects[4]),
        .caller_global = &old_objects[5],
        .caller_import_meta = &old_objects[6],
        .caller_function = &old_objects[7],
        .caller_this_cell = &caller_cell,
    };
    var machine = interp.Interpreter{ .arena = std.testing.allocator, .env = &old_envs[0], .root_shape = undefined, .gc_tree_call_roots = &roots, .this_cell = &active_cell };
    const Visitor = struct {
        old_envs: *[2]Environment,
        new_envs: *[2]Environment,
        old_objects: *[10]Object,
        new_objects: *[10]Object,
        old_function_cell: *anyopaque,
        new_function_cell: *anyopaque,
        seen: std.AutoHashMap(usize, void),

        pub fn concurrent(_: *@This()) bool {
            return false;
        }

        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected cell pointer"),
            };
            self.seen.put(@intFromPtr(cell), {}) catch @panic("trace test allocation failed");
        }

        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old_envs, 0..) |*env, i| if (old == @as(*anyopaque, @ptrCast(env))) return &self.new_envs[i];
            for (self.old_objects, 0..) |*object, i| if (old == @as(*anyopaque, @ptrCast(object))) return &self.new_objects[i];
            if (old == self.old_function_cell) return self.new_function_cell;
            return old;
        }
    };
    var visitor = Visitor{ .old_envs = &old_envs, .new_envs = &new_envs, .old_objects = &old_objects, .new_objects = &new_objects, .old_function_cell = @ptrCast(&old_closure_cell), .new_function_cell = @ptrCast(&new_closure_cell), .seen = .init(std.testing.allocator) };
    defer visitor.seen.deinit();
    traceInterpreterRoots(&machine, &visitor);
    try std.testing.expectEqual(@as(usize, 13), visitor.seen.count());
    for (&old_objects) |*object| try std.testing.expect(visitor.seen.contains(@intFromPtr(object)));
    for (&old_envs) |*env| try std.testing.expect(visitor.seen.contains(@intFromPtr(env)));
    try std.testing.expect(visitor.seen.contains(@intFromPtr(&old_closure_cell)));
    relocateInterpreterRoots(&machine, &visitor);
    try std.testing.expectEqual(new_function, roots.function);
    try std.testing.expectEqual(&new_envs[0], roots.function.closure);
    try std.testing.expectEqual(&new_envs[0], roots.environment.?);
    try std.testing.expectEqual(&new_envs[1], roots.caller_environment);
    try std.testing.expectEqual(&new_objects[0], roots.caller_return.asObj());
    try std.testing.expectEqual(&new_objects[1], roots.caller_this.asObj());
    try std.testing.expectEqual(&new_objects[2], roots.caller_home.?);
    try std.testing.expectEqual(&new_objects[3], roots.caller_super.?);
    try std.testing.expectEqual(&new_objects[4], roots.caller_new_target.asObj());
    try std.testing.expectEqual(&new_objects[5], roots.caller_global.?);
    try std.testing.expectEqual(&new_objects[6], roots.caller_import_meta.?);
    try std.testing.expectEqual(&new_objects[7], roots.caller_function.?);
    try std.testing.expectEqual(&new_objects[8], caller_cell.value().asObj());
    try std.testing.expectEqual(&new_objects[9], active_cell.value().asObj());
}

test "microtask nested checkpoints trace and relocate every outer job" {
    const context = try ContextMod.Context.create(std.testing.allocator);
    defer context.destroy();
    var machine = context.interpreter();
    var old_objects: [4]Object = @splat(.{});
    var new_objects = old_objects;
    var jobs: [4]promise.Microtask = undefined;
    for (&jobs, &old_objects) |*job, *object| job.* = promise.Microtask.initCallback(Value.obj(object));
    var outer = interp.MicrotaskRootFrame{ .current = jobs[0], .pending = jobs[1..2], .parent = null };
    var inner = interp.MicrotaskRootFrame{ .current = jobs[2], .pending = jobs[3..4], .parent = &outer };
    machine.outer_microtask_roots = &inner;
    const Visitor = struct {
        old: *[4]Object,
        new: *[4]Object,
        seen: [4]bool = @splat(false),

        pub fn concurrent(_: *@This()) bool {
            return false;
        }

        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected cell pointer"),
            };
            for (self.old, 0..) |*object, i|
                if (@intFromPtr(cell) == @intFromPtr(object)) {
                    self.seen[i] = true;
                };
        }

        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, i|
                if (old == @as(*anyopaque, @ptrCast(object))) return &self.new[i];
            return old;
        }
    };
    var visitor = Visitor{ .old = &old_objects, .new = &new_objects };
    traceInterpreterRoots(&machine, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(seen);
    try std.testing.expectEqual(@as(usize, 4 * @sizeOf(promise.Microtask)), machine.preciseJobRootBytes());
    relocateInterpreterRoots(&machine, &visitor);
    try std.testing.expectEqual(&new_objects[0], outer.current.?.payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[1], outer.pending[0].payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[2], inner.current.?.payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[3], inner.pending[0].payload.callback.asObj());
    visitor.seen = @splat(false);
    machine.outer_microtask_roots = null;
    traceInterpreterRoots(&machine, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(!seen);
}

test "nested native operand frames are traced and relocated in place" {
    const context = try ContextMod.Context.create(std.testing.allocator);
    defer context.destroy();
    var machine = context.interpreter();
    var old_objects: [3]Object = @splat(.{});
    var new_objects = old_objects;
    // An immediate shares a frame with cells and must pass through untouched.
    var outer_values = [2]Value{ Value.obj(&old_objects[0]), Value.num(7) };
    var inner_values = [2]Value{ Value.obj(&old_objects[1]), Value.obj(&old_objects[2]) };
    var outer = interp.OperandRoots{ .previous = null, .values = &outer_values };
    var inner = interp.OperandRoots{ .previous = &outer, .values = &inner_values };
    machine.gc_operand_roots = &inner;
    const Visitor = struct {
        old: *[3]Object,
        new: *[3]Object,
        seen: [3]bool = @splat(false),

        pub fn concurrent(_: *@This()) bool {
            return false;
        }

        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected cell pointer"),
            };
            for (self.old, 0..) |*object, i|
                if (@intFromPtr(cell) == @intFromPtr(object)) {
                    self.seen[i] = true;
                };
        }

        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, i|
                if (old == @as(*anyopaque, @ptrCast(object))) return &self.new[i];
            return old;
        }
    };
    var visitor = Visitor{ .old = &old_objects, .new = &new_objects };
    traceInterpreterRoots(&machine, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(seen);
    relocateInterpreterRoots(&machine, &visitor);
    try std.testing.expectEqual(&new_objects[0], outer_values[0].asObj());
    try std.testing.expectEqual(@as(f64, 7), outer_values[1].asNum());
    try std.testing.expectEqual(&new_objects[1], inner_values[0].asObj());
    try std.testing.expectEqual(&new_objects[2], inner_values[1].asObj());
    // A retired frame contributes nothing.
    visitor.seen = @splat(false);
    machine.gc_operand_roots = null;
    traceInterpreterRoots(&machine, &visitor);
    for (visitor.seen) |seen| try std.testing.expect(!seen);
}

test "realm root relocation rewrites active interpreter containers" {
    const context = try ContextMod.Context.create(std.testing.allocator);
    defer context.destroy();
    var machine = context.interpreter();
    var old_objects: [29]Object = undefined;
    var new_objects: [29]Object = undefined;
    var old_string = StringCell{ .bytes = "old", .hash = strcell.uninternedHashState("old") };
    var new_string = StringCell{ .bytes = "new", .hash = strcell.uninternedHashState("new") };
    var old_promise = promise.Promise{ .gc_owned = true };
    var new_promise = promise.Promise{ .gc_owned = true };
    var old_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var new_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var old_cached_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var new_cached_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var old_cached_call_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };
    var new_cached_call_environment = Environment{ .arena = std.testing.allocator, .gc_managed = true };

    machine.ret_value = Value.obj(&old_objects[0]);
    machine.this_value = Value.obj(&old_objects[1]);
    machine.exception = Value.obj(&old_objects[2]);
    machine.new_target = Value.obj(&old_objects[3]);
    machine.tdz_marker = &old_objects[4];
    machine.global_object = &old_objects[5];
    machine.active_native = &old_objects[6];
    machine.active_function = &old_objects[7];
    machine.call_state.home_object = &old_objects[8];
    machine.call_state.super_ctor = &old_objects[9];
    var import_meta = interp.ImportMetaSlot.init(&old_objects[10]);
    machine.call_state.import_meta_slot = &import_meta;
    try machine.gc_temp_roots.append(machine.arena, Value.obj(&old_objects[11]));
    try machine.gc_temp_promise_roots.append(machine.arena, &old_promise);
    try machine.gc_object_reserve.append(machine.arena, &old_objects[12]);
    try machine.gc_string_reserve.append(machine.arena, &old_string);
    try machine.with_stack.append(machine.arena, &old_objects[13]);
    var literal_node: ast.Node = .undefined_lit;
    try machine.string_literal_cache.put(machine.arena, &machine, @intFromPtr(&literal_node), Value.obj(&old_objects[14]));
    var template_node: ast.Node = .undefined_lit;
    try machine.template_cache.put(machine.arena, &machine, @intFromPtr(&template_node), Value.obj(&old_objects[28]));
    machine.symbol_index_hash_context = .{ .seed = 0x5359_4d42_4f4c_0001 };
    try machine.symbols.putContext(machine.arena, "root-symbol", &old_objects[15], machine.symbol_index_hash_context.?);

    var operand_stack = [_]Value{ Value.obj(&old_objects[16]), Value.obj(&old_objects[17]) };
    var pending_rest_arguments = [_]Value{Value.obj(&old_objects[27])};
    var frame_slots = [_]Value{Value.obj(&old_objects[19])};
    var frame = vm.Frame{
        .slots = &frame_slots,
        .parent = null,
        .closure_environment = &old_environment,
    };
    frame.direct_eval_environment.store(&old_environment, .release);
    frame.direct_eval_parameter_environment.store(&old_environment, .release);
    var saved_import_meta = interp.ImportMetaSlot.init(&old_objects[10]);
    var saved_this_cell = interp.ThisCell.init(Value.obj(&old_objects[1]), true);
    var execution = vm.Exec{
        .stack = .{ .items = &operand_stack, .capacity = operand_stack.len },
        .acc = Value.obj(&old_objects[18]),
        .frame = &frame,
        .saved_call_state = .{
            .home_object = &old_objects[25],
            .super_ctor = &old_objects[26],
            .import_meta_slot = &saved_import_meta,
            .import_meta_obj = &old_objects[10],
        },
        .saved_this = Value.obj(&old_objects[1]),
        .saved_nt = Value.obj(&old_objects[3]),
        .saved_env = &old_environment,
        .saved_global = &old_objects[5],
        .saved_this_cell = &saved_this_cell,
        .saved_active_function = &old_objects[7],
        .debug_environment = &old_environment,
        .parameter_rest_arguments = &pending_rest_arguments,
    };
    try machine.gc_execs.append(machine.arena, &execution);
    try machine.gc_env_roots.append(machine.arena, &old_environment);
    machine.reusable_block_env = &old_cached_environment;
    machine.reusable_call_env = &old_cached_call_environment;
    var debug_frame = interp.DebugCallFrame{
        .function_name = "debug",
        .environment = &old_environment,
        .this_value = Value.obj(&old_objects[20]),
        .strict = true,
    };
    machine.debug_call_frame = &debug_frame;
    machine.debug_top_level_environment = &old_environment;

    var native_frame_slots = [_]Value{ Value.obj(&old_objects[21]), Value.obj(&old_objects[22]) };
    var native_scratch: [70]u64 = @splat(Value.undef().rawBits());
    native_scratch[0] = Value.obj(&old_objects[23]).rawBits();
    native_scratch[69] = Value.obj(&old_objects[24]).rawBits();
    var native_frame = jit.NativeFrame{
        .slots = @ptrCast(native_frame_slots[0..].ptr),
        .scratch = native_scratch[0..].ptr,
        .deopt_index = 0,
    };
    const native_maps = try jit.StackMapMetadata.create(std.testing.allocator, &.{.{
        .deopt_index = 0,
        .frame_pointer_slots = 0b01,
        .scratch_pointer_slots = @as(u128, 1) << 69,
    }});
    defer native_maps.destroy();
    machine.gc_native_roots = .{
        .frame = &native_frame,
        .stack_maps = native_maps,
        .frame_slot_count = native_frame_slots.len,
        .scratch_slot_count = native_scratch.len,
    };

    const ReserveTrace = struct {
        target: *StringCell,
        seen: bool = false,

        pub fn concurrent(_: *@This()) bool {
            return false;
        }

        pub fn mark(self: *@This(), maybe: anytype) void {
            const cell = switch (@typeInfo(@TypeOf(maybe))) {
                .optional => maybe orelse return,
                .pointer => maybe,
                else => @compileError("expected cell pointer"),
            };
            if (@intFromPtr(cell) == @intFromPtr(self.target)) self.seen = true;
        }
    };
    var reserve_trace = ReserveTrace{ .target = &old_string };
    traceInterpreterRoots(&machine, &reserve_trace);
    try std.testing.expect(reserve_trace.seen);

    const Plan = struct {
        old_objects: *[29]Object,
        new_objects: *[29]Object,
        old_environment: *Environment,
        new_environment: *Environment,
        old_cached_environment: *Environment,
        new_cached_environment: *Environment,
        old_cached_call_environment: *Environment,
        new_cached_call_environment: *Environment,
        old_promise: *promise.Promise,
        new_promise: *promise.Promise,
        old_string: *StringCell,
        new_string: *StringCell,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            if (old == @as(*anyopaque, @ptrCast(self.old_environment)))
                return @ptrCast(self.new_environment);
            if (old == @as(*anyopaque, @ptrCast(self.old_cached_environment)))
                return @ptrCast(self.new_cached_environment);
            if (old == @as(*anyopaque, @ptrCast(self.old_cached_call_environment)))
                return @ptrCast(self.new_cached_call_environment);
            if (old == @as(*anyopaque, @ptrCast(self.old_promise)))
                return @ptrCast(self.new_promise);
            if (old == @as(*anyopaque, @ptrCast(self.old_string)))
                return @ptrCast(self.new_string);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_environment = &old_environment,
        .new_environment = &new_environment,
        .old_cached_environment = &old_cached_environment,
        .new_cached_environment = &new_cached_environment,
        .old_cached_call_environment = &old_cached_call_environment,
        .new_cached_call_environment = &new_cached_call_environment,
        .old_promise = &old_promise,
        .new_promise = &new_promise,
        .old_string = &old_string,
        .new_string = &new_string,
    };
    relocateInterpreterRoots(&machine, &plan);

    try std.testing.expectEqual(&new_objects[0], machine.ret_value.asObj());
    try std.testing.expectEqual(&new_objects[1], machine.this_value.asObj());
    try std.testing.expectEqual(&new_objects[2], machine.exception.asObj());
    try std.testing.expectEqual(&new_objects[3], machine.new_target.asObj());
    try std.testing.expectEqual(&new_objects[4], machine.tdz_marker.?);
    try std.testing.expectEqual(&new_objects[5], machine.global_object.?);
    try std.testing.expectEqual(&new_objects[6], machine.active_native.?);
    try std.testing.expectEqual(&new_objects[7], machine.active_function.?);
    try std.testing.expectEqual(&new_objects[8], machine.call_state.home_object.?);
    try std.testing.expectEqual(&new_objects[9], machine.call_state.super_ctor.?);
    try std.testing.expectEqual(&new_objects[10], import_meta.load().?);
    try std.testing.expectEqual(&new_objects[11], machine.gc_temp_roots.items[0].asObj());
    try std.testing.expectEqual(&new_promise, machine.gc_temp_promise_roots.items[0]);
    try std.testing.expectEqual(&new_objects[12], machine.gc_object_reserve.items[0]);
    try std.testing.expectEqual(&new_string, machine.gc_string_reserve.items[0]);
    try std.testing.expectEqual(&new_objects[13], machine.with_stack.items[0]);
    try std.testing.expectEqual(&new_objects[14], machine.string_literal_cache.get(&machine, @intFromPtr(&literal_node)).?.asObj());
    try std.testing.expectEqual(&new_objects[28], machine.template_cache.get(&machine, @intFromPtr(&template_node)).?.asObj());
    try std.testing.expectEqual(&new_objects[15], machine.symbols.getContext("root-symbol", machine.symbol_index_hash_context.?).?);
    try std.testing.expectEqual(&new_objects[16], operand_stack[0].asObj());
    try std.testing.expectEqual(&new_objects[17], operand_stack[1].asObj());
    try std.testing.expectEqual(&new_objects[18], execution.acc.asObj());
    try std.testing.expectEqual(&new_objects[27], pending_rest_arguments[0].asObj());
    try std.testing.expectEqual(&new_objects[19], frame_slots[0].asObj());
    try std.testing.expectEqual(&new_environment, frame.closure_environment.?);
    try std.testing.expectEqual(&new_environment, frame.direct_eval_environment.load(.acquire).?);
    try std.testing.expectEqual(&new_environment, frame.direct_eval_parameter_environment.load(.acquire).?);
    try std.testing.expectEqual(&new_objects[25], execution.saved_call_state.home_object.?);
    try std.testing.expectEqual(&new_objects[26], execution.saved_call_state.super_ctor.?);
    try std.testing.expectEqual(&new_objects[1], execution.saved_this.asObj());
    try std.testing.expectEqual(&new_objects[3], execution.saved_nt.asObj());
    try std.testing.expectEqual(&new_environment, execution.saved_env.?);
    try std.testing.expectEqual(&new_objects[5], execution.saved_global.?);
    try std.testing.expectEqual(&new_objects[10], saved_import_meta.load().?);
    try std.testing.expectEqual(&new_objects[10], execution.saved_call_state.import_meta_obj.?);
    try std.testing.expectEqual(&new_objects[1], saved_this_cell.value().asObj());
    try std.testing.expectEqual(&new_objects[7], execution.saved_active_function.?);
    try std.testing.expectEqual(&new_environment, execution.debug_environment.?);
    try std.testing.expectEqual(&new_environment, machine.gc_env_roots.items[0]);
    try std.testing.expectEqual(&new_cached_environment, machine.reusable_block_env.?);
    try std.testing.expectEqual(&new_cached_call_environment, machine.reusable_call_env.?);
    try std.testing.expectEqual(&new_environment, debug_frame.environment);
    try std.testing.expectEqual(&new_objects[20], debug_frame.this_value.asObj());
    try std.testing.expectEqual(&new_environment, machine.debug_top_level_environment.?);
    try std.testing.expectEqual(&new_objects[21], native_frame_slots[0].asObj());
    try std.testing.expectEqual(&old_objects[22], native_frame_slots[1].asObj());
    try std.testing.expectEqual(&old_objects[23], Value.fromRawBits(native_scratch[0]).asObj());
    try std.testing.expectEqual(&new_objects[24], Value.fromRawBits(native_scratch[69]).asObj());
}

test "realm root relocation rewrites Context registries and embedder handles" {
    const context = try ContextMod.Context.create(std.testing.allocator);
    defer context.destroy();

    var old_objects: [18]Object = undefined;
    var new_objects: [18]Object = undefined;
    var old_promises: [4]promise.Promise = .{ .{}, .{}, .{}, .{} };
    var new_promises: [4]promise.Promise = .{ .{}, .{}, .{}, .{} };

    const saved_global = context.global_object;
    const saved_tdz = context.tdz_marker;
    const saved_constructors = context.c_api_builtin_constructors;
    const saved_oom = context.reserved_thread_oom_error;
    const saved_private_exception = context.private_pending_exception_root;
    const saved_async_context = context.private_async_context;
    const saved_exception = context.exception;
    defer {
        context.global_object = saved_global;
        context.tdz_marker = saved_tdz;
        context.c_api_builtin_constructors = saved_constructors;
        context.reserved_thread_oom_error = saved_oom;
        context.private_pending_exception_root = saved_private_exception;
        context.private_async_context = saved_async_context;
        context.exception = saved_exception;
        _ = context.env.removeVar("__gc_relocation_context_root__");
    }
    context.global_object = &old_objects[0];
    context.tdz_marker = &old_objects[1];
    context.c_api_builtin_constructors[0] = Value.obj(&old_objects[2]);
    context.reserved_thread_oom_error = Value.obj(&old_objects[3]);
    var exception_value = Value.obj(&old_objects[4]);
    var encoded_exception_value = exception_value;
    context.private_pending_exception_root = .{ .value = &exception_value, .encoded_value = &encoded_exception_value };
    context.private_async_context = Value.obj(&old_objects[16]);
    context.exception = Value.obj(&old_objects[17]);
    try context.env.put("__gc_relocation_context_root__", Value.obj(&old_objects[5]));

    var microtask_items = [_]promise.Microtask{promise.Microtask.initCallback(Value.obj(&old_objects[6]))};
    var next_tick_items = [_]promise.Microtask{promise.Microtask.initCallback(Value.obj(&old_objects[7]))};
    const saved_microtasks = context.microtasks.items;
    const saved_microtask_head = context.microtasks.head;
    const saved_next_ticks = context.next_ticks.items;
    const saved_next_tick_head = context.next_ticks.head;
    defer {
        context.microtasks.items = saved_microtasks;
        context.microtasks.head = saved_microtask_head;
        context.next_ticks.items = saved_next_ticks;
        context.next_ticks.head = saved_next_tick_head;
    }
    context.microtasks.items = .fromOwnedSlice(&microtask_items);
    context.microtasks.head = 0;
    context.next_ticks.items = .fromOwnedSlice(&next_tick_items);
    context.next_ticks.head = 0;

    old_promises[0].awaiting_activation_or_rejection_link = .{ .rejection_next = &old_promises[1] };
    old_promises[0].rejection_linked.store(true, .monotonic);
    old_promises[1].awaiting_activation_or_rejection_link = .{ .rejection_next = null };
    old_promises[1].rejection_linked.store(true, .monotonic);
    old_promises[2].awaiting_activation_or_rejection_link = .{ .rejection_next = &old_promises[3] };
    old_promises[2].rejection_linked.store(true, .monotonic);
    old_promises[3].awaiting_activation_or_rejection_link = .{ .rejection_next = null };
    old_promises[3].rejection_linked.store(true, .monotonic);
    var async_waiters = [_]interp.AsyncWaiterEntry{.{ .id = 1, .promise = Value.obj(&old_objects[8]) }};
    var timer_args = [_]Value{Value.obj(&old_objects[10])};
    var timer = ContextMod.Context.TimerRecord{
        .id = 1,
        .owner = &context.microtasks,
        .callback = Value.obj(&old_objects[9]),
        .args = &timer_args,
        .delay_ns = 0,
        .deadline_ns = 0,
        .sequence = 1,
        .repeat = false,
    };
    var timers = [_]*ContextMod.Context.TimerRecord{&timer};
    var finalization_jobs = [_]*Object{&old_objects[11]};
    const PrototypeFinish = struct {
        fn finish(_: *value.CApiClassPrototypeOwner) void {}
    };
    var prototype_owner = value.CApiClassPrototypeOwner{
        .class_ref = undefined,
        .object = &old_objects[12],
        .finish_fn = PrototypeFinish.finish,
    };
    var prototypes = [_]*value.CApiClassPrototypeOwner{&prototype_owner};
    var boxed = Value.obj(&old_objects[13]);
    var handles = [_]ContextMod.Context.CApiHandle{.{ .ref = &boxed, .count = 1 }};
    var strong_root = ContextMod.Context.PrivateStrongRoot{ .value = Value.obj(&old_objects[14]) };
    var strong_roots = [_]*ContextMod.Context.PrivateStrongRoot{&strong_root};
    var weak_root = ContextMod.Context.PrivateWeakRoot{};
    weak_root.target.store(&old_objects[15], .release);
    var weak_roots = [_]*ContextMod.Context.PrivateWeakRoot{&weak_root};

    const saved_unhandled = context.unhandled_rejections;
    const saved_handled = context.handled_rejections;
    const saved_async_waiters = context.async_waiters;
    const saved_timers = context.timers;
    const saved_finalization_jobs = context.finalization_cleanup_jobs;
    const saved_prototypes = context.c_api_class_prototypes;
    const saved_handles = context.c_api_handles;
    const saved_strong_roots = context.private_strong_roots;
    const saved_weak_roots = context.private_weak_roots;
    defer {
        context.unhandled_rejections = saved_unhandled;
        context.handled_rejections = saved_handled;
        context.async_waiters = saved_async_waiters;
        context.timers = saved_timers;
        context.finalization_cleanup_jobs = saved_finalization_jobs;
        context.c_api_class_prototypes = saved_prototypes;
        context.c_api_handles = saved_handles;
        context.private_strong_roots = saved_strong_roots;
        context.private_weak_roots = saved_weak_roots;
    }
    context.unhandled_rejections = .{ .head = &old_promises[0], .tail = &old_promises[1], .len = 2 };
    context.handled_rejections = .{ .head = &old_promises[2], .tail = &old_promises[3], .len = 2 };
    context.async_waiters = .fromOwnedSlice(&async_waiters);
    context.timers = .fromOwnedSlice(&timers);
    context.finalization_cleanup_jobs = .fromOwnedSlice(&finalization_jobs);
    context.c_api_class_prototypes = .fromOwnedSlice(&prototypes);
    context.c_api_handles = .fromOwnedSlice(&handles);
    context.private_strong_roots = .fromOwnedSlice(&strong_roots);
    context.private_weak_roots = .fromOwnedSlice(&weak_roots);

    const Plan = struct {
        old_objects: *[18]Object,
        new_objects: *[18]Object,
        old_promises: *[4]promise.Promise,
        new_promises: *[4]promise.Promise,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            for (self.old_promises, 0..) |*promise_cell, index|
                if (old == @as(*anyopaque, @ptrCast(promise_cell)))
                    return @ptrCast(&self.new_promises[index]);
            return old;
        }
    };
    const plan = Plan{
        .old_objects = &old_objects,
        .new_objects = &new_objects,
        .old_promises = &old_promises,
        .new_promises = &new_promises,
    };
    relocateContextRoots(context, &plan);

    try std.testing.expectEqual(&new_objects[0], context.global_object);
    try std.testing.expectEqual(&new_objects[1], context.tdz_marker);
    try std.testing.expectEqual(&new_objects[2], context.c_api_builtin_constructors[0].asObj());
    try std.testing.expectEqual(&new_objects[3], context.reserved_thread_oom_error.?.asObj());
    try std.testing.expectEqual(&new_objects[4], exception_value.asObj());
    try std.testing.expectEqual(&new_objects[4], encoded_exception_value.asObj());
    try std.testing.expectEqual(&new_objects[16], context.private_async_context.asObj());
    try std.testing.expectEqual(&new_objects[5], context.env.get("__gc_relocation_context_root__").?.asObj());
    try std.testing.expectEqual(&new_objects[6], microtask_items[0].payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[7], next_tick_items[0].payload.callback.asObj());
    try std.testing.expectEqual(&new_promises[0], context.unhandled_rejections.head.?);
    try std.testing.expectEqual(&new_promises[1], context.unhandled_rejections.tail.?);
    try std.testing.expectEqual(@as(usize, 2), context.unhandled_rejections.pendingLen());
    try std.testing.expectEqual(&new_promises[2], context.handled_rejections.head.?);
    try std.testing.expectEqual(&new_promises[3], context.handled_rejections.tail.?);
    try std.testing.expectEqual(@as(usize, 2), context.handled_rejections.pendingLen());
    try std.testing.expectEqual(&new_objects[8], async_waiters[0].promise.asObj());
    try std.testing.expectEqual(&new_objects[9], timer.callback.asObj());
    try std.testing.expectEqual(&new_objects[10], timer_args[0].asObj());
    try std.testing.expectEqual(&new_objects[11], context.finalization_cleanup_jobs.items[0]);
    try std.testing.expectEqual(&new_objects[12], prototype_owner.object);
    try std.testing.expectEqual(&new_objects[13], boxed.asObj());
    try std.testing.expectEqual(&new_objects[14], strong_root.value.asObj());
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&new_objects[15])), weak_root.target.load(.acquire));
    try std.testing.expectEqual(&new_objects[17], context.exception.?.asObj());
}

fn traceWasmSlot(slot: value.WasmSlot, v: anytype) void {
    switch (slot) {
        .externref, .hostref => |root| markValue(v, root),
        .exnref => |exception| if (exception) |ex| traceWasmException(v, ex),
        .gcref => |reference| if (reference) |root| {
            const Marker = struct {
                fn mark(raw: *anyopaque, child: Value) void {
                    const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
                    markValue(visitor, child);
                }
            };
            root.trace(root, @ptrCast(v), Marker.mark);
        },
        .externalized_gcref => |root| root.trace(root, @ptrCast(v), struct {
            fn mark(raw: *anyopaque, child: Value) void {
                const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
                markValue(visitor, child);
            }
        }.mark),
        .numeric, .vector, .funcref, .i31ref, .externalized_i31 => {},
    }
}

fn traceWasmExecutionRoots(roots: *const value.WasmExecutionRoots, v: anytype) void {
    for (roots.stack) |slot| traceWasmSlot(slot, v);
    for (roots.locals) |slot| traceWasmSlot(slot, v);
    for (roots.exceptions) |exception| traceWasmException(v, exception);
}

fn relocateWasmSlot(slot: *value.WasmSlot, v: anytype) void {
    const Rewriter = struct {
        fn rewrite(raw: *anyopaque, root: *Value) void {
            const visitor: @TypeOf(v) = @ptrCast(@alignCast(raw));
            gc_relocation.rewriteValueSlot(visitor, root);
        }
    };
    switch (slot.*) {
        .externref, .hostref => |*root| gc_relocation.rewriteValueSlot(v, root),
        .exnref => |exception| if (exception) |root| relocateWasmException(v, root),
        .gcref => |reference| if (reference) |root|
            relocateWasmGcRef(v, root, Rewriter.rewrite),
        .externalized_gcref => |root| relocateWasmGcRef(v, root, Rewriter.rewrite),
        .numeric, .vector, .funcref, .i31ref, .externalized_i31 => {},
    }
}

fn relocateWasmExecutionRoots(roots: *value.WasmExecutionRoots, v: anytype) void {
    for (@constCast(roots.stack)) |*slot| relocateWasmSlot(slot, v);
    for (@constCast(roots.locals)) |*slot| relocateWasmSlot(slot, v);
    for (roots.exceptions) |exception| relocateWasmException(v, exception);
}

/// A `Visitor`-shaped adapter that routes every root it is handed through the
/// insertion write barrier (`gc_runtime.barrier` → the active heap's
/// `writeBarrier`) instead of the marker-private `mark_stack`. This is how a
/// *running* mutator publishes its own roots into a concurrent parallel mark
/// (issue #1 M3): the barrier shades each cell grey and hands it to the marker
/// through the lock-guarded `barrier_buf`, which is the only mutator→marker
/// channel that is safe to touch off the collector thread. Marking is idempotent
/// (a re-shaded cell's CAS just fails), so publishing already-marked roots is
/// cheap. The transitive trace is the marker's job — this only greys the cells
/// the interpreter holds *directly*.
const RootPublishVisitor = struct {
    pub fn mark(_: *RootPublishVisitor, cell: ?*anyopaque) void {
        gc_runtime.barrier(cell);
    }
    // Roots are strong; weak edges are reconciled by the marker at the
    // world-stopped finish, so a publishing mutator must not shade them.
    pub fn markWeak(_: *RootPublishVisitor, _: *?*anyopaque) void {}
    pub fn markWeakAtomic(_: *RootPublishVisitor, _: *std.atomic.Value(?*anyopaque)) void {}
    // The interpreter root set is precise; no conservative words to publish.
    pub fn markConservativeWord(_: *RootPublishVisitor, _: usize) void {}
    pub fn markConservativeWords(_: *RootPublishVisitor, _: [*]const usize, _: usize) void {}
    pub fn deferToFinish(_: *RootPublishVisitor, _: *anyopaque) void {}
    // Always true: publication only happens during a concurrent mark, and this
    // makes `traceEnv` read binding tables under `binding_lock` for the HB edge.
    pub fn concurrent(_: *RootPublishVisitor) bool {
        return true;
    }
    // `barrier` validates the cell itself (magic check), so accept any pointer.
    pub fn isManaged(_: *RootPublishVisitor, cell: ?*anyopaque) bool {
        return cell != null;
    }
    pub fn isMarked(_: *RootPublishVisitor, _: ?*anyopaque) bool {
        return false;
    }
};

/// Publish a running interpreter's precise roots into the active concurrent
/// marker, **from the thread that owns `machine`, at a GC safepoint** (between
/// bytecodes, holding no per-structure lock). Each root cell is shaded through
/// the insertion barrier (`barrier_buf`), so the collector thread can keep
/// draining without ever reading this thread's live VM/native stack. Only the
/// owner can scan its own running stack soundly — this is the per-mutator side
/// of the parallel-GC root handshake (`src/root_handshake.zig`).
/// Shade any active generator owned by `machine` that has not yet been
/// published for `generation`. Called both from `publishInterpreterRoots` and
/// when a peer that already published `generation` later resumes a generator
/// before the parallel cycle finishes.
pub fn publishActiveGeneratorRoots(machine: *interp.Interpreter, generation: u64) void {
    var pv = RootPublishVisitor{};
    var active_generator = machine.gc_active_generators;
    while (active_generator) |root| : (active_generator = root.previous) {
        if (!root.publication_owned.load(.acquire)) continue;
        const generator: *vm.Generator = @ptrCast(@alignCast(root.generator));
        if (generator.gc_published_gen.load(.acquire) == generation) continue;
        generator.lockTraceRequests();
        traceGenerator(generator, &pv);
        generator.unlockTraceRequests();
        // Publish the complete child shading before handing the Generator cell
        // to the marker through the barrier buffer.
        generator.gc_published_gen.store(generation, .release);
        pv.mark(generator);
    }
}

/// Shade every edge held by a generator right before releasing its concurrent
/// execution ownership (`gc_publication_owner_active = false`), so a concurrent
/// or parallel marker that skipped the running generator never sweeps white
/// objects pushed onto its stack before suspension (#158).
pub fn barrierGeneratorOnSuspend(generator: *vm.Generator) void {
    const raw = active_heap orelse return;
    const h: *Heap = @ptrCast(@alignCast(raw));
    if (!h.marking.load(.acquire)) return;
    var pv = RootPublishVisitor{};
    generator.lockTraceRequests();
    traceGenerator(generator, &pv);
    generator.unlockTraceRequests();
}

pub fn publishInterpreterRoots(machine: *interp.Interpreter, generation: u64) void {
    var pv = RootPublishVisitor{};
    // A running peer must publish an activation's transitive children itself.
    // Merely greying the Generator cell would make the collector encounter live
    // mutable VM state and permanently defer it, which forbids parallel finish.
    // The owner is stopped at this exact safepoint; async-generator request
    // publication remains independently serialized by its queue lock.
    publishActiveGeneratorRoots(machine, generation);
    // Unused reserve cells are only safe to keep while no concurrent/parallel
    // marker is active; discard them before publishing interpreter roots so
    // the background marker never races lock-free unpublished initialization.
    machine.gc_object_reserve.clearRetainingCapacity();
    machine.gc_string_reserve.clearRetainingCapacity();
    traceInterpreterRoots(machine, &pv);
}

/// Rewrite every precise Context root after weak pruning and while all realm
/// mutators are stopped. Native stacks discovered conservatively are pinned by
/// the relocation plan rather than rewritten here; all typed realm-owned slots
/// mirror `Binding.traceRoots` below.
pub fn relocateContextRoots(ctx: *ContextMod.Context, v: anytype) void {
    gc_relocation.rewriteRequiredSlot(v, Object, &ctx.global_object);
    gc_relocation.rewriteRequiredSlot(v, Object, &ctx.tdz_marker);
    gc_relocation.rewriteOptionalSlot(v, Object, &ctx.module_source_object);
    for (&ctx.c_api_builtin_constructors) |*constructor|
        gc_relocation.rewriteValueSlot(v, constructor);
    gc_relocation.rewriteOptionalValueSlot(v, &ctx.reserved_thread_oom_error);
    var exc_slots: [4]*Value = undefined;
    var exc_slot_count: usize = 0;
    for ([_]?ContextMod.Context.PrivateExceptionRoot{ ctx.private_pending_exception_root, ctx.private_termination_exception_root }) |maybe_root| {
        if (maybe_root) |root| {
            var seen_val = false;
            for (exc_slots[0..exc_slot_count]) |prev| if (prev == root.value) {
                seen_val = true;
                break;
            };
            if (!seen_val) {
                gc_relocation.rewriteValueSlot(v, root.value);
                exc_slots[exc_slot_count] = root.value;
                exc_slot_count += 1;
            }
            if (root.encoded_value) |slot| {
                var seen_enc = false;
                for (exc_slots[0..exc_slot_count]) |prev| if (prev == slot) {
                    seen_enc = true;
                    break;
                };
                if (!seen_enc) {
                    gc_relocation.rewriteValueSlot(v, slot);
                    exc_slots[exc_slot_count] = slot;
                    exc_slot_count += 1;
                }
            }
        }
    }
    gc_relocation.rewriteValueSlot(v, &ctx.private_async_context);
    gc_relocation.rewriteValueSlot(v, &ctx.re_legacy.input_owner);
    gc_relocation.rewriteValueSlot(v, &ctx.re_legacy.match_owner);
    inline for (.{ .string, .template }) |kind| {
        var literals = ctx.realm_literal_caches.valueIterator(kind);
        while (literals.next()) |literal| gc_relocation.rewriteValueSlot(v, literal);
    }
    relocateEnv(&ctx.env, v);
    vm.relocateActivationPool(ctx.vm_activation_pool, v);
    for (ctx.shared_function_code.entries.items) |code|
        if (code.chunk()) |chunk| relocateChunk(chunk, v);

    for (ctx.microtasks.pendingItems()) |*task| relocateMicrotask(task, v);
    for (ctx.next_ticks.pendingItems()) |*task| relocateMicrotask(task, v);

    gc_relocation.rewriteOptionalSlot(v, promise.Promise, &ctx.unhandled_rejections.head);
    gc_relocation.rewriteOptionalSlot(v, promise.Promise, &ctx.unhandled_rejections.tail);
    gc_relocation.rewriteOptionalSlot(v, promise.Promise, &ctx.handled_rejections.head);
    gc_relocation.rewriteOptionalSlot(v, promise.Promise, &ctx.handled_rejections.tail);
    relocateModuleGraph(&ctx.module_registry, v);
    if (ctx.mod_cache) |cache|
        if (cache != &ctx.module_registry) relocateModuleGraph(cache, v);
    for (ctx.async_waiters.items) |*waiter|
        gc_relocation.rewriteValueSlot(v, &waiter.promise);
    for (ctx.timers.items) |timer| {
        gc_relocation.rewriteValueSlot(v, &timer.callback);
        for (timer.args) |*argument| gc_relocation.rewriteValueSlot(v, argument);
    }
    for (ctx.finalization_cleanup_jobs.items[ctx.finalization_cleanup_head..]) |*registry|
        gc_relocation.rewriteRequiredSlot(v, Object, registry);
    for (ctx.kept_objects.items) |*kept| gc_relocation.rewriteValueSlot(v, kept);
    for (ctx.c_api_class_prototypes.items) |prototype|
        gc_relocation.rewriteRequiredSlot(v, Object, &prototype.object);
    for (ctx.c_api_handles.items) |handle| {
        // Each stable Boxed handle aliases its first field (`Value`). Skip any
        // slot already rewritten via the pending/termination exception roots.
        const slot: *Value = @ptrCast(@alignCast(handle.ref));
        var slot_seen = false;
        for (exc_slots[0..exc_slot_count]) |prev| if (prev == slot) {
            slot_seen = true;
            break;
        };
        if (!slot_seen) gc_relocation.rewriteValueSlot(v, slot);
        if (handle.encoded_value) |alias| {
            var alias_seen = (alias == slot);
            if (!alias_seen) {
                for (exc_slots[0..exc_slot_count]) |prev| if (prev == alias) {
                    alias_seen = true;
                    break;
                };
            }
            if (!alias_seen) gc_relocation.rewriteValueSlot(v, alias);
        }
    }
    for (ctx.protected_values.items) |handle|
        gc_relocation.rewriteValueSlot(v, &handle.value);
    for (ctx.private_strong_roots.items) |root| {
        gc_relocation.rewriteValueSlot(v, &root.value);
        // Mirror `root.value` rather than resolving `alias` independently so
        // an alias shared with `c_api_handles` is never double-relocated (#141).
        if (root.boxed_slot) |alias| alias.* = root.value;
    }
    for (ctx.abort_signal_timeout_owners.items) |owner| {
        if (!owner.rooted and owner.weak_object.load(.acquire) == null) {
            // Unrooted AbortSignal died in weak pruning; never rewrite dead
            // pointers before `afterSweep` unlinks the owner (#130).
            owner.root.value = Value.undef();
            if (owner.timeout) |timeout| timeout.signal = null;
            continue;
        }
        gc_relocation.rewriteRequiredSlot(v, Object, &owner.object);
        owner.weak_object.store(@ptrCast(owner.object), .release);
        if (!owner.rooted) owner.root.value = Value.obj(owner.object);
        if (owner.timeout) |timeout| timeout.signal = @ptrCast(owner.object);
    }
    for (ctx.private_weak_roots.items) |root|
        gc_relocation.rewriteAtomicPointerSlot(v, &root.target);

    if (ctx.gil) |g| jsthread.relocateGilTaskRoots(g, v);
    for (ctx.js_threads.items) |record|
        jsthread.relocateThreadRecordRoots(record, v);
    for (ctx.active_interpreters.items) |machine|
        relocateInterpreterRootsWithContext(machine, v, ctx);
    if (ctx.gil) |g| {
        for (g.prop_waiters.items) |raw|
            jsthread.relocatePropTicketRoot(raw, v);
        for (g.prop_async.items) |raw|
            jsthread.relocatePropAsyncTicketRoot(raw, v);
    }
    gc_relocation.rewriteOptionalValueSlot(v, &ctx.exception);
}

fn StalePointerVisitor(comptime PlanPointer: type) type {
    return struct {
        plan: PlanPointer,

        fn check(self: *@This(), cell: ?*anyopaque) void {
            const pointer = cell orelse return;
            std.debug.assert(!self.plan.moved(pointer));
        }

        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            self.check(cell);
        }
        pub fn markWeak(self: *@This(), slot: *?*anyopaque) void {
            self.check(slot.*);
        }
        pub fn markWeakAtomic(self: *@This(), slot: *std.atomic.Value(?*anyopaque)) void {
            self.check(slot.load(.acquire));
        }
        pub fn isMarked(self: *@This(), cell: ?*anyopaque) bool {
            self.check(cell);
            return cell != null;
        }
        pub fn isManaged(self: *@This(), cell: ?*anyopaque) bool {
            self.check(cell);
            return cell != null;
        }
        pub fn concurrent(_: *@This()) bool {
            return false;
        }
        pub fn deferToFinish(self: *@This(), cell: *anyopaque) void {
            self.check(cell);
        }
        pub fn markConservativeWord(_: *@This(), _: usize) void {}
        pub fn markConservativeWords(_: *@This(), _: [*]const usize, _: usize) void {}
    };
}

fn verifyObjectWeakRelocation(o: *Object, v: anytype) void {
    const cold = o.coldState() orelse return;
    if (o.is_weak and (o.is_map or o.is_set)) {
        if (cold.collection_state.load(.acquire)) |collection| {
            std.debug.assert(collection.weak_index.count() == collection.weak_entries.items.len);
            for (collection.weak_entries.items) |entry| {
                v.mark(entry.key);
                markValue(v, entry.value);
            }
        }
    }
    if (o.behavior.is_finalization_registry) {
        if (cold.finalization_records) |records| for (records.list.items) |record| {
            if (record.taken) continue;
            v.mark(record.target);
            markValue(v, record.held);
            v.mark(record.token);
        };
    }
}

fn verifyObjectWasmRelocation(o: *Object, v: anytype) void {
    const cold = o.coldState() orelse return;
    const Verifier = struct {
        fn verify(gc_context: ?*anyopaque, callback: ?value.WasmGcTraceRootsFn, visitor: @TypeOf(v)) void {
            const context = gc_context orelse return;
            const verify_callback = callback orelse return;
            const Marker = struct {
                fn mark(raw: *anyopaque, child: Value) void {
                    const stale_visitor: @TypeOf(visitor) = @ptrCast(@alignCast(raw));
                    markValue(stale_visitor, child);
                }
            };
            verify_callback(context, @ptrCast(visitor), Marker.mark);
        }
    };
    switch (cold.rare_tag.load(.acquire)) {
        .wasm_table => if (cold.rare.wasm_table.gc_state) |state| Verifier.verify(state.context, state.verify, v),
        .wasm_global => if (cold.rare.wasm_global.gc_state) |state| Verifier.verify(state.context, state.verify, v),
        else => {},
    }
}

// ---- The binding the collector instantiates over -------------------------

/// A tiny stateful binding the collector instantiates over: it just wraps the
/// `*Context` whose roots it traces, so the heap's `ctx: *Binding` indirects to
/// the realm. (Keeping the collector's `Binding`-is-the-ctx contract unchanged
/// means no edit to the shared `zig-gc` library.) Trace logic is the free
/// functions above; root/finalize read `self.context`.
pub const Binding = struct {
    context: *ContextMod.Context,
    relocate_pass_epoch: u64 = 0,
    relocate_pass_active_epoch: u64 = 0,

    pub const Kind = CellKind;

    pub fn collectionPhaseBoundary(self: *Binding, boundary: gc.CollectionPhaseBoundary) void {
        // Sweep and relocation recycle cell addresses, which bytecode binding
        // caches hold without tracing. Retire them before any can be reused.
        _ = interp.binding_cache_epoch.fetchAdd(1, .release);
        self.context.recordGcCollectionPhase(boundary);
    }

    pub fn recoverAllocationFailure(self: *Binding) bool {
        const state = self.context.gc_state orelse return false;
        const realm = state.realms.liveRealmForId(currentRealmId()) orelse return false;
        return realm.collectForAllocationFailure(currentInterpreter());
    }

    fn realmForCell(self: *Binding, cell: *anyopaque) ?*ContextMod.Context {
        const state = self.context.gc_state orelse return null;
        // A heap that has never admitted a sibling attributes every cell to
        // its immutable owner. Avoid backing-address and registry lookup locks
        // for the common independent-context finalization path.
        if (!state.realms.requiresCellRouting()) return self.context;
        const backing = self.context.gc_cell_backing orelse return null;
        const realm_id = backing.realmIdForCellAddress(@intFromPtr(cell));
        return state.realms.realmForId(realm_id);
    }

    /// Optional zig-gc fast membership hook. The reusable cell backing can
    /// validate an allocation-start address without touching candidate memory;
    /// zig-gc still checks live header magic and retains its hash/list fallback
    /// for delegated allocations and bindings without this hook.
    pub fn ownsCellAllocation(self: *Binding, allocation: *anyopaque) bool {
        const backing = self.context.gc_cell_backing orelse return false;
        return backing.ownsCellAllocation(allocation);
    }

    /// Publish owned-slot classification only after zig-gc has initialized the
    /// complete header. The backing's bucket lock supplies the release/acquire
    /// edge to conservative classifiers on peer threads.
    pub fn publishCellAllocation(self: *Binding, allocation: *anyopaque, total: usize) void {
        const backing = self.context.gc_cell_backing orelse unreachable;
        backing.publishCellAllocationForRealm(allocation, total, currentRealmId());
    }

    /// Amortize publication synchronization for the VM's same-size object
    /// allocation batches while preserving the same header-before-bit order.
    pub fn publishCellAllocationBatch(self: *Binding, payloads: []*anyopaque, total: usize, payload_offset: usize) void {
        const backing = self.context.gc_cell_backing orelse unreachable;
        backing.publishCellAllocationBatchForRealm(payloads, total, payload_offset, currentRealmId());
    }

    /// Withdraw classification before zig-gc clears/finalizes/reuses a header.
    pub fn unpublishCellAllocation(self: *Binding, allocation: *anyopaque, total: usize) void {
        const backing = self.context.gc_cell_backing orelse unreachable;
        backing.unpublishCellAllocationDuringSweep(allocation, total);
    }

    /// A successful eligible-size allocation necessarily came from the cell
    /// slab: this backing fails rather than delegating when slab growth OOMs.
    pub fn usesOwnedCellStorage(_: *Binding, total: usize) bool {
        return ContextMod.GcCellBacking.usesCellSlab(total);
    }

    /// Optional zig-gc batch-backing hook. Same-kind cell batches share one
    /// size-class lock while their slabs remain private; zig-gc still owns all
    /// header initialization and metadata publication.
    pub fn allocateCellBatch(self: *Binding, total: usize, out: []*anyopaque) usize {
        const backing = self.context.gc_cell_backing orelse return 0;
        return backing.allocateCellBatch(total, out);
    }

    pub fn reserveRelocationCell(self: *Binding, total: usize) ?*anyopaque {
        const backing = self.context.gc_cell_backing orelse return null;
        return backing.reserveRelocationCell(total);
    }

    pub fn releaseRelocationReservation(self: *Binding, allocation: *anyopaque, total: usize) void {
        const backing = self.context.gc_cell_backing orelse unreachable;
        backing.releaseRelocationReservation(allocation, total);
    }

    pub fn commitRelocationCell(self: *Binding, old: *anyopaque, new: *anyopaque, total: usize) void {
        const backing = self.context.gc_cell_backing orelse unreachable;
        backing.commitRelocationCell(old, new, total);
    }

    /// Optional zig-gc sweep hook. Dead cells are already finalized and
    /// unlinked; return a bounded same-size run under one backing lock.
    pub fn freeCellStorageBatch(self: *Binding, total: usize, allocations: []*anyopaque) void {
        const backing = self.context.gc_cell_backing orelse unreachable;
        backing.freeCellStorageBatch(total, allocations);
    }

    /// Optional zig-gc weak-pass gate. Runtime constructors publish the
    /// Context's monotonic bit before weak semantic state becomes observable.
    pub fn hasWeakWork(self: *Binding) bool {
        const state = self.context.gc_state orelse return self.context.gc_weak_work.load(.acquire);
        state.realms.acquire();
        defer state.realms.release();
        if (state.realms.owner.gc_weak_work.load(.acquire)) return true;
        for (state.realms.siblings.items) |realm|
            if (realm.gc_weak_work.load(.acquire)) return true;
        for (state.realms.retiring.items) |realm|
            if (realm.gc_weak_work.load(.acquire)) return true;
        for (state.realms.bootstrapping.items) |realm|
            if (realm.gc_weak_work.load(.acquire)) return true;
        return false;
    }

    pub fn classifyConservativeInterior(self: *Binding, address: usize) gc.InteriorOwnership {
        const backing = self.context.gc_cell_backing orelse return .outside;
        return backing.classifyConservativeInterior(address);
    }

    pub fn allCellsUseOwnedStorage(_: *Binding) bool {
        return true;
    }

    /// `Context.compactGarbage` opens this token only after rejecting every
    /// unrewritable native/JIT/conservative boundary. The backing then selects
    /// only tail cells that can move into a smaller dense chunk prefix; pinned
    /// prefix cells still use the exact rewrite dispatch below for their edges.
    pub fn canRelocate(self: *Binding, cell: *anyopaque, kind: Kind) bool {
        if (!self.context.gc_relocation_active.load(.acquire)) return false;
        if (!cellAddressIsRelocatable(cell, kind)) return false;
        const backing = self.context.gc_cell_backing orelse return false;
        return backing.shouldRelocateCell(cell);
    }

    /// Nursery relocation is selected by zig-gc's exact survivor set rather
    /// than the old-generation tail plan. The Context token still proves that
    /// every live execution root can be rewritten; all managed cells use the
    /// owned backing, whose reservation hook supplies failure atomicity.
    pub fn canRelocateYoung(self: *Binding, cell: *anyopaque, kind: Kind) bool {
        return self.context.gc_relocation_active.load(.acquire) and
            self.context.gc_cell_backing != null and cellAddressIsRelocatable(cell, kind);
    }

    fn cellAddressIsRelocatable(cell: *anyopaque, kind: Kind) bool {
        // Native code and eval views retain typed frame/interior slot pointers.
        // Pin the owner address while still relocating every movable child.
        if (kind == .frame) return false;
        if (kind == .generator) {
            const generator: *vm.Generator = @ptrCast(@alignCast(cell));
            return !generator.native_resume_active.load(.acquire) and
                generator.native_async_borrows.load(.acquire) == 0 and
                !generator.running.load(.acquire);
        }
        return true;
    }

    pub fn relocateRoots(self: *Binding, v: anytype) void {
        // Keep the per-Binding epoch active across both `relocateRoots` and the
        // subsequent `relocateCell` calls in this relocation pass (#131).
        self.relocate_pass_epoch +%= 1;
        if (self.relocate_pass_epoch == 0) self.relocate_pass_epoch = 1;
        self.relocate_pass_active_epoch = self.relocate_pass_epoch;
        const prev_epoch = current_relocate_epoch;
        current_relocate_epoch = self.relocate_pass_active_epoch;
        value.wasm_relocate_epoch.store(self.relocate_pass_active_epoch, .release);
        defer {
            current_relocate_epoch = prev_epoch;
            value.wasm_relocate_epoch.store(prev_epoch, .release);
        }

        const state = self.context.gc_state orelse {
            relocateContextRoots(self.context, v);
            return;
        };
        state.realms.acquire();
        defer state.realms.release();
        relocateContextRoots(state.realms.owner, v);
        for (state.realms.siblings.items) |realm| relocateContextRoots(realm, v);
        for (state.realms.bootstrapping.items) |realm| {
            if (realm.gc_bootstrap_roots_ready.load(.acquire)) relocateContextRoots(realm, v);
        }
        // Retiring realms may still hold protected handles, C-API handles,
        // timeout owners, and weak roots across `error.RealmCellsRemain` retries.
        for (state.realms.retiring.items) |realm| {
            for (realm.protected_values.items) |handle|
                gc_relocation.rewriteValueSlot(v, &handle.value);
            for (realm.c_api_handles.items) |handle| {
                const slot: *Value = @ptrCast(@alignCast(handle.ref));
                gc_relocation.rewriteValueSlot(v, slot);
                if (handle.encoded_value) |alias| if (alias != slot) gc_relocation.rewriteValueSlot(v, alias);
            }
            for (realm.abort_signal_timeout_owners.items) |owner| {
                if (!owner.rooted and owner.weak_object.load(.acquire) == null) {
                    owner.root.value = Value.undef();
                    if (owner.timeout) |timeout| timeout.signal = null;
                    continue;
                }
                gc_relocation.rewriteRequiredSlot(v, Object, &owner.object);
                owner.weak_object.store(@ptrCast(owner.object), .release);
                if (!owner.rooted) owner.root.value = Value.obj(owner.object);
                if (owner.timeout) |timeout| timeout.signal = @ptrCast(owner.object);
            }
            for (realm.private_weak_roots.items) |root|
                gc_relocation.rewriteAtomicPointerSlot(v, &root.target);
        }
    }

    pub fn relocateCell(self: *Binding, cell: *anyopaque, kind: Kind, v: anytype) void {
        const prev_epoch = current_relocate_epoch;
        current_relocate_epoch = self.relocate_pass_active_epoch;
        value.wasm_relocate_epoch.store(self.relocate_pass_active_epoch, .release);
        defer {
            current_relocate_epoch = prev_epoch;
            value.wasm_relocate_epoch.store(prev_epoch, .release);
        }
        switch (kind) {
            .object => relocateObject(@ptrCast(@alignCast(cell)), v),
            .string => relocateString(@ptrCast(@alignCast(cell)), v),
            .environment => relocateEnv(@ptrCast(@alignCast(cell)), v),
            .function => relocateFunction(@ptrCast(@alignCast(cell)), v),
            .bound_fn => relocateBoundFn(@ptrCast(@alignCast(cell)), v),
            .promise => relocatePromise(@ptrCast(@alignCast(cell)), v),
            .generator => relocateGenerator(@ptrCast(@alignCast(cell)), v),
            .iter_helper => relocateIterHelper(@ptrCast(@alignCast(cell)), v),
            .module_ns => relocateModuleNs(@ptrCast(@alignCast(cell)), v),
            .frame => relocateCapturedFrame(cell, v),
        }
    }

    pub fn verifyRelocationRoots(self: *Binding, plan: anytype) void {
        var verifier = StalePointerVisitor(@TypeOf(plan)){ .plan = plan };
        self.traceRoots(&verifier);
        if (builtin.is_test) _ = relocation_verifications_for_testing.fetchAdd(1, .monotonic);
    }

    pub fn verifyRelocationCell(_: *Binding, cell: *anyopaque, kind: Kind, plan: anytype) void {
        var verifier = StalePointerVisitor(@TypeOf(plan)){ .plan = plan };
        Binding.trace(cell, kind, &verifier);
        if (kind == .object) {
            const object: *Object = @ptrCast(@alignCast(cell));
            traceObjectEphemeron(object, &verifier);
            verifyObjectWeakRelocation(object, &verifier);
            verifyObjectWasmRelocation(object, &verifier);
        }
        if (builtin.is_test) _ = relocation_verifications_for_testing.fetchAdd(1, .monotonic);
    }

    /// Persistent roots reachable from the realm plus registered active
    /// Interpreter execution roots at quiescent checkpoints.
    pub fn traceRoots(self: *Binding, v: anytype) void {
        const state = self.context.gc_state orelse {
            traceRealmRoots(self.context, v, self.context.gc_par_collector.load(.acquire), self.context.gc_scan_native_stack);
            return;
        };
        state.realms.acquire();
        defer state.realms.release();
        const heap_owner = state.realms.owner;
        const owner_par = heap_owner.gc_par_collector.load(.acquire);
        // Scan the collecting thread's native stack once per `traceRoots` on the
        // heap owner rather than re-scanning it for each sibling realm.
        traceRealmRoots(heap_owner, v, owner_par, heap_owner.gc_scan_native_stack);
        for (state.realms.siblings.items) |realm| traceRealmRoots(realm, v, owner_par, false);
        for (state.realms.bootstrapping.items) |realm| {
            if (realm.gc_bootstrap_roots_ready.load(.acquire)) traceRealmRoots(realm, v, owner_par, false);
        }
        // Retiring realms may retain live host handles and weak roots across
        // `error.RealmCellsRemain` retries; keep them traced until drained.
        for (state.realms.retiring.items) |realm| {
            realm.realmLock();
            for (realm.protected_values.items) |handle| markValue(v, handle.value);
            for (realm.c_api_handles.items) |handle| {
                const slot: *const Value = @ptrCast(@alignCast(handle.ref));
                markValue(v, slot.*);
                if (handle.encoded_value) |alias| markValue(v, alias.*);
            }
            for (realm.abort_signal_timeout_owners.items) |owner| {
                if (owner.rooted) v.mark(owner.object) else v.markWeakAtomic(&owner.weak_object);
            }
            for (realm.private_weak_roots.items) |root| v.markWeakAtomic(&root.target);
            realm.realmUnlock();
        }
    }

    fn traceRealmRoots(ctx: *ContextMod.Context, v: anytype, par: ?*interp.Interpreter, scan_native_stack: bool) void {
        @setEvalBranchQuota(10_000);
        // Mid-script collection: conservatively root the collecting thread's
        // live native stack + spilled callee-saved registers, which hold the
        // tree-walker's `Value` locals and the VM's transient accumulator. Only
        // enabled (`scan_native_stack`) for a guarded mid-script collect;
        // quiescent collection keeps it off and stays precise. See
        // `stack_scan.zig` and docs/threads/P7-gc-design.md.
        if (scan_native_stack) {
            _ = stack_scan.scan(v);
            // Plus every parked peer thread's published range (the multi-thread
            // safepoint protocol): their stacks are frozen. Cooperative no-GIL
            // collection also opts in here after every peer has entered
            // `joinCooperativeGcRequest`; that path keeps `beginPark` active
            // until the request closes, so tree-walker locals hidden beneath a
            // nested VM call remain roots even though precise interpreter state
            // names only the callee environment. The non-blocking parallel
            // collector leaves `gc_scan_parked_stacks` false and continues to
            // use precise publication/direct parked-interpreter tracing below.
            if (ctx.gc_scan_parked_stacks) if (ctx.gil) |g| {
                const me = stack_scan.parkRecord();
                g.lockParkRecords();
                defer g.unlockParkRecords();
                for (g.park_records.items) |rec| {
                    if (rec == me) continue;
                    if (stack_scan.isParked(rec)) stack_scan.scanRecord(rec, v);
                }
            };
        }
        // Under a *parallel* collection (`par` set, the elected collector
        // interpreter) we read each shared realm list under the same lock its
        // mutators take, and trace only the collector's own interpreter + parked
        // peers precisely — running peers self-publish their roots through the
        // insertion barrier (see `Context.driveParallelCollection`).
        v.mark(ctx.global_object);
        v.mark(ctx.tdz_marker);
        if (ctx.module_source_object) |mso| v.mark(mso);
        for (ctx.c_api_builtin_constructors) |constructor| markValue(v, constructor);
        if (ctx.reserved_thread_oom_error) |err| markValue(v, err);
        markValue(v, ctx.private_async_context);
        traceEnv(&ctx.env, v); // the global environment is embedded by value (binding_lock)
        vm.traceActivationPool(ctx.vm_activation_pool, v);

        if (par != null) ctx.lockMicrotasks();
        for (ctx.microtasks.pendingItems()) |mt| traceMicrotask(mt, v);
        if (par != null) ctx.unlockMicrotasks();
        if (par != null) ctx.next_ticks.acquire();
        for (ctx.next_ticks.pendingItems()) |mt| traceMicrotask(mt, v);
        if (par != null) ctx.next_ticks.release();

        // Rejection queues + `async_waiters` + public `timers` +
        // protected/C-API handles + `finalization_cleanup_jobs` share
        // `realm_lock` (taken by their mutators only under parallel_js). The
        // queue traversal marks every intrusive node; `tracePromise` therefore
        // does not treat the overlaid rejection successor as an independent edge.
        ctx.realmLock();
        markValue(v, ctx.re_legacy.input_owner);
        markValue(v, ctx.re_legacy.match_owner);
        inline for (.{ .string, .template }) |kind| {
            var literals = ctx.realm_literal_caches.valueIterator(kind);
            while (literals.next()) |literal| markValue(v, literal.*);
        }
        for ([_]?ContextMod.Context.PrivateExceptionRoot{ ctx.private_pending_exception_root, ctx.private_termination_exception_root }) |maybe_root| {
            if (maybe_root) |root| {
                markValue(v, root.value.*);
                if (root.encoded_value) |slot| markValue(v, slot.*);
            }
        }
        var unhandled = ctx.unhandled_rejections.iterator();
        while (unhandled.next()) |rejected| markManaged(v, rejected);
        var handled = ctx.handled_rejections.iterator();
        while (handled.next()) |handled_promise| markManaged(v, handled_promise);
        traceModuleGraph(&ctx.module_registry, v);
        if (ctx.mod_cache) |cache|
            if (cache != &ctx.module_registry) traceModuleGraph(cache, v);
        for (ctx.async_waiters.items) |aw| markValue(v, aw.promise);
        for (ctx.timers.items) |timer| {
            markValue(v, timer.callback);
            for (timer.args) |arg| markValue(v, arg);
        }
        for (ctx.finalization_cleanup_jobs.items[ctx.finalization_cleanup_head..]) |registry| v.mark(registry);
        for (ctx.kept_objects.items) |kept| markValue(v, kept);
        for (ctx.c_api_class_prototypes.items) |prototype| v.mark(prototype.object);
        for (ctx.c_api_handles.items) |h| {
            // each ref is a `*Boxed` ({ value: Value }), so the pointer aliases `*Value`.
            const vp: *const Value = @ptrCast(@alignCast(h.ref));
            markValue(v, vp.*);
            if (h.encoded_value) |alias| markValue(v, alias.*);
        }
        for (ctx.protected_values.items) |handle| markValue(v, handle.value);
        for (ctx.private_strong_roots.items) |root| {
            markValue(v, root.value);
            if (root.boxed_slot) |alias| markValue(v, alias.*);
        }
        for (ctx.private_weak_roots.items) |root| v.markWeakAtomic(&root.target);
        // Trace `ctx.exception` unconditionally under `realmLock()` so host-
        // retained exceptions are never swept during parallel GC (#135).
        if (ctx.exception) |exc| markValue(v, exc);
        // Shared function code outlives the functions using it (#1140): the
        // node's slot hands the same chunk to the next closure.
        for (ctx.shared_function_code.entries.items) |code|
            if (code.chunk()) |chunk| traceChunk(chunk, v);
        ctx.realmUnlock();

        // Register unrooted `AbortSignal.timeout()` owners as weak roots so
        // zig-gc clears `weak_object` before `relocateContextRoots` (#130).
        ctx.lockAbortSignalTimeouts();
        for (ctx.abort_signal_timeout_owners.items) |owner| {
            if (!owner.rooted) v.markWeakAtomic(&owner.weak_object);
        }
        ctx.unlockAbortSignalTimeouts();

        if (ctx.gil) |g| jsthread.traceGilTaskRoots(g, v);

        // Snapshot `ctx.js_threads` under spinlock `g.api_lock`, release
        // `g.api_lock`, and THEN acquire sleepable `rec.join_mutex` so we
        // never hold a spinlock across a sleepable mutex (#274).
        var thread_stack_buf: [64]*jsthread.ThreadRecord = undefined;
        var thread_heap_buf: ?[]*jsthread.ThreadRecord = null;
        defer if (thread_heap_buf) |buf| ctx.gpa.free(buf);
        const thread_snapshot: []const *jsthread.ThreadRecord = blk: {
            if (par != null) {
                if (ctx.gil) |g| {
                    g.lockApi();
                    defer g.unlockApi();
                    const n = ctx.js_threads.items.len;
                    if (n <= thread_stack_buf.len) {
                        @memcpy(thread_stack_buf[0..n], ctx.js_threads.items);
                        break :blk thread_stack_buf[0..n];
                    }
                    if (ctx.gpa.alloc(*jsthread.ThreadRecord, n)) |buf| {
                        @memcpy(buf, ctx.js_threads.items);
                        thread_heap_buf = buf;
                        break :blk buf;
                    } else |_| {
                        // OOM fallback: trace inline under api_lock.
                        for (ctx.js_threads.items) |rec| {
                            const io = agent.engineIo();
                            rec.join_mutex.lockUncancelable(io);
                            defer rec.join_mutex.unlock(io);
                            markValue(v, rec.result);
                            markValue(v, rec.entry_function);
                            for (rec.entry_args) |arg| markValue(v, arg);
                            if (rec.js_obj) |o| v.mark(o);
                            for (rec.pending_joins.items) |pending| v.mark(pending.promise);
                            for (rec.settling_joins.items) |pending| v.mark(pending.promise);
                            for (rec.touched_thread_locals.items) |tl| if (tl.owner) |owner| v.mark(owner);
                        }
                        break :blk &.{};
                    }
                }
            }
            break :blk ctx.js_threads.items;
        };
        for (thread_snapshot) |rec| {
            const io = agent.engineIo();
            rec.join_mutex.lockUncancelable(io);
            defer rec.join_mutex.unlock(io);
            markValue(v, rec.result);
            markValue(v, rec.entry_function);
            for (rec.entry_args) |arg| markValue(v, arg);
            if (rec.js_obj) |o| v.mark(o);
            for (rec.pending_joins.items) |pending| v.mark(pending.promise);
            for (rec.settling_joins.items) |pending| v.mark(pending.promise);
            for (rec.touched_thread_locals.items) |tl| if (tl.owner) |owner| v.mark(owner);
        }

        ctx.lockActiveInterpreters();
        for (ctx.active_interpreters.items) |machine| {
            // In a parallel collection, trace directly only interpreters whose
            // VM stack is *stable*: the collector's own (at its safepoint) and any
            // peer blocked in native park code (`gc_parked` — frozen, not running
            // JS). A *running* peer's stack changes underfoot, so it publishes its
            // own roots through the barrier at a safepoint instead.
            if (par) |collector| {
                if (machine != collector) {
                    // Fast path: a running peer self-publishes; never read its
                    // live stack. The unlocked load is a hint — re-checked below.
                    if (!machine.gc_parked.load(.acquire)) continue;
                    // Looks parked. Pin the frozen state under `gc_root_lock` and
                    // re-check: the owner clears `gc_parked` under the same lock
                    // before it resumes, so if it still reads `true` here the peer
                    // cannot wake and mutate its operand stack / frame slots until
                    // we release. Without this pin the direct read races the
                    // owner's `store_local`/operand-stack writes on wake — the data
                    // race behind the red TSan gate. See `Interpreter.gc_root_lock`.
                    machine.lockGcRoots();
                    defer machine.unlockGcRoots();
                    if (!machine.gc_parked.load(.acquire)) continue; // raced to running
                    traceInterpreterRoots(machine, v);
                    continue;
                }
            }
            traceInterpreterRoots(machine, v);
        }
        ctx.unlockActiveInterpreters();

        if (ctx.gil) |g| {
            g.lockPropWaiters();
            defer g.unlockPropWaiters();
            for (g.prop_waiters.items) |raw| {
                jsthread.tracePropTicketRoot(raw, v);
            }
            for (g.prop_async.items) |raw| {
                const t: *jsthread.PropAsyncTicket = @ptrCast(@alignCast(raw));
                v.mark(t.obj);
                v.mark(t.promise);
            }
        }
    }

    pub fn trace(cell: *anyopaque, kind: Kind, v: anytype) void {
        // A running peer's generator owns mutable VM stack/request state, so it
        // remains deferred unless this collector is paused inside that exact
        // activation. Suspended ordinary/async activations can instead be
        // frozen by their resume/request locks. Iterator helpers already funnel
        // every state mutation through `lockState`, and traceIterHelper takes it.
        if (v.concurrent() and kind == .generator) {
            const generator: *vm.Generator = @ptrCast(@alignCast(cell));
            const owns_active = if (active_interpreter) |machine| owns: {
                var root = machine.gc_active_generators;
                while (root) |current| : (root = current.previous)
                    if (current.generator == cell and
                        (current.trace_owned.load(.acquire) or current.publication_owned.load(.acquire))) break :owns true;
                break :owns false;
            } else false;
            if (owns_active) {
                generator.lockTraceRequests();
                defer generator.unlockTraceRequests();
                traceGenerator(generator, v);
                return;
            }
            const parallel_collection_active = if (active_realm_context) |realm|
                realm.gc_par_collector.load(.acquire) != null
            else
                false;
            if (parallel_collection_active and generator.gc_publication_owner_active.load(.acquire)) {
                // A peer owner will shade this activation's children before it
                // publishes the open generation; the collection cannot finish
                // until every peer has done so. Do not add a permanently-
                // blocking deferred entry while that handshake is outstanding.
                return;
            }
            if (generator.tryLockTrace()) {
                defer generator.unlockTrace();
                traceGenerator(generator, v);
                return;
            }
            v.deferToFinish(cell);
            return;
        }
        switch (kind) {
            .object => traceObject(@ptrCast(@alignCast(cell)), v),
            .string => {},
            .environment => traceEnv(@ptrCast(@alignCast(cell)), v),
            .function => traceFunction(@ptrCast(@alignCast(cell)), v),
            .bound_fn => traceBoundFn(@ptrCast(@alignCast(cell)), v),
            .promise => tracePromise(@ptrCast(@alignCast(cell)), v),
            .generator => traceGenerator(@ptrCast(@alignCast(cell)), v),
            .iter_helper => traceIterHelper(@ptrCast(@alignCast(cell)), v),
            .module_ns => traceModuleNs(@ptrCast(@alignCast(cell)), v),
            .frame => traceFrame(@ptrCast(@alignCast(cell)), v),
        }
    }

    /// Object, Environment and Function mutations are funneled through
    /// owner-aware barriers. Mutable type-erased side cells have a wider set of
    /// lifecycle writes, so quiescent minor GC conservatively rescans those old
    /// kinds.
    ///
    /// A Function's own edges are fixed at creation except the few written
    /// later (home object, class constructor links, a deferred chunk), which
    /// take `barrierFunctionEdge`/`rememberFunction`. The containers it reaches
    /// are not cells and are barriered at their stores instead: a captured
    /// frame's (`barrierFrameStore`, `barrierReleasedFrame`), a derived
    /// constructor's shared `this` cell and an import.meta slot (unowned
    /// barriers at their one-time publication). Rescanning every old Function
    /// on every minor made each nursery collection proportional to all the
    /// closures a page had ever created.
    pub fn traceOldOnMinor(kind: Kind) bool {
        // BoundFunction (`bound_fn`) and ModuleNamespace (`module_ns`) cells
        // are immutable after construction and cannot acquire new young edges.
        return kind != .object and kind != .string and kind != .environment and
            kind != .function and kind != .bound_fn and kind != .module_ns;
    }

    pub fn traceEphemeron(self: *Binding, cell: *anyopaque, kind: Kind, v: anytype) void {
        _ = self;
        switch (kind) {
            .object => traceObjectEphemeron(@ptrCast(@alignCast(cell)), v),
            else => {},
        }
    }

    pub fn afterWeak(self: *Binding, cell: *anyopaque, kind: Kind) void {
        // Only objects carry weak entries; a minor cycle visits every carded
        // Function here, so skip the realm lookup for every other kind.
        if (kind != .object) return;
        const o: *Object = @ptrCast(@alignCast(cell));
        const heap = self.context.gc orelse return;
        if (!pruneDeadWeakEntries(o, heap)) return;
        // Never enqueue cleanup jobs onto a retiring sibling realm whose
        // cleanup queue is no longer traced, relocated, or drained (#148).
        const state = self.context.gc_state orelse {
            self.context.queueFinalizationRegistryCleanup(o);
            return;
        };
        if (!state.realms.requiresCellRouting()) {
            self.context.queueFinalizationRegistryCleanup(o);
            return;
        }
        const backing = self.context.gc_cell_backing orelse return;
        const realm_id = backing.realmIdForCellAddress(@intFromPtr(cell));
        if (state.realms.liveRealmForId(realm_id)) |live_ctx| {
            live_ctx.queueFinalizationRegistryCleanup(o);
        } else {
            // Drain ready records on retiring realms so `held` values are
            // released cleanly without dangling in an unvisited queue.
            while (o.finRecordTakeReady() != null) {}
        }
    }

    pub fn afterWeakRoots(self: *Binding) void {
        // Weak targets are clear now, but their host callbacks are arbitrary
        // reentrant code. Drain every live/retiring realm from `afterSweep`,
        // after collector locks and registry locks are both released.
        _ = self;
    }

    /// Drain embedder callbacks only after zig-gc has completed sweep, released
    /// its allocation lock, and restored allocation publication. Cell
    /// finalizers themselves merely enqueue stable Context-owned records.
    pub fn afterSweep(self: *Binding) void {
        if (self.context.gc_cell_backing) |backing| backing.finishSweepIdentityEpoch();
        const state = self.context.gc_state orelse {
            self.context.runPrivateWeakFinalizers();
            self.context.runDeferredPostSweepCallbacks();
            return;
        };
        var local: [8]*ContextMod.Context = undefined;
        if (state.realms.copyCallbackRealms(&local)) |realms| {
            for (realms) |realm| {
                realm.runPrivateWeakFinalizers();
                realm.runDeferredPostSweepCallbacks();
            }
            return;
        }
        var capacity = state.realms.callbackRealmCount();
        while (true) {
            const allocated = std.heap.page_allocator.alloc(*ContextMod.Context, capacity) catch {
                // Every queue is persistent; leaving sibling work queued is
                // fail-closed and a later sweep retries it. Always service the
                // immutable owner without allocating.
                state.realms.owner.runPrivateWeakFinalizers();
                state.realms.owner.runDeferredPostSweepCallbacks();
                return;
            };
            if (state.realms.copyCallbackRealms(allocated)) |realms| {
                defer std.heap.page_allocator.free(allocated);
                for (realms) |realm| {
                    realm.runPrivateWeakFinalizers();
                    realm.runDeferredPostSweepCallbacks();
                }
                return;
            }
            std.heap.page_allocator.free(allocated);
            capacity = state.realms.callbackRealmCount();
        }
    }

    /// A cell is being reclaimed. Arena-mode `ArrayBufferData` is released with
    /// the arena, but GC-mode buffers own their metadata and non-shared byte
    /// slabs individually. A SharedArrayBuffer wrapper owns one realm retain
    /// that must be released when the wrapper cell dies.
    pub fn finalize(self: *Binding, cell: *anyopaque, kind: Kind) void {
        if (kind == .object) {
            const state = self.context.gc_state orelse return;
            const object: *Object = @ptrCast(@alignCast(cell));
            // An owner-only plain inline object has no side allocation, host
            // owner, external resource, or rare state to release. Skip realm
            // routing and six empty sidecar probes unless test telemetry needs
            // the per-kind count. Shared heaps retain exact per-cell routing.
            if (!state.realms.requiresCellRouting() and
                self.context.gc_finalizer_stats_out == null and
                object.storageState() == null and
                object.private_data_tag == .none)
            {
                if (builtin.is_test) _ = plain_object_finalizer_skips_for_testing.fetchAdd(1, .monotonic);
                return;
            }
        }
        const ctx = self.realmForCell(cell) orelse return;
        if (ctx.gc_finalizer_stats_out) |stats| stats.addKind(kind);
        switch (kind) {
            .frame => {
                const frame: *vm.Frame = @ptrCast(@alignCast(cell));
                if (frame.slot_allocator) |allocator| {
                    allocator.free(frame.slots.ptr[0..frame.slot_capacity]);
                    frame.slot_allocator = null;
                }
            },
            .object => {
                const o: *Object = @ptrCast(@alignCast(cell));
                if (o.cApiObjectOwner()) |owner| ctx.queueCApiObjectFinish(owner);
                if (o.private_data != null) {
                    jsthread.finalizeNativePrivateData(o, ctx.gpa);
                    interp.finalizeNativePrivateData(o, ctx.gpa);
                    vm.finalizeNativePrivateData(o, ctx.gpa);
                }
                if (o.wasmGcReference()) |state| {
                    if (state.root) |root| if (state.release) |release| release(root, o);
                    state.root = null;
                    state.reference = null;
                }
                if (o.wasmException()) |state| {
                    if (state.exception) |exception|
                        _ = exception.wrapper.cmpxchgStrong(o, null, .acq_rel, .acquire);
                    state.exception = null;
                }
                // Buffer metadata now lives in the cold sidecar. Release it
                // before finalizeObjectBacking destroys that sidecar.
                if (o.arrayBuffer()) |ab| {
                    if (ctx.gc_finalizer_stats_out) |stats| {
                        stats.array_buffers += 1;
                        if (ab.shared != null) stats.shared_array_buffers += 1;
                    }
                    if (ab.native_handle.swap(null, .acq_rel)) |handle| handle.releaseWrapper();
                    if (ab.shared) |storage| {
                        const sab_released = ctx.sab_retains.releaseTracked(storage);
                        std.debug.assert(sab_released);
                        if (sab_released) ab.shared = null;
                    } else if (ab.external_owner) |owner| {
                        ctx.queueExternalOwnerRelease(owner);
                        ab.external_owner = null;
                    } else if (ab.gc_owned and ab.local_data.len > 0) {
                        value.freeArrayBufferSlab(ctx.gpa, ab.local_data, ab.mmap_backed);
                        if (!ab.mmap_backed) {
                            _ = @atomicRmw(usize, &ctx.gc_array_buffer_bytes_live, .Sub, ab.local_data.len, .monotonic);
                        }
                        ab.local_data = &.{};
                        ab.mmap_backed = false;
                    }
                    if (ab.retired_local_data.items.len > 0 or ab.retired_local_data.capacity > 0) {
                        for (ab.retired_local_data.items) |retired| {
                            if (retired.bytes.len > 0) {
                                value.freeArrayBufferSlab(ctx.gpa, retired.bytes, retired.mmap_backed);
                                if (!retired.mmap_backed) {
                                    _ = @atomicRmw(usize, &ctx.gc_array_buffer_bytes_live, .Sub, retired.bytes.len, .monotonic);
                                }
                            }
                        }
                        ab.retired_local_data.deinit(ctx.gpa);
                    }
                    if (ab.gc_owned) {
                        ctx.gpa.destroy(ab);
                        o.clearArrayBuffer();
                    }
                }
                if (o.jsFunction()) |erased| {
                    const func: *interp.Function = @ptrCast(@alignCast(erased));
                    if (func.this_cell) |tc| {
                        tc.release(ctx.gpa);
                        func.this_cell = null;
                    }
                }
                const backing_flags = o.backingFlagsSnapshot();
                if (hasObjectBacking(backing_flags) or o.privateBrands() != null or o.privateElements() != null) {
                    const stores_live = o.storageStoresLive();
                    const released = finalizeObjectBacking(o, o.backingAllocatorIfActive() orelse ctx.gpa);
                    if (released > 0) {
                        if (ctx.gc_finalizer_stats_out) |stats| stats.object_backing_releases += released;
                        _ = @atomicRmw(usize, stores_live orelse &ctx.gc_object_backing_stores_live, .Sub, released, .monotonic);
                    }
                }
            },
            .string => {
                const string: *StringCell = @ptrCast(@alignCast(cell));
                if (string.externalOwner()) |owner| {
                    ctx.queueExternalStringRelease(owner);
                    string.setExternalOwner(null);
                }
                string.deinitUtf16Index(ctx.gpa);
                if (!string.deinitJoined()) {
                    const is_bound_name = string.isBoundName();
                    const released_bytes = string.deinitBoundName(ctx.gpa);
                    if (!is_bound_name and string.bytes.len > 0) ctx.gpa.free(@constCast(string.bytes));
                    _ = @atomicRmw(
                        usize,
                        &ctx.gc_string_bytes_live,
                        .Sub,
                        if (is_bound_name) released_bytes else string.bytes.len,
                        .monotonic,
                    );
                }
                string.bytes = &.{};
                string.setGcManaged(false);
            },
            .environment => finalizeEnv(@ptrCast(@alignCast(cell))),
            .function => {
                const func: *interp.Function = @ptrCast(@alignCast(cell));
                if (func.this_cell) |tc| {
                    tc.release(ctx.gpa);
                    func.this_cell = null;
                }
            },
            .bound_fn => {
                const bf: *interp.Interpreter.BoundFn = @ptrCast(@alignCast(cell));
                if (bf.gc_owned_args and bf.args.len > 0) {
                    ctx.gpa.free(bf.args);
                    bf.args = &.{};
                    bf.gc_owned_args = false;
                }
            },
            .generator => finalizeGenerator(
                @ptrCast(@alignCast(cell)),
                ctx.gpa,
                &ctx.gc_generator_backing_stores_live,
            ),
            .promise => {
                const p: *promise.Promise = @ptrCast(@alignCast(cell));
                if (p.gc_owned) {
                    std.debug.assert(!p.rejection_linked.load(.acquire));
                    const count = (p.reactions.items.len + @intFromBool(p.reactions_inline != null)) * 2;
                    if (ctx.gc_finalizer_stats_out) |stats| stats.promise_reactions += count;
                    p.reactions.deinit(ctx.gpa);
                    p.reactions_inline = null;
                    p.reactions = .empty;
                    if (count > 0) {
                        _ = @atomicRmw(usize, &ctx.gc_promise_reactions_live, .Sub, count, .monotonic);
                    }
                }
            },
            else => {},
        }
    }
};

test "owner-only plain object finalization skips empty sidecar probes" {
    const owner = try ContextMod.Context.createWith(std.testing.allocator, .{
        .enable_gc = true,
        .enable_jit = false,
    });
    defer owner.destroy();
    owner.collectGarbage();
    owner.gc.?.threshold_bytes = std.math.maxInt(usize);
    owner.gc.?.nursery_threshold_bytes = std.math.maxInt(usize);

    const skips_before = plainObjectFinalizerSkipsForTesting();
    _ = try owner.evaluate(
        \\for (var i = 0; i < 64; i = i + 1) ({ value: i, stamp: i & 7, previous: i - 1 });
    );
    owner.collectGarbage();
    try std.testing.expect(plainObjectFinalizerSkipsForTesting() >= skips_before + 64);

    var stats = ContextMod.Context.GcFinalizerStats{};
    owner.gc_finalizer_stats_out = &stats;
    defer owner.gc_finalizer_stats_out = null;
    const skips_with_stats = plainObjectFinalizerSkipsForTesting();
    _ = try owner.evaluate(
        \\for (var i = 0; i < 64; i = i + 1) ({ value: i, stamp: i & 7, previous: i - 1 });
    );
    owner.collectGarbage();
    try std.testing.expect(stats.objects >= 64);
    try std.testing.expectEqual(skips_with_stats, plainObjectFinalizerSkipsForTesting());
}

test "precise heap realm registry traces relocates and retires one sibling exactly once" {
    const owner = try ContextMod.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer owner.destroy();
    const sibling = try ContextMod.Context.create(std.testing.allocator);
    defer sibling.destroy();

    const state = owner.gc_state.?;
    var owner_finalizers = ContextMod.Context.GcFinalizerStats{};
    var sibling_finalizers = ContextMod.Context.GcFinalizerStats{};
    owner.gc_finalizer_stats_out = &owner_finalizers;
    sibling.gc_finalizer_stats_out = &sibling_finalizers;
    defer {
        owner.gc_finalizer_stats_out = null;
        sibling.gc_finalizer_stats_out = null;
    }
    try std.testing.expectEqual(ContextMod.GcCellBacking.owner_realm, owner.gc_realm_id);
    try std.testing.expectEqual(ContextMod.GcCellBacking.no_realm, sibling.gc_realm_id);
    try std.testing.expect(!state.realms.requiresCellRouting());
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    state.realms.acquire();
    try std.testing.expect(gc_runtime.inTraceSensitiveLock());
    state.realms.release();
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    try std.testing.expectError(
        error.OwnerCannotBeSibling,
        state.realms.registerBootstrapped(owner.gpa, owner),
    );
    try std.testing.expectError(
        error.ForeignPreciseHeap,
        state.realms.registerBootstrapped(owner.gpa, sibling),
    );
    const saved_gc = sibling.gc;
    const saved_binding = sibling.gc_binding;
    const saved_backing = sibling.gc_cell_backing;
    const saved_state = sibling.gc_state;
    defer {
        sibling.gc = saved_gc;
        sibling.gc_binding = saved_binding;
        sibling.gc_cell_backing = saved_backing;
        sibling.gc_state = saved_state;
    }
    // Model the state installed by the future shared-precise bootstrap without
    // changing arena-backed Context creation in this engine-core registry test.
    sibling.gc = owner.gc;
    sibling.gc_binding = owner.gc_binding;
    sibling.gc_cell_backing = owner.gc_cell_backing;
    sibling.gc_state = owner.gc_state;
    try state.realms.beginBootstrap(owner.gpa, sibling);
    try std.testing.expect(state.realms.requiresCellRouting());
    const sibling_realm_id = sibling.gc_realm_id;
    try std.testing.expect(sibling_realm_id > ContextMod.GcCellBacking.owner_realm);
    try std.testing.expectEqual(sibling, state.realms.realmForId(sibling_realm_id).?);
    try std.testing.expectEqual(@as(?*ContextMod.Context, null), state.realms.liveRealmForId(sibling_realm_id));

    var owner_root = Object{};
    var sibling_root = Object{};
    var relocated_sibling_root = Object{};
    const saved_owner_constructor = owner.c_api_builtin_constructors[0];
    const saved_sibling_constructor = sibling.c_api_builtin_constructors[0];
    defer {
        owner.c_api_builtin_constructors[0] = saved_owner_constructor;
        sibling.c_api_builtin_constructors[0] = saved_sibling_constructor;
    }
    owner.c_api_builtin_constructors[0] = Value.obj(&owner_root);
    sibling.c_api_builtin_constructors[0] = Value.obj(&sibling_root);

    try state.realms.registerBootstrapped(owner.gpa, sibling);
    const saved_heap = setActiveHeap(owner.gc);
    defer _ = setActiveHeap(saved_heap);
    const saved_realm = setActiveRealm(sibling);
    const sibling_cell = try owner.gc.?.create(Object, .object);
    sibling_cell.* = .{};
    sibling_cell.initInlineSlots();
    const sibling_string = try allocManagedString(@ptrCast(owner.gc.?), sibling.gpa, "sibling-owned");
    _ = setActiveRealm(saved_realm.?);
    try std.testing.expectEqual(
        sibling_realm_id,
        owner.gc_cell_backing.?.realmIdForCellAddress(@intFromPtr(sibling_cell)),
    );
    try std.testing.expectEqual(sibling_realm_id, owner.gc_cell_backing.?.realmIdForCellAddress(@intFromPtr(sibling_string)));
    try std.testing.expectEqual(@as(usize, "sibling-owned".len), sibling.gc_string_bytes_live);
    try std.testing.expectEqual(@as(usize, 1), state.realms.siblingCount());
    try std.testing.expectError(
        error.RealmAlreadyRegistered,
        state.realms.registerBootstrapped(owner.gpa, sibling),
    );

    const Visitor = struct {
        owner_root: *Object,
        sibling_root: *Object,
        owner_marks: usize = 0,
        sibling_marks: usize = 0,

        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            const pointer = cell orelse return;
            if (pointer == @as(*anyopaque, @ptrCast(self.owner_root))) self.owner_marks += 1;
            if (pointer == @as(*anyopaque, @ptrCast(self.sibling_root))) self.sibling_marks += 1;
        }
        pub fn markWeak(_: *@This(), _: *?*anyopaque) void {}
        pub fn markWeakAtomic(_: *@This(), _: *std.atomic.Value(?*anyopaque)) void {}
        pub fn markConservativeWord(_: *@This(), _: usize) void {}
        pub fn markConservativeWords(_: *@This(), _: [*]const usize, _: usize) void {}
        pub fn deferToFinish(_: *@This(), _: *anyopaque) void {}
        pub fn concurrent(_: *@This()) bool {
            return false;
        }
        pub fn isManaged(_: *@This(), cell: ?*anyopaque) bool {
            return cell != null;
        }
        pub fn isMarked(_: *@This(), _: ?*anyopaque) bool {
            return false;
        }
    };
    var visitor = Visitor{ .owner_root = &owner_root, .sibling_root = &sibling_root };
    state.binding.traceRoots(&visitor);
    try std.testing.expectEqual(@as(usize, 1), visitor.owner_marks);
    try std.testing.expectEqual(@as(usize, 1), visitor.sibling_marks);

    const Plan = struct {
        old: *Object,
        new: *Object,

        pub fn resolve(self: *const @This(), pointer: *anyopaque) *anyopaque {
            if (pointer == @as(*anyopaque, @ptrCast(self.old))) return @ptrCast(self.new);
            return pointer;
        }
    };
    const plan = Plan{ .old = &sibling_root, .new = &relocated_sibling_root };
    state.binding.relocateRoots(&plan);
    try std.testing.expectEqual(&relocated_sibling_root, sibling.c_api_builtin_constructors[0].asObj());

    const saved_cleanup_jobs = sibling.finalization_cleanup_jobs;
    defer sibling.finalization_cleanup_jobs = saved_cleanup_jobs;
    var pending_cleanup = [_]*Object{&relocated_sibling_root};
    sibling.finalization_cleanup_jobs = .fromOwnedSlice(&pending_cleanup);
    try std.testing.expectError(error.RealmNotQuiescent, state.realms.retireQuiescent(sibling));
    sibling.finalization_cleanup_jobs = .empty;
    try std.testing.expectError(error.OwnerCannotRetire, state.realms.retireQuiescent(owner));
    try state.realms.retireQuiescent(sibling);
    try std.testing.expectEqual(sibling_realm_id, sibling.gc_realm_id);
    try std.testing.expectEqual(@as(usize, 0), state.realms.siblingCount());
    try std.testing.expectError(error.RealmNotRegistered, state.realms.retireQuiescent(sibling));
    try std.testing.expectEqual(sibling, state.realms.realmForId(sibling_realm_id).?);
    try std.testing.expectError(error.RealmCellsRemain, state.realms.releaseRetired(sibling));

    const WeakCallback = struct {
        fn run(raw: ?*anyopaque) callconv(.c) void {
            const calls: *usize = @ptrCast(@alignCast(raw.?));
            calls.* += 1;
        }
    };
    const ExternalCallback = struct {
        fn run(_: ?*anyopaque, raw: ?*anyopaque) callconv(.c) void {
            const calls: *usize = @ptrCast(@alignCast(raw.?));
            calls.* += 1;
        }
    };
    var weak_callback_calls: usize = 0;
    var external_callback_calls: usize = 0;
    var weak_root = ContextMod.Context.PrivateWeakRoot{
        .notify_on_collect = .init(true),
        .finalize_fn = WeakCallback.run,
        .finalize_context = &weak_callback_calls,
    };
    try sibling.private_weak_roots.append(sibling.gpa, &weak_root);
    defer sibling.private_weak_roots.clearRetainingCapacity();
    const external_owner = try sibling.createExternalBufferOwner(null, ExternalCallback.run, &external_callback_calls);
    sibling.queueExternalOwnerRelease(external_owner);
    state.binding.afterSweep();
    try std.testing.expectEqual(@as(usize, 1), weak_callback_calls);
    try std.testing.expectEqual(@as(usize, 1), external_callback_calls);

    visitor.owner_marks = 0;
    visitor.sibling_marks = 0;
    visitor.sibling_root = &relocated_sibling_root;
    state.binding.traceRoots(&visitor);
    try std.testing.expectEqual(@as(usize, 1), visitor.owner_marks);
    try std.testing.expectEqual(@as(usize, 0), visitor.sibling_marks);

    owner.c_api_builtin_constructors[0] = saved_owner_constructor;
    sibling.c_api_builtin_constructors[0] = saved_sibling_constructor;
    owner.collectGarbage();
    try std.testing.expectEqual(@as(usize, 1), sibling_finalizers.objects);
    try std.testing.expectEqual(@as(usize, 1), sibling_finalizers.strings);
    try std.testing.expectEqual(@as(usize, 0), sibling.gc_string_bytes_live);
    try state.realms.releaseRetired(sibling);
    try std.testing.expectEqual(@as(?*ContextMod.Context, null), state.realms.realmForId(sibling_realm_id));
    // Routing remains monotonic: old IDs must never become owner aliases.
    try std.testing.expect(state.realms.requiresCellRouting());

    const failed = try ContextMod.Context.create(std.testing.allocator);
    const failed_heap = .{
        .gc = failed.gc,
        .binding = failed.gc_binding,
        .backing = failed.gc_cell_backing,
        .state = failed.gc_state,
    };
    failed.gc = owner.gc;
    failed.gc_binding = owner.gc_binding;
    failed.gc_cell_backing = owner.gc_cell_backing;
    failed.gc_state = owner.gc_state;
    try state.realms.beginBootstrap(owner.gpa, failed);
    const previous_failed_realm = setActiveRealm(failed);
    try std.testing.expect(!state.binding.recoverAllocationFailure());
    _ = setActiveRealm(previous_failed_realm.?);
    try state.realms.releaseFailedBootstrap(failed);
    failed.gc = failed_heap.gc;
    failed.gc_binding = failed_heap.binding;
    failed.gc_cell_backing = failed_heap.backing;
    failed.gc_state = failed_heap.state;
    failed.destroy();
}

test "precise heap realm registry serializes concurrent add and retire" {
    const sibling_count = 4;
    const owner = try ContextMod.Context.createWithTestingOptions(std.testing.allocator, .{
        .enable_gc = true,
        .parallel_gc = true,
    });
    defer owner.destroy();
    const state = owner.gc_state.?;

    const SavedHeap = struct {
        gc: ?*ContextMod.Context.GcHeap,
        binding: ?*ContextMod.Context.GcBinding,
        backing: ?*ContextMod.GcCellBacking,
        state: ?*ContextMod.Context.GcState,
    };
    var siblings: [sibling_count]*ContextMod.Context = undefined;
    var saved: [sibling_count]SavedHeap = undefined;
    var initialized: usize = 0;
    defer {
        for (siblings[0..initialized], saved[0..initialized]) |sibling, snapshot| {
            sibling.gc = snapshot.gc;
            sibling.gc_binding = snapshot.binding;
            sibling.gc_cell_backing = snapshot.backing;
            sibling.gc_state = snapshot.state;
            sibling.destroy();
        }
    }
    for (&siblings, &saved) |*sibling_slot, *saved_slot| {
        const sibling = try ContextMod.Context.create(std.testing.allocator);
        sibling_slot.* = sibling;
        saved_slot.* = .{
            .gc = sibling.gc,
            .binding = sibling.gc_binding,
            .backing = sibling.gc_cell_backing,
            .state = sibling.gc_state,
        };
        initialized += 1;
        sibling.gc = owner.gc;
        sibling.gc_binding = owner.gc_binding;
        sibling.gc_cell_backing = owner.gc_cell_backing;
        sibling.gc_state = owner.gc_state;
        try state.realms.beginBootstrap(owner.gpa, sibling);
    }

    const Operation = enum { register, retire };
    const Worker = struct {
        registry: *ContextMod.Context.GcRealmRegistry,
        allocator: std.mem.Allocator,
        realm: *ContextMod.Context,
        operation: Operation,
        result: ?anyerror = null,

        fn run(self: *@This()) void {
            switch (self.operation) {
                .register => self.registry.registerBootstrapped(self.allocator, self.realm) catch |err| {
                    self.result = err;
                },
                .retire => self.registry.retireQuiescent(self.realm) catch |err| {
                    self.result = err;
                },
            }
        }
    };

    var workers: [sibling_count]Worker = undefined;
    var threads: [sibling_count]std.Thread = undefined;
    for (&workers, &threads, siblings) |*worker, *thread, sibling| {
        worker.* = .{
            .registry = &state.realms,
            .allocator = owner.gpa,
            .realm = sibling,
            .operation = .register,
        };
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (&threads) |*thread| thread.join();
    for (&workers) |*worker| try std.testing.expectEqual(@as(?anyerror, null), worker.result);
    try std.testing.expectEqual(@as(usize, sibling_count), state.realms.siblingCount());

    for (&workers, &threads) |*worker, *thread| {
        worker.operation = .retire;
        worker.result = null;
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (&threads) |*thread| thread.join();
    for (&workers) |*worker| try std.testing.expectEqual(@as(?anyerror, null), worker.result);
    try std.testing.expectEqual(@as(usize, 0), state.realms.siblingCount());
    for (siblings) |sibling| try state.realms.releaseRetired(sibling);
}

test "precise sibling realm shares one heap and retires only after cross-realm handles drop" {
    const owner = try ContextMod.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer owner.destroy();
    const sibling = try ContextMod.Context.createSharedPreciseRealm(owner);
    var sibling_destroyed = false;
    defer if (!sibling_destroyed) sibling.destroySharedPreciseRealm() catch unreachable;
    var finalizers = ContextMod.Context.GcFinalizerStats{};
    sibling.gc_finalizer_stats_out = &finalizers;

    try std.testing.expectEqual(@as(usize, 1), owner.gc_state.?.realms.siblingCount());
    try std.testing.expectEqual(owner.gc, sibling.gc);
    try std.testing.expect(owner.arena_state != sibling.arena_state);
    const owner_symbol = try owner.evaluate("Symbol.for('shared-precise-symbol')");
    const sibling_symbol = try sibling.evaluate("Symbol.for('shared-precise-symbol')");
    try std.testing.expectEqual(owner_symbol.asObj(), sibling_symbol.asObj());

    const moving_value = try sibling.evaluate("globalThis.movingWitness = { value: 73 }; movingWitness");
    const moving_handle = try sibling.protectValue(moving_value);
    const saved_cleanup_jobs = sibling.finalization_cleanup_jobs;
    var pending_cleanup = [_]*Object{moving_handle.get().asObj()};
    sibling.finalization_cleanup_jobs = .fromOwnedSlice(&pending_cleanup);
    try std.testing.expectEqual(.unsupported, owner.compactGarbage().status);
    sibling.finalization_cleanup_jobs = saved_cleanup_jobs;
    const compaction = owner.compactGarbage();
    try std.testing.expect(compaction.status == .compacted or compaction.status == .no_candidates);
    const moved = moving_handle.get();
    try std.testing.expectEqual(@as(f64, 73), moved.asObj().getOwn("value").?.asNum());
    try std.testing.expect(sibling.unprotectValue(moving_handle));

    const retained = try sibling.evaluate("globalThis.retainedByOwner = { realm: 'sibling' }; retainedByOwner");
    const handle = try owner.protectValue(retained);
    try std.testing.expect(!owner.gc_state.?.realms.ownerCanDestroy());
    try std.testing.expectError(error.RealmCellsRemain, sibling.destroySharedPreciseRealm());
    try std.testing.expectEqual(sibling, owner.gc_state.?.realms.realmForId(sibling.gc_realm_id).?);
    try std.testing.expect(owner.unprotectValue(handle));

    const ExternalCallback = struct {
        fn run(_: ?*anyopaque, raw: ?*anyopaque) callconv(.c) void {
            const calls: *usize = @ptrCast(@alignCast(raw.?));
            calls.* += 1;
        }
    };
    var external_calls: usize = 0;
    const external_owner = try sibling.createExternalBufferOwner(null, ExternalCallback.run, &external_calls);
    sibling.queueExternalOwnerRelease(external_owner);

    try sibling.destroySharedPreciseRealm();
    sibling_destroyed = true;
    try std.testing.expect(finalizers.cells > 0);
    try std.testing.expectEqual(@as(usize, 1), external_calls);
    try std.testing.expectEqual(@as(usize, 0), owner.gc_state.?.realms.siblingCount());
    try std.testing.expect(owner.gc_state.?.realms.ownerCanDestroy());
}

/// The engine's GC heap type. `Context` holds one behind `enable_gc`.
pub const Heap = gc.Heap(Binding);

test "GC relocation binding dispatch is complete" {
    var object = Object{};
    object.initInlineSlots();
    var binding = Binding{ .context = undefined };
    const IdentityPlan = struct {
        pub fn resolve(_: *const @This(), old: *anyopaque) *anyopaque {
            return old;
        }
    };
    const plan = IdentityPlan{};

    binding.relocateCell(&object, .object, &plan);
    try std.testing.expect(@hasDecl(Binding, "canRelocate"));
    try std.testing.expect(@hasDecl(Binding, "relocateRoots"));
    try std.testing.expect(@hasDecl(Binding, "relocateCell"));
}

test "Object fits the 128-byte GC slab and cold sidecar fits 256 bytes" {
    // The raw payload can differ across target ABIs even when the allocator
    // selects the same slab. Keep the production invariant target-independent.
    try std.testing.expect(@sizeOf(Object) <= 128);
    // Auto-layout may reorder the cold fields across compiler revisions. Its
    // GC allocation class below is the production invariant, not one raw size.
    try std.testing.expectEqual(@as(usize, 128), Heap.cellAllocationBytes(Object));
    try std.testing.expect(Heap.cellAllocationBytes(value.ObjectColdState) <= 256);
}

test "Promise fits the 256-byte GC slab" {
    // The rejection successor shares the mutually-exclusive awaiting slot and
    // fulfill/reject reactions share one paired list. Rejection-tracker flags
    // share one lock-protected byte so the 32-byte collector header plus this
    // payload preserves the exact allocation class while both publication
    // paths remain transactional.
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(promise.RejectionTrackerState));
    try std.testing.expect(@sizeOf(promise.Promise) <= 224);
    const requested_bytes = Heap.cellAllocationBytes(promise.Promise);
    try std.testing.expect(requested_bytes <= 256);
    try std.testing.expectEqual(@as(?usize, 256), ContextMod.GcCellBacking.cellSlabBytes(requested_bytes));
}

fn managedCellType(comptime kind: CellKind) type {
    return switch (kind) {
        .object => Object,
        .string => StringCell,
        .environment => Environment,
        .function => interp.Function,
        .bound_fn => interp.Interpreter.BoundFn,
        .promise => promise.Promise,
        .generator => vm.Generator,
        .iter_helper => value.IterHelper,
        .module_ns => interp.ModuleNs,
        .frame => vm.Frame,
    };
}

comptime {
    if (Heap.cellAllocationBytes(Object) > 512)
        @compileError("Object payload no longer fits the 512-byte GC slab");
    for (@typeInfo(CellKind).@"enum".field_values) |raw_kind| {
        const Cell = managedCellType(@fromBackingInt(@intCast(raw_kind)));
        if (!ContextMod.GcCellBacking.usesCellSlab(Heap.cellAllocationBytes(Cell)))
            @compileError("GC cell exceeds owned slab storage: " ++ @typeName(Cell));
    }
}

/// Allocate an `Object` cell through the GC heap when present (tagged
/// `.object`), else from the arena — today's engine. `heap_erased` is
/// `Context.gc` passed type-erased so `interpreter.zig` need not name the Heap
/// type (keeping the gc↔interpreter import edge to plain functions). The
/// returned payload is default-initialized so pointer slots are safe even for
/// allocation sites that fill fields incrementally.
pub fn allocObject(heap_erased: ?*anyopaque, arena: std.mem.Allocator) std.mem.Allocator.Error!*Object {
    if (heap_erased) |h| {
        const heap: *Heap = @ptrCast(@alignCast(h));
        const o = try heap.create(Object, .object);
        o.* = .{};
        o.initInlineSlots();
        return o;
    }
    const o = try arena.create(Object);
    o.* = .{};
    o.initInlineSlots();
    return o;
}

/// Allocate and default-initialize a same-kind prefix for callers that can
/// consume several objects before their next safepoint. GC-backed heaps
/// publish the prefix under one metadata lock; arena mode preserves the same
/// short-prefix/OOM ordering by returning prior successful allocations before
/// retrying the failed position on the next call.
pub fn allocObjectBatch(heap_erased: ?*anyopaque, arena: std.mem.Allocator, out: []*Object) std.mem.Allocator.Error!usize {
    if (out.len == 0) return 0;
    if (heap_erased) |h| {
        const heap: *Heap = @ptrCast(@alignCast(h));
        const realm = active_realm_context orelse heap.ctx.context;
        const profile_started = realm.beginGcObjectBatchProfile();
        const count = try heap.createBatch(Object, .object, out);
        for (out[0..count]) |o| {
            o.* = .{};
            o.initInlineSlots();
        }
        realm.finishGcObjectBatchProfile(profile_started, count);
        if (builtin.is_test) _ = object_batch_cells_for_testing.fetchAdd(count, .monotonic);
        return count;
    }

    var count: usize = 0;
    while (count < out.len) {
        const o = arena.create(Object) catch |err| {
            if (count == 0) return err;
            break;
        };
        o.* = .{};
        o.initInlineSlots();
        out[count] = o;
        count += 1;
    }
    return count;
}

/// The GC heap whose cells the *current thread* allocates into, or null for the
/// arena. Each shared-realm thread sets it to the same context heap on entry;
/// it is set/restored at the realm's allocation entry points — `createWith`
/// for intrinsics, `evaluate`/`evaluateModule` for execution. This lets every
/// scattered `*.create(value.Object)` site funnel through `allocObj(arena)`
/// without threading the heap pointer through hundreds of signatures.
threadlocal var active_heap: ?*anyopaque = null;
threadlocal var active_interpreter: ?*interp.Interpreter = null;
threadlocal var active_realm_id: ContextMod.GcCellBacking.RealmId = ContextMod.GcCellBacking.no_realm;
threadlocal var active_realm_context: ?*ContextMod.Context = null;

fn installActiveRealm(heap: *Heap, realm: *ContextMod.Context) void {
    std.debug.assert(realm.gc == heap);
    std.debug.assert(realm.gc_realm_id != ContextMod.GcCellBacking.no_realm);
    active_realm_context = realm;
    active_realm_id = realm.gc_realm_id;
    const backing_allocator = if (realm.parallel_js) heap.backing else realm.gpa;
    _ = gc_runtime.setActive(.{ .object_backing = .{
        .allocator = backing_allocator,
        .stores_live = &realm.gc_object_backing_stores_live,
    } });
}

threadlocal var stable_identity_range_heap: ?*anyopaque = null;
threadlocal var stable_identity_range_epoch: u64 = 0;
threadlocal var stable_identity_range_start: usize = 0;
threadlocal var stable_identity_range_end: usize = 0;
threadlocal var stable_identity_range_slot_size: usize = 0;

fn stableIdentityThunk(raw: *anyopaque, cell: ?*anyopaque, epoch: u64) ?u64 {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const pointer = cell orelse return null;
    const backing = heap.ctx.context.gc_cell_backing.?;
    const header_stride = std.mem.alignForward(usize, @sizeOf(Heap.Header), 16);
    const header_address = std.math.sub(usize, @intFromPtr(pointer), header_stride) catch return null;
    if (epoch != std.math.maxInt(u64) and stable_identity_range_heap == raw and stable_identity_range_epoch == epoch and
        header_address >= stable_identity_range_start and header_address < stable_identity_range_end and
        (header_address - stable_identity_range_start) % stable_identity_range_slot_size == 0)
    {
        const header: *Heap.Header = @ptrFromInt(header_address);
        return @backingInt(header.stable_id);
    }

    if (!isPublishedCell(heap, pointer)) return null;
    const metadata = heap.cellMetadata(pointer) orelse return null;
    if (epoch != std.math.maxInt(u64)) if (backing.stableIdentityRange(@ptrFromInt(header_address))) |range| {
        stable_identity_range_heap = raw;
        stable_identity_range_epoch = epoch;
        stable_identity_range_start = range.start;
        stable_identity_range_end = range.end;
        stable_identity_range_slot_size = range.slot_size;
    };
    return @backingInt(metadata.id);
}

fn stableIdentityEpochThunk(raw: *anyopaque) u64 {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    return heap.ctx.context.gc_cell_backing.?.stableIdentityEpoch();
}

/// Install `h` as this thread's active heap, returning the previous value (so
/// nested entry points can restore it). Pass null for the arena engine.
pub fn setActiveHeap(h: ?*anyopaque) ?*anyopaque {
    const prev = active_heap;
    active_heap = h;
    // Clear the TLS slab-range cache whenever the active heap changes so a
    // recycled Heap address at the initial stable_identity_epoch cannot reuse
    // stale chunk bounds from a destroyed Context.
    stable_identity_range_heap = null;
    stable_identity_range_epoch = 0;
    stable_identity_range_start = 0;
    stable_identity_range_end = 0;
    stable_identity_range_slot_size = 0;
    if (h) |raw| {
        const heap: *Heap = @ptrCast(@alignCast(raw));
        installActiveRealm(heap, heap.ctx.context);
        _ = strcell.setActiveManagedFactory(.{
            .context = raw,
            .create = allocManagedString,
            .create_owned = allocManagedStringOwned,
            .create_ascii_affixes = allocManagedStringAsciiAffixes,
            .create_bound_name = allocManagedBoundName,
            .create_joined = allocManagedJoined,
        });
        _ = gc_runtime.setBarrier(raw, barrierThunk, weakBarrierThunk, managedBarrierThunk);
        _ = gc_runtime.setStableIdentity(raw, stableIdentityThunk, stableIdentityEpochThunk);
        _ = gc_runtime.setCellOwnerAllocator(raw, cellOwnerAllocatorThunk);
    } else {
        active_realm_context = null;
        active_realm_id = ContextMod.GcCellBacking.no_realm;
        _ = strcell.setActiveManagedFactory(null);
        _ = gc_runtime.setActive(.{});
        _ = gc_runtime.setBarrier(null, null, null, null);
        _ = gc_runtime.setStableIdentity(null, null, null);
        _ = gc_runtime.setCellOwnerAllocator(null, null);
    }
    return prev;
}

pub fn currentRealmId() ContextMod.GcCellBacking.RealmId {
    return active_realm_id;
}

/// Resolve the hidden owner realm for a precise heap. VM-scoped facilities
/// such as the GlobalSymbolRegistry allocate their persistent cells there so
/// replacing an exposed sibling does not pin that sibling's entire realm.
pub fn sharedHeapOwnerContext(heap_erased: ?*anyopaque) ?*ContextMod.Context {
    const raw = heap_erased orelse return null;
    const heap: *Heap = @ptrCast(@alignCast(raw));
    return heap.ctx.context;
}

/// Install the realm-local side-storage/accounting target while retaining the
/// active shared heap. Sibling entry points restore this independently from the
/// heap so nested calls preserve both allocation dimensions.
pub fn setActiveRealm(realm: *ContextMod.Context) ?*ContextMod.Context {
    const raw = active_heap orelse unreachable;
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const previous = active_realm_context;
    installActiveRealm(heap, realm);
    return previous;
}

pub const ActiveContextState = struct {
    heap: ?*anyopaque,
    realm: ?*ContextMod.Context,
};

/// Atomically-at-the-call-site switch both allocation dimensions. Context
/// entry points use this instead of restoring only a heap pointer, which would
/// silently collapse a nested sibling call back onto the heap owner.
pub fn setActiveContext(realm: *ContextMod.Context) ActiveContextState {
    const previous = ActiveContextState{ .heap = active_heap, .realm = active_realm_context };
    _ = setActiveHeap(realm.gc);
    if (realm.gc != null) _ = setActiveRealm(realm);
    return previous;
}

pub fn restoreActiveContext(previous: ActiveContextState) void {
    _ = setActiveHeap(previous.heap);
    if (previous.heap != null) _ = setActiveRealm(previous.realm.?);
}

pub fn setActiveMachineContext(machine: *interp.Interpreter) ActiveContextState {
    const raw = machine.gc_realm_context orelse
        return .{ .heap = active_heap, .realm = active_realm_context };
    const realm: *ContextMod.Context = @ptrCast(@alignCast(raw));
    return setActiveContext(realm);
}

fn finishManagedStoredString(heap: *Heap, stored: []u8, hash: u64) std.mem.Allocator.Error!*StringCell {
    const realm = active_realm_context orelse heap.ctx.context;
    errdefer realm.gpa.free(stored);
    const cell = try takeManagedStringCell(heap, realm);
    cell.* = .{ .bytes = stored, .hash = hash };
    cell.setGcManaged(true);
    _ = @atomicRmw(usize, &realm.gc_string_bytes_live, .Add, stored.len, .monotonic);
    return cell;
}

/// Whether an interpreter's unpublished cell reserve (`gc_object_reserve` or
/// `gc_string_reserve`) may be used for lock-free/barrier-free initialization.
/// Parallel or active concurrent/incremental marking can race with unpublished
/// mutations, and a completed minor/major GC can promote reserve cells to
/// old-gen where barrier-free writes would break the generational invariant.
pub fn reserveBatchEpochIfSafe(raw_gc: ?*anyopaque) ?u64 {
    const raw = raw_gc orelse return null;
    const heap: *Heap = @ptrCast(@alignCast(raw));
    if (heap.parallel or heap.marking.load(.acquire) or heap.concurrent.load(.acquire)) return null;
    const accounting = heap.accounting();
    return heap.collections +% accounting.minor_collections;
}

/// Keep one-shot string construction exact, then reuse the active
/// interpreter's relocatable reserve for sustained production. A reserve is
/// realm-local even when sibling Contexts share one heap: finalization must
/// release each string's bytes through the allocator that created them.
fn takeManagedStringCell(heap: *Heap, realm: *ContextMod.Context) std.mem.Allocator.Error!*StringCell {
    const machine = active_interpreter orelse return heap.create(StringCell, .string);
    if (machine.gc != @as(*anyopaque, @ptrCast(heap)) or
        machine.gc_realm_context != @as(*anyopaque, @ptrCast(realm)))
        return heap.create(StringCell, .string);

    const safe_epoch = reserveBatchEpochIfSafe(machine.gc) orelse {
        machine.gc_string_reserve.clearRetainingCapacity();
        return heap.create(StringCell, .string);
    };
    if (machine.gc_string_reserve.items.len != 0 and machine.gc_string_reserve_epoch != safe_epoch) {
        machine.gc_string_reserve.clearRetainingCapacity();
    }

    const reserve_batch = 16;
    if (machine.gc_string_reserve.items.len == 0) {
        if (machine.gc_managed_string_warmup < reserve_batch) {
            machine.gc_managed_string_warmup += 1;
            return heap.create(StringCell, .string);
        }
        try machine.gc_string_reserve.ensureUnusedCapacity(machine.gcRootAllocator(), reserve_batch);
        var fresh: [reserve_batch]*StringCell = undefined;
        const count = try heap.createBatch(StringCell, .string, &fresh);
        std.debug.assert(count != 0);
        // Always initialize every allocated GC `.string` cell BEFORE checking
        // `reserveBatchEpochIfSafe`, so an epoch transition during `createBatch`
        // can never leave uninitialized live cells in the heap for sweep to
        // finalize.
        for (fresh[0..count]) |cell| {
            cell.* = .{ .bytes = &.{}, .hash = strcell.uninternedHashState("") };
            cell.setGcManaged(true);
        }
        const post_epoch = reserveBatchEpochIfSafe(machine.gc) orelse {
            return fresh[0];
        };
        for (fresh[0..count]) |cell| {
            machine.gc_string_reserve.appendAssumeCapacity(cell);
        }
        machine.gc_string_reserve_epoch = post_epoch;
        if (builtin.is_test) _ = string_batch_cells_for_testing.fetchAdd(count, .monotonic);
    }
    return machine.gc_string_reserve.pop().?;
}

fn finishManagedString(heap: *Heap, bytes: []u8) std.mem.Allocator.Error!*StringCell {
    const realm = active_realm_context orelse heap.ctx.context;
    strcell.debugAssertWtf8(bytes); // tripwire on the WTF-8 input
    const h = strcell.uninternedHashState(bytes);
    const stored = try strcell.storedImage(realm.gpa, bytes, h); // consumes bytes
    return finishManagedStoredString(heap, stored, h);
}

fn allocManagedString(
    raw: *anyopaque,
    _: std.mem.Allocator,
    source: []const u8,
) std.mem.Allocator.Error!*StringCell {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const realm = active_realm_context orelse heap.ctx.context;
    const bytes = try strcell.canonicalizeSurrogates(realm.gpa, source);
    return finishManagedString(heap, bytes);
}

fn allocatorsEqual(a: std.mem.Allocator, b: std.mem.Allocator) bool {
    if (a.vtable != b.vtable) return false;
    if (a.vtable == std.heap.smp_allocator.vtable) return true;
    if (a.vtable == std.heap.page_allocator.vtable) return true;
    if (builtin.link_libc and a.vtable == std.heap.c_allocator.vtable) return true;
    return a.ptr == b.ptr;
}

fn allocManagedStringOwned(
    raw: *anyopaque,
    source_allocator: std.mem.Allocator,
    source: []u8,
) std.mem.Allocator.Error!*StringCell {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const realm = active_realm_context orelse heap.ctx.context;
    const target_allocator = realm.gpa;
    if (allocatorsEqual(source_allocator, target_allocator) and
        std.mem.indexOfScalar(u8, source, 0xED) == null)
    {
        return finishManagedString(heap, source);
    }
    defer source_allocator.free(source);
    const bytes = try strcell.canonicalizeSurrogates(target_allocator, source);
    return finishManagedString(heap, bytes);
}

fn allocManagedStringAsciiAffixes(
    raw: *anyopaque,
    _: std.mem.Allocator,
    prefix: []const u8,
    middle: []const u8,
    middle_flat_latin1: bool,
    suffix: []const u8,
) std.mem.Allocator.Error!*StringCell {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const realm = active_realm_context orelse heap.ctx.context;
    const prepared = try strcell.prepareAsciiAffixedString(realm.gpa, prefix, middle, middle_flat_latin1, suffix);
    return finishManagedStoredString(heap, prepared.stored, prepared.hash);
}

fn allocManagedBoundName(
    raw: *anyopaque,
    _: std.mem.Allocator,
    source: *const StringCell,
) std.mem.Allocator.Error!*StringCell {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const realm = active_realm_context orelse heap.ctx.context;
    const prepared = try strcell.prepareBoundNameWithCounter(realm.gpa, source, &realm.gc_string_bytes_live);
    errdefer prepared.deinit(realm.gpa);
    const cell = try heap.create(StringCell, .string);
    cell.* = .{
        .bytes = prepared.bytes,
        .hash = prepared.hash,
        .aux = .init(@ptrCast(&prepared.owner.aux_header)),
    };
    cell.setGcManaged(true);
    if (prepared.new_backing_bytes > 0) {
        prepared.owner.backing.bytes_live = &realm.gc_string_bytes_live;
        _ = @atomicRmw(usize, &realm.gc_string_bytes_live, .Add, prepared.new_backing_bytes, .monotonic);
    }
    return cell;
}

fn allocManagedJoined(
    raw: *anyopaque,
    left: *const StringCell,
    right: *const StringCell,
) std.mem.Allocator.Error!?*StringCell {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const realm = active_realm_context orelse heap.ctx.context;
    const prepared = try strcell.prepareJoined(realm.gpa, left, right, &realm.gc_string_bytes_live) orelse return null;
    errdefer prepared.deinit();
    const cell = try takeManagedStringCell(heap, realm);
    cell.* = .{
        .bytes = prepared.bytes,
        .hash = prepared.hash,
        .aux = .init(@ptrCast(&prepared.backing.aux_header)),
    };
    cell.setGcManaged(true);
    return cell;
}

/// Whether the current thread's cell-allocation funnels target the GC heap.
/// Callers use this immediately after allocation to persist exact ownership on
/// cell types that can also be embedded in a Context or allocated by an arena.
pub inline fn allocationsAreManaged() bool {
    return active_heap != null;
}

/// Freeable allocator for invocation-local indexes whose keys/values are owned
/// elsewhere. Precise realms use the same accounted backing allocator as their
/// managed cells; arena-only interpreters fall back to their existing lifetime.
pub fn temporaryAllocator(fallback: std.mem.Allocator) std.mem.Allocator {
    if (active_heap == null) return fallback;
    const realm = active_realm_context orelse return fallback;
    return realm.gpa;
}

pub const BlockedRecovery = enum { collect, spend_reserve };

/// Make room for an allocation that missed the heap limit while its caller held
/// a lock the tracer takes. Call with that lock released, then try again.
pub fn recoverBlockedAllocation(recovery: BlockedRecovery) bool {
    const realm = active_realm_context orelse return false;
    // Realms that share a heap share the limit of the one that owns it.
    const owner = if (realm.gc_state) |state| state.realms.owner else realm;
    const budget = owner.budget_allocator orelse return false;
    return budget.recoverBlocked(recovery);
}

/// Return the accounted `gpa` of the realm that owns `cell` (matching
/// `finalize`), preventing cross-realm UAFs when a sibling realm allocates
/// auxiliary backing (e.g. `Utf16Index`) onto a shared `StringCell` (#97).
pub fn cellOwnerAllocator(cell: *const anyopaque, fallback: std.mem.Allocator) std.mem.Allocator {
    const raw = active_heap orelse return fallback;
    return cellOwnerAllocatorThunk(raw, cell) orelse temporaryAllocator(fallback);
}

fn cellOwnerAllocatorThunk(raw: *anyopaque, cell: *const anyopaque) ?std.mem.Allocator {
    const heap: *Heap = @ptrCast(@alignCast(raw));
    const owner = heap.ctx.realmForCell(@constCast(cell)) orelse return null;
    return owner.gpa;
}

/// Relocation-stable identity for a live cell in the current precise heap.
/// Map/Set hashing calls this only from a mutator-owned operation; moving
/// collection is world-stopped and concurrent marking never reclaims cells.
/// Arena/static objects return null and use their lifetime-stable address.
pub fn stableCellIdentity(cell: ?*anyopaque) ?u64 {
    return gc_runtime.stableCellIdentity(cell);
}

/// Install the interpreter currently executing JS on this thread. Allocation
/// failure recovery uses this only as an internal safepoint-owned capability:
/// if no interpreter is active, GC cell OOM recovery remains fail-closed.
pub fn setActiveInterpreter(machine: ?*interp.Interpreter) ?*interp.Interpreter {
    const prev = active_interpreter;
    active_interpreter = machine;
    return prev;
}

pub fn currentInterpreter() ?*interp.Interpreter {
    return active_interpreter;
}

/// Enter the fast half of the private Environment write/collector handshake.
/// The seq_cst counter/flag pair forms a Dekker-style gate: either the mutator
/// observes an armed tracer and falls back to `binding_lock`, or the collector
/// observes this counter and waits until the private write has completed.
pub fn tryEnterPrivateEnvironmentWrite() bool {
    const machine = active_interpreter orelse return false;
    const trace_active = machine.gc_environment_trace_active orelse return false;
    _ = machine.gc_private_environment_writes.fetchAdd(1, .seq_cst);
    if (!trace_active.load(.seq_cst)) return true;
    const previous = machine.gc_private_environment_writes.fetchSub(1, .seq_cst);
    std.debug.assert(previous > 0);
    return false;
}

pub fn leavePrivateEnvironmentWrite() void {
    const machine = active_interpreter orelse unreachable;
    const previous = machine.gc_private_environment_writes.fetchSub(1, .seq_cst);
    std.debug.assert(previous > 0);
}

/// Type-erased entry the `gc_runtime` shim calls at reference-store sites. The
/// heap maintains both the nursery remembered set and the incremental/full mark
/// invariant; see `gc_runtime.barrierFrom`.
fn barrierThunk(raw_heap: *anyopaque, owner: ?*anyopaque, cell: ?*anyopaque) void {
    const heap: *Heap = @ptrCast(@alignCast(raw_heap));
    if (!heap.nursery_enabled and !heap.marking.load(.acquire)) return;
    const child = cell orelse return;
    if (!isPublishedCell(heap, child)) {
        // In Debug the heap reports a cell that is gone. Any other address
        // belongs to an arena, and there is nothing to do for it.
        if (heap.ctx.classifyConservativeInterior(@intFromPtr(child)) != .outside) heap.writeBarrierFrom(owner, cell);
        return;
    }
    if (owner) |parent| if (isPublishedCell(heap, parent)) return heap.writeBarrierFromManaged(parent, child);
    heap.writeBarrier(child);
}

fn weakBarrierThunk(raw_heap: *anyopaque, owner: ?*anyopaque) void {
    const heap: *Heap = @ptrCast(@alignCast(raw_heap));
    if (!heap.nursery_enabled) return;
    const parent = owner orelse return heap.writeBarrierWeak(null);
    heap.writeBarrierWeak(if (isPublishedCell(heap, parent)) parent else null);
}

/// Whether `pointer` is a live cell of `heap`. The heap itself walks over all
/// of its cells before it says no, although every cell is in the backing.
fn isPublishedCell(heap: *Heap, pointer: *anyopaque) bool {
    const header_stride = comptime std.mem.alignForward(usize, @sizeOf(Heap.Header), 16);
    const address = std.math.sub(usize, @intFromPtr(pointer), header_stride) catch return false;
    if (address == 0) return false;
    return heap.ctx.ownsCellAllocation(@ptrFromInt(address));
}

fn managedBarrierThunk(raw_heap: *anyopaque, owner: *anyopaque, cell: *anyopaque) void {
    const heap: *Heap = @ptrCast(@alignCast(raw_heap));
    heap.writeBarrierFromManaged(owner, cell);
}

/// Insertion write barrier for a stored `Value`. Objects and heap-managed
/// runtime strings carry cells; static/arena/interned strings are filtered.
/// Call at every post-creation store of a reference into a live GC cell.
pub inline fn barrierValue(v: Value) void {
    if (v.isObject()) {
        gc_runtime.barrier(@ptrCast(v.asObj()));
    } else if (v.isString()) {
        const cell = v.asStringCell();
        if (cell.isGcManaged()) gc_runtime.barrier(@constCast(cell));
    }
}

pub inline fn barrierValueFrom(owner: ?*anyopaque, v: Value) void {
    if (v.isObject()) {
        gc_runtime.barrierFrom(owner, @ptrCast(v.asObj()));
    } else if (v.isString()) {
        const cell = v.asStringCell();
        if (cell.isGcManaged()) gc_runtime.barrierFrom(owner, @constCast(cell));
    }
}

/// Barrier a Value edge whose owner is a proven exact live payload from the
/// active heap. Object tags and managed-string metadata prove exact children;
/// arena mode falls back to the tolerant hook.
pub inline fn barrierValueFromManaged(owner: *anyopaque, v: Value) void {
    if (v.isObject()) {
        const child: *anyopaque = @ptrCast(v.asObj());
        if (!barrierExactManagedCellFrom(owner, child)) gc_runtime.barrierFrom(owner, child);
    } else if (v.isString()) {
        const cell = v.asStringCell();
        if (cell.isGcManaged()) {
            const child: *anyopaque = @ptrCast(@constCast(cell));
            if (!barrierExactManagedCellFrom(owner, child)) gc_runtime.barrierFrom(owner, child);
        }
    }
}

/// Insertion write barrier for a stored cell pointer (Object/Environment/…).
pub inline fn barrierCell(cell: ?*anyopaque) void {
    gc_runtime.barrier(cell);
}

/// Shade a cell ONLY when an incremental or concurrent mark cycle is active.
/// Used by `WeakRef.prototype.deref()` so an idle generational nursery does not
/// conservatively pin a dereferenced young target into the remembered set.
pub inline fn barrierMarkOnly(cell: ?*anyopaque) void {
    const raw = active_heap orelse return;
    const heap: *Heap = @ptrCast(@alignCast(raw));
    if (heap.marking.load(.acquire)) gc_runtime.barrier(cell);
}

pub inline fn barrierCellFrom(owner: ?*anyopaque, cell: ?*anyopaque) void {
    gc_runtime.barrierFrom(owner, cell);
}

/// Barrier an edge whose owner and child are known exact live payloads from the
/// active heap. Returns false in arena mode so callers can retain their generic
/// store path. The strict zig-gc entry avoids classifying either pointer through
/// the tolerant live-payload index.
pub inline fn barrierExactManagedCellFrom(owner: *anyopaque, cell: *anyopaque) bool {
    const raw = active_heap orelse return false;
    const heap: *Heap = @ptrCast(@alignCast(raw));
    heap.writeBarrierFromManaged(owner, cell);
    return true;
}

pub inline fn barrierWeak(owner: ?*anyopaque) void {
    gc_runtime.barrierWeak(owner);
}

/// Allocate an `Object` cell from the thread's active GC heap (tagged
/// `.object`), or `arena` when the GC is off. The dominant allocation funnel:
/// the migrated `*.create(value.Object)` sites call this with the allocator
/// they already had in scope as the fallback.
pub fn allocObj(arena: std.mem.Allocator) std.mem.Allocator.Error!*Object {
    if (active_heap) |h| {
        const heap: *Heap = @ptrCast(@alignCast(h));
        const o = try heap.create(Object, .object);
        o.* = .{};
        o.initInlineSlots();
        return o;
    }
    const o = try arena.create(Object);
    o.* = .{};
    o.initInlineSlots();
    return o;
}

/// Per-side-cell allocation funnels — same thread-local-active-heap rule as
/// `allocObj`, each tagged with its own `CellKind` so `trace`/`finalize`
/// dispatch correctly. These make the *cell* heap uniform (every heap object a
/// GC cell), the prerequisite for sound quiescent-point collection. Known
/// runtime side buffers owned by these cells are now either traced as ordinary
/// fields or recorded as GC-owned backing stores and released by finalizers.
fn allocCell(comptime T: type, kind: CellKind, arena: std.mem.Allocator) std.mem.Allocator.Error!*T {
    const cell = if (active_heap) |h| blk: {
        const heap: *Heap = @ptrCast(@alignCast(h));
        break :blk try heap.create(T, kind);
    } else try arena.create(T);
    if (kind == .environment) if (active_interpreter) |machine|
        machine.recordExecutionTier(.environment_allocations);
    return cell;
}

/// Slot bytes are allocated before the cell, so its complete initialized
/// payload can be handed to a precise root without an intervening allocation.
/// Only managed frames own individually freeable backing; arena mode retains
/// its established bulk lifetime and synthetic Frames retain default metadata.
pub fn allocFrame(arena: std.mem.Allocator, count: usize) std.mem.Allocator.Error!*vm.Frame {
    const managed = allocationsAreManaged();
    const allocator = temporaryAllocator(arena);
    const slots = try allocator.alloc(Value, count);
    errdefer allocator.free(slots);
    @memset(slots, Value.undef());
    const frame = try allocCell(vm.Frame, .frame, arena);
    frame.* = .{
        .slots = slots,
        .parent = null,
        .gc_managed = managed,
        .slot_allocator = if (managed) allocator else null,
        .slot_capacity = count,
    };
    return frame;
}

pub fn allocEnv(arena: std.mem.Allocator) std.mem.Allocator.Error!*Environment {
    return allocCell(Environment, .environment, arena);
}
/// A JS function and its function object share one `.object` cell: the
/// Object at the cell start, so object Values and object marks address the
/// cell, and the Function at `closure_function_offset` after it. Object
/// tracing, relocation and finalization therefore cover the function, and a
/// `*Function` is an interior pointer: mark, barrier and relocate it through
/// `functionCell`. Every engine Function is allocated this way.
pub const closure_function_offset = std.mem.alignForward(usize, @sizeOf(Object), @alignOf(interp.Function));
const ClosureCell = struct {
    bytes: [closure_function_offset + @sizeOf(interp.Function)]u8 align(@max(@alignOf(Object), @alignOf(interp.Function))),
};

pub const Closure = struct { object: *Object, function: *interp.Function };

/// Allocate a function object and its Function in one cell. The Object is
/// default-initialized; the caller initializes the Function before its next
/// safepoint and before linking it with `setJsFunction`.
pub fn allocClosure(arena: std.mem.Allocator) std.mem.Allocator.Error!Closure {
    const cell = if (active_heap) |h| blk: {
        const heap: *Heap = @ptrCast(@alignCast(h));
        break :blk try heap.create(ClosureCell, .object);
    } else try arena.create(ClosureCell);
    const object: *Object = @ptrCast(cell);
    object.* = .{};
    object.initInlineSlots();
    return .{ .object = object, .function = closureFunction(object) };
}

/// The Function stored in function object `object`'s cell.
pub inline fn closureFunction(object: *Object) *interp.Function {
    return @ptrFromInt(@intFromPtr(object) + closure_function_offset);
}

/// The function object whose cell holds `function`.
pub inline fn functionCell(function: *interp.Function) *Object {
    return @ptrFromInt(@intFromPtr(function) - closure_function_offset);
}

/// Rewrite a `*Function` root after relocation: the function moved with its
/// object's cell, which is what the relocation plan records.
fn rewriteFunctionSlot(v: anytype, slot: **interp.Function) void {
    const cell: *Object = @ptrCast(@alignCast(v.resolve(@ptrCast(functionCell(slot.*)))));
    slot.* = closureFunction(cell);
}
pub fn allocPromise(arena: std.mem.Allocator) std.mem.Allocator.Error!*promise.Promise {
    return allocCell(promise.Promise, .promise, arena);
}
pub fn allocGenerator(arena: std.mem.Allocator) std.mem.Allocator.Error!*vm.Generator {
    const g = try allocCell(vm.Generator, .generator, arena);
    initGeneratorBacking(g);
    return g;
}

pub fn initGeneratorBacking(g: *vm.Generator) void {
    if (active_heap) |h| {
        const heap: *Heap = @ptrCast(@alignCast(h));
        const realm = active_realm_context orelse heap.ctx.context;
        g.backing_allocator = realm.gpa;
        g.backing_stores_live = &realm.gc_generator_backing_stores_live;
    }
}
pub fn allocBoundFn(arena: std.mem.Allocator) std.mem.Allocator.Error!*interp.Interpreter.BoundFn {
    return allocCell(interp.Interpreter.BoundFn, .bound_fn, arena);
}
pub fn allocIterHelper(arena: std.mem.Allocator) std.mem.Allocator.Error!*value.IterHelper {
    return allocCell(value.IterHelper, .iter_helper, arena);
}
pub fn allocModuleNs(arena: std.mem.Allocator) std.mem.Allocator.Error!*interp.ModuleNs {
    return allocCell(interp.ModuleNs, .module_ns, arena);
}

// ---------------------------------------------------------------------------
// Test — validate the real `traceObject` logic against real `value.Object`s,
// driven by a minimal test binding (roots are a list, not a Context). Proves
// the binding traces proto/slots/accessors and reclaims cycles + garbage.
// ---------------------------------------------------------------------------

const TestEngine = struct {
    pub const Kind = CellKind;
    gpa: std.mem.Allocator,
    roots: std.ArrayListUnmanaged(*Object) = .empty,

    pub fn traceRoots(self: *TestEngine, v: anytype) void {
        for (self.roots.items) |o| v.mark(o);
    }
    pub fn trace(cell: *anyopaque, kind: @This().Kind, v: anytype) void {
        // The test only builds .object cells; reuse the production tracer.
        std.debug.assert(kind == .object);
        traceObject(@ptrCast(@alignCast(cell)), v);
    }
    /// A dying Object owns its slots/elements/accessors backing memory (the GC
    /// frees only the cell itself), so finalize releases them — the same
    /// responsibility M1's real finalize carries for non-arena sub-allocations.
    pub fn finalize(self: *TestEngine, cell: *anyopaque, kind: @This().Kind) void {
        std.debug.assert(kind == .object);
        const o: *Object = @ptrCast(@alignCast(cell));
        if (o.slotsState()) |state| {
            state.list.deinit(self.gpa);
            self.gpa.destroy(state);
        }
        if (o.elementsState()) |state| {
            state.list.deinit(self.gpa);
            self.gpa.destroy(state);
        }
        if (o.accessorsMap()) |acc| {
            acc.deinit(self.gpa);
            self.gpa.destroy(acc);
        }
        if (o.coldState()) |cold| self.gpa.destroy(cold);
        if (o.storageState()) |storage| self.gpa.destroy(storage);
    }
};

test "gc binding: real Object graph — proto/slots/accessors survive, garbage swept" {
    const a = std.testing.allocator;
    var shape_arena = std.heap.ArenaAllocator.init(a);
    defer shape_arena.deinit();
    const shape_root = try Shape.createRoot(shape_arena.allocator());
    var eng = TestEngine{ .gpa = a };
    defer eng.roots.deinit(a);

    var heap = gc.Heap(TestEngine).init(a, &eng);
    defer heap.deinit(); // finalizes every survivor (freeing its slots/accessors)

    // root --slot--> child --proto--> gp ; gp --slot--> root (cycle).
    const root = try heap.create(Object, .object);
    root.* = .{};
    const child = try heap.create(Object, .object);
    child.* = .{};
    const gp = try heap.create(Object, .object);
    gp.* = .{};
    const garbage = try heap.create(Object, .object);
    garbage.* = .{};

    var occupied_shape = Shape{
        .parent = null,
        .name = "edge",
        .slot = 0,
        .deleted = false,
        .count = 1,
        .live_count = 1,
        .depth = 1,
        .owner = shape_root.owner,
    };
    root.shape = &occupied_shape;
    root.inline_slots[0] = Value.obj(child);
    child.proto = gp;
    gp.shape = &occupied_shape;
    gp.inline_slots[0] = Value.obj(root); // cycle back to the root
    // `garbage` is unreferenced.
    try eng.roots.append(a, root);
    try std.testing.expectEqual(@as(usize, 4), heap.live_cells);

    heap.collect();
    // root, child, gp reachable; garbage collected (finalize freed its memory).
    try std.testing.expectEqual(@as(usize, 3), heap.live_cells);

    // Accessor edges are traced too: attach one to a fresh rooted object.
    const holder = try heap.create(Object, .object);
    holder.* = .{};
    const acc_target = try heap.create(Object, .object);
    acc_target.* = .{};
    const hash_context = value.ObjectNameHashContext{ .seed = 0x57d2_3c9a_b410_68ef };
    const map = try a.create(value.ObjectNameMapUnmanaged(value.Accessor));
    map.* = .{};
    try map.put(a, "x", .{ .get = Value.obj(acc_target), .set = null }, hash_context);
    const holder_cold = try holder.ensureCold(a);
    holder.storageState().?.setNamedHashContext(hash_context);
    holder_cold.accessors.store(map, .monotonic);
    try eng.roots.append(a, holder);

    heap.collect();
    // root-set {root,child,gp,holder,acc_target} all live; nothing new dies.
    try std.testing.expectEqual(@as(usize, 5), heap.live_cells);

    // Drop every root → everything is garbage; finalize frees each cell's memory.
    eng.roots.clearRetainingCapacity();
    heap.collect();
    try std.testing.expectEqual(@as(usize, 0), heap.live_cells);
}

test "gc pruneDeadWeakEntries removes dead weak keys with unordered tail removal" {
    const a = std.testing.allocator;
    var live_key: u8 = 1;
    var dead_key_a: u8 = 2;
    var dead_key_b: u8 = 3;

    var cold = value.ObjectColdState{};
    var collection = value.ObjectCollectionState{};
    cold.collection_state.store(&collection, .release);
    var storage = value.ObjectStorageState{ .owner_allocator = a };
    storage.cold.store(&cold, .monotonic);
    var o = Object{ .is_weak = true, .is_map = true, .storage = .init(&storage) };
    defer collection.weak_entries.deinit(a);
    try collection.weak_entries.append(a, .{ .key = @ptrCast(&dead_key_a), .value = Value.num(10) });
    try collection.weak_entries.append(a, .{ .key = @ptrCast(&dead_key_b), .value = Value.num(20) });
    try collection.weak_entries.append(a, .{ .key = @ptrCast(&live_key), .value = Value.num(30) });

    const FakeHeap = struct {
        live: ?*anyopaque,
        pub fn isLive(self: *const @This(), ptr: ?*anyopaque) bool {
            return ptr != null and ptr == self.live;
        }
    };
    const heap = FakeHeap{ .live = @ptrCast(&live_key) };

    try std.testing.expect(!pruneDeadWeakEntries(&o, &heap));
    try std.testing.expectEqual(@as(usize, 1), collection.weak_entries.items.len);
    try std.testing.expectEqual(@intFromPtr(&live_key), @intFromPtr(collection.weak_entries.items[0].key.?));
}

test "microtask transfer shades its graph after the concurrent root scan" {
    const ctx = try ContextMod.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer ctx.destroy();
    ctx.gc_scan_native_stack = false;
    const saved = setActiveContext(ctx);
    defer restoreActiveContext(saved);
    const heap = ctx.gc.?;
    heap.collect();
    const baseline = heap.live_cells;
    const object = try allocObj(ctx.arena());
    const child = try allocObj(ctx.arena());
    try object.setOwn(ctx.arena(), ctx.root_shape, "child", Value.obj(child));
    var source = promise.MicrotaskQueue{};
    try source.append(ctx.arena(), promise.Microtask.initCallback(Value.obj(object)));
    var transfer = promise.MicrotaskTransfer{};
    try ctx.microtasks.prepareTransfer(ctx.arena(), &transfer);
    heap.beginConcurrentMark();
    var visitor = Heap.Visitor{ .heap = heap };
    try std.testing.expect(!visitor.isMarked(object));
    ctx.microtasks.acquire();
    ctx.microtasks.publishTransfer(&source, &transfer);
    ctx.microtasks.release();
    try std.testing.expect(visitor.isMarked(object));
    while (!heap.concurrentMarkRound()) {}
    heap.finishConcurrentMark();
    try std.testing.expectEqual(baseline + 2, heap.live_cells);
    try std.testing.expectEqual(child, transfer.pendingItems()[0].payload.callback.asObj().getOwn("child").?.asObj());
    var machine = ctx.interpreter();
    try promise.materializeSettlementBatches(&machine, &ctx.microtasks);
    try std.testing.expectEqual(.consumed, transfer.state);
    ctx.microtasks.clearRetainingCapacity();
    heap.collect();
    try std.testing.expectEqual(baseline, heap.live_cells);
}

test "microtask transferred backing traces and relocates only its owned suffix" {
    var old_objects: [3]Object = @splat(.{});
    var new_objects = old_objects;
    var jobs: [3]promise.Microtask = undefined;
    for (&jobs, &old_objects) |*job, *object| job.* = promise.Microtask.initCallback(Value.obj(object));
    var transfer = promise.MicrotaskTransfer{
        .state = .queued,
        .items = .fromOwnedSlice(&jobs),
        .head = 1,
    };
    var descriptor = promise.Microtask.initTransferredBatch(&transfer);
    const Visitor = struct {
        old: *[3]Object,
        new: *[3]Object,
        seen: [3]bool = @splat(false),
        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            for (self.old, 0..) |*object, i|
                if (cell == @as(*anyopaque, @ptrCast(object))) {
                    self.seen[i] = true;
                };
        }
        pub fn resolve(self: *@This(), old: *anyopaque) *anyopaque {
            for (self.old, 0..) |*object, i|
                if (old == @as(*anyopaque, @ptrCast(object))) return &self.new[i];
            return old;
        }
    };
    var visitor = Visitor{ .old = &old_objects, .new = &new_objects };
    traceMicrotask(descriptor, &visitor);
    try std.testing.expectEqual([_]bool{ false, true, true }, visitor.seen);
    relocateMicrotask(&descriptor, &visitor);
    try std.testing.expectEqual(&old_objects[0], jobs[0].payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[1], jobs[1].payload.callback.asObj());
    try std.testing.expectEqual(&new_objects[2], jobs[2].payload.callback.asObj());
    try std.testing.expectEqual(&transfer, descriptor.payload.transfer);
}

test "gc traces only the active microtask variant" {
    const Recorder = struct {
        marked: [8]?*anyopaque = .{ null, null, null, null, null, null, null, null },
        len: usize = 0,

        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            const p = cell orelse return;
            self.marked[self.len] = p;
            self.len += 1;
        }

        fn contains(self: *const @This(), cell: *anyopaque) bool {
            for (self.marked[0..self.len]) |marked| {
                if (marked == cell) return true;
            }
            return false;
        }
    };

    var reaction_handler = Object{};
    var reaction_argument = Object{};
    var thenable = Object{};
    var then_fn = Object{};
    var reaction_result = promise.Promise{ .gc_owned = true };
    var settlement_result = promise.Promise{ .gc_owned = true };
    var thenable_result = promise.Promise{ .gc_owned = true };

    var reaction_marks = Recorder{};
    traceMicrotask(promise.Microtask.initReaction(
        promise.Reaction.initPromise(Value.obj(&reaction_handler), &reaction_result),
        Value.obj(&reaction_argument),
        true,
    ), &reaction_marks);
    try std.testing.expectEqual(@as(usize, 3), reaction_marks.len);
    try std.testing.expect(reaction_marks.contains(&reaction_handler));
    try std.testing.expect(reaction_marks.contains(&reaction_argument));
    try std.testing.expect(reaction_marks.contains(&reaction_result));

    var settlement_marks = Recorder{};
    traceMicrotask(promise.Microtask.initSettlementBatch(&settlement_result, true), &settlement_marks);
    try std.testing.expectEqual(@as(usize, 1), settlement_marks.len);
    try std.testing.expect(settlement_marks.contains(&settlement_result));

    var thenable_marks = Recorder{};
    traceMicrotask(promise.Microtask.initThenable(Value.obj(&thenable), Value.obj(&then_fn), &thenable_result), &thenable_marks);
    try std.testing.expectEqual(@as(usize, 3), thenable_marks.len);
    try std.testing.expect(thenable_marks.contains(&thenable));
    try std.testing.expect(thenable_marks.contains(&then_fn));
    try std.testing.expect(thenable_marks.contains(&thenable_result));

    var next_tick_callback = Object{};
    var next_tick_first = Object{};
    var next_tick_second = Object{};
    const next_tick_args = [_]Value{ Value.obj(&next_tick_first), Value.obj(&next_tick_second) };
    var next_tick_marks = Recorder{};
    traceMicrotask(promise.Microtask.initNextTick(Value.undef(), Value.obj(&next_tick_callback), &next_tick_args, false), &next_tick_marks);
    try std.testing.expectEqual(@as(usize, 3), next_tick_marks.len);
    try std.testing.expect(next_tick_marks.contains(&next_tick_callback));
    try std.testing.expect(next_tick_marks.contains(&next_tick_first));
    try std.testing.expect(next_tick_marks.contains(&next_tick_second));
}

test "Wasm relocation: direct and exception-payload execution roots" {
    const Recorder = struct {
        marked: [24]?*anyopaque = @splat(null),
        len: usize = 0,

        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            const ptr = cell orelse return;
            self.marked[self.len] = ptr;
            self.len += 1;
        }

        fn contains(self: *const @This(), cell: *anyopaque) bool {
            for (self.marked[0..self.len]) |marked|
                if (marked == cell) return true;
            return false;
        }
    };

    var stack_ref = Object{};
    var local_ref = Object{};
    var numeric_only = Object{};
    var funcref_only = Object{};
    var nested_ref = Object{};
    var pending_ref = Object{};
    var aggregate_ref = Object{};
    var host_ref = Object{};
    var wrapper_ref = Object{};
    var js_exception_ref = Object{};
    var payload_only_ref = Object{};
    var new_stack_ref = Object{};
    var new_local_ref = Object{};
    var new_nested_ref = Object{};
    var new_pending_ref = Object{};
    var new_aggregate_ref = Object{};
    var new_host_ref = Object{};
    var new_wrapper_ref = Object{};
    var new_js_exception_ref = Object{};
    var new_payload_only_ref = Object{};
    var dummy_tag: u8 = 0;
    var dummy_owner: u8 = 0;
    var aggregate_value = Value.obj(&aggregate_ref);
    const AggregateTrace = struct {
        fn trace(reference: *value.WasmGcRef, raw: *anyopaque, mark: value.WasmGcMarkValueFn) void {
            const child: *Value = @ptrCast(@alignCast(reference.context));
            mark(raw, child.*);
        }

        fn relocate(reference: *value.WasmGcRef, raw: *anyopaque, rewrite: value.WasmGcRewriteValueFn) void {
            const child: *Value = @ptrCast(@alignCast(reference.context));
            rewrite(raw, child);
        }
    };
    var aggregate_header: value.WasmGcRef = .{
        .context = @ptrCast(&aggregate_value),
        .trace = AggregateTrace.trace,
        .relocate = AggregateTrace.relocate,
    };
    var nested_payload = [_]value.WasmSlot{
        .{ .externref = Value.obj(&nested_ref) },
        .{ .externref = Value.obj(&payload_only_ref) },
    };
    var nested_externrefs = [_]Value{Value.obj(&nested_ref)};
    var nested_exception: value.WasmException = .{
        .tag = @ptrCast(&dummy_tag),
        .payload = &nested_payload,
        .externrefs = &nested_externrefs,
        .owner = @ptrCast(&dummy_owner),
        .wrapper = .init(&wrapper_ref),
    };
    var pending_payload = [_]value.WasmSlot{.{ .externref = Value.obj(&pending_ref) }};
    var pending_externrefs = [_]Value{Value.obj(&pending_ref)};
    var pending_exception: value.WasmException = .{
        .tag = @ptrCast(&dummy_tag),
        .payload = &pending_payload,
        .externrefs = &pending_externrefs,
        .owner = @ptrCast(&dummy_owner),
        .is_js_exception = true,
        .js_exception = Value.obj(&js_exception_ref),
    };
    var stack = [_]value.WasmSlot{
        .{ .numeric = @intFromPtr(&numeric_only) },
        .{ .funcref = @ptrCast(&funcref_only) },
        .{ .externref = Value.obj(&stack_ref) },
        .{ .exnref = &nested_exception },
        .{ .gcref = &aggregate_header },
        .{ .hostref = Value.obj(&host_ref) },
        .{ .externalized_gcref = &aggregate_header },
    };
    var locals = [_]value.WasmSlot{.{ .externref = Value.obj(&local_ref) }};
    var roots: value.WasmExecutionRoots = .{
        .stack = &stack,
        .locals = &locals,
        .exceptions = &.{&pending_exception},
    };
    var recorder: Recorder = .{};
    traceWasmExecutionRoots(&roots, &recorder);
    try std.testing.expect(recorder.contains(&stack_ref));
    try std.testing.expect(recorder.contains(&local_ref));
    try std.testing.expect(recorder.contains(&nested_ref));
    try std.testing.expect(recorder.contains(&pending_ref));
    try std.testing.expect(recorder.contains(&aggregate_ref));
    try std.testing.expect(recorder.contains(&host_ref));
    try std.testing.expect(recorder.contains(&wrapper_ref));
    try std.testing.expect(recorder.contains(&js_exception_ref));
    try std.testing.expect(recorder.contains(&payload_only_ref));
    try std.testing.expect(!recorder.contains(&numeric_only));
    try std.testing.expect(!recorder.contains(&funcref_only));

    const Plan = struct {
        old: [9]*Object,
        new: [9]*Object,

        pub fn resolve(self: *const @This(), pointer: *anyopaque) *anyopaque {
            for (self.old, self.new) |old, new|
                if (pointer == @as(*anyopaque, @ptrCast(old))) return @ptrCast(new);
            return pointer;
        }
    };
    const plan = Plan{
        .old = .{ &stack_ref, &local_ref, &nested_ref, &pending_ref, &aggregate_ref, &host_ref, &wrapper_ref, &js_exception_ref, &payload_only_ref },
        .new = .{ &new_stack_ref, &new_local_ref, &new_nested_ref, &new_pending_ref, &new_aggregate_ref, &new_host_ref, &new_wrapper_ref, &new_js_exception_ref, &new_payload_only_ref },
    };
    relocateWasmExecutionRoots(&roots, &plan);
    try std.testing.expectEqual(&new_stack_ref, stack[2].externref.asObj());
    try std.testing.expectEqual(&new_nested_ref, nested_payload[0].externref.asObj());
    try std.testing.expectEqual(&new_payload_only_ref, nested_payload[1].externref.asObj());
    try std.testing.expectEqual(&new_wrapper_ref, nested_exception.wrapper.load(.acquire).?);
    try std.testing.expectEqual(&new_js_exception_ref, pending_exception.js_exception.asObj());
    try std.testing.expectEqual(&new_nested_ref, nested_externrefs[0].asObj());
    try std.testing.expectEqual(&new_aggregate_ref, aggregate_value.asObj());
    try std.testing.expectEqual(&new_host_ref, stack[5].hostref.asObj());
    try std.testing.expectEqual(&new_local_ref, locals[0].externref.asObj());
    try std.testing.expectEqual(&new_pending_ref, pending_payload[0].externref.asObj());
    try std.testing.expectEqual(&new_pending_ref, pending_externrefs[0].asObj());
    try std.testing.expectEqual(@intFromPtr(&numeric_only), stack[0].numeric);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&funcref_only)), stack[1].funcref);
}

test "Promise job cached OOM value is a precise interpreter root and relocation slot" {
    const ctx = try ContextMod.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer ctx.destroy();
    const saved = setActiveContext(ctx);
    defer restoreActiveContext(saved);
    var machine = ctx.interpreter();
    try ctx.pushActiveInterpreter(&machine);
    defer ctx.popActiveInterpreter(&machine);
    ctx.gc_scan_native_stack = false;
    const heap = ctx.gc.?;
    heap.collect();
    const baseline = heap.live_cells;
    const object = try allocObj(ctx.arena());
    const child = try allocObj(ctx.arena());
    try object.setOwn(ctx.arena(), ctx.root_shape, "child", Value.obj(child));
    machine.out_of_memory_exception = Value.obj(object);
    heap.collect();
    try std.testing.expectEqual(baseline + 2, heap.live_cells);
    try std.testing.expectEqual(child, machine.out_of_memory_exception.asObj().getOwn("child").?.asObj());
    const Plan = struct {
        old: *Object,
        new: *Object,
        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            return if (old == @as(*anyopaque, @ptrCast(self.old))) self.new else old;
        }
    };
    var relocated = Object{};
    const plan = Plan{ .old = object, .new = &relocated };
    relocateInterpreterRoots(&machine, &plan);
    try std.testing.expectEqual(&relocated, machine.out_of_memory_exception.asObj());
    machine.out_of_memory_exception = Value.undef();
    heap.collect();
    try std.testing.expectEqual(baseline, heap.live_cells);
}

test "setActiveHeap clears TLS slab-range cache and generator trace/relocate visits scratch" {
    stable_identity_range_heap = @ptrFromInt(0x1000);
    stable_identity_range_epoch = 1;
    stable_identity_range_start = 0x2000;
    stable_identity_range_end = 0x3000;
    stable_identity_range_slot_size = 64;
    const prev = setActiveHeap(null);
    defer _ = setActiveHeap(prev);
    try std.testing.expectEqual(@as(?*anyopaque, null), stable_identity_range_heap);
    try std.testing.expectEqual(@as(u64, 0), stable_identity_range_epoch);

    var old_scratch_obj = Object{};
    var new_scratch_obj = Object{};
    var scratch = [_]Value{Value.obj(&old_scratch_obj)};
    var env = Environment{ .arena = std.testing.allocator };
    var chunk = bytecode.Chunk{ .arena = std.testing.allocator };
    var gen = vm.Generator{
        .chunk = &chunk,
        .env = &env,
        .exec = .{ .scratch = &scratch },
    };
    const Visitor = struct {
        saw_scratch: bool = false,
        target: *Object,
        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            if (cell == @as(?*anyopaque, @ptrCast(self.target))) self.saw_scratch = true;
        }
        pub fn concurrent(_: *const @This()) bool {
            return false;
        }
    };
    var visitor = Visitor{ .target = &old_scratch_obj };
    traceGenerator(&gen, &visitor);
    try std.testing.expect(visitor.saw_scratch);

    const Plan = struct {
        old: *Object,
        new: *Object,
        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            return if (old == @as(*anyopaque, @ptrCast(self.old))) self.new else old;
        }
    };
    const plan = Plan{ .old = &old_scratch_obj, .new = &new_scratch_obj };
    relocateGenerator(&gen, &plan);
    try std.testing.expectEqual(&new_scratch_obj, gen.exec.scratch[0].asObj());
}
