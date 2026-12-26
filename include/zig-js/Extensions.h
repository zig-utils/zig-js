#ifndef ZIG_JS_EXTENSIONS_H
#define ZIG_JS_EXTENSIONS_H

#include <JavaScriptCore/JavaScript.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Observable variants of JSC's void protection API. */
JS_EXPORT bool ZJSValueProtect(JSContextRef ctx, JSValueRef value);
JS_EXPORT bool ZJSValueUnprotect(JSContextRef ctx, JSValueRef value);

/* Moving-GC-stable numeric identity for an object value, or 0 for non-objects. */
JS_EXPORT uint64_t ZJSValueObjectIdentity(JSContextRef ctx, JSValueRef value);

/* Owner-thread, side-effect-free native brand inspection. No Proxy traps,
 * user getters, jobs, or Promise reactions run. Revoked proxies retain their
 * brand; a Proxy wrapping a Promise is not itself a Promise. Same-group realm
 * handles are accepted; NULL inputs and foreign-group handles return false.
 * These are zig-js extensions, not system JavaScriptCore API declarations. */
JS_EXPORT bool ZJSValueIsPromise(JSContextRef ctx, JSValueRef value);
JS_EXPORT bool ZJSValueIsProxy(JSContextRef ctx, JSValueRef value);

/* Inspection for value printers, also without traps, getters or reactions.
 * ZJSValueGetBrand: which internal slots a value has, as node:util/types
 * reports it; ordinary objects and Arrays are kZJSValueBrandNone.
 * ZJSPromiseGetState: 0 pending, 1 fulfilled, 2 rejected, -1 not a Promise;
 * `result` (optional) receives the settlement value.
 * ZJSProxyGetDetails: [[ProxyTarget]] and [[ProxyHandler]], both null once
 * revoked; false when `value` is not a Proxy.
 * ZJSIteratorPreview: an array of what a Map or Set iterator has yet to
 * produce, without advancing it, or NULL for any other value. An entries()
 * iterator sets `isKeyValue` and lists key, value, key, value...
 * ZJSBlobCopyBytes: a new Uint8Array with a Blob's or File's bytes, or NULL for
 * any other value.
 * ZJSReadableStreamIsDisturbed: whether a ReadableStream was ever read from or
 * cancelled (1 or 0), -1 for any other value.
 * ZJSWeakCollectionGetSize: the entries of a WeakMap or WeakSet, -1 for any
 * other value. */
typedef enum ZJSValueBrand {
    kZJSValueBrandNone = 0,
    kZJSValueBrandProxy = 1,
    kZJSValueBrandPromise = 2,
    kZJSValueBrandDate = 3,
    kZJSValueBrandRegExp = 4,
    kZJSValueBrandError = 5,
    kZJSValueBrandMap = 6,
    kZJSValueBrandSet = 7,
    kZJSValueBrandWeakMap = 8,
    kZJSValueBrandWeakSet = 9,
    kZJSValueBrandMapIterator = 10,
    kZJSValueBrandSetIterator = 11,
    kZJSValueBrandArrayBuffer = 12,
    kZJSValueBrandSharedArrayBuffer = 13,
    kZJSValueBrandDataView = 14,
    kZJSValueBrandInt8Array = 15,
    kZJSValueBrandUint8Array = 16,
    kZJSValueBrandUint8ClampedArray = 17,
    kZJSValueBrandInt16Array = 18,
    kZJSValueBrandUint16Array = 19,
    kZJSValueBrandInt32Array = 20,
    kZJSValueBrandUint32Array = 21,
    kZJSValueBrandFloat16Array = 22,
    kZJSValueBrandFloat32Array = 23,
    kZJSValueBrandFloat64Array = 24,
    kZJSValueBrandBigInt64Array = 25,
    kZJSValueBrandBigUint64Array = 26,
    kZJSValueBrandBooleanObject = 27,
    kZJSValueBrandNumberObject = 28,
    kZJSValueBrandStringObject = 29,
    kZJSValueBrandSymbolObject = 30,
    kZJSValueBrandBigIntObject = 31,
    kZJSValueBrandGenerator = 32,
    kZJSValueBrandArguments = 33,
    kZJSValueBrandModuleNamespace = 34,
    kZJSValueBrandAsyncFunction = 35,
    kZJSValueBrandGeneratorFunction = 36,
    kZJSValueBrandAsyncGeneratorFunction = 37,
} ZJSValueBrand;
JS_EXPORT ZJSValueBrand ZJSValueGetBrand(JSContextRef ctx, JSValueRef value);
JS_EXPORT int ZJSPromiseGetState(JSContextRef ctx, JSValueRef value, JSValueRef* result);
JS_EXPORT bool ZJSProxyGetDetails(JSContextRef ctx, JSValueRef value, JSValueRef* target, JSValueRef* handler);
JS_EXPORT JSValueRef ZJSIteratorPreview(JSContextRef ctx, JSValueRef value, bool* isKeyValue, JSValueRef* exception);
JS_EXPORT JSValueRef ZJSBlobCopyBytes(JSContextRef ctx, JSValueRef value, JSValueRef* exception);
JS_EXPORT int ZJSReadableStreamIsDisturbed(JSContextRef ctx, JSValueRef value);
JS_EXPORT int64_t ZJSWeakCollectionGetSize(JSContextRef ctx, JSValueRef value);

