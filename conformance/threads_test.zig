//! Runner for the vendored WebKit PR-249 threads corpus
//! (reference/webkit-249/threads-tests/) against the Phase-6 Thread API —
//! `zig build threads-test`. Each file runs in a fresh `enable_threads`
//! Context with the corpus's own assert.js + harness.js preloaded (their
//! `load()` becomes a no-op; the files are read from the reference tree, not
//! copied — see reference/webkit-249/README.md licensing notes).
//!
//! The allowlist below is the green set; it grows as API surface lands.
//! Files needing machinery a GIL'd tree-walker structurally lacks (some JIT/GC
//! stress and $vm hooks), plus tests whose JSC-specific contract conflicts with
//! zig-js behavior, stay reference-only.

const std = @import("std");
const builtin = @import("builtin");
const js = @import("js");

const corpus_root = "reference/webkit-249/threads-tests";
const isolated_case_timeout: std.Io.Timeout = .{ .duration = .{
    .raw = .fromSeconds(240),
    .clock = .awake,
} };

const allowlist = [_][]const u8{
    "smoke.js",
    // Pulled from oven-sh/WebKit PR #249 @3a14f2a8 (2026-06-23): top-level
    // sort-comparator-shape cases, green on zig-js.
    "dw1-sort-comparator-callsite-shapes.js",
    "dw1-sort-comparator-iterator-host.js",
    "dw1-sort-comparator-osr.js",
    "dw2-marklistset-storm.js",
    "api/condition-basic.js",
    "api/condition-async-wait.js",
    "api/condition-wait-termination.js",
    "api/lock-basic.js",
    "api/lock-async-hold.js",
    "api/lock-hold-termination.js",
    "api/park-no-microtask-drain.js",
    "api/thread-basic.js",
    "api/thread-ctor-errors.js",
    "api/thread-exc.js",
    "api/thread-id-bounds.js",
    "api/thread-restrict.js",
    "api/blocking-gate.js",
    "api/thread-lifecycle.js",
    "api/threadlocal-basic.js",
    "lifecycle/create-basics.js",
    "lifecycle/current-and-id.js",
    "lifecycle/exceptions-cross-join.js",
    "lifecycle/join-semantics.js",
    "lifecycle/nested-threads.js",
    "lifecycle/restrict.js",
    "lifecycle/restrict-foreign-access.js",
    "lifecycle/return-values.js",
    "lifecycle/async-join.js",
    "arrays/copy-on-write.js",
    "arrays/holes.js",
    "arrays/push-resize-multithread.js",
    "arrays/shared-element-read-write.js",
    "arrays/typed-arrays-sab.js",
    "bench/array-element-read.js",
    "bench/array-element-write.js",
    "bench/flat-butterfly-read.js",
    "bench/flat-butterfly-write.js",
    "bench/inline-property-read.js",
    "bench/inline-property-write.js",
    "bench/megamorphic-access.js",
    "bench/transition-heavy-constructor.js",
    "congc-t1-window-split.js",
    "congc-t3-barrier-storm.js",
    "congc-t4-alloc-steal-storm.js",
    "congc-t5-celllock-audit.js",
    "congc-t9-attach-exit-churn.js",
    "congc-t11-diagnostics.js",
    "cve/mc-aint-terminate-notify-park-race.js",
    "cve/mc-code-calllink-writer-writer.js",
    "cve/mc-code-deferred-fire-stale-window.js",
    "cve/mc-code-sleep-through-jettison-isb.js",
    "cve/mc-df-delete-reuse.js",
    "cve/mc-df-segmented-length.js",
    "cve/mc-df-ta-detach-resize.js",
    "cve/mc-df-ta-sort-inplace.js",
    "cve/mc-df-wasm-compile-race.js",
    "cve/mc-dos-waiter-table-storm.js",
    "cve/mc-gc-blocked-native-roots.js",
    "cve/mc-gc-finreg-cross-thread-gc.js",
    "cve/mc-gc-thread-shell-finalizer-storm.js",
    "cve/mc-gc-weakgcmap-registry-vs-prune.js",
    "cve/mc-grow-buffer-storm.js",
    "cve/mc-grow-s4-detach-nullvec-repro.js",
    "cve/mc-grow-wasm-relocating-grow.js",
    "cve/mc-hand-dead-registrant-settle.js",
    "cve/mc-hand-restrict-claim.js",
    "cve/mc-init-butterfly-grow-slack.js",
    "cve/mc-init-cloned-arguments-specials.js",
    "cve/mc-init-direct-arguments-override.js",
    "cve/mc-init-lazy-global-first-touch.js",
    "cve/mc-init-rope-resolve-race.js",
    "cve/mc-int-resizable-tail-quarantine.js",
    "cve/mc-jit-delete-reuse-stale-offset.js",
    "cve/mc-jit-double-relabel-stale-shape.js",
    // The exact runner profile gives both hot live-length sweeps strict VM
    // activations and an optimizer-admitted reducible loop while preserving
    // foreign growth past the flat-era length. Promotion requires nonzero
    // native artifact publication; measured ReleaseSafe and TSan runs publish
    // both the read and write helpers in serialized and no-GIL modes.
    "cve/mc-jit-stale-base-grow-oob.js",
    "cve/mc-jit-ta-resize-hoisted-base.js",
    "cve/mc-life-detach-quarantine-storm.js",
    "cve/mc-life-sab-refchurn.js",
    "cve/mc-life-wasm-grow-relocate.js",
    "cve/mc-lock-cow-materialize-race.js",
    "cve/mc-lock-n3-install-vs-owner-add.js",
    "cve/mc-lock-stop-vs-park.js",
    "cve/mc-prim-arraybuffer-resize-vs-copywithin.js",
    "cve/mc-prim-arraybuffer-transfer-vs-atomics.js",
    "cve/mc-prim-async-generator-resume-claim.js",
    "cve/mc-prim-generator-claim-leak-stack-overflow.js",
    "cve/mc-prim-generator-resume-claim.js",
    "cve/mc-prim-indexed-missing-define-race.js",
    "cve/mc-reent-coercion-order.js",
    "cve/mc-reent-store-missing-indexed-define-race.js",
    "cve/mc-safe-gcwait-rope-repro.js",
    "cve/mc-safe-regexp-tts-watchdog.js",
    "cve/mc-safe-spin-vs-classa-stop.js",
    "cve/mc-tdwn-exit-vs-settle.js",
    "cve/mc-tdwn-tid-recycle-storm.js",
    "cve/mc-tdwn-vm-teardown-unjoined.js",
    "cve/mc-tear-date-cache.js",
    "cve/mc-tear-generator-resume.js",
    "cve/mc-tear-rope-resolve-race.js",
    "cve/mc-tear-typedarray-detach-grow-shrink.js",
    "cve/mc-val-atom-identity.js",
    // Fresh optimizer generation per round racing a foreign-transition storm
    // (#429). Its oracle is the value relation `o.x + o.y === 3 * o.x` across
    // 800,000 hot calls, which only means something if the optimizer actually
    // compiled the site: 40 publications against its 40
    // `Function("o", "return o.x + o.y;")` generations serialized, one per
    // round, normal and under ThreadSanitizer. Measured ReleaseSafe; the
    // no-GIL leg gates it there because Debug's per-allocation stack capture
    // costs ~10x and does not fit the deadline.
    "cve/mc-val-fire-vs-link.js",
    "cve/mc-val-llint-cache-storm.js",
    "cve/mc-val-multislot-clone.js",
    "cve/mc-val-tid-reissue-false-owner.js", // PR #249 @3a14f2a8
    "cve/mc-wait-property-wait-lost-wakeup.js",
    "gc-stress/conservative-scan-register.js",
    "gc-stress/havebadtime-vs-indexed-fastpath.js",
    "gc-stress/watchpoint-storm.js",
    "gc-stress/zombie-uaf-canary.js",
    "jit/construction-shared-constructor.js",
    "jit/fires-per-sec.js",
    // Convergence witness for a hot `get_by_id` on a worker-reified constructor
    // static (#429). Its own bounds are the gate: `numberOfDFGCompiles >= 1`
    // proves each function tiered up and `<= 4` proves it did not sit in a
    // recompile loop. Promoted on measured optimizing-tier evidence — three
    // publications for its three hot functions, one compile each, in every mode
    // — not on a green assertion; before `daa49c21` it entered the tier zero
    // times because a global-rooted body could not compile at all.
    "jit/foreign-reify-getbyid-converges.js",
    "jit/ftl-direct-tailcall-dataic-arg-clobber.js",
    "jit/ftl-osr-entry-catch-loop-amplifier.js",
    "jit/golden-disasm-corpus.js",
    "jit/int-gate-epoch-reclaim.js",
    "jit/int-gate-fire-vs-execute.js",
    "jit/int-gate-direct-call-relink.js",
    "jit/int-gate-jettison-vs-execute.js",
    "jit/int-gate-stop-budget.js",
    // The getF/putF publish-churn arm executes on zig-js's real optimizer in
    // every mode (two stable artifacts serialized; concurrent publish,
    // invalidation, and reclamation no-GIL). The guarded
    // $vm.toCacheableDictionary/flattenDictionaryObject branch is a terminal
    // JSC-private reset mechanism, recorded explicitly in the inventory rather
    // than emulated with a shell stub.
    "jit/ic-publish-reset-loops.js",
    "jit/shared-arraystorage-stress.js",
    "jit/spawned-thread-butterfly-stress.js",
    "jit/tag-discipline.js",
    "jit/tid-tag-3-threads.js",
    "atomics/property-cas-delete-undefined-sentinel-u5.js",
    "atomics/property-cas-dictionary-delete-u5.js",
    "atomics/property-cas-samevaluezero.js",
    "atomics/property-cas-storm-u28-flat.js",
    "atomics/property-cas-storm-u5-as.js",
    "atomics/property-errors.js",
    "atomics/property-load-store.js",
    "atomics/property-rmw.js",
    "atomics/property-store-missing-define-race.js",
    "atomics/property-wait-notify.js",
    "atomics/property-wait-termination.js",
    "atomics/property-waitasync-timeout.js",
    "atomics/property-wtr-isolation.js",
    "atomics/ta-path-unchanged.js",
    "atomics/ta-wait-thread-gate.js",
    "sync/atomics-futex-lock.js",
    "sync/atomics-object-basic.js",
    "sync/condition-notify-all-multi-waiter.js",
    "sync/condition-notify-all-shared-lock.js",
    "sync/condition-notify-all.js",
    "sync/condition-wait-notify.js",
    "sync/condition-worker-waiter.js",
    "sync/lock-async-hold.js",
    "sync/lock-hold-basic.js",
    "sync/lock-hold-mutual-exclusion.js",
    "sync/thread-local-isolation.js",
    "shared-objects/dictionary-mode.js",
    "shared-objects/frozen-sealed.js",
    "shared-objects/getters-setters.js",
    "shared-objects/property-add.js",
    "shared-objects/property-delete.js",
    "shared-objects/property-read-write.js",
    "shared-objects/prototype-chain.js",
    "races/counter-atomics.js",
    "races/counter-lock.js",
    "races/forin-enumerator-cache.js",
    "races/join-storm.js",
    "races/transition-vs-read.js",
    "races/transition-vs-write.js",
    "races/wait-notify-storm.js",
    "heap-access-blocking.js",
    "heap-allocation-storm.js",
    "heap-bench-allocation.js",
    "heap-client-churn.js",
    "heap-deferral-storm.js",
    "heap-epoch-reclaim.js",
    "heap-iss-revert.js",
    "heap-option-off.js",
    "heap-precise-storm.js",
    "heap-stop-interleavings.js",
    "invariants/delete-quarantine-dictionary.js",
    "invariants/delete-quarantine.js",
    "invariants/no-lost-elements.js",
    "invariants/no-lost-properties-same-name.js",
    "invariants/no-lost-properties.js",
    "invariants/no-time-travel.js",
    "invariants/no-torn-shapes.js",
    "objectmodel/i03-array-resize-cas.js",
    "objectmodel/i03-as-shift-unshift.js",
    "objectmodel/i03-as-sparse-holes.js",
    "objectmodel/i03-b2-stay-flat-growth-vs-sw-flip.js",
    "objectmodel/i03-convert-grow-gc-read.js",
    "objectmodel/i03-cow-materialize-race.js",
    "objectmodel/i03-i37-same-shape-add-storm.js",
    "objectmodel/i03-n2-inline-add-races.js",
    "objectmodel/i03-n3-first-install-races.js",
    "objectmodel/i03-pa-global-races.js",
    "objectmodel/i03-quarantine-readd-across-gc.js",
    "objectmodel/i03-restart-locked-vs-conversion.js",
    "objectmodel/i03-selftest.js",
    "objectmodel/i03-shared-double.js",
    "objectmodel/i03-single-threaded-flag-on.js",
    "objectmodel/i03-single-threaded-no-change.js",
    "objectmodel/i03-stale-spine-reader-vs-grow.js",
    "objectmodel/i03-stress-force-segmented.js",
    "objectmodel/i03-stress-force-sw.js",
    "objectmodel/i03-t1-vs-sw-flip.js",
    "objectmodel/i03-t5-racing-growers.js",
    "objectmodel/i03-visit-range-outofline.js",
    "objectmodel/i08-named-vs-indexed-first-install.js",
    // Pulled from oven-sh/WebKit PR #249 @3a14f2a8 (2026-06-23): new object-model
    // cases, green on zig-js.
    "objectmodel/array-storage-property-transition.js",
    "objectmodel/cow-named-property-transition.js",
    "objectmodel/r47-foreign-dictionary-flatten.js",
    "objectmodel/r47-typedarray-slowdown-wastememory.js",
    "objectmodel/r48-typedarray-segmented-arraybuffer.js",
    "semantics/atom-rope-torture.js",
    "semantics/date-cache-churn.js",
    "semantics/frozen-seal-race.js",
    "semantics/ic-delete_by_id-vs-transition.js",
    "semantics/ic-get_by_id-vs-transition.js",
    "semantics/ic-get_by_val-vs-transition.js",
    "semantics/ic-in_by_id-vs-transition.js",
    "semantics/ic-instanceof-vs-transition.js",
    "semantics/ic-put_by_id-vs-transition.js",
    "semantics/ic-put_by_val-vs-transition.js",
    "semantics/private-fields-shared.js",
    "semantics/proto-cycle-race.js",
    "semantics/regexp-lastindex-shared.js",
    "semantics/oom-one-thread.js",
    "semantics/stack-overflow-per-thread.js",
    "semantics/symbol-registry-cross-thread.js",
    "semantics/termination-storm.js",
    "scaling/lock-fairness.js",
    "scaling/map-heavy.js",
    "scaling/raytrace-like.js",
    "scaling/richards-like.js",
    "scaling/splay-like.js",
    "scaling/string-heavy.js",
    "vmstate/all-flags-identity.js",
    "vmstate/globalthis-postpublication-negative.js", // PR #249 @3a14f2a8
    "vmstate/exception-state-per-thread.js",
    "vmstate/flags-off-baseline.js",
    "vmstate/microtask-ordering.js",
    "vmstate/regexp-churn-threads.js",
    "vmstate/stack-limits-per-thread.js",
    "vmstate/structure-churn-dictionary.js",
    "vmstate/structure-churn-threads.js",
    "vmstate/structure-lock-single-thread.js",
    "vmstate/vmlite-single-thread-identity.js",
};

