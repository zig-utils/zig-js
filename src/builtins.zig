//! Native (Zig) implementations of common JS global functions and the `Math`,
//! `Object`, and `Array` namespace methods. Each is a `value.NativeFn`: the
//! first argument is the `*Interpreter` (type-erased), so a builtin can allocate
//! via its arena and raise JS exceptions. Registered in `interpreter.installGlobals`.

const std = @import("std");
const gc_mod = @import("gc.zig");
const value = @import("value.zig");
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const strcell = @import("strcell.zig");
const interpreter = @import("interpreter.zig");
const Interpreter = interpreter.Interpreter;
const parser_mod = @import("parser.zig");
const Parser = parser_mod.Parser;
const promise = @import("promise.zig");
const agent = @import("agent.zig");
const object_profile = @import("object_profile.zig");

const Value = value.Value;
const HostError = value.HostError;

fn interp(ctx: *anyopaque) *Interpreter {
    return @ptrCast(@alignCast(ctx));
}

const ActiveNativeRealm = struct {
    saved_env: *interpreter.Environment,
    saved_env_root: usize,
};

fn enterActiveNativeRealm(self: *Interpreter) HostError!?ActiveNativeRealm {
    const callee = self.active_native orelse return null;
    const pd = callee.private_data orelse return null;
    const saved_env = self.env;
    const saved_env_root = try self.pushTempEnvRoot(saved_env);
    self.env = @ptrCast(@alignCast(pd));
    return .{ .saved_env = saved_env, .saved_env_root = saved_env_root };
}

fn leaveActiveNativeRealm(self: *Interpreter, scope: ?ActiveNativeRealm) void {
    const entered = scope orelse return;
    self.env = self.tempEnvRoot(entered.saved_env_root, entered.saved_env);
    self.restoreTempEnvRoots(entered.saved_env_root);
}

fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undef();
}

/// Whether `v` is an ECMAScript Object — `.object` that is not one of the
/// primitive values represented as objects internally (BigInt, Symbol).
/// True for a genuine Object — excluding the internally object-tagged primitives
/// (Symbol, BigInt). The Reflect.* methods and several Object.* methods require
/// an Object argument and must throw TypeError for a Symbol/BigInt.
pub fn isRealObject(v: Value) bool {
    return v.isObject() and !v.asObj().is_bigint and !v.asObj().is_symbol;
}

// ---- global functions --------------------------------------------------

pub fn isNaNFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    // Spec: `Let num be ? ToNumber(number)` — so a Symbol/BigInt argument and an
    // object whose toPrimitive throws propagate that throw, not silently NaN.
    const n = try interp(ctx).toNumberV(arg(args, 0));
    return Value.boolVal(std.math.isNan(n));
}

pub fn isFiniteFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const n = try interp(ctx).toNumberV(arg(args, 0));
    return Value.boolVal(!std.math.isNan(n) and !std.math.isInf(n));
}

pub fn stringFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    const string: Value = blk: {
        if (args.len == 0) break :blk Value.str("");
        // String(symbol) (called, not constructed) → SymbolDescriptiveString; in
        // any other case ToString (toStringV, running @@toPrimitive/toString/
        // valueOf and throwing for a Symbol under `new String(sym)`).
        if (ip.new_target.isUndefined() and args[0].isObject() and args[0].asObj().is_symbol) {
            const sym_desc = args[0].asObj().symbolDescription() orelse "";
            var stack_buf: [128]u8 = undefined;
            const total_len = "Symbol(".len + sym_desc.len + ")".len;
            if (total_len <= stack_buf.len) {
                const description = std.fmt.bufPrint(&stack_buf, "Symbol({s})", .{sym_desc}) catch unreachable;
                break :blk try Value.strAlloc(ip.arena, description);
            }
            var scratch = ip.stringScratch();
            defer scratch.deinit();
            const description = try std.fmt.allocPrint(scratch.allocator(), "Symbol({s})", .{sym_desc});
            break :blk try Value.strAlloc(ip.arena, description);
        }
        break :blk try ip.toStringValue(args[0]);
    };
    if (!ip.new_target.isUndefined()) return ip.makeWrapper(string);
    return string;
}

pub fn numberFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    const n: f64 = if (args.len == 0) 0 else blk: {
        const v = args[0];
        // ToNumeric: an object coerces via ToPrimitive(number) (valueOf/@@toPrimitive)
        // — e.g. a Date yields its time value; a Symbol is a TypeError. A BigInt
        // operand converts to the nearest Number (Number(10n) === 10).
        if (v.isObject() and !v.asObj().is_bigint) {
            if (v.asObj().is_symbol) return ip.throwError("TypeError", "Cannot convert a symbol to a number");
            const prim = try ip.toPrimitive(v, .number);
            if (prim.isObject() and prim.asObj().is_symbol) return ip.throwError("TypeError", "Cannot convert a symbol to a number");
            break :blk prim.toNumber();
        }
        break :blk v.toNumber();
    };
    if (!ip.new_target.isUndefined()) return ip.makeWrapper(Value.num(n));
    return Value.num(n);
}

pub fn booleanFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    const b = arg(args, 0).toBoolean();
    if (!ip.new_target.isUndefined()) return ip.makeWrapper(Value.boolVal(b));
    return Value.boolVal(b);
}

/// `Function(p1, ..., pn, body)` / `new Function(...)` — build a function from
/// source. The last argument is the body; the earlier ones are parameter lists
/// joined with commas. The text is wrapped in a function expression, parsed, and
/// evaluated in the global scope (where `Function`-created functions live).
pub fn functionConstructor(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const roots = try self.pushTempRootSlice(args);
    defer self.restoreTempRoots(roots);
    const target = self.new_target;
    const target_root = try self.pushTempRoot(target);
    const saved_env = self.env;
    const saved_env_root = try self.pushTempEnvRoot(saved_env);
    defer self.restoreTempEnvRoots(saved_env_root);
    defer self.env = self.tempEnvRoot(saved_env_root, saved_env);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var params: std.ArrayListUnmanaged(u8) = .empty;
    var body: []const u8 = "";
    // The body text is borrowed until the source is assembled below.
    var body_root: interpreter.OperandFrame(1) = .{};
    body_root.enter(self);
    defer body_root.leave(self);
    if (args.len > 0) {
        var i: usize = 0;
        while (i + 1 < args.len) : (i += 1) {
            if (i != 0) try params.append(tmp, ',');
            var text_root: interpreter.OperandFrame(1) = .{};
            text_root.enter(self);
            defer text_root.leave(self);
            try params.appendSlice(tmp, try self.toStringWtf8RootedIn(tmp, self.tempRoot(roots + i, args[i]), text_root.slot(0)));
        }
        body = try self.toStringWtf8RootedIn(tmp, self.tempRoot(roots + args.len - 1, args[args.len - 1]), body_root.slot(0));
    }
    // CreateDynamicFunction uses the constructor's realm for parsing and for
    // any SyntaxError it creates, not the caller's current realm.
    // CreateDynamicFunction never captures the caller's PrivateEnvironment.
    const saved_private_map = self.call_state.current_private_map;
    const saved_code_owner = self.call_state.current_code_owner;
    const saved_code_owner_root = if (saved_code_owner) |owner| try self.pushTempRoot(Value.obj(owner)) else null;
    self.call_state.current_private_map = null;
    self.call_state.current_code_owner = null;
    defer {
        self.call_state.current_private_map = saved_private_map;
        if (saved_code_owner_root) |root| {
            self.call_state.current_code_owner = self.tempRoot(root, Value.obj(saved_code_owner.?)).asObj();
            self.restoreTempRoots(root);
        } else {
            self.call_state.current_code_owner = null;
        }
    }
    if (self.active_native) |callee| {
        if (callee.nativeRealm()) |realm| self.env = @ptrCast(@alignCast(realm));
    }
    // The `)` goes on its OWN line (matching the assembled source below): a
    // trailing Annex B HTML-open-comment param (`Function("<!--", "")`) comments
    // out to end-of-line, so without the newline it would swallow the `)`.
    const param_source = try std.fmt.allocPrint(tmp, "({s}\n)", .{params.items});
    var param_lex_diagnostic: ?parser_mod.SourceLocation = null;
    var param_parser = Parser.initWithScratchDiagnostic(tmp, self.scratch_allocator orelse tmp, param_source, &param_lex_diagnostic) catch |err|
        return self.throwParserSyntaxErrorAt(param_lex_diagnostic orelse parser_mod.sourceLocationAt(param_source, 0), err);
    param_parser.useRealmHashKeys(self.root_shape);
    param_parser.parseDynamicFunctionParams(false, false) catch |err|
        return self.throwParserSyntaxError(&param_parser, err);
    const fn_code_owner: ?*value.Object = if (gc_mod.allocationsAreManaged())
        try self.allocDynamicSourceCodeArena(null)
    else
        null;
    const fn_code_owner_root = if (fn_code_owner) |owner| try self.pushTempRoot(Value.obj(owner)) else null;
    const code_alloc: std.mem.Allocator = if (fn_code_owner) |owner| Interpreter.ownedCodeArenaOf(owner).allocator() else self.arena;
    const source = try std.fmt.allocPrint(code_alloc, "(function({s}\n) {{\n{s}\n}})", .{ params.items, body });
    var lex_diagnostic: ?parser_mod.SourceLocation = null;
    var parser = Parser.initForScript(code_alloc, self.scratch_allocator orelse tmp, source, &lex_diagnostic) catch |err|
        return self.throwParserSyntaxErrorAt(lex_diagnostic orelse parser_mod.sourceLocationAt(source, 0), err);
    defer parser.deinit();
    parser.useRealmHashKeys(self.root_shape);
    const synthetic_suffix_start = source.len - 3;
    const prog = parser.parseProgram() catch |err| {
        parser.classifySyntheticSuffixAsEndOfScript(synthetic_suffix_start, err);
        return self.throwParserSyntaxError(&parser, err);
    };
    parser.validateDynamicFunctionProgram(prog, source[1 .. source.len - 1]) catch |err| {
        parser.classifySyntheticSuffixAsEndOfScript(synthetic_suffix_start, err);
        return self.throwParserSyntaxError(&parser, err);
    };
    const live_code_owner: ?*value.Object = if (fn_code_owner_root) |root|
        self.tempRoot(root, Value.obj(fn_code_owner.?)).asObj()
    else
        null;
    try self.registerParsedDynamicDebugScript(live_code_owner, source, "Function", 1, parser.statement_locations.items);
    self.call_state.current_code_owner = live_code_owner;
    const caller_locations = self.saveStatementLocations();
    defer self.restoreStatementLocations(caller_locations);
    // Create the function in the Function constructor's own realm (so its
    // closure — and thus [[Realm]] — is that realm).
    var fn_v = try self.eval(prog);
    const function_root = try self.pushTempRoot(fn_v);
    if (fn_v.isObject() and fn_v.asObj().jsFunction() != null) {
        try fn_v.asObj().setOwnWithAttr(self.arena, self.root_shape, "name", Value.str("anonymous"), .{ .writable = false, .enumerable = false, .configurable = true });
        if (Interpreter.funcOf(fn_v)) |f| {
            f.name = "anonymous";
            f.source = try std.fmt.allocPrint(code_alloc, "function anonymous({s}\n) {{\n{s}\n}}", .{ params.items, body });
        }
        const nt = self.tempRoot(target_root, target);
        if (nt.isObject()) {
            const proto = try self.ctorRealmIntrinsicProto(nt.asObj(), "Function");
            fn_v = self.tempRoot(function_root, fn_v);
            fn_v.asObj().setProtoAtomic(proto);
        }
        _ = try self.protoObject(self.tempRoot(function_root, fn_v).asObj());
        fn_v = self.tempRoot(function_root, fn_v);
        try fn_v.asObj().setAttr(self.arena, "prototype", .{ .writable = true, .enumerable = false, .configurable = false });
    }
    return self.tempRoot(function_root, fn_v);
}

/// Byte offset past the leading run of ECMAScript StrWhiteSpace (WhiteSpace +
/// LineTerminator, the same set `trim` strips) in UTF-8 `s` — for parseInt /
/// parseFloat, whose argument is trimmed of leading whitespace before scanning.
fn skipStrWhiteSpace(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const len: usize = if (c < 0x80) 1 else (std.unicode.utf8ByteSequenceLength(c) catch break);
        if (i + len > s.len) break;
        const cp: u21 = if (len == 1) @as(u21, c) else (std.unicode.utf8Decode(s[i .. i + len]) catch break);
        if (!interpreter.isJsTrimCp(cp)) break;
        i += len;
    }
    return i;
}

pub fn parseFloatFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    // ToString(string) — throws a TypeError for a Symbol argument (per spec),
    // rather than silently stringifying it to NaN.
    var s_root: interpreter.OperandFrame(1) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    const s = try self.toStringWtf8Rooted(arg(args, 0), s_root.slot(0));
    const nan = std.math.nan(f64);
    // ParseFloat: trim leading StrWhiteSpace, then take the longest prefix that is
    // a StrDecimalLiteral. We scan that grammar by hand rather than leaning on
    // `std.fmt.parseFloat`, which accepts Zig-isms JS rejects (notably `_`
    // digit separators, so `parseFloat("1_0")` must be 1, not 10).
    var i = skipStrWhiteSpace(s);
    const sign_start = i;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    // "Infinity" (optionally signed) parses to ±∞.
    if (std.mem.startsWith(u8, s[i..], "Infinity"))
        return Value.num(if (i > sign_start and s[sign_start] == '-') -std.math.inf(f64) else std.math.inf(f64));
    const num_start = i;
    var saw_digit = false;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) saw_digit = true;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) saw_digit = true;
    }
    if (!saw_digit) return Value.num(nan); // no mantissa digits → NaN
    // An exponent counts only if it has at least one digit; otherwise the `e`
    // is not part of the number (`parseFloat("1e")` is 1).
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and s[j] >= '0' and s[j] <= '9') {
            while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {}
            i = j;
        }
    }
    const n = std.fmt.parseFloat(f64, s[num_start..i]) catch return Value.num(nan);
    return Value.num(if (sign_start != num_start and s[sign_start] == '-') -n else n);
}

pub fn parseIntFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    // ToString(string) — throws a TypeError for a Symbol argument (per spec).
    // Root args[1] across ToString(args[0]) so moving GC cannot invalidate it.
    var s_root: interpreter.OperandFrame(2) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    s_root.slot(1).* = arg(args, 1);
    const s = try self.toStringWtf8Rooted(arg(args, 0), s_root.slot(0));
    var radix: i32 = 10;
    var strip_prefix = true;
    const radix_val = s_root.slot(1).*;
    if (args.len >= 2 and !radix_val.isUndefined()) {
        const r = @as(i32, @bitCast(Value.uint32FromF64(try self.toNumberV(radix_val))));
        if (r != 0) {
            if (r < 2 or r > 36) return Value.num(std.math.nan(f64));
            radix = r;
            strip_prefix = r == 16;
        }
    }
    // Skip leading StrWhiteSpace (the full WhiteSpace+LineTerminator set, incl.
    // U+2028/U+2029 and non-ASCII spaces), not just the four ASCII blanks.
    var i: usize = skipStrWhiteSpace(s);
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    if (strip_prefix and i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
        radix = 16;
        i += 2;
    }
    const digit_start = i;
    var acc: f64 = 0;
    var any = false;
    while (i < s.len) : (i += 1) {
        const d = digitValue(s[i]);
        if (d == null or @as(i32, d.?) >= radix) break;
        acc = acc * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(d.?));
        any = true;
    }
    if (!any) return Value.num(std.math.nan(f64));
    // The digit-by-digit accumulation above drifts by up to a few ULP once the
    // value exceeds 2^53. Re-parse large inputs with exact IEEE-754 rounding.
    if (radix == 10 and i - digit_start > 15) {
        if (std.fmt.parseFloat(f64, s[digit_start..i])) |exact| {
            return Value.num(if (neg) -exact else exact);
        } else |_| {}
    } else if (radix != 10) {
        var first_nz = digit_start;
        while (first_nz < i and s[first_nz] == '0') : (first_nz += 1) {}
        if (first_nz == i) return Value.num(if (neg) -0.0 else 0.0);
        // Any 10-digit value in radix <= 36 fits below 2^52 (exact in f64).
        if (i - first_nz > 10) {
            const exact = parseLargeRadixIntegerToF64(s[first_nz..i], @intCast(radix));
            return Value.num(if (neg) -exact else exact);
        }
    }
    return Value.num(if (neg) -acc else acc);
}

fn parseLargeRadixIntegerToF64(digits: []const u8, radix: u32) f64 {
    // 33 limbs of u32 = 1056 bits > 1024 (f64 max finite exponent).
    var limbs: [34]u32 = @splat(0);
    var limb_len: usize = 0;
    for (digits) |ch| {
        const d: u64 = digitValue(ch).?;
        var carry: u64 = d;
        var idx: usize = 0;
        while (idx < limb_len) : (idx += 1) {
            const prod = @as(u64, limbs[idx]) * @as(u64, radix) + carry;
            limbs[idx] = @truncate(prod);
            carry = prod >> 32;
        }
        if (carry != 0) {
            if (limb_len >= 33) return std.math.inf(f64);
            limbs[limb_len] = @truncate(carry);
            limb_len += 1;
        }
        if (limb_len > 32) return std.math.inf(f64);
    }
    if (limb_len == 0) return 0.0;
    const top_limb = limbs[limb_len - 1];
    const top_bits: usize = 32 - @as(usize, @clz(top_limb));
    const total_bits: usize = (limb_len - 1) * 32 + top_bits;
    if (total_bits > 1024) return std.math.inf(f64);
    if (total_bits <= 53) {
        var val: u64 = 0;
        var k: usize = limb_len;
        while (k > 0) {
            k -= 1;
            val = (val << 32) | limbs[k];
        }
        return @floatFromInt(val);
    }
    // Extract top 53 bits, guard bit, and sticky bit for IEEE-754 round-to-nearest-even.
    const shift = total_bits - 53;
    const bitAt = struct {
        fn get(ls: []const u32, pos: usize) u1 {
            return @truncate(ls[pos >> 5] >> @intCast(pos & 31));
        }
    }.get;
    var mant: u64 = 0;
    var b: usize = total_bits;
    while (b > shift) {
        b -= 1;
        mant = (mant << 1) | bitAt(&limbs, b);
    }
    const guard = bitAt(&limbs, shift - 1) != 0;
    var sticky = false;
    const rem_bits = shift - 1;
    const full_limbs = rem_bits >> 5;
    for (0..full_limbs) |li| {
        if (limbs[li] != 0) {
            sticky = true;
            break;
        }
    }
    if (!sticky and (rem_bits & 31) != 0) {
        const mask = (@as(u32, 1) << @intCast(rem_bits & 31)) - 1;
        if ((limbs[full_limbs] & mask) != 0) sticky = true;
    }
    if (guard and (sticky or (mant & 1) != 0)) {
        mant += 1;
        if (mant == (@as(u64, 1) << 53)) {
            if (total_bits == 1024) return std.math.inf(f64);
            mant >>= 1;
            return std.math.ldexp(@as(f64, @floatFromInt(mant)), @intCast(shift + 1));
        }
    }
    return std.math.ldexp(@as(f64, @floatFromInt(mant)), @intCast(shift));
}

fn digitValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'z' => c - 'a' + 10,
        'A'...'Z' => c - 'A' + 10,
        else => null,
    };
}

// ---- Math --------------------------------------------------------------

fn num1(ctx: *anyopaque, args: []const Value) HostError!f64 {
    return interp(ctx).toNumberV(arg(args, 0));
}

pub fn mathFloor(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.num(@floor(try num1(ctx, args)));
}
pub fn mathCeil(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.num(@ceil(try num1(ctx, args)));
}
pub fn mathTrunc(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.num(@trunc(try num1(ctx, args)));
}
pub fn mathRound(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const n = try num1(ctx, args);
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return Value.num(n); // preserves ±0
    if (@abs(n) >= 0x1.0p52) return Value.num(n);
    // Halves round toward +Infinity, but a value rounding to zero keeps the
    // sign of the operand: `Math.round(-0.5)` is -0, `Math.round(-0.4)` is -0.
    if (n > 0 and n < 0.5) return Value.num(0);
    if (n < 0 and n >= -0.5) return Value.num(-0.0);
    return Value.num(@floor(n + 0.5));
}
pub fn mathAbs(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.num(@abs(try num1(ctx, args)));
}
pub fn mathSqrt(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.num(@sqrt(try num1(ctx, args)));
}
pub fn mathSign(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const n = try num1(ctx, args);
    if (std.math.isNan(n)) return Value.num(n);
    if (n > 0) return Value.num(1);
    if (n < 0) return Value.num(-1);
    return Value.num(n); // preserves +0 / -0
}

pub fn operationMathPow(base: f64, exponent: f64) f64 {
    // ECMAScript overrides the host pow operation for these cases: a NaN
    // exponent is always NaN, and either signed one to an infinite exponent is
    // NaN. The platform operation supplies the remaining signed-zero,
    // infinity, odd/even integer, and negative-fractional behavior.
    if (std.math.isNan(exponent)) return std.math.nan(f64);
    if (std.math.isInf(exponent) and @abs(base) == 1) return std.math.nan(f64);
    return std.math.pow(f64, base, exponent);
}

inline fn needsTrailingArgRooting(args: []const Value) bool {
    if (args.len < 2) return false;
    for (args[1..]) |v| {
        if (v.isObject() or v.isString()) return true;
    }
    return false;
}

pub fn mathPow(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (needsTrailingArgRooting(args)) {
        const mark = try self.pushTempRoot(args[1]);
        defer self.restoreTempRoots(mark);
        const base = try self.toNumberV(args[0]);
        const exp = try self.toNumberV(self.tempRoot(mark, args[1]));
        return Value.num(operationMathPow(base, exp));
    }
    const base = try self.toNumberV(arg(args, 0));
    const exp = try self.toNumberV(arg(args, 1));
    return Value.num(operationMathPow(base, exp));
}
pub fn mathMax(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark: ?usize = if (needsTrailingArgRooting(args)) try self.pushTempRootSlice(args) else null;
    defer if (root_mark) |m| self.restoreTempRoots(m);
    var m: f64 = -std.math.inf(f64);
    var saw_nan = false;
    for (args, 0..) |v, idx| {
        const cur = if (root_mark) |mark| self.tempRoot(mark + idx, v) else v;
        const n = try self.toNumberV(cur); // ToNumber per element, in order
        if (std.math.isNan(n)) {
            saw_nan = true;
            continue;
        }
        // +0 is greater than -0: prefer +0 when both are zero.
        if (n > m or (n == 0 and m == 0 and std.math.signbit(m) and !std.math.signbit(n))) m = n;
    }
    if (saw_nan) return Value.num(std.math.nan(f64));
    return Value.num(m);
}
pub fn mathMin(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark: ?usize = if (needsTrailingArgRooting(args)) try self.pushTempRootSlice(args) else null;
    defer if (root_mark) |m| self.restoreTempRoots(m);
    var m: f64 = std.math.inf(f64);
    var saw_nan = false;
    for (args, 0..) |v, idx| {
        const cur = if (root_mark) |mark| self.tempRoot(mark + idx, v) else v;
        const n = try self.toNumberV(cur);
        if (std.math.isNan(n)) {
            saw_nan = true;
            continue;
        }
        // -0 is less than +0: prefer -0 when both are zero.
        if (n < m or (n == 0 and m == 0 and !std.math.signbit(m) and std.math.signbit(n))) m = n;
    }
    if (saw_nan) return Value.num(std.math.nan(f64));
    return Value.num(m);
}

/// Build a `Math` native from a plain `f64 -> f64` function (the trig / log /
/// exp family). Keeps registration to one line each.
pub fn unaryMath(comptime f: fn (f64) f64) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
            _ = this;
            return Value.num(f(try interp(ctx).toNumberV(arg(args, 0))));
        }
    }.call;
}

/// f64 wrappers for the unary Math functions (Zig builtins where available,
/// std.math otherwise).
pub const mfns = struct {
    pub fn sin(x: f64) f64 {
        return @sin(x);
    }
    pub fn cos(x: f64) f64 {
        return @cos(x);
    }
    pub fn tan(x: f64) f64 {
        return std.math.tan(x);
    }
    pub fn asin(x: f64) f64 {
        return std.math.asin(x);
    }
    pub fn acos(x: f64) f64 {
        return std.math.acos(x);
    }
    pub fn atan(x: f64) f64 {
        return std.math.atan(x);
    }
    pub fn sinh(x: f64) f64 {
        return std.math.sinh(x);
    }
    pub fn cosh(x: f64) f64 {
        return std.math.cosh(x);
    }
    pub fn tanh(x: f64) f64 {
        return std.math.tanh(x);
    }
    pub fn asinh(x: f64) f64 {
        return std.math.asinh(x);
    }
    pub fn acosh(x: f64) f64 {
        return std.math.acosh(x);
    }
    pub fn atanh(x: f64) f64 {
        return std.math.atanh(x);
    }
    pub fn exp(x: f64) f64 {
        if (x == 1) return std.math.e;
        if (x == -1) return 1.0 / std.math.e;
        return @exp(x);
    }
    pub fn expm1(x: f64) f64 {
        return std.math.expm1(x);
    }
    pub fn log(x: f64) f64 {
        return @log(x);
    }
    pub fn log2(x: f64) f64 {
        if (exactLog2Power(x)) |e| return @floatFromInt(e);
        return @log2(x);
    }
    pub fn log10(x: f64) f64 {
        return @log10(x);
    }
    pub fn log1p(x: f64) f64 {
        return std.math.log1p(x);
    }
    pub fn cbrt(x: f64) f64 {
        return std.math.cbrt(x);
    }
    pub fn fround(x: f64) f64 {
        return @floatCast(@as(f32, @floatCast(x))); // round to nearest float32
    }
    pub fn f16round(x: f64) f64 {
        return @floatCast(@as(f16, @floatCast(x))); // round to nearest binary16 (ES2025)
    }
};

fn exactLog2Power(x: f64) ?i32 {
    if (x <= 0 or !std.math.isFinite(x)) return null;
    const bits: u64 = @bitCast(x);
    const exp_bits: u11 = @intCast((bits >> 52) & 0x7ff);
    const mant = bits & ((@as(u64, 1) << 52) - 1);
    if (exp_bits != 0) {
        if (mant != 0) return null;
        return @as(i32, @intCast(exp_bits)) - 1023;
    }
    if (mant == 0 or (mant & (mant - 1)) != 0) return null;
    return @as(i32, @intCast(@ctz(mant))) - 1074;
}

pub fn mathAtan2(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (needsTrailingArgRooting(args)) {
        const mark = try self.pushTempRoot(args[1]);
        defer self.restoreTempRoots(mark);
        const y = try self.toNumberV(args[0]);
        const x = try self.toNumberV(self.tempRoot(mark, args[1]));
        return Value.num(std.math.atan2(y, x));
    }
    const y = try self.toNumberV(arg(args, 0));
    const x = try self.toNumberV(arg(args, 1));
    return Value.num(std.math.atan2(y, x));
}

pub fn mathHypot(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark: ?usize = if (needsTrailingArgRooting(args)) try self.pushTempRootSlice(args) else null;
    defer if (root_mark) |m| self.restoreTempRoots(m);
    // Scale by the running max magnitude so no square overflows or underflows:
    // hypot(1e200) is 1e200 (naive n*n gives Infinity), hypot(5e-324, 5e-324)
    // is ~7e-324 (naive gives 0). Every arg is still coerced in order (abrupt
    // propagates), and ±Infinity wins over NaN per the spec.
    var any_inf = false;
    var any_nan = false;
    var max: f64 = 0;
    var sum: f64 = 0; // running sum of (arg / max)^2
    for (args, 0..) |v, idx| {
        const cur = if (root_mark) |mark| self.tempRoot(mark + idx, v) else v;
        const n = try self.toNumberV(cur);
        if (std.math.isInf(n)) any_inf = true;
        if (std.math.isNan(n)) any_nan = true;
        const a = @abs(n);
        if (a > max) {
            if (max != 0) {
                const ratio = max / a; // rescale the accumulated sum to the new max
                sum = sum * ratio * ratio;
            }
            sum += 1; // the new max contributes (a/a)^2 = 1
            max = a;
        } else if (max != 0) {
            const ratio = a / max;
            sum += ratio * ratio;
        }
    }
    if (any_inf) return Value.num(std.math.inf(f64));
    if (any_nan) return Value.num(std.math.nan(f64));
    return Value.num(max * @sqrt(sum)); // max==0 (all zero / no args) -> 0
}

// ---- Math.sumPrecise (ES2025): maximally-precise summation -----------------
//
// Each finite double is added *exactly* into a fixed-point superaccumulator —
// a two's-complement integer equal to (exact sum) × 2^1074 (1074 = the bit
// offset of the smallest subnormal). A double `m × 2^e` contributes its 53-bit
// mantissa at bit position `e + 1074`, so no intermediate value overflows (the
// `[1e308, 1e308, …, -1e308, -1e308]` cancellation is exact), and the result is
// converted to f64 with a single round-to-nearest-even at the end.
// A maximum finite term is below 2^2098 after scaling. Fewer than 2^53 terms
// therefore sum below 2^2151, leaving more than 150 signed-magnitude head bits.
const SUM_WORDS = 72; // 2,304 bits

/// Add `mantissa` (≤53 significant bits) shifted left by `bitpos` into the
/// little-endian two's-complement accumulator, subtracting when `neg`.
fn sumAddShifted(acc: *[SUM_WORDS]u32, mantissa: u64, bitpos: usize, neg: bool) void {
    const word = bitpos / 32;
    const off: u7 = @intCast(bitpos % 32);
    const wide: u128 = @as(u128, mantissa) << off; // spans ≤3 limbs
    const parts = [3]u32{ @truncate(wide), @truncate(wide >> 32), @truncate(wide >> 64) };
    if (!neg) {
        var carry: u64 = 0;
        var i: usize = 0;
        while (word + i < SUM_WORDS) : (i += 1) {
            const add: u64 = (if (i < 3) parts[i] else 0) + carry;
            const s = @as(u64, acc[word + i]) + add;
            acc[word + i] = @truncate(s);
            carry = s >> 32;
            if (i >= 3 and carry == 0) break;
        }
    } else {
        var borrow: u64 = 0;
        var i: usize = 0;
        while (word + i < SUM_WORDS) : (i += 1) {
            const sub: u64 = (if (i < 3) parts[i] else 0) + borrow;
            const cur = @as(u64, acc[word + i]);
            if (cur >= sub) {
                acc[word + i] = @truncate(cur - sub);
                borrow = 0;
            } else {
                acc[word + i] = @truncate(cur + (@as(u64, 1) << 32) - sub);
                borrow = 1;
            }
            if (i >= 3 and borrow == 0) break;
        }
    }
}

/// Add one finite double exactly (its zero contributes nothing — handled by the caller).
fn sumAddDouble(acc: *[SUM_WORDS]u32, x: f64) void {
    const bits: u64 = @bitCast(x);
    const neg = (bits >> 63) == 1;
    const biased = (bits >> 52) & 0x7FF;
    const frac = bits & 0xFFFFFFFFFFFFF;
    // Subnormal: mantissa = frac, LSB at 2^-1074 (bit 0). Normal: implicit bit
    // set, LSB at bit (biased - 1) of the scaled accumulator.
    const mantissa: u64 = if (biased == 0) frac else (frac | (@as(u64, 1) << 52));
    const bitpos: usize = if (biased == 0) 0 else @intCast(biased - 1);
    sumAddShifted(acc, mantissa, bitpos, neg);
}

/// Up to 64 bits of the magnitude starting at bit `start`.
fn sumReadBits(acc: *const [SUM_WORDS]u32, start: usize, n: u32) u64 {
    const w = start / 32;
    const off: u7 = @intCast(start % 32);
    var v: u128 = 0;
    var k: usize = 0;
    while (k < 3 and w + k < SUM_WORDS) : (k += 1) v |= @as(u128, acc[w + k]) << @as(u7, @intCast(k * 32));
    v >>= off;
    const mask: u128 = if (n >= 64) ~@as(u64, 0) else (@as(u128, 1) << @as(u7, @intCast(n))) - 1;
    return @truncate(v & mask);
}

/// Any set bit strictly below position `p`?
fn sumAnyBitBelow(acc: *const [SUM_WORDS]u32, p: usize) bool {
    const w = p / 32;
    const off = p % 32;
    var i: usize = 0;
    while (i < w) : (i += 1) if (acc[i] != 0) return true;
    if (off > 0 and w < SUM_WORDS) {
        const mask = (@as(u32, 1) << @as(u5, @intCast(off))) - 1;
        if (acc[w] & mask != 0) return true;
    }
    return false;
}

/// Convert the accumulator (exact sum × 2^1074, two's complement) to the nearest
/// f64 (ties to even); ±Infinity on overflow. Returns +0 for a zero magnitude
/// (the caller decides the zero sign). Mutates `acc` (negates in place if needed).
fn sumRoundToF64(acc: *[SUM_WORDS]u32) f64 {
    const neg = (acc[SUM_WORDS - 1] >> 31) == 1;
    if (neg) { // two's-complement negate → magnitude
        var carry: u64 = 1;
        for (acc) |*w| {
            const s = @as(u64, ~w.*) + carry;
            w.* = @truncate(s);
            carry = s >> 32;
        }
    }
    // Highest set bit.
    var msb: isize = -1;
    var wi: isize = SUM_WORDS - 1;
    while (wi >= 0) : (wi -= 1) {
        const w = acc[@intCast(wi)];
        if (w != 0) {
            msb = wi * 32 + (31 - @as(isize, @clz(w)));
            break;
        }
    }
    if (msb < 0) return 0; // zero magnitude
    const L: usize = @intCast(msb + 1);
    var mantissa: u64 = undefined;
    var shift: usize = undefined; // low bits dropped
    if (L <= 53) {
        mantissa = sumReadBits(acc, 0, 64);
        shift = 0;
    } else {
        shift = L - 53;
        const top54 = sumReadBits(acc, shift - 1, 54);
        const guard = top54 & 1;
        mantissa = top54 >> 1; // 53 bits
        const sticky = sumAnyBitBelow(acc, shift - 1);
        if (guard == 1 and (sticky or (mantissa & 1) == 1)) {
            mantissa += 1;
            if (mantissa == (@as(u64, 1) << 53)) { // carry out of 53 bits
                mantissa >>= 1;
                shift += 1;
            }
        }
    }
    const val = std.math.ldexp(@as(f64, @floatFromInt(mantissa)), @as(i32, @intCast(shift)) - 1074);
    return if (neg) -val else val;
}

const math_sum_precise_max_count: u64 = (@as(u64, 1) << 53) - 1;

pub fn mathSumPrecise(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    return mathSumPreciseWithElementLimit(ctx, this, args, math_sum_precise_max_count);
}

/// The explicit limit keeps the otherwise unreachable 2^53 - 1 boundary
/// testable without weakening the production cap or changing the JS surface.
pub fn mathSumPreciseWithElementLimit(ctx: *anyopaque, this: Value, args: []const Value, element_limit: u64) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const iterator_record = try self.getIteratorRecord(arg(args, 0));
    var sum_slots = [_]Value{ iterator_record.iterator, iterator_record.next_method, Value.undef(), Value.undef() };
    var sum_roots = interpreter.OperandRoots{ .values = &sum_slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &sum_roots;
    defer self.gc_operand_roots = sum_roots.previous;
    var acc = std.mem.zeroes([SUM_WORDS]u32);
    var count: u64 = 0;
    var has_nan = false;
    var has_pos_inf = false;
    var has_neg_inf = false;
    var all_neg_zero = true; // an exact-zero result is -0 only if every element was -0
    while (true) {
        sum_slots[2] = try self.callValueWithThis(sum_slots[1], &.{}, sum_slots[0]);
        if (!isRealObject(sum_slots[2])) return self.throwError("TypeError", "iterator.next() did not return an object");
        if ((try self.getProperty(sum_slots[2], "done")).toBoolean()) break;
        sum_slots[3] = try self.getProperty(sum_slots[2], "value");
        // Math.sumPrecise step 7.b.i: the bound precedes the Number check, so
        // even a non-Number value at this position produces the RangeError.
        if (count >= element_limit) {
            self.exception = try self.makeError("RangeError", "Math.sumPrecise: too many elements");
            self.iteratorCloseKeepingThrow(sum_slots[0]);
            try self.notifyDebuggerException(false);
            return error.Throw;
        }
        if (!sum_slots[3].isNumber()) {
            self.exception = try self.makeError("TypeError", "Math.sumPrecise: every element must be a Number");
            self.iteratorCloseKeepingThrow(sum_slots[0]);
            try self.notifyDebuggerException(false);
            return error.Throw;
        }
        count += 1;
        const x = sum_slots[3].asNum();
        if (std.math.isNan(x)) {
            has_nan = true;
            all_neg_zero = false;
            continue;
        }
        if (std.math.isInf(x)) {
            if (x > 0) has_pos_inf = true else has_neg_inf = true;
            all_neg_zero = false;
            continue;
        }
        if (!(x == 0 and std.math.signbit(x))) all_neg_zero = false;
        if (x != 0) sumAddDouble(&acc, x);
    }
    if (count == 0) return Value.num(-0.0);
    if (has_nan) return Value.num(std.math.nan(f64));
    if (has_pos_inf and has_neg_inf) return Value.num(std.math.nan(f64));
    if (has_pos_inf) return Value.num(std.math.inf(f64));
    if (has_neg_inf) return Value.num(-std.math.inf(f64));
    const result = sumRoundToF64(&acc);
    if (result == 0) return Value.num(if (all_neg_zero) -0.0 else 0.0);
    return Value.num(result);
}