/* A JSValueRef is valid until the native function that created it returns, and
 * beyond that while it is protected; the storage of others is then reused. Refs
 * a host creates outside any native function last as long as the context, unless
 * it opens a scope around the work: closing the scope ends them. Scopes nest.
 * Open returns NULL when the context has no scopes; closing NULL does nothing. */
JS_EXPORT void* ZJSHandleScopeOpen(JSContextRef ctx);
JS_EXPORT void ZJSHandleScopeClose(JSContextRef ctx, void* scope);

/* Standalone precise-GC context and explicit quiescent compaction. The current
 * pointer-free baseline JIT may remain enabled; live native frames fail closed. */
JS_EXPORT JSGlobalContextRef ZJSGlobalContextCreateGarbageCollected(bool enableJIT);
/* Schedule only; never moves inside the caller's native frame. */
JS_EXPORT bool ZJSContextRequestGarbageCompaction(JSContextRef ctx);
typedef enum ZJSGCCompactionStatus {
    kZJSGCCompactionUnsupported = 0,
    kZJSGCCompactionNoCandidates = 1,
    kZJSGCCompactionOutOfMemory = 2,
    kZJSGCCompactionCompacted = 3,
} ZJSGCCompactionStatus;
JS_EXPORT ZJSGCCompactionStatus ZJSContextCompactGarbage(
    JSContextRef ctx, size_t* movedCells, size_t* movedBytes);

/* Sample the JavaScript a context's group runs (0: every 1 ms) and stop with
 * the samples as Chrome DevTools .cpuprofile JSON, null if none was running.
 * Release the string with JSStringRelease. Statement-boundary sampling: time in
 * one long native call is counted at the statement after it. */
JS_EXPORT bool ZJSContextStartCPUProfile(JSContextRef ctx, uint32_t intervalMicroseconds);
JS_EXPORT JSStringRef ZJSContextStopCPUProfile(JSContextRef ctx);

/* Heap accounting of a context's group. Reading it neither collects nor traces. */
typedef struct ZJSHeapStatistics {
    size_t liveBytes;
    size_t lastFullCollectionBytes;
    size_t externalBytes;
    size_t arrayBufferBytes;
    size_t liveCells;
    size_t protectedValues;
    size_t globalObjects;
    size_t collections;
    size_t fullCollections;
} ZJSHeapStatistics;
JS_EXPORT bool ZJSContextGetHeapStatistics(JSContextRef ctx, ZJSHeapStatistics* statistics);
/* Protected values by class, as a JSON object; release with JSStringRelease. */
JS_EXPORT JSStringRef ZJSContextCreateProtectedTypeCounts(JSContextRef ctx);
/* Cells of the heap by class, as a JSON object, without collecting or tracing;
 * release with JSStringRelease. */
