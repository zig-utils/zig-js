const std = @import("std");

pub const UnaryOp = enum { neg, pos, not, typeof, bit_not, void_op, to_string };

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    lt,
    le,
    gt,
    ge,
    eq,
    neq,
    eq_strict,
    neq_strict,
    instanceof,
    in_op,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    ushr,
};

pub const LogicalOp = enum { @"and", @"or", nullish };

pub const DeclKind = enum { @"var", let, @"const" };

/// Shared shape for function declarations, function expressions, and arrow
/// functions. `is_expr_body` is true for concise arrow bodies (`x => x + 1`),
/// where `body` is an expression rather than a block.
/// A function parameter: a name, an optional default value (`a = 1`), and a
/// rest flag (`...rest`, which must be the last parameter).
pub const Param = struct {
    name: []const u8,
    default: ?*Node = null,
    is_rest: bool = false,
    /// A destructuring pattern parameter (`function f({a}, [b])`); when set,
    /// `name` is empty and the argument is bound against this pattern.
    pattern: ?*Node = null,
};

/// One property in an object destructuring pattern: `{ key: target = default }`.
/// `key_expr` non-null means a computed key. `target` is an identifier or a
/// nested pattern.
pub const ObjPatProp = struct {
    key: []const u8 = "",
    key_expr: ?*Node = null,
    target: *Node,
    default: ?*Node = null,
    target_parenthesized: bool = false,
};

/// One element in an array destructuring pattern: `target = default` (null
/// `target` is an elision / hole).
pub const ArrPatElem = struct {
    target: ?*Node = null,
    default: ?*Node = null,
    target_parenthesized: bool = false,
};

/// Run-time state the engine attaches to a syntax node. It is not syntax: a
/// copy of the node starts empty (`deepCopyFunction` resets it) and the script
/// cache neither stores nor restores it. The owner defines the encoding; every
/// access is atomic because one tree is shared by all threads of a realm.
pub const RuntimeSlot = struct {
    raw: std.atomic.Value(usize) = .init(0),

    pub fn load(self: *const RuntimeSlot) usize {
        return self.raw.load(.acquire);
    }

    /// Replace `expected` with `replacement`; false when another writer got
    /// there first, in which case the slot is left as that writer set it.
    pub fn replace(self: *const RuntimeSlot, expected: usize, replacement: usize) bool {
        return @constCast(&self.raw).cmpxchgStrong(expected, replacement, .acq_rel, .acquire) == null;
    }
};

/// A function's body: its parsed tree, or the bytes a script cache entry holds
/// for it (`UnreadBody`). Most functions of a large script are never called in
/// one process, so a cached script's bodies become trees at their first use.
///
/// Nothing but `node` and `parsed` hands out a tree, so code that walks bodies
/// cannot mistake an unread one for an empty one. A walk that only needs the
/// names a nested body mentions asks `unread` for its `BodyNames` instead of
/// reading it. Structural walks (`@typeInfo` over a payload) must name this
/// type: its one field is an integer.
pub const FunctionBody = struct {
    /// A `*Node`, or a `*UnreadBody` with the low bit set. One function's
    /// value never changes, so it also identifies the body.
    bits: usize,

    pub const Error = error{ OutOfMemory, StackExhausted };
    const unread_tag: usize = 1;

    pub fn of(tree: *Node) FunctionBody {
        return .{ .bits = @intFromPtr(tree) };
    }

    pub fn deferred(record: *UnreadBody) FunctionBody {
        return .{ .bits = @intFromPtr(record) | unread_tag };
    }

    /// The record of a body no one has read yet, else null.
    pub fn unread(self: FunctionBody) ?*UnreadBody {
        if (self.bits & unread_tag == 0) return null;
        const record: *UnreadBody = @ptrFromInt(self.bits & ~unread_tag);
        return if (record.tree.load(.acquire) == null) record else null;
    }

    /// The tree, built now if this is its first use. Safe on several threads
    /// at once: all of them get the same tree.
    pub fn node(self: FunctionBody) Error!*Node {
        if (self.bits & unread_tag == 0) return @ptrFromInt(self.bits);
        const record: *UnreadBody = @ptrFromInt(self.bits & ~unread_tag);
        return record.tree.load(.acquire) orelse record.read(record);
    }

    /// The tree of a body known to have one: fresh from the parser, or read
    /// before by the same caller.
    pub fn parsed(self: FunctionBody) *Node {
        if (self.bits & unread_tag == 0) return @ptrFromInt(self.bits);
        const record: *UnreadBody = @ptrFromInt(self.bits & ~unread_tag);
        return record.tree.load(.acquire).?;
    }

    pub fn same(self: FunctionBody, other: FunctionBody) bool {
        return self.bits == other.bits;
    }
};

