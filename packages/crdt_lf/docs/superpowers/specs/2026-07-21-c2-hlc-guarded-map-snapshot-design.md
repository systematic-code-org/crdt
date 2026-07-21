# C2 — HLC-guarded map / OR-map apply + faithful snapshot (design spec)

**Date:** 2026-07-21
**Branch base:** `feat/fugue-sqrt-reconciled` (upstream-reconciled; C1 already landed)
**Status:** design, revised per Opus review (2026-07-21), pending Opus re-review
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
  no causal tag anywhere in the state, and the operation payloads
  (`map/operation.dart`) carry none either. A snapshot (`getSnapshotState`,
  lines 106-120) bakes only final key→value pairs. On reconstruction, a
  causally-earlier tail op replayed over the snapshot **silently overwrites or
  deletes** the baked value. Snapshot+tail then diverges from full replay.

- **`CRDTORMapHandler`** (`lib/src/handler/or_map/handler.dart`): live entries
  already arbitrate by tag (`ORHandlerTag` = HLC + peerId) in
  `ORMapState._state` (lines 320-345). But snapshot-seeded entries land in
  `_snapshotOnly[key]` as **value only, with no tag** (lines 158-179), and any
  concrete put calls `state._snapshotOnly.remove(key)` (line 228). So a
  lower-HLC tail put discards the baked higher-HLC value and then wins
  uncontested, because a tagless snapshot-only entry cannot participate in the
  tag-max arbitration.

Reproduced by the three cases in `test/map_fd_convergence_test.dart` (currently
red): map set-vs-set, map delete-vs-insert, OR-map put-vs-put. Each compares a
snapshot+tail reconstruction against a full-replay ground truth and asserts they
converge.

This is the map-handler analogue of the Fugue F-D bug fixed in C1 (`f26ddc4` /
this fork's `8358df8`+`49d6360`): a snapshot taken mid-concurrency loses the
per-key causal metadata that decides which concurrent write is authoritative.

## The causal tag already exists and is proven correct

`ORHandlerTag` (`lib/src/handler/tag.dart`) is `{peerId, hlc}` with a total
order `compareTo` that is **(HLC, then PeerId)** — identical to `Change`'s sort
order (`change.dart:318-324`) and `PeerId.compareTo`. OR-map already produces one
per put via `_tag()` (`or_map/handler.dart:58-64`): `doc.prepareMutation()` then
read `doc.hlc`, wrapped with `doc.peerId`. OR-map's **live-entry** arbitration on
this tag is already correct; its only bug is at the snapshot boundary.

**Design principle for this fix:** make the plain map arbitrate on the same
embedded `ORHandlerTag`, on every code path, exactly as OR-map does for live
entries — and fix both handlers' snapshot boundary so the winning tag survives
serialization.

## Chosen approach: B′ — embed the causal tag in the operation

Each map operation carries an `ORHandlerTag`, assigned at creation via a
`_tag()` helper mirroring OR-map's (`doc.prepareMutation()` + `doc.hlc` +
`doc.peerId`). The tag is **embedded in the operation payload** and is the sole
source of truth for arbitration on **all** paths — local incremental apply, full
recompute, and snapshot. Because the tag is fixed at op creation and read
identically everywhere, the resulting value is **path-independent by
construction**.

`Operation` and every other operation subclass are left **completely
untouched**; only `map/operation.dart` gains a tag field (a narrow, one-file
wire-format change, versus the fork's Approach A which de-`const`s six operation
files). No change to `Handler.operations()` or the base `Handler` is required.

### Approaches considered and rejected

- **Approach A (verbatim fork port, `7a452b2`):** adds mutable `hlc`/`author`
  fields to the shared `Operation` base and de-`const`s all six operation
  subclasses. Larger, cross-cutting upstream divergence. Rejected on
  mergeability. *Also* buggy on the warm-cache path (below).

- **Approach B (additive `operationsWithMeta`, reading `Change.hlc` on the
  recompute path only):** the initial version of this spec. Rejected after Opus
  review: it relied on stamping local incremental writes with a *synthetic*
  HLC that is strictly **lower** than the op's eventual `change.hlc` (the clock
  is not ticked until transaction flush, `document.dart:638`). When the read
  cache is warm at write time, `takeSnapshot()` reads that cache
  (`document.dart:811`) and **bakes the too-low HLC into the snapshot**,
  reintroducing the exact F-D divergence this fix targets. The three acceptance
  tests never read `value` before snapshotting, so the cache is cold and the
  hole is invisible to them — it only appears on the common warm-cache
  production path. Embedding the tag in the operation (B′) removes the synthetic
  HLC entirely: there is no separate "recompute" tag to diverge from.