pub fn mathClz32(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const n = try interp(ctx).toNumberV(arg(args, 0));
    return Value.num(@floatFromInt(@clz(Value.uint32FromF64(n))));
}

pub fn mathImul(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (needsTrailingArgRooting(args)) {
        const mark = try self.pushTempRoot(args[1]);
        defer self.restoreTempRoots(mark);
        const a: i32 = @bitCast(Value.uint32FromF64(try self.toNumberV(args[0])));
        const b: i32 = @bitCast(Value.uint32FromF64(try self.toNumberV(self.tempRoot(mark, args[1]))));
        return Value.num(@floatFromInt(a *% b));
    }
    const a: i32 = @bitCast(Value.uint32FromF64(try self.toNumberV(arg(args, 0))));
    const b: i32 = @bitCast(Value.uint32FromF64(try self.toNumberV(arg(args, 1))));
    return Value.num(@floatFromInt(a *% b));
}

// Per-thread: concurrent agents each get their own PRNG stream (a shared one
// would be a data race — bindings.md ruling). Seed lazily from OS entropy so
// independent processes/threads do not replay one fixed Math.random sequence.
threadlocal var math_prng_seeded = false;
threadlocal var math_prng = std.Random.DefaultPrng.init(0);

fn mathRandomSeed() u64 {
    var bytes: [8]u8 = undefined;
    agent.engineIo().randomSecure(&bytes) catch {
        const now: u64 = @bitCast(@as(i64, @intCast(std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds)));
        return 0x2545F4914F6CDD1D ^ now ^ @as(u64, @intCast(std.Thread.getCurrentId()));
    };
    return std.mem.readInt(u64, &bytes, .little);
}

fn mathRandomPrng() *std.Random.DefaultPrng {
    if (!math_prng_seeded) {
        math_prng = std.Random.DefaultPrng.init(mathRandomSeed());
        math_prng_seeded = true;
    }
    return &math_prng;
}

pub fn mathRandom(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    _ = args;
    return Value.num(mathRandomPrng().random().float(f64));
}

// ---- Object / Array ----------------------------------------------------

/// Own enumerable string keys of `o`, in spec order. Use the full
/// [[OwnPropertyKeys]] path so exotic own keys (String and TypedArray indices,
/// module namespace exports, Proxy traps, array dense elements) are included,
/// then filter through [[GetOwnProperty]] for the live enumerable bit.
pub fn ownEnumerableKeys(self: *Interpreter, o: *value.Object) HostError!Interpreter.OwnKeySnapshot {
    return ownEnumerablePropertyKeys(self, o, false);
}

/// Own enumerable string and (optionally) Symbol keys in exact
/// [[OwnPropertyKeys]] order. Structural comparison needs the Symbol-inclusive
/// form; Object.keys uses the string-only wrapper above. Both paths share the
/// same live proxy-aware [[GetOwnProperty]] enumerable check.
pub fn ownEnumerablePropertyKeys(
    self: *Interpreter,
    object: *value.Object,
    include_symbols: bool,
) HostError!Interpreter.OwnKeySnapshot {
    try self.checkRestricted(object);
    const object_value = Value.obj(object);
    const object_root = try self.pushTempRoot(object_value);
    defer self.restoreTempRoots(object_root);
    var snapshot = try self.objectOwnKeysList(object);
    errdefer snapshot.deinit();
    const keys = @constCast(snapshot.items);
    var count: usize = 0;
    for (snapshot.items) |k| {
        if (value.isPrivateKey(k) or value.isHiddenInternalKey(k)) continue;
        if (value.isRealSymbolKey(k) and !include_symbols) continue;
        const key_val = try self.keyToValue(k);
        const desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(object_root, object_value), key_val });
        if (desc.isObject() and (try self.getProperty(desc, "enumerable")).toBoolean()) {
            keys[count] = k;
            count += 1;
        }
    }
    snapshot.items = keys[0..count];
    return snapshot;
}

/// Own value of `key` on `o`, resolving an array index to its dense element.
fn ownValueOf(o: *value.Object, key: []const u8) Value {
    if (o.is_array) {
        if (arrayIndexOf(key)) |i| {
            if (o.denseElement(i)) |v| return v;
        }
    }
    return o.getOwn(key) orelse Value.undef();
}

const EnumKind = enum { key, value, key_value };

/// EnumerableOwnProperties(ToObject(arg), kind): snapshot own string keys, then —
/// per key, in order — re-check [[Enumerable]] live (a getter run for an earlier
/// key may have toggled it) and [[Get]] the value (running accessors).
fn enumerableOwnProperties(self: *Interpreter, arg0: Value, kind: EnumKind) HostError!Value {
    var o = try self.toObject(arg0); // RequireObjectCoercible + ToObject
    const ov: Value = Value.obj(o);
    const object_root = try self.pushTempRoot(ov);
    defer self.restoreTempRoots(object_root);
    const result = try self.newArray();
    const result_root = try self.pushTempRoot(result);
    const is_proxy = o.proxyHandler() != null or o.proxy_revoked;
    const is_module_ns = interpreter.isModuleNs(o);
    var key_snapshot = try self.objectOwnKeysList(o);
    defer key_snapshot.deinit();
    for (key_snapshot.items) |k| {
        if (value.isRealSymbolKey(k) or value.isHiddenInternalKey(k) or value.isPrivateKey(k)) continue;
        o = self.tempRoot(object_root, ov).asObj();
        // [[GetOwnProperty]] enumerable check, read live so an earlier getter's
        // mutation is observed; a key deleted in the meantime drops out.
        const enumerable = if (is_module_ns) blk: {
            const desc = try interpreter.moduleNsDesc(self, o, k);
            break :blk desc.isObject() and descBool(desc.asObj(), "enumerable", false);
        } else if (is_proxy) blk: {
            const key_val = try self.keyToValue(k);
            const desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(object_root, ov), key_val });
            break :blk desc.isObject() and (try self.getProperty(desc, "enumerable")).toBoolean();
        } else if (o.boxedPrimitive() != null and o.boxedPrimitive().?.isString()) blk: {
            // String exotic indices are enumerable own properties, "length" is
            // not, and ordinary properties added to the wrapper keep their attrs.
            if (std.mem.eql(u8, k, "length")) break :blk false;
            if (arrayIndexOf(k)) |idx| if (idx < Interpreter.utf16LenOfValue(o.boxedPrimitive().?))
                break :blk true;
            break :blk try self.enumerableOwnPropertyResult(o, k);
        } else if (o.is_array and !o.is_arguments and std.mem.eql(u8, k, "length"))
            // An Array's "length" is a non-enumerable own property (#118: TypedArray
            // "length" is an accessor on %TypedArray%.prototype, so any own "length"
            // installed on a TypedArray keeps its own enumerable attribute).
            false
        else
            try self.enumerableOwnPropertyResult(o, k);
        if (!enumerable) continue;
        if (kind == .key) {
            try self.tempRoot(result_root, result).asObj().appendElement(self.arena, try Value.strAlloc(self.arena, value.decodeStringKey(k)));
            continue;
        }
        const v = try self.getProperty(self.tempRoot(object_root, ov), k); // [[Get]] — runs an accessor getter
        if (kind == .value) {
            const v_root = try self.pushTempRoot(v);
            try self.tempRoot(result_root, result).asObj().appendElement(self.arena, self.tempRoot(v_root, v));
            self.restoreTempRoots(v_root);
        } else {
            const v_root = try self.pushTempRoot(v);
            const pair = try self.newArray();
            const pair_root = try self.pushTempRoot(pair);
            const key_val = try Value.strAlloc(self.arena, value.decodeStringKey(k));
            try self.tempRoot(pair_root, pair).asObj().appendElement(self.arena, key_val);
            try self.tempRoot(pair_root, pair).asObj().appendElement(self.arena, self.tempRoot(v_root, v));
            try self.tempRoot(result_root, result).asObj().appendElement(self.arena, self.tempRoot(pair_root, pair));
            self.restoreTempRoots(v_root);
        }
    }
    return self.tempRoot(result_root, result);
}

pub fn objectKeys(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (args.len > 0 and args[0].isObject()) try self.checkRestricted(args[0].asObj());
    return enumerableOwnProperties(self, arg(args, 0), .key);
}

pub fn objectValues(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (arg(args, 0).isNull() or arg(args, 0).isUndefined())
        return self.throwError("TypeError", "Object.values requires that input parameter not be null or undefined");
    if (args.len > 0 and args[0].isObject()) try self.checkRestricted(args[0].asObj());
    return enumerableOwnProperties(self, arg(args, 0), .value);
}

/// `Object.hasOwn(O, P)` — HasOwnProperty after ToObject(O) / ToPropertyKey(P).
/// The ergonomic replacement for `Object.prototype.hasOwnProperty.call`.
pub fn objectHasOwn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const key_arg = arg(args, 1);
    const key_arg_root = try self.pushTempRoot(key_arg);
    const o = try self.toObject(arg(args, 0));
    const object_root = try self.pushTempRoot(Value.obj(o));
    const scratch = self.scratch_allocator orelse self.arena;
    const key = try scratch.dupe(u8, try self.keyOf(self.tempRoot(key_arg_root, key_arg)));
    defer scratch.free(key);
    return Value.boolVal(try self.hasOwnPropertyResult(self.tempRoot(object_root, Value.obj(o)).asObj(), key));
}

pub fn objectAssign(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    // ToObject(target): null/undefined throw; a primitive boxes to a wrapper.
    if (arg(args, 0).isNull() or arg(args, 0).isUndefined())
        return self.throwError("TypeError", "Object.assign requires that input parameter not be null or undefined");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    // Root source arguments BEFORE toObject(args[0]) so boxing cannot move them.
    const sources_root = try self.pushTempRootSlice(if (args.len > 1) args[1..] else &.{});
    const to = try self.toObject(arg(args, 0));
    const to_v: Value = Value.obj(to);
    const target_root = try self.pushTempRoot(to_v);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        // A null/undefined source is skipped; other primitives ToObject.
        const source = self.tempRoot(sources_root + (i - 1), args[i]);
        if (source.isNull() or source.isUndefined()) continue;
        var from = try self.toObject(source);
        const src_v: Value = Value.obj(from);
        const source_root = try self.pushTempRoot(src_v);
        defer self.restoreTempRoots(source_root);
        const is_proxy = from.proxyHandler() != null or from.proxy_revoked;
        const is_module_ns = interpreter.isModuleNs(from);
        // Every enumerable own key — string AND symbol (private excluded) — is
        // copied, in [[OwnPropertyKeys]] order (array indices / String chars /
        // "length" / symbols all included).
        var key_snapshot = try self.objectOwnKeysList(from);
        defer key_snapshot.deinit();
        for (key_snapshot.items) |k| {
            from = self.tempRoot(source_root, src_v).asObj();
            if (value.isPrivateKey(k) or value.isHiddenInternalKey(k)) continue;
            // [[GetOwnProperty]] for the enumerable bit (proxy/module-ns/host-aware,
            // and a key dropped since the snapshot is skipped).
            const enumerable = if (is_module_ns) blk: {
                const desc = try interpreter.moduleNsDesc(self, from, k);
                break :blk desc.isObject() and descBool(desc.asObj(), "enumerable", false);
            } else if (is_proxy) blk: {
                const key_val = try self.keyToValue(k);
                const desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(source_root, src_v), key_val });
                break :blk desc.isObject() and (try self.getProperty(desc, "enumerable")).toBoolean();
            } else if (from.boxedPrimitive() != null and from.boxedPrimitive().?.isString()) blk: {
                // String exotic indices are enumerable own properties, "length" is
                // not, and ordinary own/symbol properties added to the wrapper
                // retain their own enumerable attributes.
                if (std.mem.eql(u8, k, "length")) break :blk false;
                if (arrayIndexOf(k)) |idx| if (idx < Interpreter.utf16LenOfValue(from.boxedPrimitive().?))
                    break :blk true;
                break :blk try self.enumerableOwnPropertyResult(from, k);
            } else if (from.is_array and !from.is_arguments and std.mem.eql(u8, k, "length"))
                false
            else
                try self.enumerableOwnPropertyResult(from, k);
            if (!enumerable) continue;
            // Get(from, key) runs a source getter, then Set(to, key, v, true) —
            // assignment to a read-only / non-extensible / setter-less target
            // property must throw, so force the throwing (strict) [[Set]].
            const v = try self.getProperty(self.tempRoot(source_root, src_v), k);
            const saved = self.strict;
            self.strict = true;
            self.setMember(self.tempRoot(target_root, to_v), k, v) catch |e| {
                self.strict = saved;
                return e;
            };
            self.strict = saved;
        }
    }
    return self.tempRoot(target_root, to_v);
}

pub fn objectEntries(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (arg(args, 0).isNull() or arg(args, 0).isUndefined())
        return self.throwError("TypeError", "Object.entries requires that input parameter not be null or undefined");
    if (args.len > 0 and args[0].isObject()) try self.checkRestricted(args[0].asObj());
    return enumerableOwnProperties(self, arg(args, 0), .key_value);
}

pub fn objectFromEntries(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const iterable = arg(args, 0);
    // RequireObjectCoercible(iterable): undefined/null throw.
    if (iterable.isNull() or iterable.isUndefined())
        return self.throwError("TypeError", "Object.fromEntries requires an iterable argument");
    const input_root = try self.pushTempRoot(iterable);
    defer self.restoreTempRoots(input_root);
    const result = try self.newObject();
    const result_root = try self.pushTempRoot(result);
    const iterator_record = try self.getIteratorRecord(self.tempRoot(input_root, iterable));
    const iterator_root = try self.pushTempRoot(iterator_record.iterator);
    const next_root = try self.pushTempRoot(iterator_record.next_method);
    const scratch = self.scratch_allocator orelse gc_mod.temporaryAllocator(self.arena);
    while (true) {
        const step_roots = self.gc_temp_roots.items.len;
        defer self.restoreTempRoots(step_roots);
        // IteratorStep: a next() that isn't callable / doesn't return an object
        // throws WITHOUT closing the iterator.
        const r = try self.callValueWithThis(self.tempRoot(next_root, iterator_record.next_method), &.{}, self.tempRoot(iterator_root, iterator_record.iterator));
        if (!isRealObject(r)) return self.throwError("TypeError", "iterator.next() did not return an object");
        const step_root = try self.pushTempRoot(r);
        if ((try self.getProperty(self.tempRoot(step_root, r), "done")).toBoolean()) break;
        const entry = try self.getProperty(self.tempRoot(step_root, r), "value");
        // AddEntriesFromIterable requires an ECMAScript Object (the engine's
        // Symbol/BigInt primitives are object-tagged). Create the throw
        // completion before IteratorClose so an abrupt `return()` cannot win.
        if (!isRealObject(entry)) {
            self.exception = try self.makeError("TypeError", "Object.fromEntries entry is not an object");
            self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, iterator_record.iterator));
            try self.notifyDebuggerException(false);
            return error.Throw;
        }
        // AddEntriesFromIterable: k = Get(entry,"0"); v = Get(entry,"1"); THEN the
        // adder does ToPropertyKey(k) + CreateDataPropertyOrThrow — so the key's
        // ToString runs AFTER reading "1", and an abrupt completion in any step
        // closes the iterator (keeping the original throw).
        const entry_root = try self.pushTempRoot(entry);
        const k_raw = self.getProperty(self.tempRoot(entry_root, entry), "0") catch |e| {
            self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, iterator_record.iterator));
            return e;
        };
        const key_root = try self.pushTempRoot(k_raw);
        const v = self.getProperty(self.tempRoot(entry_root, entry), "1") catch |e| {
            self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, iterator_record.iterator));
            return e;
        };
        const value_root = try self.pushTempRoot(v);
        // Coercion may run arbitrary JavaScript and relocate every continued
        // operand. Keep its primitive result alive while copying the key bytes.
        const primitive = self.toPropertyKeyValue(self.tempRoot(key_root, k_raw)) catch |e| {
            self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, iterator_record.iterator));
            return e;
        };
        const primitive_root = try self.pushTempRoot(primitive);
        const key = try scratch.dupe(u8, try self.keyOf(self.tempRoot(primitive_root, primitive)));
        defer scratch.free(key);
        // CreateDataPropertyOrThrow(result, key, v): an own data property —
        // NOT [[Set]], so a poisoned Object.prototype setter is never invoked.
        self.tempRoot(result_root, result).asObj().setOwn(self.arena, self.root_shape, key, self.tempRoot(value_root, v)) catch |e| {
            self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, iterator_record.iterator));
            return e;
        };
    }
    return self.tempRoot(result_root, result);
}

test "Object.fromEntries allocation failures release invocation roots and key scratch" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator, enable_gc: bool) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const Context = @import("context.zig").Context;
            const context = try Context.createWith(std.testing.allocator, .{ .enable_gc = enable_gc, .enable_jit = false });
            defer context.destroy();
            const entries = try context.evaluate("[['1',{marker:37}],['\\0é','kept']]");
            const saved_gc = gc_mod.setActiveContext(context);
            defer gc_mod.restoreActiveContext(saved_gc);
            var machine = context.interpreter();
            // Not registered with the Context, so nothing else releases the
            // interpreter-local caches a parse may create.
            defer machine.deinit();
            machine.arena = arena.allocator();
            machine.scratch_allocator = backing;
            machine.gc_safepoint_fn = null;
            defer {
                std.debug.assert(machine.gc_temp_roots.items.len == 0);
                std.debug.assert(machine.gc_env_roots.items.len == 0);
                std.debug.assert(machine.gc_tree_call_roots == null);
                std.debug.assert(machine.depth == 0);
                std.debug.assert(machine.env == &context.env);
            }
            const result = try objectFromEntries(&machine, Value.undef(), &.{entries});
            try std.testing.expectEqual(@as(f64, 37), result.asObj().getOwn("1").?.asObj().getOwn("marker").?.asNum());
            const encoded = try value.encodeStringKey(arena.allocator(), "\x00é");
            try std.testing.expectEqualStrings("kept", result.asObj().getOwn(encoded).?.asStr());
        }
    };
    const previous_heap = gc_mod.setActiveHeap(null);
    defer _ = gc_mod.setActiveHeap(previous_heap);
    for ([_]bool{ false, true }) |enable_gc|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{enable_gc});
}

pub fn arrayOf(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    // Array.of uses `this` as a constructor when it is one (so a subclass's
    // Array.of produces a subclass instance), via Construct(C, « len »).
    const len = args.len;
    const roots = try self.pushTempRoot(this);
    defer self.restoreTempRoots(roots);
    for (args) |v| _ = try self.pushTempRoot(v);
    const result: Value = if (interpreter.isConstructorValue(this))
        try self.construct(this, &.{Value.num(@floatFromInt(len))})
    else
        try self.newArray();
    const result_root = try self.pushTempRoot(result);
    for (args, 0..) |v, k| try createDataIndexOrThrow(self, self.tempRoot(result_root, result), k, self.tempRoot(roots + 1 + k, v));
    try setLengthOrThrow(self, self.tempRoot(result_root, result), len);
    return self.tempRoot(result_root, result);
}

/// `Array(...)` / `new Array(...)`: a single numeric argument is a length
/// (RangeError if not a valid array index count); otherwise the arguments become
/// the elements.
pub fn arrayConstructor(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const args_root = try self.pushTempRootSlice(args);
    defer self.restoreTempRoots(args_root);
    // Array [[Call]] uses the active constructor as NewTarget. Resolve its
    // prototype before ArrayCreate, preserving getters and moving callbacks.
    const target = if (self.new_target.isObject()) self.new_target else if (self.active_native) |callee| Value.obj(callee) else Value.undef();
    const proto = if (target.isObject()) try self.ctorRealmIntrinsicProto(target.asObj(), "Array") else null;
    const proto_root = try self.pushTempRoot(if (proto) |p| Value.obj(p) else Value.undef());
    const arr = try self.newArray();
    const arr_root = try self.pushTempRoot(arr);
    if (proto != null) {
        const live_proto = self.tempRoot(proto_root, Value.obj(proto.?));
        self.tempRoot(arr_root, arr).asObj().setProtoAtomic(live_proto.asObj());
    }
    if (args.len == 1 and self.tempRoot(args_root, args[0]).isNumber()) {
        const n = self.tempRoot(args_root, args[0]).asNum();
        if (n < 0 or @trunc(n) != n or n > 4294967295) return self.throwError("RangeError", "Array length must be a positive integer of safe magnitude.");
        // `new Array(len)` is a sparse array — length `len`, no elements (every
        // index a hole, so `0 in new Array(1)` is false and forEach/map skip
        // them). Only the logical length is set.
        try self.tempRoot(arr_root, arr).asObj().extendArrayLengthFloor(self.arena, @intFromFloat(n));
    } else {
        for (args, 0..) |v, i|
            try self.tempRoot(arr_root, arr).asObj().appendElement(self.arena, self.tempRoot(args_root + i, v));
    }
    return self.tempRoot(arr_root, arr);
}

/// `Object(...)` / `new Object(...)`: returns the argument coerced to an object
/// (a fresh `{}` for null/undefined; the object itself when already one).
pub fn objectConstructor(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    if (self.new_target.isObject()) {
        if (self.active_native) |callee| {
            if (self.new_target.asObj() != callee) {
                const proto = try self.ctorRealmIntrinsicProto(self.new_target.asObj(), "Object");
                const proto_root = try self.pushTempRoot(Value.obj(proto));
                defer self.restoreTempRoots(proto_root);
                const obj = (try self.newObject()).asObj();
                obj.setProtoAtomic(self.tempRoot(proto_root, Value.obj(proto)).asObj());
                return Value.obj(obj);
            }
        }
    }
    const v = arg(args, 0);
    if (v.isObject() and !v.asObj().is_bigint and !v.asObj().is_symbol) return v;
    if (v.isUndefined() or v.isNull()) {
        const proto = if (self.new_target.isObject()) try self.ctorRealmIntrinsicProto(self.new_target.asObj(), "Object") else null;
        const proto_root = try self.pushTempRoot(if (proto) |p| Value.obj(p) else Value.undef());
        defer self.restoreTempRoots(proto_root);
        const obj = (try self.newObject()).asObj();
        if (proto != null) obj.setProtoAtomic(self.tempRoot(proto_root, Value.obj(proto.?)).asObj());
        return Value.obj(obj);
    }
    return Value.obj(try self.toObject(v));
}

/// CreateDataPropertyOrThrow(O, ToString(k), v) — define an own enumerable,
/// writable, configurable data property; throw if [[DefineOwnProperty]] fails.
fn createDataIndexOrThrow(self: *Interpreter, target: Value, k: u64, v: Value) HostError!void {
    if (k <= std.math.maxInt(usize) and target.isObject() and target.asObj().is_array and target.asObj().accessorsMap() == null) {
        // Fast path: appending the next index of a plain dense Array. The helper
        // does the next-index check and append under `elements_lock`.
        if (try target.asObj().appendDataIndexIfDense(self.arena, @intCast(k), v)) return;
    }
    var key_buf: [24]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{d}", .{k}) catch unreachable;
    if (!target.isObject()) return self.throwError("TypeError", "Cannot create property on non-object");
    if (!try defineDescriptorResult(self, target.asObj(), key, .data(v)))
        return self.throwError("TypeError", "Cannot create property");
}

fn setLengthOrThrow(self: *Interpreter, target: Value, len: u64) HostError!void {
    const saved = self.strict;
    self.strict = true;
    defer self.strict = saved;
    try self.setMember(target, "length", Value.num(@floatFromInt(len)));
}

pub fn arrayFrom(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const C = this; // the receiver: a constructor when called as Array.from / subclass.use_ctor below
    const items = arg(args, 0);
    const map_fn = arg(args, 1);
    const this_arg = arg(args, 2);
    const constructor_root = try self.pushTempRoot(C);
    defer self.restoreTempRoots(constructor_root);
    const items_root = try self.pushTempRoot(items);
    const map_root = try self.pushTempRoot(map_fn);
    const this_root = try self.pushTempRoot(this_arg);
    var mapping = false;
    if (!map_fn.isUndefined()) {
        if (!map_fn.isCallable()) return self.throwError("TypeError", "Array.from requires that the second argument, when provided, be a function");
        mapping = true;
    }
    const use_ctor = interpreter.isConstructorValue(C);

    // GetMethod(items, @@iterator).
    var iter_method: Value = Value.undef();
    if (!items.isUndefined() and !items.isNull()) {
        if (self.wellKnownSymbolKey("iterator")) |ik| {
            const m = try self.getProperty(items, ik);
            if (!m.isUndefined() and !m.isNull()) {
                if (!m.isCallable()) return self.throwError("TypeError", "Array.from: @@iterator is not callable");
                iter_method = m;
            }
        }
    }

    if (!iter_method.isUndefined()) {
        const method_root = try self.pushTempRoot(iter_method);
        const result: Value = if (use_ctor) try self.construct(self.tempRoot(constructor_root, C), &.{}) else try self.newArray();
        const result_root = try self.pushTempRoot(result);
        // GetIteratorFromMethod(items, usingIterator): validate IsObject(it)
        // and read iterator.next ONCE before the loop (ECMA-262 §7.4.3).
        const it = try self.callValueWithThis(self.tempRoot(method_root, iter_method), &.{}, self.tempRoot(items_root, items));
        if (!isRealObject(it)) return self.throwError("TypeError", "Array.from: @@iterator did not return an object");
        const iterator_root = try self.pushTempRoot(it);
        const next_method = try self.getProperty(self.tempRoot(iterator_root, it), "next");
        const next_root = try self.pushTempRoot(next_method);
        var k: usize = 0;
        while (true) {
            const live_it = self.tempRoot(iterator_root, it);
            const live_next = self.tempRoot(next_root, next_method);
            const v = if (interpreter.builtinCursorIterator(live_it, live_next)) |cursor|
                try interpreter.builtinCursorIterStep(self, cursor) orelse break
            else step: {
                const res = try self.callResolvedMethod(live_it, "next", live_next, &.{}, .none);
                if (!isRealObject(res)) return self.throwError("TypeError", "iterator result is not an object");
                const step_root = try self.pushTempRoot(res);
                defer self.restoreTempRoots(step_root);
                if ((try self.getProperty(res, "done")).toBoolean()) break;
                break :step try self.getProperty(self.tempRoot(step_root, res), "value");
            };
            const v_root = try self.pushTempRoot(v);
            defer self.restoreTempRoots(v_root);
            const mapped: Value = if (mapping) self.callValueWithThis(self.tempRoot(map_root, map_fn), &.{ self.tempRoot(v_root, v), Value.num(@floatFromInt(k)) }, self.tempRoot(this_root, this_arg)) catch |e| {
                self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, it));
                return e;
            } else self.tempRoot(v_root, v);
            self.setTempRoot(v_root, mapped);
            createDataIndexOrThrow(self, self.tempRoot(result_root, result), k, self.tempRoot(v_root, mapped)) catch |e| {
                self.iteratorCloseKeepingThrow(self.tempRoot(iterator_root, it));
                return e;
            };
            k += 1;
        }
        try setLengthOrThrow(self, self.tempRoot(result_root, result), k);
        return self.tempRoot(result_root, result);
    }

    // Not iterable: ToObject(items), then copy indices 0..LengthOfArrayLike-1
    // via [[Get]]. ToObject would reject a nullish `items` with its generic
    // message; name the method instead, as JSC does.
    if (items.isUndefined() or items.isNull())
        return self.throwError("TypeError", "Array.from requires an array-like object - not null or undefined");
    const array_like = try self.toObject(self.tempRoot(items_root, items));
    const array_like_root = try self.pushTempRoot(Value.obj(array_like));
    // LengthOfArrayLike = ToLength(Get(arrayLike,"length")), clamped to
    // 2^53-1. `interpreter.toLen` intentionally caps at array-index range, which
    // would turn Infinity into a valid Array length here instead of letting
    // ArrayCreate/new Array reject it.
    const raw_len = try self.toNumberV(try self.getProperty(self.tempRoot(array_like_root, Value.obj(array_like)), "length"));
    const to_length: f64 = if (std.math.isNan(raw_len) or raw_len <= 0) 0 else @min(@trunc(raw_len), 9007199254740991.0);
    if (!use_ctor and to_length > 4294967295.0) return self.throwError("RangeError", "Array.from: invalid array length");
    const len: u64 = @intFromFloat(to_length);
    const result: Value = if (use_ctor) try self.construct(self.tempRoot(constructor_root, C), &.{Value.num(to_length)}) else try self.newArray();
    const result_root = try self.pushTempRoot(result);
    var i: u64 = 0;
    while (i < len) : (i += 1) {
        if ((i & 1023) == 0) {
            if (self.stop_flag) |stop| if (stop.load(.monotonic))
                return self.throwError("Error", "worker terminated");
            try self.serviceVmTraps();
        }
        var key_buf: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}", .{i}) catch unreachable;
        const v = try self.getProperty(self.tempRoot(array_like_root, Value.obj(array_like)), key);
        const mapped_root = try self.pushTempRoot(v);
        defer self.restoreTempRoots(mapped_root);
        const mapped: Value = if (mapping) try self.callValueWithThis(self.tempRoot(map_root, map_fn), &.{ self.tempRoot(mapped_root, v), Value.num(@floatFromInt(i)) }, self.tempRoot(this_root, this_arg)) else self.tempRoot(mapped_root, v);
        self.setTempRoot(mapped_root, mapped);
        try createDataIndexOrThrow(self, self.tempRoot(result_root, result), i, self.tempRoot(mapped_root, mapped));
    }
    try setLengthOrThrow(self, self.tempRoot(result_root, result), len);
    return self.tempRoot(result_root, result);
}

/// `Array.fromAsync(asyncItems, mapfn, thisArg)` — ES2024. Returns a promise of
/// an array built asynchronously by iterating Symbol.asyncIterator, a sync
/// iterable (each yielded value awaited), or an array-like (each element
/// awaited), using true promise continuations so pending promises settle
/// properly without synchronous blocking.
pub fn arrayFromAsync(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const pobj = try promise.newPromise(self);
    var slots = [_]Value{ Value.obj(pobj), this, arg(args, 0), arg(args, 1), arg(args, 2) };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;
    const result = arrayFromAsyncImpl(self, slots[0], slots[1], slots[2], slots[3], slots[4]) catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            try promise.reject(self, promise.promiseOf(slots[0]).?, reason);
            return slots[0];
        }
        return e;
    };
    switch (result) {
        .immediate => |v| try promise.resolve(self, promise.promiseOf(slots[0]).?, v),
        .scheduled => {},
    }
    return slots[0];
}

const FromAsyncOutcome = union(enum) {
    immediate: Value,
    scheduled,
};

// State object internal element layout for Array.fromAsync continuations:
// 0: out_promise, 1: result, 2: src (iterator or array_like), 3: next_method,
// 4: mapfn, 5: this_arg, 6: k (f64 exact u64 <= 2^53-1), 7: mode (0=sync, 1=async, 2=array_like),
// 8: array_like_len (f64), 9: mapping (bool), 10: step (0=next, 1=value, 2=mapped, 3=closing),
// 11: saved_reason, 12: fulfill_cb, 13: reject_cb.
const FA_OUT_PROMISE = 0;
const FA_RESULT = 1;
const FA_SRC = 2;
const FA_NEXT_METHOD = 3;
const FA_MAPFN = 4;
const FA_THIS_ARG = 5;
const FA_K = 6;
const FA_MODE = 7;
const FA_LEN = 8;
const FA_MAPPING = 9;
const FA_STEP = 10;
const FA_REASON = 11;
const FA_FULFILL_CB = 12;
const FA_REJECT_CB = 13;

fn arrayFromAsyncImpl(self: *Interpreter, out_promise: Value, C: Value, items: Value, mapfn: Value, this_arg: Value) HostError!FromAsyncOutcome {
    // Slots: 0=out_promise, 1=C, 2=items, 3=mapfn, 4=this_arg, 5=method,
    // 6=result, 7=it/array_like, 8=next_method, 9=state.
    var slots = [_]Value{
        out_promise,   C,             items,         mapfn,
        this_arg,      Value.undef(), Value.undef(), Value.undef(),
        Value.undef(), Value.undef(),
    };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    var mapping = false;
    if (!slots[3].isUndefined()) {
        if (!slots[3].isCallable()) return self.throwError("TypeError", "Array.fromAsync requires that the second argument, when provided, be a function");
        mapping = true;
    }
    const use_ctor = interpreter.isConstructorValue(slots[1]);

    // GetMethod(items, @@asyncIterator), else GetMethod(items, @@iterator).
    var is_async = false;
    var has_method = false;
    if (!slots[2].isUndefined() and !slots[2].isNull()) {
        if (self.wellKnownSymbolKey("asyncIterator")) |ak| {
            const m = try self.getProperty(slots[2], ak);
            if (!m.isUndefined() and !m.isNull()) {
                if (!m.isCallable()) return self.throwError("TypeError", "Array.fromAsync: @@asyncIterator is not callable");
                slots[5] = m;
                is_async = true;
                has_method = true;
            }
        }
        if (!has_method) {
            if (self.wellKnownSymbolKey("iterator")) |ik| {
                const m = try self.getProperty(slots[2], ik);
                if (!m.isUndefined() and !m.isNull()) {
                    if (!m.isCallable()) return self.throwError("TypeError", "Array.fromAsync: @@iterator is not callable");
                    slots[5] = m;
                    has_method = true;
                }
            }
        }
    }

    if (has_method) {
        // ECMA-262 §23.1.2.2 steps 3.f-h: GetIteratorFromMethod (validate object
        // + cache `next`) BEFORE Construct(C). For sync iterators, wrap via
        // CreateAsyncFromSyncIterator so `done: true` `.value` getters/Promises
        // and AsyncIteratorClose on abrupt completion follow the spec (#119).
        slots[7] = try self.callValueWithThis(slots[5], &.{}, slots[2]);
        if (!isRealObject(slots[7])) return self.throwError("TypeError", "Array.fromAsync: iterator method did not return an object");
        slots[8] = try self.getProperty(slots[7], "next");
        if (!is_async) {
            slots[7] = try self.makeAsyncFromSyncIterator(slots[7], slots[8]);
            slots[8] = try self.getProperty(slots[7], "next");
        }
        slots[6] = if (use_ctor) try self.construct(slots[1], &.{}) else try self.newArray();
        slots[9] = try createFromAsyncState(self, slots[0], slots[6], slots[7], slots[8], slots[3], slots[4], 1, 0, mapping);
        try fromAsyncPumpNext(self, slots[9]);
        return .scheduled;
    }

    // Not iterable: ToObject(items), await each index 0..length-1 asynchronously.
    slots[7] = Value.obj(try self.toObject(slots[2]));
    const raw_len = try self.toNumberV(try self.getProperty(slots[7], "length"));
    const to_length: f64 = if (std.math.isNan(raw_len) or raw_len <= 0) 0 else @min(@trunc(raw_len), 9007199254740991.0);
    if (!use_ctor and to_length > 4294967295.0) return self.throwError("RangeError", "Array.fromAsync: invalid array length");
    slots[6] = if (use_ctor) try self.construct(slots[1], &.{Value.num(to_length)}) else try self.newArray();
    if (to_length == 0) {
        try setLengthOrThrow(self, slots[6], 0);
        return .{ .immediate = slots[6] };
    }
    slots[9] = try createFromAsyncState(self, slots[0], slots[6], slots[7], Value.undef(), slots[3], slots[4], 2, to_length, mapping);
    try fromAsyncPumpNext(self, slots[9]);
    return .scheduled;
}

fn createFromAsyncState(
    self: *Interpreter,
    out_promise: Value,
    result: Value,
    src: Value,
    next_method: Value,
    mapfn: Value,
    this_arg: Value,
    mode: u8,
    array_like_len: f64,
    mapping: bool,
) HostError!Value {
    var slots = [_]Value{
        out_promise,   result,        src,           next_method,
        mapfn,         this_arg,      Value.undef(), Value.undef(),
        Value.undef(),
    };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const realm_pd: ?*anyopaque = @ptrCast(interpreter.rootEnv(self.env));
    const fulfill_cb = try gc_mod.allocObj(self.arena);
    fulfill_cb.* = .{ .native = fromAsyncFulfillFn, .private_data = realm_pd };
    slots[6] = Value.obj(fulfill_cb);

    const reject_cb = try gc_mod.allocObj(self.arena);
    reject_cb.* = .{ .native = fromAsyncRejectFn, .private_data = realm_pd };
    slots[7] = Value.obj(reject_cb);

    const state = try gc_mod.allocObj(self.arena);
    state.* = .{};
    slots[8] = Value.obj(state);

    const init_items = [_]Value{
        slots[0],                 slots[1],                 slots[2],                 slots[3],
        slots[4],                 slots[5],                 Value.num(0),             Value.num(@floatFromInt(mode)),
        Value.num(array_like_len), Value.boolVal(mapping),  Value.num(0),             Value.undef(),
        slots[6],                 slots[7],
    };
    for (init_items) |item| {
        try slots[8].asObj().appendInternalElement(self.arena, item);
    }
    return slots[8];
}