/// A body whose tree does not exist yet. Embedded in the record of whoever can
/// build the tree (`script_cache`, or a class evaluation's private copy).
pub const UnreadBody = struct {
    tree: std.atomic.Value(?*Node) = .init(null),
    /// Builds the tree and publishes it in `tree`; returns the published one.
    read: *const fn (*UnreadBody) FunctionBody.Error!*Node,
    names: BodyNames,
};

/// What walks over an enclosing function ask about a nested body, recorded
/// when the script was parsed. Nested functions and classes are included.
pub const BodyNames = struct {
    source: []const u8,
    /// The encoded names, checked by whoever made this record: every
    /// `identifier` node's name once, in first-occurrence order, then the names
    /// of variables, functions and classes no `identifier` node mentions.
    encoded: []const u8,
    referenced: u32,
    declared: u32,
    /// A non-optional call whose callee is the identifier `eval`.
    calls_eval: bool,
    has_debugger: bool,
    has_with: bool,

    pub const Iterator = struct {
        names: *const BodyNames,
        pos: usize = 0,
        left: u32,

        pub fn next(self: *Iterator) ?[]const u8 {
            if (self.left == 0) return null;
            self.left -= 1;
            return readName(self.names.source, self.names.encoded, &self.pos).?;
        }
    };

    pub fn identifiers(self: *const BodyNames) Iterator {
        return .{ .names = self, .left = self.referenced };
    }

    /// `identifiers` and then the names that are only declared.
    pub fn all(self: *const BodyNames) Iterator {
        return .{ .names = self, .left = self.referenced + self.declared };
    }

    pub fn mentions(self: *const BodyNames, name: []const u8) bool {
        var it = self.all();
        while (it.next()) |found| if (std.mem.eql(u8, found, name)) return true;
        return false;
    }

    /// One name: `len * 2`, then its offset in the source; or `len * 2 + 1`,
    /// then its bytes (a name spelled with escapes). Null when out of bounds.
    pub fn readName(source: []const u8, bytes: []const u8, pos: *usize) ?[]const u8 {
        const head = readNumber(bytes, pos) orelse return null;
        const len = head >> 1;
        if (head & 1 == 0) {
            const offset = readNumber(bytes, pos) orelse return null;
            if (offset > source.len or len > source.len - offset) return null;
            return source[offset..][0..len];
        }
        if (len > bytes.len - pos.*) return null;
        defer pos.* += len;
        return bytes[pos.*..][0..len];
    }

    pub fn readNumber(bytes: []const u8, pos: *usize) ?usize {
        var result: usize = 0;
        var shift: u6 = 0;
        while (pos.* < bytes.len) {
            const next = bytes[pos.*];
            pos.* += 1;
            result |= @as(usize, next & 0x7f) << shift;
            if (next & 0x80 == 0) return result;
            if (shift >= 49) return null;
            shift += 7;
        }
        return null;
    }
};

