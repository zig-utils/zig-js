//! Event, its subclasses, EventTarget, AbortController and AbortSignal as Bun
//! has them (WebCore's, without a tree: a target's path is the target alone).
//!
//! An event is an object with hidden slots: `\x00Et` its type, `\x00Ef` its
//! `EventFlags`, `\x00Etg` its target. The current target, the phase and the
//! path follow from the `dispatching` flag. A subclass is known by the first of
//! its own slots.
//!
//! A target has `\x00etl`, the array of its listeners. Each listener is an
//! object: `\x00Lt` type, `\x00Lc` callback, `\x00Lf` `ListenerFlags`, `\x00Lo`
//! the target, and `\x00Ls` the signal that removes it. That signal has the
//! listener in `\x00ASrm`. A target may have `\x00etw`, a function of the
//! embedder that hears of each listener that comes or goes.
//!
//! A signal made of others has them in `\x00ASsrc`. Each of those has the
//! signal's holder in `\x00ASdeps`. A holder refers to its signal weakly, and
//! strongly too (`\x00AHkeep`) while something observes it.
const std = @import("std");
const value = @import("value.zig");
const interp = @import("interpreter.zig");
const gc_mod = @import("gc.zig");
const builtins = @import("builtins.zig");
const promise = @import("promise.zig");
const webidl = @import("webidl.zig");
const Shape = @import("shape.zig").Shape;

const Value = value.Value;
const Interpreter = interp.Interpreter;
const Environment = interp.Environment;
const EvalError = interp.EvalError;
const HostError = value.HostError;
const OperandFrame = interp.OperandFrame;
const Scope = webidl.Scope;
const argument = webidl.argument;

fn set(self: *Interpreter, o: *value.Object, slot: []const u8, v: Value) EvalError!void {
    try o.setOwn(self.arena, self.root_shape, slot, v);
}

fn flagsOf(comptime Flags: type, o: *value.Object, slot: []const u8) Flags {
    const stored = o.getOwn(slot) orelse return .{};
    const Bits = @typeInfo(Flags).@"struct".backing_integer.?;
    return @bitCast(@as(Bits, @intFromFloat(stored.asNum())));
}

fn setFlags(self: *Interpreter, o: *value.Object, slot: []const u8, flags: anytype) EvalError!void {
    const Bits = @typeInfo(@TypeOf(flags)).@"struct".backing_integer.?;
    try set(self, o, slot, Value.num(@floatFromInt(@as(Bits, @bitCast(flags)))));
}

fn sameString(self: *Interpreter, a: Value, b: Value) EvalError!bool {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    return std.mem.eql(u8, try a.asWtf8(tmp), try b.asWtf8(tmp));
}

/// The elements of the array in a hidden slot, for as long as `tmp` lives.
fn elements(tmp: std.mem.Allocator, o: *value.Object, slot: []const u8) EvalError![]Value {
    const list = o.getOwn(slot) orelse return &.{};
    return if (list.isObject()) list.asObj().internalElementsSnapshot(tmp) else &.{};
}

fn append(self: *Interpreter, o: *value.Object, slot: []const u8, item: Value) EvalError!void {
    if (o.getOwn(slot)) |list| if (list.isObject()) return list.asObj().appendElement(self.arena, item);
    const scope = Scope.enter(self);
    defer scope.leave();
    const list = (try scope.keep(try self.newArray())).asObj();
    try list.appendElement(self.arena, item);
    try set(self, o, slot, Value.obj(list));
}

fn remove(self: *Interpreter, o: *value.Object, slot: []const u8, item: *value.Object) EvalError!void {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const items = try elements(tmp, o, slot);
    defer tmp.free(items);
    for (items, 0..) |entry, index| {
        if (entry.asObj() != item) continue;
        _ = try o.getOwn(slot).?.asObj().splicePackedDenseElements(self.arena, index, 1, &.{});
        return;
    }
}

// ---- Event ----

const EventFlags = packed struct(u16) {
    bubbles: bool = false,
    cancelable: bool = false,
    composed: bool = false,
    stopped: bool = false,
    stopped_immediately: bool = false,
    canceled: bool = false,
    trusted: bool = false,
    in_passive_listener: bool = false,
    dispatching: bool = false,
    _: u7 = 0,
};

const Interface = enum {
    Event,
    CustomEvent,
    MessageEvent,
    CloseEvent,
    ErrorEvent,

    /// The slot that tells its instances from other events.
    fn brand(interface: Interface) []const u8 {
        return switch (interface) {
            .Event => "\x00Et",
            .CustomEvent => "\x00Edetail",
            .MessageEvent => "\x00Edata",
            .CloseEvent => "\x00Ecode",
            .ErrorEvent => "\x00Eerror",
        };
    }

    fn of(comptime interface: Interface, v: Value) ?*value.Object {
        if (!v.isObject()) return null;
        return if (v.asObj().getOwn(interface.brand()) != null) v.asObj() else null;
    }
};

pub fn isEvent(v: Value) bool {
    return Interface.Event.of(v) != null;
}

fn eventFlags(event: *value.Object) EventFlags {
    return flagsOf(EventFlags, event, "\x00Ef");
}

fn setEventFlags(self: *Interpreter, event: *value.Object, flags: EventFlags) EvalError!void {
    try setFlags(self, event, "\x00Ef", flags);
}

fn makeEvent(scope: Scope, comptime interface: Interface, event_type: Value, flags: EventFlags) EvalError!*value.Object {
    const self = scope.self;
    const event = try webidl.allocate(scope, @tagName(interface));
    try set(self, event, "\x00Et", event_type);
    try setEventFlags(self, event, flags);
    try set(self, event, "\x00Etg", Value.nul());
    // `[LegacyUnforgeable]`: each event has it, with the same getter.
    if (self.env.get("\x00web.isTrusted")) |getter| {
        try event.setAccessor(self.arena, "isTrusted", getter, null);
        try event.setAttr(self.arena, "isTrusted", .{ .enumerable = true, .configurable = false });
    }
    return event;
}

/// Reads the members of an event's options, each once, in the order of WebIDL.
const Options = struct {
    self: *Interpreter,
    /// An object, or undefined.
    object: Value,

    fn init(self: *Interpreter, comptime interface: Interface, v: Value) EvalError!Options {
        if (webidl.isNullish(v)) return .{ .self = self, .object = Value.undef() };
        if (webidl.isObject(v)) return .{ .self = self, .object = v };
        const message = "The \"options\" argument must be of type object.";
        switch (interface) {
            .Event => {
                var scratch = self.stringScratch();
                defer scratch.deinit();
                return webidl.throwNodeErrorFmt(self, "TypeError", "ERR_INVALID_ARG_TYPE", message ++ " Received {s}", .{try webidl.describe(self, scratch.allocator(), v)});
            },
            .CustomEvent => return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", message),
            else => return webidl.throwTypeError(self),
        }
    }

    fn get(options: Options, name: []const u8) EvalError!Value {
        if (options.object.isUndefined()) return Value.undef();
        return options.self.getProperty(options.object, name);
    }

    fn eventInit(options: Options) EvalError!EventFlags {
        var flags: EventFlags = .{};
        flags.bubbles = (try options.get("bubbles")).toBoolean();
        flags.cancelable = (try options.get("cancelable")).toBoolean();
        flags.composed = (try options.get("composed")).toBoolean();
        return flags;
    }

    fn any(options: Options, name: []const u8, slot: *Value) EvalError!void {
        const v = try options.get(name);
        slot.* = if (v.isUndefined()) Value.nul() else v;
    }

    fn domString(options: Options, name: []const u8, slot: *Value) EvalError!void {
        const v = try options.get(name);
        slot.* = if (v.isUndefined()) Value.staticStr("") else try options.self.toStringValue(v);
    }

    fn usvString(options: Options, name: []const u8, slot: *Value) EvalError!void {
        const v = try options.get(name);
        slot.* = Value.staticStr("");
        if (!v.isUndefined()) try webidl.toUsvString(options.self, v, slot);
    }

    fn unsigned(options: Options, comptime T: type, name: []const u8) EvalError!T {
        const v = try options.get(name);
        return if (v.isUndefined()) 0 else webidl.toUnsigned(options.self, T, v);
    }
};