fn fromAsyncAwait(self: *Interpreter, state_v: Value, awaited: Value, step: u8) HostError!void {
    var slots = [_]Value{ state_v, awaited, Value.undef() };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    _ = slots[0].asObj().setElementAt(FA_STEP, Value.num(@floatFromInt(step)));
    const resolved = interpreter.promiseResolveValue(self, slots[1]) catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            switch (step) {
                0 => try fromAsyncRejectOut(self, slots[0], reason),
                1, 2 => try fromAsyncCloseAndReject(self, slots[0], reason),
                3 => {
                    const saved = slots[0].asObj().elementAt(FA_REASON) orelse reason;
                    try fromAsyncRejectOut(self, slots[0], saved);
                },
                else => try fromAsyncRejectOut(self, slots[0], reason),
            }
            return;
        }
        return e;
    };
    slots[2] = resolved;
    const st = slots[0].asObj();
    const on_f = st.elementAt(FA_FULFILL_CB) orelse Value.undef();
    const on_r = st.elementAt(FA_REJECT_CB) orelse Value.undef();
    try promise.performThenDetached(self, promise.promiseOf(slots[2]).?, on_f, on_r, slots[0]);
}

fn fromAsyncRejectOut(self: *Interpreter, state_v: Value, reason: Value) HostError!void {
    var slots = [_]Value{ state_v, reason };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;
    const out_p = promise.promiseOf(slots[0].asObj().elementAt(FA_OUT_PROMISE) orelse return) orelse return;
    try promise.reject(self, out_p, slots[1]);
}

fn fromAsyncCloseAndReject(self: *Interpreter, state_v: Value, reason: Value) HostError!void {
    var slots = [_]Value{ state_v, reason, Value.undef() };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const mode: u8 = @intFromFloat((slots[0].asObj().elementAt(FA_MODE) orelse Value.num(2)).toNumber());
    if (mode == 0) {
        // Sync iterator close preserving original rejection reason.
        const it = slots[0].asObj().elementAt(FA_SRC) orelse Value.undef();
        self.exception = slots[1];
        self.iteratorCloseKeepingThrow(it);
        const kept = self.exception;
        self.exception = Value.undef();
        try fromAsyncRejectOut(self, slots[0], kept);
        return;
    }
    if (mode == 1) {
        // AsyncIteratorClose on abrupt completion: invoke return() if present
        // and await it, then always reject with the original reason.
        const it = slots[0].asObj().elementAt(FA_SRC) orelse Value.undef();
        const ret_m = self.getProperty(it, "return") catch |e| {
            if (e == error.Throw) {
                self.exception = Value.undef();
                try fromAsyncRejectOut(self, slots[0], slots[1]);
                return;
            }
            return e;
        };
        if (ret_m.isUndefined() or ret_m.isNull() or !ret_m.isCallable()) {
            try fromAsyncRejectOut(self, slots[0], slots[1]);
            return;
        }
        const live_it = slots[0].asObj().elementAt(FA_SRC) orelse Value.undef();
        const ret_res = self.callValueWithThis(ret_m, &.{}, live_it) catch |e| {
            if (e == error.Throw) {
                self.exception = Value.undef();
                try fromAsyncRejectOut(self, slots[0], slots[1]);
                return;
            }
            return e;
        };
        slots[2] = ret_res;
        _ = slots[0].asObj().setElementAt(FA_REASON, slots[1]);
        try fromAsyncAwait(self, slots[0], slots[2], 3);
        return;
    }
    try fromAsyncRejectOut(self, slots[0], slots[1]);
}

fn fromAsyncFinish(self: *Interpreter, state_v: Value, k: u64) HostError!void {
    var slots = [_]Value{ state_v, Value.undef() };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const result_arr = slots[0].asObj().elementAt(FA_RESULT) orelse return;
    setLengthOrThrow(self, result_arr, k) catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            try fromAsyncRejectOut(self, slots[0], reason);
            return;
        }
        return e;
    };
    const st = slots[0].asObj();
    const out_p = promise.promiseOf(st.elementAt(FA_OUT_PROMISE) orelse return) orelse return;
    const final_res = st.elementAt(FA_RESULT) orelse Value.undef();
    try promise.resolve(self, out_p, final_res);
}

fn fromAsyncPumpNext(self: *Interpreter, state_v: Value) HostError!void {
    var slots = [_]Value{ state_v, Value.undef(), Value.undef() };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const st0 = slots[0].asObj();
    const mode: u8 = @intFromFloat((st0.elementAt(FA_MODE) orelse Value.num(0)).toNumber());
    const k: u64 = @intFromFloat((st0.elementAt(FA_K) orelse Value.num(0)).toNumber());

    if (mode == 2) {
        const len: u64 = @intFromFloat((st0.elementAt(FA_LEN) orelse Value.num(0)).toNumber());
        if (k >= len) {
            try fromAsyncFinish(self, slots[0], k);
            return;
        }
        var key_buf: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}", .{k}) catch unreachable;
        const src = st0.elementAt(FA_SRC) orelse Value.undef();
        const raw_v = self.getProperty(src, key) catch |e| {
            if (e == error.Throw) {
                const reason = self.exception;
                self.exception = Value.undef();
                try fromAsyncRejectOut(self, slots[0], reason);
                return;
            }
            return e;
        };
        slots[1] = raw_v;
        try fromAsyncAwait(self, slots[0], slots[1], 1);
        return;
    }

    const it = st0.elementAt(FA_SRC) orelse Value.undef();
    const next_method = st0.elementAt(FA_NEXT_METHOD) orelse Value.undef();
    const next_res = self.callResolvedMethod(it, "next", next_method, &.{}, .none) catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            try fromAsyncRejectOut(self, slots[0], reason);
            return;
        }
        return e;
    };
    slots[1] = next_res;

    if (mode == 1) {
        // Async iterator: await the result of next().
        try fromAsyncAwait(self, slots[0], slots[1], 0);
        return;
    }

    // Sync iterator: validate object, check done, extract value, and await value.
    if (!isRealObject(slots[1])) {
        const err = self.throwError("TypeError", "Array.fromAsync: iterator result is not an object");
        if (err == error.Throw) {
            const r = self.exception;
            self.exception = Value.undef();
            try fromAsyncRejectOut(self, slots[0], r);
            return;
        }
        return err;
    }
    const done_v = self.getProperty(slots[1], "done") catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            try fromAsyncRejectOut(self, slots[0], reason);
            return;
        }
        return e;
    };
    if (done_v.toBoolean()) {
        try fromAsyncFinish(self, slots[0], k);
        return;
    }
    const val = self.getProperty(slots[1], "value") catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            try fromAsyncRejectOut(self, slots[0], reason);
            return;
        }
        return e;
    };
    slots[2] = val;
    try fromAsyncAwait(self, slots[0], slots[2], 1);
}

fn fromAsyncStoreAndAdvance(self: *Interpreter, state_v: Value, val: Value) HostError!void {
    var slots = [_]Value{ state_v, val };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const st = slots[0].asObj();
    const k: u64 = @intFromFloat((st.elementAt(FA_K) orelse Value.num(0)).toNumber());
    const result_arr = st.elementAt(FA_RESULT) orelse return;
    createDataIndexOrThrow(self, result_arr, k, slots[1]) catch |e| {
        if (e == error.Throw) {
            const reason = self.exception;
            self.exception = Value.undef();
            try fromAsyncCloseAndReject(self, slots[0], reason);
            return;
        }
        return e;
    };
    _ = slots[0].asObj().setElementAt(FA_K, Value.num(@floatFromInt(k + 1)));
    try fromAsyncPumpNext(self, slots[0]);
}

fn fromAsyncFulfillFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const settled = arg(args, 0);
    const state_v = arg(args, 1);
    if (!state_v.isObject()) return Value.undef();

    var slots = [_]Value{ state_v, settled, Value.undef() };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const st0 = slots[0].asObj();
    const step: u8 = @intFromFloat((st0.elementAt(FA_STEP) orelse Value.num(0)).toNumber());
    const k: u64 = @intFromFloat((st0.elementAt(FA_K) orelse Value.num(0)).toNumber());
    const mapping = (st0.elementAt(FA_MAPPING) orelse Value.boolVal(false)).toBoolean();

    switch (step) {
        0 => {
            // Async iterator next() resolved.
            if (!isRealObject(slots[1])) {
                const err = self.throwError("TypeError", "Array.fromAsync: iterator result is not an object");
                if (err == error.Throw) {
                    const r = self.exception;
                    self.exception = Value.undef();
                    try fromAsyncRejectOut(self, slots[0], r);
                    return Value.undef();
                }
                return err;
            }
            const done_v = self.getProperty(slots[1], "done") catch |e| {
                if (e == error.Throw) {
                    const r = self.exception;
                    self.exception = Value.undef();
                    try fromAsyncRejectOut(self, slots[0], r);
                    return Value.undef();
                }
                return e;
            };
            if (done_v.toBoolean()) {
                try fromAsyncFinish(self, slots[0], k);
                return Value.undef();
            }
            const val = self.getProperty(slots[1], "value") catch |e| {
                if (e == error.Throw) {
                    const r = self.exception;
                    self.exception = Value.undef();
                    try fromAsyncRejectOut(self, slots[0], r);
                    return Value.undef();
                }
                return e;
            };
            slots[2] = val;
            if (mapping) {
                const st = slots[0].asObj();
                const mapfn = st.elementAt(FA_MAPFN) orelse Value.undef();
                const this_arg = st.elementAt(FA_THIS_ARG) orelse Value.undef();
                const mv = self.callValueWithThis(mapfn, &.{ slots[2], Value.num(@floatFromInt(k)) }, this_arg) catch |e| {
                    if (e == error.Throw) {
                        const r = self.exception;
                        self.exception = Value.undef();
                        try fromAsyncCloseAndReject(self, slots[0], r);
                        return Value.undef();
                    }
                    return e;
                };
                slots[2] = mv;
                try fromAsyncAwait(self, slots[0], slots[2], 2);
                return Value.undef();
            }
            try fromAsyncStoreAndAdvance(self, slots[0], slots[2]);
            return Value.undef();
        },
        1 => {
            // Sync iterator value or array-like element resolved.
            if (mapping) {
                const st = slots[0].asObj();
                const mapfn = st.elementAt(FA_MAPFN) orelse Value.undef();
                const this_arg = st.elementAt(FA_THIS_ARG) orelse Value.undef();
                const mv = self.callValueWithThis(mapfn, &.{ slots[1], Value.num(@floatFromInt(k)) }, this_arg) catch |e| {
                    if (e == error.Throw) {
                        const r = self.exception;
                        self.exception = Value.undef();
                        try fromAsyncCloseAndReject(self, slots[0], r);
                        return Value.undef();
                    }
                    return e;
                };
                slots[2] = mv;
                try fromAsyncAwait(self, slots[0], slots[2], 2);
                return Value.undef();
            }
            try fromAsyncStoreAndAdvance(self, slots[0], slots[1]);
            return Value.undef();
        },
        2 => {
            // mapfn result resolved.
            try fromAsyncStoreAndAdvance(self, slots[0], slots[1]);
            return Value.undef();
        },
        3 => {
            // AsyncIteratorClose return() settled: reject with saved reason.
            const reason = slots[0].asObj().elementAt(FA_REASON) orelse Value.undef();
            try fromAsyncRejectOut(self, slots[0], reason);
            return Value.undef();
        },
        else => return Value.undef(),
    }
}

fn fromAsyncRejectFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const reason = arg(args, 0);
    const state_v = arg(args, 1);
    if (!state_v.isObject()) return Value.undef();

    var slots = [_]Value{ state_v, reason };
    var roots = interpreter.OperandRoots{ .values = &slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;

    const st0 = slots[0].asObj();
    const step: u8 = @intFromFloat((st0.elementAt(FA_STEP) orelse Value.num(0)).toNumber());
    switch (step) {
        0 => try fromAsyncRejectOut(self, slots[0], slots[1]),
        1, 2 => try fromAsyncCloseAndReject(self, slots[0], slots[1]),
        3 => {
            const saved = st0.elementAt(FA_REASON) orelse slots[1];
            try fromAsyncRejectOut(self, slots[0], saved);
        },
        else => try fromAsyncRejectOut(self, slots[0], slots[1]),
    }
    return Value.undef();
}

pub fn identity1(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    return arg(args, 0);
}

pub fn arrayIsArray(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.boolVal(try isArrayValue(interp(ctx), arg(args, 0)));
}

pub fn isArrayValue(self: *Interpreter, v: Value) HostError!bool {
    if (!v.isObject()) return false;
    var o = v.asObj();
    while (true) {
        if (o.proxy_revoked) return self.throwError("TypeError", "Cannot perform 'IsArray' on a revoked proxy");
        if (o.proxyHandler() != null) {
            o = o.proxyTarget() orelse return self.throwError("TypeError", "Cannot perform 'IsArray' on a revoked proxy");
            continue;
        }
        // The arguments exotic object is array-like but not an Array.
        return o.is_array and !o.is_arguments;
    }
}

pub fn mapFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    // Map/WeakMap are constructors only: a plain call (`Map()`) throws.
    if (ip.new_target.isUndefined()) return ip.throwError("TypeError", "Constructor Map/WeakMap requires 'new'");
    return ip.makeMap(arg(args, 0));
}

pub fn weakMapFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    if (ip.new_target.isUndefined()) return ip.throwError("TypeError", "Constructor Map/WeakMap requires 'new'");
    return ip.makeWeakMap(arg(args, 0));
}

pub fn setFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    if (ip.new_target.isUndefined()) return ip.throwError("TypeError", "Constructor Set/WeakSet requires 'new'");
    return ip.makeSet(arg(args, 0));
}

pub fn weakSetFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const ip = interp(ctx);
    if (ip.new_target.isUndefined()) return ip.throwError("TypeError", "Constructor Set/WeakSet requires 'new'");
    return ip.makeWeakSet(arg(args, 0));
}

/// `RegExp(pattern, flags)` / `new RegExp(...)`.
pub fn regExpFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    // Slots: 0=a0, 1=flags_arg, 2=new_target, 3=resolved_proto,
    // 4=pv/pattern_str, 5=fv/flags_str.
    const active_fn = if (self.active_native) |nf| Value.obj(nf) else (self.env.get("RegExp") orelse Value.undef());
    var re_slots = [_]Value{
        arg(args, 0),
        arg(args, 1),
        if (self.new_target.isUndefined()) active_fn else self.new_target,
        Value.undef(),
        Value.undef(),
        Value.undef(),
    };
    var re_roots = interpreter.OperandRoots{ .values = &re_slots, .previous = self.gc_operand_roots };
    self.gc_operand_roots = &re_roots;
    defer self.gc_operand_roots = re_roots.previous;

    const pattern_is_regexp = try self.isRegExp(re_slots[0]);

    if (self.new_target.isUndefined() and pattern_is_regexp and re_slots[1].isUndefined()) {
        const ctor = try self.getProperty(re_slots[0], "constructor");
        if (value.strictEquals(ctor, re_slots[2])) return re_slots[0];
    }

    var str_scratch = self.stringScratch();
    defer str_scratch.deinit();
    var internal_pattern: ?[]const u8 = null;
    var internal_flags: ?[]const u8 = null;
    var use_raw_values = false;
    if (re_slots[0].isObject() and re_slots[0].asObj().behavior.is_regex) {
        // Duplicate before `new.target.prototype` lookup or `flags.toString()`
        // can invoke `a0.compile(...)` and free its owned regex buffers.
        internal_pattern = try str_scratch.allocator().dupe(u8, re_slots[0].asObj().regexSource());
        internal_flags = try str_scratch.allocator().dupe(u8, re_slots[0].asObj().regexFlags());
    } else if (pattern_is_regexp) {
        // ECMA-262 §22.2.3.1 step 7: Get(pattern, "source") and (if flags is
        // undefined) Get(pattern, "flags") happen BEFORE RegExpAlloc(newTarget).
        re_slots[4] = try self.getProperty(re_slots[0], "source");
        re_slots[5] = if (!re_slots[1].isUndefined()) re_slots[1] else try self.getProperty(re_slots[0], "flags");
        use_raw_values = true;
    } else {
        re_slots[4] = re_slots[0];
        re_slots[5] = re_slots[1];
        use_raw_values = true;
    }

    // ECMA-262 §22.2.3.1 step 8: RegExpAlloc(newTarget) resolves
    // GetPrototypeFromConstructor(newTarget, "%RegExp.prototype%") ONCE.
    if (self.new_target.isObject()) {
        const proto = try self.ctorRealmIntrinsicProto(re_slots[2].asObj(), "RegExp");
        re_slots[3] = Value.obj(proto);
    }

    // RegExpInitialize (22.2.3.1): the pattern/flags VALUES may be undefined,
    // which maps to "" (not ToString(undefined) = "undefined").
    const pattern: []const u8 = if (internal_pattern) |p|
        p
    else if (re_slots[4].isUndefined())
        ""
    else
        try self.toStringWtf8RootedIn(str_scratch.allocator(), re_slots[4], &re_slots[4]);
    const flags: []const u8 = if (!use_raw_values and re_slots[1].isUndefined())
        internal_flags.?
    else if (use_raw_values)
        (if (re_slots[5].isUndefined()) "" else try self.toStringWtf8RootedIn(str_scratch.allocator(), re_slots[5], &re_slots[5]))
    else
        try self.toStringWtf8RootedIn(str_scratch.allocator(), re_slots[1], &re_slots[5]);
    const resolved_proto: ?*value.Object = if (re_slots[3].isObject()) re_slots[3].asObj() else null;
    return self.makeRegexWithProto(pattern, flags, resolved_proto);
}

pub fn objectGetPrototypeOf(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const v = arg(args, 0);
    if (v.isObject()) {
        const o = v.asObj();
        if (o.proxyHandler() != null or o.proxy_revoked) return self.proxyGetProto(o);
        // [[GetPrototypeOf]]: a callable with no explicit prototype reports
        // %Function.prototype% (every function inherits it).
        if (self.effectiveProto(o)) |p| return Value.obj(p);
        return Value.nul();
    }
    // ES2015+: ToObject(O) — null/undefined throw a TypeError; a primitive boxes
    // to its wrapper, so `Object.getPrototypeOf(0) === Number.prototype`.
    const boxed = try self.toObject(v);
    if (self.effectiveProto(boxed)) |p| return Value.obj(p);
    return Value.nul();
}

pub fn objectCreate(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const proto_arg = arg(args, 0);
    const props_arg = arg(args, 1);
    if (!proto_arg.isNull() and !isRealObject(proto_arg))
        return self.throwError("TypeError", "Object prototype may only be an Object or null.");
    const roots = try self.pushTempRootSlice(&.{ proto_arg, props_arg, Value.undef() });
    defer self.restoreTempRoots(roots);
    const object = try self.newObject();
    self.setTempRoot(roots + 2, object);
    const live_proto = self.tempRoot(roots, proto_arg);
    self.tempRoot(roots + 2, object).asObj().setPrototypeStateAtomic(if (live_proto.isObject()) live_proto.asObj() else null);
    // The optional second argument is a Properties object processed exactly like
    // `Object.defineProperties` (skipped only when undefined).
    if (!self.tempRoot(roots + 1, props_arg).isUndefined()) {
        try applyProperties(self, self.tempRoot(roots + 2, object).asObj(), self.tempRoot(roots + 1, props_arg));
    }
    return self.tempRoot(roots + 2, object);
}

pub fn objectDefineProperty(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const target = arg(args, 0);
    if (!isRealObject(target)) return self.throwError("TypeError", "Properties can only be defined on Objects.");
    try self.checkRestricted(target.asObj());
    const target_root = try self.pushTempRoot(target);
    defer self.restoreTempRoots(target_root);
    const desc_root = try self.pushTempRoot(arg(args, 2));
    const key = try self.keyOf(arg(args, 1));
    const desc = self.tempRoot(desc_root, arg(args, 2));
    // ToPropertyDescriptor requires an Object — a BigInt or Symbol value (boxed
    // as an object internally) is a primitive and must be rejected.
    if (!isRealObject(desc)) return self.throwError("TypeError", "Property description must be an object.");
    try defineOne(self, self.tempRoot(target_root, target).asObj(), key, desc.asObj());
    return self.tempRoot(target_root, target);
}

pub fn reflectDefineProperty(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const target = arg(args, 0);
    if (!isRealObject(target)) return self.throwError("TypeError", "Reflect.defineProperty called on non-object");
    const target_root = try self.pushTempRoot(target);
    defer self.restoreTempRoots(target_root);
    const desc_root = try self.pushTempRoot(arg(args, 2));
    const key = try self.keyOf(arg(args, 1));
    const desc = self.tempRoot(desc_root, arg(args, 2));
    if (!isRealObject(desc)) return self.throwError("TypeError", "Property description must be an object.");
    return Value.boolVal(try defineOneResult(self, self.tempRoot(target_root, target).asObj(), key, desc.asObj()));
}

/// ECMA-262 Property Descriptor specification record. Absence is distinct from
/// an explicitly undefined value/getter/setter. This is never a JavaScript object.
pub const PropertyDescriptor = struct {
    value: ?Value = null,
    writable: ?bool = null,
    get: ?Value = null,
    set: ?Value = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    pub fn data(v: Value) PropertyDescriptor {
        return .{ .value = v, .writable = true, .enumerable = true, .configurable = true };
    }

    fn complete(input: PropertyDescriptor) PropertyDescriptor {
        var d = input;
        d.enumerable = d.enumerable orelse false;
        d.configurable = d.configurable orelse false;
        if (d.get != null or d.set != null) {
            d.get = d.get orelse Value.undef();
            d.set = d.set orelse Value.undef();
        } else {
            d.value = d.value orelse Value.undef();
            d.writable = d.writable orelse false;
        }
        return d;
    }

    /// FromPropertyDescriptor: materialize only when crossing into JavaScript.
    fn toObject(input: PropertyDescriptor, self: *Interpreter) HostError!Value {
        const rooted = try RootedDescriptor.init(self, input);
        defer self.restoreTempRoots(rooted.root);
        const out = try self.newObject();
        const out_root = try self.pushTempRoot(out);
        // Canonical publication order differs from ToPropertyDescriptor's reads.
        inline for (.{ "value", "writable", "get", "set", "enumerable", "configurable" }) |name| {
            if (@field(rooted.get(self), name)) |field| {
                const v = if (@TypeOf(field) == bool) Value.boolVal(field) else field;
                try self.tempRoot(out_root, out).asObj().setOwn(self.arena, self.root_shape, name, v);
            }
        }
        return self.tempRoot(out_root, out);
    }
};

/// Invocation-local precise roots: callbacks can relocate every descriptor
/// payload independently. No descriptor object or shared mutable state is needed.
const RootedDescriptor = struct {
    descriptor: PropertyDescriptor,
    root: usize,

    fn init(self: *Interpreter, d: PropertyDescriptor) HostError!RootedDescriptor {
        const root = try self.pushTempRoot(d.value orelse Value.undef());
        errdefer self.restoreTempRoots(root);
        _ = try self.pushTempRoot(d.get orelse Value.undef());
        _ = try self.pushTempRoot(d.set orelse Value.undef());
        return .{ .descriptor = d, .root = root };
    }

    fn get(rooted: RootedDescriptor, self: *Interpreter) PropertyDescriptor {
        var d = rooted.descriptor;
        if (d.value) |v| d.value = self.tempRoot(rooted.root, v);
        if (d.get) |v| d.get = self.tempRoot(rooted.root + 1, v);
        if (d.set) |v| d.set = self.tempRoot(rooted.root + 2, v);
        return d;
    }
};

/// Read a property-descriptor field per ToPropertyDescriptor: present iff
/// HasProperty (own *or inherited*), value via Get (so an inherited or accessor
/// descriptor field is honored). Returns null when absent.
fn descField(self: *Interpreter, d: *value.Object, name: []const u8) HostError!?Value {
    const root = try self.pushTempRoot(Value.obj(d));
    defer self.restoreTempRoots(root);
    if (!try self.hasPropertyResult(d, name)) return null;
    return try self.getProperty(self.tempRoot(root, Value.obj(d)), name);
}

/// The message for a `[[DefineOwnProperty]]` that returned false. Like
/// `throwSetFailed`, JavaScriptCore words the causes separately and each is
/// still readable from the target on this cold path.
pub fn throwDefineFailed(self: *Interpreter, target: *value.Object, key: []const u8) HostError {
    if (target.proxyHandler() != null or target.proxy_revoked)
        return self.throwErrorFmt("TypeError", "Proxy's 'defineProperty' trap returned falsy value for property '{s}'", .{key});
    // A module namespace is skipped for the same reason as in `throwSetFailed`:
    // probing its own properties would evaluate a deferred module.
    if (target.moduleNs() == null and !target.isExtensible() and !try self.hasOwnPropertyResult(target, key))
        return self.throwError("TypeError", "Attempting to define property on object that is not extensible.");
    return self.throwError("TypeError", "Attempting to change value of a readonly property.");
}

fn defineOne(self: *Interpreter, target: *value.Object, key: []const u8, d_obj: *value.Object) HostError!void {
    if (!try defineOneResult(self, target, key, d_obj))
        return throwDefineFailed(self, target, key);
}

fn defineOneResult(self: *Interpreter, target: *value.Object, key: []const u8, d_obj: *value.Object) HostError!bool {
    const target_root = try self.pushTempRoot(Value.obj(target));
    defer self.restoreTempRoots(target_root);
    const scratch = self.scratch_allocator orelse self.arena;
    const owned_key = try scratch.dupe(u8, key);
    defer scratch.free(owned_key);
    const descriptor = try readDescriptor(self, d_obj);
    return applyDescriptor(self, self.tempRoot(target_root, Value.obj(target)).asObj(), owned_key, descriptor);
}

/// ToPropertyDescriptor is the only user-object conversion boundary.
fn readDescriptor(self: *Interpreter, input: *value.Object) HostError!PropertyDescriptor {
    const input_root = try self.pushTempRoot(Value.obj(input));
    defer self.restoreTempRoots(input_root);
    const names = [_][]const u8{ "enumerable", "configurable", "value", "writable", "get", "set" };
    var fields = [_]Value{ Value.boolVal(false), Value.boolVal(false), Value.undef(), Value.boolVal(false), Value.undef(), Value.undef() };
    var present: [names.len]bool = @splat(false);
    const fields_root = try self.pushTempRoot(fields[0]);
    for (fields[1..]) |field| _ = try self.pushTempRoot(field);
    for (names, 0..) |name, index| {
        if (try descField(self, self.tempRoot(input_root, Value.obj(input)).asObj(), name)) |v| {
            // Validate each accessor before observing the following field.
            if (index >= 4 and !v.isUndefined() and !v.isCallable())
                return self.throwError("TypeError", if (index == 4) "Getter must be a function." else "Setter must be a function.");
            fields[index] = if (index == 0 or index == 1 or index == 3) Value.boolVal(v.toBoolean()) else v;
            present[index] = true;
            self.setTempRoot(fields_root + index, fields[index]);
        }
    }
    const accessor = present[4] or present[5];
    if (accessor and (present[2] or present[3]))
        return self.throwError("TypeError", "Invalid property descriptor: cannot both specify accessors and a value or writable attribute");
    return .{
        .enumerable = if (present[0]) fields[0].toBoolean() else null,
        .configurable = if (present[1]) fields[1].toBoolean() else null,
        .value = if (present[2]) self.tempRoot(fields_root + 2, fields[2]) else null,
        .writable = if (present[3]) fields[3].toBoolean() else null,
        .get = if (present[4]) self.tempRoot(fields_root + 4, fields[4]) else null,
        .set = if (present[5]) self.tempRoot(fields_root + 5, fields[5]) else null,
    };
}

pub fn defineDescriptor(self: *Interpreter, target: *value.Object, key: []const u8, d: PropertyDescriptor) HostError!void {
    if (!try defineDescriptorResult(self, target, key, d))
        return throwDefineFailed(self, target, key);
}

/// [[DefineOwnProperty]] accepts a native record, never ToPropertyDescriptor.
/// Own the key across user callbacks; recursive Proxy forwarding reuses it.
pub fn defineDescriptorResult(self: *Interpreter, target: *value.Object, key: []const u8, d: PropertyDescriptor) HostError!bool {
    const scratch = self.scratch_allocator orelse self.arena;
    const owned_key = try scratch.dupe(u8, key);
    defer scratch.free(owned_key);
    return applyDescriptor(self, target, owned_key, d);
}