pub const FunctionNode = struct {
    name: []const u8 = "",
    params: []const Param,
    body: FunctionBody,
    /// Exact source text of the function definition (first token through its
    /// closing `}` / concise-body expression), for `Function.prototype.toString`.
    /// Empty when not captured (toString then falls back to native syntax).
    source: []const u8 = "",
    is_expr_body: bool = false,
    /// Whether the (non-arrow) function references its `arguments` object.
    /// Nested ordinary functions start fresh state and arrows inherit the active
    /// owner. When false, and no direct eval is present, the tree-walker skips
    /// materializing the arguments exotic object on each call. Defaults true so
    /// source-less synthetic nodes preserve the conservative runtime contract.
    uses_arguments: bool = true,
    /// Whether this ordinary function scope contains a syntactic direct-eval
    /// call, including one in a nested arrow. Direct eval may resolve
    /// `arguments` without an explicit IdentifierReference in the parsed body,
    /// but remains distinct because slot-backed locals require an exact dynamic
    /// environment bridge before the function can enter the VM.
    uses_direct_eval: bool = false,
    /// Whether the direct-eval use occurs while evaluating a formal parameter
    /// initializer, including inside a nested arrow. Non-simple parameters have
    /// a distinct ParameterEnvironment and body VariableEnvironment, so VM
    /// admission must retain this phase boundary rather than infer it from text.
    uses_direct_eval_in_parameters: bool = false,
    /// Whether the direct-eval use occurs in the function body, including
    /// inside a nested arrow. A function with parameter expressions can use
    /// direct eval in both phases; each phase has a distinct declaration target.
    uses_direct_eval_in_body: bool = false,
    /// Arrow functions don't get their own `arguments` (or `this`).
    is_arrow: bool = false,
    /// Explicit named function expressions have an internal immutable self-name
    /// binding. Method definitions and NamedEvaluation only set Function.name.
    has_name_binding: bool = false,
    /// Parsed from direct `export default function ...` syntax. Although it is
    /// stored as a function node that may be anonymous, modules instantiate it
    /// like a hoistable FunctionDeclaration, unlike `export default (function(){})`.
    is_default_export_decl: bool = false,
    /// `function*` / `*method()` — calling it returns a generator object whose
    /// body runs lazily on the suspendable VM.
    is_generator: bool = false,
    /// `async function` / `async () => …` / `async method()` — and, combined
    /// with `is_generator`, an async generator (`async function*`).
    is_async: bool = false,
    /// Strict-mode code: a `"use strict"` directive prologue, lexically inside
    /// strict code, or a class member (always strict). Gates sloppy-only
    /// behaviors like `this`-substitution.
    is_strict: bool = false,
    /// A MethodDefinition (concise method, getter, or setter in an object literal
    /// or class body). Such functions get a [[HomeObject]] so `super` resolves.
    is_method: bool = false,
    /// Runtime-synthesized derived class constructor whose `super()`/`this`
    /// initialization state is not yet represented by a bytecode activation.
    /// Parsed functions and base constructors leave this false.
    requires_tree_walk_class_constructor: bool = false,
    /// Runtime-synthesized class instance element initializers. Base constructors
    /// execute them before FunctionDeclarationInstantiation; derived constructors
    /// execute them immediately after `super()` binds `this`. In both cases names
    /// resolve through the class-definition closure, not constructor slots.
    class_instance_initializers: []const *Node = &.{},
    /// Runtime-synthesized derived/default constructor metadata used only by the
    /// class activation lowering. Parsed ordinary functions leave both false.
    is_derived_class_constructor: bool = false,
    is_default_class_constructor: bool = false,
    /// ClassDefinitionEvaluation creates the constructor object before it
    /// evaluates computed element names. Base constructors with instance fields
    /// therefore compile only after that pass bakes each one-time key into the
    /// initializer AST. No function can observe the constructor in between.
    defer_plain_bytecode_compilation: bool = false,
    /// How often this node has become a function object, and the compiled code
    /// those objects share once it has done so more than once (#1140). Owned by
    /// `compiler.SharedFunctionCode`, which documents the encoding.
    shared_code: RuntimeSlot = .{},
};

