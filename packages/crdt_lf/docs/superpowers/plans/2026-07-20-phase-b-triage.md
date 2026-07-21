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