fn applyDescriptor(self: *Interpreter, target_input: *value.Object, key: []const u8, descriptor_input: PropertyDescriptor) HostError!bool {
    // A trap-less proxy forwards [[DefineOwnProperty]] to its target by
    // re-entering here, without crossing a JS call boundary that `stackGuard`
    // could count (#940).
    try self.checkNesting();
    std.debug.assert((descriptor_input.get == null and descriptor_input.set == null) or
        (descriptor_input.value == null and descriptor_input.writable == null));
    const target_root = try self.pushTempRoot(Value.obj(target_input));
    defer self.restoreTempRoots(target_root);
    const descriptor_root = try RootedDescriptor.init(self, descriptor_input);
    var target = target_input;
    var d = descriptor_input;
    var get = d.get;
    var set = d.set;
    if (interpreter.isModuleNs(target)) {
        try interpreter.triggerDeferForKey(self, target, key); // `import defer`: a string [[DefineOwnProperty]] evaluates first
        return moduleNamespaceDefine(self, self.tempRoot(target_root, Value.obj(target_input)).asObj(), key, descriptor_root.get(self));
    }
    // [[DefineOwnProperty]] on a Proxy: invoke the `defineProperty` trap with a
    // FromPropertyDescriptor object; return a falsy trap result to the caller,
    // which decides whether to throw. An absent trap forwards the native record.
    if (target.proxyHandler() != null or target.proxy_revoked) {
        if (target.proxy_revoked) return self.throwError("TypeError", "Cannot perform 'defineProperty' on a revoked proxy");
        const handler = target.proxyHandler().?;
        const tgt = target.proxyTarget() orelse return self.throwError("TypeError", "Cannot perform 'defineProperty' on a revoked proxy");
        const handler_root = try self.pushTempRoot(Value.obj(handler));
        const proxy_target_root = try self.pushTempRoot(Value.obj(tgt));
        const trap = try self.getProperty(Value.obj(handler), "defineProperty");
        d = descriptor_root.get(self);
        if (trap.isUndefined() or trap.isNull())
            return applyDescriptor(self, self.tempRoot(proxy_target_root, Value.obj(tgt)).asObj(), key, d);
        if (!trap.isCallable()) return self.throwError("TypeError", "'defineProperty' property of a Proxy's handler should be callable");
        const trap_root = try self.pushTempRoot(trap);
        const trap_desc = try d.toObject(self);
        const trap_desc_root = try self.pushTempRoot(trap_desc);
        const key_v = try self.keyToValue(key);
        const res = try self.callValueWithThis(
            self.tempRoot(trap_root, trap),
            &.{ self.tempRoot(proxy_target_root, Value.obj(tgt)), key_v, self.tempRoot(trap_desc_root, trap_desc) },
            self.tempRoot(handler_root, Value.obj(handler)),
        );
        if (!res.toBoolean()) return false;
        // ECMA-262 10.5.6 queries the target descriptor before extensibility,
        // including nested Proxies and exotic properties such as array length.
        const target_key_v = try self.keyToValue(key);
        const target_desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(proxy_target_root, Value.obj(tgt)), target_key_v });
        const target_desc_root = try self.pushTempRoot(target_desc);
        const extensible = try proxyTargetExtensible(self, self.tempRoot(proxy_target_root, Value.obj(tgt)).asObj());
        d = descriptor_root.get(self);
        const setting_nonconfig = if (d.configurable) |c| !c else false;
        if (target_desc.isUndefined()) {
            if (!extensible) return self.throwError("TypeError", "Proxy's 'defineProperty' trap returned true even though getOwnPropertyDescriptor of the Proxy's target returned undefined and the target is non-extensible");
            if (setting_nonconfig) return self.throwError("TypeError", "Proxy's 'defineProperty' trap returned true for a non-configurable field even though getOwnPropertyDescriptor of the Proxy's target returned undefined");
        } else {
            const current = self.tempRoot(target_desc_root, target_desc).asObj();
            const current_attr = completedDescAttr(current);
            if (!current_attr.configurable and !try compatibleRedefine(current_attr, current.getOwn("value"), completedDescAccessor(current), d))
                return self.throwError("TypeError", "Proxy's 'defineProperty' trap did not define a property on its target that is compatible with the trap's input descriptor");
            if (setting_nonconfig and current_attr.configurable)
                return self.throwError("TypeError", "Proxy's 'defineProperty' trap did not define a non-configurable property on its target even though the input descriptor to the trap said it must do so");
            if (!current_attr.configurable and current_attr.writable) {
                if (d.writable) |w| if (!w)
                    return self.throwError("TypeError", "Proxy's 'defineProperty' trap returned true for a non-writable input descriptor when the target's property is non-configurable and writable");
            }
        }
        return true;
    }
    // Integer-Indexed Exotic [[DefineOwnProperty]]: a canonical numeric key may
    // only be (re)defined as a configurable, enumerable, writable data property
    // at a valid index; anything else returns false (and Object.defineProperty
    // then throws). The value, if present, is written through [[Set]].
    if (target.typedArray()) |ta| {
        if (interpreter.canonicalNumericIndexString(key)) |n| {
            if (!interpreter.isValidIntegerIndex(ta, n)) return false;
            if (get != null or set != null) return false;
            if (d.configurable) |c| if (!c) return false;
            if (d.enumerable) |e| if (!e) return false;
            if (d.writable) |w| if (!w) return false;
            if (d.value) |val|
                _ = try self.setMemberResult(Value.obj(target), key, val, Value.obj(target));
            return true;
        }
    }
    if (target.boxedPrimitive()) |p| {
        if (p.isString()) {
            if (std.mem.eql(u8, key, "length")) {
                const attr: value.PropAttr = .{ .writable = false, .enumerable = false, .configurable = false };
                return compatibleRedefine(attr, Value.num(@floatFromInt(Interpreter.utf16LenOfValue(p))), null, d);
            }
            if (arrayIndexOf(key)) |i| {
                if (try self.stringIndexValueOf(p, i)) |ch| {
                    const attr: value.PropAttr = .{ .writable = false, .enumerable = true, .configurable = false };
                    return compatibleRedefine(attr, ch, null, d);
                }
            }
        }
    }
    target = self.tempRoot(target_root, Value.obj(target_input)).asObj();
    d = descriptor_root.get(self);
    get = d.get;
    set = d.set;
    var indexed_locked = value.canonicalIndex(key) != null;
    if (indexed_locked) target.lockIndexedProperty();
    defer if (indexed_locked) target.unlockIndexedProperty();
    // Array `length` is a data property { writable, !enumerable, !configurable }.
    // Redefining it can change the value (ToUint32, truncating/extending) and
    // toggle writability, but not make it configurable/enumerable or an accessor.
    // An arguments object is `is_array` only for index storage; its `length` is
    // an ORDINARY data property, so it falls through to the generic define path.
    if (target.is_array and !target.is_arguments and std.mem.eql(u8, key, "length")) {
        if (get != null or set != null) return false;
        // ArraySetLength (ES 10.4.2.4): ToUint32(value) is validated FIRST — a
        // value whose ToUint32 differs from its ToNumber is a RangeError, *before*
        // the (non-configurable / non-enumerable) attribute-compatibility checks.
        var new_len_opt: ?u32 = null;
        if (d.value) |val| {
            new_len_opt = try self.arrayLengthFromValue(val);
            target = self.tempRoot(target_root, Value.obj(target_input)).asObj();
            d = descriptor_root.get(self);
        }
        const cur_writable = if (target.attrsMap() != null) target.getAttr("length").writable else true;
        const old_len = target.arrayLength();
        if (d.configurable) |c| {
            if (c) return false;
        }
        if (d.enumerable) |e| {
            if (e) return false;
        }
        if (!cur_writable) {
            if (d.writable) |w| {
                if (w) return false;
            }
        }
        // ArraySetLength: reducing `length` deletes elements from the top down; a
        // non-configurable element blocks the deletion — `length` stops just above
        // it and the redefinition fails. `length`/writability are still applied.
        var ok = true;
        if (new_len_opt) |u| {
            if (!cur_writable and u != old_len) return false;
            ok = try self.setArrayLength(target, u);
        }
        var lattr: value.PropAttr = .{ .writable = cur_writable, .enumerable = false, .configurable = false };
        if (d.writable) |w| lattr.writable = w;
        try target.setAttr(self.arena, "length", lattr);
        self.invalidateJitHeapFactsFor(target);
        return ok;
    }
    // Array index with a data descriptor: keep the value in the dense element
    // store and record its attributes in the string-keyed `attrs` map (so
    // reads/writes/getOwnPropertyDescriptor agree), rather than splitting it
    // into the named-property store. Accessor descriptors on an index, huge or
    // gappy indices, and `length` fall through to the generic path below.
    if (target.is_array and get == null and set == null and !std.mem.eql(u8, key, "length") and target.getAccessor(key) == null) {
        if (arrayIndexOf(key)) |i| {
            if (i <= target.elementsLen() + 1024 and i < (1 << 24)) {
                const old_len = target.arrayLength();
                if (i >= old_len and target.attrsMap() != null and !target.getAttr("length").writable) return false;
                // A hole within bounds is NOT an existing property — treat it as a
                // new definition (so attributes default correctly and the hole is
                // materialized below), not a redefinition of a present element.
                const within = target.denseElementPresent(i);
                const cur_attr = target.getAttr(key);
                if (within and !cur_attr.configurable) {
                    const cur_value = target.denseElement(i) orelse Value.undef();
                    if (!try compatibleRedefine(cur_attr, cur_value, null, d)) return false;
                } else if (!within and !target.isExtensible()) {
                    return false;
                }
                const am_mapped = target.is_arguments and interpreter.argMapHas(target, i);
                const new_value = if (d.value) |val|
                    val
                else if (am_mapped)
                    // No explicit value: snapshot the binding so an unmap below
                    // leaves the current value frozen in the element.
                    interpreter.argMapGet(target, i) orelse Value.undef()
                else if (within)
                    target.denseElement(i) orelse Value.undef()
                else
                    Value.undef();
                // Defining the index makes it a present own element (clearing any
                // hole) and materializes gaps under `elements_lock`.
                if (!try target.setOrGrowDenseElement(self.arena, i, new_value, 1 << 24)) return false;
                if (d.value) |val| {
                    // A mapped index also writes its parameter binding.
                    if (am_mapped) interpreter.argMapSet(target, i, val);
                }
                // Omitted fields keep the current value when redefining an
                // existing element (implicitly all-true), else default to false.
                var attr: value.PropAttr = if (within) cur_attr else .{ .writable = false, .enumerable = false, .configurable = false };
                if (d.writable) |w| attr.writable = w;
                if (d.enumerable) |e| attr.enumerable = e;
                if (d.configurable) |c| attr.configurable = c;
                try target.setAttr(self.arena, key, attr);
                target.has_indexed_property.store(true, .monotonic);
                // Redefining a mapped index as non-writable severs the parameter link.
                if (am_mapped and !attr.writable) interpreter.argMapSever(target, i);
                if (!target.is_arguments) try target.extendArrayLengthFloor(self.arena, i + 1);
                if (indexed_locked) {
                    target.unlockIndexedProperty();
                    indexed_locked = false;
                }
                self.invalidateJitHeapFactsFor(target);
                return true;
            }
        }
    }
    if (std.mem.eql(u8, key, "prototype") and Interpreter.jsFunctionHasOwnPrototypeSlot(target) and target.getOwn("prototype") == null and target.getAccessor("prototype") == null)
        _ = try self.getProperty(Value.obj(target), key);
    // A dense array element lives in the element store (not `slots`/`accessors`),
    // so [[GetOwnProperty]] must surface it here too: redefining one — reaching
    // this generic path only for an accessor descriptor — is a redefinition of an
    // existing data property whose implicit attributes are all true, not the
    // creation of a brand-new (all-false) property.
    // Element-store reads go through the locked accessors so a peer thread's
    // `growDenseElement` cannot race this generic descriptor path.
    var dense_elem_index: ?usize = null;
    if (target.getAccessor(key) == null) {
        if (arrayIndexOf(key)) |i| {
            if (target.denseElementPresent(i)) dense_elem_index = i;
        }
    }
    if (target.is_array and !target.is_arguments and !std.mem.eql(u8, key, "length")) {
        if (arrayIndexOf(key)) |i| {
            const old_len = target.arrayLength();
            if (i >= old_len and target.attrsMap() != null and !target.getAttr("length").writable) return false;
        }
    }
    var cur_data = target.getOwn(key) orelse (if (dense_elem_index) |i| target.denseElement(i) else null);
    var cur_acc = target.getAccessor(key);
    const exists = cur_data != null or cur_acc != null;
    const has_data_field = d.value != null or d.writable != null;
    // ValidateAndApplyPropertyDescriptor: reject (TypeError) any change that the
    // current state forbids — adding to a non-extensible object, or altering a
    // non-configurable property in an incompatible way.
    if (!exists) {
        if (!target.isExtensible()) return false;
    } else if (!target.getAttr(key).configurable) {
        if (!try compatibleRedefine(target.getAttr(key), cur_data, cur_acc, d)) return false;
    }
    const has_attribute_field = d.writable != null or
        d.enumerable != null or d.configurable != null;
    const has_descriptor_effect = get != null or set != null or has_data_field or has_attribute_field;
    if (exists and !has_descriptor_effect) return true;

    // Existing data-slot value replacement preserves the live shape/slot pair
    // and needs no invalidation. Every other ordinary definition either changes
    // shape, changes data/accessor representation, or publishes attributes that
    // optimized direct property paths exclude. Retire only artifacts guarding
    // this exact pre-definition shape before making that change (#471).
    const changes_heap_assumption = !exists or get != null or set != null or
        (cur_acc != null and has_data_field) or has_attribute_field;
    if (changes_heap_assumption) {
        const data_root = try self.pushTempRoot(cur_data orelse Value.undef());
        const getter_root = try self.pushTempRoot(if (cur_acc) |a| a.get orelse Value.undef() else Value.undef());
        const setter_root = try self.pushTempRoot(if (cur_acc) |a| a.set orelse Value.undef() else Value.undef());
        // Never wait for the Class-A conductor while holding the indexed-name
        // exclusion: a peer parked on that lock may need to reach its safepoint.
        if (indexed_locked) target.unlockIndexedProperty();
        self.invalidateJitHeapFactsFor(target);
        target = self.tempRoot(target_root, Value.obj(target_input)).asObj();
        d = descriptor_root.get(self);
        get = d.get;
        set = d.set;
        if (cur_data) |v| cur_data = self.tempRoot(data_root, v);
        if (cur_acc) |*accessor| {
            if (accessor.get) |v| accessor.get = self.tempRoot(getter_root, v);
            if (accessor.set) |v| accessor.set = self.tempRoot(setter_root, v);
        }
        if (indexed_locked) target.lockIndexedProperty();
    }

    // Redefining keeps the current attributes for any omitted field; a new
    // property defaults omitted fields to false.
    var attr: value.PropAttr = if (exists) target.getAttr(key) else .{ .writable = false, .enumerable = false, .configurable = false };
    if (d.enumerable) |e| attr.enumerable = e;
    if (d.configurable) |c| attr.configurable = c;
    if (get != null or set != null) {
        // (Partial) accessor definition: an omitted get/set keeps the existing
        // accessor's corresponding half (a redefine like `{get: g}` must not wipe
        // the setter); converting from a data property drops the old value.
        var new_get = get;
        var new_set = set;
        if (cur_acc) |a| {
            if (new_get == null) new_get = a.get;
            if (new_set == null) new_set = a.set;
        }
        // A converted-from-data key keeps its slot in the data shape (shadowed by
        // the accessor, which getProperty consults first) so own-key creation
        // order is preserved — accessors live in a separate, append-ordered map.
        try target.setAccessor(self.arena, key, new_get, new_set);
        // Converting a global data property to an accessor preserves its shape
        // slot; bump binding_cache_epoch so quickGlobalBindingValue invalidates.
        if (self.global_object != null and target == self.global_object.?) {
            _ = interpreter.binding_cache_epoch.fetchAdd(1, .release);
        }
        // A dense array element converted to an accessor must vacate the element
        // store (now an accessor index) so it isn't double-counted in own keys.
        if (dense_elem_index) |i| try target.markHole(self.arena, i);
    } else if (has_data_field or cur_acc == null) {
        // A data property: either explicit data fields, or a generic descriptor on
        // a non-accessor (brand-new / existing data property).
        if (cur_acc != null) {
            // ValidateAndApplyPropertyDescriptor has already proved that this
            // accessor can become a data property, and the canonical-index
            // exclusion is already held above. Calling [[Delete]] here would try
            // to acquire that non-reentrant lock a second time. Remove only the
            // accessor representation; the shape invalidation ran before the
            // mutation and setOwn below installs the replacement data value.
            switch (try target.deleteAccessorOwnPreserveOrder(self.arena, key)) {
                .deleted, .removed_continue => {},
                .blocked => return false,
                .absent => unreachable,
            }
        }
        if (d.writable) |w| {
            attr.writable = w;
        } else if (cur_acc != null) {
            attr.writable = false;
        }
        // An omitted `value` keeps the existing data property's value on a
        // redefine (a partial descriptor like `{enumerable:false}` must not reset
        // it); a brand-new property defaults to undefined.
        const new_value = d.value orelse (cur_data orelse Value.undef());
        try target.setOwn(self.arena, self.root_shape, key, new_value);
    }
    // else: a generic descriptor on an existing accessor keeps the accessor as-is;
    // only enumerable/configurable (in `attr`) change.
    // A value-only redefine of an existing data property must not materialize
    // an attributes sidecar: besides wasted storage that representation change
    // would invalidate an otherwise-live direct property artifact.
    if (!exists or has_attribute_field or (cur_acc != null and has_data_field))
        try target.setAttr(self.arena, key, attr);
    // Defining an own property at an array index at or past the current length
    // extends the array's length (so iteration sees it).
    if (target.is_array) {
        if (arrayIndexOf(key)) |i| {
            // Only a valid array index (ToUint32(P) === P and < 2^32 - 1) updates
            // `length` on an actual Array exotic object (not `arguments`).
            if (!target.is_arguments and i < 4294967295 and i + 1 > target.arrayLength())
                try target.extendArrayLengthFloor(self.arena, i + 1);
            // Defining a mapped arguments index as an accessor severs its link.
            if (target.is_arguments and (get != null or set != null)) interpreter.argMapSever(target, i);
        }
    }
    return true;
}

fn moduleNamespaceDefine(self: *Interpreter, target: *value.Object, key: []const u8, d: PropertyDescriptor) HostError!bool {
    const current = try interpreter.moduleNsDesc(self, target, key);
    if (!current.isObject()) return false;
    if (d.get != null or d.set != null) return false;
    const cur = current.asObj();
    if (d.configurable) |v|
        if (v != descBool(cur, "configurable", false)) return false;
    if (d.enumerable) |v|
        if (v != descBool(cur, "enumerable", false)) return false;
    if (d.writable) |v|
        if (v != descBool(cur, "writable", false)) return false;
    if (d.value) |v|
        if (!sameValue(v, cur.getOwn("value") orelse Value.undef())) return false;
    return true;
}

fn descBool(o: *value.Object, name: []const u8, default: bool) bool {
    if (o.getOwn(name)) |v| return v.toBoolean();
    return default;
}

/// The rejection half of ValidateAndApplyPropertyDescriptor for an existing
/// *non-configurable* property. Returns false if descriptor `d` tries to flip
/// configurable on, change enumerable, switch between data/accessor, or — for a
/// non-writable data property — change writability or value. A generic
/// descriptor (no value/writable/get/set) only constrains config/enumerable.
fn compatibleRedefine(
    cur_attr: value.PropAttr,
    cur_data: ?Value,
    cur_acc: ?value.Accessor,
    d: PropertyDescriptor,
) HostError!bool {
    if (d.configurable) |c| {
        if (c) return false;
    }
    if (d.enumerable) |e| {
        if (e != cur_attr.enumerable) return false;
    }
    const d_get = d.get;
    const d_set = d.set;
    const d_is_accessor = d_get != null or d_set != null;
    const d_is_data = d.value != null or d.writable != null;
    if (!d_is_accessor and !d_is_data) return true; // generic descriptor: nothing more to check

    const cur_is_accessor = cur_acc != null;
    if (d_is_accessor != cur_is_accessor) return false;

    if (cur_is_accessor) {
        const acc = cur_acc.?;
        if (d_get) |g| {
            if (!sameValue(g, acc.get orelse Value.undef())) return false;
        }
        if (d_set) |s| {
            if (!sameValue(s, acc.set orelse Value.undef())) return false;
        }
    } else if (!cur_attr.writable) {
        if (d.writable) |w| {
            if (w) return false;
        }
        if (d.value) |v| {
            if (!sameValue(v, cur_data orelse Value.undef())) return false;
        }
    }
    return true;
}

pub fn objectDefineProperties(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const target = arg(args, 0);
    if (!isRealObject(target)) return self.throwError("TypeError", "Properties can only be defined on Objects.");
    const target_root = try self.pushTempRoot(target);
    defer self.restoreTempRoots(target_root);
    try applyProperties(self, self.tempRoot(target_root, target).asObj(), arg(args, 1));
    return self.tempRoot(target_root, target);
}

/// ObjectDefineProperties converts every descriptor before applying any of them.
fn applyProperties(self: *Interpreter, target_input: *value.Object, props: Value) HostError!void {
    if (props.isNull() or props.isUndefined())
        return self.throwError("TypeError", "Cannot convert undefined or null to object");
    const target_root = try self.pushTempRoot(Value.obj(target_input));
    defer self.restoreTempRoots(target_root);
    const props_obj = try self.toObject(props);
    const props_value = Value.obj(props_obj);
    const props_root = try self.pushTempRoot(props_value);
    const scratch = self.scratch_allocator orelse self.arena;
    const Pending = struct { key: []const u8, descriptor: RootedDescriptor };
    var pending: std.ArrayListUnmanaged(Pending) = .empty;
    defer {
        for (pending.items) |entry| scratch.free(entry.key);
        pending.deinit(scratch);
    }
    var key_snapshot = try self.objectOwnKeysList(props_obj);
    defer key_snapshot.deinit();
    for (key_snapshot.items) |key| {
        if (value.isPrivateKey(key) or value.isHiddenInternalKey(key)) continue;
        const key_val = try self.keyToValue(key);
        const prop_desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(props_root, props_value), key_val });
        if (!prop_desc.isObject() or !completedDescAttr(prop_desc.asObj()).enumerable) continue;
        const raw = try self.getProperty(self.tempRoot(props_root, props_value), key);
        if (!isRealObject(raw)) return self.throwError("TypeError", "Property description must be an object.");
        const descriptor = try readDescriptor(self, raw.asObj());
        const descriptor_root = try RootedDescriptor.init(self, descriptor);
        const owned_key = try scratch.dupe(u8, key);
        errdefer scratch.free(owned_key);
        try pending.append(scratch, .{ .key = owned_key, .descriptor = descriptor_root });
    }
    for (pending.items) |entry| {
        const descriptor = entry.descriptor.get(self);
        if (!try applyDescriptor(self, self.tempRoot(target_root, Value.obj(target_input)).asObj(), entry.key, descriptor))
            return throwDefineFailed(self, self.tempRoot(target_root, Value.obj(target_input)).asObj(), entry.key);
    }
}

/// IsTypedArrayFixedLength: false for a length-tracking view, or a view over a
/// NON-shared resizable ArrayBuffer (its length can change). A view over a fixed
/// buffer — or a growable SHARED buffer, which can only grow — is fixed-length.
/// A TypedArray's [[PreventExtensions]] returns false (→ Object.preventExtensions/
/// seal/freeze throw, Reflect.preventExtensions returns false) when this is false.
pub fn isTypedArrayFixedLength(o: *value.Object) bool {
    const ta = o.typedArray() orelse return true;
    if (ta.track_length) return false;
    const ab = ta.buffer.arrayBuffer() orelse return true;
    if (ab.max_byte_length != null and !ab.is_shared) return false;
    return true;
}

pub fn objectPreventExtensions(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (args.len > 0 and isRealObject(args[0])) try self.checkRestricted(args[0].asObj());
    const o = arg(args, 0);
    if (isRealObject(o)) {
        const object_root = try self.pushTempRoot(o);
        defer self.restoreTempRoots(object_root);
        const object = o.asObj();
        if (object.proxyHandler() != null or object.proxy_revoked) {
            if (!try self.proxyPreventExt(object))
                return self.throwError("TypeError", "Cannot prevent extensions on proxy target");
        } else if (!isTypedArrayFixedLength(object)) {
            return self.throwError("TypeError", "Cannot prevent extensions on a length-variable TypedArray");
        } else object.setExtensible(false);
        return self.tempRoot(object_root, o);
    }
    return o;
}

pub fn objectIsExtensible(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (args.len > 0 and isRealObject(args[0])) try self.checkRestricted(args[0].asObj());
    const o = arg(args, 0);
    if (!isRealObject(o)) return Value.boolVal(false);
    if (o.asObj().proxyHandler() != null or o.asObj().proxy_revoked) return Value.boolVal(try self.proxyIsExtensible(o.asObj()));
    return Value.boolVal(o.asObj().isExtensible());
}

pub fn objectSeal(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self = interp(ctx);
    _ = this;
    const o = arg(args, 0);
    if (isRealObject(o)) {
        const object_root = try self.pushTempRoot(o);
        defer self.restoreTempRoots(object_root);
        try setIntegrityLevel(ctx, self, o.asObj(), false);
        return self.tempRoot(object_root, o);
    }
    return o;
}

pub fn objectFreeze(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self = interp(ctx);
    _ = this;
    const o = arg(args, 0);
    if (isRealObject(o)) {
        const object_root = try self.pushTempRoot(o);
        defer self.restoreTempRoots(object_root);
        try setIntegrityLevel(ctx, self, o.asObj(), true);
        return self.tempRoot(object_root, o);
    }
    return o;
}

/// SetIntegrityLevel(O, sealed|frozen): a Proxy runs the spec algorithm through
/// its internal methods (so a `preventExtensions`/`defineProperty` trap that
/// returns false — or throws — surfaces a TypeError, and the trap's reported
/// keys drive the loop). An ordinary object uses the direct attribute path.
fn setIntegrityLevel(ctx: *anyopaque, self: *Interpreter, object: *value.Object, freeze: bool) HostError!void {
    const object_value = Value.obj(object);
    const object_root = try self.pushTempRoot(object_value);
    defer self.restoreTempRoots(object_root);
    var o = object;
    // SetIntegrityLevel on a TypedArray throws unless the view is a FIXED-LENGTH
    // EMPTY one: [[PreventExtensions]] fails for a length-variable view (length-
    // tracking, or over a non-shared resizable buffer; a growable SHARED buffer's
    // view stays fixed-length), and a non-empty view can't have its integer-indexed
    // elements redefined non-configurable, so the per-property step throws.
    if (o.typedArray()) |ta| {
        if (!isTypedArrayFixedLength(o))
            return self.throwError("TypeError", "Cannot seal or freeze a TypedArray with elements");
        if ((ta.currentLength() orelse 0) > 0) {
            o.setExtensible(false);
            return self.throwError("TypeError", "Cannot seal or freeze a TypedArray with elements");
        }
    }
    if (o.proxyHandler() != null or o.proxy_revoked or interpreter.isModuleNs(o)) {
        if (o.proxyHandler() != null or o.proxy_revoked) {
            if (!try self.proxyPreventExt(o))
                return self.throwError("TypeError", "Object.seal/freeze: [[PreventExtensions]] returned false");
            o = self.tempRoot(object_root, object_value).asObj();
        } else {
            o.setExtensible(false);
        }
        var key_snapshot = try self.objectOwnKeysList(o);
        defer key_snapshot.deinit();
        for (key_snapshot.items) |k| {
            // SetIntegrityLevel only reads descriptors for the frozen branch;
            // sealing defines [[Configurable]] directly for every captured key.
            const is_accessor = if (freeze) blk: {
                const key_val = try self.keyToValue(k);
                const cur = try objectGetOwnPropertyDescriptor(ctx, Value.undef(), &.{ self.tempRoot(object_root, object_value), key_val });
                if (!cur.isObject()) continue;
                break :blk cur.asObj().getOwn("get") != null or cur.asObj().getOwn("set") != null;
            } else false;
            // A frozen *data* property is also made non-writable; an accessor only
            // gets {configurable:false} (writable is invalid on an accessor).
            const descriptor: PropertyDescriptor = .{
                .configurable = false,
                .writable = if (freeze and !is_accessor) false else null,
            };
            if (!try defineDescriptorResult(self, self.tempRoot(object_root, object_value).asObj(), k, descriptor))
                return self.throwError("TypeError", "Object.seal/freeze: could not redefine property");
        }
        return;
    }
    o.setExtensible(false);
    try lockKeys(self, o, freeze);
}

/// Make every own property non-configurable (and, when `freeze`, every data
/// property non-writable). Backs `seal`/`freeze`.
fn lockKeys(self: *Interpreter, o_in: *value.Object, freeze: bool) HostError!void {
    const o_root = try self.pushTempRoot(Value.obj(o_in));
    defer self.restoreTempRoots(o_root);
    // Materialize a function's lazy own `.prototype` slot before locking keys
    // so `Object.freeze(function f(){})` marks `f.prototype` non-writable.
    if (Interpreter.jsFunctionHasOwnPrototypeSlot(o_in) and o_in.getOwn("prototype") == null and o_in.getAccessor("prototype") == null) {
        _ = try self.getProperty(self.tempRoot(o_root, Value.obj(o_in)), "prototype");
    }
    const o = self.tempRoot(o_root, Value.obj(o_in)).asObj();
    var key_snapshot = Interpreter.OwnKeySnapshot.init(self);
    defer key_snapshot.deinit();
    for (try o.ownKeysWithScratch(key_snapshot.arena.allocator(), self.scratch_allocator orelse self.arena)) |k| {
        if (value.isPrivateKey(k)) continue;
        var a = o.getAttr(k);
        a.configurable = false;
        if (freeze) a.writable = false;
        try o.setAttr(self.arena, k, a);
    }
    // Accessor keys via a locked snapshot, not the live `accessors` map: a peer
    // freezing/sealing the same shared object under `parallel_js` may grow that
    // `StringHashMap` mid-iteration (the "grow vs lookup" panic). See
    // `Object.accessorKeysSnapshot`.
    for (try o.accessorKeysSnapshot(key_snapshot.arena.allocator())) |k| {
        if (value.isPrivateKey(k)) continue;
        var a = o.getAttr(k);
        a.configurable = false;
        try o.setAttr(self.arena, k, a);
    }
    // Dense element indices live in `elements` (not the shape), so they aren't
    // in `ownKeys` — lock each present one, plus Array `length` below.
    // For mapped `arguments`, freezing must snapshot live parameter values and
    // sever the parameter mapping so later parameter writes cannot mutate the
    // frozen property.
    var i: usize = 0;
    while (i < o.elementsLen()) : (i += 1) {
        if (freeze and o.is_arguments) {
            if (interpreter.argMapGet(o, i)) |bv| {
                _ = o.setElementAt(i, bv);
                interpreter.argMapSever(o, i);
            }
        }
        if (!o.denseElementPresent(i)) continue;
        var kb: [24]u8 = undefined;
        const k = std.fmt.bufPrint(&kb, "{d}", .{i}) catch unreachable;
        var a = o.getAttr(k);
        a.configurable = false;
        if (freeze) a.writable = false;
        try o.setAttr(self.arena, k, a);
    }
    if (o.is_array and !o.is_arguments) {
        var la = o.getAttr("length");
        if (freeze) la.writable = false;
        la.configurable = false;
        try o.setAttr(self.arena, "length", la);
    }
}

pub fn objectIsSealed(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.boolVal(try isLocked(interp(ctx), arg(args, 0), false));
}

pub fn objectIsFrozen(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return Value.boolVal(try isLocked(interp(ctx), arg(args, 0), true));
}

/// A non-object is trivially sealed/frozen. Otherwise: non-extensible, every own
/// property non-configurable (and, for `frozen`, every data property
/// non-writable). Arrays with elements can't be frozen (no per-index attrs yet).
fn isLocked(self: *Interpreter, ov: Value, frozen: bool) HostError!bool {
    if (!isRealObject(ov)) return true;
    const object_root = try self.pushTempRoot(ov);
    defer self.restoreTempRoots(object_root);
    var o = ov.asObj();
    if (o.proxyHandler() != null or o.proxy_revoked or interpreter.isModuleNs(o)) {
        if (o.proxyHandler() != null or o.proxy_revoked) {
            if (try self.proxyIsExtensible(o)) return false;
            o = self.tempRoot(object_root, ov).asObj();
        } else if (o.isExtensible()) return false;
        var key_snapshot = try self.objectOwnKeysList(o);
        defer key_snapshot.deinit();
        for (key_snapshot.items) |k| {
            const key_val = try self.keyToValue(k);
            const desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(object_root, ov), key_val });
            if (!desc.isObject()) continue;
            const desc_root = try self.pushTempRoot(desc);
            defer self.restoreTempRoots(desc_root);
            const desc_obj = self.tempRoot(desc_root, desc).asObj();
            const attr = completedDescAttr(desc_obj);
            if (attr.configurable) return false;
            if (frozen and completedDescAccessor(desc_obj) == null and attr.writable) return false;
        }
        return true;
    }
    if (o.isExtensible()) return false;
    if (o.typedArray()) |ta| {
        if ((ta.currentLength() orelse 0) > 0) return false;
    }
    // Unmaterialized function `.prototype` is own, non-configurable, writable:
    // sealed allows it, frozen rejects it.
    if (frozen and Interpreter.jsFunctionHasOwnPrototypeSlot(o) and o.getOwn("prototype") == null and o.getAccessor("prototype") == null)
        return false;
    // Dense element indices must each be non-configurable (and, for frozen,
    // non-writable). A frozen array additionally needs non-writable `length`.
    // Holes carry no property, so they don't block.
    var i: usize = 0;
    while (i < o.elementsLen()) : (i += 1) {
        if (!o.denseElementPresent(i)) continue;
        var kb: [24]u8 = undefined;
        const k = std.fmt.bufPrint(&kb, "{d}", .{i}) catch unreachable;
        const a = o.getAttr(k);
        if (a.configurable) return false;
        if (frozen and a.writable) return false;
    }
    if (o.is_array and !o.is_arguments) {
        if (frozen and o.getAttr("length").writable) return false;
    }
    var key_snapshot = Interpreter.OwnKeySnapshot.init(self);
    defer key_snapshot.deinit();
    for (try o.ownKeysWithScratch(key_snapshot.arena.allocator(), self.scratch_allocator orelse self.arena)) |key| {
        if (value.isPrivateKey(key) or value.isHiddenInternalKey(key)) continue;
        const attr = o.getAttr(key);
        if (attr.configurable) return false;
        // TestIntegrityLevel step 9.b.ii: only a DATA descriptor's [[Writable]]
        // matters; an accessor has none, so a sealed object whose properties are
        // all accessors is frozen. The stored attribute defaults to writable.
        if (frozen and attr.writable and o.getAccessor(key) == null) return false;
    }
    for (try o.accessorKeysSnapshot(key_snapshot.arena.allocator())) |key| {
        if (value.isPrivateKey(key) or value.isHiddenInternalKey(key)) continue;
        if (o.getAttr(key).configurable) return false;
    }
    return true;
}

pub fn objectIs(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    return Value.boolVal(sameValue(arg(args, 0), arg(args, 1)));
}

/// SameValue: like `===` but NaN equals NaN and +0 differs from -0.
fn sameValue(a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber()) {
        const x = a.asNum();
        const y = b.asNum();
        if (std.math.isNan(x) and std.math.isNan(y)) return true;
        if (x == 0 and y == 0) return (1.0 / x) == (1.0 / y); // +0 vs -0
        return x == y;
    }
    return value.strictEquals(a, b);
}

pub fn objectSetPrototypeOf(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const o = arg(args, 0);
    // RequireObjectCoercible; the new prototype must be an Object or null.
    if (o.isNull() or o.isUndefined())
        return self.throwError("TypeError", "Object.setPrototypeOf called on null or undefined");
    const p = arg(args, 1);
    if (!p.isNull() and !isRealObject(p))
        return self.throwError("TypeError", "Object prototype may only be an Object or null.");
    if (!isRealObject(o)) return o; // a primitive (including Symbol/BigInt) has no own [[Prototype]] to set
    const o_root = try self.pushTempRoot(o);
    defer self.restoreTempRoots(o_root);
    const new_proto: ?*value.Object = if (p.isObject()) p.asObj() else null;
    if (!try self.setPrototypeOfObject(self.tempRoot(o_root, o).asObj(), new_proto))
        return self.throwError("TypeError", "Attempted to assign to readonly property.");
    return self.tempRoot(o_root, o);
}

pub fn objectGetOwnPropertySymbols(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const o = try self.toObject(arg(args, 0));
    var obj_root: interpreter.OperandFrame(1) = .{};
    obj_root.enter(self);
    defer obj_root.leave(self);
    obj_root.slot(0).* = Value.obj(o);
    var keys_snapshot = try self.objectOwnKeysList(obj_root.slot(0).*.asObj());
    defer keys_snapshot.deinit();
    const keys = keys_snapshot.items;
    const result = try self.newArray();
    const result_root = try self.pushTempRoot(result);
    defer self.restoreTempRoots(result_root);
    // [[OwnPropertyKeys]] (proxy-aware: the ownKeys trap + its invariants run
    // here and may throw), then keep only the symbol keys.
    for (keys) |k| {
        if (value.isRealSymbolKey(k)) {
            const key_val = try self.keyToValue(k);
            try self.tempRoot(result_root, result).asObj().appendElement(self.arena, key_val);
        }
    }
    return self.tempRoot(result_root, result);
}

pub fn objectGetOwnPropertyDescriptors(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    // ToObject(arg): null/undefined throw; a primitive boxes to a wrapper.
    const o = try self.toObject(arg(args, 0));
    const ov: Value = Value.obj(o);
    const object_root = try self.pushTempRoot(ov);
    defer self.restoreTempRoots(object_root);
    // [[OwnPropertyKeys]] order (array indices / String chars / "length" aware).
    var keys_snapshot = try self.objectOwnKeysList(self.tempRoot(object_root, ov).asObj());
    defer keys_snapshot.deinit();
    const keys = keys_snapshot.items;
    const result = try self.newObject();
    const result_root = try self.pushTempRoot(result);
    for (keys) |k| {
        if (value.isPrivateKey(k) or value.isHiddenInternalKey(k)) continue; // private/internal slots aren't reflected
        const key_val = try self.keyToValue(k);
        const d = try objectGetOwnPropertyDescriptor(ctx, Value.undef(), &.{ self.tempRoot(object_root, ov), key_val });
        if (d.isUndefined()) continue; // CreateDataPropertyOrThrow only for present descs
        const d_root = try self.pushTempRoot(d);
        defer self.restoreTempRoots(d_root);
        try self.tempRoot(result_root, result).asObj().setOwn(self.arena, self.root_shape, k, self.tempRoot(d_root, d));
    }
    return self.tempRoot(result_root, result);
}

fn completedDescAttr(d: *value.Object) value.PropAttr {
    return .{
        .writable = if (d.getOwn("writable")) |w| w.toBoolean() else false,
        .enumerable = if (d.getOwn("enumerable")) |e| e.toBoolean() else false,
        .configurable = if (d.getOwn("configurable")) |c| c.toBoolean() else false,
    };
}

fn completedDescAccessor(d: *value.Object) ?value.Accessor {
    if (d.getOwn("get") == null and d.getOwn("set") == null) return null;
    return .{ .get = d.getOwn("get"), .set = d.getOwn("set") };
}

fn proxyTargetExtensible(self: *Interpreter, target: *value.Object) HostError!bool {
    if (target.proxyHandler() != null or target.proxy_revoked) return self.proxyIsExtensible(target);
    if (interpreter.isModuleNs(target)) return false;
    return target.isExtensible();
}

/// The non-configurable partition of [[GetOwnProperty]] for Proxy ownKeys.
/// Ordinary storage needs only attributes, not a freshly allocated JavaScript
/// descriptor per key. Exotic targets retain their full observable dispatch.
pub fn objectOwnPropertyNonConfigurable(self: *Interpreter, target: *value.Object, key: []const u8) HostError!bool {
    if (target.proxyHandler() == null and !target.proxy_revoked and
        !interpreter.isModuleNs(target) and target.typedArray() == null and
        target.boxedPrimitive() == null and target.hostClassHooks() == null and !target.is_array)
    {
        if (target.getOwn(key) != null or target.getAccessor(key) != null)
            return !target.getAttr(key).configurable;
        if (interpreter.isLazyFunctionPrototypeSlot(target, key)) return true;
        if (arrayIndexOf(key)) |index| {
            if (target.denseElement(index) != null) return !target.getAttr(key).configurable;
        }
        return false;
    }
    const target_root = try self.pushTempRoot(Value.obj(target));
    defer self.restoreTempRoots(target_root);
    const key_val = try self.keyToValue(key);
    const desc = try objectGetOwnPropertyDescriptor(self, Value.undef(), &.{ self.tempRoot(target_root, Value.obj(target)), key_val });
    return desc.isObject() and !completedDescAttr(desc.asObj()).configurable;
}

