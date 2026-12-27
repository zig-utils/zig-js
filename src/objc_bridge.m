#import <JavaScriptCore/JavaScriptCore.h>
#import <objc/runtime.h>
#import <zig-js/Extensions.h>
#include <stdlib.h>
#include <string.h>

#include "objc_abi_dispatch.h"

extern uint64_t ZJSValueObjectIdentity(JSContextRef ctx, JSValueRef value);

#if defined(ZIG_JS_OWNED_OBJC)
// The implementation uses the engine's existing checkpoint. Keep the private
// ABI declaration here rather than exposing it to owned Swift/ObjC embedders.
extern uint8_t JSC__JSGlobalObject__drainMicrotasks(JSContextRef context);
void ZJSContextRunMicrotasks(JSContext *context)
{
    (void)JSC__JSGlobalObject__drainMicrotasks(context.JSGlobalContextRef);
}
#endif

#if defined(ZJS_OBJC_BRIDGE_FAULT_INJECTION)
static NSInteger ZJSBridgeFailureCountdown = -1;

JS_EXPORT void ZJSObjectiveCBridgeSetFailureCountdown(NSInteger countdown)
{
    ZJSBridgeFailureCountdown = countdown;
}

static BOOL ZJSBridgeShouldFail(void)
{
    if (ZJSBridgeFailureCountdown < 0)
        return NO;
    if (ZJSBridgeFailureCountdown == 0) {
        ZJSBridgeFailureCountdown = -1;
        return YES;
    }
    --ZJSBridgeFailureCountdown;
    return NO;
}
#else
static BOOL ZJSBridgeShouldFail(void) { return NO; }
#endif

static void *ZJSBridgeMalloc(size_t size)
{
    return ZJSBridgeShouldFail() ? NULL : malloc(size);
}

static void *ZJSBridgeCalloc(size_t count, size_t size)
{
    return ZJSBridgeShouldFail() ? NULL : calloc(count, size);
}

JS_EXPORT NSString *const JSPropertyDescriptorWritableKey = @"writable";
JS_EXPORT NSString *const JSPropertyDescriptorEnumerableKey = @"enumerable";
JS_EXPORT NSString *const JSPropertyDescriptorConfigurableKey = @"configurable";
JS_EXPORT NSString *const JSPropertyDescriptorValueKey = @"value";
JS_EXPORT NSString *const JSPropertyDescriptorGetKey = @"get";
JS_EXPORT NSString *const JSPropertyDescriptorSetKey = @"set";

static NSMapTable<NSValue *, JSVirtualMachine *> *ZJSVirtualMachines(void);
static NSMapTable<NSValue *, JSContext *> *ZJSContexts(void);
static NSValue *ZJSPointerKey(const void *pointer);

@interface ZJSVirtualMachineState : NSObject
@property (nonatomic) JSContextGroupRef group;
@end

@implementation ZJSVirtualMachineState
- (void)dealloc
{
    if (_group) {
        // Prune dead strong NSValue key on dealloc (#381).
        @synchronized([JSVirtualMachine class]) {
            NSValue *key = ZJSPointerKey(_group);
            if ([ZJSVirtualMachines() objectForKey:key] == nil)
                [ZJSVirtualMachines() removeObjectForKey:key];
        }
        JSContextGroupRelease(_group);
    }
}
@end

@interface ZJSContextState : NSObject
@property (nonatomic) JSGlobalContextRef context;
@property (nonatomic, strong) JSVirtualMachine *virtualMachine;
@property (nonatomic) JSValueRef exceptionRef;
@property (nonatomic) JSObjectRef intrinsicsRef;
@property (nonatomic, copy) void (^exceptionHandler)(JSContext *, JSValue *);
@property (nonatomic, strong) NSMapTable<NSValue *, JSValue *> *values;
@property (nonatomic, strong) NSMapTable<NSNumber *, JSValue *> *objectsByIdentity;
@property (nonatomic, strong) NSMapTable<id, JSValue *> *objectiveCValues;
- (void)setExceptionValue:(JSValue *)exception;
@end

static ZJSContextState *ZJSCtxState(JSContext *context);

@implementation ZJSContextState
- (void)setExceptionValue:(JSValue *)exception
{
    JSValueRef newRef = exception ? exception.JSValueRef : NULL;
    if (newRef == _exceptionRef)
        return;
    if (newRef && _context) {
        if (!ZJSValueProtect(_context, newRef)) {
            // Do not retain a stale previous exception when protecting the new
            // exception fails (#312).
            if (_exceptionRef) {
                ZJSValueUnprotect(_context, _exceptionRef);
                _exceptionRef = NULL;
            }
            return;
        }
    }
    if (_exceptionRef && _context)
        ZJSValueUnprotect(_context, _exceptionRef);
    _exceptionRef = newRef;
}

static JSValueRef ZJSAutoreleasedValueRef(JSValue *value)
{
    if (!value)
        return NULL;
    // Pin the JSValue wrapper into the enclosing autorelease pool so ARC does
    // not run ZJSValueState.dealloc -> ZJSValueUnprotect before c_api.zig reads
    // the returned JSValueRef or *exception (#307).
    CFTypeRef retained = CFBridgingRetain(value);
    if (retained)
        CFAutorelease(retained);
    return value.JSValueRef;
}

- (void)dealloc
{
    if (_context) {
        // Prune dead strong NSValue key on dealloc (#381).
        @synchronized([JSContext class]) {
            NSValue *key = ZJSPointerKey(_context);
            if ([ZJSContexts() objectForKey:key] == nil)
                [ZJSContexts() removeObjectForKey:key];
        }
        if (_intrinsicsRef) {
            ZJSValueUnprotect(_context, _intrinsicsRef);
            _intrinsicsRef = NULL;
        }
        if (_exceptionRef) {
            ZJSValueUnprotect(_context, _exceptionRef);
            _exceptionRef = NULL;
        }
        JSGlobalContextRelease(_context);
    }
}
@end

@interface ZJSValueState : NSObject
@property (nonatomic) JSValueRef value;
@property (nonatomic, strong) JSContext *context;
@property (nonatomic, strong) NSNumber *identityKey;
@property (nonatomic, strong) NSMutableArray<NSValue *> *aliasKeys;
@end

@interface ZJSManagedValueState : NSObject
@property (nonatomic, strong) JSValue *weakReference;
@property (nonatomic, strong) JSValue *primitiveValue;
@property (nonatomic, strong) NSHashTable *owners;
@property (nonatomic) uint64_t collectionEpoch;
@property (nonatomic) BOOL cleared;
@end

@implementation ZJSManagedValueState
@end

@interface ZJSHostObjectRecord : NSObject
@property (nonatomic, strong) id object;
@end

@implementation ZJSHostObjectRecord
@end

@interface ZJSHostMethodRecord : ZJSHostObjectRecord
@property (nonatomic) SEL selector;
@end

@implementation ZJSHostMethodRecord
@end

@implementation ZJSValueState
- (void)dealloc
{
    JSContext *context = _context;
    if (context) {
        ZJSContextState *ctxState = ZJSCtxState(context);
        if (ctxState) {
            @synchronized(ctxState) {
                if (_value) {
                    NSValue *primaryKey = ZJSPointerKey(_value);
                    if ([ctxState.values objectForKey:primaryKey] == nil)
                        [ctxState.values removeObjectForKey:primaryKey];
                }
                for (NSValue *aliasKey in _aliasKeys) {
                    if ([ctxState.values objectForKey:aliasKey] == nil)
                        [ctxState.values removeObjectForKey:aliasKey];
                }
                if (_identityKey && [ctxState.objectsByIdentity objectForKey:_identityKey] == nil)
                    [ctxState.objectsByIdentity removeObjectForKey:_identityKey];
            }
        }
        if (_value)
            ZJSValueUnprotect(context.JSGlobalContextRef, _value);
    }
}
@end

@interface ZJSObjectConversionState : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id> *byIdentity;
@property (nonatomic, strong) NSMapTable<NSValue *, id> *byRef;
- (id)objectForValue:(JSValue *)value;
- (void)recordValue:(JSValue *)value object:(id)object;
@end

@implementation ZJSObjectConversionState

- (instancetype)init
{
    self = [super init];
    if (self) {
        _byIdentity = [NSMutableDictionary dictionary];
        _byRef = [NSMapTable strongToStrongObjectsMapTable];
    }
    return self;
}

- (id)objectForValue:(JSValue *)value
{
    JSValueRef ref = value.JSValueRef;
    JSGlobalContextRef ctx = value.context.JSGlobalContextRef;
    // O(1) lookup by moving-GC-stable object identity avoids O(N^2) scan (#378).
    uint64_t identity = ZJSValueObjectIdentity(ctx, ref);
    if (identity != 0)
        return _byIdentity[@(identity)];
    return [_byRef objectForKey:[NSValue valueWithPointer:ref]];
}

- (void)recordValue:(JSValue *)value object:(id)object
{
    JSValueRef ref = value.JSValueRef;
    JSGlobalContextRef ctx = value.context.JSGlobalContextRef;
    uint64_t identity = ZJSValueObjectIdentity(ctx, ref);
    if (identity != 0)
        _byIdentity[@(identity)] = object;
    [_byRef setObject:object forKey:[NSValue valueWithPointer:ref]];
}

@end

@interface ZJSCallbackState : NSObject
@property (nonatomic, strong) JSContext *context;
@property (nonatomic, strong) JSValue *callee;
@property (nonatomic, strong) JSValue *thisValue;
@property (nonatomic, strong) NSArray<JSValue *> *arguments;
@end

@implementation ZJSCallbackState
@end

static NSString *const ZJSCallbackStateThreadKey = @"org.zig-utils.zig-js.callback-state";

static ZJSCallbackState *ZJSCurrentCallbackState(void)
{
    return NSThread.currentThread.threadDictionary[ZJSCallbackStateThreadKey];
}

static const void *ZJSVirtualMachineStateKey = &ZJSVirtualMachineStateKey;
static const void *ZJSContextStateKey = &ZJSContextStateKey;
static const void *ZJSValueStateKey = &ZJSValueStateKey;
static const void *ZJSManagedValueStateKey = &ZJSManagedValueStateKey;
static const void *ZJSManagedOwnerRelationsKey = &ZJSManagedOwnerRelationsKey;

static ZJSVirtualMachineState *ZJSVMState(JSVirtualMachine *virtualMachine)
{
    return objc_getAssociatedObject(virtualMachine, ZJSVirtualMachineStateKey);
}

static ZJSContextState *ZJSCtxState(JSContext *context)
{
    return objc_getAssociatedObject(context, ZJSContextStateKey);
}

static ZJSValueState *ZJSValState(JSValue *value)
{
    return objc_getAssociatedObject(value, ZJSValueStateKey);
}

static ZJSManagedValueState *ZJSManagedState(JSManagedValue *value)
{
    return objc_getAssociatedObject(value, ZJSManagedValueStateKey);
}

static NSValue *ZJSObjectiveCIdentityKey(id object);
static NSValue *ZJSPointerKey(const void *pointer);
static JSStringRef ZJSStringCreate(NSString *string);
static NSString *ZJSStringCopy(JSStringRef string);
static JSClassRef ZJSBlockObjectClass(void);
static JSClassRef ZJSClassObjectClass(void);
static bool ZJSExportHasProperty(JSContextRef context, JSObjectRef object,
                                 JSStringRef propertyName);
static JSValueRef ZJSExportGetProperty(JSContextRef context, JSObjectRef object,
                                       JSStringRef propertyName,
                                       JSValueRef *exception);
static bool ZJSExportSetProperty(JSContextRef context, JSObjectRef object,
                                 JSStringRef propertyName, JSValueRef value,
                                 JSValueRef *exception);
static void ZJSExportGetPropertyNames(JSContextRef context, JSObjectRef object,
                                      JSPropertyNameAccumulatorRef names);

static void ZJSOpaqueObjectFinalize(JSObjectRef object)
{
    void *privateData = JSObjectGetPrivate(object);
    if (!privateData)
        return;
    JSObjectSetPrivate(object, NULL);
    CFBridgingRelease(privateData);
}

static JSClassRef ZJSOpaqueObjectClass(void)
{
    static JSClassRef jsClass;
    @synchronized([ZJSHostObjectRecord class]) {
        if (!jsClass) {
            JSClassDefinition definition = kJSClassDefinitionEmpty;
            definition.className = "ZJSObjectiveCObject";
            definition.finalize = ZJSOpaqueObjectFinalize;
            definition.hasProperty = ZJSExportHasProperty;
            definition.getProperty = ZJSExportGetProperty;
            definition.setProperty = ZJSExportSetProperty;
            definition.getPropertyNames = ZJSExportGetPropertyNames;
            jsClass = JSClassCreate(&definition);
        }
    }
    return jsClass;
}

static ZJSHostObjectRecord *ZJSHostRecord(JSValue *value)
{
    if (!value.isObject)
        return nil;
    BOOL isHostObject = JSValueIsObjectOfClass(value.context.JSGlobalContextRef,
                                               value.JSValueRef, ZJSOpaqueObjectClass()) ||
        JSValueIsObjectOfClass(value.context.JSGlobalContextRef,
                               value.JSValueRef, ZJSBlockObjectClass()) ||
        JSValueIsObjectOfClass(value.context.JSGlobalContextRef,
                               value.JSValueRef, ZJSClassObjectClass());
    if (!isHostObject)
        return nil;
    JSObjectRef object = JSValueToObject(value.context.JSGlobalContextRef,
                                         value.JSValueRef, NULL);
    return (__bridge ZJSHostObjectRecord *)JSObjectGetPrivate(object);
}

enum {
    ZJSBlockHasCopyDispose = 1 << 25,
    ZJSBlockHasSignature = 1 << 30,
};

typedef struct {
    void *isa;
    int flags;
    int reserved;
    void (*invoke)(void *, ...);
    void *descriptor;
} ZJSBlockLiteral;

static const char *ZJSSkipTypeQualifiers(const char *type)
{
    // Include `_Atomic` ('A') alongside standard ObjC qualifiers (#383).
    while (*type && strchr("rnNoORVA", *type))
        ++type;
    return type;
}

static BOOL ZJSSkipQuotedFieldName(const char **cursor, const char *end)
{
    const char *p = *cursor;
    if (p >= end || *p != '"')
        return YES;
    ++p;
    while (p < end && *p != '"')
        ++p;
    if (p >= end)
        return NO;
    *cursor = p + 1;
    return YES;
}

static BOOL ZJSSkipBalancedBraces(const char **cursor, const char *end)
{
    const char *p = *cursor;
    if (p >= end || *p != '{')
        return NO;
    int depth = 0;
    while (p < end) {
        if (*p == '"') {
            if (!ZJSSkipQuotedFieldName(&p, end))
                return NO;
            continue;
        }
        if (*p == '{')
            ++depth;
        else if (*p == '}') {
            --depth;
            if (depth == 0) {
                *cursor = p + 1;
                return YES;
            }
        }
        ++p;
    }
    return NO;
}

static BOOL ZJSMatchTwoFieldStruct(const char *body, const char *end, char f0, char f1)
{
    const char *p = body;
    if (!ZJSSkipQuotedFieldName(&p, end))
        return NO;
    p = ZJSSkipTypeQualifiers(p);
    if (p >= end || *p != f0)
        return NO;
    ++p;
    if (!ZJSSkipQuotedFieldName(&p, end))
        return NO;
    p = ZJSSkipTypeQualifiers(p);
    if (p >= end || *p != f1)
        return NO;
    ++p;
    return p == end;
}