fn eventConstructor(comptime interface: Interface) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = this;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            try webidl.requireNew(self, @tagName(interface));
            try webidl.requireArguments(self, args, 1);
            const scope = Scope.enter(self);
            defer scope.leave();
            var frame: OperandFrame(6) = .{};
            frame.enter(self);
            defer frame.leave(self);
            frame.slot(0).* = try self.toStringValue(args[0]);
            const options = try Options.init(self, interface, argument(args, 1));
            const flags = try options.eventInit();
            const event = switch (interface) {
                .Event => try makeEvent(scope, interface, frame.slot(0).*, flags),
                .CustomEvent => event: {
                    try options.any("detail", frame.slot(1));
                    const event = try makeEvent(scope, interface, frame.slot(0).*, flags);
                    try set(self, event, "\x00Edetail", frame.slot(1).*);
                    break :event event;
                },
                .MessageEvent => event: {
                    try options.any("data", frame.slot(1));
                    try options.domString("lastEventId", frame.slot(2));
                    try options.usvString("origin", frame.slot(3));
                    const ports = try options.get("ports");
                    if (!ports.isUndefined()) try convertPorts(self, ports, frame.slot(4));
                    const source = try options.get("source");
                    frame.slot(5).* = Value.nul();
                    if (!webidl.isNullish(source)) {
                        frame.slot(5).* = source;
                        if (!try isMessagePort(self, source)) {
                            var scratch = self.stringScratch();
                            defer scratch.deinit();
                            return self.throwErrorFmt("TypeError", "MessageEvent constructor: Expected eventInitDict.source (\"{s}\") to be an instance of MessagePort.", .{try inspect(self, scratch.allocator(), source)});
                        }
                    }
                    const event = try makeEvent(scope, interface, frame.slot(0).*, flags);
                    try setMessage(self, event, frame.values[1..6]);
                    break :event event;
                },
                .CloseEvent => event: {
                    const code = try options.unsigned(u16, "code");
                    try options.usvString("reason", frame.slot(1));
                    const was_clean = (try options.get("wasClean")).toBoolean();
                    const event = try makeEvent(scope, interface, frame.slot(0).*, flags);
                    try set(self, event, "\x00Ecode", Value.num(@floatFromInt(code)));
                    try set(self, event, "\x00Ereason", frame.slot(1).*);
                    try set(self, event, "\x00EwasClean", Value.boolVal(was_clean));
                    break :event event;
                },
                .ErrorEvent => event: {
                    const colno = try options.unsigned(u32, "colno");
                    try options.any("error", frame.slot(1));
                    try options.usvString("filename", frame.slot(2));
                    const lineno = try options.unsigned(u32, "lineno");
                    try options.domString("message", frame.slot(3));
                    const event = try makeEvent(scope, interface, frame.slot(0).*, flags);
                    try set(self, event, "\x00Eerror", frame.slot(1).*);
                    try set(self, event, "\x00Efilename", frame.slot(2).*);
                    try set(self, event, "\x00Emessage", frame.slot(3).*);
                    try set(self, event, "\x00Elineno", Value.num(@floatFromInt(lineno)));
                    try set(self, event, "\x00Ecolno", Value.num(@floatFromInt(colno)));
                    break :event event;
                },
            };
            return interp.forNewTarget(self, Value.obj(event));
        }
    }.call;
}

/// `message` is data, last event id, origin, ports (an array or undefined) and source.
fn setMessage(self: *Interpreter, event: *value.Object, message: *const [5]Value) EvalError!void {
    try set(self, event, "\x00Edata", message[0]);
    try set(self, event, "\x00ElastEventId", message[1]);
    try set(self, event, "\x00Eorigin", message[2]);
    try set(self, event, "\x00Esource", message[4]);
    const scope = Scope.enter(self);
    defer scope.leave();
    const ports = if (message[3].isObject()) message[3] else try scope.keep(try self.newArray());
    try set(self, event, "\x00Eports", try builtins.objectFreeze(self, Value.undef(), &.{ports}));
}

/// For the embedder: the event of a message that arrived. Unlike with the constructor, `data` stays undefined if it is.
/// `ports` is an array that becomes frozen, or undefined.
pub fn messageEvent(self: *Interpreter, data: Value, ports: Value) EvalError!Value {
    const scope = Scope.enter(self);
    defer scope.leave();
    const event = try makeEvent(scope, .MessageEvent, Value.staticStr("message"), .{});
    try setMessage(self, event, &.{ data, Value.staticStr(""), Value.staticStr(""), ports, Value.nul() });
    return Value.obj(event);
}

/// MessagePort is the embedder's class, so an instance is known by its prototype.
fn isMessagePort(self: *Interpreter, v: Value) EvalError!bool {
    if (!webidl.isObject(v)) return false;
    const global = interp.functionRealmGlobal(self.env, self.global_object) orelse return false;
    const class = try self.getProperty(Value.obj(global), "MessagePort");
    if (!webidl.isObject(class)) return false;
    const prototype = try self.getProperty(class, "prototype");
    if (!webidl.isObject(prototype)) return false;
    var current = v.asObj().protoAtomic();
    while (current) |proto| : (current = proto.protoAtomic()) if (proto == prototype.asObj()) return true;
    return false;
}

/// Stores an array of the ports in `slot`.
fn convertPorts(self: *Interpreter, ports: Value, slot: *Value) EvalError!void {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const method = if (webidl.isObject(ports)) try webidl.iteratorMethod(self, ports) else Value.undef();
    if (!method.isCallable())
        return self.throwErrorFmt("TypeError", "MessageEvent constructor: eventInitDict.ports ({s}) is not iterable.", .{try inspect(self, scratch.allocator(), ports)});
    slot.* = try self.newArray();
    const Collect = struct {
        slot: *Value,
        count: usize = 0,

        fn add(collect: *@This(), machine: *Interpreter, port: Value) EvalError!void {
            if (!try isMessagePort(machine, port)) {
                var text = machine.stringScratch();
                defer text.deinit();
                return machine.throwErrorFmt("TypeError", "MessageEvent constructor: Expected eventInitDict.ports[{d}] (\"{s}\") to be an instance of MessagePort.", .{ collect.count, try inspect(machine, text.allocator(), port) });
            }
            try collect.slot.asObj().appendElement(machine.arena, port);
            collect.count += 1;
        }
    };
    var collect: Collect = .{ .slot = slot };
    try webidl.iterate(self, ports, method, &collect, Collect.add);
}