JS_EXPORT JSStringRef ZJSContextCreateObjectTypeCounts(JSContextRef ctx);
/* The reachable graph as V8 .heapsnapshot JSON; release with JSStringRelease. */
JS_EXPORT JSStringRef ZJSContextCreateHeapSnapshot(JSContextRef ctx);
/* Complete a full collection before returning, also from a native function that
 * JavaScript called (JSGarbageCollect requires that no JavaScript is running).
 * Protect values that only native memory other than the stack refers to. */
JS_EXPORT bool ZJSContextCollectGarbage(JSContextRef ctx);

/* Keep the parsed trees of large scripts (32 KB and up) this context evaluates
 * in the directory `path` (created when missing; NULL turns it off), so the next
 * evaluation of the same source, here or in a later process, skips parsing.
 * Entries are keyed on the source's SHA-256 and the running executable; stale or
 * damaged entries are misses and get rewritten. Keep `path` private to the app. */
JS_EXPORT bool ZJSContextSetScriptCacheDirectory(JSContextRef ctx, const char* path);

/* Where a host wants a stack frame reported. `url` need only live until the
 * mapper is called again; NULL keeps the frame's own. */
typedef struct {
    const char* url;
    size_t urlLength;
    uint32_t line;
    uint32_t column;
} ZJSStackFramePosition;
/* Asked for each frame with a known position when Error.prototype.stack is read,
 * for hosts that run generated code. `position` holds the frame's line and
 * column, counted from one. Return false to leave the frame out. */
typedef bool (*ZJSStackFrameMapper)(void* userData, const char* url, size_t urlLength, ZJSStackFramePosition* position);
JS_EXPORT void ZJSContextSetStackFrameMapper(JSContextRef ctx, ZJSStackFrameMapper mapper, void* userData);

/* Called with an error that JavaScript threw where no caller can catch it, such
 * as from an event listener: right away, on the context's thread and with the
 * caller still on the stack, which goes on (with the next listener) when the
 * handler returns. The handler may run JavaScript in `ctx`; an exception of its
 * own has to be handled there. `exception` need not be protected for the call.
 * Each context has its own handler. NULL removes it: the listeners that the
 * engine's own `process` object has for "uncaughtException" get the error then,
 * and without any it is dropped. */
typedef void (*ZJSUncaughtExceptionHandler)(JSContextRef ctx, JSValueRef exception, void* userData);
JS_EXPORT void ZJSContextSetUncaughtExceptionHandler(JSContextRef ctx, ZJSUncaughtExceptionHandler handler, void* userData);

/* For classes of the embedder that extend EventTarget, and for node:events: an
 * array of the callbacks that listen to `target` for `type`, in the order they
 * were added. */
JS_EXPORT JSValueRef ZJSEventTargetCopyListeners(JSContextRef ctx, JSValueRef target, JSValueRef type, JSValueRef* exception);
/* `observer(type, count, added)` is called, with the target as `this`, whenever
 * `target` gains or loses a listener. NULL takes the observer away. */
JS_EXPORT bool ZJSEventTargetObserveListeners(JSContextRef ctx, JSValueRef target, JSValueRef observer, JSValueRef* exception);
/* `target.dispatchEvent(event)`, but the event is trusted, as those of the
 * platform are. False when a listener canceled it, or with `exception` set. */
JS_EXPORT bool ZJSEventTargetDispatchTrusted(JSContextRef ctx, JSValueRef target, JSValueRef event, JSValueRef* exception);

/* Marks an options object for addEventListener(): its listener runs even after
 * stopImmediatePropagation(), as Node's kResistStopPropagation has it. For
 * teardown that other code with the same target must not suppress. */
JS_EXPORT void ZJSEventListenerOptionsResistStop(JSContextRef ctx, JSValueRef options, JSValueRef* exception);

/* The MessageEvent of a message that arrived. Unlike with the constructor,
 * `data` stays undefined if it is. `ports` is an array, which becomes frozen,
 * or NULL for none. */