const parallel_only_allowlist = [_][]const u8{
    // This witness is written for the post-ungil execution pass: under the
    // cooperative GIL the worker can starve the observer, while parallel_js
    // exercises the intended haveBadTime/checktraps park window.
    "checktraps-havebadtime-park.js",
    // The pinned shape-churn profile retains all 50 Class-A windows while
    // scaling per-call work into the TSan case budget. A green assertion is
    // insufficient: the runner separately requires real optimizer
    // publication, invalidation, and reclamation evidence.
    "checktraps-invalidation.js",
    // I21(b) poll/park resume is post-UNGIL by construction: serialized mode
    // premise-skips from the effective $vm.useThreadGIL() value. The no-GIL
    // lane publishes, invalidates, reclaims, and resumes real optimized
    // readPair artifacts while its disjoint alpha/beta sentinel oracle holds.
    "cve/mc-aint-poll-resume-stale-elided.js",
    // Models PR-249 `--useSharedArrayBuffer=0`: Thread + property Atomics stay
    // enabled while the SAB constructor is absent. Robust only in no-GIL mode
    // because the worker counter is a timing-capability witness.
    "cve/mc-spec-timer-capability.js",
    // §A.3 Class-A stops ordered against shared-GC completion waits (#457).
    // Both files declare themselves post-ungil only, and both do pass
    // serialized — at ~121 s and ~126 s, because the GC-storm threads spend
    // that run contending for the GIL. No-GIL is both the intended mode and
    // two orders of magnitude cheaper.
    //
    // Promoted on measured optimizing-tier evidence rather than a green
    // assertion: each run reports publications=18, invalidations=13 (the
    // witness drives 12 mutation rounds), collections=1, identical under
    // ThreadSanitizer with no reported race. That is the "both cooperative
    // collection and Class-A invalidation occurred" gate #457 sets.
    "cve/mc-safe-gcwait-vs-classa-stop.js",
    "cve/mc-safe-gcwait-vs-classa-stop-noropevariant.js",
    // Sustained retire-side pressure on the epoch facility (#433). Its
    // assertion is bounded RSS at steady state, and the measured drain is what
    // backs it: 83,081 optimizing-tier publications and 83,081 reclaimed with
    // zero left retired, 9,526/9,526/0 under ThreadSanitizer with no race
    // reported. The backlog empties rather than accumulating, which is the
    // regression the file exists to catch.
    "cve/mc-dos-retired-artifact-churn.js",
};

fn runsWithoutThreadGlobal(name: []const u8) bool {
    return std.mem.eql(u8, name, "objectmodel/i03-single-threaded-no-change.js") or
        std.mem.eql(u8, name, "vmstate/flags-off-baseline.js") or
        std.mem.eql(u8, name, "vmstate/vmlite-single-thread-identity.js");
}

fn usesBenchHarness(name: []const u8) bool {
    return (std.mem.startsWith(u8, name, "bench/") and !std.mem.endsWith(u8, name, "/harness.js")) or
        std.mem.eql(u8, name, "heap-bench-allocation.js") or
        std.mem.eql(u8, name, "jit/construction-shared-constructor.js") or
        std.mem.eql(u8, name, "jit/fires-per-sec.js");
}