/// A value on one line, for a message.
fn inspect(self: *Interpreter, tmp: std.mem.Allocator, v: Value) EvalError![]const u8 {
    if (v.isString()) return std.fmt.allocPrint(tmp, "\"{s}\"", .{try v.asWtf8(tmp)});
    if (!v.isObject()) return v.toString(tmp);
    const o = v.asObj();
    if (o.is_symbol) return webidl.symbolText(tmp, o);
    if (o.is_bigint) return std.fmt.allocPrint(tmp, "{s}n", .{try v.toString(tmp)});
    if (o.is_array and o.denseElementLimit(1) == 0) return "[]";
    if (o.protoAtomic() == self.objectProto() and o.shape == null) return "{}";
    const tag = try interp.objectProtoToStringFn(self, v, &.{});
    return tag.asWtf8(tmp);
}

fn initEvent(self: *Interpreter, event: *value.Object, event_type: Value, bubbles: bool, cancelable: bool) EvalError!void {
    var flags = eventFlags(event);
    if (flags.dispatching) return;
    flags = .{ .bubbles = bubbles, .cancelable = cancelable, .composed = flags.composed };
    try setEventFlags(self, event, flags);
    try set(self, event, "\x00Etg", Value.nul());
    try set(self, event, "\x00Et", event_type);
}

fn initEventOperation(comptime interface: Interface) value.NativeFn {
    const name = "init" ++ @tagName(interface);
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const event = interface.of(this) orelse return webidl.throwInvalidThis(self, @tagName(interface), name);
            try webidl.requireArguments(self, args, 1);
            var frame: OperandFrame(6) = .{};
            frame.enter(self);
            defer frame.leave(self);
            frame.slot(0).* = try self.toStringValue(args[0]);
            const extra = argument(args, 3);
            frame.slot(1).* = if (extra.isUndefined()) Value.nul() else extra;
            if (interface == .MessageEvent) {
                const origin = argument(args, 4);
                frame.slot(3).* = Value.staticStr("");
                if (!origin.isUndefined()) try webidl.toUsvString(self, origin, frame.slot(3));
                const last_event_id = argument(args, 5);
                frame.slot(2).* = if (last_event_id.isUndefined()) Value.staticStr("") else try self.toStringValue(last_event_id);
                const source = argument(args, 6);
                frame.slot(5).* = Value.nul();
                if (!webidl.isNullish(source)) {
                    if (!try isMessagePort(self, source)) return webidl.throwTypeError(self);
                    frame.slot(5).* = source;
                }
                const ports = argument(args, 7);
                if (!ports.isUndefined()) {
                    const method = if (webidl.isObject(ports)) try webidl.iteratorMethod(self, ports) else Value.undef();
                    if (!method.isCallable()) return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "Value is not a sequence");
                    frame.slot(4).* = try self.newArray();
                    try webidl.iterate(self, ports, method, frame.slot(4), struct {
                        fn add(list: *Value, machine: *Interpreter, port: Value) EvalError!void {
                            if (!try isMessagePort(machine, port)) return webidl.throwTypeError(machine);
                            try list.asObj().appendElement(machine.arena, port);
                        }
                    }.add);
                }
            }
            if (eventFlags(event).dispatching) return Value.undef();
            try initEvent(self, event, frame.slot(0).*, argument(args, 1).toBoolean(), argument(args, 2).toBoolean());
            switch (interface) {
                .CustomEvent => try set(self, event, "\x00Edetail", frame.slot(1).*),
                .MessageEvent => try setMessage(self, event, frame.values[1..6]),
                else => {},
            }
            return Value.undef();
        }
    }.call;
}

const EventAttribute = enum { type, target, currentTarget, eventPhase, cancelBubble, bubbles, cancelable, defaultPrevented, composed, timeStamp, srcElement, returnValue };

fn eventGetter(comptime attribute: EventAttribute) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const event = Interface.Event.of(this) orelse return webidl.throwInvalidAttributeThis(self, "Event", @tagName(attribute), .getter);
            const flags = eventFlags(event);
            return switch (attribute) {
                .type => event.getOwn("\x00Et").?,
                .target, .srcElement => event.getOwn("\x00Etg") orelse Value.nul(),
                .currentTarget => if (flags.dispatching) event.getOwn("\x00Etg") orelse Value.nul() else Value.nul(),
                .eventPhase => Value.num(if (flags.dispatching) 2 else 0),
                .cancelBubble => Value.boolVal(flags.stopped),
                .bubbles => Value.boolVal(flags.bubbles),
                .cancelable => Value.boolVal(flags.cancelable),
                .defaultPrevented => Value.boolVal(flags.canceled),
                .composed => Value.boolVal(flags.composed),
                .timeStamp => Value.num(0),
                .returnValue => Value.boolVal(!flags.canceled),
            };
        }
    }.call;
}

fn eventIsTrustedGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const event = Interface.Event.of(this) orelse return webidl.throwInvalidAttributeThis(self, "Event", "isTrusted", .getter);
    return Value.boolVal(eventFlags(event).trusted);
}

fn eventSetter(comptime attribute: EventAttribute) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const event = Interface.Event.of(this) orelse return webidl.throwInvalidAttributeThis(self, "Event", @tagName(attribute), .setter);
            const on = argument(args, 0).toBoolean();
            switch (attribute) {
                .cancelBubble => if (on) try stopPropagation(self, event, false),
                .returnValue => if (!on) try preventDefault(self, event),
                else => comptime unreachable,
            }
            return Value.undef();
        }
    }.call;
}

fn preventDefault(self: *Interpreter, event: *value.Object) EvalError!void {
    var flags = eventFlags(event);
    if (!flags.cancelable or flags.in_passive_listener) return;
    flags.canceled = true;
    try setEventFlags(self, event, flags);
}

fn stopPropagation(self: *Interpreter, event: *value.Object, immediately: bool) EvalError!void {
    var flags = eventFlags(event);
    flags.stopped = true;
    if (immediately) flags.stopped_immediately = true;
    try setEventFlags(self, event, flags);
}

const EventOperation = enum { composedPath, stopPropagation, stopImmediatePropagation, preventDefault };

fn eventOperation(comptime operation: EventOperation) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const event = Interface.Event.of(this) orelse return webidl.throwInvalidThis(self, "Event", @tagName(operation));
            switch (operation) {
                .composedPath => {
                    const path = try self.newArray();
                    if (eventFlags(event).dispatching) try path.asObj().appendElement(self.arena, event.getOwn("\x00Etg").?);
                    return path;
                },
                .stopPropagation => try stopPropagation(self, event, false),
                .stopImmediatePropagation => try stopPropagation(self, event, true),
                .preventDefault => try preventDefault(self, event),
            }
            return Value.undef();
        }
    }.call;
}

/// An attribute that is what a slot holds.
fn slotGetter(comptime interface: Interface, comptime name: []const u8) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const event = interface.of(this) orelse return webidl.throwInvalidAttributeThis(self, @tagName(interface), name, .getter);
            return event.getOwn("\x00E" ++ name).?;
        }
    }.call;
}

// ---- EventTarget ----

const ListenerFlags = packed struct(u8) {
    capture: bool = false,
    passive: bool = false,
    once: bool = false,
    removed: bool = false,
    /// It is that of `onabort`.
    attribute: bool = false,
    /// It runs even after `stopImmediatePropagation()`, as teardown of the platform's own modules has to.
    resists_stop: bool = false,
    _: u2 = 0,
};