pub fn objectGetOwnPropertyDescriptor(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const key_arg = arg(args, 1);
    const key_arg_root = try self.pushTempRoot(key_arg);
    const ov = arg(args, 0);
    // ES2015+: ToObject(O) — null/undefined throw; a primitive boxes to its
    // wrapper (so `Object.getOwnPropertyDescriptor("ab", 0)` sees the chars).
    var o = if (ov.isObject()) ov.asObj() else try self.toObject(ov);
    const object_value = Value.obj(o);
    const object_root = try self.pushTempRoot(object_value);
    // ToPropertyKey can reenter. Own the encoded bytes for subsequent traps,
    // which may relocate the String cell that supplied them.
    const scratch = self.scratch_allocator orelse self.arena;
    const key = try scratch.dupe(u8, try self.keyOf(self.tempRoot(key_arg_root, key_arg)));
    defer scratch.free(key);
    o = self.tempRoot(object_root, object_value).asObj();
    // ToPropertyKey precedes [[GetOwnProperty]], including its ownership
    // check. Object.* and Reflect.* must not expose a restricted data slot.
    try self.checkRestricted(o);
    // Private members are internal slots — invisible to reflection.
    if (value.isPrivateKey(key)) return Value.undef();
    if (interpreter.isModuleNs(o)) {
        try interpreter.triggerDeferForKey(self, o, key); // `import defer`: a string [[GetOwnProperty]] evaluates first
        return interpreter.moduleNsDesc(self, self.tempRoot(object_root, object_value).asObj(), key);
    }

    // [[GetOwnProperty]] on a Proxy: the trap returns a descriptor object or
    // undefined; the result is normalized (CompletePropertyDescriptor). An
    // absent trap forwards to the target.
    if (o.proxyHandler() != null or o.proxy_revoked) {
        // Forwarding to the target, with or without a trap, recurses here
        // without a JS call frame; bound it like the other proxy traps (#940),
        // so a deep chain throws RangeError rather than overflowing (#968).
        try self.proxyDepth();
        if (o.proxy_revoked) return self.throwError("TypeError", "Cannot perform 'getOwnPropertyDescriptor' on a revoked proxy");
        const handler = o.proxyHandler().?;
        const tgt = o.proxyTarget() orelse return self.throwError("TypeError", "Cannot perform 'getOwnPropertyDescriptor' on a revoked proxy");
        const target_root = try self.pushTempRoot(Value.obj(tgt));
        const handler_root = try self.pushTempRoot(Value.obj(handler));
        const trap = try self.getProperty(Value.obj(handler), "getOwnPropertyDescriptor");
        if (trap.isUndefined() or trap.isNull()) {
            const fwd_key = try self.keyToValue(key);
            return objectGetOwnPropertyDescriptor(ctx, Value.undef(), &.{ self.tempRoot(target_root, Value.obj(tgt)), fwd_key });
        }
        if (!trap.isCallable()) return self.throwError("TypeError", "'getOwnPropertyDescriptor' property of a Proxy's handler should be callable");
        const trap_root = try self.pushTempRoot(trap);
        const key_v = try self.keyToValue(key);
        const res = try self.callValueWithThis(
            self.tempRoot(trap_root, trap),
            &.{ self.tempRoot(target_root, Value.obj(tgt)), key_v },
            self.tempRoot(handler_root, Value.obj(handler)),
        );
        if (!res.isUndefined() and !isRealObject(res)) return self.throwError("TypeError", "result of 'getOwnPropertyDescriptor' call should either be an Object or undefined");
        const result_root = try self.pushTempRoot(res);
        const tgt_key_v = try self.keyToValue(key);
        const target_desc = try objectGetOwnPropertyDescriptor(ctx, Value.undef(), &.{ self.tempRoot(target_root, Value.obj(tgt)), tgt_key_v });
        const descriptor_root = try self.pushTempRoot(target_desc);
        // 10.5.5 returns/throws for absent/non-configurable descriptors before
        // querying extensibility; nested Proxy targets can observe that order.
        if (res.isUndefined()) {
            if (target_desc.isObject()) {
                const target_attr = completedDescAttr(target_desc.asObj());
                if (!target_attr.configurable) return self.throwError("TypeError", "When the result of 'getOwnPropertyDescriptor' is undefined the target must be configurable");
                if (!try proxyTargetExtensible(self, self.tempRoot(target_root, Value.obj(tgt)).asObj()))
                    return self.throwError("TypeError", "proxy 'getOwnPropertyDescriptor' cannot report a property of a non-extensible target as absent");
            }
            return Value.undef();
        }
        const target_extensible = try proxyTargetExtensible(self, self.tempRoot(target_root, Value.obj(tgt)).asObj());
        const result_desc = (try readDescriptor(self, self.tempRoot(result_root, res).asObj())).complete();
        const result_attr: value.PropAttr = .{
            .writable = result_desc.writable orelse false,
            .enumerable = result_desc.enumerable.?,
            .configurable = result_desc.configurable.?,
        };
        if (!target_desc.isObject()) {
            if (!target_extensible) return self.throwError("TypeError", "Result from 'getOwnPropertyDescriptor' fails the IsCompatiblePropertyDescriptor test");
            if (!result_attr.configurable) return self.throwError("TypeError", "Result from 'getOwnPropertyDescriptor' can't be non-configurable when the 'target' doesn't have it as an own property or if it is a configurable own property on 'target'");
        } else {
            const target_obj = self.tempRoot(descriptor_root, target_desc).asObj();
            const target_attr = completedDescAttr(target_obj);
            const target_acc = completedDescAccessor(target_obj);
            const target_data = target_obj.getOwn("value");
            if (!target_attr.configurable and !try compatibleRedefine(target_attr, target_data, target_acc, result_desc))
                return self.throwError("TypeError", "proxy 'getOwnPropertyDescriptor' reported an incompatible descriptor");
            if (!result_attr.configurable) {
                if (target_attr.configurable) return self.throwError("TypeError", "Result from 'getOwnPropertyDescriptor' can't be non-configurable when the 'target' doesn't have it as an own property or if it is a configurable own property on 'target'");
                if (result_desc.writable) |w| {
                    if (!w and target_attr.writable)
                        return self.throwError("TypeError", "Result from 'getOwnPropertyDescriptor' can't be non-configurable and non-writable when the target's property is writable");
                }
            }
        }
        return result_desc.toObject(self);
    }

    // Integer-Indexed Exotic [[GetOwnProperty]]: a valid index is a configurable,
    // enumerable, writable data property; any other canonical numeric key is absent.
    if (o.typedArray()) |ta| {
        if (interpreter.canonicalNumericIndexString(key)) |n| {
            if (!interpreter.isValidIntegerIndex(ta, n)) return Value.undef();
            const el = try self.getProperty(Value.obj(o), key);
            return dataDescriptor(self, el, .{ .writable = true, .enumerable = true, .configurable = true });
        }
    }
    if (std.mem.eql(u8, key, "prototype") and Interpreter.jsFunctionHasOwnPrototypeSlot(o) and o.getOwn("prototype") == null and o.getAccessor("prototype") == null)
        _ = try self.getProperty(Value.obj(o), key);
    o = self.tempRoot(object_root, object_value).asObj();
    if (o.boxedPrimitive()) |p| {
        if (p.isString()) {
            if (std.mem.eql(u8, key, "length"))
                return dataDescriptor(self, Value.num(@floatFromInt(Interpreter.utf16LenOfValue(p))), .{ .writable = false, .enumerable = false, .configurable = false });
            if (arrayIndexOf(key)) |i| if (try self.stringIndexValueOf(p, i)) |ch|
                return dataDescriptor(self, ch, .{ .writable = false, .enumerable = true, .configurable = false });
        }
    }
    if (o.hostClassHooks()) |hooks| if (hooks.get) |get| {
        self.recordExecutionTier(.host_callbacks);
        switch (try get(@ptrCast(self), o, key)) {
            .unhandled => {},
            .value => |v| {
                const value_root = try self.pushTempRoot(v);
                const attr: value.PropAttr = if (hooks.attributes) |attributes|
                    if (blk: {
                        self.recordExecutionTier(.host_callbacks);
                        break :blk try attributes(@ptrCast(self), self.tempRoot(object_root, object_value).asObj(), key);
                    }) |a| a else .{ .writable = false, .enumerable = false, .configurable = true }
                else
                    .{ .writable = false, .enumerable = false, .configurable = true };
                return dataDescriptor(self, self.tempRoot(value_root, v), attr);
            },
        }
    };
    o = self.tempRoot(object_root, object_value).asObj();
    if (o.getAccessor(key)) |acc| {
        const a = o.getAttr(key);
        const acc_roots = try self.pushTempRootSlice(&.{
            acc.get orelse Value.undef(),
            acc.set orelse Value.undef(),
            Value.undef(),
        });
        defer self.restoreTempRoots(acc_roots);
        const desc = try self.newObject();
        self.setTempRoot(acc_roots + 2, desc);
        try self.tempRoot(acc_roots + 2, desc).asObj().setOwn(self.arena, self.root_shape, "get", self.tempRoot(acc_roots, acc.get orelse Value.undef()));
        try self.tempRoot(acc_roots + 2, desc).asObj().setOwn(self.arena, self.root_shape, "set", self.tempRoot(acc_roots + 1, acc.set orelse Value.undef()));
        try self.tempRoot(acc_roots + 2, desc).asObj().setOwn(self.arena, self.root_shape, "enumerable", Value.boolVal(a.enumerable));
        try self.tempRoot(acc_roots + 2, desc).asObj().setOwn(self.arena, self.root_shape, "configurable", Value.boolVal(a.configurable));
        return self.tempRoot(acc_roots + 2, desc);
    }
    if (o.getOwn(key)) |v| {
        const a = o.getAttr(key);
        return dataDescriptor(self, v, a);
    }
    if (!o.is_array) {
        if (arrayIndexOf(key)) |i| {
            if (o.denseElement(i)) |el|
                return dataDescriptor(self, el, o.getAttr(key));
        }
    }
    if (o.is_array) {
        // A real Array's exotic `length`. An arguments object's `length` is an
        // ordinary own property handled by the getOwn path above (so a deleted
        // one is absent), so exclude it here.
        if (!o.is_arguments and std.mem.eql(u8, key, "length")) {
            const w = if (o.attrsMap() != null) o.getAttr("length").writable else true;
            return dataDescriptor(self, Value.num(@floatFromInt(o.arrayLength())), .{ .writable = w, .enumerable = false, .configurable = false });
        }
        if (arrayIndexOf(key)) |i| {
            // A mapped arguments index reports its current parameter binding value.
            if (interpreter.argMapGet(o, i)) |bv|
                return dataDescriptor(self, bv, o.getAttr(key));
            // Per-index attributes recorded by `defineProperty` override the
            // all-true default for a dense element.
            if (o.denseElement(i)) |el|
                return dataDescriptor(self, el, o.getAttr(key));
        }
    }
    return Value.undef();
}

fn dataDescriptor(self: *Interpreter, v: Value, a: value.PropAttr) HostError!Value {
    const roots = try self.pushTempRootSlice(&.{ v, Value.undef() });
    defer self.restoreTempRoots(roots);
    const desc = try self.newObject();
    self.setTempRoot(roots + 1, desc);
    try self.tempRoot(roots + 1, desc).asObj().setOwn(self.arena, self.root_shape, "value", self.tempRoot(roots, v));
    try self.tempRoot(roots + 1, desc).asObj().setOwn(self.arena, self.root_shape, "writable", Value.boolVal(a.writable));
    try self.tempRoot(roots + 1, desc).asObj().setOwn(self.arena, self.root_shape, "enumerable", Value.boolVal(a.enumerable));
    try self.tempRoot(roots + 1, desc).asObj().setOwn(self.arena, self.root_shape, "configurable", Value.boolVal(a.configurable));
    return self.tempRoot(roots + 1, desc);
}

/// Parse a canonical array index (no leading zeros, < 2^32-1) from a key.
fn arrayIndexOf(key: []const u8) ?usize {
    if (key.len == 0) return null;
    if (key.len > 1 and key[0] == '0') return null;
    var n: usize = 0;
    for (key) |c| {
        if (c < '0' or c > '9') return null;
        const d = c - '0';
        if (n > 429496729 or (n == 429496729 and d > 4)) return null;
        n = n * 10 + d;
    }
    return n;
}

pub fn objectGetOwnPropertyNames(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    if (args.len > 0 and args[0].isObject()) try self.checkRestricted(args[0].asObj());
    // ToObject(arg): null/undefined throw; a primitive boxes (a String exposes
    // its character indices + "length").
    const o = try self.toObject(arg(args, 0));
    var obj_root: interpreter.OperandFrame(1) = .{};
    obj_root.enter(self);
    defer obj_root.leave(self);
    obj_root.slot(0).* = Value.obj(o);
    var keys_snapshot = try self.objectOwnKeysList(obj_root.slot(0).*.asObj());
    defer keys_snapshot.deinit();
    const keys = keys_snapshot.items;
    const result = try self.newArray();
    const result_root = try self.pushTempRoot(result);
    defer self.restoreTempRoots(result_root);
    // [[OwnPropertyKeys]] (proxy-aware, array-index/length-aware), string
    // keys only (symbols go to getOwnPropertySymbols).
    for (keys) |k| {
        if (value.isRealSymbolKey(k) or value.isHiddenInternalKey(k) or value.isPrivateKey(k)) continue;
        try self.tempRoot(result_root, result).asObj().appendElement(self.arena, try Value.strAlloc(self.arena, value.decodeStringKey(k)));
    }
    return self.tempRoot(result_root, result);
}

// ---- Number statics ----------------------------------------------------

pub fn numberIsInteger(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    const v = arg(args, 0);
    if (!v.isNumber()) return Value.boolVal(false);
    const n = v.asNum();
    return Value.boolVal(!std.math.isNan(n) and !std.math.isInf(n) and @trunc(n) == n);
}

pub fn numberIsSafeInteger(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    const v = arg(args, 0);
    if (!v.isNumber()) return Value.boolVal(false);
    const n = v.asNum();
    return Value.boolVal(!std.math.isNan(n) and !std.math.isInf(n) and @trunc(n) == n and @abs(n) <= 9007199254740991);
}

pub fn numberIsNaN(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    const v = arg(args, 0);
    return Value.boolVal(v.isNumber() and std.math.isNan(v.asNum()));
}

pub fn numberIsFinite(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    const v = arg(args, 0);
    return Value.boolVal(v.isNumber() and !std.math.isNan(v.asNum()) and !std.math.isInf(v.asNum()));
}