JS_EXPORT JSValueRef ZJSMessageEventCreate(JSContextRef ctx, JSValueRef data, JSValueRef ports, JSValueRef* exception);

/* What the realm's Date takes for the current time, in milliseconds since the
 * epoch, for hosts that mock it. NaN goes back to the system clock. */
JS_EXPORT void ZJSContextSetDateNow(JSContextRef ctx, double milliseconds);
/* The frames of an error's stack as JSON, newest first: [[functionName, url,
 * line, column, kind, isAsync, scriptId], ...], after the mapper and
 * Error.stackTraceLimit.
 * `kind` is "function", "constructor", "module", "global", "eval", "wasm" or
 * "none"; positions count from one, 0 when unknown. NULL when `value` is not an
 * error; release with JSStringRelease. */
JS_EXPORT JSStringRef ZJSErrorCopyStackFrames(JSContextRef ctx, JSValueRef value);
/* Give an error the frames of the code that is running now. With a function as
 * `caller` (or NULL), keep only the frames below its newest call: none when it
 * is not running. False when `value` is not an error. */
JS_EXPORT bool ZJSErrorCaptureStackFrames(JSContextRef ctx, JSValueRef value, JSValueRef caller, JSValueRef* exception);

/* For an embedder with an event loop. `wake` is called, on whatever thread that
 * happens, when an Atomics.waitAsync of any context was notified. From then on
 * no evaluation blocks for such waits: settle them with
 * ZJSContextPollAsyncWaits. NULL brings the blocking checkpoint back. */
JS_EXPORT void ZJSSetAsyncWaitWake(void (*wake)(void));
/* Settle the async waits of `ctx` that were notified or timed out, with the
 * jobs that follow. Returns the milliseconds until the next one times out,
 * infinity if those that are left have no time limit, and -1 if none is left.
 * `settled` (may be NULL) tells whether this call settled any. */
JS_EXPORT double ZJSContextPollAsyncWaits(JSContextRef ctx, bool* settled, JSValueRef* exception);
/* Lower how long one value of a Headers object may become, and with it how many
 * Set-Cookie values one may have. For the tests of an embedder. */
JS_EXPORT void ZJSHeadersLimitValues(size_t bytes);
/* End the VM of `ctx`, whatever of it is still protected or retained, where
 * JSGlobalContextRelease would keep it for those values. For a host that stops
 * a thread. No context, value or group of this VM may be used afterwards. */
JS_EXPORT void ZJSGlobalContextDestroy(JSContextRef ctx);
/* What import() does in this realm, for hosts that load modules themselves.
 * `function` is called from a job with the module that made the running code
 * (ZJSFunctionSetModuleReferrer; empty for other code), the specifier and the
 * `type` attribute or undefined; its result settles the promise of the import.
 * NULL takes it away again. */
JS_EXPORT bool ZJSContextSetDynamicImportFunction(JSContextRef ctx, JSObjectRef function);
/* Say which module a JavaScript function belongs to. What it runs and every
 * function made meanwhile, those of eval and Function included, imports as that
 * module. False when `function` is not one written in JavaScript. */
JS_EXPORT bool ZJSFunctionSetModuleReferrer(JSContextRef ctx, JSObjectRef function, JSStringRef referrer);
/* The value of serialized structured-clone bytes. NULL, with `exception` set,
 * when they are not valid. */
JS_EXPORT JSValueRef ZJSValueDeserialize(JSContextRef ctx, const uint8_t* data, size_t size, JSValueRef* exception);

/* JSEvaluateScript for a script held as `length` bytes of UTF-8, without a
 * JSString (which keeps UTF-8 and UTF-16 copies of a large bundle). */
JS_EXPORT JSValueRef ZJSEvaluateScriptUTF8(JSContextRef ctx, const char* utf8, size_t length,
    JSObjectRef thisObject, JSStringRef sourceURL, int startingLineNumber, JSValueRef* exception);

/* Run the pending jobs from a native callback that JavaScript called, for a host
 * that has to wait inside it. Calls into JavaScript from such a callback leave
 * their jobs to the outermost call. Jobs queued behind the one that made the
 * call are included. Exceptions of jobs are reported as usual; exception is set
 * only when the checkpoint itself fails. */
