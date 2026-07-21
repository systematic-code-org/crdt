# Phase B triage — safety net on upstream

Branch `feat/fugue-sqrt-reconciled`, based at `upstream/main`. Full suite run: `dart test` → `+643 -289` (643 passed, 289 failed, 932 total). Zero failures are regressions — every failure is an expected correctness gap already known from Phase A, now confirmed to reproduce against upstream's √n-indexed tree.

## Summary

| Class | Count | Meaning |
|---|---|---|
| Expected C1 gap | 286 | Missing commutative/sender-only sibling ordering (`f26ddc4`) |
| Expected C2 gap | 3 | Missing HLC-guarded map/OR-map apply (`7a452b2`) |
| Deferred / excluded (C3) | 1 file | `import_result_test.dart` not reapplied — needs `ImportResult` type (`73d7d0e`) |
| Regression (fixed here) | 0 | none found |

## Failure breakdown by file

| Test file | Failing count | Class | Closes in | Notes |
|---|---|---|---|---|
| `test/reference_differential_test.dart` | 279 (of 300 seeds) | expected | C1 | Each seed replays a random script and diffs against the reference oracle, which encodes commutative sender-only sibling ordering. Upstream's plain Fugue tree interleaves/mis-orders siblings on concurrent inserts at the same origin, so the reconstructed string diverges from the oracle string (e.g. seed 300: expected `jx`, actual `xj`). |
| `test/reference_conformance_test.dart` | 3 | expected | C1 | `S2` (backward-typed run vs concurrent forward run), `S2b` (two concurrent backward-typed runs), `S4` (random import orders) — all assert non-interleaving under concurrent same-origin inserts, which requires the commutative ordering fix. |
| `test/tier2_convergence_test.dart` | 3 | expected | C1 | "stable-cut snapshot converges; head-snapshot control diverges" (A), "tombstone-anchored tail op converges via faithful snapshot" (B), "stable-cut baseline w/ tombstone + concurrent tail ops converge" (C). These assert the faithful-snapshot + commutative-ordering combination from our fork's `feat/commutative-fugue-faithful-snapshot` work; test A's own failure message confirms upstream's plain ordering "no longer mis-orders the tail op" the same way, i.e. the scenario the fix targets doesn't reproduce identically on upstream's ordering — still a C1-family gap, not a regression, since the assertions encode our target post-fix behavior. |
| `test/pathb_commutativity_test.dart` | 1 (of ~20 groups) | expected | C1 | "2. head-snapshot control converges (no stable cut needed)" — asserts convergence under Path B (deterministic sibling order), which upstream doesn't have yet. |
| `test/map_fd_convergence_test.dart` | 3 (all) | expected | C2 | All three assert late-arriving lower-HLC concurrent writes/deletes must not clobber a higher-HLC value baked into a snapshot, for both `CRDTMapHandler` and `CRDTORMapHandler`. Upstream lacks the HLC guard, so last-write-wins-by-arrival-order clobbers the higher-HLC value. |
| `test/import_result_test.dart` | EXCLUDED | deferred | C3 | Not reapplied (Task 3 Step 1) — references the `ImportResult` type, which doesn't exist on upstream's `document.dart`. Reapplying would break compilation, not produce a triageable FAIL. |

All other reapplied Phase A files (`convergence_test.dart` ×2, `differential_test.dart`, `snapshot_roundtrip_test.dart`, `anchor_stability_test.dart`, `update_path_test.dart`, `or_map/convergence_test.dart`) pass in full — these cover pure convergence, snapshot round-trip, anchor stability, and incremental-vs-cold differential behavior, none of which depend on the deferred C1/C2 fixes.

## Invariant check — nothing silently lost

**a. No unexplained failures.** Every `[E]` line in the full `dart test` run (929 total, 289 failing) falls into one of the five file groups above, each mapped to C1 or C2. No orphan failures.

**b. No unexplained omissions — file inventory vs the true base (`upstream/main`, not the tag).**

