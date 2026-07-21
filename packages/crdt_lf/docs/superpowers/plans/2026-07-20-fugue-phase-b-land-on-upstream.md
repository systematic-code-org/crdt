# Fugue Phase B — Land on Upstream (adopt √n index) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Establish a new branch based on `upstream/main` (which contains the O(√n) `SqrtDecomposition` positional index), reapply the Phase A safety net on top so it compiles and runs against upstream's code, triage every test failure to a known correctness gap, and re-measure the perf baseline to confirm the √n index actually fixes the history-growth bug — **without** reconciling any correctness logic (that is Phase C1/C2).

**Architecture:** This is a **reset-and-reapply**, not a raw `git rebase`. We branch off `upstream/main`, then reapply our work in **safety-net-first order**: additive plumbing our tests need → the Phase A test/benchmark files → triage → perf re-measure. A raw rebase would replay our commits in author-order, landing the hard Fugue reconciliation *before* the tests that validate it; safety-net-first lands the tests first so Phase C1/C2 are validated the moment they happen. No correctness fixes are reapplied in Phase B — there are **three** deferred fork clusters (commutative Fugue sibling ordering `f26ddc4` → C1; HLC-guarded map/OR-map apply `7a452b2` → C2; `ImportResult` return type `73d7d0e` → C3), and their failing/excluded tests are the *expected output* of this phase, catalogued as the C1/C2/C3 work-list.

**Tech Stack:** Dart, Melos monorepo (`packages/crdt_lf`), `dart test`, `dart analyze`, benchmark_harness, git.

## Global Constraints

- **Wire format is frozen.** The √n index is derived state, never serialized. Nothing in Phase B may change `toJson`/`fromJson` payload shapes. (spec §4 "wire format frozen")
- **No correctness reconciliation in Phase B.** Do NOT reapply any of the three deferred fork clusters: commutative sender-only sibling ordering (`f26ddc4` → C1), HLC-guarded map/OR-map apply (`7a452b2` → C2), or the `ImportResult` return type (`73d7d0e` → **C3**, a new phase). Their absence is expected; their tests are expected to fail (C1/C2, whose tests compile against existing API) or be excluded (C3, whose `import_result_test.dart` references the `ImportResult` type and cannot compile without the lib change) — either way catalogued, not fixed.
- **The current branch is untouched.** All Phase B work happens on a new branch; `feat/commutative-fugue-faithful-snapshot` and tag `phase-a-safety-net` remain the return point. (spec §4 "current branch untouched")
- **Additive-only plumbing.** The only `lib/` changes allowed in Phase B are additive accessors required for the safety-net tests to *compile* (the `nodes` getter). No behavior changes. In particular, the `ImportResult` lib change (`document.dart`, `import_result.dart`, its `crdt_lf.dart` export) is NOT reapplied here — it is Phase C3.
- **Every failure is accounted for.** Phase B does not exit with an unexplained red test. Each failing test is either fixed (if it is a genuine rebase/regression artifact) or catalogued in the triage table with the C-phase that will close it.

---

### Task 1: Create the reconciliation branch on upstream and confirm the √n index is present

**Files:**
- No file edits. Git branch creation + read-only verification.

**Interfaces:**
- Produces: branch `feat/fugue-sqrt-reconciled` at `upstream/main`, verified to build and to contain `SqrtDecomposition`.

- [ ] **Step 1: Confirm the safety-net return point exists**

Run: `git tag --points-at phase-a-safety-net && git rev-parse phase-a-safety-net`
Expected: prints `phase-a-safety-net` and a commit SHA (the locked Phase A tip). If missing, STOP — Phase A is the prerequisite.

- [ ] **Step 2: Create the new branch at upstream/main**

Run from repo root (`/Users/aicoder/Documents/crdt`):
```bash
git fetch upstream
git switch -c feat/fugue-sqrt-reconciled upstream/main
```
Expected: `Switched to a new branch 'feat/fugue-sqrt-reconciled'`.