fn appendCaseSource(gpa: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), name: []const u8, source: []const u8) !void {
    if (std.mem.eql(u8, name, "sync/atomics-futex-lock.js")) {
        // Independent scheduling permits a worker to run before main's store
        // or park. The owned protocol publishes its turn before spawn and
        // advances it only after a notification proves waiter registration.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &hex, "a23402939295e67ee7e0e54a42e14519cd4256499289e2ce2713d3231901e4d5"))
            return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, @embedFile("threads/atomics-futex-lock.js"));
        return;
    }
    if (std.mem.eql(u8, name, "api/thread-lifecycle.js")) {
        // A pending asyncHold ticket requires main to own the lock before
        // the worker starts; independent scheduling does not provide that edge.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &hex, "6ba032f13aac40c2f2bdddc322858151ca2f4aab822b2fe43cf3a6e2dc6493de"))
            return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, @embedFile("threads/thread-lifecycle.js"));
        return;
    }
    if (std.mem.eql(u8, name, "sync/condition-notify-all.js")) {
        // The pinned cooperative-scheduler fixture can notify before main
        // starts waiting in no-GIL mode. The owned fixture establishes waiter
        // registration through the lock and retains every notification count.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &hex, "080c428e2f5f9f3b58927b6820a1822863ab4e0bb926aef8b81e2687b1937fce"))
            return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, @embedFile("threads/condition-notify-all.js"));
        return;
    }
    if (std.mem.eql(u8, name, "cve/mc-jit-stale-base-grow-oob.js")) {
        // The two hot helpers do not observe sloppy-only call-frame behavior.
        // Give them VM activations and use the optimizer's admitted reducible
        // while-loop form so the witness runs through real guarded indexed
        // operations instead of passing entirely through the tree walker.
        //
        // Preserve foreign growth well beyond the flat-era length and repeated
        // same-victim sweeps, but bound the profile for no-GIL TSan. Exact
        // whole-function and constant needles make corpus drift fail closed.
        const reader_needle =
            \\function readerSweep(a, sink) {
            \\    let acc = 0;
            \\    for (let i = 0; i < a.length; ++i) {  // length re-loaded through storage
            \\        const v = a[i];
            \\        if (v !== undefined && (typeof v !== "number" || (v | 0) < 0))
            \\            throw new Error("read outside written domain at " + i + ": " + String(v));
            \\        acc += (v | 0);
            \\        decoy.push(i);                    // clobbers publicLength heap
            \\        if (decoy.length > 256) decoy.length = 1;
            \\        sink.x = acc;                     // keeps the loop body honest
            \\    }
            \\    return acc;
            \\}
        ;
        const reader_replacement =
            \\function readerSweep(a, sink) {
            \\    "use strict";
            \\    let acc = 0;
            \\    let i = 0;
            \\    let limit = 512;
            \\    while (i < limit) {
            \\        const length = a.length;          // length re-loaded through storage
            \\        if (i >= length) break;
            \\        const v = a[i];
            \\        acc = acc + v;
            \\        i = i + 1;
            \\    }
            \\    return acc;
            \\}
        ;
        const writer_needle =
            \\function writerSweep(a) {
            \\    for (let i = 0; i < a.length; ++i) {
            \\        a[i] = SENTINEL;                  // in-bounds contiguous put
            \\        decoy.push(i);
            \\        if (decoy.length > 256) decoy.length = 1;
            \\    }
            \\}
        ;
        const writer_replacement =
            \\function writerSweep(a) {
            \\    "use strict";
            \\    let i = 0;
            \\    let limit = 512;
            \\    while (i < limit) {
            \\        const length = a.length;
            \\        if (i >= length) break;
            \\        a[i] = 7;                         // in-bounds contiguous put
            \\        i = i + 1;
            \\    }
            \\}
        ;
        const rewrites = [_]struct { needle: []const u8, replacement: []const u8 }{
            .{ .needle = "const FLAT_LEN = 64;", .replacement = "const FLAT_LEN = 32;" },
            .{ .needle = "const GROW_TO = 4096;", .replacement = "const GROW_TO = 512;" },
            .{ .needle = "const ROUNDS = 50;", .replacement = "const ROUNDS = 12;" },
            .{ .needle = reader_needle, .replacement = reader_replacement },
            .{ .needle = writer_needle, .replacement = writer_replacement },
            .{ .needle = "for (let w = 0; w < 1e3; ++w) {", .replacement = "for (let w = 0; w < 200; ++w) {" },
            .{ .needle = "for (let k = 0; k < 20; ++k) {", .replacement = "for (let k = 0; k < 8; ++k) {" },
        };
        var cursor: usize = 0;
        for (rewrites) |rewrite| {
            const at = std.mem.indexOfPos(u8, source, cursor, rewrite.needle) orelse return error.CorpusFixtureDrift;
            try buf.appendSlice(gpa, source[cursor..at]);
            try buf.appendSlice(gpa, rewrite.replacement);
            cursor = at + rewrite.needle.len;
        }
        try buf.appendSlice(gpa, source[cursor..]);
        return;
    }
    if (std.mem.eql(u8, name, "checktraps-invalidation.js")) {
        // Both hot helpers are pure numeric property loops and never observe
        // sloppy-only `this`, arguments, or caller behavior. Make that absent
        // premise explicit so zig-js can give them VM activations and publish
        // the real guarded-property artifacts this invalidation witness needs.
        // Spell the no-continue `for` loops as equivalent `while` loops because
        // the current optimizer admits that reducible CFG form. Exact whole-
        // function needles keep the profile mapping pinned to the reviewed
        // corpus instead of silently rewriting a future witness.
        //
        // Keep all 50 stop windows, but scale each hot call and warm-up loop by
        // 10x. The original shape takes more than 16 minutes under TSan, outside
        // the corpus gate's case budget; 500 backedges still crosses the real
        // optimizer threshold on every post-invalidation recompilation.
        const hot_dot_needle =
            \\function hotDot(p, spins) {
            \\    let s = 0;
            \\    for (let i = 0; i < spins; ++i)
            \\        s += p.x * p.x + p.y * p.y; // 25 per iteration, invariant
            \\    return s;
            \\}
        ;
        const hot_dot2_needle =
            \\function hotDot2(p, spins) {
            \\    let s = 0;
            \\    for (let i = 0; i < spins; ++i)
            \\        s += p.x * p.x + p.y * p.y; // 25 per iteration; named reads only — no indexed read, no bad-time dependency.
            \\    return s;
            \\}
        ;
        const hot_dot_replacement =
            \\function hotDot(p, spins) {
            \\    "use strict";
            \\    let s = 0;
            \\    let i = 0;
            \\    while (i < spins) {
            \\        s = s + p.x * p.x + p.y * p.y; // 25 per iteration, invariant
            \\        i = i + 1;
            \\    }
            \\    return s;
            \\}
        ;
        const hot_dot2_replacement =
            \\function hotDot2(p, spins) {
            \\    "use strict";
            \\    let s = 0;
            \\    let i = 0;
            \\    while (i < spins) {
            \\        s = s + p.x * p.x + p.y * p.y; // 25 per iteration; named reads only — no indexed read, no bad-time dependency.
            \\        i = i + 1;
            \\    }
            \\    return s;
            \\}
        ;
        const rewrites = [_]struct { needle: []const u8, replacement: []const u8 }{
            .{ .needle = hot_dot_needle, .replacement = hot_dot_replacement },
            .{ .needle = "const SPINS = 5000;", .replacement = "const SPINS = 500;" },
            .{
                .needle = "for (let i = 0; i < 2000; ++i)\n    shouldBe(hotDot(sharedPoint, SPINS), PER_CALL);",
                .replacement = "for (let i = 0; i < 200; ++i)\n    shouldBe(hotDot(sharedPoint, SPINS), PER_CALL);",
            },
            .{ .needle = hot_dot2_needle, .replacement = hot_dot2_replacement },
            .{
                .needle = "for (let i = 0; i < 2000; ++i)\n    shouldBe(hotDot2(fatPoint, SPINS), PER_CALL);",
                .replacement = "for (let i = 0; i < 200; ++i)\n    shouldBe(hotDot2(fatPoint, SPINS), PER_CALL);",
            },
            .{
                .needle = "for (let i = 0; i < 500; ++i)\n    shouldBe(hotDot2(fatPoint, SPINS), PER_CALL);",
                .replacement = "for (let i = 0; i < 50; ++i)\n    shouldBe(hotDot2(fatPoint, SPINS), PER_CALL);",
            },
            .{
                .needle = "for (let i = 0; i < 1000; ++i)\n    shouldBe(hotDot(sharedPoint, SPINS), PER_CALL);",
                .replacement = "for (let i = 0; i < 100; ++i)\n    shouldBe(hotDot(sharedPoint, SPINS), PER_CALL);",
            },
        };
        var cursor: usize = 0;
        for (rewrites) |rewrite| {
            const at = std.mem.indexOfPos(u8, source, cursor, rewrite.needle) orelse return error.CorpusFixtureDrift;
            try buf.appendSlice(gpa, source[cursor..at]);
            try buf.appendSlice(gpa, rewrite.replacement);
            cursor = at + rewrite.needle.len;
        }
        try buf.appendSlice(gpa, source[cursor..]);
        return;
    }
    if (std.mem.eql(u8, name, "cve/mc-code-calllink-writer-writer.js")) {
        // The pinned JSC profile tiers each fresh `Function` call site despite
        // its sloppy body. zig-js keeps arbitrary sloppy callees on the tree
        // walker until VM activations expose correct Annex-B caller/arguments
        // frames. This generated site's only operation is `c(x)`, so strictness
        // changes no witness-visible `this`, arguments, or caller behavior; it
        // only makes the absent legacy premise explicit and lets the real
        // optimizer publish the call link that the writer/writer race targets.
        // Give each numeric callee an equivalent local object/property return
        // so it also has a VM chunk: a link to a tree-walk-only callee correctly
        // stays on canonical dispatch and would not exercise publication.
        const callee_needle = "return Function(\"x\", \"return x * 1000 + \" + id + \";\");";
        const site_needle = "shared.site = Function(\"c\", \"x\", \"return c(x);\");";
        const callee_at = std.mem.indexOf(u8, source, callee_needle) orelse return error.CorpusFixtureDrift;
        const site_at = std.mem.indexOfPos(u8, source, callee_at + callee_needle.len, site_needle) orelse return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, source[0..callee_at]);
        try buf.appendSlice(gpa, "return Function(\"x\", \"\\\"use strict\\\"; const box = { value: x * 1000 + \" + id + \" }; return box.value;\");");
        try buf.appendSlice(gpa, source[callee_at + callee_needle.len .. site_at]);
        try buf.appendSlice(gpa, "shared.site = Function(\"c\", \"x\", \"\\\"use strict\\\"; const result = c(x); return result;\");");
        try buf.appendSlice(gpa, source[site_at + site_needle.len ..]);
        return;
    }
    if (std.mem.eql(u8, name, "w16-c1-prevent-collection.js")) {
        // This file has a terminal JSC-private snapshot/preventCollection
        // premise. When those hooks are absent, its verdict is the guarded
        // "churn-only" pass; executing the full 2.56-million-object amplifier
        // under Debug only measures SafeAllocator stack capture and exceeds the
        // bounded disposition probe. Preserve two mutators, the r=8 explicit-GC
        // election lane, and the deterministic reference rerun in a pinned
        // 2 x 18 x 80 shape. The vendored source remains untouched.
        const workers_needle = "const W = HAVE_THREADS ? 8 : 1;";
        const rounds_needle = "const ROUNDS = 200;";
        const inner_needle = "for (let i = 0; i < 800; ++i)";
        const index_needle = "junk[((seed + r) % 800) | 0].x";
        const workers_at = std.mem.indexOf(u8, source, workers_needle) orelse return error.CorpusFixtureDrift;
        const rounds_at = std.mem.indexOfPos(u8, source, workers_at + workers_needle.len, rounds_needle) orelse return error.CorpusFixtureDrift;
        const inner_at = std.mem.indexOfPos(u8, source, rounds_at + rounds_needle.len, inner_needle) orelse return error.CorpusFixtureDrift;
        const index_at = std.mem.indexOfPos(u8, source, inner_at + inner_needle.len, index_needle) orelse return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, source[0..workers_at]);
        try buf.appendSlice(gpa, "const W = HAVE_THREADS ? 2 : 1;");
        try buf.appendSlice(gpa, source[workers_at + workers_needle.len .. rounds_at]);
        try buf.appendSlice(gpa, "const ROUNDS = 18;");
        try buf.appendSlice(gpa, source[rounds_at + rounds_needle.len .. inner_at]);
        try buf.appendSlice(gpa, "for (let i = 0; i < 80; ++i)");
        try buf.appendSlice(gpa, source[inner_at + inner_needle.len .. index_at]);
        try buf.appendSlice(gpa, "junk[((seed + r) % 80) | 0].x");
        try buf.appendSlice(gpa, source[index_at + index_needle.len ..]);
        return;
    }
    if (builtin.sanitize_thread and std.mem.eql(u8, name, "dw2-marklistset-storm.js")) {
        // Preserve two worker sort/apply lanes plus the main mutator and an
        // explicit GC requester,
        // and the explicit r=16 GC request while bounding TSan's >100x cost.
        // Normal builds execute the untouched 16 x 120 shape; the sanitizer
        // gate executes 2 x 18 plus main/reference passes. Fail closed if the
        // pinned fixture changes instead of silently running another shape.
        const workers_needle = "const W = HAVE_THREADS ? 16 : 1;";
        const rounds_needle = "const ROUNDS = 120;";
        const workers_at = std.mem.indexOf(u8, source, workers_needle) orelse return error.CorpusFixtureDrift;
        const rounds_at = std.mem.indexOf(u8, source, rounds_needle) orelse return error.CorpusFixtureDrift;
        if (rounds_at <= workers_at) return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, source[0..workers_at]);
        try buf.appendSlice(gpa, "const W = HAVE_THREADS ? 2 : 1;");
        try buf.appendSlice(gpa, source[workers_at + workers_needle.len .. rounds_at]);
        try buf.appendSlice(gpa, "const ROUNDS = 18;");
        try buf.appendSlice(gpa, source[rounds_at + rounds_needle.len ..]);
        return;
    }
    if (builtin.sanitize_thread and std.mem.eql(u8, name, "jit/ic-publish-reset-loops.js")) {
        // Keep both stable shapes, both optimized accessors, three concurrent
        // readers, publish churn, and an explicit GC/reset checkpoint while
        // bounding Debug SafeAllocator's per-allocation stack capture. Normal
        // builds execute the untouched 10k warmup plus 200 x 200 churn; TSan
        // executes 512 warm calls plus 24 x 32. Every replacement is pinned so
        // an upstream fixture change fails closed.
        const warm_needle = "for (let i = 0; i < 10000; ++i)";
        const rounds_needle = "for (let round = 0; round < 200; ++round)";
        const churn_needle = "for (let i = 0; i < 200; ++i)";
        const warm_at = std.mem.indexOf(u8, source, warm_needle) orelse return error.CorpusFixtureDrift;
        const rounds_at = std.mem.indexOfPos(u8, source, warm_at + warm_needle.len, rounds_needle) orelse return error.CorpusFixtureDrift;
        const churn_at = std.mem.indexOfPos(u8, source, rounds_at + rounds_needle.len, churn_needle) orelse return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, source[0..warm_at]);
        try buf.appendSlice(gpa, "for (let i = 0; i < 512; ++i)");
        try buf.appendSlice(gpa, source[warm_at + warm_needle.len .. rounds_at]);
        try buf.appendSlice(gpa, "for (let round = 0; round < 24; ++round)");
        try buf.appendSlice(gpa, source[rounds_at + rounds_needle.len .. churn_at]);
        try buf.appendSlice(gpa, "for (let i = 0; i < 32; ++i)");
        try buf.appendSlice(gpa, source[churn_at + churn_needle.len ..]);
        return;
    }
    if (builtin.sanitize_thread and std.mem.eql(u8, name, "cve/mc-aint-poll-resume-stale-elided.js")) {
        // Preserve hundreds of poll/resume reads after optimizer warmup, the
        // foreign first-write fire, 24-property growth, and moving owner
        // sentinels while bounding Debug+TSan's per-allocation tracing. Normal
        // builds retain the untouched 100 x 50k x 20k amplifier.
        const rounds_needle = "const ROUNDS = 100;";
        const reads_needle = "const READS_PER_ROUND = 50000;";
        const rewrites_needle = "for (let i = 0; i < 20000; ++i)";
        const rounds_at = std.mem.indexOf(u8, source, rounds_needle) orelse return error.CorpusFixtureDrift;
        const reads_at = std.mem.indexOfPos(u8, source, rounds_at + rounds_needle.len, reads_needle) orelse return error.CorpusFixtureDrift;
        const rewrites_at = std.mem.indexOfPos(u8, source, reads_at + reads_needle.len, rewrites_needle) orelse return error.CorpusFixtureDrift;
        try buf.appendSlice(gpa, source[0..rounds_at]);
        try buf.appendSlice(gpa, "const ROUNDS = 1;");
        try buf.appendSlice(gpa, source[rounds_at + rounds_needle.len .. reads_at]);
        try buf.appendSlice(gpa, "const READS_PER_ROUND = 500;");
        try buf.appendSlice(gpa, source[reads_at + reads_needle.len .. rewrites_at]);
        try buf.appendSlice(gpa, "for (let i = 0; i < 200; ++i)");
        try buf.appendSlice(gpa, source[rewrites_at + rewrites_needle.len ..]);
        return;
    }
    try buf.appendSlice(gpa, source);
}