/// A `class` member: a method (`func` is a `.function` node) or a field
/// (`is_field`, with an optional `field_init`). `is_ctor` marks the
/// `constructor`; `is_static` marks `static` members; computed names live in
/// `key_expr`.
pub const ClassMember = struct {
    key: []const u8 = "",
    key_expr: ?*Node = null,
    func: ?*Node = null,
    field_init: ?*Node = null,
    is_static: bool = false,
    is_ctor: bool = false,
    is_field: bool = false,
    is_private: bool = false,
    is_auto_accessor: bool = false,
    accessor: AccessorKind = .none,
    /// `static { ... }` initialization block (run at class definition with
    /// `this` = the class).
    static_block: ?*Node = null,
};

/// Accessor flavor of an object-literal property or class member.
pub const AccessorKind = enum { none, get, set };

/// One entry in an object literal. The key is either a static string
/// (identifier / string / numeric literal, in `key`) or a computed expression
/// (`{ [expr]: v }`, in `key_expr`). `value` is the property value (a function
/// node for method shorthand). `accessor` marks `get`/`set` (then `value` is the
/// getter/setter function).
pub const Property = struct {
    key: []const u8 = "",
    key_expr: ?*Node = null,
    value: *Node,
    accessor: AccessorKind = .none,
    /// `{ ...expr }` spread property: copy `value`'s own enumerable properties
    /// into the object being built (`key`/`accessor` unused).
    is_spread: bool = false,
    /// True only for the `__proto__ : AssignmentExpression` colon form (a literal,
    /// non-computed `__proto__` key) — the one form that sets the object's
    /// prototype. The shorthand `{__proto__}`, a method `{__proto__(){}}`, and a
    /// computed `{["__proto__"]: x}` are ordinary own properties.
    proto_setter: bool = false,
};

/// One `case <test>:` (or `default:` when `test` is null) clause of a switch.
/// `body` is the statement list that runs from this clause (with fall-through).
pub const SwitchCase = struct {
    /// null for the `default:` clause.
    @"test": ?*Node,
    body: []*Node,
};

/// A `try { ... } catch (e) { ... } finally { ... }` statement. `catch_param`
/// is null for the optional-binding form (`catch { ... }`); `catch_block` and
/// `finally_block` are independently optional (at least one is present).
pub const TryNode = struct {
    block: *Node,
    /// The `catch (binding)` target — an identifier or destructuring pattern.
    /// Null for the optional-binding form (`catch { ... }`).
    catch_param: ?*Node,
    catch_block: ?*Node,
    finally_block: ?*Node,
};

/// A unified AST node for the v1 subset. Expressions and statements share one
/// union because the tree-walk interpreter evaluates both to a `Value`
/// (statements generally produce `undefined`, except expression statements
/// which carry the completion value JSEvaluateScript returns).
pub const BigIntLit = struct { value: i128 = 0, text: ?[]const u8 = null };
pub const ClassExpr = struct {
    name: []const u8,
    inferred_name: []const u8 = "",
    superclass: ?*Node,
    members: []ClassMember,
    source: []const u8 = "",
    /// The constructor this class desugars to, once an evaluation has built
    /// one that later evaluations can reuse (#1140). Owned by the
    /// interpreter's `ClassDesugaring`.
    desugaring: RuntimeSlot = .{},
};
pub const TaggedTemplate = struct { tag: *Node, cooked: []?[]const u8, raw: [][]const u8, exprs: []*Node, source: []const u8 = "" };
pub const ForIn = struct { decl_kind: ?DeclKind, target: *Node, var_init: ?*Node = null, iterable: *Node, body: *Node, is_of: bool, is_await: bool = false, dispose: u8 = 0, await_offset: usize = 0 };
pub const ImportAttribute = struct { key: []const u8, value: []const u8 };
pub const ImportDecl = struct { specifier: []const u8, entries: []ImportEntry, attr_type: []const u8 = "", attributes: []ImportAttribute = &.{}, deferred: bool = false };