pub fn stringFromCharCode(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark: ?usize = if (needsTrailingArgRooting(args)) try self.pushTempRootSlice(args) else null;
    defer if (root_mark) |m| self.restoreTempRoots(m);
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    for (args, 0..) |c, idx| {
        const cur = if (root_mark) |mark| self.tempRoot(mark + idx, c) else c;
        const n = try self.toNumberV(cur);
        const code: u16 = if (std.math.isNan(n) or std.math.isInf(n)) 0 else @intFromFloat(@mod(@trunc(n), 65536));
        try appendCodePointWtf8(out_alloc, &buf, @intCast(code));
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}

/// Append code point `cp` (already validated to be ≤ 0x10FFFF) to `buf`. A lone
/// surrogate, which `std.unicode.utf8Encode` rejects, is emitted in the generic
/// 3-byte form (WTF-8) so `String.fromCodePoint(0xD800)` succeeds.
fn appendCodePointWtf8(arena: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), cp: u21) std.mem.Allocator.Error!void {
    var tmp: [4]u8 = undefined;
    if (std.unicode.utf8Encode(cp, &tmp)) |n| {
        try buf.appendSlice(arena, tmp[0..n]);
    } else |_| {
        try buf.append(arena, @intCast(0xE0 | (cp >> 12)));
        try buf.append(arena, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try buf.append(arena, @intCast(0x80 | (cp & 0x3F)));
    }
}

/// `String.fromCodePoint(...cps)` — like fromCharCode but validates that each
/// argument is an integer code point in [0, 0x10FFFF] (else RangeError). In
/// this byte-string engine a code point is emitted as its UTF-8 encoding.
pub fn stringFromCodePoint(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const root_mark: ?usize = if (needsTrailingArgRooting(args)) try self.pushTempRootSlice(args) else null;
    defer if (root_mark) |m| self.restoreTempRoots(m);
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    try buf.ensureTotalCapacity(out_alloc, args.len * 4);
    for (args, 0..) |c, idx| {
        // ToNumber(arg) runs valueOf/@@toPrimitive (and throws for a Symbol/BigInt)
        // BEFORE the integer-code-point range check.
        const cur = if (root_mark) |mark| self.tempRoot(mark + idx, c) else c;
        const n = try self.toNumberV(cur);
        if (std.math.isNan(n) or @trunc(n) != n or n < 0 or n > 0x10FFFF)
            return self.throwError("RangeError", "Invalid code point");
        const cp: u21 = @intFromFloat(n);
        // A lone surrogate (0xD800–0xDFFF) is a valid fromCodePoint argument even
        // though it is not a valid UTF-8 scalar; encode it as WTF-8 (the generic
        // 3-byte form) rather than rejecting it the way std.unicode does.
        try appendCodePointWtf8(out_alloc, &buf, cp);
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}

/// `String.raw(template, ...subs)` — reassemble a template literal from its
/// `raw` strings interleaved with the substitutions (ToString'd). Generic over
/// any array-like with a `raw` whose `length` and indices it reads via [[Get]].
pub fn stringRaw(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const cooked = arg(args, 0);
    if (cooked.isNull() or cooked.isUndefined())
        return self.throwError("TypeError", "String.raw requires template not be null or undefined");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const subs: []const Value = if (args.len > 1) args[1..] else &.{};
    const subs_root = try self.pushTempRootSlice(subs);
    const raw = try self.getProperty(cooked, "raw");
    if (raw.isNull() or raw.isUndefined())
        return self.throwError("TypeError", "String.raw requires template.raw not be null or undefined");
    const raw_root = try self.pushTempRoot(raw);
    // ToLength(Get(raw,"length")) — ToNumber throws for a Symbol/BigInt length.
    const segs = interpreter.toLen(try self.toNumberV(try self.getProperty(self.tempRoot(raw_root, raw), "length")));
    if (segs == 0) return Value.str("");
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    var s_frame: interpreter.OperandFrame(1) = .{};
    s_frame.enter(self);
    defer s_frame.leave(self);
    var i: usize = 0;
    while (i < segs) : (i += 1) {
        var key_buf: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}", .{i}) catch unreachable;
        // ToString of each cooked segment and substitution runs valueOf/toString
        // (and throws for a Symbol), propagating any abrupt completion.
        {
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const seg = try self.toStringWtf8RootedIn(scratch.allocator(), try self.getProperty(self.tempRoot(raw_root, raw), key), s_frame.slot(0));
            try buf.appendSlice(out_alloc, seg);
            s_frame.slot(0).* = Value.undef();
        }
        if (i + 1 == segs) break;
        if (i < subs.len) {
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const sub = try self.toStringWtf8RootedIn(scratch.allocator(), self.tempRoot(subs_root + i, subs[i]), s_frame.slot(0));
            try buf.appendSlice(out_alloc, sub);
            s_frame.slot(0).* = Value.undef();
        }
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}

// ---- JSON --------------------------------------------------------------

const JsonSnapshotBacking = struct {
    fixed: std.heap.FixedBufferAllocator,
    fallback: std.mem.Allocator,

    fn init(storage: []u8, fallback: std.mem.Allocator) JsonSnapshotBacking {
        return .{ .fixed = .init(storage), .fallback = fallback };
    }

    fn allocator(self: *JsonSnapshotBacking) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *JsonSnapshotBacking = @ptrCast(@alignCast(ctx));
        return self.fixed.allocator().rawAlloc(len, alignment, ret_addr) orelse
            self.fallback.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *JsonSnapshotBacking = @ptrCast(@alignCast(ctx));
        if (self.fixed.ownsSlice(memory))
            return self.fixed.allocator().rawResize(memory, alignment, new_len, ret_addr);
        return self.fallback.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *JsonSnapshotBacking = @ptrCast(@alignCast(ctx));
        if (self.fixed.ownsSlice(memory))
            return self.fixed.allocator().rawRemap(memory, alignment, new_len, ret_addr);
        return self.fallback.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *JsonSnapshotBacking = @ptrCast(@alignCast(ctx));
        if (self.fixed.ownsSlice(memory))
            self.fixed.allocator().rawFree(memory, alignment, ret_addr)
        else
            self.fallback.rawFree(memory, alignment, ret_addr);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
};

pub fn jsonStringify(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const a = self.arena;
    const temporary_allocator = gc_mod.temporaryAllocator(a);
    // Keep the ordinary small-object key vectors off the shared heap. The
    // fallback remains exact for wide objects, deletion histories, and accessors.
    var key_snapshot_storage: [4096]u8 align(@alignOf(usize)) = undefined;
    var key_snapshot_backing = JsonSnapshotBacking.init(&key_snapshot_storage, temporary_allocator);
    const allocators_equal = temporary_allocator.vtable == a.vtable and
        (temporary_allocator.vtable == std.heap.smp_allocator.vtable or
            temporary_allocator.vtable == std.heap.page_allocator.vtable or
            (@import("builtin").link_libc and temporary_allocator.vtable == std.heap.c_allocator.vtable) or
            temporary_allocator.ptr == a.ptr);
    var key_snapshot_arena: ?std.heap.ArenaAllocator = if (allocators_equal)
        null
    else
        std.heap.ArenaAllocator.init(key_snapshot_backing.allocator());
    defer if (key_snapshot_arena) |*arena| arena.deinit();
    var allow_scratch = self.stringScratch();
    defer allow_scratch.deinit();
    var st = Stringifier{
        .self = self,
        .cycle_allocator = temporary_allocator,
        .frame_allocator = temporary_allocator,
        .output_allocator = temporary_allocator,
        .key_snapshot_allocator = if (key_snapshot_arena) |*arena| arena.allocator() else null,
    };
    defer st.active.deinit(temporary_allocator, temporary_allocator);
    defer st.indent.deinit(temporary_allocator);

    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const val0_arg = arg(args, 0);
    const val0_root: ?usize = if (val0_arg.isObject() or val0_arg.isString())
        try self.pushTempRoot(val0_arg)
    else
        null;
    const replacer_arg = arg(args, 1);
    const replacer_root: ?usize = if (replacer_arg.isObject() or replacer_arg.isString())
        try self.pushTempRoot(replacer_arg)
    else
        null;
    const space_arg = arg(args, 2);
    const space_root: ?usize = if (space_arg.isObject() or space_arg.isString())
        try self.pushTempRoot(space_arg)
    else
        null;

    // arg 1 — replacer: a callable (transform) or an array (property allowlist).
    const replacer = if (replacer_root) |r| self.tempRoot(r, replacer_arg) else replacer_arg;
    if (replacer.isObject()) {
        if (replacer.asObj().isCallableObject()) {
            st.replacer_fn = replacer;
            st.replacer_fn_root = replacer_root;
        } else if (try interpreter.objectToStringIsArray(self, replacer.asObj())) {
            // PropertyList: read via LengthOfArrayLike + Get(replacer, ToString(i))
            // so a Proxy/array-like replacer's traps run (and abrupts propagate).
            const allow_alloc = allow_scratch.allocator();
            var allow: std.ArrayListUnmanaged([]const u8) = .empty;
            const membership_allocator = gc_mod.temporaryAllocator(a);
            var allow_seen: JsonPropertyListIndex = .empty;
            defer allow_seen.deinit(membership_allocator);
            var allow_hash_context: ?JsonStringHashContext = null;
            const rlen = interpreter.toLen(try self.toNumberV(try self.getProperty(self.tempRoot(replacer_root.?, replacer_arg), "length")));
            var idx: usize = 0;
            while (idx < rlen) : (idx += 1) {
                var ikey_buf: [32]u8 = undefined;
                const ikey = std.fmt.bufPrint(&ikey_buf, "{d}", .{idx}) catch unreachable;
                const item = try self.getProperty(self.tempRoot(replacer_root.?, replacer_arg), ikey);
                const item_root = try self.pushTempRoot(item);
                defer self.restoreTempRoots(item_root);
                // Items are property keys: strings as-is, numbers ToString'd,
                // String/Number wrappers unwrapped; anything else is ignored.
                var k: ?[]const u8 = null;
                switch (item.kind()) {
                    .string => k = try item.asWtf8(allow_alloc),
                    .number => k = try value.numberToString(allow_alloc, item.asNum()),
                    // A String/Number wrapper is ToString'd (invoking its own
                    // toString, e.g. an overridden one), not unwrapped raw.
                    .object => if (item.asObj().boxedPrimitive()) |p| switch (p.kind()) {
                        .string, .number => {
                            const s = try self.toStringValue(self.tempRoot(item_root, item));
                            k = try allow_alloc.dupe(u8, try s.asWtf8(allow_alloc));
                        },
                        else => {},
                    },
                    else => {},
                }
                if (k) |key| {
                    const encoded = try value.encodeStringKey(allow_alloc, key);
                    const storage_key = try allow_alloc.dupe(u8, encoded);
                    const seen = if (allow_hash_context) |hash_context|
                        try allow_seen.getOrPutContext(membership_allocator, storage_key, hash_context)
                    else blk: {
                        const hash_context = JsonStringHashContext{ .seed = try self.newSecureHashSeed() };
                        const entry = try allow_seen.getOrPutContext(membership_allocator, storage_key, hash_context);
                        // Do not publish the invocation context until the first
                        // table mutation succeeds. An OOM aborts stringify with
                        // no half-installed membership state.
                        allow_hash_context = hash_context;
                        break :blk entry;
                    };
                    if (!seen.found_existing) try allow.append(allow_alloc, storage_key);
                }
            }
            st.allow = allow.items;
        }
    }

    // arg 2 — space: up to 10 spaces (number) or the first 10 chars (string);
    // a Number wrapper is ToNumber'd and a String wrapper ToString'd (running
    // any overridden valueOf/toString), not unwrapped raw.
    var space = if (space_root) |r| self.tempRoot(r, space_arg) else space_arg;
    if (space.isObject()) if (space.asObj().boxedPrimitive()) |p| {
        // Compute into a temp first (result-location aliasing — see serialize).
        switch (p.kind()) {
            .number => {
                const n = try self.toNumberV(space);
                space = Value.num(n);
            },
            .string => {
                space = try self.toStringValue(space);
            },
            else => space = p,
        }
    };
    switch (space.kind()) {
        .number => {
            const ten_spaces = "          ";
            const n = space.asNum();
            const cnt: usize = if (std.math.isNan(n) or n < 1) 0 else @intFromFloat(@min(@trunc(n), 10));
            st.gap = ten_spaces[0..cnt];
        },
        .string => {
            // ECMA-262 JSON.stringify step 8: `gap` is the first ten UTF-16
            // code units, not ten WTF-8 bytes or ten Unicode scalar values.
            // Copy into `allow_scratch` so GC compaction during user callbacks
            // cannot move a borrowed StringCell buffer and nothing leaks to `a`.
            const gap_alloc = allow_scratch.allocator();
            if (space.strIsAscii()) {
                const sp = space.asStr();
                st.gap = try gap_alloc.dupe(u8, sp[0..@min(sp.len, 10)]);
            } else if (space.strIsFlatLatin1()) {
                const flat = space.asStr();
                st.gap = try strcell.latin1FlatToWtf8(gap_alloc, flat[0..@min(flat.len, 10)]);
            } else {
                const prefix = try Interpreter.stringPrefixUtf16In(gap_alloc, space.asStr(), 10);
                st.gap = try gap_alloc.dupe(u8, prefix);
            }
        },
        else => {},
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(temporary_allocator);
    const live_val0 = if (val0_root) |r| self.tempRoot(r, val0_arg) else val0_arg;
    if (st.replacer_fn == null) {
        // SerializeJSONProperty's root holder is observable only as the `this`
        // value of a callable replacer. Without one, its own "" data property
        // can be supplied directly while preserving toJSON's key and receiver.
        if (!try st.serializeRoot(&buf, live_val0)) return Value.undef();
    } else {
        const holder = (try self.newObject()).asObj();
        const holder_root = try self.pushTempRoot(Value.obj(holder));
        const live_val0_after = if (val0_root) |r| self.tempRoot(r, val0_arg) else val0_arg;
        try self.tempRoot(holder_root, Value.obj(holder)).asObj().setOwn(self.arena, self.root_shape, "", live_val0_after);
        if (!try st.serialize(&buf, self.tempRoot(holder_root, Value.obj(holder)), "")) return Value.undef();
    }
    // The precise heap's temporary allocator is also the managed string
    // factory's backing allocator. Transfer the completed canonical output so
    // the factory can consume or transcode it without first copying the whole
    // JSON text into a second canonical buffer. Arena-only contexts keep the
    // same ownership path they already used.
    return try Value.strOwned(temporary_allocator, try buf.toOwnedSlice(temporary_allocator));
}

/// Carries the `JSON.stringify` options (replacer / allowlist / indent gap)
/// and the invocation-local stacks used by its iterative serialization.
const Stringifier = struct {
    self: *Interpreter,
    cycle_allocator: std.mem.Allocator,
    frame_allocator: std.mem.Allocator,
    output_allocator: std.mem.Allocator,
    /// Present only when the active precise heap exposes reclaimable temporary
    /// backing. Arena-only contexts retain their established allocation path.
    key_snapshot_allocator: ?std.mem.Allocator,
    replacer_fn: ?Value = null,
    replacer_fn_root: ?usize = null,
    allow: ?[]const []const u8 = null,
    gap: []const u8 = "",
    indent: std.ArrayListUnmanaged(u8) = .empty,
    active: JsonActiveStack = .{},
    stable_key_cache: [stable_key_cache_capacity]?StableKeyCacheEntry = @splat(null),
    stable_key_cache_next: u8 = 0,

    const PreparedDisposition = enum {
        omitted,
        complete,
        descended,
    };

    const direct_object_value_limit = 8;
    const stable_key_cache_capacity = 4;

    const StableKeyCacheEntry = struct {
        shape: *Shape,
        keys: []const value.Object.StableOwnDataKey,
    };

    const Frame = interpreter.JsonStringifyFrame;

    const inline_frame_capacity = 8;

    /// Keep ordinary JSON nesting allocation-free, then spill exactly once for
    /// deep inputs. Pointers returned by `at` remain valid until `append`, just
    /// like ArrayList pointers; the dispatcher already reacquires its parent by
    /// stable index after every descendant append.
    const FrameStack = struct {
        inline_frames: [inline_frame_capacity]Frame = undefined,
        inline_len: usize = 0,
        heap_frames: std.ArrayListUnmanaged(Frame) = .empty,
        cache: ?*interpreter.JsonStringifyFrameCache = null,
        spilled: bool = false,
        peak_len: usize = 0,

        fn deinit(stack: *@This(), self: *Interpreter, allocator: std.mem.Allocator) void {
            if (stack.cache) |cache| {
                cache.frames.items.len = 0;
                cache.leased = false;
                cache.finishInvocation(stack.peak_len);
            } else {
                stack.heap_frames.deinit(allocator);
                // A shallow invocation never leases an existing cache. Still
                // publish its working set so it can release backing retained by
                // an earlier deep call. A reentrant fallback must not mutate the
                // outer invocation's active lease or retention history.
                if (self.json_stringify_frame_cache) |cache|
                    if (!cache.leased) cache.finishInvocation(stack.peak_len);
            }
        }

        inline fn len(stack: *const @This()) usize {
            return if (!stack.spilled)
                stack.inline_len
            else if (stack.cache) |cache|
                cache.frames.items.len
            else
                stack.heap_frames.items.len;
        }

        inline fn at(stack: *@This(), index: usize) *Frame {
            std.debug.assert(index < stack.len());
            if (!stack.spilled) return &stack.inline_frames[index];
            return if (stack.cache) |cache|
                &cache.frames.items[index]
            else
                &stack.heap_frames.items[index];
        }

        fn append(stack: *@This(), self: *Interpreter, allocator: std.mem.Allocator, frame: Frame) std.mem.Allocator.Error!void {
            if (!stack.spilled and stack.inline_len < stack.inline_frames.len) {
                stack.inline_frames[stack.inline_len] = frame;
                stack.inline_len += 1;
                stack.peak_len = @max(stack.peak_len, stack.inline_len);
                return;
            }
            if (!stack.spilled) {
                if (self.scratch_allocator) |cache_allocator| {
                    const cache = self.json_stringify_frame_cache orelse cache: {
                        const fresh = try cache_allocator.create(interpreter.JsonStringifyFrameCache);
                        fresh.* = .init(cache_allocator, self.json_stringify_frame_cache_memory_stats);
                        self.json_stringify_frame_cache = fresh;
                        break :cache fresh;
                    };
                    if (!cache.leased) {
                        cache.leased = true;
                        cache.frames.items.len = 0;
                        stack.cache = cache;
                    }
                }
                if (stack.cache) |cache| {
                    const previous_capacity = cache.frames.capacity;
                    try cache.frames.ensureTotalCapacityPrecise(cache.allocator, stack.inline_frames.len * 2);
                    cache.recordCapacityChange(previous_capacity);
                    cache.frames.appendSliceAssumeCapacity(stack.inline_frames[0..stack.inline_len]);
                } else {
                    try stack.heap_frames.ensureTotalCapacityPrecise(allocator, stack.inline_frames.len * 2);
                    stack.heap_frames.appendSliceAssumeCapacity(stack.inline_frames[0..stack.inline_len]);
                }
                stack.spilled = true;
            }
            if (stack.cache) |cache| {
                const previous_capacity = cache.frames.capacity;
                try cache.frames.append(cache.allocator, frame);
                cache.recordCapacityChange(previous_capacity);
            } else {
                try stack.heap_frames.append(allocator, frame);
            }
            stack.peak_len = @max(stack.peak_len, stack.len());
        }

        inline fn removeLast(stack: *@This()) void {
            if (stack.spilled) {
                if (stack.cache) |cache| {
                    std.debug.assert(cache.frames.items.len != 0);
                    cache.frames.items.len -= 1;
                } else {
                    std.debug.assert(stack.heap_frames.items.len != 0);
                    stack.heap_frames.items.len -= 1;
                }
                return;
            }
            std.debug.assert(stack.inline_len != 0);
            stack.inline_len -= 1;
        }
    };

    /// SerializeJSONProperty: write `holder[key]` (after toJSON + replacer +
    /// wrapper unwrapping) into `buf`. Returns false when the value is omitted.
    fn serialize(st: *Stringifier, buf: *std.ArrayListUnmanaged(u8), holder: Value, key: []const u8) HostError!bool {
        return st.serializeIterative(buf, null, holder, key, null, null);
    }

    fn serializeRoot(st: *Stringifier, buf: *std.ArrayListUnmanaged(u8), root: Value) HostError!bool {
        return st.serializeIterative(buf, root, Value.undef(), "", null, null);
    }

    /// Run SerializeJSONProperty as a heap-bounded state machine. Each active
    /// container owns one precise-GC root and one logical depth increment until
    /// its closing delimiter is emitted. Callback order and live property reads
    /// stay synchronous; only ordinary array/object continuation moves off the
    /// native stack.
    fn serializeIterative(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        initial: ?Value,
        holder: Value,
        key: []const u8,
        ordinary_object: ?*value.Object,
        stable_key: ?value.Object.StableOwnDataKey,
    ) HostError!bool {
        const self = st.self;
        const depth_mark = self.depth;
        const roots_mark = self.gc_temp_roots.items.len;
        defer self.depth = depth_mark;
        defer self.restoreTempRoots(roots_mark);

        var frames: FrameStack = .{};
        defer frames.deinit(self, st.frame_allocator);
        const has_precise_roots = self.gc != null;

        self.depth += 1;
        try self.stackGuard();
        const first_disposition = if (initial) |loaded|
            try st.prepareLoaded(buf, &frames, loaded, holder, key)
        else
            try st.prepareProperty(buf, &frames, holder, key, ordinary_object, stable_key);
        switch (first_disposition) {
            .omitted => {
                self.depth -= 1;
                return false;
            },
            .complete => {
                self.depth -= 1;
                return true;
            },
            .descended => {},
        }

        while (frames.len() != 0) {
            const frame_index = frames.len() - 1;
            switch (frames.at(frame_index).*) {
                .array => |*frame| {
                    // Stay in one frame while siblings complete immediately.
                    // Only a real descendant returns to the outer dispatcher;
                    // its append may have invalidated this frame pointer.
                    const array_len = frame.len;
                    const holder_fallback = frame.holder;
                    const direct_ordinary = frame.direct_ordinary;
                    var index = frame.next_index;
                    var descended = false;
                    while (index < array_len) : (index += 1) {
                        const rooted_holder = if (has_precise_roots)
                            self.gc_temp_roots.items[roots_mark + frame_index]
                        else
                            holder_fallback;
                        if (index != 0) try buf.append(st.output_allocator, ',');
                        try st.newlineIndent(buf);

                        self.depth += 1;
                        try self.stackGuard();
                        const disposition = try st.prepareArrayElement(
                            buf,
                            &frames,
                            rooted_holder,
                            index,
                            direct_ordinary,
                        );
                        switch (disposition) {
                            .omitted => {
                                self.depth -= 1;
                                try buf.appendSlice(st.output_allocator, "null");
                            },
                            .complete => self.depth -= 1,
                            .descended => {
                                frames.at(frame_index).array.next_index = index + 1;
                                descended = true;
                                break;
                            },
                        }
                    }
                    if (!descended) try st.finishTopFrame(buf, &frames, roots_mark);
                },
                .object => |*frame| {
                    object_entries: while (true) {
                        if (frame.next_index == frame.len()) {
                            try st.finishTopFrame(buf, &frames, roots_mark);
                            break :object_entries;
                        }

                        const snapshot = if (frame.stable_keys) |stable_keys|
                            stable_keys[frame.next_index]
                        else
                            null;
                        const entry_key = if (snapshot) |stable| stable.name else frame.keys[frame.next_index];
                        frame.next_index += 1;
                        if (jsonHiddenKey(entry_key)) continue :object_entries;

                        // Publish neither punctuation nor a property name when
                        // the prepared value is omitted. Descendants write into
                        // the authoritative output after this rollback mark.
                        const mark = buf.items.len;
                        if (frame.count != 0) try buf.append(st.output_allocator, ',');
                        try st.newlineIndent(buf);
                        try writeJsonString(st.output_allocator, buf, value.decodeStringKey(entry_key));
                        try buf.append(st.output_allocator, ':');
                        if (st.gap.len != 0) try buf.append(st.output_allocator, ' ');

                        const rooted_holder = if (has_precise_roots)
                            self.gc_temp_roots.items[roots_mark + frame_index]
                        else
                            frame.holder;
                        const direct_object: ?*value.Object = if (frame.direct_ordinary) rooted_holder.asObj() else null;
                        self.depth += 1;
                        try self.stackGuard();
                        const disposition = try st.prepareProperty(
                            buf,
                            &frames,
                            rooted_holder,
                            entry_key,
                            direct_object,
                            snapshot,
                        );
                        if (disposition == .omitted) {
                            self.depth -= 1;
                            buf.shrinkRetainingCapacity(mark);
                            continue :object_entries;
                        }

                        // The child may already have grown/reallocated the
                        // stack, so update the parent through its stable index.
                        frames.at(frame_index).object.count += 1;
                        switch (disposition) {
                            .omitted => unreachable,
                            .complete => self.depth -= 1,
                            .descended => break :object_entries,
                        }
                    }
                },
            }
        }
        return true;
    }

    /// Perform the observable live Get for one snapshotted object key, then
    /// prepare and, when necessary, descend into the resulting value.
    fn prepareProperty(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        frames: *FrameStack,
        holder: Value,
        key: []const u8,
        ordinary_object: ?*value.Object,
        stable_key: ?value.Object.StableOwnDataKey,
    ) HostError!PreparedDisposition {
        const self = st.self;
        if (stable_key) |snapshot| {
            const object = ordinary_object orelse unreachable;
            if (object.valueAtStableOwnDataKey(snapshot)) |loaded|
                return st.prepareLoaded(buf, frames, loaded, holder, key);
        }
        if (ordinary_object) |object| switch (object.namedOwnPropertySnapshot(key)) {
            .data => |own| return st.prepareLoaded(buf, frames, own.value, holder, key),
            .accessor, .absent => {},
        };
        return st.prepareLoaded(buf, frames, try self.getProperty(holder, key), holder, key);
    }

    fn prepareLoaded(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        frames: *FrameStack,
        initial: Value,
        holder: Value,
        key: []const u8,
    ) HostError!PreparedDisposition {
        const self = st.self;
        const output_allocator = st.output_allocator;
        // Scoped roots for toJSON / replacer / boxed-primitive coercion.
        // Restored BEFORE `pushContainer` so each container frame keeps its
        // exact `roots_mark + frame_index` slot in `serializeIterative`.
        const prep_mark = self.gc_temp_roots.items.len;
        var prep_restored = false;
        defer if (!prep_restored) self.restoreTempRoots(prep_mark);

        var v = initial;
        const v_root = try self.pushTempRoot(v);
        const holder_root = try self.pushTempRoot(holder);
        if (v.isObject() and !v.asObj().is_symbol) {
            const tj = try self.getProperty(self.tempRoot(v_root, v), "toJSON");
            if (tj.isObject() and tj.asObj().isCallableObject()) {
                const tj_root = try self.pushTempRoot(tj);
                const key_val = try Value.strAlloc(self.arena, value.decodeStringKey(key));
                v = try self.callValueWithThis(self.tempRoot(tj_root, tj), &.{key_val}, self.tempRoot(v_root, v));
                self.setTempRoot(v_root, v);
            }
        }
        if (st.replacer_fn) |rf| {
            const key_val = try Value.strAlloc(self.arena, value.decodeStringKey(key));
            const live_rf = if (st.replacer_fn_root) |rr| self.tempRoot(rr, rf) else rf;
            v = try self.callValueWithThis(live_rf, &.{ key_val, self.tempRoot(v_root, v) }, self.tempRoot(holder_root, holder));
            self.setTempRoot(v_root, v);
        }
        v = self.tempRoot(v_root, v);
        // A JSON.rawJSON object emits its validated text verbatim.
        if (v.isObject() and v.asObj().behavior.is_raw_json) {
            var raw_scratch = self.stringScratch();
            defer raw_scratch.deinit();
            const raw = try (v.asObj().getOwn("rawJSON") orelse Value.str("")).asWtf8(raw_scratch.allocator());
            try buf.appendSlice(output_allocator, raw);
            return .complete;
        }
        // SerializeJSONProperty: a [[NumberData]] wrapper → ToNumber, a
        // [[StringData]] wrapper → ToString (both run overridden valueOf/toString),
        // a [[BooleanData]] wrapper → its boolean.
        if (v.isObject()) if (v.asObj().boxedPrimitive()) |p| {
            // Compute into a temp first: `v = Value.num(toNumberV(v))` would
            // clobber v's tag before toNumberV reads it (result-location aliasing).
            switch (p.kind()) {
                .number => {
                    const n = try self.toNumberV(v);
                    v = Value.num(n);
                },
                .string => {
                    v = try self.toStringValue(v);
                },
                .boolean => v = p,
                // ECMA-262 25.5.2.1 step 4.d unwraps [[BigIntData]] (which then
                // throws TypeError below), while boxed Symbol objects stay objects ("{}").
                .object => if (p.asObj().is_bigint) {
                    v = p;
                },
                else => {},
            }
            self.setTempRoot(v_root, v);
            v = self.tempRoot(v_root, v);
        };
        // A BigInt (primitive or [[BigIntData]] wrapper) is not serializable.
        if (v.isObject() and v.asObj().is_bigint)
            return self.throwError("TypeError", "JSON.stringify cannot serialize BigInt.");
        switch (v.kind()) {
            .undefined => return .omitted,
            .null => try buf.appendSlice(output_allocator, "null"),
            .boolean => try buf.appendSlice(output_allocator, if (v.asBool()) "true" else "false"),
            .number => {
                const n = v.asNum();
                if (std.math.isNan(n) or std.math.isInf(n)) {
                    try buf.appendSlice(output_allocator, "null");
                } else if (n == 0) {
                    try buf.append(output_allocator, '0');
                } else if (@floor(n) == n and @abs(n) < 9.007199254740992e15) {
                    var num_buf: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&num_buf, "{d}", .{@as(i64, @intFromFloat(n))}) catch unreachable;
                    try buf.appendSlice(output_allocator, s);
                } else {
                    var num_buf: [128]u8 = undefined;
                    var fba = std.heap.FixedBufferAllocator.init(&num_buf);
                    if (value.numberToString(fba.allocator(), n)) |s| {
                        try buf.appendSlice(output_allocator, s);
                    } else |_| {
                        var num_scratch = self.stringScratch();
                        defer num_scratch.deinit();
                        const s = try value.numberToString(num_scratch.allocator(), n);
                        try buf.appendSlice(output_allocator, s);
                    }
                }
            },
            .string => try writeJsonValueString(output_allocator, buf, v),
            .object => {
                const o = v.asObj();
                if (o.isCallableObject() or o.is_symbol) return .omitted;
                const live_v = self.tempRoot(v_root, v);
                self.restoreTempRoots(prep_mark);
                prep_restored = true;
                return if (try st.pushContainer(buf, frames, live_v)) .descended else .complete;
            },
        }
        return .complete;
    }

    /// Reuse immutable key/slot order for objects that publish the same Shape.
    /// The Object still validates its own accessor, attribute, and historical
    /// key-order metadata before every hit, so this cache changes allocation
    /// and shape-walk cost only—not the per-object snapshot decision.
    fn stableOwnDataKeys(
        st: *Stringifier,
        object: *value.Object,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!?[]const value.Object.StableOwnDataKey {
        for (st.stable_key_cache) |cached| if (cached) |entry| {
            if (object.hasStableOwnDataKeysShape(entry.shape)) return entry.keys;
        };

        const keys = try object.stableOwnDataKeysSnapshot(allocator);
        if (keys) |snapshot| if (snapshot.len != 0) {
            const slot: usize = st.stable_key_cache_next;
            st.stable_key_cache[slot] = .{ .shape = snapshot[0].shape, .keys = snapshot };
            st.stable_key_cache_next = @intCast((slot + 1) % stable_key_cache_capacity);
        };
        return keys;
    }

    /// Enter one container and either publish a continuation frame or emit an
    /// empty/primitive container immediately. Callback-free ordinary leaves
    /// remain native-stack rooted, as the old recursive walk did; every path
    /// that can invoke user code or suspend in a continuation first publishes a
    /// precise root.
    noinline fn pushContainer(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        frames: *FrameStack,
        container: Value,
    ) HostError!bool {
        const self = st.self;
        const a = self.arena;
        const object = container.asObj();
        const identity = value.RuntimeObjectIdentity.init(object);
        // Check the active path before any tentative output so an ancestor
        // cycle still wins over a later allocation failure. Primitive-only
        // leaves cannot contain a descendant cycle, so they need no matching
        // push/pop after this exact membership check.
        if (st.active.contains(identity))
            return self.throwError("TypeError", "JSON.stringify cannot serialize cyclic structures.");

        // A direct primitive leaf neither invokes JavaScript nor reaches a
        // moving safepoint. Allocation-failure collection conservatively scans
        // this native Value, so avoid publishing a temporary precise root only
        // to remove it before returning. A failed tentative pass rolls its bytes
        // back and enters the fully rooted continuation path below.
        var direct_shape: ?*value.Object = null;
        var direct_snapshots: ?[]const value.Object.StableOwnDataKey = null;
        var direct_values: [direct_object_value_limit]Value = undefined;
        if (st.replacer_fn == null and !self.lock_microtasks) {
            const initial_shape = try st.jsonShape(object);
            direct_shape = initial_shape;
            if (initial_shape.is_array) {
                const direct_ordinary = jsonDirectOrdinaryArray(object, initial_shape);
                const array_len = initial_shape.arrayLength();
                const direct_child_parent: ?value.RuntimeObjectIdentity = if (array_len > 1) identity else null;
                if (direct_ordinary and
                    try st.serializeDirectPrimitiveArray(buf, container, array_len, direct_child_parent))
                {
                    return false;
                }
            } else if (st.allow == null and jsonDirectOrdinaryObject(object, initial_shape)) {
                const key_allocator = st.key_snapshot_allocator orelse a;
                direct_snapshots = try st.stableOwnDataKeys(object, key_allocator);
                if (direct_snapshots) |snapshots| {
                    // Small ordinary objects dominate mixed JSON records. Read
                    // their stable values before output so a nested member
                    // selects the frame path without emitting and rolling back
                    // every preceding primitive member. A primitive-only leaf
                    // reuses the captured Values and remains one observable
                    // read per key.
                    const preloaded: ?[]const Value = if (snapshots.len > 1 and snapshots.len <= direct_values.len) preload: {
                        for (snapshots, 0..) |snapshot, index| {
                            if (jsonHiddenKey(snapshot.name)) {
                                direct_values[index] = Value.undef();
                                continue;
                            }
                            const loaded = object.valueAtStableOwnDataKey(snapshot) orelse break :preload null;
                            if (loaded.isObject()) break :preload null;
                            direct_values[index] = loaded;
                        }
                        break :preload direct_values[0..snapshots.len];
                    } else null;
                    const direct_child_parent: ?value.RuntimeObjectIdentity = if (snapshots.len > 1) identity else null;
                    if ((preloaded != null or direct_child_parent != null) and
                        try st.serializeDirectPrimitiveObject(buf, container, snapshots, preloaded, direct_child_parent))
                    {
                        return false;
                    }
                }
            }
        }

        try st.active.appendAbsent(self, st.cycle_allocator, st.cycle_allocator, identity);

        const root_mark = try self.pushTempRoot(container);
        const holder = self.tempRoot(root_mark, container);
        // The callback-free preflight cannot reach a moving safepoint, so its
        // resolved shape remains valid across precise-root publication.
        const shape = direct_shape orelse try st.jsonShape(holder.asObj());
        if (shape.is_array) {
            const direct_ordinary = jsonDirectOrdinaryArray(holder.asObj(), shape);
            // SerializeJSONArray reads length once via LengthOfArrayLike for a
            // Proxy. Later index reads remain live through the rooted holder.
            const proxy_holder = holder.asObj().proxyHandler() != null or holder.asObj().proxy_revoked;
            const len: usize = if (proxy_holder)
                interpreter.toLen(try self.toNumberV(try self.getProperty(holder, "length")))
            else
                shape.arrayLength();
            if (len == 0) {
                try buf.appendSlice(st.output_allocator, "[]");
                st.active.leave(identity);
                self.restoreTempRoots(root_mark);
                return false;
            }
            const outer = st.indent.items.len;
            try st.indent.appendSlice(st.output_allocator, st.gap);
            try buf.append(st.output_allocator, '[');
            try frames.append(self, st.frame_allocator, .{ .array = .{
                .holder = holder,
                .identity = identity,
                .outer_indent = outer,
                .len = len,
                .direct_ordinary = direct_ordinary,
            } });
            return true;
        }

        const key_allocator = st.key_snapshot_allocator orelse a;
        const direct_ordinary = jsonDirectOrdinaryObject(holder.asObj(), shape);
        const stable_keys: ?[]const value.Object.StableOwnDataKey = if (direct_snapshots) |snapshots|
            snapshots
        else if (st.allow == null and direct_ordinary)
            try st.stableOwnDataKeys(holder.asObj(), key_allocator)
        else
            null;
        const keys = if (stable_keys == null)
            if (st.allow) |allow| allow else try st.jsonEnumerableObjectKeys(holder.asObj(), shape, key_allocator)
        else
            &.{};
        const outer = st.indent.items.len;
        try st.indent.appendSlice(st.output_allocator, st.gap);
        try buf.append(st.output_allocator, '{');
        const key_count = if (stable_keys) |snapshots| snapshots.len else keys.len;
        if (key_count == 0) {
            st.indent.shrinkRetainingCapacity(outer);
            try buf.append(st.output_allocator, '}');
            st.active.leave(identity);
            self.restoreTempRoots(root_mark);
            return false;
        }
        try frames.append(self, st.frame_allocator, .{ .object = .{
            .holder = holder,
            .identity = identity,
            .outer_indent = outer,
            .stable_keys = stable_keys,
            .keys = keys,
            .direct_ordinary = direct_ordinary,
        } });
        return true;
    }

    /// Complete a direct ordinary array without publishing a continuation frame
    /// when every live dense element is already primitive. No user code can run
    /// on this path. A hole, accessor, shape drift, or nested object rolls the
    /// tentative bytes back and asks the general frame machine to reread live
    /// state in specification order.
    fn serializeDirectPrimitiveArray(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        holder: Value,
        len: usize,
        direct_child_parent: ?value.RuntimeObjectIdentity,
    ) HostError!bool {
        const self = st.self;
        const output_mark = buf.items.len;
        const outer = st.indent.items.len;
        if (len == 0) {
            try buf.appendSlice(st.output_allocator, "[]");
            return true;
        }
        try st.indent.appendSlice(st.output_allocator, st.gap);
        try buf.append(st.output_allocator, '[');
        var index: usize = 0;
        while (index < len) : (index += 1) {
            var key_storage: [32]u8 = undefined;
            const key = std.fmt.bufPrint(&key_storage, "{d}", .{index}) catch unreachable;
            try self.checkRestricted(holder.asObj());
            const loaded = holder.asObj().denseElementWithoutAccessor(key, index) orelse {
                st.indent.shrinkRetainingCapacity(outer);
                buf.shrinkRetainingCapacity(output_mark);
                return false;
            };
            const loaded_kind = loaded.kind();
            if (index != 0) try buf.append(st.output_allocator, ',');
            try st.newlineIndent(buf);
            self.depth += 1;
            try self.stackGuard();
            if (loaded_kind == .object) {
                const serialized = direct_child_parent != null and
                    try st.serializeDirectChildContainer(buf, loaded, direct_child_parent.?);
                self.depth -= 1;
                if (!serialized) {
                    st.indent.shrinkRetainingCapacity(outer);
                    buf.shrinkRetainingCapacity(output_mark);
                    return false;
                }
                continue;
            }
            const included = try st.serializeDirectPrimitiveValue(buf, loaded, loaded_kind);
            self.depth -= 1;
            if (!included) try buf.appendSlice(st.output_allocator, "null");
        }
        st.indent.shrinkRetainingCapacity(outer);
        try st.newlineIndent(buf);
        try buf.append(st.output_allocator, ']');
        return true;
    }

    /// The object counterpart of serializeDirectPrimitiveArray. Stable own-data
    /// keys make the tentative pass callback-free; any representation change or
    /// object value falls back before observable work has run.
    fn serializeDirectPrimitiveObject(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        holder: Value,
        snapshots: []const value.Object.StableOwnDataKey,
        preloaded: ?[]const Value,
        direct_child_parent: ?value.RuntimeObjectIdentity,
    ) HostError!bool {
        const self = st.self;
        const output_mark = buf.items.len;
        const outer = st.indent.items.len;
        var count: usize = 0;
        try st.indent.appendSlice(st.output_allocator, st.gap);
        try buf.append(st.output_allocator, '{');
        for (snapshots, 0..) |snapshot, index| {
            if (jsonHiddenKey(snapshot.name)) continue;
            const loaded = if (preloaded) |values|
                values[index]
            else
                holder.asObj().valueAtStableOwnDataKey(snapshot) orelse {
                    st.indent.shrinkRetainingCapacity(outer);
                    buf.shrinkRetainingCapacity(output_mark);
                    return false;
                };
            const loaded_kind = loaded.kind();
            const member_mark = buf.items.len;
            if (count != 0) try buf.append(st.output_allocator, ',');
            try st.newlineIndent(buf);
            try writeJsonString(st.output_allocator, buf, value.decodeStringKey(snapshot.name));
            try buf.append(st.output_allocator, ':');
            if (st.gap.len != 0) try buf.append(st.output_allocator, ' ');
            self.depth += 1;
            try self.stackGuard();
            if (loaded_kind == .object) {
                const serialized = direct_child_parent != null and
                    try st.serializeDirectChildContainer(buf, loaded, direct_child_parent.?);
                self.depth -= 1;
                if (!serialized) {
                    st.indent.shrinkRetainingCapacity(outer);
                    buf.shrinkRetainingCapacity(output_mark);
                    return false;
                }
                count += 1;
                continue;
            }
            const included = try st.serializeDirectPrimitiveValue(buf, loaded, loaded_kind);
            self.depth -= 1;
            if (included) count += 1 else buf.shrinkRetainingCapacity(member_mark);
        }
        st.indent.shrinkRetainingCapacity(outer);
        if (count != 0) try st.newlineIndent(buf);
        try buf.append(st.output_allocator, '}');
        return true;
    }

    /// Serialize one ordinary child container inside a direct parent without
    /// publishing a continuation frame. The child's own descendants must all
    /// be primitive: this bounded one-level bridge keeps deep traversal on the
    /// explicit frame machine while avoiding its setup for common JSON records
    /// and wide arrays of primitive leaf objects.
    fn serializeDirectChildContainer(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        child: Value,
        parent_identity: value.RuntimeObjectIdentity,
    ) HostError!bool {
        const self = st.self;
        const object = child.asObj();
        if (object.isCallableObject() or object.is_symbol or object.is_bigint or
            object.behavior.is_raw_json or object.boxedPrimitive() != null)
        {
            return false;
        }

        const identity = value.RuntimeObjectIdentity.init(object);
        if (identity.eql(parent_identity) or st.active.contains(identity)) return false;
        if (!try st.directToJsonLookupIsDataOnly(object)) return false;

        const shape = try st.jsonShape(object);
        if (shape.is_array) {
            if (!jsonDirectOrdinaryArray(object, shape)) return false;
            return st.serializeDirectPrimitiveArray(buf, child, shape.arrayLength(), null);
        }
        if (!jsonDirectOrdinaryObject(object, shape) or st.allow != null) return false;
        const key_allocator = st.key_snapshot_allocator orelse self.arena;
        const snapshots = try st.stableOwnDataKeys(object, key_allocator) orelse return false;
        return st.serializeDirectPrimitiveObject(buf, child, snapshots, null, null);
    }

    /// Prove that Get(child, "toJSON") is a side-effect-free data lookup. A
    /// callable value still requires the full SerializeJSONProperty path; an
    /// accessor, Proxy, restricted host object, or unstable exotic prototype
    /// declines before executing user code, so fallback performs the one
    /// observable lookup required by ECMA-262.
    fn directToJsonLookupIsDataOnly(st: *Stringifier, object: *value.Object) HostError!bool {
        var current: ?*value.Object = object;
        var guard: u32 = 0;
        while (current) |candidate| : (current = candidate.protoAtomic()) {
            guard += 1;
            if (guard > 10000) return false;
            if (candidate.proxyHandler() != null or candidate.proxy_revoked or
                candidate.hostClassHooks() != null or candidate.moduleNs() != null)
            {
                return false;
            }
            try st.self.checkRestricted(candidate);
            switch (candidate.namedOwnPropertySnapshot("toJSON")) {
                .absent => {},
                .accessor => return false,
                .data => |property| return !(property.value.isObject() and property.value.asObj().isCallableObject()),
            }
        }
        return true;
    }

    /// Emit a value already proven not to be an Object. The direct container
    /// paths have no replacer, so SerializeJSONProperty has no callback,
    /// wrapper, RawJSON, symbol, callable, or BigInt work left to perform.
    inline fn serializeDirectPrimitiveValue(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        primitive: Value,
        kind: Value.Kind,
    ) HostError!bool {
        switch (kind) {
            .undefined => return false,
            .null => try buf.appendSlice(st.output_allocator, "null"),
            .boolean => try buf.appendSlice(st.output_allocator, if (primitive.asBool()) "true" else "false"),
            .number => {
                const number = primitive.asNum();
                if (std.math.isNan(number) or std.math.isInf(number)) {
                    try buf.appendSlice(st.output_allocator, "null");
                } else if (number == 0) {
                    try buf.append(st.output_allocator, '0');
                } else if (@floor(number) == number and @abs(number) < 9.007199254740992e15) {
                    var num_buf: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&num_buf, "{d}", .{@as(i64, @intFromFloat(number))}) catch unreachable;
                    try buf.appendSlice(st.output_allocator, s);
                } else {
                    var num_buf: [128]u8 = undefined;
                    var fba = std.heap.FixedBufferAllocator.init(&num_buf);
                    if (value.numberToString(fba.allocator(), number)) |s| {
                        try buf.appendSlice(st.output_allocator, s);
                    } else |_| {
                        const s = try value.numberToString(st.output_allocator, number);
                        defer st.output_allocator.free(s);
                        try buf.appendSlice(st.output_allocator, s);
                    }
                }
            },
            .string => try writeJsonValueString(st.output_allocator, buf, primitive),
            .object => unreachable,
        }
        return true;
    }

    fn finishTopFrame(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        frames: *FrameStack,
        roots_mark: usize,
    ) HostError!void {
        const self = st.self;
        const frame_index = frames.len() - 1;
        switch (frames.at(frame_index).*) {
            .array => |*array| {
                st.indent.shrinkRetainingCapacity(array.outer_indent);
                try st.newlineIndent(buf);
                try buf.append(st.output_allocator, ']');
                st.active.leave(array.identity);
                self.restoreTempRoots(roots_mark + frame_index);
            },
            .object => |*object| {
                st.indent.shrinkRetainingCapacity(object.outer_indent);
                if (object.count != 0) try st.newlineIndent(buf);
                try buf.append(st.output_allocator, '}');
                st.active.leave(object.identity);
                self.restoreTempRoots(roots_mark + frame_index);
            },
        }
        frames.removeLast();
        self.depth -= 1;
    }

    fn jsonShape(st: *Stringifier, o: *value.Object) HostError!*value.Object {
        var shape = o;
        var guard: u32 = 0;
        while (shape.proxyHandler() != null or shape.proxy_revoked) {
            guard += 1;
            if (guard > 10000) return st.self.throwError("RangeError", "Maximum call stack size exceeded");
            shape = shape.proxyTarget() orelse return st.self.throwError("TypeError", "Cannot stringify a revoked proxy");
        }
        return shape;
    }

    fn prepareArrayElement(
        st: *Stringifier,
        buf: *std.ArrayListUnmanaged(u8),
        frames: *FrameStack,
        holder: Value,
        index: usize,
        direct_ordinary: bool,
    ) HostError!PreparedDisposition {
        const self = st.self;
        var key_storage: [32]u8 = undefined;
        if (direct_ordinary) {
            const object = holder.asObj();
            try self.checkRestricted(object);
            // Fast path: when there are no accessors on the array and no replacer,
            // read the dense element without formatting the decimal index key
            // unless the value is an object that may define `toJSON(key)`.
            if (object.accessorsMap() == null) {
                if (object.denseElement(index)) |loaded| {
                    if (st.replacer_fn == null and (!loaded.isObject() or loaded.asObj().is_symbol)) {
                        return st.prepareLoaded(buf, frames, loaded, holder, "");
                    }
                    const key = std.fmt.bufPrint(&key_storage, "{d}", .{index}) catch unreachable;
                    return st.prepareLoaded(buf, frames, loaded, holder, key);
                }
            } else {
                const key = std.fmt.bufPrint(&key_storage, "{d}", .{index}) catch unreachable;
                if (object.denseElementWithoutAccessor(key, index)) |loaded|
                    return st.prepareLoaded(buf, frames, loaded, holder, key);
                return st.prepareProperty(buf, frames, holder, key, null, null);
            }
        }
        const key = std.fmt.bufPrint(&key_storage, "{d}", .{index}) catch unreachable;
        return st.prepareProperty(buf, frames, holder, key, null, null);
    }

    fn jsonEnumerableObjectKeys(
        st: *Stringifier,
        object: *value.Object,
        shape: *value.Object,
        snapshot_allocator: std.mem.Allocator,
    ) HostError![]const []const u8 {
        // SerializeJSONObject obtains every enumerable own string key before it
        // serializes the first value. A getter for an earlier key therefore
        // cannot change whether a later key participates, and every Proxy
        // getOwnPropertyDescriptor trap precedes every value get trap.
        try st.self.checkRestricted(object);
        // Full [[OwnPropertyKeys]] order includes integer-indexed dense elements.
        // Those live outside the shape, so the bounded direct path is only for
        // ordinary objects without elements or another exotic key provider.
        // A direct ordinary object with no dense elements or exotic own-key
        // provider can filter the same low-level ordered snapshot into bounded
        // backing. Every observable exotic continues through the interpreter.
        if (jsonDirectOrdinaryObject(object, shape)) {
            const keys = try shape.ownKeysWithScratch(snapshot_allocator, snapshot_allocator);
            // The outer slice is a fresh snapshot owned by snapshot_allocator;
            // compact it in place instead of allocating a second key vector.
            const enumerable: [][]const u8 = @constCast(keys);
            var enumerable_len: usize = 0;
            for (keys) |key| {
                if (jsonHiddenKey(key) or !shape.getAttr(key).enumerable) continue;
                enumerable[enumerable_len] = key;
                enumerable_len += 1;
            }
            return enumerable[0..enumerable_len];
        }
        var snapshot = try ownEnumerableKeys(st.self, object);
        defer snapshot.deinit();
        const keys = try snapshot_allocator.alloc([]const u8, snapshot.items.len);
        for (snapshot.items, keys) |key, *owned| owned.* = try snapshot_allocator.dupe(u8, key);
        return keys;
    }

    fn jsonDirectOrdinaryObject(object: *value.Object, shape: *value.Object) bool {
        return object == shape and
            object.elementsLen() == 0 and
            object.hostClassHooks() == null and
            object.moduleNs() == null and
            object.typedArray() == null;
    }

    fn jsonDirectOrdinaryArray(object: *value.Object, shape: *value.Object) bool {
        return object == shape and
            object.is_array and
            !object.is_arguments and
            object.hostClassHooks() == null and
            object.moduleNs() == null and
            object.typedArray() == null;
    }

    /// Emit a newline + the current indent when pretty-printing (no-op for the
    /// compact form).
    fn newlineIndent(st: *Stringifier, buf: *std.ArrayListUnmanaged(u8)) HostError!void {
        try st.newlineIndentTo(buf, st.indent.items);
    }
    fn newlineIndentTo(st: *Stringifier, buf: *std.ArrayListUnmanaged(u8), ind: []const u8) HostError!void {
        if (st.gap.len == 0) return;
        try buf.append(st.output_allocator, '\n');
        try buf.appendSlice(st.output_allocator, ind);
    }
};

const JsonActiveIndex = value.RuntimeObjectIdentityMapUnmanaged(void);

// Keep the common shallow JSON path free of hash-table allocation while
// bounding its scan cost. Once promoted, every enter/leave updates both the
// specification-ordered path and an exact relocation-stable identity index.
const json_cycle_index_threshold = 32;

const JsonActiveStack = struct {
    items: std.ArrayListUnmanaged(value.RuntimeObjectIdentity) = .empty,
    index: JsonActiveIndex = .empty,
    context: ?value.RuntimeObjectIdentityHashContext = null,
    indexed: bool = false,

    fn deinit(active: *@This(), stack_allocator: std.mem.Allocator, index_allocator: std.mem.Allocator) void {
        active.items.deinit(stack_allocator);
        active.index.deinit(index_allocator);
    }

    /// Return true for a cycle; false means `identity` was appended and must be
    /// paired with `leave`. Capacity is acquired before either representation
    /// is mutated, so OOM cannot publish one-sided membership.
    fn enter(
        active: *@This(),
        machine: *Interpreter,
        stack_allocator: std.mem.Allocator,
        index_allocator: std.mem.Allocator,
        identity: value.RuntimeObjectIdentity,
    ) HostError!bool {
        if (active.contains(identity)) return true;
        try active.appendAbsent(machine, stack_allocator, index_allocator, identity);
        return false;
    }

    fn contains(active: *const @This(), identity: value.RuntimeObjectIdentity) bool {
        if (active.indexed) {
            return active.index.containsContext(identity, active.context.?);
        }
        for (active.items.items) |ancestor| if (ancestor.eql(identity)) return true;
        return false;
    }

    /// Append an identity whose absence was just established by `contains`.
    /// Splitting the operations lets callback-free primitive leaves prove cycle
    /// freedom without publishing a path entry they cannot recurse beneath.
    fn appendAbsent(
        active: *@This(),
        machine: *Interpreter,
        stack_allocator: std.mem.Allocator,
        index_allocator: std.mem.Allocator,
        identity: value.RuntimeObjectIdentity,
    ) HostError!void {
        if (active.indexed) {
            const context = active.context.?;
            try active.items.ensureUnusedCapacity(stack_allocator, 1);
            try active.index.ensureUnusedCapacityContext(index_allocator, 1, context);
            active.items.appendAssumeCapacity(identity);
            active.index.putAssumeCapacityContext(identity, {}, context);
            return;
        }

        if (active.items.items.len < json_cycle_index_threshold) {
            try active.items.append(stack_allocator, identity);
            return;
        }

        // Promotion indexes the already-validated active path plus the new
        // member as one failure-atomic transition. The bounded linear prefix is
        // intentionally retained in order for exact LIFO removal assertions.
        const context = active.context orelse
            value.RuntimeObjectIdentityHashContext{ .seed = try machine.newSecureHashSeed() };
        try active.items.ensureUnusedCapacity(stack_allocator, 1);
        try active.index.ensureTotalCapacityContext(index_allocator, @intCast(active.items.items.len + 1), context);
        active.items.appendAssumeCapacity(identity);
        for (active.items.items) |ancestor| active.index.putAssumeCapacityContext(ancestor, {}, context);
        // Failed promotion publishes neither keyed membership nor its context;
        // the exact ordered path remains the sole authority and can be retried.
        active.context = context;
        active.indexed = true;
    }

    fn leave(active: *@This(), identity: value.RuntimeObjectIdentity) void {
        const removed = active.items.pop().?;
        std.debug.assert(removed.eql(identity));
        if (active.indexed) {
            const existed = active.index.removeContext(identity, active.context.?);
            std.debug.assert(existed);
        }
    }
};

fn jsonHiddenKey(k: []const u8) bool {
    return value.isPrivateKey(k) or value.isRealSymbolKey(k) or value.isHiddenInternalKey(k);
}

fn wtf8SurrogateAt(s: []const u8, i: usize) ?u21 {
    if (i + 2 >= s.len or s[i] != 0xED) return null;
    if (s[i + 1] < 0xA0 or s[i + 1] > 0xBF) return null;
    if ((s[i + 2] & 0xC0) != 0x80) return null;
    return (@as(u21, s[i] & 0x0F) << 12) | (@as(u21, s[i + 1] & 0x3F) << 6) | @as(u21, s[i + 2] & 0x3F);
}

fn appendJsonHex4(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), cp: u21) HostError!void {
    const digits = "0123456789abcdef";
    try buf.appendSlice(a, "\\u");
    try buf.append(a, digits[(cp >> 12) & 0x0f]);
    try buf.append(a, digits[(cp >> 8) & 0x0f]);
    try buf.append(a, digits[(cp >> 4) & 0x0f]);
    try buf.append(a, digits[cp & 0x0f]);
}

fn appendUtf8Codepoint(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), cp: u21) HostError!void {
    if (cp <= 0x7F) {
        try buf.append(a, @intCast(cp));
    } else if (cp <= 0x7FF) {
        try buf.append(a, @intCast(0xC0 | (cp >> 6)));
        try buf.append(a, @intCast(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        try buf.append(a, @intCast(0xE0 | (cp >> 12)));
        try buf.append(a, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try buf.append(a, @intCast(0x80 | (cp & 0x3F)));
    } else {
        try buf.append(a, @intCast(0xF0 | (cp >> 18)));
        try buf.append(a, @intCast(0x80 | ((cp >> 12) & 0x3F)));
        try buf.append(a, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try buf.append(a, @intCast(0x80 | (cp & 0x3F)));
    }
}

fn appendJsonEscapedAscii(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), c: u8) HostError!void {
    switch (c) {
        '"' => try buf.appendSlice(a, "\\\""),
        '\\' => try buf.appendSlice(a, "\\\\"),
        '\n' => try buf.appendSlice(a, "\\n"),
        '\t' => try buf.appendSlice(a, "\\t"),
        '\r' => try buf.appendSlice(a, "\\r"),
        8 => try buf.appendSlice(a, "\\b"),
        12 => try buf.appendSlice(a, "\\f"),
        // Other control characters are emitted as \u00XX escapes.
        0...7, 11, 14...31 => try buf.print(a, "\\u{x:0>4}", .{c}),
        else => unreachable,
    }
}

fn writeJsonString(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), s: []const u8) HostError!void {
    try buf.append(a, '"');
    var i: usize = 0;
    while (i < s.len) {
        // QuoteJSONString only changes lone surrogates, quotes, reverse
        // solidus, and U+0000..U+001F. Append each maximal ordinary run with
        // one capacity/length update instead of repeating that bookkeeping for
        // every byte. A valid scalar whose UTF-8 lead byte is 0xED remains in
        // the run unless the continuation bytes identify WTF-8 surrogate data.
        const run_start = i;
        const Vec = @Vector(16, u8);
        const ctrl_splat: Vec = @splat(32);
        const quote_splat: Vec = @splat('"');
        const slash_splat: Vec = @splat('\\');
        const sur_splat: Vec = @splat(0xED);
        while (i + 16 <= s.len) {
            const chunk: Vec = s[i..][0..16].*;
            const needs_check = (chunk < ctrl_splat) | (chunk == quote_splat) | (chunk == slash_splat) | (chunk == sur_splat);
            if (@reduce(.Or, needs_check)) break;
            i += 16;
        }
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c <= 31 or c == '"' or c == '\\' or
                (c == 0xED and wtf8SurrogateAt(s, i) != null)) break;
        }
        if (i != run_start) try buf.appendSlice(a, s[run_start..i]);
        if (i == s.len) break;

        if (wtf8SurrogateAt(s, i)) |sur| {
            try appendJsonHex4(a, buf, sur);
            i += 3;
            continue;
        }
        const c = s[i];
        try appendJsonEscapedAscii(a, buf, c);
        i += 1;
    }
    try buf.append(a, '"');
}

/// QuoteJSONString directly from a physical flat Latin-1 image. Ordinary ASCII
/// runs borrow the cell backing, special ASCII units take the shared JSON escape
/// path, and non-ASCII units expand once into the authoritative output buffer.
/// No canonical shadow allocation is needed.
fn writeJsonFlatLatin1String(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), flat: []const u8) HostError!void {
    try buf.append(a, '"');
    var i: usize = 0;
    while (i < flat.len) {
        const run_start = i;
        const Vec = @Vector(16, u8);
        const ctrl_splat: Vec = @splat(32);
        const quote_splat: Vec = @splat('"');
        const slash_splat: Vec = @splat('\\');
        const hi_splat: Vec = @splat(0x80);
        while (i + 16 <= flat.len) {
            const chunk: Vec = flat[i..][0..16].*;
            const needs_check = (chunk < ctrl_splat) | (chunk == quote_splat) | (chunk == slash_splat) | (chunk >= hi_splat);
            if (@reduce(.Or, needs_check)) break;
            i += 16;
        }
        while (i < flat.len) : (i += 1) {
            const c = flat[i];
            if (c <= 31 or c == '"' or c == '\\' or c >= 0x80) break;
        }
        if (i != run_start) try buf.appendSlice(a, flat[run_start..i]);
        if (i == flat.len) break;

        const c = flat[i];
        if (c >= 0x80) {
            const encoded = [2]u8{ 0xC0 | (c >> 6), 0x80 | (c & 0x3F) };
            try buf.appendSlice(a, &encoded);
        } else {
            try appendJsonEscapedAscii(a, buf, c);
        }
        i += 1;
    }
    try buf.append(a, '"');
}

fn writeJsonValueString(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), string: Value) HostError!void {
    std.debug.assert(string.isString());
    if (string.strIsFlatLatin1()) return writeJsonFlatLatin1String(a, buf, string.asStr());
    return writeJsonString(a, buf, string.asStr());
}

/// `JSON.rawJSON(text)`: validate `text` as a single JSON primitive and wrap it
/// in a frozen, null-prototype `[[IsRawJSON]]` object emitted verbatim later.
pub fn jsonRawJSON(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    var s_root: interpreter.OperandFrame(1) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    const s = try self.toStringWtf8Rooted(arg(args, 0), s_root.slot(0));
    const isJsonWs = struct {
        fn f(c: u8) bool {
            return c == ' ' or c == '\t' or c == '\n' or c == '\r';
        }
    }.f;
    if (s.len == 0 or isJsonWs(s[0]) or isJsonWs(s[s.len - 1]))
        return self.throwError("SyntaxError", "JSON.rawJSON text must be non-empty and not start or end with whitespace");
    var parse_scratch = self.stringScratch();
    defer parse_scratch.deinit();
    var p = JsonParser{ .s = s, .i = 0, .interp = self, .scratch = parse_scratch.allocator() };
    p.skipWs();
    const parsed = p.parseValue() catch |err| switch (err) {
        error.Invalid => return self.throwError("SyntaxError", try jsonFaultMessage(parse_scratch.allocator(), p.fault)),
        error.OutOfMemory => return error.OutOfMemory,
        error.Throw => return error.Throw,
        error.OptShortCircuit => return error.OptShortCircuit,
    };
    const v = parsed.value;
    p.skipWs();
    if (p.i != s.len) return self.throwError("SyntaxError", try jsonFaultMessage(parse_scratch.allocator(), .unable_to_parse));
    // The outermost value must be a primitive (not an object or array).
    if (v.isObject() and !v.asObj().is_bigint and !v.asObj().is_symbol)
        return self.throwError("SyntaxError", "JSON.rawJSON text must be a primitive JSON value");
    const o = try gc_mod.allocObj(self.arena);
    o.* = .{ .proto = null, .behavior = .{ .is_raw_json = true } };
    const o_root = try self.pushTempRoot(Value.obj(o));
    defer self.restoreTempRoots(o_root);
    const raw_str = try Value.strAlloc(self.arena, s);
    try self.tempRoot(o_root, Value.obj(o)).asObj().setOwnWithAttr(self.arena, self.root_shape, "rawJSON", raw_str, .{ .writable = false, .enumerable = true, .configurable = false });
    const live_o = self.tempRoot(o_root, Value.obj(o)).asObj();
    live_o.setExtensible(false); // SetIntegrityLevel(frozen)
    return Value.obj(live_o);
}

/// `JSON.isRawJSON(O)`: true iff `O` is a `JSON.rawJSON` result.
pub fn jsonIsRawJSON(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = this;
    const v = arg(args, 0);
    return Value.boolVal(v.isObject() and v.asObj().behavior.is_raw_json);
}