/// On an options object: what `resistStopPropagation` marked.
const resist_slot = "\x00Eresist";

/// Marks the options of a listener that `stopImmediatePropagation()` is not to keep from running. Scripts can't.
pub fn resistStopPropagation(self: *Interpreter, options: Value) EvalError!void {
    if (webidl.isObject(options)) try set(self, options.asObj(), resist_slot, Value.boolVal(true));
}

fn listenerFlags(listener: *value.Object) ListenerFlags {
    return flagsOf(ListenerFlags, listener, "\x00Lf");
}

/// The target of an operation. The global object is one, and what a plain call uses.
fn targetOf(self: *Interpreter, this: Value) ?*value.Object {
    const global = interp.functionRealmGlobal(self.env, self.global_object);
    if (webidl.isNullish(this)) return global;
    if (!this.isObject()) return null;
    const o = this.asObj();
    return if (o == global or o.getOwn("\x00etl") != null) o else null;
}

fn eventTargetConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "EventTarget");
    const scope = Scope.enter(self);
    defer scope.leave();
    const target = try webidl.allocate(scope, "EventTarget");
    try set(self, target, "\x00etl", Value.nul());
    return interp.forNewTarget(self, Value.obj(target));
}

const ListenerOptions = struct {
    flags: ListenerFlags = .{},
    signal: Value = Value.undef(),
};

fn addListener(self: *Interpreter, target: *value.Object, event_type: Value, callback: Value, options: ListenerOptions) EvalError!void {
    if (options.signal.isObject() and abortSignalAborted(options.signal.asObj())) return;
    if (try findListener(self, target, event_type, callback, options.flags) != null) return;
    const scope = Scope.enter(self);
    defer scope.leave();
    const listener = try gc_mod.allocObj(self.arena);
    _ = try scope.keep(Value.obj(listener));
    listener.* = .{};
    try set(self, listener, "\x00Lt", event_type);
    try set(self, listener, "\x00Lc", callback);
    try set(self, listener, "\x00Lo", Value.obj(target));
    try setFlags(self, listener, "\x00Lf", options.flags);
    try append(self, target, "\x00etl", Value.obj(listener));
    if (options.signal.isObject()) {
        try set(self, listener, "\x00Ls", options.signal);
        try append(self, options.signal.asObj(), "\x00ASrm", Value.obj(listener));
        try observationChanged(self, options.signal.asObj());
    }
    if (target.behavior.is_abort_signal) try observationChanged(self, target);
    try listenersChanged(self, target, event_type, true);
}

/// The listener for the same type, callback and phase.
fn findListener(self: *Interpreter, target: *value.Object, event_type: Value, callback: Value, flags: ListenerFlags) EvalError!?*value.Object {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, target, "\x00etl");
    defer tmp.free(listeners);
    for (listeners) |entry| {
        const listener = entry.asObj();
        if (listener.getOwn("\x00Lc").?.asObj() != callback.asObj()) continue;
        const known = listenerFlags(listener);
        if (known.capture != flags.capture or known.attribute != flags.attribute) continue;
        if (try sameString(self, listener.getOwn("\x00Lt").?, event_type)) return listener;
    }
    return null;
}

fn removeListener(self: *Interpreter, listener: *value.Object) EvalError!void {
    var flags = listenerFlags(listener);
    if (flags.removed) return;
    flags.removed = true;
    try setFlags(self, listener, "\x00Lf", flags);
    const target = listener.getOwn("\x00Lo").?.asObj();
    try remove(self, target, "\x00etl", listener);
    if (listener.getOwn("\x00Ls")) |signal| {
        try remove(self, signal.asObj(), "\x00ASrm", listener);
        try observationChanged(self, signal.asObj());
    }
    if (target.behavior.is_abort_signal) try observationChanged(self, target);
    try listenersChanged(self, target, listener.getOwn("\x00Lt").?, false);
}

fn countListeners(self: *Interpreter, target: *value.Object, event_type: Value) EvalError!usize {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, target, "\x00etl");
    defer tmp.free(listeners);
    var count: usize = 0;
    for (listeners) |entry| {
        if (try sameString(self, entry.asObj().getOwn("\x00Lt").?, event_type)) count += 1;
    }
    return count;
}

/// Tell the target's observer, if it has one: (type, how many there are now, whether one was added).
fn listenersChanged(self: *Interpreter, target: *value.Object, event_type: Value, added: bool) EvalError!void {
    const observer = target.getOwn("\x00etw") orelse return;
    if (!observer.isCallable()) return;
    var frame: OperandFrame(3) = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = observer;
    frame.slot(1).* = Value.obj(target);
    frame.slot(2).* = event_type;
    const count: f64 = @floatFromInt(try countListeners(self, target, event_type));
    _ = try self.callValueWithThis(frame.slot(0).*, &.{ frame.slot(2).*, Value.num(count), Value.boolVal(added) }, frame.slot(1).*);
}

fn requireTarget(self: *Interpreter, target: Value) EvalError!*value.Object {
    if (target.isObject()) if (targetOf(self, target)) |found| return found;
    return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "The \"target\" argument must be an instance of EventTarget");
}

/// For the embedder: the callbacks that listen to `target` for `event_type`, in the order they were added.
pub fn listenersOf(self: *Interpreter, target: Value, event_type: Value) EvalError!Value {
    const found = try requireTarget(self, target);
    const scope = Scope.enter(self);
    defer scope.leave();
    const result = (try scope.keep(try self.newArray())).asObj();
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, found, "\x00etl");
    defer tmp.free(listeners);
    const roots = try self.pushTempRootSlice(listeners);
    defer self.restoreTempRoots(roots);
    for (listeners) |entry| {
        const listener = entry.asObj();
        if (try sameString(self, listener.getOwn("\x00Lt").?, event_type)) try result.appendElement(self.arena, listener.getOwn("\x00Lc").?);
    }
    return Value.obj(result);
}

/// For the embedder: call `observer` whenever `target` gains or loses a listener. `undefined` takes it away.
pub fn observeListeners(self: *Interpreter, target: Value, observer: Value) EvalError!void {
    const found = try requireTarget(self, target);
    if (!observer.isCallable() and !observer.isUndefined()) return webidl.throwTypeError(self);
    try set(self, found, "\x00etw", observer);
}

/// For the embedder: `dispatchEvent` with an event that then says `isTrusted`.
pub fn dispatchTrusted(self: *Interpreter, target: Value, given: Value) EvalError!bool {
    const found = try requireTarget(self, target);
    const event = Interface.Event.of(given) orelse
        return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "The \"event\" argument must be an instance of Event");
    return dispatchAs(self, found, event, true);
}