/// Normalize Objective-C struct type encodings (with or without field names or
/// leading underscores) consistently with `objc_abi_dispatch.zig` (#331).
static BOOL ZJSClassifyStructKindSpan(const char *start, const char *end, ZJSNativeKind *kind)
{
    if (end - start < 4 || *start != '{' || *(end - 1) != '}')
        return NO;
    const char *inner = start + 1;
    const char *innerEnd = end - 1;
    const char *eq = memchr(inner, '=', (size_t)(innerEnd - inner));
    if (!eq)
        return NO;
    size_t nameLen = (size_t)(eq - inner);
    const char *body = eq + 1;
    if ((nameLen == 7 && !memcmp(inner, "CGPoint", 7)) ||
        (nameLen == 8 && !memcmp(inner, "_CGPoint", 8))) {
        if (ZJSMatchTwoFieldStruct(body, innerEnd, 'd', 'd')) {
            *kind = ZJSNativePoint;
            return YES;
        }
        return NO;
    }
    if ((nameLen == 6 && !memcmp(inner, "CGSize", 6)) ||
        (nameLen == 7 && !memcmp(inner, "_CGSize", 7))) {
        if (ZJSMatchTwoFieldStruct(body, innerEnd, 'd', 'd')) {
            *kind = ZJSNativeSize;
            return YES;
        }
        return NO;
    }
    if ((nameLen == 7 && !memcmp(inner, "NSRange", 7)) ||
        (nameLen == 8 && !memcmp(inner, "_NSRange", 8))) {
        if (ZJSMatchTwoFieldStruct(body, innerEnd, 'Q', 'Q')) {
            *kind = ZJSNativeRange;
            return YES;
        }
        return NO;
    }
    if ((nameLen == 6 && !memcmp(inner, "CGRect", 6)) ||
        (nameLen == 7 && !memcmp(inner, "_CGRect", 7))) {
        const char *p = body;
        if (!ZJSSkipQuotedFieldName(&p, innerEnd))
            return NO;
        const char *s0 = p;
        if (!ZJSSkipBalancedBraces(&p, innerEnd))
            return NO;
        ZJSNativeKind k0 = ZJSNativeVoid;
        if (!ZJSClassifyStructKindSpan(s0, p, &k0) || k0 != ZJSNativePoint)
            return NO;
        if (!ZJSSkipQuotedFieldName(&p, innerEnd))
            return NO;
        const char *s1 = p;
        if (!ZJSSkipBalancedBraces(&p, innerEnd))
            return NO;
        ZJSNativeKind k1 = ZJSNativeVoid;
        if (!ZJSClassifyStructKindSpan(s1, p, &k1) || k1 != ZJSNativeSize)
            return NO;
        if (p != innerEnd)
            return NO;
        *kind = ZJSNativeRect;
        return YES;
    }
    return NO;
}

static BOOL ZJSClassifyStructKind(const char *type, ZJSNativeKind *kind)
{
    if (!type || *type != '{')
        return NO;
    return ZJSClassifyStructKindSpan(type, type + strlen(type), kind);
}

static BOOL ZJSNativeKindForType(const char *rawType, ZJSNativeKind *kind)
{
    const char *type = ZJSSkipTypeQualifiers(rawType);
    switch (*type) {
    case 'v': *kind = ZJSNativeVoid; return YES;
    case 'c': *kind = ZJSNativeSInt8; return YES;
    case 'C': *kind = ZJSNativeUInt8; return YES;
    case 's': *kind = ZJSNativeSInt16; return YES;
    case 'S': *kind = ZJSNativeUInt16; return YES;
    case 'i': *kind = ZJSNativeSInt32; return YES;
    case 'I': *kind = ZJSNativeUInt32; return YES;
    case 'l': *kind = ZJSNativeSInt32; return YES;
    case 'L': *kind = ZJSNativeUInt32; return YES;
    case 'q': *kind = ZJSNativeSInt64; return YES;
    case 'Q': *kind = ZJSNativeUInt64; return YES;
    case 'f': *kind = ZJSNativeFloat; return YES;
    case 'd': *kind = ZJSNativeDouble; return YES;
    case 'B': *kind = ZJSNativeUInt8; return YES;
    case '@':
    case '#':
    case ':':
    case '^':
    case '*': *kind = ZJSNativePointer; return YES;
    case '{':
        return ZJSClassifyStructKind(type, kind);
    default: return NO;
    }
}

static const char *ZJSBlockSignature(id block)
{
    if (!block)
        return NULL;
    ZJSBlockLiteral *literal = (__bridge ZJSBlockLiteral *)block;
    if (!(literal->flags & ZJSBlockHasSignature))
        return NULL;
    uint8_t *cursor = literal->descriptor;
    cursor += sizeof(uintptr_t) * 2;
    if (literal->flags & ZJSBlockHasCopyDispose)
        cursor += sizeof(void *) * 2;
    return *(const char **)cursor;
}

static void ZJSPrepareFFIArgument(JSValue *value, const char *rawType,
                                  ZJSNativeStorage *storage,
                                  NSMutableArray *retainedObjects)
{
    const char *type = ZJSSkipTypeQualifiers(rawType);
    switch (*type) {
    case 'c': storage->sint8 = (int8_t)value.toInt32; return;
    case 'C': storage->uint8 = (uint8_t)value.toUInt32; return;
    case 's': storage->sint16 = (int16_t)value.toInt32; return;
    case 'S': storage->uint16 = (uint16_t)value.toUInt32; return;
    case 'i':
    case 'l': storage->sint32 = value.toInt32; return;
    case 'I':
    case 'L': storage->uint32 = value.toUInt32; return;
    case 'q': storage->sint64 = value.toInt64; return;
    case 'Q': storage->uint64 = value.toUInt64; return;
    case 'f': storage->float32 = (float)value.toDouble; return;
    case 'd': storage->float64 = value.toDouble; return;
    case 'B': storage->uint8 = value.toBool; return;
    case '@':
    case '#': {
        id object = value.toObject;
        if (object)
            [retainedObjects addObject:object];
        storage->pointer = (__bridge void *)object;
        return;
    }
    case ':': {
        NSString *selectorName = value.toString;
        storage->pointer = NSSelectorFromString(selectorName);
        return;
    }
    case '^':
        // Refuse raw pointer forgery from JS; only null/undefined map to NULL (#313).
        if (value && !value.isNull && !value.isUndefined)
            [NSException raise:NSInvalidArgumentException
                        format:@"Cannot marshal non-null JavaScript value to raw pointer argument"];
        storage->pointer = NULL;
        return;
    case '*': {
        NSString *string = value.toString;
        if (string)
            [retainedObjects addObject:string];
        storage->pointer = (void *)string.UTF8String;
        return;
    }
    case '{': {
        ZJSNativeKind structKind = ZJSNativeVoid;
        if (ZJSClassifyStructKind(type, &structKind)) {
            switch (structKind) {
            case ZJSNativePoint: storage->point = value.toPoint; return;
            case ZJSNativeSize: storage->size = value.toSize; return;
            case ZJSNativeRect: storage->rect = value.toRect; return;
            case ZJSNativeRange: storage->range = value.toRange; return;
            default: break;
            }
        }
        break;
    }
    }
    [NSException raise:NSInvalidArgumentException
                format:@"Unsupported Objective-C block argument encoding %s", rawType];
}

static BOOL ZJSSelectorHasFamilyPrefix(const char *name, const char *prefix)
{
    while (*name == '_')
        ++name;
    size_t len = strlen(prefix);
    if (strncmp(name, prefix, len) != 0)
        return NO;
    char next = name[len];
    return next == '\0' || !(next >= 'a' && next <= 'z');
}

static BOOL ZJSSelectorConsumesSelf(SEL selector)
{
    const char *name = selector ? sel_getName(selector) : NULL;
    return name && ZJSSelectorHasFamilyPrefix(name, "init");
}

static BOOL ZJSSelectorReturnsRetained(SEL selector)
{
    const char *name = selector ? sel_getName(selector) : NULL;
    if (!name)
        return NO;
    return ZJSSelectorHasFamilyPrefix(name, "init") ||
           ZJSSelectorHasFamilyPrefix(name, "new") ||
           ZJSSelectorHasFamilyPrefix(name, "alloc") ||
           ZJSSelectorHasFamilyPrefix(name, "copy") ||
           ZJSSelectorHasFamilyPrefix(name, "mutableCopy");
}

static JSValue *ZJSValueFromFFIReturnWithOwnership(JSContext *context, const char *rawType,
                                                   const ZJSNativeStorage *storage,
                                                   BOOL returnsRetained)
{
    const char *type = ZJSSkipTypeQualifiers(rawType);
    switch (*type) {
    case 'v': return [JSValue valueWithUndefinedInContext:context];
    case 'c': return [JSValue valueWithInt32:storage->sint8 inContext:context];
    case 'C': return [JSValue valueWithUInt32:storage->uint8 inContext:context];
    case 's': return [JSValue valueWithInt32:storage->sint16 inContext:context];
    case 'S': return [JSValue valueWithUInt32:storage->uint16 inContext:context];
    case 'i':
    case 'l': return [JSValue valueWithInt32:storage->sint32 inContext:context];
    case 'I':
    case 'L': return [JSValue valueWithUInt32:storage->uint32 inContext:context];
    case 'q': return [JSValue valueWithDouble:(double)storage->sint64 inContext:context];
    case 'Q': return [JSValue valueWithDouble:(double)storage->uint64 inContext:context];
    case 'f': return [JSValue valueWithDouble:storage->float32 inContext:context];
    case 'd': return [JSValue valueWithDouble:storage->float64 inContext:context];
    case 'B': return [JSValue valueWithBool:storage->uint8 inContext:context];
    case '@':
    case '#': {
        id object = returnsRetained
            ? CFBridgingRelease(storage->pointer)
            : (__bridge id)storage->pointer;
        return [JSValue valueWithObject:object inContext:context];
    }
    case ':': return [JSValue valueWithObject:NSStringFromSelector((SEL)storage->pointer)
                                     inContext:context];
    case '^': return [JSValue valueWithDouble:(double)(uintptr_t)storage->pointer
                                     inContext:context];
    case '*': return [JSValue valueWithObject:storage->pointer
                         ? [NSString stringWithUTF8String:storage->pointer]
                         : nil
                                     inContext:context];
    case '{': {
        ZJSNativeKind structKind = ZJSNativeVoid;
        if (ZJSClassifyStructKind(type, &structKind)) {
            switch (structKind) {
            case ZJSNativePoint: return [JSValue valueWithPoint:storage->point inContext:context];
            case ZJSNativeSize: return [JSValue valueWithSize:storage->size inContext:context];
            case ZJSNativeRect: return [JSValue valueWithRect:storage->rect inContext:context];
            case ZJSNativeRange: return [JSValue valueWithRange:storage->range inContext:context];
            default: break;
            }
        }
        break;
    }
    }
    [NSException raise:NSInvalidArgumentException
                format:@"Unsupported Objective-C block return encoding %s", rawType];
    return nil;
}

static JSValue *ZJSValueFromFFIReturn(JSContext *context, const char *rawType,
                                      const ZJSNativeStorage *storage)
{
    return ZJSValueFromFFIReturnWithOwnership(context, rawType, storage, NO);
}

static void ZJSPrepareFFIArgumentByPlan(JSValue *value, ZJSNativeKind kind, uint8_t typeChar,
                                        ZJSNativeStorage *storage,
                                        NSMutableArray *retainedObjects)
{
    switch (typeChar) {
    case 'c': storage->sint8 = (int8_t)value.toInt32; return;
    case 'C': storage->uint8 = (uint8_t)value.toUInt32; return;
    case 's': storage->sint16 = (int16_t)value.toInt32; return;
    case 'S': storage->uint16 = (uint16_t)value.toUInt32; return;
    case 'i':
    case 'l': storage->sint32 = value.toInt32; return;
    case 'I':
    case 'L': storage->uint32 = value.toUInt32; return;
    case 'q': storage->sint64 = value.toInt64; return;
    case 'Q': storage->uint64 = value.toUInt64; return;
    case 'f': storage->float32 = (float)value.toDouble; return;
    case 'd': storage->float64 = value.toDouble; return;
    case 'B': storage->uint8 = value.toBool; return;
    case '@':
    case '#': {
        id object = value.toObject;
        if (object)
            [retainedObjects addObject:object];
        storage->pointer = (__bridge void *)object;
        return;
    }
    case ':': {
        NSString *selectorName = value.toString;
        storage->pointer = NSSelectorFromString(selectorName);
        return;
    }
    case '^':
        // Refuse raw pointer forgery from JS; only null/undefined map to NULL (#313).
        if (value && !value.isNull && !value.isUndefined)
            [NSException raise:NSInvalidArgumentException
                        format:@"Cannot marshal non-null JavaScript value to raw pointer argument"];
        storage->pointer = NULL;
        return;
    case '*': {
        NSString *string = value.toString;
        if (string)
            [retainedObjects addObject:string];
        storage->pointer = (void *)string.UTF8String;
        return;
    }
    case '{':
        switch (kind) {
        case ZJSNativePoint: storage->point = value.toPoint; return;
        case ZJSNativeSize: storage->size = value.toSize; return;
        case ZJSNativeRect: storage->rect = value.toRect; return;
        case ZJSNativeRange: storage->range = value.toRange; return;
        default: break;
        }
        break;
    }
    [NSException raise:NSInvalidArgumentException
                format:@"Unsupported Objective-C block argument encoding %c", typeChar];
}

static JSValue *ZJSValueFromFFIReturnByPlan(JSContext *context, ZJSNativeKind kind, uint8_t typeChar,
                                            const ZJSNativeStorage *storage)
{
    switch (typeChar) {
    case 'v': return [JSValue valueWithUndefinedInContext:context];
    case 'c': return [JSValue valueWithInt32:storage->sint8 inContext:context];
    case 'C': return [JSValue valueWithUInt32:storage->uint8 inContext:context];
    case 's': return [JSValue valueWithInt32:storage->sint16 inContext:context];
    case 'S': return [JSValue valueWithUInt32:storage->uint16 inContext:context];
    case 'i':
    case 'l': return [JSValue valueWithInt32:storage->sint32 inContext:context];
    case 'I':
    case 'L': return [JSValue valueWithUInt32:storage->uint32 inContext:context];
    case 'q': return [JSValue valueWithDouble:(double)storage->sint64 inContext:context];
    case 'Q': return [JSValue valueWithDouble:(double)storage->uint64 inContext:context];
    case 'f': return [JSValue valueWithDouble:storage->float32 inContext:context];
    case 'd': return [JSValue valueWithDouble:storage->float64 inContext:context];
    case 'B': return [JSValue valueWithBool:storage->uint8 inContext:context];
    case '@':
    case '#': return [JSValue valueWithObject:(__bridge id)storage->pointer inContext:context];
    case ':': return [JSValue valueWithObject:NSStringFromSelector((SEL)storage->pointer)
                                     inContext:context];
    case '^': return [JSValue valueWithDouble:(double)(uintptr_t)storage->pointer
                                     inContext:context];
    case '*': return [JSValue valueWithObject:storage->pointer
                         ? [NSString stringWithUTF8String:storage->pointer]
                         : nil
                                     inContext:context];
    case '{':
        switch (kind) {
        case ZJSNativePoint: return [JSValue valueWithPoint:storage->point inContext:context];
        case ZJSNativeSize: return [JSValue valueWithSize:storage->size inContext:context];
        case ZJSNativeRect: return [JSValue valueWithRect:storage->rect inContext:context];
        case ZJSNativeRange: return [JSValue valueWithRange:storage->range inContext:context];
        default: break;
        }
        break;
    }
    [NSException raise:NSInvalidArgumentException
                format:@"Unsupported Objective-C block return encoding %c", typeChar];
    return nil;
}