pub const Node = union(enum) {
    // expressions
    number: f64,
    /// A `123n` BigInt literal. `text` is a canonical decimal value when it is
    /// too large for the current i128 fast path.
    bigint_lit: *BigIntLit,
    string: []const u8,
    boolean: bool,
    null_lit,
    undefined_lit,
    /// An array-literal elision (`[1, , 3]`) — a hole, not an `undefined` value.
    elision,
    identifier: []const u8,
    /// The private identifier in `#name in object`. It is a distinct node from
    /// an IdentifierReference: its name is resolved through the surrounding
    /// class PrivateEnvironment and its source offset feeds early diagnostics.
    private_identifier: struct { name: []const u8, offset: usize },
    this_expr,
    /// `new.target` — the constructor when invoked via `new`, else undefined.
    new_target_expr,
    unary: struct { op: UnaryOp, operand: *Node },
    /// `delete operand` — removes an own property; evaluates to a boolean.
    delete_expr: *Node,
    /// `++x` / `x++` / `--x` / `x--`. `inc` selects +1 vs -1, `prefix` selects
    /// whether the expression yields the new (prefix) or old (postfix) value.
    update: struct { inc: bool, prefix: bool, target: *Node },
    binary: struct { op: BinaryOp, left: *Node, right: *Node },
    logical: struct { op: LogicalOp, left: *Node, right: *Node },
    /// The comma operator: evaluate `first` (discarded), then `second` (result).
    sequence: struct { first: *Node, second: *Node },
    // `target_parenthesized` records that the LHS was a parenthesized expression
    // (`(x) = f`): such a target is NOT an IdentifierRef, so NamedEvaluation does
    // not apply (the assigned anonymous function keeps the empty name).
    assign: struct { target: *Node, value: *Node, target_parenthesized: bool = false },
    /// Compound assignment `target op= value`: the LeftHandSide reference is
    /// resolved ONCE (GetValue then PutValue use the same reference), so a
    /// `with`-bound getter that mutates its scope is observed correctly.
    op_assign: struct { target: *Node, op: BinaryOp, value: *Node },
    /// Logical assignment `target op= value` (`&&=`/`||=`/`??=`). The
    /// LeftHandSide reference is resolved ONCE, then the short-circuit predicate
    /// decides whether `value` runs and the store happens. This is required both
    /// for computed members (`obj[f()] &&= g()` evaluates `f()` once) and for
    /// IdentifierReferences crossing observable `with` Environment Records.
    logical_assign: struct { target: *Node, op: LogicalOp, value: *Node, target_parenthesized: bool = false },
    conditional: struct { cond: *Node, consequent: *Node, alternate: *Node },
    function: *FunctionNode, // function/arrow expression -> a function value
    /// `yield [expr]` / `yield* expr` — only valid inside a generator body.
    /// `delegate` marks `yield*`. Evaluates to the value passed to the next
    /// `.next(v)` resume.
    yield_expr: struct { argument: ?*Node = null, delegate: bool = false, offset: usize },
    /// `await expr` — only valid inside an async function body.
    await_expr: struct { argument: *Node, offset: usize },
    class_expr: *ClassExpr,
    /// `super(args)` — call the superclass constructor on the current `this`.
    /// Both token offsets survive until context-specific early-error scans.
    super_call: struct { args: []*Node, super_offset: usize, call_offset: usize },
    /// `super.prop` / `super[expr]` — look up on the home object's prototype.
    super_member: struct { property: []const u8 = "", computed: ?*Node = null, super_offset: usize = 0 },
    /// `callee(args)`. `source` is the exact source text of the whole
    /// CallExpression and `callee_len` the byte length of its callee prefix
    /// inside it, retained so a failed call can name the callee the way
    /// JavaScriptCore does: `<callee> is not a function. (In '<call>',
    /// '<callee>' is <value>)`. JSC bounds the callee at the `(` (or the `?.`
    /// of an optional call) rather than at the last callee token, so trailing
    /// trivia belongs to the callee text. Both are empty for a synthesized
    /// call, which falls back to JSC's value-only wording.
    call: struct {
        callee: *Node,
        args: []*Node,
        optional: bool = false,
        source: []const u8 = "",
        callee_len: u32 = 0,
    },
    /// `new Callee(args)`. `source` is retained for JavaScriptCore's
    /// `(evaluating 'new Callee(args)')` non-constructor diagnostic.
    new_expr: struct { callee: *Node, args: []*Node, source: []const u8 = "" },
    /// A tagged template `tag`a${x}b`` — calls `tag(strings, ...exprs)` where
    /// `strings` is the cooked-string array (with a `raw` array of the
    /// unescaped text). `cooked`/`raw` have one more element than `exprs`.
    /// `source` retains the whole expression so a non-callable tag can use
    /// JavaScriptCore's `(near '...tag`...`...')` diagnostic. It is empty only
    /// for synthesized nodes.
    // `cooked[k]` is null when that quasi contains an invalid escape sequence:
    // a tagged template tolerates these (the cooked value is `undefined`) while
    // the raw text is preserved. (An untagged template is a SyntaxError.)
    tagged_template: *TaggedTemplate,
    /// `object.property` (computed == null) or `object[computed]`. `optional`
    /// marks `?.` access (short-circuits the chain when the object is nullish).
    /// `source` names the expression whose RequireObjectCoercible failed. For
    /// simple assignment and delete targets JSC names the enclosing operation,
    /// so the parser widens that target's otherwise-member-only span.
    member: struct { object: *Node, property: []const u8 = "", computed: ?*Node = null, source: []const u8 = "", property_offset: u32 = 0, optional: bool = false },
    /// Root of an optional chain (`a?.b.c`): catches the short-circuit and
    /// yields `undefined`.
    optional_chain: *Node,
    /// Wraps a class instance field's initializer expression so the interpreter
    /// can mark `in_field_initializer` while evaluating it (a direct eval inside
    /// inherits the field-initializer early errors). The owned display name
    /// supplies NamedEvaluation before effects, independently of the storage key.
    /// Synthesized per class evaluation, never parsed.
    field_init_value: struct { expression: *Node, name: []const u8 },
    /// Define (PrivateFieldAdd) a private instance field as an own property of
    /// `this` — distinct from a PrivateSet assignment, which requires the field to
    /// already exist. Synthesized for `#x = init` instance fields, never parsed.
    private_field_def: struct { name: []const u8, value: *Node },
    object_lit: []Property,
    array_lit: []*Node,
    regex_literal: struct { pattern: []const u8, flags: []const u8 },
    /// A `...expr` spread element, only valid inside an array literal or an
    /// argument list; the interpreter expands its iterable in place.
    spread: *Node,
    /// Destructuring binding patterns (used as a declaration/assignment target,
    /// never evaluated as an expression). `rest` names a `...rest` binding.
    // `rest` is the `...target` of an object pattern: an identifier node for a
    // binding (`{...r}`), or — in an assignment pattern — any simple assignment
    // target such as a member (`({...obj.y} = v)`).
    obj_pattern: struct { props: []ObjPatProp, rest: ?*Node },
    arr_pattern: struct { elems: []ArrPatElem, rest: ?*Node },

    // statements
    // `dispose`: 0 = ordinary declaration, 1 = `using` (sync), 2 = `await using`.
    var_decl: struct { kind: DeclKind, name: []const u8, init: ?*Node, dispose: u8 = 0, await_offset: usize = 0 },
    destructure_decl: struct { kind: DeclKind, pattern: *Node, init: *Node },
    func_decl: *FunctionNode, // `function name(...) {...}` -> binds name
    return_stmt: ?*Node,
    throw_stmt: *Node,
    try_stmt: *TryNode,
    break_stmt: ?[]const u8, // optional target label
    continue_stmt: ?[]const u8,
    labeled_stmt: struct { label: []const u8, body: *Node },
    expr_stmt: *Node,
    /// `debugger;` is a distinct no-op statement so bytecode can retain a real
    /// instruction boundary even when it is the first/only statement in a body.
    debugger_stmt,
    block: []*Node,
    /// A transparent group of statements that does NOT open a new scope — used
    /// for multi-declarator declarations (`let a = 1, b = 2`), unlike `block`.
    decl_group: []*Node,
    if_stmt: struct { cond: *Node, consequent: *Node, alternate: ?*Node },
    while_stmt: struct { cond: *Node, body: *Node },
    do_while_stmt: struct { body: *Node, cond: *Node },
    for_stmt: struct { init: ?*Node, cond: ?*Node, update: ?*Node, body: *Node },
    /// `for (decl_kind target of/in iterable) body`. `decl_kind` null means the
    /// binding `target` is an existing variable/member (assigned, not declared);
    /// `target` may be an identifier, a destructuring pattern, or (for the
    /// assignment form) a member expression. `is_of` picks `for-of` (values) vs
    /// `for-in` (keys).
    // `dispose`: 0 = ordinary head, 1 = `for (using x of …)`, 2 = `for (await using x of …)`.
    for_in: *ForIn,
    switch_stmt: struct { disc: *Node, cases: []SwitchCase },
    with_stmt: struct { obj: *Node, body: *Node },
    /// `import ... from "spec"` / `import "spec"`. `entries` carries each binding
    /// the import introduces (default/namespace/named); empty for a bare
    /// side-effect import.
    // `attr_type` is the value of the `type` import attribute (`with { type:
    // "json" }`), determining the imported module's type ("json", "bytes", …);
    // empty when no `type` attribute is present (an ordinary JS module).
    // `deferred` marks `import defer * as ns from "m"`: the module is loaded and
    // linked but not evaluated until a binding of the (deferred) namespace is
    // first accessed.
    import_decl: *ImportDecl,
    /// An `export` declaration in one of its forms (see `ExportNode`).
    export_decl: *ExportNode,
    /// `import(specifier)` / `import(specifier, options)` — dynamic import; an
    /// expression that evaluates to a promise for the module namespace.
    // `phase` is "" for an ordinary `import(x)`, or "defer"/"source" for the
    // phased `import.defer(x)` / `import.source(x)` dynamic forms.
    import_call: struct { specifier: *Node, options: ?*Node = null, phase: []const u8 = "" },
    /// `import.meta` — the meta-object of the surrounding module.
    import_meta,
    program: []*Node,

    comptime {
        std.debug.assert(@sizeOf(Node) <= 64);
    }
};

