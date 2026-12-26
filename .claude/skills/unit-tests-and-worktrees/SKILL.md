---
name: unit-tests-and-worktrees
description: Run zig-js unit tests efficiently, respect workstation memory and swap limits, avoid VM vs tree-walker blind spots, and isolate edits in git worktrees when concurrent agents are active. Use when running zig build test or test-parallel, debugging test hangs or timeouts, checking memory pressure before builds, working with zig-js worktrees, or authenticating gh on macOS.
---

# Unit tests, memory bounds, and worktree discipline

Operational workflows distilled from day-to-day AI and developer sessions on
`zig-js`. Pair this with [`CLAUDE.md`](../../../CLAUDE.md) for general rules.

## 1. Running unit tests without wasting cores or RAM

- Prefer bounded parallel sharding over bare `zig build test` (which runs single-threaded per process):
  ```bash
  zig build test-parallel -Dunit-jobs=2
  ```
- `-Dunit-jobs=N` selects shard count without relinking — all shards share one
  compiled binary. Per-shard logs land in `.zig-cache/unit-shards/` (override
  with `-Dunit-log-dir=<path>`), and slow tests (>1 s) are reported.
- **Workstation memory safety (18 GB RAM macOS):**
  - Check active builds and memory before compiling:
    `pgrep -fl 'zig|home-tool|test'`, `memory_pressure | tail -n 1`, `sysctl vm.swapusage`.
  - Never run more than **1 heavy `zig build`** at a time (`-j1` or `-j2`).
  - Keep `-Dunit-jobs` at **2 max** on constrained hosts — do not fan out 5-8 shards concurrently.
  - Re-running tests on already-built binaries is far cheaper than recompiling.
- **Measure concurrency/corpus workloads in `ReleaseSafe`, not `Debug`.**
  `Debug` captures stack traces on every allocation (~10x slower) and produces
  false timeouts in `threads-test` / PR-249 cases.

## 2. Coverage blind spots to test explicitly

- **`test262` exercises the tree-walking interpreter (`src/interpreter.zig`), NOT the bytecode VM (`src/compiler.zig`, `src/vm.zig`).**
  Whenever you change bytecode emission, stack discipline, tail calls,
  generators/async suspend-resume, or VM opcodes, run targeted VM unit tests
  and `zig build bench` (VM vs tree-walker) in addition to `test262`.
- **`ArrayBuffer.resize()` lock discipline (no-GIL):**
  `arrayBufferResizeFn` swaps `local_data` and frees the old buffer immediately.
  Bulk copies / slices that hold a base pointer across an access window must
  guard with `ArrayBufferData.needsElementLock()` / `lockBuffer`; single-element
  `DataView` accesses have explicit witness contracts — verify with
  `zig build threads-test-bin -Dtsan=true` before changing lock scope.

## 3. Concurrent sessions and isolated git worktrees

- Multiple automated loops or agents may operate on `zig-js` concurrently.
  For multi-file or long-running work, isolate in a dedicated worktree under
  `../zig-js-worktrees/<name>` rather than leaving uncommitted edits in the main
  checkout.
- When creating a worktree, verify `zig` and `gh` on `PATH`:
  ```bash
  export PATH="$HOME/.local/share/pantry/global/bin:$PATH"
  ```
- Hosted GitHub Actions may be disabled at the repository level; treat local
  gates (`zig build test-parallel`, targeted C/ObjC/ABI/TSan/Wasm/test262 runs)
  as the authoritative verification signal and record exact command outputs.

## 4. Commit conventions

- Push small, focused conventional commits directly to `origin/main` as the
  configured human author. Never include `Co-Authored-By` trailers.
- Non-conformance commits (docs, tooling, skills, build fixes) state
  `Flips 0 test262 cases.` in the commit body.