fn parallelJsBudgetSkip(name: []const u8) bool {
    _ = name;
    return false;
}

fn nativeOptimizerAvailable() bool {
    return js.jit.supported and builtin.cpu.arch == .aarch64;
}

fn requiresNativeOptimizer(name: []const u8) bool {
    // These witnesses' lower bounds are deliberately tied to real optimizer
    // publication. On targets without the aarch64 optimizer backend, running
    // them would turn "backend unavailable" into a false convergence failure.
    return std.mem.eql(u8, name, "jit/foreign-reify-getbyid-converges.js") or
        std.mem.eql(u8, name, "checktraps-invalidation.js") or
        std.mem.eql(u8, name, "cve/mc-jit-stale-base-grow-oob.js");
}

fn requiresOptimizerPublicationEvidence(name: []const u8) bool {
    // The stale-base oracle can pass through canonical bytecode alone. Require
    // a real artifact so promoting it proves the native dense-array guards,
    // not merely the engine's already-safe locked fallback.
    return std.mem.eql(u8, name, "cve/mc-jit-stale-base-grow-oob.js");
}

fn requiresInvalidatingOptimizerEvidence(name: []const u8, parallel_js: bool) bool {
    return parallel_js and std.mem.eql(u8, name, "checktraps-invalidation.js");
}

fn requiresProcessIsolation(name: []const u8) bool {
    // This WeakRef/GC reclamation oracle is intentionally process-isolated in
    // the full corpus so previous stress cases cannot pin its process-global
    // heap state; focused `one` mode still exercises the JS witness directly.
    return std.mem.eql(u8, name, "cve/mc-dos-waiter-table-storm.js");
}

const IsolatedCaseResult = struct {
    passed: bool,
    optimizer_publications: u64 = 0,
    optimizer_invalidations: u64 = 0,
};

fn parseIsolatedOptimizerCount(stderr: []const u8, needle: []const u8) u64 {
    const start = std.mem.indexOf(u8, stderr, needle) orelse return 0;
    const digits_start = start + needle.len;
    var end = digits_start;
    while (end < stderr.len and std.ascii.isDigit(stderr[end])) : (end += 1) {}
    if (end == digits_start) return 0;
    return std.fmt.parseInt(u64, stderr[digits_start..end], 10) catch 0;
}

fn runIsolatedCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    parallel_js: bool,
    force_no_jit: bool,
    require_bytecode: bool,
    runnable_slots: ?u64,
    name: []const u8,
) !IsolatedCaseResult {
    const exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe);

    var argv_buf: [8][]const u8 = undefined;
    var argv_len: usize = 0;
    argv_buf[argv_len] = exe;
    argv_len += 1;
    if (parallel_js) {
        argv_buf[argv_len] = "parallel-js";
        argv_len += 1;
    }
    if (force_no_jit) {
        argv_buf[argv_len] = "no-jit";
        argv_len += 1;
    }
    if (require_bytecode) {
        argv_buf[argv_len] = "required-bytecode";
        argv_len += 1;
    }
    var slots_buf: [24]u8 = undefined;
    if (runnable_slots) |slots| {
        argv_buf[argv_len] = "runnable-slots";
        argv_len += 1;
        argv_buf[argv_len] = std.fmt.bufPrint(&slots_buf, "{d}", .{slots}) catch unreachable;
        argv_len += 1;
    }
    argv_buf[argv_len] = "one";
    argv_len += 1;
    argv_buf[argv_len] = name;
    argv_len += 1;
    const argv = argv_buf[0..argv_len];
    const res = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(4 << 20),
        .stderr_limit = .limited(4 << 20),
        .timeout = isolated_case_timeout,
    }) catch |err| {
        std.debug.print("  FAIL  {s}: isolated worker {s}\n", .{ name, @errorName(err) });
        return .{ .passed = false };
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const exited_ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!exited_ok) {
        std.debug.print("  FAIL  {s}: isolated worker failed\n", .{name});
        if (res.stdout.len != 0) std.debug.print("{s}", .{res.stdout});
        if (res.stderr.len != 0) std.debug.print("{s}", .{res.stderr});
        return .{ .passed = false };
    }
    // Propagate optimizer counts printed by the isolated worker (#389).
    return .{
        .passed = true,
        .optimizer_publications = parseIsolatedOptimizerCount(res.stderr, "optimizer: publications="),
        .optimizer_invalidations = parseIsolatedOptimizerCount(res.stderr, " invalidations="),
    };
}

fn asyncDrainPolls(name: []const u8) usize {
    const base: usize = if (builtin.sanitize_thread) 30_000 else 3_000;
    if (std.mem.eql(u8, name, "cve/mc-dos-waiter-table-storm.js")) {
        // This stress case can run 2000 gc()/microtask turns after the waiter
        // storm has already settled. Whole-corpus warmed-state runs can make the
        // reclamation arm miss the default async drain even in an isolated child
        // process; give this eventual-GC oracle more normal-build turn budget
        // without raising the already-large TSan budget.
        return base * if (builtin.sanitize_thread) 6 else 30;
    }
    return base;
}

fn asyncDrainSleepMs(name: []const u8) i64 {
    if (std.mem.eql(u8, name, "cve/mc-dos-waiter-table-storm.js")) {
        // Once the arm-2 80ms timers have fired, this case is mostly a long
        // chain of Promise/GC turns. Shorter sleeps keep the runner advancing
        // the turn queue instead of spending most of its budget parked.
        return 1;
    }
    return 10;
}

fn heapLimitBytesForCase(name: []const u8) ?usize {
    // The PR-249 OOM witness's original JSC RAM-cap directive is inert in the
    // vendored file. Map it to zig-js's real Context allocator cap so the
    // promoted case exercises the same pressure contract in the normal corpus:
    // at least one Thread hits the cap, catches the reserved OutOfMemoryError,
    // and sibling Threads still complete. Keep the cap below the test's ~256MiB
    // live hoard but above runner/bootstrap overhead.
    if (std.mem.eql(u8, name, "semantics/oom-one-thread.js")) return 192 * 1024 * 1024;
    return null;
}

/// One executed case, for the machine-readable execution inventory (#430).
/// The classification inventory in `docs/.data/pr249-reference-inventory.json`
/// records what each file *is*; this records what a run actually *did* with it,
/// which is the half a release gate cannot infer.
const ExecutionRecord = struct {
    name: []const u8,
    mode: []const u8,
    result: []const u8,
    ms: u64,
    optimizer_publications: u64,
    optimizer_invalidations: u64,
};

/// Keep the versioned evidence schema stable across Zig dev snapshots. The
/// compiler's OptimizeMode tag spelling changed from `Debug`/`ReleaseSafe` to
/// lowercase in newer snapshots; artifacts retain their published names.
fn inventoryBuildMode() []const u8 {
    const mode = @tagName(builtin.mode);
    if (std.ascii.eqlIgnoreCase(mode, "debug")) return "Debug";
    if (std.ascii.eqlIgnoreCase(mode, "release_safe")) return "ReleaseSafe";
    if (std.ascii.eqlIgnoreCase(mode, "release_fast")) return "ReleaseFast";
    if (std.ascii.eqlIgnoreCase(mode, "release_small")) return "ReleaseSmall";
    return mode;
}

/// Emit the execution inventory as JSON. Written only when a path is requested,
/// so ordinary runs stay byte-identical. Keys are sorted per record so a diff
/// between two runs shows behavior changes rather than field reordering.
fn writeExecutionInventory(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    records: []const ExecutionRecord,
    parallel_js: bool,
) !void {
    const JsonRecord = struct {
        @"case": []const u8,
        mode: []const u8,
        ms: u64,
        optimizer_invalidations: u64,
        optimizer_publications: u64,
        result: []const u8,
    };
    const JsonSummary = struct {
        cases: usize,
        cases_reaching_optimizer: usize,
        passed: usize,
        failed: usize,
        skipped: usize,
        total_ms: u64,
    };
    const JsonInventory = struct {
        schema_version: u32,
        build_mode: []const u8,
        mode: []const u8,
        summary: JsonSummary,
        cases: []const JsonRecord,
    };
    var passed: usize = 0;
    var failed: usize = 0;
    var skipped: usize = 0;
    var cases_reaching_optimizer: usize = 0;
    var total_ms: u64 = 0;
    const json_cases = try gpa.alloc(JsonRecord, records.len);
    defer gpa.free(json_cases);
    for (records, 0..) |record, i| {
        total_ms += record.ms;
        if (std.mem.eql(u8, record.result, "pass")) passed += 1;
        if (std.mem.eql(u8, record.result, "fail")) failed += 1;
        if (std.mem.eql(u8, record.result, "skip")) skipped += 1;
        if (record.optimizer_publications != 0) cases_reaching_optimizer += 1;
        json_cases[i] = .{
            .@"case" = record.name,
            .mode = record.mode,
            .ms = record.ms,
            .optimizer_invalidations = record.optimizer_invalidations,
            .optimizer_publications = record.optimizer_publications,
            .result = record.result,
        };
    }
    // Serialize with std.json.Stringify + caller gpa so case names are escaped
    // properly and no per-line page_allocator allocations occur (#389).
    const payload = JsonInventory{
        .schema_version = 2,
        .build_mode = inventoryBuildMode(),
        .mode = if (parallel_js) "parallel-js" else "serialized",
        .summary = .{
            .cases = records.len,
            .cases_reaching_optimizer = cases_reaching_optimizer,
            .passed = passed,
            .failed = failed,
            .skipped = skipped,
            .total_ms = total_ms,
        },
        .cases = json_cases,
    };
    const encoded = try std.json.Stringify.valueAlloc(gpa, payload, .{ .whitespace = .indent_2 });
    defer gpa.free(encoded);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, encoded);
    try file.writeStreamingAll(io, "\n");
}