static JSValueRef ZJSBlockCall(JSContextRef contextRef, JSObjectRef functionRef,
                               JSObjectRef thisRef, size_t argumentCount,
                               const JSValueRef arguments[], JSValueRef *exception)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    JSValue *function = [JSValue valueWithJSValueRef:functionRef inContext:context];
    ZJSHostObjectRecord *record = ZJSHostRecord(function);
    id block = record.object;
    const char *signatureText = ZJSBlockSignature(block);
    if (!signatureText)
        return NULL;

    // Fast path (#1273): owned zero-Foundation signature parser + bounded 64-slot
    // plan cache avoids per-call NSMethodSignature heap allocation and strcmp
    // classification for <= 16 argument blocks, falling back cleanly otherwise.
    ZJSNativeSignaturePlan cachedPlan;
    BOOL useCachedPlan = (ZJSObjCParseSignature(signatureText, &cachedPlan) == ZJSNativeCallOK);
    ZJSNativeArgument stackArguments[16];
    _Alignas(16) uint8_t stackScratch[16 * 64 + 16];
    BOOL heapAllocated = NO;
    ZJSNativeArgument *nativeArguments = NULL;
    void *scratch = NULL;

    NSMutableArray *retainedObjects = (!useCachedPlan || cachedPlan.needsRetainedObjects)
        ? [NSMutableArray array]
        : nil;
    NSMutableArray<JSValue *> *callbackArguments = [NSMutableArray array];
    JSValue *previousException = context.exception;
    ZJSCallbackState *previousState = ZJSCurrentCallbackState();
    NSMutableDictionary *threadDictionary = NSThread.currentThread.threadDictionary;
    JSValue *result = nil;
    @try {
        NSMethodSignature *signature = nil;
        if (!useCachedPlan) {
            signature = [NSMethodSignature signatureWithObjCTypes:signatureText];
            if (!signature)
                [NSException raise:NSInvalidArgumentException
                            format:@"Invalid Objective-C block signature %s", signatureText];
        }
        NSUInteger nativeCount = useCachedPlan ? cachedPlan.argumentCount : signature.numberOfArguments;
        if (nativeCount == 0 || nativeCount > (SIZE_MAX - 16) / (64 + sizeof(ZJSNativeArgument)))
            return NULL;
        size_t scratchCapacity = nativeCount * 64 + 16;
        heapAllocated = nativeCount > 16;
        if (!heapAllocated) {
            if (ZJSBridgeShouldFail())
                return NULL;
            memset(stackArguments, 0, nativeCount * sizeof(ZJSNativeArgument));
            nativeArguments = stackArguments;
            scratch = stackScratch;
        } else {
            size_t allocationSize = nativeCount * sizeof(ZJSNativeArgument) + scratchCapacity;
            nativeArguments = ZJSBridgeCalloc(1, allocationSize);
            if (!nativeArguments)
                return NULL;
            scratch = nativeArguments + nativeCount;
        }
        // Populate currentArguments with all passed JS arguments (including
        // variadic calls) and clear context.exception before marshalling so
        // conversion errors are detected and never swallowed (#326, #327).
        for (size_t argIndex = 0; argIndex < argumentCount; ++argIndex) {
            JSValue *arg = [JSValue valueWithJSValueRef:arguments[argIndex] inContext:context];
            [callbackArguments addObject:arg ?: [JSValue valueWithUndefinedInContext:context]];
        }
        context.exception = nil;
        nativeArguments[0].kind = ZJSNativePointer;
        nativeArguments[0].value.pointer = (__bridge void *)block;
        ZJSNativeKind returnKind;
        if (useCachedPlan) {
            for (NSUInteger index = 1; index < nativeCount; ++index) {
                JSValue *value = index - 1 < callbackArguments.count
                    ? callbackArguments[index - 1]
                    : [JSValue valueWithUndefinedInContext:context];
                nativeArguments[index].kind = cachedPlan.argKinds[index];
                ZJSPrepareFFIArgumentByPlan(value, cachedPlan.argKinds[index],
                                            cachedPlan.argTypeChars[index],
                                            &nativeArguments[index].value, retainedObjects);
                if (context.exception) {
                    if (exception)
                        *exception = ZJSAutoreleasedValueRef(context.exception);
                    return NULL;
                }
            }
            returnKind = cachedPlan.returnKind;
        } else {
            for (NSUInteger index = 1; index < nativeCount; ++index) {
                JSValue *value = index - 1 < callbackArguments.count
                    ? callbackArguments[index - 1]
                    : [JSValue valueWithUndefinedInContext:context];
                const char *type = [signature getArgumentTypeAtIndex:index];
                if (!ZJSNativeKindForType(type, &nativeArguments[index].kind))
                    [NSException raise:NSInvalidArgumentException
                                format:@"Unsupported Objective-C block argument encoding %s", type];
                ZJSPrepareFFIArgument(value, type, &nativeArguments[index].value, retainedObjects);
                if (context.exception) {
                    if (exception)
                        *exception = ZJSAutoreleasedValueRef(context.exception);
                    return NULL;
                }
            }
            if (!ZJSNativeKindForType(signature.methodReturnType, &returnKind))
                [NSException raise:NSInvalidArgumentException
                            format:@"Unsupported Objective-C block return encoding %s",
                                   signature.methodReturnType];
        }

        ZJSCallbackState *callbackState = [ZJSCallbackState new];
        callbackState.context = context;
        callbackState.callee = function;
        callbackState.thisValue = thisRef
            ? [JSValue valueWithJSValueRef:thisRef inContext:context]
            : [JSValue valueWithUndefinedInContext:context];
        callbackState.arguments = callbackArguments;
        threadDictionary[ZJSCallbackStateThreadKey] = callbackState;

        ZJSNativeStorage returnStorage = { 0 };
        ZJSBlockLiteral *literal = (__bridge ZJSBlockLiteral *)block;
        ZJSNativeCall call = {
            .function = (void *)literal->invoke,
            .arguments = nativeArguments,
            .argumentCount = nativeCount,
            .returnKind = returnKind,
            .scratch = scratch,
            .scratchCapacity = scratchCapacity,
            .result = &returnStorage,
        };
        ZJSNativeCallStatus status = ZJSObjCNativeCall(&call);
        if (status != ZJSNativeCallOK)
            [NSException raise:NSInvalidArgumentException
                        format:@"Unable to lower Objective-C block call (status %d)", status];
        if (context.exception) {
            if (exception)
                *exception = ZJSAutoreleasedValueRef(context.exception);
        } else {
            result = useCachedPlan
                ? ZJSValueFromFFIReturnByPlan(context, cachedPlan.returnKind,
                                              cachedPlan.returnTypeChar, &returnStorage)
                : ZJSValueFromFFIReturn(context, signature.methodReturnType, &returnStorage);
        }
    } @catch (NSException *nativeException) {
        JSValue *error = [JSValue valueWithNewErrorFromMessage:nativeException.reason
                                                     inContext:context];
        if (exception)
            *exception = ZJSAutoreleasedValueRef(error);
    } @finally {
        context.exception = previousException;
        if (previousState)
            threadDictionary[ZJSCallbackStateThreadKey] = previousState;
        else
            [threadDictionary removeObjectForKey:ZJSCallbackStateThreadKey];
        if (heapAllocated)
            free(nativeArguments);
    }
    return ZJSAutoreleasedValueRef(result);
}

static JSClassRef ZJSBlockObjectClass(void)
{
    static JSClassRef jsClass;
    @synchronized([ZJSHostObjectRecord class]) {
        if (!jsClass) {
            JSClassDefinition definition = kJSClassDefinitionEmpty;
            definition.className = "ZJSObjectiveCBlock";
            definition.finalize = ZJSOpaqueObjectFinalize;
            definition.callAsFunction = ZJSBlockCall;
            jsClass = JSClassCreate(&definition);
        }
    }
    return jsClass;
}

static BOOL ZJSIsBlock(id object)
{
    if (!object)
        return NO;
    static Class blockClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        blockClass = NSClassFromString(@"NSBlock");
    });
    return blockClass != Nil && [object isKindOfClass:blockClass];
}

static void ZJSAddExportProtocol(Protocol *protocol,
                                 NSMutableArray<Protocol *> *protocols)
{
    if (protocol != @protocol(JSExport) &&
        protocol_conformsToProtocol(protocol, @protocol(JSExport)) &&
        ![protocols containsObject:protocol])
        [protocols addObject:protocol];
    unsigned count = 0;
    Protocol *__unsafe_unretained *adopted = protocol_copyProtocolList(protocol, &count);
    for (unsigned index = 0; index < count; ++index)
        ZJSAddExportProtocol(adopted[index], protocols);
    free(adopted);
}

static NSArray<Protocol *> *ZJSExportProtocols(id target)
{
    Class targetClass = object_isClass(target) ? target : [target class];
    if (!targetClass)
        return @[];

    static NSMapTable<Class, NSArray<Protocol *> *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality
                                      valueOptions:NSPointerFunctionsStrongMemory];
    });
    @synchronized(cache) {
        NSArray<Protocol *> *cached = [cache objectForKey:targetClass];
        if (cached)
            return cached;
    }

    NSMutableArray<Protocol *> *result = [NSMutableArray array];
    for (Class current = targetClass; current; current = class_getSuperclass(current)) {
        unsigned count = 0;
        Protocol *__unsafe_unretained *protocols = class_copyProtocolList(current, &count);
        for (unsigned index = 0; index < count; ++index)
            ZJSAddExportProtocol(protocols[index], result);
        free(protocols);
    }
    NSArray<Protocol *> *immutable = [result copy];
    @synchronized(cache) {
        [cache setObject:immutable forKey:targetClass];
    }
    return immutable;
}

static NSString *ZJSJavaScriptNameForSelector(SEL selector)
{
    NSArray<NSString *> *parts = [NSStringFromSelector(selector)
        componentsSeparatedByString:@":"];
    NSMutableString *result = [parts.firstObject mutableCopy];
    for (NSUInteger index = 1; index + 1 < parts.count; ++index) {
        NSString *part = parts[index];
        if (!part.length)
            continue;
        [result appendString:[[part substringToIndex:1] uppercaseString]];
        [result appendString:[part substringFromIndex:1]];
    }
    return result;
}

static NSString *ZJSExportAlias(Protocol *protocol, SEL selector,
                                BOOL instanceMethod)
{
    const char *actualName = sel_getName(selector);
    unsigned count = 0;
    struct objc_method_description *markers =
        protocol_copyMethodDescriptionList(protocol, NO, instanceMethod, &count);
    for (unsigned index = 0; index < count; ++index) {
        SEL markerSelector = markers[index].name;
        if (!markerSelector)
            continue;
        const char *markerName = sel_getName(markerSelector);
        const char *marker = strstr(markerName, "__JS_EXPORT_AS__");
        if (!marker)
            continue;
        size_t selectorLength = (size_t)(marker - markerName);
        if (strlen(actualName) != selectorLength ||
            strncmp(markerName, actualName, selectorLength))
            continue;
        const char *alias = marker + strlen("__JS_EXPORT_AS__");
        const char *end = strchr(alias, ':');
        size_t aliasLength = end ? (size_t)(end - alias) : strlen(alias);
        NSString *result = [[NSString alloc] initWithBytes:alias
                                                    length:aliasLength
                                                  encoding:NSUTF8StringEncoding];
        free(markers);
        return result;
    }
    free(markers);
    return nil;
}

@interface ZJSExportClassInfo : NSObject
@property (nonatomic, copy) NSDictionary<NSString *, NSValue *> *properties;
@property (nonatomic, copy) NSDictionary<NSString *, NSValue *> *instanceMethods;
@property (nonatomic, copy) NSDictionary<NSString *, NSValue *> *classMethods;
@property (nonatomic, copy) NSArray<NSString *> *instancePropertyNames;
@property (nonatomic, copy) NSArray<NSString *> *classPropertyNames;
@end

@implementation ZJSExportClassInfo
@end

static BOOL ZJSPropertyIsReadonly(objc_property_t property)
{
    // Use property_copyAttributeValue so protocol names like `id<A,RProto>`
    // cannot falsely match `,R` (#374).
    char *attr = property_copyAttributeValue(property, "R");
    if (!attr)
        return NO;
    free(attr);
    return YES;
}

static SEL ZJSPropertyGetter(objc_property_t property)
{
    char *custom = property_copyAttributeValue(property, "G");
    if (custom) {
        SEL selector = custom[0] ? sel_registerName(custom) : NULL;
        free(custom);
        return selector;
    }
    const char *propName = property_getName(property);
    return (propName && propName[0]) ? sel_registerName(propName) : NULL;
}

static SEL ZJSPropertySetter(objc_property_t property)
{
    if (ZJSPropertyIsReadonly(property))
        return NULL;
    char *custom = property_copyAttributeValue(property, "S");
    if (custom) {
        SEL selector = custom[0] ? sel_registerName(custom) : NULL;
        free(custom);
        return selector;
    }
    const char *rawName = property_getName(property);
    if (!rawName || rawName[0] == '\0')
        return NULL;
    NSString *propertyName = @(rawName);
    if (propertyName.length == 0)
        return NULL;
    NSString *setterName = [NSString stringWithFormat:@"set%@%@:",
                                                       [[propertyName substringToIndex:1] uppercaseString],
                                                       [propertyName substringFromIndex:1]];
    return NSSelectorFromString(setterName);
}

static ZJSExportClassInfo *ZJSExportInfoForTarget(id target)
{
    Class targetClass = object_isClass(target) ? target : [target class];
    if (!targetClass)
        return nil;

    static NSMapTable<Class, ZJSExportClassInfo *> *infoCache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        infoCache = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality
                                          valueOptions:NSPointerFunctionsStrongMemory];
    });
    @synchronized(infoCache) {
        ZJSExportClassInfo *cached = [infoCache objectForKey:targetClass];
        if (cached)
            return cached;
    }

    NSMutableDictionary<NSString *, NSValue *> *propMap = [NSMutableDictionary dictionary];
    NSMutableSet<NSValue *> *accessorSels = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSValue *> *instMap = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSValue *> *clsMap = [NSMutableDictionary dictionary];
    NSMutableOrderedSet<NSString *> *instNames = [NSMutableOrderedSet orderedSet];
    NSMutableOrderedSet<NSString *> *clsNames = [NSMutableOrderedSet orderedSet];

    NSArray<Protocol *> *protocols = ZJSExportProtocols(targetClass);
    for (Protocol *protocol in protocols) {
        unsigned count = 0;
        objc_property_t *properties = protocol_copyPropertyList(protocol, &count);
        for (unsigned index = 0; index < count; ++index) {
            objc_property_t property = properties[index];
            NSString *propName = @(property_getName(property));
            if (!propMap[propName])
                propMap[propName] = [NSValue valueWithPointer:property];
            [instNames addObject:propName];
            SEL getter = ZJSPropertyGetter(property);
            if (getter)
                [accessorSels addObject:[NSValue valueWithPointer:getter]];
            SEL setter = ZJSPropertySetter(property);
            if (setter)
                [accessorSels addObject:[NSValue valueWithPointer:setter]];
        }
        free(properties);
    }

    for (Protocol *protocol in protocols) {
        for (NSUInteger isInstanceIndex = 0; isInstanceIndex < 2; ++isInstanceIndex) {
            BOOL instanceMethod = isInstanceIndex == 0;
            NSMutableDictionary<NSString *, NSValue *> *targetMap = instanceMethod ? instMap : clsMap;
            NSMutableOrderedSet<NSString *> *targetNames = instanceMethod ? instNames : clsNames;
            for (NSUInteger requiredIndex = 0; requiredIndex < 2; ++requiredIndex) {
                BOOL required = requiredIndex == 0;
                unsigned count = 0;
                struct objc_method_description *methods =
                    protocol_copyMethodDescriptionList(protocol, required, instanceMethod, &count);
                for (unsigned index = 0; index < count; ++index) {
                    SEL selector = methods[index].name;
                    if (!selector || strstr(sel_getName(selector), "__JS_EXPORT_AS__"))
                        continue;
                    if (instanceMethod && [accessorSels containsObject:[NSValue valueWithPointer:selector]])
                        continue;
                    NSString *exportName = ZJSExportAlias(protocol, selector, instanceMethod) ?:
                        ZJSJavaScriptNameForSelector(selector);
                    if (!targetMap[exportName])
                        targetMap[exportName] = [NSValue valueWithPointer:selector];
                    [targetNames addObject:exportName];
                }
                free(methods);
            }
        }
    }

    ZJSExportClassInfo *info = [ZJSExportClassInfo new];
    info.properties = propMap;
    info.instanceMethods = instMap;
    info.classMethods = clsMap;
    info.instancePropertyNames = instNames.array;
    info.classPropertyNames = clsNames.array;
    @synchronized(infoCache) {
        [infoCache setObject:info forKey:targetClass];
    }
    return info;
}

static objc_property_t ZJSExportedProperty(id target, NSString *name)
{
    if (object_isClass(target))
        return NULL;
    NSValue *boxed = ZJSExportInfoForTarget(target).properties[name];
    return boxed ? (objc_property_t)boxed.pointerValue : NULL;
}

static SEL ZJSExportedSelector(id target, NSString *name)
{
    ZJSExportClassInfo *info = ZJSExportInfoForTarget(target);
    NSDictionary<NSString *, NSValue *> *map = object_isClass(target)
        ? info.classMethods
        : info.instanceMethods;
    NSValue *boxed = map[name];
    if (!boxed)
        return NULL;
    SEL selector = (SEL)boxed.pointerValue;
    return [target respondsToSelector:selector] ? selector : NULL;
}

