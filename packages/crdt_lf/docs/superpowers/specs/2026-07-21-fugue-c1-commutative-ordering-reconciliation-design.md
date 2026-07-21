# C1: Commutative Fugue Ordering + Faithful Snapshot — Reconciliation Design

**Date:** 2026-07-21
**Branch:** `feat/fugue-sqrt-reconciled` (based at `upstream/main`)
**Status:** design — awaiting review

## Problem

When we reset the fork onto `upstream/main` to adopt its `O(√n)` `SqrtDecomposition` positional index (Phase B), we deliberately dropped three fork correctness fixes to land a fast-but-red baseline. C1 re-applies the largest of them: commit `f26ddc4`, "commutative sender-only sibling ordering + faithful snapshot".

That fix has **two halves**, and an investigation on the current branch confirmed upstream absorbed **neither**:

- **Half 1 — commutative sibling ordering** (`lib/src/algorithm/fugue/tree.dart`): same-side Fugue siblings must be ordered deterministically by element-ID *sender* (replicaID) so that applying operations in any order — or reconstructing from any snapshot baseline — converges to the same tree and preserves the non-interleaving guarantee (arXiv:2305.00583).
- **Half 2 — faithful snapshot** (`lib/src/handler/fugue/fugue_sequence_handler.dart`): the snapshot must serialize the whole tree (tombstones + parent/side topology), restore via `FugueTree.fromJson`, and seed the next counter from *all* node ids — otherwise reconstruction is lossy and a pruned-history tombstone can have its `(peerId, counter)` id re-minted.

The safety-net suite quantifies the gap: Phase B triage records **289 failures**, of which **286 are C1-class** (`test/reference_differential_test.dart` 279, `test/reference_conformance_test.dart` 3, `test/tier2_convergence_test.dart` 3, `test/pathb_commutativity_test.dart` 1). C1 turns those green.

## Goal

Re-apply both halves on top of upstream's √n-indexed tree and shared handler base, turning the C1-class reference-oracle tests green, **without** breaking the √n index or the flat per-op cost won by the incremental-materialization work.

Non-goals: C2 (map/OR-map HLC guard), C3 (`ImportResult`), `CRDTFugueMovableListHandler` materialization, and **faithful snapshot for the list handler** (deferred — see Half 2) all remain separate.

## Background: the two colliding designs

### Fork's Half-1 tree logic (from `f26ddc4`, known-good against the oracle)

Five edits to `tree.dart`:

1. **`allNodeIds` getter** — `Iterable<FugueElementID> get allNodeIds => _nodes.keys;`. Additive; also consumed by Half 2.
2. **Ancestry-based insert decision.** Replace the direct right-child-membership test with `_isDescendant(rightOrigin, leftOrigin)`: the new node becomes a left child of `rightOrigin` iff `rightOrigin` lies within `leftOrigin`'s subtree (an immutable, apply-order-independent property), else a right child of `leftOrigin`.
3. **Sorted sibling insertion** — `_insertSiblingInOrder(siblings, id)`: advance past every sibling whose `replicaID.compareTo(id.replicaID) < 0`, insert before the first `>=`. Sender-only; the counter is deliberately *not* a tie-break (two same-side siblings never share a sender, so sender ordering is total and apply-order independent; a blanket `(sender, counter)` sort would reorder same-sender siblings and re-break non-interleaving).
4. **Leftmost-descendant `findNextNode` (step 1)** — when a node has right children, its in-order successor is `_leftmostDescendant(rightChildren.first)`, not `rightChildren.first` directly.
5. **Helpers** — `_leftmostDescendant(id)` (follow first left child to the end) and `_isDescendant(descendant, ancestor)` (walk immutable parent pointers).

### Upstream's colliding √n-index logic (current `tree.dart`)

Upstream's `_addNodeToTree` (`tree.dart:296`) **appends** to the sibling list (`siblings.add(node.id)`), then calls `_indexInsert` → `_indexPredecessorFor` (`tree.dart:344`). That predecessor function assumes the new node is the *last* child on its side:

```dart
// tree.dart:353 — assumes append order
if (siblings.length >= 2) {
  return _inOrderLastOfSubtree(siblings[siblings.length - 2]);
}
```

`SqrtDecomposition._index` is then updated by `insertAfter(predecessor, node.id)`. If sorted insertion (Half 1, edit 3) places the new node at any position other than last, `siblings[length - 2]` is the **wrong** predecessor → the √n index diverges from the tree → `findNodeAtPosition`/`liveIndexOf`/`liveIndexAfter` return corrupt results. This is the collision hazard flagged since Phase B design.

## Approach

### Half 1: port the fork logic, then reconcile the index (the crux)

Edits 1, 2, 4, 5 are straight ports — apply the fork's known-good code. Edit 3 (sorted insertion) requires the index to stay consistent. Three ways to do that:

| Approach | Per-op cost | Decision |
|---|---|---|
| **A. Position-aware predecessor.** `_insertSiblingInOrder` returns its insertion index `i`; `_addNodeToTree` threads `i` into `_indexInsert`/`_indexPredecessorFor`, which uses `siblings[i-1]` (the true preceding sibling) when `i > 0`, and falls through to the existing first-child branches when `i == 0`. | `O(√n)` — preserved | **Chosen** |
| B. Rebuild the whole index (`_rebuildIndex`) after every insert. | `O(n)` per op | Rejected — destroys the Phase B/materialization perf win. |
| C. Compute the in-order predecessor by tree walk on every insert. | `O(depth)`–`O(n)` per op | Rejected — same reason, less cleanly. |

**Why A is correct, not a workaround:** sender-sorted sibling lists make the in-order sequence of the tree deterministic and apply-order independent. As long as each node is inserted into the √n index *after its true in-order predecessor*, the index reflects the correct in-order sequence no matter what order operations arrive in. Edit 3 already computes the correct sorted position `i`; passing it to the predecessor logic is exactly the information needed and nothing more.

Concretely, `_indexPredecessorFor` changes as follows:

- **`i > 0` (any side):** predecessor = `_inOrderLastOfSubtree(siblings[i-1])` — the in-order-last node of the immediately-preceding sibling's subtree. (Verified correct for both sides.)
- **`i == 0`, right side:** unchanged from upstream (`tree.dart:358-367`) — a first right child immediately follows its parent (non-root), or the in-order-last of the root's left subtree / the front (root). Verified correct even when the parent already has right siblings, because `insertAfter` splices the new node ahead of the old first right child.
- **`i == 0`, left side — the case upstream's code gets wrong under sorted insertion.** Upstream's branch (`tree.dart:369-373`) returns `predecessorOf(parentID)`, which is correct *only* when the new node is the **sole** left child (upstream's append invariant guaranteed this). Under sorted insertion the parent may already have left children and the new node sorts to the front — then `predecessorOf(parentID)` returns the in-order-last of the parent's *existing* left subtree, i.e. a node that should come *after* the new one, and the index diverges (concretely: tree `[L_A, L_B]` but index `…L_B, L_A…`). Fix: split this branch by whether prior left siblings exist. Sole left child → `predecessorOf(parentID)` (front-of-parent-subtree), unchanged. Front insertion among existing left siblings (`i == 0 && siblings.length > 1`) → the predecessor is the element immediately before the whole left subtree, i.e. `_index.predecessorOf(_leftmostDescendant(siblings[1]))` (the in-order-first node of the old first child).

Only the `i == 0` left-side branch changes beyond threading `i`; the right-side and `i > 0` logic is upstream's, reused. (This corrects an earlier draft that claimed all first-child branches were unchanged.)

### Half 2: faithful snapshot, scoped to the text handler

Upstream refactored the handler into a shared `FugueSequenceHandler` base (with `fugue_cache.dart`). A first draft proposed landing Half 2 in the base to fix text **and** list at once; review rejected this on two counts:

- **Codec breakage.** `FugueTree.toJson` serializes each node's value as the raw object (`node.dart:53`), and `fromJson` reads `json['value'] as T?` (`node.dart:28`). For text (`T=String`) that is JSON-safe. But `CRDTFugueListHandler` is generic over arbitrary `T` and deliberately routes values through a `ValueCodec<T>` (`fugue_list/handler.dart:44-46,186-189`) *because* `T` need not be JSON-encodable. `jsonEncode(tree.toJson())` bypasses the codec and throws for non-JSON list values.
- **No injection hook.** `FugueState._tree` is `final` and the base exposes only `createEmptyState()` (`fugue_sequence_handler.dart:119`) — there is no way to seed the base's `computeState` with a `fromJson`-restored tree without inventing a new extension point.

**Decision: scope Half 2 to `CRDTFugueTextHandler`** (matching what the fork actually did — `git show f26ddc4 -- lib/src/handler/fugue_text/handler.dart`). `T=String` is JSON-safe, and every green-target test for Half 2 (the tier-2 snapshot cases) is a text-handler test. This sidesteps both the codec breakage and the missing-hook problem: the text handler constructs `FugueTextState(tree: FugueTree.fromJson(...))` directly. Faithful *list* snapshot — and the identical counter-reuse hazard it carries — becomes tracked follow-up work, consistent with `CRDTFugueMovableListHandler` materialization already being deferred.

Override in `CRDTFugueTextHandler` (`lib/src/handler/fugue_text/handler.dart`):

1. **`getSnapshotState`** → `utf8.encode(jsonEncode(cachedOrComputedState()._tree.toJson()))`. `FugueTree.toJson` (`tree.dart:498`) serializes the full `_nodes` map including tombstoned (`value: null`) triples and children lists — genuinely faithful.
2. **`computeState`** → build the state from `FugueTree.fromJson` of the last snapshot (or `FugueTree.empty()` if none) via `FugueTextState(tree: ...)`, then replay uncovered operations through the same tree-apply path the base uses.
3. **Counter seed** — ensure the next-counter derivation draws from the fromJson-restored tree's `allNodeIds` (Half 1, edit 1) — includes tombstones — instead of live nodes only. Closes the counter-reuse hazard for text.

`FugueTree.fromJson` already rebuilds the √n index via `_rebuildIndex()` (`tree.dart:57`), which bulk-builds from an in-order walk of the (already-sorted) serialized children lists — so a snapshot-restored tree gets a correct index independent of Half 1's incremental path. Note that operations replayed *after* `fromJson` still go through Half 1's `_indexInsert`, so Half 2 does not paper over a Half 1 index bug.

## Files

- **Modify** `lib/src/algorithm/fugue/tree.dart` — Half 1: edits 1–5 plus the position-aware `_indexPredecessorFor`/`_indexInsert` change (Approach A), including the `i == 0` left-side split.
- **Modify** `lib/src/handler/fugue_text/handler.dart` — Half 2 (text-scoped): override `getSnapshotState`, `computeState`, and the counter seed. The shared base `fugue_sequence_handler.dart` is **not** changed by C1.
- **Test (existing, currently red — the TDD target)**: `test/reference_differential_test.dart` (300 seeds), `test/reference_conformance_test.dart` (7), `test/tier2_convergence_test.dart` (3), `test/pathb_commutativity_test.dart` (1 remaining).
- **Test (new)** `test/algorithm/fugue/index_consistency_test.dart` — directly targets the crux (see below).

## Testing strategy

The ~310 reference-oracle tests already exist and are red; they are the executable spec. The oracle is an independent JS port of `mweidner037/fugue`'s `fugue-simple` in `test/reference_oracle/` — `reference_differential_test.dart` replays 300 randomized 4-peer concurrent-edit scripts from `test/fugue_reference_fixtures.json` and diffs the reconstructed string byte-for-byte; `reference_conformance_test.dart` encodes 7 canonical paper scenarios; `tier2_convergence_test.dart` proves snapshot-reconstruction convergence (its "FIX 1" case is the direct consumer of Half 2).

**New invariant test** (`index_consistency_test.dart`): the reference tests catch index divergence only *indirectly*. The public value is projected from `tree.nodes()` (an in-order tree walk, `tree.dart:81-83`), **not** from the √n index — so a diverged index leaves the freshly-computed string correct and corrupts output only downstream, via index reads (`findNodeAtPosition`/`liveIndexOf`/`liveIndexAfter` when building *subsequent* local ops, `update()`'s `liveRankOf` at `tree.dart:283`, the cache splice, and `findNextNode`'s `_index.last()` fast path). Whether the 300 differential seeds trip it depends on whether a diverged peer later emits a local edit through the index — not guaranteed. So this test is essential, not belt-and-suspenders.

It must, after a randomized sequence of inserts/deletes/updates, assert the √n index's live-ordered sequence (`findNodeAtPosition` over `0..liveLength`) equals a fresh full in-order tree walk of the live nodes, and that `liveIndexOf`/`liveIndexAfter` agree. It **must explicitly include** the Finding-1 failure mode: concurrent same-origin inserts on a **non-root** parent whose second-arriving sibling sorts to the **front** of an existing left-children list, in multiple arrival-order permutations. Without that case the test can pass while the `i == 0` left-side bug stands.

## Divergence / mergeability

All C1 edits land in files the fork already diverges on (`tree.dart`, `fugue_sequence_handler.dart`). Sender-only sibling ordering is the *canonical* Fugue rule from the paper and the reference implementation, so Half 1 is a correctness fix that is arguably upstreamable rather than a permanent fork wart; Approach A's position-aware predecessor is the minimal adaptation of upstream's own index scheme to that ordering. Half 2 makes upstream's snapshot lossless, also upstreamable. The plan should record this so a future upstream PR is low-friction.

## Risks

- **Index divergence under sorted insertion** — the whole point of Approach A. The subtle sub-case is the `i == 0` left-side branch (front insertion among existing left siblings), which upstream's predecessor logic gets wrong; the plan must implement the split described in Approach A and the invariant test must exercise it directly. Guarded by the new invariant test plus the 300 differential seeds.
- **`findNextNode` climb branch (step 2)** — the fork changed only step 1. Upstream's step 2 added an `_index.last()` fast path but is otherwise the same climb. If a residual differential-seed failure traces to the climb, reconcile it against the fork's known-good version; the oracle drives this.
- **Counter reuse** — closed by Half 2 edit 3; the tier-2 snapshot tests exercise pruned-history reconstruction.