### Why B′ has no warm-cache hole

The incremental cache path (`registerOperation` → `incrementCachedState`,
`document.dart:688`) is local-only; every remote/imported change invalidates the
cache (`document.dart:528/585/547-590`) and forces full recompute. Under B′ this
distinction stops mattering for correctness: the incremental path reads the
op's **embedded** tag (already assigned), and so does the recompute path, and so
does the snapshot. All three see the identical tag. There is no synthetic value
that can leak through a snapshot.

## Plain map: faithful tagged state + guarded apply

### Operation payload
`_MapInsertOperation`, `_MapUpdateOperation`, `_MapDeleteOperation` each gain a
`final ORHandlerTag tag`, assigned in `fromHandler` via a map-local `_tag()`
(same recipe as OR-map). The tag is serialized in `toBytes`/`toBodyBytes` and
restored by the operation factory. (Exact byte layout — reuse OR-map's tag
codec — pinned in the plan.)

### State
Internal state becomes `Map<String, _MapEntry<T>>` with
`_MapEntry { T value, ORHandlerTag tag, bool deleted }`. A delete is a
**first-class tombstone entry** stamped with the delete op's tag (so a
concurrent lower-tag write can be compared against it and rejected), not a
silent removal. The public `value` getter projects non-deleted entries to
`Map<String, T>`.

### Arbitration (pinned — resolves Opus Should-fix 3b)
For an incoming op with tag `T` against the stored entry `E` for the key
(applied identically on the incremental and recompute paths):

- **Key absent (no `E`):**
  - insert / delete → create `E` = `{value|—, T, deleted: op is delete}`.
  - **update → no-op** (preserves upstream's "update only if present"; an
    update to a never-observed key is dropped).
- **Key present (`E` exists, live or tombstone):** the op mutates `E` **iff
  `T.compareTo(E.tag) > 0`** (strict domination; ties lose — see legacy note).
  On win:
  - insert → `E = {value, T, deleted: false}`.
  - delete → `E = {E.value, T, deleted: true}` (tombstone advances).
  - update → `E = {value, T, deleted: false}` (a dominating update writes a live
    value; it may resurrect a dominated tombstone — this is order-independent
    and convergent, and matches "an update newer than the delete wins").

This rule is a pure function of the set of (op, tag) pairs seen, so it converges
regardless of arrival order.

### Incremental path
`incrementCachedState` (local-only) applies the op using the op's **own embedded
tag** — no synthetic value. Correct and path-identical to recompute.

### `compound()` (pinned — resolves Opus Should-fix 3a)
The plain map overrides `compound()` (`map/handler.dart:174-221`) to collapse
same-key writes in a transaction. Each compacted op is created via `fromHandler`,
which assigns a **fresh** tag at compaction time (transaction flush). The
compacted op is the only one entering history, carries exactly one tag, and is
arbitrated normally. No special-casing beyond ensuring `fromHandler` (hence the
tag assignment) runs for compacted ops.

### Faithful snapshot
`getSnapshotState` encodes `{key, value, tag, deleted}` per entry (tombstones
included); `_initialState` decodes it back into `_MapEntry`s.
**Backward compatibility:** a legacy tagless snapshot (upstream's value-only
format) decodes to entries with a **floor tag** — one that (a) is strictly
dominated by any real op tag and (b) **loses ties**, so a legacy-baked value can
never spuriously beat a real op. This reproduces upstream's prior
last-writer-by-arrival semantics on that path (a later tail op always overwrote
the seed), which is the most faithful behavior possible without metadata. A
format discriminator (version byte or length/​shape check) distinguishes new
tagged snapshots from legacy ones; exact mechanism pinned in the plan.

## OR-map: tagged snapshot-only entries, reconciled with remove()

The live-entry tag arbitration already present is correct; the fix is confined
to the snapshot boundary — but must be reconciled with `remove()`.

### Tagged snapshot-only entries
Snapshot-only entries carry the **winning `ORHandlerTag`** (the tag of whichever
put won the key as of snapshot time). `getSnapshotState` serializes
`{key, value, tag}` per key; `_computeState` seeds the snapshot-only entry with
that tag.

### Fold snapshot-only into arbitration AND into `_all` (pinned — resolves Opus Should-fix 2)
- In `_state`, the tagged snapshot-only entry participates in the **same tag-max
  comparison** as live entries (it is a floor reference, not unconditionally
  overridden). The unconditional `state._snapshotOnly.remove(key)` on every put
  (`or_map/handler.dart:228`) is dropped; a put displaces the snapshot-only
  value only if its tag dominates.