static JSValue *ZJSInvokeSelector(JSContext *context, id target, SEL selector,
                                  JSValue *callee, JSValue *thisValue,
                                  NSArray<JSValue *> *arguments,
                                  JSValueRef *exception)
{
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature)
        return nil;
    NSUInteger nativeCount = signature.numberOfArguments;
    if (nativeCount > (SIZE_MAX - 16) / (64 + sizeof(ZJSNativeArgument)))
        return nil;
    size_t scratchCapacity = nativeCount * 64 + 16;
    ZJSNativeArgument stackArguments[8];
    _Alignas(16) uint8_t stackScratch[8 * 64 + 16];
    BOOL heapAllocated = nativeCount > 8;
    ZJSNativeArgument *nativeArguments = NULL;
    void *scratch = NULL;
    if (!heapAllocated) {
        if (ZJSBridgeShouldFail())
            return nil;
        memset(stackArguments, 0, nativeCount * sizeof(ZJSNativeArgument));
        memset(stackScratch, 0, scratchCapacity);
        nativeArguments = stackArguments;
        scratch = stackScratch;
    } else {
        size_t allocationSize = nativeCount * sizeof(ZJSNativeArgument) + scratchCapacity;
        nativeArguments = ZJSBridgeCalloc(1, allocationSize);
        if (!nativeArguments)
            return nil;
        scratch = nativeArguments + nativeCount;
    }

    NSMutableArray *retainedObjects = [NSMutableArray array];
    JSValue *previousException = context.exception;
    ZJSCallbackState *previousState = ZJSCurrentCallbackState();
    NSMutableDictionary *threadDictionary = NSThread.currentThread.threadDictionary;
    JSValue *result = nil;
    BOOL consumesSelf = ZJSSelectorConsumesSelf(selector);
    BOOL returnsRetained = ZJSSelectorReturnsRetained(selector);
    void *unconsumedRetainedSelf = NULL;
    @try {
        context.exception = nil;
        nativeArguments[0].kind = ZJSNativePointer;
        if (consumesSelf) {
            unconsumedRetainedSelf = (__bridge_retained void *)target;
            nativeArguments[0].value.pointer = unconsumedRetainedSelf;
        } else {
            nativeArguments[0].value.pointer = (__bridge void *)target;
        }
        nativeArguments[1].kind = ZJSNativePointer;
        nativeArguments[1].value.pointer = selector;
        for (NSUInteger index = 2; index < nativeCount; ++index) {
            JSValue *value = index - 2 < arguments.count
                ? arguments[index - 2]
                : [JSValue valueWithUndefinedInContext:context];
            const char *type = [signature getArgumentTypeAtIndex:index];
            if (!ZJSNativeKindForType(type, &nativeArguments[index].kind))
                [NSException raise:NSInvalidArgumentException
                            format:@"Unsupported JSExport argument encoding %s", type];
            ZJSPrepareFFIArgument(value, type, &nativeArguments[index].value, retainedObjects);
            if (context.exception) {
                if (unconsumedRetainedSelf) {
                    (void)CFBridgingRelease(unconsumedRetainedSelf);
                    unconsumedRetainedSelf = NULL;
                }
                if (exception)
                    *exception = ZJSAutoreleasedValueRef(context.exception);
                return nil;
            }
        }
        ZJSNativeKind returnKind;
        if (!ZJSNativeKindForType(signature.methodReturnType, &returnKind))
            [NSException raise:NSInvalidArgumentException
                        format:@"Unsupported JSExport return encoding %s",
                               signature.methodReturnType];

        ZJSCallbackState *callbackState = [ZJSCallbackState new];
        callbackState.context = context;
        callbackState.callee = callee;
        callbackState.thisValue = thisValue;
        callbackState.arguments = arguments;
        threadDictionary[ZJSCallbackStateThreadKey] = callbackState;

        ZJSNativeStorage returnStorage = { 0 };
        IMP implementation = [target methodForSelector:selector];
        ZJSNativeCall call = {
            .function = (void *)implementation,
            .arguments = nativeArguments,
            .argumentCount = nativeCount,
            .returnKind = returnKind,
            .scratch = scratch,
            .scratchCapacity = scratchCapacity,
            .result = &returnStorage,
        };
        // Ownership of `unconsumedRetainedSelf` transfers to the `init*` callee
        // as soon as `ZJSObjCNativeCall` invokes `implementation`.
        unconsumedRetainedSelf = NULL;
        ZJSNativeCallStatus status = ZJSObjCNativeCall(&call);
        if (status != ZJSNativeCallOK) {
            if (consumesSelf && nativeArguments[0].value.pointer)
                (void)CFBridgingRelease(nativeArguments[0].value.pointer);
            [NSException raise:NSInvalidArgumentException
                        format:@"Unable to lower JSExport call (status %d)", status];
        }
        const char *retType = ZJSSkipTypeQualifiers(signature.methodReturnType);
        BOOL retainedObjectReturn = returnsRetained && (*retType == '@' || *retType == '#');
        if (context.exception) {
            if (retainedObjectReturn && returnStorage.pointer)
                (void)CFBridgingRelease(returnStorage.pointer);
            if (exception)
                *exception = ZJSAutoreleasedValueRef(context.exception);
        } else {
            result = ZJSValueFromFFIReturnWithOwnership(context, signature.methodReturnType,
                                                        &returnStorage, retainedObjectReturn);
        }
    } @catch (NSException *nativeException) {
        if (unconsumedRetainedSelf) {
            (void)CFBridgingRelease(unconsumedRetainedSelf);
            unconsumedRetainedSelf = NULL;
        }
        JSValue *error = [JSValue valueWithNewErrorFromMessage:nativeException.reason
                                                     inContext:context];
        if (exception)
            *exception = ZJSAutoreleasedValueRef(error);
    } @finally {
        context.exception = previousException;
        if (previousState)
            threadDictionary[ZJSCallbackStateThreadKey] = previousState;
        else
            [threadDictionary removeObjectForKey:ZJSCallbackStateThreadKey];
        if (heapAllocated)
            free(nativeArguments);
    }
    return result;
}

static JSValueRef ZJSMethodCall(JSContextRef contextRef, JSObjectRef functionRef,
                                JSObjectRef thisRef, size_t argumentCount,
                                const JSValueRef arguments[],
                                JSValueRef *exception)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    ZJSHostMethodRecord *record = (__bridge ZJSHostMethodRecord *)JSObjectGetPrivate(functionRef);
    JSValue *callee = [JSValue valueWithJSValueRef:functionRef inContext:context];
    JSValue *thisValue = [JSValue valueWithJSValueRef:thisRef inContext:context];
    NSMutableArray<JSValue *> *values = [NSMutableArray arrayWithCapacity:argumentCount > 1024 ? 1024 : argumentCount];
    for (size_t index = 0; index < argumentCount; ++index) {
        JSValue *arg = [JSValue valueWithJSValueRef:arguments[index] inContext:context];
        if (!arg)
            return NULL;
        [values addObject:arg];
    }
    JSValue *result = ZJSInvokeSelector(context, record.object, record.selector, callee,
                                        thisValue, values, exception);
    return ZJSAutoreleasedValueRef(result);
}

static JSClassRef ZJSMethodObjectClass(void)
{
    static JSClassRef jsClass;
    @synchronized([ZJSHostMethodRecord class]) {
        if (!jsClass) {
            JSClassDefinition definition = kJSClassDefinitionEmpty;
            definition.className = "ZJSObjectiveCMethod";
            definition.finalize = ZJSOpaqueObjectFinalize;
            definition.callAsFunction = ZJSMethodCall;
            jsClass = JSClassCreate(&definition);
        }
    }
    return jsClass;
}

static JSObjectRef ZJSCaptureContextIntrinsics(JSGlobalContextRef ctx)
{
    JSObjectRef box = JSObjectMake(ctx, NULL, NULL);
    if (!box)
        return NULL;
    JSObjectSetPrototype(ctx, box, JSValueMakeNull(ctx));
    JSObjectRef global = JSContextGetGlobalObject(ctx);

    JSStringRef wmName = JSStringCreateWithUTF8CString("WeakMap");
    JSStringRef protoName = JSStringCreateWithUTF8CString("prototype");
    JSStringRef getName = JSStringCreateWithUTF8CString("get");
    JSStringRef setName = JSStringCreateWithUTF8CString("set");
    JSStringRef objName = JSStringCreateWithUTF8CString("Object");
    JSStringRef defPropName = JSStringCreateWithUTF8CString("defineProperty");
    JSStringRef kWeakMap = JSStringCreateWithUTF8CString("wm");
    JSStringRef kWmGet = JSStringCreateWithUTF8CString("wmGet");
    JSStringRef kWmSet = JSStringCreateWithUTF8CString("wmSet");
    JSStringRef kDefProp = JSStringCreateWithUTF8CString("defProp");

    if (wmName && protoName && getName && setName && objName && defPropName &&
        kWeakMap && kWmGet && kWmSet && kDefProp) {
        JSValueRef wmCtorVal = JSObjectGetProperty(ctx, global, wmName, NULL);
        if (wmCtorVal && JSValueIsObject(ctx, wmCtorVal)) {
            JSObjectRef wmCtor = (JSObjectRef)wmCtorVal;
            JSObjectRef wmInst = JSObjectCallAsConstructor(ctx, wmCtor, 0, NULL, NULL);
            JSValueRef wmProto = JSObjectGetProperty(ctx, wmCtor, protoName, NULL);
            if (wmInst && wmProto && JSValueIsObject(ctx, wmProto)) {
                JSValueRef wmGet = JSObjectGetProperty(ctx, (JSObjectRef)wmProto, getName, NULL);
                JSValueRef wmSet = JSObjectGetProperty(ctx, (JSObjectRef)wmProto, setName, NULL);
                JSObjectSetProperty(ctx, box, kWeakMap, wmInst, kJSPropertyAttributeNone, NULL);
                if (wmGet && JSValueIsObject(ctx, wmGet))
                    JSObjectSetProperty(ctx, box, kWmGet, wmGet, kJSPropertyAttributeNone, NULL);
                if (wmSet && JSValueIsObject(ctx, wmSet))
                    JSObjectSetProperty(ctx, box, kWmSet, wmSet, kJSPropertyAttributeNone, NULL);
            }
        }
        JSValueRef objCtorVal = JSObjectGetProperty(ctx, global, objName, NULL);
        if (objCtorVal && JSValueIsObject(ctx, objCtorVal)) {
            JSValueRef defProp = JSObjectGetProperty(ctx, (JSObjectRef)objCtorVal, defPropName, NULL);
            if (defProp && JSValueIsObject(ctx, defProp))
                JSObjectSetProperty(ctx, box, kDefProp, defProp, kJSPropertyAttributeNone, NULL);
        }
    }

    if (wmName) JSStringRelease(wmName);
    if (protoName) JSStringRelease(protoName);
    if (getName) JSStringRelease(getName);
    if (setName) JSStringRelease(setName);
    if (objName) JSStringRelease(objName);
    if (defPropName) JSStringRelease(defPropName);
    if (kWeakMap) JSStringRelease(kWeakMap);
    if (kWmGet) JSStringRelease(kWmGet);
    if (kWmSet) JSStringRelease(kWmSet);
    if (kDefProp) JSStringRelease(kDefProp);

    if (!ZJSValueProtect(ctx, box))
        return NULL;
    return box;
}

static bool ZJSDefineOwnDataProperty(JSContext *context, JSObjectRef target,
                                     JSValueRef keyValue, JSValueRef itemValue,
                                     JSValueRef *exception)
{
    JSGlobalContextRef ctx = context.JSGlobalContextRef;
    JSObjectRef box = ZJSCtxState(context).intrinsicsRef;
    JSObjectRef defPropFn = NULL;
    if (box) {
        JSStringRef kDefProp = JSStringCreateWithUTF8CString("defProp");
        if (kDefProp) {
            JSValueRef v = JSObjectGetProperty(ctx, box, kDefProp, NULL);
            JSStringRelease(kDefProp);
            if (v && JSValueIsObject(ctx, v))
                defPropFn = (JSObjectRef)v;
        }
    }
    if (defPropFn) {
        JSObjectRef desc = JSObjectMake(ctx, NULL, NULL);
        if (!desc)
            return false;
        JSObjectSetPrototype(ctx, desc, JSValueMakeNull(ctx));
        JSStringRef kVal = JSStringCreateWithUTF8CString("value");
        JSStringRef kW = JSStringCreateWithUTF8CString("writable");
        JSStringRef kE = JSStringCreateWithUTF8CString("enumerable");
        JSStringRef kC = JSStringCreateWithUTF8CString("configurable");
        if (!kVal || !kW || !kE || !kC) {
            if (kVal) JSStringRelease(kVal);
            if (kW) JSStringRelease(kW);
            if (kE) JSStringRelease(kE);
            if (kC) JSStringRelease(kC);
            return false;
        }
        JSValueRef trueVal = JSValueMakeBoolean(ctx, true);
        JSObjectSetProperty(ctx, desc, kVal, itemValue, kJSPropertyAttributeNone, NULL);
        JSObjectSetProperty(ctx, desc, kW, trueVal, kJSPropertyAttributeNone, NULL);
        JSObjectSetProperty(ctx, desc, kE, trueVal, kJSPropertyAttributeNone, NULL);
        JSObjectSetProperty(ctx, desc, kC, trueVal, kJSPropertyAttributeNone, NULL);
        JSStringRelease(kVal);
        JSStringRelease(kW);
        JSStringRelease(kE);
        JSStringRelease(kC);
        JSValueRef args[3] = { target, keyValue, desc };
        (void)JSObjectCallAsFunction(ctx, defPropFn, NULL, 3, args, exception);
        return exception == NULL || *exception == NULL;
    }
    JSObjectSetPropertyForKey(ctx, target, keyValue, itemValue, kJSPropertyAttributeNone, exception);
    return exception == NULL || *exception == NULL;
}

static JSValue *ZJSMethodValue(JSContext *context, JSObjectRef hostObjectRef,
                               ZJSHostObjectRecord *hostRecord,
                               NSString *name, SEL selector)
{
    JSGlobalContextRef ctx = context.JSGlobalContextRef;
    JSObjectRef box = ZJSCtxState(context).intrinsicsRef;
    JSObjectRef wm = NULL;
    JSObjectRef wmGet = NULL;
    JSObjectRef wmSet = NULL;
    JSObjectRef cacheObj = NULL;
    // Look up cached JS method wrapper inside the GC-traced per-context
    // WeakMap so zero external ZJSValueProtect roots are needed and
    // ZJSHostObjectRecord.dealloc never calls ZJSValueUnprotect mid-sweep (#371).
    if (box && hostObjectRef) {
        JSStringRef kWm = JSStringCreateWithUTF8CString("wm");
        JSStringRef kGet = JSStringCreateWithUTF8CString("wmGet");
        JSStringRef kSet = JSStringCreateWithUTF8CString("wmSet");
        if (kWm && kGet && kSet) {
            JSValueRef vWm = JSObjectGetProperty(ctx, box, kWm, NULL);
            JSValueRef vGet = JSObjectGetProperty(ctx, box, kGet, NULL);
            JSValueRef vSet = JSObjectGetProperty(ctx, box, kSet, NULL);
            if (vWm && JSValueIsObject(ctx, vWm)) wm = (JSObjectRef)vWm;
            if (vGet && JSValueIsObject(ctx, vGet)) wmGet = (JSObjectRef)vGet;
            if (vSet && JSValueIsObject(ctx, vSet)) wmSet = (JSObjectRef)vSet;
        }
        if (kWm) JSStringRelease(kWm);
        if (kGet) JSStringRelease(kGet);
        if (kSet) JSStringRelease(kSet);
        if (wm && wmGet) {
            JSValueRef getArg = hostObjectRef;
            JSValueRef entry = JSObjectCallAsFunction(ctx, wmGet, wm, 1, &getArg, NULL);
            if (entry && JSValueIsObject(ctx, entry)) {
                cacheObj = (JSObjectRef)entry;
                JSStringRef jsName = ZJSStringCreate(name);
                if (jsName) {
                    JSValueRef existing = JSObjectGetProperty(ctx, cacheObj, jsName, NULL);
                    JSStringRelease(jsName);
                    if (existing && JSValueIsObject(ctx, existing))
                        return [JSValue valueWithJSValueRef:existing inContext:context];
                }
            }
        }
    }

    ZJSHostMethodRecord *record = [ZJSHostMethodRecord new];
    record.object = hostRecord.object;
    record.selector = selector;
    void *privateData = (void *)CFBridgingRetain(record);
    if (ZJSBridgeShouldFail()) {
        CFBridgingRelease(privateData);
        return nil;
    }
    JSObjectRef functionRef = JSObjectMake(ctx, ZJSMethodObjectClass(), privateData);
    if (!functionRef) {
        CFBridgingRelease(privateData);
        return nil;
    }
    // Wrap and protect functionRef transiently while setting Function.prototype
    // and storing into the WeakMap cache.
    JSValue *result = [JSValue valueWithJSValueRef:functionRef inContext:context];
    if (!result)
        return nil;
    JSValue *function = [context.globalObject valueForProperty:@"Function"];
    JSValue *prototype = [function valueForProperty:@"prototype"];
    if (prototype)
        JSObjectSetPrototype(ctx, (JSObjectRef)result.JSValueRef, prototype.JSValueRef);

    if (wm && wmSet && hostObjectRef) {
        if (!cacheObj) {
            cacheObj = JSObjectMake(ctx, NULL, NULL);
            if (cacheObj) {
                JSObjectSetPrototype(ctx, cacheObj, JSValueMakeNull(ctx));
                JSValueRef setArgs[2] = { hostObjectRef, cacheObj };
                (void)JSObjectCallAsFunction(ctx, wmSet, wm, 2, setArgs, NULL);
            }
        }
        if (cacheObj) {
            JSStringRef jsName = ZJSStringCreate(name);
            if (jsName) {
                JSObjectSetProperty(ctx, cacheObj, jsName, result.JSValueRef, kJSPropertyAttributeNone, NULL);
                JSStringRelease(jsName);
            }
        }
    }
    return result;
}