fn listenerOperation(comptime name: enum { addEventListener, removeEventListener }) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const target = targetOf(self, this) orelse return webidl.throwInvalidThis(self, "EventTarget", @tagName(name));
            try webidl.requireArguments(self, args, 2);
            var frame: OperandFrame(2) = .{};
            frame.enter(self);
            defer frame.leave(self);
            frame.slot(0).* = try self.toStringValue(args[0]);
            const callback = args[1];
            if (!webidl.isObject(callback) and !webidl.isNullish(callback))
                return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "Argument 2 ('listener') to EventTarget." ++ @tagName(name) ++ " must be an object");
            var options: ListenerOptions = .{};
            const given = argument(args, 2);
            if (webidl.isObject(given)) {
                options.flags.capture = (try self.getProperty(given, "capture")).toBoolean();
                if (name == .addEventListener) {
                    options.flags.once = (try self.getProperty(given, "once")).toBoolean();
                    options.flags.passive = (try self.getProperty(given, "passive")).toBoolean();
                    options.flags.resists_stop = given.asObj().getOwn(resist_slot) != null;
                    options.signal = try self.getProperty(given, "signal");
                    if (!options.signal.isUndefined() and !isAbortSignal(options.signal)) return webidl.throwTypeError(self);
                    frame.slot(1).* = options.signal;
                }
            } else options.flags.capture = given.toBoolean();
            switch (name) {
                .addEventListener => if (webidl.isNullish(callback))
                    try warnOfNoListener(self, target, frame.slot(0).*, callback.isNull())
                else
                    try addListener(self, target, frame.slot(0).*, callback, options),
                .removeEventListener => if (!webidl.isNullish(callback)) {
                    if (try findListener(self, target, frame.slot(0).*, callback, options.flags)) |listener| try removeListener(self, listener);
                },
            }
            return Value.undef();
        }
    }.call;
}

fn warnOfNoListener(self: *Interpreter, target: *value.Object, event_type: Value, is_null: bool) EvalError!void {
    const global = interp.functionRealmGlobal(self.env, self.global_object) orelse return;
    var frame: OperandFrame(2) = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = try self.getProperty(Value.obj(global), "process");
    if (!webidl.isObject(frame.slot(0).*)) return;
    const emit = try self.getProperty(frame.slot(0).*, "emitWarning");
    if (!emit.isCallable()) return;
    const warning = try self.makeError("Error", if (is_null)
        "addEventListener called with null listener, which has no effect."
    else
        "addEventListener called with undefined listener, which has no effect.");
    frame.slot(1).* = warning;
    try set(self, warning.asObj(), "name", Value.staticStr("AddEventListenerArgumentTypeWarning"));
    try set(self, warning.asObj(), "target", Value.obj(target));
    try set(self, warning.asObj(), "type", event_type);
    _ = try self.callValueWithThis(emit, &.{warning}, frame.slot(0).*);
}

fn dispatchEventFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const target = targetOf(self, this) orelse return webidl.throwInvalidThis(self, "EventTarget", "dispatchEvent");
    try webidl.requireArguments(self, args, 1);
    const event = Interface.Event.of(args[0]) orelse
        return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "Argument 1 ('event') to EventTarget.dispatchEvent must be an instance of Event");
    return Value.boolVal(try dispatchAs(self, target, event, false));
}

/// False when a listener canceled the event.
fn dispatchAs(self: *Interpreter, target: *value.Object, event: *value.Object, trusted: bool) EvalError!bool {
    var flags = eventFlags(event);
    if (flags.dispatching) {
        var scratch = self.stringScratch();
        defer scratch.deinit();
        return webidl.throwNodeErrorFmt(self, "Error", "ERR_EVENT_RECURSION", "The event \"{s}\" is already being dispatched", .{try event.getOwn("\x00Et").?.asWtf8(scratch.allocator())});
    }
    flags.trusted = trusted;
    try setEventFlags(self, event, flags);
    var frame: OperandFrame(1) = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = Value.obj(event);
    try dispatch(self, target, event);
    return !eventFlags(frame.slot(0).asObj()).canceled;
}

/// Tell the listeners of `target`. What one throws is reported, and the next is called.
fn dispatch(self: *Interpreter, target: *value.Object, event: *value.Object) EvalError!void {
    var frame: OperandFrame(2) = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = Value.obj(target);
    frame.slot(1).* = Value.obj(event);
    var flags = eventFlags(event);
    flags.dispatching = true;
    try setEventFlags(self, event, flags);
    try set(self, event, "\x00Etg", Value.obj(target));
    const result = capturing: {
        invokeListeners(self, target, event, true) catch |err| break :capturing err;
        break :capturing invokeListeners(self, target, event, false);
    };
    flags = eventFlags(event);
    flags.dispatching = false;
    flags.stopped = false;
    flags.stopped_immediately = false;
    flags.in_passive_listener = false;
    try setEventFlags(self, event, flags);
    return result;
}

fn invokeListeners(self: *Interpreter, target: *value.Object, event: *value.Object, capture: bool) EvalError!void {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, target, "\x00etl");
    defer tmp.free(listeners);
    if (listeners.len == 0) return;
    const roots = try self.pushTempRootSlice(listeners);
    defer self.restoreTempRoots(roots);
    const event_type = event.getOwn("\x00Et").?;
    for (listeners) |entry| {
        const listener = entry.asObj();
        const flags = listenerFlags(listener);
        if (flags.removed or flags.capture != capture) continue;
        if (!try sameString(self, listener.getOwn("\x00Lt").?, event_type)) continue;
        if (eventFlags(event).stopped_immediately and !flags.resists_stop) continue;
        if (flags.once) try removeListener(self, listener);
        if (flags.passive) try setInPassiveListener(self, event, true);
        callListener(self, target, event, listener.getOwn("\x00Lc").?, flags.attribute) catch |err| {
            if (err != error.Throw or self.isTerminating()) return err;
            try self.reportUncaughtException(self.exception);
        };
        if (flags.passive) try setInPassiveListener(self, event, false);
    }
}

fn setInPassiveListener(self: *Interpreter, event: *value.Object, on: bool) EvalError!void {
    var flags = eventFlags(event);
    flags.in_passive_listener = on;
    try setEventFlags(self, event, flags);
}

fn callListener(self: *Interpreter, target: *value.Object, event: *value.Object, callback: Value, is_attribute: bool) EvalError!void {
    var frame: OperandFrame(3) = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = callback;
    var function = callback;
    var this = Value.obj(target);
    if (!callback.isCallable()) {
        if (is_attribute) return;
        function = try self.getProperty(callback, "handleEvent");
        frame.slot(1).* = function;
        this = callback;
        if (!function.isCallable()) return self.throwError("TypeError", "'handleEvent' property of event listener should be callable");
    }
    const result = try self.callValueWithThis(function, &.{Value.obj(event)}, this);
    if (webidl.isObject(result)) {
        // As Node does it: the rejection of an async listener is uncaught, on a later tick.
        frame.slot(1).* = result;
        const then = try self.getProperty(result, "then");
        if (then.isCallable()) {
            frame.slot(2).* = then;
            const scope = Scope.enter(self);
            defer scope.leave();
            const rejected = try gc_mod.allocObj(self.arena);
            _ = try scope.keep(Value.obj(rejected));
            rejected.* = .{ .native = listenerRejectedFn };
            try interp.installNativeProps(self.arena, self.root_shape, rejected, "", 1);
            _ = try self.callValueWithThis(then, &.{ Value.undef(), Value.obj(rejected) }, result);
        }
    }
    if (is_attribute and result.isBoolean() and !result.toBoolean()) try preventDefault(self, event);
}

fn listenerRejectedFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const scope = Scope.enter(self);
    defer scope.leave();
    const report = try gc_mod.allocObj(self.arena);
    _ = try scope.keep(Value.obj(report));
    report.* = .{ .native = reportRejectionFn };
    try interp.installNativeProps(self.arena, self.root_shape, report, "", 1);
    try promise.enqueueNextTick(self, Value.obj(report), &.{argument(args, 0)});
    return Value.undef();
}

