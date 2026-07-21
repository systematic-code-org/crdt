# C2 — HLC-guarded map / OR-map apply + faithful snapshot (design spec)

**Date:** 2026-07-21
**Branch base:** `feat/fugue-sqrt-reconciled` (upstream-reconciled; C1 already landed)
**Status:** design, revised three times per Opus review (2026-07-21); core
commutative-tag-max approach confirmed sound; ready for implementation plan
**Cluster:** C2 of the Phase-B triage (see `docs/superpowers/plans/2026-07-20-phase-b-triage.md`)

## Problem

Two replicas edit the same map key concurrently. Replica A's edit carries a
**higher** HLC and is baked into a snapshot. Replica B's edit carries a
**lower** HLC and is delivered to A only as a tail op (delayed sync channel).
The CRDT contract says the lower-HLC concurrent write must **lose** — the
higher-HLC write is causally authoritative. Both handlers currently violate
this because they discard per-key causal metadata at the snapshot boundary:

- **`CRDTMapHandler`** (`lib/src/handler/map/handler.dart`): internal state is a
  bare `Map<String, T>`. Apply is unconditional (`_mapInsert` → `state[key] =
  value`; `_mapDelete` → `state.remove(key)`; `_mapUpdate` likewise), and the
  operation payloads (`map/operation.dart`) carry no causal tag. A snapshot
  (`getSnapshotState`, lines 106-120) bakes only final key→value pairs. On
  reconstruction, a causally-earlier tail op replayed over the snapshot
  **silently overwrites or deletes** the baked value → snapshot+tail diverges
  from full replay.

- **`CRDTORMapHandler`** (`lib/src/handler/or_map/handler.dart`): live entries
  already arbitrate by tag (`ORHandlerTag` = HLC + peerId) in
  `ORMapState._state` (lines 320-345), but snapshot-seeded entries land in
  `_snapshotOnly[key]` as **value only, no tag** (lines 158-179), and any
  concrete put calls `state._snapshotOnly.remove(key)` (line 228). A lower-HLC
  tail put discards the baked higher-HLC value and wins uncontested.

Reproduced by the three cases in `test/map_fd_convergence_test.dart` (currently
red): map set-vs-set, map delete-vs-insert, OR-map put-vs-put. Each compares a
snapshot+tail reconstruction against a full-replay ground truth.

This is the map-handler analogue of the Fugue F-D bug fixed in C1.

## The causal tag already exists and is proven correct

`ORHandlerTag` (`lib/src/handler/tag.dart`) is `{peerId, hlc}` with a total
order `compareTo` = **(HLC, then PeerId)** — identical to `Change`'s sort order
(`change.dart:318-324`) and `PeerId.compareTo`. OR-map produces one per put via
`_tag()` (`or_map/handler.dart:58-64`). OR-map's **live-entry** arbitration on
this tag is already correct; its only bug is at the snapshot boundary.

**Design principle:** make the plain map arbitrate on the same embedded
`ORHandlerTag` on every code path, exactly as OR-map does for live entries, and
fix both handlers' snapshot boundary so the winning tag survives serialization.

## Chosen approach: B′ — embed the causal tag in the operation

Each map operation carries an `ORHandlerTag`, assigned at creation via a
map-local `_tag()` (mirroring OR-map: `doc.prepareMutation()` + `doc.hlc` +
`doc.peerId`). The tag is **embedded in the operation payload** and is the sole
arbitration key on **all** paths — local incremental apply, full recompute, and
snapshot. Arbitration is pure **tag-max** (commutative), so the value is
independent of arrival order.