/// One binding introduced by an `import` declaration.
///   `import d from "m"`            → { imported: "default",  local: "d" }
///   `import * as ns from "m"`      → { imported: "*",        local: "ns", namespace: true }
///   `import { a as b } from "m"`   → { imported: "a",        local: "b" }
pub const ImportEntry = struct {
    imported: []const u8,
    local: []const u8,
    namespace: bool = false,
};

/// An `export` declaration. Exactly one shape is populated:
///   `export <var/let/const/function/class>`  → `declaration` set (also a local binding).
///   `export default <expr|decl>`             → `default_expr` set.
///   `export { a, b as c }`                   → `entries` set, `from` empty.
///   `export { a as b } from "m"`             → `entries` set, `from` set (re-export).
///   `export * from "m"`                      → `star` true, `from` set.
///   `export * as ns from "m"`                → `star` true, `star_as` set, `from` set.
pub const ExportNode = struct {
    declaration: ?*Node = null,
    default_expr: ?*Node = null,
    /// For `export default function f(){}` / `class C{}`: the local name bound,
    /// so the declaration is hoisted/bound in addition to the "default" export.
    default_name: []const u8 = "",
    entries: []ExportEntry = &.{},
    from: []const u8 = "",
    attr_type: []const u8 = "",
    attributes: []ImportAttribute = &.{},
    star: bool = false,
    star_as: []const u8 = "",
};