fn reportRejectionFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try self.reportUncaughtException(argument(args, 0));
    return Value.undef();
}

// ---- AbortSignal ----

pub fn isAbortSignal(v: Value) bool {
    return v.isObject() and v.asObj().behavior.is_abort_signal;
}

fn nativeState(signal: *value.Object) ?*value.AbortSignalNativeState {
    if (signal.private_data_tag != .abort_signal) return null;
    return @ptrCast(@alignCast(signal.private_data orelse return null));
}

/// Whether anything in JavaScript would notice that `signal` aborts.
fn isObserved(self: *Interpreter, signal: *value.Object) EvalError!bool {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    for ([_][]const u8{ "\x00ASrm", "\x00ASdeps" }) |slot| {
        const items = try elements(tmp, signal, slot);
        defer tmp.free(items);
        if (items.len != 0) return true;
    }
    return hasAbortListener(self, signal);
}

fn hasAbortListener(self: *Interpreter, signal: *value.Object) EvalError!bool {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, signal, "\x00etl");
    defer tmp.free(listeners);
    for (listeners) |listener| if (try sameString(self, listener.asObj().getOwn("\x00Lt").?, Value.staticStr("abort"))) return true;
    return false;
}

/// An observed signal has to live as long as what can abort it: its sources, or its timer.
fn observationChanged(self: *Interpreter, signal: *value.Object) EvalError!void {
    const holder = signal.getOwn("\x00ASholder");
    const native = nativeState(signal);
    if (holder == null and native == null) return;
    const observed = try isObserved(self, signal);
    const embedder_observes = if (native) |state| state.run_abort_steps != null else false;
    if (holder) |weak| try set(self, weak.asObj(), "\x00AHkeep", if (observed or embedder_observes) Value.obj(signal) else Value.undef());
    if (native) |state| if (state.set_js_observed) |update| {
        if (!update(state, observed)) return error.OutOfMemory;
    };
}

pub fn makeAbortSignal(self: *Interpreter) EvalError!*value.Object {
    const scope = Scope.enter(self);
    defer scope.leave();
    const signal = try webidl.allocate(scope, "AbortSignal");
    signal.behavior.is_abort_signal = true;
    try set(self, signal, "\x00etl", Value.nul());
    try set(self, signal, "\x00ASaborted", Value.boolVal(false));
    try set(self, signal, "\x00ASreason", Value.undef());
    return signal;
}

pub fn abortSignalAborted(signal: *value.Object) bool {
    if (!signal.behavior.is_abort_signal) return false;
    return (signal.getOwn("\x00ASaborted") orelse return false).toBoolean();
}

pub fn abortSignalReason(signal: *value.Object) Value {
    if (!signal.behavior.is_abort_signal) return Value.undef();
    return signal.getOwn("\x00ASreason") orelse Value.undef();
}

fn markAborted(self: *Interpreter, signal: *value.Object, reason: Value) EvalError!void {
    try set(self, signal, "\x00ASreason", reason);
    try set(self, signal, "\x00ASaborted", Value.boolVal(true));
    if (signal.getOwn("\x00ASsrc") != null) try set(self, signal, "\x00ASsrc", Value.nul());
    if (nativeState(signal)) |native| if (native.cancel_timeout) |cancel| cancel(native);
}

fn runAbortSteps(self: *Interpreter, signal: *value.Object, reason: Value) EvalError!void {
    if (nativeState(signal)) |native| if (native.run_abort_steps) |run| run(native.owner, reason);
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, signal, "\x00ASrm");
    defer tmp.free(listeners);
    // An observer may run a script that removes the others.
    const roots = try self.pushTempRootSlice(listeners);
    defer self.restoreTempRoots(roots);
    for (listeners) |listener| try removeListener(self, listener.asObj());
    if (!try hasAbortListener(self, signal)) return;
    const scope = Scope.enter(self);
    defer scope.leave();
    const event = try makeEvent(scope, .Event, Value.staticStr("abort"), .{ .trusted = true });
    try dispatch(self, signal, event);
}

/// https://dom.spec.whatwg.org/#abortsignal-signal-abort
pub fn signalAbort(self: *Interpreter, signal: *value.Object, given: Value) EvalError!void {
    if (!signal.behavior.is_abort_signal or abortSignalAborted(signal)) return;
    const mark = try self.pushTempRoot(Value.obj(signal));
    defer self.restoreTempRoots(mark);
    const reason = if (given.isUndefined()) try self.makeDOMException("AbortError", "The operation was aborted.") else given;
    _ = try self.pushTempRoot(reason);
    try markAborted(self, signal, reason);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const holders = try elements(scratch.allocator(), signal, "\x00ASdeps");
    // Nothing else keeps the holders once the signal has let go of them.
    _ = try self.pushTempRootSlice(holders);
    if (holders.len != 0) try set(self, signal, "\x00ASdeps", Value.nul());
    var dependents: std.ArrayListUnmanaged(*value.Object) = .empty;
    for (holders) |holder| {
        const dependent = self.derefWeakHolder(holder) orelse continue;
        if (abortSignalAborted(dependent)) continue;
        _ = try self.pushTempRoot(Value.obj(dependent));
        try markAborted(self, dependent, reason);
        try dependents.append(scratch.allocator(), dependent);
    }
    try runAbortSteps(self, signal, reason);
    for (dependents.items) |dependent| try runAbortSteps(self, dependent, reason);
}

/// `dependent` aborts when `source` does.
fn addSource(self: *Interpreter, dependent: *value.Object, source: *value.Object) EvalError!void {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    if (source.getOwn("\x00ASsrc")) |sources| if (sources.isObject()) {
        const items = try sources.asObj().internalElementsSnapshot(tmp);
        defer tmp.free(items);
        for (items) |item| try addSource(self, dependent, item.asObj());
        return;
    };
    {
        const known = try elements(tmp, dependent, "\x00ASsrc");
        defer tmp.free(known);
        for (known) |item| if (item.asObj() == source) return;
    }
    try append(self, dependent, "\x00ASsrc", Value.obj(source));
    try dropDeadDependents(self, source);
    try append(self, source, "\x00ASdeps", dependent.getOwn("\x00ASholder").?);
    try observationChanged(self, source);
}

/// A long-lived source must not collect the holders of signals that are gone.
fn dropDeadDependents(self: *Interpreter, source: *value.Object) EvalError!void {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const holders = try elements(tmp, source, "\x00ASdeps");
    defer tmp.free(holders);
    if (holders.len < 32 or !std.math.isPowerOfTwo(holders.len)) return;
    const scope = Scope.enter(self);
    defer scope.leave();
    const live = (try scope.keep(try self.newArray())).asObj();
    for (holders) |holder| if (holder.asObj().weakRefTarget() != null) try live.appendElement(self.arena, holder);
    try set(self, source, "\x00ASdeps", Value.obj(live));
}

/// The signal of a Request: a fresh one that aborts when `source` does.
pub fn makeDependentAbortSignal(self: *Interpreter, source: ?*value.Object) EvalError!*value.Object {
    const parent = source orelse return makeAbortSignal(self);
    return dependentSignal(self, &.{Value.obj(parent)});
}