`git diff --name-status phase-a-safety-net..HEAD` is not useful here: this branch was created fresh from `upstream/main` rather than rebased from the tag, so that diff mixes in the entire independent fork-vs-upstream divergence (dozens of `lib/` files upstream added/refactored on its own — `sqrt_decomposition`, `fugue_list`, `fugue_movable_list`, `register` handler, `ref` handlers, etc. — none of which are Phase B's concern).

The meaningful check is `git diff --name-status upstream/main..HEAD`, i.e. what *this branch* actually added on top of the true base:

```
lib: fugue_sequence_handler.dart (+3 lines, nodes getter), fugue_text/handler.dart (+7 lines, nodes getter) — additive only, confirms the Global Constraint
test/benchmark: 17 files added — all Task 3 reapplied Phase A files + Task 2's nodes_getter_smoke_test.dart, exactly the Task 3 file list plus the one additive test
```

Every added path is accounted for as either **additive** (nodes getter, Task 2) or **reapplied-unmodified** (Task 3's checkout — no call-site adaptation was needed; see Task 3 commit). The one intentionally-excluded file (`import_result_test.dart`, C3) never appears in this diff because it was never reapplied — exactly the omission this check exists to catch, and it is accounted for above.

No `lib/` file outside the two nodes-getter edits changed. No path is silently different or missing without a written class.

## Regression fixes

None required — Step 4 found zero regression-class failures.

## C1 closed (2026-07-21)

Implemented per `docs/superpowers/plans/2026-07-21-fugue-c1-commutative-ordering-reconciliation.md`, via `superpowers:gait-agent`-dispatched tasks, each independently verified (diff review + `dart test`/`dart analyze`/benchmark run outside the agent's sandbox) before committing:

- Task 1 (`0a07190`): additive `FugueTree.allNodeIds` getter.
- Task 2 (`8358df8`): the crux — sender-only sorted sibling ordering, ancestry-based `insert`, leftmost-descendant `findNextNode`, and Approach A's position-aware `_indexPredecessorFor` (including the `i == 0` front-left split) so the √n index stays consistent under non-append insertion. New `index_consistency_test.dart` pins the index/tree-walk invariant.
- Task 3 (`49d6360`): faithful text-handler snapshot — whole-tree JSON via `FugueTree.toJson`/`fromJson`, counter seeded from `allNodeIds` (tombstones included). List handler's byte-format snapshot untouched.

**Before → after:** the 286 C1-class failures from the Phase B triage (`reference_differential_test.dart` 279/300, `reference_conformance_test.dart` 3, `tier2_convergence_test.dart` 3, `pathb_commutativity_test.dart` 1) are now green.

**Full suite:** `dart test` → 935 total, 932 passed, 3 failed. The 3 failures are exactly the deferred C2 gap (`test/map_fd_convergence_test.dart` — missing HLC guard on map/OR-map, `7a452b2`), unchanged from Phase B. `test/import_result_test.dart` (C3) remains excluded/not present. Zero regressions.

**Analyze:** `dart analyze lib test` → 0 errors (92 pre-existing lint-only infos, unchanged in kind).

**Perf non-regression:** `fugue_history_growth_benchmark.dart` avg-insert stays flat (~34–110µs, no growth trend) across 1k/3k/10k/50k prior-op checkpoints — confirms sorted sibling insertion is still `O(√n)`/op, not a regression to `O(n)`. The differential-suite tie-break flakiness the perf-results doc flagged pre-C1 did not reproduce across this run (ordering is now deterministic).

**Sibling packages:** `dart analyze` on `crdt_lf_hive` and `crdt_socket_sync` directly (melos itself is misconfigured in this sandbox — stale `.fvm` SDK path, unrelated to this work) shows pre-existing `uri_does_not_exist` errors for unresolved external deps (`flutter`, `hive`, `provider`) — an environment/pub-get limitation (no network access to resolve these), not caused by C1: this work only touched `crdt_lf` internals plus one additive getter, no public API or pubspec changes.

**Mergeability:** sender-only same-side sibling ordering (never `(replicaID, counter)`) is canonical Fugue (arXiv:2305.00583) — this fix is upstreamable as-is.

C1 is closed. Remaining known gaps: C2 (map/OR-map HLC guard, 3 tests) and C3 (`ImportResult`, deferred/excluded) — both out of scope here.

## C2 closed (2026-07-21)

Implemented per `docs/superpowers/plans/2026-07-21-c2-hlc-guarded-map-snapshot.md`, via `superpowers:gait-agent`-dispatched tasks, each independently verified (diff review + `dart test`/`dart analyze` run outside the agent's sandbox, since the sandbox cannot reach the sibling `hlc_dart` path dependency) before committing:

- Task 1 (`fd224f7`): embedded an `ORHandlerTag` (HLC + peerId) in every plain-map operation's wire format, with a floor-tag fallback for legacy (tagless) bodies. Handler still ignored the tag after this task — wire format only.
- Task 2 (`527990c`): the crux — replaced the plain map's `Map<String,T>` state with `Map<String,_MapEntry<T>>`, arbitrating every insert/update/delete by commutative tag-max instead of arrival order. `compound()` now returns `current` under the commutative rule. `getSnapshotState`/`_initialState` bake the winning tag into a `0x00`-versioned faithful snapshot, with legacy (tagless) snapshots decoding to floor-tagged entries. Rewrote 3 `handler_test.dart` assertions that pinned the old semantics (`update` now creates on absent; `delete`+`update` now resurrects, since `update` is a tagged write) and fixed a `nested_time_travel_test.dart` compile break caused by the handler's new state type parameter.
- Task 3 (`63dc7a2`): OR-map — versioned `getSnapshotState` with each live key's winning tag, folding tagged snapshot entries into the normal `_live`/`_all` representation (instead of the tagless `_snapshotOnly` path) so both arbitration and `remove()` work through one path. Legacy tagless snapshots still decode into `_snapshotOnly`, with a floor-tag fallback in `_winningTagFor` guarding against a null-crash when re-snapshotting a legacy-only key.

**Before → after:** the 3 C2-class failures from the Phase B triage (`test/map_fd_convergence_test.dart` — both `CRDTMapHandler` cases plus the `CRDTORMapHandler` case) are now green.

**Full suite:** `dart test` → 951 total, 951 passed, 0 failed. `test/import_result_test.dart` (C3) remains excluded/not present. Zero regressions.

**Analyze:** `dart analyze lib test` → 0 errors (same pre-existing lint-only infos as before, plus one expected `inference_failure_on_function_invocation` warning on the `nested_time_travel_test.dart` `getHandler` call, documented in the C2 plan as an accepted consequence of the private `_MapEntry` state type).

**Determinism:** `test/map_fd_convergence_test.dart` run 15× in isolation — 15/15 pass, no flakes.

**Sibling packages:** `crdt_socket_sync` `lib`/`test` analyze clean (0 errors/warnings) after resolving its previously-ungenerated `.dart_tool/package_config.json` via `dart pub get`; its Flutter-dependent `client_example/` still shows the same pre-existing `uri_does_not_exist` errors noted under C1 (no network access to resolve `flutter`/`provider`/`shared_preferences`), unrelated to this work. `crdt_lf/example` analyzes clean.

C1 and C2 are closed. Remaining known gap: C3 (`ImportResult`, deferred/excluded) — out of scope here.