static bool ZJSExportHasProperty(JSContextRef contextRef, JSObjectRef objectRef,
                                 JSStringRef propertyName)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    JSValue *object = [JSValue valueWithJSValueRef:objectRef inContext:context];
    id target = ZJSHostRecord(object).object;
    NSString *name = ZJSStringCopy(propertyName);
    return ZJSExportedProperty(target, name) != NULL ||
        ZJSExportedSelector(target, name) != NULL;
}

static JSValueRef ZJSExportGetProperty(JSContextRef contextRef, JSObjectRef objectRef,
                                       JSStringRef propertyName,
                                       JSValueRef *exception)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    JSValue *object = [JSValue valueWithJSValueRef:objectRef inContext:context];
    ZJSHostObjectRecord *record = ZJSHostRecord(object);
    NSString *name = ZJSStringCopy(propertyName);
    objc_property_t property = ZJSExportedProperty(record.object, name);
    if (property) {
        SEL getter = ZJSPropertyGetter(property);
        if (!getter) {
            JSValue *error = [JSValue valueWithNewErrorFromMessage:@"Unable to resolve Objective-C property getter selector"
                                                         inContext:context];
            if (exception)
                *exception = ZJSAutoreleasedValueRef(error);
            return NULL;
        }
        JSValue *result = ZJSInvokeSelector(context, record.object,
                                            getter, nil,
                                            object, @[], exception);
        return ZJSAutoreleasedValueRef(result);
    }
    SEL selector = ZJSExportedSelector(record.object, name);
    if (!selector)
        return NULL;
    return ZJSAutoreleasedValueRef(ZJSMethodValue(context, objectRef, record, name, selector));
}

static bool ZJSExportSetProperty(JSContextRef contextRef, JSObjectRef objectRef,
                                 JSStringRef propertyName, JSValueRef valueRef,
                                 JSValueRef *exception)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    JSValue *object = [JSValue valueWithJSValueRef:objectRef inContext:context];
    ZJSHostObjectRecord *record = ZJSHostRecord(object);
    NSString *name = ZJSStringCopy(propertyName);
    objc_property_t property = ZJSExportedProperty(record.object, name);
    if (!property)
        return false;
    if (ZJSPropertyIsReadonly(property))
        return true;
    SEL setter = ZJSPropertySetter(property);
    if (!setter) {
        // Non-readonly property failed selector resolution (e.g. OOM/empty name) (#382).
        JSValue *error = [JSValue valueWithNewErrorFromMessage:@"Unable to resolve Objective-C property setter selector"
                                                     inContext:context];
        if (exception)
            *exception = ZJSAutoreleasedValueRef(error);
        return false;
    }
    JSValue *value = [JSValue valueWithJSValueRef:valueRef inContext:context];
    if (!value)
        return false;
    ZJSInvokeSelector(context, record.object, setter, nil, object,
                      @[ value ], exception);
    return exception == NULL || *exception == NULL;
}

static void ZJSExportGetPropertyNames(JSContextRef contextRef,
                                      JSObjectRef objectRef,
                                      JSPropertyNameAccumulatorRef names)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    JSValue *object = [JSValue valueWithJSValueRef:objectRef inContext:context];
    id target = ZJSHostRecord(object).object;
    ZJSExportClassInfo *info = ZJSExportInfoForTarget(target);
    NSArray<NSString *> *published = object_isClass(target)
        ? info.classPropertyNames
        : info.instancePropertyNames;
    for (NSString *name in published) {
        JSStringRef string = ZJSStringCreate(name);
        if (!string)
            continue;
        JSPropertyNameAccumulatorAddName(names, string);
        JSStringRelease(string);
    }
}

static SEL ZJSExportedInitializer(Class targetClass, size_t argumentCount)
{
    id classObject = targetClass;
    for (Protocol *protocol in ZJSExportProtocols(classObject)) {
        for (NSUInteger requiredIndex = 0; requiredIndex < 2; ++requiredIndex) {
            unsigned count = 0;
            struct objc_method_description *methods =
                protocol_copyMethodDescriptionList(protocol, requiredIndex == 0,
                                                   YES, &count);
            for (unsigned index = 0; index < count; ++index) {
                SEL selector = methods[index].name;
                const char *name = selector ? sel_getName(selector) : NULL;
                if (!name || !ZJSSelectorHasFamilyPrefix(name, "init") ||
                    ![targetClass instancesRespondToSelector:selector])
                    continue;
                size_t colons = 0;
                for (const char *cursor = name; *cursor; ++cursor)
                    colons += *cursor == ':';
                if (colons == argumentCount) {
                    free(methods);
                    return selector;
                }
            }
            free(methods);
        }
    }
    return argumentCount == 0 && [targetClass instancesRespondToSelector:@selector(init)]
        ? @selector(init)
        : NULL;
}

static JSObjectRef ZJSClassConstruct(JSContextRef contextRef,
                                     JSObjectRef constructorRef,
                                     size_t argumentCount,
                                     const JSValueRef arguments[],
                                     JSValueRef *exception)
{
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    ZJSHostObjectRecord *record = (__bridge ZJSHostObjectRecord *)JSObjectGetPrivate(constructorRef);
    Class targetClass = record.object;
    SEL initializer = ZJSExportedInitializer(targetClass, argumentCount);
    if (!initializer) {
        JSValue *error = [JSValue valueWithNewErrorFromMessage:
                                      [NSString stringWithFormat:@"No exported initializer on %@ accepts %zu arguments",
                                                                 NSStringFromClass(targetClass), argumentCount]
                                                     inContext:context];
        if (exception)
            *exception = ZJSAutoreleasedValueRef(error);
        return NULL;
    }
    NSMutableArray<JSValue *> *values = [NSMutableArray arrayWithCapacity:argumentCount > 1024 ? 1024 : argumentCount];
    for (size_t index = 0; index < argumentCount; ++index) {
        JSValue *arg = [JSValue valueWithJSValueRef:arguments[index] inContext:context];
        if (!arg)
            return NULL;
        [values addObject:arg];
    }
    id instance = [targetClass alloc];
    JSValue *constructor = [JSValue valueWithJSValueRef:constructorRef
                                               inContext:context];
    JSValue *result = ZJSInvokeSelector(context, instance, initializer,
                                        constructor, constructor, values,
                                        exception);
    if (!result)
        return NULL;
    JSObjectRef object = JSValueToObject(contextRef, result.JSValueRef, exception);
    if (object) {
        JSValue *prototype = [constructor valueForProperty:@"prototype"];
        if (prototype && prototype.isObject)
            JSObjectSetPrototype(contextRef, object, prototype.JSValueRef);
    }
    if (!object)
        return NULL;
    JSValue *wrapped = [JSValue valueWithJSValueRef:object inContext:context];
    return (JSObjectRef)(wrapped ? ZJSAutoreleasedValueRef(wrapped) : object);
}

static JSValueRef ZJSClassCall(JSContextRef contextRef, JSObjectRef functionRef,
                               JSObjectRef thisRef, size_t argumentCount,
                               const JSValueRef arguments[],
                               JSValueRef *exception)
{
    (void)thisRef;
    (void)argumentCount;
    (void)arguments;
    JSContext *context = [JSContext contextWithJSGlobalContextRef:(JSGlobalContextRef)contextRef];
    ZJSHostObjectRecord *record = (__bridge ZJSHostObjectRecord *)JSObjectGetPrivate(functionRef);
    JSValue *error = [JSValue valueWithNewErrorFromMessage:
                                  [NSString stringWithFormat:@"Objective-C class %@ must be constructed with new",
                                                             NSStringFromClass(record.object)]
                                                 inContext:context];
    if (exception)
        *exception = ZJSAutoreleasedValueRef(error);
    return NULL;
}

static JSClassRef ZJSClassObjectClass(void)
{
    static JSClassRef jsClass;
    @synchronized([ZJSHostObjectRecord class]) {
        if (!jsClass) {
            JSClassDefinition definition = kJSClassDefinitionEmpty;
            definition.className = "ZJSObjectiveCClass";
            definition.finalize = ZJSOpaqueObjectFinalize;
            definition.hasProperty = ZJSExportHasProperty;
            definition.getProperty = ZJSExportGetProperty;
            definition.getPropertyNames = ZJSExportGetPropertyNames;
            definition.callAsFunction = ZJSClassCall;
            definition.callAsConstructor = ZJSClassConstruct;
            jsClass = JSClassCreate(&definition);
        }
    }
    return jsClass;
}

static NSMapTable<NSValue *, JSVirtualMachine *> *ZJSVirtualMachines(void)
{
    static NSMapTable<NSValue *, JSVirtualMachine *> *table;
    @synchronized([JSVirtualMachine class]) {
        if (!table)
            table = [NSMapTable strongToWeakObjectsMapTable];
    }
    return table;
}

static NSMapTable<NSValue *, JSContext *> *ZJSContexts(void)
{
    static NSMapTable<NSValue *, JSContext *> *table;
    @synchronized([JSContext class]) {
        if (!table)
            table = [NSMapTable strongToWeakObjectsMapTable];
    }
    return table;
}

static NSValue *ZJSPointerKey(const void *pointer)
{
    return [NSValue valueWithPointer:pointer];
}

static JSStringRef ZJSStringCreate(NSString *string)
{
    if (!string)
        return NULL;
    NSUInteger length = string.length;
    if (length == 0)
        return JSStringCreateWithCharacters(NULL, 0);
    if (length <= 256) {
        if (ZJSBridgeShouldFail())
            return NULL;
        JSChar stack_characters[256];
        [string getCharacters:stack_characters range:NSMakeRange(0, length)];
        return JSStringCreateWithCharacters(stack_characters, length);
    }
    JSChar *characters = ZJSBridgeMalloc(length * sizeof(JSChar));
    if (!characters)
        return NULL;
    [string getCharacters:characters range:NSMakeRange(0, length)];
    JSStringRef result = JSStringCreateWithCharacters(characters, length);
    free(characters);
    return result;
}

static NSString *ZJSStringCopy(JSStringRef string)
{
    if (!string)
        return nil;
    // Guard against NULL character pointer on OOM when length > 0 (#376).
    size_t len = JSStringGetLength(string);
    if (len == 0)
        return @"";
    const JSChar *chars = JSStringGetCharactersPtr(string);
    if (!chars)
        return nil;
    return [[NSString alloc] initWithCharacters:chars length:len];
}

@interface JSVirtualMachine (ZJSPrivate)
- (instancetype)zjs_initWithGroup:(JSContextGroupRef)group retain:(BOOL)retain
    __attribute__((objc_method_family(init)));
@end

@interface JSContext (ZJSPrivate)
- (instancetype)zjs_initWithContext:(JSGlobalContextRef)context
                      virtualMachine:(JSVirtualMachine *)virtualMachine
                              retain:(BOOL)retain
    __attribute__((objc_method_family(init)));
- (void)zjs_recordException:(JSValueRef)exception;
@end

@interface JSValue (ZJSPrivate)
- (instancetype)zjs_initWithValue:(JSValueRef)value
                          context:(JSContext *)context
                      identityKey:(NSNumber *)identityKey
    __attribute__((objc_method_family(init)));
@end

static JSObjectRef ZJSObjectForValue(JSValue *value);

@implementation JSVirtualMachine

- (instancetype)init
{
    JSContextGroupRef group = JSContextGroupCreate();
    if (!group)
        return nil;
    return [self zjs_initWithGroup:group retain:NO];
}