/// https://dom.spec.whatwg.org/#create-a-dependent-abort-signal
fn dependentSignal(self: *Interpreter, sources: []const Value) EvalError!*value.Object {
    const scope = Scope.enter(self);
    defer scope.leave();
    const signal = try makeAbortSignal(self);
    _ = try scope.keep(Value.obj(signal));
    for (sources) |source| if (abortSignalAborted(source.asObj())) {
        try signalAbort(self, signal, abortSignalReason(source.asObj()));
        return signal;
    };
    const holder = try self.makeWeakHolder(signal);
    try set(self, signal, "\x00ASholder", holder);
    try set(self, signal, "\x00ASsrc", try self.newArray());
    for (sources) |source| try addSource(self, signal, source.asObj());
    return signal;
}

fn abortSignalConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    return webidl.throwNodeError(self, "TypeError", "ERR_ILLEGAL_CONSTRUCTOR", "Illegal constructor");
}

fn abortSignalAbortFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const signal = try makeAbortSignal(self);
    try signalAbort(self, signal, argument(args, 0));
    return Value.obj(signal);
}

fn abortSignalTimeoutFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireArguments(self, args, 1);
    const milliseconds = try webidl.toEnforcedU64(self, args[0]);
    const schedule = self.abort_timeout_schedule orelse
        return self.throwError("NotSupportedError", "AbortSignal.timeout requires a host event loop");
    const scope = Scope.enter(self);
    defer scope.leave();
    const signal = try makeAbortSignal(self);
    _ = try scope.keep(Value.obj(signal));
    try schedule(self.abort_timeout_ctx, self, signal, milliseconds);
    return Value.obj(signal);
}

fn abortSignalAnyFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const given = argument(args, 0);
    if (webidl.isNullish(given))
        return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "signals can not be converted to sequence");
    if (!webidl.isObject(given) and !given.isString()) return webidl.throwTypeError(self);
    const method = try webidl.iteratorMethod(self, given);
    if (!method.isCallable()) return webidl.throwTypeError(self);
    var frame: OperandFrame(1) = .{};
    frame.enter(self);
    defer frame.leave(self);
    const Collect = struct {
        signals: *Value,
        count: usize = 0,

        fn add(collect: *@This(), machine: *Interpreter, signal: Value) EvalError!void {
            if (!isAbortSignal(signal)) {
                var scratch = machine.stringScratch();
                defer scratch.deinit();
                return webidl.throwNodeErrorFmt(machine, "TypeError", "ERR_INVALID_ARG_TYPE", "The \"signals[{d}]\" argument must be an instance of AbortSignal. Received {s}", .{ collect.count, try webidl.describe(machine, scratch.allocator(), signal) });
            }
            try collect.signals.asObj().appendElement(machine.arena, signal);
            collect.count += 1;
        }
    };
    frame.slot(0).* = try self.newArray();
    var collect: Collect = .{ .signals = frame.slot(0) };
    try webidl.iterate(self, given, method, &collect, Collect.add);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    return Value.obj(try dependentSignal(self, try frame.slot(0).asObj().internalElementsSnapshot(scratch.allocator())));
}

const AbortSignalAttribute = enum { aborted, reason, onabort };

fn abortSignalGetter(comptime attribute: AbortSignalAttribute) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!isAbortSignal(this)) return webidl.throwInvalidAttributeThis(self, "AbortSignal", @tagName(attribute), .getter);
            const signal = this.asObj();
            return switch (attribute) {
                .aborted => Value.boolVal(abortSignalAborted(signal)),
                .reason => abortSignalReason(signal),
                .onabort => if (try abortAttributeListener(self, signal)) |listener| listener.getOwn("\x00Lc").? else Value.nul(),
            };
        }
    }.call;
}

fn abortAttributeListener(self: *Interpreter, signal: *value.Object) EvalError!?*value.Object {
    const tmp = gc_mod.temporaryAllocator(self.arena);
    const listeners = try elements(tmp, signal, "\x00etl");
    defer tmp.free(listeners);
    for (listeners) |listener| if (listenerFlags(listener.asObj()).attribute) return listener.asObj();
    return null;
}

/// A handler keeps the place among the listeners that the first one got, until it is removed.
fn abortSignalOnabortSet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isAbortSignal(this)) return webidl.throwInvalidAttributeThis(self, "AbortSignal", "onabort", .setter);
    const signal = this.asObj();
    const handler = argument(args, 0);
    const existing = try abortAttributeListener(self, signal);
    if (!webidl.isObject(handler)) {
        if (existing) |listener| try removeListener(self, listener);
    } else if (existing) |listener| {
        try set(self, listener, "\x00Lc", handler);
    } else {
        try addListener(self, signal, Value.staticStr("abort"), handler, .{ .flags = .{ .attribute = true } });
    }
    return Value.undef();
}

fn throwIfAbortedFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isAbortSignal(this)) return webidl.throwInvalidThis(self, "AbortSignal", "throwIfAborted");
    if (!abortSignalAborted(this.asObj())) return Value.undef();
    self.exception = abortSignalReason(this.asObj());
    return error.Throw;
}

// ---- AbortController ----

fn controllerSignal(v: Value) ?*value.Object {
    if (!v.isObject()) return null;
    const signal = v.asObj().getOwn("\x00ACsig") orelse return null;
    return signal.asObj();
}

fn abortControllerConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "AbortController");
    const scope = Scope.enter(self);
    defer scope.leave();
    const controller = try webidl.allocate(scope, "AbortController");
    try set(self, controller, "\x00ACsig", try scope.keep(Value.obj(try makeAbortSignal(self))));
    return interp.forNewTarget(self, Value.obj(controller));
}

fn abortControllerSignalGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    return Value.obj(controllerSignal(this) orelse return webidl.throwInvalidAttributeThis(self, "AbortController", "signal", .getter));
}

fn abortControllerAbortFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const signal = controllerSignal(this) orelse return webidl.throwInvalidThis(self, "AbortController", "abort");
    try signalAbort(self, signal, argument(args, 0));
    return Value.undef();
}

// ---- Installation ----