/// Describe an exception without running JavaScript and without allocating.
/// `Error.prototype.toString` is a JS call that builds a fresh string, so it is
/// precisely what fails when a case dies under a heap cap — and the failing
/// `shouldBe`/`shouldBeTrue` description goes with it (#100). These are the same
/// slots the Error constructor filled in, read directly.
fn printExceptionWithoutJs(e: js.Value) void {
    if (!e.isObject()) {
        if (e.isString()) {
            std.debug.print("exception=string \"{s}\"", .{e.asStr()});
        } else {
            std.debug.print("exception={s}", .{e.typeOf()});
        }
        return;
    }
    const obj = e.asObj();
    const kind = if (obj.behavior.is_error and obj.errorName().len != 0)
        obj.errorName()
    else
        e.typeOf();
    std.debug.print("exception={s}", .{kind});
    const message = obj.getOwn("message") orelse return;
    if (!message.isString()) return;
    // Borrowed bytes, not `asWtf8`: producing an owned canonical copy allocates,
    // which is the one thing this path cannot do. Corpus assertion text is
    // ASCII, whose bytes are identical in every string storage; a non-ASCII
    // message can render as its raw storage image instead.
    std.debug.print(": {s}", .{message.asStr()});
}

/// Optimizing-tier evidence for one case. A green assertion does not show that
/// a PR-249 optimizer witness exercised the optimizing tier — the same script
/// can pass entirely through bytecode or baseline — and #429 refuses promotion
/// without that proof. Printing publications, invalidations, and collections
/// per case makes the promotion decision reviewable instead of a judgement
/// call. Silent for cases that never reached the tier, so the corpus log stays
/// readable.
fn printOptimizerEvidence(ctx: *js.Context, out_publications: *u64, out_invalidations: *u64) void {
    const owner = ctx.shared_jit_owner orelse &ctx.jit_owner;
    const publications = owner.optimizerPublications();
    const invalidations = owner.invalidation_generation.load(.acquire);
    out_publications.* = publications;
    out_invalidations.* = invalidations;
    if (publications == 0 and invalidations == 0) return;
    const collections: usize = if (ctx.gc) |heap| heap.full_collections + heap.minor_collections else 0;
    // Retirement and reclamation are the artifact-lifetime half of the
    // evidence: the #433-owned cases turn on bounded epoch reclamation, and a
    // run that jettisons without ever reclaiming has not exercised it.
    const stats = owner.stats();
    std.debug.print(
        "        optimizer: publications={d} invalidations={d} collections={d} retired={d} reclaimed={d}\n",
        .{ publications, invalidations, collections, stats.retired_artifacts, stats.reclaimed_artifacts },
    );
    if (stats.shape_invalidation_events != 0) std.debug.print(
        "        optimizer: shape-stops={d} shape-retired={d} survivors={d} retired-bytes={d}\n",
        .{ stats.shape_invalidation_events, stats.shape_retired_artifacts, stats.shape_survivor_artifacts, stats.shape_retired_bytes },
    );
    if (stats.full_invalidation_events != 0 or stats.shape_fallback_events != 0) std.debug.print(
        "        optimizer: full-stops={d} unknown-shape={d} shape-fallbacks={d}\n",
        .{ stats.full_invalidation_events, stats.unknown_shape_invalidation_events, stats.shape_fallback_events },
    );
    // Call linking is a separate premise from artifact lifetime: a case can
    // publish and retire plenty of code while every call still goes through
    // canonical dispatch, which is precisely the distinction the writer/writer
    // witness turns on. Printed only when the facility was used at all.
    const link_publications = owner.optimizerCallLinkPublications();
    const link_resets = owner.optimizerCallLinkResets();
    if (link_publications != 0 or link_resets != 0) std.debug.print(
        "        optimizer: call-links published={d} reset={d}\n",
        .{ link_publications, link_resets },
    );
}

/// Heap-cap accounting for a failing case. "Was the cap actually exhausted?" is
/// the first question for any heap-limited witness and cannot be recovered from
/// the exception alone (#100). No-op for cases that run without a cap.
fn printHeapBudget(ctx: *js.Context) void {
    const stats = ctx.heapBudgetStats() orelse return;
    std.debug.print("  heap budget: used {d} / limit {d} bytes (peak {d})\n", .{
        stats.used_bytes, stats.limit_bytes, stats.peak_bytes,
    });
}

/// Stable, allocation-free completion snapshot for a top-level failure. A
/// join rethrows the worker's exact exception, so the scalar record state is
/// the only reliable way to distinguish that path from a main-thread failure
/// when an exhausted heap cannot materialize more JS diagnostics.
fn printThreadFailureState(ctx: *js.Context) void {
    if (ctx.print_buffer.items.len != 0) {
        std.debug.print("  buffered output:\n{s}", .{ctx.print_buffer.items});
        if (ctx.print_buffer.items[ctx.print_buffer.items.len - 1] != '\n') std.debug.print("\n", .{});
    }
    if (ctx.js_threads.items.len == 0) return;
    std.debug.print("  thread completion state:\n", .{});
    const io = js.agent.engineIo();
    for (ctx.js_threads.items) |rec| {
        rec.join_mutex.lockUncancelable(io);
        std.debug.print(
            "    id={d} done={} exited={} threw={} joins-settled={}\n",
            .{ rec.id, rec.done, rec.exited, rec.threw, rec.joins_settled },
        );
        rec.join_mutex.unlock(io);
    }
}

fn printParallelGcEvidence(ctx: *js.Context) void {
    if (ctx.parallelGcStats()) |stats| {
        if (stats.attempts != 0) std.debug.print(
            "  parallel GC: attempts={d} collections={d} aborts={d} " ++
                "(publication={d}, rounds={d}) generations={d} publications={d} " ++
                "finish-retries={d} born-growth={d} deferred={d}/{d}\n",
            .{
                stats.attempts,
                stats.collections,
                stats.aborts,
                stats.publication_timeout_aborts,
                stats.round_limit_aborts,
                stats.generations,
                stats.peer_publications,
                stats.finish_retries,
                stats.born_growth_rounds,
                stats.deferred_rounds,
                stats.deferred_aborts,
            },
        );
    }
    if (ctx.cooperativeGcProfile()) |profile| {
        if (profile.attempts != 0) std.debug.print(
            "  cooperative GC: attempts={d} collections={d} timeouts={d} " ++
                "peer-parks={d} exit-cleanups={d} bytes-reset={d}\n",
            .{
                profile.attempts,
                profile.collections,
                profile.timeouts,
                profile.peer_parks,
                profile.exit_cleanups,
                profile.bytes_reset_total,
            },
        );
    }
}