/// One name exported by an `export { ... }` clause.
///   `export { a }`              → { local: "a", exported: "a" }
///   `export { a as b }`         → { local: "a", exported: "b" }
///   `export { a as b } from "m"`→ { imported: "a", exported: "b" } (local empty)
pub const ExportEntry = struct {
    local: []const u8 = "",
    imported: []const u8 = "",
    exported: []const u8,
};

/// Whether `node` is a link in a left-associative chain: a binary, logical or
/// comma node. The parser builds `a + b + c` in a loop, and a template literal
/// desugars to two `+` links per substitution, so a flat source can carry a
/// chain as long as its operand count (#935).
pub fn isChainLink(node: *const Node) bool {
    return switch (node.*) {
        .binary, .logical, .sequence => true,
        else => false,
    };
}

pub fn chainLeft(link: *const Node) *Node {
    return switch (link.*) {
        .binary => |b| b.left,
        .logical => |l| l.left,
        .sequence => |s| s.first,
        else => unreachable,
    };
}

pub fn chainRight(link: *const Node) *Node {
    return switch (link.*) {
        .binary => |b| b.right,
        .logical => |l| l.right,
        .sequence => |s| s.second,
        else => unreachable,
    };
}

/// The links of a left-deep chain, recorded top-down without recursing and
/// then yielded bottom-up (#935). A walker that recursed "left, then right"
/// once per link overflowed the native stack on long flat chains. Bottom-up
/// is exactly the order such a walk reaches each link's right operand after
/// finishing everything to its left, so a walker that visits the leftmost
/// operand and then each popped link's right operand preserves its visit
/// order -- and with it the first error it reports, the order it mutates, and
/// the order it copies.
///
/// The first links live in a fixed array, so ordinary chains allocate nothing.
/// A function holding a spine is marked `noinline` so that array can never be
/// folded into the frame of the recursive walker calling it, whatever the
/// optimizer decides -- that frame is paid once per level of genuine nesting.
pub fn ChainSpine(comptime NodePtr: type) type {
    return struct {
        const Self = @This();
        const inline_capacity = 16;

        inline_links: [inline_capacity]NodePtr = undefined,
        inline_len: usize = 0,
        spilled: std.ArrayListUnmanaged(NodePtr) = .empty,

        pub fn push(self: *Self, allocator: std.mem.Allocator, link: NodePtr) std.mem.Allocator.Error!void {
            if (self.inline_len < inline_capacity) {
                self.inline_links[self.inline_len] = link;
                self.inline_len += 1;
            } else {
                try self.spilled.append(allocator, link);
            }
        }

        /// Record every link from `top` down and return the leftmost operand.
        pub fn collect(self: *Self, allocator: std.mem.Allocator, top: NodePtr) std.mem.Allocator.Error!NodePtr {
            var link = top;
            while (true) {
                try self.push(allocator, link);
                const left = chainLeft(link);
                if (!isChainLink(left)) return left;
                link = left;
            }
        }

        /// The next link bottom-up: the deepest links were recorded last.
        pub fn pop(self: *Self) ?NodePtr {
            if (self.spilled.pop()) |link| return link;
            if (self.inline_len == 0) return null;
            self.inline_len -= 1;
            return self.inline_links[self.inline_len];
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.spilled.deinit(allocator);
        }
    };
}