pub fn jsonParse(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    const realm = try enterActiveNativeRealm(self);
    defer leaveActiveNativeRealm(self, realm);
    const roots_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(roots_mark);
    // ToString(text) can invoke user code. Retain the later reviver across that
    // callback before inspecting whether it is callable, and retain the final
    // String value because parse-record source slices may borrow its bytes until
    // the last reviver callback returns.
    const reviver_fallback = arg(args, 1);
    const reviver_root = try self.pushTempRoot(reviver_fallback);
    // ToString(text) — a value object's @@toPrimitive/toString/valueOf runs (and
    // a Symbol throws) before parsing. Read as WTF-8 so a flat-latin1 input cell
    // is tokenized as canonical WTF-8 (parsed keys/values then store correctly).
    const text_value = try self.toStringValue(arg(args, 0));
    const text_root = try self.pushTempRoot(text_value);
    var text_scratch = self.stringScratch();
    defer text_scratch.deinit();
    const text = try self.tempRoot(text_root, text_value).asWtf8(text_scratch.allocator());
    const reviver = self.tempRoot(reviver_root, reviver_fallback);
    const has_reviver = reviver.isObject() and reviver.asObj().isCallableObject();
    // A reviver makes both parsing source records and the later recursive walk
    // callback-live. Give every moving record value a stable relocation slot as
    // it is created, and keep the reviver in the same call-scoped root set.
    // JsonParseRecord is owned by this call's scratch (and therefore does not
    // move); its root index is the explicit bridge from that native record to
    // the moving heap. The scratch outlives the reviver walk below.
    var p = JsonParser{ .s = text, .i = 0, .interp = self, .track_records = has_reviver, .scratch = text_scratch.allocator() };
    p.skipWs();
    const parsed = p.parseValue() catch |err| switch (err) {
        error.Invalid => return self.throwError("SyntaxError", try jsonFaultMessage(text_scratch.allocator(), p.fault)),
        error.OutOfMemory => return error.OutOfMemory,
        error.Throw => return error.Throw,
        error.OptShortCircuit => return error.OptShortCircuit,
    };
    const v = parsed.value;
    p.skipWs();
    if (p.i != text.len) return self.throwError("SyntaxError", try jsonFaultMessage(text_scratch.allocator(), .unable_to_parse));

    // Optional reviver: walk the result bottom-up, replacing (or deleting, when
    // the reviver returns undefined) each property by the reviver's return.
    if (has_reviver) {
        const holder = (try self.newObject()).asObj();
        const holder_root = try self.pushTempRoot(Value.obj(holder));
        const live_v = if (parsed.record) |rec| rec.rootedValue(self) else v;
        // CreateDataPropertyOrThrow(holder, "", v) — not [[Set]], so an inherited
        // Object.prototype[""] setter is not invoked.
        try self.tempRoot(holder_root, Value.obj(holder)).asObj().setOwn(self.arena, self.root_shape, "", live_v);
        return internalizeJson(
            self,
            self.tempRoot(holder_root, Value.obj(holder)),
            "",
            self.tempRoot(reviver_root, reviver),
            parsed.record,
        );
    }
    return v;
}

/// InternalizeJSONProperty: recursively apply `reviver` to `holder[key]` and its
/// nested elements/properties (children first), returning the reviver's result.
fn internalizeJson(self: *Interpreter, holder: Value, key: []const u8, reviver: Value, parse_record: ?*const JsonParseRecord) HostError!Value {
    // InternalizeJSONProperty is recursive even though parsing has completed.
    // A reviver must not turn the parser's bounded-depth guarantee into a
    // second native-stack overflow while walking the accepted result graph.
    self.depth += 1;
    defer self.depth -= 1;
    try self.stackGuard();
    const a = self.arena;
    const roots_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(roots_mark);
    const holder_root = try self.pushTempRoot(holder);
    const reviver_root = try self.pushTempRoot(reviver);
    const val = try self.getProperty(self.tempRoot(holder_root, holder), key);
    const val_root = try self.pushTempRoot(val);
    // ECMA-262 25.5.2.4: a mutation keeps its parse record only when the
    // current value is SameValue with the value initially parsed at this exact
    // tree position. In particular, +0 and -0 differ, and moving a parsed
    // object into a sibling must not move its source metadata with it.
    const record = if (parse_record) |candidate|
        if (value.sameValue(candidate.rootedValue(self), self.tempRoot(val_root, val))) candidate else null
    else
        null;
    const context = (try self.newObject()).asObj();
    const context_root = try self.pushTempRoot(Value.obj(context));
    if (record) |matched| {
        if (matched.source) |source| {
            const src_val = try Value.strAlloc(a, source);
            try self.tempRoot(context_root, Value.obj(context)).asObj().setOwn(a, self.root_shape, "source", src_val);
        }
    }
    if (isRealObject(self.tempRoot(val_root, val))) {
        if (try interpreter.objectToStringIsArray(self, self.tempRoot(val_root, val).asObj())) {
            var i: usize = 0;
            // LengthOfArrayLike: Get(val, "length") — observable, and propagates a
            // throw if the reviver replaced `length` with a throwing accessor.
            const len = interpreter.toLen(try self.toNumberV(try self.getProperty(self.tempRoot(val_root, val), "length")));
            while (i < len) : (i += 1) {
                // The index key is needed only while this element is visited.
                var index_text: [20]u8 = undefined;
                const k = std.fmt.bufPrint(&index_text, "{d}", .{i}) catch unreachable;
                const child_record = if (record) |matched| switch (matched.children) {
                    .elements => |elements| if (i < elements.items.len) elements.items[i] else null,
                    else => null,
                } else null;
                const nv = try internalizeJson(
                    self,
                    self.tempRoot(val_root, val),
                    k,
                    self.tempRoot(reviver_root, reviver),
                    child_record,
                );
                const nv_root = try self.pushTempRoot(nv);
                defer self.restoreTempRoots(nv_root);
                try internalizeStore(self, self.tempRoot(val_root, val), k, self.tempRoot(nv_root, nv));
            }
        } else {
            var key_snapshot = try ownEnumerableKeys(self, self.tempRoot(val_root, val).asObj());
            defer key_snapshot.deinit();
            for (key_snapshot.items) |k| {
                const child_record = if (record) |matched| switch (matched.children) {
                    .entries => |entries| entries.get(k),
                    else => null,
                } else null;
                const nv = try internalizeJson(
                    self,
                    self.tempRoot(val_root, val),
                    k,
                    self.tempRoot(reviver_root, reviver),
                    child_record,
                );
                const nv_root = try self.pushTempRoot(nv);
                defer self.restoreTempRoots(nv_root);
                try internalizeStore(self, self.tempRoot(val_root, val), k, self.tempRoot(nv_root, nv));
            }
        }
    }
    const key_val = try Value.strAlloc(a, value.decodeStringKey(key));
    const key_root = try self.pushTempRoot(key_val);
    return self.callValueWithThis(
        self.tempRoot(reviver_root, reviver),
        &.{
            self.tempRoot(key_root, key_val),
            self.tempRoot(val_root, val),
            self.tempRoot(context_root, Value.obj(context)),
        },
        self.tempRoot(holder_root, holder),
    );
}

/// InternalizeJSONProperty's store step: `undefined` ⇒ DeletePropertyOrThrow,
/// else CreateDataProperty. On a Proxy these route through the deleteProperty /
/// defineProperty traps (so a throwing trap propagates).
fn internalizeStore(self: *Interpreter, val: Value, key: []const u8, nv: Value) HostError!void {
    const o = val.asObj();
    // InternalizeJSONProperty: a removed value is [[Delete]]'d, otherwise the
    // result is CreateDataProperty'd. Both use the plain internal method whose
    // boolean result is IGNORED (a non-configurable property is left as-is, no
    // TypeError) — only an abrupt completion from a Proxy trap propagates.
    if (nv.isUndefined()) {
        _ = try self.deleteOwn(o, key); // routes to the proxy deleteProperty trap
        return;
    }
    // CreateDataProperty(o, key, nv) — a full {value,w,e,c}=true data descriptor.
    _ = try defineDescriptorResult(self, o, key, .data(nv));
}

/// Explicit error set so the mutually-recursive parser methods don't form an
/// inferred-error-set dependency loop.
const JErr = error{Invalid} || HostError;

/// Which JSON syntax fault occurred. JavaScriptCore names each one, so the
/// parser records the reason alongside its single `error.Invalid`; every string
/// below is JSC's verbatim wording, measured against a real JSC backend.
const JsonFault = union(enum) {
    unexpected_eof,
    /// Trailing content after a complete value. JSC reports `01` and `0x10`
    /// this way too: it parses the leading `0` and then rejects the remainder.
    unable_to_parse,
    expected_object_close,
    expected_array_close,
    expected_colon,
    property_name_not_string,
    single_quotes,
    trailing_array_comma,
    unexpected_token: []const u8,
    unrecognized_token: []const u8,
    unexpected_identifier: []const u8,
    unterminated_string,
    invalid_escape: []const u8,
    incomplete_unicode_escape,
    invalid_unicode_escape: []const u8,
    invalid_number,
    invalid_fraction_digits,
    invalid_exponent,
};

fn jsonFaultMessage(allocator: std.mem.Allocator, fault: JsonFault) std.mem.Allocator.Error![]const u8 {
    const prefix = "JSON Parse error: ";
    return switch (fault) {
        .unexpected_eof => prefix ++ "Unexpected EOF",
        .unable_to_parse => prefix ++ "Unable to parse JSON string",
        .expected_object_close => prefix ++ "Expected '}'",
        .expected_array_close => prefix ++ "Expected ']'",
        .expected_colon => prefix ++ "Expected ':' before value in object property definition",
        .property_name_not_string => prefix ++ "Property name must be a string literal",
        .single_quotes => prefix ++ "Single quotes (') are not allowed in JSON",
        .trailing_array_comma => prefix ++ "Unexpected comma at the end of array expression",
        .unterminated_string => prefix ++ "Unterminated string",
        .incomplete_unicode_escape => prefix ++ "\\u must be followed by 4 hex digits",
        .invalid_number => prefix ++ "Invalid number",
        .invalid_fraction_digits => prefix ++ "Invalid digits after decimal point",
        .invalid_exponent => prefix ++ "Exponent symbols should be followed by an optional '+' or '-' and then by at least one number",
        .unexpected_token => |c| try std.fmt.allocPrint(allocator, prefix ++ "Unexpected token '{s}'", .{c}),
        .unrecognized_token => |c| try std.fmt.allocPrint(allocator, prefix ++ "Unrecognized token '{s}'", .{c}),
        .unexpected_identifier => |w| try std.fmt.allocPrint(allocator, prefix ++ "Unexpected identifier \"{s}\"", .{w}),
        .invalid_escape => |c| try std.fmt.allocPrint(allocator, prefix ++ "Invalid escape character {s}", .{c}),
        .invalid_unicode_escape => |t| try std.fmt.allocPrint(allocator, prefix ++ "\"{s}\" is not a valid unicode escape", .{t}),
    };
}

const JsonParsed = struct {
    value: Value,
    record: ?*JsonParseRecord = null,
};

const JsonParseChildren = union(enum) {
    none,
    elements: std.ArrayListUnmanaged(*JsonParseRecord),
    entries: JsonParseEntries,
};

const JsonParseRecord = struct {
    value: Value,
    source: ?[]const u8 = null,
    children: JsonParseChildren = .none,
    value_root: ?usize = null,

    fn rootedValue(record: *const @This(), self: *Interpreter) Value {
        const root = record.value_root orelse return record.value;
        return self.tempRoot(root, record.value);
    }
};

const JsonStringHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), key: []const u8) u64 {
        return std.hash.Wyhash.hash(context.seed, key);
    }

    pub fn eql(_: @This(), left: []const u8, right: []const u8) bool {
        return std.mem.eql(u8, left, right);
    }
};

const JsonPropertyListIndex = std.HashMapUnmanaged(
    []const u8,
    void,
    JsonStringHashContext,
    std.hash_map.default_max_load_percentage,
);

const JsonParseEntryIndex = std.HashMapUnmanaged(
    []const u8,
    *JsonParseRecord,
    JsonStringHashContext,
    std.hash_map.default_max_load_percentage,
);

/// Source records for object children are indexed only when a reviver exists.
/// The first property lazily installs the parse's secret context; exact bytes
/// remain authoritative, while precomputed collision sets cannot target Zig's
/// process-default string hash seed.
const JsonParseEntries = struct {
    index: JsonParseEntryIndex = .empty,
    context: ?JsonStringHashContext = null,

    fn get(entries: *const @This(), key: []const u8) ?*JsonParseRecord {
        const context = entries.context orelse return null;
        return entries.index.getContext(key, context);
    }

    fn putWithContext(
        entries: *@This(),
        allocator: std.mem.Allocator,
        key: []const u8,
        record: *JsonParseRecord,
        context: JsonStringHashContext,
    ) std.mem.Allocator.Error!void {
        if (entries.context) |installed| {
            std.debug.assert(installed.seed == context.seed);
            try entries.index.putContext(allocator, key, record, installed);
            return;
        }
        // Publish the context only after the first table mutation succeeds. An
        // OOM cannot leave an empty index claiming a seed was installed.
        try entries.index.putContext(allocator, key, record, context);
        entries.context = context;
    }
};

const JsonParser = struct {
    s: []const u8,
    i: usize,
    interp: *Interpreter,
    track_records: bool = false,
    record_hash_context: ?JsonStringHashContext = null,
    /// Owner of everything the parse needs only until its caller has the
    /// result: decoded escape text, escaped storage keys and reviver source
    /// records. The public entry points release it when they return. In the
    /// execution arena, which a Context frees only when it is destroyed, each
    /// string with an escape left its decoded bytes behind for the realm's
    /// lifetime. Direct parser tests may leave this unset and use that arena.
    scratch: ?std.mem.Allocator = null,
    /// Set by `fail` alongside every `error.Invalid`, read once at the public
    /// boundary. Only meaningful after a parse returned `error.Invalid`.
    fault: JsonFault = .unexpected_eof,

    fn scratchAllocator(p: *const JsonParser) std.mem.Allocator {
        return p.scratch orelse p.interp.arena;
    }

    fn fail(p: *JsonParser, fault: JsonFault) JErr {
        p.fault = fault;
        return error.Invalid;
    }

    fn identifierPart(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
    }

    /// The complete UTF-8 sequence starting at `at`. JavaScriptCore echoes the
    /// offending CHARACTER, and a lone byte from a multi-byte sequence is not a
    /// legal string for the engine to carry.
    fn characterAt(p: *const JsonParser, at: usize) []const u8 {
        if (at >= p.s.len) return p.s[p.s.len..];
        const len = std.unicode.utf8ByteSequenceLength(p.s[at]) catch 1;
        return p.s[at..@min(at + len, p.s.len)];
    }

    /// Classify a byte that cannot begin a JSON value, the way JSC does: an
    /// identifier-looking run is echoed whole (`NaN`, `undefined`, and the
    /// truncated `tru`/`nul` a literal match rejected), a single quote gets its
    /// own advice, structural punctuation is "unexpected" and anything else is
    /// "unrecognized".
    fn failValueStart(p: *JsonParser) JErr {
        if (p.i >= p.s.len) return p.fail(.unexpected_eof);
        const c = p.s[p.i];
        if (c == '\'') return p.fail(.single_quotes);
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '$') {
            var j = p.i;
            while (j < p.s.len and identifierPart(p.s[j])) j += 1;
            return p.fail(.{ .unexpected_identifier = p.s[p.i..j] });
        }
        return switch (c) {
            '}', ']', ',', '.', ':' => p.fail(.{ .unexpected_token = p.characterAt(p.i) }),
            else => p.fail(.{ .unrecognized_token = p.characterAt(p.i) }),
        };
    }

    fn recordHashContext(p: *JsonParser) HostError!JsonStringHashContext {
        if (p.record_hash_context) |context| return context;
        const context = JsonStringHashContext{ .seed = try p.interp.newSecureHashSeed() };
        p.record_hash_context = context;
        return context;
    }

    fn parsed(p: *JsonParser, val: Value, source: ?[]const u8, children: JsonParseChildren) HostError!JsonParsed {
        if (!p.track_records) return .{ .value = val };
        const record = try p.scratchAllocator().create(JsonParseRecord);
        // Numbers, booleans and null carry no relocatable payload. Static or
        // arena-owned strings are likewise stable; only moving heap identities
        // need a slot, keeping numeric-heavy reviver parses compact.
        const value_root = if (val.isObject() or
            (val.isString() and val.asStringCell().isGcManaged()))
            try p.interp.pushTempRoot(val)
        else
            null;
        record.* = .{
            .value = val,
            .source = source,
            .children = children,
            .value_root = value_root,
        };
        return .{ .value = val, .record = record };
    }

    fn skipWs(p: *JsonParser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t' or p.s[p.i] == '\n' or p.s[p.i] == '\r')) p.i += 1;
    }

    fn parseValue(p: *JsonParser) JErr!JsonParsed {
        p.skipWs();
        if (p.i >= p.s.len) return p.fail(.unexpected_eof);
        const c = p.s[p.i];
        switch (c) {
            // Only containers recurse back into parseValue. Charge their
            // nesting to the engine's logical/native stack guard so hostile
            // valid JSON fails with the normal catchable RangeError before the
            // Zig call stack can overflow. Flat scalar arrays keep the shallow
            // fast path and pay no per-element stack probe.
            '{' => {
                p.interp.depth += 1;
                defer p.interp.depth -= 1;
                try p.interp.stackGuard();
                return p.parseObject();
            },
            '[' => {
                p.interp.depth += 1;
                defer p.interp.depth -= 1;
                try p.interp.stackGuard();
                return p.parseArray();
            },
            '"' => {
                const start = p.i;
                const s = try p.parseString();
                const val = try Value.strAlloc(p.interp.arena, s);
                return p.parsed(val, p.s[start..p.i], .none);
            },
            't' => return p.parseLiteral("true", Value.boolVal(true)),
            'f' => return p.parseLiteral("false", Value.boolVal(false)),
            'n' => return p.parseLiteral("null", Value.nul()),
            else => {
                if (c == '-' or std.ascii.isDigit(c)) return p.parseNumber();
                return p.failValueStart();
            },
        }
    }

    fn parseLiteral(p: *JsonParser, lit: []const u8, v: Value) JErr!JsonParsed {
        const start = p.i;
        if (p.i + lit.len > p.s.len or !std.mem.eql(u8, p.s[p.i .. p.i + lit.len], lit)) return p.failValueStart();
        p.i += lit.len;
        return p.parsed(v, p.s[start..p.i], .none);
    }

    fn parseNumber(p: *JsonParser) JErr!JsonParsed {
        const start = p.i;
        const digit = std.ascii.isDigit;
        if (p.i < p.s.len and p.s[p.i] == '-') p.i += 1; // optional minus (no leading '+')
        const digit_start = p.i;
        // Integer part: a lone '0', or [1-9] followed by digits (no leading zeros).
        if (p.i >= p.s.len) return p.fail(.invalid_number);
        if (p.s[p.i] == '0') {
            p.i += 1;
        } else if (p.s[p.i] >= '1' and p.s[p.i] <= '9') {
            while (p.i < p.s.len and digit(p.s[p.i])) p.i += 1;
        } else return p.fail(.invalid_number);
        const integer_end = p.i;
        // Fraction: a '.' must be followed by at least one digit.
        if (p.i < p.s.len and p.s[p.i] == '.') {
            p.i += 1;
            if (p.i >= p.s.len or !digit(p.s[p.i])) return p.fail(.invalid_fraction_digits);
            while (p.i < p.s.len and digit(p.s[p.i])) p.i += 1;
        }
        // Exponent: e/E, optional sign, at least one digit.
        if (p.i < p.s.len and (p.s[p.i] == 'e' or p.s[p.i] == 'E')) {
            p.i += 1;
            if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) p.i += 1;
            if (p.i >= p.s.len or !digit(p.s[p.i])) return p.fail(.invalid_exponent);
            while (p.i < p.s.len and digit(p.s[p.i])) p.i += 1;
        }
        // JSON Number conversion: every integer of at most 15 decimal digits
        // is exactly representable in binary64. Keep the correctly rounded
        // general converter for longer integers, fractions and exponents.
        const n = if (p.i == integer_end and integer_end - digit_start <= 15) exact: {
            var integer: u64 = 0;
            for (p.s[digit_start..integer_end]) |d| integer = integer * 10 + (d - '0');
            const magnitude: f64 = @floatFromInt(integer);
            // Negating the floating value, not the integer, preserves -0.
            break :exact if (digit_start != start) -magnitude else magnitude;
        } else std.fmt.parseFloat(f64, p.s[start..p.i]) catch return p.fail(.invalid_number);
        return p.parsed(Value.num(n), p.s[start..p.i], .none);
    }

    /// Scan forward across ordinary JSONStringCharacters (not `"`, `\`, or `< 0x20`)
    /// 16 bytes at a time using SIMD vectors.
    inline fn scanOrdinaryStringRun(s: []const u8, start: usize) usize {
        var i = start;
        const Vec = @Vector(16, u8);
        const quotes: Vec = @splat('"');
        const slashes: Vec = @splat('\\');
        const ctrl_limit: Vec = @splat(0x20);
        while (i + 16 <= s.len) {
            const chunk: Vec = s[i..][0..16].*;
            const special = (chunk == quotes) | (chunk == slashes) | (chunk < ctrl_limit);
            const mask: u16 = @bitCast(special);
            if (mask != 0) return i + @ctz(mask);
            i += 16;
        }
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '"' or c == '\\' or c < 0x20) break;
        }
        return i;
    }

    fn parseString(p: *JsonParser) JErr![]const u8 {
        p.i += 1; // opening quote
        const source_start = p.i;
        p.i = scanOrdinaryStringRun(p.s, p.i);
        if (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '"') {
                const result = p.s[source_start..p.i];
                p.i += 1;
                return result;
            }
            if (c < 0x20) return p.fail(.unterminated_string);
            // Otherwise c == '\\', fall through to escape decoding.
        }

        // Escapes require decoding into owned scratch. The overwhelmingly
        // common unescaped case above returns a validated view into the input;
        // its caller immediately establishes the final runtime string/property
        // ownership, avoiding one arena allocation and one complete byte copy.
        // The prefix was already validated. Copy it once rather than scanning
        // it again through the decoding loop's per-byte append path.
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        const a = p.scratchAllocator();
        try buf.appendSlice(a, p.s[source_start..p.i]);
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '"') {
                p.i += 1;
                return buf.toOwnedSlice(a);
            }
            if (c == '\\') {
                p.i += 1;
                if (p.i >= p.s.len) return p.fail(.unterminated_string);
                const e = p.s[p.i];
                try buf.append(a, switch (e) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    'b' => 8,
                    'f' => 12,
                    '/' => '/',
                    '"' => '"',
                    '\\' => '\\',
                    'u' => {
                        // \uXXXX — decode strict 4 hex digits (rejecting '+' / '_'
                        // that std.fmt.parseInt accepts) and store (W)TF-8.
                        if (p.i + 4 >= p.s.len) return p.fail(.incomplete_unicode_escape);
                        const code = parseJsonHex4(p.s[p.i + 1 .. p.i + 5]) orelse
                            return p.fail(.{ .invalid_unicode_escape = clampUtf8Slice(p.s, p.i - 1, p.i + 5) });
                        p.i += 4;
                        // A high surrogate immediately followed by a low surrogate
                        // combines into an astral code point. Any UNPAIRED surrogate
                        // (lone high, lone low, or high followed by a non-low) is a
                        // valid lone UTF-16 code unit per JSON — emit it as WTF-8,
                        // NOT a SyntaxError (matches `JSON.parse('"\\uD834"')`).
                        if (code >= 0xD800 and code <= 0xDBFF and
                            p.i + 6 < p.s.len and p.s[p.i + 1] == '\\' and p.s[p.i + 2] == 'u')
                        {
                            const low = parseJsonHex4(p.s[p.i + 3 .. p.i + 7]) orelse
                                return p.fail(.{ .invalid_unicode_escape = clampUtf8Slice(p.s, p.i + 1, p.i + 7) });
                            if (low >= 0xDC00 and low <= 0xDFFF) {
                                const cp: u21 = 0x10000 + ((@as(u21, code) - 0xD800) << 10) + (@as(u21, low) - 0xDC00);
                                try appendUtf8Codepoint(a, &buf, cp);
                                p.i += 6;
                            } else {
                                try appendUtf8Codepoint(a, &buf, code); // lone high surrogate
                            }
                        } else {
                            try appendUtf8Codepoint(a, &buf, code); // BMP char or lone surrogate
                        }
                        p.i += 1;
                        continue;
                    },
                    else => return p.fail(.{ .invalid_escape = p.characterAt(p.i) }), // unknown escape
                });
                p.i += 1;
            } else if (c < 0x20) {
                return p.fail(.unterminated_string); // JSC words a raw control byte this way
            } else {
                // JSONStringCharacter excludes quotes, escapes and controls.
                // Copy a whole ordinary run; its WTF-8 bytes are unchanged.
                const run_start = p.i;
                p.i = scanOrdinaryStringRun(p.s, p.i + 1);
                try buf.appendSlice(a, p.s[run_start..p.i]);
            }
        }
        return p.fail(.unterminated_string);
    }

    fn parseArray(p: *JsonParser) JErr!JsonParsed {
        p.i += 1; // [
        var root_frame: interpreter.OperandFrame(1) = .{};
        root_frame.enter(p.interp);
        defer root_frame.leave(p.interp);
        root_frame.slot(0).* = try p.interp.newUnpublishedArray();
        var elements: std.ArrayListUnmanaged(*JsonParseRecord) = .empty;
        p.skipWs();
        if (p.i < p.s.len and p.s[p.i] == ']') {
            p.i += 1;
            return p.parsed(root_frame.slot(0).*, null, .{ .elements = elements });
        }
        var unpublished_elements: ?value.Object.UnpublishedElementAppender = null;
        while (true) {
            const child = try p.parseValue();
            // Reload container pointer after recursive parseValue() in case moving GC ran.
            const live_arr = root_frame.slot(0).*.asObj();
            if (unpublished_elements) |*appender| {
                appender.owner = live_arr;
                try appender.append(child.value);
            } else {
                unpublished_elements = try live_arr.beginUnpublishedElementAppend(p.interp.arena, child.value);
            }
            if (p.track_records) try elements.append(p.scratchAllocator(), child.record.?);
            p.skipWs();
            if (p.i >= p.s.len) return p.fail(.expected_array_close);
            if (p.s[p.i] == ',') {
                p.i += 1;
                // `[1,]` is its own diagnostic in JSC, distinct from the
                // `Unexpected token ','` that `[,]` and `[1,,2]` produce.
                p.skipWs();
                if (p.i < p.s.len and p.s[p.i] == ']') return p.fail(.trailing_array_comma);
                continue;
            }
            if (p.s[p.i] == ']') {
                p.i += 1;
                return p.parsed(root_frame.slot(0).*, null, .{ .elements = elements });
            }
            return p.fail(.expected_array_close);
        }
    }

    fn inlineShapeMatches(p: *JsonParser, prepared: value.PreparedInlineLiteralShape, keys: []const []const u8) bool {
        if (prepared.slot_count != keys.len) return false;
        var cursor: ?*Shape = prepared.final_shape;
        var remaining = keys.len;
        while (remaining > 0) {
            const operation = cursor orelse return false;
            remaining -= 1;
            if (operation.name == null or !std.mem.eql(u8, operation.name.?, keys[remaining])) return false;
            cursor = operation.parent;
        }
        return cursor == p.interp.root_shape;
    }

    fn cachedInlineShape(p: *JsonParser, keys: []const []const u8) ?value.PreparedInlineLiteralShape {
        const cache = p.interp.json_parse_inline_shape_cache orelse return null;
        for (cache.entries) |entry| {
            const prepared = entry orelse continue;
            if (p.inlineShapeMatches(prepared, keys)) return prepared;
        }
        return null;
    }

    fn rememberInlineShape(p: *JsonParser, prepared: value.PreparedInlineLiteralShape) std.mem.Allocator.Error!void {
        const cache = p.interp.json_parse_inline_shape_cache orelse cache: {
            // Released by `Interpreter.deinit`: every host call builds its own
            // Interpreter, so an arena-owned cache was 104 bytes kept per call.
            const allocator = p.interp.scratch_allocator orelse gc_mod.temporaryAllocator(p.interp.arena);
            const cache = try allocator.create(interpreter.JsonParseInlineShapeCache);
            cache.* = .{ .allocator = allocator };
            p.interp.json_parse_inline_shape_cache = cache;
            break :cache cache;
        };
        for (cache.entries) |entry|
            if (entry != null and entry.?.final_shape == prepared.final_shape) return;
        const index: usize = cache.next;
        cache.entries[index] = prepared;
        cache.next = @intCast((index + 1) % cache.entries.len);
    }

    fn finishBufferedObject(
        p: *JsonParser,
        object: *value.Object,
        keys: []const []const u8,
        values: []const Value,
    ) std.mem.Allocator.Error!void {
        std.debug.assert(keys.len == values.len);
        if (keys.len == 0) return;
        if (p.cachedInlineShape(keys)) |prepared| {
            if (object.initializePreparedInlineLiteralShape(prepared, values)) return;
        }
        for (keys, values) |key, child|
            try object.setOwnUnpublished(p.interp.arena, p.interp.root_shape, key, child);
        const final_shape = object.shape orelse return;
        if (value.Object.prepareInlineLiteralShape(p.interp.root_shape, final_shape, keys.len)) |prepared|
            try p.rememberInlineShape(prepared);
    }

    fn parseObject(p: *JsonParser) JErr!JsonParsed {
        p.i += 1; // {
        var root_frame: interpreter.OperandFrame(1 + value.Object.inline_slot_capacity) = .{};
        root_frame.enter(p.interp);
        defer root_frame.leave(p.interp);
        root_frame.slot(0).* = try p.interp.newUnpublishedObject();
        var entries: JsonParseEntries = .{};
        p.skipWs();
        if (p.i < p.s.len and p.s[p.i] == '}') {
            p.i += 1;
            return p.parsed(root_frame.slot(0).*, null, .{ .entries = entries });
        }
        var after_comma = false;
        var buffered_keys: [value.Object.inline_slot_capacity][]const u8 = undefined;
        var buffered_len: usize = 0;
        var buffering = true;
        while (true) {
            p.skipWs();
            if (p.i >= p.s.len or p.s[p.i] != '"') {
                if (p.i < p.s.len and p.s[p.i] == '\'') return p.fail(.single_quotes);
                return p.fail(if (after_comma) .property_name_not_string else .expected_object_close);
            }
            const key = try p.parseString();
            p.skipWs();
            if (p.i >= p.s.len or p.s[p.i] != ':') return p.fail(.expected_colon);
            p.i += 1;
            const child = try p.parseValue();
            // Parsed JSON strings are public property keys. Encode a leading
            // NUL before touching engine storage so it cannot collide with or
            // be hidden as a Symbol/private/internal key. The parse-record
            // index uses that same canonical key because reviver traversal
            // receives storage keys from [[OwnPropertyKeys]].
            const storage_key = try value.encodeStringKey(p.scratchAllocator(), key);
            // CreateDataPropertyOrThrow: define an own data property (default
            // attrs). Not [[Set]] — so "__proto__" becomes a normal own property
            // and duplicate keys overwrite without invoking inherited setters.
            // The result and every container reachable through it remain
            // private until the complete parse succeeds. Exact prepared shapes
            // retain every GC barrier; misses replay the ordinary transitions,
            // and neither path needs the unpublished Object's property mutex.
            if (buffering and buffered_len < buffered_keys.len) {
                buffered_keys[buffered_len] = storage_key;
                root_frame.slot(1 + buffered_len).* = child.value;
                buffered_len += 1;
            } else {
                if (buffering) {
                    try p.finishBufferedObject(root_frame.slot(0).*.asObj(), buffered_keys[0..buffered_len], root_frame.values[1 .. 1 + buffered_len]);
                    @memset(root_frame.values[1 .. 1 + buffered_len], Value.undef());
                    buffering = false;
                }
                try root_frame.slot(0).*.asObj().setOwnUnpublished(p.interp.arena, p.interp.root_shape, storage_key, child.value);
            }
            if (p.track_records) try entries.putWithContext(
                p.scratchAllocator(),
                storage_key,
                child.record.?,
                try p.recordHashContext(),
            );
            p.skipWs();
            if (p.i >= p.s.len) return p.fail(.expected_object_close);
            if (p.s[p.i] == ',') {
                p.i += 1;
                after_comma = true;
                continue;
            }
            if (p.s[p.i] == '}') {
                p.i += 1;
                if (buffering)
                    try p.finishBufferedObject(root_frame.slot(0).*.asObj(), buffered_keys[0..buffered_len], root_frame.values[1 .. 1 + buffered_len]);
                return p.parsed(root_frame.slot(0).*, null, .{ .entries = entries });
            }
            return p.fail(.expected_object_close);
        }
    }
};

test "JSON parser short integers match correctly rounded conversion bit for bit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
    var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
    var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
    const Check = struct {
        fn number(interp_: *Interpreter, source: []const u8) !void {
            var parser = JsonParser{ .s = source, .i = 0, .interp = interp_ };
            const parsed = try parser.parseNumber();
            const expected = try std.fmt.parseFloat(f64, source);
            try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(parsed.value.asNum())));
            try std.testing.expectEqual(source.len, parser.i);
        }
    };
    for ([_][]const u8{
        "0",                    "-0",                   "1",                "-1",               "999999999999999",  "-999999999999999",
        "1000000000000000",     "-1000000000000000",    "9007199254740991", "9007199254740992", "9007199254740993", "-9007199254740993",
        "18446744073709551615", "18446744073709551616", "1.5",              "-0.0",             "-0e0",             "1e3",
        "5e-324",               "-1e-400",              "1e400",            "-1e400",
    }) |source| try Check.number(&machine, source);
    var random = std.Random.DefaultPrng.init(0x991);
    var buffer: [64]u8 = undefined;
    for (0..2048) |_| {
        const magnitude = random.random().int(u64) % 1_000_000_000_000_000;
        for ([_][]const u8{ "", "-" }) |sign| {
            const source = try std.fmt.bufPrint(&buffer, "{s}{d}", .{ sign, magnitude });
            try Check.number(&machine, source);
        }
    }
}

test "JSON parser publishes private object fields without property locks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
    var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
    var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
    const source = "{\"a\":1,\"nested\":{\"b\":2},\"a\":3,\"__proto__\":4,\"\\u0000key\":5}";
    var parser = JsonParser{ .s = source, .i = 0, .interp = &machine };

    object_profile.reset();
    defer object_profile.disable();
    const parsed = try parser.parseValue();
    const stats = object_profile.snapshot();
    object_profile.disable();

    try std.testing.expectEqual(source.len, parser.i);
    try std.testing.expectEqual(@as(u64, 0), stats.object_property_lock_acquires);
    const result = parsed.value.asObj();
    try std.testing.expectEqual(@as(f64, 3), result.getOwn("a").?.asNum());
    try std.testing.expectEqual(@as(f64, 2), result.getOwn("nested").?.asObj().getOwn("b").?.asNum());
    try std.testing.expectEqual(@as(f64, 4), result.getOwn("__proto__").?.asNum());
    try std.testing.expectEqual(@as(f64, 5), result.getOwn("\x00\x00\x00key").?.asNum());
}

test "JSON parser reuses exact inline shapes and preserves fallback semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_shape = try Shape.createRoot(allocator);
    var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
    var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };

    const Parse = struct {
        fn object(interp_: *Interpreter, source: []const u8) !*value.Object {
            var parser = JsonParser{ .s = source, .i = 0, .interp = interp_ };
            const parsed = try parser.parseValue();
            try std.testing.expectEqual(source.len, parser.i);
            return parsed.value.asObj();
        }
    };

    const warm = try Parse.object(&machine, "{\"alpha\":1,\"beta\":2,\"gamma\":3}");
    shape_mod.resetShapeStats();
    errdefer shape_mod.disableShapeStats();
    const hot = try Parse.object(&machine, "{\"alpha\":4,\"beta\":5,\"gamma\":6}");
    const hot_stats = shape_mod.shapeStats();
    shape_mod.disableShapeStats();
    try std.testing.expectEqual(@as(u64, 0), hot_stats.transition_requests);
    try std.testing.expectEqual(warm.shape, hot.shape);
    try std.testing.expectEqual(@as(f64, 4), hot.getOwn("alpha").?.asNum());
    try std.testing.expectEqual(@as(f64, 6), hot.getOwn("gamma").?.asNum());

    const reordered = try Parse.object(&machine, "{\"gamma\":7,\"beta\":8,\"alpha\":9}");
    try std.testing.expectEqual(@as(f64, 7), reordered.getOwn("gamma").?.asNum());
    try std.testing.expectEqual(@as(f64, 9), reordered.getOwn("alpha").?.asNum());

    const duplicate = try Parse.object(&machine, "{\"alpha\":1,\"alpha\":2,\"beta\":3}");
    try std.testing.expectEqual(@as(f64, 2), duplicate.getOwn("alpha").?.asNum());
    try std.testing.expectEqual(@as(f64, 3), duplicate.getOwn("beta").?.asNum());

    const indexed = try Parse.object(&machine, "{\"0\":10,\"alpha\":11}");
    try std.testing.expectEqual(@as(f64, 10), indexed.getOwn("0").?.asNum());
    try std.testing.expectEqual(@as(f64, 11), indexed.getOwn("alpha").?.asNum());

    const wide = try Parse.object(&machine, "{\"a\":1,\"b\":2,\"c\":3,\"d\":4,\"e\":5}");
    try std.testing.expectEqual(@as(f64, 1), wide.getOwn("a").?.asNum());
    try std.testing.expectEqual(@as(f64, 5), wide.getOwn("e").?.asNum());

    _ = try Parse.object(&machine, "{\"\\u0000key\":12,\"tail\":13}");
    const encoded = try Parse.object(&machine, "{\"\\u0000key\":14,\"tail\":15}");
    try std.testing.expectEqual(@as(f64, 14), encoded.getOwn("\x00\x00\x00key").?.asNum());
    try std.testing.expectEqual(@as(f64, 15), encoded.getOwn("tail").?.asNum());
}