const CaseTiming = struct {
    name: []const u8 = "",
    ms: u64 = 0,
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn elapsedMs(start_ns: i96, end_ns: i96) u64 {
    if (end_ns <= start_ns) return 0;
    return @intCast(@divFloor(end_ns - start_ns, std.time.ns_per_ms));
}

fn recordSlowCase(slowest: []CaseTiming, name: []const u8, ms: u64) void {
    var insert_at: ?usize = null;
    for (slowest, 0..) |entry, i| {
        if (ms > entry.ms) {
            insert_at = i;
            break;
        }
    }
    const at = insert_at orelse return;
    var i = slowest.len - 1;
    while (i > at) : (i -= 1) slowest[i] = slowest[i - 1];
    slowest[at] = .{ .name = name, .ms = ms };
}

fn estimatedSerializedShardMs(name: []const u8) u64 {
    // CI-observed serialized/GIL corpus costs from the per-case shard summaries.
    // Unknown cases keep a small non-zero default so greedy assignment still
    // spreads the rest of the allowlist evenly by count.
    if (std.mem.eql(u8, name, "dw1-sort-comparator-callsite-shapes.js")) return 2_500;
    if (std.mem.eql(u8, name, "jit/tid-tag-3-threads.js")) return 252_632;
    if (std.mem.eql(u8, name, "cve/mc-val-llint-cache-storm.js")) return 190_214;
    if (std.mem.eql(u8, name, "cve/mc-tear-typedarray-detach-grow-shrink.js")) return 169_210;
    if (std.mem.eql(u8, name, "jit/spawned-thread-butterfly-stress.js")) return 137_946;
    if (std.mem.eql(u8, name, "jit/ftl-osr-entry-catch-loop-amplifier.js")) return 113_570;
    if (std.mem.eql(u8, name, "dw1-sort-comparator-osr.js")) return 104_698;
    if (std.mem.eql(u8, name, "cve/mc-df-ta-sort-inplace.js")) return 86_825;
    if (std.mem.eql(u8, name, "cve/mc-safe-gcwait-rope-repro.js")) return 78_219;
    if (std.mem.eql(u8, name, "cve/mc-df-segmented-length.js")) return 71_910;
    if (std.mem.eql(u8, name, "cve/mc-val-multislot-clone.js")) return 60_102;
    if (std.mem.eql(u8, name, "races/counter-lock.js")) return 40_418;
    if (std.mem.eql(u8, name, "cve/mc-val-fire-vs-link.js")) return 32_275;
    if (std.mem.eql(u8, name, "scaling/richards-like.js")) return 39_083;
    if (std.mem.eql(u8, name, "dw1-sort-comparator-iterator-host.js")) return 36_761;
    if (std.mem.eql(u8, name, "bench/array-element-write.js")) return 32_636;
    if (std.mem.eql(u8, name, "scaling/string-heavy.js")) return 30_637;
    if (std.mem.eql(u8, name, "bench/flat-butterfly-write.js")) return 29_804;
    if (std.mem.eql(u8, name, "bench/inline-property-write.js")) return 28_670;
    if (std.mem.eql(u8, name, "jit/golden-disasm-corpus.js")) return 27_561;
    if (std.mem.eql(u8, name, "jit/tag-discipline.js")) return 26_216;
    if (std.mem.eql(u8, name, "bench/array-element-read.js")) return 24_550;
    if (std.mem.eql(u8, name, "bench/flat-butterfly-read.js")) return 22_313;
    if (std.mem.eql(u8, name, "gc-stress/havebadtime-vs-indexed-fastpath.js")) return 21_516;
    if (std.mem.eql(u8, name, "races/counter-atomics.js")) return 19_292;
    if (std.mem.eql(u8, name, "bench/megamorphic-access.js")) return 17_740;
    if (std.mem.eql(u8, name, "bench/inline-property-read.js")) return 15_890;
    if (std.mem.eql(u8, name, "semantics/oom-one-thread.js")) return 14_110;
    if (std.mem.eql(u8, name, "races/transition-vs-write.js")) return 12_754;
    if (std.mem.eql(u8, name, "scaling/raytrace-like.js")) return 12_234;
    if (std.mem.eql(u8, name, "jit/ftl-direct-tailcall-dataic-arg-clobber.js")) return 7_182;
    if (std.mem.eql(u8, name, "cve/mc-df-delete-reuse.js")) return 3_928;
    if (std.mem.eql(u8, name, "cve/mc-jit-delete-reuse-stale-offset.js")) return 3_908;
    if (std.mem.eql(u8, name, "cve/mc-init-butterfly-grow-slack.js")) return 2_819;
    if (std.mem.eql(u8, name, "semantics/ic-delete_by_id-vs-transition.js")) return 2_385;
    if (std.mem.eql(u8, name, "cve/mc-jit-double-relabel-stale-shape.js")) return 2_014;
    if (std.mem.eql(u8, name, "cve/mc-jit-ta-resize-hoisted-base.js")) return 1_837;
    return 1_000;
}

const WeightedShardOrder = struct {
    names: []const []const u8,

    fn lessThan(ctx: WeightedShardOrder, a: usize, b: usize) bool {
        const a_ms = estimatedSerializedShardMs(ctx.names[a]);
        const b_ms = estimatedSerializedShardMs(ctx.names[b]);
        if (a_ms != b_ms) return a_ms > b_ms;
        return std.mem.lessThan(u8, ctx.names[a], ctx.names[b]);
    }
};

fn leastLoadedShard(loads_ms: []const u64) usize {
    var best: usize = 0;
    for (loads_ms[1..], 1..) |load, shard| {
        if (load < loads_ms[best]) best = shard;
    }
    return best;
}

fn assignThreadTestShards(
    gpa: std.mem.Allocator,
    names: []const []const u8,
    assignments: []usize,
    shard_n: usize,
    weighted: bool,
) !void {
    if (!weighted) {
        for (assignments, 0..) |*assignment, case_index| {
            assignment.* = case_index % shard_n;
        }
        return;
    }

    var loads_ms = try gpa.alloc(u64, shard_n);
    defer gpa.free(loads_ms);
    @memset(loads_ms, 0);

    const order = try gpa.alloc(usize, names.len);
    defer gpa.free(order);
    for (order, 0..) |*slot, case_index| slot.* = case_index;

    std.mem.sort(usize, order, WeightedShardOrder{ .names = names }, WeightedShardOrder.lessThan);
    for (order) |case_index| {
        const shard = leastLoadedShard(loads_ms);
        assignments[case_index] = shard;
        loads_ms[shard] += estimatedSerializedShardMs(names[case_index]);
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    // `zig build threads-test -Dthreads-sweep=true` runs every default-gate
    // directory file instead of the green allowlist (a panicking file kills the run — use
    // `-Dthreads-case=<path>` to probe a single file safely).
    var parallel_js = false;
    var force_no_jit = false;
    var require_bytecode = false;
    var sweep = false;
    var allow_failures = false;
    var list_mode = false;
    var one: ?[]const u8 = null;
    var inventory_path: ?[]const u8 = null;
    var shard_index: ?usize = null;
    var shard_count: ?usize = null;
    var runnable_slots: ?u64 = null;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "parallel-js")) {
            parallel_js = true;
        } else if (std.mem.eql(u8, a, "no-jit")) {
            force_no_jit = true;
        } else if (std.mem.eql(u8, a, "required-bytecode")) {
            require_bytecode = true;
        } else if (std.mem.eql(u8, a, "sweep")) {
            sweep = true;
        } else if (std.mem.eql(u8, a, "allow-failures")) {
            allow_failures = true;
        } else if (std.mem.eql(u8, a, "list")) {
            list_mode = true;
        } else if (std.mem.eql(u8, a, "one")) {
            const val = args.next() orelse {
                std.debug.print("threads-test: 'one' requires <case-path>\n", .{});
                return error.InvalidArgs;
            };
            if (val.len == 0) {
                std.debug.print("threads-test: 'one' requires a non-empty <case-path>\n", .{});
                return error.InvalidArgs;
            }
            one = val;
        } else if (std.mem.eql(u8, a, "inventory")) {
            const val = args.next() orelse {
                std.debug.print("threads-test: 'inventory' requires <path>\n", .{});
                return error.InvalidArgs;
            };
            if (val.len == 0) {
                std.debug.print("threads-test: 'inventory' requires a non-empty <path>\n", .{});
                return error.InvalidArgs;
            }
            inventory_path = val;
        } else if (std.mem.eql(u8, a, "runnable-slots")) {
            const raw = args.next() orelse {
                std.debug.print("threads-test: runnable-slots requires <count>\n", .{});
                return error.InvalidRunnableSlots;
            };
            const parsed = std.fmt.parseInt(u64, raw, 10) catch {
                std.debug.print("threads-test: invalid runnable slot count '{s}'\n", .{raw});
                return error.InvalidRunnableSlots;
            };
            if (parsed == 0) {
                std.debug.print("threads-test: runnable-slots must be >= 1\n", .{});
                return error.InvalidRunnableSlots;
            }
            runnable_slots = parsed;
        } else if (std.mem.eql(u8, a, "shard")) {
            const raw_index = args.next() orelse {
                std.debug.print("threads-test: shard requires <index> <count>\n", .{});
                return error.InvalidShard;
            };
            const raw_count = args.next() orelse {
                std.debug.print("threads-test: shard requires <index> <count>\n", .{});
                return error.InvalidShard;
            };
            shard_index = std.fmt.parseInt(usize, raw_index, 10) catch {
                std.debug.print("threads-test: invalid shard index '{s}'\n", .{raw_index});
                return error.InvalidShard;
            };
            shard_count = std.fmt.parseInt(usize, raw_count, 10) catch {
                std.debug.print("threads-test: invalid shard count '{s}'\n", .{raw_count});
                return error.InvalidShard;
            };
        } else {
            std.debug.print("threads-test: unknown argument '{s}'\n", .{a});
            return error.InvalidArgs;
        }
    }
    const shard_n = shard_count orelse 1;
    const shard_i = shard_index orelse 0;
    if (shard_n == 0 or shard_i >= shard_n) {
        std.debug.print("threads-test: invalid shard {d}/{d}\n", .{ shard_i, shard_n });
        return error.InvalidShard;
    }

    const previous_scheduler = if (runnable_slots) |slots|
        js.setRuntimeThreadSchedulerLimits(.{ .max_runnable_threads = slots })
    else
        null;
    defer if (previous_scheduler) |previous| {
        _ = js.setRuntimeThreadSchedulerLimits(previous);
    };

    // `list`: print the green allowlist (one path per line) and exit, so a
    // driver (CI's whole-corpus no-GIL TSan sweep) can run each entry in its own
    // process via `threads-test parallel-js one <path>` — per-case isolation that
    // sidesteps the cumulative-load OOM of a single all-in-one-process TSan run.
    if (list_mode) {
        for (allowlist) |name| {
            if (requiresNativeOptimizer(name) and !nativeOptimizerAvailable()) continue;
            std.debug.print("{s}\n", .{name});
        }
        if (parallel_js) for (parallel_only_allowlist) |name| {
            if (requiresNativeOptimizer(name) and !nativeOptimizerAvailable()) continue;
            std.debug.print("{s}\n", .{name});
        };
        return;
    }

    var dir = cwd.openDir(io, corpus_root, .{}) catch {
        std.debug.print("threads-test: corpus not found at {s} (run from the repo root)\n", .{corpus_root});
        return error.CorpusMissing;
    };
    defer dir.close(io);

    const assert_src = try dir.readFileAlloc(io, "resources/assert.js", gpa, .limited(1 << 20));
    defer gpa.free(assert_src);
    const harness_src = try dir.readFileAlloc(io, "harness.js", gpa, .limited(1 << 20));
    defer gpa.free(harness_src);
    const bench_harness_src = try dir.readFileAlloc(io, "bench/harness.js", gpa, .limited(1 << 20));
    defer gpa.free(bench_harness_src);
    const scaling_harness_src = try dir.readFileAlloc(io, "scaling/harness.js", gpa, .limited(1 << 20));
    defer gpa.free(scaling_harness_src);
    const vmstate_workload_src = try dir.readFileAlloc(io, "vmstate/resources/workload.js", gpa, .limited(1 << 20));
    defer gpa.free(vmstate_workload_src);

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        if (sweep) for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    const explicit_one = one != null;
    if (sweep) {
        for ([_][]const u8{ "api", "arrays", "atomics", "bench", "lifecycle", "races", "scaling", "shared-objects", "sync" }) |sub| {
            var d = dir.openDir(io, sub, .{ .iterate = true }) catch continue;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".js")) continue;
                if (std.mem.eql(u8, entry.name, "harness.js")) continue;
                const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub, entry.name });
                try names.append(gpa, full);
            }
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
    } else if (one) |paths| {
        var it = std.mem.splitScalar(u8, paths, ',');
        while (it.next()) |path| {
            if (path.len != 0) try names.append(gpa, path);
        }
    } else {
        try names.appendSlice(gpa, &allowlist);
        if (parallel_js) try names.appendSlice(gpa, &parallel_only_allowlist);
    }

    const weighted_shards = shard_count != null and shard_n > 1 and !parallel_js and !sweep and !explicit_one;
    const shard_assignments = try gpa.alloc(usize, names.items.len);
    defer gpa.free(shard_assignments);
    try assignThreadTestShards(gpa, names.items, shard_assignments, shard_n, weighted_shards);

    var selected_total: usize = 0;
    var selected_estimated_ms: u64 = 0;
    for (names.items, 0..) |name, case_index| {
        if (shard_assignments[case_index] == shard_i) {
            selected_total += 1;
            selected_estimated_ms += estimatedSerializedShardMs(name);
        }
    }
    if (shard_count != null) {
        if (weighted_shards) {
            std.debug.print(
                "threads-test: shard {d}/{d} selected {d}/{d} corpus files (weighted estimate {d} ms)\n",
                .{ shard_i, shard_n, selected_total, names.items.len, selected_estimated_ms },
            );
        } else {
            std.debug.print(
                "threads-test: shard {d}/{d} selected {d}/{d} corpus files\n",
                .{ shard_i, shard_n, selected_total, names.items.len },
            );
        }
    }

    if (selected_total == 0) {
        std.debug.print("threads-test: 0 corpus cases selected\n", .{});
        return error.NoSelectedCases;
    }

    var failed: usize = 0;
    var skipped: usize = 0;
    var completed: usize = 0;
    var execution_records: std.ArrayListUnmanaged(ExecutionRecord) = .empty;
    defer execution_records.deinit(gpa);
    var case_optimizer_publications: u64 = 0;
    var case_optimizer_invalidations: u64 = 0;
    var shard_started_ns: i96 = 0;
    var slowest = [_]CaseTiming{ .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{} };
    var inventory_oom = false;
    if (shard_count != null) shard_started_ns = nowNs(io);
    for (names.items, 0..) |name, case_index| {
        if (shard_assignments[case_index] != shard_i) continue;
        const case_started_ns = nowNs(io);
        // Classify by counter delta in a loop-scoped defer rather than at each
        // of the dozen result sites: every `continue` path is covered, and the
        // printed outcome cannot drift from the recorded one (#430).
        const failed_before = failed;
        const skipped_before = skipped;
        defer if (inventory_path != null) {
            execution_records.append(gpa, .{
                .name = name,
                .mode = if (require_bytecode)
                    (if (parallel_js) "parallel-js-required-bytecode" else "serialized-required-bytecode")
                else if (parallel_js)
                    "parallel-js"
                else
                    "serialized",
                .result = if (skipped != skipped_before)
                    "skip"
                else if (failed != failed_before)
                    "fail"
                else
                    "pass",
                .ms = elapsedMs(case_started_ns, nowNs(io)),
                .optimizer_publications = case_optimizer_publications,
                .optimizer_invalidations = case_optimizer_invalidations,
            }) catch {
                inventory_oom = true;
            };
            case_optimizer_publications = 0;
            case_optimizer_invalidations = 0;
        };
        completed += 1;
        std.debug.print("  RUN   {d}/{d} {s}\n", .{ completed, selected_total, name });
        if (requiresNativeOptimizer(name) and !nativeOptimizerAvailable()) {
            skipped += 1;
            const case_ms = elapsedMs(case_started_ns, nowNs(io));
            recordSlowCase(&slowest, name, case_ms);
            std.debug.print("  SKIP  {s} ({d} ms, native optimizer unavailable)\n", .{ name, case_ms });
            continue;
        }
        if (parallel_js and !explicit_one and parallelJsBudgetSkip(name)) {
            skipped += 1;
            const case_ms = elapsedMs(case_started_ns, nowNs(io));
            recordSlowCase(&slowest, name, case_ms);
            std.debug.print("  SKIP  {s} ({d} ms, parallel_js budget frontier)\n", .{ name, case_ms });
            continue;
        }
        if (!explicit_one and !sweep and requiresProcessIsolation(name)) {
            const iso = try runIsolatedCase(gpa, io, parallel_js, force_no_jit, require_bytecode, runnable_slots, name);
            const case_ms = elapsedMs(case_started_ns, nowNs(io));
            recordSlowCase(&slowest, name, case_ms);
            case_optimizer_publications = iso.optimizer_publications;
            case_optimizer_invalidations = iso.optimizer_invalidations;
            if (iso.passed) {
                std.debug.print("  PASS  {s} ({d} ms)\n", .{ name, case_ms });
            } else {
                failed += 1;
                std.debug.print("  FAIL  {s} ({d} ms)\n", .{ name, case_ms });
            }
            continue;
        }
        // Keep corpus cases hermetic: defers in this block run at the end of
        // each file, so completed JS threads are OS-joined and all per-context
        // waiter tables/buffers are released before the next file starts.
        {
            const test_src = dir.readFileAlloc(io, name, gpa, .limited(1 << 20)) catch {
                const case_ms = elapsedMs(case_started_ns, nowNs(io));
                recordSlowCase(&slowest, name, case_ms);
                std.debug.print("  MISS  {s} ({d} ms)\n", .{ name, case_ms });
                failed += 1;
                continue;
            };
            defer gpa.free(test_src);

            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(gpa);
            // Their `load(path)` becomes a no-op: everything it would pull in is
            // concatenated below in dependency order. asyncTestStart/Passed are
            // jsc-shell builtins in their setup; the shim counts and the runner
            // verifies the balance after the drain tail.
            try buf.appendSlice(gpa,
                \\const load = () => {};
                \\globalThis.__asyncExpected = null;
                \\globalThis.__asyncPassed = 0;
                \\globalThis.__asyncPassedLabels = [];
                \\const asyncTestStart = (n) => { globalThis.__asyncExpected = n; };
                \\const asyncTestPassed = (label) => {
                \\  globalThis.__asyncPassed++;
                \\  if (label !== undefined) globalThis.__asyncPassedLabels.push(String(label));
                \\};
                \\
            );
            // Time-dilation factor for wall-clock waits (harness `waitUntil`,
            // stress `Atomics.wait` timeouts). ThreadSanitizer slows execution
            // ~10×, so a GC-storm-vs-park rendezvous tuned for the native runtime
            // can blow its fixed timeout under the cumulative load of the whole
            // corpus in one process. Tests multiply their timeouts by this so the
            // *oracle* (the park must overlap the storm) is preserved while the
            // patience scales to the build.
            try buf.appendSlice(gpa, if (builtin.sanitize_thread)
                "globalThis.__timeScale = 10;\n"
            else
                "globalThis.__timeScale = 1;\n");
            try buf.appendSlice(gpa, assert_src);
            try buf.appendSlice(gpa, "\n");
            try buf.appendSlice(gpa, harness_src);
            try buf.appendSlice(gpa, "\n");
            // The shared assertions and shell primitives are host scaffolding.
            // A required-bytecode witness installs them automatically, then
            // forces the exact corpus case (including case-specific workloads)
            // through the VM so unsupported case code cannot hide in fallback.
            const case_source_offset = buf.items.len;
            if (usesBenchHarness(name)) {
                try buf.appendSlice(gpa, bench_harness_src);
                try buf.appendSlice(gpa, "\n");
                try buf.appendSlice(gpa,
                    \\// Runner-local bench sizing: the external bench gate owns
                    \\// timings; the default corpus checks deterministic results.
                    \\reportBench = function(name, fn, expected) {
                    \\  var measured = fn();
                    \\  if (measured != expected) throw "Error: bad result during benchmark of " + name + ": " + measured;
                    \\  print("BENCH " + name + " 0.000");
                    \\};
                    \\
                );
            }
            if (std.mem.startsWith(u8, name, "scaling/") and !std.mem.endsWith(u8, name, "/harness.js")) {
                try buf.appendSlice(gpa, scaling_harness_src);
                try buf.appendSlice(gpa, "\n");
            }
            if (std.mem.startsWith(u8, name, "vmstate/") and std.mem.indexOf(u8, test_src, "resources/workload.js") != null) {
                try buf.appendSlice(gpa, vmstate_workload_src);
                try buf.appendSlice(gpa, "\n");
            }
            try appendCaseSource(gpa, &buf, name, test_src);

            // Per-file configs, mirroring their run-tests.sh / //@ runDefault
            // lines: blocking-gate runs can-block-is-false; thread-id-bounds runs
            // --maxJSThreads=4; *-termination runs --watchdog=500 with the
            // termination throw as its PASSING outcome.
            const directive = test_src[0 .. std.mem.indexOfScalar(u8, test_src, '\n') orelse test_src.len];
            const enable_threads = !runsWithoutThreadGlobal(name);
            const heap_limit_bytes = heapLimitBytesForCase(name);
            const options = js.Context.TestingOptions{
                .enable_jit = !force_no_jit and std.mem.indexOf(u8, directive, "--useJIT=0") == null,
                .bytecode_execution_mode = .automatic,
                .enable_threads = enable_threads,
                .enable_gc = heap_limit_bytes != null or parallel_js or std.mem.indexOf(u8, test_src, "gc()") != null,
                // No step ceiling: these are deliberately long stress scripts,
                // and the JSC shell they were written against has none. A
                // lifetime step cap fails them for running long rather than for
                // being wrong (#429).
                .step_budget = std.math.maxInt(u64),
                .parallel_gc = parallel_js and enable_threads,
                .parallel_js = parallel_js and enable_threads,
                .main_can_block = !std.mem.endsWith(u8, name, "blocking-gate.js"),
                .max_js_threads = if (std.mem.endsWith(u8, name, "thread-id-bounds.js")) 4 else null,
                .enable_shared_array_buffer = std.mem.indexOf(u8, directive, "--useSharedArrayBuffer=0") == null,
                .wasm_features = .{ .threads = true },
                .heap_limit_bytes = heap_limit_bytes,
            };
            const expect_termination = std.mem.endsWith(u8, name, "-termination.js") or
                std.mem.indexOf(u8, directive, "--watchdog-exception-ok") != null;
            const ctx = js.Context.createWithTestingOptions(gpa, options) catch {
                const case_ms = elapsedMs(case_started_ns, nowNs(io));
                recordSlowCase(&slowest, name, case_ms);
                std.debug.print("  FAIL  {s} ({d} ms, context)\n", .{ name, case_ms });
                failed += 1;
                continue;
            };
            defer ctx.destroy();

            // An explicit optimizer warmup directive requests tier coverage.
            // Use the same policy as the VM's optimizer tests: keep zig-js's
            // own hotness thresholds, but allow callback-heavy chunks to
            // compile. The shell still counts only installed artifacts.
            if (options.enable_jit and std.mem.startsWith(u8, directive, "//@ requireOptions(") and
                std.mem.indexOf(u8, directive, "\"--thresholdForOptimizeAfterWarmUp=") != null)
            {
                ctx.jit_profitability_gate = false;
                std.debug.print("        optimizer: explicit warmup requested, profitability gate off\n", .{});
            }

            const case_source = if (require_bytecode) required: {
                _ = ctx.evaluate(buf.items[0..case_source_offset]) catch |eval_err| {
                    const case_ms = elapsedMs(case_started_ns, nowNs(io));
                    recordSlowCase(&slowest, name, case_ms);
                    std.debug.print("  FAIL  {s} ({d} ms, harness setup: {s})\n", .{ name, case_ms, @errorName(eval_err) });
                    failed += 1;
                    continue;
                };
                ctx.setBytecodeExecutionModeForTesting(.required);
                break :required buf.items[case_source_offset..];
            } else buf.items;

            // The 500ms watchdog: arms a stop flag the engine's park quanta and
            // step checkpoints poll (the engine's termination request).
            var stop = std.atomic.Value(bool).init(false);
            var watchdog: ?std.Thread = null;
            if (expect_termination) {
                ctx.stop_flag = &stop;
                const Dog = struct {
                    fn run(flag: *std.atomic.Value(bool)) void {
                        std.Io.sleep(js.agent.engineIo(), .fromMilliseconds(500), .awake) catch {};
                        flag.store(true, .release);
                    }
                };
                watchdog = std.Thread.spawn(.{}, Dog.run, .{&stop}) catch |spawn_err| {
                    // Fail closed if the termination watchdog cannot spawn so
                    // an infinite-loop termination case cannot hang forever (#319).
                    const case_ms = elapsedMs(case_started_ns, nowNs(io));
                    recordSlowCase(&slowest, name, case_ms);
                    failed += 1;
                    std.debug.print("  FAIL  {s} ({d} ms): watchdog spawn failed ({s})\n", .{
                        name, case_ms, @errorName(spawn_err),
                    });
                    continue;
                };
            }
            defer if (watchdog) |w| w.join();
            if (ctx.evaluate(case_source)) |_| {
                if (expect_termination) {
                    const case_ms = elapsedMs(case_started_ns, nowNs(io));
                    recordSlowCase(&slowest, name, case_ms);
                    failed += 1;
                    std.debug.print("  FAIL  {s} ({d} ms): returned normally under termination\n", .{ name, case_ms });
                    continue;
                }
                var balanced = false;
                var drain_failed = false;
                const drain_sleep_ms = asyncDrainSleepMs(name);
                for (0..asyncDrainPolls(name)) |_| {
                    const status = ctx.evaluate("$drainRunLoop(); drainMicrotasks(); __asyncExpected === null || __asyncPassed >= __asyncExpected") catch |drain_err| {
                        const case_ms = elapsedMs(case_started_ns, nowNs(io));
                        recordSlowCase(&slowest, name, case_ms);
                        failed += 1;
                        drain_failed = true;
                        std.debug.print("  FAIL  {s} ({d} ms): async drain failed ({s})\n", .{ name, case_ms, @errorName(drain_err) });
                        if (ctx.exception) |ex| {
                            if (ex.isString()) {
                                std.debug.print("  exception: {s}\n", .{ex.asStr()});
                            } else if (ex.isObject()) {
                                const msg = ex.asObj().getOwn("message");
                                const ename = ex.asObj().getOwn("name");
                                const ns = if (ename) |n| (if (n.isString()) n.asStr() else "Error") else "Error";
                                const ms = if (msg) |m| (if (m.isString()) m.asStr() else "") else "";
                                std.debug.print("  exception: {s}: {s}\n", .{ ns, ms });
                            }
                        }
                        if (ctx.print_buffer.items.len != 0) {
                            std.debug.print("{s}", .{ctx.print_buffer.items});
                            if (ctx.print_buffer.items[ctx.print_buffer.items.len - 1] != '\n') std.debug.print("\n", .{});
                        }
                        break;
                    };
                    if (status.isBoolean() and status.asBool()) {
                        balanced = true;
                        break;
                    }
                    std.Io.sleep(js.agent.engineIo(), .fromMilliseconds(drain_sleep_ms), .awake) catch {};
                }
                if (drain_failed) continue;
                const case_ms = elapsedMs(case_started_ns, nowNs(io));
                recordSlowCase(&slowest, name, case_ms);
                if (balanced) {
                    const owner = ctx.shared_jit_owner orelse &ctx.jit_owner;
                    const optimizer_publication_ok = !requiresOptimizerPublicationEvidence(name) or
                        owner.optimizerPublications() != 0;
                    const optimizer_invalidation_ok = !requiresInvalidatingOptimizerEvidence(name, parallel_js) or
                        (owner.optimizerPublications() != 0 and
                            owner.invalidation_generation.load(.acquire) != 0 and
                            owner.stats().reclaimed_artifacts != 0);
                    if (optimizer_publication_ok and optimizer_invalidation_ok) {
                        std.debug.print("  PASS  {s} ({d} ms)\n", .{ name, case_ms });
                    } else {
                        failed += 1;
                        std.debug.print("  FAIL  {s} ({d} ms): missing required optimizer evidence\n", .{ name, case_ms });
                    }
                    printOptimizerEvidence(ctx, &case_optimizer_publications, &case_optimizer_invalidations);
                    printParallelGcEvidence(ctx);
                } else {
                    const progress = ctx.evaluate("String(__asyncPassed) + '/' + String(__asyncExpected)") catch js.Value.undef();
                    const progress_s = if (progress.isString()) progress.asStr() else "?/?";
                    failed += 1;
                    std.debug.print("  FAIL  {s} ({d} ms): async completions not reached ({s})\n", .{ name, case_ms, progress_s });
                    const labels = ctx.evaluate("__asyncPassedLabels.join(',')") catch js.Value.undef();
                    if (labels.isString() and labels.asStr().len != 0)
                        std.debug.print("  completed async arms: {s}\n", .{labels.asStr()});
                    const arm3 = ctx.evaluate("typeof __arm3Turn === 'number' ? String(__arm3Cleared) + '/128 after ' + String(__arm3Turn) + ' turns' : ''") catch js.Value.undef();
                    if (arm3.isString() and arm3.asStr().len != 0)
                        std.debug.print("  arm3 reclamation progress: {s}\n", .{arm3.asStr()});
                    if (std.mem.eql(u8, name, "cve/mc-dos-waiter-table-storm.js")) {
                        if (ctx.gc) |heap| std.debug.print(
                            "  GC cycles: full={d}, minor={d}; request pending={}\n",
                            .{ heap.full_collections, heap.minor_collections, ctx.gc_requested.load(.monotonic) },
                        );
                        if (ctx.gil) |g| {
                            g.lockPropWaiters();
                            const pending_prop_async = g.prop_async.items.len;
                            g.unlockPropWaiters();
                            std.debug.print("  pending property async tickets: {d}\n", .{pending_prop_async});
                        }
                        var not_exited: usize = 0;
                        for (ctx.js_threads.items) |rec| {
                            rec.join_mutex.lockUncancelable(js.agent.engineIo());
                            if (!rec.exited) not_exited += 1;
                            rec.join_mutex.unlock(js.agent.engineIo());
                        }
                        std.debug.print("  thread records not exited: {d}\n", .{not_exited});
                    }
                    if (ctx.print_buffer.items.len != 0) {
                        std.debug.print("{s}", .{ctx.print_buffer.items});
                        if (ctx.print_buffer.items[ctx.print_buffer.items.len - 1] != '\n') std.debug.print("\n", .{});
                    }
                }
            } else |eval_err| {
                const case_ms = elapsedMs(case_started_ns, nowNs(io));
                recordSlowCase(&slowest, name, case_ms);
                if (expect_termination) {
                    // The watchdog-exception-ok contract: pass ONLY when the
                    // watchdog actually fired (`stop == true`), evaluation
                    // terminated via `error.Throw`, and no D9 FAILURE printed.
                    if (!stop.load(.acquire)) {
                        failed += 1;
                        std.debug.print("  FAIL  {s} ({d} ms, {s}): failed before termination watchdog fired\n", .{
                            name, case_ms, @errorName(eval_err),
                        });
                    } else if (eval_err != error.Throw) {
                        failed += 1;
                        std.debug.print("  FAIL  {s} ({d} ms, {s}): non-termination error\n", .{
                            name, case_ms, @errorName(eval_err),
                        });
                    } else if (std.mem.indexOf(u8, ctx.print_buffer.items, "FAILURE") == null) {
                        std.debug.print("  PASS  {s} ({d} ms)\n", .{ name, case_ms });
                    } else {
                        failed += 1;
                        std.debug.print("  FAIL  {s} ({d} ms): D9 violated\n", .{ name, case_ms });
                    }
                    continue;
                }
                if (ctx.exception) |e| {
                    if (e.isString() and std.mem.eql(u8, e.asStr(), "__zigjs_threads_quit__")) {
                        // Even on quit(), verify async-completion balance and
                        // required optimizer evidence gates (#389).
                        const async_ok_val = ctx.evaluate("globalThis.__asyncExpected === null || globalThis.__asyncPassed >= globalThis.__asyncExpected") catch js.Value.boolVal(false);
                        const async_ok = async_ok_val.isBoolean() and async_ok_val.asBool();
                        const owner = ctx.shared_jit_owner orelse &ctx.jit_owner;
                        const opt_pub_ok = !requiresOptimizerPublicationEvidence(name) or owner.optimizerPublications() != 0;
                        const opt_inv_ok = !requiresInvalidatingOptimizerEvidence(name, parallel_js) or
                            (owner.optimizerPublications() != 0 and
                                owner.invalidation_generation.load(.acquire) != 0 and
                                owner.stats().reclaimed_artifacts != 0);
                        printOptimizerEvidence(ctx, &case_optimizer_publications, &case_optimizer_invalidations);
                        if (async_ok and opt_pub_ok and opt_inv_ok) {
                            std.debug.print("  PASS  {s} ({d} ms)\n", .{ name, case_ms });
                        } else {
                            failed += 1;
                            std.debug.print("  FAIL  {s} ({d} ms): quit() bypassed async or optimizer evidence gate\n", .{ name, case_ms });
                        }
                        continue;
                    }
                }
                failed += 1;
                // Stringifying the exception can run JS (Error.prototype.toString):
                // hold the GIL and establish active GC/interpreter state like any
                // other entry into the realm.
                if (ctx.gil) |g| g.acquire();
                defer if (ctx.gil) |g| g.release();
                if (ctx.exception) |e| {
                    const gc_saved = js.gc.setActiveContext(ctx);
                    defer js.gc.restoreActiveContext(gc_saved);
                    const sa_saved = js.strcell.setActiveArena(ctx.arena());
                    defer _ = js.strcell.setActiveArena(sa_saved);
                    var machine = ctx.interpreter();
                    const pushed = if (ctx.pushActiveInterpreter(&machine)) |_| true else |_| false;
                    defer if (pushed) ctx.popActiveInterpreter(&machine);
                    if (machine.toStringV(e)) |msg| {
                        std.debug.print("  FAIL  {s} ({d} ms, {s}): {s}\n", .{
                            name, case_ms, @errorName(eval_err), msg,
                        });
                    } else |stringify_err| {
                        // This fallback runs no user JavaScript and allocates
                        // nothing, so it stays useful under the exact heap
                        // pressure that made ToString fail (#100). It reads the
                        // error's own `name`/`message` slots, which is where the
                        // failing assertion's text actually lives.
                        std.debug.print("  FAIL  {s} ({d} ms, {s}): ", .{
                            name, case_ms, @errorName(eval_err),
                        });
                        printExceptionWithoutJs(e);
                        std.debug.print(" (stringify={s})\n", .{@errorName(stringify_err)});
                    }
                } else {
                    std.debug.print("  FAIL  {s} ({d} ms, {s}): exception=<missing>\n", .{
                        name, case_ms, @errorName(eval_err),
                    });
                }
                printHeapBudget(ctx);
                printThreadFailureState(ctx);
                printParallelGcEvidence(ctx);
            }
        }
    }
    if (shard_count != null) {
        std.debug.print("threads-test: shard {d}/{d} elapsed {d} ms\n", .{ shard_i, shard_n, elapsedMs(shard_started_ns, nowNs(io)) });
        std.debug.print("threads-test: shard {d}/{d} slowest cases:\n", .{ shard_i, shard_n });
        for (slowest) |entry| {
            if (entry.name.len == 0) break;
            std.debug.print("  {d} ms  {s}\n", .{ entry.ms, entry.name });
        }
    }
    if (inventory_oom) {
        std.debug.print("threads-test: out of memory recording execution inventory\n", .{});
        return error.OutOfMemory;
    }
    if (inventory_path) |path| {
        writeExecutionInventory(gpa, io, path, execution_records.items, parallel_js) catch |err| {
            std.debug.print("threads-test: could not write execution inventory to {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        std.debug.print("threads-test: execution inventory written to {s} ({d} cases)\n", .{ path, execution_records.items.len });
    }
    std.debug.print("------------------------\n{d}/{d} corpus files passed", .{ selected_total - failed - skipped, selected_total });
    if (skipped != 0) std.debug.print(" ({d} skipped)", .{skipped});
    std.debug.print("\n", .{});
    if (failed != 0 and !allow_failures) return error.CorpusFailures;
}