JS_EXPORT void ZJSContextDrainMicrotasks(JSContextRef ctx, JSValueRef* exception);

/* Consume one still-unhandled rejection after the host's microtask checkpoint.
 * Returns false with null outputs when the queue is empty, or sets exception on
 * failure. Both output pointers must be non-null and distinct. A true result can
 * carry JavaScript undefined as its reason. Returned values have ordinary C-API
 * handle lifetime; protect them before executing more JS or collecting garbage.
 * Does not run jobs or dispatch events. Rejections handled before consumption
 * are omitted; a rejection is returned at most once, in notification order. */
JS_EXPORT bool ZJSContextTakeUnhandledRejection(JSContextRef ctx,
    JSValueRef* reason, JSValueRef* rejectedPromise, JSValueRef* exception);

/* Owner-thread embedder context for the currently executing realm. Call from a
 * native callback invoked by JavaScript; calls with no matching execution fail
 * with null and an exception. Undefined is the inactive value. Promise/await,
 * queueMicrotask and process-next-tick jobs capture at registration and restore
 * the previous execution value after each job, including abrupt completion.
 * Swap returns the original value, preserving identity; failure does not swap.
 * Returned handles have ordinary C-API lifetime. Nested host/JS calls in this
 * realm share the active slot; separate realms/OS mutators do not share it. */
JS_EXPORT JSValueRef ZJSContextGetAsyncContext(JSContextRef ctx, JSValueRef* exception);
JS_EXPORT JSValueRef ZJSContextSwapAsyncContext(JSContextRef ctx,
    JSValueRef next, JSValueRef* exception);

/* Configure or query the per-evaluation runaway-step ceiling for `ctx`.
 * Passing `0` restores zig-js's default `Interpreter.max_steps` guard. */
JS_EXPORT void ZJSContextSetStepBudget(JSContextRef ctx, uint64_t stepBudget);
JS_EXPORT uint64_t ZJSContextGetStepBudget(JSContextRef ctx);

/* Monotonic explicit-collection epoch shared by every realm in a context group. */
JS_EXPORT uint64_t ZJSContextGetCollectionEpoch(JSContextRef ctx);
JS_EXPORT bool ZJSValueIsReachable(JSContextRef ctx, JSValueRef value);

/* Intrinsic WeakRef creation and deref bypassing user-mutable globalThis.WeakRef. */
JS_EXPORT JSValueRef ZJSWeakRefCreate(JSContextRef ctx, JSValueRef target);
JS_EXPORT JSValueRef ZJSWeakRefDeref(JSContextRef ctx, JSValueRef weakRef);

/* Lifetime-safe owner for the pinned Home/Bun
 * JSC__Wasm__StreamingCompiler__addBytes bridge. Finalize copies into caller
 * storage and may be repeated; release and context teardown retire the token. */
typedef struct OpaqueZJSWasmStreamingCompiler* ZJSWasmStreamingCompilerRef;
typedef enum ZJSWasmStreamingCompilerStatus {
    kZJSWasmStreamingCompilerOK = 0,
    kZJSWasmStreamingCompilerInvalidHandle = 1,
    kZJSWasmStreamingCompilerForeignVM = 2,
    kZJSWasmStreamingCompilerInvalidBytes = 3,
    kZJSWasmStreamingCompilerOutOfMemory = 4,
    kZJSWasmStreamingCompilerOverflow = 5,
    kZJSWasmStreamingCompilerBufferTooSmall = 6,
    kZJSWasmStreamingCompilerInvalidOutput = 7,
} ZJSWasmStreamingCompilerStatus;
JS_EXPORT ZJSWasmStreamingCompilerRef ZJSWasmStreamingCompilerCreate(
    JSContextRef ctx);
JS_EXPORT ZJSWasmStreamingCompilerStatus ZJSWasmStreamingCompilerFinalize(
    JSContextRef ctx, ZJSWasmStreamingCompilerRef compiler,
    uint8_t* output, size_t outputCapacity, size_t* outputLength);