test "JSON parser appends private array elements without element locks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
    var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
    var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
    const source = "[1,[2,3],4]";
    var parser = JsonParser{ .s = source, .i = 0, .interp = &machine };

    const previous = value.Object.element_locks_enabled.swap(true, .acq_rel);
    defer value.Object.element_locks_enabled.store(previous, .release);
    object_profile.reset();
    defer object_profile.disable();
    const parsed = try parser.parseValue();
    const private_stats = object_profile.snapshot();

    try std.testing.expectEqual(source.len, parser.i);
    try std.testing.expectEqual(@as(u64, 0), private_stats.object_element_lock_acquires);
    const result = parsed.value.asObj();
    try std.testing.expectEqual(@as(f64, 1), result.elementsItems()[0].asNum());
    try std.testing.expectEqual(@as(f64, 3), result.elementsItems()[1].asObj().elementsItems()[1].asNum());
    try std.testing.expectEqual(@as(f64, 4), result.elementsItems()[2].asNum());

    object_profile.reset();
    try result.appendElement(allocator, Value.num(5));
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_element_lock_acquires);
}

test "JSON parser private object publication propagates every allocation failure" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const allocator = arena.allocator();
            const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
            var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
            var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
            const source = "{\"a\":1,\"nested\":{\"b\":2},\"a\":3,\"__proto__\":4,\"\\u0000key\":5}";
            var parser = JsonParser{ .s = source, .i = 0, .interp = &machine };
            const parsed = try parser.parseValue();
            try std.testing.expectEqual(source.len, parser.i);
            try std.testing.expectEqual(@as(f64, 3), parsed.value.asObj().getOwn("a").?.asNum());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "JSON parser private array appends propagate every allocation failure" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const allocator = arena.allocator();
            const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
            var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
            var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
            const source = "[1,[2,3],{\"v\":[4,5,6]},7]";
            var parser = JsonParser{ .s = source, .i = 0, .interp = &machine };
            const parsed = try parser.parseValue();
            try std.testing.expectEqual(source.len, parser.i);
            const result = parsed.value.asObj();
            try std.testing.expectEqual(@as(usize, 4), result.elementsItems().len);
            try std.testing.expectEqual(@as(f64, 3), result.elementsItems()[1].asObj().elementsItems()[1].asNum());
            const nested = result.elementsItems()[2].asObj().getOwn("v").?.asObj();
            try std.testing.expectEqual(@as(f64, 6), nested.elementsItems()[2].asNum());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "JSON parser borrows validated unescaped strings without scratch allocation" {
    var owner_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owner_arena.deinit();
    const owner = owner_arena.allocator();
    const root_shape = try @import("shape.zig").Shape.createRoot(owner);

    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    const scratch = failing.allocator();
    var env: interpreter.Environment = .{ .arena = scratch, .fn_scope = true };
    var machine: Interpreter = .{ .arena = scratch, .env = &env, .root_shape = root_shape };

    const plain = "\"plain \xF0\x9F\x98\x80\"";
    var parser = JsonParser{ .s = plain, .i = 0, .interp = &machine };
    const parsed = try parser.parseString();
    try std.testing.expectEqualStrings("plain \xF0\x9F\x98\x80", parsed);
    try std.testing.expect(parsed.ptr == plain.ptr + 1);
    try std.testing.expectEqual(plain.len, parser.i);

    // The first escape switches to the decoding buffer. A fail-on-first-use
    // allocator therefore proves the successful plain path made no hidden
    // scratch allocation while the escaped path still reports OOM exactly.
    var escaped = JsonParser{ .s = "\"a\\nb\"", .i = 0, .interp = &machine };
    try std.testing.expectError(error.OutOfMemory, escaped.parseString());

    var control = JsonParser{ .s = "\"a\x01b\"", .i = 0, .interp = &machine };
    try std.testing.expectError(error.Invalid, control.parseString());
}

test "JSON parser escaped runs preserve byte boundaries and Unicode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
    var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
    var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
    const prefix = &@as([16384]u8, @splat('a'));
    const suffix = &@as([16384]u8, @splat('b'));
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "\"" ++ prefix ++ "\\n" ++ suffix ++ "\"", .expected = prefix ++ "\n" ++ suffix },
        .{ .source = "\"\\t" ++ prefix ++ "\\r" ++ suffix ++ "\\n\"", .expected = "\t" ++ prefix ++ "\r" ++ suffix ++ "\n" },
        .{ .source = "\"" ++ prefix ++ suffix ++ "\\t\"", .expected = prefix ++ suffix ++ "\t" },
        .{ .source = "\"\\n\\t\\r\\b\\f\\/\\\\\\\"\"", .expected = "\n\t\r\x08\x0c/\\\"" },
        .{ .source = "\"é\\n💩\\uD800x\\uDC00\\uD83D\\uDCA9\"", .expected = "é\n💩\xed\xa0\x80x\xed\xb0\x80💩" },
        .{ .source = "\"\\uD800\\u0061\"", .expected = "\xed\xa0\x80a" },
        .{ .source = "\"\\uD800\\uD800\"", .expected = "\xed\xa0\x80\xed\xa0\x80" },
        .{ .source = "\"" ++ prefix ++ "\\u0000" ++ suffix ++ "\"", .expected = prefix ++ "\x00" ++ suffix },
    };
    for (cases) |case| {
        var parser = JsonParser{ .s = case.source, .i = 0, .interp = &machine };
        try std.testing.expectEqualStrings(case.expected, try parser.parseString());
        try std.testing.expectEqual(case.source.len, parser.i);
    }
    // Raw JSON controls are invalid both before and after decoding begins.
    for (0..0x20) |code| {
        for ([_][]const u8{ prefix, prefix ++ "\\n" ++ suffix }) |before| {
            const text = try std.fmt.allocPrint(allocator, "\"{s}{c}\"", .{ before, @as(u8, @intCast(code)) });
            var parser = JsonParser{ .s = text, .i = 0, .interp = &machine };
            try std.testing.expectError(error.Invalid, parser.parseString());
            try std.testing.expectEqual(.unterminated_string, std.meta.activeTag(parser.fault));
        }
    }
    for ([_][]const u8{ "\"abc", "\"abc\\", "\"abc\\nxyz", "\"abc\\x20\"", "\"abc\\u123\"", "\"abc\\uXXXX\"", "\"abc\\uD800\\uXXXX\"", "\"abc\\n" ++ suffix ++ "\\q\"" }) |text| {
        var parser = JsonParser{ .s = text, .i = 0, .interp = &machine };
        try std.testing.expectError(error.Invalid, parser.parseString());
    }
}

test "JSON parser escaped runs propagate every arena allocation failure" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const allocator = arena.allocator();
            const root_shape = try @import("shape.zig").Shape.createRoot(allocator);
            var env: interpreter.Environment = .{ .arena = allocator, .fn_scope = true };
            var machine: Interpreter = .{ .arena = allocator, .env = &env, .root_shape = root_shape };
            const span = &@as([16384]u8, @splat('a'));
            const text = "\"" ++ span ++ "\\n" ++ span ++ "\\uD800\"";
            var parser = JsonParser{ .s = text, .i = 0, .interp = &machine };
            try std.testing.expectEqualStrings(span ++ "\n" ++ span ++ "\xed\xa0\x80", try parser.parseString());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "String construction retains existing flat Latin-1 StringData" {
    var owner_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owner_arena.deinit();
    const owner = owner_arena.allocator();
    const root_shape = try @import("shape.zig").Shape.createRoot(owner);
    var env: interpreter.Environment = .{ .arena = owner, .fn_scope = true };
    var machine: Interpreter = .{ .arena = owner, .env = &env, .root_shape = root_shape };

    const string = try Value.strAlloc(owner, "caf\xc3\xa9\xc3\xbf");
    try std.testing.expect(string.strIsFlatLatin1());

    // A called String receives the already-complete ToString result. Failing
    // the first allocator request proves neither the flat bytes nor the cell
    // are rebuilt; the no-argument result is the static empty string as well.
    var unavailable: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    machine.arena = unavailable.allocator();
    const called = try stringFn(@ptrCast(&machine), Value.undef(), &.{string});
    try std.testing.expectEqual(string.rawBits(), called.rawBits());
    const empty = try stringFn(@ptrCast(&machine), Value.undef(), &.{});
    try std.testing.expectEqual(Value.str("").rawBits(), empty.rawBits());
    try std.testing.expectEqual(@as(usize, 0), unavailable.allocations);

    // Construction needs exactly the Object, storage-state, and cold-sidecar
    // allocations used by makeWrapper. The fourth-request tripwire would have
    // caught any StringCell/transcode allocation before that wrapper completed.
    var wrapper_alloc: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 3 });
    const wrapper_allocator = wrapper_alloc.allocator();
    machine.arena = wrapper_allocator;
    machine.new_target = Value.boolVal(true);
    const boxed = try stringFn(@ptrCast(&machine), Value.undef(), &.{string});
    const object = boxed.asObj();
    try std.testing.expectEqual(string.rawBits(), object.boxedPrimitive().?.rawBits());
    try std.testing.expectEqual(@as(usize, 3), wrapper_alloc.allocations);

    const storage = object.storageState().?;
    const cold = object.coldState().?;
    wrapper_allocator.destroy(cold);
    wrapper_allocator.destroy(storage);
    wrapper_allocator.destroy(object);
    try std.testing.expectEqual(wrapper_alloc.allocated_bytes, wrapper_alloc.freed_bytes);
}

test "JSON stringifier emits flat Latin-1 into prepared output without allocation" {
    const canonical = "A\"\\\n\t\r\x08\x0c\x00\x01\x0b\x1f\xc3\xa9\xc3\xbf";
    const expected = "\"A\\\"\\\\\\n\\t\\r\\b\\f\\u0000\\u0001\\u000b\\u001f\xc3\xa9\xc3\xbf\"";
    const cell = try strcell.createCell(std.testing.allocator, canonical);
    defer {
        std.testing.allocator.free(@constCast(cell.bytes));
        std.testing.allocator.destroy(cell);
    }
    const string = Value.strCell(cell);
    try std.testing.expect(string.strIsFlatLatin1());

    var output: std.ArrayListUnmanaged(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    try output.ensureTotalCapacityPrecise(std.testing.allocator, expected.len);
    var unavailable: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try writeJsonValueString(unavailable.allocator(), &output, string);
    try std.testing.expectEqualStrings(expected, output.items);
}

test "JSON key snapshot arena spills past its stack backing without capping input" {
    var storage: [128]u8 align(@alignOf(usize)) = undefined;
    var backing = JsonSnapshotBacking.init(&storage, std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(backing.allocator());
    defer arena.deinit();

    const local = try arena.allocator().alloc(u8, 16);
    try std.testing.expect(backing.fixed.ownsSlice(local));
    @memset(local, 0xa5);

    const spilled = try arena.allocator().alloc(u8, 4096);
    try std.testing.expect(!backing.fixed.ownsSlice(spilled));
    @memset(spilled, 0x5a);
    try std.testing.expectEqual(@as(u8, 0xa5), local[0]);
    try std.testing.expectEqual(@as(u8, 0x5a), spilled[spilled.len - 1]);
}

test "JSON parse record indexes install exact seeded contexts failure atomically" {
    var first_record: JsonParseRecord = .{ .value = Value.num(1) };
    var replacement_record: JsonParseRecord = .{ .value = Value.num(2) };
    const first_context = JsonStringHashContext{ .seed = 0x4a53_4f4e_5f41_0001 };
    const second_context = JsonStringHashContext{ .seed = 0x4a53_4f4e_5f42_0002 };

    var unavailable: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var failed: JsonParseEntries = .{};
    defer failed.index.deinit(unavailable.allocator());
    try std.testing.expectError(
        error.OutOfMemory,
        failed.putWithContext(unavailable.allocator(), "first", &first_record, first_context),
    );
    try std.testing.expect(failed.context == null);
    try std.testing.expectEqual(@as(usize, 0), failed.index.count());
    try std.testing.expectEqual(@as(usize, 0), failed.index.capacity());

    var entries: JsonParseEntries = .{};
    defer entries.index.deinit(std.testing.allocator);
    var wide_key: [4096]u8 = @splat('w');
    try entries.putWithContext(std.testing.allocator, &wide_key, &first_record, first_context);
    try std.testing.expectEqual(first_context.seed, entries.context.?.seed);
    try std.testing.expect(entries.get(&wide_key) == &first_record);
    try entries.putWithContext(std.testing.allocator, &wide_key, &replacement_record, first_context);
    try std.testing.expect(entries.get(&wide_key) == &replacement_record);
    try entries.putWithContext(std.testing.allocator, "\x00\x00\x00escaped", &first_record, first_context);
    try entries.putWithContext(std.testing.allocator, "1", &first_record, first_context);
    try std.testing.expect(entries.get("\x00\x00\x00escaped") == &first_record);
    try std.testing.expect(entries.get("1") == &first_record);
    try std.testing.expectEqual(@as(usize, 3), entries.index.count());

    // Exact equality decides membership; changing the secret changes only
    // placement, so the same attacker-controlled bytes cannot target one fixed
    // process-default hash image across parses.
    try std.testing.expect(first_context.hash(&wide_key) != second_context.hash(&wide_key));
}

test "JSON reviver traversal roots unwind on every allocation failure" {
    const Probe = struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const Context = @import("context.zig").Context;
            const context = try Context.createWith(std.testing.allocator, .{ .enable_gc = true, .enable_jit = false });
            defer context.destroy();
            const reviver = try context.evaluate("(function(key, value, context) { return value; })");
            const saved_gc = gc_mod.setActiveContext(context);
            defer gc_mod.restoreActiveContext(saved_gc);
            var machine = context.interpreter();
            // Not registered with the Context, so nothing else releases the
            // interpreter-local caches a parse may create.
            defer machine.deinit();
            machine.arena = arena.allocator();
            machine.scratch_allocator = backing;
            machine.gc_safepoint_fn = null;
            defer {
                std.debug.assert(machine.gc_temp_roots.items.len == 0);
                std.debug.assert(machine.gc_env_roots.items.len == 0);
                std.debug.assert(machine.gc_tree_call_roots == null);
                std.debug.assert(machine.depth == 0);
                std.debug.assert(machine.env == &context.env);
            }
            const parsed = try jsonParse(
                &machine,
                Value.undef(),
                &.{ Value.str("{\"object\":{\"string\":\"value\"},\"number\":1}"), reviver },
            );
            try std.testing.expectEqualStrings("value", parsed.asObj().getOwn("object").?.asObj().getOwn("string").?.asStr());
            try std.testing.expectEqual(@as(f64, 1), parsed.asObj().getOwn("number").?.asNum());
        }
    };
    const previous_heap = gc_mod.setActiveHeap(null);
    defer _ = gc_mod.setActiveHeap(previous_heap);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "JSON active cycle index promotes atomically and preserves path semantics" {
    var machine = Interpreter{ .arena = std.testing.allocator, .env = undefined, .root_shape = undefined };
    const shallow_allocator = std.testing.allocator;
    var unavailable_index: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var shallow: JsonActiveStack = .{};
    defer shallow.deinit(shallow_allocator, std.testing.allocator);

    // The bounded shallow path must not touch the membership allocator.
    for (0..json_cycle_index_threshold) |i| {
        const identity = value.RuntimeObjectIdentity{ .storage = .managed, .value = @intCast(i + 1) };
        try std.testing.expect(!try shallow.enter(&machine, shallow_allocator, unavailable_index.allocator(), identity));
    }
    try std.testing.expectEqual(@as(usize, 0), shallow.index.capacity());
    try std.testing.expect(shallow.context == null);
    try std.testing.expect(!machine.secure_hash_prng_seeded);

    // Failed promotion leaves the complete ordered path authoritative and does
    // not publish a partially populated index.
    const next = value.RuntimeObjectIdentity{ .storage = .managed, .value = json_cycle_index_threshold + 1 };
    try std.testing.expectError(error.OutOfMemory, shallow.enter(&machine, shallow_allocator, unavailable_index.allocator(), next));
    try std.testing.expectEqual(@as(usize, json_cycle_index_threshold), shallow.items.items.len);
    try std.testing.expect(!shallow.indexed);
    try std.testing.expect(shallow.context == null);
    try std.testing.expectEqual(@as(usize, 0), shallow.index.capacity());
    try std.testing.expect(!try shallow.enter(&machine, shallow_allocator, std.testing.allocator, next));
    try std.testing.expect(shallow.indexed);
    try std.testing.expect(shallow.context != null);
    while (shallow.items.items.len != 0) {
        const i = shallow.items.items.len;
        shallow.leave(.{ .storage = .managed, .value = @intCast(i) });
    }

    var promoted: JsonActiveStack = .{};
    defer promoted.deinit(std.testing.allocator, std.testing.allocator);
    for (0..json_cycle_index_threshold + 1) |i| {
        const identity = value.RuntimeObjectIdentity{ .storage = .managed, .value = @intCast(i + 1) };
        try std.testing.expect(!try promoted.enter(&machine, std.testing.allocator, std.testing.allocator, identity));
    }
    try std.testing.expect(promoted.indexed);
    try std.testing.expectEqual(promoted.items.items.len, promoted.index.count());

    // An active ancestor is a cycle. Once removed, the same identity may occur
    // as a later sibling and must serialize again.
    const leaf = value.RuntimeObjectIdentity{ .storage = .managed, .value = json_cycle_index_threshold + 1 };
    try std.testing.expect(try promoted.enter(&machine, std.testing.allocator, std.testing.allocator, leaf));
    try std.testing.expectEqual(@as(usize, json_cycle_index_threshold + 1), promoted.items.items.len);
    promoted.leave(leaf);
    try std.testing.expect(!try promoted.enter(&machine, std.testing.allocator, std.testing.allocator, leaf));
    promoted.leave(leaf);
    while (promoted.items.items.len != 0) {
        const i = promoted.items.items.len;
        promoted.leave(.{ .storage = .managed, .value = @intCast(i) });
    }
    try std.testing.expectEqual(@as(usize, 0), promoted.index.count());
}

test "JSON stringify frame spills propagate every allocation failure" {
    const Probe = struct {
        fn frame(identity: u64) Stringifier.Frame {
            return .{ .array = .{
                .holder = Value.undef(),
                .identity = .{ .storage = .managed, .value = identity },
                .outer_indent = 0,
                .len = 1,
                .direct_ordinary = true,
            } };
        }

        fn fill(
            stack: *Stringifier.FrameStack,
            machine: *Interpreter,
            allocator: std.mem.Allocator,
            first_identity: u64,
        ) !void {
            for (0..Stringifier.inline_frame_capacity + 1) |index|
                try stack.append(machine, allocator, frame(first_identity + index));
        }

        fn run(backing: std.mem.Allocator) !void {
            var machine = Interpreter{
                .arena = backing,
                .env = undefined,
                .root_shape = undefined,
                .scratch_allocator = backing,
            };
            defer machine.deinit();

            {
                var outer: Stringifier.FrameStack = .{};
                defer outer.deinit(&machine, backing);
                try fill(&outer, &machine, backing, 1);
                try std.testing.expect(outer.spilled);
                const cache = outer.cache orelse return error.TestUnexpectedResult;
                try std.testing.expectEqual(Stringifier.inline_frame_capacity + 1, outer.len());
                try std.testing.expect(cache.leased);

                // A nested stringify cannot alias the leased outer cache. Its
                // fallback growth must propagate OOM and unwind independently.
                var inner: Stringifier.FrameStack = .{};
                defer inner.deinit(&machine, backing);
                try fill(&inner, &machine, backing, 100);
                try std.testing.expect(inner.spilled);
                try std.testing.expect(inner.cache == null);
                try std.testing.expectEqual(Stringifier.inline_frame_capacity + 1, inner.len());
                try std.testing.expectEqual(Stringifier.inline_frame_capacity + 1, outer.len());
            }

            const retained = machine.json_stringify_frame_cache orelse return error.TestUnexpectedResult;
            try std.testing.expect(!retained.leased);
            try std.testing.expectEqual(@as(usize, 0), retained.frames.items.len);
            try std.testing.expectEqual(@as(usize, 0), retained.frames.capacity);

            // The second matching invocation confirms the working set and
            // retains one clean allocation. A third invocation reuses it
            // without changing capacity or publishing stale frames.
            {
                var retried: Stringifier.FrameStack = .{};
                defer retried.deinit(&machine, backing);
                try fill(&retried, &machine, backing, 200);
                try std.testing.expectEqual(retained, retried.cache.?);
                try std.testing.expectEqual(Stringifier.inline_frame_capacity + 1, retried.len());
            }
            const retained_capacity = retained.frames.capacity;
            try std.testing.expect(retained_capacity >= Stringifier.inline_frame_capacity + 1);
            {
                var reused: Stringifier.FrameStack = .{};
                defer reused.deinit(&machine, backing);
                try fill(&reused, &machine, backing, 300);
                try std.testing.expectEqual(retained, reused.cache.?);
                try std.testing.expectEqual(retained_capacity, retained.frames.capacity);
            }
            try std.testing.expectEqual(retained_capacity, retained.frames.capacity);
        }
    };

    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "JSON stringify frame cache accounts and bounds retained working sets" {
    const Probe = struct {
        fn frame(identity: u64) Stringifier.Frame {
            return .{ .array = .{
                .holder = Value.undef(),
                .identity = .{ .storage = .managed, .value = identity },
                .outer_indent = 0,
                .len = 1,
                .direct_ordinary = true,
            } };
        }

        fn invoke(machine: *Interpreter, count: usize, first_identity: u64) !usize {
            var stack: Stringifier.FrameStack = .{};
            defer stack.deinit(machine, std.testing.allocator);
            for (0..count) |index|
                try stack.append(machine, std.testing.allocator, frame(first_identity + index));
            return if (stack.cache) |cache| cache.frames.capacity else 0;
        }
    };

    var stats: interpreter.JsonStringifyFrameCacheMemoryStats = .{};
    var machine = Interpreter{
        .arena = std.testing.allocator,
        .env = undefined,
        .root_shape = undefined,
        .scratch_allocator = std.testing.allocator,
        .json_stringify_frame_cache_memory_stats = &stats,
    };

    const first_capacity = try Probe.invoke(&machine, 4096, 1);
    const retained = machine.json_stringify_frame_cache orelse return error.TestUnexpectedResult;
    try std.testing.expect(first_capacity >= 4096);
    try std.testing.expectEqual(@as(usize, 0), retained.frames.capacity);
    var snapshot = stats.snapshot();
    try std.testing.expectEqual(@as(u64, 1), snapshot.current_caches);
    try std.testing.expectEqual(@as(u64, 0), snapshot.current_frame_capacity);
    try std.testing.expectEqual(@as(u64, @sizeOf(interpreter.JsonStringifyFrameCache)), snapshot.current_bytes);
    try std.testing.expectEqual(@as(u64, @intCast(first_capacity)), snapshot.peak_frame_capacity);
    try std.testing.expectEqual(
        @as(u64, @sizeOf(interpreter.JsonStringifyFrameCache)) +
            @as(u64, @intCast(first_capacity * @sizeOf(interpreter.JsonStringifyFrame))),
        snapshot.peak_bytes,
    );

    const second_capacity = try Probe.invoke(&machine, 4096, 10_000);
    try std.testing.expectEqual(first_capacity, second_capacity);
    try std.testing.expectEqual(first_capacity, retained.frames.capacity);
    const confirmed = stats.snapshot();
    try std.testing.expectEqual(@as(u64, @intCast(first_capacity)), confirmed.current_frame_capacity);
    const growths_after_confirmation = confirmed.capacity_growths_total;

    const third_capacity = try Probe.invoke(&machine, 4096, 20_000);
    try std.testing.expectEqual(first_capacity, third_capacity);
    snapshot = stats.snapshot();
    try std.testing.expectEqual(growths_after_confirmation, snapshot.capacity_growths_total);
    try std.testing.expectEqual(@as(u64, @intCast(first_capacity)), snapshot.current_frame_capacity);

    // One shallow invocation invalidates the retained high-water working set.
    _ = try Probe.invoke(&machine, 1, 30_000);
    snapshot = stats.snapshot();
    try std.testing.expectEqual(@as(u64, 0), snapshot.current_frame_capacity);
    try std.testing.expectEqual(@as(usize, 0), retained.frames.capacity);

    // The 50,000-frame adversarial boundary is measured but not retained after
    // a single observation. It changes no language depth limit or result.
    const adversarial_capacity = try Probe.invoke(&machine, 50_000, 40_000);
    try std.testing.expect(adversarial_capacity >= 50_000);
    try std.testing.expectEqual(@as(usize, 0), retained.frames.capacity);
    snapshot = stats.snapshot();
    try std.testing.expect(snapshot.peak_frame_capacity >= @as(u64, @intCast(adversarial_capacity)));
    try std.testing.expect(snapshot.capacity_releases_total >= 3);
    try std.testing.expect(snapshot.released_frame_bytes_total >=
        @as(u64, @intCast(adversarial_capacity * @sizeOf(interpreter.JsonStringifyFrame))));

    machine.deinit();
    snapshot = stats.snapshot();
    try std.testing.expectEqual(@as(u64, 0), snapshot.current_caches);
    try std.testing.expectEqual(@as(u64, 0), snapshot.current_frame_capacity);
    try std.testing.expectEqual(@as(u64, 0), snapshot.current_bytes);
}

test "JSON active identity index disperses default collisions exactly" {
    const target_mask: u64 = 1023;
    const collision_count = 32;
    var identities: [collision_count]value.RuntimeObjectIdentity = undefined;
    var found: usize = 0;
    var candidate: u64 = 1;
    while (found != identities.len) : (candidate += 1) {
        const identity = value.RuntimeObjectIdentity{ .storage = .managed, .value = candidate };
        if ((value.RuntimeObjectIdentityHashContext{ .seed = 0 }).hash(identity) & target_mask != 0) continue;
        identities[found] = identity;
        found += 1;
    }

    const context = value.RuntimeObjectIdentityHashContext{ .seed = 0x4a53_4f4e_5f49_444e };
    var index: JsonActiveIndex = .empty;
    defer index.deinit(std.testing.allocator);
    var occupied: [target_mask + 1]bool = @splat(false);
    var occupied_count: usize = 0;
    for (identities) |identity| {
        try std.testing.expectEqual(@as(u64, 0), (value.RuntimeObjectIdentityHashContext{ .seed = 0 }).hash(identity) & target_mask);
        const bucket = context.hash(identity) & target_mask;
        if (!occupied[bucket]) {
            occupied[bucket] = true;
            occupied_count += 1;
        }
        try index.putContext(std.testing.allocator, identity, {}, context);
    }
    try std.testing.expect(occupied_count >= 24);
    for (identities) |identity| try std.testing.expect(index.containsContext(identity, context));

    const separately_tagged = value.RuntimeObjectIdentity{ .storage = .address, .value = identities[0].value };
    try std.testing.expect(!index.containsContext(separately_tagged, context));
    try index.putContext(std.testing.allocator, separately_tagged, {}, context);
    try std.testing.expect(index.containsContext(separately_tagged, context));
    try std.testing.expectEqual(@as(usize, collision_count + 1), index.count());
}

// ===== URI handling (encodeURI / decodeURI / …) ======================

const uri_unreserved = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()";
const uri_reserved = ";/?:@&=+$,#"; // uriReserved + '#'

fn hexDigit(v: u8) u8 {
    return if (v < 10) '0' + v else 'A' + (v - 10);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn isHighSurrogateCp(cp: u21) bool {
    return cp >= 0xD800 and cp <= 0xDBFF;
}

fn isLowSurrogateCp(cp: u21) bool {
    return cp >= 0xDC00 and cp <= 0xDFFF;
}

fn appendUriEscapedByte(arena: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), b: u8) std.mem.Allocator.Error!void {
    try buf.append(arena, '%');
    try buf.append(arena, hexDigit(b >> 4));
    try buf.append(arena, hexDigit(b & 0xF));
}

fn appendUriEscapedCodePoint(arena: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), cp: u21) std.mem.Allocator.Error!void {
    var tmp: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
    for (tmp[0..n]) |b| try appendUriEscapedByte(arena, buf, b);
}

/// Encode (24.5.2.1): ToString, then percent-escape every byte not in the
/// `unescaped` set. `component` excludes the reserved set (encodeURIComponent).
fn parseJsonHex4(digits: []const u8) ?u16 {
    if (digits.len != 4) return null;
    const h0 = hexVal(digits[0]) orelse return null;
    const h1 = hexVal(digits[1]) orelse return null;
    const h2 = hexVal(digits[2]) orelse return null;
    const h3 = hexVal(digits[3]) orelse return null;
    return (@as(u16, h0) << 12) | (@as(u16, h1) << 8) | (@as(u16, h2) << 4) | @as(u16, h3);
}

fn clampUtf8Slice(s: []const u8, start: usize, raw_end: usize) []const u8 {
    var end = @min(raw_end, s.len);
    while (end > start and end < s.len and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[start..end];
}

fn uriEncode(self: *Interpreter, v: Value, comptime component: bool) HostError!Value {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    var s_root: interpreter.OperandFrame(1) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    const s = try self.toStringWtf8RootedIn(scratch.allocator(), v, s_root.slot(0));
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        const keep = b < 0x80 and (std.mem.indexOfScalar(u8, uri_unreserved, b) != null or
            (!component and std.mem.indexOfScalar(u8, uri_reserved, b) != null));
        if (keep) {
            try buf.append(out_alloc, b);
            i += 1;
        } else if (b >= 0x80) {
            if (wtf8SurrogateAt(s, i)) |lead| {
                if (!isHighSurrogateCp(lead)) return self.throwError("URIError", "URI malformed");
                const trail = wtf8SurrogateAt(s, i + 3) orelse return self.throwError("URIError", "URI malformed");
                if (!isLowSurrogateCp(trail)) return self.throwError("URIError", "URI malformed");
                const cp: u21 = 0x10000 + ((lead - 0xD800) << 10) + (trail - 0xDC00);
                try appendUriEscapedCodePoint(out_alloc, &buf, cp);
                i += 6;
            } else {
                const n = std.unicode.utf8ByteSequenceLength(b) catch return self.throwError("URIError", "URI malformed");
                if (i + n > s.len) return self.throwError("URIError", "URI malformed");
                _ = std.unicode.utf8Decode(s[i .. i + n]) catch return self.throwError("URIError", "URI malformed");
                for (s[i .. i + n]) |bb| try appendUriEscapedByte(out_alloc, &buf, bb);
                i += n;
            }
        } else {
            try appendUriEscapedByte(out_alloc, &buf, b);
            i += 1;
        }
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}

/// Decode (24.5.2.2): ToString, then un-escape `%XX` runs. A single byte whose
/// decoded value is in the `reserved` set keeps its escape; multi-byte UTF-8
/// runs are decoded and validated. `full` (decodeURIComponent) has no reserved
/// set. A malformed escape/sequence is a URIError.
fn uriDecode(self: *Interpreter, v: Value, comptime full: bool) HostError!Value {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    var s_root: interpreter.OperandFrame(1) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    const s = try self.toStringWtf8RootedIn(scratch.allocator(), v, s_root.slot(0));
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '%') {
            try buf.append(out_alloc, s[i]);
            i += 1;
            continue;
        }
        if (i + 3 > s.len) return self.throwError("URIError", "URI malformed");
        const h = hexVal(s[i + 1]) orelse return self.throwError("URIError", "URI malformed");
        const l = hexVal(s[i + 2]) orelse return self.throwError("URIError", "URI malformed");
        const b0: u8 = h * 16 + l;
        if (b0 < 0x80) {
            if (!full and std.mem.indexOfScalar(u8, uri_reserved, b0) != null) {
                try buf.appendSlice(out_alloc, s[i .. i + 3]); // keep the escape
            } else {
                try buf.append(out_alloc, b0);
            }
            i += 3;
        } else {
            const n = std.unicode.utf8ByteSequenceLength(b0) catch return self.throwError("URIError", "URI malformed");
            var bytes: [4]u8 = undefined;
            bytes[0] = b0;
            var k: usize = 1;
            var j: usize = i + 3;
            while (k < n) : (k += 1) {
                if (j + 3 > s.len or s[j] != '%') return self.throwError("URIError", "URI malformed");
                const hh = hexVal(s[j + 1]) orelse return self.throwError("URIError", "URI malformed");
                const ll = hexVal(s[j + 2]) orelse return self.throwError("URIError", "URI malformed");
                const bk: u8 = hh * 16 + ll;
                if (bk & 0xC0 != 0x80) return self.throwError("URIError", "URI malformed");
                bytes[k] = bk;
                j += 3;
            }
            const cp = std.unicode.utf8Decode(bytes[0..n]) catch return self.throwError("URIError", "URI malformed");
            if (cp > 0xFFFF) {
                const high: u21 = 0xD800 + ((cp - 0x10000) >> 10);
                const low: u21 = 0xDC00 + ((cp - 0x10000) & 0x3FF);
                try appendCodePointWtf8(out_alloc, &buf, high);
                try appendCodePointWtf8(out_alloc, &buf, low);
            } else {
                try buf.appendSlice(out_alloc, bytes[0..n]);
            }
            i = j;
        }
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}

pub fn encodeURIFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return uriEncode(interp(ctx), arg(args, 0), false);
}
pub fn encodeURIComponentFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return uriEncode(interp(ctx), arg(args, 0), true);
}
pub fn decodeURIFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return uriDecode(interp(ctx), arg(args, 0), false);
}
pub fn decodeURIComponentFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    return uriDecode(interp(ctx), arg(args, 0), true);
}

/// `escape` (Annex B B.2.1): legacy escape — `%XX` for a code unit < 256, else
/// `%uXXXX`; the unreserved set is `A–Za–z0–9@*_+-./`.
/// Escape a single UTF-16 code unit per Annex B `escape`: keep unreserved ASCII,
/// `%XX` for code units < 0x100, `%uXXXX` otherwise.
fn escapeCodeUnit(arena: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), keep: []const u8, cu: u16) !void {
    if (cu < 0x80 and std.mem.indexOfScalar(u8, keep, @intCast(cu)) != null) {
        try buf.append(arena, @intCast(cu));
    } else if (cu < 0x100) {
        try buf.append(arena, '%');
        try buf.append(arena, hexDigit(@intCast(cu >> 4)));
        try buf.append(arena, hexDigit(@intCast(cu & 0xF)));
    } else {
        try buf.appendSlice(arena, "%u");
        try buf.append(arena, hexDigit(@intCast((cu >> 12) & 0xF)));
        try buf.append(arena, hexDigit(@intCast((cu >> 8) & 0xF)));
        try buf.append(arena, hexDigit(@intCast((cu >> 4) & 0xF)));
        try buf.append(arena, hexDigit(@intCast(cu & 0xF)));
    }
}

pub fn escapeFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    // WTF-8 view: the Utf8Iterator below would panic on a flat-latin1 cell's raw
    // 1-byte-per-unit image (0x80–0xFF decodes as a truncated UTF-8 sequence).
    var scratch = self.stringScratch();
    defer scratch.deinit();
    var s_root: interpreter.OperandFrame(1) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    const s = try self.toStringWtf8RootedIn(scratch.allocator(), arg(args, 0), s_root.slot(0));
    const keep = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789@*_+-./";
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    var it = strcell.Utf16CodeUnitIterator.init(s, false);
    while (it.next()) |cu| {
        // `escape` is defined over UTF-16 code units, preserving lone WTF-8
        // surrogates and splitting astral scalars into surrogate pairs.
        escapeCodeUnit(out_alloc, &buf, keep, cu.unit) catch return error.OutOfMemory;
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}

/// `unescape` (Annex B B.2.2): reverse of `escape` — `%uXXXX` and `%XX`.
pub fn unescapeFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self = interp(ctx);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    var s_root: interpreter.OperandFrame(1) = .{};
    s_root.enter(self);
    defer s_root.leave(self);
    const s = try self.toStringWtf8RootedIn(scratch.allocator(), arg(args, 0), s_root.slot(0));
    const out_alloc = gc_mod.temporaryAllocator(self.arena);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(out_alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 6 <= s.len and s[i + 1] == 'u' and
            hexVal(s[i + 2]) != null and hexVal(s[i + 3]) != null and
            hexVal(s[i + 4]) != null and hexVal(s[i + 5]) != null)
        {
            const cp: u21 = @as(u21, hexVal(s[i + 2]).?) << 12 | @as(u21, hexVal(s[i + 3]).?) << 8 |
                @as(u21, hexVal(s[i + 4]).?) << 4 | hexVal(s[i + 5]).?;
            try appendCodePointWtf8(out_alloc, &buf, cp);
            i += 6;
        } else if (s[i] == '%' and i + 3 <= s.len and hexVal(s[i + 1]) != null and hexVal(s[i + 2]) != null) {
            const cp: u21 = @as(u21, hexVal(s[i + 1]).?) * 16 + hexVal(s[i + 2]).?;
            try appendCodePointWtf8(out_alloc, &buf, cp);
            i += 3;
        } else {
            try buf.append(out_alloc, s[i]);
            i += 1;
        }
    }
    return try Value.strOwned(out_alloc, try buf.toOwnedSlice(out_alloc));
}