`Operation` and every other operation subclass are left **untouched**; only
`map/operation.dart` gains a tag field (a narrow, one-file wire-format change,
versus the fork's Approach A which de-`const`s six operation files). No change
to `Handler.operations()` or the base `Handler`.

### Approaches considered and rejected

- **Approach A (verbatim fork port, `7a452b2`):** mutable `hlc`/`author` on the
  shared `Operation` base + de-`const` of all six operation subclasses. Rejected
  on mergeability; also buggy on the warm-cache path.

- **Approach B (additive `operationsWithMeta`, reading `Change.hlc` only on the
  recompute path):** rejected after Opus review #1 — it stamped local
  incremental writes with a *synthetic* HLC strictly **below** the op's eventual
  `change.hlc` (clock ticks only at flush, `document.dart:638`); a warm read
  cache at snapshot time (`takeSnapshot` reads `value`, `document.dart:811`)
  baked the too-low HLC → reintroduced the F-D divergence. Embedding the tag in
  the op (B′) removes the synthetic value entirely.

### Why arbitration must be pure tag-max (commutative)

A snapshot **collapses** the operation prefix into one entry per key. Any tail
op may carry a tag **lower** than tags already folded into the snapshot. Only a
**commutative, order-independent** merge (tag-max wins) can correctly fold such
a tail op onto a collapsed snapshot; any *order-sensitive* rule (e.g. "apply in
tag order", or "update only if currently present") cannot, because the state at
the tail op's tag-position has been collapsed away. This is the root cause of
both blocking findings in review #2 (B1 compound, B2 update-on-absent) and
dictates the rules below: **every** map op is reduced to a commutative tagged
write or tagged tombstone.

## Plain map: faithful tagged state + commutative apply

### Operation payload
`_MapInsertOperation`, `_MapUpdateOperation`, `_MapDeleteOperation` each gain a
`final ORHandlerTag tag`, assigned in `fromHandler` via a map-local `_tag()`
(same recipe as OR-map). The tag is serialized in `toBodyBytes` and restored by
the operation factory, appended **after** the existing fields so the additive
layout is easy to reason about.

**Legacy op decode (resolves Opus N1):** `fromBodyBytes` reads the tag only if
tag bytes remain after the existing fields; a legacy op (no tag bytes) is
assigned the **floor tag** (below). This keeps any pre-fork persisted changes
decodable.

### State
Internal state becomes `Map<String, _MapEntry<T>>` with
`_MapEntry { T value, ORHandlerTag tag, bool deleted, bool isFloor }`. A delete
is a **first-class tombstone** stamped with the delete op's tag (so a concurrent
lower-tag write is compared against it and rejected), not a silent removal. The
public `value` getter projects non-deleted entries to `Map<String, T>`.

### Arbitration (pinned — commutative; resolves Opus B2, S2)
Insert, update, and delete are **all reduced to a tagged write**; the only
difference is the `deleted` flag (delete → true; insert/update → false). For an
incoming op with tag `T` against the stored entry `E`:

- **Key absent:** create `E`. (This is the B2 fix: `update` on an absent key
  **creates a tagged entry** rather than being a silent no-op — the only
  snapshot-collapsible, convergent choice. Observable change: `map.update(k,v)`
  on a never-present key now establishes `k=v`. Three existing assertions in
  `test/handler/map/handler_test.dart` pin the *old* semantics (update-noop-on
  -absent, and the `delete+update → delete` compound fold) and are
  **deliberately rewritten** to the new behavior by this work — an intentional
  semantic change, not a regression. An earlier draft wrongly claimed no test
  asserted the old behavior; the plan's Sonnet review corrected that by running
  the suite.)
- **Key present (`E` exists):** the op wins **iff `_tagDominates(T, E)`**, where
  `_tagDominates` is: a **non-floor** `T` beats a floor `E`; else `T.compareTo(
  E.tag) > 0` (strict; equal tags lose — floors always lose, see below). On win:
  insert/update → `E = {value, T, deleted:false, isFloor:false}`; delete →
  `E = {E.value, T, deleted:true, isFloor:false}`.

Because insert/update/delete are all commutative tag-max writes, the resulting
per-key entry is a pure function of the `(op, tag, deleted)` set — order- and
path-independent. (`update` resurrecting a dominated tombstone falls out of this
naturally and is convergent; covered by a test.)

### Incremental path
`incrementCachedState` (local-only) applies the op using the op's **own embedded
tag** — no synthetic value, identical to recompute.

### `compound()` (pinned — resolves Opus B1 and the follow-on delete+update hole)
`compound()` (`map/handler.dart:174-221`) collapses same-key writes in a
transaction. **Under pure tag-max the net effect of a same-key run is exactly
its highest-tag op, which — because the local clock is monotonic across the
transaction — is always `current`.** So `compound(accumulator, current)`
returns **`current` unchanged** for same-key ops (carrying `current`'s own
embedded tag), and `null` for different keys (as today). The entire
kind-folding cascade (`map/handler.dart:184-220`) is **obsolete** under the
principle and is removed.

This closes two holes at once:
- **B1 (fresh flush-time tag).** The old cascade rebuilt the compacted op via
  the tag-assigning `fromHandler`, minting a fresh tag `h3 > h2` that the warm
  cache (converged to `h2`) never saw — snapshot baked `h2`, history had `h3` →
  divergence. Returning `current` means the tag the incremental cache converged
  to == the tag that enters history == the tag baked into a snapshot.
- **The delete+update fold.** The old branch folded `delete + update → delete`
  (`map/handler.dart:211-213`), valid only under the abandoned "update is a
  no-op on an absent key" rule. Under the new principle `update` is an
  unconditional tagged write that resurrects a dominated tombstone, so
  incremental apply of `delete@h1; update@h2` yields `{k:v}` while the old fold
  produced a `DELETE` → cold replay `{}` → divergence. Returning `current`
  (the `update`) makes all paths agree on `{k:v}`.

A transaction-scoped `delete`-then-`update` (and `insert; delete; update`)
convergence test guards this.

### Faithful snapshot (resolves Opus S3)
`getSnapshotState` encodes `{key, value, tag, deleted}` per entry (tombstones
included). To defeat the warm-cache/compound interaction defensively, it
serializes from the **faithful `_MapEntry` state** (the cache is now faithful
because of the compound fix, but computing from `_computeState()` when cold is
already the path). `_initialState` decodes back into `_MapEntry`s.

**Format discriminator (S3 — corrected):** legacy plain-map snapshots begin with
a UVarint entry count (`map/handler.dart:262`). A single reserved marker byte
does **not** work: every byte value is a legal UVarint lead byte — e.g. `0xFF`
is the lead byte of the varint for count 255 (`0xFF 0x01`), 383, 511, … — so a
legacy 255-key snapshot would be misdetected. The one lead byte a **non-empty**
legacy count can never produce is `0x00`: `UVarint.write(N)` yields a first byte
of `0x00` only for `N == 0` (the empty map), which is then the **entire** blob
(exactly one byte, no entries follow). So:

- **New format** = `0x00` (marker) + one **version byte** + payload
  (`{key,value,tag,deleted}` entries). Length is always ≥ 2.
- **Decode rule:** an empty blob, or the exact 1-byte blob `[0x00]`, is a legacy
  empty map. A blob whose first byte is `0x00` **and** length ≥ 2 is new format
  (read the version byte, then entries). Any other first byte is a legacy
  non-empty count; its entries get the **floor tag** (`isFloor:true`).

(The OR-map snapshot uses the same `0x00`+version discriminator.)

### Floor tag (pinned — resolves Opus S2)
Legacy-decoded entries (from a legacy snapshot or a tagless op) are marked
`isFloor:true`. `_tagDominates` treats a floor entry as **strictly losing to any
non-floor tag, including on ties** — so a legacy-baked value can never beat a
real op. The concrete stored tag is
`ORHandlerTag(HybridLogicalClock.initialize(), PeerId.parse('00000000-0000-4000-8000-000000000000'))`
— a **reserved, serializable** UUID-shaped peer (valid v4 format, all-zero
node), not `PeerId.empty()`. **`PeerId.empty()` must not be used**: its
`toUint8List()` throws (`FormatException`, since the empty id has no 16 bytes),
which would crash any snapshot that bakes a floor entry (empirically confirmed by
the plan's Sonnet review). The reserved all-zero UUID serializes cleanly through
`to/fromUint8List` and its string sorts before every generated peer. Arbitration
relies on the explicit `isFloor` flag, **not** the tag value alone, so a real op
always wins even against a real op injected at `physicalTime:0`. The floor
detector is `tag.peerId == <reserved floor peer>`.

**Known limitation — floor-vs-floor (documented, not fixed).** Two *floor*
entries (both `(0,0)`+empty, both `isFloor`) tie under `_tagDominates`, so the
incoming one always loses and the winner is decided by bake/seed order. That
order can differ between a snapshot-collapsed path and a full replay, so
**concurrent same-key edits carried only by pre-fork (tagless) legacy data can
diverge across a snapshot boundary.** This is inherent — order-independent
arbitration is impossible without a real tag — and it is *not* the "later tail
overwrites seed" behavior upstream had (which was itself order-dependent and
non-convergent). Scope: only pre-fork legacy map data with genuine concurrent
same-key writes; this is our fork and no such tagged-vs-tagless legacy snapshots
exist in the wild, so the practical exposure is nil. Treated like the
tombstone-growth cost below: acknowledged, not addressed.

**`isFloor` is not persisted.** The snapshot serializes only
`{key,value,tag,deleted}`, so a floor entry re-snapshots as a non-floor
`(0,0)`+empty entry. This is behaviorally equivalent for all real ops (which
always exceed `(0,0)`+empty), so a snapshot-of-a-snapshot is safe; the only
effect is that the floor-vs-floor tie above is decided by the re-baked entry's
position, consistent with the limitation already documented.

## OR-map: fold tagged snapshot-only entries into `_live`/`_all`

The live-entry tag arbitration already present is correct; the fix is confined
to the snapshot boundary — but must be reconciled with `remove()`.

### Tagged snapshot-only entries become ordinary entries (resolves Opus S1)
`getSnapshotState` serializes `{key, value, tag}` per live key (the winning
`ORHandlerTag`). On load, `_computeState` seeds each as a **real `ORMapEntry`
into both `_all` and `_live`** — **not** into the separate `_snapshotOnly` map.
Then:
- Tag-max arbitration in `_state` treats it identically to any live entry (no
  special-casing; a put displaces it only if the put's tag dominates).
- `remove()` → `_allTagsForKey(key)` reads `_all` (`or_map/handler.dart:297`),
  now including the seeded tag, so `remove('k')` tombstones it and the key
  correctly disappears. (This is the S1 fix: the earlier draft only made the tag
  *visible* to `_all`, but the tombstone path removes from `_live`, and a
  `_snapshotOnly` entry was never in `_live` — so remove silently failed.
  Seeding into `_live` closes it, through one code path with no double-handling.)

`_snapshotOnly` is retained **only** for **legacy tagless** snapshot entries,
which keep today's behavior: overridable by any put, removed via the
`removeAll` shortcut (`or_map/handler.dart:238-240`). Tagged entries never enter
`_snapshotOnly`, so the two paths do not interact.

### Remove-vs-concurrent-put across a snapshot (addresses Opus S4)
OR-map is **observed-remove**: `remove()` tombstones only the tags it has
observed. A **concurrent** put (tag unseen by the remove) is therefore *not*
tombstoned and legitimately remains present — in **both** snapshot+tail and full
replay — so the two converge. This is correct add-wins-on-concurrent OR
semantics, not a divergence. We therefore **do not** bake tombstone tag-sets
into the OR-map snapshot (avoiding unbounded snapshot growth). A convergence
test (below) pins this; if it fails during implementation, revisit.

## What is explicitly out of scope

- **C3 (`ImportResult`)** — separate, later spec.
- Changing the `Operation` base class or any operation subclass other than
  `map/operation.dart`.
- Changing `operations()` or the base `Handler`.
- The Fugue handlers (C1, already landed).
- Any perf work.

## Testing strategy

Standing constraint: lots of tests, since this is our fork.

- **Acceptance (must go green):** the three existing cases in
  `test/map_fd_convergence_test.dart`.
- **New — plain map (the cases the review exposed):**
  1. **Warm-cache single write then snapshot then earlier tail op** — read
     `mapA.value` before the final `set` (warm the cache), snapshot, deliver a
     causally-earlier tail op; assert snapshot+tail == full replay.
  2. **Warm-cache multi-write SAME-KEY transaction then snapshot** — read
     `value`, run `runInTransaction(() { set(k,v1); set(k,v2); })` (triggers
     `compound()`), snapshot, deliver a tail op with a tag between the folded
     op tags; assert snapshot+tail == full replay. (Guards B1.)
  2b. **Transaction-scoped `delete`-then-`update` (and `insert; delete;
     update`)** — the transaction's net value must equal full replay of the same
     ops delivered separately, and must survive a snapshot round-trip. (Guards
     the delete+update compound fold: `compound` returning `current` must yield
     the `update`'s resurrected value, not a delete.)
  3. **Bare `update` on absent key, snapshot, then late lower-tag insert** —
     assert snapshot+tail == full replay (guards B2); and assert
     `update` on an absent key creates the entry (pins the new semantic).
  4. Per-key-tag snapshot round-trip; tombstone survives round-trip; a
     concurrent lower-tag insert does not resurrect it.
  5. Update-over-tombstone: dominating update resurrects; dominated update does
     not; both equal full replay.
  6. Legacy value-only snapshot (no `0xFF` marker) decodes to floor entries and
     still converges; a real op always beats a floor entry, including on tie.
  7. Legacy tagless op decode assigns floor tag and still converges.
- **New — OR-map:**
  1. Snapshot-only entry retains winning tag across round-trip; lower-tag tail
     put does not displace a higher-tag baked value.
  2. **`remove()` after loading a tagged snapshot-only entry deletes the key**
     (guards S1).
  3. **Remove-vs-concurrent-put across a snapshot converges** (pins S4).
  4. Legacy tagless snapshot-only entry still overridable and removable.
- **Non-regression:** full `dart test`; `dart analyze lib test` clean; sibling
  packages (`crdt_socket_*`, examples) analyze clean.
- **Determinism:** re-run the map F-D file 15× to confirm no flakes.

## Mergeability

B′ touches only: `map/operation.dart` (embedded tag), `map/handler.dart`
(tagged state + commutative apply + faithful snapshot + compound tag threading),
`or_map/handler.dart` (tagged snapshot-only folded into `_live`/`_all`), and the
map/or-map snapshot formats. It changes **zero** shared types (`Operation`,
`Handler`, `operations()`) and **zero** unrelated handlers. Strictly smaller
upstream-divergence surface than Approach A (six operation files) or the earlier
Approach B (a new base `Handler` method).

## Risks / known costs

- **Map op wire-format change.** Reuses OR-map's tag codec; legacy ops decode to
  floor tag (N1). Fork-local; documented in the plan.
- **Snapshot format change (both handlers).** `0xFF`-prefixed for the plain map;
  legacy → floor. Old snapshots still load.
- **`update` semantic change.** `update` on an absent key now creates the entry.
  Deliberate and necessary for snapshot-collapsible convergence; documented and
  tested. No existing test relies on the old no-op.
- **Tombstone / snapshot growth (Opus N2).** First-class tombstones are retained
  and serialized; delete-heavy maps grow and snapshots don't shrink. Inherent to
  convergence (a concurrent lower-tag write must lose to a delete) — the same
  cost OR-map already pays for tombstoned tags. No safe GC without a stability
  frontier; called out as a known limitation, not addressed here.
- **OR-map `_live`/`_all` seeding.** Folding snapshot-only into the normal
  representation must not regress live-only behavior; covered by full-suite
  non-regression plus the new OR-map tests.
