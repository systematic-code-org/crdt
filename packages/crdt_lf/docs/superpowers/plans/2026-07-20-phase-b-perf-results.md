# Phase B perf results — upstream's √n index vs Phase A baseline

Branch `feat/fugue-sqrt-reconciled`, based at `upstream/main`. Both benchmarks reapplied unmodified in Task 3 except `fugue_text_handler_benchmark.dart`, which needed adapting to upstream's `generateOperations(count)` signature (Task 5 fix, commit `36a50fa`) — the original file did not compile against upstream's `BaseHandlerOperationsBenchmark`.

## Parity benchmark — dramatic improvement

| | Phase A (pre-√n) | Phase B (upstream √n) | Speedup |
|---|---|---|---|
| incremental cache update: true, 100 ops | 69.69 s | 19.4 ms | ~3590x |
| incremental cache update: false (cold), 100 ops | 469.93 s | 347.6 ms | ~1352x |

This is the expected result and matches the plan's prediction: fast enough that the original spec's 1000-op default is plausible again (100-op run now completes in well under a second either way — restoring 1000 ops was not attempted in this pass since the more important checkpoint, history-growth, surfaced a finding below that should be resolved first; see Verdict).

## History-growth benchmark — **does not flatten**

| prior ops | live length | avg insert (µs), Phase A | avg insert (µs), Phase B |
|---|---|---|---|
| 1000 | 2200 | 7164.1 | 10599.0 |
| 3000 | 2200 | 9067.1 | 10660.4 |
| 10000 | 2200 | 14568.5 | 19200.8 |
| 50000 | ABORTED at 17000 (budget) | — | ABORTED at 31500 (budget) |

Phase B gets further before the 6-minute budget triggers (31500 vs 17000 churned ops), and the absolute numbers are somewhat lower at each checkpoint, but the **trend is still rising, not flat** — the exact opposite of the plan's expected outcome ("avg-insert column stays roughly flat... If avg-insert still rises linearly, STOP").

### Root cause (investigated, not fixed — Phase B forbids correctness/perf reconciliation)

`SqrtDecomposition` (`lib/src/algorithm/sqrt_decomposition/sqrt_decomposition.dart`) is wired into `FugueTree` only for **point queries**: `findNodeAtPosition`, `findNextNode`, `liveIndexAfter` (used by `insert`'s `originBefore`/`nodeAfter` origin resolution and by `nodeAt`). It is *not* used by `FugueTree.nodes()`/`values()`, which still do a full recursive `_traverse` from the root over every structural node — live and tombstoned — every time they're called (`lib/src/algorithm/fugue/tree.dart`).

`FugueState._nodes`/`_value` (`lib/src/handler/fugue/fugue_sequence_handler.dart`) cache the result of that traversal, but the cache is invalidated on every mutating operation (`incrementCachedState` marks it stale after `applyOperation`). The history-growth benchmark calls `h.length` (→ `value.length` → forces a cache-miss traversal) to compute the next insert position on every iteration, so each timed insert pays for one full `O(current total node count, live + tombstoned)` traversal — exactly the growth-with-history cost the √n index was supposed to eliminate. The parity benchmark's small op count (100) keeps that traversal cheap in absolute terms, which is why it doesn't show the problem — but the *shape* of the bug (cost driven by tombstone-inclusive history size, not live length) is unchanged from Phase A.

## Verdict

**The √n index fixes position/id lookup cost (visible in the parity benchmark's ~1000-3600x speedup) but does not fix the history-growth bug** that Phase A characterized and that this benchmark specifically isolates (live length held constant, only accumulated history varies). `nodes()`/`values()` — the paths behind `.value`/`.length`/the new `.nodes` getter — remain `O(total historical node count)` per cache-miss.

This is a **STOP-and-escalate finding** per the plan's own Task 5 Step 1 instruction, surfaced to the user rather than resolved here — Phase B's mandate is measurement and triage, not correctness/perf reconciliation (that's C1/C2, and this finding is arguably its own concern, tentatively "C4": materializing `nodes()`/`values()` via the √n index's in-order traversal instead of a full tree walk, or maintaining an incremental live-list rather than recomputing from scratch per cache-miss).