- **Crucially**, a tagged snapshot-only entry's tag must also be visible to
  `remove()`. `remove()` builds its tombstone set from `_allTagsForKey(key)`,
  which reads only `_all` (`ORMapState:297-303`). So the snapshot-only tag is
  **registered into `_all`** (or `_allTagsForKey` unions it in) when seeded, so
  a local `remove('k')` tombstones the snapshot-only entry and the key correctly
  disappears. Without this, deletes silently fail on snapshot-loaded keys.
- `_tagStateRemove`'s `removeAll` shortcut (`or_map/handler.dart:238-240`) is
  reconciled: for a **tagged** snapshot-only entry, removal goes through the tag
  tombstone path (above); the unconditional `_snapshotOnly.remove(key)` remains
  only for **legacy tagless** snapshot-only entries.

### Backward compatibility
A legacy tagless snapshot-only entry (no tag) behaves as today — overridable by
any concrete put, and removed via the `removeAll` shortcut — preserving current
semantics for old snapshots.

## What is explicitly out of scope

- **C3 (`ImportResult`)** — separate, later spec.
- Changing the `Operation` base class or any operation subclass other than
  `map/operation.dart` (which gains an embedded tag).
- Changing `operations()` or the base `Handler`.
- The Fugue handlers (C1, already landed).
- Any perf work (C1's incremental-materialization is unrelated and complete).

## Testing strategy

Standing constraint: lots of tests, since this is our fork.

- **Acceptance (must go green):** the three existing cases in
  `test/map_fd_convergence_test.dart`.
- **New — plain map (must include the warm-cache case Opus flagged):**
  1. **Warm-cache snapshot:** read `mapA.value` *before* the final local `set`
     (warming the cache), then `takeSnapshot`, then deliver a causally-earlier
     tail op; assert snapshot+tail == full replay. This is the case that
     defeats Approach B and must pass under B′.
  2. Per-key-tag snapshot round-trip (encode → decode → identical projected
     value and identical arbitration outcome on a following lower-tag tail op).
  3. Tombstone survives a snapshot round-trip; a concurrent lower-tag insert
     does not resurrect it.
  4. Update-over-tombstone across the snapshot boundary: dominating update
     resurrects; dominated update does not; both equal full replay.
  5. Legacy value-only snapshot decodes and still converges (floor-tag,
     tie-losing path).
- **New — OR-map:**
  1. Snapshot-only entry retains winning tag across round-trip; lower-tag tail
     put does not displace a higher-tag baked value.
  2. **`remove()` after loading a tagged snapshot-only entry** deletes the key
     (guards Should-fix 2).
  3. Legacy tagless snapshot-only entry still overridable and removable.
- **Non-regression:** full `dart test` suite; `dart analyze lib test` clean;
  sibling packages (`crdt_socket_*`, examples) analyze clean.
- **Determinism:** re-run the map F-D file 15× to confirm no flakes (the
  committed test versions already encode causal ordering deterministically).

## Mergeability

B′ touches only: `map/operation.dart` (embedded tag), `map/handler.dart`
(tagged state + guarded apply + faithful snapshot), `or_map/handler.dart`
(tagged snapshot-only + `_all`/`remove` reconciliation), and the map/or-map
snapshot formats. It changes **zero** shared types (`Operation`, `Handler`,
`operations()`) and **zero** unrelated handlers (list, text, or_set, register,
fugue). This is a strictly smaller upstream-divergence surface than either the
fork's Approach A (six operation files) or the earlier Approach B (a new base
`Handler` method).

## Risks

- **Map operation wire-format change.** Adding an embedded tag changes
  `map/operation.dart` encoding. Mitigated by reusing OR-map's existing tag
  codec and by the backward-compatible snapshot decode. Cross-version op
  compatibility is fork-local; documented in the plan.
- **Snapshot format change (both handlers).** Grows per-key metadata. Mitigated
  by backward-compatible decode (legacy → floor tag, tie-losing). Old snapshots
  still load.
- **OR-map `_all`/`remove` reconciliation.** Folding snapshot-only tags into
  `_all` must not regress existing live-only delete behavior; covered by
  full-suite non-regression plus the new OR-map remove test.
- **Update resurrection semantics.** The pinned rule (dominating update over a
  tombstone resurrects) is a deliberate, convergent choice; called out here and
  covered by test 4 so a reviewer can confirm intent.
- **Determinism of the `_tag()` clock interaction.** The map's `_tag()` uses
  `prepareMutation()` + `doc.hlc` at op creation, exactly like OR-map. Since the
  embedded tag — not `change.hlc` — is authoritative, the later flush-time clock
  tick does not affect arbitration. Confirmed against OR-map's proven behavior.