JS_EXPORT ZJSWasmStreamingCompilerStatus ZJSWasmStreamingCompilerRelease(
    JSContextRef ctx, ZJSWasmStreamingCompilerRef compiler);

typedef void (*ZJSInspectorMessageCallback)(
    const char* message, size_t messageLength, void* userData);

/*
 * Isolated worker runtimes. Worker handles are affine to the thread that
 * creates them; values cross the boundary through structured clone only.
 */
typedef struct OpaqueJSWorker* JSWorkerRef;

JS_EXPORT JSWorkerRef JSWorkerCreate(JSStringRef source);
JS_EXPORT JSWorkerRef JSWorkerCreateWithLimits(
    JSStringRef source, size_t maxMessageBytes, size_t maxQueuedBytes,
    size_t maxQueuedMessages);
JS_EXPORT bool JSWorkerPostMessage(
    JSWorkerRef worker, JSContextRef ctx, JSValueRef value,
    JSValueRef* exception);
JS_EXPORT JSValueRef JSWorkerReceive(
    JSWorkerRef worker, JSContextRef ctx, uint64_t timeoutMs,
    JSValueRef* exception);
JS_EXPORT void JSWorkerTerminate(JSWorkerRef worker);
JS_EXPORT void JSWorkerRelease(JSWorkerRef worker);

typedef enum ZJSInspectorTargetKind {
    kZJSInspectorTargetKindScript = 0,
    kZJSInspectorTargetKindModule = 1,
} ZJSInspectorTargetKind;

typedef enum ZJSInspectorTargetState {
    kZJSInspectorTargetStateStarting = 0,
    kZJSInspectorTargetStateRunning = 1,
    kZJSInspectorTargetStateClosing = 2,
    kZJSInspectorTargetStateClosed = 3,
} ZJSInspectorTargetState;

typedef struct ZJSInspectorTargetInfo {
    uint64_t id;
    ZJSInspectorTargetKind kind;
    ZJSInspectorTargetState state;
} ZJSInspectorTargetInfo;

JS_EXPORT bool ZJSWorkerGetInspectorTargetInfo(
    JSWorkerRef worker, ZJSInspectorTargetInfo* info);

typedef struct OpaqueZJSWorkerInspectorSession* ZJSWorkerInspectorSessionRef;

typedef enum ZJSWorkerInspectorPumpResult {
    kZJSWorkerInspectorPumpMessage = 0,
    kZJSWorkerInspectorPumpTimeout = 1,
    kZJSWorkerInspectorPumpClosed = 2,
} ZJSWorkerInspectorPumpResult;

JS_EXPORT ZJSWorkerInspectorSessionRef ZJSWorkerInspectorSessionCreate(
    JSWorkerRef worker, ZJSInspectorMessageCallback callback, void* userData);
JS_EXPORT bool ZJSWorkerInspectorSessionDispatch(
    ZJSWorkerInspectorSessionRef session,
    const char* message, size_t messageLength);
JS_EXPORT ZJSWorkerInspectorPumpResult ZJSWorkerInspectorSessionPump(
    ZJSWorkerInspectorSessionRef session, uint64_t timeoutMs);
JS_EXPORT void ZJSWorkerInspectorSessionRelease(
    ZJSWorkerInspectorSessionRef session);

/*
 * In-process inspector transport. The embedder owns authentication and message
 * transport; zig-js synchronously emits versioned JSON protocol responses and
 * events through the callback.
 */
typedef struct OpaqueZJSInspectorSession* ZJSInspectorSessionRef;

JS_EXPORT ZJSInspectorSessionRef ZJSInspectorSessionCreate(
    JSGlobalContextRef ctx, ZJSInspectorMessageCallback callback, void* userData);
JS_EXPORT void ZJSInspectorSessionRelease(ZJSInspectorSessionRef session);
JS_EXPORT bool ZJSInspectorSessionDispatch(
    ZJSInspectorSessionRef session, const char* message, size_t messageLength);

#ifdef __cplusplus
}
#endif

#endif
