# C2 — HLC-guarded map / OR-map apply + faithful snapshot (design spec)

**Date:** 2026-07-21
**Branch base:** `feat/fugue-sqrt-reconciled` (upstream-reconciled; C1 already landed)
**Status:** design, pending Opus review
**Cluster:** C2 of the Phase-B triage (see `docs/superpowers/plans/2026-07-20-phase-b-triage.md`)

## Problem

Two replicas edit the same map key concurrently. Replica A's edit carries a
**higher** HLC and is baked into a snapshot. Replica B's edit carries a
**lower** HLC and is delivered to A only as a tail op (delayed sync channel).
The CRDT contract says the lower-HLC concurrent write must **lose** — the
higher-HLC write is causally authoritative. Both handlers currently violate
this, because they discard per-key causal metadata at the snapshot boundary:

- **`CRDTMapHandler`** (`lib/src/handler/map/handler.dart`): internal state is a
  bare `Map<String, T>`. Apply is unconditional (`_mapInsert` → `state[key] =
  value`; `_mapDelete` → `state.remove(key)`; `_mapUpdate` likewise). There is
  no HLC anywhere in the state. A snapshot (`getSnapshotState`, lines 106-120)
  bakes only final key→value pairs. On reconstruction, a causally-earlier tail
  op replayed over the snapshot **silently overwrites or deletes** the baked
  value. Snapshot+tail then diverges from full replay.

- **`CRDTORMapHandler`** (`lib/src/handler/or_map/handler.dart`): live entries
  already arbitrate by tag (HLC + peerId) in `ORMapState._state` (lines
  320-345). But snapshot-seeded entries land in `_snapshotOnly[key]` as
  **value only, with no tag** (lines 158-179), and any concrete put calls
  `state._snapshotOnly.remove(key)` (line 228). So a lower-HLC tail put discards
  the baked higher-HLC value and then wins uncontested, because a tagless
  snapshot-only entry cannot participate in the tag-max arbitration.

Reproduced by the three cases in `test/map_fd_convergence_test.dart` (currently
red): map set-vs-set, map delete-vs-insert, OR-map put-vs-put. Each compares a
snapshot+tail reconstruction against a full-replay ground truth and asserts they
converge.

This is the map-handler analogue of the Fugue F-D bug fixed in C1 (`f26ddc4` /
this fork's `8358df8`+`49d6360`): a snapshot taken mid-concurrency loses the
per-key causal metadata that decides which concurrent write is authoritative.

## Key architectural lever

The per-consumer cache (`CacheableStateProvider`, `lib/src/document.dart:1625`)
has two update paths:

1. **Incremental** (`_internalIncrementCachedState` → `incrementCachedState`),
   invoked **only** from `registerOperation` (`document.dart:688`) — i.e. only
   for the **local peer's own just-created operation**.
2. **Full recompute**, triggered when the cache is invalidated. Every
   remote/imported change invalidates the cache (`document.dart:528` on external
   change apply, `document.dart:585` on import), forcing a full recompute
   through `Handler.operations()` (`handler.dart:78`), which iterates the
   `Change`s for the handler — and **each `Change` carries its HLC and author**.

**Consequence:** HLC is only needed on the full-recompute path. A local write
handled incrementally is, by construction, the local peer's latest clock value
for that key, so it always dominates whatever it replaces. We therefore do
**not** need to attach HLC to the `Operation` object.

## Approach (chosen: B — additive `operationsWithMeta`)

### Considered and rejected: Approach A (verbatim fork port)

The fork commit `7a452b2` added mutable `hlc`/`author` fields to the shared
`Operation` base class, stamped inside `operations()`. That forces de-`const`-ing
**every** `Operation` subclass in the codebase (list, text, or_set, register,
map — 6 operation files) even though only map/or_map consume the metadata. It
enlarges the diff against upstream on files unrelated to this fix, working
against the fork's standing "default to stay mergeable" constraint.

### Chosen: Approach B

Leave `Operation` and all its subclasses **completely untouched**. Add one
additive method on `Handler` that pairs each `Change`'s causal metadata with its
decoded `Operation`. Only the map and OR-map handlers consume it.

```dart
// lib/src/handler/handler.dart — additive, does not change operations()
/// An [Operation] paired with the causal metadata of the [Change] that carried
/// it. Used by handlers whose conflict resolution needs per-operation HLC
/// (e.g. last-writer-wins maps). Ordered identically to [operations].
class OperationWithMeta {
  OperationWithMeta({
    required this.operation,
    required this.hlc,
    required this.author,
  });
  final Operation operation;
  final HybridLogicalClock hlc;
  final PeerId author;
}

/// Like [operations], but each entry also carries the HLC and author of the
/// originating [Change]. Additive: [operations] is unchanged and still used by
/// every other handler.
List<OperationWithMeta> operationsWithMeta() {
  final changes = doc
      .changesForHandler(id, fromVersionVector: snapshotVersionVector())
      .sorted(inplace: true);
  final out = <OperationWithMeta>[];
  for (final change in changes) {
    final operation = operationFactory(change.payloadBytes());
    if (operation != null) {
      out.add(OperationWithMeta(
        operation: operation,
        hlc: change.hlc,
        author: change.author,
      ));
    }
  }
  return out;
}
```

(Exact `Change` field names for HLC/author are verified against
`lib/src/change/change.dart` during planning; the plan will use the real
accessors.)

### Shared tie-break helper

A single comparator matching the OR-map's existing tag ordering (HLC, then
peerId) and `Change`'s sort ordering, so map and OR-map arbitrate identically:

```dart
/// True iff (aHlc, aAuthor) causally dominates (bHlc, bAuthor) under the
/// same (HLC, then PeerId) total order used by ORHandlerTag.compareTo and
/// Change sorting. Ties on both fields → false (not a strict domination).
bool hlcDominates(
  HybridLogicalClock aHlc, PeerId aAuthor,
  HybridLogicalClock bHlc, PeerId bAuthor,
);
```

Location decided in planning (a shared util next to the handlers). The exact
HLC comparison call is verified against `hlc_dart` during planning.

### Plain map: faithful per-key-HLC state + guarded apply

Internal state becomes `Map<String, _MapEntry<T>>` where `_MapEntry` carries
`{value, hlc, author, deleted}`. A delete is a first-class tombstone entry (so a
concurrent lower-HLC delete can be compared and rejected), not a silent removal.

- `_computeState` iterates `operationsWithMeta()`; each insert/update/delete
  applies **only if** `hlcDominates(opHlc, opAuthor, entry.hlc, entry.author)`
  (or the key is absent). The public `value` getter projects live (non-deleted)
  entries to a `Map<String, T>`.
- `incrementCachedState` (local-only path) has no `Change` HLC available. A
  local write is the peer's own latest, so it is stamped with a **local-latest**
  marker that dominates any existing entry. Correct because (a) if read before
  any remote arrival, the local write must win; (b) any remote arrival
  invalidates the cache and re-recomputes with real HLCs. The plan specifies
  exactly how "local-latest" is represented (e.g. `doc.hlc` snapshot at apply
  time, obtained the same way OR-map's `_tag()` does via
  `doc.prepareMutation()` / `doc.hlc`).
- Faithful snapshot: `getSnapshotState` encodes `{key, value, hlc, author,
  deleted}` per entry (tombstones included). `_initialState` decodes it back
  into `_MapEntry`s. **Backward compatibility:** a legacy tagless snapshot
  (upstream's value-only format) decodes to entries with a **floor** HLC
  (dominated by any real op), preserving prior last-write-wins-by-order behavior
  on that path — matching the fork's documented legacy handling.

### OR-map: tagged snapshot-only entries

The live-entry tag arbitration already present is correct; the fix is confined
to the snapshot boundary.

- Snapshot-only entries carry the **winning tag** (the `ORHandlerTag` of
  whichever put won the key as of snapshot time). `getSnapshotState` serializes
  `{key, value, tag}` per key; `_computeState` seeds `_snapshotOnly` with that
  tag.
- The snapshot-only entry is kept as a **floor reference** and arbitrated by tag
  against live entries in `_state`, instead of being unconditionally removed by
  the next concrete put (drop / weaken the `_snapshotOnly.remove(key)` at line
  228 so a lower-tag put no longer discards a higher-tag baked value). Exact
  representation (fold snapshot-only into the same tag-max comparison as live
  entries) decided in planning.
- **Backward compatibility:** a legacy tagless snapshot-only entry (no tag)
  behaves as today — overridable by any concrete put — preserving current
  semantics for old snapshots.

## What is explicitly out of scope

- **C3 (`ImportResult`)** — separate, later spec.
- Changing the `Operation` base class or any operation subclass.
- Changing `operations()` itself (kept intact for all other handlers).
- The Fugue handlers (C1, already landed).
- Any perf work (C1's incremental-materialization is unrelated and complete).

## Testing strategy

Standing constraint: lots of tests, since this is our fork.

- **Acceptance (must go green):** the three existing cases in
  `test/map_fd_convergence_test.dart`.
- **New — plain map:** per-key-HLC snapshot round-trip (encode → decode →
  identical projected value and identical arbitration outcome on a following
  lower-HLC tail op); tombstone survives a snapshot round-trip; legacy
  value-only snapshot decodes and still converges (floor-HLC path).
- **New — OR-map:** snapshot-only entry retains winning tag across round-trip;
  lower-tag tail put does not displace a higher-tag baked value; legacy tagless
  snapshot-only entry still overridable.
- **Non-regression:** full `dart test` suite; `dart analyze lib test` clean;
  sibling packages (`crdt_socket_*`, examples) analyze clean.
- **Determinism:** the F-D tests were historically flaky when they raced
  wall-clock HLC; the committed versions encode causal ordering deterministically
  (low-HLC write issued before the tick loop). Re-run the map F-D file 15×
  to confirm no flakes, as the fork did.

## Mergeability

Approach B touches only: `handler.dart` (additive method + small meta class),
`map/handler.dart`, `or_map/handler.dart`, one shared tie-break util, and the
map/or-map snapshot format. It changes **zero** operation subclasses and leaves
`operations()` intact, so unrelated handlers (list, text, or_set, register,
fugue) are untouched. This is a strictly smaller upstream-divergence surface
than the fork's Approach A.

## Risks

- **Snapshot format change.** Both map snapshots grow per-key metadata. Mitigated
  by backward-compatible decode (legacy → floor). Old snapshots still load; new
  snapshots are fork-local (upstream's format was already lossy for this).
- **`Change` HLC/author accessor names.** Verified against
  `lib/src/change/change.dart` in planning; the plan uses the real accessors, no
  guesses.
- **Local-latest marker correctness.** Rests on the invariant that the
  incremental path is local-only and remote arrivals always invalidate. Both are
  verified in `document.dart` (lines 688 vs 528/585) and restated here so the
  plan's reviewer can re-check the invariant hasn't drifted.
- **OR-map `_state` projection order.** Folding snapshot-only into tag-max
  arbitration must not regress the existing live-only cases; covered by
  full-suite non-regression plus the new OR-map tests.