pub fn install(env: *Environment, shape: *Shape, object_proto: *value.Object) EvalError!void {
    const Class = webidl.Class;
    const event = try Class.define(env, shape, object_proto, "Event", eventConstructor(.Event), .{ .length = 1 });
    inline for (comptime std.enums.values(EventAttribute)) |attribute| {
        const writable = attribute == .cancelBubble or attribute == .returnValue;
        try event.attribute(@tagName(attribute), eventGetter(attribute), if (writable) eventSetter(attribute) else null);
    }
    inline for (comptime std.enums.values(EventOperation)) |operation| try event.operation(@tagName(operation), 0, eventOperation(operation));
    try event.operation("initEvent", 1, initEventOperation(.Event));
    inline for (.{ "NONE", "CAPTURING_PHASE", "AT_TARGET", "BUBBLING_PHASE" }, 0..) |name, phase| try event.constant(name, phase);
    try event.tag("Event");
    try env.put("\x00web.isTrusted", Value.obj(try webidl.accessorFunction(env.arena, shape, "get isTrusted", "isTrusted", 0, eventIsTrustedGet)));

    const members = .{
        .CustomEvent = .{"detail"},
        .MessageEvent = .{ "origin", "lastEventId", "source", "data", "ports" },
        .CloseEvent = .{ "wasClean", "code", "reason" },
        .ErrorEvent = .{ "message", "filename", "lineno", "colno", "error" },
    };
    inline for (.{ Interface.CustomEvent, .MessageEvent, .CloseEvent, .ErrorEvent }) |interface| {
        const name = @tagName(interface);
        const class = try Class.define(env, shape, object_proto, name, eventConstructor(interface), .{ .length = 1, .base = event });
        inline for (@field(members, name)) |member| try class.attribute(member, slotGetter(interface, member), null);
        if (interface == .CustomEvent or interface == .MessageEvent) try class.operation("init" ++ name, 1, initEventOperation(interface));
        try class.tag(name);
    }

    const target = try Class.define(env, shape, object_proto, "EventTarget", eventTargetConstructorFn, .{});
    try target.operation("addEventListener", 2, listenerOperation(.addEventListener));
    try target.operation("removeEventListener", 2, listenerOperation(.removeEventListener));
    try target.operation("dispatchEvent", 1, dispatchEventFn);
    try target.tag("EventTarget");

    const signal = try Class.define(env, shape, object_proto, "AbortSignal", abortSignalConstructorFn, .{ .base = target });
    try signal.static("abort", 0, abortSignalAbortFn);
    try signal.static("timeout", 1, abortSignalTimeoutFn);
    try signal.static("any", 1, abortSignalAnyFn);
    try signal.attribute("aborted", abortSignalGetter(.aborted), null);
    try signal.attribute("reason", abortSignalGetter(.reason), null);
    try signal.attribute("onabort", abortSignalGetter(.onabort), abortSignalOnabortSet);
    try signal.operation("throwIfAborted", 0, throwIfAbortedFn);
    try signal.tag("AbortSignal");

    const controller = try Class.define(env, shape, object_proto, "AbortController", abortControllerConstructorFn, .{});
    try controller.attribute("signal", abortControllerSignalGet, null);
    try controller.operation("abort", 0, abortControllerAbortFn);
    try controller.tag("AbortController");
}

test "EventTarget calls its listeners in Bun's order, and stops when told to" {
    try webidl.expectScript(
        \\var target = new EventTarget(), log = [], same = () => log.push("same");
        \\target.addEventListener("x", () => log.push("bubble"));
        \\target.addEventListener("x", () => log.push("capture"), true);
        \\target.addEventListener("x", () => log.push("once"), { once: true });
        \\for (const capture of [false, false, true]) target.addEventListener("x", same, capture);
        \\target.dispatchEvent(new Event("x")); target.dispatchEvent(new Event("x")); out(log);
        \\log = [];
        \\target.addEventListener("y", e => { e.preventDefault(); log.push(e.defaultPrevented); }, { passive: true });
        \\target.addEventListener("y", e => { e.preventDefault(); log.push(e.defaultPrevented); e.stopImmediatePropagation(); });
        \\target.addEventListener("y", () => log.push("never"));
        \\out(target.dispatchEvent(new Event("y", { cancelable: true })), log);
        \\var controller = new AbortController(); log = [];
        \\target.addEventListener("z", () => log.push("signal"), { signal: controller.signal });
        \\target.dispatchEvent(new Event("z")); controller.abort(); target.dispatchEvent(new Event("z")); out(log);
        \\target.addEventListener("w", { handleEvent(e) { out(this !== target, e.eventPhase, e.currentTarget === target, e.composedPath().length); } });
        \\var w = new Event("w"); target.dispatchEvent(w); out(w.eventPhase, w.currentTarget, w.target === target, w.composedPath().length);
        \\out(String(target), target, thrown(() => target.dispatchEvent({})), thrown(() => target.addEventListener("a")));
    ,
        \\capture,same,bubble,once,same,capture,same,bubble,same
        \\false false,true
        \\signal
        \\true 2 true 1
        \\0 null true 0
        \\[object EventTarget] [object EventTarget] TypeError|ERR_INVALID_ARG_TYPE|Argument 1 ('event') to EventTarget.dispatchEvent must be an instance of Event TypeError|ERR_MISSING_ARGS|Not enough arguments
    );
}

test "events have the shape and errors of Bun's" {
    try webidl.expectScript(
        \\var isTrusted = Object.getOwnPropertyDescriptor(new Event("x"), "isTrusted");
        \\out(typeof isTrusted.get, isTrusted.enumerable, isTrusted.configurable, new Event("x").isTrusted, Object.keys(new Event("x")));
        \\out(Event.NONE, Event.CAPTURING_PHASE, Event.prototype.AT_TARGET, Event.BUBBLING_PHASE, String(new Event("x")), new CustomEvent("c", { detail: 5 }).detail);
        \\out(thrown(() => new Event()), thrown(() => Event("x")), thrown(() => new Event("x", 1)), thrown(() => Event.prototype.type));
        \\var message = new MessageEvent("m", { data: { a: 1 }, origin: "o", lastEventId: "5" });
        \\out(message.data.a, message.origin, message.lastEventId, message.source, message.ports.length);
        \\var close = new CloseEvent("c", { code: 65537, reason: "r", wasClean: 1 }), error = new ErrorEvent("e", { message: "m", lineno: 3, error: 9 });
        \\out(close.code, close.reason, close.wasClean, error.message, error.filename, error.lineno, error.colno, error.error);
        \\out(typeof ProgressEvent, Object.getOwnPropertyDescriptor(Event.prototype, "type").get.name, String(Event.prototype.preventDefault));
    ,
        \\function true false false isTrusted
        \\0 1 2 3 [object Event] 5
        \\TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError|ERR_ILLEGAL_CONSTRUCTOR|Use `new Event(...)` instead of `Event(...)` TypeError|ERR_INVALID_ARG_TYPE|The "options" argument must be of type object. Received type number (1) TypeError||The Event.type getter can only be used on instances of Event
        \\1 o 5 null 0
        \\1 r true m  3 0 9
        \\undefined get type function preventDefault() { [native code] }
    );
}

test "AbortSignal follows its sources and runs onabort in its place" {
    try webidl.expectScript(
        \\var log = [], controller = new AbortController(), signal = controller.signal;
        \\signal.addEventListener("abort", () => log.push("first"));
        \\signal.onabort = function (e) { log.push("handler" + (this === signal) + e.type + e.isTrusted); };
        \\signal.addEventListener("abort", () => log.push("last"));
        \\signal.onabort = () => log.push("replaced");
        \\var any = AbortSignal.any([new AbortController().signal, signal]);
        \\any.onabort = () => log.push("any");
        \\controller.abort("why"); controller.abort("again"); out(log, signal.reason, any.aborted, any.reason);
        \\out(thrown(() => signal.throwIfAborted()), AbortSignal.abort().reason.name, AbortSignal.any([]).aborted, AbortSignal.timeout(1e6).aborted);
        \\out(thrown(() => new AbortSignal()), thrown(() => AbortSignal.any()), thrown(() => AbortSignal.timeout(-1)), thrown(() => AbortSignal.any([1])));
        \\out(signal, controller, Object.keys(AbortController.prototype));
    ,
        \\first,replaced,last,any why true why
        \\|| AbortError false false
        \\TypeError|ERR_ILLEGAL_CONSTRUCTOR|Illegal constructor TypeError|ERR_INVALID_ARG_TYPE|signals can not be converted to sequence TypeError||Value -1 is outside the range [0, 9007199254740991] TypeError|ERR_INVALID_ARG_TYPE|The "signals[0]" argument must be an instance of AbortSignal. Received type number (1)
        \\[object AbortSignal] [object AbortController] signal,abort
    );
}
