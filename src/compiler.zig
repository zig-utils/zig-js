//! AST → bytecode compiler for the tier-1 VM.
//!
//! Lowers the subset of the AST the VM executes directly. Anything outside that
//! subset (`throw`/`try`, computed method calls, member `++`/`--`) returns
//! `error.Unsupported`, which the Context treats as a signal to run the whole
//! program on the tree-walker instead. That keeps conformance flat while the
//! VM's coverage grows — the compiler is widened one node at a time, never the
//! semantics.
//!
//! Variable resolution happens here, at compile time: a function's parameters
//! and (function-scoped) declarations are assigned frame **slot** indices,
//! captured names become `(depth, slot)` **upvalues**, and anything not found in
//! an enclosing function is a **global** resolved by name against the
//! Environment. Top-level program variables are globals (they persist across
//! `evaluate` calls, like a real global object). Lexical slots carry explicit
//! TDZ/immutability checks; compile-time lexical scopes assign distinct slots to
//! same-named block bindings in the shared activation frame, while captured loop
//! heads use per-iteration declarative environments.

const std = @import("std");
const ast = @import("ast.zig");
const annex_b = @import("annex_b.zig");
const bc = @import("bytecode.zig");
const agent = @import("agent.zig");
const stack_scan = @import("stack_scan.zig");

const Node = ast.Node;
const Chunk = bc.Chunk;
const value_mod = @import("value.zig");
const gc_mod = @import("gc.zig");
const Interpreter = @import("interpreter.zig").Interpreter;
const OperandRoots = @import("interpreter.zig").OperandRoots;
const Value = value_mod.Value;

/// `StackExhausted`: the source nests deeper than this thread's stack allows
/// the compiler or one of its pre-scans to recurse (#937). It is not a lowering
/// limit, so callers report it as a RangeError instead of falling back to the
/// tree-walker, which recurses over the same tree.
pub const CompileError = error{ Unsupported, OutOfMemory, StackExhausted };

const SecureStringHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), value: []const u8) u64 {
        return std.hash.Wyhash.hash(context.seed, value);
    }

    pub fn eql(_: @This(), left: []const u8, right: []const u8) bool {
        return std.mem.eql(u8, left, right);
    }
};

/// Compiler plans use AST node identity, never structural equality. Hash the
/// exact arena address with the compilation secret instead of depending on
/// predictable allocator placement or ASLR for collision resistance.
const SecureIdentityHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), identity: usize) u64 {
        return std.hash.Wyhash.hash(context.seed, std.mem.asBytes(&identity));
    }

    pub fn eql(_: @This(), left: usize, right: usize) bool {
        return left == right;
    }
};

/// One lazy secret belongs to a complete compilation, including every nested
/// function and admission prepass. Compiler maps never escape into a Chunk, so
/// the state can remain stack-owned by the public compilation entry point.
const CompileHashState = struct {
    context: ?SecureStringHashContext = null,
    /// Every identifier each function's subtree reads, found once per
    /// compilation: TDZ analysis of each enclosing function reuses it instead
    /// of walking the nested body again.
    function_identifiers: std.AutoHashMapUnmanaged(*const ast.FunctionNode, []const []const u8) = .empty,
    /// The running compile's string constants, when a collector may run.
    constants: ?*ConstantRoots = null,

    fn candidate(state: *@This()) std.mem.Allocator.Error!SecureStringHashContext {
        if (state.context) |context| return context;
        var seed_bytes: [@sizeOf(u64)]u8 = undefined;
        agent.engineIo().randomSecure(&seed_bytes) catch return error.OutOfMemory;
        return .{ .seed = std.mem.readInt(u64, &seed_bytes, .little) };
    }
};

/// The string constants of a compile that has not returned. They are managed
/// cells that only an unpublished chunk names, and a compile that reaches the
/// heap limit collects in the middle of an allocation: without these roots that
/// collection frees the constants emitted so far.
const ConstantRoots = struct {
    state: *CompileHashState,
    outer: ?*ConstantRoots,
    machine: ?*Interpreter,
    allocator: std.mem.Allocator,
    list: std.ArrayListUnmanaged(value_mod.Value) = .empty,
    operands: OperandRoots,

    /// `self` must stay where it is until `leave`.
    fn enter(self: *ConstantRoots, arena: std.mem.Allocator, state: *CompileHashState) void {
        const machine = gc_mod.currentInterpreter();
        self.* = .{
            .state = state,
            .outer = state.constants,
            .machine = machine,
            .allocator = gc_mod.temporaryAllocator(arena),
            .operands = .{ .previous = if (machine) |active| active.gc_operand_roots else null, .values = &.{} },
        };
        if (machine) |active| active.gc_operand_roots = &self.operands;
        state.constants = self;
    }

    /// Whoever called has until its next allocation to publish the chunk.
    fn leave(self: *ConstantRoots) void {
        self.state.constants = self.outer;
        if (self.machine) |active| active.gc_operand_roots = self.operands.previous;
        self.list.deinit(self.allocator);
    }

    fn append(self: *ConstantRoots, constant: value_mod.Value) std.mem.Allocator.Error!void {
        if (self.machine == null) return;
        try self.list.append(self.allocator, constant);
        self.operands.values = self.list.items;
    }
};

/// A name hashed once with the compilation secret. Name resolution probes the
/// same name in several maps per enclosing function (lexical counts, body
/// bindings, parameters); hashing it once per lookup instead of once per probe
/// keeps resolution cost proportional to the probes, not to the key length
/// times the probes.
const HashedName = struct {
    name: []const u8,
    hash: u64,

    fn of(state: *const CompileHashState, name: []const u8) ?HashedName {
        const context = state.context orelse return null;
        return .{ .name = name, .hash = context.hash(name) };
    }
};

const HashedNameAdapter = struct {
    pub fn hash(_: @This(), key: HashedName) u64 {
        return key.hash;
    }

    pub fn eql(_: @This(), key: HashedName, stored: []const u8) bool {
        return std.mem.eql(u8, key.name, stored);
    }
};

fn SecureStringMapUnmanaged(comptime MapValue: type) type {
    const Index = std.HashMapUnmanaged(
        []const u8,
        MapValue,
        SecureStringHashContext,
        std.hash_map.default_max_load_percentage,
    );

    return struct {
        const Self = @This();

        index: Index = .empty,
        state: *CompileHashState,

        fn publish(self: *Self, context: SecureStringHashContext) void {
            if (self.state.context == null) self.state.context = context;
        }

        fn put(self: *Self, allocator: std.mem.Allocator, key: []const u8, value: MapValue) std.mem.Allocator.Error!void {
            const context = try self.state.candidate();
            try self.index.putContext(allocator, key, value, context);
            self.publish(context);
        }

        fn getOrPut(self: *Self, allocator: std.mem.Allocator, key: []const u8) std.mem.Allocator.Error!Index.GetOrPutResult {
            const context = try self.state.candidate();
            const result = try self.index.getOrPutContext(allocator, key, context);
            self.publish(context);
            return result;
        }

        fn get(self: *const Self, key: []const u8) ?MapValue {
            const context = self.state.context orelse return null;
            return self.index.getContext(key, context);
        }

        fn getPtr(self: *Self, key: []const u8) ?*MapValue {
            const context = self.state.context orelse return null;
            return self.index.getPtrContext(key, context);
        }

        /// `key` was hashed with this map's compilation state.
        fn getHashed(self: *const Self, key: HashedName) ?MapValue {
            return self.index.getAdapted(key, HashedNameAdapter{});
        }

        fn contains(self: *const Self, key: []const u8) bool {
            const context = self.state.context orelse return false;
            return self.index.containsContext(key, context);
        }

        fn count(self: *const Self) usize {
            return self.index.count();
        }

        fn iterator(self: *const Self) Index.Iterator {
            return self.index.iterator();
        }

        fn keyIterator(self: *const Self) Index.KeyIterator {
            return self.index.keyIterator();
        }
    };
}

fn SecureIdentityMapUnmanaged(comptime MapValue: type) type {
    const Index = std.HashMapUnmanaged(
        usize,
        MapValue,
        SecureIdentityHashContext,
        std.hash_map.default_max_load_percentage,
    );

    return struct {
        const Self = @This();

        index: Index = .empty,

        fn put(
            self: *Self,
            allocator: std.mem.Allocator,
            state: *CompileHashState,
            identity: usize,
            value: MapValue,
        ) std.mem.Allocator.Error!void {
            const root_context = try state.candidate();
            const context = SecureIdentityHashContext{ .seed = root_context.seed };
            try self.index.putContext(allocator, identity, value, context);
            // A failed first insertion publishes neither capacity nor the
            // compilation-wide seed, so admission can retry from a clean root.
            if (state.context == null) state.context = root_context;
        }

        fn get(self: *const Self, state: *const CompileHashState, identity: usize) ?MapValue {
            const root_context = state.context orelse return null;
            return self.index.getContext(identity, .{ .seed = root_context.seed });
        }

        fn contains(self: *const Self, state: *const CompileHashState, identity: usize) bool {
            const root_context = state.context orelse return false;
            return self.index.containsContext(identity, .{ .seed = root_context.seed });
        }

        fn count(self: *const Self) usize {
            return self.index.count();
        }
    };
}

/// Whether the result of a top-level expression statement becomes the program's
/// completion value (`program`) or is discarded (`function`).
const Mode = enum { program, function };

/// One compiler-owned temporary whose storage belongs to one execution.
/// Functions use frame/activation bindings; program chunks have no frame and
/// therefore use Exec-owned scratch slots (#706).
const ActivationTemp = union(enum) {
    named: []const u8,
    environment_var: []const u8,
    scratch: u32,
};

const Loop = struct {
    breaks: std.ArrayListUnmanaged(usize) = .empty,
    continues: std.ArrayListUnmanaged(usize) = .empty,
    label: ?[]const u8 = null,
    /// A labeled non-loop statement is breakable but not continuable.
    is_loop: bool = true,
    /// A `switch` is breakable but not continuable: `break` targets it, but
    /// `continue` skips past it to the nearest enclosing loop.
    is_switch: bool = false,
    /// A label wrapper directly labels an iteration statement (possibly through
    /// more labels), so `continue label` resolves to that statement's loop.
    labels_iteration: bool = false,
    /// The `finally_depth` in effect where this loop/switch was entered. A
    /// `break`/`continue` targeting it needs an `abrupt_*` unwind only when it
    /// CROSSES a finally — i.e. the current finally_depth is deeper than this one.
    /// A loop that lives entirely inside a finally (same depth) breaks with a
    /// plain jump, so it does not disturb that finally's in-flight completion.
    finally_depth: u32 = 0,
    /// Activation-local environment depth at the target. A jump from a deeper
    /// repeated-body/block environment unwinds to this depth before resuming.
    environment_depth: u32 = 0,
    /// Runtime handler-stack depth at the target: how many `push_handler`s are
    /// live when control is at the loop/label/switch. A `break`/`continue` pops
    /// exactly `current - this` handlers — running the finally of each that has
    /// one — and no more, so it never enters the target's own for-in/for-of
    /// close handler or a try/finally that lexically encloses the target.
    handler_depth: u32 = 0,
    /// `active_finally` captured at each live `emitPushHandler` (parallel to
    /// `handler_depth`). When an abrupt break/continue pops `to_pop > 0`
    /// handlers, unwinding shrinks `exec.stack` to the outermost popped
    /// handler's `stack_depth`, leaving `handler_active_finally[loop.handler_depth] - loop.active_finally`
    /// enclosing finally records on the stack to drop once unwinding finishes.
    handler_active_finally: std.ArrayListUnmanaged(u32) = .empty,
    has_abrupt_jump: bool = false,
    /// `active_finally` at the target. A break/continue issued from inside
    /// `current - this` finally bodies leaves that many [value, kind] completion
    /// records on the operand stack, which it discards before jumping.
    active_finally: u32 = 0,
};

const SlotBinding = struct {
    slot: u32,
    lexical: bool = false,
    immutable: bool = false,
    tdz_checked: bool = false,
    /// Sloppy simple-parameter binding whose storage is shared with one live
    /// arguments [[ParameterMap]] entry. Dedicated bytecodes keep the ordinary
    /// frame-slot hot path branch-free.
    mapped_parameter: bool = false,
    /// Captured loop-head lexicals live in a real declarative Environment
    /// Record so CreatePerIterationEnvironment can give closures fresh cells.
    /// They still participate in static name resolution, but emit name-based
    /// environment operations instead of frame-slot operations.
    environment: bool = false,
    /// This cell belongs to the outer ParameterEnvironment of a function with
    /// parameter expressions. A later body direct eval may create a nearer
    /// same-named binding, so body references retain an exact dynamic probe.
    parameter_with_eval_boundary: bool = false,
    /// Repeated-body capture analysis puts observable bindings in Environment
    /// Records. A false value proves this remaining slot is invocation-only;
    /// deferred scope projections must not resurrect its retired value.
    capturable: bool = true,
    /// Runtime records outside this lexical slot must not shadow it. This is
    /// the owning scope's boundary, not the depth at a later reference site.
    lexical_environment_depth: u32 = 0,
};

/// A function's local namespace: name → frame slot. Lexical bindings retain
/// their TDZ/immutability kind so identifier loads and assignments select the
/// checked opcodes; declarations themselves still use the unchecked store that
/// performs InitializeBinding.
const FnScope = struct {
    parent: ?*FnScope,
    /// Named function expression self-binding name (ECMA-262 15.2.5): bound in
    /// the runtime closure environment between this function's own scope and
    /// `parent`. Must shadow outer locals/upvalues of the same name.
    self_name: []const u8 = "",
    function_body: ?*const Node = null,
    /// Exact declaration identity -> the distinct Annex B variable slot.
    /// This plan is compiler-owned and immutable before bytecode publication.
    annex_b_variables: SecureIdentityMapUnmanaged(u32) = .{},
    /// Which record of `parent` was visible when this function was created.
    /// A closure created by a parameter initializer must never resolve or
    /// materialize the parent's not-yet-created body VariableEnvironment.
    parent_binding_phase: FunctionBindingPhase = .body,
    hash_state: *CompileHashState,
    /// Runtime Environment Records between this frame and its parent frame at
    /// closure creation. Frame slots are not present in `vm.env`, so dynamic
    /// name resolution must stop at this boundary before falling back to an
    /// enclosing non-deletable slot.
    parent_environment_depth: u32 = 0,
    /// Complete runtime Environment segment captured between this frame and
    /// its defining parent frame for direct eval. Unlike name-resolution's
    /// `parent_environment_depth`, this includes a named function expression's
    /// immutable self-name record, which also sits outside the frame slots.
    parent_direct_eval_environment_depth: u32 = 0,
    /// Object Environment Records between this frame and its parent frame at
    /// closure creation. Kept separate from declarative environments so
    /// ordinary no-`with` slot accesses retain their direct bytecodes.
    parent_with_depth: u32 = 0,
    /// Non-null only when parameter expressions require a distinct outer
    /// ParameterEnvironment. `names` remains the inner body variable record.
    parameter_names: ?*SecureStringMapUnmanaged(SlotBinding) = null,
    body_direct_eval_boundary: bool = false,
    /// Sloppy direct eval can add bindings after a deferred class is created.
    /// Its defining view must retain this record even when no current slot
    /// name appears in the class body.
    may_extend_environment: bool = false,
    names: SecureStringMapUnmanaged(SlotBinding),
    lexical_scopes: std.ArrayListUnmanaged(*SecureStringMapUnmanaged(SlotBinding)) = .empty,
    /// How many open `lexical_scopes` bind each name (#932). `get` consults it
    /// before probing those scopes: a name no open scope binds cannot be found
    /// there. Without it, every lookup of a function-level name -- including
    /// every activation temp -- was hashed once per enclosing block, so N
    /// nested destructuring catches compiled in quadratic time.
    ///
    /// Counts only ever over-approximate. They rise before a binding is
    /// inserted and fall only when its scope is popped, so a skipped probe is
    /// always one that would have missed. Created on first use from
    /// `hash_state`, so it keeps the same keyed hashing as the scopes.
    lexical_name_counts: ?SecureStringMapUnmanaged(u32) = null,
    /// Parallel to `lexical_scopes`: true only for the scope introduced by a
    /// lone catch BindingIdentifier. Direct eval needs the Environment Record
    /// identity to apply Annex B.3.5 without weakening destructuring catches.
    lexical_scope_is_catch_param: std.ArrayListUnmanaged(bool) = .empty,
    lexical_scope_environment_depth: std.ArrayListUnmanaged(u32) = .empty,
    /// Active compiler-only proofs. Frozen snapshots keep the binding result,
    /// never a pointer to a repeated-body analysis on the compiler's stack.
    lexical_scope_capture_proofs: std.ArrayListUnmanaged(?*const RepeatedBodyCaptures) = .empty,
    slot_names: std.ArrayListUnmanaged([]const u8) = .empty,
    count: u32 = 0,
    lexical_slots: std.ArrayListUnmanaged(u32) = .empty,
    tdz_checks: bool = false,
    /// With `tdz_checks` off, the lexical names that still need checked slots
    /// (`Compiler.functionTdzChecks`); null means none.
    tdz_names: ?*const SecureStringMapUnmanaged(void) = null,
    /// Bumped by every change a nested function can observe through `get`
    /// or a direct-eval plan, so `freeze` can reuse an unchanged snapshot.
    version: u32 = 0,
    /// A deferred function's view of this scope as it stood at the
    /// function's definition (see `LazyFunction`); never changed again.
    frozen: bool = false,
    /// Bindings in slots at or past this bound were added after the frozen
    /// definition point and are invisible to it.
    visible_slot_limit: u32 = std.math.maxInt(u32),
    /// A frozen scope's live original. Its body bindings are read through
    /// it: the live map keeps growing (and may rehash) after the freeze.
    live: ?*FnScope = null,
    /// Bumped by every change to a nameable binding of `names`.
    names_version: u32 = 0,
    /// `names` as direct-eval plans list it, last made for a plan that leaves
    /// out invocation-only bindings and for one that does not. Each async
    /// function and class in a scope has a plan of it, and a bundle has
    /// thousands of both in scopes of thousands of names.
    eval_bindings: [2]?EvalBindings = .{ null, null },
    /// The same for the open `lexical_scopes`, one list each.
    lexical_eval_bindings: [2]?LexicalEvalBindings = .{ null, null },
    /// The latest snapshot of this live scope and the `version` it froze.
    snapshot: ?*FnScope = null,
    snapshot_version: u32 = 0,

    const EvalBindings = struct { version: u32, bindings: []const bc.DirectEvalBinding };
    const LexicalEvalBindings = struct {
        version: u32,
        records: []const Record,

        const Record = struct {
            names: *const SecureStringMapUnmanaged(SlotBinding),
            /// How many names the record had. It only ever gains them.
            size: usize,
            bindings: []const bc.DirectEvalBinding,
        };
    };

    fn visible(self: *const FnScope, binding: SlotBinding) bool {
        return binding.environment or binding.slot < self.visible_slot_limit;
    }

    fn bodyNames(self: *const FnScope) *const SecureStringMapUnmanaged(SlotBinding) {
        return if (self.live) |live| &live.names else &self.names;
    }

    /// The body record's bindings for a direct-eval plan. A frozen scope sees
    /// the names its original had at the same version, so they share a list.
    fn bodyEvalBindings(self: *FnScope, arena: std.mem.Allocator, capture_only: bool) CompileError![]const bc.DirectEvalBinding {
        const kept = &(self.live orelse self).eval_bindings[@intFromBool(capture_only)];
        if (kept.*) |list| if (list.version == self.names_version) return list.bindings;
        const bindings = try directEvalBindings(arena, self.bodyNames(), self.visible_slot_limit, capture_only);
        kept.* = .{ .version = self.names_version, .bindings = bindings };
        return bindings;
    }

    /// The bindings of each open lexical record for a direct-eval plan. A
    /// frozen scope starts with the lists its original had, and keeps them.
    fn lexicalEvalBindings(self: *FnScope, arena: std.mem.Allocator, capture_only: bool) CompileError![]const LexicalEvalBindings.Record {
        const kept = &self.lexical_eval_bindings[@intFromBool(capture_only)];
        const known: []const LexicalEvalBindings.Record = if (kept.*) |lists| lists.records else &.{};
        if (kept.*) |lists| if (lists.version == self.version) return lists.records;
        const records = try arena.alloc(LexicalEvalBindings.Record, self.lexical_scopes.items.len);
        for (records, self.lexical_scopes.items, 0..) |*record, names, index| {
            const unchanged = !self.frozen and index < known.len and known[index].names == names and known[index].size == names.count();
            record.* = if (unchanged) known[index] else .{
                .names = names,
                .size = names.count(),
                .bindings = try directEvalBindings(arena, names, self.visible_slot_limit, capture_only),
            };
        }
        kept.* = .{ .version = self.version, .records = records };
        return records;
    }

    /// This scope chain as a deferred nested function must see it later:
    /// the lexical records open now, and only the bindings that exist now.
    /// Ancestors that are already frozen (a deferred function's own
    /// definition context) are shared rather than copied.
    fn freeze(self: *FnScope, arena: std.mem.Allocator) CompileError!*FnScope {
        if (self.frozen) return self;
        if (self.snapshot) |snapshot| if (self.snapshot_version == self.version) return snapshot;
        const copy = try arena.create(FnScope);
        copy.* = self.*;
        copy.frozen = true;
        copy.live = self;
        copy.snapshot = null;
        copy.eval_bindings = .{ null, null };
        copy.names = .{ .state = self.hash_state };
        copy.annex_b_variables = .{};
        copy.visible_slot_limit = self.count;
        copy.parent = if (self.parent) |parent| try parent.freeze(arena) else null;
        copy.lexical_scopes = .empty;
        copy.lexical_scope_is_catch_param = .empty;
        copy.lexical_scope_environment_depth = .empty;
        copy.lexical_scope_capture_proofs = .empty;
        copy.lexical_slots = .empty;
        copy.slot_names = .empty;
        copy.lexical_name_counts = null;
        try copy.lexical_scopes.appendSlice(arena, self.lexical_scopes.items);
        try copy.lexical_scope_is_catch_param.appendSlice(arena, self.lexical_scope_is_catch_param.items);
        try copy.lexical_scope_environment_depth.appendSlice(arena, self.lexical_scope_environment_depth.items);
        // Counts for exactly the copied records; the live counts keep moving.
        for (copy.lexical_scopes.items) |bindings| {
            var names = bindings.keyIterator();
            while (names.next()) |name| try copy.noteLexicalName(arena, name.*);
        }
        self.snapshot = copy;
        self.snapshot_version = self.version;
        return copy;
    }

    fn addLocal(self: *FnScope, arena: std.mem.Allocator, name: []const u8, lexical: bool, immutable: bool) CompileError!u32 {
        if (self.names.get(name)) |binding| return binding.slot;
        return self.addBinding(arena, &self.names, name, lexical, immutable, false);
    }

    fn addParameter(self: *FnScope, arena: std.mem.Allocator, name: []const u8) CompileError!u32 {
        const parameters = self.parameter_names orelse return self.addLocal(arena, name, false, false);
        if (parameters.get(name)) |binding| return binding.slot;
        const slot = try self.addBinding(arena, parameters, name, false, false, false);
        const binding = parameters.getPtr(name).?;
        binding.parameter_with_eval_boundary = self.body_direct_eval_boundary;
        // FunctionDeclarationInstantiation creates every formal binding before
        // evaluating the first initializer, but initializes them left-to-right.
        // Reuse the checked-slot machinery so a default that reaches a later
        // formal observes its exact TDZ rather than its raw call argument.
        binding.tdz_checked = true;
        try self.lexical_slots.append(arena, slot);
        return slot;
    }

    fn addBinding(self: *FnScope, arena: std.mem.Allocator, bindings: *SecureStringMapUnmanaged(SlotBinding), name: []const u8, lexical: bool, immutable: bool, parameter_with_eval_boundary: bool) CompileError!u32 {
        const slot = self.count;
        const tdz_checked = lexical and (self.tdz_checks or (if (self.tdz_names) |names| names.contains(name) else false));
        try bindings.put(arena, name, .{
            .slot = slot,
            .lexical = lexical,
            .immutable = immutable,
            .tdz_checked = tdz_checked,
            .parameter_with_eval_boundary = parameter_with_eval_boundary,
            .capturable = if (!lexical or self.lexical_scope_capture_proofs.items.len == 0)
                true
            else if (self.lexical_scope_capture_proofs.items[self.lexical_scope_capture_proofs.items.len - 1]) |proof|
                proof.nameCaptured(name)
            else
                true,
            .lexical_environment_depth = if (lexical and self.lexical_scope_environment_depth.items.len != 0)
                self.lexical_scope_environment_depth.items[self.lexical_scope_environment_depth.items.len - 1]
            else
                0,
        });
        if (tdz_checked) try self.lexical_slots.append(arena, slot);
        try self.slot_names.append(arena, name);
        self.count += 1;
        // Activation temps are unnameable, so a snapshot that predates one
        // still describes everything a nested function can resolve.
        if (isUserVisibleBindingName(name)) {
            self.version +%= 1;
            if (bindings == &self.names) self.names_version +%= 1;
        }
        return slot;
    }

    fn pushLexicalScope(self: *FnScope, arena: std.mem.Allocator) CompileError!void {
        return self.pushLexicalScopeAtDepth(arena, 0);
    }

    fn pushLexicalScopeAtDepth(self: *FnScope, arena: std.mem.Allocator, environment_depth: u32) CompileError!void {
        const bindings = try arena.create(SecureStringMapUnmanaged(SlotBinding));
        bindings.* = .{ .state = self.hash_state };
        try self.lexical_scopes.append(arena, bindings);
        try self.lexical_scope_is_catch_param.append(arena, false);
        try self.lexical_scope_environment_depth.append(arena, environment_depth);
        try self.lexical_scope_capture_proofs.append(arena, null);
        self.version +%= 1;
    }

    fn popLexicalScope(self: *FnScope) void {
        std.debug.assert(!self.frozen);
        self.version +%= 1;
        const bindings = self.lexical_scopes.pop().?;
        var names = bindings.keyIterator();
        while (names.next()) |name| self.forgetLexicalName(name.*);
        _ = self.lexical_scope_is_catch_param.pop();
        _ = self.lexical_scope_environment_depth.pop();
        _ = self.lexical_scope_capture_proofs.pop();
    }

    fn markCurrentLexicalScopeCatchParameter(self: *FnScope) void {
        std.debug.assert(self.lexical_scope_is_catch_param.items.len == self.lexical_scopes.items.len);
        std.debug.assert(self.lexical_scope_is_catch_param.items.len != 0);
        self.lexical_scope_is_catch_param.items[self.lexical_scope_is_catch_param.items.len - 1] = true;
        self.version +%= 1;
    }

    fn currentLexicalScope(self: *FnScope) *SecureStringMapUnmanaged(SlotBinding) {
        std.debug.assert(self.lexical_scopes.items.len != 0);
        return self.lexical_scopes.items[self.lexical_scopes.items.len - 1];
    }

    /// Counted before the binding is inserted: an over-count only costs a
    /// probe, while an under-count would let `get` skip a scope that binds
    /// the name and resolve it somewhere else.
    fn noteLexicalName(self: *FnScope, arena: std.mem.Allocator, name: []const u8) CompileError!void {
        if (self.lexical_name_counts == null) self.lexical_name_counts = .{ .state = self.hash_state };
        const entry = try self.lexical_name_counts.?.getOrPut(arena, name);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
    }

    fn forgetLexicalName(self: *FnScope, name: []const u8) void {
        const counts = if (self.lexical_name_counts) |*counts| counts else unreachable;
        // Every key in a lexical scope was counted when it was inserted.
        const count = counts.getPtr(name) orelse unreachable;
        count.* -= 1;
    }

    fn addLexical(self: *FnScope, arena: std.mem.Allocator, name: []const u8, immutable: bool) CompileError!u32 {
        const bindings = self.currentLexicalScope();
        if (bindings.get(name)) |binding| return binding.slot;
        try self.noteLexicalName(arena, name);
        errdefer self.forgetLexicalName(name);
        return self.addBinding(arena, bindings, name, true, immutable, false);
    }

    fn addLexicalChecked(self: *FnScope, arena: std.mem.Allocator, name: []const u8, immutable: bool) CompileError!u32 {
        const bindings = self.currentLexicalScope();
        const slot = try self.addLexical(arena, name, immutable);
        const binding = bindings.getPtr(name).?;
        if (!binding.tdz_checked) {
            binding.tdz_checked = true;
            if (bindings == &self.names) self.names_version +%= 1;
            try self.lexical_slots.append(arena, slot);
        }
        return slot;
    }

    fn addEnvironmentLexical(self: *FnScope, arena: std.mem.Allocator, name: []const u8, immutable: bool) CompileError!void {
        const bindings = self.currentLexicalScope();
        if (bindings.contains(name)) return;
        try self.noteLexicalName(arena, name);
        errdefer self.forgetLexicalName(name);
        try bindings.put(arena, name, .{
            .slot = 0,
            .lexical = true,
            .immutable = immutable,
            .tdz_checked = true,
            .environment = true,
        });
        self.version +%= 1;
        if (bindings == &self.names) self.names_version +%= 1;
    }

    fn get(self: *const FnScope, name: []const u8) ?SlotBinding {
        if (self.frozen) return self.getFrozen(name);
        if (self.bindsLexically(name)) {
            var index = self.lexical_scopes.items.len;
            while (index > 0) {
                index -= 1;
                if (self.lexical_scopes.items[index].get(name)) |binding| return binding;
            }
        } else if (std.debug.runtime_safety) {
            // The skip is only sound while the counts cover every insertion.
            // Re-probe in safe builds -- exactly the cost `get` always paid
            // before #932 -- so a missed insertion path fails here, loudly.
            for (self.lexical_scopes.items) |scope| std.debug.assert(!scope.contains(name));
        }
        if (self.names.get(name)) |binding| return binding;
        if (self.parameter_names) |parameters| return parameters.get(name);
        return null;
    }

    fn getFrozen(self: *const FnScope, name: []const u8) ?SlotBinding {
        if (self.bindsLexically(name)) {
            var index = self.lexical_scopes.items.len;
            while (index > 0) {
                index -= 1;
                if (self.lexical_scopes.items[index].get(name)) |binding| if (self.visible(binding)) return binding;
            }
        }
        if (self.bodyNames().get(name)) |binding| if (self.visible(binding)) return binding;
        if (self.parameter_names) |parameters| if (parameters.get(name)) |binding| if (self.visible(binding)) return binding;
        return null;
    }

    fn getHashed(self: *const FnScope, key: HashedName) ?SlotBinding {
        if (self.frozen) return self.getFrozen(key.name);
        if (self.bindsLexicallyHashed(key)) {
            var index = self.lexical_scopes.items.len;
            while (index > 0) {
                index -= 1;
                if (self.lexical_scopes.items[index].getHashed(key)) |binding| return binding;
            }
        } else if (std.debug.runtime_safety) {
            for (self.lexical_scopes.items) |scope| std.debug.assert(!scope.contains(key.name));
        }
        if (self.names.getHashed(key)) |binding| return binding;
        if (self.parameter_names) |parameters| return parameters.getHashed(key);
        return null;
    }

    fn getParameterHashed(self: *const FnScope, key: HashedName) ?SlotBinding {
        if (self.frozen) return self.getParameter(key.name);
        if (self.parameter_names) |parameters| return parameters.getHashed(key);
        return self.names.getHashed(key);
    }

    fn bindsLexicallyHashed(self: *const FnScope, key: HashedName) bool {
        const counts = self.lexical_name_counts orelse return false;
        const count = counts.getHashed(key) orelse return false;
        return count != 0;
    }

    fn bindsLexically(self: *const FnScope, name: []const u8) bool {
        const counts = self.lexical_name_counts orelse return false;
        const count = counts.get(name) orelse return false;
        return count != 0;
    }

    fn getParameter(self: *const FnScope, name: []const u8) ?SlotBinding {
        const binding = if (self.parameter_names) |parameters| parameters.get(name) else self.bodyNames().get(name);
        if (binding) |found| if (!self.visible(found)) return null;
        return binding;
    }
};

/// What a plain function body compiles with, beyond its own scope. A
/// deferred body (`LazyFunction`) rebuilds exactly this at its first call.
const PlainBodyContext = struct {
    arena: std.mem.Allocator,
    hash_state: *CompileHashState,
    stack_floor: usize,
    derived_instance_initializers: []const *ast.Node,
    debug_checkpoints: bool,
    lazy_program: ?*LazyProgram,
};

/// `error.Rejected` is an unsupported parameter prologue or body lowering,
/// whose function can run on the tree-walker by itself; any other
/// `error.Unsupported` rejects whatever is being compiled around it.
const PlainBodyError = CompileError || error{Rejected};

fn rejectUnsupported(err: CompileError) PlainBodyError {
    return switch (err) {
        error.Unsupported => error.Rejected,
        else => |e| e,
    };
}

/// Lower a plain (not generator, not async) function body into a fresh
/// chunk. `scope` is the function's new FnScope, chained to its definition
/// context. `error.Rejected` leaves the reason in `admission`.
fn compilePlainBody(
    context: PlainBodyContext,
    scope: *FnScope,
    fnode: *const ast.FunctionNode,
    admission: *bc.FnTemplateAdmission,
) PlainBodyError!*Chunk {
    const arena = context.arena;
    const compiled = try arena.create(Chunk);
    compiled.* = Chunk.initDraft(arena);
    errdefer compiled.discard();
    admission.* = .plain_parameter_prologue;
    const parameter_layout = configurePlainParameters(arena, scope, fnode, context.stack_floor) catch |err| return rejectUnsupported(err);
    const arguments_slot = try addArgumentsSlot(arena, scope, fnode, context.stack_floor);
    try planFunctionDeclarations(arena, scope, fnode, arguments_slot != null, context.stack_floor);
    const mapped_parameter_indices = try configureMappedParameters(
        arena,
        scope,
        fnode,
        arguments_slot != null or functionSupportsLegacyArguments(fnode),
        arguments_slot != null,
    );

    compiled.param_count = @intCast(fnode.params.len);
    compiled.parameter_slots = parameter_layout.slots;
    compiled.destructuring_parameter_indices = parameter_layout.destructuring_indices;
    compiled.default_parameter_indices = parameter_layout.default_indices;
    compiled.rest_parameter_index = parameter_layout.rest_index;
    compiled.has_non_simple_parameters = parameter_layout.hasNonSimple();
    compiled.arguments_slot = arguments_slot;
    compiled.mapped_parameter_indices = mapped_parameter_indices;

    var sub_c = Compiler{
        .arena = arena,
        .chunk = compiled,
        .mode = .function,
        .hash_state = context.hash_state,
        .stack_floor = context.stack_floor,
        .scope = scope,
        .is_strict = fnode.is_strict,
        .is_derived_constructor = false,
        .derived_instance_initializers = context.derived_instance_initializers,
        .debug_checkpoints = context.debug_checkpoints,
        .lazy_program = context.lazy_program,
    };
    sub_c.compilePlainParameterEntries(fnode, &parameter_layout) catch |err| return rejectUnsupported(err);
    try sub_c.emitParameterBodyCopies();
    admission.* = .plain_unsupported_lowering;
    if (fnode.is_expr_body) {
        sub_c.compileTailExpr(fnode.body) catch |err| return rejectUnsupported(err);
    } else {
        sub_c.compileStmt(fnode.body) catch |err| return rejectUnsupported(err); // body is a block
        _ = try compiled.emit(.ret_undef, 0);
    }
    compiled.local_count = scope.count;
    compiled.mapped_parameter_indices = try finalizeMappedParameterIndices(arena, scope, mapped_parameter_indices);
    compiled.lexical_slots = scope.lexical_slots.items;
    try sub_c.finalizeFrameCaptureLayout();
    try retainDebugLocalNames(arena, compiled, scope);
    if (sub_c.has_abrupt_jump and compiled.code.items.len >= (1 << 20)) return error.Rejected;
    try compiled.finalize();
    admission.* = .plain_compiled;
    return compiled;
}

/// One lazily compiled program's shared compile state. Deferred bodies
/// allocate from the program's arena and share its keyed hashing and
/// identifier cache, so their compiles are serialized here: closures of one
/// program can first run on several threads at once.
pub const LazyProgram = struct {
    arena: std.mem.Allocator,
    hash_state: *CompileHashState,
    lock: std.atomic.Mutex = .unlocked,
    reclaimable: bool = false,

    fn create(arena: std.mem.Allocator, hash_state: *CompileHashState) error{OutOfMemory}!*LazyProgram {
        const program = try arena.create(LazyProgram);
        program.* = .{ .arena = arena, .hash_state = hash_state };
        return program;
    }

    /// For a function compiled by itself, whose nested functions may outlive
    /// the call that compiles it.
    fn createWithHashState(arena: std.mem.Allocator) error{OutOfMemory}!*LazyProgram {
        const hash_state = try arena.create(CompileHashState);
        hash_state.* = .{};
        return create(arena, hash_state);
    }

    fn acquire(self: *LazyProgram) void {
        var spins: usize = 0;
        while (!self.lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }
};

/// A plain function template whose body compiles on its first call
/// (`FnTemplate.lazy`). Most functions a large script defines never run
/// during its first evaluation; deferring them saves their whole lowering.
///
/// The body compiles against `parent`, a frozen copy of the defining scope
/// chain as it stood at the definition (`FnScope.freeze`), with every other
/// input captured here, so the chunk is the one an eager compile would have
/// produced. An eager compile that hits an unsupported construct sends the
/// whole enclosing function to the tree-walker, which can no longer happen
/// once that parent runs; a rejected deferred body therefore runs on the
/// tree-walker over a live Environment view of its defining frames,
/// exactly as a generator body sees them (`fallback_plan`).
///
/// A generator or async body resolves every name against the Environment its
/// closure captured at the definition, so it waits for its first call wherever
/// it is defined and needs no `parent`. A rejected one is what it is when the
/// tree-walker defines it: an async body runs there, a generator's call throws.
pub const LazyFunction = struct {
    program: *LazyProgram,
    fnode: *const ast.FunctionNode,
    /// Null for a function defined directly in program code, and for a
    /// generator or async one.
    parent: ?*FnScope,
    parent_binding_phase: FunctionBindingPhase,
    environment_depth: u32,
    with_depth: u32,
    named_expr: bool,
    debug_checkpoints: bool,
    state: std.atomic.Value(State) = .init(.pending),
    /// Set with `.rejected` when `parent` is non-null.
    fallback_plan: ?*bc.DirectEvalPlan = null,

    pub const State = enum(u8) { pending, compiled, rejected };

    /// Tests only: reject every deferred body that has a defining frame, to
    /// exercise the tree-walker fallback over the frame view.
    pub var testing_reject_nested = false;
    /// Tests only: reject every deferred generator and async body.
    pub var testing_reject_suspendable = false;

    pub fn of(tmpl: *const bc.FnTemplate) ?*LazyFunction {
        const raw = tmpl.lazy orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    /// Compile the body once. Returns the template's chunk, or null when the
    /// body runs on the tree-walker (`fallback_plan` then says how).
    pub fn ensureCompiled(self: *LazyFunction, tmpl: *bc.FnTemplate) error{ OutOfMemory, StackExhausted }!?*Chunk {
        switch (self.state.load(.acquire)) {
            .compiled => return tmpl.chunk,
            .rejected => return null,
            .pending => {},
        }
        self.program.acquire();
        defer self.program.lock.unlock();
        switch (self.state.load(.acquire)) {
            .compiled => return tmpl.chunk,
            .rejected => return null,
            .pending => {},
        }
        const arena = self.program.arena;
        const hash_state = self.program.hash_state;
        // Until `publish` attaches the chunk to the template.
        var roots: ConstantRoots = undefined;
        roots.enter(arena, hash_state);
        defer roots.leave();
        const stack_floor = stack_scan.nestingStackFloor();
        const fnode = self.fnode;
        if (fnode.is_generator or fnode.is_async) {
            const rejected: bc.FnTemplateAdmission = if (fnode.is_generator) .generator_unsupported_lowering else .async_unsupported_lowering;
            if (@import("builtin").is_test and testing_reject_suspendable) return self.reject(tmpl, rejected);
            var generator_rejection: ?Compiler.GeneratorRejection = null;
            var async_rejection: ?Compiler.AsyncRejection = null;
            const outcome = if (fnode.is_generator)
                Compiler.compileGeneratorInner(arena, fnode, self.debug_checkpoints, hash_state, stack_floor, &generator_rejection, self.program)
            else
                Compiler.compileAsyncInner(arena, fnode, self.debug_checkpoints, hash_state, stack_floor, &async_rejection, self.program);
            const compiled = outcome catch |err| switch (err) {
                error.Unsupported => return self.reject(tmpl, rejected),
                else => |e| return e,
            };
            return self.publish(tmpl, compiled, if (fnode.is_generator) .generator_compiled else .async_compiled);
        }
        var admission: bc.FnTemplateAdmission = .plain_unsupported_lowering;
        const tdz = Compiler.functionTdzChecks(arena, hash_state, fnode, stack_floor) catch |err| switch (err) {
            error.Unsupported => return self.reject(tmpl, admission),
            else => |e| return e,
        };
        const scope = try arena.create(FnScope);
        const has_self_binding = self.named_expr and fnode.has_name_binding and !fnode.is_arrow;
        const self_environment_depth: u32 = @intFromBool(has_self_binding);
        scope.* = .{
            .parent = self.parent,
            .self_name = if (has_self_binding) fnode.name else "",
            .parent_binding_phase = self.parent_binding_phase,
            .hash_state = hash_state,
            .names = .{ .state = hash_state },
            .parent_environment_depth = self.environment_depth,
            .parent_direct_eval_environment_depth = std.math.add(u32, self.environment_depth, self_environment_depth) catch std.math.maxInt(u32),
            .parent_with_depth = self.with_depth,
            .tdz_checks = tdz == .all,
            .tdz_names = tdz.names(),
        };
        const context: PlainBodyContext = .{
            .arena = arena,
            .hash_state = hash_state,
            .stack_floor = stack_floor,
            .derived_instance_initializers = &.{},
            .debug_checkpoints = self.debug_checkpoints,
            .lazy_program = self.program,
        };
        const outcome: PlainBodyError!*Chunk = if (@import("builtin").is_test and testing_reject_nested and self.parent != null) rejected: {
            admission = .plain_unsupported_lowering;
            break :rejected error.Rejected;
        } else compilePlainBody(context, scope, fnode, &admission);
        const compiled = outcome catch |err| switch (err) {
            // A body an eager compile would have rejected together with its
            // enclosing function runs on the tree-walker by itself instead.
            error.Rejected, error.Unsupported => return self.reject(tmpl, admission),
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        tmpl.local_count = scope.count;
        return self.publish(tmpl, compiled, .plain_compiled);
    }

    /// Called with the program lock held.
    fn publish(self: *LazyFunction, tmpl: *bc.FnTemplate, compiled: *Chunk, admission: bc.FnTemplateAdmission) *Chunk {
        if (self.program.reclaimable) markChunkReclaimable(compiled);
        tmpl.admission = admission;
        tmpl.chunk = compiled;
        self.state.store(.compiled, .release);
        return compiled;
    }

    /// What a template is counted as before its body compiles.
    fn pendingAdmission(self: *const LazyFunction) bc.FnTemplateAdmission {
        if (self.fnode.is_generator) return .generator_compiled;
        return if (self.fnode.is_async) .async_compiled else .plain_compiled;
    }

    /// Mark a chunk (and every nested template or lazy program it reaches) as
    /// living in a GC-reclaimable code arena.
    pub fn markChunkReclaimable(chunk: *Chunk) void {
        if (chunk.reclaimable) return;
        chunk.reclaimable = true;
        for (chunk.fns.items) |tmpl| {
            if (LazyFunction.of(tmpl)) |lazy| lazy.program.reclaimable = true;
            if (tmpl.chunk) |nested| markChunkReclaimable(nested);
        }
    }

    /// Called with the program lock held.
    fn reject(self: *LazyFunction, tmpl: *bc.FnTemplate, admission: bc.FnTemplateAdmission) error{ OutOfMemory, StackExhausted }!?*Chunk {
        if (self.parent) |parent| {
            const plan = try self.program.arena.create(bc.DirectEvalPlan);
            const target: bc.DirectEvalScopeKind = if (self.parent_binding_phase == .parameters) .parameter else .variable;
            plan.* = buildDirectEvalPlan(self.program.arena, parent, target, self.environment_depth, true) catch |err| switch (err) {
                // Eligibility admits only chains whose body records exist.
                error.Unsupported => unreachable,
                else => |e| return e,
            };
            self.fallback_plan = plan;
        }
        tmpl.admission = admission;
        self.state.store(.rejected, .release);
        return null;
    }
};

/// Observe a template's compiler-owned fields only after its terminal
/// publication. Pending templates must not expose partially initialized chunks
/// or an admission value concurrently replaced by rejection.
pub const TemplateSnapshot = struct {
    chunk: ?*Chunk,
    local_count: u32,
    admission: bc.FnTemplateAdmission,
};

pub fn templateSnapshot(template: *const bc.FnTemplate) TemplateSnapshot {
    if (LazyFunction.of(template)) |lazy| switch (lazy.state.load(.acquire)) {
        .pending => return .{ .chunk = null, .local_count = 0, .admission = lazy.pendingAdmission() },
        .compiled, .rejected => {},
    };
    return .{ .chunk = template.chunk, .local_count = template.local_count, .admission = template.admission };
}

fn retainDebugLocalNames(arena: std.mem.Allocator, chunk: *Chunk, scope: *const FnScope) CompileError!void {
    chunk.debug_local_names = try arena.dupe([]const u8, scope.slot_names.items);
}

fn isUserVisibleBindingName(name: []const u8) bool {
    return name.len == 0 or name[0] != 0;
}

fn directEvalBindings(
    arena: std.mem.Allocator,
    bindings: *const SecureStringMapUnmanaged(SlotBinding),
    slot_limit: u32,
    capture_only: bool,
) CompileError![]const bc.DirectEvalBinding {
    var visible_count: usize = 0;
    var count_it = bindings.iterator();
    while (count_it.next()) |entry|
        visible_count += @intFromBool(
            isUserVisibleBindingName(entry.key_ptr.*) and !entry.value_ptr.environment and entry.value_ptr.slot < slot_limit and (!capture_only or entry.value_ptr.capturable),
        );

    const retained = try arena.alloc(bc.DirectEvalBinding, visible_count);
    var retained_index: usize = 0;
    var it = bindings.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const binding = entry.value_ptr.*;
        // Captured runtime cells are supplied by their original Environment,
        // not by the placeholder slot used for static name classification.
        if (!isUserVisibleBindingName(name) or binding.environment or binding.slot >= slot_limit or (capture_only and !binding.capturable)) continue;
        retained[retained_index] = .{
            .name = name,
            .slot = binding.slot,
            .lexical = binding.lexical,
            .immutable = binding.immutable,
            .tdz_checked = binding.tdz_checked,
            .mapped_parameter = binding.mapped_parameter,
        };
        retained_index += 1;
    }
    std.mem.sort(bc.DirectEvalBinding, retained, {}, struct {
        fn lessThan(_: void, left: bc.DirectEvalBinding, right: bc.DirectEvalBinding) bool {
            const order = std.mem.order(u8, left.name, right.name);
            return order == .lt or (order == .eq and left.slot < right.slot);
        }
    }.lessThan);
    return retained;
}

/// Freeze the active slot-backed scope stack without copying activation values.
/// The current declaration target is retained even when empty; functions with
/// parameter expressions additionally retain their outer parameter record.
/// Defining-scope projections omit frame bindings proved invocation-only by
/// repeated-body capture analysis. The current eval/debugger frame keeps its
/// complete active binding set. Empty lexical scopes are omitted. Runtime Environment
/// Records are retained only as exact segment counts; materialization recovers
/// captured identities from Frame closure edges and the current segment from
/// the activation's live runtime chain.
fn buildDirectEvalPlan(
    arena: std.mem.Allocator,
    scope: *FnScope,
    current_target: bc.DirectEvalScopeKind,
    current_environment_depth: u32,
    capture_current: bool,
) CompileError!bc.DirectEvalPlan {
    if (current_target == .parameter and scope.parameter_names == null) return error.Unsupported;
    var frame_count: usize = 0;
    var scope_count: usize = 0;
    var cursor: ?*FnScope = scope;
    var cursor_phase: FunctionBindingPhase = if (current_target == .parameter) .parameters else .body;
    while (cursor) |frame_scope| : (cursor = frame_scope.parent) {
        frame_count += 1;
        if (cursor_phase == .parameters) {
            if (frame_scope.parameter_names == null) return error.Unsupported;
            scope_count += 1;
        } else {
            scope_count += 1;
            scope_count += @intFromBool(frame_scope.parameter_names != null);
            for (try frame_scope.lexicalEvalBindings(arena, capture_current or frame_count > 1)) |lexical|
                scope_count += @intFromBool(lexical.bindings.len != 0);
        }
        cursor_phase = frame_scope.parent_binding_phase;
    }

    const scopes = try arena.alloc(bc.DirectEvalScope, scope_count);
    const frame_boundaries = try arena.alloc(bc.DirectEvalFrameBoundary, frame_count - 1);
    const FrameScope = struct { scope: *FnScope, phase: FunctionBindingPhase };
    const frames = try arena.alloc(FrameScope, frame_count);
    cursor = scope;
    cursor_phase = if (current_target == .parameter) .parameters else .body;
    var current_depth: usize = 0;
    while (cursor) |frame_scope| : (cursor = frame_scope.parent) {
        frames[frame_count - current_depth - 1] = .{ .scope = frame_scope, .phase = cursor_phase };
        if (frame_scope.parent != null) {
            frame_boundaries[current_depth] = .{
                .child_frame_depth = @intCast(current_depth),
                .environment_depth = frame_scope.parent_direct_eval_environment_depth,
            };
        }
        current_depth += 1;
        cursor_phase = frame_scope.parent_binding_phase;
    }

    var scope_index: usize = 0;
    for (frames, 0..) |frame, outer_index| {
        const frame_scope = frame.scope;
        const frame_depth: u32 = @intCast(frame_count - outer_index - 1);
        if (frame_scope.parameter_names) |parameters| {
            scopes[scope_index] = .{
                .bindings = try directEvalBindings(arena, parameters, frame_scope.visible_slot_limit, capture_current or frame_depth != 0),
                .kind = .parameter,
                .declaration_target = frame_depth == 0 and current_target == .parameter,
                .frame_depth = frame_depth,
            };
            scope_index += 1;
        }
        if (frame.phase == .body) {
            scopes[scope_index] = .{
                .bindings = try frame_scope.bodyEvalBindings(arena, capture_current or frame_depth != 0),
                .kind = .variable,
                .declaration_target = frame_depth == 0 and current_target == .variable,
                .frame_depth = frame_depth,
            };
            scope_index += 1;
            for (
                try frame_scope.lexicalEvalBindings(arena, capture_current or frame_depth != 0),
                frame_scope.lexical_scope_is_catch_param.items,
                frame_scope.lexical_scope_environment_depth.items,
            ) |lexical, is_catch_param, environment_depth| {
                if (lexical.bindings.len == 0) continue;
                scopes[scope_index] = .{
                    .bindings = lexical.bindings,
                    .kind = .lexical,
                    .is_catch_param = is_catch_param,
                    .frame_depth = frame_depth,
                    .environment_depth = environment_depth,
                };
                scope_index += 1;
            }
        }
    }
    return .{
        .scopes = scopes,
        .frame_boundaries = frame_boundaries,
        .current_environment_depth = current_environment_depth,
    };
}

/// Every ordinary function that can observe its own arguments object receives
/// one activation-local slot. Nested arrows resolve that owner slot like any
/// other upvalue; arrows never manufacture an arguments binding themselves.
fn addArgumentsSlot(
    arena: std.mem.Allocator,
    scope: *FnScope,
    fnode: *const ast.FunctionNode,
    floor: usize,
) CompileError!?u32 {
    if (fnode.is_arrow or (!fnode.uses_arguments and !fnode.uses_direct_eval)) return null;
    // FunctionDeclarationInstantiation suppresses the implicit object when a
    // formal already owns the `arguments` binding.
    if (try parametersBindName(fnode, "arguments", floor)) return null;
    return try scope.addParameter(arena, "arguments");
}

fn patternBindsName(pattern: *const ast.Node, name: []const u8, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (pattern.*) {
        .identifier => |binding| std.mem.eql(u8, binding, name),
        .obj_pattern => |object| blk: {
            for (object.props) |property| if (try patternBindsName(property.target, name, floor)) break :blk true;
            if (object.rest) |rest| if (try patternBindsName(rest, name, floor)) break :blk true;
            break :blk false;
        },
        .arr_pattern => |array| blk: {
            for (array.elems) |element| if (element.target) |target|
                if (try patternBindsName(target, name, floor)) break :blk true;
            if (array.rest) |rest| if (try patternBindsName(rest, name, floor)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn parametersBindName(fnode: *const ast.FunctionNode, name: []const u8, floor: usize) error{StackExhausted}!bool {
    for (fnode.params) |parameter| {
        if (parameter.pattern) |pattern| {
            if (try patternBindsName(pattern, name, floor)) return true;
        } else if (std.mem.eql(u8, parameter.name, name)) return true;
    }
    return false;
}

const PlainParameterLayout = struct {
    slots: []const u32,
    destructuring_indices: []const u32,
    default_indices: []const u32,
    input_names: []const ?[]const u8,
    rest_index: ?u32,

    fn hasNonSimple(self: *const PlainParameterLayout) bool {
        return self.rest_index != null or self.destructuring_indices.len != 0 or self.default_indices.len != 0;
    }

    fn hasDeferredRest(self: *const PlainParameterLayout) bool {
        return self.rest_index != null and
            (self.destructuring_indices.len != 0 or self.default_indices.len != 0);
    }
};

fn configurePlainParameters(
    arena: std.mem.Allocator,
    scope: *FnScope,
    fnode: *const ast.FunctionNode,
    floor: usize,
) CompileError!PlainParameterLayout {
    scope.may_extend_environment = !fnode.is_strict and fnode.uses_direct_eval;
    var has_parameter_expressions = false;
    for (fnode.params) |parameter| {
        if (parameter.default != null) has_parameter_expressions = true;
        if (parameter.pattern) |pattern| {
            has_parameter_expressions = has_parameter_expressions or try patternHasEvaluationExpressions(pattern, floor);
        }
    }
    if (has_parameter_expressions) {
        const parameters = try arena.create(SecureStringMapUnmanaged(SlotBinding));
        parameters.* = .{ .state = scope.hash_state };
        scope.parameter_names = parameters;
        scope.body_direct_eval_boundary = fnode.uses_direct_eval_in_body;
    }

    const parameter_slots = try arena.alloc(u32, fnode.params.len);
    const input_names = try arena.alloc(?[]const u8, fnode.params.len);
    @memset(input_names, null);
    var pattern_indices: std.ArrayListUnmanaged(u32) = .empty;
    var default_indices: std.ArrayListUnmanaged(u32) = .empty;
    var rest_index: ?u32 = null;

    const BindingCollector = struct {
        scope: *FnScope,
        fn add(collector: *@This(), binding_arena: std.mem.Allocator, name: []const u8) CompileError!void {
            _ = try collector.scope.addParameter(binding_arena, name);
        }
    };
    for (fnode.params, 0..) |parameter, index| {
        if (parameter.default != null) try default_indices.append(arena, @intCast(index));
        if (parameter.pattern) |pattern| {
            var collector = BindingCollector{ .scope = scope };
            try collectPatternBindingNames(arena, pattern, &collector, floor);
            try pattern_indices.append(arena, @intCast(index));
        } else {
            _ = try scope.addParameter(arena, parameter.name);
        }
        if (parameter.is_rest) {
            if (index + 1 != fnode.params.len) return error.Unsupported;
            rest_index = @intCast(index);
        }
    }
    // Keep visible formal cells contiguous. Hidden raw inputs follow them and
    // are excluded from direct-eval plans, preserving both cache locality for
    // ordinary body reads and exact ParameterEnvironment observability.
    for (fnode.params, 0..) |parameter, index| {
        if (has_parameter_expressions or parameter.pattern != null) {
            const input_name = try std.fmt.allocPrint(arena, "\x00param{d}", .{index});
            input_names[index] = input_name;
            parameter_slots[index] = if (scope.parameter_names) |parameters|
                try scope.addBinding(arena, parameters, input_name, false, false, false)
            else
                try scope.addLocal(arena, input_name, false, false);
        } else {
            parameter_slots[index] = (scope.parameter_names orelse &scope.names).get(parameter.name).?.slot;
        }
    }
    return .{
        .slots = parameter_slots,
        .destructuring_indices = pattern_indices.items,
        .default_indices = default_indices.items,
        .input_names = input_names,
        .rest_index = rest_index,
    };
}

/// Mark each distinct sloppy simple formal and freeze its rightmost arguments
/// index. ECMA-262 CreateMappedArgumentsObject scans formals right-to-left: an
/// earlier duplicate remains an ordinary arguments element and only the last
/// occurrence aliases the single parameter binding.
fn functionSupportsLegacyArguments(fnode: *const ast.FunctionNode) bool {
    return !fnode.is_strict and !fnode.is_arrow and !fnode.is_generator and
        !fnode.is_async and !fnode.is_method;
}

fn configureMappedParameters(
    arena: std.mem.Allocator,
    scope: *FnScope,
    fnode: *const ast.FunctionNode,
    arguments_observable: bool,
    emit_mapped_access: bool,
) CompileError![]const u32 {
    if (fnode.is_arrow or fnode.is_strict or !arguments_observable or fnode.params.len == 0) return &.{};
    // ECMA-262 creates an unmapped arguments object for every non-simple
    // parameter list. Rest/default/pattern formals therefore never publish
    // frame-slot aliases, even when the surrounding function is sloppy.
    for (fnode.params) |param|
        if (param.default != null or param.is_rest or param.pattern != null) return &.{};

    const unmapped = std.math.maxInt(u32);
    const indices = try arena.alloc(u32, scope.count);
    @memset(indices, unmapped);
    var seen: SecureStringMapUnmanaged(void) = .{ .state = scope.hash_state };
    var index = fnode.params.len;
    while (index > 0) {
        index -= 1;
        const param = fnode.params[index];
        std.debug.assert(param.default == null and !param.is_rest and param.pattern == null);
        if (seen.contains(param.name)) continue;
        try seen.put(arena, param.name, {});
        const binding = scope.names.getPtr(param.name) orelse return error.Unsupported;
        binding.mapped_parameter = emit_mapped_access;
        scope.names_version +%= 1;
        indices[binding.slot] = @intCast(index);
    }
    return indices;
}

/// Expression lowering may append compiler temporaries after parameter bindings
/// have been marked. Extend the immutable slot map to the final frame width so
/// VM validation covers every slot while ordinary non-mapped bytecodes remain
/// branch-free.
fn finalizeMappedParameterIndices(
    arena: std.mem.Allocator,
    scope: *const FnScope,
    initial: []const u32,
) CompileError![]const u32 {
    if (initial.len == 0 or initial.len == scope.count) return initial;
    std.debug.assert(initial.len < scope.count);
    const indices = try arena.alloc(u32, scope.count);
    @memset(indices, std.math.maxInt(u32));
    @memcpy(indices[0..initial.len], initial);
    return indices;
}

/// Whether a node embeds a `yield` reachable without crossing a function
/// boundary. Loop-head assignment patterns use this to require resumable native
/// lowering instead of the Environment-only `bind_pattern` path.
/// A left-deep chain checked without recursing per link (#935). The predicate
/// is pure, so checking the right operands top-down and the leftmost operand
/// last gives the same answer as the recursive left-then-right form.
fn chainHasYield(top: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    var link = top;
    while (true) {
        if (try nodeHasYield(ast.chainRight(link), floor)) return true;
        const left = ast.chainLeft(link);
        if (!ast.isChainLink(left)) return try nodeHasYield(left, floor);
        link = left;
    }
}

fn nodeHasYield(node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .yield_expr => true,
        .function => false, // a nested function/arrow is its own yield scope
        .unary => |u| try nodeHasYield(u.operand, floor),
        .delete_expr => |d| try nodeHasYield(d, floor),
        .update => |u| try nodeHasYield(u.target, floor),
        .binary, .logical, .sequence => try chainHasYield(node, floor),
        .assign => |a| try nodeHasYield(a.target, floor) or try nodeHasYield(a.value, floor),
        .op_assign => |a| try nodeHasYield(a.target, floor) or try nodeHasYield(a.value, floor),
        .logical_assign => |a| try nodeHasYield(a.target, floor) or try nodeHasYield(a.value, floor),
        .conditional => |c| try nodeHasYield(c.cond, floor) or try nodeHasYield(c.consequent, floor) or try nodeHasYield(c.alternate, floor),
        .await_expr => |a| try nodeHasYield(a.argument, floor),
        .import_call => |ic| try nodeHasYield(ic.specifier, floor) or (ic.options != null and try nodeHasYield(ic.options.?, floor)),
        .optional_chain => |c| try nodeHasYield(c, floor),
        .spread => |s| try nodeHasYield(s, floor),
        .member => |m| try nodeHasYield(m.object, floor) or (m.computed != null and try nodeHasYield(m.computed.?, floor)),
        .super_member => |m| (m.computed != null and try nodeHasYield(m.computed.?, floor)),
        .call => |c| blk: {
            if (try nodeHasYield(c.callee, floor)) break :blk true;
            for (c.args) |a| if (try nodeHasYield(a, floor)) break :blk true;
            break :blk false;
        },
        .new_expr => |c| blk: {
            if (try nodeHasYield(c.callee, floor)) break :blk true;
            for (c.args) |a| if (try nodeHasYield(a, floor)) break :blk true;
            break :blk false;
        },
        .tagged_template => |t| blk: {
            if (try nodeHasYield(t.tag, floor)) break :blk true;
            for (t.exprs) |e| if (try nodeHasYield(e, floor)) break :blk true;
            break :blk false;
        },
        .array_lit => |elems| blk: {
            for (elems) |e| if (try nodeHasYield(e, floor)) break :blk true;
            break :blk false;
        },
        .object_lit => |props| blk: {
            for (props) |p| {
                if (p.key_expr) |ke| if (try nodeHasYield(ke, floor)) break :blk true;
                if (try nodeHasYield(p.value, floor)) break :blk true;
            }
            break :blk false;
        },
        .arr_pattern => |p| blk: {
            for (p.elems) |e| {
                if (e.target) |t| if (try nodeHasYield(t, floor)) break :blk true;
                if (e.default) |d| if (try nodeHasYield(d, floor)) break :blk true;
            }
            if (p.rest) |r| if (try nodeHasYield(r, floor)) break :blk true;
            break :blk false;
        },
        .obj_pattern => |p| blk: {
            for (p.props) |pp| {
                if (pp.key_expr) |ke| if (try nodeHasYield(ke, floor)) break :blk true;
                if (pp.default) |d| if (try nodeHasYield(d, floor)) break :blk true;
                if (try nodeHasYield(pp.target, floor)) break :blk true;
            }
            if (p.rest) |rest| if (try nodeHasYield(rest, floor)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// Whether a loop `body` declares a block-scoped (`let`/`const`) binding that a
/// closure in the body captures — which needs a fresh per-iteration binding the
/// VM's single flat frame slot can't provide (all iterations' closures would
/// share the last value). Descends into blocks/if/try/switch/labeled but NOT into
/// nested functions or nested loops (which manage their own body bindings).
/// Captured declarations can use a declarative environment at the block that
/// owns them. Nested loops establish their own repeated-body root.
fn repeatedBodyCapturesSupported(node: *const ast.Node, captures: *const RepeatedBodyCaptures, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .var_decl => true,
        .decl_group => |declarations| blk: {
            for (declarations) |declaration|
                if (!try repeatedBodyCapturesSupported(declaration, captures, floor)) break :blk false;
            break :blk true;
        },
        .destructure_decl => |declaration| blk: {
            const captured = declaration.kind != .@"var" and try captures.patternCaptured(declaration.pattern, floor);
            break :blk !captured or try patternSupportsEnvironmentNode(declaration.pattern, floor);
        },
        .block => |statements| blk: {
            for (statements) |statement| if (!try repeatedBodyCapturesSupported(statement, captures, floor)) break :blk false;
            break :blk true;
        },
        .if_stmt => |statement| try repeatedBodyCapturesSupported(statement.consequent, captures, floor) and
            (if (statement.alternate) |alternate| try repeatedBodyCapturesSupported(alternate, captures, floor) else true),
        .labeled_stmt => |statement| try repeatedBodyCapturesSupported(statement.body, captures, floor),
        .try_stmt => |statement| blk: {
            const captured_catch = if (statement.catch_param) |catch_param| captures.catchPatternCaptured(catch_param) else false;
            if (captured_catch and !try patternSupportsEnvironmentNode(statement.catch_param.?, floor)) break :blk false;
            break :blk try repeatedBodyCapturesSupported(statement.block, captures, floor) and
                (if (statement.catch_block) |catch_block| try repeatedBodyCapturesSupported(catch_block, captures, floor) else true) and
                (if (statement.finally_block) |finally_block| try repeatedBodyCapturesSupported(finally_block, captures, floor) else true);
        },
        .switch_stmt => |statement| blk: {
            for (statement.cases) |case| for (case.body) |case_statement|
                if (!try repeatedBodyCapturesSupported(case_statement, captures, floor)) break :blk false;
            break :blk true;
        },
        // Nested iteration statements compile their own body with a new root.
        .while_stmt, .do_while_stmt, .for_stmt, .for_in => true,
        else => true,
    };
}

fn patternSupportsEnvironmentNode(pattern: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (pattern.*) {
        .identifier => true,
        .obj_pattern => |object| blk: {
            for (object.props) |property| if (!try patternSupportsEnvironmentNode(property.target, floor)) break :blk false;
            if (object.rest) |rest| if (!try patternSupportsEnvironmentNode(rest, floor)) break :blk false;
            break :blk true;
        },
        .arr_pattern => |array| blk: {
            for (array.elems) |element| if (element.target) |target|
                if (!try patternSupportsEnvironmentNode(target, floor)) break :blk false;
            if (array.rest) |rest| if (!try patternSupportsEnvironmentNode(rest, floor)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

const CapturedBindingReferences = struct {
    names: *const SecureStringMapUnmanaged(void),
};

/// Set-valued capture classification must visit the complete AST even after the
/// first match. Returning false after recording prevents the generic exhaustive
/// walk from short-circuiting while pre-reserved storage keeps matching infallible.
const RecordingCapturedBindingReferences = struct {
    names: *SecureStringMapUnmanaged(bool),
    captured_count: *usize,
};

const LoopBindingNames = struct {
    single: ?[]const u8 = null,
    multiple: SecureStringMapUnmanaged(void),

    fn init(hash_state: *CompileHashState) LoopBindingNames {
        return .{ .multiple = .{ .state = hash_state } };
    }

    fn add(self: *LoopBindingNames, arena: std.mem.Allocator, name: []const u8) CompileError!void {
        if (self.multiple.count() != 0) {
            try self.multiple.put(arena, name, {});
            return;
        }
        if (self.single) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
            try self.multiple.put(arena, existing, {});
            try self.multiple.put(arena, name, {});
            return;
        }
        self.single = name;
    }

    fn referencedByIn(self: *const LoopBindingNames, node: *const ast.Node, in_fn: bool, floor: usize) error{StackExhausted}!bool {
        if (self.multiple.count() == 0)
            return if (self.single) |name| try nameRefInClosure(node, name, in_fn, floor) else false;
        return try nameRefInClosure(node, CapturedBindingReferences{ .names = &self.multiple }, in_fn, floor);
    }

    fn referencedBy(self: *const LoopBindingNames, node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
        return try self.referencedByIn(node, false, floor);
    }
};

const RepeatedBodyNameCaptures = struct {
    single: ?[]const u8 = null,
    single_captured: bool = false,
    multiple: SecureStringMapUnmanaged(bool),
    captured_count: usize = 0,

    fn init(hash_state: *CompileHashState) RepeatedBodyNameCaptures {
        return .{ .multiple = .{ .state = hash_state } };
    }

    fn add(self: *RepeatedBodyNameCaptures, arena: std.mem.Allocator, name: []const u8) CompileError!void {
        if (self.multiple.count() != 0) {
            try self.multiple.put(arena, name, false);
            return;
        }
        if (self.single) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
            try self.multiple.put(arena, existing, false);
            try self.multiple.put(arena, name, false);
            return;
        }
        self.single = name;
    }

    fn classify(self: *RepeatedBodyNameCaptures, node: *const ast.Node, floor: usize) error{StackExhausted}!void {
        if (self.multiple.count() == 0) {
            self.single_captured = if (self.single) |name| try nameRefInClosure(node, name, false, floor) else false;
            return;
        }
        _ = try nameRefInClosure(node, RecordingCapturedBindingReferences{
            .names = &self.multiple,
            .captured_count = &self.captured_count,
        }, false, floor);
    }

    fn captures(self: *const RepeatedBodyNameCaptures, name: []const u8) bool {
        if (self.multiple.count() == 0)
            return self.single_captured and self.single != null and std.mem.eql(u8, self.single.?, name);
        return self.multiple.get(name) orelse false;
    }

    fn any(self: *const RepeatedBodyNameCaptures) bool {
        return self.single_captured or self.captured_count != 0;
    }
};

const RepeatedBodyCaptures = struct {
    bindings: RepeatedBodyNameCaptures,
    captured_catch_patterns: SecureIdentityMapUnmanaged(void) = .{},

    fn init(arena: std.mem.Allocator, hash_state: *CompileHashState, root: *const ast.Node, floor: usize) CompileError!RepeatedBodyCaptures {
        var captures: RepeatedBodyCaptures = .{
            .bindings = RepeatedBodyNameCaptures.init(hash_state),
        };
        try collectRepeatedBodyBindings(arena, root, &captures, floor);
        try captures.bindings.classify(root, floor);
        return captures;
    }

    fn nameCaptured(self: *const RepeatedBodyCaptures, name: []const u8) bool {
        return self.bindings.captures(name);
    }

    fn patternCaptured(self: *const RepeatedBodyCaptures, pattern: *const ast.Node, floor: usize) error{StackExhausted}!bool {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        return switch (pattern.*) {
            .identifier => |name| self.nameCaptured(name),
            .obj_pattern => |object| blk: {
                for (object.props) |property| if (try self.patternCaptured(property.target, floor)) break :blk true;
                if (object.rest) |rest| if (try self.patternCaptured(rest, floor)) break :blk true;
                break :blk false;
            },
            .arr_pattern => |array| blk: {
                for (array.elems) |element| if (element.target) |target|
                    if (try self.patternCaptured(target, floor)) break :blk true;
                if (array.rest) |rest| if (try self.patternCaptured(rest, floor)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    fn catchPatternCaptured(self: *const RepeatedBodyCaptures, pattern: *const ast.Node) bool {
        return self.captured_catch_patterns.contains(self.bindings.multiple.state, @intFromPtr(pattern));
    }

    fn any(self: *const RepeatedBodyCaptures) bool {
        return self.bindings.any() or self.captured_catch_patterns.count() != 0;
    }
};

fn collectPatternBindingNames(arena: std.mem.Allocator, pattern: *const ast.Node, names: anytype, floor: usize) CompileError!void {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    switch (pattern.*) {
        .identifier => |name| try names.add(arena, name),
        .obj_pattern => |object| {
            for (object.props) |property| try collectPatternBindingNames(arena, property.target, names, floor);
            if (object.rest) |rest| try collectPatternBindingNames(arena, rest, names, floor);
        },
        .arr_pattern => |array| {
            for (array.elems) |element| if (element.target) |target|
                try collectPatternBindingNames(arena, target, names, floor);
            if (array.rest) |rest| try collectPatternBindingNames(arena, rest, names, floor);
        },
        else => {},
    }
}

fn collectLoopBindingNames(arena: std.mem.Allocator, node: *const ast.Node, names: *LoopBindingNames, floor: usize) CompileError!void {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    switch (node.*) {
        .var_decl => |declaration| if (declaration.kind != .@"var") try names.add(arena, declaration.name),
        .destructure_decl => |declaration| if (declaration.kind != .@"var")
            try collectPatternBindingNames(arena, declaration.pattern, names, floor),
        .decl_group => |declarations| for (declarations) |declaration|
            try collectLoopBindingNames(arena, declaration, names, floor),
        else => {},
    }
}

fn forLoopCapturesLexical(arena: std.mem.Allocator, hash_state: *CompileHashState, init_node: *const ast.Node, cond: ?*const ast.Node, update: ?*const ast.Node, body: *const ast.Node, floor: usize) CompileError!bool {
    var names = LoopBindingNames.init(hash_state);
    try collectLoopBindingNames(arena, init_node, &names, floor);
    return try names.referencedBy(init_node, floor) or
        (if (cond) |condition| try names.referencedBy(condition, floor) else false) or
        (if (update) |increment| try names.referencedBy(increment, floor) else false) or
        try names.referencedBy(body, floor);
}

fn patternHasEvaluationExpressions(pattern: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (pattern.*) {
        .identifier => false,
        .obj_pattern => |object| blk: {
            for (object.props) |property| {
                if (property.key_expr != null or property.default != null or try patternHasEvaluationExpressions(property.target, floor)) break :blk true;
            }
            if (object.rest) |rest| if (try patternHasEvaluationExpressions(rest, floor)) break :blk true;
            break :blk false;
        },
        .arr_pattern => |array| blk: {
            for (array.elems) |element| {
                if (element.default != null) break :blk true;
                if (element.target) |target| if (try patternHasEvaluationExpressions(target, floor)) break :blk true;
            }
            if (array.rest) |rest| if (try patternHasEvaluationExpressions(rest, floor)) break :blk true;
            break :blk false;
        },
        else => true,
    };
}

fn forOfCapturesLexical(arena: std.mem.Allocator, hash_state: *CompileHashState, target: *const ast.Node, var_init: ?*const ast.Node, iterable: *const ast.Node, body: *const ast.Node, floor: usize) CompileError!bool {
    var names = LoopBindingNames.init(hash_state);
    try collectPatternBindingNames(arena, target, &names, floor);
    return try names.referencedBy(target, floor) or
        (if (var_init) |initializer| try names.referencedBy(initializer, floor) else false) or
        try names.referencedBy(iterable, floor) or try names.referencedBy(body, floor);
}

/// Collect declarations owned by one repeated-body root. Nested loops establish
/// their own root; nested functions contain references but not declarations owned
/// by this iteration. Catch parameters have their own lexical scope, so each is
/// classified once against only its catch block and cached by pattern identity.
fn collectRepeatedBodyBindings(arena: std.mem.Allocator, node: *const ast.Node, captures: *RepeatedBodyCaptures, floor: usize) CompileError!void {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    switch (node.*) {
        .func_decl => |function| try captures.bindings.add(arena, function.name),
        .var_decl => |declaration| if (declaration.kind != .@"var")
            try captures.bindings.add(arena, declaration.name),
        .destructure_decl => |declaration| if (declaration.kind != .@"var")
            try collectPatternBindingNames(arena, declaration.pattern, &captures.bindings, floor),
        .decl_group => |declarations| for (declarations) |declaration|
            try collectRepeatedBodyBindings(arena, declaration, captures, floor),
        .block => |statements| for (statements) |statement|
            try collectRepeatedBodyBindings(arena, statement, captures, floor),
        .if_stmt => |statement| {
            try collectRepeatedBodyBindings(arena, statement.consequent, captures, floor);
            if (statement.alternate) |alternate| try collectRepeatedBodyBindings(arena, alternate, captures, floor);
        },
        .labeled_stmt => |statement| try collectRepeatedBodyBindings(arena, statement.body, captures, floor),
        .with_stmt => |statement| try collectRepeatedBodyBindings(arena, statement.body, captures, floor),
        .try_stmt => |statement| {
            try collectRepeatedBodyBindings(arena, statement.block, captures, floor);
            if (statement.catch_block) |catch_block| {
                if (statement.catch_param) |catch_param| {
                    var catch_captures = RepeatedBodyNameCaptures.init(captures.bindings.multiple.state);
                    try collectPatternBindingNames(arena, catch_param, &catch_captures, floor);
                    try catch_captures.classify(catch_block, floor);
                    if (catch_captures.any()) try captures.captured_catch_patterns.put(arena, captures.bindings.multiple.state, @intFromPtr(catch_param), {});
                }
                try collectRepeatedBodyBindings(arena, catch_block, captures, floor);
            }
            if (statement.finally_block) |finally_block|
                try collectRepeatedBodyBindings(arena, finally_block, captures, floor);
        },
        .switch_stmt => |statement| for (statement.cases) |case| for (case.body) |case_statement|
            try collectRepeatedBodyBindings(arena, case_statement, captures, floor),
        // Nested iteration statements own their declarations. Their references
        // still participate when the exhaustive root traversal runs below.
        .while_stmt, .do_while_stmt, .for_stmt, .for_in, .function => {},
        else => {},
    }
}

/// Exhaustive identifier-reference walk shared by exact-name and set-valued
/// capture queries. `in_fn` tracks whether the current subtree already sits
/// (transitively) inside a function boundary: loop-capture callers ignore plain
/// body reads, while any-reference callers begin inside the current function.
/// Unlike `nodeHasYield` this descends INTO nested functions. The switch has no
/// `else`, so a new node kind cannot silently become a capture or TDZ false
/// negative. It deliberately ignores shadowing and treats deferred class bodies
/// as closures: over-matching selects the correct-but-slower lowering, never a
/// wrong one.
fn identifierReferenceMatches(query: anytype, identifier: []const u8) bool {
    return if (comptime @TypeOf(query) == CapturedBindingReferences)
        query.names.contains(identifier)
    else if (comptime @TypeOf(query) == RecordingCapturedBindingReferences) recording: {
        if (query.names.getPtr(identifier)) |captured| if (!captured.*) {
            captured.* = true;
            query.captured_count.* += 1;
        };
        break :recording false;
    } else std.mem.eql(u8, identifier, query);
}

fn directEvalReferenceMatches(query: anytype) bool {
    if (comptime @TypeOf(query) == RecordingCapturedBindingReferences) {
        if (query.captured_count.* == query.names.count()) return false;
        var bindings = query.names.iterator();
        while (bindings.next()) |entry| entry.value_ptr.* = true;
        query.captured_count.* = query.names.count();
        return false;
    } else if (comptime @TypeOf(query) == CapturedBindingReferences) {
        return query.names.count() != 0;
    } else return true;
}

/// A left-deep chain searched without recursing per link (#935), checking the
/// right operands top-down and the leftmost operand last. Visit order cannot
/// change the result in any query mode. The pure modes only test membership.
/// `RecordingCapturedBindingReferences` records into a set and returns false
/// for every match -- including a direct eval, which marks every name captured
/// and still returns false -- so it never short-circuits and always visits the
/// whole chain.
fn chainRefInClosure(top: *const ast.Node, name: anytype, in_fn: bool, floor: usize) error{StackExhausted}!bool {
    var link = top;
    while (true) {
        if (try nameRefInClosure(ast.chainRight(link), name, in_fn, floor)) return true;
        const left = ast.chainLeft(link);
        if (!ast.isChainLink(left)) return try nameRefInClosure(left, name, in_fn, floor);
        link = left;
    }
}

fn nameRefInClosure(node: *const ast.Node, name: anytype, in_fn: bool, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .identifier => |id| in_fn and identifierReferenceMatches(name, id),

        .number, .bigint_lit, .string, .directive, .boolean, .null_lit, .undefined_lit, .elision, .this_expr, .new_target_expr, .private_identifier, .regex_literal, .import_meta, .import_decl, .break_stmt, .continue_stmt => false,

        // An explicit pause inside a deferred body can inspect any visible
        // binding, even without a source-level reference. Preserve fresh cells
        // just as for direct eval; an active body's own slots remain rooted.
        .debugger_stmt => in_fn and directEvalReferenceMatches(name),

        // A nested function/arrow (expression or declaration): everything it (and
        // any deeper closure) references is captured — descend with `in_fn = true`.
        .function, .func_decl => |fnode| try fnCaptures(fnode, name, floor),

        .unary => |u| try nameRefInClosure(u.operand, name, in_fn, floor),
        .delete_expr => |d| try nameRefInClosure(d, name, in_fn, floor),
        .update => |u| try nameRefInClosure(u.target, name, in_fn, floor),
        .binary, .logical, .sequence => try chainRefInClosure(node, name, in_fn, floor),
        .assign => |a| try nameRefInClosure(a.target, name, in_fn, floor) or try nameRefInClosure(a.value, name, in_fn, floor),
        .op_assign => |a| try nameRefInClosure(a.target, name, in_fn, floor) or try nameRefInClosure(a.value, name, in_fn, floor),
        .logical_assign => |a| try nameRefInClosure(a.target, name, in_fn, floor) or try nameRefInClosure(a.value, name, in_fn, floor),
        .conditional => |c| try nameRefInClosure(c.cond, name, in_fn, floor) or try nameRefInClosure(c.consequent, name, in_fn, floor) or try nameRefInClosure(c.alternate, name, in_fn, floor),
        .yield_expr => |y| y.argument != null and try nameRefInClosure(y.argument.?, name, in_fn, floor),
        .await_expr => |a| try nameRefInClosure(a.argument, name, in_fn, floor),
        .class_expr => |c| blk: {
            // The superclass and computed member keys evaluate eagerly (current
            // `in_fn`); method bodies, field initializers, and static blocks run
            // deferred and so capture (`in_fn = true`).
            if (c.superclass) |sc| if (try nameRefInClosure(sc, name, in_fn, floor)) break :blk true;
            for (c.members) |m| {
                if (m.key_expr) |ke| if (try nameRefInClosure(ke, name, in_fn, floor)) break :blk true;
                if (m.func) |f| if (try nameRefInClosure(f, name, in_fn, floor)) break :blk true;
                if (m.field_init) |fi| if (try nameRefInClosure(fi, name, true, floor)) break :blk true;
                if (m.static_block) |sb| if (try nameRefInClosure(sb, name, true, floor)) break :blk true;
            }
            break :blk false;
        },
        .super_call => |call| blk: {
            for (call.args) |a| if (try nameRefInClosure(a, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .super_member => |m| m.computed != null and try nameRefInClosure(m.computed.?, name, in_fn, floor),
        .call => |c| blk: {
            // PerformEval can create a closure over any visible binding. A
            // repeated scope must retain fresh cells even when the source text
            // contains no statically visible function or identifier reference.
            if (!c.optional and c.callee.* == .identifier and
                std.mem.eql(u8, c.callee.identifier, "eval") and directEvalReferenceMatches(name))
                break :blk true;
            if (try nameRefInClosure(c.callee, name, in_fn, floor)) break :blk true;
            for (c.args) |a| if (try nameRefInClosure(a, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .new_expr => |c| blk: {
            if (try nameRefInClosure(c.callee, name, in_fn, floor)) break :blk true;
            for (c.args) |a| if (try nameRefInClosure(a, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .tagged_template => |t| blk: {
            if (try nameRefInClosure(t.tag, name, in_fn, floor)) break :blk true;
            for (t.exprs) |e| if (try nameRefInClosure(e, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .member => |m| try nameRefInClosure(m.object, name, in_fn, floor) or (m.computed != null and try nameRefInClosure(m.computed.?, name, in_fn, floor)),
        .optional_chain => |c| try nameRefInClosure(c, name, in_fn, floor),
        .field_init_value => |v| try nameRefInClosure(v.expression, name, in_fn, floor),
        .private_field_def => |p| try nameRefInClosure(p.value, name, in_fn, floor),
        .object_lit => |props| blk: {
            for (props) |p| {
                if (p.key_expr) |ke| if (try nameRefInClosure(ke, name, in_fn, floor)) break :blk true;
                if (try nameRefInClosure(p.value, name, in_fn, floor)) break :blk true;
            }
            break :blk false;
        },
        .array_lit => |elems| blk: {
            for (elems) |e| if (try nameRefInClosure(e, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .spread => |s| try nameRefInClosure(s, name, in_fn, floor),
        .obj_pattern => |p| blk: {
            for (p.props) |pp| {
                if (pp.key_expr) |ke| if (try nameRefInClosure(ke, name, in_fn, floor)) break :blk true;
                if (try nameRefInClosure(pp.target, name, in_fn, floor)) break :blk true;
                if (pp.default) |d| if (try nameRefInClosure(d, name, in_fn, floor)) break :blk true;
            }
            if (p.rest) |r| if (try nameRefInClosure(r, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .arr_pattern => |p| blk: {
            for (p.elems) |e| {
                if (e.target) |t| if (try nameRefInClosure(t, name, in_fn, floor)) break :blk true;
                if (e.default) |d| if (try nameRefInClosure(d, name, in_fn, floor)) break :blk true;
            }
            if (p.rest) |r| if (try nameRefInClosure(r, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .var_decl => |d| d.init != null and try nameRefInClosure(d.init.?, name, in_fn, floor),
        .destructure_decl => |d| try nameRefInClosure(d.pattern, name, in_fn, floor) or try nameRefInClosure(d.init, name, in_fn, floor),
        .return_stmt => |r| r != null and try nameRefInClosure(r.?, name, in_fn, floor),
        .throw_stmt => |t| try nameRefInClosure(t, name, in_fn, floor),
        .try_stmt => |t| blk: {
            if (try nameRefInClosure(t.block, name, in_fn, floor)) break :blk true;
            if (t.catch_param) |cp| if (try nameRefInClosure(cp, name, in_fn, floor)) break :blk true;
            if (t.catch_block) |cb| if (try nameRefInClosure(cb, name, in_fn, floor)) break :blk true;
            if (t.finally_block) |fb| if (try nameRefInClosure(fb, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .labeled_stmt => |l| try nameRefInClosure(l.body, name, in_fn, floor),
        .expr_stmt => |e| try nameRefInClosure(e, name, in_fn, floor),
        .block => |stmts| blk: {
            for (stmts) |s| if (try nameRefInClosure(s, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .decl_group => |stmts| blk: {
            for (stmts) |s| if (try nameRefInClosure(s, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .program => |stmts| blk: {
            for (stmts) |s| if (try nameRefInClosure(s, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .if_stmt => |i| try nameRefInClosure(i.cond, name, in_fn, floor) or try nameRefInClosure(i.consequent, name, in_fn, floor) or (i.alternate != null and try nameRefInClosure(i.alternate.?, name, in_fn, floor)),
        .while_stmt => |s| try nameRefInClosure(s.cond, name, in_fn, floor) or try nameRefInClosure(s.body, name, in_fn, floor),
        .do_while_stmt => |s| try nameRefInClosure(s.body, name, in_fn, floor) or try nameRefInClosure(s.cond, name, in_fn, floor),
        .for_stmt => |f| blk: {
            if (f.init) |ini| if (try nameRefInClosure(ini, name, in_fn, floor)) break :blk true;
            if (f.cond) |c| if (try nameRefInClosure(c, name, in_fn, floor)) break :blk true;
            if (f.update) |u| if (try nameRefInClosure(u, name, in_fn, floor)) break :blk true;
            break :blk try nameRefInClosure(f.body, name, in_fn, floor);
        },
        .for_in => |f| blk: {
            if (try nameRefInClosure(f.target, name, in_fn, floor)) break :blk true;
            if (f.var_init) |vi| if (try nameRefInClosure(vi, name, in_fn, floor)) break :blk true;
            if (try nameRefInClosure(f.iterable, name, in_fn, floor)) break :blk true;
            break :blk try nameRefInClosure(f.body, name, in_fn, floor);
        },
        .switch_stmt => |sw| blk: {
            if (try nameRefInClosure(sw.disc, name, in_fn, floor)) break :blk true;
            for (sw.cases) |c| {
                if (c.@"test") |t| if (try nameRefInClosure(t, name, in_fn, floor)) break :blk true;
                for (c.body) |s| if (try nameRefInClosure(s, name, in_fn, floor)) break :blk true;
            }
            break :blk false;
        },
        .with_stmt => |w| try nameRefInClosure(w.obj, name, in_fn, floor) or try nameRefInClosure(w.body, name, in_fn, floor),
        .export_decl => |e| blk: {
            if (e.declaration) |d| if (try nameRefInClosure(d, name, in_fn, floor)) break :blk true;
            if (e.default_expr) |d| if (try nameRefInClosure(d, name, in_fn, floor)) break :blk true;
            break :blk false;
        },
        .import_call => |ic| try nameRefInClosure(ic.specifier, name, in_fn, floor) or (ic.options != null and try nameRefInClosure(ic.options.?, name, in_fn, floor)),
    };
}

/// A nested function/arrow captures `name` if its body — or any parameter default
/// or destructuring-pattern parameter (which execute in the function's own scope)
/// — references it. Always searched with `in_fn = true`.
fn fnCaptures(fnode: *const ast.FunctionNode, name: anytype, floor: usize) error{StackExhausted}!bool {
    for (fnode.params) |p| {
        if (p.default) |d| if (try nameRefInClosure(d, name, true, floor)) return true;
        if (p.pattern) |pat| if (try nameRefInClosure(pat, name, true, floor)) return true;
    }
    return try nameRefInClosure(fnode.body, name, true, floor);
}

/// Disposal scopes still need resource cleanup on every abrupt completion;
/// environment-depth unwind alone is insufficient. Conservatively reject any
/// possible escape until that cleanup is represented in bytecode. Nested
/// functions have independent control flow and do not escape the current scope.
fn stmtCanEscapeAbruptly(node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .yield_expr, .return_stmt, .throw_stmt, .break_stmt, .continue_stmt => true,
        .function => false,
        .block => |b| blk: {
            for (b) |s| if (try stmtCanEscapeAbruptly(s, floor)) break :blk true;
            break :blk false;
        },
        .if_stmt => |i| try stmtCanEscapeAbruptly(i.consequent, floor) or (i.alternate != null and try stmtCanEscapeAbruptly(i.alternate.?, floor)),
        .while_stmt => |s| try stmtCanEscapeAbruptly(s.body, floor),
        .do_while_stmt => |s| try stmtCanEscapeAbruptly(s.body, floor),
        .for_stmt => |f| try stmtCanEscapeAbruptly(f.body, floor),
        .for_in => |f| try stmtCanEscapeAbruptly(f.body, floor),
        .with_stmt => |w| try stmtCanEscapeAbruptly(w.body, floor),
        .labeled_stmt => |l| try stmtCanEscapeAbruptly(l.body, floor),
        .try_stmt => |t| try stmtCanEscapeAbruptly(t.block, floor) or
            (t.catch_block != null and try stmtCanEscapeAbruptly(t.catch_block.?, floor)) or
            (t.finally_block != null and try stmtCanEscapeAbruptly(t.finally_block.?, floor)),
        .switch_stmt => |sw| blk: {
            for (sw.cases) |c| for (c.body) |s| if (try stmtCanEscapeAbruptly(s, floor)) break :blk true;
            break :blk false;
        },
        // An expression statement may embed a `yield` (e.g. `x = yield`).
        else => try nodeHasYield(node, floor),
    };
}

fn labeledStatementTargetsIteration(node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .while_stmt, .do_while_stmt, .for_stmt, .for_in => true,
        .labeled_stmt => |statement| try labeledStatementTargetsIteration(statement.body, floor),
        else => false,
    };
}

fn stmtContainsFuncDecl(node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .func_decl => true,
        .function => false,
        .block => |b| blk: {
            for (b) |s| if (try stmtContainsFuncDecl(s, floor)) break :blk true;
            break :blk false;
        },
        .if_stmt => |i| try stmtContainsFuncDecl(i.consequent, floor) or (i.alternate != null and try stmtContainsFuncDecl(i.alternate.?, floor)),
        .while_stmt => |s| try stmtContainsFuncDecl(s.body, floor),
        .do_while_stmt => |s| try stmtContainsFuncDecl(s.body, floor),
        .for_stmt => |f| try stmtContainsFuncDecl(f.body, floor),
        .for_in => |f| try stmtContainsFuncDecl(f.body, floor),
        .with_stmt => |w| try stmtContainsFuncDecl(w.body, floor),
        .labeled_stmt => |l| try stmtContainsFuncDecl(l.body, floor),
        .try_stmt => |t| try stmtContainsFuncDecl(t.block, floor) or
            (t.catch_block != null and try stmtContainsFuncDecl(t.catch_block.?, floor)) or
            (t.finally_block != null and try stmtContainsFuncDecl(t.finally_block.?, floor)),
        .switch_stmt => |sw| blk: {
            for (sw.cases) |c| for (c.body) |s| if (try stmtContainsFuncDecl(s, floor)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn stmtListContainsNestedFuncDecl(stmts: []*Node, floor: usize) error{StackExhausted}!bool {
    for (stmts) |s| switch (s.*) {
        .func_decl => {},
        else => if (try stmtContainsFuncDecl(s, floor)) return true,
    };
    return false;
}

/// Whether deferred class member bodies reference any frame-slot name. Computed keys are
/// deliberately excluded: they execute eagerly as VM operations, so closures
/// created there capture frame slots normally. Methods, field initializers, and
/// static blocks execute later through `eval_class` and can only resolve names
/// available through its Environment chain.
fn classDeferredBodiesCaptureNames(members: []const ast.ClassMember, names: *const LoopBindingNames, floor: usize) error{StackExhausted}!bool {
    for (members) |m| {
        if (m.func) |func| if (try names.referencedByIn(func, true, floor)) return true;
        if (m.field_init) |init| if (try names.referencedByIn(init, true, floor)) return true;
        if (m.static_block) |block| if (try names.referencedByIn(block, true, floor)) return true;
    }
    return false;
}

/// Global-only classes need no activation projection. A deferred member that
/// can observe a real current/enclosing frame binding needs an exact live view.
fn classDeferredBodiesCaptureFrame(arena: std.mem.Allocator, scope: *const FnScope, members: []const ast.ClassMember, class_name: []const u8, floor: usize) CompileError!bool {
    var frame_names = LoopBindingNames.init(scope.hash_state);
    var current: ?*const FnScope = scope;
    while (current) |frame_scope| : (current = frame_scope.parent) {
        if (frame_scope.may_extend_environment) return true;
        var names = frame_scope.bodyNames().keyIterator();
        while (names.next()) |name| {
            // Deferred class elements resolve the class's own name through the
            // class Environment, even when an outer frame slot has the same
            // spelling. That binding is therefore not a frame capture.
            if (class_name.len == 0 or !std.mem.eql(u8, name.*, class_name))
                try frame_names.add(arena, name.*);
        }
        if (frame_scope.parameter_names) |parameters| {
            var parameter_names = parameters.keyIterator();
            while (parameter_names.next()) |name| {
                if (class_name.len == 0 or !std.mem.eql(u8, name.*, class_name))
                    try frame_names.add(arena, name.*);
            }
        }
        for (frame_scope.lexical_scopes.items) |bindings| {
            var lexical = bindings.iterator();
            while (lexical.next()) |entry| {
                // Environment-backed bindings are exactly what eval_class can
                // capture through its live Environment chain. Only a real frame
                // slot remains unavailable to deferred class member evaluation.
                if (!entry.value_ptr.environment and
                    (class_name.len == 0 or !std.mem.eql(u8, entry.key_ptr.*, class_name)))
                    try frame_names.add(arena, entry.key_ptr.*);
            }
        }
    }
    return try classDeferredBodiesCaptureNames(members, &frame_names, floor);
}

fn functionHasBlockNestedFuncDecl(fnode: *const ast.FunctionNode, floor: usize) error{StackExhausted}!bool {
    if (fnode.is_expr_body) return false;
    return switch (fnode.body.*) {
        .block => |stmts| try stmtListContainsNestedFuncDecl(stmts, floor),
        else => try stmtContainsFuncDecl(fnode.body, floor),
    };
}

fn stmtHasDisposableDecl(node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .var_decl => |d| d.dispose != 0,
        .decl_group => |stmts| try stmtListHasDisposableDecl(stmts, floor),
        else => false,
    };
}

fn stmtListHasDisposableDecl(stmts: []*Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    for (stmts) |s| if (try stmtHasDisposableDecl(s, floor)) return true;
    return false;
}

fn stmtContainsDisposableDeclDeep(node: *const ast.Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .var_decl => |d| d.dispose != 0,
        .block, .decl_group, .program => |stmts| try stmtListContainsDisposableDeclDeep(stmts, floor),
        .if_stmt => |s| try stmtContainsDisposableDeclDeep(s.consequent, floor) or
            (if (s.alternate) |alt| try stmtContainsDisposableDeclDeep(alt, floor) else false),
        .while_stmt => |s| try stmtContainsDisposableDeclDeep(s.body, floor),
        .do_while_stmt => |s| try stmtContainsDisposableDeclDeep(s.body, floor),
        .for_stmt => |s| (if (s.init) |init| try stmtContainsDisposableDeclDeep(init, floor) else false) or
            try stmtContainsDisposableDeclDeep(s.body, floor),
        .for_in => |s| s.dispose != 0 or
            (if (s.var_init) |init| try stmtContainsDisposableDeclDeep(init, floor) else false) or
            try stmtContainsDisposableDeclDeep(s.body, floor),
        .switch_stmt => |s| blk: {
            for (s.cases) |case| if (try stmtListContainsDisposableDeclDeep(case.body, floor)) break :blk true;
            break :blk false;
        },
        .try_stmt => |t| try stmtContainsDisposableDeclDeep(t.block, floor) or
            (if (t.catch_block) |c| try stmtContainsDisposableDeclDeep(c, floor) else false) or
            (if (t.finally_block) |f| try stmtContainsDisposableDeclDeep(f, floor) else false),
        .labeled_stmt => |s| try stmtContainsDisposableDeclDeep(s.body, floor),
        .with_stmt => |s| try stmtContainsDisposableDeclDeep(s.body, floor),
        else => false,
    };
}

fn stmtListContainsDisposableDeclDeep(stmts: []*Node, floor: usize) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    for (stmts) |s| if (try stmtContainsDisposableDeclDeep(s, floor)) return true;
    return false;
}

fn stmtAwaitUsingDeclCount(node: *const ast.Node, floor: usize) error{StackExhausted}!usize {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (node.*) {
        .var_decl => |d| if (d.dispose == 2) 1 else 0,
        .decl_group => |stmts| try stmtListAwaitUsingDeclCount(stmts, floor),
        else => 0,
    };
}

fn stmtListAwaitUsingDeclCount(stmts: []*Node, floor: usize) error{StackExhausted}!usize {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    var count: usize = 0;
    for (stmts) |s| count += try stmtAwaitUsingDeclCount(s, floor);
    return count;
}

fn stmtListCanEscapeAbruptly(stmts: []*Node, floor: usize) error{StackExhausted}!bool {
    for (stmts) |s| if (try stmtCanEscapeAbruptly(s, floor)) return true;
    return false;
}

/// Where a referenced name lives.
const ScratchBinding = struct { name: []const u8, slot: u32 };

/// Whether a structural AST walk must follow a `*T` it meets. `ast.Node` keeps
/// its large payloads (functions, classes, tagged templates, `try`, `for-in`,
/// imports/exports, BigInt literals) behind a pointer to a struct, and every
/// one of them can hold nodes. The rule is the type's shape, not a list of
/// names: when class and tagged-template payloads were boxed, a list that
/// named only the three payloads boxed before them made these walks skip
/// class bodies and tagged templates, so reads inside them lost their TDZ
/// checks in compiled functions.
fn isBoxedAstPayload(comptime T: type) bool {
    return @typeInfo(T) == .@"struct";
}

/// Whether `pred` holds for `node` or any node beneath it, nested functions
/// and classes included: a structural walk over every child the tree types
/// can hold, so no node kind is forgotten.
fn anyNode(start: *const Node, context: anytype, floor: usize) error{StackExhausted}!bool {
    var node = start;
    while (true) {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        if (context.matches(node)) return true;
        switch (node.*) {
            .binary => |b| {
                if (try anyNode(b.right, context, floor)) return true;
                node = b.left;
                continue;
            },
            .logical => |l| {
                if (try anyNode(l.right, context, floor)) return true;
                node = l.left;
                continue;
            },
            .sequence => |s| {
                if (try anyNode(s.second, context, floor)) return true;
                node = s.first;
                continue;
            },
            inline else => |payload| return anyChild(@TypeOf(payload), payload, context, floor),
        }
    }
}

fn anyChild(comptime T: type, item: T, context: anytype, floor: usize) error{StackExhausted}!bool {
    switch (@typeInfo(T)) {
        .optional => |info| return if (item) |present| anyChild(info.child, present, context, floor) else false,
        .pointer => |info| switch (info.size) {
            .one => {
                if (info.child == Node) return anyNode(item, context, floor);
                if (comptime isBoxedAstPayload(info.child)) return anyChild(info.child, item.*, context, floor);
                return false;
            },
            .slice => {
                if (info.child == u8) return false;
                for (item) |element| if (try anyChild(info.child, element, context, floor)) return true;
                return false;
            },
            else => return false,
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (try anyChild(Field, @field(item, name), context, floor)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Matches any binding of `name` a nested scope could introduce.
const DeclaresName = struct {
    name: []const u8,
    floor: usize,

    fn matches(self: @This(), node: *const Node) bool {
        return switch (node.*) {
            .var_decl => |declaration| std.mem.eql(u8, declaration.name, self.name),
            .destructure_decl => |declaration| patternBindsName(declaration.pattern, self.name, self.floor) catch true,
            .func_decl => |function| std.mem.eql(u8, function.name, self.name),
            .function => |function| std.mem.eql(u8, function.name, self.name),
            .class_expr => |class| std.mem.eql(u8, class.name, self.name),
            .try_stmt => |statement| if (statement.catch_param) |param| patternBindsName(param, self.name, self.floor) catch true else false,
            .for_in => |statement| statement.decl_kind != null and (patternBindsName(statement.target, self.name, self.floor) catch true),
            else => false,
        };
    }
};

/// Matches any write to `name`, or any pattern that could write it.
const AssignsName = struct {
    name: []const u8,
    floor: usize,

    fn isName(self: @This(), target: *const Node) bool {
        return target.* == .identifier and std.mem.eql(u8, target.identifier, self.name);
    }

    fn matches(self: @This(), node: *const Node) bool {
        return switch (node.*) {
            .assign => |assignment| self.isName(assignment.target),
            .op_assign => |assignment| self.isName(assignment.target),
            .logical_assign => |assignment| self.isName(assignment.target),
            .update => |update| self.isName(update.target),
            .obj_pattern, .arr_pattern => patternBindsName(node, self.name, self.floor) catch true,
            .for_in => |statement| statement.decl_kind == null and self.isName(statement.target),
            else => false,
        };
    }
};

/// Matches a destructuring pattern that could write `name`. Destructuring
/// assignment resolves its targets as References, which scratch slots do not
/// model, so such a binding keeps its Environment Record.
const PatternWritesName = struct {
    name: []const u8,
    floor: usize,

    fn matches(self: @This(), node: *const Node) bool {
        return switch (node.*) {
            .obj_pattern, .arr_pattern => patternBindsName(node, self.name, self.floor) catch true,
            else => false,
        };
    }
};

/// Matches what can reach a binding by name at run time: direct eval (any
/// `eval` reference, conservatively) and `with`.
const DynamicScope = struct {
    fn matches(_: @This(), node: *const Node) bool {
        return switch (node.*) {
            .identifier => |name| std.mem.eql(u8, name, "eval"),
            .with_stmt => true,
            else => false,
        };
    }
};

/// The simple `let`/`const` names `node` declares, or null when it declares
/// anything a scratch slot cannot hold (a pattern, `using`, a function or
/// class declaration).
fn simpleLexicalNames(arena: std.mem.Allocator, node: *const Node, names: *std.ArrayListUnmanaged(*const Node)) CompileError!bool {
    switch (node.*) {
        .var_decl => |declaration| {
            if (declaration.kind == .@"var") return true;
            if (declaration.dispose != 0) return false;
            if (declaration.init) |init| if (init.* == .class_expr) return false;
            try names.append(arena, node);
            return true;
        },
        .decl_group => |declarations| {
            for (declarations) |declaration| if (!try simpleLexicalNames(arena, declaration, names)) return false;
            return true;
        },
        .destructure_decl => |declaration| return declaration.kind == .@"var",
        .func_decl, .class_expr => return false,
        else => return true,
    }
}

/// Program code has no frame, so its block-scoped bindings live in a fresh
/// Environment Record per block entry (per iteration in a loop), resolved by
/// name. The `let`/`const` declarations of `region` (a block's statements, or
/// a classic for head followed by its test, update and body) may instead
/// live in activation scratch slots when nothing can observe the difference:
/// no closure references them, no direct eval or `with` can reach them by
/// name, no read can precede their initialization (no reference appears
/// before the declaring statement, or in any initializer of its own
/// declaration list), a `const` is never written, and no nested scope reuses
/// their names, so no other binding can shadow them. Returns the declaring
/// nodes, or null when the region keeps its Environment Records.
const ScratchCandidate = struct {
    declaring: *const Node,
    is_const: bool,
    seen_decl: bool = false,
};

fn patternTouchesCandidate(
    pattern: *const Node,
    candidates: *const SecureStringMapUnmanaged(ScratchCandidate),
    floor: usize,
) error{StackExhausted}!bool {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    return switch (pattern.*) {
        .identifier => |id| candidates.get(id) != null,
        .obj_pattern => |op| blk: {
            for (op.props) |p| if (try patternTouchesCandidate(p.target, candidates, floor)) break :blk true;
            if (op.rest) |r| if (try patternTouchesCandidate(r, candidates, floor)) break :blk true;
            break :blk false;
        },
        .arr_pattern => |ap| blk: {
            for (ap.elems) |e| if (e.target) |t| if (try patternTouchesCandidate(t, candidates, floor)) break :blk true;
            if (ap.rest) |r| if (try patternTouchesCandidate(r, candidates, floor)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn scanProgramScratchNode(
    start: *const Node,
    candidates: *const SecureStringMapUnmanaged(ScratchCandidate),
    in_fn: bool,
    in_init: bool,
    active_declaring: ?*const Node,
    floor: usize,
) error{StackExhausted}!bool {
    var node = start;
    while (true) {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        switch (node.*) {
            .with_stmt => return true,
            .identifier => |id| {
                if (std.mem.eql(u8, id, "eval")) return true;
                if (candidates.get(id)) |cand| {
                    if (in_fn or in_init or !cand.seen_decl) return true;
                }
                return false;
            },
            .var_decl => |d| {
                if (node != active_declaring and candidates.get(d.name) != null) return true;
                if (d.init) |init_node| {
                    const next_in_init = in_init or (node == active_declaring);
                    return scanProgramScratchNode(init_node, candidates, in_fn, next_in_init, null, floor);
                }
                return false;
            },
            .destructure_decl => |d| {
                if (try patternTouchesCandidate(d.pattern, candidates, floor)) return true;
                if (try scanProgramScratchNode(d.pattern, candidates, in_fn, in_init, null, floor)) return true;
                return scanProgramScratchNode(d.init, candidates, in_fn, in_init, null, floor);
            },
            .func_decl => |f| {
                if (candidates.get(f.name) != null) return true;
                for (f.params) |p| {
                    if (p.pattern) |pat| if (try scanProgramScratchNode(pat, candidates, true, in_init, null, floor)) return true;
                    if (p.default) |def| if (try scanProgramScratchNode(def, candidates, true, in_init, null, floor)) return true;
                }
                return scanProgramScratchNode(f.body, candidates, true, in_init, null, floor);
            },
            .function => |f| {
                if (candidates.get(f.name) != null) return true;
                for (f.params) |p| {
                    if (p.pattern) |pat| if (try scanProgramScratchNode(pat, candidates, true, in_init, null, floor)) return true;
                    if (p.default) |def| if (try scanProgramScratchNode(def, candidates, true, in_init, null, floor)) return true;
                }
                return scanProgramScratchNode(f.body, candidates, true, in_init, null, floor);
            },
            .class_expr => |c| {
                if (candidates.get(c.name) != null) return true;
                if (c.superclass) |sup| if (try scanProgramScratchNode(sup, candidates, in_fn, in_init, null, floor)) return true;
                for (c.members) |m| {
                    if (m.key_expr) |ke| if (try scanProgramScratchNode(ke, candidates, in_fn, in_init, null, floor)) return true;
                    if (m.func) |fn_node| if (try scanProgramScratchNode(fn_node, candidates, true, in_init, null, floor)) return true;
                    if (m.field_init) |fi| if (try scanProgramScratchNode(fi, candidates, true, in_init, null, floor)) return true;
                    if (m.static_block) |sb| if (try scanProgramScratchNode(sb, candidates, true, in_init, null, floor)) return true;
                }
                return false;
            },
            .assign => |a| {
                if (a.target.* == .identifier) {
                    if (candidates.get(a.target.identifier)) |cand| {
                        if (cand.is_const) return true;
                    }
                }
                if (try scanProgramScratchNode(a.target, candidates, in_fn, in_init, null, floor)) return true;
                node = a.value;
                continue;
            },
            .op_assign => |a| {
                if (a.target.* == .identifier) {
                    if (candidates.get(a.target.identifier)) |cand| {
                        if (cand.is_const) return true;
                    }
                }
                if (try scanProgramScratchNode(a.target, candidates, in_fn, in_init, null, floor)) return true;
                node = a.value;
                continue;
            },
            .logical_assign => |a| {
                if (a.target.* == .identifier) {
                    if (candidates.get(a.target.identifier)) |cand| {
                        if (cand.is_const) return true;
                    }
                }
                if (try scanProgramScratchNode(a.target, candidates, in_fn, in_init, null, floor)) return true;
                node = a.value;
                continue;
            },
            .update => |u| {
                if (u.target.* == .identifier) {
                    if (candidates.get(u.target.identifier)) |cand| {
                        if (cand.is_const) return true;
                    }
                }
                node = u.target;
                continue;
            },
            .obj_pattern, .arr_pattern => {
                if (try patternTouchesCandidate(node, candidates, floor)) return true;
                return scanProgramScratchChildren(node, candidates, in_fn, in_init, floor);
            },
            .try_stmt => |t| {
                if (t.catch_param) |param| {
                    if (try patternTouchesCandidate(param, candidates, floor)) return true;
                }
                return scanProgramScratchChildren(node, candidates, in_fn, in_init, floor);
            },
            .for_in => |f| {
                if (f.decl_kind != null) {
                    if (try patternTouchesCandidate(f.target, candidates, floor)) return true;
                } else if (f.target.* == .identifier) {
                    if (candidates.get(f.target.identifier)) |cand| {
                        if (cand.is_const) return true;
                    }
                }
                return scanProgramScratchChildren(node, candidates, in_fn, in_init, floor);
            },
            .binary => |b| {
                if (try scanProgramScratchNode(b.right, candidates, in_fn, in_init, null, floor)) return true;
                node = b.left;
                continue;
            },
            .logical => |l| {
                if (try scanProgramScratchNode(l.right, candidates, in_fn, in_init, null, floor)) return true;
                node = l.left;
                continue;
            },
            .sequence => |s| {
                if (try scanProgramScratchNode(s.second, candidates, in_fn, in_init, null, floor)) return true;
                node = s.first;
                continue;
            },
            else => return scanProgramScratchChildren(node, candidates, in_fn, in_init, floor),
        }
    }
}

fn scanProgramScratchChildren(
    node: *const Node,
    candidates: *const SecureStringMapUnmanaged(ScratchCandidate),
    in_fn: bool,
    in_init: bool,
    floor: usize,
) error{StackExhausted}!bool {
    switch (node.*) {
        inline else => |payload| return scanProgramScratchChild(@TypeOf(payload), payload, candidates, in_fn, in_init, floor),
    }
}

fn scanProgramScratchChild(
    comptime T: type,
    item: T,
    candidates: *const SecureStringMapUnmanaged(ScratchCandidate),
    in_fn: bool,
    in_init: bool,
    floor: usize,
) error{StackExhausted}!bool {
    switch (@typeInfo(T)) {
        .optional => |info| return if (item) |present| scanProgramScratchChild(info.child, present, candidates, in_fn, in_init, floor) else false,
        .pointer => |info| switch (info.size) {
            .one => {
                if (info.child == Node) return scanProgramScratchNode(item, candidates, in_fn, in_init, null, floor);
                if (comptime isBoxedAstPayload(info.child)) return scanProgramScratchChild(info.child, item.*, candidates, in_fn, in_init, floor);
                return false;
            },
            .slice => {
                if (info.child == u8) return false;
                for (item) |element| if (try scanProgramScratchChild(info.child, element, candidates, in_fn, in_init, floor)) return true;
                return false;
            },
            else => return false,
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (try scanProgramScratchChild(Field, @field(item, name), candidates, in_fn, in_init, floor)) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn programScratchNames(
    arena: std.mem.Allocator,
    declarations: []const *Node,
    region: []const ?*const Node,
    floor: usize,
) CompileError!?[]const *const Node {
    var names: std.ArrayListUnmanaged(*const Node) = .empty;
    for (declarations) |declaration| if (!try simpleLexicalNames(arena, declaration, &names)) return null;
    if (names.items.len == 0) return null;

    var hash_state: CompileHashState = .{};
    var candidates: SecureStringMapUnmanaged(ScratchCandidate) = .{ .state = &hash_state };
    for (names.items) |declaring| {
        const decl = declaring.var_decl;
        const gop = try candidates.getOrPut(arena, decl.name);
        if (gop.found_existing) return null; // duplicate lexical name
        gop.value_ptr.* = .{
            .declaring = declaring,
            .is_const = decl.kind == .@"const",
        };
    }

    for (region) |maybe| {
        const node = maybe orelse continue;
        switch (node.*) {
            .var_decl => |d| {
                if (candidates.getPtr(d.name)) |cand| {
                    if (cand.declaring == node) {
                        if (d.init) |init_node| {
                            if (try scanProgramScratchNode(init_node, &candidates, false, true, null, floor)) return null;
                        }
                        cand.seen_decl = true;
                        continue;
                    }
                }
                if (try scanProgramScratchNode(node, &candidates, false, false, null, floor)) return null;
            },
            .decl_group => |group| {
                for (group) |item| {
                    if (item.* == .var_decl) {
                        if (candidates.getPtr(item.var_decl.name)) |cand| {
                            if (cand.declaring == item) {
                                if (item.var_decl.init) |init_node| {
                                    if (try scanProgramScratchNode(init_node, &candidates, false, true, null, floor)) return null;
                                }
                                cand.seen_decl = true;
                                continue;
                            }
                        }
                    }
                    if (try scanProgramScratchNode(item, &candidates, false, false, null, floor)) return null;
                }
            },
            else => {
                if (try scanProgramScratchNode(node, &candidates, false, false, null, floor)) return null;
            },
        }
    }
    return names.items;
}

/// Whether the declaration list `node` binds `redeclares.name` anywhere but
/// in `declaring` itself.
fn listRedeclares(node: *const Node, declaring: *const Node, redeclares: DeclaresName, floor: usize) error{StackExhausted}!bool {
    switch (node.*) {
        .decl_group => |declarations| {
            for (declarations) |declaration| if (try listRedeclares(declaration, declaring, redeclares, floor)) return true;
            return false;
        },
        .var_decl => |declaration| {
            if (node != declaring and std.mem.eql(u8, declaration.name, redeclares.name)) return true;
            return if (declaration.init) |init| try anyNode(init, redeclares, floor) else false;
        },
        else => return anyNode(node, redeclares, floor),
    }
}

/// Whether `node` is `target` or a declaration list holding it.
fn declaresNode(node: *const Node, target: *const Node, floor: usize) error{StackExhausted}!bool {
    if (node == target) return true;
    return switch (node.*) {
        .decl_group => |declarations| for (declarations) |declaration| {
            if (try declaresNode(declaration, target, floor)) break true;
        } else false,
        else => false,
    };
}

const Resolved = union(enum) {
    local: SlotBinding, // slot in the current frame
    upval: struct { depth: u32, environment_depth: u32, binding: SlotBinding }, // an enclosing function's frame
    environment: SlotBinding, // statically known declarative Environment binding
    /// A program block binding kept in an activation scratch slot (see
    /// `programScratchNames`). Only program chunks have scratch slots.
    scratch: u32,
    global, // by name, against the Environment
};

const FunctionBindingPhase = enum {
    body,
    parameters,
};

/// The compiled form of one function node, shared by every function object
/// created from that node (#1140).
///
/// Compiling a function needs nothing but its node, so two closures over the
/// same node have identical code. Before this record existed each closure
/// compiled its own copy into the execution arena, which is released only
/// when the Context is destroyed: a class evaluated in a loop, or a generator
/// created per request, grew the arena by a whole chunk each time.
///
/// A node's `shared_code` slot counts how often it became a function object:
///
///     0          never
///     1          once; that function owns the only copy of its code
///     2          more than once, and no shared code published yet
///     otherwise  the address of the node's `SharedFunctionCode`
///
/// Code is shared from the second function on, not the first, so a node that
/// runs once (a script's top level, the body of an `eval`) never pins
/// anything: its constants die with its one function, exactly as before.
/// A rejection is recorded as well as a chunk, because a body the compiler
/// refuses consumes arena on every attempt too.
pub const SharedFunctionCode = union(enum) {
    plain: Compiler.PlainFunctionAdmission,
    generator: Compiler.GeneratorAdmission,
    async_function: Compiler.AsyncAdmission,

    const instantiated_once: usize = 1;
    const instantiated_repeatedly: usize = 2;

    comptime {
        // The two counter states must not be mistaken for an address.
        std.debug.assert(@alignOf(SharedFunctionCode) > instantiated_repeatedly);
    }

    /// Record that `fnode` is becoming a function object.
    pub fn noteInstantiation(fnode: *const ast.FunctionNode) void {
        if (fnode.shared_code.replace(0, instantiated_once)) return;
        // A lost race means another thread advanced the slot; either way the
        // node has now been instantiated more than once.
        _ = fnode.shared_code.replace(instantiated_once, instantiated_repeatedly);
    }

    /// The code every function object of `fnode` shares, once published.
    pub fn of(fnode: *const ast.FunctionNode) ?*const SharedFunctionCode {
        const raw = fnode.shared_code.load();
        if (raw <= instantiated_repeatedly) return null;
        return @ptrFromInt(raw);
    }

    /// Whether `fnode` has been instantiated more than once and still has no
    /// shared code, which is when a fresh compilation is worth publishing.
    pub fn wanted(fnode: *const ast.FunctionNode) bool {
        return fnode.shared_code.load() == instantiated_repeatedly;
    }

    /// Make `code` the node's shared code. False when another thread
    /// published first; the caller's copy then stays private to its function.
    pub fn publish(fnode: *const ast.FunctionNode, code: *const SharedFunctionCode) bool {
        return fnode.shared_code.replace(instantiated_repeatedly, @intFromPtr(code));
    }

    pub fn chunk(self: *const SharedFunctionCode) ?*Chunk {
        return switch (self.*) {
            .plain => |admission| switch (admission) {
                .compiled => |code| code.chunk,
                .rejected => null,
            },
            inline .generator, .async_function => |admission| switch (admission) {
                .compiled => |compiled| compiled,
                .rejected => null,
            },
        };
    }
};

/// The shared code a precise-heap Context keeps alive.
///
/// A chunk's constants are managed values. While a function object holds the
/// chunk, tracing that function reaches them; shared code must also survive
/// the moments when no function of its node exists, because the node's slot
/// still hands it to the next one. The collector therefore treats every
/// record listed here as a root (`gc.traceRealmRoots`, `relocateContextRoots`).
///
/// Mutators append under the Context's `realm_lock`, which the tracer holds
/// while it reads the list; relocation runs with every mutator stopped.
pub const SharedFunctionCodeRegistry = struct {
    entries: std.ArrayListUnmanaged(*const SharedFunctionCode) = .empty,
    /// Set, permanently, once this Context shares its heap with another
    /// Context. A function of one such Context can be instantiated by the
    /// interpreter of another, whose arena may be released first; code
    /// published from there would leave the node pointing at freed memory.
    /// Records published earlier stay valid: they were compiled while every
    /// node this Context could reach was its own.
    closed: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *SharedFunctionCodeRegistry, gpa: std.mem.Allocator) void {
        self.entries.deinit(gpa);
    }

    pub fn close(self: *SharedFunctionCodeRegistry) void {
        self.closed.store(true, .release);
    }
};

pub const Compiler = struct {
    arena: std.mem.Allocator,
    chunk: *Chunk,
    mode: Mode,
    hash_state: *CompileHashState,
    /// The stack address below which compilation and its pre-scans stop
    /// recursing (#937). Read once when compilation begins and inherited by
    /// every nested function compiler, generators and async functions
    /// included: where stack bounds are unknown the floor is measured from the
    /// frame that reads it, so re-reading it deeper would grant a fresh
    /// allowance at each nesting level.
    stack_floor: usize,
    scope: ?*FnScope = null,
    environment_function_body: ?*const Node = null,
    environment_annex_b: SecureIdentityMapUnmanaged(u32) = .{},
    /// Parameter initializers resolve only through the outer parameter record;
    /// ordinary body code resolves body vars first and then parameters.
    function_binding_phase: FunctionBindingPhase = .body,
    loops: std.ArrayListUnmanaged(*Loop) = .empty,
    /// True while lowering a generator body, so `yield` may emit `gen_yield`.
    in_generator: bool = false,
    /// True while lowering an async function body, so `await` may suspend (it
    /// reuses `gen_yield`; the async driver resumes it on promise settlement).
    in_async: bool = false,
    /// Counter for synthesized activation-temp names (destructuring, `yield*`,
    /// and resolved references that must survive recursion or suspension).
    tmp_counter: u32 = 0,
    /// >0 while compiling inside a `try` that has a `finally`. A `return`/`break`/
    /// `continue` crossing it is lowered as `abrupt_*` so the finally still runs.
    finally_depth: u32 = 0,
    /// Number of `push_handler`s emitted minus `pop_handler`s along the
    /// current lexical path — the runtime handler-stack depth at this point of
    /// straight-line code. A catch or finally body runs with its own try's
    /// handler already popped, which the structured emission mirrors.
    handler_depth: u32 = 0,
    /// `active_finally` captured at each live `emitPushHandler` (parallel to
    /// `handler_depth`). When an abrupt break/continue pops `to_pop > 0`
    /// handlers, unwinding shrinks `exec.stack` to the outermost popped
    /// handler's `stack_depth`, leaving `handler_active_finally[loop.handler_depth] - loop.active_finally`
    /// enclosing finally records on the stack to drop once unwinding finishes.
    handler_active_finally: std.ArrayListUnmanaged(u32) = .empty,
    has_abrupt_jump: bool = false,
    /// How many Environment Records above the current one a `using`
    /// declaration registers its resource in. Zero everywhere except while a
    /// `for` head runs under a captured lexical head environment, whose record
    /// the per-iteration copies replace: the resource must live in the loop's
    /// own scope beneath it (ForStatement's loopEnv), which is disposed once
    /// when the loop completes.
    disposable_register_depth: u32 = 0,
    /// How many `finally` BLOCKS we are currently compiling the body of (nested).
    /// A `return` in a finally body does not cross THAT finally (it is already
    /// running), only enclosing ones — so a return is a tail-call candidate when
    /// `finally_depth == active_finally` (every counted finally is one we are
    /// inside the body of, none pending). Kept separate from `finally_depth` so
    /// break/continue abrupt-vs-plain accounting (which compares against a loop's
    /// captured `finally_depth`) is unaffected.
    active_finally: u32 = 0,
    /// Number of runtime declarative/with environments emitted above this
    /// activation's entry environment.
    environment_depth: u32 = 0,
    /// Number of Object Environment Records among `environment_depth`.
    /// Nested function scopes retain the parent contribution separately.
    with_depth: u32 = 0,
    /// The single classification for the repeated loop body currently being
    /// lowered. Nested blocks reuse its exact captured-name and catch-pattern
    /// results instead of walking the root once per lexical declaration.
    repeated_body_captures: ?*const RepeatedBodyCaptures = null,
    /// Scope maps survive lexical pop in the compiler arena. These records
    /// classify capture edges without another recursive AST walk.
    capture_scopes: std.ArrayListUnmanaged(CaptureScope) = .empty,
    active_capture_scopes: std.ArrayListUnmanaged(usize) = .empty,
    /// >0 while compiling the body of a `try` whose catch handler is still live on
    /// the VM handler stack (the no-finally case). A call in tail position there
    /// must NOT be a tail call: the handler has to survive the call so a throw from
    /// the callee is caught, but the tail-pop would discard it. Suppresses TCO in
    /// compileTailExpr. (The finally case keeps the handler live via abrupt_return.)
    try_depth: u32 = 0,
    /// True while compiling a STRICT function body. Proper tail calls
    /// (PrepareForTailCall) are a strict-mode-only guarantee, so compileTailExpr
    /// only reuses the frame when this is set. A sloppy tail call must grow the
    /// stack like any call and eventually throw RangeError (matching the
    /// tree-walker) rather than looping forever on `function f(){ return f(); }`.
    is_strict: bool = false,
    /// Class instance initializer expressions are compiled into a constructor
    /// prefix with environment-only name resolution and lexical field semantics.
    in_field_initializer: bool = false,
    /// Derived-constructor activation context. Lexical arrows inherit the
    /// initializer slice so `() => super()` runs the enclosing class elements.
    is_derived_constructor: bool = false,
    is_default_constructor: bool = false,
    derived_instance_initializers: []const *ast.Node = &.{},
    /// Emit per-statement VM checkpoints for debugger-enabled suspendable code.
    debug_checkpoints: bool = false,
    /// Highest #706 scratch slot handed out by this compiler. Program chunks
    /// publish it on their Chunk so each execution allocates an Exec-owned,
    /// GC-rooted scratch array of exactly that size.
    scratch_count: u32 = 0,
    /// Non-null when nested function bodies compile on their first call (see
    /// `LazyFunction`). Set for script evaluation and for the functions an
    /// interpreter defines; direct compiler callers keep eager templates.
    lazy_program: ?*LazyProgram = null,
    /// Program block bindings currently in scope that live in scratch slots,
    /// innermost last. A name maps to at most one entry: eligibility rules
    /// out any nested redeclaration, so nothing can shadow one of these.
    program_scratch: std.ArrayListUnmanaged(ScratchBinding) = .empty,

    /// Compile a whole program into a fresh chunk. The chunk ends with `halt`;
    /// the VM returns its completion accumulator. Program scope is null, so all
    /// top-level bindings are globals.
    pub const ProgramRejection = enum {
        invalid_root,
        unsupported_lowering,
    };

    pub const ProgramAdmission = union(enum) {
        compiled: *Chunk,
        rejected: ProgramRejection,
    };

    pub fn admitProgram(arena: std.mem.Allocator, program: *Node) error{ OutOfMemory, StackExhausted }!ProgramAdmission {
        return admitProgramWith(arena, program, false);
    }

    /// `admitProgram` with plain nested functions compiled on first call.
    pub fn admitProgramLazy(arena: std.mem.Allocator, program: *Node) error{ OutOfMemory, StackExhausted }!ProgramAdmission {
        return admitProgramWith(arena, program, true);
    }

    /// Runs after each string constant a compile makes.
    pub var testing_after_constant: ?*const fn () void = null;

    fn addStringConst(self: *Compiler, text: []const u8) std.mem.Allocator.Error!u32 {
        const constant = try Value.strAlloc(self.arena, text);
        if (self.hash_state.constants) |roots| try roots.append(constant);
        const index = try self.chunk.addConst(constant);
        if (@import("builtin").is_test) if (testing_after_constant) |step| step();
        return index;
    }

    fn admitProgramWith(arena: std.mem.Allocator, program: *Node, lazy_functions: bool) error{ OutOfMemory, StackExhausted }!ProgramAdmission {
        var rejection: ?ProgramRejection = null;
        const chunk = compileProgramInner(arena, program, &rejection, lazy_functions) catch |err| switch (err) {
            error.Unsupported => return .{ .rejected = rejection orelse .unsupported_lowering },
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        return .{ .compiled = chunk };
    }

    pub fn compileProgram(arena: std.mem.Allocator, program: *Node) CompileError!*Chunk {
        return switch (try admitProgram(arena, program)) {
            .compiled => |chunk| chunk,
            .rejected => error.Unsupported,
        };
    }

    fn programIsStrict(statements: []*Node) bool {
        for (statements) |statement| {
            if (statement.* != .expr_stmt or statement.expr_stmt.* != .directive) return false;
            if (statement.expr_stmt.directive.is_use_strict) return true;
        }
        return false;
    }

    fn compileProgramInner(arena: std.mem.Allocator, program: *Node, rejection: *?ProgramRejection, lazy_functions: bool) CompileError!*Chunk {
        const chunk = try arena.create(Chunk);
        chunk.* = Chunk.initDraft(arena);
        errdefer chunk.discard();
        // Deferred function bodies compile after this call returns, against
        // the scopes and keyed maps built here: keep the hash state with them.
        const hash_state = try arena.create(CompileHashState);
        hash_state.* = .{};
        var roots: ConstantRoots = undefined;
        roots.enter(arena, hash_state);
        defer roots.leave();
        // Keep latent source-node checkpoints in every chunk. With no debugger
        // hook the VM performs no checkpoint work; retaining the metadata lets a
        // later attachment inspect already-compiled functions without rebuilding
        // their frame/upvalue layout.
        const lazy_program: ?*LazyProgram = if (lazy_functions) try LazyProgram.create(arena, hash_state) else null;
        var c = Compiler{ .arena = arena, .chunk = chunk, .mode = .program, .hash_state = hash_state, .stack_floor = stack_scan.nestingStackFloor(), .debug_checkpoints = true, .lazy_program = lazy_program };
        if (program.* != .program) {
            rejection.* = .invalid_root;
            return error.Unsupported;
        }
        // The parser's program-level strict flag is represented by the leading
        // Directive Prologue in this AST. Carry it into effectful bytecodes so
        // strict DeletePropertyOrThrow behavior does not depend on the caller's
        // mutable interpreter mode.
        c.is_strict = programIsStrict(program.program);
        try c.planEnvironmentDeclarations(program.program, &.{}, false);
        try c.compileEnvironmentBody(program.program);
        _ = try chunk.emit(.halt, 0);
        chunk.scratch_count = c.scratch_count;
        if (c.has_abrupt_jump and chunk.code.items.len >= (1 << 20)) return error.Unsupported;
        try chunk.finalize();
        return chunk;
    }

    /// Compile a `function*` body into its own chunk, run by the suspendable VM
    /// (`vm.genNext`). Unlike `compileFunction`, this uses **env-mode** (no frame
    /// scope): the body's parameters, locals, and free variables all resolve by
    /// name against the generator's `Environment`, bound at call time. That keeps
    /// a generator interoperable with the tree-walked code around it (shared
    /// environment) and lets `yield` suspend mid-expression by snapshotting the
    /// operand stack. Returns `error.Unsupported` for bodies (or parameter forms)
    /// outside the VM's lowered subset, so the generator is reported unsupported
    /// rather than run incorrectly.
    pub const GeneratorRejection = enum {
        expression_body,
        unsupported_lowering,
    };

    pub const GeneratorAdmission = union(enum) {
        compiled: *Chunk,
        rejected: GeneratorRejection,
    };

    pub fn admitGenerator(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool) error{ OutOfMemory, StackExhausted }!GeneratorAdmission {
        var hash_state: CompileHashState = .{};
        return admitGeneratorWith(arena, fnode, debug_checkpoints, &hash_state, null);
    }

    /// `admitGenerator`, with the functions in the body left to compile on their
    /// first call. They need the syntax tree and `arena` until then.
    pub fn admitGeneratorLazy(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool) error{ OutOfMemory, StackExhausted }!GeneratorAdmission {
        const lazy_program = try LazyProgram.createWithHashState(arena);
        return admitGeneratorWith(arena, fnode, debug_checkpoints, lazy_program.hash_state, lazy_program);
    }

    fn admitGeneratorWith(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool, hash_state: *CompileHashState, lazy_program: ?*LazyProgram) error{ OutOfMemory, StackExhausted }!GeneratorAdmission {
        var rejection: ?GeneratorRejection = null;
        var roots: ConstantRoots = undefined;
        roots.enter(arena, hash_state);
        defer roots.leave();
        const chunk = compileGeneratorInner(arena, fnode, debug_checkpoints, hash_state, stack_scan.nestingStackFloor(), &rejection, lazy_program) catch |err| switch (err) {
            error.Unsupported => return .{ .rejected = rejection orelse .unsupported_lowering },
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        return .{ .compiled = chunk };
    }

    pub fn compileGenerator(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool) CompileError!*Chunk {
        return switch (try admitGenerator(arena, fnode, debug_checkpoints)) {
            .compiled => |chunk| chunk,
            .rejected => error.Unsupported,
        };
    }

    fn compileGeneratorInner(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool, hash_state: *CompileHashState, stack_floor: usize, rejection: *?GeneratorRejection, lazy_program: ?*LazyProgram) CompileError!*Chunk {
        // Parameters (including default/rest/destructuring) are bound at runtime
        // by `makeGenerator` into the generator's environment — env-mode name
        // resolution means the body's references resolve there — so the param
        // shape never blocks compilation; only the body must lower.
        if (fnode.is_expr_body) {
            rejection.* = .expression_body;
            return error.Unsupported; // generators always have a block body
        }
        const chunk = try arena.create(Chunk);
        chunk.* = Chunk.initDraft(arena);
        errdefer chunk.discard();
        // An async generator body may also `await` (in_async enables await_op).
        var c = Compiler{ .arena = arena, .chunk = chunk, .mode = .function, .hash_state = hash_state, .stack_floor = stack_floor, .scope = null, .in_generator = true, .in_async = fnode.is_async, .is_strict = fnode.is_strict, .debug_checkpoints = debug_checkpoints, .lazy_program = lazy_program };
        c.environment_function_body = fnode.body;
        try c.planEnvironmentDeclarations(fnode.body.block, fnode.params, !fnode.is_arrow);
        try c.compileStmt(fnode.body); // body is a block
        _ = try chunk.emit(.ret_undef, 0);
        if (c.has_abrupt_jump and chunk.code.items.len >= (1 << 20)) return error.Unsupported;
        try chunk.finalize();
        return chunk;
    }

    /// Compile a plain `async function` body for the suspendable VM (env-mode,
    /// like a generator). `await` lowers to a suspend (`gen_yield`); the async
    /// driver promisifies the suspended value, resumes on settlement, and
    /// settles the function's result promise on completion.
    pub const AsyncRejection = enum {
        async_generator,
        unsupported_lowering,
    };

    pub const AsyncAdmission = union(enum) {
        compiled: *Chunk,
        rejected: AsyncRejection,
    };

    pub fn admitAsync(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool) error{ OutOfMemory, StackExhausted }!AsyncAdmission {
        var hash_state: CompileHashState = .{};
        return admitAsyncWith(arena, fnode, debug_checkpoints, &hash_state, null);
    }

    /// `admitAsync`, with the functions in the body left to compile on their
    /// first call. They need the syntax tree and `arena` until then.
    pub fn admitAsyncLazy(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool) error{ OutOfMemory, StackExhausted }!AsyncAdmission {
        const lazy_program = try LazyProgram.createWithHashState(arena);
        return admitAsyncWith(arena, fnode, debug_checkpoints, lazy_program.hash_state, lazy_program);
    }

    fn admitAsyncWith(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool, hash_state: *CompileHashState, lazy_program: ?*LazyProgram) error{ OutOfMemory, StackExhausted }!AsyncAdmission {
        var rejection: ?AsyncRejection = null;
        var roots: ConstantRoots = undefined;
        roots.enter(arena, hash_state);
        defer roots.leave();
        const chunk = compileAsyncInner(arena, fnode, debug_checkpoints, hash_state, stack_scan.nestingStackFloor(), &rejection, lazy_program) catch |err| switch (err) {
            error.Unsupported => return .{ .rejected = rejection orelse .unsupported_lowering },
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        return .{ .compiled = chunk };
    }

    pub fn compileAsync(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool) CompileError!*Chunk {
        return switch (try admitAsync(arena, fnode, debug_checkpoints)) {
            .compiled => |chunk| chunk,
            .rejected => error.Unsupported,
        };
    }

    fn compileAsyncInner(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, debug_checkpoints: bool, hash_state: *CompileHashState, stack_floor: usize, rejection: *?AsyncRejection, lazy_program: ?*LazyProgram) CompileError!*Chunk {
        if (fnode.is_generator) {
            rejection.* = .async_generator;
            return error.Unsupported; // async generators not lowered yet
        }
        const chunk = try arena.create(Chunk);
        chunk.* = Chunk.initDraft(arena);
        errdefer chunk.discard();
        var c = Compiler{ .arena = arena, .chunk = chunk, .mode = .function, .hash_state = hash_state, .stack_floor = stack_floor, .scope = null, .in_async = true, .is_strict = fnode.is_strict, .debug_checkpoints = debug_checkpoints, .lazy_program = lazy_program };
        if (fnode.is_expr_body) {
            try c.compileExpr(fnode.body);
            _ = try chunk.emit(.ret, 0);
        } else {
            c.environment_function_body = fnode.body;
            try c.planEnvironmentDeclarations(fnode.body.block, fnode.params, !fnode.is_arrow);
            try c.compileStmt(fnode.body);
            _ = try chunk.emit(.ret_undef, 0);
        }
        if (c.has_abrupt_jump and chunk.code.items.len >= (1 << 20)) return error.Unsupported;
        try chunk.finalize();
        return chunk;
    }

    const ShadowBind = struct { count: u32 = 0, lexical: bool = false };

    fn shadowAdd(arena: std.mem.Allocator, m: *SecureStringMapUnmanaged(ShadowBind), name: []const u8, lexical: bool) CompileError!void {
        if (name.len == 0) return;
        const gop = try m.getOrPut(arena, name);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.count += 1;
        if (lexical) gop.value_ptr.lexical = true;
    }

    fn shadowScanPattern(arena: std.mem.Allocator, m: *SecureStringMapUnmanaged(ShadowBind), pattern: *Node, lexical: bool, floor: usize) CompileError!void {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        switch (pattern.*) {
            .identifier => |name| try shadowAdd(arena, m, name, lexical),
            .obj_pattern => |p| {
                for (p.props) |prop| try shadowScanPattern(arena, m, prop.target, lexical, floor);
                if (p.rest) |rest| try shadowScanPattern(arena, m, rest, lexical, floor);
            },
            .arr_pattern => |p| {
                for (p.elems) |elem| if (elem.target) |t| try shadowScanPattern(arena, m, t, lexical, floor);
                if (p.rest) |rest| try shadowScanPattern(arena, m, rest, lexical, floor);
            },
            else => {},
        }
    }

    fn shadowScanStmt(arena: std.mem.Allocator, m: *SecureStringMapUnmanaged(ShadowBind), node: *Node, floor: usize) CompileError!void {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        switch (node.*) {
            .var_decl => |d| try shadowAdd(arena, m, d.name, d.kind != .@"var"),
            .destructure_decl => |d| try shadowScanPattern(arena, m, d.pattern, d.kind != .@"var", floor),
            .func_decl => |f| try shadowAdd(arena, m, f.name, false), // nested fn has its own scope; don't descend
            .block => |stmts| for (stmts) |s| try shadowScanStmt(arena, m, s, floor),
            .decl_group => |stmts| for (stmts) |s| try shadowScanStmt(arena, m, s, floor),
            .if_stmt => |s| {
                try shadowScanStmt(arena, m, s.consequent, floor);
                if (s.alternate) |a| try shadowScanStmt(arena, m, a, floor);
            },
            .while_stmt => |s| try shadowScanStmt(arena, m, s.body, floor),
            .do_while_stmt => |s| try shadowScanStmt(arena, m, s.body, floor),
            .for_stmt => |f| {
                if (f.init) |i| try shadowScanStmt(arena, m, i, floor);
                try shadowScanStmt(arena, m, f.body, floor);
            },
            .for_in => |f| {
                if (f.decl_kind) |k| try shadowScanPattern(arena, m, f.target, k != .@"var", floor);
                try shadowScanStmt(arena, m, f.body, floor);
            },
            .switch_stmt => |s| for (s.cases) |c| for (c.body) |st| try shadowScanStmt(arena, m, st, floor),
            .labeled_stmt => |s| try shadowScanStmt(arena, m, s.body, floor),
            .try_stmt => |t| {
                try shadowScanStmt(arena, m, t.block, floor);
                if (t.catch_param) |p| try shadowScanPattern(arena, m, p, true, floor); // catch binding is lexical
                if (t.catch_block) |cb| try shadowScanStmt(arena, m, cb, floor);
                if (t.finally_block) |fb| try shadowScanStmt(arena, m, fb, floor);
            },
            else => {},
        }
    }

    const FunctionBindingInventory = struct {
        bindings: SecureStringMapUnmanaged(ShadowBind),
        has_lexical: bool = false,
        has_shadowing: bool = false,
    };

    /// Build the spelling-based binding inventory once for both shadow and TDZ
    /// classification. Distinct lexical bindings still receive distinct slots;
    /// repeated spellings conservatively enable checks for every lexical slot.
    fn functionBindingInventory(arena: std.mem.Allocator, hash_state: *CompileHashState, fnode: *const ast.FunctionNode, floor: usize) CompileError!FunctionBindingInventory {
        var inventory: FunctionBindingInventory = .{ .bindings = .{ .state = hash_state } };
        const ParamShadowCollector = struct {
            bindings: *SecureStringMapUnmanaged(ShadowBind),
            pub fn add(self: *@This(), alloc: std.mem.Allocator, name: []const u8) CompileError!void {
                try shadowAdd(alloc, self.bindings, name, false);
            }
        };
        var collector = ParamShadowCollector{ .bindings = &inventory.bindings };
        for (fnode.params) |param| {
            if (param.pattern) |pat| {
                try collectPatternBindingNames(arena, pat, &collector, floor);
            } else {
                try shadowAdd(arena, &inventory.bindings, param.name, false);
            }
        }
        if (!fnode.is_expr_body) try shadowScanStmt(arena, &inventory.bindings, fnode.body, floor);
        var bindings = inventory.bindings.iterator();
        while (bindings.next()) |entry| if (entry.value_ptr.lexical) {
            inventory.has_lexical = true;
            if (entry.value_ptr.count >= 2) {
                inventory.has_shadowing = true;
                break;
            }
        };
        return inventory;
    }

    const TdzChecks = union(enum) {
        none,
        all,
        some: *const SecureStringMapUnmanaged(void),

        fn names(self: TdzChecks) ?*const SecureStringMapUnmanaged(void) {
            return switch (self) {
                .some => |set| set,
                else => null,
            };
        }
    };

    /// Which lexical slots of `fnode` need TDZ checks. Shadowed spellings and
    /// direct eval keep every slot checked; otherwise `TdzHazards` names the
    /// bindings some read can reach before their initialization, and only
    /// those get checked slots.
    fn functionTdzChecks(arena: std.mem.Allocator, hash_state: *CompileHashState, fnode: *const ast.FunctionNode, floor: usize) CompileError!TdzChecks {
        // The analysis of a large function fills tables many times the size of
        // what it finds, and `arena` lives as long as the program.
        var scratch_arena = std.heap.ArenaAllocator.init(gc_mod.temporaryAllocator(arena));
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();
        const binding_inventory = try functionBindingInventory(scratch, hash_state, fnode, floor);
        if (binding_inventory.has_shadowing or (binding_inventory.has_lexical and fnode.uses_direct_eval)) return .all;
        if (!binding_inventory.has_lexical or fnode.is_expr_body) return .none;
        var analysis = TdzHazards{
            .arena = scratch,
            .program_arena = arena,
            .floor = floor,
            .state = hash_state,
            .bindings = &binding_inventory.bindings,
            .declared = .{ .state = hash_state },
            .hazards = .{ .state = hash_state },
            .hoisted = .{ .state = hash_state },
            .referenced = .{ .state = hash_state },
            .invocable_refs = .{ .state = hash_state },
        };
        try analysis.scan(fnode.body);
        if (analysis.all) return .all;
        if (analysis.hazards.count() == 0) return .none;
        const set = try arena.create(SecureStringMapUnmanaged(void));
        set.* = .{ .state = hash_state };
        var hazards = analysis.hazards.iterator();
        while (hazards.next()) |hazard| try set.put(arena, hazard.key_ptr.*, {});
        return .{ .some = set };
    }

    /// Per-binding TDZ hazards of one function, in evaluation order. A read can
    /// precede a binding's initialization when it appears in code that runs
    /// earlier (including any closure created earlier, which may be called at
    /// once), or inside a function that can be invoked earlier. A hoisted
    /// function declaration exists from its scope's entry, but it can only be
    /// invoked once code that may run has named it, directly or through
    /// another invocable function: until then its body's reads do not count.
    /// That keeps a bundle's module-level bindings, initialized before the
    /// functions reading them are first named, on unchecked slots.
    const TdzHazards = struct {
        /// Holds what only this analysis needs.
        arena: std.mem.Allocator,
        /// Holds the identifiers `state` remembers between analyses.
        program_arena: std.mem.Allocator,
        floor: usize,
        state: *CompileHashState,
        bindings: *const SecureStringMapUnmanaged(ShadowBind),
        declared: SecureStringMapUnmanaged(void),
        hazards: SecureStringMapUnmanaged(void),
        /// Hoisted function declarations of the scopes entered so far.
        hoisted: SecureStringMapUnmanaged(*const ast.FunctionNode),
        /// Every name read by code that may have run (or whose closures may).
        referenced: SecureStringMapUnmanaged(void),
        /// Every name read inside a function that may have been invoked.
        invocable_refs: SecureStringMapUnmanaged(void),
        invocable: std.AutoHashMapUnmanaged(*const ast.FunctionNode, void) = .empty,
        names_buffer: std.ArrayListUnmanaged([]const u8) = .empty,
        /// Direct eval somewhere that may run can read any binding by name.
        all: bool = false,

        /// The identifiers `node` reads anywhere beneath it, nested functions
        /// included (their reads count once they may run), that name one of
        /// this function's bindings or `eval`.
        fn identifiers(self: *TdzHazards, node: *const Node) CompileError![]const []const u8 {
            self.names_buffer.clearRetainingCapacity();
            try self.gather(Node, node.*);
            return try self.arena.dupe([]const u8, self.names_buffer.items);
        }

        fn keep(self: *TdzHazards, name: []const u8) CompileError!void {
            // Only this function's own bindings (hoisted functions among them)
            // and `eval` can matter to the analysis.
            if (self.bindings.contains(name) or std.mem.eql(u8, name, "eval"))
                try self.names_buffer.append(self.arena, name);
        }

        fn gather(self: *TdzHazards, comptime T: type, item: T) CompileError!void {
            if (stack_scan.stackAddress() <= self.floor) return error.StackExhausted;
            if (T == Node) {
                switch (item) {
                    .identifier => |name| try self.keep(name),
                    .function, .func_decl => |function| for (try functionIdentifiers(self.program_arena, self.arena, self.state, function, self.floor)) |name| try self.keep(name),
                    inline else => |payload| try self.gather(@TypeOf(payload), payload),
                }
                return;
            }
            try gatherChildren(T, item, self);
        }

        fn gatherChildren(comptime T: type, item: T, self: anytype) CompileError!void {
            switch (@typeInfo(T)) {
                .optional => |info| if (item) |present| try gatherChildren(info.child, present, self),
                .pointer => |info| switch (info.size) {
                    .one => {
                        if (info.child == Node) return self.gather(Node, item.*);
                        if (comptime isBoxedAstPayload(info.child)) return gatherChildren(info.child, item.*, self);
                    },
                    .slice => if (info.child != u8) for (item) |element| try gatherChildren(info.child, element, self),
                    else => {},
                },
                .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| try gatherChildren(Field, @field(item, name), self),
                .@"union" => if (T == Node) try self.gather(Node, item),
                else => {},
            }
        }

        /// Every identifier `function` reads (parameters' defaults and body,
        /// nested functions included), deduplicated and memoized.
        fn functionIdentifiers(program_arena: std.mem.Allocator, scratch: std.mem.Allocator, state: *CompileHashState, function: *const ast.FunctionNode, floor: usize) CompileError![]const []const u8 {
            if (state.function_identifiers.get(function)) |known| return known;
            var collector = Collector{ .arena = scratch, .program_arena = program_arena, .state = state, .floor = floor };
            defer collector.names.deinit(scratch);
            try gatherChildren(ast.FunctionNode, function.*, &collector);
            const names = try program_arena.dupe([]const u8, collector.names.keys());
            try state.function_identifiers.put(program_arena, function, names);
            return names;
        }

        const Collector = struct {
            arena: std.mem.Allocator,
            program_arena: std.mem.Allocator,
            state: *CompileHashState,
            floor: usize,
            names: std.StringArrayHashMapUnmanaged(void) = .empty,

            fn gather(self: *Collector, comptime T: type, item: T) CompileError!void {
                if (stack_scan.stackAddress() <= self.floor) return error.StackExhausted;
                switch (item) {
                    .identifier => |name| try self.names.put(self.arena, name, {}),
                    .function, .func_decl => |function| for (try functionIdentifiers(self.program_arena, self.arena, self.state, function, self.floor)) |name| try self.names.put(self.arena, name, {}),
                    inline else => |payload| try gatherChildren(@TypeOf(payload), payload, self),
                }
            }
        };

        fn isLexical(self: *const TdzHazards, name: []const u8) bool {
            const binding = self.bindings.get(name) orelse return false;
            return binding.lexical;
        }

        /// Code in `node` may run now.
        fn absorb(self: *TdzHazards, node: *const Node) CompileError!void {
            for (try self.identifiers(node)) |name| {
                if (std.mem.eql(u8, name, "eval")) self.all = true;
                if (self.isLexical(name) and !self.declared.contains(name)) try self.hazards.put(self.arena, name, {});
                try self.referenced.put(self.arena, name, {});
                if (self.hoisted.get(name)) |function| try self.makeInvocable(function);
            }
        }

        fn makeInvocable(self: *TdzHazards, first: *const ast.FunctionNode) CompileError!void {
            var pending: std.ArrayListUnmanaged(*const ast.FunctionNode) = .empty;
            try pending.append(self.arena, first);
            while (pending.pop()) |function| {
                const entry = try self.invocable.getOrPut(self.arena, function);
                if (entry.found_existing) continue;
                self.names_buffer.clearRetainingCapacity();
                for (try functionIdentifiers(self.program_arena, self.arena, self.state, function, self.floor)) |name| try self.keep(name);
                for (try self.arena.dupe([]const u8, self.names_buffer.items)) |name| {
                    if (std.mem.eql(u8, name, "eval")) self.all = true;
                    try self.invocable_refs.put(self.arena, name, {});
                    try self.referenced.put(self.arena, name, {});
                    if (self.hoisted.get(name)) |callee| try pending.append(self.arena, callee);
                }
            }
        }

        fn hoist(self: *TdzHazards, node: *Node) CompileError!void {
            const declaration = annex_b.functionDeclaration(node) orelse return;
            const function = declaration.func_decl;
            try self.hoisted.put(self.arena, function.name, function);
            if (self.referenced.contains(function.name)) try self.makeInvocable(function);
        }

        fn declare(self: *TdzHazards, name: []const u8) CompileError!void {
            if (self.invocable_refs.contains(name)) try self.hazards.put(self.arena, name, {});
            try self.declared.put(self.arena, name, {});
        }

        fn declarePattern(self: *TdzHazards, pattern: *const Node) CompileError!void {
            switch (pattern.*) {
                .identifier => |name| try self.declare(name),
                .obj_pattern => |object| {
                    for (object.props) |property| try self.declarePattern(property.target);
                    if (object.rest) |rest| try self.declarePattern(rest);
                },
                .arr_pattern => |array| {
                    for (array.elems) |element| if (element.target) |target| try self.declarePattern(target);
                    if (array.rest) |rest| try self.declarePattern(rest);
                },
                else => {},
            }
        }

        /// Defaults and computed keys run during BindingInitialization.
        fn absorbPatternEvaluation(self: *TdzHazards, pattern: *const Node) CompileError!void {
            if (stack_scan.stackAddress() <= self.floor) return error.StackExhausted;
            switch (pattern.*) {
                .obj_pattern => |object| {
                    for (object.props) |property| {
                        if (property.key_expr) |key| try self.absorb(key);
                        if (property.default) |default| try self.absorb(default);
                        try self.absorbPatternEvaluation(property.target);
                    }
                    if (object.rest) |rest| try self.absorbPatternEvaluation(rest);
                },
                .arr_pattern => |array| {
                    for (array.elems) |element| {
                        if (element.default) |default| try self.absorb(default);
                        if (element.target) |target| try self.absorbPatternEvaluation(target);
                    }
                    if (array.rest) |rest| try self.absorbPatternEvaluation(rest);
                },
                else => {},
            }
        }

        fn scanList(self: *TdzHazards, stmts: []const *Node) CompileError!void {
            for (stmts) |stmt| try self.hoist(stmt);
            for (stmts) |stmt| try self.scan(stmt);
        }

        fn scan(self: *TdzHazards, node: *Node) CompileError!void {
            if (stack_scan.stackAddress() <= self.floor) return error.StackExhausted;
            switch (node.*) {
                .var_decl => |declaration| {
                    if (declaration.init) |init| try self.absorb(init);
                    if (declaration.kind != .@"var") try self.declare(declaration.name);
                },
                .destructure_decl => |declaration| {
                    try self.absorb(declaration.init);
                    try self.absorbPatternEvaluation(declaration.pattern);
                    if (declaration.kind != .@"var") try self.declarePattern(declaration.pattern);
                },
                // Hoisted by the enclosing list (or just below, for Annex B
                // statement positions); its body counts once it is invocable.
                .func_decl => try self.hoist(node),
                .block => |stmts| try self.scanList(stmts),
                .decl_group => |stmts| for (stmts) |stmt| try self.scan(stmt),
                .if_stmt => |statement| {
                    try self.absorb(statement.cond);
                    try self.scan(statement.consequent);
                    if (statement.alternate) |alternate| try self.scan(alternate);
                },
                .while_stmt => |statement| {
                    try self.absorb(statement.cond);
                    try self.scan(statement.body);
                },
                .do_while_stmt => |statement| {
                    try self.scan(statement.body);
                    try self.absorb(statement.cond);
                },
                .for_stmt => |statement| {
                    if (statement.init) |init| switch (init.*) {
                        .var_decl, .destructure_decl, .decl_group => try self.scan(init),
                        else => try self.absorb(init),
                    };
                    if (statement.cond) |cond| try self.absorb(cond);
                    if (statement.update) |update| try self.absorb(update);
                    try self.scan(statement.body);
                },
                .for_in => |statement| {
                    try self.absorb(statement.iterable);
                    if (statement.var_init) |init| try self.absorb(init);
                    if (statement.decl_kind) |kind| {
                        try self.absorbPatternEvaluation(statement.target);
                        if (kind != .@"var") try self.declarePattern(statement.target);
                    } else try self.absorb(statement.target);
                    try self.scan(statement.body);
                },
                .switch_stmt => |statement| {
                    try self.absorb(statement.disc);
                    for (statement.cases) |case| for (case.body) |body| try self.hoist(body);
                    // A jump to a later clause skips the declarations of the
                    // earlier ones: every clause-level lexical is a hazard.
                    for (statement.cases) |case| for (case.body) |body| try self.markClauseLexicals(body);
                    for (statement.cases) |case| {
                        if (case.@"test") |test_node| try self.absorb(test_node);
                        for (case.body) |body| try self.scan(body);
                    }
                },
                .labeled_stmt => |statement| try self.scan(statement.body),
                .with_stmt => |statement| {
                    try self.absorb(statement.obj);
                    try self.scan(statement.body);
                },
                .try_stmt => |statement| {
                    try self.scan(statement.block);
                    if (statement.catch_param) |param| {
                        try self.absorbPatternEvaluation(param);
                        try self.declarePattern(param);
                    }
                    if (statement.catch_block) |block| try self.scan(block);
                    if (statement.finally_block) |block| try self.scan(block);
                },
                else => try self.absorb(node),
            }
        }

        fn markClauseLexicals(self: *TdzHazards, node: *const Node) CompileError!void {
            switch (node.*) {
                .var_decl => |declaration| if (declaration.kind != .@"var") try self.hazards.put(self.arena, declaration.name, {}),
                .destructure_decl => |declaration| if (declaration.kind != .@"var") try self.markPattern(declaration.pattern),
                .decl_group => |declarations| for (declarations) |declaration| try self.markClauseLexicals(declaration),
                else => {},
            }
        }

        fn markPattern(self: *TdzHazards, pattern: *const Node) CompileError!void {
            switch (pattern.*) {
                .identifier => |name| try self.hazards.put(self.arena, name, {}),
                .obj_pattern => |object| {
                    for (object.props) |property| try self.markPattern(property.target);
                    if (object.rest) |rest| try self.markPattern(rest);
                },
                .arr_pattern => |array| {
                    for (array.elems) |element| if (element.target) |target| try self.markPattern(target);
                    if (array.rest) |rest| try self.markPattern(rest);
                },
                else => {},
            }
        }
    };

    pub const PlainFunctionCode = struct {
        chunk: *Chunk,
        local_count: u32,
    };

    /// Stable audit reasons for plain functions that do not receive bytecode.
    /// Keep these semantic rather than AST-node-specific: profiles and admission
    /// inventories persist the tag names across compiler implementation changes.
    pub const PlainFunctionRejection = enum {
        generator_or_async,
        // Retired: every `using` / `await using` shape now lowers. Kept so the
        // persisted attribution key stays stable (it reports 0).
        function_scope_disposal,
        block_nested_function_declaration,
        lexical_shadowing,
        temporal_dead_zone,
        parameter_prologue,
        unsupported_lowering,
    };

    pub const PlainFunctionAdmission = union(enum) {
        compiled: PlainFunctionCode,
        rejected: PlainFunctionRejection,
    };

    /// Classify a plain function without collapsing every semantic barrier into
    /// `error.Unsupported`. The legacy compile API below deliberately retains its
    /// error contract while tier inventories consume this stable result.
    pub fn admitPlainFunction(arena: std.mem.Allocator, fnode: *const ast.FunctionNode) error{ OutOfMemory, StackExhausted }!PlainFunctionAdmission {
        var hash_state: CompileHashState = .{};
        return admitPlainFunctionWith(arena, fnode, &hash_state, null);
    }

    /// `admitPlainFunction`, with the functions in the body left to compile on
    /// their first call, as those of a script are. They need the syntax tree
    /// and `arena` until then.
    pub fn admitPlainFunctionLazy(arena: std.mem.Allocator, fnode: *const ast.FunctionNode) error{ OutOfMemory, StackExhausted }!PlainFunctionAdmission {
        const lazy_program = try LazyProgram.createWithHashState(arena);
        return admitPlainFunctionWith(arena, fnode, lazy_program.hash_state, lazy_program);
    }

    fn admitPlainFunctionWith(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, hash_state: *CompileHashState, lazy_program: ?*LazyProgram) error{ OutOfMemory, StackExhausted }!PlainFunctionAdmission {
        var rejection: ?PlainFunctionRejection = null;
        var roots: ConstantRoots = undefined;
        roots.enter(arena, hash_state);
        defer roots.leave();
        const compiled = compilePlainFunctionInner(arena, fnode, hash_state, &rejection, lazy_program) catch |err| switch (err) {
            error.Unsupported => return .{ .rejected = rejection orelse .unsupported_lowering },
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        return .{ .compiled = compiled };
    }

    pub fn compilePlainFunction(arena: std.mem.Allocator, fnode: *const ast.FunctionNode) CompileError!PlainFunctionCode {
        return switch (try admitPlainFunction(arena, fnode)) {
            .compiled => |compiled| compiled,
            .rejected => error.Unsupported,
        };
    }

    fn rejectPlainFunction(rejection: *?PlainFunctionRejection, reason: PlainFunctionRejection) CompileError {
        rejection.* = reason;
        return error.Unsupported;
    }

    fn compilePlainParameterEntries(
        self: *Compiler,
        fnode: *const ast.FunctionNode,
        layout: *const PlainParameterLayout,
    ) CompileError!void {
        const saved_phase = self.function_binding_phase;
        self.function_binding_phase = .parameters;
        defer self.function_binding_phase = saved_phase;
        for (fnode.params, 0..) |parameter, index| {
            const input_name = layout.input_names[index] orelse parameter.name;
            if (parameter.is_rest and layout.hasDeferredRest())
                _ = try self.chunk.emit(.collect_rest_parameter, layout.slots[index]);
            if (parameter.default) |default| {
                // IteratorBindingInitialization selects an Initializer only for
                // exact undefined, never for null or another falsy primitive.
                try self.emitLoad(input_name);
                _ = try self.chunk.emit(.load_undefined, 0);
                _ = try self.chunk.emit(.eq_strict, 0);
                const provided = try self.chunk.emit(.jump_if_false, 0);
                try self.compileNamedExpr(default, if (parameter.pattern == null) parameter.name else null);
                try self.emitStore(input_name);
                _ = try self.chunk.emit(.pop, 0);
                self.chunk.patchToHere(provided);
            }
            if (parameter.pattern) |pattern| {
                try self.compilePattern(
                    pattern,
                    .{ .named = layout.input_names[index].? },
                    .var_declaration,
                );
            } else if (layout.input_names[index] != null) {
                // The raw call input is distinct from every visible binding in
                // a parameter-expression list. Initialize the formal only after
                // its own default completes, preserving later-formal TDZs.
                try self.emitLoad(input_name);
                const parameters = self.scope.?.parameter_names orelse return error.Unsupported;
                const binding = parameters.get(parameter.name) orelse return error.Unsupported;
                _ = try self.chunk.emit(.store_local, binding.slot);
                _ = try self.chunk.emit(.pop, 0);
            }
        }
    }

    fn emitParameterBodyCopies(self: *Compiler) CompileError!void {
        const scope = self.scope orelse return;
        const parameters = scope.parameter_names orelse return;
        const Copy = struct { parameter_slot: u32, body_slot: u32 };
        var copies: std.ArrayListUnmanaged(Copy) = .empty;
        var body_it = scope.names.iterator();
        while (body_it.next()) |body_entry| {
            const parameter = parameters.get(body_entry.key_ptr.*) orelse continue;
            try copies.append(self.arena, .{
                .parameter_slot = parameter.slot,
                .body_slot = body_entry.value_ptr.slot,
            });
        }
        std.mem.sort(Copy, copies.items, {}, struct {
            fn lessThan(_: void, left: Copy, right: Copy) bool {
                return left.body_slot < right.body_slot;
            }
        }.lessThan);
        for (copies.items) |copy| {
            _ = try self.chunk.emit(.load_local, copy.parameter_slot);
            _ = try self.chunk.emit(.store_local, copy.body_slot);
            _ = try self.chunk.emit(.pop, 0);
        }
    }

    fn compileClassInitializers(self: *Compiler, initializers: []const *ast.Node) CompileError!void {
        if (initializers.len == 0) return;
        const saved_scope = self.scope;
        const saved_field_initializer = self.in_field_initializer;
        self.scope = null;
        self.in_field_initializer = true;
        defer {
            self.scope = saved_scope;
            self.in_field_initializer = saved_field_initializer;
        }

        _ = try self.chunk.emit(.enter_field_initializers, 0);
        for (initializers) |initializer| try self.compileStmt(initializer);
        _ = try self.chunk.emit(.exit_field_initializers, 0);
    }

    fn compilePlainFunctionInner(arena: std.mem.Allocator, fnode: *const ast.FunctionNode, hash_state: *CompileHashState, rejection: *?PlainFunctionRejection, lazy_program: ?*LazyProgram) CompileError!PlainFunctionCode {
        const stack_floor = stack_scan.nestingStackFloor();
        if (fnode.is_generator or fnode.is_async)
            return rejectPlainFunction(rejection, .generator_or_async);
        // Shadowed lexicals receive distinct slots below. Conservatively check
        // every lexical in such a function until the TDZ scan itself is keyed by
        // binding identity rather than spelling (see `functionTdzChecks`).
        const tdz = try functionTdzChecks(arena, hash_state, fnode, stack_floor);
        const scope = try arena.create(FnScope);
        scope.* = .{ .parent = null, .hash_state = hash_state, .names = .{ .state = hash_state }, .tdz_checks = tdz == .all, .tdz_names = tdz.names() };
        const parameter_layout = configurePlainParameters(arena, scope, fnode, stack_floor) catch |err| switch (err) {
            error.Unsupported => return rejectPlainFunction(rejection, .parameter_prologue),
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        const arguments_slot = try addArgumentsSlot(arena, scope, fnode, stack_floor);
        try planFunctionDeclarations(arena, scope, fnode, arguments_slot != null, stack_floor);
        const mapped_parameter_indices = try configureMappedParameters(
            arena,
            scope,
            fnode,
            arguments_slot != null or functionSupportsLegacyArguments(fnode),
            arguments_slot != null,
        );

        const chunk = try arena.create(Chunk);
        chunk.* = Chunk.initDraft(arena);
        errdefer chunk.discard();
        chunk.param_count = @intCast(fnode.params.len);
        chunk.parameter_slots = parameter_layout.slots;
        chunk.destructuring_parameter_indices = parameter_layout.destructuring_indices;
        chunk.default_parameter_indices = parameter_layout.default_indices;
        chunk.rest_parameter_index = parameter_layout.rest_index;
        chunk.has_non_simple_parameters = parameter_layout.hasNonSimple();
        chunk.arguments_slot = arguments_slot;
        chunk.mapped_parameter_indices = mapped_parameter_indices;
        chunk.is_derived_constructor = fnode.is_derived_class_constructor;
        var c = Compiler{
            .arena = arena,
            .chunk = chunk,
            .mode = .function,
            .hash_state = hash_state,
            .stack_floor = stack_floor,
            .scope = scope,
            .is_strict = fnode.is_strict,
            .is_derived_constructor = fnode.is_derived_class_constructor,
            .is_default_constructor = fnode.is_default_class_constructor,
            .derived_instance_initializers = if (fnode.is_derived_class_constructor) fnode.class_instance_initializers else &.{},
            .debug_checkpoints = true,
            .lazy_program = lazy_program,
        };
        if (!fnode.is_derived_class_constructor) try c.compileClassInitializers(fnode.class_instance_initializers);
        // FunctionDeclarationInstantiation uses the same expression and pattern
        // semantics as body evaluation, under the parameter binding phase. Let
        // canonical lowering decide eligibility, preserving the causal audit
        // reason rather than maintaining a second syntax whitelist.
        c.compilePlainParameterEntries(fnode, &parameter_layout) catch |err| switch (err) {
            error.Unsupported => return rejectPlainFunction(rejection, .parameter_prologue),
            error.OutOfMemory => return error.OutOfMemory,
            error.StackExhausted => return error.StackExhausted,
        };
        try c.emitParameterBodyCopies();
        if (fnode.is_expr_body) {
            try c.compileTailExpr(fnode.body);
        } else {
            try c.compileStmt(fnode.body);
            _ = try chunk.emit(.ret_undef, 0);
        }
        chunk.local_count = scope.count;
        chunk.mapped_parameter_indices = try finalizeMappedParameterIndices(arena, scope, mapped_parameter_indices);
        chunk.lexical_slots = scope.lexical_slots.items;
        try c.finalizeFrameCaptureLayout();
        try retainDebugLocalNames(arena, chunk, scope);
        if (c.has_abrupt_jump and chunk.code.items.len >= (1 << 20)) return error.Unsupported;
        try chunk.finalize();
        return .{ .chunk = chunk, .local_count = scope.count };
    }

    // ---- name resolution --------------------------------------------------

    /// Recursion that follows source nesting checks here first (#937), so a
    /// tree deeper than this thread's stack fails with `error.StackExhausted`.
    inline fn checkNesting(self: *const Compiler) error{StackExhausted}!void {
        if (stack_scan.stackAddress() <= self.stack_floor) return error.StackExhausted;
    }

    fn resolve(self: *Compiler, name: []const u8) Resolved {
        return self.resolveWithDepth(name).resolved;
    }

    const Resolution = struct {
        resolved: Resolved,
        /// The `with` records that can intervene before the resolved binding.
        with_depth: u32,
    };

    /// One walk of the function-scope chain, hashing `name` once, yielding
    /// both the static resolution and the `with` depth in front of it.
    fn resolveWithDepth(self: *Compiler, name: []const u8) Resolution {
        var depth: u32 = 0;
        var environment_depth: u32 = 0;
        var with_depth = self.with_depth;
        var scope = self.scope;
        var phase = self.function_binding_phase;
        if (self.scope == null) {
            var index = self.program_scratch.items.len;
            while (index > 0) {
                index -= 1;
                const binding = self.program_scratch.items[index];
                if (std.mem.eql(u8, binding.name, name)) return .{ .resolved = .{ .scratch = binding.slot }, .with_depth = self.with_depth };
            }
        }
        const key = HashedName.of(self.hash_state, name) orelse
            return .{ .resolved = .global, .with_depth = self.withDepthOfChain() };
        while (scope) |sc| {
            const binding = if (phase == .parameters)
                sc.getParameterHashed(key)
            else
                sc.getHashed(key);
            if (binding) |resolved_binding| {
                if (resolved_binding.environment) return .{ .resolved = .{ .environment = resolved_binding }, .with_depth = with_depth };
                return .{ .resolved = if (depth == 0) .{ .local = resolved_binding } else .{ .upval = .{
                    .depth = depth,
                    .environment_depth = environment_depth - resolved_binding.lexical_environment_depth,
                    .binding = resolved_binding,
                } }, .with_depth = with_depth };
            }
            if (sc.self_name.len > 0 and std.mem.eql(u8, name, sc.self_name)) {
                return .{ .resolved = .{ .environment = .{
                    .slot = 0,
                    .lexical = true,
                    .immutable = true,
                    .environment = true,
                } }, .with_depth = with_depth };
            }
            environment_depth += sc.parent_environment_depth;
            with_depth += sc.parent_with_depth;
            depth += 1;
            phase = sc.parent_binding_phase;
            scope = sc.parent;
        }
        return .{ .resolved = .global, .with_depth = with_depth };
    }

    fn withDepthOfChain(self: *const Compiler) u32 {
        var depth = self.with_depth;
        var scope = self.scope;
        while (scope) |sc| : (scope = sc.parent) depth += sc.parent_with_depth;
        return depth;
    }

    /// Count only the `with` records that can intervene before the statically
    /// resolved binding boundary. Declarative block/class environments are
    /// already represented by `resolve`; treating them as dynamic would add
    /// Reference slots to ordinary no-`with` code and block native fast paths.
    fn withDepthToResolution(self: *Compiler, name: []const u8) u32 {
        return self.resolveWithDepth(name).with_depth;
    }

    /// Emit a load of `name` to the appropriate location (local / upvalue / global).
    fn emitLoad(self: *Compiler, name: []const u8) CompileError!void {
        if (std.mem.eql(u8, name, "eval")) self.observeCaptureScopes();
        const resolution = self.resolveWithDepth(name);
        if (try self.dynamicBindingReferencePlanResolved(name, resolution)) |reference| {
            try self.emitLoadBindingReference(reference, false, false, false);
            return;
        }
        switch (resolution.resolved) {
            .local => |binding| _ = try self.chunk.emit(if (binding.mapped_parameter) .load_local_mapped else if (binding.tdz_checked) .load_local_lexical else .load_local, binding.slot),
            .upval => |u| _ = try self.chunk.emitAB(if (u.binding.mapped_parameter) .load_upval_mapped else if (u.binding.tdz_checked) .load_upval_lexical else .load_upval, u.depth, u.binding.slot),
            .scratch => |slot| _ = try self.chunk.emit(.scratch_load, slot),
            .environment, .global => _ = try self.chunk.emit(.load_var, try self.chunk.addName(name)),
        }
    }

    /// Emit a store to `name` (assignment); leaves the value on the stack.
    fn emitStore(self: *Compiler, name: []const u8) CompileError!void {
        switch (self.resolve(name)) {
            .local => |binding| _ = if (binding.mapped_parameter)
                try self.chunk.emit(.store_local_mapped, binding.slot)
            else
                try self.chunk.emitAB(if (binding.tdz_checked or binding.immutable) .store_local_lexical else .store_local, binding.slot, @intFromBool(binding.immutable)),
            .upval => |u| _ = if (u.binding.mapped_parameter)
                try self.chunk.emitAB(.store_upval_mapped, u.depth, u.binding.slot)
            else
                try self.chunk.emitAB(if (u.binding.tdz_checked or u.binding.immutable) .store_upval_lexical else .store_upval, u.depth, u.binding.slot | (if (u.binding.immutable) @as(u32, 1) << 31 else 0)),
            .scratch => |slot| {
                _ = try self.chunk.emit(.dup, 0);
                _ = try self.chunk.emit(.scratch_store, slot);
            },
            .environment, .global => _ = try self.chunk.emit(.store_var, try self.chunk.addName(name)),
        }
    }

    fn bindingReferencePlan(self: *Compiler, name: []const u8) CompileError!?u32 {
        const resolved = self.resolve(name);
        // Eligibility excludes `with` and direct eval around a scratch binding;
        // a dynamic Reference to one is a case it did not foresee.
        if (resolved == .scratch) return error.Unsupported;
        const direct_eval_frame_depth: ?u32 = switch (resolved) {
            .local => |binding| if (binding.parameter_with_eval_boundary) 0 else null,
            // A parameter that acquires a nearer body binding names the frame
            // that DEFINES it; a name shadowed by this function's own sloppy
            // direct eval lands in THIS activation, hence depth 0.
            .upval => |upvalue| if (upvalue.binding.parameter_with_eval_boundary)
                upvalue.depth
            else
                self.directEvalExtendableFrameDepth(),
            // A name with no static binding anywhere: any `var` an enclosing
            // sloppy direct eval created is nearer than the global.
            .global => self.directEvalExtendableFrameDepth(),
            .environment, .scratch => null,
        };
        const fallback: bc.BindingReferenceFallback = switch (resolved) {
            .local => |binding| .{
                .op = if (binding.mapped_parameter)
                    .store_local_mapped
                else if (binding.tdz_checked or binding.immutable)
                    .store_local_lexical
                else
                    .store_local,
                .a = binding.slot,
                .b = @intFromBool(binding.immutable),
            },
            .upval => |upvalue| .{
                .op = if (upvalue.binding.mapped_parameter)
                    .store_upval_mapped
                else if (upvalue.binding.tdz_checked or upvalue.binding.immutable)
                    .store_upval_lexical
                else
                    .store_upval,
                .a = upvalue.depth,
                .b = upvalue.binding.slot | (if (upvalue.binding.immutable) @as(u32, 1) << 31 else 0),
            },
            // A full Environment walk never selects its static fallback: it
            // captures an exact Environment/global-object/unresolvable base.
            .environment, .global, .scratch => .{ .op = .store_var },
        };
        const environment_depth: u32 = switch (resolved) {
            .local => |binding| self.environment_depth - binding.lexical_environment_depth,
            .upval => |upvalue| self.environment_depth + upvalue.environment_depth,
            .environment, .global, .scratch => bc.delete_name_full_environment_depth,
        };
        // With no intervening Environment Record, a frame/upvalue Reference is
        // already immutable compile-time state and needs no activation slot.
        if (environment_depth == 0 and direct_eval_frame_depth == null) switch (resolved) {
            .local, .upval => return null,
            .environment, .global, .scratch => {},
        };
        const name_index = try self.chunk.addName(name);
        const index = try self.chunk.addBindingReferencePlan(.{
            .name_index = name_index,
            .environment_depth = environment_depth,
            .direct_eval_frame_depth = direct_eval_frame_depth,
            .fallback = fallback,
        });
        _ = try self.chunk.emit(.resolve_binding_ref, index);
        return index;
    }

    fn emitStoreBindingReference(self: *Compiler, index: u32) CompileError!void {
        _ = try self.chunk.emit(.store_binding_ref, index);
    }

    fn emitStoreBindingReferenceLeavingValue(self: *Compiler, index: u32) CompileError!void {
        _ = try self.chunk.emit(.dup, 0);
        try self.emitStoreBindingReference(index);
    }

    fn emitLoadBindingReference(
        self: *Compiler,
        index: u32,
        retain: bool,
        with_base: bool,
        allow_unresolvable: bool,
    ) CompileError!void {
        const flags = (if (retain) bc.binding_ref_load_retain else 0) |
            (if (with_base) bc.binding_ref_load_with_base else 0) |
            (if (allow_unresolvable) bc.binding_ref_load_allow_unresolvable else 0);
        _ = try self.chunk.emitAB(.load_binding_ref, index, flags);
    }

    fn emitClearBindingReference(self: *Compiler, index: u32) CompileError!void {
        _ = try self.chunk.emit(.clear_binding_ref, index);
    }

    /// A sloppy direct eval in this function's own body can create a `var` that
    /// shadows a binding this read would otherwise resolve in an ENCLOSING
    /// frame. The new binding lands in this activation's lazily materialized
    /// direct-eval variable record, which a statically resolved upvalue load
    /// never consults — so `var z = 1; (function(){ eval("var z = 7;"); return z; })()`
    /// read the outer 1 instead of the eval-created 7. Such reads take a
    /// binding reference whose `direct_eval_frame_depth` is this frame.
    /// Depth of the nearest frame whose sloppy direct eval can create a `var`
    /// this read would otherwise miss; 0 is this function's own frame. The
    /// eval need not be in THIS function: a strict nested function with no
    /// eval of its own still observes a binding an enclosing sloppy frame's
    /// eval created, because that binding lands in the enclosing activation's
    /// lazily materialized direct-eval record rather than on any environment
    /// chain this frame can walk. `classDeferredBodiesCaptureFrame` already
    /// walks the parent chain for the same flag.
    fn directEvalExtendableFrameDepth(self: *Compiler) ?u32 {
        var depth: u32 = 0;
        var scope = self.scope;
        while (scope) |sc| : ({
            scope = sc.parent;
            depth += 1;
        }) {
            if (sc.may_extend_environment) return depth;
        }
        return null;
    }

    fn readMayObserveOwnDirectEvalVar(self: *Compiler, resolved: anytype) bool {
        if (self.directEvalExtendableFrameDepth() == null) return false;
        // `.upval` reads a binding the eval can shadow; `.global` has no static
        // binding at all, so an eval-created var is the nearest thing there can
        // be. Both need a Reference that consults the defining frame.
        return resolved == .upval or resolved == .global;
    }

    fn dynamicBindingReferencePlan(self: *Compiler, name: []const u8) CompileError!?u32 {
        return self.dynamicBindingReferencePlanResolved(name, self.resolveWithDepth(name));
    }

    fn dynamicBindingReferencePlanResolved(self: *Compiler, name: []const u8, resolution: Resolution) CompileError!?u32 {
        const resolved = resolution.resolved;
        const has_direct_eval_boundary = switch (resolved) {
            .local => |binding| binding.parameter_with_eval_boundary,
            .upval => |upvalue| upvalue.binding.parameter_with_eval_boundary,
            .environment, .global, .scratch => false,
        };
        if (resolution.with_depth == 0 and
            !has_direct_eval_boundary and
            !self.readMayObserveOwnDirectEvalVar(resolved)) return null;
        return try self.bindingReferencePlan(name);
    }

    /// Assignment creates its Reference before evaluating the RHS. Slot-backed
    /// no-`with` targets are immutable compile-time References; name-backed
    /// Environment/global targets require an activation-owned snapshot even
    /// without `with` so strict unresolvable and deletion/creation ordering is
    /// not delayed until PutValue.
    fn assignmentBindingReferencePlan(self: *Compiler, name: []const u8) CompileError!?u32 {
        const resolution = self.resolveWithDepth(name);
        if (resolution.with_depth != 0) return try self.bindingReferencePlan(name);
        return switch (resolution.resolved) {
            .local => |binding| if (binding.parameter_with_eval_boundary) try self.bindingReferencePlan(name) else null,
            .upval => |upvalue| if (upvalue.binding.parameter_with_eval_boundary or self.directEvalExtendableFrameDepth() != null)
                try self.bindingReferencePlan(name)
            else
                null,
            .scratch => null,
            .environment, .global => try self.bindingReferencePlan(name),
        };
    }

    /// Emit a definition of `name` (var/let/const/function decl) with its value
    /// already on the stack; consumes the value.
    fn emitDefine(self: *Compiler, name: []const u8) CompileError!void {
        try self.emitDefineForce(name);
    }

    fn emitDefineForce(self: *Compiler, name: []const u8) CompileError!void {
        switch (self.resolve(name)) {
            .local => |binding| {
                _ = try self.chunk.emit(if (binding.mapped_parameter) .store_local_mapped else .store_local, binding.slot);
                _ = try self.chunk.emit(.pop, 0);
            },
            .upval => |u| {
                _ = try self.chunk.emitAB(if (u.binding.mapped_parameter) .store_upval_mapped else .store_upval, u.depth, u.binding.slot);
                _ = try self.chunk.emit(.pop, 0);
            },
            .environment => |binding| _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(name), if (binding.immutable) 2 else 1),
            .scratch => |slot| _ = try self.chunk.emit(.scratch_store, slot),
            .global => _ = try self.chunk.emitAB(.def_var, try self.chunk.addName(name), 2),
        }
    }

    /// `has_init` marks a `var x = init` (vs a bare `var x;`): only the
    /// initializer form may have its write redirected to a `with` object that
    /// provides `x` (ResolveBinding before PutValue) — a bare declaration never
    /// touches the `with` object.
    fn emitDefineKind(self: *Compiler, name: []const u8, kind: ast.DeclKind, has_init: bool) CompileError!void {
        switch (self.resolve(name)) {
            .local => |binding| {
                _ = try self.chunk.emit(if (binding.mapped_parameter) .store_local_mapped else .store_local, binding.slot);
                _ = try self.chunk.emit(.pop, 0);
            },
            .upval => |u| {
                _ = try self.chunk.emitAB(if (u.binding.mapped_parameter) .store_upval_mapped else .store_upval, u.depth, u.binding.slot);
                _ = try self.chunk.emit(.pop, 0);
            },
            .environment => |binding| _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(name), if (binding.immutable) 2 else 1),
            .scratch => |slot| _ = try self.chunk.emit(.scratch_store, slot),
            .global => {
                const ni = try self.chunk.addName(name);
                // In env-mode (program / generator / async body) a `let`/`const`
                // binds in the current lexical environment via `def_lex` (tracking
                // const-ness and keeping it distinct from the variable scope's
                // `var`s); a `var` hoists to the variable scope via `def_var`.
                if (kind != .@"var")
                    _ = try self.chunk.emitAB(.def_lex, ni, if (kind == .@"const") 2 else 1)
                else
                    // Only a real `var x = init` (b == 1) may redirect to a `with`
                    // object; a non-program `let`/`const` reaching this branch is a
                    // fresh lexical binding and must never touch the `with` object.
                    _ = try self.chunk.emitAB(.def_var, ni, if (has_init and kind == .@"var") 1 else 0);
            },
        }
    }

    /// DeclarativeEnvironmentRecord creation happens before a block's first
    /// statement. Frame-mode bytecode models that by resetting every directly
    /// declared lexical slot to the realm's unique TDZ marker on each entry.
    /// The opcode is internal bookkeeping; the declaration's ordinary store is
    /// InitializeBinding, while later identifier assignments use checked stores.
    fn emitLexicalInitializer(self: *Compiler, name: []const u8) CompileError!void {
        if (self.scope == null) return;
        switch (self.resolve(name)) {
            .local => |binding| {
                if (!binding.tdz_checked) return;
                _ = try self.chunk.emit(.init_local_lexical, binding.slot);
            },
            .environment => {}, // its Environment Record is predeclared below
            else => return error.Unsupported,
        }
    }

    fn emitLexicalInitializersForNode(self: *Compiler, node: *Node) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .var_decl => |d| if (d.kind != .@"var") try self.emitLexicalInitializer(d.name),
            .destructure_decl => |d| if (d.kind != .@"var") try self.emitLexicalInitializersForPattern(d.pattern),
            .decl_group => |decls| for (decls) |decl| try self.emitLexicalInitializersForNode(decl),
            else => {},
        }
    }

    fn emitLexicalInitializersForList(self: *Compiler, stmts: []*Node) CompileError!void {
        if (self.scope == null) return;
        for (stmts) |stmt| try self.emitLexicalInitializersForNode(stmt);
    }

    fn predeclareLexicalNode(self: *Compiler, node: *Node) CompileError!void {
        try self.checkNesting();
        const scope = self.scope orelse return;
        if (annex_b.functionDeclaration(node)) |declaration| {
            _ = try scope.addLexical(self.arena, declaration.func_decl.name, false);
            return;
        }
        switch (node.*) {
            .var_decl => |decl| {
                if (decl.kind != .@"var")
                    _ = try scope.addLexical(self.arena, decl.name, decl.kind == .@"const");
            },
            .destructure_decl => |decl| if (decl.kind != .@"var")
                try self.predeclareLexicalPattern(decl.pattern, decl.kind == .@"const"),
            .decl_group => |decls| for (decls) |decl| try self.predeclareLexicalNode(decl),
            else => {},
        }
    }

    fn predeclareLexicalList(self: *Compiler, stmts: []*Node) CompileError!void {
        if (self.scope == null) return;
        for (stmts) |stmt| try self.predeclareLexicalNode(stmt);
    }

    fn predeclareRepeatedBodyNode(self: *Compiler, node: *Node, captures: *const RepeatedBodyCaptures) CompileError!void {
        try self.checkNesting();
        const scope = self.scope orelse return;
        if (annex_b.functionDeclaration(node)) |declaration| {
            const name = declaration.func_decl.name;
            if (captures.nameCaptured(name))
                try scope.addEnvironmentLexical(self.arena, name, false)
            else
                _ = try scope.addLexical(self.arena, name, false);
            return;
        }
        switch (node.*) {
            .var_decl => |declaration| {
                if (declaration.kind == .@"var") return;
                if (captures.nameCaptured(declaration.name))
                    try scope.addEnvironmentLexical(self.arena, declaration.name, declaration.kind == .@"const")
                else
                    _ = try scope.addLexical(self.arena, declaration.name, declaration.kind == .@"const");
            },
            .decl_group => |declarations| for (declarations) |declaration|
                try self.predeclareRepeatedBodyNode(declaration, captures),
            .destructure_decl => |declaration| {
                if (declaration.kind == .@"var") return;
                if (try captures.patternCaptured(declaration.pattern, self.stack_floor))
                    try self.markEnvironmentLexicalPattern(declaration.pattern, declaration.kind == .@"const")
                else
                    try self.predeclareLexicalPattern(declaration.pattern, declaration.kind == .@"const");
            },
            else => {},
        }
    }

    fn predeclareRepeatedBodyList(self: *Compiler, stmts: []*Node, captures: *const RepeatedBodyCaptures) CompileError!void {
        for (stmts) |statement| try self.predeclareRepeatedBodyNode(statement, captures);
    }

    fn emitDeclareRepeatedBodyNode(self: *Compiler, node: *const Node, captures: *const RepeatedBodyCaptures) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .func_decl => |function| if (captures.nameCaptured(function.name))
                try self.emitDeclareEnvironmentLexicalName(function.name, false),
            .labeled_stmt => |statement| if (annex_b.functionDeclaration(statement.body) != null)
                try self.emitDeclareRepeatedBodyNode(statement.body, captures),
            .var_decl => |declaration| if (declaration.kind != .@"var" and captures.nameCaptured(declaration.name))
                try self.emitDeclareEnvironmentLexicalName(declaration.name, declaration.kind == .@"const"),
            .destructure_decl => |declaration| if (declaration.kind != .@"var" and try captures.patternCaptured(declaration.pattern, self.stack_floor))
                try self.emitDeclareEnvironmentLexicalPattern(declaration.pattern, declaration.kind == .@"const"),
            .decl_group => |declarations| for (declarations) |declaration|
                try self.emitDeclareRepeatedBodyNode(declaration, captures),
            else => {},
        }
    }

    fn emitDeclareRepeatedBodyList(self: *Compiler, stmts: []*Node, captures: *const RepeatedBodyCaptures) CompileError!void {
        for (stmts) |statement| try self.emitDeclareRepeatedBodyNode(statement, captures);
    }

    fn repeatedBodyNodeNeedsEnvironment(node: *const Node, captures: *const RepeatedBodyCaptures, floor: usize) error{StackExhausted}!bool {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        return switch (node.*) {
            .func_decl => |function| captures.nameCaptured(function.name),
            .labeled_stmt => |statement| annex_b.functionDeclaration(statement.body) != null and
                try repeatedBodyNodeNeedsEnvironment(statement.body, captures, floor),
            .var_decl => |declaration| declaration.kind != .@"var" and captures.nameCaptured(declaration.name),
            .destructure_decl => |declaration| declaration.kind != .@"var" and try captures.patternCaptured(declaration.pattern, floor),
            .decl_group => |declarations| blk: {
                for (declarations) |declaration| if (try repeatedBodyNodeNeedsEnvironment(declaration, captures, floor)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    fn repeatedBodyListNeedsEnvironment(stmts: []*Node, captures: *const RepeatedBodyCaptures, floor: usize) error{StackExhausted}!bool {
        for (stmts) |statement| if (try repeatedBodyNodeNeedsEnvironment(statement, captures, floor)) return true;
        return false;
    }

    fn loopHeadSupportsEnvironment(node: *const Node, floor: usize) error{StackExhausted}!bool {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        return switch (node.*) {
            .var_decl => |decl| decl.kind != .@"var",
            .destructure_decl => |decl| decl.kind != .@"var" and try patternSupportsEnvironment(decl.pattern, floor),
            .decl_group => |decls| blk: {
                if (decls.len == 0) break :blk false;
                for (decls) |decl| if (!try loopHeadSupportsEnvironment(decl, floor)) break :blk false;
                break :blk true;
            },
            else => false,
        };
    }

    fn patternSupportsEnvironment(pattern: *const Node, floor: usize) error{StackExhausted}!bool {
        return try patternSupportsEnvironmentNode(pattern, floor);
    }

    fn markEnvironmentLexicalPattern(self: *Compiler, pattern: *const Node, immutable: bool) CompileError!void {
        try self.checkNesting();
        const scope = self.scope orelse return;
        switch (pattern.*) {
            .identifier => |name| try scope.addEnvironmentLexical(self.arena, name, immutable),
            .obj_pattern => |object| {
                for (object.props) |property| try self.markEnvironmentLexicalPattern(property.target, immutable);
                if (object.rest) |rest| try self.markEnvironmentLexicalPattern(rest, immutable);
            },
            .arr_pattern => |array| {
                for (array.elems) |element| if (element.target) |target|
                    try self.markEnvironmentLexicalPattern(target, immutable);
                if (array.rest) |rest| try self.markEnvironmentLexicalPattern(rest, immutable);
            },
            else => return error.Unsupported,
        }
    }

    fn predeclareCheckedLexicalPattern(self: *Compiler, pattern: *const Node, immutable: bool) CompileError!void {
        try self.checkNesting();
        const scope = self.scope orelse return error.Unsupported;
        switch (pattern.*) {
            .identifier => |name| _ = try scope.addLexicalChecked(self.arena, name, immutable),
            .obj_pattern => |object| {
                for (object.props) |property| try self.predeclareCheckedLexicalPattern(property.target, immutable);
                if (object.rest) |rest| try self.predeclareCheckedLexicalPattern(rest, immutable);
            },
            .arr_pattern => |array| {
                for (array.elems) |element| if (element.target) |target|
                    try self.predeclareCheckedLexicalPattern(target, immutable);
                if (array.rest) |rest| try self.predeclareCheckedLexicalPattern(rest, immutable);
            },
            else => return error.Unsupported,
        }
    }

    fn predeclareLexicalPattern(self: *Compiler, pattern: *const Node, immutable: bool) CompileError!void {
        try self.checkNesting();
        const scope = self.scope orelse return error.Unsupported;
        switch (pattern.*) {
            .identifier => |name| _ = try scope.addLexical(self.arena, name, immutable),
            .obj_pattern => |object| {
                for (object.props) |property| try self.predeclareLexicalPattern(property.target, immutable);
                if (object.rest) |rest| try self.predeclareLexicalPattern(rest, immutable);
            },
            .arr_pattern => |array| {
                for (array.elems) |element| if (element.target) |target|
                    try self.predeclareLexicalPattern(target, immutable);
                if (array.rest) |rest| try self.predeclareLexicalPattern(rest, immutable);
            },
            else => return error.Unsupported,
        }
    }

    fn emitLexicalInitializersForPattern(self: *Compiler, pattern: *const Node) CompileError!void {
        try self.checkNesting();
        switch (pattern.*) {
            .identifier => |name| try self.emitLexicalInitializer(name),
            .obj_pattern => |object| {
                for (object.props) |property| try self.emitLexicalInitializersForPattern(property.target);
                if (object.rest) |rest| try self.emitLexicalInitializersForPattern(rest);
            },
            .arr_pattern => |array| {
                for (array.elems) |element| if (element.target) |target|
                    try self.emitLexicalInitializersForPattern(target);
                if (array.rest) |rest| try self.emitLexicalInitializersForPattern(rest);
            },
            else => return error.Unsupported,
        }
    }

    fn markEnvironmentLexicalNode(self: *Compiler, node: *const Node) CompileError!void {
        try self.checkNesting();
        const scope = self.scope orelse return;
        switch (node.*) {
            .var_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                try scope.addEnvironmentLexical(self.arena, decl.name, decl.kind == .@"const");
            },
            .destructure_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                try self.markEnvironmentLexicalPattern(decl.pattern, decl.kind == .@"const");
            },
            .decl_group => |decls| for (decls) |decl| try self.markEnvironmentLexicalNode(decl),
            else => return error.Unsupported,
        }
    }

    fn emitDeclareEnvironmentLexicalPattern(self: *Compiler, pattern: *const Node, immutable: bool) CompileError!void {
        try self.checkNesting();
        switch (pattern.*) {
            .identifier => |name| try self.emitDeclareEnvironmentLexicalName(name, immutable),
            .obj_pattern => |object| {
                for (object.props) |property| try self.emitDeclareEnvironmentLexicalPattern(property.target, immutable);
                if (object.rest) |rest| try self.emitDeclareEnvironmentLexicalPattern(rest, immutable);
            },
            .arr_pattern => |array| {
                for (array.elems) |element| if (element.target) |target|
                    try self.emitDeclareEnvironmentLexicalPattern(target, immutable);
                if (array.rest) |rest| try self.emitDeclareEnvironmentLexicalPattern(rest, immutable);
            },
            else => return error.Unsupported,
        }
    }

    /// Create the loop-head DeclarativeEnvironmentRecord with every binding in
    /// its TDZ before any initializer/RHS evaluation. def_lex modes 3/4 consume
    /// the placeholder and install the realm TDZ marker as let/const.
    fn emitDeclareEnvironmentLexicalNode(self: *Compiler, node: *const Node) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .var_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                _ = try self.chunk.emit(.load_undefined, 0);
                _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(decl.name), if (decl.kind == .@"const") 4 else 3);
            },
            .destructure_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                try self.emitDeclareEnvironmentLexicalPattern(decl.pattern, decl.kind == .@"const");
            },
            .decl_group => |decls| for (decls) |decl| try self.emitDeclareEnvironmentLexicalNode(decl),
            else => return error.Unsupported,
        }
    }

    fn emitLoadEnvironmentLexicalPattern(self: *Compiler, pattern: *const Node) CompileError!void {
        try self.checkNesting();
        switch (pattern.*) {
            .identifier => |name| _ = try self.chunk.emit(.load_var, try self.chunk.addName(name)),
            .obj_pattern => |object| {
                for (object.props) |property| try self.emitLoadEnvironmentLexicalPattern(property.target);
                if (object.rest) |rest| try self.emitLoadEnvironmentLexicalPattern(rest);
            },
            .arr_pattern => |array| {
                for (array.elems) |element| if (element.target) |target|
                    try self.emitLoadEnvironmentLexicalPattern(target);
                if (array.rest) |rest| try self.emitLoadEnvironmentLexicalPattern(rest);
            },
            else => return error.Unsupported,
        }
    }

    fn emitLoadEnvironmentLexicalNode(self: *Compiler, node: *const Node) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .var_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                _ = try self.chunk.emit(.load_var, try self.chunk.addName(decl.name));
            },
            .destructure_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                try self.emitLoadEnvironmentLexicalPattern(decl.pattern);
            },
            .decl_group => |decls| for (decls) |decl| try self.emitLoadEnvironmentLexicalNode(decl),
            else => return error.Unsupported,
        }
    }

    fn emitDefineEnvironmentLexicalPatternReverse(self: *Compiler, pattern: *const Node, immutable: bool) CompileError!void {
        try self.checkNesting();
        switch (pattern.*) {
            .identifier => |name| _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(name), if (immutable) 2 else 1),
            .obj_pattern => |object| {
                if (object.rest) |rest| try self.emitDefineEnvironmentLexicalPatternReverse(rest, immutable);
                var index = object.props.len;
                while (index > 0) {
                    index -= 1;
                    try self.emitDefineEnvironmentLexicalPatternReverse(object.props[index].target, immutable);
                }
            },
            .arr_pattern => |array| {
                if (array.rest) |rest| try self.emitDefineEnvironmentLexicalPatternReverse(rest, immutable);
                var index = array.elems.len;
                while (index > 0) {
                    index -= 1;
                    if (array.elems[index].target) |target|
                        try self.emitDefineEnvironmentLexicalPatternReverse(target, immutable);
                }
            },
            else => return error.Unsupported,
        }
    }

    fn emitDefineEnvironmentLexicalNodeReverse(self: *Compiler, node: *const Node) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .var_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(decl.name), if (decl.kind == .@"const") 2 else 1);
            },
            .destructure_decl => |decl| {
                if (decl.kind == .@"var") return error.Unsupported;
                try self.emitDefineEnvironmentLexicalPatternReverse(decl.pattern, decl.kind == .@"const");
            },
            .decl_group => |decls| {
                var index = decls.len;
                while (index > 0) {
                    index -= 1;
                    try self.emitDefineEnvironmentLexicalNodeReverse(decls[index]);
                }
            },
            else => return error.Unsupported,
        }
    }

    fn emitEnterEnvironmentLexicalNode(self: *Compiler, node: *const Node) CompileError!void {
        try self.emitEnterEnvironment();
        try self.emitDeclareEnvironmentLexicalNode(node);
    }

    fn emitDeclareEnvironmentLexicalName(self: *Compiler, name: []const u8, immutable: bool) CompileError!void {
        _ = try self.chunk.emit(.load_undefined, 0);
        _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(name), if (immutable) 4 else 3);
    }

    fn emitFreshEnvironmentLexicalName(self: *Compiler, name: []const u8, immutable: bool) CompileError!void {
        try self.emitExitEnvironment();
        try self.emitEnterEnvironment();
        try self.emitDeclareEnvironmentLexicalName(name, immutable);
    }

    fn emitFreshEnvironmentLexicalPattern(self: *Compiler, pattern: *const Node, immutable: bool) CompileError!void {
        try self.emitExitEnvironment();
        try self.emitEnterEnvironment();
        try self.emitDeclareEnvironmentLexicalPattern(pattern, immutable);
    }

    fn patternUsesEnvironment(self: *Compiler, pattern: *const Node) error{StackExhausted}!bool {
        try self.checkNesting();
        return switch (pattern.*) {
            .identifier => |name| switch (self.resolve(name)) {
                .environment => true,
                else => false,
            },
            .obj_pattern => |object| blk: {
                for (object.props) |property| if (!try self.patternUsesEnvironment(property.target)) break :blk false;
                if (object.rest) |rest| if (!try self.patternUsesEnvironment(rest)) break :blk false;
                break :blk true;
            },
            .arr_pattern => |array| blk: {
                for (array.elems) |element| if (element.target) |target|
                    if (!try self.patternUsesEnvironment(target)) break :blk false;
                if (array.rest) |rest| if (!try self.patternUsesEnvironment(rest)) break :blk false;
                break :blk true;
            },
            else => false,
        };
    }

    /// CreatePerIterationEnvironment for a classic for-head: snapshot the old
    /// bindings on the operand stack, replace the current Environment Record by
    /// a fresh child of the same outer environment, then initialize the fresh
    /// bindings in reverse stack order.
    fn emitRenewEnvironmentLexicalNode(self: *Compiler, node: *const Node) CompileError!void {
        try self.emitLoadEnvironmentLexicalNode(node);
        try self.emitExitEnvironment();
        try self.emitEnterEnvironment();
        try self.emitDefineEnvironmentLexicalNodeReverse(node);
    }

    fn nodeDeclaresLexical(node: *const Node, floor: usize) error{StackExhausted}!bool {
        if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
        return switch (node.*) {
            .var_decl => |decl| decl.kind != .@"var",
            .destructure_decl => |decl| decl.kind != .@"var",
            .decl_group => |decls| for (decls) |decl| {
                if (try nodeDeclaresLexical(decl, floor)) break true;
            } else false,
            else => false,
        };
    }

    /// Program body code (not a function, generator or async body, which
    /// have frames or Environment-backed activations of their own).
    fn compilingProgramBody(self: *const Compiler) bool {
        return self.mode == .program and self.scope == null;
    }

    /// Give the `let`/`const` names `declarations` introduce scratch slots for
    /// `region` when `programScratchNames` admits them; false leaves them to
    /// Environment Records. The caller pops the bindings when the region ends.
    fn enterProgramScratch(self: *Compiler, declarations: []const *Node, region: []const ?*const Node) CompileError!bool {
        if (!self.compilingProgramBody()) return false;
        const names = (try programScratchNames(self.arena, declarations, region, self.stack_floor)) orelse return false;
        for (names) |declaring| {
            try self.program_scratch.append(self.arena, .{ .name = declaring.var_decl.name, .slot = self.scratch_count });
            self.scratch_count += 1;
        }
        return true;
    }

    /// `enterProgramScratch` for a simple catch parameter: it is initialized
    /// on entry, so only closures, eval, `with`, destructuring writes and
    /// nested redeclarations in the catch block can tell it from a record.
    fn enterProgramScratchCatch(self: *Compiler, name: []const u8, catch_block: *Node) CompileError!bool {
        if (!self.compilingProgramBody()) return false;
        const floor = self.stack_floor;
        if (try anyNode(catch_block, DynamicScope{}, floor)) return false;
        if (try nameRefInClosure(catch_block, name, false, floor)) return false;
        if (try anyNode(catch_block, DeclaresName{ .name = name, .floor = floor }, floor)) return false;
        if (try anyNode(catch_block, PatternWritesName{ .name = name, .floor = floor }, floor)) return false;
        try self.program_scratch.append(self.arena, .{ .name = name, .slot = self.scratch_count });
        self.scratch_count += 1;
        return true;
    }

    const CaptureScope = struct {
        bindings: *SecureStringMapUnmanaged(SlotBinding),
        observable: bool = false,
    };

    fn pushLexicalScope(self: *Compiler) CompileError!void {
        if (self.scope) |scope| {
            // Reserve before changing either stack. Scope exit is infallible,
            // including the deferred exit of a rejected compilation.
            try self.capture_scopes.ensureUnusedCapacity(self.arena, 1);
            try self.active_capture_scopes.ensureUnusedCapacity(self.arena, 1);
            try scope.pushLexicalScopeAtDepth(self.arena, self.environment_depth);
            scope.lexical_scope_capture_proofs.items[scope.lexical_scope_capture_proofs.items.len - 1] = self.repeated_body_captures;
            self.active_capture_scopes.appendAssumeCapacity(self.capture_scopes.items.len);
            self.capture_scopes.appendAssumeCapacity(.{ .bindings = scope.currentLexicalScope() });
        }
    }

    fn popLexicalScope(self: *Compiler) void {
        if (self.scope) |scope| {
            _ = self.active_capture_scopes.pop().?;
            scope.popLexicalScope();
        }
    }

    /// A fallback/debugger may resolve any name visible at a closure's defining
    /// site, not just its syntactic free names. Mark the whole visible prefix.
    /// Once marked, its ancestors have already been marked too.
    fn observeCaptureScopes(self: *Compiler) void {
        var index = self.active_capture_scopes.items.len;
        while (index > 0) {
            index -= 1;
            const scope = &self.capture_scopes.items[self.active_capture_scopes.items[index]];
            if (scope.observable) break;
            scope.observable = true;
        }
    }

    fn finalizeFrameCaptureLayout(self: *Compiler) CompileError!void {
        std.debug.assert(self.active_capture_scopes.items.len == 0);
        var slots: std.ArrayListUnmanaged(u32) = .empty;
        // Lowering temporaries are invocation state, never lexical bindings a
        // child AST, direct eval or debugger can name. Catch/destructuring source
        // temporaries must not retain their operand after the activation ends.
        const function_scope = self.scope orelse return;
        for (function_scope.slot_names.items, 0..) |name, slot|
            if (!isUserVisibleBindingName(name)) try slots.append(self.arena, @intCast(slot));
        for (self.capture_scopes.items) |scope| {
            var bindings = scope.bindings.iterator();
            while (bindings.next()) |entry| {
                const binding = entry.value_ptr;
                if (!binding.environment and (!scope.observable or !binding.capturable))
                    try slots.append(self.arena, binding.slot);
            }
        }
        std.mem.sort(u32, slots.items, {}, std.sort.asc(u32));
        // Each lexical declaration gets its own physical slot. Scope aliases
        // must not introduce duplicate or out-of-frame exclusions.
        for (slots.items, 0..) |slot, index| {
            std.debug.assert(slot < self.chunk.local_count);
            std.debug.assert(index == 0 or slots.items[index - 1] < slot);
        }
        self.chunk.frame_capture_layout.uncaptured_slots = slots.items;
    }

    fn emitEnterEnvironment(self: *Compiler) CompileError!void {
        try self.emitEnterEnvironmentFlags(0);
    }

    fn emitEnterEnvironmentFlags(self: *Compiler, flags: u32) CompileError!void {
        _ = try self.chunk.emit(.enter_block, flags);
        self.environment_depth += 1;
    }

    fn emitExitEnvironment(self: *Compiler) CompileError!void {
        std.debug.assert(self.environment_depth > 0);
        _ = try self.chunk.emit(.exit_block, 0);
        self.environment_depth -= 1;
    }

    fn emitEnterClassEnvironment(self: *Compiler) CompileError!void {
        try self.emitEnterEnvironmentFlags(bc.block_environment_class);
    }

    fn emitExitClassEnvironment(self: *Compiler) CompileError!void {
        std.debug.assert(self.environment_depth > 0);
        _ = try self.chunk.emit(.exit_block, bc.block_environment_class);
        self.environment_depth -= 1;
    }

    // ---- statements -------------------------------------------------------

    fn planEnvironmentDeclarations(self: *Compiler, stmts: []*Node, params: []const ast.Param, arguments_needed: bool) CompileError!void {
        std.debug.assert(self.scope == null);
        var variables = FnScope{ .parent = null, .hash_state = self.hash_state, .names = .{ .state = self.hash_state } };
        for (stmts) |statement| try collectFunctionLocals(self.arena, &variables, statement, self.stack_floor);
        var functions: std.ArrayListUnmanaged([]const u8) = .empty;
        var function_names = SecureStringMapUnmanaged(void){ .state = self.hash_state };
        var lexical: std.ArrayListUnmanaged(bc.EnvironmentDeclarations.Lexical) = .empty;
        for (stmts) |statement| {
            if (annex_b.functionDeclaration(statement)) |declaration| {
                const name = declaration.func_decl.name;
                if (!function_names.contains(name)) try functions.append(self.arena, name);
                try function_names.put(self.arena, name, {});
            } else try self.collectEnvironmentLexical(statement, &lexical);
        }
        const Collector = struct {
            compiler: *Compiler,
            variables: *const FnScope,
            functions: *const SecureStringMapUnmanaged(void),
            names: std.ArrayListUnmanaged(bc.EnvironmentDeclarations.AnnexB) = .empty,

            pub fn add(collector: *@This(), declaration: *Node, name: []const u8) CompileError!void {
                const index = std.math.cast(u32, collector.names.items.len) orelse return error.Unsupported;
                try collector.names.append(collector.compiler.arena, .{
                    .name = name,
                    .create_binding = !collector.variables.names.contains(name) and !collector.functions.contains(name),
                });
                try collector.compiler.environment_annex_b.put(collector.compiler.arena, collector.compiler.hash_state, @intFromPtr(declaration), index);
            }
        };
        var collector = Collector{ .compiler = self, .variables = &variables, .functions = &function_names };
        if (!self.is_strict)
            try annex_b.collect(CompileError, self.arena, stmts, 0, params, arguments_needed, self.stack_floor, &collector);
        self.chunk.environment_declarations = .{
            .lexical = lexical.items,
            .functions = functions.items,
            .variables = variables.slot_names.items,
            .annex_b = collector.names.items,
            .is_script = self.mode == .program,
        };
        if (lexical.items.len != 0 or functions.items.len != 0 or variables.count != 0 or collector.names.items.len != 0)
            _ = try self.chunk.emit(.init_declarations, 0);
    }

    fn collectEnvironmentLexical(self: *Compiler, node: *Node, out: *std.ArrayListUnmanaged(bc.EnvironmentDeclarations.Lexical)) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .var_decl => |declaration| if (declaration.kind != .@"var")
                try out.append(self.arena, .{ .name = declaration.name, .immutable = declaration.kind == .@"const" }),
            .destructure_decl => |declaration| if (declaration.kind != .@"var") {
                const Collector = struct {
                    out: *std.ArrayListUnmanaged(bc.EnvironmentDeclarations.Lexical),
                    immutable: bool,
                    fn add(collector: *@This(), arena: std.mem.Allocator, name: []const u8) CompileError!void {
                        try collector.out.append(arena, .{ .name = name, .immutable = collector.immutable });
                    }
                };
                var collector = Collector{ .out = out, .immutable = declaration.kind == .@"const" };
                try collectPatternBindingNames(self.arena, declaration.pattern, &collector, self.stack_floor);
            },
            .decl_group => |group| for (group) |declaration| try self.collectEnvironmentLexical(declaration, out),
            .class_expr => |class| if (class.name.len != 0)
                try out.append(self.arena, .{ .name = class.name, .immutable = false }),
            else => {},
        }
    }

    fn emitEnvironmentLexicals(self: *Compiler, stmts: []*Node) CompileError!void {
        var lexical: std.ArrayListUnmanaged(bc.EnvironmentDeclarations.Lexical) = .empty;
        for (stmts) |statement| try self.collectEnvironmentLexical(statement, &lexical);
        for (lexical.items) |binding| try self.emitDeclareEnvironmentLexicalName(binding.name, binding.immutable);
    }

    fn environmentBlockNeedsRecord(stmts: []*Node, floor: usize) error{StackExhausted}!bool {
        for (stmts) |statement| {
            if (annex_b.functionDeclaration(statement) != null or try nodeDeclaresLexical(statement, floor) or statement.* == .class_expr) return true;
        }
        return false;
    }

    fn compileEnvironmentBody(self: *Compiler, stmts: []*Node) CompileError!void {
        try self.emitHoistedFunctions(stmts, true);
        for (self.chunk.environment_declarations.variables) |name| {
            _ = try self.chunk.emit(.load_undefined, 0);
            _ = try self.chunk.emitAB(.def_var, try self.chunk.addName(name), 0);
        }
        // Wrap generator/async bodies with top-level `using`/`await using` in a
        // disposal finally handler so normal exit, throw, return, and suspended
        // `.return()`/`.throw()` all execute sync or async DisposeResources.
        const disposable_scope = try stmtListHasDisposableDecl(stmts, self.stack_floor);
        const await_using_count = if (disposable_scope and self.in_async) try stmtListAwaitUsingDeclCount(stmts, self.stack_floor) else 0;
        const none = std.math.maxInt(u32);
        var dispose_handler: ?usize = null;
        if (disposable_scope) {
            dispose_handler = try self.emitPushHandler(.push_handler, none, none);
            self.finally_depth += 1;
        }
        try self.compileHoistedStmtList(stmts);
        if (dispose_handler) |handler| {
            self.finally_depth -= 1;
            try self.emitPopHandler();
            _ = try self.chunk.emit(.push_completion, 0);
            self.chunk.code.items[handler].b = @intCast(self.chunk.here());
            if (await_using_count == 0) {
                _ = try self.chunk.emit(.dispose_scope_completion, 0);
            } else {
                try self.emitAsyncDisposeRegion(await_using_count);
            }
            _ = try self.chunk.emit(.end_finally, 0);
        }
    }

    /// BlockDeclarationInstantiation runs before source-order evaluation. A
    /// switch uses this for the entire CaseBlock before testing any clause.
    fn emitHoistedFunctions(self: *Compiler, stmts: []*Node, variable_scope: bool) CompileError!void {
        var last_declarations = SecureStringMapUnmanaged(usize){ .state = self.hash_state };
        if (variable_scope) for (stmts, 0..) |statement, index| {
            if (annex_b.functionDeclaration(statement)) |declaration|
                try last_declarations.put(self.arena, declaration.func_decl.name, index);
        };
        for (stmts, 0..) |statement, index| if (annex_b.functionDeclaration(statement)) |declaration| {
            const function = declaration.func_decl;
            // Variable-scope instantiation selects only the last declaration
            // per name, preserving its source position (observable key order).
            if (variable_scope and last_declarations.get(function.name).? != index) continue;
            const fi = try self.compileFunction(declaration, function, false);
            _ = try self.chunk.emit(.make_closure, fi);
            if (self.scope == null)
                _ = try self.chunk.emitAB(if (variable_scope) .def_var else .def_lex, try self.chunk.addName(function.name), if (variable_scope) 3 else 1)
            else
                try self.emitDefineForce(function.name);
        };
    }

    fn emitAnnexBUpdate(self: *Compiler, declaration: *Node) CompileError!void {
        const scope = self.scope orelse {
            if (self.environment_annex_b.get(self.hash_state, @intFromPtr(declaration))) |index|
                _ = try self.chunk.emit(.copy_annex_b, index);
            return;
        };
        const variable_slot = scope.annex_b_variables.get(scope.hash_state, @intFromPtr(declaration)) orelse return;
        // B.3.2: GetBindingValue from this block's lexical record, then
        // SetMutableBinding on the function's VariableEnvironment directly.
        // Neither operation is ResolveBinding through an outer with object.
        const name = declaration.func_decl.name;
        const binding = scope.currentLexicalScope().get(name) orelse return error.Unsupported;
        if (binding.environment)
            _ = try self.chunk.emit(.load_var, try self.chunk.addName(name))
        else
            _ = try self.chunk.emit(.load_local, binding.slot);
        _ = try self.chunk.emit(.store_local, variable_slot);
        _ = try self.chunk.emit(.pop, 0);
    }

    fn compileHoistedStmtList(self: *Compiler, stmts: []*Node) CompileError!void {
        for (stmts) |s| {
            if (annex_b.functionDeclaration(s)) |declaration| {
                try self.emitAnnexBUpdate(declaration);
                continue;
            }
            try self.compileStmt(s);
        }
    }

    fn compileStmtList(self: *Compiler, stmts: []*Node) CompileError!void {
        try self.emitHoistedFunctions(stmts, false);
        try self.compileHoistedStmtList(stmts);
    }

    fn compileNamedExpr(self: *Compiler, node: *Node, name: ?[]const u8) CompileError!void {
        if (name) |inferred_name| {
            if (node.* == .class_expr and node.class_expr.name.len == 0)
                return self.compileClass(node, inferred_name, false);
        }
        try self.compileExpr(node);
        if (name) |inferred_name| try self.emitNamedEval(node, inferred_name);
    }

    /// Function NamedEvaluation has no intervening user effects. Class names
    /// instead enter ClassDefinitionEvaluation through compileNamedExpr.
    fn emitNamedEval(self: *Compiler, value_node: *const Node, name: []const u8) CompileError!void {
        const anon = switch (value_node.*) {
            .function => |f| f.name.len == 0,
            .func_decl => |f| f.name.len == 0,
            else => false,
        };
        if (anon) _ = try self.chunk.emit(.name_anon, try self.chunk.addName(name));
    }

    fn literalFunctionFlags(node: *const Node) u32 {
        if (node.* != .function) return 0;
        const function = node.function;
        return (if (function.is_method) bc.literal_function_method else @as(u32, 0)) |
            (if (function.name.len == 0) bc.literal_function_anonymous else @as(u32, 0));
    }

    fn compileStmt(self: *Compiler, node: *Node) CompileError!void {
        try self.checkNesting();
        if (self.debug_checkpoints) try self.chunk.markDebugStatement(node);
        switch (node.*) {
            .var_decl => |d| {
                // FunctionDeclarationInstantiation already created every
                // function-scoped `var` as undefined (or as the existing
                // parameter value). A declaration without an initializer has
                // no runtime assignment and must not erase that parameter.
                if (d.kind == .@"var" and d.init == null) return;
                // BindingIdentifier evaluation creates the Reference before the
                // initializer. Only an activation-local Environment Record can
                // shadow this function's hoisted `var`, so ordinary declarations
                // retain their direct frame/global path.
                const binding_reference = if (d.kind == .@"var" and d.init != null and (self.scope == null or self.environment_depth != 0))
                    try self.bindingReferencePlan(d.name)
                else
                    null;
                if (d.init) |init_node| {
                    try self.compileNamedExpr(init_node, d.name);
                } else {
                    _ = try self.chunk.emit(.load_undefined, 0);
                }
                // `using x = v;` / `await using x = v;`: keep a copy of the resource
                // to register for DisposeResources at the variable scope's exit.
                if (d.dispose != 0) _ = try self.chunk.emit(.dup, 0);
                if (binding_reference) |reference|
                    try self.emitStoreBindingReference(reference)
                else
                    try self.emitDefineKind(d.name, d.kind, d.init != null);
                // A `for (using x = …;;)` head registers into the loop's resource
                // scope beneath its lexical head environment (see compileFor).
                if (d.dispose != 0) _ = try self.chunk.emitAB(.register_disposable, if (d.dispose == 2) 1 else 0, self.disposable_register_depth);
            },
            .destructure_decl => |d| {
                const environment_pattern = d.kind != .@"var" and
                    (self.scope == null or try self.patternUsesEnvironment(d.pattern));
                try self.compileExpr(d.init);
                const src = try self.freshActivationTemp();
                try self.emitDefineActivationTemp(src);
                const mode: PatternMode = if (environment_pattern)
                    .{ .environment_lexical = d.kind == .@"const" }
                else if (d.kind == .@"var")
                    .var_declaration
                else
                    .lexical;
                // A var pattern inside a lexical block still targets the
                // variable record. Native Reference plans preserve that target
                // across getters/defaults and suspension in either storage mode.
                try self.compilePattern(d.pattern, src, mode);
            },
            .func_decl => |fnode| {
                // A bare Annex B IfStatement declaration has an implicit block.
                // Only the entered branch initializes its lexical/legacy pair.
                try self.pushLexicalScope();
                defer self.popLexicalScope();
                const captured_environment = self.scope == null or if (self.repeated_body_captures) |captures|
                    try repeatedBodyNodeNeedsEnvironment(node, captures, self.stack_floor)
                else
                    false;
                if (self.repeated_body_captures) |captures|
                    try self.predeclareRepeatedBodyNode(node, captures)
                else
                    try self.predeclareLexicalNode(node);
                if (captured_environment) {
                    try self.emitEnterEnvironment();
                    if (self.scope != null) try self.emitDeclareRepeatedBodyNode(node, self.repeated_body_captures.?);
                }
                const fi = try self.compileFunction(node, fnode, false);
                _ = try self.chunk.emit(.make_closure, fi);
                if (self.scope == null)
                    _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(fnode.name), 1)
                else
                    try self.emitDefineForce(fnode.name);
                try self.emitAnnexBUpdate(node);
                if (captured_environment) try self.emitExitEnvironment();
            },
            .return_stmt => |maybe| {
                // A `return` that crosses a PENDING finally (one not currently
                // executing) must run it first: `abrupt_return` unwinds the
                // handler stack, runs each finally carrying a return completion,
                // and returns once they finish — a bare `ret` would skip it. A
                // return directly in a finally BODY crosses only enclosing
                // finallys, so `finally_depth > active_finally` is the real
                // "pending finally to run" test (not `finally_depth > 0`).
                if (self.finally_depth > self.active_finally) {
                    if (maybe) |e| {
                        try self.compileExpr(e);
                        if (self.in_generator and self.in_async) _ = try self.chunk.emit(.await_op, 0);
                    } else {
                        _ = try self.chunk.emit(.load_undefined, 0);
                    }
                    _ = try self.chunk.emit(.abrupt_return, 0);
                } else if (maybe) |e| {
                    if (!self.in_generator and !self.in_async) {
                        try self.compileTailExpr(e);
                    } else {
                        try self.compileExpr(e);
                        if (self.in_generator and self.in_async) _ = try self.chunk.emit(.await_op, 0);
                        _ = try self.chunk.emit(.ret, 0);
                    }
                } else {
                    _ = try self.chunk.emit(.ret_undef, 0);
                }
            },
            .expr_stmt => |e| {
                // A function-body string ExpressionStatement is discarded.
                // Keep the two-instruction checkpoint/step shape for statement
                // hooks, but do not retain the `"use strict"` StringCell as a
                // movable constant: that otherwise makes every dynamically
                // strict call body ineligible for the native optimizer even
                // though the directive has no runtime value in function mode.
                if (self.mode == .function and e.* == .string and std.mem.eql(u8, e.string, "use strict"))
                    _ = try self.chunk.emit(.load_undefined, 0)
                else
                    try self.compileExpr(e);
                // TryStatement evaluation keeps the try/catch completion when a
                // finally completes normally; the finally body's own statement
                // values are discarded. `active_finally` is compile-time region
                // state, so no runtime completion scratch is introduced here.
                _ = try self.chunk.emit(if (self.mode == .program and self.active_finally == 0) .set_acc else .pop, 0);
            },
            .private_field_def => |field| {
                if (!self.in_field_initializer) return error.Unsupported;
                try self.compileExpr(field.value);
                _ = try self.chunk.emit(.init_private_field, try self.chunk.addName(field.name));
                _ = try self.chunk.emit(.pop, 0);
            },
            .debugger_stmt => {
                self.observeCaptureScopes();
                _ = try self.chunk.emit(.nop, 0);
            },
            .block => |stmts| {
                if (node == self.environment_function_body) {
                    try self.compileEnvironmentBody(stmts);
                    return;
                }
                try self.pushLexicalScope();
                defer self.popLexicalScope();
                const scratch_mark = self.program_scratch.items.len;
                defer self.program_scratch.shrinkRetainingCapacity(scratch_mark);
                const scratch_block = blk: {
                    if (!self.compilingProgramBody()) break :blk false;
                    const region = try self.arena.alloc(?*const Node, stmts.len);
                    for (region, stmts) |*slot, statement| slot.* = statement;
                    break :blk try self.enterProgramScratch(stmts, region);
                };
                const repeated_captures = self.repeated_body_captures;
                const captured_environment = if (scratch_block)
                    false
                else if (self.scope == null)
                    try environmentBlockNeedsRecord(stmts, self.stack_floor)
                else if (repeated_captures) |captures|
                    try repeatedBodyListNeedsEnvironment(stmts, captures, self.stack_floor)
                else
                    false;
                const function_body = if (self.scope) |scope| node == scope.function_body else false;
                for (stmts) |statement| {
                    if (function_body and annex_b.functionDeclaration(statement) != null) continue;
                    if (repeated_captures) |captures|
                        try self.predeclareRepeatedBodyNode(statement, captures)
                    else
                        try self.predeclareLexicalNode(statement);
                }
                // A block with `using` declarations owns a declarative Environment
                // Record for its resources in both env mode and frame mode (a
                // frame-mode block's own lexicals stay in slots; the record only
                // carries what `register_disposable` appends).
                const disposable_scope = try stmtListHasDisposableDecl(stmts, self.stack_floor);
                const await_using_count = if (disposable_scope and self.in_async) try stmtListAwaitUsingDeclCount(stmts, self.stack_floor) else 0;
                if (disposable_scope) try self.emitEnterEnvironment();
                if (captured_environment and !disposable_scope) {
                    try self.emitEnterEnvironment();
                }
                if (captured_environment and self.compilingProgramBody() and self.loops.items.len != 0)
                    self.chunk.program_repeats_environments = true;
                if (scratch_block) {
                    // Each declaration initializes its scratch slot when it runs.
                } else if (self.scope == null) {
                    try self.emitEnvironmentLexicals(stmts);
                } else if (captured_environment) try self.emitDeclareRepeatedBodyList(stmts, repeated_captures.?);
                try self.emitLexicalInitializersForList(stmts);
                // DisposeResources runs on EVERY exit of the block — normal,
                // break/continue/return, or throw — with the block's completion
                // threaded through so a disposal error can wrap it in a
                // SuppressedError. That is a finally: the body runs under a
                // handler whose finally region disposes and then re-dispatches
                // the pending completion, and `finally_depth` is raised so
                // break/continue/return inside lower as `abrupt_*` and unwind
                // through it.
                const none = std.math.maxInt(u32);
                var dispose_handler: ?usize = null;
                if (disposable_scope) {
                    dispose_handler = try self.emitPushHandler(.push_handler, none, none);
                    self.finally_depth += 1;
                }
                try self.compileStmtList(stmts);
                if (dispose_handler) |handler| {
                    self.finally_depth -= 1;
                    try self.emitPopHandler();
                    _ = try self.chunk.emit(.push_completion, 0);
                    self.chunk.code.items[handler].b = @intCast(self.chunk.here());
                    if (await_using_count == 0) {
                        _ = try self.chunk.emit(.dispose_scope_completion, 0);
                    } else {
                        try self.emitAsyncDisposeRegion(await_using_count);
                    }
                    _ = try self.chunk.emit(.end_finally, 0);
                }
                if (captured_environment and !disposable_scope) try self.emitExitEnvironment();
                if (disposable_scope) try self.emitExitEnvironment();
            },
            .decl_group => |stmts| try self.compileStmtList(stmts),
            .if_stmt => |s| try self.compileIf(s.cond, s.consequent, s.alternate),
            .while_stmt => |s| try self.compileWhile(s.cond, s.body),
            .do_while_stmt => |s| try self.compileDoWhile(s.body, s.cond),
            .for_stmt => |f| try self.compileFor(f.init, f.cond, f.update, f.body),
            .break_stmt, .continue_stmt => |label| {
                const is_break = node.* == .break_stmt;
                const loop = (if (is_break) self.currentBreakTarget(label) else self.currentContinueTarget(label)) orelse
                    return error.Unsupported;
                // Every handler pushed since the target was entered belongs to a
                // construct this jump exits, so it is popped, and each one that
                // carries a finally runs first: `abrupt_*` unwinds exactly that
                // many handlers, then jumps to the (patched) target. Only discard
                // active finally records inline when `to_pop == 0`; when inner
                // handlers remain, popping early would shrink `exec.stack` below
                // the inner handler's `stack_depth`.
                const to_pop = self.handler_depth - loop.handler_depth;
                if (to_pop == 0) try self.emitDiscardActiveFinallyRecords(loop);
                const op: bc.Op = if (to_pop > 0)
                    (if (is_break) .abrupt_break else .abrupt_continue)
                else if (self.environment_depth > loop.environment_depth)
                    .jump_env
                else
                    .jump;
                const operand = if (to_pop > 0) try self.abruptJumpOperand(loop) else loop.environment_depth;
                const j = try self.chunk.emitAB(op, 0, operand);
                try (if (is_break) &loop.breaks else &loop.continues).append(self.arena, j);
            },
            .switch_stmt => |sw| try self.compileSwitch(sw.disc, sw.cases),
            .throw_stmt => |e| {
                try self.compileExpr(e);
                _ = try self.chunk.emit(.throw_op, 0);
            },
            .for_in => |f| {
                if ((f.is_await or f.dispose == 2) and !self.in_async) return error.Unsupported;
                try self.compileForOf(f.decl_kind, f.target, f.var_init, f.iterable, f.body, !f.is_of, f.is_await, f.dispose);
            },
            .try_stmt => |t| try self.compileTry(t),
            .labeled_stmt => |l| {
                const target = try self.pushLabel(l.label, try labeledStatementTargetsIteration(l.body, self.stack_floor));
                try self.compileStmt(l.body);
                for (target.breaks.items) |j| self.chunk.patchToHere(j);
                self.popLoop();
            },
            .with_stmt => |w| {
                self.observeCaptureScopes();
                // ECMA-262 WithStatement restores the outer environment for
                // every completion. Jumps carry their target environment depth,
                // handlers retain the exact unwind prefix, and function exit
                // restores the caller's activation.
                try self.compileExpr(w.obj);
                _ = try self.chunk.emit(.enter_with, 0);
                self.environment_depth += 1;
                self.with_depth += 1;
                try self.compileStmt(w.body);
                _ = try self.chunk.emit(.exit_with, 0);
                self.with_depth -= 1;
                self.environment_depth -= 1;
            },
            else => return error.Unsupported,
        }
    }

    fn catchPatternUsesEnvironment(self: *Compiler, pattern: *Node, catch_block: *Node) bool {
        if (self.scope == null) return true;
        _ = catch_block;
        return if (self.repeated_body_captures) |captures| captures.catchPatternCaptured(pattern) else false;
    }

    /// Create every catch-pattern binding before BindingInitialization begins.
    /// Captured bindings need a real Environment Record so repeated catches give
    /// closures fresh cells; uncaptured function-local bindings stay in checked
    /// frame slots and are reset to TDZ on every entry.
    fn prepareCatchPattern(self: *Compiler, pattern: *Node, catch_block: *Node) CompileError!bool {
        // A program catch binding nothing else can observe lives in a scratch
        // slot: entering the catch then allocates nothing, so an allocation
        // failure in the try block (a heap-limit OutOfMemoryError) can still
        // land in it, as on the tree-walker, which reserves its catch record.
        if (pattern.* == .identifier and try self.enterProgramScratchCatch(pattern.identifier, catch_block)) return false;
        const environment = self.catchPatternUsesEnvironment(pattern, catch_block);
        if (environment) {
            try self.markEnvironmentLexicalPattern(pattern, false);
            // Annex B.3.5 exempts only a simple catch BindingIdentifier from
            // sloppy eval declaration conflicts, including captured catches.
            try self.emitEnterEnvironmentFlags(if (pattern.* == .identifier) bc.block_environment_simple_catch else 0);
            // A lone identifier is initialized immediately from the incoming
            // exception and cannot observe its own pre-initialization state.
            // Destructuring defaults/computed keys can observe sibling TDZs, so
            // only patterns need the predeclared marker-backed bindings.
            if (pattern.* != .identifier)
                try self.emitDeclareEnvironmentLexicalPattern(pattern, false);
        } else if (pattern.* == .identifier) {
            // A simple catch binding has no initializer expression that can
            // observe another binding in the catch scope, so it needs no TDZ
            // sentinel in a function-local frame slot.
            const scope = self.scope.?;
            _ = try scope.addLexical(self.arena, pattern.identifier, false);
            scope.markCurrentLexicalScopeCatchParameter();
        } else {
            try self.predeclareCheckedLexicalPattern(pattern, false);
            try self.emitLexicalInitializersForPattern(pattern);
        }
        return environment;
    }

    /// Consume the catch value on top of the operand stack and initialize a
    /// destructuring catch parameter from it in spec evaluation order.
    fn compileCatchPattern(self: *Compiler, pattern: *Node, environment: bool) CompileError!void {
        const source = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(source);
        const mode: PatternMode = if (environment) .{ .environment_lexical = false } else .lexical;
        if (pattern.* == .identifier)
            try self.compilePatternTarget(pattern, source, mode)
        else
            try self.compilePattern(pattern, source, mode);
    }

    /// `try { B } [catch (binding) { C }] [finally { F }]` for the generator
    /// VM. A handler records the catch and/or finally targets; the VM unwinds to
    /// it on a throw. Catch BindingInitialization is emitted as ordinary
    /// bytecode, including defaults, computed keys, nested patterns and rest.
    fn compileTry(self: *Compiler, t: *const ast.TryNode) CompileError!void {
        const none = std.math.maxInt(u32);

        if (t.finally_block == null) {
            // try/catch (no finally) — handler with a catch arm only.
            const catch_block = t.catch_block orelse return error.Unsupported;
            const ph = try self.emitPushHandler(.push_handler, none, none);
            self.try_depth += 1;
            try self.compileStmt(t.block);
            self.try_depth -= 1;
            try self.emitPopHandler();
            const skip = try self.chunk.emit(.jump, 0);
            self.chunk.code.items[ph].a = @intCast(self.chunk.here());
            {
                try self.pushLexicalScope();
                defer self.popLexicalScope();
                const scratch_mark = self.program_scratch.items.len;
                defer self.program_scratch.shrinkRetainingCapacity(scratch_mark);
                if (t.catch_param) |p| {
                    const environment = try self.prepareCatchPattern(p, catch_block);
                    try self.compileCatchPattern(p, environment);
                    try self.compileStmt(catch_block);
                    if (environment) try self.emitExitEnvironment();
                } else {
                    _ = try self.chunk.emit(.pop, 0);
                    try self.compileStmt(catch_block);
                }
            }
            self.chunk.patchToHere(skip);
            return;
        }

        // A finally is present. Abrupt control flow carries both its eventual
        // target PC and target lexical-environment depth through the handler.
        self.finally_depth += 1;
        defer self.finally_depth -= 1;

        const ph = try self.emitPushHandler(.push_handler, none, none); // catch/finally patched below
        try self.compileStmt(t.block);
        try self.emitPopHandler();
        _ = try self.chunk.emit(.push_completion, 0); // normal completion of the try body
        const to_fin_normal = try self.chunk.emit(.jump, 0);

        var catch_start: ?usize = null;
        var ph2: ?usize = null;
        if (t.catch_block) |cb| {
            try self.pushLexicalScope();
            defer self.popLexicalScope();
            const scratch_mark = self.program_scratch.items.len;
            defer self.program_scratch.shrinkRetainingCapacity(scratch_mark);
            catch_start = self.chunk.here();
            var catch_environment = false;
            if (t.catch_param) |p| {
                // BindingInitialization may allocate or call user code and throw.
                // Install the finally-only handler first. The catch-specific form
                // records the depth below the incoming exception, which the
                // binding consumes, so every abrupt completion resumes the
                // finally with a clean operand stack.
                ph2 = try self.emitPushHandler(.push_handler_catch, none, none);
                catch_environment = try self.prepareCatchPattern(p, cb);
                try self.compileCatchPattern(p, catch_environment);
                try self.compileStmt(cb);
                try self.emitPopHandler();
                if (catch_environment) try self.emitExitEnvironment();
            } else {
                _ = try self.chunk.emit(.pop, 0);
                ph2 = try self.emitPushHandler(.push_handler, none, none);
                try self.compileStmt(cb);
                try self.emitPopHandler();
            }
            _ = try self.chunk.emit(.push_completion, 0); // normal completion of the catch body
        }

        const fin = self.chunk.here();
        self.chunk.patchTo(to_fin_normal, fin);
        self.chunk.code.items[ph].a = if (catch_start) |cs| @intCast(cs) else none; // throw → catch, else finally
        self.chunk.code.items[ph].b = @intCast(fin);
        if (ph2) |p2| self.chunk.code.items[p2].b = @intCast(fin);
        // We are now compiling the finally BODY: mark it active (see
        // `active_finally`) so a tail `return f()` directly in the finally is a
        // proper tail call (test262 tco-finally / tco-catch-finally) rather than
        // an abrupt_return that grows the native stack — WITHOUT lowering
        // `finally_depth`, which break/continue inside the finally still need for
        // correct abrupt-vs-plain lowering against enclosing loops.
        self.active_finally += 1;
        {
            defer self.active_finally -= 1;
            try self.compileStmt(t.finally_block.?);
        }
        _ = try self.chunk.emit(.end_finally, 0);
    }

    /// `switch (disc) { case t: ... default: ... }` — evaluate the discriminant
    /// once, then a chain of strict-equality tests jumping to each clause body
    /// (fall-through preserved). `break` exits via the switch's break list;
    /// `default` is taken only after every case test fails.
    fn compileSwitch(self: *Compiler, disc: *Node, cases: []const ast.SwitchCase) CompileError!void {
        try self.compileExpr(disc);
        const d = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(d);

        try self.pushLexicalScope();
        defer self.popLexicalScope();
        const repeated_captures = self.repeated_body_captures;
        var captured_environment = false;
        var disposable_scope = false;
        var await_using_count: usize = 0;
        for (cases) |case| {
            if (try stmtListHasDisposableDecl(case.body, self.stack_floor)) {
                disposable_scope = true;
                if (self.in_async) await_using_count += try stmtListAwaitUsingDeclCount(case.body, self.stack_floor);
            }
            if (self.scope == null) {
                captured_environment = captured_environment or try environmentBlockNeedsRecord(case.body, self.stack_floor);
                continue;
            }
            if (repeated_captures) |captures| {
                try self.predeclareRepeatedBodyList(case.body, captures);
                captured_environment = captured_environment or try repeatedBodyListNeedsEnvironment(case.body, captures, self.stack_floor);
            } else try self.predeclareLexicalList(case.body);
        }

        // The whole CaseBlock is one lexical scope. Its bindings enter the TDZ
        // after discriminant evaluation but before any case-test evaluation.
        const needs_env = captured_environment or disposable_scope;
        if (needs_env) {
            try self.emitEnterEnvironment();
            if (captured_environment) {
                for (cases) |case| {
                    if (self.scope == null)
                        try self.emitEnvironmentLexicals(case.body)
                    else
                        try self.emitDeclareRepeatedBodyList(case.body, repeated_captures.?);
                }
            }
        }
        if (self.scope != null) for (cases) |case| try self.emitLexicalInitializersForList(case.body);
        // Instantiate the whole CaseBlock, including clauses that never execute.
        for (cases) |case| try self.emitHoistedFunctions(case.body, false);

        const none = std.math.maxInt(u32);
        var dispose_handler: ?usize = null;
        if (disposable_scope) {
            dispose_handler = try self.emitPushHandler(.push_handler, none, none);
            self.finally_depth += 1;
        }

        const sw = try self.pushLoop();
        sw.is_switch = true;
        const body_jumps = try self.arena.alloc(usize, cases.len);
        const default_marker = std.math.maxInt(usize);
        for (cases, 0..) |c, i| {
            if (c.@"test") |t| {
                try self.emitLoadActivationTemp(d);
                try self.compileExpr(t);
                _ = try self.chunk.emit(.eq_strict, 0);
                _ = try self.chunk.emit(.not, 0); // jump_if_false jumps when equal
                body_jumps[i] = try self.chunk.emit(.jump_if_false, 0);
            } else {
                body_jumps[i] = default_marker; // the `default:` clause
            }
        }
        // No case matched: jump to the default clause (if any) or past the end.
        const to_default = try self.chunk.emit(.jump, 0);
        var default_target: ?usize = null;
        for (cases, 0..) |c, i| {
            if (body_jumps[i] == default_marker) {
                default_target = self.chunk.here();
            } else {
                self.chunk.patchToHere(body_jumps[i]);
            }
            try self.compileHoistedStmtList(c.body);
        }
        const end = self.chunk.here();
        self.chunk.patchTo(to_default, default_target orelse end);
        for (sw.breaks.items) |j| self.chunk.patchTo(j, end);
        self.popLoop();
        if (dispose_handler) |handler| {
            self.finally_depth -= 1;
            try self.emitPopHandler();
            _ = try self.chunk.emit(.push_completion, 0);
            self.chunk.code.items[handler].b = @intCast(self.chunk.here());
            if (await_using_count == 0) {
                _ = try self.chunk.emit(.dispose_scope_completion, 0);
            } else {
                try self.emitAsyncDisposeRegion(await_using_count);
            }
            _ = try self.chunk.emit(.end_finally, 0);
        }
        if (needs_env) try self.emitExitEnvironment();
    }

    fn compileIf(self: *Compiler, cond: *Node, consequent: *Node, alternate: ?*Node) CompileError!void {
        try self.compileExpr(cond);
        const to_else = try self.chunk.emit(.jump_if_false, 0);
        try self.compileStmt(consequent);
        if (alternate) |alt| {
            const to_end = try self.chunk.emit(.jump, 0);
            self.chunk.patchToHere(to_else);
            try self.compileStmt(alt);
            self.chunk.patchToHere(to_end);
        } else {
            self.chunk.patchToHere(to_else);
        }
    }

    fn compileRepeatedBody(self: *Compiler, body: *Node) CompileError!void {
        if (self.scope == null) return self.compileStmt(body);
        var captures = try RepeatedBodyCaptures.init(self.arena, self.hash_state, body, self.stack_floor);
        // The empty result is still a proof: frame-backed lexical values cannot
        // become captures merely because the body creates an unrelated function.
        if (captures.any() and !try repeatedBodyCapturesSupported(body, &captures, self.stack_floor)) return error.Unsupported;
        const saved_captures = self.repeated_body_captures;
        self.repeated_body_captures = &captures;
        defer self.repeated_body_captures = saved_captures;
        try self.compileStmt(body);
    }

    fn compileWhile(self: *Compiler, cond: *Node, body: *Node) CompileError!void {
        const loop = try self.pushLoop();
        const cond_at = self.chunk.here();
        try self.compileExpr(cond);
        const to_end = try self.chunk.emit(.jump_if_false, 0);
        try self.compileRepeatedBody(body);
        _ = try self.chunk.emit(.jump, @intCast(cond_at));
        self.chunk.patchToHere(to_end);
        // `continue` re-tests the condition.
        for (loop.continues.items) |j| self.chunk.patchTo(j, cond_at);
        for (loop.breaks.items) |j| self.chunk.patchToHere(j);
        self.popLoop();
    }

    fn compileDoWhile(self: *Compiler, body: *Node, cond: *Node) CompileError!void {
        const loop = try self.pushLoop();
        const top = self.chunk.here();
        try self.compileRepeatedBody(body);
        const cont_at = self.chunk.here(); // `continue` re-tests the condition
        try self.compileExpr(cond);
        const to_end = try self.chunk.emit(.jump_if_false, 0);
        _ = try self.chunk.emit(.jump, @intCast(top));
        self.chunk.patchToHere(to_end);
        for (loop.continues.items) |j| self.chunk.patchTo(j, cont_at);
        for (loop.breaks.items) |j| self.chunk.patchToHere(j);
        self.popLoop();
    }

    fn compileFor(self: *Compiler, init_node: ?*Node, cond: ?*Node, update: ?*Node, body: *Node) CompileError!void {
        // A captured lexical head uses a real declarative Environment Record:
        // closures capture that record, and the update edge replaces it with a
        // value-copied record per CreatePerIterationEnvironment. Uncaptured heads
        // retain O(1) frame slots. Environment-backed patterns lower their
        // defaults and computed keys as bytecode in the active binding scope.
        // `for (using x = …;;)`: ForLoopEvaluation disposes loopEnv's resources
        // once, after ForBodyEvaluation, with the loop's completion — a finally
        // around the whole statement. The per-iteration copies replace the
        // lexical head record, so the resource is registered one record down,
        // in a scope entered before the head. An `await using` head disposes
        // through the awaiting region instead; it only parses in an async body,
        // so a non-async activation seeing one is a context the compiler does
        // not model and tree-walks.
        const head_await_using_count = if (init_node) |ini| try stmtAwaitUsingDeclCount(ini, self.stack_floor) else 0;
        if (head_await_using_count != 0 and !self.in_async) return error.Unsupported;
        const head_using = if (init_node) |ini| try stmtHasDisposableDecl(ini, self.stack_floor) else false;
        const none = std.math.maxInt(u32);
        var head_dispose_handler: ?usize = null;
        if (head_using) {
            try self.emitEnterEnvironment();
            head_dispose_handler = try self.emitPushHandler(.push_handler, none, none);
            self.finally_depth += 1;
        }
        const scratch_mark = self.program_scratch.items.len;
        const scratch_head = if (init_node) |ini| try self.enterProgramScratch(&.{ini}, &.{ ini, cond, update, body }) else false;
        defer self.program_scratch.shrinkRetainingCapacity(scratch_mark);
        const captured_head = if (scratch_head) false else if (init_node) |ini|
            if (self.scope == null) try nodeDeclaresLexical(ini, self.stack_floor) else try forLoopCapturesLexical(self.arena, self.hash_state, ini, cond, update, body, self.stack_floor)
        else
            false;
        if (captured_head and !try loopHeadSupportsEnvironment(init_node.?, self.stack_floor))
            return error.Unsupported;
        if (captured_head and self.compilingProgramBody()) self.chunk.program_repeats_environments = true;
        const lexical_scope = if (init_node) |init| try nodeDeclaresLexical(init, self.stack_floor) else false;
        if (lexical_scope) {
            try self.pushLexicalScope();
            if (captured_head)
                try self.markEnvironmentLexicalNode(init_node.?)
            else
                try self.predeclareLexicalNode(init_node.?);
        }
        defer if (lexical_scope) self.popLexicalScope();
        if (captured_head) try self.emitEnterEnvironmentLexicalNode(init_node.?);
        if (init_node) |ini| {
            if (!captured_head) try self.emitLexicalInitializersForNode(ini);
            // The init clause is a declaration statement (var_decl, or a group of
            // them for multiple declarators) or a bare expression.
            if (ini.* == .var_decl or ini.* == .destructure_decl or ini.* == .block or ini.* == .decl_group) {
                const saved_register_depth = self.disposable_register_depth;
                self.disposable_register_depth = if (head_using and captured_head) 1 else 0;
                defer self.disposable_register_depth = saved_register_depth;
                try self.compileStmt(ini);
            } else {
                try self.compileExpr(ini);
                _ = try self.chunk.emit(.pop, 0);
            }
        }
        // ForBodyEvaluation step 2: CreatePerIterationEnvironment runs ONCE
        // before the first test, not only on the update edge (step 3.e). Without
        // it a closure built in the head — `for (let x = 'outside', _ = f = () =>
        // x; ...)` — captures the same record the body then assigns into, so it
        // observed 'inside'. The tree walker has always taken this initial copy.
        if (captured_head) try self.emitRenewEnvironmentLexicalNode(init_node.?);
        const loop = try self.pushLoop();
        const cond_at = self.chunk.here();
        var to_end: ?usize = null;
        if (cond) |c| {
            try self.compileExpr(c);
            to_end = try self.chunk.emit(.jump_if_false, 0);
        }
        try self.compileRepeatedBody(body);
        const update_at = self.chunk.here();
        if (captured_head) try self.emitRenewEnvironmentLexicalNode(init_node.?);
        if (update) |u| {
            try self.compileExpr(u);
            _ = try self.chunk.emit(.pop, 0);
        }
        _ = try self.chunk.emit(.jump, @intCast(cond_at));
        if (to_end) |t| self.chunk.patchToHere(t);
        // `continue` runs the update clause, then re-tests.
        for (loop.continues.items) |j| self.chunk.patchTo(j, update_at);
        for (loop.breaks.items) |j| self.chunk.patchToHere(j);
        self.popLoop();
        if (captured_head) try self.emitExitEnvironment();
        if (head_dispose_handler) |handler| {
            self.finally_depth -= 1;
            try self.emitPopHandler();
            _ = try self.chunk.emit(.push_completion, 0);
            self.chunk.code.items[handler].b = @intCast(self.chunk.here());
            if (head_await_using_count == 0) {
                _ = try self.chunk.emit(.dispose_scope_completion, 0);
            } else {
                try self.emitAsyncDisposeRegion(head_await_using_count);
            }
            _ = try self.chunk.emit(.end_finally, 0);
            try self.emitExitEnvironment();
        }
    }

    /// Bind the current loop value (on the stack) to a loop target — an
    /// identifier (fast path) or a destructuring pattern / member target (via
    /// `bind_pattern`, reusing the tree-walker's destructuring). `for-in` uses
    /// an engine-owned candidate array that is never exposed to user iterators.
    fn compileLoopBind(self: *Compiler, decl_kind: ?ast.DeclKind, target: *Node, force_environment: bool, native_pattern: bool, shape: bc.NotAReference) CompileError!void {
        if (decl_kind == null and target.* == .call) {
            // The iteration value has already been produced (and, for for-of,
            // the close-protected region entered), matching the tree walker's
            // order: value first, then the target reference, then the throw.
            _ = try self.chunk.emit(.pop, 0);
            return self.emitCallTargetRejection(target, shape, false);
        }
        if (target.* == .identifier) {
            // ForIn/OfBodyEvaluation step 6.d: a `var` ForBinding is resolved
            // like an assignment — ResolveBinding then PutValue — so it writes
            // whatever binding `x` names at the loop, not the hoisted `var`
            // itself. The two differ inside `catch (x) { for (var x in o) … }`
            // (Annex B.3.4 permits the redeclaration): the catch parameter is
            // nearer and receives the keys, which a `def_var` on the variable
            // scope silently bypassed. let/const still initialize their fresh
            // per-iteration binding.
            if (decl_kind == null or decl_kind.? == .@"var") {
                if (try self.assignmentBindingReferencePlan(target.identifier)) |plan_index| {
                    _ = try self.chunk.emit(.resolve_binding_ref, plan_index);
                    try self.emitStoreBindingReference(plan_index);
                } else {
                    try self.emitStore(target.identifier);
                    _ = try self.chunk.emit(.pop, 0);
                }
            } else if (force_environment) {
                _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(target.identifier), if (decl_kind.? == .@"const") 2 else 1);
            } else try self.emitDefine(target.identifier);
            return;
        }
        if (native_pattern and decl_kind == null and (target.* == .member or target.* == .super_member)) {
            // Assignment targets are evaluated after the next iteration value
            // has been selected. Preserve that value in activation-local storage
            // while resolving the one-shot base/key Reference.
            const value_name = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(value_name);
            const reference = (try self.preEvalPatternAssignmentRef(target, .assignment_native)) orelse return error.Unsupported;
            try self.storePatternAssignmentRef(target, reference, value_name);
            return;
        }
        // An ASSIGNMENT target that embeds a `yield`/`await` (`for ([ x = yield ]
        // of …)`) must be lowered to bytecode so the suspend point is real — route
        // it through the yield-aware destructuring path instead of `bind_pattern`
        // (which defers to the tree-walker and can't suspend). The loop value is on
        // the stack; move it into a temp first. Patterns WITHOUT yield/await keep
        // using `bind_pattern`, which handles object-rest / fn-name NamedEvaluation /
        // iterator-close that the assignment lowering bails on.
        if (decl_kind == null and (target.* == .arr_pattern or target.* == .obj_pattern) and try nodeHasYield(target, self.stack_floor)) {
            const src = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(src); // consume the loop value from the stack
            try self.compileAssignPattern(target, src);
            return;
        }
        if (force_environment and (native_pattern or try patternHasEvaluationExpressions(target, self.stack_floor)) and (target.* == .arr_pattern or target.* == .obj_pattern)) {
            const src = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(src);
            try self.compilePattern(target, src, .{ .environment_lexical = decl_kind.? == .@"const" });
            return;
        }
        if (native_pattern and (target.* == .arr_pattern or target.* == .obj_pattern)) {
            const value_name = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(value_name);
            if (decl_kind) |kind| if (kind != .@"var")
                try self.emitLexicalInitializersForPattern(target);
            const mode: PatternMode = if (decl_kind) |kind|
                if (kind == .@"var") .var_declaration else .lexical
            else
                .assignment_native;
            try self.compilePattern(target, value_name, mode);
            return;
        }
        // `bind_pattern` destructures into the live environment. That is the
        // binding scope in env-mode and for a captured head whose static names
        // were deliberately mapped to the active per-iteration environment. An
        // ordinary slot-allocated pattern still falls back to the tree-walker.
        if (self.scope != null and !force_environment) return error.Unsupported;
        const pi = try self.chunk.addPattern(target);
        const mode: u32 = if (decl_kind) |k| switch (k) {
            .@"var" => 0,
            .let => 1,
            .@"const" => 2,
        } else 3;
        _ = try self.chunk.emitAB(.bind_pattern, pi, mode);
    }

    fn compileForOf(self: *Compiler, decl_kind: ?ast.DeclKind, target: *Node, var_init: ?*Node, iterable: *Node, body: *Node, keys_first: bool, await_each: bool, head_dispose: u8) CompileError!void {
        // 0: plain head; 1: `for (using x of …)`; 2: `for (await using x of …)`.
        const head_using = head_dispose != 0;
        // A captured simple lexical target uses a fresh declarative Environment
        // Record for every iterator result. That is the ForIn/OfBodyEvaluation
        // binding cell the closure captures; an uncaptured identifier stays in a
        // frame slot. Environment-backed patterns lower defaults and computed
        // keys directly, so every iterator result initializes the fresh record.
        const captured_binding = if (decl_kind) |kind|
            kind != .@"var" and try forOfCapturesLexical(self.arena, self.hash_state, target, var_init, iterable, body, self.stack_floor)
        else
            false;
        const program_lexical_binding = self.scope == null and if (decl_kind) |kind| kind != .@"var" else false;
        if (program_lexical_binding and self.compilingProgramBody()) self.chunk.program_repeats_environments = true;
        // `for (using x of …)` registers each iteration's resource in that
        // iteration's own Environment Record, so the head always gets one.
        const environment_binding = captured_binding or program_lexical_binding or head_using;
        if (environment_binding and !try patternSupportsEnvironment(target, self.stack_floor)) return error.Unsupported;
        const lexical_scope = self.scope != null and if (decl_kind) |kind|
            kind != .@"var" and (target.* == .identifier or target.* == .arr_pattern or target.* == .obj_pattern)
        else
            false;
        if (lexical_scope) {
            try self.pushLexicalScope();
            if (environment_binding) {
                if (target.* == .identifier)
                    try self.scope.?.addEnvironmentLexical(self.arena, target.identifier, decl_kind.? == .@"const")
                else
                    try self.markEnvironmentLexicalPattern(target, decl_kind.? == .@"const");
            } else if (target.* == .arr_pattern or target.* == .obj_pattern) {
                try self.predeclareCheckedLexicalPattern(target, decl_kind.? == .@"const");
            } else {
                _ = try self.scope.?.addLexical(self.arena, target.identifier, decl_kind.? == .@"const");
            }
        }
        defer if (lexical_scope) self.popLexicalScope();
        const iterator_temp = try self.freshProtocolTemp();
        const result_temp = try self.freshProtocolTemp();

        // ForIn/OfHeadEvaluation creates lexical head bindings before evaluating
        // the RHS, so `for (let x of x)` observes x's TDZ rather than an outer x.
        if (environment_binding) {
            try self.emitEnterEnvironment();
            if (target.* == .identifier)
                try self.emitDeclareEnvironmentLexicalName(target.identifier, decl_kind.? == .@"const")
            else
                try self.emitDeclareEnvironmentLexicalPattern(target, decl_kind.? == .@"const");
        } else if (decl_kind) |kind| if (kind != .@"var") {
            if (target.* == .identifier)
                try self.emitLexicalInitializer(target.identifier)
            else if (target.* == .arr_pattern or target.* == .obj_pattern)
                try self.emitLexicalInitializersForPattern(target);
        };

        if (var_init) |ini| {
            try self.compileExpr(ini);
            try self.compileLoopBind(decl_kind, target, environment_binding, keys_first, .assignment);
        }
        try self.compileExpr(iterable);
        if (keys_first) {
            try self.compileForInKeys(decl_kind, target, body, environment_binding);
            return;
        }
        // for-await uses the async-iterator protocol (Symbol.asyncIterator, else
        // a wrapped sync iterator) and awaits each `next()` result.
        // GetIterator reads the iterator's `next` method exactly ONCE (it becomes
        // the Iterator Record's [[NextMethod]]); cache it so a `next` accessor is
        // not re-read each iteration.
        const next_temp = try self.freshProtocolTemp();
        if (await_each) {
            _ = try self.chunk.emit(.async_iter_of, 0);
            try self.emitDefineActivationTemp(iterator_temp);
            try self.emitLoadActivationTemp(iterator_temp);
            _ = try self.chunk.emit(.get_prop, try self.chunk.addName("next"));
            try self.emitDefineActivationTemp(next_temp);
        } else {
            _ = try self.chunk.emit(.iter_of_record, 0); // [iterator, next]
            try self.emitDefineActivationTemp(next_temp);
            try self.emitDefineActivationTemp(iterator_temp);
        }

        const done_temp = try self.freshProtocolTemp();
        // This flag tracks whether an abrupt completion must close the iterator.
        // It becomes false only after IteratorValue succeeds: throws from
        // `next()`, `done`, or `value` precede the close-protected binding/body
        // region in ForIn/OfBodyEvaluation and do not perform IteratorClose.
        _ = try self.chunk.emit(.load_true, 0);
        try self.emitDefineActivationTemp(done_temp);

        const none = std.math.maxInt(u32);
        const ph = try self.emitPushHandler(.push_handler, none, none);
        // A `return` (or a labeled break/continue) crossing this for-of must run
        // IteratorClose — the handler's finally_pc. Route it through abrupt_return
        // like a finally by raising finally_depth. Bump BEFORE pushLoop so the loop
        // records the raised depth: a plain `break`/`continue` targeting THIS loop
        // stays a plain jump (it has its own explicit close block), while a return
        // or an outer-targeted break unwinds to the close handler.
        self.finally_depth += 1;
        const loop = try self.pushLoop();
        const top = self.chunk.here();
        // r = it.next()  (for-await: r = await it.next()) — the cached `next`,
        // invoked with this=it via call_with_this (no second property lookup).
        var to_end: usize = undefined;
        if (await_each) {
            try self.emitLoadActivationTemp(next_temp);
            try self.emitLoadActivationTemp(iterator_temp);
            _ = try self.chunk.emitAB(.call_with_this, 0, 0);
            _ = try self.chunk.emit(.await_op, 0); // await the next() result
            _ = try self.chunk.emit(.assert_iter_result, 0); // IteratorNext: result must be an Object
            try self.emitDefineActivationTemp(result_temp);
            // if (r.done) break  — `not` then jump_if_false exits exactly when done.
            try self.emitLoadActivationTemp(result_temp);
            _ = try self.chunk.emit(.get_prop, try self.chunk.addName("done"));
            _ = try self.chunk.emit(.not, 0);
            to_end = try self.chunk.emit(.jump_if_false, 0);
            try self.emitLoadActivationTemp(result_temp);
            _ = try self.chunk.emit(.get_prop, try self.chunk.addName("value"));
        } else {
            // [value, done]; when done, drop the undefined value and exit.
            try self.emitIteratorStepValue(next_temp, iterator_temp);
            const to_body = try self.chunk.emit(.jump_if_false, 0);
            _ = try self.chunk.emit(.pop, 0);
            to_end = try self.chunk.emit(.jump, 0);
            self.chunk.patchToHere(to_body);
        }
        // IteratorValue itself is outside IteratorClose. Leave its value on the
        // operand stack, then arm the close handler for environment creation,
        // target binding, and body evaluation.
        _ = try self.chunk.emit(.load_false, 0);
        try self.emitStoreActivationTempDiscard(done_temp);
        if (environment_binding) {
            if (target.* == .identifier)
                try self.emitFreshEnvironmentLexicalName(target.identifier, decl_kind.? == .@"const")
            else
                try self.emitFreshEnvironmentLexicalPattern(target, decl_kind.? == .@"const");
        }
        // Bind the already-read value to the loop target. Abrupt target
        // resolution/destructuring is inside the close-protected region.
        // A member/super assignment target lowers natively too (the one-shot
        // base/key Reference after the iteration value, then the put): a
        // slot-allocated function body has no environment for `bind_pattern`
        // to write through, so the fallback path used to reject it.
        const native_pattern = target.* == .arr_pattern or target.* == .obj_pattern or
            (decl_kind == null and (target.* == .member or target.* == .super_member));
        if (head_using) _ = try self.chunk.emit(.dup, 0);
        try self.compileLoopBind(decl_kind, target, environment_binding, native_pattern, .for_of);
        // `for (using x of …)`: the bound value is this iteration's resource,
        // disposed at the END of the iteration — before the next `next()` — and
        // on any abrupt exit of the body, before IteratorClose. That is a
        // finally around the body: its handler is pushed after the iteration
        // environment exists, so an unwind restores exactly that record before
        // disposing, and it is popped before the close handler runs.
        var iteration_dispose_handler: ?usize = null;
        if (head_using) {
            _ = try self.chunk.emitAB(.register_disposable, if (head_dispose == 2) 1 else 0, 0);
            iteration_dispose_handler = try self.emitPushHandler(.push_handler, none, none);
            self.finally_depth += 1;
        }
        try self.compileRepeatedBody(body);
        if (iteration_dispose_handler) |handler| {
            self.finally_depth -= 1;
            try self.emitPopHandler();
            _ = try self.chunk.emit(.push_completion, 0);
            self.chunk.code.items[handler].b = @intCast(self.chunk.here());
            // One resource per iteration; an `await using` head awaits it.
            if (head_dispose == 2) {
                try self.emitAsyncDisposeRegion(1);
            } else {
                _ = try self.chunk.emit(.dispose_scope_completion, 0);
            }
            _ = try self.chunk.emit(.end_finally, 0);
        }
        const continue_target = self.chunk.here();
        _ = try self.chunk.emit(.load_true, 0);
        try self.emitStoreActivationTempDiscard(done_temp);
        _ = try self.chunk.emit(.jump, @intCast(top));
        // `continue` re-enters the loop at the top (next .next()) without
        // closing; clear the active-close flag first.
        for (loop.continues.items) |j| self.chunk.patchTo(j, continue_target);
        // Normal completion (the iterator reported `done`): it is already
        // exhausted, so it is NOT closed — control just exits the loop.
        self.chunk.patchToHere(to_end);
        _ = try self.chunk.emit(.load_true, 0);
        try self.emitStoreActivationTempDiscard(done_temp);
        // `break` is an abrupt completion, so it must run IteratorClose (which
        // throws if `return` is present-but-non-callable or returns a non-object).
        // The normal-done path above jumps over this close block.
        if (loop.breaks.items.len > 0) {
            const skip_close = try self.chunk.emit(.jump, 0);
            for (loop.breaks.items) |j| self.chunk.patchToHere(j);
            // The explicit normal-completion close owns this break. Disarm the
            // enclosing abrupt handler before calling `return`: if IteratorClose
            // itself throws (including for a primitive result), unwinding must
            // not call the same iterator's `return` a second time.
            _ = try self.chunk.emit(.load_true, 0);
            try self.emitStoreActivationTempDiscard(done_temp);
            if (await_each) {
                try self.emitLoadActivationTemp(iterator_temp);
                try self.emitAsyncIteratorClose(false);
            } else {
                try self.emitLoadIteratorForClose(next_temp, iterator_temp);
                _ = try self.chunk.emit(.iter_close, 0);
            }
            self.chunk.patchToHere(skip_close);
        }
        self.popLoop();
        self.finally_depth -= 1;
        try self.emitPopHandler();

        const after_finally = try self.chunk.emit(.jump, 0);
        self.chunk.code.items[ph].b = @intCast(self.chunk.here());
        try self.emitLoadActivationTemp(done_temp);
        _ = try self.chunk.emit(.not, 0);
        const skip_close = try self.chunk.emit(.jump_if_false, 0);
        if (await_each) {
            try self.emitLoadActivationTemp(iterator_temp);
            try self.emitAsyncIteratorClose(true);
        } else {
            try self.emitLoadIteratorForClose(next_temp, iterator_temp);
            _ = try self.chunk.emit(.iter_close_completion, 0);
        }
        self.chunk.patchToHere(skip_close);
        _ = try self.chunk.emit(.end_finally, 0);
        self.chunk.patchToHere(after_finally);
        if (environment_binding) try self.emitExitEnvironment();
    }

    /// Drive `for-in` without routing the engine-owned key snapshot through
    /// `%ArrayIteratorPrototype%`. The target, candidate array, and cursor remain
    /// as a three-word GC-scanned operand-stack state; this gives program chunks
    /// activation isolation without synthesized globals or #706 scratch. Each
    /// `enum_next` dispatch advances one candidate and performs its live presence
    /// check, preserving watchdog/debugger/GC/GIL polls for large snapshots.
    fn compileForInKeys(self: *Compiler, decl_kind: ?ast.DeclKind, target: *Node, body: *Node, environment_binding: bool) CompileError!void {
        _ = try self.chunk.emit(.enum_keys, 0);
        const none = std.math.maxInt(u32);
        const handler = try self.emitPushHandler(.push_handler, none, none);
        self.finally_depth += 1;
        const loop = try self.pushLoop();
        const top = self.chunk.here();

        _ = try self.chunk.emit(.enum_next, 0);
        const exhausted = try self.chunk.emit(.jump_if_false, 0);
        const missing = try self.chunk.emit(.jump_if_false, 0);

        if (environment_binding) {
            if (target.* == .identifier)
                try self.emitFreshEnvironmentLexicalName(target.identifier, decl_kind.? == .@"const")
            else
                try self.emitFreshEnvironmentLexicalPattern(target, decl_kind.? == .@"const");
        }
        try self.compileLoopBind(decl_kind, target, environment_binding, true, .for_in);
        try self.compileRepeatedBody(body);

        const continue_target = self.chunk.here();
        _ = try self.chunk.emit(.jump, @intCast(top));
        for (loop.continues.items) |jump| self.chunk.patchTo(jump, continue_target);

        // A deleted candidate leaves its key above the three-word state. Drop
        // it and dispatch the next candidate; exhaustion additionally leaves
        // the false `present` flag that preceded `has candidate`.
        self.chunk.patchToHere(missing);
        _ = try self.chunk.emit(.pop, 0);
        _ = try self.chunk.emit(.jump, @intCast(top));
        self.chunk.patchToHere(exhausted);
        _ = try self.chunk.emit(.pop, 0);
        _ = try self.chunk.emit(.pop, 0);

        const cleanup = self.chunk.here();
        for (loop.breaks.items) |jump| self.chunk.patchTo(jump, cleanup);
        self.popLoop();
        self.finally_depth -= 1;
        try self.emitPopHandler();
        for (0..3) |_| _ = try self.chunk.emit(.pop, 0);

        const after_finally = try self.chunk.emit(.jump, 0);
        self.chunk.code.items[handler].b = @intCast(self.chunk.here());
        _ = try self.chunk.emit(.enum_end_completion, 0);
        _ = try self.chunk.emit(.end_finally, 0);
        self.chunk.patchToHere(after_finally);
        if (environment_binding) try self.emitExitEnvironment();
    }

    fn emitAsyncIteratorClose(self: *Compiler, completion_aware: bool) CompileError!void {
        if (!completion_aware) {
            _ = try self.chunk.emit(.async_iter_close, 0);
            const absent = try self.chunk.emit(.jump_if_false, 0);
            _ = try self.chunk.emit(.await_op, 0);
            _ = try self.chunk.emit(.assert_iter_result, 0);
            _ = try self.chunk.emit(.pop, 0);
            const after = try self.chunk.emit(.jump, 0);
            self.chunk.patchToHere(absent);
            _ = try self.chunk.emit(.pop, 0);
            self.chunk.patchToHere(after);
            return;
        }
        // ECMA-262 7.4.11 AsyncIteratorClose: when a throw completion sits on
        // the stack beneath the iterator (`[cval, ckind]`), a rejection from
        // awaiting `return()` or a non-object result must NOT replace the
        // original throw completion.
        const none = std.math.maxInt(u32);
        _ = try self.chunk.emit(.async_iter_close_completion, 0);
        const absent = try self.chunk.emit(.jump_if_false, 0);
        const guard = try self.emitPushHandler(.push_handler, none, none);
        _ = try self.chunk.emit(.await_op, 0);
        _ = try self.chunk.emit(.assert_iter_result, 1);
        _ = try self.chunk.emit(.pop, 0);
        try self.emitPopHandler();
        const after = try self.chunk.emit(.jump, 0);
        self.chunk.code.items[guard].a = @intCast(self.chunk.here());
        _ = try self.chunk.emit(.assert_iter_result, 2);
        _ = try self.chunk.emit(.pop, 0);
        _ = try self.chunk.emit(.pop, 0);
        const after_catch = try self.chunk.emit(.jump, 0);
        self.chunk.patchToHere(absent);
        _ = try self.chunk.emit(.pop, 0);
        self.chunk.patchToHere(after);
        self.chunk.patchToHere(after_catch);
    }

    // ---- activation-local destructuring assignment -------------------------

    /// `pattern = value` as an expression. Evaluates `value`, leaves it on the
    /// stack as the result, and destructures it into `pattern`.
    fn compileDestructuringAssign(self: *Compiler, pattern: *Node, value: *Node) CompileError!void {
        try self.compileExpr(value); // [v]
        const src = try self.freshActivationTemp();
        _ = try self.chunk.emit(.dup, 0); // [v, v]
        try self.emitDefineActivationTemp(src); // [v]   (define consumes one copy)
        try self.compileAssignPattern(pattern, src);
        // `src` (the rhs value) remains on the stack as the expression result.
    }

    const PatternMode = union(enum) {
        assignment_native,
        var_declaration,
        lexical,
        environment_lexical: bool,
    };

    fn patternModeIsAssignment(mode: PatternMode) bool {
        return mode == .assignment_native;
    }

    fn compileAssignPattern(self: *Compiler, pattern: *Node, src: ActivationTemp) CompileError!void {
        // A compiled assignment must write the exact statically resolved
        // frame/upvalue/global target. `bind_pattern` delegates to the
        // tree-walker Environment chain and therefore cannot represent a plain
        // function's frame slots. Keep the complete pattern in bytecode in
        // every mode; ActivationTemp selects frame, Environment, or program
        // scratch storage without changing the evaluation algorithm.
        try self.compilePattern(pattern, src, .assignment_native);
    }

    fn compilePattern(self: *Compiler, pattern: *Node, src: ActivationTemp, mode: PatternMode) CompileError!void {
        try self.checkNesting();
        switch (pattern.*) {
            .arr_pattern => |p| try self.compileArrayPattern(p.elems, p.rest, src, mode),
            .obj_pattern => |p| try self.compileObjectPattern(p.props, p.rest, src, mode),
            else => return error.Unsupported,
        }
    }

    /// Assign the value held in temp `val` to a destructuring target — an
    /// identifier, a member reference (whose base/key were already evaluated
    /// into `ref`), or a nested pattern.
    fn compilePatternTarget(self: *Compiler, target: *Node, val: ActivationTemp, mode: PatternMode) CompileError!void {
        switch (target.*) {
            .identifier => |name| {
                try self.emitLoadActivationTemp(val);
                switch (mode) {
                    .lexical => try self.emitDefineForce(name),
                    .var_declaration => try self.emitDefineKind(name, .@"var", true),
                    .environment_lexical => |immutable| {
                        _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(name), if (immutable) 2 else 1);
                    },
                    .assignment_native => {
                        try self.emitStore(name);
                        _ = try self.chunk.emit(.pop, 0);
                    },
                }
            },
            .arr_pattern, .obj_pattern => {
                // Nested binding and assignment patterns stay in the current
                // activation so defaults, computed keys, and statically
                // resolved targets share the enclosing bytecode state.
                try self.compilePattern(target, val, mode);
            },
            .call => if (patternModeIsAssignment(mode))
                try self.emitCallTargetRejection(target, .assignment, false)
            else
                return error.Unsupported,
            else => return error.Unsupported, // member handled separately (ordered ref eval)
        }
    }

    fn emitPatternDefault(self: *Compiler, default: *Node, target: *Node, target_parenthesized: bool, val: ActivationTemp) CompileError!void {
        try self.compileNamedExpr(default, if (target.* == .identifier and !target_parenthesized) target.identifier else null);
        try self.emitStoreActivationTempDiscard(val);
    }

    /// Pre-evaluate a member/super target's base (and computed key) into fresh
    /// temps BEFORE the iterator advances or object-rest copying begins. Returns
    /// null for identifier targets, which use the existing name-store path.
    const MemberRef = struct { obj: ActivationTemp, key: ?ActivationTemp };

    const PatternAssignmentRef = union(enum) {
        binding: u32,
        member: MemberRef,
        super: CompiledSuperRef,
        call_target: void,
    };

    fn isUnresolvedPrivateName(name: []const u8) bool {
        return value_mod.isRawPrivateName(name) and !value_mod.isPrivateKey(name);
    }

    /// Runtime class construction normally rewrites `#name` to its unique
    /// storage key before compiling a deferred body. Eager computed class names
    /// retain the raw spelling and use dedicated bytecodes that resolve the
    /// active per-evaluation PrivateEnvironment at execution time.
    fn addMemberName(self: *Compiler, name: []const u8) CompileError!u32 {
        if (isUnresolvedPrivateName(name)) return error.Unsupported;
        if (value_mod.isPrivateKey(name)) return self.chunk.addName(name);
        return self.chunk.addName(try value_mod.encodeStringKey(self.arena, name));
    }

    fn emitGetMemberName(self: *Compiler, name: []const u8) CompileError!usize {
        const unresolved = isUnresolvedPrivateName(name);
        return self.chunk.emit(
            if (unresolved) .get_private_name else .get_prop,
            if (unresolved) try self.chunk.addName(name) else try self.addMemberName(name),
        );
    }

    fn emitSetMemberName(self: *Compiler, name: []const u8) CompileError!usize {
        const unresolved = isUnresolvedPrivateName(name);
        return self.chunk.emit(
            if (unresolved) .set_private_name else .set_prop,
            if (unresolved) try self.chunk.addName(name) else try self.addMemberName(name),
        );
    }
    fn preEvalPatternAssignmentRef(self: *Compiler, target: ?*Node, mode: PatternMode) CompileError!?PatternAssignmentRef {
        const t = target orelse return null;
        switch (t.*) {
            .identifier => |name| switch (mode) {
                .assignment_native, .var_declaration => if (try self.bindingReferencePlan(name)) |reference|
                    return .{ .binding = reference },
                .lexical, .environment_lexical => {},
            },
            .member => |m| {
                if (!patternModeIsAssignment(mode)) return null;
                const obj_tmp = try self.freshActivationTemp();
                try self.compileExpr(m.object);
                try self.emitDefineActivationTemp(obj_tmp);
                var key_tmp: ?ActivationTemp = null;
                if (m.computed) |ce| {
                    const kt = try self.freshActivationTemp();
                    try self.compileExpr(ce);
                    try self.emitDefineActivationTemp(kt);
                    key_tmp = kt;
                }
                return .{ .member = .{ .obj = obj_tmp, .key = key_tmp } };
            },
            .super_member => if (patternModeIsAssignment(mode))
                return .{ .super = try self.compileSuperRef(t, false, false) },
            .call => if (patternModeIsAssignment(mode)) {
                try self.emitCallTargetRejection(t, .assignment, false);
                return .{ .call_target = {} };
            },
            else => return null,
        }
        return null;
    }

    /// Store `val` through an already-evaluated member or super Reference.
    fn storePatternAssignmentRef(self: *Compiler, target: *Node, ref: PatternAssignmentRef, val: ActivationTemp) CompileError!void {
        switch (ref) {
            .call_target => return,
            .binding => |reference| {
                try self.emitLoadActivationTemp(val);
                try self.emitStoreBindingReference(reference);
                return;
            },
            .member => |member_ref| {
                const m = target.member;
                try self.emitLoadActivationTemp(member_ref.obj); // [obj]
                if (member_ref.key) |kt| {
                    try self.emitLoadActivationTemp(kt); // [obj, key]
                    try self.emitLoadActivationTemp(val); // [obj, key, val]
                    try self.recordEvaluationSite(try self.chunk.emit(.set_index, 0), m.source);
                } else {
                    try self.emitLoadActivationTemp(val); // [obj, val]
                    try self.recordEvaluationSite(try self.emitSetMemberName(m.property), m.source);
                }
            },
            .super => |super_ref| {
                try self.emitLoadSuperRefBase(super_ref);
                try self.emitLoadActivationTemp(val);
                try self.emitSetSuperRef(super_ref);
            },
        }
        _ = try self.chunk.emit(.pop, 0); // discard the set result
    }

    /// `[ e0, e1, ... ] = src` (assignment form). Drives the
    /// iterator protocol, applies defaults (which may yield), and runs
    /// IteratorClose when destructuring stops before exhausting the iterator —
    /// on a normal early stop AND on an abrupt completion (a `yield` resumed
    /// with `.return()`/`.throw()` mid-destructure), via a finally handler.
    fn compileArrayPattern(self: *Compiler, elems: []const ast.ArrPatElem, rest: ?*Node, src: ActivationTemp, mode: PatternMode) CompileError!void {
        const none = std.math.maxInt(u32);
        try self.emitLoadActivationTemp(src);
        // GetIterator caches [[NextMethod]] once. Reading `iterator.next` on
        // every element would repeat an observable getter and could call a
        // different method after user code mutates the iterator.
        _ = try self.chunk.emit(.iter_of_record, 0); // [iterator, next]
        const it = try self.freshActivationTemp();
        const next_method = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(next_method);
        try self.emitDefineActivationTemp(it);
        const done = try self.freshActivationTemp();
        _ = try self.chunk.emit(.load_false, 0);
        try self.emitDefineActivationTemp(done);

        // Wrap the element/rest processing in a finally handler so any abrupt
        // completion (return/throw injected at an embedded yield) still closes
        // the iterator before propagating.
        const ph = try self.emitPushHandler(.push_handler, none, none);
        try self.compileArrayPatternBody(elems, rest, it, next_method, done, mode);
        try self.emitPopHandler();
        _ = try self.chunk.emit(.push_completion, 0); // normal completion
        // The normal path falls straight into the finally body (which the abrupt
        // path also jumps to via finally_pc); `end_finally` then resumes the
        // pushed completion — fall through on normal, re-propagate on abrupt.
        self.chunk.code.items[ph].b = @intCast(self.chunk.here());
        try self.emitLoadActivationTemp(done);
        _ = try self.chunk.emit(.not, 0);
        const skip = try self.chunk.emit(.jump_if_false, 0);
        try self.emitLoadIteratorForClose(next_method, it);
        // The pending [value, kind] completion remains below the iterator.
        // IteratorClose preserves an existing throw even when `return` itself
        // throws, while a close failure replaces a normal completion.
        _ = try self.chunk.emit(.iter_close_completion, 0);
        self.chunk.patchToHere(skip);
        _ = try self.chunk.emit(.end_finally, 0);
    }

    /// IteratorStepValue on the record in `next`/`iterator` (from
    /// `iter_of_record`), leaving [value, done]; a finished step's value is
    /// undefined. `iter_step` stores nothing itself: the record's iterator
    /// word, which a virtual Array record advances, is stored back here.
    fn emitIteratorStepValue(self: *Compiler, next: ActivationTemp, iterator: ActivationTemp) CompileError!void {
        try self.emitLoadActivationTemp(next);
        try self.emitLoadActivationTemp(iterator);
        _ = try self.chunk.emit(.iter_step, 0);
        try self.emitStoreActivationTempDiscard(iterator);
    }

    /// Push the iterator object IteratorClose needs for the record in
    /// `next`/`iterator`, creating it when the record is virtual.
    fn emitLoadIteratorForClose(self: *Compiler, next: ActivationTemp, iterator: ActivationTemp) CompileError!void {
        try self.emitLoadActivationTemp(next);
        try self.emitLoadActivationTemp(iterator);
        _ = try self.chunk.emit(.iter_materialize, 0);
    }

    fn compileArrayPatternBody(self: *Compiler, elems: []const ast.ArrPatElem, rest: ?*Node, it: ActivationTemp, next_method: ActivationTemp, done: ActivationTemp, mode: PatternMode) CompileError!void {
        for (elems) |elem| {
            // Spec order: evaluate the target reference first, then step the
            // iterator. Member/super targets carry an observable reference eval.
            const ref = try self.preEvalPatternAssignmentRef(elem.target, mode);
            // ev = undefined; if (!done) [ev, done] = IteratorStepValue(it)
            const ev = try self.freshActivationTemp();
            _ = try self.chunk.emit(.load_undefined, 0);
            try self.emitDefineActivationTemp(ev);
            try self.emitLoadActivationTemp(done);
            _ = try self.chunk.emit(.not, 0);
            const skip_step = try self.chunk.emit(.jump_if_false, 0); // skip when done
            {
                // IteratorStepValue marks the iterator record done before
                // propagating an abrupt IteratorNext / IteratorComplete /
                // IteratorValue completion. Set the flag before those calls,
                // then clear it only after a value is obtained successfully;
                // the enclosing finally must not IteratorClose after a step
                // operation itself throws.
                _ = try self.chunk.emit(.load_true, 0);
                try self.emitStoreActivationTempDiscard(done);
                // [value, done]: a finished step yields undefined, which is
                // already ev's value.
                try self.emitIteratorStepValue(next_method, it);
                try self.emitStoreActivationTempDiscard(done);
                try self.emitStoreActivationTempDiscard(ev);
            }
            self.chunk.patchToHere(skip_step);
            // default: if (ev === undefined) ev = <default>   (may yield)
            if (elem.default) |d| {
                try self.emitLoadActivationTemp(ev);
                _ = try self.chunk.emit(.load_undefined, 0);
                _ = try self.chunk.emit(.eq_strict, 0);
                const has_val = try self.chunk.emit(.jump_if_false, 0);
                if (elem.target) |target|
                    try self.emitPatternDefault(d, target, elem.target_parenthesized, ev)
                else {
                    try self.compileExpr(d);
                    _ = try self.chunk.emit(.pop, 0);
                }
                self.chunk.patchToHere(has_val);
            }
            // assign ev to the target
            if (elem.target) |t| {
                if (ref) |reference|
                    try self.storePatternAssignmentRef(t, reference, ev)
                else
                    try self.compilePatternTarget(t, ev, mode);
            }
        }

        if (rest) |rest_target| {
            // Spec order: evaluate the rest target reference (may yield) BEFORE
            // collecting the remaining elements.
            const rref = try self.preEvalPatternAssignmentRef(rest_target, mode);
            // rest = []; while (!done) { r = it.next(); if (r.done) { done=true; break } rest.push(r.value) }
            const ra = try self.freshActivationTemp();
            _ = try self.chunk.emit(.new_array, 0);
            try self.emitDefineActivationTemp(ra);
            const top = self.chunk.here();
            try self.emitLoadActivationTemp(done);
            _ = try self.chunk.emit(.not, 0);
            const to_end = try self.chunk.emit(.jump_if_false, 0); // exit when done
            _ = try self.chunk.emit(.load_true, 0);
            try self.emitStoreActivationTempDiscard(done);
            try self.emitIteratorStepValue(next_method, it);
            const not_done = try self.chunk.emit(.jump_if_false, 0);
            _ = try self.chunk.emit(.pop, 0); // the finished step's undefined
            const to_end2 = try self.chunk.emit(.jump, 0);
            self.chunk.patchToHere(not_done);
            const rest_value = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(rest_value);
            _ = try self.chunk.emit(.load_false, 0);
            try self.emitStoreActivationTempDiscard(done);
            try self.emitLoadActivationTemp(ra);
            try self.emitLoadActivationTemp(rest_value);
            _ = try self.chunk.emit(.array_append, 0);
            _ = try self.chunk.emit(.pop, 0); // drop the array left by array_append
            _ = try self.chunk.emit(.jump, @intCast(top));
            self.chunk.patchToHere(to_end);
            self.chunk.patchToHere(to_end2);
            if (rref) |reference|
                try self.storePatternAssignmentRef(rest_target, reference, ra)
            else
                try self.compilePatternTarget(rest_target, ra, mode);
        }
        // The enclosing finally handler performs IteratorClose when `!done`.
    }

    /// `{ k0: t0 = d0, ... } = src` (assignment form).
    fn compileObjectPattern(self: *Compiler, props: []const ast.ObjPatProp, rest: ?*ast.Node, src: ActivationTemp, mode: PatternMode) CompileError!void {
        try self.emitLoadActivationTemp(src);
        // Name the first statically-known key so the null/undefined failure can
        // report it, exactly as the tree-walker does. A computed first key, an
        // empty pattern, and a rest-only pattern all report without a name.
        const coercible_name: u32 = if (props.len != 0 and props[0].key_expr == null)
            1 + try self.chunk.addName(props[0].key)
        else
            0;
        _ = try self.chunk.emitAB(.require_object_coercible, 0, coercible_name);
        var excluded: std.ArrayListUnmanaged(ActivationTemp) = .empty;
        for (props) |prop| {
            // PropertyName (may be computed and yield), then the target reference.
            const key = try self.freshActivationTemp();
            if (prop.key_expr) |ke| {
                try self.compileExpr(ke);
                _ = try self.chunk.emit(.to_property_key, 0);
                try self.emitDefineActivationTemp(key);
            } else {
                const ci = try self.addStringConst(try value_mod.encodeStringKey(self.arena, prop.key));
                _ = try self.chunk.emit(.load_const, ci);
                try self.emitDefineActivationTemp(key);
            }
            try excluded.append(self.arena, key);

            const ref = try self.preEvalPatternAssignmentRef(prop.target, mode);
            const ev = try self.freshActivationTemp();
            // ev = src[key]
            try self.emitLoadActivationTemp(src);
            if (prop.key_expr != null) {
                try self.emitLoadActivationTemp(key);
                _ = try self.chunk.emit(.get_index, 0);
            } else {
                _ = try self.chunk.emit(.get_prop, try self.chunk.addName(try value_mod.encodeStringKey(self.arena, prop.key)));
            }
            try self.emitDefineActivationTemp(ev);
            // default
            if (prop.default) |d| {
                try self.emitLoadActivationTemp(ev);
                _ = try self.chunk.emit(.load_undefined, 0);
                _ = try self.chunk.emit(.eq_strict, 0);
                const has_val = try self.chunk.emit(.jump_if_false, 0);
                try self.emitPatternDefault(d, prop.target, prop.target_parenthesized, ev);
                self.chunk.patchToHere(has_val);
            }
            if (ref) |reference|
                try self.storePatternAssignmentRef(prop.target, reference, ev)
            else
                try self.compilePatternTarget(prop.target, ev, mode);
        }
        if (rest) |rest_target| {
            // RestDestructuringAssignmentEvaluation evaluates the assignment
            // target before CopyDataProperties, but performs PutValue after the
            // copy. Preserve the raw computed key across that interval so its
            // expression runs before source getters while ToPropertyKey remains
            // deferred to the eventual store. The activation-owned temps also
            // precisely root the base/key across getter calls and moving GC.
            const rest_ref = try self.preEvalPatternAssignmentRef(rest_target, mode);
            try self.emitLoadActivationTemp(src);
            for (excluded.items) |key| try self.emitLoadActivationTemp(key);
            _ = try self.chunk.emit(.object_rest, @intCast(excluded.items.len));
            const rest_value = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(rest_value);
            if (rest_ref) |ref|
                try self.storePatternAssignmentRef(rest_target, ref, rest_value)
            else
                try self.compilePatternTarget(rest_target, rest_value, mode);
        }
    }

    // ---- expressions ------------------------------------------------------

    fn compileTailExpr(self: *Compiler, node: *Node) CompileError!void {
        try self.checkNesting();
        // A live catch handler (still on the VM handler stack) must survive the
        // call, so nothing here is in tail position: evaluate normally and return
        // rather than emitting a tail call that would discard the handler and let a
        // throw from the callee escape the enclosing catch. (The finally case is
        // already routed through abrupt_return by return_stmt.)
        //
        // Proper tail calls are also a strict-mode-only guarantee (PrepareForTailCall
        // is not performed in sloppy mode), so a sloppy tail position grows the stack
        // like any call and eventually throws RangeError — reusing the frame would
        // turn `function f(){ return f(); }` into an infinite loop instead.
        if (self.is_derived_constructor or self.try_depth > 0 or !self.is_strict) {
            try self.compileExpr(node);
            _ = try self.chunk.emit(.ret, 0);
            return;
        }
        switch (node.*) {
            .call => |c| {
                try self.compileTailCall(c);
            },
            .sequence => |s| {
                try self.compileExpr(s.first);
                _ = try self.chunk.emit(.pop, 0);
                try self.compileTailExpr(s.second);
            },
            .logical => |l| {
                try self.compileExpr(l.left);
                switch (l.op) {
                    .@"and" => {
                        const short = try self.chunk.emit(.jump_if_false_peek, 0);
                        _ = try self.chunk.emit(.pop, 0);
                        try self.compileTailExpr(l.right);
                        self.chunk.patchToHere(short);
                        _ = try self.chunk.emit(.ret, 0);
                    },
                    .@"or" => {
                        const short = try self.chunk.emit(.jump_if_true_peek, 0);
                        _ = try self.chunk.emit(.pop, 0);
                        try self.compileTailExpr(l.right);
                        self.chunk.patchToHere(short);
                        _ = try self.chunk.emit(.ret, 0);
                    },
                    .nullish => {
                        const short = try self.chunk.emit(.jump_if_not_nullish_peek, 0);
                        _ = try self.chunk.emit(.pop, 0);
                        try self.compileTailExpr(l.right);
                        self.chunk.patchToHere(short);
                        _ = try self.chunk.emit(.ret, 0);
                    },
                }
            },
            .conditional => |c| {
                try self.compileExpr(c.cond);
                const to_else = try self.chunk.emit(.jump_if_false, 0);
                try self.compileTailExpr(c.consequent);
                self.chunk.patchToHere(to_else);
                try self.compileTailExpr(c.alternate);
            },
            .optional_chain => |inner| try self.compileOptionalChain(inner, true),
            .tagged_template => |t| try self.compileTaggedTemplate(node, t.tag, t.exprs, true),
            else => {
                try self.compileExpr(node);
                _ = try self.chunk.emit(.ret, 0);
            },
        }
    }

    /// Emit `[WithBaseObject-or-undefined, callee]` for an identifier whose
    /// static target can be preceded by a `with` record. The Reference is
    /// resolved and consumed once; argument evaluation then keeps both Values
    /// precisely rooted on the operand stack.
    fn emitDynamicIdentifierCallee(self: *Compiler, callee: *Node) CompileError!bool {
        if (callee.* != .identifier) return false;
        const reference = try self.dynamicBindingReferencePlan(callee.identifier) orelse return false;
        try self.emitLoadBindingReference(reference, false, true, false);
        return true;
    }

    /// Bind a just-emitted call opcode to its CallExpression's retained source,
    /// so a failed call names the callee on the VM exactly as it does on the
    /// tree-walker. Only the throw path reads it. A synthesized call carries no
    /// source and records nothing, falling back to the value-only wording.
    fn recordCallSite(self: *Compiler, instruction: usize, call: anytype) CompileError!void {
        if (call.source.len == 0 or call.callee_len == 0) return;
        try self.chunk.recordCallSite(instruction, .{ .text = call.source, .callee_len = call.callee_len });
    }

    fn recordTaggedTemplateSite(self: *Compiler, instruction: usize, site: *const Node) CompileError!void {
        const source = site.tagged_template.source;
        if (source.len == 0) return;
        try self.chunk.recordCallSite(instruction, .{ .text = source, .kind = .tagged_template });
    }

    fn recordEvaluationSite(self: *Compiler, instruction: usize, source: []const u8) CompileError!void {
        if (source.len == 0) return;
        try self.chunk.recordEvaluationSite(instruction, .{ .text = source });
    }

    fn compileTailCall(self: *Compiler, c: anytype) CompileError!void {
        const spread = hasSpread(c.args);
        if (c.callee.* == .super_member) {
            try self.compileSuperCall(c, true);
            return;
        }
        if (c.callee.* == .member and c.callee.member.computed == null) {
            // Fetch the method (RequireObjectCoercible on the receiver) BEFORE the
            // args, per spec order, then tail-call with this = recv.
            const m = c.callee.member;
            try self.compileExpr(m.object);
            _ = try self.chunk.emit(.dup, 0);
            try self.recordEvaluationSite(try self.emitGetMemberName(m.property), m.source);
            _ = try self.chunk.emit(.swap, 0);
            if (spread) {
                try self.compileArgsArray(c.args);
                try self.recordCallSite(try self.chunk.emit(.tail_call_with_this_spread, 0), c);
            } else {
                for (c.args) |arg| try self.compileExpr(arg);
                try self.recordCallSite(try self.chunk.emit(.tail_call_with_this, @intCast(c.args.len)), c);
            }
            return;
        }
        if (c.callee.* == .member) {
            const m = c.callee.member;
            if (m.optional or m.computed == null) return error.Unsupported;
            try self.compileExpr(m.object);
            _ = try self.chunk.emit(.dup, 0);
            try self.compileExpr(m.computed.?);
            try self.recordEvaluationSite(try self.chunk.emit(.get_index, 0), m.source);
            _ = try self.chunk.emit(.swap, 0);
            if (spread) {
                try self.compileArgsArray(c.args);
                try self.recordCallSite(try self.chunk.emit(.tail_call_with_this_spread, 0), c);
            } else {
                for (c.args) |arg| try self.compileExpr(arg);
                try self.recordCallSite(try self.chunk.emit(.tail_call_with_this, @intCast(c.args.len)), c);
            }
            return;
        }
        if (c.callee.* == .optional_chain and c.callee.optional_chain.* == .member) {
            try self.compileParenthesizedOptionalMemberReference(c.callee.optional_chain.member);
            _ = try self.chunk.emit(.swap, 0);
            if (spread) {
                try self.compileArgsArray(c.args);
                try self.recordCallSite(try self.chunk.emit(.tail_call_with_this_spread, 0), c);
            } else {
                for (c.args) |arg| try self.compileExpr(arg);
                try self.recordCallSite(try self.chunk.emit(.tail_call_with_this, @intCast(c.args.len)), c);
            }
            return;
        }
        const is_eval = c.callee.* == .identifier and std.mem.eql(u8, c.callee.identifier, "eval");
        const eval_plan: ?u32 = if (self.scope != null and is_eval)
            try self.addCurrentDirectEvalPlan()
        else
            null;
        if (try self.emitDynamicIdentifierCallee(c.callee)) {
            _ = try self.chunk.emit(.swap, 0); // [callee, WithBaseObject]
            if (spread) {
                if (is_eval and eval_plan == null) return error.Unsupported;
                try self.compileArgsArray(c.args);
                try self.recordCallSite(try self.chunk.emit(
                    if (eval_plan != null) .tail_call_eval_activation_with_this_spread else .tail_call_with_this_spread,
                    eval_plan orelse 0,
                ), c);
            } else {
                for (c.args) |arg| try self.compileExpr(arg);
                if (eval_plan) |plan_index|
                    try self.recordCallSite(try self.chunk.emitAB(.tail_call_eval_activation_with_this, @intCast(c.args.len), plan_index), c)
                else
                    try self.recordCallSite(try self.chunk.emit(
                        if (is_eval) .tail_call_eval_with_this else .tail_call_with_this,
                        @intCast(c.args.len),
                    ), c);
            }
            return;
        }
        try self.compileExpr(c.callee);
        if (spread) {
            if (is_eval and eval_plan == null) return error.Unsupported;
            try self.compileArgsArray(c.args);
            try self.recordCallSite(try self.chunk.emit(
                if (eval_plan != null) .tail_call_eval_activation_spread else .tail_call_spread,
                eval_plan orelse 0,
            ), c);
            return;
        }
        for (c.args) |arg| try self.compileExpr(arg);
        if (eval_plan) |plan_index|
            try self.recordCallSite(try self.chunk.emitAB(.tail_call_eval_activation, @intCast(c.args.len), plan_index), c)
        else
            try self.recordCallSite(try self.chunk.emit(if (is_eval) .tail_call_eval else .tail_call, @intCast(c.args.len)), c);
    }

    const OptionalExit = struct {
        instruction: usize,
        /// Operands owned by this chain at the optional point. Values below
        /// these belong to the surrounding expression and must survive the
        /// short circuit unchanged.
        cleanup: u8,
    };

    fn emitOptionalExit(
        self: *Compiler,
        exits: *std.ArrayListUnmanaged(OptionalExit),
        cleanup: u8,
    ) CompileError!void {
        const instruction = try self.chunk.emit(.jump_if_nullish_peek, 0);
        try exits.append(self.arena, .{ .instruction = instruction, .cleanup = cleanup });
    }

    /// Complete an optional-chain control-flow region. The fallthrough path
    /// already has `result_arity` operands; every nullish exit discards only the
    /// values owned by the chain and synthesizes the same result shape. This is
    /// compile-time jump patching over the ordinary operand stack, not runtime
    /// exception/scratch state.
    fn finishOptionalRegion(
        self: *Compiler,
        exits: []const OptionalExit,
        result_arity: u8,
    ) CompileError!void {
        if (exits.len == 0) return;

        const skip_cleanup = try self.chunk.emit(.jump, 0);
        var targets: [3]?usize = .{ null, null, null };
        var joins: [3]?usize = .{ null, null, null };
        for (exits) |exit| {
            std.debug.assert(exit.cleanup > 0 and exit.cleanup < targets.len);
            if (targets[exit.cleanup] != null) continue;
            targets[exit.cleanup] = self.chunk.here();
            for (0..exit.cleanup) |_| _ = try self.chunk.emit(.pop, 0);
            for (0..result_arity) |_| _ = try self.chunk.emit(.load_undefined, 0);
            joins[exit.cleanup] = try self.chunk.emit(.jump, 0);
        }
        self.chunk.patchToHere(skip_cleanup);
        for (exits) |exit| self.chunk.patchTo(exit.instruction, targets[exit.cleanup].?);
        for (joins) |join| if (join) |instruction| self.chunk.patchToHere(instruction);
    }

    /// A nullish optional property reference is considered successfully
    /// deleted. Keep this distinct from ordinary optional-chain value lowering,
    /// whose short path synthesizes `undefined`.
    fn finishOptionalDeleteRegion(self: *Compiler, exits: []const OptionalExit) CompileError!void {
        if (exits.len == 0) return;

        const skip_cleanup = try self.chunk.emit(.jump, 0);
        var targets: [3]?usize = .{ null, null, null };
        var joins: [3]?usize = .{ null, null, null };
        for (exits) |exit| {
            std.debug.assert(exit.cleanup > 0 and exit.cleanup < targets.len);
            if (targets[exit.cleanup] != null) continue;
            targets[exit.cleanup] = self.chunk.here();
            for (0..exit.cleanup) |_| _ = try self.chunk.emit(.pop, 0);
            _ = try self.chunk.emit(.load_true, 0);
            joins[exit.cleanup] = try self.chunk.emit(.jump, 0);
        }
        self.chunk.patchToHere(skip_cleanup);
        for (exits) |exit| self.chunk.patchTo(exit.instruction, targets[exit.cleanup].?);
        for (joins) |join| if (join) |instruction| self.chunk.patchToHere(instruction);
    }

    fn compileDeleteMember(self: *Compiler, member: anytype, optional_chain: bool) CompileError!void {
        var exits: std.ArrayListUnmanaged(OptionalExit) = .empty;
        if (optional_chain) {
            try self.compileOptionalValue(member.object, &exits);
            if (member.optional) try self.emitOptionalExit(&exits, 1);
        } else {
            try self.compileExpr(member.object);
        }
        if (member.computed) |key| {
            try self.compileExpr(key);
            try self.recordEvaluationSite(try self.chunk.emit(.delete_index, @intFromBool(self.is_strict)), member.source);
        } else {
            try self.recordEvaluationSite(
                try self.chunk.emitAB(.delete_prop, try self.addMemberName(member.property), @intFromBool(self.is_strict)),
                member.source,
            );
        }
        if (optional_chain) try self.finishOptionalDeleteRegion(exits.items);
    }

    fn compileDelete(self: *Compiler, target: *Node) CompileError!void {
        switch (target.*) {
            .member => |member| try self.compileDeleteMember(member, false),
            .optional_chain => |inner| if (inner.* == .member)
                try self.compileDeleteMember(inner.member, true)
            else {
                // A non-reference is evaluated exactly once for side effects;
                // the Delete Operator result is unconditionally true.
                try self.compileExpr(target);
                _ = try self.chunk.emit(.pop, 0);
                _ = try self.chunk.emit(.load_true, 0);
            },
            .super_member => |member| {
                // Delete of a SuperReference always throws, but reference
                // construction performs GetThisBinding before evaluating a
                // computed key. The key is never coerced with ToPropertyKey.
                if (member.computed) |key| {
                    _ = try self.chunk.emit(.check_super_this, 0);
                    try self.compileExpr(key);
                    _ = try self.chunk.emit(.pop, 0);
                }
                _ = try self.chunk.emit(.delete_super, 0);
            },
            .identifier => |name| {
                const eval_extendable_depth = self.directEvalExtendableFrameDepth();
                switch (self.resolve(name)) {
                    // A frame slot is a declarative binding and cannot be deleted.
                    // Activation-local block/with records may still shadow it, so
                    // search exactly those records before taking the false fallback.
                    .local => |binding| {
                        const environment_depth = self.environment_depth - binding.lexical_environment_depth;
                        const eval_may_shadow = binding.parameter_with_eval_boundary or
                            (if (eval_extendable_depth) |ed| ed == 0 else false);
                        if (environment_depth == 0 and !eval_may_shadow)
                            _ = try self.chunk.emit(.load_false, 0)
                        else
                            _ = try self.chunk.emitAB(
                                .delete_name,
                                try self.chunk.addName(name),
                                if (eval_may_shadow) bc.delete_name_frame_limit_flag else environment_depth,
                            );
                    },
                    .upval => |upvalue| {
                        const environment_depth = self.environment_depth + upvalue.environment_depth;
                        const eval_may_shadow = if (eval_extendable_depth) |ed| ed < upvalue.depth else false;
                        if (environment_depth == 0 and !eval_may_shadow)
                            _ = try self.chunk.emit(.load_false, 0)
                        else
                            _ = try self.chunk.emitAB(
                                .delete_name,
                                try self.chunk.addName(name),
                                if (eval_may_shadow) (bc.delete_name_frame_limit_flag | upvalue.depth) else environment_depth,
                            );
                    },
                    // A scratch binding is declarative and nothing shadows it.
                    .scratch => _ = try self.chunk.emit(.load_false, 0),
                    // Environment-backed suspendable locals and globals need full
                    // ResolveBinding/DeleteBinding semantics at execution time.
                    .environment, .global => _ = try self.chunk.emitAB(
                        .delete_name,
                        try self.chunk.addName(name),
                        bc.delete_name_full_environment_depth,
                    ),
                }
            },
            else => {
                try self.compileExpr(target);
                _ = try self.chunk.emit(.pop, 0);
                _ = try self.chunk.emit(.load_true, 0);
            },
        }
    }

    fn finishOptionalTailRegion(self: *Compiler, exits: []const OptionalExit) CompileError!void {
        var targets: [3]?usize = .{ null, null, null };
        for (exits) |exit| {
            std.debug.assert(exit.cleanup > 0 and exit.cleanup < targets.len);
            if (targets[exit.cleanup] != null) continue;
            targets[exit.cleanup] = self.chunk.here();
            for (0..exit.cleanup) |_| _ = try self.chunk.emit(.pop, 0);
            _ = try self.chunk.emit(.ret_undef, 0);
        }
        for (exits) |exit| self.chunk.patchTo(exit.instruction, targets[exit.cleanup].?);
    }

    fn compileOptionalChain(self: *Compiler, inner: *Node, is_tail: bool) CompileError!void {
        var exits: std.ArrayListUnmanaged(OptionalExit) = .empty;
        if (is_tail and inner.* == .call) {
            try self.compileOptionalCall(inner.call, &exits, true);
            try self.finishOptionalTailRegion(exits.items);
            return;
        }

        try self.compileOptionalValue(inner, &exits);
        if (is_tail) {
            _ = try self.chunk.emit(.ret, 0);
            try self.finishOptionalTailRegion(exits.items);
        } else {
            try self.finishOptionalRegion(exits.items, 1);
        }
    }

    /// Lower one node on an unparenthesized optional-chain spine. Recursive
    /// calls are limited to member bases and call callees: computed keys and
    /// arguments are ordinary nested expressions, and a nested optional_chain
    /// wrapper therefore correctly terminates the outer chain at parentheses.
    fn compileOptionalValue(
        self: *Compiler,
        node: *Node,
        exits: *std.ArrayListUnmanaged(OptionalExit),
    ) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .member => |member| {
                try self.compileOptionalValue(member.object, exits);
                if (member.optional) try self.emitOptionalExit(exits, 1);
                if (member.computed) |key| {
                    try self.compileExpr(key);
                    try self.recordEvaluationSite(try self.chunk.emit(.get_index, 0), member.source);
                } else {
                    try self.recordEvaluationSite(try self.emitGetMemberName(member.property), member.source);
                }
            },
            .call => |call| try self.compileOptionalCall(call, exits, false),
            else => try self.compileExpr(node),
        }
    }

    /// Leave `[receiver, method]` on the operand stack. The member's base is
    /// checked before a computed key only for `?.[`; ordinary computed access
    /// retains its existing key-expression-before-RequireObjectCoercible order.
    fn compileOptionalMemberReference(
        self: *Compiler,
        member: anytype,
        exits: *std.ArrayListUnmanaged(OptionalExit),
    ) CompileError!void {
        try self.compileOptionalValue(member.object, exits);
        if (member.optional) try self.emitOptionalExit(exits, 1);
        _ = try self.chunk.emit(.dup, 0);
        if (member.computed) |key| {
            try self.compileExpr(key);
            try self.recordEvaluationSite(try self.chunk.emit(.get_index, 0), member.source);
        } else {
            try self.recordEvaluationSite(try self.emitGetMemberName(member.property), member.source);
        }
    }

    /// Parentheses terminate short-circuit propagation but preserve a member
    /// Reference for call `this` binding. Normalize the inner chain to two
    /// operands so `(base?.method)()` still calls with `this = base`, while a
    /// nullish base becomes an ordinary call of undefined (and therefore throws)
    /// unless the outer call is itself optional.
    fn compileParenthesizedOptionalMemberReference(
        self: *Compiler,
        member: anytype,
    ) CompileError!void {
        var inner_exits: std.ArrayListUnmanaged(OptionalExit) = .empty;
        try self.compileOptionalMemberReference(member, &inner_exits);
        try self.finishOptionalRegion(inner_exits.items, 2);
    }

    fn compileOptionalSuperReference(self: *Compiler, member: anytype) CompileError!void {
        // GetThisBinding precedes the computed key and the super lookup. Retain
        // that exact receiver below the method so an optional call can inspect
        // the method before argument evaluation and then bind the original this.
        _ = try self.chunk.emit(.load_this, 0);
        if (member.computed) |key| {
            try self.compileExpr(key);
            _ = try self.chunk.emit(.super_get_index, 0);
        } else {
            _ = try self.chunk.emit(.super_get, try self.chunk.addName(try value_mod.encodeStringKey(self.arena, member.property)));
        }
    }

    fn compileOptionalCall(
        self: *Compiler,
        call: anytype,
        exits: *std.ArrayListUnmanaged(OptionalExit),
        is_tail: bool,
    ) CompileError!void {
        const spread = hasSpread(call.args);

        var has_receiver = false;
        var identifier_eval_with_base = false;
        if (call.callee.* == .member) {
            try self.compileOptionalMemberReference(call.callee.member, exits);
            has_receiver = true;
        } else if (call.callee.* == .optional_chain and call.callee.optional_chain.* == .member) {
            try self.compileParenthesizedOptionalMemberReference(call.callee.optional_chain.member);
            has_receiver = true;
        } else if (call.callee.* == .super_member) {
            try self.compileOptionalSuperReference(call.callee.super_member);
            has_receiver = true;
        } else if (try self.emitDynamicIdentifierCallee(call.callee)) {
            has_receiver = true;
            identifier_eval_with_base = !call.optional and
                std.mem.eql(u8, call.callee.identifier, "eval");
        } else {
            try self.compileOptionalValue(call.callee, exits);
        }

        const direct_eval_bare = !has_receiver and !call.optional and
            call.callee.* == .identifier and std.mem.eql(u8, call.callee.identifier, "eval");
        if (call.optional) try self.emitOptionalExit(exits, if (has_receiver) 2 else 1);
        if (has_receiver) _ = try self.chunk.emit(.swap, 0); // [method, receiver]
        const eval_plan: ?u32 = if ((identifier_eval_with_base or direct_eval_bare) and self.scope != null)
            try self.addCurrentDirectEvalPlan()
        else
            null;

        if (spread) {
            if (is_tail and (identifier_eval_with_base or direct_eval_bare) and eval_plan == null) return error.Unsupported;
            try self.compileArgsArray(call.args);
            try self.recordCallSite(try self.chunk.emit(
                if (eval_plan != null)
                    if (has_receiver)
                        (if (is_tail) .tail_call_eval_activation_with_this_spread else .call_eval_activation_with_this_spread)
                    else
                        (if (is_tail) .tail_call_eval_activation_spread else .call_eval_activation_spread)
                else if (identifier_eval_with_base)
                    .call_eval_with_this_spread
                else if (direct_eval_bare)
                    .call_eval_spread
                else if (has_receiver)
                    if (is_tail) .tail_call_with_this_spread else .call_with_this_spread
                else if (is_tail)
                    .tail_call_spread
                else
                    .call_spread,
                eval_plan orelse 0,
            ), call);
            return;
        }

        for (call.args) |arg| try self.compileExpr(arg);
        if (eval_plan) |plan_index|
            try self.recordCallSite(try self.chunk.emitAB(
                if (has_receiver)
                    (if (is_tail) .tail_call_eval_activation_with_this else .call_eval_activation_with_this)
                else
                    (if (is_tail) .tail_call_eval_activation else .call_eval_activation),
                @intCast(call.args.len),
                plan_index,
            ), call)
        else
            try self.recordCallSite(try self.chunk.emit(
                if (identifier_eval_with_base)
                    if (is_tail) .tail_call_eval_with_this else .call_eval_with_this
                else if (direct_eval_bare)
                    if (is_tail) .tail_call_eval else .call_eval
                else if (has_receiver)
                    if (is_tail) .tail_call_with_this else .call_with_this
                else if (is_tail)
                    .tail_call
                else
                    .call,
                @intCast(call.args.len),
            ), call);
    }

    fn compileSuperCall(self: *Compiler, call: anytype, is_tail: bool) CompileError!void {
        const member = call.callee.super_member;
        // SuperProperty obtains the current this binding before evaluating a
        // computed key. Retain that exact receiver below the lookup result so
        // inherited getters and the eventual call both observe it.
        _ = try self.chunk.emit(.load_this, 0);
        if (member.computed) |key| {
            try self.compileExpr(key);
            _ = try self.chunk.emit(.super_get_index, 0);
        } else {
            _ = try self.chunk.emit(.super_get, try self.chunk.addName(try value_mod.encodeStringKey(self.arena, member.property)));
        }
        _ = try self.chunk.emit(.swap, 0); // [method, this]
        if (hasSpread(call.args)) {
            try self.compileArgsArray(call.args);
            try self.recordCallSite(try self.chunk.emit(if (is_tail) .tail_call_with_this_spread else .call_with_this_spread, 0), call);
            return;
        }
        for (call.args) |arg| try self.compileExpr(arg);
        try self.recordCallSite(try self.chunk.emit(if (is_tail) .tail_call_with_this else .call_with_this, @intCast(call.args.len)), call);
    }

    /// `tag`a${x}b`` → `tag(strings, x)`. The `template_object` opcode pushes the
    /// per-site cached+frozen GetTemplateObject strings array (shared with the
    /// tree-walker via the interpreter's `template_cache`, keyed by this AST
    /// node), so tiering no longer rebuilds/uncaches it — and a tail tagged
    /// template becomes a proper tail call (test262 tagged-template/tco-*).
    fn compileTaggedTemplate(self: *Compiler, site: *Node, tag: *Node, exprs: []*Node, is_tail: bool) CompileError!void {
        const ti = try self.chunk.addTemplate(site);
        const argc: u32 = @intCast(1 + exprs.len); // strings object + each substitution
        if (tag.* == .optional_chain and tag.optional_chain.* == .member) {
            // `(obj?.tag)`...`` preserves the member Reference receiver `obj`
            // while terminating inner short-circuiting.
            try self.compileParenthesizedOptionalMemberReference(tag.optional_chain.member);
            _ = try self.chunk.emit(.swap, 0); // [method, recv]
            _ = try self.chunk.emit(.template_object, ti);
            for (exprs) |e| try self.compileExpr(e);
            try self.recordTaggedTemplateSite(try self.chunk.emit(if (is_tail) .tail_call_with_this else .call_with_this, argc), site);
            return;
        }
        if (tag.* == .member and tag.member.computed == null and !tag.member.optional) {
            // `obj.tag`...`` → this = obj. Fetch the tag (RequireObjectCoercible +
            // any getter) BEFORE the arguments, per spec order.
            const m = tag.member;
            try self.compileExpr(m.object);
            _ = try self.chunk.emit(.dup, 0);
            try self.recordEvaluationSite(try self.emitGetMemberName(m.property), m.source);
            _ = try self.chunk.emit(.swap, 0); // [method, recv]
            _ = try self.chunk.emit(.template_object, ti);
            for (exprs) |e| try self.compileExpr(e);
            try self.recordTaggedTemplateSite(try self.chunk.emit(if (is_tail) .tail_call_with_this else .call_with_this, argc), site);
            return;
        }
        if (tag.* == .member) {
            const m = tag.member;
            if (m.optional or m.computed == null) return error.Unsupported;
            // MemberExpression evaluation completes before GetTemplateObject or
            // any substitution. Keep one receiver below the computed lookup so
            // the eventual tag call observes the original base as `this`.
            try self.compileExpr(m.object);
            _ = try self.chunk.emit(.dup, 0);
            try self.compileExpr(m.computed.?);
            _ = try self.chunk.emit(.get_index, 0);
            _ = try self.chunk.emit(.swap, 0); // [method, recv]
            _ = try self.chunk.emit(.template_object, ti);
            for (exprs) |e| try self.compileExpr(e);
            try self.recordTaggedTemplateSite(try self.chunk.emit(if (is_tail) .tail_call_with_this else .call_with_this, argc), site);
            return;
        }
        if (tag.* == .super_member) {
            // A super property Reference reads through the home object's parent
            // but calls with the current this binding, never the super base.
            const m = tag.super_member;
            _ = try self.chunk.emit(.load_this, 0);
            if (m.computed) |key| {
                try self.compileExpr(key);
                _ = try self.chunk.emit(.super_get_index, 0);
            } else {
                _ = try self.chunk.emit(.super_get, try self.chunk.addName(try value_mod.encodeStringKey(self.arena, m.property)));
            }
            _ = try self.chunk.emit(.swap, 0); // [tag, this]
            _ = try self.chunk.emit(.template_object, ti);
            for (exprs) |e| try self.compileExpr(e);
            try self.recordTaggedTemplateSite(try self.chunk.emit(if (is_tail) .tail_call_with_this else .call_with_this, argc), site);
            return;
        }
        if (try self.emitDynamicIdentifierCallee(tag)) {
            _ = try self.chunk.emit(.swap, 0); // [tag, WithBaseObject]
            _ = try self.chunk.emit(.template_object, ti);
            for (exprs) |e| try self.compileExpr(e);
            try self.recordTaggedTemplateSite(try self.chunk.emit(if (is_tail) .tail_call_with_this else .call_with_this, argc), site);
            return;
        }
        // Plain tag (identifier / call / …): this = undefined.
        try self.compileExpr(tag);
        _ = try self.chunk.emit(.template_object, ti);
        for (exprs) |e| try self.compileExpr(e);
        try self.recordTaggedTemplateSite(try self.chunk.emit(if (is_tail) .tail_call else .call, argc), site);
    }

    fn binaryOpcode(op: ast.BinaryOp) bc.Op {
        return switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .pow => .pow,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            .eq => .eq,
            .neq => .neq,
            .eq_strict => .eq_strict,
            .neq_strict => .neq_strict,
            .instanceof => .instance_of,
            .in_op => .in_op,
            .bit_and => .bit_and,
            .bit_or => .bit_or,
            .bit_xor => .bit_xor,
            .shl => .shl,
            .shr => .shr,
            .ushr => .ushr,
        };
    }

    fn logicalPeekOpcode(op: ast.LogicalOp) bc.Op {
        return switch (op) {
            .@"and" => .jump_if_false_peek,
            .@"or" => .jump_if_true_peek,
            // ECMA-262 CoalesceExpression evaluates the RHS only when the left
            // value is null or undefined; falsy values remain on the stack as
            // the expression result.
            .nullish => .jump_if_not_nullish_peek,
        };
    }

    /// Compile a left-deep chain of binary, logical and comma links without
    /// recursing down its left spine (#935). The parser builds `a + b + c` in a
    /// loop and a template literal desugars to two links per substitution, so
    /// long concatenations and large templates reached a spine thousands of
    /// links deep, and recursing once per link overflowed the native stack.
    ///
    /// The emitted bytecode is identical to the recursive form's. Each arm is a
    /// post-order sequence -- binary: left, right, op; comma: first, pop,
    /// second; logical: left, peek-jump, pop, right, patch -- so emitting the
    /// leftmost operand and then each link's tail bottom-up produces the same
    /// instructions in the same order, mixed spines included.
    noinline fn compileChain(self: *Compiler, top: *Node) CompileError!void {
        var spine: ast.ChainSpine(*Node) = .{};
        defer spine.deinit(self.arena);
        var link = top;
        while (true) {
            try spine.push(self.arena, link);
            const left = ast.chainLeft(link);
            if (!isCompileChainLink(left)) break;
            link = left;
        }
        try self.compileExpr(ast.chainLeft(link));
        while (spine.pop()) |next| switch (next.*) {
            .binary => |b| {
                try self.compileExpr(b.right);
                _ = try self.chunk.emit(binaryOpcode(b.op), 0);
            },
            .sequence => |sq| {
                _ = try self.chunk.emit(.pop, 0);
                try self.compileExpr(sq.second);
            },
            .logical => |l| {
                const short = try self.chunk.emit(logicalPeekOpcode(l.op), 0);
                _ = try self.chunk.emit(.pop, 0);
                try self.compileExpr(l.right);
                self.chunk.patchToHere(short);
            },
            else => unreachable,
        };
    }

    /// Whether `node` continues a chain `compileChain` can emit as left-then-right.
    /// A private brand check compiles only its right operand, so it stays an
    /// ordinary operand and keeps the dedicated `.binary` path.
    fn isCompileChainLink(node: *const Node) bool {
        return switch (node.*) {
            .binary => |b| !(b.op == .in_op and b.left.* == .private_identifier),
            .logical, .sequence => true,
            else => false,
        };
    }

    fn compileExpr(self: *Compiler, node: *Node) CompileError!void {
        try self.checkNesting();
        switch (node.*) {
            .number => |n| {
                const ci = try self.chunk.addConst(Value.num(n));
                _ = try self.chunk.emit(.load_const, ci);
            },
            .bigint_lit => |b| {
                const text = b.text orelse try std.fmt.allocPrint(self.arena, "{d}", .{b.value});
                _ = try self.chunk.emit(.load_bigint, try self.chunk.addName(text));
            },
            .string => |s| {
                const ci = try self.addStringConst(s);
                _ = try self.chunk.emit(.load_const, ci);
            },
            .directive => |d| {
                const ci = try self.addStringConst(d.text);
                _ = try self.chunk.emit(.load_const, ci);
            },
            .boolean => |b| _ = try self.chunk.emit(if (b) .load_true else .load_false, 0),
            .null_lit => _ = try self.chunk.emit(.load_null, 0),
            .undefined_lit => _ = try self.chunk.emit(.load_undefined, 0),
            .regex_literal => |r| {
                // A fresh RegExp per evaluation (so `yield /abc/i` works); pattern
                // and flags are stored as names and rebuilt at runtime.
                _ = try self.chunk.emitAB(.make_regex, try self.chunk.addName(r.pattern), try self.chunk.addName(r.flags));
            },
            .identifier => |name| try self.emitLoad(name),
            .private_identifier => unreachable, // valid only as the LHS of private `in`
            .unary => |u| {
                if (u.op == .typeof and u.operand.* == .identifier) {
                    if (try self.dynamicBindingReferencePlan(u.operand.identifier)) |reference| {
                        try self.emitLoadBindingReference(reference, false, false, true);
                        _ = try self.chunk.emit(.typeof_op, 0);
                        return;
                    }
                }
                // `typeof <unresolved global>` must yield "undefined", not throw,
                // so a global-identifier operand loads non-throwingly.
                if (u.op == .typeof and u.operand.* == .identifier and
                    self.resolve(u.operand.identifier) == .global)
                {
                    _ = try self.chunk.emit(.load_var_or_undef, try self.chunk.addName(u.operand.identifier));
                    _ = try self.chunk.emit(.typeof_op, 0);
                    return;
                }
                try self.compileExpr(u.operand);
                _ = try self.chunk.emit(switch (u.op) {
                    .neg => .neg,
                    .pos => .pos,
                    .not => .not,
                    .typeof => .typeof_op,
                    .bit_not => .bit_not,
                    .void_op => .void_op,
                    .to_string => .to_string,
                }, 0);
            },
            .delete_expr => |target| try self.compileDelete(target),
            .binary => |b| {
                if (b.op == .in_op and b.left.* == .private_identifier) {
                    const name = b.left.private_identifier.name;
                    try self.compileExpr(b.right);
                    _ = try self.chunk.emit(
                        if (isUnresolvedPrivateName(name)) .private_name_in else .private_in,
                        try self.chunk.addName(name),
                    );
                    return;
                }
                if (isCompileChainLink(b.left)) return self.compileChain(node);
                try self.compileExpr(b.left);
                try self.compileExpr(b.right);
                _ = try self.chunk.emit(binaryOpcode(b.op), 0);
            },
            .sequence => |s| {
                if (isCompileChainLink(s.first)) return self.compileChain(node);
                try self.compileExpr(s.first);
                _ = try self.chunk.emit(.pop, 0);
                try self.compileExpr(s.second);
            },
            .logical => |l| {
                if (isCompileChainLink(l.left)) return self.compileChain(node);
                try self.compileExpr(l.left);
                const short = try self.chunk.emit(logicalPeekOpcode(l.op), 0);
                _ = try self.chunk.emit(.pop, 0);
                try self.compileExpr(l.right);
                self.chunk.patchToHere(short);
            },
            .assign => |a| if (self.in_field_initializer and a.value.* == .field_init_value and a.target.* == .member) {
                const member = a.target.member;
                if (member.computed != null) return error.Unsupported;
                try self.compileExpr(member.object);
                try self.compileExpr(a.value);
                _ = try self.chunk.emit(.init_class_field, try self.chunk.addName(member.property));
            } else switch (a.target.*) {
                .identifier => |name| {
                    const reference = try self.assignmentBindingReferencePlan(name);
                    // NamedEvaluation names `x = function(){}` (a bare, unparenthesized
                    // identifier target); `(x) = …` is not an IdentifierRef.
                    try self.compileNamedExpr(a.value, if (!a.target_parenthesized) name else null);
                    if (reference) |binding|
                        try self.emitStoreBindingReferenceLeavingValue(binding)
                    else
                        try self.emitStore(name);
                },
                .member => |m| {
                    try self.compileExpr(m.object);
                    if (m.computed) |ce| {
                        try self.compileExpr(ce);
                        try self.compileExpr(a.value);
                        try self.recordEvaluationSite(try self.chunk.emit(.set_index, 0), m.source);
                    } else {
                        try self.compileExpr(a.value);
                        try self.recordEvaluationSite(try self.emitSetMemberName(m.property), m.source);
                    }
                },
                .super_member => try self.compileSuperAssign(a),
                .call => try self.emitCallTargetRejection(a.target, .assignment, true),
                // Destructuring assignment `[a,b] = v` / `{x} = v`. Keep the
                // complete operation in bytecode: frame-mode functions must
                // write their statically resolved slots, while resumable and
                // program chunks use Environment or scratch-backed activation
                // temps. The shared native lowering also preserves suspension
                // in defaults and computed keys.
                .arr_pattern, .obj_pattern => {
                    try self.compileDestructuringAssign(a.target, a.value);
                },
                else => return error.Unsupported,
            },
            // Logical assignment on a member target must resolve the reference
            // once across the read, short-circuit, and possible write.
            .logical_assign => |a| switch (a.target.*) {
                .identifier => try self.compileIdentifierLogicalAssign(a),
                .member => try self.compileMemberLogicalAssign(a),
                .super_member => try self.compileSuperLogicalAssign(a),
                else => return error.Unsupported,
            },
            .op_assign => |oa| switch (oa.target.*) {
                // Identifier target: load the old value, apply the op, store back.
                // #732 owns the broader dynamic-`with` Reference path for
                // ordinary reads/compound/update/call expressions; #731 keeps
                // its activation-owned lowering scoped to destructuring and
                // simple `var` initialization.
                .identifier => |name| {
                    const reference = try self.assignmentBindingReferencePlan(name);
                    if (reference) |binding|
                        try self.emitLoadBindingReference(binding, true, false, false)
                    else
                        try self.emitLoad(name);
                    try self.compileExpr(oa.value);
                    _ = try self.chunk.emit(try compoundAssignmentOp(oa.op), 0);
                    if (reference) |binding|
                        try self.emitStoreBindingReferenceLeavingValue(binding)
                    else
                        try self.emitStore(name);
                },
                .member => try self.compileMemberCompoundAssign(oa),
                .super_member => try self.compileSuperCompoundAssign(oa),
                .call => try self.emitCallTargetRejection(oa.target, .assignment, true),
                else => return error.Unsupported,
            },
            .conditional => |c| {
                try self.compileExpr(c.cond);
                const to_else = try self.chunk.emit(.jump_if_false, 0);
                try self.compileExpr(c.consequent);
                const to_end = try self.chunk.emit(.jump, 0);
                self.chunk.patchToHere(to_else);
                try self.compileExpr(c.alternate);
                self.chunk.patchToHere(to_end);
            },
            .function => |fnode| {
                const fi = try self.compileFunction(node, fnode, true);
                _ = try self.chunk.emit(.make_closure, fi);
            },
            .class_expr => try self.compileClass(node, null, false),
            .call => |c| {
                const spread = hasSpread(c.args);
                if (spread and c.optional) return error.Unsupported;
                if (c.callee.* == .super_member) {
                    try self.compileSuperCall(c, false);
                } else if (c.callee.* == .member and c.callee.member.computed == null) {
                    // `recv.name(args)`: bind `this = recv` at the call site.
                    const m = c.callee.member;
                    if (spread) {
                        if (m.optional) return error.Unsupported;
                        try self.compileExpr(m.object);
                        _ = try self.chunk.emit(.dup, 0);
                        try self.recordEvaluationSite(try self.emitGetMemberName(m.property), m.source);
                        _ = try self.chunk.emit(.swap, 0);
                        try self.compileArgsArray(c.args);
                        try self.recordCallSite(try self.chunk.emit(.call_with_this_spread, 0), c);
                    } else {
                        // Fetch the method (RequireObjectCoercible on the receiver +
                        // any getter) BEFORE the arguments, per spec order, then call
                        // with this = recv. Mirrors the computed-member path so a
                        // nullish receiver throws before an argument is evaluated.
                        try self.compileExpr(m.object);
                        _ = try self.chunk.emit(.dup, 0);
                        try self.recordEvaluationSite(try self.emitGetMemberName(m.property), m.source);
                        _ = try self.chunk.emit(.swap, 0);
                        for (c.args) |arg| try self.compileExpr(arg);
                        try self.recordCallSite(try self.chunk.emit(.call_with_this, @intCast(c.args.len)), c);
                    }
                } else if (c.callee.* == .member) {
                    const m = c.callee.member;
                    if (m.optional or m.computed == null) return error.Unsupported;
                    try self.compileExpr(m.object);
                    _ = try self.chunk.emit(.dup, 0);
                    try self.compileExpr(m.computed.?);
                    try self.recordEvaluationSite(try self.chunk.emit(.get_index, 0), m.source);
                    _ = try self.chunk.emit(.swap, 0);
                    if (spread) {
                        try self.compileArgsArray(c.args);
                        try self.recordCallSite(try self.chunk.emit(.call_with_this_spread, 0), c);
                    } else {
                        for (c.args) |arg| try self.compileExpr(arg);
                        try self.recordCallSite(try self.chunk.emit(.call_with_this, @intCast(c.args.len)), c);
                    }
                } else if (c.callee.* == .optional_chain and c.callee.optional_chain.* == .member) {
                    try self.compileParenthesizedOptionalMemberReference(c.callee.optional_chain.member);
                    _ = try self.chunk.emit(.swap, 0);
                    if (spread) {
                        try self.compileArgsArray(c.args);
                        try self.recordCallSite(try self.chunk.emit(.call_with_this_spread, 0), c);
                    } else {
                        for (c.args) |arg| try self.compileExpr(arg);
                        try self.recordCallSite(try self.chunk.emit(.call_with_this, @intCast(c.args.len)), c);
                    }
                } else {
                    const is_eval = c.callee.* == .identifier and std.mem.eql(u8, c.callee.identifier, "eval");
                    const eval_plan: ?u32 = if (self.scope != null and is_eval)
                        try self.addCurrentDirectEvalPlan()
                    else
                        null;
                    if (try self.emitDynamicIdentifierCallee(c.callee)) {
                        _ = try self.chunk.emit(.swap, 0); // [callee, WithBaseObject]
                        if (spread) {
                            try self.compileArgsArray(c.args);
                            try self.recordCallSite(try self.chunk.emit(
                                if (eval_plan != null)
                                    .call_eval_activation_with_this_spread
                                else if (is_eval)
                                    .call_eval_with_this_spread
                                else
                                    .call_with_this_spread,
                                eval_plan orelse 0,
                            ), c);
                        } else {
                            for (c.args) |arg| try self.compileExpr(arg);
                            if (eval_plan) |plan_index|
                                try self.recordCallSite(try self.chunk.emitAB(.call_eval_activation_with_this, @intCast(c.args.len), plan_index), c)
                            else
                                try self.recordCallSite(try self.chunk.emit(
                                    if (is_eval) .call_eval_with_this else .call_with_this,
                                    @intCast(c.args.len),
                                ), c);
                        }
                        return;
                    }
                    try self.compileExpr(c.callee);
                    if (spread) {
                        try self.compileArgsArray(c.args);
                        try self.recordCallSite(try self.chunk.emit(
                            if (eval_plan != null)
                                .call_eval_activation_spread
                            else if (is_eval)
                                .call_eval_spread
                            else
                                .call_spread,
                            eval_plan orelse 0,
                        ), c);
                    } else {
                        for (c.args) |arg| try self.compileExpr(arg);
                        if (eval_plan) |plan_index|
                            try self.recordCallSite(try self.chunk.emitAB(.call_eval_activation, @intCast(c.args.len), plan_index), c)
                        else
                            // A bare `eval(...)` in an env-mode body is a candidate
                            // direct eval if the callee is the eval intrinsic.
                            try self.recordCallSite(try self.chunk.emit(if (is_eval) .call_eval else .call, @intCast(c.args.len)), c);
                    }
                }
            },
            .optional_chain => |inner| try self.compileOptionalChain(inner, false),
            .this_expr => _ = try self.chunk.emit(.load_this, 0),
            .new_target_expr => _ = try self.chunk.emit(if (self.in_field_initializer) .load_undefined else .load_new_target, 0),
            .import_meta => _ = try self.chunk.emit(.load_import_meta, 0),
            .member => |m| {
                try self.compileExpr(m.object);
                if (m.computed) |ce| {
                    try self.compileExpr(ce);
                    try self.recordEvaluationSite(try self.chunk.emit(.get_index, 0), m.source);
                } else {
                    try self.recordEvaluationSite(try self.emitGetMemberName(m.property), m.source);
                }
            },
            .super_member => |m| {
                // `super.x` / `super[e]` read: GetSuperBase + [[Get]] with `this`
                // receiver, via the super_get opcodes (home_object is live in the
                // generator frame). The call form is handled in the `.call` arm.
                if (m.computed) |ce| {
                    // MakeSuperPropertyReference performs GetThisBinding before
                    // evaluating the computed key. In a derived constructor,
                    // `super[super()]` must therefore reject the uninitialized
                    // outer receiver without executing the inner SuperCall.
                    _ = try self.chunk.emit(.check_super_this, 0);
                    try self.compileExpr(ce);
                    _ = try self.chunk.emit(.super_get_index, 0);
                } else {
                    _ = try self.chunk.emit(.super_get, try self.chunk.addName(try value_mod.encodeStringKey(self.arena, m.property)));
                }
            },
            .super_call => |call| {
                const args = call.args;
                _ = try self.chunk.emit(.load_super_constructor, 0);
                if (self.is_default_constructor) {
                    const rest_slot = self.chunk.rest_parameter_index orelse return error.Unsupported;
                    if (rest_slot >= self.chunk.parameter_slots.len) return error.Unsupported;
                    _ = try self.chunk.emit(.super_construct_default, self.chunk.parameter_slots[rest_slot]);
                } else if (hasSpread(args)) {
                    try self.compileArgsArray(args);
                    _ = try self.chunk.emit(.super_construct_spread, 0);
                } else {
                    for (args) |arg| try self.compileExpr(arg);
                    _ = try self.chunk.emit(.super_construct, @intCast(args.len));
                }
                try self.compileClassInitializers(self.derived_instance_initializers);
            },
            .new_expr => |n| {
                try self.compileExpr(n.callee);
                if (hasSpread(n.args)) {
                    try self.compileArgsArray(n.args);
                    try self.recordEvaluationSite(try self.chunk.emit(.new_spread, 0), n.source);
                } else {
                    for (n.args) |arg| try self.compileExpr(arg);
                    try self.recordEvaluationSite(try self.chunk.emit(.new_call, @intCast(n.args.len)), n.source);
                }
            },
            .field_init_value => |value| {
                if (!self.in_field_initializer) return error.Unsupported;
                try self.compileNamedExpr(value.expression, value.name);
            },
            .object_lit => |props| {
                _ = try self.chunk.emit(.new_object, 0);
                for (props) |p| {
                    // Object spread lowers everywhere (`init_spread` is the same
                    // CopyDataProperties helper the tree-walker uses), so a nested
                    // non-generator function that spreads (`*g(){ yield {...(()=>({...x}))()} }`)
                    // no longer bails the whole generator. Accessors share the
                    // same DefineProperty path in every bytecode mode.
                    if (p.is_spread or p.accessor != .none) {
                        if (p.is_spread) {
                            try self.compileExpr(p.value); // CopyDataProperties source
                            _ = try self.chunk.emit(.init_spread, 0);
                            continue;
                        }
                        // Getter/setter: push key, push the function, install.
                        if (p.key_expr) |ke| {
                            try self.compileExpr(ke);
                            _ = try self.chunk.emit(.to_property_key, 0);
                        } else {
                            const ci = try self.addStringConst(p.key);
                            _ = try self.chunk.emit(.load_const, ci);
                        }
                        const gi = try self.compileFunction(p.value, p.value.function, false);
                        _ = try self.chunk.emit(.make_closure, gi);
                        _ = try self.chunk.emit(if (p.accessor == .get) .init_getter else .init_setter, 0);
                        continue;
                    }
                    if (p.key_expr) |ke| {
                        // Computed key: evaluate the key and run ToPropertyKey (its
                        // toString/valueOf) BEFORE the value, per the spec's
                        // PropertyDefinitionEvaluation order.
                        try self.compileExpr(ke);
                        _ = try self.chunk.emit(.to_property_key, 0);
                        if (p.value.* == .class_expr and p.value.class_expr.name.len == 0) {
                            // Retain the canonical property key as an ordinary
                            // activation input across suspended heritage/keys.
                            _ = try self.chunk.emit(.dup, 0);
                            try self.compileClass(p.value, null, true);
                        } else try self.compileExpr(p.value);
                        _ = try self.chunk.emit(.init_prop_computed, literalFunctionFlags(p.value));
                    } else {
                        try self.compileNamedExpr(p.value, if (p.proto_setter) null else p.key);
                        if (p.proto_setter) {
                            _ = try self.chunk.emit(.init_proto, 0); // `__proto__: v` colon form
                        } else {
                            _ = try self.chunk.emitAB(.init_prop, try self.chunk.addName(try value_mod.encodeStringKey(self.arena, p.key)), literalFunctionFlags(p.value) & bc.literal_function_method);
                        }
                    }
                }
            },
            .array_lit => |elems| {
                _ = try self.chunk.emit(.new_array, 0);
                for (elems) |e| {
                    if (e.* == .elision) {
                        _ = try self.chunk.emit(.array_append_hole, 0); // `[,]` — a hole
                        continue;
                    }
                    if (e.* == .spread) {
                        try self.compileExpr(e.spread);
                        _ = try self.chunk.emit(.array_spread, 0);
                    } else {
                        try self.compileExpr(e);
                        _ = try self.chunk.emit(.array_append, 0);
                    }
                }
            },
            .update => |u| try self.compileUpdate(u.inc, u.prefix, u.target),
            .tagged_template => |t| try self.compileTaggedTemplate(node, t.tag, t.exprs, false),
            .yield_expr => |y| {
                if (!self.in_generator) return error.Unsupported;
                if (y.delegate) {
                    try self.compileYieldStar(y.argument.?);
                } else {
                    if (y.argument) |arg| try self.compileExpr(arg) else _ = try self.chunk.emit(.load_undefined, 0);
                    // AsyncGeneratorYield first `Await`s the operand, so e.g.
                    // `yield Promise.reject(e)` rejects the pending `next()`.
                    if (self.in_async) _ = try self.chunk.emit(.await_op, 0);
                    _ = try self.chunk.emit(.gen_yield, 0);
                }
            },
            // `await e` suspends like a yield; the async driver promisifies the
            // value and resumes with the settled result (or injects a throw).
            .await_expr => |a| {
                if (!self.in_async) return error.Unsupported;
                try self.compileExpr(a.argument);
                _ = try self.chunk.emit(.await_op, 0);
            },
            .import_call => |ic| {
                try self.compileExpr(ic.specifier);
                if (ic.options) |options|
                    try self.compileExpr(options)
                else
                    _ = try self.chunk.emit(.load_undefined, 0);
                _ = try self.chunk.emit(.import_call, try self.chunk.addName(ic.phase));
            },
            // Statement-only nodes never appear in expression position.
            else => return error.Unsupported,
        }
    }

    /// Prefix yields the new numeric value; postfix yields the old numeric value.
    fn compileUpdate(self: *Compiler, inc: bool, prefix: bool, target: *Node) CompileError!void {
        switch (target.*) {
            .identifier => |name| {
                // `++`/`--` are ToNumeric(old) ± 1, not `old + 1`: a raw `.add`
                // would string-concatenate a string operand and TypeError a
                // BigInt. The inc/dec opcodes add 1 of the numeric operand type.
                const step: bc.Op = if (inc) .inc else .dec;
                const reference = try self.assignmentBindingReferencePlan(name);
                if (prefix) {
                    if (reference) |binding|
                        try self.emitLoadBindingReference(binding, true, false, false)
                    else
                        try self.emitLoad(name);
                    _ = try self.chunk.emit(step, 0);
                    if (reference) |binding|
                        try self.emitStoreBindingReferenceLeavingValue(binding)
                    else
                        try self.emitStore(name); // leaves the new value
                } else {
                    if (reference) |binding|
                        try self.emitLoadBindingReference(binding, true, false, false)
                    else
                        try self.emitLoad(name);
                    _ = try self.chunk.emit(.to_numeric, 0); // postfix result is the numeric old value
                    _ = try self.chunk.emit(.dup, 0); // keep the numeric old value
                    _ = try self.chunk.emit(step, 0);
                    if (reference) |binding|
                        try self.emitStoreBindingReference(binding)
                    else {
                        try self.emitStore(name);
                        _ = try self.chunk.emit(.pop, 0); // discard the new value, leave the old
                    }
                }
            },
            .member => try self.compileMemberUpdate(inc, prefix, target),
            .super_member => try self.compileSuperUpdate(inc, prefix, target),
            .call => try self.emitCallTargetRejection(target, bc.NotAReference.update(inc, prefix), true),
            else => return error.Unsupported,
        }
    }

    /// `yield* X`: delegate to `X`'s iterator per the spec's YieldStar algorithm
    /// (14.4.14 runtime semantics). The desugared loop dispatches on *how the
    /// delegating generator was resumed* — a `gen_yield_star` suspend pushes a
    /// `[value, kind]` pair on resume so the loop can forward `.throw(e)` to the
    /// inner `throw` method and `.return(v)` to the inner `return` method, not
    /// just relay `.next(v)`.
    ///
    /// Pseudocode (kind: 0 = next, 1 = throw, 2 = return):
    ///     it = GetIterator(X); recv_v = undefined; recv_k = 0
    ///     loop:
    ///       if recv_k == 0:  r = it.next(recv_v)
    ///       elif recv_k == 1:
    ///         m = GetMethod(it, "throw")
    ///         if m == undefined: IteratorClose(it); throw TypeError
    ///         r = m.call(it, recv_v)
    ///       else: // recv_k == 2
    ///         m = GetMethod(it, "return")
    ///         if m == undefined: return recv_v        // generator returns
    ///         r = m.call(it, recv_v)
    ///         if r.done: return r.value               // generator returns
    ///         goto yield
    ///       // (next / throw join)
    ///       if not IsObject(r): throw TypeError
    ///       if r.done: break with value r.value
    ///       yield: [recv_v, recv_k] = yield* r.value
    ///     // value of the whole expression:
    ///     r.value
    fn compileYieldStar(self: *Compiler, arg: *Node) CompileError!void {
        const async_d = self.in_async; // delegate to an async iterator?
        const it = try self.freshProtocolTemp(); // the iterator
        const r = try self.freshProtocolTemp(); // the last `{value, done}` result
        const recv_v = try self.freshProtocolTemp(); // value carried by the resume
        const recv_k = try self.freshProtocolTemp(); // resume kind: 0 next / 1 throw / 2 return
        const next_m = try self.freshProtocolTemp(); // the iterator's captured `next` method
        const m = try self.freshProtocolTemp(); // a GetMethod(it, throw|return) result
        const ch = self.chunk;
        const done_n = try ch.addName("done");
        const value_n = try ch.addName("value");

        // it = GetIterator(arg); recv_v = undefined; recv_k = 0 (start with `next`).
        try self.compileExpr(arg);
        _ = try ch.emit(if (async_d) .async_iter_of else .iter_of, 0);
        try self.emitDefineActivationTemp(it);
        try self.emitLoadActivationTemp(it);
        _ = try ch.emit(.get_prop, try ch.addName("next"));
        try self.emitDefineActivationTemp(next_m);
        _ = try ch.emit(.load_undefined, 0);
        try self.emitDefineActivationTemp(recv_v);
        _ = try ch.emit(.load_const, try ch.addConst(Value.num(0)));
        try self.emitDefineActivationTemp(recv_k);

        const top = ch.here();
        // if (recv_k == 0) fall through to the `next` branch, else jump to throw/return.
        try self.emitLoadActivationTemp(recv_k);
        _ = try ch.emit(.load_const, try ch.addConst(Value.num(0)));
        _ = try ch.emit(.eq_strict, 0);
        const to_nonnext = try ch.emit(.jump_if_false, 0);

        // --- next branch: r = next.call(it, recv_v) ---
        try self.emitLoadActivationTemp(next_m);
        try self.emitLoadActivationTemp(it);
        try self.emitLoadActivationTemp(recv_v);
        _ = try ch.emitAB(.call_with_this, 1, 0);
        if (async_d) _ = try ch.emit(.await_op, 0);
        try self.emitDefineActivationTemp(r);
        const to_join_a = try ch.emit(.jump, 0); // -> normal/throw join

        // --- recv_k == 1 ? throw branch : return branch ---
        ch.patchToHere(to_nonnext);
        try self.emitLoadActivationTemp(recv_k);
        _ = try ch.emit(.load_const, try ch.addConst(Value.num(1)));
        _ = try ch.emit(.eq_strict, 0);
        const to_return = try ch.emit(.jump_if_false, 0);

        // --- throw branch ---
        // m = GetMethod(it, "throw")
        try self.emitLoadActivationTemp(it);
        _ = try ch.emit(.get_prop, try ch.addName("throw"));
        try self.emitDefineActivationTemp(m);
        const to_has_throw = try self.emitJumpIfNotStrictlyNullish(m);
        // No `throw` method: IteratorClose(it) (call `return` if present, ignoring
        // its result) then throw a TypeError. Closing first lets the inner
        // iterator release resources, matching the spec.
        try self.emitLoadActivationTemp(it);
        _ = try ch.emit(.get_prop, try ch.addName("return"));
        try self.emitDefineActivationTemp(m);
        const to_skip_close = try self.emitJumpIfNotStrictlyNullish(m);
        const to_after_close = try ch.emit(.jump, 0); // return absent: skip the call
        ch.patchToHere(to_skip_close);
        try self.emitLoadActivationTemp(m); // func
        try self.emitLoadActivationTemp(it); // this
        _ = try ch.emitAB(.call_with_this, 0, 0); // it.return()
        if (async_d) _ = try ch.emit(.await_op, 0);
        _ = try ch.emit(.assert_iter_result, 0); // IteratorClose requires Object result
        _ = try ch.emit(.pop, 0); // ignore the close result
        ch.patchToHere(to_after_close);
        // ECMA-262 15.5.5 step 7.b.iii.4: throw intrinsic %TypeError% directly
        // without consulting user-mutable global/lexical `TypeError`.
        _ = try ch.emit(.throw_type_error, try ch.addConst(Value.str("The iterator does not provide a 'throw' method")));
        // has a `throw` method: r = m.call(it, recv_v)
        ch.patchToHere(to_has_throw);
        try self.emitLoadActivationTemp(m);
        try self.emitLoadActivationTemp(it);
        try self.emitLoadActivationTemp(recv_v);
        _ = try ch.emitAB(.call_with_this, 1, 0);
        if (async_d) _ = try ch.emit(.await_op, 0);
        try self.emitDefineActivationTemp(r);
        const to_join_b = try ch.emit(.jump, 0); // -> normal/throw join

        // --- return branch ---
        ch.patchToHere(to_return);
        // ECMA-262 27.6.3.8 AsyncGeneratorUnwrapYieldResumption awaits the
        // resumption value ONLY for `return` (before GetMethod(it, "return")),
        // never for `next` or `throw`. If awaiting rejects, ECMA-262 15.5.5
        // converts the completion into ThrowCompletion and loops back to `top`
        // so the rejection is forwarded to `inner.throw(err)`.
        if (async_d) {
            const none = std.math.maxInt(u32);
            const ph = try self.emitPushHandler(.push_handler, none, none);
            try self.emitLoadActivationTemp(recv_v);
            _ = try ch.emit(.await_op, 0);
            try self.emitStoreActivationTempDiscard(recv_v);
            try self.emitPopHandler();
            const to_after_unwrap = try ch.emit(.jump, 0);
            ch.code.items[ph].a = @intCast(ch.here());
            try self.emitStoreActivationTempDiscard(recv_v);
            _ = try ch.emit(.load_const, try ch.addConst(Value.num(1)));
            try self.emitStoreActivationTempDiscard(recv_k);
            _ = try ch.emit(.jump, @intCast(top));
            ch.patchToHere(to_after_unwrap);
        }
        // m = GetMethod(it, "return")
        try self.emitLoadActivationTemp(it);
        _ = try ch.emit(.get_prop, try ch.addName("return"));
        try self.emitDefineActivationTemp(m);
        const to_has_return = try self.emitJumpIfNotStrictlyNullish(m);
        // No `return` method: ECMA-262 15.5.5 step 7.b.iii awaits
        // `received.[[Value]]` in an async generator before returning it
        // (running any enclosing finally).
        try self.emitLoadActivationTemp(recv_v);
        if (async_d) _ = try ch.emit(.await_op, 0);
        _ = try ch.emit(.abrupt_return, 0);
        // has a `return` method: r = m.call(it, recv_v)
        ch.patchToHere(to_has_return);
        try self.emitLoadActivationTemp(m);
        try self.emitLoadActivationTemp(it);
        try self.emitLoadActivationTemp(recv_v);
        _ = try ch.emitAB(.call_with_this, 1, 0);
        if (async_d) _ = try ch.emit(.await_op, 0);
        try self.emitDefineActivationTemp(r);
        try self.emitLoadActivationTemp(r);
        _ = try ch.emit(.assert_iter_result, 0);
        _ = try ch.emit(.pop, 0);
        // if (r.done) the delegating generator returns r.value; else yield it.
        try self.emitLoadActivationTemp(r);
        _ = try ch.emit(.get_prop, done_n);
        const to_return_yield = try ch.emit(.jump_if_false, 0);
        try self.emitLoadActivationTemp(r);
        _ = try ch.emit(.get_prop, value_n);
        _ = try ch.emit(.abrupt_return, 0);

        // --- normal/throw join: validate r, branch on done ---
        ch.patchToHere(to_join_a);
        ch.patchToHere(to_join_b);
        try self.emitLoadActivationTemp(r);
        _ = try ch.emit(.assert_iter_result, 0);
        _ = try ch.emit(.pop, 0);
        try self.emitLoadActivationTemp(r);
        _ = try ch.emit(.get_prop, done_n);
        const to_yield = try ch.emit(.jump_if_false, 0);
        const to_end = try ch.emit(.jump, 0); // done -> the whole expression's value

        // --- yield, then resume with [recv_v, recv_k] and loop ---
        // A *sync* generator's `yield*` yields the inner result object itself
        // (`GeneratorYield(innerResult)`), so its own `value`/`done` pass through
        // to the consumer untouched. An *async* generator yields IteratorValue
        // directly here; AsyncFromSyncIteratorContinuation already unwraps sync
        // iterator values, while a real async iterator's yielded promise value
        // must not be unwrapped.
        ch.patchToHere(to_yield);
        ch.patchToHere(to_return_yield);
        if (async_d) {
            try self.emitLoadActivationTemp(r);
            _ = try ch.emit(.get_prop, value_n);
        } else {
            try self.emitLoadActivationTemp(r); // yield the inner result object as-is
        }
        _ = try ch.emit(.gen_yield_star, 0); // resume pushes [value, kind] (kind on top)
        try self.emitStoreActivationTempDiscard(recv_k);
        try self.emitStoreActivationTempDiscard(recv_v);
        _ = try ch.emit(.jump, @intCast(top));

        // yield* evaluates to the final `r.value` when the inner iterator is done.
        ch.patchToHere(to_end);
        try self.emitLoadActivationTemp(r);
        _ = try ch.emit(.get_prop, value_n);
    }

    fn emitJumpIfNotStrictlyNullish(self: *Compiler, temp: ActivationTemp) CompileError!usize {
        const ch = self.chunk;

        try self.emitLoadActivationTemp(temp);
        _ = try ch.emit(.load_undefined, 0);
        _ = try ch.emit(.eq_strict, 0);
        const to_check_null = try ch.emit(.jump_if_false, 0);
        const to_absent = try ch.emit(.jump, 0);

        ch.patchToHere(to_check_null);
        try self.emitLoadActivationTemp(temp);
        _ = try ch.emit(.load_null, 0);
        _ = try ch.emit(.eq_strict, 0);
        const to_present = try ch.emit(.jump_if_false, 0);

        ch.patchToHere(to_absent);
        return to_present;
    }

    const CompiledMemberRef = struct {
        object: ActivationTemp,
        key: ?ActivationTemp,
        property: []const u8,
        source: []const u8,
    };

    const CompiledSuperRef = struct {
        base: ActivationTemp,
        key: ?ActivationTemp,
        property: []const u8,
    };

    /// Resolve a SuperReference once. Computed references perform
    /// GetThisBinding before evaluating the key, capture GetSuperBase after the
    /// key expression, and optionally defer ToPropertyKey until PutValue (plain
    /// assignment). Activation-owned temps preserve both facts across a
    /// getter/RHS suspension without re-reading the mutable home prototype.
    fn compileSuperRef(
        self: *Compiler,
        target: *Node,
        require_base: bool,
        coerce_key: bool,
    ) CompileError!CompiledSuperRef {
        if (self.mode == .program or target.* != .super_member)
            return error.Unsupported;
        const member = target.super_member;

        var key: ?ActivationTemp = null;
        if (member.computed) |key_expr| {
            _ = try self.chunk.emit(.check_super_this, 0);
            try self.compileExpr(key_expr);
            if (!coerce_key) {
                const key_temp = try self.freshActivationTemp();
                try self.emitDefineActivationTemp(key_temp);
                key = key_temp;
            }
        }

        _ = try self.chunk.emit(.super_base, @intFromBool(require_base));
        const base = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(base);

        if (member.computed != null and coerce_key) {
            _ = try self.chunk.emit(.to_property_key, 0);
            const key_temp = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(key_temp);
            key = key_temp;
        }
        return .{ .base = base, .key = key, .property = member.property };
    }

    fn emitLoadSuperRefBase(self: *Compiler, ref: CompiledSuperRef) CompileError!void {
        try self.emitLoadActivationTemp(ref.base);
        if (ref.key) |key| try self.emitLoadActivationTemp(key);
    }

    fn emitGetSuperRef(self: *Compiler, ref: CompiledSuperRef) CompileError!void {
        try self.emitLoadSuperRefBase(ref);
        _ = try self.chunk.emit(
            if (ref.key != null) .super_get_index_from else .super_get_from,
            if (ref.key != null) 0 else try self.addMemberName(ref.property),
        );
    }

    fn emitSetSuperRef(self: *Compiler, ref: CompiledSuperRef) CompileError!void {
        _ = try self.chunk.emitAB(
            if (ref.key != null) .super_set_index_from else .super_set_from,
            if (ref.key != null) @intFromBool(self.is_strict) else try self.addMemberName(ref.property),
            if (ref.key != null) 0 else @intFromBool(self.is_strict),
        );
    }

    fn compileSuperAssign(self: *Compiler, assignment: anytype) CompileError!void {
        // Assignment evaluates the SuperReference before the RHS but defers a
        // computed ToPropertyKey until PutValue. Capture the raw key and base,
        // then preserve the RHS while that one key coercion runs.
        const ref = try self.compileSuperRef(assignment.target, false, false);
        try self.compileExpr(assignment.value);
        const result = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(result);
        try self.emitLoadSuperRefBase(ref);
        try self.emitLoadActivationTemp(result);
        try self.emitSetSuperRef(ref);
    }

    fn compileIdentifierLogicalAssign(self: *Compiler, assignment: anytype) CompileError!void {
        const name = assignment.target.identifier;
        const reference = try self.assignmentBindingReferencePlan(name);
        if (reference) |binding|
            try self.emitLoadBindingReference(binding, true, false, false)
        else
            try self.emitLoad(name);
        const short = try self.chunk.emit(switch (assignment.op) {
            .@"and" => .jump_if_false_peek,
            .@"or" => .jump_if_true_peek,
            .nullish => .jump_if_not_nullish_peek,
        }, 0);

        _ = try self.chunk.emit(.pop, 0);
        try self.compileNamedExpr(assignment.value, if (!assignment.target_parenthesized) name else null);
        if (reference) |binding|
            try self.emitStoreBindingReferenceLeavingValue(binding)
        else
            try self.emitStore(name);

        if (reference) |binding| {
            const to_end = try self.chunk.emit(.jump, 0);
            self.chunk.patchToHere(short);
            try self.emitClearBindingReference(binding);
            self.chunk.patchToHere(to_end);
        } else {
            self.chunk.patchToHere(short);
        }
    }

    fn compileSuperLogicalAssign(self: *Compiler, assignment: anytype) CompileError!void {
        const ref = try self.compileSuperRef(assignment.target, true, true);
        try self.emitGetSuperRef(ref);
        const short = try self.chunk.emit(switch (assignment.op) {
            .@"and" => .jump_if_false_peek,
            .@"or" => .jump_if_true_peek,
            .nullish => .jump_if_not_nullish_peek,
        }, 0);

        _ = try self.chunk.emit(.pop, 0);
        try self.compileExpr(assignment.value);
        const result = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(result);
        try self.emitLoadSuperRefBase(ref);
        try self.emitLoadActivationTemp(result);
        try self.emitSetSuperRef(ref);
        self.chunk.patchToHere(short);
    }

    fn compileSuperCompoundAssign(self: *Compiler, assignment: anytype) CompileError!void {
        const ref = try self.compileSuperRef(assignment.target, true, true);
        try self.emitGetSuperRef(ref);
        try self.compileExpr(assignment.value);
        _ = try self.chunk.emit(try compoundAssignmentOp(assignment.op), 0);

        const result = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(result);
        try self.emitLoadSuperRefBase(ref);
        try self.emitLoadActivationTemp(result);
        try self.emitSetSuperRef(ref);
    }

    fn compileMemberRef(self: *Compiler, target: *Node) CompileError!CompiledMemberRef {
        // Optional-chain targets keep their explicit unsupported admission: a
        // deleted/absent base must short-circuit the whole assignment instead
        // of throwing from RequireObjectCoercible, which this Reference shape
        // does not model yet.
        if (target.* != .member or target.member.optional)
            return error.Unsupported;
        const member = target.member;

        // Evaluate the Reference once. Frame-mode temps are real activation
        // slots so recursion cannot overwrite them; environment-mode temps live
        // in the generator/async activation and survive suspension; program
        // chunks hold theirs in #706 activation-local Exec scratch.
        const object = try self.freshActivationTemp();
        try self.compileExpr(member.object);
        try self.emitDefineActivationTemp(object);

        var key: ?ActivationTemp = null;
        if (member.computed) |key_expr| {
            // PropertyAccessors evaluates the key expression before checking
            // the base, but RequireObjectCoercible precedes observable
            // ToPropertyKey. Store the resulting key string so GetValue and
            // PutValue cannot invoke user coercion twice.
            try self.compileExpr(key_expr);
            try self.emitLoadActivationTemp(object);
            try self.recordEvaluationSite(try self.chunk.emit(.require_object_coercible, 1), member.source);
            _ = try self.chunk.emit(.to_property_key, 0);
            const key_temp = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(key_temp);
            key = key_temp;
        }
        return .{ .object = object, .key = key, .property = member.property, .source = member.source };
    }

    fn emitLoadMemberRefBase(self: *Compiler, ref: CompiledMemberRef) CompileError!void {
        try self.emitLoadActivationTemp(ref.object);
        if (ref.key) |key| try self.emitLoadActivationTemp(key);
    }

    fn emitGetMemberRef(self: *Compiler, ref: CompiledMemberRef) CompileError!void {
        try self.emitLoadMemberRefBase(ref);
        if (ref.key != null)
            try self.recordEvaluationSite(try self.chunk.emit(.get_index, 0), ref.source)
        else
            try self.recordEvaluationSite(try self.emitGetMemberName(ref.property), ref.source);
    }

    fn emitSetMemberRef(self: *Compiler, ref: CompiledMemberRef) CompileError!void {
        if (ref.key != null)
            try self.recordEvaluationSite(try self.chunk.emit(.set_index, 0), ref.source)
        else
            try self.recordEvaluationSite(try self.emitSetMemberName(ref.property), ref.source);
    }

    fn compileMemberLogicalAssign(self: *Compiler, assignment: anytype) CompileError!void {
        const ref = try self.compileMemberRef(assignment.target);

        try self.emitGetMemberRef(ref);
        const short = try self.chunk.emit(switch (assignment.op) {
            .@"and" => .jump_if_false_peek,
            .@"or" => .jump_if_true_peek,
            .nullish => .jump_if_not_nullish_peek,
        }, 0);

        _ = try self.chunk.emit(.pop, 0);
        try self.emitLoadMemberRefBase(ref);
        // The suspendable VM snapshots its operand stack, so keeping the
        // resolved base/key below the RHS also roots the exact Reference across
        // yield/await without another environment lookup or allocation.
        try self.compileExpr(assignment.value);
        try self.emitSetMemberRef(ref);
        self.chunk.patchToHere(short);
    }

    fn compileMemberCompoundAssign(self: *Compiler, assignment: anytype) CompileError!void {
        // ECMA-262 Assignment Operators: Runtime Semantics: Evaluation resolves
        // lref and performs GetValue before evaluating the RHS, then applies the
        // binary operation before PutValue on that same Reference.
        const ref = try self.compileMemberRef(assignment.target);
        try self.emitGetMemberRef(ref);
        // Binary evaluation retains the pre-RHS old value on the suspendable
        // operand stack, matching GetValue before the RHS and rooting it across
        // yield/await.
        try self.compileExpr(assignment.value);
        _ = try self.chunk.emit(try compoundAssignmentOp(assignment.op), 0);

        const result = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(result);
        try self.emitLoadMemberRefBase(ref);
        try self.emitLoadActivationTemp(result);
        try self.emitSetMemberRef(ref);
    }

    fn compileMemberUpdate(self: *Compiler, inc: bool, prefix: bool, target: *Node) CompileError!void {
        // ECMA-262 Update Expressions resolves lhs once, then performs GetValue,
        // ToNumeric, the numeric-type-specific ±1, and PutValue in that order.
        const ref = try self.compileMemberRef(target);
        try self.emitGetMemberRef(ref);
        _ = try self.chunk.emit(.to_numeric, 0);

        var old: ?ActivationTemp = null;
        if (!prefix) {
            const old_temp = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(old_temp);
            try self.emitLoadActivationTemp(old_temp);
            old = old_temp;
        }
        _ = try self.chunk.emit(if (inc) .inc else .dec, 0);
        const updated = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(updated);

        try self.emitLoadMemberRefBase(ref);
        try self.emitLoadActivationTemp(updated);
        try self.emitSetMemberRef(ref);
        if (!prefix) {
            _ = try self.chunk.emit(.pop, 0);
            try self.emitLoadActivationTemp(old.?);
        }
    }

    fn compileSuperUpdate(self: *Compiler, inc: bool, prefix: bool, target: *Node) CompileError!void {
        const ref = try self.compileSuperRef(target, true, true);
        try self.emitGetSuperRef(ref);
        _ = try self.chunk.emit(.to_numeric, 0);

        var old: ?ActivationTemp = null;
        if (!prefix) {
            const old_temp = try self.freshActivationTemp();
            try self.emitDefineActivationTemp(old_temp);
            try self.emitLoadActivationTemp(old_temp);
            old = old_temp;
        }
        _ = try self.chunk.emit(if (inc) .inc else .dec, 0);
        const updated = try self.freshActivationTemp();
        try self.emitDefineActivationTemp(updated);

        try self.emitLoadSuperRefBase(ref);
        try self.emitLoadActivationTemp(updated);
        try self.emitSetSuperRef(ref);
        if (!prefix) {
            _ = try self.chunk.emit(.pop, 0);
            try self.emitLoadActivationTemp(old.?);
        }
    }

    fn compoundAssignmentOp(op: ast.BinaryOp) CompileError!bc.Op {
        return switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .pow => .pow,
            .bit_and => .bit_and,
            .bit_or => .bit_or,
            .bit_xor => .bit_xor,
            .shl => .shl,
            .shr => .shr,
            .ushr => .ushr,
            else => error.Unsupported,
        };
    }

    /// A unique, user-unreferenceable temp name (contains a NUL byte).
    fn freshTemp(self: *Compiler) CompileError![]const u8 {
        const n = self.tmp_counter;
        self.tmp_counter += 1;
        return std.fmt.allocPrint(self.arena, "\x00ys{d}", .{n});
    }

    fn freshActivationTemp(self: *Compiler) CompileError!ActivationTemp {
        // Program chunks have neither a frame nor a private activation
        // Environment (#706): a synthesized name would resolve against the
        // shared global environment, so nested or parallel evaluations of the
        // same program could collide on it. Bounded Exec-owned scratch slots
        // keep these temporaries activation-local instead.
        if (self.mode == .program) {
            const index = self.scratch_count;
            self.scratch_count += 1;
            return .{ .scratch = index };
        }
        const name = try self.freshTemp();
        if (self.scope) |scope| _ = if (self.function_binding_phase == .parameters)
            try scope.addParameter(self.arena, name)
        else
            try scope.addLocal(self.arena, name, false, false);
        return .{ .named = name };
    }

    fn freshProtocolTemp(self: *Compiler) CompileError!ActivationTemp {
        // Generator/async bytecode replaces its current lexical Environment at
        // loop boundaries. Protocol state spans those replacements and
        // suspension, so anchor it in the suspendable activation's private
        // variable Environment. Ordinary functions use frame locals and
        // programs use Exec scratch through the general helper.
        if (self.mode == .function and self.scope == null)
            return .{ .environment_var = try self.freshTemp() };
        return self.freshActivationTemp();
    }

    fn emitDefineActivationTemp(self: *Compiler, temp: ActivationTemp) CompileError!void {
        switch (temp) {
            .named => |name| return self.emitDefineActivationTempNamed(name),
            .environment_var => |name| return self.emitDefine(name),
            .scratch => |index| _ = try self.chunk.emit(.scratch_store, index),
        }
    }

    fn emitDefineActivationTempNamed(self: *Compiler, name: []const u8) CompileError!void {
        if (self.scope != null) return self.emitDefine(name);
        // Env-mode generator/async functions have no frame slots. Keep compiler
        // state in their private activation Environment instead of `def_var`.
        _ = try self.chunk.emitAB(.def_lex, try self.chunk.addName(name), 1);
    }

    fn emitLoadActivationTemp(self: *Compiler, temp: ActivationTemp) CompileError!void {
        switch (temp) {
            .named, .environment_var => |name| return self.emitLoad(name),
            .scratch => |index| _ = try self.chunk.emit(.scratch_load, index),
        }
    }

    fn emitStoreActivationTempDiscard(self: *Compiler, temp: ActivationTemp) CompileError!void {
        switch (temp) {
            .named, .environment_var => |name| {
                try self.emitStore(name);
                _ = try self.chunk.emit(.pop, 0);
            },
            .scratch => |index| _ = try self.chunk.emit(.scratch_store, index),
        }
    }

    fn hasSpread(args: []const *Node) bool {
        for (args) |a| if (a.* == .spread) return true;
        return false;
    }

    fn compileClass(self: *Compiler, node: *Node, inferred_name: ?[]const u8, name_from_stack: bool) CompileError!void {
        self.observeCaptureScopes();
        const c = node.class_expr;
        const captures_frame = if (self.scope) |scope|
            try classDeferredBodiesCaptureFrame(self.arena, scope, c.members, c.name, self.stack_floor)
        else
            false;

        // ClassDefinitionEvaluation creates its lexical Environment before
        // evaluating heritage, with an explicit class binding already in TDZ.
        try self.pushLexicalScope();
        defer self.popLexicalScope();
        if (c.name.len > 0) if (self.scope) |scope|
            try scope.addEnvironmentLexical(self.arena, c.name, true);
        try self.emitEnterClassEnvironment();
        if (c.name.len > 0) try self.emitDeclareEnvironmentLexicalName(c.name, true);

        const saved_strict = self.is_strict;
        self.is_strict = true;
        defer self.is_strict = saved_strict;
        var input_count: u32 = @intFromBool(name_from_stack);
        if (c.superclass) |superclass| {
            try self.compileExpr(superclass);
            _ = try self.chunk.emit(.prepare_class_heritage, 0);
            input_count += 2;
        }
        const capture_environment = if (captures_frame) capture: {
            const plan = try self.arena.create(bc.DirectEvalPlan);
            plan.* = try buildDirectEvalPlan(
                self.arena,
                self.scope.?,
                if (self.function_binding_phase == .parameters) .parameter else .variable,
                self.environment_depth,
                true,
            );
            break :capture plan;
        } else null;
        const class_index = try self.chunk.addClass(node, capture_environment);
        self.chunk.classes.items[class_index].inferred_name = inferred_name;
        self.chunk.classes.items[class_index].name_from_stack = name_from_stack;
        // ClassDefinitionEvaluation creates a fresh PrivateEnvironment only
        // when PrivateBoundIdentifiers is non-empty, after heritage validation.
        // Computed names and construction then share that one identity.
        if (classHasPrivateBoundNames(c.members))
            _ = try self.chunk.emit(.prepare_class_private_environment, class_index);
        const computed_count = try self.compileClassComputedKeys(c.members);
        input_count = std.math.add(u32, input_count, computed_count) catch return error.OutOfMemory;
        _ = try self.chunk.emitAB(.eval_class, class_index, input_count);
        try self.emitExitClassEnvironment();
    }

    fn compileClassComputedKeys(self: *Compiler, members: []const ast.ClassMember) CompileError!u32 {
        var count: u32 = 0;
        for (members) |m| {
            if (m.static_block != null) continue;
            if (m.key_expr) |ke| {
                try self.compileExpr(ke);
                // ClassElementName evaluation includes ToPropertyKey. Its user
                // effects (or abrupt completion) precede the next element name,
                // even when that later expression suspends the activation.
                _ = try self.chunk.emit(.to_property_key, 0);
                count += 1;
            }
        }
        return count;
    }

    fn classHasPrivateBoundNames(members: []const ast.ClassMember) bool {
        for (members) |member|
            if (member.is_private) return true;
        return false;
    }

    /// Build a fresh array holding a call/new's argument list, expanding any
    /// `...spread` element — for the variadic `*_spread` call opcodes.
    fn compileArgsArray(self: *Compiler, args: []const *Node) CompileError!void {
        _ = try self.chunk.emit(.new_array, 0);
        for (args) |a| {
            if (a.* == .spread) {
                try self.compileExpr(a.spread);
                _ = try self.chunk.emit(.array_spread, 0);
            } else {
                try self.compileExpr(a);
                _ = try self.chunk.emit(.array_append, 0);
            }
        }
    }

    fn addCurrentDirectEvalPlan(self: *Compiler) CompileError!u32 {
        self.observeCaptureScopes();
        const scope = self.scope orelse return error.Unsupported;
        if (self.function_binding_phase == .parameters)
            if (self.chunk.parameter_direct_eval_plan) |plan_index| return plan_index;
        const plan = try buildDirectEvalPlan(
            self.arena,
            scope,
            if (self.function_binding_phase == .parameters) .parameter else .variable,
            self.environment_depth,
            false,
        );
        const plan_index = try self.chunk.addDirectEvalPlan(plan);
        if (self.function_binding_phase == .parameters)
            self.chunk.parameter_direct_eval_plan = plan_index;
        return plan_index;
    }

    /// Whether a plain nested function can wait for its first call. Its body
    /// then compiles against a frozen copy of this scope chain, so anything
    /// the compiler reads from this Compiler rather than from that chain
    /// keeps the function eager. If the deferred body is later rejected,
    /// its closures run on the tree-walker over a live view of the defining
    /// frame (`LazyFunction.fallback_plan`), which needs the body record of
    /// every frame in the chain. A generator or async body has no frame: a
    /// function in one resolves names against its closure's Environment, as
    /// one defined directly in program code does.
    fn lazyEligible(self: *Compiler, fnode: *const ast.FunctionNode) bool {
        if (self.lazy_program == null) return false;
        if (self.function_binding_phase == .parameters) return false;
        if (self.in_field_initializer) return false;
        if (fnode.is_arrow and self.derived_instance_initializers.len != 0) return false;
        if (fnode.uses_direct_eval) return false;
        var scope = self.scope;
        var phase = self.function_binding_phase;
        while (scope) |sc| : ({
            phase = sc.parent_binding_phase;
            scope = sc.parent;
        }) {
            if (phase == .parameters or sc.may_extend_environment) return false;
        }
        return self.withDepthOfChain() == 0;
    }

    fn compileFunction(
        self: *Compiler,
        definition_node: *const Node,
        fnode: *const ast.FunctionNode,
        named_expr: bool,
    ) CompileError!u32 {
        self.observeCaptureScopes();
        // InstantiateGeneratorFunctionObject / InstantiateAsyncFunctionObject
        // capture the current lexical environment. Env-mode bodies need live
        // views of defining frame slots, with the same binding identity and
        // runtime-record ordering as direct eval (never copied local values).
        const capture_environment = if ((fnode.is_generator or fnode.is_async) and self.scope != null) blk: {
            const plan = try self.arena.create(bc.DirectEvalPlan);
            plan.* = try buildDirectEvalPlan(
                self.arena,
                self.scope.?,
                if (self.function_binding_phase == .parameters) .parameter else .variable,
                self.environment_depth,
                true,
            );
            break :blk plan;
        } else null;
        // A `using` in the body's statement lists lowers as a resource scope
        // (see the `.block` arm); only a `for`/`for-of` HEAD `using` still keeps
        // a frame-mode body on the tree walker, as in compilePlainFunctionInner.
        // Build this function's slot namespace: parameters first, then every
        // function-scoped declaration in the body (not descending into nested
        // functions). The scope chains to the enclosing function for upvalues.
        const scope = try self.arena.create(FnScope);
        const has_self_binding = named_expr and fnode.has_name_binding and !fnode.is_arrow;
        const self_environment_depth: u32 = @intFromBool(has_self_binding);
        const parent_direct_eval_environment_depth = std.math.add(
            u32,
            self.environment_depth,
            self_environment_depth,
        ) catch return error.Unsupported;
        const tdz: TdzChecks = if (fnode.is_generator or !fnode.is_async) .none else try functionTdzChecks(self.arena, self.hash_state, fnode, self.stack_floor);
        scope.* = .{
            .parent = self.scope,
            .self_name = if (has_self_binding) fnode.name else "",
            .parent_binding_phase = self.function_binding_phase,
            .hash_state = self.hash_state,
            .names = .{ .state = self.hash_state },
            .parent_environment_depth = self.environment_depth,
            .parent_direct_eval_environment_depth = parent_direct_eval_environment_depth,
            .parent_with_depth = self.with_depth,
            .tdz_checks = tdz == .all,
            .tdz_names = tdz.names(),
        };

        var template_admission: bc.FnTemplateAdmission = undefined;
        var lazy: ?*LazyFunction = null;
        const suspendable = fnode.is_generator or fnode.is_async;
        const sub: ?*Chunk = if (suspendable and self.lazy_program != null) blk: {
            lazy = try self.arena.create(LazyFunction);
            lazy.?.* = .{
                .program = self.lazy_program.?,
                .fnode = fnode,
                .parent = null,
                .parent_binding_phase = self.function_binding_phase,
                .environment_depth = self.environment_depth,
                .with_depth = self.with_depth,
                .named_expr = named_expr,
                .debug_checkpoints = self.debug_checkpoints,
            };
            template_admission = lazy.?.pendingAdmission();
            break :blk null;
        } else if (fnode.is_generator) blk: {
            var rejection: ?GeneratorRejection = null;
            const compiled = try compileGeneratorInner(self.arena, fnode, self.debug_checkpoints, self.hash_state, self.stack_floor, &rejection, self.lazy_program);
            template_admission = .generator_compiled;
            break :blk compiled;
        } else if (fnode.is_async) blk: {
            var rejection: ?AsyncRejection = null;
            const compiled = try compileAsyncInner(self.arena, fnode, self.debug_checkpoints, self.hash_state, self.stack_floor, &rejection, self.lazy_program);
            template_admission = .async_compiled;
            break :blk compiled;
        } else if (self.lazyEligible(fnode)) blk: {
            // Defer the body to its first call, against the scope chain as it
            // stands here (see `LazyFunction`).
            lazy = try self.arena.create(LazyFunction);
            lazy.?.* = .{
                .program = self.lazy_program.?,
                .fnode = fnode,
                .parent = if (self.scope) |parent| try parent.freeze(self.arena) else null,
                .parent_binding_phase = self.function_binding_phase,
                .environment_depth = self.environment_depth,
                .with_depth = self.with_depth,
                .named_expr = named_expr,
                .debug_checkpoints = self.debug_checkpoints,
            };
            template_admission = .plain_compiled;
            break :blk null;
        } else blk: {
            const body_tdz: TdzChecks = try functionTdzChecks(self.arena, self.hash_state, fnode, self.stack_floor);
            scope.tdz_checks = body_tdz == .all;
            scope.tdz_names = body_tdz.names();
            const body: PlainBodyContext = .{
                .arena = self.arena,
                .hash_state = self.hash_state,
                .stack_floor = self.stack_floor,
                .derived_instance_initializers = if (fnode.is_arrow) self.derived_instance_initializers else &.{},
                .debug_checkpoints = self.debug_checkpoints,
                .lazy_program = self.lazy_program,
            };
            break :blk compilePlainBody(body, scope, fnode, &template_admission) catch |err| switch (err) {
                // A function defined directly in program code runs on the
                // tree-walker; a nested one takes its parent along.
                error.Rejected => if (self.scope == null) break :blk null else return error.Unsupported,
                error.Unsupported => return error.Unsupported,
                error.OutOfMemory => return error.OutOfMemory,
                error.StackExhausted => return error.StackExhausted,
            };
        };
        if (fnode.is_generator or fnode.is_async) {
            for (fnode.params) |p| _ = try scope.addLocal(self.arena, p.name, false, false);
        }
        const tmpl = try self.arena.create(bc.FnTemplate);
        tmpl.* = .{
            .capture_environment = capture_environment,
            .name = fnode.name,
            .name_const = if (fnode.name.len == 0) null else try self.addStringConst(fnode.name),
            .definition_node = definition_node,
            // A *named function expression* (not a declaration, not an inferred
            // name, not a method, not an arrow) self-binds its own name in an
            // enclosing immutable scope — recorded here so `make_closure` wraps
            // the closure env.
            .self_name = if (named_expr and fnode.has_name_binding and !fnode.is_arrow) fnode.name else "",
            .params = fnode.params,
            .is_expr_body = fnode.is_expr_body,
            .body = fnode.body,
            .source = fnode.source,
            .uses_arguments = fnode.uses_arguments,
            .uses_direct_eval = fnode.uses_direct_eval,
            .is_generator = fnode.is_generator,
            .is_async = fnode.is_async,
            .is_arrow = fnode.is_arrow,
            .is_method = fnode.is_method,
            .is_strict = fnode.is_strict,
            .admission = template_admission,
            .chunk = sub,
            .lazy = lazy,
            .local_count = if (lazy == null) scope.count else 0,
        };
        return self.chunk.addFn(tmpl);
    }

    // ---- loop bookkeeping -------------------------------------------------

    /// The finally region of a scope holding `await using` resources. Async
    /// DisposeResources awaits each [Symbol.asyncDispose] result in turn, so it
    /// cannot run inside one opcode: a throw completion is parked as the
    /// scope's pending error, then each of the `count` async resources is
    /// stepped and awaited under its own catch so a rejection folds into the
    /// SuppressedError chain instead of escaping, and the synchronous tail
    /// throws whatever accumulated. `dispose_scope 1` itself only throws once
    /// the scope is empty, which the same catch collects.
    fn emitAsyncDisposeRegion(self: *Compiler, count: usize) CompileError!void {
        _ = count;
        const none = std.math.maxInt(u32);
        _ = try self.chunk.emit(.dispose_seed_completion, 0);
        // Loop until `dispose_scope 1` drains the scope's disposables list and
        // pushes `false`. A throwing sync `using` catches into
        // `dispose_record_error` and jumps back to `loop_top` so earlier
        // `await using` resources are never skipped.
        const loop_top = self.chunk.here();
        const guard = try self.emitPushHandler(.push_handler, none, none);
        _ = try self.chunk.emit(.dispose_scope, 1);
        const done_loop = try self.chunk.emit(.jump_if_false, 0);
        _ = try self.chunk.emit(.await_op, 0);
        _ = try self.chunk.emit(.pop, 0);
        // Pop the per-iteration handler on the back-edge without decrementing
        // compile-time `handler_depth`; `done_loop` below closes it once.
        _ = try self.chunk.emit(.pop_handler, 0);
        _ = try self.chunk.emit(.jump, @intCast(loop_top));
        self.chunk.code.items[guard].a = @intCast(self.chunk.here());
        _ = try self.chunk.emit(.dispose_record_error, 0);
        _ = try self.chunk.emit(.jump, @intCast(loop_top));
        self.chunk.patchToHere(done_loop);
        _ = try self.chunk.emit(.pop, 0);
        try self.emitPopHandler();
        _ = try self.chunk.emit(.dispose_scope, 0);
    }

    /// Every handler push/pop goes through these so `handler_depth` mirrors the
    /// runtime handler stack. `push_handler_catch` records the depth below the
    /// incoming exception; it is still one handler.
    fn emitPushHandler(self: *Compiler, op: bc.Op, catch_pc: u32, finally_pc: u32) CompileError!usize {
        const at = try self.chunk.emitAB(op, catch_pc, finally_pc);
        try self.handler_active_finally.append(self.arena, self.active_finally);
        self.handler_depth += 1;
        return at;
    }

    fn emitPopHandler(self: *Compiler) CompileError!void {
        std.debug.assert(self.handler_depth > 0);
        _ = try self.chunk.emit(.pop_handler, 0);
        _ = self.handler_active_finally.pop();
        self.handler_depth -= 1;
    }

    /// The operand of an `abrupt_break`/`abrupt_continue`:
    /// - bits 21..31 (11 bits): `to_pop` handlers to unwind
    /// - bits 10..20 (11 bits): target lexical environment depth
    /// - bits  0..9  (10 bits): enclosing finally `[cval, kind]` records still
    ///   above the target's stack depth after the outermost popped handler
    ///   restores its `stack_depth`.
    fn abruptJumpOperand(self: *Compiler, loop: *const Loop) CompileError!u32 {
        const to_pop = self.handler_depth - loop.handler_depth;
        const outermost_af = self.handler_active_finally.items[loop.handler_depth];
        std.debug.assert(outermost_af >= loop.active_finally);
        const drop_records = outermost_af - loop.active_finally;
        if (to_pop >= (1 << 11) or loop.environment_depth >= (1 << 11) or drop_records >= (1 << 10))
            return error.Unsupported;
        self.has_abrupt_jump = true;
        return (to_pop << 21) | (loop.environment_depth << 10) | drop_records;
    }

    /// A break/continue issued from inside a finally body overrides that
    /// finally's in-flight completion. Each such body between the site and the
    /// target left a two-word [value, kind] record on the operand stack that
    /// `end_finally` will now never consume; drop them so the target sees the
    /// operand stack it expects (a for-in's three-word state, for instance).
    fn emitDiscardActiveFinallyRecords(self: *Compiler, loop: *const Loop) CompileError!void {
        var remaining = self.active_finally - loop.active_finally;
        while (remaining > 0) : (remaining -= 1) {
            _ = try self.chunk.emit(.pop, 0);
            _ = try self.chunk.emit(.pop, 0);
        }
    }

    /// Annex B: a call expression in assignment-target position is evaluated
    /// for its effects, then rejected. The call's value is dropped and the
    /// ReferenceError carries the shape's wording; the trailing `load_undefined`
    /// is unreachable and only keeps an expression's stack shape regular.
    fn emitCallTargetRejection(self: *Compiler, call: *Node, shape: bc.NotAReference, as_expression: bool) CompileError!void {
        try self.compileExpr(call);
        _ = try self.chunk.emit(.pop, 0);
        _ = try self.chunk.emit(.throw_not_a_reference, @backingInt(shape));
        if (as_expression) _ = try self.chunk.emit(.load_undefined, 0);
    }

    fn pushLoop(self: *Compiler) CompileError!*Loop {
        const loop = try self.arena.create(Loop);
        loop.* = .{
            .finally_depth = self.finally_depth,
            .environment_depth = self.environment_depth,
            .handler_depth = self.handler_depth,
            .active_finally = self.active_finally,
        };
        try self.loops.append(self.arena, loop);
        return loop;
    }

    fn pushLabel(self: *Compiler, label: []const u8, labels_iteration: bool) CompileError!*Loop {
        const target = try self.arena.create(Loop);
        target.* = .{
            .label = label,
            .is_loop = false,
            .labels_iteration = labels_iteration,
            .finally_depth = self.finally_depth,
            .environment_depth = self.environment_depth,
            .handler_depth = self.handler_depth,
            .active_finally = self.active_finally,
        };
        try self.loops.append(self.arena, target);
        return target;
    }

    fn popLoop(self: *Compiler) void {
        _ = self.loops.pop();
    }

    fn currentBreakTarget(self: *Compiler, label: ?[]const u8) ?*Loop {
        var i = self.loops.items.len;
        while (i > 0) {
            i -= 1;
            const target = self.loops.items[i];
            if (label) |needle| {
                if (target.label) |have| if (std.mem.eql(u8, have, needle)) return target;
            } else if (target.is_loop) {
                // An unlabeled `break` targets the innermost iteration statement or
                // switch (both carry is_loop), NOT an enclosing labeled block/stmt
                // wrapper (is_loop == false) — those are only labeled-break targets.
                return target;
            }
        }
        return null;
    }

    /// Resolve an unlabeled continue to the nearest iteration statement. A
    /// labeled continue first finds the label wrapper, verifies that it labels
    /// an iteration statement, then selects that statement's loop through any
    /// intervening label wrappers.
    fn currentContinueTarget(self: *Compiler, label: ?[]const u8) ?*Loop {
        if (label) |needle| {
            var label_index = self.loops.items.len;
            while (label_index > 0) {
                label_index -= 1;
                const target = self.loops.items[label_index];
                if (target.label) |have| if (std.mem.eql(u8, have, needle)) {
                    if (!target.labels_iteration) return null;
                    var loop_index = label_index + 1;
                    while (loop_index < self.loops.items.len) : (loop_index += 1) {
                        const loop = self.loops.items[loop_index];
                        if (loop.is_loop and !loop.is_switch) return loop;
                    }
                    return null;
                };
            }
            return null;
        }

        var i = self.loops.items.len;
        while (i > 0) {
            i -= 1;
            if (self.loops.items[i].is_loop and !self.loops.items[i].is_switch) return self.loops.items[i];
        }
        return null;
    }
};

/// Hoist only function-scoped declarations. Lexical declarations are allocated
/// when their exact block/loop/switch/catch scope is entered during compilation,
/// so same-spelled bindings receive distinct activation slots.
fn planFunctionDeclarations(arena: std.mem.Allocator, scope: *FnScope, function: *const ast.FunctionNode, arguments_object_needed: bool, floor: usize) CompileError!void {
    if (function.is_expr_body) return;
    scope.function_body = function.body;
    const statements = switch (function.body.*) {
        .block => |statements| statements,
        else => return error.Unsupported,
    };
    // FunctionDeclarationInstantiation: only declarations directly in the body
    // own ordinary variable slots. Block functions get separate lexical cells.
    try collectFunctionLocals(arena, scope, function.body, floor);
    if (!function.is_strict and try functionHasBlockNestedFuncDecl(function, floor)) {
        const Collector = struct {
            arena: std.mem.Allocator,
            scope: *FnScope,

            pub fn add(self: *@This(), declaration: *Node, name: []const u8) CompileError!void {
                const slot = try self.scope.addLocal(self.arena, name, false, false);
                try self.scope.annex_b_variables.put(self.arena, self.scope.hash_state, @intFromPtr(declaration), slot);
            }
        };
        var collector = Collector{ .arena = arena, .scope = scope };
        try annex_b.collect(CompileError, arena, statements, 0, function.params, arguments_object_needed, floor, &collector);
    }
}

fn collectFunctionLocals(arena: std.mem.Allocator, scope: *FnScope, node: *Node, floor: usize) CompileError!void {
    if (stack_scan.stackAddress() <= floor) return error.StackExhausted;
    switch (node.*) {
        .var_decl => |d| {
            if (d.kind == .@"var") _ = try scope.addLocal(arena, d.name, false, false);
        },
        .destructure_decl => |d| if (d.kind == .@"var") {
            var collector = FunctionLocalBindingCollector{ .scope = scope };
            try collectPatternBindingNames(arena, d.pattern, &collector, floor);
        },
        .func_decl => {},
        .block => |stmts| for (stmts) |s| {
            if (node == scope.function_body) if (annex_b.functionDeclaration(s)) |declaration| {
                _ = try scope.addLocal(arena, declaration.func_decl.name, false, false);
                continue;
            };
            try collectFunctionLocals(arena, scope, s, floor);
        },
        .decl_group => |stmts| for (stmts) |s| try collectFunctionLocals(arena, scope, s, floor),
        .if_stmt => |s| {
            try collectFunctionLocals(arena, scope, s.consequent, floor);
            if (s.alternate) |alt| try collectFunctionLocals(arena, scope, alt, floor);
        },
        .while_stmt => |s| try collectFunctionLocals(arena, scope, s.body, floor),
        .do_while_stmt => |s| try collectFunctionLocals(arena, scope, s.body, floor),
        .for_stmt => |f| {
            if (f.init) |ini| try collectFunctionLocals(arena, scope, ini, floor);
            try collectFunctionLocals(arena, scope, f.body, floor);
        },
        .for_in => |f| {
            if (f.decl_kind) |kind| {
                if (kind == .@"var") {
                    var collector = FunctionLocalBindingCollector{ .scope = scope };
                    try collectPatternBindingNames(arena, f.target, &collector, floor);
                }
            }
            try collectFunctionLocals(arena, scope, f.body, floor);
        },
        .switch_stmt => |s| for (s.cases) |c| for (c.body) |st| try collectFunctionLocals(arena, scope, st, floor),
        .labeled_stmt => |s| try collectFunctionLocals(arena, scope, s.body, floor),
        .with_stmt => |s| try collectFunctionLocals(arena, scope, s.body, floor),
        .try_stmt => |t| {
            try collectFunctionLocals(arena, scope, t.block, floor);
            if (t.catch_block) |cb| try collectFunctionLocals(arena, scope, cb, floor);
            if (t.finally_block) |fb| try collectFunctionLocals(arena, scope, fb, floor);
        },
        // Expressions (incl. nested function/arrow literals) declare no names in
        // this function's scope. `var` inside these statement forms is hoisted to
        // the function scope, matching the tree-walker's hoistVarsIn.
        else => {},
    }
}

const FunctionLocalBindingCollector = struct {
    scope: *FnScope,

    fn add(self: *FunctionLocalBindingCollector, arena: std.mem.Allocator, name: []const u8) CompileError!void {
        _ = try self.scope.addLocal(arena, name, false, false);
    }
};

fn expectChunkLayoutEqual(left: *const Chunk, right: *const Chunk) !void {
    try std.testing.expectEqual(left.param_count, right.param_count);
    try std.testing.expectEqual(left.local_count, right.local_count);
    try std.testing.expectEqualSlices(u32, left.parameter_slots, right.parameter_slots);
    try std.testing.expectEqualSlices(u32, left.destructuring_parameter_indices, right.destructuring_parameter_indices);
    try std.testing.expectEqualSlices(u32, left.default_parameter_indices, right.default_parameter_indices);
    try std.testing.expectEqual(left.rest_parameter_index, right.rest_parameter_index);
    try std.testing.expectEqual(left.arguments_slot, right.arguments_slot);
    try std.testing.expectEqualSlices(u32, left.mapped_parameter_indices, right.mapped_parameter_indices);
    try std.testing.expectEqualSlices(u32, left.lexical_slots, right.lexical_slots);
    try std.testing.expectEqual(left.code.items.len, right.code.items.len);
    for (left.code.items, right.code.items) |left_instruction, right_instruction| {
        try std.testing.expectEqual(left_instruction.op, right_instruction.op);
        try std.testing.expectEqual(left_instruction.a, right_instruction.a);
        try std.testing.expectEqual(left_instruction.b, right_instruction.b);
    }
    try std.testing.expectEqual(left.names.items.len, right.names.items.len);
    for (left.names.items, right.names.items) |left_name, right_name|
        try std.testing.expectEqualStrings(left_name, right_name);
    try std.testing.expectEqual(left.fns.items.len, right.fns.items.len);
    for (left.fns.items, right.fns.items) |left_template, right_template| {
        try std.testing.expectEqualStrings(left_template.name, right_template.name);
        try std.testing.expectEqual(left_template.admission, right_template.admission);
        try std.testing.expectEqual(left_template.local_count, right_template.local_count);
        try std.testing.expectEqual(left_template.chunk != null, right_template.chunk != null);
        if (left_template.chunk) |left_nested|
            try expectChunkLayoutEqual(left_nested, right_template.chunk.?);
    }
}

test "functions of a scope share the names their plans list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\function f(seed) {
        \\  var one = 1;
        \\  async function a() { return seed; }
        \\  async function b() { return one; }
        \\  class Box { read() { return seed; } }
        \\  class Other { read() { return one; } }
        \\  return [a, b, Box, Other];
        \\}
    ;
    var parser = try @import("parser.zig").Parser.init(arena.allocator(), source);
    const program = try parser.parseProgram();
    const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled,
        .rejected => return error.TestUnexpectedResult,
    };
    var lists: std.ArrayListUnmanaged([]const bc.DirectEvalBinding) = .empty;
    for (compiled.chunk.fns.items) |template| if (template.capture_environment) |plan|
        for (plan.scopes) |scope| if (scope.kind == .variable) try lists.append(arena.allocator(), scope.bindings);
    for (compiled.chunk.classes.items) |class| if (class.capture_environment) |plan|
        for (plan.scopes) |scope| if (scope.kind == .variable) try lists.append(arena.allocator(), scope.bindings);
    try std.testing.expectEqual(@as(usize, 4), lists.items.len);
    for (lists.items) |list| {
        try std.testing.expectEqual(lists.items[0].ptr, list.ptr);
        var found: usize = 0;
        for (list) |binding| for ([_][]const u8{ "seed", "one", "a", "b" }) |name| {
            found += @intFromBool(std.mem.eql(u8, binding.name, name));
        };
        try std.testing.expectEqual(@as(usize, 4), found);
    }

    // A name added later is in the lists made from then on, and no earlier one.
    var hash_state: CompileHashState = .{};
    var scope = FnScope{ .parent = null, .hash_state = &hash_state, .names = .{ .state = &hash_state } };
    _ = try scope.addLocal(arena.allocator(), "first", false, false);
    const frozen = try scope.freeze(arena.allocator());
    const before = try scope.bodyEvalBindings(arena.allocator(), true);
    _ = try scope.addLocal(arena.allocator(), "second", false, false);
    try std.testing.expectEqual(@as(usize, 2), (try scope.bodyEvalBindings(arena.allocator(), true)).len);
    try std.testing.expectEqual(@as(usize, 1), (try frozen.bodyEvalBindings(arena.allocator(), true)).len);
    try std.testing.expectEqual(@as(usize, 1), before.len);
}

test "functions of a block share the names their plans list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var hash_state: CompileHashState = .{};
    var scope = FnScope{ .parent = null, .hash_state = &hash_state, .names = .{ .state = &hash_state } };
    try scope.pushLexicalScope(allocator);
    _ = try scope.addLexical(allocator, "outer", false);
    const first = try buildDirectEvalPlan(allocator, &scope, .variable, 0, true);
    const second = try buildDirectEvalPlan(allocator, &scope, .variable, 0, true);
    const frozen = try scope.freeze(allocator);
    try std.testing.expectEqual(@as(usize, 2), first.scopes.len);
    try std.testing.expectEqual(first.scopes[1].bindings.ptr, second.scopes[1].bindings.ptr);

    // An inner block, or a name in it, leaves the outer block's list alone.
    try scope.pushLexicalScope(allocator);
    _ = try scope.addLexical(allocator, "inner", false);
    const nested = try buildDirectEvalPlan(allocator, &scope, .variable, 0, true);
    try std.testing.expectEqual(@as(usize, 3), nested.scopes.len);
    try std.testing.expectEqual(first.scopes[1].bindings.ptr, nested.scopes[1].bindings.ptr);
    try std.testing.expectEqualStrings("inner", nested.scopes[2].bindings[0].name);
    scope.popLexicalScope();

    // A name added later is in the lists made from then on, and no earlier one.
    _ = try scope.addLexical(allocator, "later", false);
    const grown = try buildDirectEvalPlan(allocator, &scope, .variable, 0, true);
    try std.testing.expectEqual(@as(usize, 2), grown.scopes[1].bindings.len);
    const earlier = try buildDirectEvalPlan(allocator, frozen, .variable, 0, true);
    try std.testing.expectEqual(@as(usize, 1), first.scopes[1].bindings.len);
    try std.testing.expectEqual(@as(usize, 1), earlier.scopes[1].bindings.len);
}

test "compiler binding indexes share one lazy failure-atomic secure context" {
    var unavailable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failed_state: CompileHashState = .{};
    var failed = SecureStringMapUnmanaged(void){ .state = &failed_state };
    try std.testing.expectError(error.OutOfMemory, failed.put(unavailable.allocator(), "first", {}));
    try std.testing.expect(failed_state.context == null);
    try std.testing.expectEqual(@as(usize, 0), failed.count());
    try std.testing.expectEqual(@as(usize, 0), failed.index.capacity());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lazy_state: CompileHashState = .{};
    var names = LoopBindingNames.init(&lazy_state);
    try names.add(arena.allocator(), "only");
    try names.add(arena.allocator(), "only");
    try std.testing.expect(lazy_state.context == null);
    try names.add(arena.allocator(), "second");
    try std.testing.expect(lazy_state.context != null);
    try std.testing.expectEqual(@as(usize, 2), names.multiple.count());

    var sibling = SecureStringMapUnmanaged(void){ .state = &lazy_state };
    try sibling.put(arena.allocator(), "third", {});
    try std.testing.expectEqual(lazy_state.context.?.seed, sibling.state.context.?.seed);
}

test "compiler AST identity indexes are keyed lazy and failure atomic" {
    var empty_state: CompileHashState = .{};
    var empty: SecureIdentityMapUnmanaged(u32) = .{};
    try std.testing.expectEqual(@as(?u32, null), empty.get(&empty_state, 0x101));
    try std.testing.expect(!empty.contains(&empty_state, 0x101));
    try std.testing.expect(empty_state.context == null);

    var unavailable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, empty.put(unavailable.allocator(), &empty_state, 0x101, 7));
    try std.testing.expect(empty_state.context == null);
    try std.testing.expectEqual(@as(usize, 0), empty.count());
    try std.testing.expectEqual(@as(usize, 0), empty.index.capacity());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try empty.put(allocator, &empty_state, 0x101, 7);
    try std.testing.expect(empty_state.context != null);
    try std.testing.expectEqual(@as(?u32, 7), empty.get(&empty_state, 0x101));

    const target_mask: u64 = 1023;
    var collision_identities: [32]usize = undefined;
    var collision_count: usize = 0;
    var candidate: usize = 1;
    while (collision_count < collision_identities.len) : (candidate += 1) {
        if ((SecureIdentityHashContext{ .seed = 0 }).hash(candidate) & target_mask != 0) continue;
        collision_identities[collision_count] = candidate;
        collision_count += 1;
    }

    var keyed_state = CompileHashState{ .context = .{ .seed = 0x4153_545f_4944_454e } };
    var keyed: SecureIdentityMapUnmanaged(u32) = .{};
    var keyed_buckets: [target_mask + 1]bool = @splat(false);
    var distinct_keyed_buckets: usize = 0;
    for (collision_identities, 0..) |identity, index| {
        try std.testing.expectEqual(@as(u64, 0), (SecureIdentityHashContext{ .seed = 0 }).hash(identity) & target_mask);
        const bucket = (SecureIdentityHashContext{ .seed = keyed_state.context.?.seed }).hash(identity) & target_mask;
        if (!keyed_buckets[bucket]) {
            keyed_buckets[bucket] = true;
            distinct_keyed_buckets += 1;
        }
        try keyed.put(allocator, &keyed_state, identity, @intCast(index));
    }
    try std.testing.expect(distinct_keyed_buckets >= 24);
    try std.testing.expectEqual(collision_identities.len, keyed.count());
    for (collision_identities, 0..) |identity, index|
        try std.testing.expectEqual(@as(?u32, @intCast(index)), keyed.get(&keyed_state, identity));
}

test "compiler direct eval plan retains ordered live binding identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var hash_state: CompileHashState = .{};
    var scope = FnScope{
        .parent = null,
        .hash_state = &hash_state,
        .names = .{ .state = &hash_state },
        .tdz_checks = true,
    };
    const parameter_slot = try scope.addLocal(allocator, "parameter", false, false);
    const variable_slot = try scope.addLocal(allocator, "variable", false, false);
    _ = try scope.addLocal(allocator, "\x00activation-temp", false, false);
    scope.names.getPtr("parameter").?.mapped_parameter = true;

    try scope.pushLexicalScope(allocator);
    const outer_slot = try scope.addLexicalChecked(allocator, "value", false);
    _ = try scope.addLexicalChecked(allocator, "capturedRuntime", false);
    scope.lexical_scopes.items[scope.lexical_scopes.items.len - 1].getPtr("capturedRuntime").?.environment = true;
    try scope.pushLexicalScope(allocator);
    const inner_slot = try scope.addLexicalChecked(allocator, "value", true);

    const plan = try buildDirectEvalPlan(allocator, &scope, .variable, 0, false);
    try std.testing.expectEqual(@as(usize, 3), plan.scopes.len);

    const function_scope = plan.scopes[0];
    try std.testing.expectEqual(bc.DirectEvalScopeKind.variable, function_scope.kind);
    try std.testing.expect(function_scope.declaration_target);
    try std.testing.expectEqual(@as(u32, 0), function_scope.frame_depth);
    try std.testing.expectEqual(@as(usize, 2), function_scope.bindings.len);
    try std.testing.expectEqualStrings("parameter", function_scope.bindings[0].name);
    try std.testing.expectEqual(parameter_slot, function_scope.bindings[0].slot);
    try std.testing.expect(function_scope.bindings[0].mapped_parameter);
    try std.testing.expectEqualStrings("variable", function_scope.bindings[1].name);
    try std.testing.expectEqual(variable_slot, function_scope.bindings[1].slot);

    const outer = plan.scopes[1];
    try std.testing.expectEqual(bc.DirectEvalScopeKind.lexical, outer.kind);
    try std.testing.expectEqual(@as(u32, 0), outer.frame_depth);
    try std.testing.expectEqual(@as(usize, 1), outer.bindings.len);
    try std.testing.expectEqualStrings("value", outer.bindings[0].name);
    try std.testing.expectEqual(outer_slot, outer.bindings[0].slot);
    try std.testing.expect(outer.bindings[0].lexical);
    try std.testing.expect(outer.bindings[0].tdz_checked);
    try std.testing.expect(!outer.bindings[0].immutable);

    const inner = plan.scopes[2];
    try std.testing.expectEqual(bc.DirectEvalScopeKind.lexical, inner.kind);
    try std.testing.expectEqual(@as(u32, 0), inner.frame_depth);
    try std.testing.expectEqual(@as(usize, 1), inner.bindings.len);
    try std.testing.expectEqualStrings("value", inner.bindings[0].name);
    try std.testing.expectEqual(inner_slot, inner.bindings[0].slot);
    try std.testing.expect(inner.bindings[0].lexical);
    try std.testing.expect(inner.bindings[0].tdz_checked);
    try std.testing.expect(inner.bindings[0].immutable);
}

test "compiler direct eval plan preserves defining-frame and runtime-environment depths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var hash_state: CompileHashState = .{};
    var outer = FnScope{
        .parent = null,
        .hash_state = &hash_state,
        .names = .{ .state = &hash_state },
        .tdz_checks = true,
    };
    _ = try outer.addLocal(allocator, "outerVariable", false, false);
    try outer.pushLexicalScope(allocator);
    _ = try outer.addLexicalChecked(allocator, "outerLexical", false);

    var inner = FnScope{
        .parent = &outer,
        .hash_state = &hash_state,
        .names = .{ .state = &hash_state },
        .tdz_checks = true,
    };
    _ = try inner.addLocal(allocator, "innerVariable", false, false);

    const plan = try buildDirectEvalPlan(allocator, &inner, .variable, 0, false);
    try std.testing.expectEqual(@as(usize, 3), plan.scopes.len);
    try std.testing.expectEqualStrings("outerVariable", plan.scopes[0].bindings[0].name);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.variable, plan.scopes[0].kind);
    try std.testing.expectEqual(@as(u32, 1), plan.scopes[0].frame_depth);
    try std.testing.expectEqualStrings("outerLexical", plan.scopes[1].bindings[0].name);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.lexical, plan.scopes[1].kind);
    try std.testing.expectEqual(@as(u32, 1), plan.scopes[1].frame_depth);
    try std.testing.expectEqual(@as(u32, 0), plan.scopes[1].environment_depth);
    try std.testing.expectEqualStrings("innerVariable", plan.scopes[2].bindings[0].name);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.variable, plan.scopes[2].kind);
    try std.testing.expect(plan.scopes[2].declaration_target);
    try std.testing.expectEqual(@as(u32, 0), plan.scopes[2].frame_depth);
    try std.testing.expectEqual(@as(usize, 1), plan.frame_boundaries.len);
    try std.testing.expectEqual(@as(u32, 0), plan.frame_boundaries[0].child_frame_depth);
    try std.testing.expectEqual(@as(u32, 0), plan.frame_boundaries[0].environment_depth);

    inner.parent_environment_depth = 1;
    inner.parent_direct_eval_environment_depth = 1;
    outer.lexical_scope_environment_depth.items[0] = 1;
    const interleaved = try buildDirectEvalPlan(allocator, &inner, .variable, 2, false);
    try std.testing.expectEqual(@as(u32, 1), interleaved.scopes[1].environment_depth);
    try std.testing.expectEqual(@as(usize, 1), interleaved.frame_boundaries.len);
    try std.testing.expectEqual(@as(u32, 0), interleaved.frame_boundaries[0].child_frame_depth);
    try std.testing.expectEqual(@as(u32, 1), interleaved.frame_boundaries[0].environment_depth);
    try std.testing.expectEqual(@as(u32, 2), interleaved.current_environment_depth);
}

test "compiler threads activation plans through fixed spread and tail eval calls" {
    const cases = [_]struct {
        source: []const u8,
        tail: bool,
        expected: bc.Op,
        plan_in_b: bool,
    }{
        .{ .source = "eval('local')", .tail = false, .expected = .call_eval_activation, .plan_in_b = true },
        .{ .source = "eval(...args)", .tail = false, .expected = .call_eval_activation_spread, .plan_in_b = false },
        .{ .source = "eval('local')", .tail = true, .expected = .tail_call_eval_activation, .plan_in_b = true },
        .{ .source = "eval(...args)", .tail = true, .expected = .tail_call_eval_activation_spread, .plan_in_b = false },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var parser = try @import("parser.zig").Parser.init(allocator, case.source);
        const program = try parser.parseProgram();
        const expression = program.program[0].expr_stmt;

        var hash_state: CompileHashState = .{};
        var scope = FnScope{
            .parent = null,
            .hash_state = &hash_state,
            .names = .{ .state = &hash_state },
        };
        _ = try scope.addLocal(allocator, "local", false, false);
        _ = try scope.addLocal(allocator, "args", false, false);
        var chunk = bc.Chunk.init(allocator);
        var compiler = Compiler{
            .arena = allocator,
            .chunk = &chunk,
            .mode = .function,
            .hash_state = &hash_state,
            .stack_floor = stack_scan.nestingStackFloor(),
            .scope = &scope,
            .is_strict = true,
        };
        if (case.tail)
            try compiler.compileTailExpr(expression)
        else
            try compiler.compileExpr(expression);

        try std.testing.expectEqual(@as(usize, 1), chunk.direct_eval_plans.items.len);
        const instruction = chunk.code.items[chunk.code.items.len - 1];
        try std.testing.expectEqual(case.expected, instruction.op);
        try std.testing.expectEqual(@as(u32, 0), if (case.plan_in_b) instruction.b else instruction.a);
        try std.testing.expectEqual(@as(usize, 2), chunk.direct_eval_plans.items[0].scopes[0].bindings.len);
    }
}

test "compiler keyed placement disperses a deterministic default collision family" {
    const target_mask: u64 = 1023;
    const collision_count = 32;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var suffix: usize = 0;
    while (names.items.len != collision_count) : (suffix += 1) {
        const name = try std.fmt.allocPrint(allocator, "collision{d}", .{suffix});
        if ((std.hash.Wyhash.hash(0, name) & target_mask) == 0)
            try names.append(allocator, name);
    }

    var keyed_state = CompileHashState{ .context = .{ .seed = 0x434f_4d50_494c_4552 } };
    var keyed = SecureStringMapUnmanaged(void){ .state = &keyed_state };
    var occupied: [target_mask + 1]bool = @splat(false);
    var occupied_count: usize = 0;
    for (names.items) |name| {
        try std.testing.expectEqual(@as(u64, 0), std.hash.Wyhash.hash(0, name) & target_mask);
        const bucket = std.hash.Wyhash.hash(keyed_state.context.?.seed, name) & target_mask;
        if (!occupied[bucket]) {
            occupied[bucket] = true;
            occupied_count += 1;
        }
        try keyed.put(allocator, name, {});
    }
    try std.testing.expect(occupied_count > collision_count / 2);
    for (names.items) |name| try std.testing.expect(keyed.contains(name));
}

test "compiler hash seeds preserve frame and nested chunk layout" {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        ast_arena.allocator(),
        "function target(first, second, first) { var ordinary = first; let lexical = ordinary; function nested(value) { let inner = lexical; return inner + value; } { function legacy() { return lexical; } } for (let index = 0; index < 1; index++) { try { throw [index]; } catch ([caught]) { (() => caught); } } class Box { method() { return 1; } } return nested(second) + legacy(); }",
    );
    const program = try parser.parseProgram();
    const function = program.program[0].func_decl;

    var first_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer first_arena.deinit();
    var first_state = CompileHashState{ .context = .{ .seed = 0x4649_5253_545f_4b45 } };
    var first_rejection: ?Compiler.PlainFunctionRejection = null;
    const first = try Compiler.compilePlainFunctionInner(first_arena.allocator(), function, &first_state, &first_rejection, null);

    var second_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer second_arena.deinit();
    var second_state = CompileHashState{ .context = .{ .seed = 0x5345_434f_4e44_4b45 } };
    var second_rejection: ?Compiler.PlainFunctionRejection = null;
    const second = try Compiler.compilePlainFunctionInner(second_arena.allocator(), function, &second_state, &second_rejection, null);

    try std.testing.expectEqual(first.local_count, second.local_count);
    try expectChunkLayoutEqual(first.chunk, second.chunk);
}

/// Fault replay must observe the same allocation points on every attempt.
/// Arena backing-buffer resize can succeed in one address-space layout and
/// fail in another, bypassing an injected alloc failure. Refuse resize/remap
/// only in this fixture, so every arena growth exercises the alloc path.
const CompilerAllocationReplay = struct {
    backing: std.mem.Allocator,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn allocate(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.backing.rawAlloc(len, alignment, return_address);
    }

    fn release(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.backing.rawFree(memory, alignment, return_address);
    }
};

fn exerciseCompilerBindingAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        ast_arena.allocator(),
        "function target(first, second) { let lexical = first; { let shadow = second; lexical += shadow; } return lexical; }",
    );
    const program = try parser.parseProgram();

    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    switch (try Compiler.admitPlainFunction(compile_arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| try std.testing.expect(compiled.chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler binding publication survives every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseCompilerBindingAllocationFailures,
        .{},
    );
}

fn exerciseBlockFunctionAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(ast_arena.allocator(),
        \\function target(parameter) {
        \\  label: function body() { return 1; }
        \\  { function parameter() {} }
        \\  var reads = [];
        \\  with ({ value: 1 }) {
        \\    for (let i = 0; i < 3; i++) {
        \\      switch (i) {
        \\        case 0: function local() { return local.value + i; }
        \\        default: local.value = value; reads.push(local);
        \\      }
        \\    }
        \\  }
        \\  return reads;
        \\}
    );
    const program = try parser.parseProgram();
    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    switch (try Compiler.admitPlainFunction(compile_arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| try std.testing.expect(compiled.chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "block functions compiler planning propagates allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseBlockFunctionAllocationFailures, .{});
}

fn exerciseEnvironmentDeclarationAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(ast_arena.allocator(),
        \\var top; let { lexical } = {};
        \\{ function top() { return top; } }
        \\function* generator(parameter) {
        \\  yield typeof legacy;
        \\  switch (yield 1) { case 1: function legacy() { return legacy; } yield legacy; }
        \\  { function parameter() {} }
        \\}
        \\async function asynchronous() { { function local() { return local; } await 0; return local; } }
    );
    const program = try parser.parseProgram();
    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    const chunk = try Compiler.compileProgram(compile_arena.allocator(), program);
    try std.testing.expect(chunk.environment_declarations.is_script);
    try std.testing.expectEqual(@as(usize, 1), chunk.environment_declarations.annex_b.len);
}

test "environment declarations compiler planning propagates allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseEnvironmentDeclarationAllocationFailures, .{});
}

fn exerciseSuspendableCaptureAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(ast_arena.allocator(),
        \\function outer(value = 1, read = function* () { yield value; }) {
        \\  let cell = value;
        \\  return function middle(extra) {
        \\    with ({ runtime: 2 }) {
        \\      let local = 3;
        \\      return [read, function* () { yield cell + extra + runtime + local; },
        \\        async function () { return await cell; }, async function* () { yield cell; }];
        \\    }
        \\  };
        \\}
    );
    const program = try parser.parseProgram();
    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    const compiled = try Compiler.compilePlainFunction(compile_arena.allocator(), program.program[0].func_decl);
    try std.testing.expect(compiled.chunk.fns.items[0].capture_environment != null);
    try std.testing.expect(compiled.chunk.parameter_direct_eval_plan == null);
}

test "nested suspendable compiler capture planning propagates allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseSuspendableCaptureAllocationFailures, .{});
}

fn exerciseParameterReferenceAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        ast_arena.allocator(),
        "function outer(seed) { let held = seed; return function(value = held, { [key]: next = value }, read = () => next) { return read; }; }",
    );
    const program = try parser.parseProgram();
    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    const compiled = try Compiler.compilePlainFunction(compile_arena.allocator(), program.program[0].func_decl);
    try std.testing.expect(compiled.chunk.fns.items[0].chunk != null);
}

test "parameter references compiler planning propagates allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseParameterReferenceAllocationFailures, .{});
}

fn exerciseParameterAssignmentAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        ast_arena.allocator(),
        "function outer(box) { let held = 1; with (box) { return function(value = held += side(), next = box[key()]++, last = held ||= next) { return () => value + last; }; } }",
    );
    const program = try parser.parseProgram();
    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    const compiled = try Compiler.compilePlainFunction(compile_arena.allocator(), program.program[0].func_decl);
    try std.testing.expect(compiled.chunk.fns.items[0].chunk != null);
}

test "parameter assignments compiler planning propagates allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseParameterAssignmentAllocationFailures, .{});
}

test "compiler preserves a first-statement debugger checkpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?@import("parser.zig").SourceLocation = null;
    var parser = try @import("parser.zig").Parser.initWithDiagnostic(
        arena.allocator(),
        "debugger; 1;",
        &diagnostic,
    );
    const program = try parser.parseProgram();
    const chunk = try Compiler.compileProgram(arena.allocator(), program);
    try std.testing.expect(chunk.code.items.len >= 2);
    try std.testing.expectEqual(bc.Op.nop, chunk.code.items[0].op);
    try std.testing.expect(chunk.debug_nodes[0] != null);
    try std.testing.expect(chunk.debug_nodes[0].?.* == .debugger_stmt);
}

test "compiler checks hoisted function closure over later lexical TDZ" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function outer(){ function f(){ return x; } f(); let x; }",
    );
    const program = try parser.parseProgram();
    const outer = program.program[0].func_decl;

    const compiled = try Compiler.compilePlainFunction(arena.allocator(), outer);
    var saw_init = false;
    var saw_captured_check = false;
    for (compiled.chunk.code.items) |inst| {
        if (inst.op == .init_local_lexical) saw_init = true;
    }
    for (compiled.chunk.fns.items) |template| if (template.chunk) |chunk| {
        for (chunk.code.items) |inst| {
            if (inst.op == .load_upval_lexical) saw_captured_check = true;
        }
    };
    try std.testing.expect(saw_init);
    try std.testing.expect(saw_captured_check);
}

test "compiler TDZ hazards follow what can run before each initialization" {
    const cases = [_]struct { source: []const u8, hazardous: bool }{
        .{ .source = "function f(){ let value = 1; return value; }", .hazardous = false },
        .{ .source = "function f(){ unrelated; let value = 1; }", .hazardous = false },
        .{ .source = "function f(){ value; let value = 1; }", .hazardous = true },
        .{ .source = "function f(){ let value = value; }", .hazardous = true },
        .{ .source = "function f(){ let [value] = []; }", .hazardous = false },
        .{ .source = "function f(){ let [value = value] = []; }", .hazardous = true },
        .{ .source = "function f(){ let [value = later] = []; let later = 1; }", .hazardous = true },
        .{ .source = "function f(){ let earlier = 1; let [value = earlier] = []; }", .hazardous = false },
        .{ .source = "function f(){ let { [later]: value } = {}; let later = 1; }", .hazardous = true },
        .{ .source = "function f(){ class Box { field = value; } let value = 1; }", .hazardous = true },
        .{ .source = "function f(){ class Box { static field = value; } let value = 1; }", .hazardous = true },
        .{ .source = "function f(){ let value = 1; class Box { field = value; } }", .hazardous = false },
        // A hoisted function's reads count once code that may run names it.
        .{ .source = "function f(){ function read(){ return value; } let value = 1; return read; }", .hazardous = false },
        .{ .source = "function f(){ let value = 1; read(); function read(){ return value; } }", .hazardous = false },
        .{ .source = "function f(){ read(); function read(){ return value; } let value = 1; }", .hazardous = true },
        .{ .source = "function f(){ let value = read(); function read(){ return value; } }", .hazardous = true },
        .{ .source = "function f(){ var g = read; let value = 1; function read(){ return value; } }", .hazardous = true },
        .{ .source = "function f(){ helper(); function helper(){ read(); } function read(){ return value; } let value = 1; }", .hazardous = true },
        .{ .source = "function f(){ [1].map(() => read()); function read(){ return value; } let value = 1; }", .hazardous = true },
        .{ .source = "function f(x){ switch (x) { case 0: let v = 1; case 1: v; } }", .hazardous = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        var hash_state = CompileHashState{ .context = .{ .seed = 0x5444_5a5f_5445_5354 } };
        const checks = try Compiler.functionTdzChecks(arena.allocator(), &hash_state, program.program[0].func_decl, stack_scan.nestingStackFloor());
        std.testing.expectEqual(case.hazardous, checks != .none) catch |err| {
            std.debug.print("source: {s}\n", .{case.source});
            return err;
        };
    }
}

test "compiler plain function binding inventory preserves lexical and shadow classifications" {
    const cases = [_]struct { source: []const u8, has_lexical: bool, has_shadowing: bool }{
        .{ .source = "function f(parameter){ var local; }", .has_lexical = false, .has_shadowing = false },
        .{ .source = "function f(){ let local; }", .has_lexical = true, .has_shadowing = false },
        .{ .source = "function f(){ let [first, second] = []; }", .has_lexical = true, .has_shadowing = false },
        .{ .source = "function f(){ { let local; } { let local; } }", .has_lexical = true, .has_shadowing = true },
        .{ .source = "function f(parameter){ { let parameter; } }", .has_lexical = true, .has_shadowing = true },
        .{ .source = "function f(){ try {} catch (caught) {} }", .has_lexical = true, .has_shadowing = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        var hash_state = CompileHashState{ .context = .{ .seed = 0x4249_4e44_5445_5354 } };
        const inventory = try Compiler.functionBindingInventory(arena.allocator(), &hash_state, program.program[0].func_decl, stack_scan.nestingStackFloor());
        try std.testing.expectEqual(case.has_lexical, inventory.has_lexical);
        try std.testing.expectEqual(case.has_shadowing, inventory.has_shadowing);
    }
}

test "compiler loop binding query preserves capture classifications" {
    const cases = [_]struct { source: []const u8, captured: bool }{
        .{ .source = "function f(){ for (let first = 0; false;) {} }", .captured = false },
        .{ .source = "function f(){ for (let first = 0, last = 1; false;) { (function(){ return unrelated; }); } }", .captured = false },
        .{ .source = "function f(){ for (let first = 0, last = 1; false;) { (function(){ return first; }); } }", .captured = true },
        .{ .source = "function f(){ for (let first = 0, last = 1; false;) { (function(){ return last; }); } }", .captured = true },
        .{ .source = "function f(){ for (let first = function(){ return last; }, last = 1; false;) {} }", .captured = true },
        .{ .source = "function f(){ for (let value = 0; (function(){ return value; });) {} }", .captured = true },
        .{ .source = "function f(){ for (let value = 0; false; (function(){ return value; })) {} }", .captured = true },
        .{ .source = "function f(){ for (let [value, read = function(){ return value; }] = []; false;) {} }", .captured = true },
        .{ .source = "function f(){ for (let value = 0; false;) { class Box { field = value; } } }", .captured = true },
        .{ .source = "function f(){ for (let value of []) { value; } }", .captured = false },
        .{ .source = "function f(){ for (let value of [function(){ return value; }]) {} }", .captured = true },
        .{ .source = "function f(){ for (let [first, last] of []) { (function(){ return last; }); } }", .captured = true },
        .{ .source = "function f(){ for (let value of []) { for (;;) { (function(){ return value; }); } } }", .captured = true },
        // Shadowing remains deliberately conservative, matching the previous
        // exact-name scans until the classifier owns full lexical resolution.
        .{ .source = "function f(){ for (let value of []) { (function(value){ return value; }); } }", .captured = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        const body = program.program[0].func_decl.body.block[0];
        var hash_state = CompileHashState{ .context = .{ .seed = 0x4c4f_4f50_5445_5354 } };
        const captured = switch (body.*) {
            .for_stmt => |loop| try forLoopCapturesLexical(arena.allocator(), &hash_state, loop.init.?, loop.cond, loop.update, loop.body, stack_scan.nestingStackFloor()),
            .for_in => |loop| try forOfCapturesLexical(arena.allocator(), &hash_state, loop.target, loop.var_init, loop.iterable, loop.body, stack_scan.nestingStackFloor()),
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(case.captured, captured);
    }
}

test "compiler repeated body query preserves capture classifications" {
    const cases = [_]struct {
        source: []const u8,
        first: bool = false,
        last: bool = false,
        catch_binding: bool = false,
        any: bool,
    }{
        .{ .source = "function f(){ while(false){ let first=0; let last=1; } }", .any = false },
        .{ .source = "function f(){ while(false){ let first=0; let last=1; eval(source); } }", .first = true, .last = true, .any = true },
        .{ .source = "function f(){ while(false){ let first=0; let last=1; eval?.(source); } }", .any = false },
        .{ .source = "function f(){ while(false){ let first=0; let last=1; (0, eval)(source); } }", .any = false },
        .{ .source = "function f(){ while(false){ let first=0; let last=1; (function(){ return unrelated; }); } }", .any = false },
        .{ .source = "function f(){ while(false){ let first=0; let last=1; (function(){ return first; }); } }", .first = true, .any = true },
        .{ .source = "function f(){ while(false){ let first=0; let last=1; (function(){ return last; }); } }", .last = true, .any = true },
        .{ .source = "function f(){ while(false){ let [first,last]=[]; (function(){ return last; }); } }", .last = true, .any = true },
        .{ .source = "function f(){ while(false){ if(false){ let first=0; (function(){ return first; }); } } }", .first = true, .any = true },
        .{ .source = "function f(){ while(false){ switch(0){ case 0: let last=1; (function(){ return last; }); } } }", .last = true, .any = true },
        .{ .source = "function f(){ while(false){ try{ let first=0; (function(){ return first; }); }finally{} } }", .first = true, .any = true },
        .{ .source = "function f(){ while(false){ try{}catch([first,last]){ (function(){ return last; }); } } }", .catch_binding = true, .any = true },
        .{ .source = "function f(){ while(false){ while(false){ let first=0; (function(){ return first; }); } } }", .any = false },
        .{ .source = "function f(){ while(false){ let first=0; while(false){ (function(){ return first; }); } } }", .first = true, .any = true },
        .{ .source = "function f(){ while(false){ let last=1; class Box{ field=last; } } }", .last = true, .any = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        const statement = program.program[0].func_decl.body.block[0];
        if (statement.* != .while_stmt) return error.TestUnexpectedResult;
        const body = statement.while_stmt.body;
        var hash_state = CompileHashState{ .context = .{ .seed = 0x424f_4459_5445_5354 } };
        const captures = try RepeatedBodyCaptures.init(arena.allocator(), &hash_state, body, stack_scan.nestingStackFloor());
        try std.testing.expectEqual(case.first, captures.nameCaptured("first"));
        try std.testing.expectEqual(case.last, captures.nameCaptured("last"));
        try std.testing.expectEqual(case.any, captures.any());
        if (case.catch_binding) {
            if (body.* != .block or body.block.len != 1 or body.block[0].* != .try_stmt)
                return error.TestUnexpectedResult;
            try std.testing.expect(captures.catchPatternCaptured(body.block[0].try_stmt.catch_param.?));
        }
    }
}

fn exerciseRepeatedBodyIdentityAllocationFailures(allocator: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        ast_arena.allocator(),
        "function f(){ while(false){ try{}catch([first,last]){ (function(){ return last; }); } } }",
    );
    const program = try parser.parseProgram();
    const statement = program.program[0].func_decl.body.block[0];
    if (statement.* != .while_stmt) return error.TestUnexpectedResult;
    const body = statement.while_stmt.body;

    var replay = CompilerAllocationReplay{ .backing = allocator };
    var compile_arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer compile_arena.deinit();
    var hash_state = CompileHashState{ .context = .{ .seed = 0x4341_5443_485f_4f4f } };
    const captures = try RepeatedBodyCaptures.init(compile_arena.allocator(), &hash_state, body, stack_scan.nestingStackFloor());
    if (body.* != .block or body.block.len != 1 or body.block[0].* != .try_stmt)
        return error.TestUnexpectedResult;
    try std.testing.expect(captures.catchPatternCaptured(body.block[0].try_stmt.catch_param.?));
}

test "compiler repeated catch identity planning survives every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseRepeatedBodyIdentityAllocationFailures,
        .{},
    );
}

test "canonical parameter lowering unwinds every compiler allocation failure" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            var parser = try @import("parser.zig").Parser.init(arena.allocator(),
                \\function make(seed, holder={value:seed}, [first,...rest]=[holder,...[]],
                \\              Box=class{field=first;read(){return holder.value;}},
                \\              pattern=/x/g, value=new Box(...[]),
                \\              read=value?.read?.(), changed=({value:seed}=holder)) {
                \\  return [value,pattern,read,changed];
                \\}
            );
            const program = try parser.parseProgram();
            const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
                .compiled => |compiled| compiled,
                .rejected => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(@as(usize, 7), compiled.chunk.default_parameter_indices.len);
            try std.testing.expectEqual(@as(usize, 1), compiled.chunk.destructuring_parameter_indices.len);
            try std.testing.expectEqual(@as(usize, 1), compiled.chunk.classes.items.len);
            try std.testing.expect(compiled.chunk.classes.items[0].capture_environment != null);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

fn exerciseLiteralFunctionMetadata(backing: std.mem.Allocator) !void {
    var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ast_arena.deinit();
    var parser = try @import("parser.zig").Parser.init(ast_arena.allocator(),
        \\function build(key, original) {
        \\  return { fixed(){}, copy:original.read, [key](){},
        \\    [key]:function(){}, [key]:original.read, [key]:function named(){},
        \\    get [key](){}, set [key](value){} };
        \\}
    );
    const program = try parser.parseProgram();
    var replay = CompilerAllocationReplay{ .backing = backing };
    var arena = std.heap.ArenaAllocator.init(replay.allocator());
    defer arena.deinit();
    const compiled = try Compiler.compilePlainFunction(arena.allocator(), program.program[0].func_decl);
    var computed: usize = 0;
    var fixed: usize = 0;
    var accessors: usize = 0;
    const expected = [_]u32{ bc.literal_function_method | bc.literal_function_anonymous, bc.literal_function_anonymous, 0, 0 };
    for (compiled.chunk.code.items, 0..) |inst, index| switch (inst.op) {
        .init_prop => {
            const name = compiled.chunk.names.items[inst.a];
            try std.testing.expectEqual(if (std.mem.eql(u8, name, "fixed")) bc.literal_function_method else @as(u32, 0), inst.b);
            fixed += 1;
        },
        .init_prop_computed => {
            try std.testing.expect(computed < expected.len);
            try std.testing.expectEqual(expected[computed], inst.a);
            computed += 1;
        },
        .init_getter, .init_setter => {
            try std.testing.expect(index >= 2);
            try std.testing.expectEqual(bc.Op.make_closure, compiled.chunk.code.items[index - 1].op);
            try std.testing.expectEqual(bc.Op.to_property_key, compiled.chunk.code.items[index - 2].op);
            accessors += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), fixed);
    try std.testing.expectEqual(expected.len, computed);
    try std.testing.expectEqual(@as(usize, 2), accessors);
}

test "literal function metadata preserves syntax through compiler allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseLiteralFunctionMetadata, .{});
}

test "compiler reports stable plain-function admission reasons" {
    const cases = [_]struct {
        source: []const u8,
        expected: Compiler.PlainFunctionRejection,
    }{
        .{ .source = "function* f(){}", .expected = .generator_or_async },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        const admission = try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl);
        switch (admission) {
            .compiled => return error.TestUnexpectedResult,
            .rejected => |reason| try std.testing.expectEqual(case.expected, reason),
        }
    }

    const admitted_parameter_prologues = [_][]const u8{
        "function f(first, value = first?.value){}",
        "function f(first, value = first?.()){}",
        "function f(first, args, value = first(...args)){}",
        "function f(first, args, value = new first(...args)){}",
        "function f(value = /x/){}",
        "function f(value = {}){}",
        "function f(value = []){}",
        "function f(value = class {}){}",
        "function f(value = (holder.value = {})){}",
        "function f(value = (outer += side?.())){}",
        "function f(value = delete holder.value){}",
        "function f([value] = []){}",
        "function f(value = ++outer){}",
        "function f(value = outer--){}",
        "function f(value = outer += 2){}",
        "function f(value = outer ||= 2){}",
        "function f(value = outer &&= 2){}",
        "function f(value = outer ??= 2){}",
        "function f(value = holder.value = 2){}",
        "function f(value = holder[key()] *= 2){}",
        "function f(value = ++holder.value){}",
        "function f(value = holder[key()]--){}",
        "function f({ [key += 'x']: value = ++outer }){}",
        "function f(value = outer){}",
        "function f(value = undefined){}",
        "function f(value = holder.value){}",
        "function f(first, value = first[outer]){}",
        "function f(first, value = first(outer)){}",
        "function f(first, value = new first(outer)){}",
        "function f(value = value + 1){}",
        "function f(value = later + 1, later){}",
        "function f(value = function(){ using resource = source; }){}",
        "function f(arguments = arguments){}",
        "function f(first, value = first + outer){}",
        "function f(value = side()){}",
        "function f(value = (1, outer)){}",
        "function f(value = false || outer){}",
        "function f(value = false ? 1 : outer){}",
        "function f({ [key]: value }){}",
        "function f(value = 1, ...tail){}",
        "function f([value = 1]){}",
        "function f([value], ...tail){}",
        "function f(...[value = 1]){}",
        "function f(key, { [key]: value = 1 }, ...tail){}",
    };
    for (admitted_parameter_prologues) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), source);
        const program = try parser.parseProgram();
        switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
            .compiled => {},
            .rejected => return error.TestUnexpectedResult,
        }
    }

    var direct_eval_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer direct_eval_arena.deinit();
    var direct_eval_parser = try @import("parser.zig").Parser.init(
        direct_eval_arena.allocator(),
        "function f(value){ \"use strict\"; return eval('value'); }",
    );
    const direct_eval_program = try direct_eval_parser.parseProgram();
    const direct_eval = switch (try Compiler.admitPlainFunction(
        direct_eval_arena.allocator(),
        direct_eval_program.program[0].func_decl,
    )) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), direct_eval.direct_eval_plans.items.len);
    var saw_activation_eval = false;
    for (direct_eval.code.items) |instruction|
        saw_activation_eval = saw_activation_eval or instruction.op == .tail_call_eval_activation;
    try std.testing.expect(saw_activation_eval);

    var inherited_arguments_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer inherited_arguments_arena.deinit();
    var inherited_arguments_parser = try @import("parser.zig").Parser.init(
        inherited_arguments_arena.allocator(),
        "(value = arguments) => value",
    );
    const inherited_arguments_program = try inherited_arguments_parser.parseProgram();
    const arrow_expression = inherited_arguments_program.program[0].expr_stmt;
    if (arrow_expression.* != .function or !arrow_expression.function.is_arrow)
        return error.TestUnexpectedResult;
    const inherited_arguments_admission = try Compiler.admitPlainFunction(inherited_arguments_arena.allocator(), arrow_expression.function);
    switch (inherited_arguments_admission) {
        .compiled => {},
        .rejected => return error.TestUnexpectedResult,
    }

    var private_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer private_arena.deinit();
    var private_parser = try @import("parser.zig").Parser.init(
        private_arena.allocator(),
        "class PrivateBox { #method() {} method(first, value = first.#method()) {} }",
    );
    const private_program = try private_parser.parseProgram();
    const private_declaration = private_program.program[0];
    if (private_declaration.* != .var_decl or private_declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const private_class = private_declaration.var_decl.init.?;
    if (private_class.* != .class_expr or private_class.class_expr.members.len != 2)
        return error.TestUnexpectedResult;
    const private_method = private_class.class_expr.members[1].func orelse return error.TestUnexpectedResult;
    const private_chunk = switch (try Compiler.admitPlainFunction(private_arena.allocator(), private_method.function)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var private_reads: usize = 0;
    for (private_chunk.code.items) |instruction|
        private_reads += @intFromBool(instruction.op == .get_private_name);
    try std.testing.expectEqual(@as(usize, 1), private_reads);

    var super_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer super_arena.deinit();
    var super_parser = try @import("parser.zig").Parser.init(
        super_arena.allocator(),
        "class Derived extends Base { method(value = super.method()) {} }",
    );
    const super_program = try super_parser.parseProgram();
    const super_declaration = super_program.program[0];
    if (super_declaration.* != .var_decl or super_declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const super_class = super_declaration.var_decl.init.?;
    if (super_class.* != .class_expr or super_class.class_expr.members.len != 1)
        return error.TestUnexpectedResult;
    const super_method = super_class.class_expr.members[0].func orelse return error.TestUnexpectedResult;
    switch (try Compiler.admitPlainFunction(super_arena.allocator(), super_method.function)) {
        .compiled => {},
        .rejected => return error.TestUnexpectedResult,
    }

    var private_new_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer private_new_arena.deinit();
    var private_new_parser = try @import("parser.zig").Parser.init(
        private_new_arena.allocator(),
        "class PrivateConstruct { #Ctor; method(first, value = new (first.#Ctor)()) {} }",
    );
    const private_new_program = try private_new_parser.parseProgram();
    const private_new_declaration = private_new_program.program[0];
    if (private_new_declaration.* != .var_decl or private_new_declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const private_new_class = private_new_declaration.var_decl.init.?;
    if (private_new_class.* != .class_expr or private_new_class.class_expr.members.len != 2)
        return error.TestUnexpectedResult;
    const private_new_method = private_new_class.class_expr.members[1].func orelse return error.TestUnexpectedResult;
    const private_new_chunk = switch (try Compiler.admitPlainFunction(private_new_arena.allocator(), private_new_method.function)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var private_new_reads: usize = 0;
    for (private_new_chunk.code.items) |instruction|
        private_new_reads += @intFromBool(instruction.op == .get_private_name);
    try std.testing.expectEqual(@as(usize, 1), private_new_reads);

    var super_new_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer super_new_arena.deinit();
    var super_new_parser = try @import("parser.zig").Parser.init(
        super_new_arena.allocator(),
        "class DerivedConstruct extends Base { method(value = new super.Ctor()) {} }",
    );
    const super_new_program = try super_new_parser.parseProgram();
    const super_new_declaration = super_new_program.program[0];
    if (super_new_declaration.* != .var_decl or super_new_declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const super_new_class = super_new_declaration.var_decl.init.?;
    if (super_new_class.* != .class_expr or super_new_class.class_expr.members.len != 1)
        return error.TestUnexpectedResult;
    const super_new_method = super_new_class.class_expr.members[0].func orelse return error.TestUnexpectedResult;
    switch (try Compiler.admitPlainFunction(super_new_arena.allocator(), super_new_method.function)) {
        .compiled => {},
        .rejected => return error.TestUnexpectedResult,
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(arena.allocator(), "function f(holder, value){ holder.value += value; return holder.value + 1; }");
    const program = try parser.parseProgram();
    const admission = try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl);
    switch (admission) {
        .compiled => |compiled| try std.testing.expect(compiled.chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }

    var rest_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rest_arena.deinit();
    var rest_parser = try @import("parser.zig").Parser.init(
        rest_arena.allocator(),
        "function restFrame(head, ...tail) { return head + tail.length; }",
    );
    const rest_program = try rest_parser.parseProgram();
    const rest_admission = try Compiler.admitPlainFunction(rest_arena.allocator(), rest_program.program[0].func_decl);
    switch (rest_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 2), compiled.chunk.param_count);
            try std.testing.expectEqual(@as(usize, 2), compiled.chunk.parameter_slots.len);
            try std.testing.expectEqual(@as(?u32, 1), compiled.chunk.rest_parameter_index);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.default_parameter_indices.len);
            try std.testing.expectEqual(@as(u32, 1), compiled.chunk.parameter_slots[1]);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var default_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer default_arena.deinit();
    var default_parser = try @import("parser.zig").Parser.init(
        default_arena.allocator(),
        "function literalDefaults(number = 1, big = 9007199254740993n, text = 'ok', flag = false, nil = null, [letter] = 'z') { return number; }",
    );
    const default_program = try default_parser.parseProgram();
    const default_admission = try Compiler.admitPlainFunction(default_arena.allocator(), default_program.program[0].func_decl);
    switch (default_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 6), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 6, 7, 8, 9, 10, 11 }, compiled.chunk.parameter_slots);
            try std.testing.expectEqualSlices(u32, &.{5}, compiled.chunk.destructuring_parameter_indices);
            try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, compiled.chunk.default_parameter_indices);
            try std.testing.expectEqual(@as(?u32, null), compiled.chunk.rest_parameter_index);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
            try std.testing.expectEqualStrings("number", compiled.chunk.debug_local_names[0]);
            try std.testing.expectEqualStrings("big", compiled.chunk.debug_local_names[1]);
            try std.testing.expectEqualStrings("text", compiled.chunk.debug_local_names[2]);
            try std.testing.expectEqualStrings("flag", compiled.chunk.debug_local_names[3]);
            try std.testing.expectEqualStrings("nil", compiled.chunk.debug_local_names[4]);
            try std.testing.expectEqualStrings("letter", compiled.chunk.debug_local_names[5]);
            for (compiled.chunk.debug_local_names[6..12], 0..) |name, index|
                try std.testing.expectEqualStrings(try std.fmt.allocPrint(default_arena.allocator(), "\x00param{d}", .{index}), name);
            for (compiled.chunk.code.items) |instruction| if (instruction.op == .bind_pattern)
                return error.TestUnexpectedResult;
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var expression_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer expression_arena.deinit();
    var expression_parser = try @import("parser.zig").Parser.init(
        expression_arena.allocator(),
        "function closedDefaults(signed = -1, sum = 1 + 2, logical = (false && (1n / 0n)) || 4, choice = false ? (1n / 0n) : 6, sequence = (7, 8), voided = void 0, shifted = 8 >> 1, comparison = 1 < 2, bitwise = 6 & 3, big = -9n) { return signed; }",
    );
    const expression_program = try expression_parser.parseProgram();
    const expression_admission = try Compiler.admitPlainFunction(expression_arena.allocator(), expression_program.program[0].func_decl);
    switch (expression_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 10), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 }, compiled.chunk.parameter_slots);
            try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, compiled.chunk.default_parameter_indices);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.destructuring_parameter_indices.len);
            try std.testing.expectEqual(@as(?u32, null), compiled.chunk.rest_parameter_index);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
            for (compiled.chunk.code.items) |instruction| if (instruction.op == .bind_pattern)
                return error.TestUnexpectedResult;
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var invocation_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer invocation_arena.deinit();
    var invocation_parser = try @import("parser.zig").Parser.init(
        invocation_arena.allocator(),
        "function invocationDefaults(receiver = this, target = new.target, args = arguments) { return receiver; }",
    );
    const invocation_program = try invocation_parser.parseProgram();
    const invocation_admission = try Compiler.admitPlainFunction(invocation_arena.allocator(), invocation_program.program[0].func_decl);
    switch (invocation_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 3), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 3, 4, 5 }, compiled.chunk.parameter_slots);
            try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, compiled.chunk.default_parameter_indices);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expect(compiled.chunk.arguments_slot != null);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var earlier_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer earlier_arena.deinit();
    var earlier_parser = try @import("parser.zig").Parser.init(
        earlier_arena.allocator(),
        "function earlierDefaults(first, second = first, third = second, [fourth], fifth = fourth, { sixth }, seventh = sixth, arguments, eighth = arguments) { return eighth; }",
    );
    const earlier_program = try earlier_parser.parseProgram();
    const earlier_admission = try Compiler.admitPlainFunction(earlier_arena.allocator(), earlier_program.program[0].func_decl);
    switch (earlier_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 9), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 1, 2, 4, 6, 8 }, compiled.chunk.default_parameter_indices);
            try std.testing.expectEqualSlices(u32, &.{ 3, 5 }, compiled.chunk.destructuring_parameter_indices);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(?u32, null), compiled.chunk.arguments_slot);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var composed_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer composed_arena.deinit();
    var composed_parser = try @import("parser.zig").Parser.init(
        composed_arena.allocator(),
        "function composedDefaults(first, neg = -first, sum = first + 2, logical = first || 3, choice = first ? first : 4, sequence = (first, 5), receiver = this === this, target = new.target ? 1 : 2, own = arguments === arguments) { return sum; }",
    );
    const composed_program = try composed_parser.parseProgram();
    const composed_admission = try Compiler.admitPlainFunction(composed_arena.allocator(), composed_program.program[0].func_decl);
    switch (composed_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 9), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, compiled.chunk.default_parameter_indices);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expect(compiled.chunk.arguments_slot != null);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var member_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer member_arena.deinit();
    var member_parser = try @import("parser.zig").Parser.init(
        member_arena.allocator(),
        "function memberDefaults(first, key, named = first.value, computed = first[key], nested = first.child.value, receiver = this.value, target = new.target.name, own = arguments.length, primitive = 'abc'.length) { return named; }",
    );
    const member_program = try member_parser.parseProgram();
    const member_admission = try Compiler.admitPlainFunction(member_arena.allocator(), member_program.program[0].func_decl);
    switch (member_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 9), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 2, 3, 4, 5, 6, 7, 8 }, compiled.chunk.default_parameter_indices);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expect(compiled.chunk.arguments_slot != null);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
            var named_reads: usize = 0;
            var computed_reads: usize = 0;
            for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
                .get_prop => named_reads += 1,
                .get_index => computed_reads += 1,
                else => {},
            };
            try std.testing.expectEqual(@as(usize, 7), named_reads);
            try std.testing.expectEqual(@as(usize, 1), computed_reads);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var call_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena.deinit();
    var call_parser = try @import("parser.zig").Parser.init(
        call_arena.allocator(),
        "function callDefaults(callee, receiver, key, direct = callee(2), named = receiver.method(3), computed = receiver[key](4), nested = receiver.child.method(5), argument = callee(receiver.value)) { return direct; }",
    );
    const call_program = try call_parser.parseProgram();
    const call_admission = try Compiler.admitPlainFunction(call_arena.allocator(), call_program.program[0].func_decl);
    switch (call_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 8), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 3, 4, 5, 6, 7 }, compiled.chunk.default_parameter_indices);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
            var value_calls: usize = 0;
            var receiver_calls: usize = 0;
            for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
                .call => value_calls += 1,
                .call_with_this => receiver_calls += 1,
                else => {},
            };
            try std.testing.expectEqual(@as(usize, 2), value_calls);
            try std.testing.expectEqual(@as(usize, 3), receiver_calls);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var construction_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer construction_arena.deinit();
    var construction_parser = try @import("parser.zig").Parser.init(
        construction_arena.allocator(),
        "function constructionDefaults(Ctor, holder, key, direct = new Ctor(2), named = new holder.Ctor(3), computed = new holder[key](4), nested = new holder.child.Ctor(5), argument = new Ctor(holder.value)) { return direct; }",
    );
    const construction_program = try construction_parser.parseProgram();
    const construction_admission = try Compiler.admitPlainFunction(construction_arena.allocator(), construction_program.program[0].func_decl);
    switch (construction_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 8), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 3, 4, 5, 6, 7 }, compiled.chunk.default_parameter_indices);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
            var constructions: usize = 0;
            for (compiled.chunk.code.items) |instruction| {
                if (instruction.op == .new_call) constructions += 1;
            }
            try std.testing.expectEqual(@as(usize, 5), constructions);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var pattern_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pattern_arena.deinit();
    var pattern_parser = try @import("parser.zig").Parser.init(
        pattern_arena.allocator(),
        "function destructured([first, { value }, ...tail], { keep, ...rest }) { return first + value + tail.length + keep + Object.keys(rest).length; }",
    );
    const pattern_program = try pattern_parser.parseProgram();
    const pattern_admission = try Compiler.admitPlainFunction(pattern_arena.allocator(), pattern_program.program[0].func_decl);
    switch (pattern_admission) {
        .compiled => |compiled| {
            try std.testing.expectEqual(@as(u32, 2), compiled.chunk.param_count);
            try std.testing.expectEqualSlices(u32, &.{ 5, 6 }, compiled.chunk.parameter_slots);
            try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, compiled.chunk.destructuring_parameter_indices);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.default_parameter_indices.len);
            try std.testing.expectEqualStrings("first", compiled.chunk.debug_local_names[0]);
            try std.testing.expectEqualStrings("value", compiled.chunk.debug_local_names[1]);
            try std.testing.expectEqualStrings("tail", compiled.chunk.debug_local_names[2]);
            try std.testing.expectEqualStrings("keep", compiled.chunk.debug_local_names[3]);
            try std.testing.expectEqualStrings("rest", compiled.chunk.debug_local_names[4]);
            try std.testing.expectEqualStrings("\x00param0", compiled.chunk.debug_local_names[5]);
            try std.testing.expectEqualStrings("\x00param1", compiled.chunk.debug_local_names[6]);
            try std.testing.expectEqual(@as(?u32, null), compiled.chunk.rest_parameter_index);
            try std.testing.expect(compiled.chunk.has_non_simple_parameters);
            try std.testing.expectEqual(@as(usize, 0), compiled.chunk.mapped_parameter_indices.len);
            var saw_iterator = false;
            var saw_object_rest = false;
            var saw_frame_store = false;
            for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
                .bind_pattern => return error.TestUnexpectedResult,
                .iter_of_record => saw_iterator = true,
                .object_rest => saw_object_rest = true,
                .store_local => saw_frame_store = true,
                else => {},
            };
            try std.testing.expect(saw_iterator and saw_object_rest and saw_frame_store);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    var shadow_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shadow_arena.deinit();
    var shadow_parser = try @import("parser.zig").Parser.init(
        shadow_arena.allocator(),
        "function f(value){ { let value = 1; } { const value = 2; } return value; }",
    );
    const shadow_program = try shadow_parser.parseProgram();
    const shadow_compiled = try Compiler.compilePlainFunction(shadow_arena.allocator(), shadow_program.program[0].func_decl);
    try std.testing.expectEqual(@as(u32, 3), shadow_compiled.local_count);
    try std.testing.expectEqual(@as(usize, 2), shadow_compiled.chunk.lexical_slots.len);
    for (shadow_compiled.chunk.debug_local_names) |name| try std.testing.expectEqualStrings("value", name);

    var tdz_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tdz_arena.deinit();
    var tdz_parser = try @import("parser.zig").Parser.init(
        tdz_arena.allocator(),
        "function f(){ function read(){ return value; } read(); let value = 1; value = 2; const fixed = 3; fixed = 4; }",
    );
    const tdz_program = try tdz_parser.parseProgram();
    const tdz_admission = try Compiler.admitPlainFunction(tdz_arena.allocator(), tdz_program.program[0].func_decl);
    const tdz_chunk = switch (tdz_admission) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_init = false;
    var saw_checked_local_store = false;
    for (tdz_chunk.code.items) |inst| {
        if (inst.op == .init_local_lexical) saw_init = true;
        if (inst.op == .store_local_lexical) saw_checked_local_store = true;
    }
    try std.testing.expect(saw_init);
    try std.testing.expect(saw_checked_local_store);

    var hot_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer hot_arena.deinit();
    var hot_parser = try @import("parser.zig").Parser.init(
        hot_arena.allocator(),
        "function hot(limit){ let total = 0; for (let i = 0; i < limit; i = i + 1) total = total + i; return total; }",
    );
    const hot_program = try hot_parser.parseProgram();
    const hot_compiled = try Compiler.compilePlainFunction(hot_arena.allocator(), hot_program.program[0].func_decl);
    for (hot_compiled.chunk.code.items) |inst| switch (inst.op) {
        .init_local_lexical, .load_local_lexical, .load_upval_lexical, .store_local_lexical, .store_upval_lexical => return error.TestUnexpectedResult,
        else => {},
    };
}

test "compiler exposes direct eval lexical bindings in their TDZ" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function f(){ eval('later'); let later = 1; }",
    );
    const program = try parser.parseProgram();
    const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |code| code,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), compiled.chunk.lexical_slots.len);
    try std.testing.expectEqual(@as(usize, 1), compiled.chunk.direct_eval_plans.items.len);
    const plan = compiled.chunk.direct_eval_plans.items[0];
    var found_later = false;
    for (plan.scopes) |scope| for (scope.bindings) |binding| {
        if (!std.mem.eql(u8, binding.name, "later")) continue;
        found_later = true;
        try std.testing.expect(binding.lexical);
        try std.testing.expect(binding.tdz_checked);
        try std.testing.expectEqual(compiled.chunk.lexical_slots[0], binding.slot);
    };
    try std.testing.expect(found_later);
}

test "compiler identifies only simple catch records for direct eval Annex B semantics" {
    const cases = [_]struct { source: []const u8, catch_name: []const u8, exempt: bool }{
        .{
            .source = "function f(){ try { throw 1; } catch (caught) { eval('var caught;'); } }",
            .catch_name = "caught",
            .exempt = true,
        },
        .{
            .source = "function f(){ try { throw { value: 1 }; } catch ({ value }) { eval('var value;'); } }",
            .catch_name = "value",
            .exempt = false,
        },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
            .compiled => |code| code,
            .rejected => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 1), compiled.chunk.direct_eval_plans.items.len);
        var found = false;
        for (compiled.chunk.direct_eval_plans.items[0].scopes) |scope| {
            if (scope.bindings.len != 1 or !std.mem.eql(u8, scope.bindings[0].name, case.catch_name)) continue;
            found = true;
            try std.testing.expectEqual(case.exempt, scope.is_catch_param);
        }
        try std.testing.expect(found);
    }
}

test "compiler admits direct eval for expression-free non-simple parameter lists" {
    const admitted = [_][]const u8{
        "function f(head, ...tail){ return eval('head + tail[0]'); }",
        "function f({ left, right }, [third]){ return eval('left + right + third'); }",
    };
    for (admitted) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), source);
        const program = try parser.parseProgram();
        const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
            .compiled => |code| code,
            .rejected => return error.TestUnexpectedResult,
        };
        try std.testing.expect(compiled.chunk.has_non_simple_parameters);
        try std.testing.expectEqual(@as(usize, 1), compiled.chunk.direct_eval_plans.items.len);
    }

    var body_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer body_arena.deinit();
    var body_parser = try @import("parser.zig").Parser.init(
        body_arena.allocator(),
        "function f(value = 1){ eval('var value = 9'); return value; }",
    );
    const body_program = try body_parser.parseProgram();
    const body_compiled = switch (try Compiler.admitPlainFunction(body_arena.allocator(), body_program.program[0].func_decl)) {
        .compiled => |compiled| compiled,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), body_compiled.chunk.direct_eval_plans.items.len);
    const body_plan = body_compiled.chunk.direct_eval_plans.items[0];
    try std.testing.expectEqual(@as(usize, 2), body_plan.scopes.len);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.parameter, body_plan.scopes[0].kind);
    try std.testing.expect(!body_plan.scopes[0].declaration_target);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.variable, body_plan.scopes[1].kind);
    try std.testing.expect(body_plan.scopes[1].declaration_target);
    var saw_dynamic_parameter_read = false;
    for (body_compiled.chunk.binding_reference_plans.items) |reference| {
        if (reference.direct_eval_frame_depth == 0) saw_dynamic_parameter_read = true;
    }
    try std.testing.expect(saw_dynamic_parameter_read);

    var parameter_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer parameter_arena.deinit();
    var parameter_parser = try @import("parser.zig").Parser.init(
        parameter_arena.allocator(),
        "function f(value = eval('1')){ return value; }",
    );
    const parameter_program = try parameter_parser.parseProgram();
    const parameter_compiled = switch (try Compiler.admitPlainFunction(parameter_arena.allocator(), parameter_program.program[0].func_decl)) {
        .compiled => |compiled| compiled,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(?u32, 0), parameter_compiled.chunk.parameter_direct_eval_plan);
    try std.testing.expectEqual(@as(usize, 1), parameter_compiled.chunk.direct_eval_plans.items.len);
    const parameter_plan = parameter_compiled.chunk.direct_eval_plans.items[0];
    try std.testing.expectEqual(@as(usize, 1), parameter_plan.scopes.len);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.parameter, parameter_plan.scopes[0].kind);
    try std.testing.expect(parameter_plan.scopes[0].declaration_target);

    var both_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer both_arena.deinit();
    var both_parser = try @import("parser.zig").Parser.init(
        both_arena.allocator(),
        "function f(value = eval('1')){ return eval('value'); }",
    );
    const both_program = try both_parser.parseProgram();
    const both_compiled = switch (try Compiler.admitPlainFunction(both_arena.allocator(), both_program.program[0].func_decl)) {
        .compiled => |compiled| compiled,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(?u32, 0), both_compiled.chunk.parameter_direct_eval_plan);
    try std.testing.expectEqual(@as(usize, 2), both_compiled.chunk.direct_eval_plans.items.len);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.parameter, both_compiled.chunk.direct_eval_plans.items[0].scopes[0].kind);
    const both_body_plan = both_compiled.chunk.direct_eval_plans.items[1];
    try std.testing.expectEqual(@as(usize, 2), both_body_plan.scopes.len);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.parameter, both_body_plan.scopes[0].kind);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.variable, both_body_plan.scopes[1].kind);
    try std.testing.expect(both_body_plan.scopes[1].declaration_target);

    var nested_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer nested_arena.deinit();
    var nested_parser = try @import("parser.zig").Parser.init(
        nested_arena.allocator(),
        "function f(value = (() => eval(\"'ok'\"))()){ var bodyOnly = 1; return value; }",
    );
    const nested_program = try nested_parser.parseProgram();
    const nested_compiled = switch (try Compiler.admitPlainFunction(nested_arena.allocator(), nested_program.program[0].func_decl)) {
        .compiled => |compiled| compiled,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(?u32, null), nested_compiled.chunk.parameter_direct_eval_plan);
    try std.testing.expectEqual(@as(usize, 1), nested_compiled.chunk.fns.items.len);
    const arrow_chunk = nested_compiled.chunk.fns.items[0].chunk orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), arrow_chunk.direct_eval_plans.items.len);
    const arrow_plan = arrow_chunk.direct_eval_plans.items[0];
    try std.testing.expectEqual(@as(usize, 2), arrow_plan.scopes.len);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.parameter, arrow_plan.scopes[0].kind);
    try std.testing.expectEqual(@as(u32, 1), arrow_plan.scopes[0].frame_depth);
    try std.testing.expectEqual(bc.DirectEvalScopeKind.variable, arrow_plan.scopes[1].kind);
    try std.testing.expectEqual(@as(u32, 0), arrow_plan.scopes[1].frame_depth);
    try std.testing.expect(arrow_plan.scopes[1].declaration_target);
    for (arrow_plan.scopes) |plan_scope|
        for (plan_scope.bindings) |binding|
            try std.testing.expect(!std.mem.eql(u8, binding.name, "bodyOnly"));
}

test "compiler emits mixed destructuring rest at its ordered parameter entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function f(first = 1, ...[tail = (eval('var x = 2'), function(){ return x; })]) { return tail; }",
    );
    const program = try parser.parseProgram();
    const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |code| code,
        .rejected => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqual(@as(?u32, 1), compiled.chunk.rest_parameter_index);
    try std.testing.expectEqualSlices(u32, &.{0}, compiled.chunk.default_parameter_indices);
    try std.testing.expectEqualSlices(u32, &.{1}, compiled.chunk.destructuring_parameter_indices);
    try std.testing.expect(compiled.chunk.parameter_direct_eval_plan != null);
    var collect_index: ?usize = null;
    var iterator_index: ?usize = null;
    for (compiled.chunk.code.items, 0..) |instruction, index| switch (instruction.op) {
        .collect_rest_parameter => {
            try std.testing.expectEqual(compiled.chunk.parameter_slots[1], instruction.a);
            collect_index = index;
        },
        .iter_of_record => if (iterator_index == null) {
            iterator_index = index;
        },
        else => {},
    };
    try std.testing.expect(collect_index != null and iterator_index != null);
    try std.testing.expect(collect_index.? < iterator_index.?);

    const root = try Compiler.compileProgram(arena.allocator(), program);
    var template: ?*bc.FnTemplate = null;
    for (root.fns.items) |candidate| {
        if (std.mem.eql(u8, candidate.name, "f")) template = candidate;
    }
    const function_template = template orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bc.FnTemplateAdmission.plain_compiled, function_template.admission);
    try std.testing.expect(function_template.chunk != null);
}

test "compiler admits direct eval methods and derived constructors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "class Base { method(value) { return value; } } class Derived extends Base { constructor(value) { eval('super(value)'); } method(value) { return eval('super.method(value)'); } }",
    );
    const program = try parser.parseProgram();
    const declaration = program.program[1];
    if (declaration.* != .var_decl or declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const class = declaration.var_decl.init.?;
    if (class.* != .class_expr or class.class_expr.members.len != 2)
        return error.TestUnexpectedResult;

    for (class.class_expr.members, 0..) |member, index| {
        var function = (member.func orelse return error.TestUnexpectedResult).function.*;
        // Class evaluation synthesizes this flag on the executable constructor
        // node after resolving heritage; the parser member alone cannot know it.
        if (index == 0) function.is_derived_class_constructor = true;
        const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), &function)) {
            .compiled => |code| code,
            .rejected => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 1), compiled.chunk.direct_eval_plans.items.len);
        try std.testing.expectEqual(index == 0, compiled.chunk.is_derived_constructor);
    }
}

test "compiler plans live deferred class captures only for real frame references" {
    const admitted = [_][]const u8{
        "function f(seed){ class Box { constructor(value){ this.value = value; } read(){ return this.value; } } return new Box(seed).read(); }",
        "function f(seed){ class Box { [seed](){ return 7; } } return Box; }",
        "function f(){ while(false){ let seed=1; class Box { read(){ return seed; } } } return 7; }",
    };
    for (admitted) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), source);
        const program = try parser.parseProgram();
        switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
            .compiled => |compiled| {
                try std.testing.expect(compiled.chunk.code.items.len != 0);
                for (compiled.chunk.classes.items) |template|
                    try std.testing.expect(template.capture_environment == null);
            },
            .rejected => return error.TestUnexpectedResult,
        }
    }

    const captured = [_][]const u8{
        "function f(seed){ class Box { read(){ return seed; } } return new Box().read(); }",
        "function f(seed){ class Box { field=seed; } return Box; }",
        "function f(seed){ class Box { static { seed; } } return Box; }",
    };
    for (captured) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), source);
        const program = try parser.parseProgram();
        switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
            .compiled => |compiled| {
                try std.testing.expectEqual(@as(usize, 1), compiled.chunk.classes.items.len);
                const plan = compiled.chunk.classes.items[0].capture_environment.?;
                try std.testing.expectEqual(@as(u32, 1), plan.current_environment_depth);
                try std.testing.expectEqual(@as(usize, 0), plan.frame_boundaries.len);
                var seed_count: usize = 0;
                for (plan.scopes) |scope| for (scope.bindings) |binding| {
                    if (std.mem.eql(u8, binding.name, "seed")) {
                        seed_count += 1;
                        try std.testing.expectEqual(@as(u32, 0), scope.frame_depth);
                        try std.testing.expectEqual(@as(u32, 0), binding.slot);
                    }
                };
                try std.testing.expectEqual(@as(usize, 1), seed_count);
            },
            .rejected => return error.TestUnexpectedResult,
        }
    }

    var private_key_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer private_key_arena.deinit();
    var private_key_parser = try @import("parser.zig").Parser.init(
        private_key_arena.allocator(),
        "function f(){ class Box { #value; [globalThis.#value] = 1; } }",
    );
    const private_key_program = try private_key_parser.parseProgram();
    switch (try Compiler.admitPlainFunction(private_key_arena.allocator(), private_key_program.program[0].func_decl)) {
        .compiled => |compiled| {
            var prepares: usize = 0;
            var private_reads: usize = 0;
            for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
                .prepare_class_private_environment => prepares += 1,
                .get_private_name => private_reads += 1,
                else => {},
            };
            try std.testing.expectEqual(@as(usize, 1), prepares);
            try std.testing.expectEqual(@as(usize, 1), private_reads);
        },
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler deferred class capture plans unwind every allocation failure" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            var parser = try @import("parser.zig").Parser.init(arena.allocator(),
                \\function outer(seed) {
                \\  let kept = seed;
                \\  return function inner(step) {
                \\    with ({tag: step}) {
                \\      let near = step;
                \\      return class Box {
                \\        field = kept;
                \\        static { seed += 1; }
                \\        read() { return seed + kept + near + tag; }
                \\      };
                \\    }
                \\  };
                \\}
            );
            const program = try parser.parseProgram();
            switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
                .compiled => |compiled| {
                    const nested = compiled.chunk.fns.items[0].chunk.?;
                    const plan = nested.classes.items[0].capture_environment.?;
                    try std.testing.expectEqual(@as(usize, 1), plan.frame_boundaries.len);
                    try std.testing.expectEqual(@as(u32, 2), plan.current_environment_depth);
                },
                .rejected => return error.TestUnexpectedResult,
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "class key conversion lowering survives compiler allocation failures" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var ast_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer ast_arena.deinit();
            var parser = try @import("parser.zig").Parser.init(ast_arena.allocator(), "function make(first,second){return class{[first()](){}[second()](){}};}");
            const program = try parser.parseProgram();
            var replay = CompilerAllocationReplay{ .backing = backing };
            var arena = std.heap.ArenaAllocator.init(replay.allocator());
            defer arena.deinit();
            const compiled = try Compiler.compilePlainFunction(arena.allocator(), program.program[0].func_decl);
            var conversions: usize = 0;
            for (compiled.chunk.code.items, 0..) |instruction, index| {
                if (instruction.op != .to_property_key) continue;
                conversions += 1;
                try std.testing.expect(index > 0);
                try std.testing.expectEqual(bc.Op.call, compiled.chunk.code.items[index - 1].op);
            }
            try std.testing.expectEqual(@as(usize, 2), conversions);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "class naming carries immutable inputs through compiler allocation failures" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const allocator = arena.allocator();
            var parser = try @import("parser.zig").Parser.init(allocator, "function named(C=class{static seen=this.name;}){return C;} function computed(k,Base){return {[k]:class extends Base{[k](){}static seen=this.name;}};} function* suspended(k){return {[k]:class extends (yield Object){[yield k](){}static seen=this.name;}};}");
            const program = try parser.parseProgram();
            for (program.program, 0..) |statement, index| {
                const function = statement.func_decl;
                const chunk = if (function.is_generator)
                    try Compiler.compileGenerator(allocator, function, false)
                else
                    (try Compiler.compilePlainFunction(allocator, function)).chunk;
                try std.testing.expectEqual(@as(usize, 1), chunk.classes.items.len);
                const template = chunk.classes.items[0];
                try std.testing.expectEqual(index != 0, template.name_from_stack);
                if (index == 0) try std.testing.expectEqualStrings("C", template.inferred_name.?);
                var class_instructions: usize = 0;
                for (chunk.code.items) |instruction| {
                    if (instruction.op == .eval_class) {
                        class_instructions += 1;
                        try std.testing.expectEqual(@as(u32, if (index == 0) 0 else 4), instruction.b);
                    }
                    try std.testing.expect(instruction.op != .name_anon);
                }
                try std.testing.expectEqual(@as(usize, 1), class_instructions);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "compiler lowers prepared class heritage across bytecode tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "var ProgramClass = class ProgramNamed extends ProgramBase {}; function plain(Base){ return class Named extends Base { [key()](){} }; } function shadow(Named){ return class Named extends Named { static self(){ return Named; } }; } function* generated(Base){ return class Generated extends (yield Base) { [yield \"key\"](){} }; } async function awaited(Base){ return class Awaited extends (await Base) { [await key()](){} }; } async function* asyncGenerated(Base){ return class AsyncGenerated extends (yield Base) {}; }",
    );
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 6), program.program.len);

    const program_chunk = switch (try Compiler.admitProgram(arena.allocator(), program)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var program_prepares: usize = 0;
    for (program_chunk.code.items) |instruction| {
        if (instruction.op == .prepare_class_heritage) {
            program_prepares += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), program_prepares);

    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[1].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const shadow = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[2].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[3].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const awaited = switch (try Compiler.admitAsync(arena.allocator(), program.program[4].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const async_generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[5].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };

    for ([_]*Chunk{ program_chunk, plain, shadow, generated, awaited, async_generated }) |chunk| {
        var class_phase: u8 = 0;
        for (chunk.code.items) |instruction| switch (instruction.op) {
            .enter_block => if (instruction.a != 0) {
                try std.testing.expectEqual(@as(u8, 0), class_phase);
                class_phase = 1;
            },
            .prepare_class_heritage => {
                try std.testing.expectEqual(@as(u8, 1), class_phase);
                class_phase = 2;
            },
            .eval_class => {
                try std.testing.expectEqual(@as(u8, 2), class_phase);
                try std.testing.expect(instruction.b >= 2);
                class_phase = 3;
            },
            .exit_block => if (instruction.a != 0) {
                try std.testing.expectEqual(@as(u8, 3), class_phase);
                class_phase = 4;
            },
            else => {},
        };
        try std.testing.expectEqual(@as(u8, 4), class_phase);
    }

    // The inner class binding, not the same-spelled parameter, resolves while
    // heritage is evaluated and therefore observes the class TDZ at runtime.
    var shadow_loads_environment = false;
    for (shadow.code.items) |instruction| if (instruction.op == .load_var) {
        if (std.mem.eql(u8, shadow.names.items[instruction.a], "Named")) shadow_loads_environment = true;
    };
    try std.testing.expect(shadow_loads_environment);
}

test "compiler admits captured super assignments and updates" {
    const cases = [_]struct { source: []const u8, set_op: bc.Op }{
        .{ .source = "class Derived extends Base { method(){ return super.value = 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super[key()] = 1; } }", .set_op = .super_set_index_from },
        .{ .source = "class Derived extends Base { method(){ return super.value ??= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value &&= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value ||= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super[key()] += 1; } }", .set_op = .super_set_index_from },
        .{ .source = "class Derived extends Base { method(){ return super.value -= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value *= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value /= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value %= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value **= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value &= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value |= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value ^= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value <<= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value >>= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value >>>= 1; } }", .set_op = .super_set_from },
        .{ .source = "class Derived extends Base { method(){ return super.value++; } }", .set_op = .super_set_from },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        const declaration = program.program[0];
        if (declaration.* != .var_decl or declaration.var_decl.init == null)
            return error.TestUnexpectedResult;
        const class = declaration.var_decl.init.?;
        if (class.* != .class_expr or class.class_expr.members.len != 1 or class.class_expr.members[0].func == null)
            return error.TestUnexpectedResult;
        const method = class.class_expr.members[0].func.?;
        if (method.* != .function) return error.TestUnexpectedResult;
        switch (try Compiler.admitPlainFunction(arena.allocator(), method.function)) {
            .compiled => |compiled| {
                var saw_set = false;
                for (compiled.chunk.code.items) |instruction|
                    saw_set = saw_set or instruction.op == case.set_op;
                try std.testing.expect(saw_set);
            },
            .rejected => return error.TestUnexpectedResult,
        }
    }
}

test "compiler admits computed and super tagged template references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function tagged(holder, key, value){ \"use strict\"; return holder[key]`a${value}b`; }",
    );
    const program = try parser.parseProgram();
    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_tail_member = false;
    for (plain.code.items) |inst| if (inst.op == .tail_call_with_this) {
        saw_tail_member = true;
    };
    try std.testing.expect(saw_tail_member);

    var class_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "class Derived extends Base { method(value){ \"use strict\"; return super.tag`a${value}b`; } *generated(){ return super[yield \"key\"]`g${yield \"value\"}z`; } async awaited(){ return super[await Promise.resolve(\"tag\")]`p${await Promise.resolve(1)}q`; } }",
    );
    const class_program = try class_parser.parseProgram();
    const declaration = class_program.program[0];
    if (declaration.* != .var_decl or declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const class = declaration.var_decl.init.?;
    if (class.* != .class_expr or class.class_expr.members.len != 3)
        return error.TestUnexpectedResult;

    const method = class.class_expr.members[0].func orelse return error.TestUnexpectedResult;
    const method_chunk = switch (try Compiler.admitPlainFunction(arena.allocator(), method.function)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_tail_super = false;
    for (method_chunk.code.items) |inst| if (inst.op == .tail_call_with_this) {
        saw_tail_super = true;
    };
    try std.testing.expect(saw_tail_super);

    const generated = class.class_expr.members[1].func orelse return error.TestUnexpectedResult;
    switch (try Compiler.admitGenerator(arena.allocator(), generated.function, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
    const awaited = class.class_expr.members[2].func orelse return error.TestUnexpectedResult;
    switch (try Compiler.admitAsync(arena.allocator(), awaited.function, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler lowers super calls in tail and receiver-aware spread positions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "class Derived extends Base { named(value){ return super.method(value); } computed(key, value){ return super[key](value); } *spread(args){ var value = super[\"method\"](...args); yield value; } *suspended(){ var value = super[yield \"key\"](yield \"argument\"); return value; } tailSpread(args){ return super.method(...args); } tailSpreadComputed(key, args){ return super[key](...args); } }",
    );
    const program = try parser.parseProgram();
    const declaration = program.program[0];
    if (declaration.* != .var_decl or declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const class = declaration.var_decl.init.?;
    if (class.* != .class_expr or class.class_expr.members.len != 6)
        return error.TestUnexpectedResult;

    for (class.class_expr.members[0..2]) |member| {
        const method = member.func orelse return error.TestUnexpectedResult;
        const chunk = switch (try Compiler.admitPlainFunction(arena.allocator(), method.function)) {
            .compiled => |compiled| compiled.chunk,
            .rejected => return error.TestUnexpectedResult,
        };
        var saw_super_tail = false;
        for (chunk.code.items) |inst| if (inst.op == .tail_call_with_this) {
            saw_super_tail = true;
        };
        try std.testing.expect(saw_super_tail);
    }

    const spread = class.class_expr.members[2].func orelse return error.TestUnexpectedResult;
    const spread_chunk = switch (try Compiler.admitGenerator(arena.allocator(), spread.function, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_receiver_spread = false;
    for (spread_chunk.code.items) |inst| if (inst.op == .call_with_this_spread) {
        saw_receiver_spread = true;
    };
    try std.testing.expect(saw_receiver_spread);

    const suspended = class.class_expr.members[3].func orelse return error.TestUnexpectedResult;
    switch (try Compiler.admitGenerator(arena.allocator(), suspended.function, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }

    for (class.class_expr.members[4..6]) |member| {
        const tail_spread = member.func orelse return error.TestUnexpectedResult;
        switch (try Compiler.admitPlainFunction(arena.allocator(), tail_spread.function)) {
            .compiled => |compiled| {
                var saw_tail_spread = false;
                for (compiled.chunk.code.items) |inst| if (inst.op == .tail_call_with_this_spread) {
                    saw_tail_spread = true;
                };
                try std.testing.expect(saw_tail_spread);
            },
            .rejected => return error.TestUnexpectedResult,
        }
    }
}

test "compiler lowers ordinary spread calls and constructors across tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function plain(fn, holder, key, args){ var direct = fn(0, ...args, 3); var named = holder.method(...args); var computed = holder[key](...args); var constructed = new fn(...args); return direct + named + computed + constructed.value; } async function awaited(fn, holder, key, args){ var direct = fn(...await Promise.resolve(args)); var computed = holder[await Promise.resolve(key)](...args); var constructed = new fn(...args); return direct + computed + constructed.value; } function tail(args){ \"use strict\"; return tail(...args); } function evalBarrier(args){ var value = eval(...args); return value; } function optional(holder, args){ var value = holder.method?.(...args); return value; } class Derived extends Base { spread(args){ var value = super.method(...args); return value; } async awaited(args){ var value = super[await Promise.resolve(\"method\")](...args); return value; } }",
    );
    const program = try parser.parseProgram();
    if (program.program.len != 6) return error.TestUnexpectedResult;

    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var calls: usize = 0;
    var receiver_calls: usize = 0;
    var constructors: usize = 0;
    for (plain.code.items) |inst| switch (inst.op) {
        .call_spread => calls += 1,
        .call_with_this_spread => receiver_calls += 1,
        .new_spread => constructors += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(usize, 2), receiver_calls);
    try std.testing.expectEqual(@as(usize, 1), constructors);

    const awaited = switch (try Compiler.admitAsync(arena.allocator(), program.program[1].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    calls = 0;
    receiver_calls = 0;
    constructors = 0;
    for (awaited.code.items) |inst| switch (inst.op) {
        .call_spread => calls += 1,
        .call_with_this_spread => receiver_calls += 1,
        .new_spread => constructors += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(usize, 1), receiver_calls);
    try std.testing.expectEqual(@as(usize, 1), constructors);

    const tail = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[2].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_tail_spread = false;
    for (tail.code.items) |inst| if (inst.op == .tail_call_spread) {
        saw_tail_spread = true;
    };
    try std.testing.expect(saw_tail_spread);

    const eval_barrier = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[3].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    // The activation can contain a `var eval` created by an earlier direct
    // eval. ResolveBinding therefore retains its exact WithBaseObject alongside
    // the callee while the spread arguments are evaluated (#882).
    var saw_eval_activation_with_this_spread = false;
    for (eval_barrier.code.items) |instruction|
        saw_eval_activation_with_this_spread = saw_eval_activation_with_this_spread or
            instruction.op == .call_eval_activation_with_this_spread;
    try std.testing.expect(saw_eval_activation_with_this_spread);

    const optional = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[4].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_optional_receiver_spread = false;
    for (optional.code.items) |inst| if (inst.op == .call_with_this_spread) {
        saw_optional_receiver_spread = true;
    };
    try std.testing.expect(saw_optional_receiver_spread);

    const declaration = program.program[5];
    if (declaration.* != .var_decl or declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const class = declaration.var_decl.init.?;
    if (class.* != .class_expr or class.class_expr.members.len != 2)
        return error.TestUnexpectedResult;
    const super_plain = class.class_expr.members[0].func orelse return error.TestUnexpectedResult;
    const super_plain_chunk = switch (try Compiler.admitPlainFunction(arena.allocator(), super_plain.function)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_plain_super_spread = false;
    for (super_plain_chunk.code.items) |inst| if (inst.op == .call_with_this_spread) {
        saw_plain_super_spread = true;
    };
    try std.testing.expect(saw_plain_super_spread);
    const super_async = class.class_expr.members[1].func orelse return error.TestUnexpectedResult;
    const super_async_chunk = switch (try Compiler.admitAsync(arena.allocator(), super_async.function, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_async_super_spread = false;
    for (super_async_chunk.code.items) |inst| if (inst.op == .call_with_this_spread) {
        saw_async_super_spread = true;
    };
    try std.testing.expect(saw_async_super_spread);

    var program_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "var spreadProgramResult = spreadProgramFn(1, ...spreadProgramArgs, 3); var spreadProgramConstructed = new spreadProgramFn(...spreadProgramArgs); var spreadProgramEval = eval(...spreadProgramEvalArgs);",
    );
    const spread_program = try program_parser.parseProgram();
    const program_chunk = switch (try Compiler.admitProgram(arena.allocator(), spread_program)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_program_call = false;
    var saw_program_eval = false;
    var saw_program_constructor = false;
    for (program_chunk.code.items) |inst| switch (inst.op) {
        .call_spread => saw_program_call = true,
        .call_eval_spread => saw_program_eval = true,
        .new_spread => saw_program_constructor = true,
        else => {},
    };
    try std.testing.expect(saw_program_call and saw_program_eval and saw_program_constructor);
}

test "compiler lowers proper tail calls with spread arguments across tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function direct(fn, args){ \"use strict\"; return fn(0, ...args, 3); } function named(holder, args){ \"use strict\"; return holder.method(...args); } function computed(holder, key, args){ \"use strict\"; return holder[key](...args); } function optional(holder, args){ \"use strict\"; return holder?.method?.(...args); } function parenthesized(holder, args){ \"use strict\"; return (holder?.method)(...args); } function optionalEval(args){ \"use strict\"; return eval?.(...args); } function evalSpreadBarrier(args){ \"use strict\"; var local = 1; return eval(...args); } function evalFixedBarrier(){ \"use strict\"; var local = 1; return eval(\"local\"); } function* generated(fn, args){ \"use strict\"; yield 0; return fn(...args); } function* generatedEval(args){ \"use strict\"; yield 0; return eval(...args); } async function awaited(fn, args){ \"use strict\"; await 0; return fn(...args); } async function* asyncGenerated(fn, args){ \"use strict\"; yield 0; return fn(...args); } function sloppy(fn, args){ return fn(...args); }",
    );
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 13), program.program.len);

    for (program.program[0..6], 0..) |declaration, index| {
        const chunk = switch (try Compiler.admitPlainFunction(arena.allocator(), declaration.func_decl)) {
            .compiled => |compiled| compiled.chunk,
            .rejected => return error.TestUnexpectedResult,
        };
        const expected: bc.Op = if (index == 0 or index == 5) .tail_call_spread else .tail_call_with_this_spread;
        var saw_expected = false;
        for (chunk.code.items) |inst| if (inst.op == expected) {
            saw_expected = true;
        };
        try std.testing.expect(saw_expected);
    }

    // Activation-aware tail opcodes retain the retiring frame for direct eval;
    // fixed and spread forms therefore remain proper-tail-call eligible.
    for (program.program[6..8], 0..) |declaration, index| {
        const chunk = switch (try Compiler.admitPlainFunction(arena.allocator(), declaration.func_decl)) {
            .compiled => |compiled| compiled.chunk,
            .rejected => return error.TestUnexpectedResult,
        };
        const expected: bc.Op = if (index == 0) .tail_call_eval_activation_spread else .tail_call_eval_activation;
        var saw_expected = false;
        for (chunk.code.items) |instruction|
            saw_expected = saw_expected or instruction.op == expected;
        try std.testing.expect(saw_expected);
    }

    const generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[8].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const generated_eval = switch (try Compiler.admitGenerator(arena.allocator(), program.program[9].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const awaited = switch (try Compiler.admitAsync(arena.allocator(), program.program[10].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const async_generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[11].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var concise_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "var concise = async (fn, args) => fn(...args);",
    );
    const concise_program = try concise_parser.parseModule();
    const concise_node = concise_program.program[0].var_decl.init orelse return error.TestUnexpectedResult;
    if (concise_node.* != .function) return error.TestUnexpectedResult;
    try std.testing.expect(concise_node.function.is_strict and concise_node.function.is_expr_body);
    const concise = switch (try Compiler.admitAsync(arena.allocator(), concise_node.function, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    // ECMA-262 §15.10.1 IsInTailPosition, steps 4-7, excludes generator,
    // async-function, async-generator, and async concise bodies. Their return
    // wrappers keep ordinary spread operations even for a strict
    // return-position call.
    for ([_]*Chunk{ generated, awaited, async_generated, concise }) |chunk| {
        var saw_ordinary_spread = false;
        for (chunk.code.items) |inst| switch (inst.op) {
            .call_spread => saw_ordinary_spread = true,
            .tail_call_spread => return error.TestUnexpectedResult,
            else => {},
        };
        try std.testing.expect(saw_ordinary_spread);
    }

    var sync_concise_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "\"use strict\"; var concise = (fn, args) => fn(...args);",
    );
    const sync_concise_program = try sync_concise_parser.parseProgram();
    const sync_concise_node = sync_concise_program.program[1].var_decl.init orelse return error.TestUnexpectedResult;
    if (sync_concise_node.* != .function) return error.TestUnexpectedResult;
    try std.testing.expect(sync_concise_node.function.is_strict and sync_concise_node.function.is_expr_body);
    const sync_concise = switch (try Compiler.admitPlainFunction(arena.allocator(), sync_concise_node.function)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_concise_tail_spread = false;
    for (sync_concise.code.items) |instruction|
        saw_concise_tail_spread = saw_concise_tail_spread or instruction.op == .tail_call_spread;
    try std.testing.expect(saw_concise_tail_spread);

    var nested_concise_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "\"use strict\"; var recurse; recurse = (n) => n === 0 ? 1 : recurse(n - 1);",
    );
    const nested_concise_program = try nested_concise_parser.parseProgram();
    const nested_concise_chunk = switch (try Compiler.admitProgram(arena.allocator(), nested_concise_program)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), nested_concise_chunk.fns.items.len);
    const nested_concise = nested_concise_chunk.fns.items[0];
    try std.testing.expect(nested_concise.is_arrow and nested_concise.is_strict);
    var saw_nested_concise_tail = false;
    for (nested_concise.chunk.?.code.items) |instruction| switch (instruction.op) {
        .tail_call, .tail_call_with_this => saw_nested_concise_tail = true,
        else => {},
    };
    try std.testing.expect(saw_nested_concise_tail);

    var saw_eval_spread = false;
    for (generated_eval.code.items) |inst| switch (inst.op) {
        .call_eval_spread => saw_eval_spread = true,
        .tail_call_spread => return error.TestUnexpectedResult,
        else => {},
    };
    try std.testing.expect(saw_eval_spread);

    const sloppy = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[12].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_ordinary_spread = false;
    var saw_return = false;
    for (sloppy.code.items) |inst| switch (inst.op) {
        .call_spread => saw_ordinary_spread = true,
        .ret => saw_return = true,
        .tail_call_spread => return error.TestUnexpectedResult,
        else => {},
    };
    try std.testing.expect(saw_ordinary_spread and saw_return);
}

test "compiler lowers optional chains across bytecode tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function plain(holder, key, args){ var read = holder?.[key]?.value; var called = holder?.method?.(...args); return read ?? called; } function tail(holder){ \"use strict\"; return holder?.method?.(); } function tailSpread(holder, args){ \"use strict\"; return holder?.method?.(...args); } function* generated(holder){ return holder?.[yield \"key\"]?.(yield \"argument\")?.value; } async function awaited(holder){ return holder?.[await Promise.resolve(\"method\")]?.(await Promise.resolve(1))?.value; }",
    );
    const program = try parser.parseProgram();
    if (program.program.len != 5) return error.TestUnexpectedResult;

    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var nullish_exits: usize = 0;
    var receiver_spreads: usize = 0;
    for (plain.code.items) |inst| switch (inst.op) {
        .jump_if_nullish_peek => nullish_exits += 1,
        .call_with_this_spread => receiver_spreads += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 4), nullish_exits);
    try std.testing.expectEqual(@as(usize, 1), receiver_spreads);

    const tail = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[1].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_tail_call = false;
    var saw_short_return = false;
    for (tail.code.items) |inst| switch (inst.op) {
        .tail_call_with_this => saw_tail_call = true,
        .ret_undef => saw_short_return = true,
        else => {},
    };
    try std.testing.expect(saw_tail_call and saw_short_return);

    switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[2].func_decl)) {
        .compiled => |compiled| {
            var saw_tail_spread = false;
            var saw_optional_short_return = false;
            for (compiled.chunk.code.items) |inst| switch (inst.op) {
                .tail_call_with_this_spread => saw_tail_spread = true,
                .ret_undef => saw_optional_short_return = true,
                else => {},
            };
            try std.testing.expect(saw_tail_spread and saw_optional_short_return);
        },
        .rejected => return error.TestUnexpectedResult,
    }
    switch (try Compiler.admitGenerator(arena.allocator(), program.program[3].func_decl, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
    switch (try Compiler.admitAsync(arena.allocator(), program.program[4].func_decl, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }

    var program_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "var optionalProgram = optionalProgramHolder?.method?.(1)?.value;",
    );
    const optional_program = try program_parser.parseProgram();
    switch (try Compiler.admitProgram(arena.allocator(), optional_program)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler lowers owned for-in enumeration across bytecode tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function plain(object, holder){ var out = ''; for (var key in object) out += key; for (holder.key in object) break; for (const [first] in object) out += first; return out; } function* generated(object){ for (let key in object) yield key; } async function awaited(object){ var out = ''; for (const key in object) { await 0; out += key; } return out; }",
    );
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 3), program.program.len);

    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[1].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const awaited = switch (try Compiler.admitAsync(arena.allocator(), program.program[2].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    for ([_]*Chunk{ plain, generated, awaited }) |chunk| {
        var snapshots: usize = 0;
        var live_checks: usize = 0;
        for (chunk.code.items) |instruction| switch (instruction.op) {
            .enum_keys => snapshots += 1,
            .enum_next => live_checks += 1,
            else => {},
        };
        try std.testing.expect(snapshots > 0);
        try std.testing.expectEqual(snapshots, live_checks);
    }

    var program_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "var forInProgram = '', holder = {}; for (var key in forInProgramObject) forInProgram += key; for (const [first] in forInProgramObject) forInProgram += first; for (holder.key in forInProgramObject) break;",
    );
    const program_node = try program_parser.parseProgram();
    const program_chunk = switch (try Compiler.admitProgram(arena.allocator(), program_node)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_program_snapshot = false;
    var saw_program_live_check = false;
    for (program_chunk.code.items) |instruction| switch (instruction.op) {
        .enum_keys => saw_program_snapshot = true,
        .enum_next => saw_program_live_check = true,
        else => {},
    };
    try std.testing.expect(saw_program_snapshot and saw_program_live_check);
    try std.testing.expect(program_chunk.scratch_count > 0);
}

test "compiler lowers property deletion across bytecode tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function plain(holder, key){ var named = delete holder.value; var computed = delete holder[key]; var optional = delete holder?.[key]?.value; var terminated = delete (holder?.value).nested; var nonref = delete sideEffect(); return named && computed && optional && terminated && nonref; } function* generated(holder){ \"use strict\"; return delete holder?.[yield \"key\"]; } async function awaited(holder){ \"use strict\"; return delete holder?.[await getKey()]; } function binding(name){ return delete name; } class Derived extends Base { method(){ return delete super.value; } computed(){ return delete super[yieldKey()]; } }",
    );
    const program = try parser.parseProgram();
    if (program.program.len != 5) return error.TestUnexpectedResult;

    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var named_deletes: usize = 0;
    var computed_deletes: usize = 0;
    var optional_exits: usize = 0;
    for (plain.code.items) |inst| switch (inst.op) {
        .delete_prop => named_deletes += 1,
        .delete_index => computed_deletes += 1,
        .jump_if_nullish_peek => optional_exits += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 3), named_deletes);
    try std.testing.expectEqual(@as(usize, 1), computed_deletes);
    try std.testing.expect(optional_exits >= 2);

    const generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[1].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_generator_delete = false;
    for (generated.code.items) |inst| if (inst.op == .delete_index) {
        saw_generator_delete = true;
        try std.testing.expectEqual(@as(u32, 1), inst.a);
    };
    try std.testing.expect(saw_generator_delete);

    const awaited = switch (try Compiler.admitAsync(arena.allocator(), program.program[2].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_async_delete = false;
    for (awaited.code.items) |inst| if (inst.op == .delete_index) {
        saw_async_delete = true;
        try std.testing.expectEqual(@as(u32, 1), inst.a);
    };
    try std.testing.expect(saw_async_delete);

    const binding = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[3].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_local_false = false;
    for (binding.code.items) |inst| switch (inst.op) {
        .load_false => saw_local_false = true,
        .delete_name => return error.TestUnexpectedResult,
        else => {},
    };
    try std.testing.expect(saw_local_false);
    const declaration = program.program[4];
    if (declaration.* != .var_decl or declaration.var_decl.init == null)
        return error.TestUnexpectedResult;
    const class = declaration.var_decl.init.?;
    if (class.* != .class_expr or class.class_expr.members.len != 2)
        return error.TestUnexpectedResult;
    for (class.class_expr.members) |member| {
        const method = member.func orelse return error.TestUnexpectedResult;
        switch (try Compiler.admitPlainFunction(arena.allocator(), method.function)) {
            .compiled => |compiled| {
                var saw_super_delete = false;
                for (compiled.chunk.code.items) |inst| {
                    if (inst.op == .delete_super) saw_super_delete = true;
                }
                try std.testing.expect(saw_super_delete);
            },
            .rejected => return error.TestUnexpectedResult,
        }
    }

    var program_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "\"use strict\"; var deleteProgramHolder = { value: 1 }; var deleteProgramResult = delete deleteProgramHolder.value;",
    );
    const delete_program = try program_parser.parseProgram();
    switch (try Compiler.admitProgram(arena.allocator(), delete_program)) {
        .compiled => |chunk| {
            var saw_program_delete = false;
            for (chunk.code.items) |inst| if (inst.op == .delete_prop) {
                saw_program_delete = true;
                try std.testing.expectEqual(@as(u32, 1), inst.b);
            };
            try std.testing.expect(saw_program_delete);
        },
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler gives arguments owners precise frame slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function own(value){ \"use strict\"; return arguments[0] + arguments.length; } function outer(value){ \"use strict\"; var ownLength = arguments.length; var arrow = () => arguments[0]; function inner(other){ \"use strict\"; return arguments[0]; } return ownLength + arrow() + inner(value); } var holder = { method(value){ \"use strict\"; return arguments[0]; } }; function Constructor(value){ \"use strict\"; this.value = arguments[0]; } function sloppy(value){ value = arguments[0] + 1; arguments[0] = value + 1; return value + arguments[0]; } function legacyOnly(value){ return value + 1; } function sloppyOuter(value){ var arrow = () => { value = value + 1; return value + arguments[0]; }; return arrow(); } function parameterArguments(arguments){ arguments = arguments + 1; return arguments; } function evalOwner(){ \"use strict\"; return eval(\"arguments[0]\"); } function evalReference(){ \"use strict\"; return eval; }",
    );
    const program = try parser.parseProgram();
    const chunk = switch (try Compiler.admitProgram(arena.allocator(), program)) {
        .compiled => |compiled| compiled,
        .rejected => return error.TestUnexpectedResult,
    };

    const Helper = struct {
        fn named(owner: *Chunk, name: []const u8) ?*bc.FnTemplate {
            for (owner.fns.items) |template| if (std.mem.eql(u8, template.name, name)) return template;
            return null;
        }

        fn expectOwnArguments(template: *bc.FnTemplate) !u32 {
            const compiled = template.chunk orelse return error.TestUnexpectedResult;
            const slot = compiled.arguments_slot orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(compiled.param_count, slot);
            try std.testing.expect(slot < compiled.local_count);
            try std.testing.expectEqualStrings("arguments", compiled.debug_local_names[slot]);
            var saw_load = false;
            for (compiled.code.items) |instruction| {
                if (instruction.op == .load_local and instruction.a == slot) saw_load = true;
            }
            try std.testing.expect(saw_load);
            return slot;
        }
    };

    _ = try Helper.expectOwnArguments(Helper.named(chunk, "own") orelse return error.TestUnexpectedResult);
    _ = try Helper.expectOwnArguments(Helper.named(chunk, "method") orelse return error.TestUnexpectedResult);
    _ = try Helper.expectOwnArguments(Helper.named(chunk, "Constructor") orelse return error.TestUnexpectedResult);

    const outer_template = Helper.named(chunk, "outer") orelse return error.TestUnexpectedResult;
    const outer_slot = try Helper.expectOwnArguments(outer_template);
    const outer_chunk = outer_template.chunk.?;
    const inner_template = Helper.named(outer_chunk, "inner") orelse return error.TestUnexpectedResult;
    _ = try Helper.expectOwnArguments(inner_template);

    var arrow_template: ?*bc.FnTemplate = null;
    for (outer_chunk.fns.items) |template| if (template.is_arrow) {
        arrow_template = template;
        break;
    };
    const arrow_chunk = (arrow_template orelse return error.TestUnexpectedResult).chunk orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, null), arrow_chunk.arguments_slot);
    var saw_outer_arguments = false;
    for (arrow_chunk.code.items) |instruction| {
        if (instruction.op == .load_upval and instruction.a == 1 and instruction.b == outer_slot)
            saw_outer_arguments = true;
    }
    try std.testing.expect(saw_outer_arguments);

    const sloppy = Helper.named(chunk, "sloppy") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bc.FnTemplateAdmission.plain_compiled, sloppy.admission);
    const sloppy_chunk = sloppy.chunk orelse return error.TestUnexpectedResult;
    const sloppy_arguments_slot = sloppy_chunk.arguments_slot orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(sloppy_chunk.local_count, sloppy_chunk.mapped_parameter_indices.len);
    try std.testing.expectEqual(@as(u32, 0), sloppy_chunk.mapped_parameter_indices[0]);
    try std.testing.expectEqual(std.math.maxInt(u32), sloppy_chunk.mapped_parameter_indices[sloppy_arguments_slot]);
    var saw_mapped_load = false;
    var saw_mapped_store = false;
    for (sloppy_chunk.code.items) |instruction| switch (instruction.op) {
        .load_local_mapped => saw_mapped_load = true,
        .store_local_mapped => saw_mapped_store = true,
        else => {},
    };
    try std.testing.expect(saw_mapped_load and saw_mapped_store);

    // Annex B may materialize this function's arguments through
    // `legacyOnly.arguments` in a nested observer even though its own body does
    // not mention `arguments`. Retain the map metadata without making every
    // ordinary parameter access pay the eager mapped-object opcode cost.
    const legacy_only = Helper.named(chunk, "legacyOnly") orelse return error.TestUnexpectedResult;
    const legacy_only_chunk = legacy_only.chunk orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, null), legacy_only_chunk.arguments_slot);
    try std.testing.expectEqual(legacy_only_chunk.local_count, legacy_only_chunk.mapped_parameter_indices.len);
    try std.testing.expectEqual(@as(u32, 0), legacy_only_chunk.mapped_parameter_indices[0]);
    var saw_plain_parameter_load = false;
    for (legacy_only_chunk.code.items) |instruction| switch (instruction.op) {
        .load_local => saw_plain_parameter_load = saw_plain_parameter_load or instruction.a == 0,
        .load_local_mapped, .store_local_mapped => return error.TestUnexpectedResult,
        else => {},
    };
    try std.testing.expect(saw_plain_parameter_load);

    const sloppy_outer = Helper.named(chunk, "sloppyOuter") orelse return error.TestUnexpectedResult;
    const sloppy_outer_chunk = sloppy_outer.chunk orelse return error.TestUnexpectedResult;
    var sloppy_arrow: ?*bc.FnTemplate = null;
    for (sloppy_outer_chunk.fns.items) |template| if (template.is_arrow) {
        sloppy_arrow = template;
        break;
    };
    const sloppy_arrow_chunk = (sloppy_arrow orelse return error.TestUnexpectedResult).chunk orelse return error.TestUnexpectedResult;
    var saw_mapped_upvalue_load = false;
    var saw_mapped_upvalue_store = false;
    for (sloppy_arrow_chunk.code.items) |instruction| switch (instruction.op) {
        .load_upval_mapped => saw_mapped_upvalue_load = true,
        .store_upval_mapped => saw_mapped_upvalue_store = true,
        else => {},
    };
    try std.testing.expect(saw_mapped_upvalue_load and saw_mapped_upvalue_store);

    const parameter_arguments = Helper.named(chunk, "parameterArguments") orelse return error.TestUnexpectedResult;
    const parameter_arguments_chunk = parameter_arguments.chunk orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, null), parameter_arguments_chunk.arguments_slot);
    try std.testing.expectEqual(parameter_arguments_chunk.local_count, parameter_arguments_chunk.mapped_parameter_indices.len);
    try std.testing.expectEqual(@as(u32, 0), parameter_arguments_chunk.mapped_parameter_indices[0]);
    for (parameter_arguments_chunk.code.items) |instruction|
        if (instruction.op == .load_local_mapped or instruction.op == .store_local_mapped)
            return error.TestUnexpectedResult;

    const eval_owner = Helper.named(chunk, "evalOwner") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(bc.FnTemplateAdmission.plain_compiled, eval_owner.admission);
    try std.testing.expect(eval_owner.uses_direct_eval);
    try std.testing.expect(!eval_owner.uses_arguments);
    const eval_owner_chunk = eval_owner.chunk orelse return error.TestUnexpectedResult;
    const eval_arguments_slot = eval_owner_chunk.arguments_slot orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(eval_owner_chunk.param_count, eval_arguments_slot);
    try std.testing.expectEqualStrings("arguments", eval_owner_chunk.debug_local_names[eval_arguments_slot]);
    try std.testing.expectEqual(@as(usize, 1), eval_owner_chunk.direct_eval_plans.items.len);
    var saw_eval_activation = false;
    for (eval_owner_chunk.code.items) |instruction|
        saw_eval_activation = saw_eval_activation or instruction.op == .tail_call_eval_activation;
    try std.testing.expect(saw_eval_activation);

    const eval_reference = Helper.named(chunk, "evalReference") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!eval_reference.uses_direct_eval);
    try std.testing.expect(!eval_reference.uses_arguments);
    try std.testing.expectEqual(@as(?u32, null), eval_reference.chunk.?.arguments_slot);
}

test "compiler bounds identifier deletion before frame bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function* generated(name){ yield 0; return delete name; } async function awaited(name){ await 0; return delete name; } function outer(name, holder){ var nested; with (holder) { nested = function(){ return delete name; }; } return nested; } function deepOuter(name, first){ var middle; with (first) { middle = function(second){ var nested; with (second) { nested = function(){ return delete name; }; } return nested; }; } return middle; } delete missingGlobalName;",
    );
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 5), program.program.len);

    const generated = switch (try Compiler.admitGenerator(arena.allocator(), program.program[0].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const awaited = switch (try Compiler.admitAsync(arena.allocator(), program.program[1].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    for ([_]*Chunk{ generated, awaited }) |chunk| {
        var saw_full_delete = false;
        for (chunk.code.items) |inst| if (inst.op == .delete_name) {
            saw_full_delete = true;
            try std.testing.expectEqual(bc.delete_name_full_environment_depth, inst.b);
        };
        try std.testing.expect(saw_full_delete);
    }

    const outer = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[2].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), outer.fns.items.len);
    const nested = outer.fns.items[0].chunk orelse return error.TestUnexpectedResult;
    var saw_bounded_delete = false;
    for (nested.code.items) |inst| if (inst.op == .delete_name) {
        saw_bounded_delete = true;
        try std.testing.expectEqual(@as(u32, 1), inst.b);
    };
    try std.testing.expect(saw_bounded_delete);

    const deep_outer = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[3].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), deep_outer.fns.items.len);
    const middle = deep_outer.fns.items[0].chunk orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), middle.fns.items.len);
    const deep_nested = middle.fns.items[0].chunk orelse return error.TestUnexpectedResult;
    var saw_deep_bounded_delete = false;
    for (deep_nested.code.items) |inst| if (inst.op == .delete_name) {
        saw_deep_bounded_delete = true;
        try std.testing.expectEqual(@as(u32, 2), inst.b);
    };
    try std.testing.expect(saw_deep_bounded_delete);

    const compiled_program = switch (try Compiler.admitProgram(arena.allocator(), program)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_program_delete = false;
    for (compiled_program.code.items) |inst| if (inst.op == .delete_name) {
        saw_program_delete = true;
        try std.testing.expectEqual(bc.delete_name_full_environment_depth, inst.b);
    };
    try std.testing.expect(saw_program_delete);

    var arguments_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function plainArguments(){ return delete arguments; }",
    );
    const arguments_program = try arguments_parser.parseProgram();
    switch (try Compiler.admitPlainFunction(arena.allocator(), arguments_program.program[0].func_decl)) {
        .compiled => |compiled| {
            var saw_local_false = false;
            for (compiled.chunk.code.items) |inst| switch (inst.op) {
                .load_false => saw_local_false = true,
                .delete_name => return error.TestUnexpectedResult,
                else => {},
            };
            try std.testing.expect(saw_local_false);
        },
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler lowers with identifier references without perturbing direct slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function direct(fn, value){ var local = value; local = local + 1; local += 2; local &&= 3; local++; var called = fn(); return local + called; } function dynamic(fn, object){ var local = 1, result; with (object) { result = local + fn(); local += 1; local ||= 2; local++; } return result + local; } function outer(object){ var local = 1, nested; with (object) { nested = function(){ return local; }; } return nested; }",
    );
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 3), program.program.len);

    const direct = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), direct.binding_reference_plans.items.len);
    for (direct.code.items) |instruction| switch (instruction.op) {
        .resolve_binding_ref, .load_binding_ref, .clear_binding_ref, .store_binding_ref => return error.TestUnexpectedResult,
        else => {},
    };

    const dynamic = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[1].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expect(dynamic.binding_reference_plans.items.len > 0);
    var saw_resolve = false;
    var saw_load = false;
    var saw_clear = false;
    var saw_store = false;
    var saw_call_with_this = false;
    for (dynamic.code.items) |instruction| switch (instruction.op) {
        .resolve_binding_ref => saw_resolve = true,
        .load_binding_ref => saw_load = true,
        .clear_binding_ref => saw_clear = true,
        .store_binding_ref => saw_store = true,
        .call_with_this => saw_call_with_this = true,
        else => {},
    };
    try std.testing.expect(saw_resolve);
    try std.testing.expect(saw_load);
    try std.testing.expect(saw_clear);
    try std.testing.expect(saw_store);
    try std.testing.expect(saw_call_with_this);

    const outer = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[2].func_decl)) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const nested = outer.fns.items[0].chunk orelse return error.TestUnexpectedResult;
    try std.testing.expect(nested.binding_reference_plans.items.len > 0);
    for (nested.binding_reference_plans.items) |plan|
        try std.testing.expectEqual(@as(u32, 1), plan.environment_depth);
}

test "compiler lowers import.meta across module function tiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "export function plain(){ return import.meta; } export function* generated(){ yield import.meta; return import.meta; } export async function awaited(){ await 0; return import.meta; }",
    );
    const program = try parser.parseModule();
    try std.testing.expectEqual(@as(usize, 3), program.program.len);

    const functions = try arena.allocator().alloc(*const ast.FunctionNode, program.program.len);
    for (program.program, functions) |item, *function| {
        if (item.* != .export_decl) return error.TestUnexpectedResult;
        const declaration = item.export_decl.declaration orelse return error.TestUnexpectedResult;
        if (declaration.* != .func_decl) return error.TestUnexpectedResult;
        function.* = declaration.func_decl;
    }

    const plain = switch (try Compiler.admitPlainFunction(arena.allocator(), functions[0])) {
        .compiled => |compiled| compiled.chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const generated = switch (try Compiler.admitGenerator(arena.allocator(), functions[1], true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    const awaited = switch (try Compiler.admitAsync(arena.allocator(), functions[2], true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };

    for ([_]*Chunk{ plain, generated, awaited }) |chunk| {
        var import_meta_loads: usize = 0;
        for (chunk.code.items) |instruction|
            if (instruction.op == .load_import_meta) {
                import_meta_loads += 1;
            };
        try std.testing.expect(import_meta_loads > 0);
    }
}

test "compiler lowers plain-function destructuring assignments without bind_pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function assign(source, holder){ let first, nested, tail, result; result = ([first, { value: nested = 3, ...holder.rest }, ...tail] = source); return result === source ? first + nested + tail.length : -1; }",
    );
    const program = try parser.parseProgram();
    const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |result| result,
        .rejected => return error.TestUnexpectedResult,
    };

    var saw_iterator = false;
    var saw_object_rest = false;
    var saw_frame_store = false;
    for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
        .bind_pattern => return error.TestUnexpectedResult,
        .iter_of_record => saw_iterator = true,
        .object_rest => saw_object_rest = true,
        .store_local, .store_local_lexical => saw_frame_store = true,
        else => {},
    };
    try std.testing.expect(saw_iterator);
    try std.testing.expect(saw_object_rest);
    try std.testing.expect(saw_frame_store);

    var closure_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function outer(source){ let captured; function assign(){ ([captured, globalTarget] = source); } return assign; }",
    );
    const closure_program = try closure_parser.parseProgram();
    const closure_compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), closure_program.program[0].func_decl)) {
        .compiled => |result| result,
        .rejected => return error.TestUnexpectedResult,
    };
    var saw_upvalue_store = false;
    var saw_global_store = false;
    for (closure_compiled.chunk.fns.items) |template| if (template.chunk) |chunk| {
        for (chunk.code.items) |instruction| switch (instruction.op) {
            .bind_pattern => return error.TestUnexpectedResult,
            .store_upval, .store_upval_lexical => saw_upvalue_store = true,
            .store_var, .store_binding_ref => saw_global_store = true,
            else => {},
        };
    };
    try std.testing.expect(saw_upvalue_store);
    try std.testing.expect(saw_global_store);

    var with_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function assign(source, object){ with (object) { ([value] = source); } }",
    );
    const with_program = try with_parser.parseProgram();
    switch (try Compiler.admitPlainFunction(arena.allocator(), with_program.program[0].func_decl)) {
        .compiled => |result| {
            try std.testing.expect(result.chunk.binding_reference_plans.items.len > 0);
            var saw_resolve = false;
            var saw_store = false;
            for (result.chunk.code.items) |instruction| switch (instruction.op) {
                .resolve_binding_ref => saw_resolve = true,
                .store_binding_ref => saw_store = true,
                .bind_pattern => return error.TestUnexpectedResult,
                else => {},
            };
            try std.testing.expect(saw_resolve and saw_store);
        },
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler lowers plain-function destructuring declarations without bind_pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function declare(source){ var [first, { value: nested = 3, ...rest }, ...tail] = source; { let { extra: lexical = fixed } = rest; const [fixed] = tail; return first + nested + lexical + fixed; } }",
    );
    const program = try parser.parseProgram();
    const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |result| result,
        .rejected => return error.TestUnexpectedResult,
    };

    var saw_iterator = false;
    var saw_object_rest = false;
    var saw_frame_store = false;
    var saw_lexical_init = false;
    for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
        .bind_pattern => return error.TestUnexpectedResult,
        .iter_of_record => saw_iterator = true,
        .object_rest => saw_object_rest = true,
        .store_local, .store_local_lexical, .store_local_mapped => saw_frame_store = true,
        .init_local_lexical => saw_lexical_init = true,
        else => {},
    };
    try std.testing.expect(saw_iterator);
    try std.testing.expect(saw_object_rest);
    try std.testing.expect(saw_frame_store);
    try std.testing.expect(saw_lexical_init);

    var loop_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function loop(values){ for (var [first, second] of values) {} return first + second; }",
    );
    const loop_program = try loop_parser.parseProgram();
    const loop_compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), loop_program.program[0].func_decl)) {
        .compiled => |result| result,
        .rejected => return error.TestUnexpectedResult,
    };
    try std.testing.expect(loop_compiled.local_count >= 3);
    for (loop_compiled.chunk.code.items) |instruction|
        if (instruction.op == .bind_pattern) return error.TestUnexpectedResult;

    var with_parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function declare(source, object){ with (object) { var [value] = source; } }",
    );
    const with_program = try with_parser.parseProgram();
    switch (try Compiler.admitPlainFunction(arena.allocator(), with_program.program[0].func_decl)) {
        .compiled => |result| {
            try std.testing.expect(result.chunk.binding_reference_plans.items.len > 0);
            var saw_resolve = false;
            var saw_store = false;
            for (result.chunk.code.items) |instruction| switch (instruction.op) {
                .resolve_binding_ref => saw_resolve = true,
                .store_binding_ref => saw_store = true,
                .bind_pattern => return error.TestUnexpectedResult,
                else => {},
            };
            try std.testing.expect(saw_resolve and saw_store);
        },
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler keeps for-of protocol state in activation-owned slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try @import("parser.zig").Parser.init(
        arena.allocator(),
        "function consume(values){ let total=0; for (const value of values) total += value; return total; }",
    );
    const program = try parser.parseProgram();
    const compiled = switch (try Compiler.admitPlainFunction(arena.allocator(), program.program[0].func_decl)) {
        .compiled => |code| code,
        .rejected => return error.TestUnexpectedResult,
    };

    var saw_iterator = false;
    var local_loads: usize = 0;
    var local_stores: usize = 0;
    for (compiled.chunk.code.items) |instruction| switch (instruction.op) {
        .iter_of_record => saw_iterator = true,
        .load_local, .load_local_lexical => local_loads += 1,
        .store_local, .store_local_lexical => local_stores += 1,
        .load_var, .store_var, .def_var, .def_lex => {
            const name = compiled.chunk.names.items[instruction.a];
            try std.testing.expect(!std.mem.startsWith(u8, name, "\x00ys"));
        },
        else => {},
    };
    try std.testing.expect(saw_iterator);
    try std.testing.expect(local_loads > 0 and local_stores > 0);
    // parameter + total + loop binding + iterator/next/result/close state.
    try std.testing.expect(compiled.chunk.local_count >= 7);
}

test "compiler reports stable program admission reasons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var invalid_parser = try @import("parser.zig").Parser.init(arena.allocator(), "1;");
    const invalid_program = try invalid_parser.parseProgram();
    switch (try Compiler.admitProgram(arena.allocator(), invalid_program.program[0])) {
        .compiled => return error.TestUnexpectedResult,
        .rejected => |reason| try std.testing.expectEqual(Compiler.ProgramRejection.invalid_root, reason),
    }

    // Member references at top level lower through #706 activation-local
    // scratch: every admitted program using them must declare scratch slots
    // and move temporaries through the dedicated opcodes.
    const scratch_sources = [_][]const u8{
        "var holder = { value: 1 }; holder.value += 1;",
        "var holder = {}; holder.value++;",
        "var holder = { key: 2 }; holder[holder.key] ??= 3;",
        "for (const value of [1, 2]) { value; }",
    };
    for (scratch_sources) |source| {
        var scratch_parser = try @import("parser.zig").Parser.init(arena.allocator(), source);
        const scratch_program = try scratch_parser.parseProgram();
        const chunk = switch (try Compiler.admitProgram(arena.allocator(), scratch_program)) {
            .compiled => |compiled| compiled,
            .rejected => return error.TestUnexpectedResult,
        };
        try std.testing.expect(chunk.scratch_count > 0);
        var stores: usize = 0;
        var loads: usize = 0;
        for (chunk.code.items) |instruction| switch (instruction.op) {
            .scratch_store => stores += 1,
            .scratch_load => loads += 1,
            else => {},
        };
        try std.testing.expect(stores > 0 and loads > 0);
    }

    // Explicit disposal is admitted only with both registration and
    // completion-preserving cleanup in the published bytecode.
    var disposal_parser = try @import("parser.zig").Parser.init(arena.allocator(), "for (using x of []) break;");
    const disposal_program = try disposal_parser.parseProgram();
    const disposal_chunk = switch (try Compiler.admitProgram(arena.allocator(), disposal_program)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var registers_disposable = false;
    var disposes_completion = false;
    for (disposal_chunk.code.items) |instruction| switch (instruction.op) {
        .register_disposable => registers_disposable = true,
        .dispose_scope_completion => disposes_completion = true,
        else => {},
    };
    try std.testing.expect(registers_disposable and disposes_completion);

    var compiled_parser = try @import("parser.zig").Parser.init(arena.allocator(), "null ?? 1;");
    const compiled_program = try compiled_parser.parseProgram();
    switch (try Compiler.admitProgram(arena.allocator(), compiled_program)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler reports stable generator admission reasons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var invalid_parser = try @import("parser.zig").Parser.init(arena.allocator(), "function* invalid(){}");
    const invalid_program = try invalid_parser.parseProgram();
    const invalid = invalid_program.program[0].func_decl;
    invalid.is_expr_body = true;
    switch (try Compiler.admitGenerator(arena.allocator(), invalid, true)) {
        .compiled => return error.TestUnexpectedResult,
        .rejected => |reason| try std.testing.expectEqual(Compiler.GeneratorRejection.expression_body, reason),
    }

    var disposal_parser = try @import("parser.zig").Parser.init(arena.allocator(), "function* disposal(){ for (using x of []) break; }");
    const disposal_program = try disposal_parser.parseProgram();
    const disposal_chunk = switch (try Compiler.admitGenerator(arena.allocator(), disposal_program.program[0].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var registers_disposable = false;
    var disposes_completion = false;
    for (disposal_chunk.code.items) |instruction| switch (instruction.op) {
        .register_disposable => registers_disposable = true,
        .dispose_scope_completion => disposes_completion = true,
        else => {},
    };
    try std.testing.expect(registers_disposable and disposes_completion);

    var compiled_parser = try @import("parser.zig").Parser.init(arena.allocator(), "function* compiled(){ var holder = { value: 1 }; return holder[yield \"key\"]++; }");
    const compiled_program = try compiled_parser.parseProgram();
    switch (try Compiler.admitGenerator(arena.allocator(), compiled_program.program[0].func_decl, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "compiler reports stable async admission reasons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var generator_parser = try @import("parser.zig").Parser.init(arena.allocator(), "async function* invalid(){}");
    const generator_program = try generator_parser.parseProgram();
    switch (try Compiler.admitAsync(arena.allocator(), generator_program.program[0].func_decl, true)) {
        .compiled => return error.TestUnexpectedResult,
        .rejected => |reason| try std.testing.expectEqual(Compiler.AsyncRejection.async_generator, reason),
    }

    var disposal_parser = try @import("parser.zig").Parser.init(arena.allocator(), "async function disposal(){ for (using x of []) break; }");
    const disposal_program = try disposal_parser.parseProgram();
    const disposal_chunk = switch (try Compiler.admitAsync(arena.allocator(), disposal_program.program[0].func_decl, true)) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    var registers_disposable = false;
    var disposes_completion = false;
    for (disposal_chunk.code.items) |instruction| switch (instruction.op) {
        .register_disposable => registers_disposable = true,
        .dispose_scope_completion => disposes_completion = true,
        else => {},
    };
    try std.testing.expect(registers_disposable and disposes_completion);

    var compiled_parser = try @import("parser.zig").Parser.init(arena.allocator(), "async function compiled(){ var holder = { value: 1 }; return ++holder[await Promise.resolve(\"value\")]; }");
    const compiled_program = try compiled_parser.parseProgram();
    switch (try Compiler.admitAsync(arena.allocator(), compiled_program.program[0].func_decl, true)) {
        .compiled => |chunk| try std.testing.expect(chunk.code.items.len != 0),
        .rejected => return error.TestUnexpectedResult,
    }
}

test "program loops keep unobservable block bindings in scratch slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { source: []const u8, scratch: bool }{
        .{ .source = "var r = 0; for (let i = 0; i < 3; i++) { const d = i; r += d; }", .scratch = true },
        .{ .source = "var w = 0; while (w < 3) { let step = 1; w += step; }", .scratch = true },
        .{ .source = "var c; try { throw 1; } catch (e) { c = e; }", .scratch = true },
        // A closure, direct eval, `with`, an early read, a written const or a
        // nested redeclaration keeps the Environment Record.
        .{ .source = "var f = []; for (let i = 0; i < 3; i++) f.push(() => i);", .scratch = false },
        .{ .source = "for (let i = 0; i < 3; i++) eval('i');", .scratch = false },
        .{ .source = "for (let i = 0; i < 3; i++) with ({}) i;", .scratch = false },
        .{ .source = "{ x; let x = 1; }", .scratch = false },
        .{ .source = "for (const c = 0; c < 1; c++) {}", .scratch = false },
        .{ .source = "for (let i = 0; i < 3; i++) { let i = 2; }", .scratch = false },
        .{ .source = "for (let i = 0, j = i; i < 3; i++) {}", .scratch = false },
    };
    for (cases) |case| {
        var parser = try @import("parser.zig").Parser.init(arena.allocator(), case.source);
        const program = try parser.parseProgram();
        const chunk = switch (try Compiler.admitProgram(arena.allocator(), program)) {
            .compiled => |compiled| compiled,
            .rejected => return error.TestUnexpectedResult,
        };
        var scratch_stores: usize = 0;
        var environments: usize = 0;
        for (chunk.code.items) |instruction| switch (instruction.op) {
            .scratch_store => scratch_stores += 1,
            .enter_block => environments += 1,
            else => {},
        };
        std.testing.expectEqual(case.scratch, scratch_stores != 0 and environments == 0) catch |err| {
            std.debug.print("source: {s}\n", .{case.source});
            return err;
        };
    }
}

fn compileDeferredBodies(chunk: *Chunk) !void {
    for (chunk.fns.items) |template| {
        if (LazyFunction.of(template)) |lazy|
            _ = (try lazy.ensureCompiled(template)) orelse return error.TestUnexpectedResult;
        if (template.chunk) |nested| try compileDeferredBodies(nested);
    }
}

test "deferred function bodies compile to the chunks an eager compile emits" {
    const sources = [_][]const u8{
        \\let shared = 1;
        \\var later;
        \\function outer(a, b = a + 1, ...rest) {
        \\  var hoisted = a;
        \\  let blockOuter = 2;
        \\  {
        \\    let inner = 3;
        \\    const fixed = 4;
        \\    function annex() { return inner + fixed + hoisted; }
        \\    var arrow = (x) => x + inner + blockOuter + arguments.length + this;
        \\    for (let i = 0; i < 3; i++) rest.push(() => i + inner);
        \\    try { throw 1; } catch (e) { var fromCatch = () => e + inner; }
        \\    later = function named() { return named && laterBlock; };
        \\  }
        \\  let laterBlock = 5;
        \\  class Box { method() { return blockOuter + shared; } }
        \\  label: for (const k of [1]) { if (k) break label; }
        \\  return [annex, arrow, later, fromCatch, Box, function deep() { return function deeper(q) { return q + hoisted + laterBlock; }; }];
        \\}
        \\const top = (p) => ({ p, q: shared });
        \\function sloppyMapped(a) { function inner() { return arguments[0] + a; } a = 2; return inner(); }
        ,
        \\"use strict";
        \\function counter() {
        \\  let count = 0;
        \\  const step = () => count++;
        \\  { let count = 10; var shadow = () => count; }
        \\  switch (count) { case 0: { let c = 1; var inCase = () => c + count; } }
        \\  return { step, shadow, inCase, get value() { return count; } };
        \\}
        \\(function iife(x) { return function () { return x; }; })(1);
        ,
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var eager_parser = try @import("parser.zig").Parser.init(allocator, source);
        const eager = try Compiler.compileProgram(allocator, try eager_parser.parseProgram());
        var lazy_parser = try @import("parser.zig").Parser.init(allocator, source);
        const deferred = switch (try Compiler.admitProgramLazy(allocator, try lazy_parser.parseProgram())) {
            .compiled => |chunk| chunk,
            .rejected => return error.TestUnexpectedResult,
        };
        var pending: usize = 0;
        for (deferred.fns.items) |template| pending += @intFromBool(template.lazy != null and template.chunk == null);
        try std.testing.expect(pending != 0);
        try compileDeferredBodies(deferred);
        try expectChunkLayoutEqual(eager, deferred);
    }
}

test "functions compiled by themselves defer the ones inside them to the same chunks" {
    const sources = [_][]const u8{
        \\function owner(a, { b } = {}, ...rest) {
        \\  let count = a;
        \\  const step = (by = 1) => (count += by) + arguments.length;
        \\  function named(n) { return n ? named(n - 1) : () => count + b; }
        \\  { let count = 10; rest.push(() => count); }
        \\  class Box { value = () => count; static make() { return () => new Box(); } get deep() { return () => this.value; } }
        \\  async function later() { const own = () => count; await own(); return () => own; }
        \\  return { step, named, rest, Box, later, *items() { yield () => count; } };
        \\}
        ,
        \\async function owner(a, b = () => a) {
        \\  const own = (x) => x + a;
        \\  for (const item of [1, 2]) { let kept = item; await own(item); var last = () => kept + item; }
        \\  try { await b(); } catch (e) { last = function named() { return [named, e, own]; }; }
        \\  function hoisted() { return () => last; }
        \\  return [hoisted, last, class { m() { return () => own; } }];
        \\}
        ,
        \\function* owner(a) {
        \\  let sent = a;
        \\  const read = () => sent;
        \\  while (sent) { let now = sent; sent = yield () => now + read(); }
        \\  return function () { return () => sent; };
        \\}
        ,
        \\async function* owner(a) { for await (const x of a) yield () => x; return (() => () => a)(); }
        ,
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var parser = try @import("parser.zig").Parser.init(allocator, source);
        const fnode = (try parser.parseProgram()).program[0].func_decl;
        var chunks: [2]*Chunk = undefined;
        for (&chunks, [_]bool{ false, true }) |*chunk, lazy| {
            chunk.* = if (fnode.is_generator)
                (if (lazy) try Compiler.admitGeneratorLazy(allocator, fnode, true) else try Compiler.admitGenerator(allocator, fnode, true)).compiled
            else if (fnode.is_async)
                (if (lazy) try Compiler.admitAsyncLazy(allocator, fnode, true) else try Compiler.admitAsync(allocator, fnode, true)).compiled
            else
                (if (lazy) try Compiler.admitPlainFunctionLazy(allocator, fnode) else try Compiler.admitPlainFunction(allocator, fnode)).compiled.chunk;
        }
        const eager, const deferred = chunks;
        try std.testing.expect(deferred.fns.items.len != 0);
        for (eager.fns.items, deferred.fns.items) |compiled, pending| {
            try std.testing.expect(compiled.lazy == null and compiled.chunk != null);
            try std.testing.expect(pending.lazy != null and pending.chunk == null);
        }
        try compileDeferredBodies(deferred);
        try expectChunkLayoutEqual(eager, deferred);
    }
}

test "named function expression self-name shadows outer bindings in eager and deferred compilation" {
    const source =
        \\"use strict";
        \\function outer() {
        \\  const W = 123;
        \\  return (function W() {
        \\    const self = W;
        \\    const nested = () => W;
        \\    return [self, nested];
        \\  });
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var eager_parser = try @import("parser.zig").Parser.init(allocator, source);
    const eager = try Compiler.compileProgram(allocator, try eager_parser.parseProgram());
    var lazy_parser = try @import("parser.zig").Parser.init(allocator, source);
    const deferred = switch (try Compiler.admitProgramLazy(allocator, try lazy_parser.parseProgram())) {
        .compiled => |chunk| chunk,
        .rejected => return error.TestUnexpectedResult,
    };
    try compileDeferredBodies(deferred);
    try expectChunkLayoutEqual(eager, deferred);

    // Outer -> NFE `W` -> arrow `nested`: neither NFE nor arrow may resolve `W`
    // as an upvalue to outer's `const W`.
    const outer_chunk = eager.fns.items[0].chunk.?;
    const nfe_chunk = outer_chunk.fns.items[0].chunk.?;
    const arrow_chunk = nfe_chunk.fns.items[0].chunk.?;
    for ([_]*const Chunk{ nfe_chunk, arrow_chunk }) |chunk| {
        var saw_load_var = false;
        for (chunk.code.items) |inst| {
            try std.testing.expect(inst.op != .load_upval and inst.op != .load_upval_lexical);
            if (inst.op == .load_var) saw_load_var = true;
        }
        try std.testing.expect(saw_load_var);
    }
}