- (instancetype)zjs_initWithGroup:(JSContextGroupRef)group retain:(BOOL)retain
{
    self = [super init];
    if (!self)
        return nil;
    ZJSVirtualMachineState *state = [ZJSVirtualMachineState new];
    state.group = retain ? JSContextGroupRetain(group) : group;
    if (!state.group)
        return nil;
    objc_setAssociatedObject(self, ZJSVirtualMachineStateKey, state,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @synchronized([JSVirtualMachine class]) {
        [ZJSVirtualMachines() setObject:self forKey:ZJSPointerKey(state.group)];
    }
    return self;
}

- (void)addManagedReference:(id)object withOwner:(id)owner
{
    if (!object || !owner)
        return;
    JSValue *value = nil;
    if ([object isKindOfClass:[JSManagedValue class]])
        value = [object value];
    else if ([object isKindOfClass:[JSValue class]])
        value = object;
    if (!value)
        return;
    if (value.context.virtualMachine != self)
        [NSException raise:NSInvalidArgumentException format:@"Managed JSValue belongs to a different JSVirtualMachine"];
    if ([object isKindOfClass:[JSManagedValue class]]) {
        ZJSManagedValueState *managedState = ZJSManagedState(object);
        @synchronized(managedState) {
            if (!managedState.owners)
                managedState.owners = [NSHashTable weakObjectsHashTable];
            [managedState.owners addObject:owner];
            managedState.collectionEpoch = ZJSContextGetCollectionEpoch(
                value.context.JSGlobalContextRef);
        }
    }
    @synchronized(owner) {
        NSMutableDictionary *relations = objc_getAssociatedObject(
            owner, ZJSManagedOwnerRelationsKey);
        if (!relations) {
            relations = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(owner, ZJSManagedOwnerRelationsKey, relations,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSValue *virtualMachineKey = ZJSObjectiveCIdentityKey(self);
        NSMutableDictionary *references = relations[virtualMachineKey];
        if (!references) {
            references = [NSMutableDictionary dictionary];
            relations[virtualMachineKey] = references;
        }
        references[ZJSObjectiveCIdentityKey(object)] = value;
    }
}

- (void)removeManagedReference:(id)object withOwner:(id)owner
{
    if (!object || !owner)
        return;
    if ([object isKindOfClass:[JSManagedValue class]]) {
        ZJSManagedValueState *managedState = ZJSManagedState(object);
        @synchronized(managedState) {
            [managedState.owners removeObject:owner];
        }
    }
    @synchronized(owner) {
        NSMutableDictionary *relations = objc_getAssociatedObject(
            owner, ZJSManagedOwnerRelationsKey);
        NSValue *virtualMachineKey = ZJSObjectiveCIdentityKey(self);
        NSMutableDictionary *references = relations[virtualMachineKey];
        [references removeObjectForKey:ZJSObjectiveCIdentityKey(object)];
        if (references.count == 0) {
            [relations removeObjectForKey:virtualMachineKey];
            if (relations.count == 0)
                objc_setAssociatedObject(owner, ZJSManagedOwnerRelationsKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

@end

@implementation JSManagedValue

+ (JSManagedValue *)managedValueWithValue:(JSValue *)value
{
    return [[self alloc] initWithValue:value];
}

+ (JSManagedValue *)managedValueWithValue:(JSValue *)value andOwner:(id)owner
{
    JSManagedValue *managed = [[self alloc] initWithValue:value];
    [value.context.virtualMachine addManagedReference:managed withOwner:owner];
    return managed;
}

- (instancetype)initWithValue:(JSValue *)value
{
    self = [super init];
    if (!self || !value)
        return nil;
    ZJSManagedValueState *state = [ZJSManagedValueState new];
    state.owners = [NSHashTable weakObjectsHashTable];
    state.collectionEpoch = ZJSContextGetCollectionEpoch(
        value.context.JSGlobalContextRef);
    if (value.isObject) {
        // Use intrinsic ZJSWeakRefCreate so user mutations to globalThis.WeakRef
        // cannot hijack or break JSManagedValue (#311).
        JSValueRef weakRef = ZJSWeakRefCreate(value.context.JSGlobalContextRef, value.JSValueRef);
        state.weakReference = [JSValue valueWithJSValueRef:weakRef inContext:value.context];
        if (!state.weakReference)
            return nil;
    } else {
        state.primitiveValue = value;
    }
    objc_setAssociatedObject(self, ZJSManagedValueStateKey, state,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return self;
}

- (JSValue *)value
{
    ZJSManagedValueState *state = ZJSManagedState(self);
    if (!state)
        return nil;
    @synchronized(state) {
        if (state.cleared)
            return nil;
        if (state.primitiveValue)
            return state.primitiveValue;
        JSValue *weak = state.weakReference;
        if (!weak)
            return nil;
        JSGlobalContextRef ctx = weak.context.JSGlobalContextRef;
        JSValueRef targetRef = ZJSWeakRefDeref(ctx, weak.JSValueRef);
        if (!targetRef || JSValueIsUndefined(ctx, targetRef))
            return nil;
        uint64_t epoch = ZJSContextGetCollectionEpoch(ctx);
        if (state.owners.allObjects.count != 0) {
            state.collectionEpoch = epoch;
            JSValue *value = [JSValue valueWithJSValueRef:targetRef inContext:weak.context];
            return (!value || value.isUndefined) ? nil : value;
        }
        // Check reachability BEFORE wrapping/protecting targetRef via
        // valueWithJSValueRef:, which would otherwise mark it reachable (#373).
        if (epoch != state.collectionEpoch) {
            state.collectionEpoch = epoch;
            if (!ZJSValueIsReachable(ctx, targetRef)) {
                state.cleared = YES;
                state.weakReference = nil;
                return nil;
            }
        }
        JSValue *value = [JSValue valueWithJSValueRef:targetRef inContext:weak.context];
        if (!value || value.isUndefined)
            return nil;
        return value;
    }
}

@end

static JSVirtualMachine *ZJSVirtualMachineForGroup(JSContextGroupRef group)
{
    @synchronized([JSVirtualMachine class]) {
        JSVirtualMachine *existing = [ZJSVirtualMachines() objectForKey:ZJSPointerKey(group)];
        if (existing)
            return existing;
        return [[JSVirtualMachine alloc] zjs_initWithGroup:group retain:YES];
    }
}

@implementation JSContext

+ (JSContext *)currentContext { return ZJSCurrentCallbackState().context; }
+ (JSValue *)currentCallee { return ZJSCurrentCallbackState().callee; }
+ (JSValue *)currentThis { return ZJSCurrentCallbackState().thisValue; }
+ (NSArray *)currentArguments { return ZJSCurrentCallbackState().arguments; }

- (instancetype)init
{
    JSVirtualMachine *virtualMachine = [JSVirtualMachine new];
    return [self initWithVirtualMachine:virtualMachine];
}

- (instancetype)initWithVirtualMachine:(JSVirtualMachine *)virtualMachine
{
    if (!virtualMachine)
        return nil;
    JSGlobalContextRef context = JSGlobalContextCreateInGroup(ZJSVMState(virtualMachine).group, NULL);
    if (!context)
        return nil;
    return [self zjs_initWithContext:context virtualMachine:virtualMachine retain:NO];
}

- (instancetype)zjs_initWithContext:(JSGlobalContextRef)context
                      virtualMachine:(JSVirtualMachine *)virtualMachine
                              retain:(BOOL)retain
{
    self = [super init];
    if (!self)
        return nil;
    ZJSContextState *state = [ZJSContextState new];
    state.context = retain ? JSGlobalContextRetain(context) : context;
    state.virtualMachine = virtualMachine;
    state.values = [NSMapTable strongToWeakObjectsMapTable];
    state.objectsByIdentity = [NSMapTable strongToWeakObjectsMapTable];
    state.objectiveCValues = [NSMapTable
        mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                  valueOptions:NSPointerFunctionsWeakMemory];
    state.intrinsicsRef = ZJSCaptureContextIntrinsics(state.context);
    __weak JSContext *weakContext = self;
    state.exceptionHandler = ^(JSContext *callbackContext, JSValue *exception) {
        JSContext *target = weakContext ?: callbackContext;
        if (target)
            [ZJSCtxState(target) setExceptionValue:exception];
    };
    objc_setAssociatedObject(self, ZJSContextStateKey, state,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @synchronized([JSContext class]) {
        [ZJSContexts() setObject:self forKey:ZJSPointerKey(state.context)];
    }
    return self;
}

+ (JSContext *)contextWithJSGlobalContextRef:(JSGlobalContextRef)context
{
    if (!context)
        return nil;
    @synchronized([JSContext class]) {
        JSContext *existing = [ZJSContexts() objectForKey:ZJSPointerKey(context)];
        if (existing)
            return existing;
        JSVirtualMachine *virtualMachine = ZJSVirtualMachineForGroup(JSContextGetGroup(context));
        return [[JSContext alloc] zjs_initWithContext:context
                                      virtualMachine:virtualMachine
                                              retain:YES];
    }
}

- (JSGlobalContextRef)JSGlobalContextRef { return ZJSCtxState(self).context; }
- (JSVirtualMachine *)virtualMachine { return ZJSCtxState(self).virtualMachine; }

- (JSValue *)evaluateScript:(NSString *)script
{
    return [self evaluateScript:script withSourceURL:nil];
}

- (JSValue *)evaluateScript:(NSString *)script withSourceURL:(NSURL *)sourceURL
{
    if (!script)
        return nil;
    JSStringRef url = ZJSStringCreate(sourceURL.absoluteString);
    JSValueRef exception = NULL;
    JSValueRef value = NULL;
    // A script is usually a large UTF-8 bundle: hand the engine its UTF-8
    // bytes in one conversion. A string that does not convert completely
    // (a lone surrogate) takes the exact UTF-16 path instead.
    NSUInteger capacity = [script maximumLengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    char *bytes = capacity ? ZJSBridgeMalloc(capacity) : NULL;
    if (capacity && !bytes) {
        if (url)
            JSStringRelease(url);
        return nil;
    }
    NSUInteger used = 0;
    NSRange remaining = NSMakeRange(0, 0);
    BOOL converted = capacity == 0 || (bytes && [script getBytes:bytes maxLength:capacity usedLength:&used
        encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, script.length) remainingRange:&remaining]
        && remaining.length == 0);
    if (converted) {
        value = ZJSEvaluateScriptUTF8(self.JSGlobalContextRef, bytes, used, NULL, url, 1, &exception);
        free(bytes);
    } else {
        free(bytes);
        JSStringRef source = ZJSStringCreate(script);
        if (!source) {
            if (url)
                JSStringRelease(url);
            return nil;
        }
        value = JSEvaluateScript(self.JSGlobalContextRef, source, NULL, url, 1, &exception);
        JSStringRelease(source);
    }
    if (url)
        JSStringRelease(url);
    if (exception) {
        [self zjs_recordException:exception];
        return nil;
    }
    return [JSValue valueWithJSValueRef:value inContext:self];
}

- (void)zjs_recordException:(JSValueRef)exception
{
    JSValue *wrapped = [JSValue valueWithJSValueRef:exception inContext:self];
    ZJSContextState *state = ZJSCtxState(self);
    if (state.exceptionHandler)
        state.exceptionHandler(self, wrapped);
}

- (JSValue *)globalObject
{
    return [JSValue valueWithJSValueRef:JSContextGetGlobalObject(self.JSGlobalContextRef)
                              inContext:self];
}

- (JSValue *)exception
{
    JSValueRef ref = ZJSCtxState(self).exceptionRef;
    return ref ? [JSValue valueWithJSValueRef:ref inContext:self] : nil;
}
- (void)setException:(JSValue *)exception { [ZJSCtxState(self) setExceptionValue:exception]; }
- (void (^)(JSContext *, JSValue *))exceptionHandler { return ZJSCtxState(self).exceptionHandler; }
- (void)setExceptionHandler:(void (^)(JSContext *, JSValue *))handler { ZJSCtxState(self).exceptionHandler = handler; }

- (NSString *)name
{
    JSStringRef name = JSGlobalContextCopyName(self.JSGlobalContextRef);
    NSString *result = ZJSStringCopy(name);
    if (name)
        JSStringRelease(name);
    return result;
}

- (void)setName:(NSString *)name
{
    if (!name) {
        JSGlobalContextSetName(self.JSGlobalContextRef, NULL);
        return;
    }
    JSStringRef string = ZJSStringCreate(name);
    if (!string)
        return;
    JSGlobalContextSetName(self.JSGlobalContextRef, string);
    JSStringRelease(string);
}

- (BOOL)isInspectable { return JSGlobalContextIsInspectable(self.JSGlobalContextRef); }
- (void)setInspectable:(BOOL)inspectable { JSGlobalContextSetInspectable(self.JSGlobalContextRef, inspectable); }

- (JSValue *)objectForKeyedSubscript:(id)key
{
    JSValue *keyValue = [JSValue valueWithObject:key inContext:self];
    if (!keyValue)
        return nil;
    JSValueRef exception = NULL;
    JSValueRef value = JSObjectGetPropertyForKey(self.JSGlobalContextRef,
                                                 JSContextGetGlobalObject(self.JSGlobalContextRef),
                                                 keyValue.JSValueRef, &exception);
    if (exception) {
        [self zjs_recordException:exception];
        return nil;
    }
    return [JSValue valueWithJSValueRef:value inContext:self];
}

- (void)setObject:(id)object forKeyedSubscript:(NSObject<NSCopying> *)key
{
    JSValue *keyValue = [JSValue valueWithObject:key inContext:self];
    JSValue *objectValue = [JSValue valueWithObject:object inContext:self];
    if (!keyValue || !objectValue)
        return;
    JSValueRef exception = NULL;
    JSObjectSetPropertyForKey(self.JSGlobalContextRef,
                              JSContextGetGlobalObject(self.JSGlobalContextRef),
                              keyValue.JSValueRef, objectValue.JSValueRef, 0, &exception);
    if (exception)
        [self zjs_recordException:exception];
}

@end

@implementation JSValue

- (instancetype)zjs_initWithValue:(JSValueRef)value
                          context:(JSContext *)context
                      identityKey:(NSNumber *)identityKey
{
    self = [super init];
    if (!self || !value || !context || !ZJSValueProtect(context.JSGlobalContextRef, value))
        return nil;
    ZJSValueState *state = [ZJSValueState new];
    state.value = value;
    state.context = context;
    state.identityKey = identityKey;
    objc_setAssociatedObject(self, ZJSValueStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return self;
}

+ (JSValue *)valueWithJSValueRef:(JSValueRef)value inContext:(JSContext *)context
{
    if (!value || !context)
        return nil;
    ZJSContextState *state = ZJSCtxState(context);
    if (!state)
        return nil;
    NSValue *refKey = ZJSPointerKey(value);
    @synchronized(state) {
        JSValue *existing = [state.values objectForKey:refKey];
        if (existing)
            return existing;
        uint64_t identity = ZJSValueObjectIdentity(context.JSGlobalContextRef, value);
        NSNumber *identityKey = identity ? @(identity) : nil;
        if (identityKey) {
            JSValue *candidate = [state.objectsByIdentity objectForKey:identityKey];
            if (candidate) {
                [state.values setObject:candidate forKey:refKey];
                ZJSValueState *candidateState = ZJSValState(candidate);
                if (candidateState) {
                    if (!candidateState.aliasKeys)
                        candidateState.aliasKeys = [NSMutableArray array];
                    // Deduplicate and bound aliasKeys so repeated boxing cannot
                    // grow aliasKeys without bound (#309).
                    if (![candidateState.aliasKeys containsObject:refKey]) {
                        static const NSUInteger kMaxAliasKeys = 64;
                        while (candidateState.aliasKeys.count >= kMaxAliasKeys) {
                            NSValue *evicted = candidateState.aliasKeys.firstObject;
                            [candidateState.aliasKeys removeObjectAtIndex:0];
                            if (evicted && ![evicted isEqual:ZJSPointerKey(candidateState.value)])
                                [state.values removeObjectForKey:evicted];
                        }
                        [candidateState.aliasKeys addObject:refKey];
                    }
                }
                return candidate;
            }
        }
        JSValue *result = [[JSValue alloc] zjs_initWithValue:value
                                                     context:context
                                                 identityKey:identityKey];
        if (!result)
            return nil;
        [state.values setObject:result forKey:refKey];
        if (identityKey)
            [state.objectsByIdentity setObject:result forKey:identityKey];
        return result;
    }
}

- (JSValueRef)JSValueRef { return ZJSValState(self).value; }
- (JSContext *)context { return ZJSValState(self).context; }

+ (JSValue *)valueWithUndefinedInContext:(JSContext *)context { return [self valueWithJSValueRef:JSValueMakeUndefined(context.JSGlobalContextRef) inContext:context]; }
+ (JSValue *)valueWithNullInContext:(JSContext *)context { return [self valueWithJSValueRef:JSValueMakeNull(context.JSGlobalContextRef) inContext:context]; }
+ (JSValue *)valueWithBool:(BOOL)value inContext:(JSContext *)context { return [self valueWithJSValueRef:JSValueMakeBoolean(context.JSGlobalContextRef, value) inContext:context]; }
+ (JSValue *)valueWithDouble:(double)value inContext:(JSContext *)context { return [self valueWithJSValueRef:JSValueMakeNumber(context.JSGlobalContextRef, value) inContext:context]; }
+ (JSValue *)valueWithInt32:(int32_t)value inContext:(JSContext *)context { return [self valueWithDouble:value inContext:context]; }
+ (JSValue *)valueWithUInt32:(uint32_t)value inContext:(JSContext *)context { return [self valueWithDouble:value inContext:context]; }

+ (JSValue *)valueWithNewObjectInContext:(JSContext *)context
{
    return [self valueWithJSValueRef:JSObjectMake(context.JSGlobalContextRef, NULL, NULL)
                             inContext:context];
}

+ (JSValue *)valueWithNewArrayInContext:(JSContext *)context
{
    JSValueRef exception = NULL;
    JSObjectRef value = JSObjectMakeArray(context.JSGlobalContextRef, 0, NULL, &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:value inContext:context];
}

+ (JSValue *)valueWithNewRegularExpressionFromPattern:(NSString *)pattern
                                                flags:(NSString *)flags
                                            inContext:(JSContext *)context
{
    JSValue *patternValue = [self valueWithObject:pattern inContext:context];
    JSValue *flagsValue = [self valueWithObject:flags inContext:context];
    if (!patternValue || !flagsValue)
        return nil;
    JSValueRef arguments[] = { patternValue.JSValueRef, flagsValue.JSValueRef };
    JSValueRef exception = NULL;
    JSObjectRef value = JSObjectMakeRegExp(context.JSGlobalContextRef, 2, arguments, &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:value inContext:context];
}

+ (JSValue *)valueWithNewErrorFromMessage:(NSString *)message inContext:(JSContext *)context
{
    JSValue *messageValue = [self valueWithObject:message inContext:context];
    if (!messageValue)
        return nil;
    JSValueRef argument = messageValue.JSValueRef;
    JSValueRef exception = NULL;
    JSObjectRef value = JSObjectMakeError(context.JSGlobalContextRef, 1, &argument, &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:value inContext:context];
}

+ (JSValue *)valueWithNewPromiseInContext:(JSContext *)context
                             fromExecutor:(void (^)(JSValue *, JSValue *))callback
{
    if (!context || !callback)
        return nil;
    JSObjectRef resolveRef = NULL;
    JSObjectRef rejectRef = NULL;
    JSValueRef exception = NULL;
    JSObjectRef promiseRef = JSObjectMakeDeferredPromise(context.JSGlobalContextRef,
                                                         &resolveRef, &rejectRef,
                                                         &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }

    JSValue *promise = [self valueWithJSValueRef:promiseRef inContext:context];
    JSValue *resolve = [self valueWithJSValueRef:resolveRef inContext:context];
    JSValue *reject = [self valueWithJSValueRef:rejectRef inContext:context];
    if (!promise || !resolve || !reject)
        return nil;
    NSMutableDictionary *threadDictionary = NSThread.currentThread.threadDictionary;
    ZJSCallbackState *previousState = threadDictionary[ZJSCallbackStateThreadKey];
    ZJSCallbackState *callbackState = [ZJSCallbackState new];
    callbackState.context = context;
    callbackState.thisValue = promise;
    callbackState.arguments = @[ resolve, reject ];

    JSValue *previousException = context.exception;
    context.exception = nil;
    @try {
        threadDictionary[ZJSCallbackStateThreadKey] = callbackState;
        callback(resolve, reject);
    } @catch (NSException *nativeException) {
        context.exception = [self valueWithNewErrorFromMessage:nativeException.reason ?: @"Objective-C exception"
                                                     inContext:context];
    } @finally {
        if (previousState)
            threadDictionary[ZJSCallbackStateThreadKey] = previousState;
        else
            [threadDictionary removeObjectForKey:ZJSCallbackStateThreadKey];
    }

    JSValue *callbackException = context.exception;
    context.exception = previousException;
    if (callbackException)
        [reject callWithArguments:@[ callbackException ]];
    return promise;
}

+ (JSValue *)valueWithNewPromiseResolvedWithResult:(id)result inContext:(JSContext *)context
{
    return [self valueWithNewPromiseInContext:context
                                 fromExecutor:^(JSValue *resolve, JSValue *reject) {
                                     (void)reject;
                                     JSValue *converted = [self valueWithObject:result inContext:context];
                                     // Abort early if conversion threw so valueWithNewPromiseInContext
                                     // rejects the promise with context.exception (#375).
                                     if (context.exception)
                                         return;
                                     if (!converted)
                                         converted = [self valueWithUndefinedInContext:context];
                                     if (converted)
                                         [resolve callWithArguments:@[ converted ]];
                                 }];
}

+ (JSValue *)valueWithNewPromiseRejectedWithReason:(id)reason inContext:(JSContext *)context
{
    return [self valueWithNewPromiseInContext:context
                                 fromExecutor:^(JSValue *resolve, JSValue *reject) {
                                     (void)resolve;
                                     JSValue *converted = [self valueWithObject:reason inContext:context];
                                     if (context.exception)
                                         return;
                                     if (!converted)
                                         converted = [self valueWithUndefinedInContext:context];
                                     if (converted)
                                         [reject callWithArguments:@[ converted ]];
                                 }];
}

+ (JSValue *)valueWithNewSymbolFromDescription:(NSString *)description inContext:(JSContext *)context
{
    JSStringRef string = description ? ZJSStringCreate(description) : NULL;
    if (description && !string)
        return nil;
    JSValueRef value = JSValueMakeSymbol(context.JSGlobalContextRef, string);
    if (string)
        JSStringRelease(string);
    return [self valueWithJSValueRef:value inContext:context];
}

+ (JSValue *)valueWithNewBigIntFromString:(NSString *)string inContext:(JSContext *)context
{
    JSStringRef characters = ZJSStringCreate(string);
    if (!characters)
        return nil;
    JSValueRef exception = NULL;
    JSValueRef value = JSBigIntCreateWithString(context.JSGlobalContextRef, characters, &exception);
    JSStringRelease(characters);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:value inContext:context];
}

+ (JSValue *)valueWithNewBigIntFromInt64:(int64_t)value inContext:(JSContext *)context
{
    JSValueRef exception = NULL;
    JSValueRef result = JSBigIntCreateWithInt64(context.JSGlobalContextRef, value, &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:result inContext:context];
}

+ (JSValue *)valueWithNewBigIntFromUInt64:(uint64_t)value inContext:(JSContext *)context
{
    JSValueRef exception = NULL;
    JSValueRef result = JSBigIntCreateWithUInt64(context.JSGlobalContextRef, value, &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:result inContext:context];
}

+ (JSValue *)valueWithNewBigIntFromDouble:(double)value inContext:(JSContext *)context
{
    JSValueRef exception = NULL;
    JSValueRef result = JSBigIntCreateWithDouble(context.JSGlobalContextRef, value, &exception);
    if (exception) {
        [context zjs_recordException:exception];
        return nil;
    }
    return [self valueWithJSValueRef:result inContext:context];
}

static NSValue *ZJSObjectiveCIdentityKey(id object)
{
    return [NSValue valueWithPointer:(__bridge const void *)object];
}

static JSValue *ZJSValueFromObject(id object, JSContext *context,
                                   NSMutableDictionary<NSValue *, JSValue *> *seen)
{
    if ([object isKindOfClass:[JSValue class]]) {
        JSValue *value = object;
        if (value.context.virtualMachine != context.virtualMachine)
            [NSException raise:NSInvalidArgumentException format:@"JSValue belongs to a different JSVirtualMachine"];
        if (value.context == context)
            return value;
        return [JSValue valueWithJSValueRef:value.JSValueRef inContext:context];
    }
    if (!object)
        return [JSValue valueWithUndefinedInContext:context];
    if (object == [NSNull null])
        return [JSValue valueWithNullInContext:context];
    if ([object isKindOfClass:[NSString class]]) {
        JSStringRef string = ZJSStringCreate(object);
        if (!string)
            return nil;
        JSValue *value = [JSValue valueWithJSValueRef:JSValueMakeString(context.JSGlobalContextRef, string)
                                            inContext:context];
        JSStringRelease(string);
        return value;
    }
    if ([object isKindOfClass:[NSNumber class]]) {
        if (CFGetTypeID((__bridge CFTypeRef)object) == CFBooleanGetTypeID())
            return [JSValue valueWithBool:[object boolValue] inContext:context];
        return [JSValue valueWithDouble:[object doubleValue] inContext:context];
    }
    if ([object isKindOfClass:[NSDate class]]) {
        JSValueRef argument = JSValueMakeNumber(context.JSGlobalContextRef,
                                                [object timeIntervalSince1970] * 1000.0);
        JSValueRef exception = NULL;
        JSObjectRef date = JSObjectMakeDate(context.JSGlobalContextRef, 1, &argument, &exception);
        if (exception) {
            [context zjs_recordException:exception];
            return nil;
        }
        return [JSValue valueWithJSValueRef:date inContext:context];
    }
    if ([object isKindOfClass:[NSArray class]]) {
        NSValue *key = ZJSObjectiveCIdentityKey(object);
        JSValue *existing = seen[key];
        if (existing)
            return existing;
        JSValueRef exception = NULL;
        JSObjectRef array = JSObjectMakeArray(context.JSGlobalContextRef, 0, NULL, &exception);
        if (exception) {
            [context zjs_recordException:exception];
            return nil;
        }
        JSValue *result = [JSValue valueWithJSValueRef:array inContext:context];
        if (!result)
            return nil;
        seen[key] = result;
        NSUInteger count = [object count];
        for (NSUInteger index = 0; index < count; ++index) {
            JSValue *item = ZJSValueFromObject(object[index], context, seen);
            if (!item)
                return nil;
            // Define own data property directly to avoid invoking Array.prototype
            // index setters (#377).
            JSValueRef keyVal = JSValueMakeNumber(context.JSGlobalContextRef, (double)index);
            if (!ZJSDefineOwnDataProperty(context, (JSObjectRef)result.JSValueRef,
                                          keyVal, item.JSValueRef, &exception)) {
                if (exception)
                    [context zjs_recordException:exception];
                return nil;
            }
        }
        return result;
    }
    if ([object isKindOfClass:[NSDictionary class]]) {
        NSValue *key = ZJSObjectiveCIdentityKey(object);
        JSValue *existing = seen[key];
        if (existing)
            return existing;
        JSObjectRef dictionary = JSObjectMake(context.JSGlobalContextRef, NULL, NULL);
        JSValue *result = [JSValue valueWithJSValueRef:dictionary inContext:context];
        if (!result)
            return nil;
        seen[key] = result;
        for (id property in object) {
            if (![property isKindOfClass:[NSString class]])
                continue;
            JSValue *item = ZJSValueFromObject(object[property], context, seen);
            if (!item)
                return nil;
            JSStringRef name = ZJSStringCreate(property);
            if (!name)
                return nil;
            JSValueRef keyVal = JSValueMakeString(context.JSGlobalContextRef, name);
            JSStringRelease(name);
            JSValueRef exception = NULL;
            // Define own data property directly so `__proto__` and Object.prototype
            // setters cannot be triggered (#377).
            if (!ZJSDefineOwnDataProperty(context, (JSObjectRef)result.JSValueRef,
                                          keyVal, item.JSValueRef, &exception)) {
                if (exception)
                    [context zjs_recordException:exception];
                return nil;
            }
        }
        return result;
    }
    ZJSContextState *contextState = ZJSCtxState(context);
    @synchronized(contextState) {
        JSValue *existing = [contextState.objectiveCValues objectForKey:object];
        if (existing)
            return existing;
    }
    ZJSHostObjectRecord *record = [ZJSHostObjectRecord new];
    record.object = object;
    void *privateData = (void *)CFBridgingRetain(record);
    if (ZJSBridgeShouldFail()) {
        CFBridgingRelease(privateData);
        return nil;
    }
    BOOL isBlock = ZJSIsBlock(object);
    BOOL isClass = object_isClass(object);
    JSClassRef wrapperClass = isBlock
        ? ZJSBlockObjectClass()
        : (isClass ? ZJSClassObjectClass() : ZJSOpaqueObjectClass());
    JSObjectRef wrapped = JSObjectMake(context.JSGlobalContextRef,
                                       wrapperClass, privateData);
    if (!wrapped) {
        CFBridgingRelease(privateData);
        return nil;
    }
    // Wrap and protect wrapped before looking up Function.prototype so a moving
    // GC triggered during lookup cannot collect or relocate it unrooted.
    JSValue *result = [JSValue valueWithJSValueRef:wrapped inContext:context];
    if (!result)
        return nil;
    if (isBlock || isClass) {
        JSValue *function = [context.globalObject valueForProperty:@"Function"];
        JSValue *prototype = [function valueForProperty:@"prototype"];
        if (prototype)
            JSObjectSetPrototype(context.JSGlobalContextRef, (JSObjectRef)result.JSValueRef,
                                 prototype.JSValueRef);
    }
    if (isClass) {
        JSValue *prototype = [JSValue valueWithNewObjectInContext:context];
        if (prototype) {
            [result setValue:prototype forProperty:@"prototype"];
            [prototype setValue:result forProperty:@"constructor"];
        }
    }
    @synchronized(contextState) {
        JSValue *raced = [contextState.objectiveCValues objectForKey:object];
        if (raced)
            return raced;
        [contextState.objectiveCValues setObject:result forKey:object];
    }
    return result;
}

+ (JSValue *)valueWithObject:(id)object inContext:(JSContext *)context
{
    return ZJSValueFromObject(object, context, [NSMutableDictionary dictionary]);
}

- (BOOL)isUndefined { return JSValueIsUndefined(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isNull { return JSValueIsNull(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isBoolean { return JSValueIsBoolean(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isNumber { return JSValueIsNumber(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isString { return JSValueIsString(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isObject { return JSValueIsObject(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isArray { return JSValueIsArray(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isDate { return JSValueIsDate(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isSymbol { return JSValueIsSymbol(self.context.JSGlobalContextRef, self.JSValueRef); }
- (BOOL)isBigInt { return JSValueIsBigInt(self.context.JSGlobalContextRef, self.JSValueRef); }

- (BOOL)isInstanceOf:(id)object
{
    JSValue *constructor = [JSValue valueWithObject:object inContext:self.context];
    if (!constructor)
        return NO;
    JSValueRef exception = NULL;
    JSObjectRef constructorObject = JSValueToObject(self.context.JSGlobalContextRef,
                                                     constructor.JSValueRef, &exception);
    if (!exception && constructorObject) {
        BOOL result = JSValueIsInstanceOfConstructor(self.context.JSGlobalContextRef,
                                                     self.JSValueRef, constructorObject,
                                                     &exception);
        if (!exception)
            return result;
    }
    if (exception)
        [self.context zjs_recordException:exception];
    return NO;
}

- (BOOL)toBool { return JSValueToBoolean(self.context.JSGlobalContextRef, self.JSValueRef); }

- (double)toDouble
{
    JSValueRef exception = NULL;
    double result = JSValueToNumber(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (int32_t)toInt32
{
    JSValueRef exception = NULL;
    int32_t result = JSValueToInt32(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (uint32_t)toUInt32
{
    JSValueRef exception = NULL;
    uint32_t result = JSValueToUInt32(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (int64_t)toInt64
{
    JSValueRef exception = NULL;
    int64_t result = JSValueToInt64(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (uint64_t)toUInt64
{
    JSValueRef exception = NULL;
    uint64_t result = JSValueToUInt64(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (NSString *)toString
{
    JSValueRef exception = NULL;
    JSStringRef string = JSValueToStringCopy(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception) {
        [self.context zjs_recordException:exception];
        return nil;
    }
    NSString *result = ZJSStringCopy(string);
    if (string)
        JSStringRelease(string);
    return result;
}

- (NSNumber *)toNumber
{
    if (self.isBoolean)
        return @([self toBool]);
    JSValueRef exception = NULL;
    double result = JSValueToNumber(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception) {
        [self.context zjs_recordException:exception];
        return nil;
    }
    return @(result);
}
static id ZJSObjectFromValue(JSValue *value, ZJSObjectConversionState *state);

static NSArray *ZJSArrayFromValue(JSValue *value,
                                  ZJSObjectConversionState *state)
{
    if (value.isUndefined || value.isNull)
        return nil;
    if (!value.isObject) {
        JSValue *error = [JSValue valueWithNewErrorFromMessage:@"Cannot convert a non-object to NSArray"
                                                     inContext:value.context];
        [value.context zjs_recordException:error.JSValueRef];
        return nil;
    }
    id existing = [state objectForValue:value];
    if (existing)
        return existing;
    JSContext *context = value.context;
    JSValue *previousException = context.exception;
    context.exception = nil;
    JSValue *lengthValue = [value valueForProperty:@"length"];
    if (context.exception)
        return nil;
    if (!lengthValue) {
        context.exception = previousException;
        return nil;
    }
    NSUInteger count = [lengthValue toUInt32];
    if (context.exception)
        return nil;
    NSUInteger capacity = count > 1024 ? 1024 : count;
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:capacity];
    [state recordValue:value object:result];
    for (NSUInteger index = 0; index < count; ++index) {
        JSValue *element = [value valueAtIndex:index];
        if (context.exception)
            return nil;
        id item = element ? ZJSObjectFromValue(element, state) : nil;
        if (context.exception)
            return nil;
        [result addObject:item ?: NSNull.null];
    }
    context.exception = previousException;
    return result;
}

static NSDictionary *ZJSDictionaryFromValue(JSValue *value,
                                             ZJSObjectConversionState *state)
{
    if (value.isUndefined || value.isNull)
        return nil;
    JSObjectRef object = ZJSObjectForValue(value);
    if (!object)
        return nil;
    id existing = [state objectForValue:value];
    if (existing)
        return existing;
    JSContext *context = value.context;
    JSValue *previousException = context.exception;
    context.exception = nil;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    [state recordValue:value object:result];
    JSPropertyNameArrayRef names = JSObjectCopyPropertyNames(context.JSGlobalContextRef,
                                                            object);
    if (!names) {
        context.exception = previousException;
        return nil;
    }
    size_t count = JSPropertyNameArrayGetCount(names);
    for (size_t index = 0; index < count; ++index) {
        JSStringRef name = JSPropertyNameArrayGetNameAtIndex(names, index);
        JSValueRef exception = NULL;
        JSValueRef property = JSObjectGetProperty(context.JSGlobalContextRef,
                                                  object, name, &exception);
        if (exception) {
            JSPropertyNameArrayRelease(names);
            [context zjs_recordException:exception];
            return nil;
        }
        NSString *propertyName = ZJSStringCopy(name);
        if (!propertyName)
            continue;
        JSValue *propertyValue = [JSValue valueWithJSValueRef:property inContext:context];
        id item = propertyValue ? ZJSObjectFromValue(propertyValue, state) : nil;
        if (context.exception) {
            JSPropertyNameArrayRelease(names);
            return nil;
        }
        result[propertyName] = item ?: NSNull.null;
    }
    JSPropertyNameArrayRelease(names);
    context.exception = previousException;
    return result;
}

static id ZJSObjectFromValue(JSValue *value, ZJSObjectConversionState *state)
{
    if (value.isUndefined)
        return nil;
    if (value.isNull)
        return NSNull.null;
    if (value.isBoolean)
        return @([value toBool]);
    if (value.isNumber)
        return [value toNumber];
    if (value.isString)
        return [value toString];
    ZJSHostObjectRecord *hostRecord = ZJSHostRecord(value);
    if (hostRecord)
        return hostRecord.object;
    if (value.isDate)
        return [value toDate];
    if (value.isArray)
        return ZJSArrayFromValue(value, state);
    if (value.isObject)
        return ZJSDictionaryFromValue(value, state);
    return nil;
}

- (id)toObject
{
    return ZJSObjectFromValue(self, [ZJSObjectConversionState new]);
}

- (id)toObjectOfClass:(Class)expectedClass
{
    id result = self.toObject;
    return [result isKindOfClass:expectedClass] ? result : nil;
}

- (NSDate *)toDate
{
    if (self.isUndefined || self.isNull)
        return nil;
    JSValueRef exception = NULL;
    double ms = JSValueToNumber(self.context.JSGlobalContextRef, self.JSValueRef, &exception);
    if (exception) {
        [self.context zjs_recordException:exception];
        return nil;
    }
    if (isnan(ms))
        return nil;
    return [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
}

- (NSArray *)toArray
{
    return ZJSArrayFromValue(self, [ZJSObjectConversionState new]);
}

- (NSDictionary *)toDictionary
{
    return ZJSDictionaryFromValue(self, [ZJSObjectConversionState new]);
}

- (BOOL)isEqualToObject:(id)object
{
    JSValue *other = [JSValue valueWithObject:object inContext:self.context];
    if (!other)
        return NO;
    return JSValueIsStrictEqual(self.context.JSGlobalContextRef, self.JSValueRef, other.JSValueRef);
}

- (BOOL)isEqualWithTypeCoercionToObject:(id)object
{
    JSValue *other = [JSValue valueWithObject:object inContext:self.context];
    if (!other)
        return NO;
    JSValueRef exception = NULL;
    BOOL result = JSValueIsEqual(self.context.JSGlobalContextRef, self.JSValueRef,
                                 other.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

static JSObjectRef ZJSObjectForValue(JSValue *value)
{
    if (!value)
        return NULL;
    JSValueRef exception = NULL;
    JSObjectRef object = JSValueToObject(value.context.JSGlobalContextRef,
                                         value.JSValueRef, &exception);
    if (exception) {
        [value.context zjs_recordException:exception];
        return NULL;
    }
    return object;
}

static JSValueRef *ZJSCreateArguments(NSArray *arguments, JSContext *context,
                                      size_t *count,
                                      NSMutableArray<JSValue *> *__autoreleasing *retainedOut,
                                      BOOL *conversionFailedOut)
{
    *count = arguments ? arguments.count : 0;
    if (retainedOut)
        *retainedOut = nil;
    if (conversionFailedOut)
        *conversionFailedOut = NO;
    if (!*count)
        return NULL;
    JSValueRef *values = ZJSBridgeCalloc(*count, sizeof(JSValueRef));
    if (!values)
        [NSException raise:NSMallocException format:@"Unable to allocate Objective-C bridge arguments"];
    NSMutableArray<JSValue *> *retained = [NSMutableArray arrayWithCapacity:*count > 1024 ? 1024 : *count];
    @try {
        for (size_t index = 0; index < *count; ++index) {
            JSValue *converted = [JSValue valueWithObject:arguments[index] inContext:context];
            if (!converted) {
                // Abort invocation rather than silently substituting undefined (#380).
                free(values);
                *count = 0;
                if (conversionFailedOut)
                    *conversionFailedOut = YES;
                return NULL;
            }
            [retained addObject:converted];
            values[index] = converted.JSValueRef;
        }
    } @catch (id exception) {
        free(values);
        @throw exception;
    }
    if (retainedOut)
        *retainedOut = retained;
    return values;
}

- (JSValue *)callWithArguments:(NSArray *)arguments
{
    JSObjectRef function = ZJSObjectForValue(self);
    if (!function)
        return nil;
    size_t count = 0;
    JSValueRef *values = NULL;
    NSMutableArray<JSValue *> *retained = nil;
    BOOL conversionFailed = NO;
    @try {
        values = ZJSCreateArguments(arguments, self.context, &count, &retained, &conversionFailed);
        if (conversionFailed)
            return nil;
        JSValueRef exception = NULL;
        JSValueRef result = JSObjectCallAsFunction(self.context.JSGlobalContextRef,
                                                   function, NULL, count, values,
                                                   &exception);
        if (exception) {
            [self.context zjs_recordException:exception];
            return nil;
        }
        return [JSValue valueWithJSValueRef:result inContext:self.context];
    } @finally {
        [retained removeAllObjects];
        free(values);
    }
}

- (JSValue *)constructWithArguments:(NSArray *)arguments
{
    JSObjectRef constructor = ZJSObjectForValue(self);
    if (!constructor)
        return nil;
    size_t count = 0;
    JSValueRef *values = NULL;
    NSMutableArray<JSValue *> *retained = nil;
    BOOL conversionFailed = NO;
    @try {
        values = ZJSCreateArguments(arguments, self.context, &count, &retained, &conversionFailed);
        if (conversionFailed)
            return nil;
        JSValueRef exception = NULL;
        JSObjectRef result = JSObjectCallAsConstructor(self.context.JSGlobalContextRef,
                                                       constructor, count, values,
                                                       &exception);
        if (exception) {
            [self.context zjs_recordException:exception];
            return nil;
        }
        return [JSValue valueWithJSValueRef:result inContext:self.context];
    } @finally {
        [retained removeAllObjects];
        free(values);
    }
}

- (JSValue *)invokeMethod:(NSString *)method withArguments:(NSArray *)arguments
{
    JSValue *functionValue = [self valueForProperty:method];
    JSObjectRef function = ZJSObjectForValue(functionValue);
    JSObjectRef thisObject = ZJSObjectForValue(self);
    if (!function || !thisObject)
        return nil;
    size_t count = 0;
    JSValueRef *values = NULL;
    NSMutableArray<JSValue *> *retained = nil;
    BOOL conversionFailed = NO;
    @try {
        values = ZJSCreateArguments(arguments, self.context, &count, &retained, &conversionFailed);
        if (conversionFailed)
            return nil;
        JSValueRef exception = NULL;
        JSValueRef result = JSObjectCallAsFunction(self.context.JSGlobalContextRef,
                                                   function, thisObject, count, values,
                                                   &exception);
        if (exception) {
            [self.context zjs_recordException:exception];
            return nil;
        }
        return [JSValue valueWithJSValueRef:result inContext:self.context];
    } @finally {
        [retained removeAllObjects];
        free(values);
    }
}

- (JSValue *)valueForProperty:(JSValueProperty)property
{
    JSObjectRef object = ZJSObjectForValue(self);
    if (!object)
        return nil;
    JSValue *key = [JSValue valueWithObject:property inContext:self.context];
    if (!key)
        return nil;
    JSValueRef exception = NULL;
    JSValueRef result = JSObjectGetPropertyForKey(self.context.JSGlobalContextRef,
                                                  object, key.JSValueRef, &exception);
    if (exception) {
        [self.context zjs_recordException:exception];
        return nil;
    }
    return [JSValue valueWithJSValueRef:result inContext:self.context];
}

- (void)setValue:(id)value forProperty:(JSValueProperty)property
{
    JSObjectRef object = ZJSObjectForValue(self);
    if (!object)
        return;
    JSValue *key = [JSValue valueWithObject:property inContext:self.context];
    JSValue *converted = [JSValue valueWithObject:value inContext:self.context];
    if (!key || !converted)
        return;
    JSValueRef exception = NULL;
    JSObjectSetPropertyForKey(self.context.JSGlobalContextRef, object,
                              key.JSValueRef, converted.JSValueRef,
                              kJSPropertyAttributeNone, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
}

- (BOOL)deleteProperty:(JSValueProperty)property
{
    JSObjectRef object = ZJSObjectForValue(self);
    if (!object)
        return NO;
    JSValue *key = [JSValue valueWithObject:property inContext:self.context];
    if (!key)
        return NO;
    JSValueRef exception = NULL;
    BOOL result = JSObjectDeletePropertyForKey(self.context.JSGlobalContextRef,
                                               object, key.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (BOOL)hasProperty:(JSValueProperty)property
{
    JSObjectRef object = ZJSObjectForValue(self);
    if (!object)
        return NO;
    JSValue *key = [JSValue valueWithObject:property inContext:self.context];
    if (!key)
        return NO;
    JSValueRef exception = NULL;
    BOOL result = JSObjectHasPropertyForKey(self.context.JSGlobalContextRef,
                                            object, key.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (void)defineProperty:(JSValueProperty)property descriptor:(id)descriptor
{
    if (!property || !descriptor)
        return;
    JSValue *object = self.context.globalObject;
    JSValue *objectConstructor = [object valueForProperty:@"Object"];
    JSValue *defineProperty = [objectConstructor valueForProperty:@"defineProperty"];
    if (!defineProperty)
        return;
    [defineProperty callWithArguments:@[ self, property, descriptor ]];
}

- (JSValue *)valueAtIndex:(NSUInteger)index
{
    if (index > UINT32_MAX)
        return [self valueForProperty:[NSString stringWithFormat:@"%lu", (unsigned long)index]];
    JSObjectRef object = ZJSObjectForValue(self);
    if (!object)
        return nil;
    JSValueRef exception = NULL;
    JSValueRef result = JSObjectGetPropertyAtIndex(self.context.JSGlobalContextRef,
                                                   object, (unsigned)index, &exception);
    if (exception) {
        [self.context zjs_recordException:exception];
        return nil;
    }
    return [JSValue valueWithJSValueRef:result inContext:self.context];
}

- (void)setValue:(id)value atIndex:(NSUInteger)index
{
    if (index > UINT32_MAX) {
        [self setValue:value forProperty:[NSString stringWithFormat:@"%lu", (unsigned long)index]];
        return;
    }
    JSObjectRef object = ZJSObjectForValue(self);
    if (!object)
        return;
    JSValue *converted = [JSValue valueWithObject:value inContext:self.context];
    if (!converted)
        return;
    JSValueRef exception = NULL;
    JSObjectSetPropertyAtIndex(self.context.JSGlobalContextRef, object,
                               (unsigned)index, converted.JSValueRef, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
}

- (JSValue *)objectForKeyedSubscript:(id)key { return [self valueForProperty:key]; }
- (JSValue *)objectAtIndexedSubscript:(NSUInteger)index { return [self valueAtIndex:index]; }
- (void)setObject:(id)object forKeyedSubscript:(id)key { [self setValue:object forProperty:key]; }
- (void)setObject:(id)object atIndexedSubscript:(NSUInteger)index { [self setValue:object atIndex:index]; }

+ (JSValue *)valueWithPoint:(CGPoint)point inContext:(JSContext *)context
{
    JSValue *value = [self valueWithNewObjectInContext:context];
    [value setValue:@(point.x) forProperty:@"x"];
    [value setValue:@(point.y) forProperty:@"y"];
    return value;
}

+ (JSValue *)valueWithRange:(NSRange)range inContext:(JSContext *)context
{
    JSValue *value = [self valueWithNewObjectInContext:context];
    [value setValue:@(range.location) forProperty:@"location"];
    [value setValue:@(range.length) forProperty:@"length"];
    return value;
}

+ (JSValue *)valueWithRect:(CGRect)rect inContext:(JSContext *)context
{
    JSValue *value = [self valueWithNewObjectInContext:context];
    [value setValue:@(rect.origin.x) forProperty:@"x"];
    [value setValue:@(rect.origin.y) forProperty:@"y"];
    [value setValue:@(rect.size.width) forProperty:@"width"];
    [value setValue:@(rect.size.height) forProperty:@"height"];
    return value;
}

+ (JSValue *)valueWithSize:(CGSize)size inContext:(JSContext *)context
{
    JSValue *value = [self valueWithNewObjectInContext:context];
    [value setValue:@(size.width) forProperty:@"width"];
    [value setValue:@(size.height) forProperty:@"height"];
    return value;
}

/// Read a numeric property for CGPoint/CGSize/CGRect/NSRange conversion:
/// returns NAN on nil or exception and short-circuits subsequent reads (#379).
static double ZJSReadNumericProperty(JSValue *target, NSString *name, BOOL *failed)
{
    if (*failed)
        return NAN;
    JSContext *context = target.context;
    JSValue *previousException = context.exception;
    context.exception = nil;
    JSValue *prop = [target valueForProperty:name];
    if (context.exception) {
        *failed = YES;
        return NAN;
    }
    if (!prop) {
        context.exception = previousException;
        *failed = YES;
        return NAN;
    }
    double result = [prop toDouble];
    if (context.exception) {
        *failed = YES;
        return NAN;
    }
    context.exception = previousException;
    return result;
}

- (CGPoint)toPoint
{
    BOOL failed = NO;
    double x = ZJSReadNumericProperty(self, @"x", &failed);
    double y = ZJSReadNumericProperty(self, @"y", &failed);
    return CGPointMake(x, y);
}

static NSUInteger ZJSNSUIntegerFromDouble(double value)
{
    if (!isfinite(value) || value <= 0.0)
        return 0;
    if (value >= 18446744073709551616.0)
        return NSUIntegerMax;
    return (NSUInteger)value;
}

- (NSRange)toRange
{
    BOOL failed = NO;
    double loc = ZJSReadNumericProperty(self, @"location", &failed);
    double len = ZJSReadNumericProperty(self, @"length", &failed);
    return NSMakeRange(ZJSNSUIntegerFromDouble(loc), ZJSNSUIntegerFromDouble(len));
}

- (CGRect)toRect
{
    BOOL failed = NO;
    double x = ZJSReadNumericProperty(self, @"x", &failed);
    double y = ZJSReadNumericProperty(self, @"y", &failed);
    double w = ZJSReadNumericProperty(self, @"width", &failed);
    double h = ZJSReadNumericProperty(self, @"height", &failed);
    return CGRectMake(x, y, w, h);
}

- (CGSize)toSize
{
    BOOL failed = NO;
    double w = ZJSReadNumericProperty(self, @"width", &failed);
    double h = ZJSReadNumericProperty(self, @"height", &failed);
    return CGSizeMake(w, h);
}

- (JSRelationCondition)compareJSValue:(JSValue *)other
{
    if (!other)
        return kJSRelationConditionUndefined;
    if (other.context.virtualMachine != self.context.virtualMachine)
        [NSException raise:NSInvalidArgumentException format:@"JSValue belongs to a different JSVirtualMachine"];
    JSValueRef exception = NULL;
    JSRelationCondition result = JSValueCompare(self.context.JSGlobalContextRef,
                                                 self.JSValueRef, other.JSValueRef,
                                                 &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (JSRelationCondition)compareInt64:(int64_t)other
{
    JSValueRef exception = NULL;
    JSRelationCondition result = JSValueCompareInt64(self.context.JSGlobalContextRef,
                                                      self.JSValueRef, other, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (JSRelationCondition)compareUInt64:(uint64_t)other
{
    JSValueRef exception = NULL;
    JSRelationCondition result = JSValueCompareUInt64(self.context.JSGlobalContextRef,
                                                       self.JSValueRef, other, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

- (JSRelationCondition)compareDouble:(double)other
{
    JSValueRef exception = NULL;
    JSRelationCondition result = JSValueCompareDouble(self.context.JSGlobalContextRef,
                                                       self.JSValueRef, other, &exception);
    if (exception)
        [self.context zjs_recordException:exception];
    return result;
}

@end
