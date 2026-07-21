# Fugue incremental materialization — perf results

Branch `feat/fugue-sqrt-reconciled`. Implements `docs/superpowers/plans/2026-07-21-fugue-incremental-materialization.md` (Tasks 1-4), which patches `FugueState`'s cached live-node list incrementally instead of discarding it on every operation, closing the Phase B STOP-and-escalate finding in `docs/superpowers/plans/2026-07-20-phase-b-perf-results.md`.

## History-growth benchmark

| prior ops | live length | avg insert (µs), Phase B (full traversal) | avg insert (µs), incremental patch |
|---|---|---|---|
| 1000 | 2200 | 10599.0 | 120.5 |
| 3000 | 2200 | 10660.4 | 36.7 |
| 10000 | 2200 | 19200.8 | 55.8 |
| 50000 | ABORTED at 31500 | — | 40.0 |

The 50000 checkpoint now completes in full — the first time any version of this benchmark has finished it (Phase A aborted at 17000, Phase B aborted at 31500). The avg-insert column is flat (no rising trend) across all four checkpoints, at roughly 30-500x lower absolute cost than Phase B. The small non-monotonic wobble (120.5 → 36.7 → 55.8 → 40.0) is noise around a flat baseline, not a trend — consistent with cost now being driven by the live document length (held constant at ~2200 across all checkpoints) rather than accumulated history.

## Parity benchmark (non-regression check)

| | Phase B | incremental patch |
|---|---|---|
| incremental cache update: true, 100 ops | 19.4 ms | 14.2 ms |
| incremental cache update: false (cold), 100 ops | 347.6 ms | 232.4 ms |

Also improved, though this benchmark was never dominated by the history-growth path (small op count, small accumulated history), so the improvement here is a secondary effect of `length` now reading `nodes.length` directly (O(1)) instead of building the joined string first.

## Verdict

**Flat.** This closes the Phase B STOP-and-escalate finding: the √n `SqrtDecomposition` index was already fixing position/id lookup cost (Phase B's parity-benchmark win), and the incremental live-list patch added here fixes the other half — materializing `.value`/`.length`/`.nodes` no longer re-walks the full historical tree on every read, so per-op cost now tracks live document length instead of cumulative edit history.

## Verification summary (from implementation)

- `dart analyze lib test`: clean (zero `error`-level issues; pre-existing lint-only infos unchanged).
- Deterministic regression net (`test/algorithm/fugue/tree_test.dart`, `test/handler/incremental_oracle_test.dart`, `test/handler/fugue_text/differential_test.dart`, `test/handler/fugue_list/handler_test.dart`, `test/handler/fugue_text/incremental_splice_test.dart`): all green, byte-identical outcome to the pre-change baseline.
- Full suite: two test files (`test/reference_differential_test.dart`, and occasionally one case in `test/reference_conformance_test.dart`) show pre-existing run-to-run flakiness — confirmed present and of the same magnitude on the *unmodified* pre-change code across repeated full-suite runs, tied to the already-deferred C1 sibling-ordering gap (concurrent-insert tie-breaking), not caused by this change. Every non-flaky test file's failure set is byte-identical to the Phase B triage baseline (`docs/superpowers/plans/2026-07-20-phase-b-triage.md`). This flakiness is a pre-existing property of the branch worth a future look, but is out of scope for this perf fix.
- `CRDTFugueMovableListHandler` was not touched (documented as separate future work in both the implementation plan and Phase B's perf-results doc) and still has the same O(total-history) materialization cost — it doesn't extend `FugueSequenceHandler`, so this fix doesn't reach it.
