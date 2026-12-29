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

/* Standalone precise-GC context and explicit quiescent compaction. The current
 * pointer-free baseline JIT may remain enabled; live native frames fail closed. */
JS_EXPORT JSGlobalContextRef ZJSGlobalContextCreateThreaded(bool gil);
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

/* Keep the parsed trees of large scripts (32 KB and up) this context evaluates
 * in the directory `path` (created when missing; NULL turns it off), so the next
 * evaluation of the same source, here or in a later process, skips parsing.
 * Entries are keyed on the source's SHA-256 and the running executable; stale or
 * damaged entries are misses and get rewritten. Keep `path` private to the app. */
JS_EXPORT bool ZJSContextSetScriptCacheDirectory(JSContextRef ctx, const char* path);

/* The function runtime import() calls when the host loads modules itself, also
 * for code made with eval or Function. It gets (specifier, referrer, type):
 * referrer is "" for code without a path, type is the `with { type }` attribute
 * or undefined. import() settles with what it returns or throws. NULL removes
 * it; returns false for anything but a function. Without a handler, import()
 * outside a module host rejects with a TypeError. */
JS_EXPORT bool ZJSContextSetImportHandler(JSContextRef ctx, JSObjectRef handler);

/* How many evaluation steps one call into the context may take before it throws
 * a RangeError. New contexts have a ceiling, for hosts that expect every call to
 * return soon. Pass 0 to lift it in a host that runs whole programs, such as a
 * server whose event loop is one long call. */
JS_EXPORT bool ZJSContextSetStepBudget(JSContextRef ctx, uint64_t steps);

/* JSEvaluateScript for a script held as `length` bytes of UTF-8, without a
 * JSString (which keeps UTF-8 and UTF-16 copies of a large bundle). */
JS_EXPORT JSValueRef ZJSEvaluateScriptUTF8(JSContextRef ctx, const char* utf8, size_t length,
    JSObjectRef thisObject, JSStringRef sourceURL, int startingLineNumber, JSValueRef* exception);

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

/* Copy up to `capacity` of a Blob's bytes into `out`, which may be NULL, and
 * return how many the Blob has. Anything but a Blob gives SIZE_MAX. */
JS_EXPORT size_t ZJSBlobCopyBytes(JSContextRef ctx, JSValueRef blob, uint8_t* out, size_t capacity);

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
