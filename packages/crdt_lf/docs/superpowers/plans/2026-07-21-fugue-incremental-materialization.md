# Fugue Incremental Live-List Materialization Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix the Fugue history-growth perf bug (`docs/superpowers/plans/2026-07-20-phase-b-perf-results.md`) by making `FugueState`'s cached live-node list and public value patch themselves incrementally on every local/remote operation, instead of being discarded and fully re-traversed from the tree (`O(total historical node count)`) on the next read.

**Architecture:** `FugueSequenceHandler.applyOperation` already mutates the tree via `applyToTree` on every operation and keeps the cached `FugueState` object warm (`fugue_cache.dart`'s `incrementCachedState`) — it just throws away the cached node/value *projection* afterward (`_markDirty`), forcing a full `FugueTree.nodes()` traversal on the next read. This plan extends the existing per-operation mutation path one step further: `applyToTree` reports each live-sequence change (an id that was deleted, or a contiguous run of nodes that was inserted starting at a given live index) to the `FugueState` immediately, in the same order the tree mutations happen, and `FugueState` splices its cached list in place instead of discarding it. Deletions are matched by node `.id` (never by rank arithmetic) to avoid a whole class of off-by-one drift bugs; insertions use the live rank of the just-inserted run's first node, read from the already-existing `SqrtDecomposition` index (`FugueTree.liveIndexOf`, a two-line wrapper — no new index machinery). `FugueState._value` is also changed to derive from the (now incrementally-patched) cached node list instead of independently re-walking the tree, removing a second, previously-unnoticed full-traversal path.

**Tech Stack:** Dart, Melos monorepo (`packages/crdt_lf`), `dart test`, `dart analyze`, benchmark_harness, git.

## Global Constraints

- **Wire format is frozen.** `SqrtDecomposition`, `FugueState._cachedNodes`/`_cachedValue`, and everything this plan touches are derived/never-serialized state. No task may change `toJson`/`fromJson` payload shapes.
- **No correctness/ordering changes.** This is purely a materialization/perf fix. Fugue's sibling-ordering and interleaving semantics (the deferred C1 cluster) and the map/OR-map HLC guard (C2) are untouched — do not fix, touch, or "improve" them incidentally while in this code.
- **`CRDTFugueMovableListHandler` is out of scope.** It has the same O(total-history) disease but does not extend `FugueSequenceHandler` (it mixes in `FugueCache` directly and owns its own projection), and `move` doesn't splice cleanly. Do not touch `lib/src/handler/fugue_movable_list/`.
- **Deletions are matched by node `.id`, never by index/rank arithmetic.** Rank arithmetic across a multi-item batch is where off-by-one drift hides, and drift here means silent CRDT divergence (a value that looks fine but is subtly wrong), not a crash. Every step below that touches deletion uses `List.indexWhere`/`removeWhere` on `.id`.
- **Report each live-sequence change to `FugueState` immediately after the tree mutation that produced it, in tree-mutation order — never batch changes and apply them in a separate pass afterward.** This keeps the cached list and the tree's live order in agreement at every intermediate step of a multi-item operation (e.g. a batch `update`), not just at the end, which is what makes per-item correctness provable by induction instead of requiring reasoning about reordered batches.

---

### Task 1: `FugueTree.liveIndexOf` — expose the live rank of a single node

**Files:**
- Modify: `lib/src/algorithm/fugue/tree.dart`
- Test: `test/algorithm/fugue/tree_test.dart`

**Interfaces:**
- Consumes: existing private `_index` field (`SqrtDecomposition<FugueElementID>`) and its existing `liveRankOf(T key)` method (already used internally by `liveIndexAfter`/`update`).
- Produces: `int liveIndexOf(FugueElementID nodeID)` — the live rank of `nodeID` itself (not "the position after it" like `liveIndexAfter`), or `-1` if `nodeID` is unknown to the tree. Consumed by Task 2's `FugueState.noteInserted`.

- [ ] **Step 1: Write the failing test**

Add to `test/algorithm/fugue/tree_test.dart`, inside the `group('FugueTree', () { ... })` block (after the existing `findNodeAtPosition matches the live traversal order` test, so it sits next to the index-consistency tests it depends on):

```dart
    test('liveIndexOf returns the live rank of a node, or -1 if unknown', () {
      final tree = FugueTree<dynamic>.empty();
      final peerId = PeerId.parse('4e91a152-582f-4f46-8944-c2c2e8b217ff');

      var left = FugueElementID.nullID();
      final ids = <FugueElementID>[];
      for (var i = 1; i <= 5; i++) {
        final id = FugueElementID(peerId, i);
        tree.insert(
          newID: id,
          value: 'v$i',
          leftOrigin: left,
          rightOrigin: FugueElementID.nullID(),
        );
        ids.add(id);
        left = id;
      }

      // liveIndexOf must agree with findNodeAtPosition (its inverse) for
      // every live node.
      for (var i = 0; i < ids.length; i++) {
        expect(tree.liveIndexOf(ids[i]), i);
        expect(tree.findNodeAtPosition(i), ids[i]);
      }

      // Unknown id.
      expect(tree.liveIndexOf(FugueElementID(peerId, 999)), -1);

      // A tombstoned node keeps the rank it would have if still live (the
      // count of live nodes before it), not -1 -- only an unknown id is -1.
      tree.delete(ids[2]);
      expect(tree.liveIndexOf(ids[2]), 2);

      // Ranks of the nodes after the deleted one shift down by one.
      expect(tree.liveIndexOf(ids[3]), 2);
      expect(tree.liveIndexOf(ids[4]), 3);
    });
```

- [ ] **Step 2: Run it to verify it fails**

Run: `dart test test/algorithm/fugue/tree_test.dart --plain-name "liveIndexOf"`
Expected: FAIL — `The method 'liveIndexOf' isn't defined for the type 'FugueTree<dynamic>'`.

- [ ] **Step 3: Implement `liveIndexOf`**

In `lib/src/algorithm/fugue/tree.dart`, add immediately after `liveIndexAfter` (around line 441, right before `findNextNode`):

```dart
  /// The number of live nodes strictly before [nodeID], or `-1` if [nodeID]
  /// is unknown to the tree. For a live node this is its own rank (the
  /// inverse of [findNodeAtPosition]); for a tombstone it's the rank it
  /// would have if it were still live (matching [liveIndexAfter]'s use of
  /// the same underlying query for caret-anchoring to a deleted node).
  ///
  /// Backed by [_index]: `O(√n)`.
  int liveIndexOf(FugueElementID nodeID) => _index.liveRankOf(nodeID);
```

Note: `_index.liveRankOf` does **not** special-case a tombstoned key to `-1` — it returns the count of live nodes before it regardless of the key's own liveness (only an id absent from `_blockOf` returns `-1`). This matches how the existing `FugueTree.update()`/`liveIndexAfter` already rely on the same method. This plan only ever calls `liveIndexOf` on a node immediately after inserting it (always live at that point), so the tombstone case never actually matters for Task 2 — noted here only so the doc comment doesn't misdescribe the method. No new logic is needed beyond exposing the existing method; do not reimplement any liveness/rank logic here.

- [ ] **Step 4: Run the test to verify it passes**

Run: `dart test test/algorithm/fugue/tree_test.dart --plain-name "liveIndexOf"`
Expected: PASS.

- [ ] **Step 5: Analyze clean and commit**

Run: `dart analyze lib/src/algorithm/fugue/tree.dart test/algorithm/fugue/tree_test.dart`
Expected: no issues (pre-existing lint infos elsewhere in the file are fine; just confirm no new ones on the lines you added).

```bash
git add packages/crdt_lf/lib/src/algorithm/fugue/tree.dart packages/crdt_lf/test/algorithm/fugue/tree_test.dart
git commit -m "feat(fugue): expose FugueTree.liveIndexOf

Thin wrapper over the existing SqrtDecomposition.liveRankOf, reused as-is.
No new index logic. Prerequisite for incremental live-list patching
(next commit): lets a handler that just inserted a node ask for its live
rank without a full tree traversal."
```

---

### Task 2: Incremental live-list patching in `FugueState` and both Fugue sequence handlers

**Files:**
- Modify: `lib/src/handler/fugue/fugue_sequence_handler.dart`
- Modify: `lib/src/handler/fugue_text/handler.dart`
- Modify: `lib/src/handler/fugue_list/handler.dart`

**Interfaces:**
- Consumes: `FugueTree.liveIndexOf` (Task 1).
- Produces: `FugueState.noteInserted(FugueElementID startId, List<FugueValueNode<T>> nodes)` and `FugueState.noteDeleted(FugueElementID id)` — called by subclass `applyToTree` implementations immediately after each tree mutation. Changes the abstract method signature `applyToTree(FugueTree<T> tree, Operation operation)` to `applyToTree(FugueTree<T> tree, S state, Operation operation)` (both call sites — `applyOperation` and `computeState` — updated to match). This is a single atomic task because the base class and both subclasses must change together to compile; it can't be split further without leaving a non-compiling intermediate state.

This task touches all three call sites in one pass rather than TDD red/green per line, because the existing regression net (`test/handler/incremental_oracle_test.dart`'s `CRDTFugueTextHandler`/`CRDTFugueListHandler` cases, and `test/handler/fugue_text/differential_test.dart`'s "incremental cache path == cold recompute path (30 seeds)") already encodes the invariant this change must preserve — warm (incremental) and cold (full recompute) reads must always agree. Steps 1–2 below establish that baseline is currently green *before* the change; the same commands re-run in Step 6 are the proof the refactor didn't break it. Task 3 adds one more, narrower regression test on top, targeting the specific multi-item-batch drift risk called out in the Global Constraints.

- [ ] **Step 1: Confirm the existing regression net is currently green**

Run: `dart test test/handler/incremental_oracle_test.dart test/handler/fugue_text/differential_test.dart test/handler/fugue_list/handler_test.dart`
Expected: `All tests passed!` (this is the pre-change baseline; if anything is already red, stop and investigate before proceeding — this task must not be the thing that fixes an unrelated failure).

- [ ] **Step 2: Rewrite `FugueState` in `lib/src/handler/fugue/fugue_sequence_handler.dart`**

Replace the `FugueState` class (currently lines 15–40) with:

```dart
class FugueState<T, V> {
  /// Creates a state over `tree`, projecting the public value with `project`.
  FugueState(this._tree, this._project);

  final FugueTree<T> _tree;
  final V Function(List<FugueValueNode<T>> nodes) _project;

  List<FugueValueNode<T>>? _cachedNodes;
  V? _cachedValue;

  /// The ordered value nodes, resolved lazily from the tree on the first
  /// read after construction or a cache miss, then kept in sync in place by
  /// [noteInserted]/[noteDeleted] as operations are applied — never
  /// recomputed from the tree again while the cache stays warm.
  List<FugueValueNode<T>> get _nodes => _cachedNodes ??= _tree.nodes();

  /// Public, read-only view of the current visible nodes (see [_nodes]).
  List<FugueValueNode<T>> get nodes => _nodes;

  /// The public value, resolved lazily from the already-resolved node list
  /// (not the tree directly — [_nodes] is the single source of truth for
  /// the live sequence, so there is only one full-traversal path, not two).
  V get _value => _cachedValue ??= _project(_nodes);

  /// Reports that [nodes] (a contiguous run in live order) were just
  /// inserted into the tree, with [startId] the id of the run's first node.
  ///
  /// Patches the cached list in place at that node's live rank, read fresh
  /// from the tree's index. A no-op when nothing is cached yet (the next
  /// read will resolve the whole projection cold, from the tree, which
  /// already reflects this insertion) — this only accelerates the warm
  /// path, not the first read after a full recompute.
  void noteInserted(FugueElementID startId, List<FugueValueNode<T>> nodes) {
    final cached = _cachedNodes;
    if (cached == null || nodes.isEmpty) {
      return;
    }
    final index = _tree.liveIndexOf(startId);
    if (index < 0) {
      // Defensive: shouldn't happen for a node just inserted by this same
      // operation. Fall back to a cold recompute on the next read rather
      // than risk splicing at a wrong position.
      _cachedNodes = null;
      _cachedValue = null;
      return;
    }
    cached.insertAll(index, nodes);
    _cachedValue = null;
  }

  /// Reports that the node with [id] was just deleted (tombstoned) in the
  /// tree. Removes it from the cached list by id match — never by rank
  /// arithmetic, which would be wrong the moment more than one item in a
  /// batch operation is deleted/inserted (see Global Constraints). A no-op
  /// when nothing is cached yet, same reasoning as [noteInserted].
  void noteDeleted(FugueElementID id) {
    final cached = _cachedNodes;
    if (cached == null) {
      return;
    }
    final index = cached.indexWhere((node) => node.id == id);
    if (index != -1) {
      cached.removeAt(index);
      _cachedValue = null;
    }
  }
}
```

This removes `_markDirty()` entirely (grep confirms its only caller is `applyOperation`, updated in Step 3 below; `fugue_movable_list/handler.dart` has its own separate private `_markDirty` on a different class in a different library — untouched).

- [ ] **Step 3: Update `FugueSequenceHandler.applyOperation`, `computeState`, and the `applyToTree` abstract signature**

Still in `lib/src/handler/fugue/fugue_sequence_handler.dart`:

Change the abstract method declaration (around line 81):

```dart
  /// Applies a single decoded [operation] to [tree], reporting each live-
  /// sequence change to [state] via [FugueState.noteInserted]/[noteDeleted]
  /// immediately after the tree mutation that produced it (see Global
  /// Constraints in the plan this implements: never batch changes and
  /// report them in a separate pass).
  void applyToTree(FugueTree<T> tree, S state, Operation operation);
```

Change `computeState` (around line 108-120) — only the `applyToTree` call site changes:

```dart
  @override
  S computeState() {
    final state = createEmptyState();

    // Seed from the snapshot, then replay the history.
    state._tree.iterableInsert(0, _initialState());
    for (final operation in operations()) {
      applyToTree(state._tree, state, operation);
    }

    // The projections are resolved lazily on the first read.
    return state;
  }
```

(During a full replay, `state._cachedNodes` is `null` throughout — `createEmptyState()` never populates it — so every `noteInserted`/`noteDeleted` call made during this loop is a cheap no-op guard check, same cost as before. This is intentional: Task doesn't touch the cold/full-replay path, only the warm per-operation path.)

Change `applyOperation` (around line 122-128):

```dart
  @override
  void applyOperation(S state, Operation operation) {
    applyToTree(state._tree, state, operation);
  }
```

- [ ] **Step 4: Update `CRDTFugueTextHandler` in `lib/src/handler/fugue_text/handler.dart`**

Replace `applyToTree` (currently lines 169-192):

```dart
  @override
  void applyToTree(
    FugueTree<String> tree,
    FugueTextState state,
    Operation operation,
  ) {
    if (operation is _FugueTextInsertOperation) {
      final nodes = operation.items
          .map((item) => FugueValueNode<String>(id: item.id, value: item.text))
          .toList();
      tree.iterableInsertChain(
        leftOrigin: operation.leftOrigin,
        rightOrigin: operation.rightOrigin,
        nodes: nodes,
      );
      if (nodes.isNotEmpty) {
        state.noteInserted(nodes.first.id, nodes);
      }
    } else if (operation is _FugueTextDeleteOperation) {
      for (final item in operation.items) {
        tree.delete(item.nodeID);
        state.noteDeleted(item.nodeID);
      }
    } else if (operation is _FugueTextUpdateOperation) {
      for (final item in operation.items) {
        tree.update(
          nodeID: item.nodeID,
          newID: item.newNodeID,
          newValue: item.text,
        );
        state.noteDeleted(item.nodeID);
        state.noteInserted(
          item.newNodeID,
          [FugueValueNode(id: item.newNodeID, value: item.text)],
        );
      }
    }
  }
```

(Note the per-item order inside the update branch: delete-old then insert-new, immediately, before moving to the next item — never collect ids across the loop and delete/insert them as two batched passes afterward. This is what keeps the cached list in sync with the tree's live order at every intermediate step of a multi-item update, not just at the end.)

Replace `FugueTextState` (currently lines 235-245):

```dart
/// State of the [CRDTFugueTextHandler]: the text is the concatenation of all
/// live node values.
class FugueTextState extends FugueState<String, String> {
  /// Creates a text state over [tree].
  FugueTextState(FugueTree<String> tree) : super(tree, _join);

  /// Creates an empty text state.
  factory FugueTextState.empty() {
    return FugueTextState(FugueTree<String>.empty());
  }

  static String _join(List<FugueValueNode<String>> nodes) =>
      nodes.map((n) => n.value).join();
}
```

Replace the `length` getter (currently line 164) to read the already-cached node count instead of building the joined string first:

```dart
  /// Gets the length of the text
  int get length => cachedOrComputedState().nodes.length;
```

- [ ] **Step 5: Update `CRDTFugueListHandler` in `lib/src/handler/fugue_list/handler.dart`**

Replace `applyToTree` (currently lines 125-148):

```dart
  @override
  void applyToTree(
    FugueTree<T> tree,
    FugueListState<T> state,
    Operation operation,
  ) {
    if (operation is _FugueListInsertOperation<T>) {
      final nodes = operation.items
          .map((item) => FugueValueNode<T>(id: item.id, value: item.value))
          .toList();
      tree.iterableInsertChain(
        leftOrigin: operation.leftOrigin,
        rightOrigin: operation.rightOrigin,
        nodes: nodes,
      );
      if (nodes.isNotEmpty) {
        state.noteInserted(nodes.first.id, nodes);
      }
    } else if (operation is _FugueListDeleteOperation<T>) {
      for (final item in operation.items) {
        tree.delete(item.nodeID);
        state.noteDeleted(item.nodeID);
      }
    } else if (operation is _FugueListUpdateOperation<T>) {
      for (final item in operation.items) {
        tree.update(
          nodeID: item.nodeID,
          newID: item.newNodeID,
          newValue: item.value,
        );
        state.noteDeleted(item.nodeID);
        state.noteInserted(
          item.newNodeID,
          [FugueValueNode(id: item.newNodeID, value: item.value)],
        );
      }
    }
  }
```

Replace `FugueListState` (currently lines 185-195):

```dart
/// State of the [CRDTFugueListHandler]: the list of all live node values.
class FugueListState<T> extends FugueState<T, List<T>> {
  /// Creates a list state over [tree].
  FugueListState(FugueTree<T> tree) : super(tree, _collect);

  /// Creates an empty list state.
  factory FugueListState.empty() {
    return FugueListState(FugueTree<T>.empty());
  }

  static List<T> _collect<T>(List<FugueValueNode<T>> nodes) =>
      nodes.map((n) => n.value).toList();
}
```

Replace the `length` getter (currently line 117):

```dart
  /// Gets the length of the list
  int get length => cachedOrComputedState().nodes.length;
```

- [ ] **Step 6: Analyze clean, then re-run the pre-change baseline to confirm no regression**

Run: `dart analyze lib test`
Expected: `No issues found!` (or the same pre-existing lint-only baseline from Phase B — zero new `error`-level issues; double-check with `grep "^  error"`, not just eyeballing the tail, since that exact mistake caused a missed error earlier in this project).

Run: `dart test test/handler/incremental_oracle_test.dart test/handler/fugue_text/differential_test.dart test/handler/fugue_list/handler_test.dart`
Expected: `All tests passed!` — identical outcome to Step 1's baseline. This is the proof that warm (incrementally-patched) and cold (fully-recomputed) reads still agree after the refactor.

Run the full suite to catch anything not covered by the targeted files above:
Run: `dart test 2>&1 | tail -20`
Expected: same pass/fail counts as the last full run on this branch (943 passed... — check against the current `dart test` baseline on this branch before this task; the only tests allowed to newly fail are none — this task changes internals behind an already-tested public contract, not any documented behavior).

- [ ] **Step 7: Commit**

```bash
git add packages/crdt_lf/lib/src/handler/fugue/fugue_sequence_handler.dart \
  packages/crdt_lf/lib/src/handler/fugue_text/handler.dart \
  packages/crdt_lf/lib/src/handler/fugue_list/handler.dart
git commit -m "perf(fugue): patch the cached live-list incrementally instead of full re-traversal

FugueSequenceHandler.applyOperation already mutated the tree in place on
every operation and kept the cached FugueState warm; it just discarded the
cached node/value projection afterward, forcing a full O(total historical
node count) FugueTree.nodes() traversal on the next read -- the actual
mechanism behind the Phase B history-growth finding (docs/superpowers/
plans/2026-07-20-phase-b-perf-results.md). applyToTree now reports each
live-sequence change (a deleted id, or a newly-inserted contiguous run and
its live rank from the existing SqrtDecomposition index) to FugueState
immediately after the tree mutation that produced it, and FugueState
splices its cached list in place instead. Deletions are matched by node id,
never by rank arithmetic, to avoid drift across multi-item batch
operations. FugueState._value now derives from the (patched) cached node
list instead of independently re-walking the tree, removing a second,
previously separate full-traversal path. Movable-list (which doesn't
extend FugueSequenceHandler) is untouched -- documented follow-up, not
fixed here."
```

---

### Task 3: Targeted regression test for multi-item update-batch splice ordering

**Files:**
- Create: `test/handler/fugue_text/incremental_splice_test.dart`

**Interfaces:**
- Consumes: `CRDTFugueTextHandler` public API only (`insert`, `update`, `value`, `useIncrementalCacheUpdate`, `invalidateCache`).
- Produces: nothing consumed by later tasks — this is a standalone regression anchor.

The existing `test/handler/incremental_oracle_test.dart` and `test/handler/fugue_text/differential_test.dart` already exercise mixed random insert/delete/update sequences (including multi-character `update` calls, which build multi-item update operations) and already passed in Task 2 Step 6. This task adds one more test precisely because those are randomized (a failure reads as "seed 17 diverged" with no obvious cause), while the risk this task is guarding — batched updates whose old-node positions are scattered non-adjacently — deserves one deterministic, self-explanatory test that fails with an obvious diff if the splice-ordering assumption in Task 2 is ever violated by a future edit.

- [ ] **Step 1: Write the test**

Create `test/handler/fugue_text/incremental_splice_test.dart`:

```dart
import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  group('CRDTFugueTextHandler incremental splice', () {
    test('multi-item update batch with scattered old positions stays in '
        'sync with a cold recompute', () {
      // "update" builds one operation whose items are always in ascending
      // original-index order (see CRDTFugueTextHandler.update), but the
      // positions being replaced are not adjacent to each other once other
      // untouched characters sit between them -- exactly the scenario where
      // naively batching "remove all old ids, then insert all new runs" can
      // compute insert positions against the wrong intermediate list state.
      // Ground truth: "A_B_C" -> replace 'A','B','C' (indices 0, 2, 4) with
      // 'X','Y','Z' in one call -> "X_Y_Z".
      final doc = CRDTDocument(peerId: PeerId.generate());
      final warm = CRDTFugueTextHandler(doc, 'text')
        ..useIncrementalCacheUpdate = true;

      warm.insert(0, 'A_B_C');
      expect(warm.value, 'A_B_C');

      // Single non-contiguous update: touches indices 0, 2, 4 individually
      // via three separate update() calls so each becomes its own
      // registered operation applied through the incremental path -- this
      // is the realistic shape of "the user edited three scattered spots",
      // and each call's delete-then-insert must land at the right rank
      // given the prior calls' insertions already shifted nothing (same
      // length replacement) but exercises noteDeleted/noteInserted three
      // times in a row against a warm cache.
      warm.update(0, 'X');
      warm.update(2, 'Y');
      warm.update(4, 'Z');

      expect(warm.value, 'X_Y_Z');

      // Cross-check against a cold recompute of the exact same operation
      // history, and against a fresh peer importing the same changes.
      warm.invalidateCache();
      expect(warm.value, 'X_Y_Z');

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final cold = CRDTFugueTextHandler(doc2, 'text');
      doc2.importChanges(doc.exportChanges());
      expect(cold.value, 'X_Y_Z');
    });

    test('single operation carrying a multi-item update batch (one call, '
        'multiple characters) stays in sync with a cold recompute', () {
      // A single text.update(index, text) call with text.length > 1 builds
      // ONE operation containing multiple _FugueUpdateItems whose old node
      // ids are contiguous in the pre-op list -- the common case, covered
      // here explicitly (as opposed to the scattered-across-calls case
      // above) because it's the shape the base class's per-item
      // noteDeleted/noteInserted loop processes within a single
      // applyToTree invocation.
      final doc = CRDTDocument(peerId: PeerId.generate());
      final warm = CRDTFugueTextHandler(doc, 'text')
        ..useIncrementalCacheUpdate = true;

      warm.insert(0, 'ABCDE');
      warm.update(1, 'xyz'); // replaces B, C, D in one operation

      expect(warm.value, 'AxyzE');

      warm.invalidateCache();
      expect(warm.value, 'AxyzE');

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final cold = CRDTFugueTextHandler(doc2, 'text');
      doc2.importChanges(doc.exportChanges());
      expect(cold.value, 'AxyzE');
    });
  });
}
```

- [ ] **Step 2: Run it**

Run: `dart test test/handler/fugue_text/incremental_splice_test.dart`
Expected: PASS. (If Task 2's implementation has an ordering bug, this fails with a plain string diff like `Expected: X_Y_Z / Actual: X_C_Z` or similar — much more diagnosable than a random-seed differential failure.)

- [ ] **Step 3: Analyze clean and commit**

Run: `dart analyze test/handler/fugue_text/incremental_splice_test.dart`
Expected: no issues.

```bash
git add packages/crdt_lf/test/handler/fugue_text/incremental_splice_test.dart
git commit -m "test(fugue): deterministic regression for multi-item update splice ordering

Existing randomized differential/oracle tests already cover this, but a
seed-based failure doesn't self-explain. Adds two deterministic cases:
updates scattered across separate calls, and a single operation carrying a
multi-item update batch in one call -- the two shapes the incremental
live-list patch (previous commit) has to get right."
```

---

### Task 4: Re-measure perf and write the results doc

**Files:**
- Create: `docs/superpowers/plans/2026-07-21-fugue-incremental-materialization-results.md`

**Interfaces:**
- Consumes: `benchmark/src/benchmarks/fugue_history_growth_benchmark.dart`, `benchmark/src/benchmarks/fugue_text_handler_benchmark.dart` (both already on this branch from Phase B, unmodified).
- Produces: a perf table proving (or disproving) that the history-growth benchmark now flattens, directly comparable to the Phase B numbers in `docs/superpowers/plans/2026-07-20-phase-b-perf-results.md`.

- [ ] **Step 1: Run the history-growth benchmark**

Run from `packages/crdt_lf`: `dart run benchmark/src/benchmarks/fugue_history_growth_benchmark.dart 2>&1 | tee /tmp/incremental_growth.txt`
Expected: the avg-insert column stays roughly flat across the 1000/3000/10000 checkpoints (and ideally completes the 50000 checkpoint without hitting the 6-minute budget, since each insert is no longer paying an O(total-history) cost). If it still rises, STOP — the fix did not work as designed; do not write a results doc claiming success, investigate instead (likely culprit: a code path this plan didn't account for still calling `_tree.nodes()`/`_project(_tree)` directly — grep `lib/src/handler/fugue_text` and `lib/src/handler/fugue` for any remaining direct `_tree.nodes()`/`_tree.values()` call outside `FugueState._nodes`'s own lazy-init line).

- [ ] **Step 2: Run the parity benchmark**

Run: `dart run benchmark/src/benchmarks/fugue_text_handler_benchmark.dart 2>&1 | tee /tmp/incremental_parity.txt`
Expected: still fast (this benchmark already passed on Phase B's numbers — 19.4ms/347.6ms for 100 ops — this run is a non-regression check, not expected to improve further since it was never dominated by the history-growth path).

- [ ] **Step 3: Write the results doc**

Create `docs/superpowers/plans/2026-07-21-fugue-incremental-materialization-results.md` with both benchmark outputs side by side with the Phase B baseline (`docs/superpowers/plans/2026-07-20-phase-b-perf-results.md`), and a one-line verdict: does the history-growth avg-insert column now stay flat? Use this structure:

```markdown
# Fugue incremental materialization — perf results

## History-growth benchmark

| prior ops | live length | avg insert (µs), Phase B (full traversal) | avg insert (µs), incremental patch |
|---|---|---|---|
| 1000 | 2200 | 10599.0 | <fill in> |
| 3000 | 2200 | 10660.4 | <fill in> |
| 10000 | 2200 | 19200.8 | <fill in> |
| 50000 | ABORTED at 31500 | — | <fill in — expect a real number now, not ABORTED> |

## Parity benchmark (non-regression check)

| | Phase B | incremental patch |
|---|---|---|
| incremental cache update: true, 100 ops | 19.4 ms | <fill in> |
| incremental cache update: false (cold), 100 ops | 347.6 ms | <fill in> |

## Verdict

<one sentence: flat or not, and whether this closes the Phase B STOP-and-escalate finding.>
```

Fill in the `<fill in>` placeholders with the actual numbers from Steps 1–2 — do not leave them as placeholders in the committed doc.

- [ ] **Step 4: Commit**

```bash
git add packages/crdt_lf/docs/superpowers/plans/2026-07-21-fugue-incremental-materialization-results.md
git commit -m "bench(fugue): confirm incremental live-list patch flattens history-growth

Re-measures Phase B's benchmarks after the incremental materialization fix.
Closes the Phase B STOP-and-escalate finding (2026-07-20-phase-b-perf-
results.md) if the history-growth avg-insert column is now flat."
```

---

## Self-Review

**1. Spec coverage.** The design review's recommended path (opus, this conversation): (1) `FugueTree.liveIndexOf` reusing the existing index → Task 1. (2) `FugueState._cachedNodes` as an authoritative, persistently-patched live list, `_cachedValue`/`length` derived from it lazily, cold fallback preserved → Task 2 Step 2. (3) `applyToTree` reporting a delta the base `applyOperation` splices in, deletions by id never rank arithmetic, movable-list untouched → Task 2 Steps 3-5 and the Global Constraints. All covered. The review's two flagged non-blockers: `List.unmodifiable` hardening on the public `nodes` getter — deliberately deferred (see note below); movable-list's identical disease — explicitly out of scope per Global Constraints, not silently dropped.

**2. Placeholder scan.** The only bracketed placeholders in this plan are the `<fill in>` cells in Task 4's results-doc template, which is the correct shape for a plan step whose numbers can only exist after running a benchmark — Task 4 Step 3 explicitly instructs filling them from Steps 1-2's real output before committing, not leaving them in the final artifact. No other TBD/"handle appropriately" placeholders.

**3. Type/name consistency.** `FugueState<T, V>._project` changes from `V Function(FugueTree<T> tree)` to `V Function(List<FugueValueNode<T>> nodes)` in Task 2 Step 2; both call sites that construct a `_project` function (`FugueTextState._join` in Task 2 Step 4, `FugueListState._collect` in Task 2 Step 5) are updated to the same new signature in the same task, so no intermediate task leaves a type mismatch. `applyToTree`'s signature change (`(tree, operation)` → `(tree, state, operation)`) is applied to the abstract declaration and both call sites (`applyOperation`, `computeState`) and both overrides (text, list handlers) within the single Task 2, since splitting it would leave the branch non-compiling between tasks — noted explicitly in Task 2's Interfaces section as the reason it isn't split further.

**Deliberately deferred, not forgotten:** the design review flagged that the public `nodes` getter (`CRDTFugueTextHandler.nodes`, `FugueState.nodes`) returns the raw cached list, and a caller mutating it would now corrupt state more persistently than before (previously self-healing on the next edit's full re-traversal; now it wouldn't self-heal, since the cache stays warm indefinitely). Wrapping in `List.unmodifiable` at the public boundary would fix this, but `List.unmodifiable` is an O(n) copy — doing it inside the new O(1) `length` getter (Task 2 Steps 4-5) would silently defeat that optimization, and doing it only for the separate public `nodes` getter while keeping length's access path unwrapped requires a second internal-vs-public accessor split. The review itself called this "low priority." Out of scope for this plan; worth a follow-up if a real caller is ever found mutating the returned list in place.