- [ ] **Step 3: Verify the √n index is present in upstream's tree**

Run: `git grep -n "SqrtDecomposition" -- packages/crdt_lf/lib/src/algorithm/`
Expected: hits in `algorithm/sqrt_decomposition/sqrt_decomposition.dart` and `algorithm/fugue/tree.dart`. If empty, STOP — wrong base.

- [ ] **Step 4: Baseline sanity — upstream builds and its own tests pass**

Run from `packages/crdt_lf`: `dart pub get && dart analyze && dart test 2>&1 | tail -5`
Expected: analyze clean; upstream's own suite reports `All tests passed!`. This proves the branch is healthy *before* we add anything. Record the passing test count.

- [ ] **Step 5: Commit marker (empty tree change is fine — this is just the branch point)**

No commit needed; the branch already points at `upstream/main`. Proceed.

---

### Task 2: Reapply the additive `nodes` getter (test-compile prerequisite)

**Files:**
- Modify: `packages/crdt_lf/lib/src/handler/fugue/fugue_sequence_handler.dart` (add public `nodes` getter on `FugueState` — expected, since `_nodes` is library-private to a different library)
- Modify: `packages/crdt_lf/lib/src/handler/fugue_text/handler.dart` (add `nodes` getter delegating to it)

**Interfaces:**
- Consumes: upstream `FugueSequenceHandler.cachedOrComputedState()` returning the state `S`; a **new public** `FugueState<T,V>.nodes` getter added in Step 4 (upstream only exposes the library-private `_nodes`, which is NOT reachable from the handler's separate library).
- Produces: `List<FugueValueNode<String>> get nodes` on `CRDTFugueTextHandler`, index-aligned with `value`. Consumed by `differential_test.dart`, `anchor_stability_test.dart`, and the smoke test below.

- [ ] **Step 1: Confirm the privacy boundary (expected: separate libraries → need a public accessor)**

Dart privacy is per-library. `FugueState._nodes` lives in `fugue/fugue_sequence_handler.dart`; `CRDTFugueTextHandler` lives in `fugue_text/handler.dart`, which imports the former via a plain `import`, not `part`/`part of`. So `._nodes` (leading underscore) is **not** reachable from the handler — the expected path is Step 4 (add a public `nodes` getter on `FugueState`).

Verify the import form (should show a plain `import`, confirming the boundary):
Run: `git grep -n "import.*fugue_sequence_handler\|part of" -- packages/crdt_lf/lib/src/handler/fugue_text/handler.dart`
Expected: a plain `import 'package:crdt_lf/src/handler/fugue/fugue_sequence_handler.dart';`. If instead it shows `part of`, the private form is reachable and you may collapse Step 4 to `cachedOrComputedState()._nodes`; otherwise proceed with Step 4 as written.

- [ ] **Step 2: Write the failing test first (compile-failure is the "fail")**

The test already exists from Phase A but is not yet on this branch. Create the minimal anchor test now to drive the getter:

Create `packages/crdt_lf/test/handler/fugue_text/nodes_getter_smoke_test.dart`:
```dart
import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  test('nodes getter is index-aligned with value', () {
    final doc = CRDTDocument();
    final text = CRDTFugueTextHandler(doc, 'text');
    text.insert(0, 'abc');

    final nodes = text.nodes;
    expect(nodes.map((n) => n.value).join(), equals('abc'));
    expect(nodes.length, equals(text.value.length));
  });
}
```

- [ ] **Step 3: Run it to confirm it fails to compile**

Run: `dart test test/handler/fugue_text/nodes_getter_smoke_test.dart`
Expected: FAIL — `The getter 'nodes' isn't defined for the type 'CRDTFugueTextHandler'`.

- [ ] **Step 4: Add a public accessor on `FugueState`, then the handler getter (expected path)**

In `fugue/fugue_sequence_handler.dart`, add to `FugueState`:
```dart
  /// Public, read-only view of the current visible nodes (see [_nodes]).
  List<FugueValueNode<T>> get nodes => _nodes;
```
Then in `fugue_text/handler.dart`, inside `class CRDTFugueTextHandler`, after the `value` getter:
```dart
  /// Returns the current visible nodes with their stable Fugue element IDs.
  ///
  /// Index [i] corresponds to visible character [i] in [value]. Use
  /// [FugueValueNode.id] as a durable anchor that survives concurrent inserts
  /// and deletes elsewhere in the document.
  List<FugueValueNode<String>> get nodes => cachedOrComputedState().nodes;
```
(Only if Step 1 showed `part of` — the private form is reachable — collapse this to a single getter `cachedOrComputedState()._nodes` in the handler and skip the `FugueState` change.)

- [ ] **Step 5: Run the smoke test to verify it passes**

Run: `dart test test/handler/fugue_text/nodes_getter_smoke_test.dart`
Expected: PASS.

- [ ] **Step 6: Analyze clean and commit**

Run: `dart analyze`
Expected: no issues.
```bash
git add packages/crdt_lf/lib packages/crdt_lf/test/handler/fugue_text/nodes_getter_smoke_test.dart
git commit -m "feat(fugue): reapply nodes getter on upstream FugueState base

Additive accessor required for the Phase A safety net to compile against
upstream. No behavior change.

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 3: Reapply the Phase A test + benchmark files and make them compile

**Files:**
- Create (copied from `phase-a-safety-net` tag, then adapted): all Phase A test/benchmark files —
  - `test/handler/fugue_text/convergence_test.dart`
  - `test/handler/fugue_text/differential_test.dart`
  - `test/handler/fugue_text/snapshot_roundtrip_test.dart`
  - `test/handler/fugue_text/anchor_stability_test.dart`
  - `test/handler/fugue_text/update_path_test.dart`
  - `test/handler/or_map/convergence_test.dart`
  - `test/map_fd_convergence_test.dart`
  - `test/pathb_commutativity_test.dart`
  - `test/tier2_convergence_test.dart`
  - `test/reference_conformance_test.dart`
  - `test/reference_differential_test.dart`
  - `test/reference_oracle/` (oracle.js, gen_fixture.js, README.md)
  - `test/fugue_reference_fixtures.json`
  - `benchmark/src/benchmarks/fugue_text_handler_benchmark.dart`
  - `benchmark/src/benchmarks/fugue_history_growth_benchmark.dart`
- Possibly modify: `test/helpers/handler.dart` (if a helper signature changed upstream)

**Interfaces:**
- Consumes: upstream public handler API — `CRDTFugueTextHandler(doc, id)`, `.insert`, `.delete`, `.update`, `.value`, `.nodes` (Task 2); `CRDTDocument.useIncrementalCacheUpdate` (confirmed present upstream); OR-map handler API (confirm exact method names in Step 3).
- Produces: all Phase A test files present and **compiling** (analyze clean) on the new branch. Pass/fail is Task 4's concern.

- [ ] **Step 1: Restore the Phase A test + benchmark files from the tag**

From repo root:
```bash
git checkout phase-a-safety-net -- \
  packages/crdt_lf/test/handler/fugue_text/convergence_test.dart \
  packages/crdt_lf/test/handler/fugue_text/differential_test.dart \
  packages/crdt_lf/test/handler/fugue_text/snapshot_roundtrip_test.dart \
  packages/crdt_lf/test/handler/fugue_text/anchor_stability_test.dart \
  packages/crdt_lf/test/handler/fugue_text/update_path_test.dart \
  packages/crdt_lf/test/handler/or_map/convergence_test.dart \
  packages/crdt_lf/test/map_fd_convergence_test.dart \
  packages/crdt_lf/test/pathb_commutativity_test.dart \
  packages/crdt_lf/test/tier2_convergence_test.dart \
  packages/crdt_lf/test/reference_conformance_test.dart \
  packages/crdt_lf/test/reference_differential_test.dart \
  packages/crdt_lf/test/reference_oracle \
  packages/crdt_lf/test/fugue_reference_fixtures.json \
  packages/crdt_lf/benchmark/src/benchmarks/fugue_text_handler_benchmark.dart \
  packages/crdt_lf/benchmark/src/benchmarks/fugue_history_growth_benchmark.dart
```
Expected: files staged. (These paths are the Phase A deliverables per commit `eac0d29`..`8ac4440`.)

**Deliberately EXCLUDED from this checkout (deferred to Phase C3, the `ImportResult` cluster):**
- `test/import_result_test.dart` — references the `ImportResult` type, so it cannot compile without the C3 lib change; reapplying it now would break the build, not produce a triageable FAIL.
- Our tag versions of `test/document_test.dart` and `test/handler/{fugue_text,list,map,text}/handler_test.dart` — these carry `73d7d0e`'s `ImportResult`-flavored edits and, for `fugue_text`, `nodes`-getter assertions. Phase B keeps **upstream's** versions of these files. The `nodes` coverage is preserved by Task 2's `nodes_getter_smoke_test.dart` plus the reapplied `differential_test.dart`/`anchor_stability_test.dart`. Record this exclusion in the Task 4 inventory (Step 2) with this rationale.

- [ ] **Step 2: Analyze to discover compile breaks caused by upstream API drift**

Run from `packages/crdt_lf`: `dart analyze test benchmark 2>&1 | tee /tmp/phaseb_analyze.txt`
Expected: a list of errors. This is the **discovery output** — the exact adaptations are not knowable in advance; the errors name them. Common expected categories:
  - references to `CRDTFugueTextHandler` internals that upstream renamed/moved,
  - OR-map handler method names (Phase A Task 6 left these unconfirmed — `set` vs `put`, `remove` vs `delete`),
  - helper signatures in `test/helpers/handler.dart`,
  - import paths for moved upstream files.

- [ ] **Step 3: Confirm the real OR-map API and adapt `test/handler/or_map/convergence_test.dart`**

Run: `git grep -n "void \|  [A-Za-z].* (" -- packages/crdt_lf/lib/src/handler/or_map/handler.dart | grep -iE "set|put|remove|delete|update|get"`
Read the actual public method names, then edit the OR-map convergence test's call sites to match. Do NOT invent names — use what the grep shows.

- [ ] **Step 4: Fix remaining compile errors one file at a time**

For each error in `/tmp/phaseb_analyze.txt`, open the named test file and adapt the offending call to the upstream API. These are mechanical signature/name fixes only — **do not** weaken or change any assertion (assertions define expected behavior and drive Task 4's triage). If an assertion *cannot* compile because the behavior it asserts no longer has an API surface, leave the test failing to compile ONLY if it targets removed functionality, and note it for Step 6; otherwise adapt.

- [ ] **Step 5: Re-run analyze until clean**

Run: `dart analyze test benchmark`
Expected: `No issues found!` Loop Step 4 until clean.

- [ ] **Step 6: Commit the reapplied (compiling) safety net**

```bash
git add packages/crdt_lf/test packages/crdt_lf/benchmark
git commit -m "test(fugue): reapply Phase A safety net on upstream, adapted to API

Copies the Phase A tests/benchmarks onto the upstream base and adapts call
sites to upstream's handler API (FugueState refactor, OR-map method names).
Assertions unchanged — failures are triaged in the next commit, not masked.

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 4: Run the safety net and triage every failure

**Files:**
- Create: `packages/crdt_lf/docs/superpowers/plans/2026-07-20-phase-b-triage.md` (the failure catalogue → C-phase work-list)

**Interfaces:**
- Consumes: the compiling safety net from Task 3.
- Produces: a triage table mapping each failing test → `expected-gap (C1|C2)` or `regression (fixed here)`. This table becomes the acceptance checklist for Phases C1 and C2.

- [ ] **Step 1: Run the full suite and capture results**

Run from `packages/crdt_lf`: `dart test 2>&1 | tee /tmp/phaseb_test.txt; echo "EXIT: $?"`
Expected: some failures. Do NOT panic — expected failures are the point.

- [ ] **Step 2: Classify each failing test**

For every failure, decide its class using this rubric:
  - **Expected C1 gap (Fugue correctness):** non-interleaving assertions, commutative sibling-ordering assertions, reference-oracle conformance where the oracle encodes our sender-only ordering. These fail because upstream lacks commit `f26ddc4`. → catalogue as C1.
  - **Expected C2 gap (Map/HLC):** `map_fd_convergence_test.dart`, OR-map HLC-ordering assertions. These fail because upstream lacks commit `7a452b2`. → catalogue as C2.
  - **Regression / rebase artifact:** anything else — a test that SHOULD pass on plain upstream (pure convergence, snapshot round-trip, anchor stability, differential incremental-vs-cold). A failure here means our reapply broke something or upstream has a real bug. → must be fixed in this task or explicitly escalated.

- [ ] **Step 3: Write the triage catalogue**

Create `docs/superpowers/plans/2026-07-20-phase-b-triage.md` with a table:
```markdown
# Phase B triage — safety net on upstream

| Test | Result | Class | Closes in | Notes |
|---|---|---|---|---|
| convergence_test.dart :: non-interleaving | FAIL | expected | C1 | upstream lacks commutative ordering (f26ddc4) |
| map_fd_convergence_test.dart | FAIL | expected | C2 | upstream lacks HLC guard (7a452b2) |
| import_result_test.dart | EXCLUDED | deferred | C3 | needs `ImportResult` type; not reapplied (73d7d0e) |
| ... one row per test/group ... |
```
Fill one row per failing test/group from `/tmp/phaseb_test.txt`, PLUS one row per intentionally-excluded file from Step 5b's inventory. Every row must have a Class and (if expected/deferred) a Closes-in phase.

- [ ] **Step 4: Fix any regression-class failures**

If Step 2 found any **regression** (a test that should pass on plain upstream but doesn't), investigate and fix it now — it is a genuine defect in the reapply, not deferred work. If the root cause is an upstream bug independent of our fork, note it in the triage doc and (if it blocks) escalate to the user rather than silently masking. Re-run `dart test` after each fix.

- [ ] **Step 5: Verify the invariant — nothing silently lost (two-sided)**

A "every FAIL has a triage row" check alone cannot catch a test that was *never reapplied* (a missing file produces no FAIL). So verify BOTH directions:

  a. **No unexplained failures:** every FAIL line in `/tmp/phaseb_test.txt` has a row in the triage table classified `expected` (C1/C2/C3) or was fixed in Step 4. No orphans.

  b. **No unexplained omissions — file inventory diff:** every `test/` and `lib/` file that existed at the safety-net tag is accounted for on the branch. Run from repo root:
```bash
git diff --name-status phase-a-safety-net..HEAD -- packages/crdt_lf/test packages/crdt_lf/lib
```
For every path that appears (added `A`, deleted `D`, modified `M`, or present at the tag but absent here), it must fall into exactly one class, recorded in the triage doc:
  - **reapplied-unmodified** / **reapplied-adapted** (Task 3),
  - **additive** (`nodes` getter, Task 2),
  - **intentionally-excluded-with-rationale** (the C3 `ImportResult` files per Task 3 Step 1's exclusion note),
  - **upstream-only** (files that only ever existed upstream — fine).

No path may be silently different or missing without a written class. This is the check that would have caught the `ImportResult` cluster.

- [ ] **Step 6: Commit the triage catalogue**

```bash
git add packages/crdt_lf/docs/superpowers/plans/2026-07-20-phase-b-triage.md packages/crdt_lf/test packages/crdt_lf/lib
git commit -m "docs(fugue): Phase B triage — safety-net failures mapped to C1/C2

Every failing test is catalogued as an expected correctness gap (C1 Fugue
ordering / C2 map HLC) or a fixed regression. This table is the acceptance
checklist for Phases C1 and C2.

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 5: Re-measure the perf baseline on upstream — confirm the √n index fixes history-growth

**Files:**
- Create: `packages/crdt_lf/docs/superpowers/plans/2026-07-20-phase-b-perf-results.md`

**Interfaces:**
- Consumes: the two benchmarks reapplied in Task 3, now running against upstream's √n-indexed tree.
- Produces: a perf table directly comparable to the Phase A baseline, demonstrating flat (not rising) avg-insert cost across history checkpoints.

- [ ] **Step 1: Run the history-growth benchmark**

Run from `packages/crdt_lf`: `dart run benchmark/src/benchmarks/fugue_history_growth_benchmark.dart 2>&1 | tee /tmp/phaseb_growth.txt`
Expected: it now completes the 50000-op checkpoint that Phase A had to ABORT at 17000, and the avg-insert column stays roughly flat across the 1000/3000/10000/50000 rows instead of climbing (7ms → 9ms → 14ms in Phase A). If avg-insert still rises linearly, STOP — the √n index is not on the resolve path and this is a finding to escalate before C1.

- [ ] **Step 2: Run the parity benchmark**

Run: `dart run benchmark/src/benchmarks/fugue_text_handler_benchmark.dart 2>&1 | tee /tmp/phaseb_parity.txt`
Expected: dramatically lower than Phase A's ~70s / ~470s (100-op) numbers. If it is fast enough, restore the benchmark's op count toward the spec's original 1000-op default (per Phase A note, the count was reduced only because the pre-√n path was O(history)); confirm it still finishes in seconds.

- [ ] **Step 3: Write the perf results doc**

Create `docs/superpowers/plans/2026-07-20-phase-b-perf-results.md` with both benchmark outputs, side-by-side with the Phase A baseline numbers (from `2026-07-20-phase-a-baseline-results.md`), and a one-line verdict: does the √n index flatten history-growth cost? (Expected: yes.)

- [ ] **Step 4: Commit the perf results**

```bash
git add packages/crdt_lf/docs/superpowers/plans/2026-07-20-phase-b-perf-results.md packages/crdt_lf/benchmark
git commit -m "bench(fugue): Phase B perf on upstream — √n index flattens history-growth

Re-measures the Phase A baseline against upstream's SqrtDecomposition index.
Avg-insert stays ~flat across history checkpoints (was rising pre-√n).

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>"
```

---

### Task 6: Lock the Phase B landing point

**Files:**
- No edits. Tag + summary.

**Interfaces:**
- Produces: tag `phase-b-on-upstream` — the return point Phases C1/C2 build on.

- [ ] **Step 1: Confirm the exit criteria hold**

Verify all of:
  - `dart analyze` clean (Task 3 Step 5),
  - every test failure catalogued in the triage doc as expected-C1/C2/C3 or fixed, AND the file-inventory (Task 4 Step 5b) leaves no unexplained omission,
  - history-growth avg-insert flat across checkpoints (Task 5 Step 1),
  - wire format untouched (no `toJson`/`fromJson` payload edits in the branch diff): `git diff upstream/main..HEAD -- packages/crdt_lf/lib | grep -iE "toJson|fromJson|toPayload" || echo "no wire changes"`.

- [ ] **Step 1b: Confirm sibling packages still analyze (spec §9 open question)**

The spec commits to checking whether `crdt_lf_hive` / `crdt_socket_sync` depend on anything the rebase changed. Run from repo root:
```bash
melos exec --scope="crdt_lf_hive,crdt_socket_sync" -- dart pub get && \
melos exec --scope="crdt_lf_hive,crdt_socket_sync" -- dart analyze
```
Expected: clean. (Investigation found these only touch stable core types — `CRDTDocument`, `Change`, `Snapshot`, `PeerId`, `VersionVector` — and `sync_manager.dart`'s `document.import(...)` call ignores the return value, so the deferred `ImportResult` change does not break them. If analyze surfaces a break, note it in the triage doc and escalate before tagging.)

- [ ] **Step 2: Tag the landing point**

```bash
git tag phase-b-on-upstream
git tag --points-at phase-b-on-upstream
```
Expected: prints `phase-b-on-upstream`.

- [ ] **Step 3: Report status to the user**

Summarize: branch name, upstream commit count adopted, triage table (N expected-C1, M expected-C2, C3 excluded, K regressions fixed), and the perf before/after. State the remaining phase plans to author: **C1** (Fugue reconciliation, including the `siblings[length-2]` collision fix — next), **C2** (map/OR-map HLC guard on upstream's rewritten handlers), **C3** (`ImportResult` return type reconciled onto upstream's rewritten `document.dart` + reapply its test suite), and optional **D** (incremental materialization + tombstone GC).

---

## Self-Review

**1. Spec coverage.** Phase B in spec §6 = "rebase onto upstream, adopt √n index, safety net green/triaged, perf re-measured." Task 1 (land on upstream + verify √n) ✓, Task 2 (additive plumbing for compile) ✓, Task 3 (reapply safety net, compiling) ✓, Task 4 (triage — the spec's "failures map to known gaps") ✓, Task 5 (perf re-measure vs Phase A baseline) ✓, Task 6 (lock/tag) ✓. Correctness reconciliation is explicitly deferred to C1/C2 per spec §2.0 two-cluster plan and the user's "reconcile Fugue first" decision — not a gap.

**2. Placeholder scan.** Tasks 3 and 4 contain deliberate *discovery* steps (analyze-then-adapt, run-then-triage) rather than pre-written exact diffs. This is honest, not a placeholder: the exact API adaptations and the exact failure set are only knowable by running against upstream, and inventing diffs for them would be the guesswork the skill forbids. Each discovery step names the command that produces the work-list and the rubric for acting on it. The one genuinely pre-writable `lib/` change (the `nodes` getter, Task 2) has exact code for both privacy branches.

**3. Type/name consistency.** Branch `feat/fugue-sqrt-reconciled` and tags `phase-a-safety-net`/`phase-b-on-upstream` are used consistently. `cachedOrComputedState()` / `FugueState._nodes` / `nodes` getter match the upstream surface confirmed during investigation. `useIncrementalCacheUpdate` confirmed present upstream. OR-map method names are explicitly left to Task 3 Step 3 discovery because they were never confirmed (flagged, not guessed).

**Note on phase boundary:** Phase B exits with a **red-but-explained** suite (expected C1/C2 gaps) plus explicitly-excluded C3 files, not an all-green suite. This is intentional and is the acceptance model — the triage table + file-inventory (Task 4 Step 5, both directions), not a green run, is the gate.

**Post-review revisions (Sonnet review, 2026-07-20):** (1) Added the `ImportResult` cluster (`73d7d0e`) as a third deferred fork fix → new **Phase C3**; it was previously unaccounted for and would have been silently dropped. (2) Strengthened Task 4's invariant to a two-sided check with a file-inventory diff against the tag, so a never-reapplied file can no longer slip through as a phantom pass. (3) Made Task 2's public-`FugueState.nodes` accessor the expected path (verified: `_nodes` is library-private and unreachable from the handler's separate library; the old "Step 4a" form would not have compiled). (4) Added Task 6 Step 1b sibling-package (`crdt_lf_hive`/`crdt_socket_sync`) analyze check, closing spec §9's open question.
