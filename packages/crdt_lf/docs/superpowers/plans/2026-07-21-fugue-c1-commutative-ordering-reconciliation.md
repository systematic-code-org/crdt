# C1: Commutative Fugue Ordering + Faithful Snapshot — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Re-apply the fork's dropped non-interleaving Fugue guarantee (commit `f26ddc4`) on top of upstream's `O(√n)` `SqrtDecomposition`-indexed tree, turning the ~286 C1-class red reference-oracle tests green without breaking the √n index or the flat per-op cost.

**Architecture:** Two halves. **Half 1** (`lib/src/algorithm/fugue/tree.dart`): sender-only sorted sibling ordering + ancestry-based insert + leftmost-descendant `findNextNode`, plus the *crux* — teaching upstream's √n index (`_indexPredecessorFor`) to compute the correct in-order predecessor under sorted (non-append) insertion. **Half 2** (text handler only): a faithful snapshot that serializes the whole tree via `FugueTree.toJson`, restores via `FugueTree.fromJson`, and seeds the counter from all node ids (tombstones included).

**Tech Stack:** Dart, `dart test`, `dart analyze`, melos monorepo. CRDT: Fugue (arXiv:2305.00583).

## Global Constraints

- **No correctness reconciliation beyond C1.** Do not touch C2 (map/OR-map HLC guard), C3 (`ImportResult`), `CRDTFugueMovableListHandler` materialization, or faithful list-handler snapshot. Those are separate, deferred.
- **Preserve the √n index and flat per-op cost.** Every Half 1 change must keep `_index` consistent with the tree in `O(√n)`/op. Rebuilding the index per op (`O(n)`) is forbidden.
- **Half 2 is text-scoped.** Only `lib/src/handler/fugue_text/handler.dart` (plus one additive getter on `FugueState`) changes for the snapshot. The shared base `fugue_sequence_handler.dart`'s snapshot logic (byte format, used by the list handler) is left intact.
- **Sender-only sibling ordering.** Same-side siblings order by element-id `replicaID` only — never `(replicaID, counter)`. Two same-side siblings never share a sender, so this is total and apply-order independent; adding counter re-breaks non-interleaving.
- **The reference oracle is authoritative.** `test/reference_*` + `test/tier2_convergence_test.dart` + `test/pathb_commutativity_test.dart` define correct behavior. Do not edit them to make them pass.
- Run all test/analyze commands from `packages/crdt_lf/`.

---

### Task 1: Add `allNodeIds` accessor to `FugueTree`

Tiny additive change (Half 1, edit 1). Unblocks Half 2's counter seed. Independently testable.

**Files:**
- Modify: `lib/src/algorithm/fugue/tree.dart` (add getter near `nodes()`/`values()`, ~line 83)
- Test: `test/algorithm/fugue/all_node_ids_test.dart` (create)

**Interfaces:**
- Produces: `Iterable<FugueElementID> get allNodeIds` on `FugueTree<T>` — every node id in `_nodes`, tombstones included, including the null root id.

- [ ] **Step 1: Write the failing test**

Create `test/algorithm/fugue/all_node_ids_test.dart`:

```dart
import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  group('FugueTree.allNodeIds', () {
    test('includes tombstoned nodes after deletion', () {
      final tree = FugueTree<String>.empty();
      final pa = PeerId.parse('00000000-0000-4000-8000-000000000001');
      final a = FugueElementID(pa, 0);
      final b = FugueElementID(pa, 1);
      tree.insert(
        newID: a,
        value: 'a',
        leftOrigin: FugueElementID.nullID(),
        rightOrigin: FugueElementID.nullID(),
      );
      tree.insert(
        newID: b,
        value: 'b',
        leftOrigin: a,
        rightOrigin: FugueElementID.nullID(),
      );
      tree.delete(a);

      final ids = tree.allNodeIds.toSet();
      // Both the live (b) and the tombstoned (a) node ids are present.
      expect(ids.contains(a), isTrue, reason: 'tombstone retained');
      expect(ids.contains(b), isTrue);
      // Live-only projection has dropped the tombstone.
      expect(tree.values(), equals(['b']));
    });
  });
}
```

`FugueTree`, `FugueElementID`, and `PeerId` are all exported from `package:crdt_lf/crdt_lf.dart` (verified during planning). `FugueElementID(PeerId, int)` is the positional constructor; `replicaID` is a `PeerId` (`Comparable`), built with `PeerId.parse(uuid)`. **`PeerId.parse` enforces the RFC-4122 v4 format** (version nibble `4`, variant nibble `[89ab]`) — use only valid v4 UUIDs like `00000000-0000-4000-8000-00000000000N`, never arbitrary hex, or `parse` throws.

- [ ] **Step 2: Run it to verify it fails**

Run: `dart test test/algorithm/fugue/all_node_ids_test.dart`
Expected: FAIL — `allNodeIds` is not defined on `FugueTree`.

- [ ] **Step 3: Add the getter**

In `lib/src/algorithm/fugue/tree.dart`, immediately after the `nodes()` method (~line 83), add:

```dart
  /// All node IDs in the tree, including deleted (tombstoned) nodes and the
  /// null root id. Used to seed the per-peer element counter from the full
  /// history so a pruned tombstone's id is never re-minted.
  Iterable<FugueElementID> get allNodeIds => _nodes.keys;
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `dart test test/algorithm/fugue/all_node_ids_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/src/algorithm/fugue/tree.dart test/algorithm/fugue/all_node_ids_test.dart
git commit -m "feat(fugue): add FugueTree.allNodeIds (tombstone-inclusive id set)"
```

---

### Task 2: Half 1 — commutative sibling ordering + √n index reconciliation

The core correctness task. Ports the fork's tree navigation (edits 2–5) and reconciles the √n index to sorted insertion via Approach A (position-aware predecessor, including the `i == 0` left-side split that the Opus review found upstream gets wrong). Writes a new invariant test that pins the exact index/tree-divergence failure mode, then flips the C1 reference tests that don't depend on snapshots.

**Files:**
- Modify: `lib/src/algorithm/fugue/tree.dart` — `insert` (~194), `findNextNode` step 1 (~461), `_addNodeToTree` (~296), `_indexInsert` (~324), `_indexPredecessorFor` (~344); add helpers `_insertSiblingInOrder`, `_leftmostDescendant`, `_isDescendant`.
- Test: `test/algorithm/fugue/index_consistency_test.dart` (create)
- Modify (required): `test/handler/fugue_text/handler_test.dart` — relax a stale contiguity assertion the fork also relaxed (Step 6b below). Not a regression: diff-reuse contiguity was never a Fugue guarantee.
- Green target (existing, currently red): `test/reference_conformance_test.dart`, `test/reference_differential_test.dart`, `test/pathb_commutativity_test.dart`.

**Interfaces:**
- Consumes: `_index` (`SqrtDecomposition<FugueElementID>`) with `insertAfter`, `insertAtFront`, `predecessorOf`, `contains`, `setLive`; `_inOrderLastOfSubtree` (exists, ~378).
- Produces (private): `static int _insertSiblingInOrder(List<FugueElementID>, FugueElementID)` returns the sorted insertion index; `FugueElementID _leftmostDescendant(FugueElementID)`; `bool _isDescendant(FugueElementID descendant, FugueElementID ancestor)`. Changed signatures: `_indexInsert(FugueNode<T> node, int siblingIndex)`, `_indexPredecessorFor(FugueNode<T> node, int siblingIndex)`.

- [ ] **Step 1: Write the index-consistency invariant test**

Create `test/algorithm/fugue/index_consistency_test.dart`. It asserts the √n index's live-ordered sequence equals a fresh in-order tree walk, after operation sequences — and *must* include the Finding-1 case: concurrent same-origin inserts on a non-root parent whose later-arriving sibling sorts to the front of an existing left-children list, in multiple arrival orders.

```dart
import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

// Live ids in index order, via the positional index only.
List<FugueElementID> indexLiveOrder(FugueTree<String> tree) {
  final out = <FugueElementID>[];
  var i = 0;
  while (true) {
    final id = tree.findNodeAtPosition(i);
    if (id.isNull) break;
    out.add(id);
    i += 1;
  }
  return out;
}

// Live ids in true in-order, via the value-node walk (independent of index).
List<FugueElementID> treeLiveOrder(FugueTree<String> tree) =>
    tree.nodes().map((n) => n.id).toList();

// Valid v4 UUIDs chosen so lexicographic PeerId order is p1 < p2 < p3.
final p1 = PeerId.parse('00000000-0000-4000-8000-000000000001');
final p2 = PeerId.parse('00000000-0000-4000-8000-000000000002');
final p3 = PeerId.parse('00000000-0000-4000-8000-000000000003');

void main() {
  group('√n index stays consistent with the tree under sorted insertion', () {
    test('two concurrent front-left inserts on a non-root parent, both orders',
        () {
      // Build in each arrival order; the sorted tree must be identical and the
      // index must match the tree walk in BOTH. p1 ('a') < p2 ('b') < p3 ('r').
      for (final aFirst in [true, false]) {
        final tree = FugueTree<String>.empty();
        // Root anchor 'r' (sender p3) so the concurrent inserts land on a
        // non-root parent.
        final r = FugueElementID(p3, 0);
        tree.insert(
          newID: r,
          value: 'r',
          leftOrigin: FugueElementID.nullID(),
          rightOrigin: FugueElementID.nullID(),
        );
        // Two left children of r from senders p1 ('a') < p2 ('b'): front
        // insertion — whichever sorts smaller must end up first regardless of
        // arrival order.
        final la = FugueElementID(p1, 0);
        final lb = FugueElementID(p2, 0);
        final first = aFirst ? lb : la; // deliberately arrive "wrong" first
        final second = aFirst ? la : lb;
        tree.insert(
          newID: first,
          value: first == la ? 'a' : 'b',
          leftOrigin: FugueElementID.nullID(),
          rightOrigin: r,
        );
        tree.insert(
          newID: second,
          value: second == la ? 'a' : 'b',
          leftOrigin: FugueElementID.nullID(),
          rightOrigin: r,
        );
        expect(
          indexLiveOrder(tree),
          equals(treeLiveOrder(tree)),
          reason: 'aFirst=$aFirst: index diverged from tree',
        );
        // Sender-sorted: 'a' before 'b' before 'r'.
        expect(tree.values(), equals(['a', 'b', 'r']));
      }
    });

    test('deterministic mixed insert/delete script keeps index == tree walk',
        () {
      final tree = FugueTree<String>.empty();
      // Anchor x (p2), then right children from p3/p1 and left children from
      // p3/p1 — exercising front vs append on both sides — plus a delete.
      final x = FugueElementID(p2, 0);
      tree.insert(
        newID: x,
        value: 'x',
        leftOrigin: FugueElementID.nullID(),
        rightOrigin: FugueElementID.nullID(),
      );
      final r3 = FugueElementID(p3, 0);
      tree.insert(newID: r3, value: '3', leftOrigin: x, rightOrigin: FugueElementID.nullID());
      final r1 = FugueElementID(p1, 0);
      tree.insert(newID: r1, value: '1', leftOrigin: x, rightOrigin: FugueElementID.nullID());
      final l3 = FugueElementID(p3, 1);
      tree.insert(newID: l3, value: 'L3', leftOrigin: FugueElementID.nullID(), rightOrigin: x);
      final l1 = FugueElementID(p1, 1);
      tree.insert(newID: l1, value: 'L1', leftOrigin: FugueElementID.nullID(), rightOrigin: x);
      tree.delete(r3);

      expect(indexLiveOrder(tree), equals(treeLiveOrder(tree)));
      // Cross-check liveIndexOf against the walk.
      final walk = treeLiveOrder(tree);
      for (var i = 0; i < walk.length; i++) {
        expect(tree.liveIndexOf(walk[i]), equals(i),
            reason: 'liveIndexOf mismatch at $i');
      }
    });
  });
}
```

- [ ] **Step 2: Run the invariant test on unmodified upstream to confirm it is meaningful**

Run: `dart test test/algorithm/fugue/index_consistency_test.dart`
Expected: the *front-left* test FAILS the `['a','b','r']` ordering assertion, because upstream orders siblings by append (arrival), not sender — confirming the test is meaningful. The index-vs-walk assertion passes on upstream (append order is self-consistent). Record which assertions fail; they must all pass after Step 6.

> If the ordering assertion unexpectedly passes on unmodified upstream, the chosen arrival order happened not to reorder — swap the `aFirst` arrival so the larger-sender node is inserted first, guaranteeing a red ordering assertion before proceeding.

- [ ] **Step 3: Confirm the C1 reference tests are red**

Run: `dart test test/reference_conformance_test.dart test/pathb_commutativity_test.dart`
Expected: FAIL (the C1 gap). Note the failing counts to compare after Step 6.

- [ ] **Step 4: Port the tree-navigation helpers and the ancestry-based `insert`**

In `lib/src/algorithm/fugue/tree.dart`, replace the body of `insert` (the branch selection, ~lines 200–258) so the first branch is ancestry-based and the root fallbacks are preserved:

```dart
    // Determine if the new node should be a left or right child.
    //
    // Fugue insert rule (arXiv:2305.00583; reference `fugue-simple`): the new
    // node sits between [leftOrigin] and its in-order successor [rightOrigin].
    // If [rightOrigin] is a *descendant* of [leftOrigin] (an immutable,
    // apply-order-independent property), the new node becomes a LEFT child of
    // [rightOrigin]; otherwise a RIGHT child of [leftOrigin].
    FugueNode<T> newNode;

    final leftExists = !leftOrigin.isNull && _nodes.containsKey(leftOrigin);
    final rightExists = !rightOrigin.isNull && _nodes.containsKey(rightOrigin);

    if (leftExists && rightExists && _isDescendant(rightOrigin, leftOrigin)) {
      newNode = FugueNode<T>(
        id: newID,
        value: value,
        parentID: rightOrigin,
        side: FugueSide.left,
      );
    } else if (leftExists) {
      newNode = FugueNode<T>(
        id: newID,
        value: value,
        parentID: leftOrigin,
        side: FugueSide.right,
      );
    } else if (rightExists) {
      newNode = FugueNode<T>(
        id: newID,
        value: value,
        parentID: rightOrigin,
        side: FugueSide.left,
      );
    } else if (leftOrigin.isNull) {
      newNode = FugueNode<T>(
        id: newID,
        value: value,
        parentID: _rootID,
        side: FugueSide.right,
      );
    } else {
      newNode = FugueNode<T>(
        id: newID,
        value: value,
        parentID: _rootID,
        side: FugueSide.left,
      );
    }

    _addNodeToTree(newNode);
```

Then add the three helpers (place after `_inOrderLastOfSubtree`, ~line 384):

```dart
  /// The leftmost descendant of [id]: follow the first left child repeatedly
  /// until a node with no left children. The in-order-first node of [id]'s
  /// subtree.
  FugueElementID _leftmostDescendant(FugueElementID id) {
    var current = id;
    while (true) {
      final triple = _nodes[current];
      if (triple == null || triple.leftChildren.isEmpty) {
        return current;
      }
      current = triple.leftChildren.first;
    }
  }

  /// Whether [ancestor] is a strict ancestor of [descendant]. Walks immutable
  /// parent pointers, so the result is apply-order independent.
  bool _isDescendant(FugueElementID descendant, FugueElementID ancestor) {
    var current = descendant;
    while (_nodes.containsKey(current)) {
      final parent = _nodes[current]!.node.parentID;
      if (parent.isNull) {
        return false;
      }
      if (parent == ancestor) {
        return true;
      }
      current = parent;
    }
    return false;
  }
```

And change `findNextNode` step 1 (~line 461) from returning the first right child directly to its leftmost descendant:

```dart
    // 1. If it has right children, the in-order successor is the LEFTMOST
    //    descendant of the first right child (traversal visits a node's left
    //    subtree before the node itself).
    if (nodeTriple.rightChildren.isNotEmpty) {
      return _leftmostDescendant(nodeTriple.rightChildren.first);
    }
```

(Leave `findNextNode` step 2 — the climb, with the `_index.last()` fast path — unchanged; it is byte-identical to the fork's known-good version.)

- [ ] **Step 5: Sorted sibling insertion + Approach A index reconciliation (the crux)**

Replace `_addNodeToTree`'s sibling-append + `_indexInsert(node)` tail (~lines 313–320) with sorted insertion that captures the position and threads it to the index:

```dart
    // Insert into the parent's children list in deterministic sender order,
    // capturing the sorted position so the √n index can find the true in-order
    // predecessor (sorted insertion breaks the old append-order assumption).
    final siblings = node.side == FugueSide.left
        ? _nodes[parentID]!.leftChildren
        : _nodes[parentID]!.rightChildren;
    final siblingIndex = _insertSiblingInOrder(siblings, node.id);

    _indexInsert(node, siblingIndex);
```

Add `_insertSiblingInOrder` (near the helpers):

```dart
  /// Inserts [id] into [siblings] keeping ascending `replicaID` order (the
  /// Fugue same-side sibling rule — sender only, never counter). Returns the
  /// index [id] was inserted at.
  static int _insertSiblingInOrder(
    List<FugueElementID> siblings,
    FugueElementID id,
  ) {
    var i = 0;
    while (i < siblings.length &&
        siblings[i].replicaID.compareTo(id.replicaID) < 0) {
      i += 1;
    }
    siblings.insert(i, id);
    return i;
  }
```

Change `_indexInsert` to take the sibling index and pass it through:

```dart
  /// Keeps [_index] in sync after [node] has been linked into the tree at
  /// sorted position [siblingIndex] among its same-side siblings.
  void _indexInsert(FugueNode<T> node, int siblingIndex) {
    final isLive = node.value != null;

    if (_index.contains(node.id)) {
      _index.setLive(node.id, live: isLive);
      return;
    }

    final predecessor = _indexPredecessorFor(node, siblingIndex);
    if (predecessor == null) {
      _index.insertAtFront(node.id, live: isLive);
    } else {
      _index.insertAfter(predecessor, node.id, live: isLive);
    }
  }
```

Replace `_indexPredecessorFor` (~lines 344–374) with the position-aware version, including the `i == 0` left-side split:

```dart
  /// The in-order predecessor of [node], just inserted at sorted position
  /// [siblingIndex] among its same-side siblings — or `null` when [node] sorts
  /// at the very front of the sequence.
  FugueElementID? _indexPredecessorFor(FugueNode<T> node, int siblingIndex) {
    final parentID = node.parentID;
    final parentTriple = _nodes[parentID]!;
    final siblings = node.side == FugueSide.left
        ? parentTriple.leftChildren
        : parentTriple.rightChildren;

    // A preceding sibling exists (sorted position > 0): predecessor is the
    // in-order-last node of that sibling's subtree.
    if (siblingIndex > 0) {
      return _inOrderLastOfSubtree(siblings[siblingIndex - 1]);
    }

    // siblingIndex == 0: [node] sorts to the front of its side.
    if (node.side == FugueSide.right) {
      if (parentID == _rootID) {
        // Root emits no value: predecessor is the in-order-last of the root's
        // left subtree, or the front if there is none.
        final left = parentTriple.leftChildren;
        return left.isEmpty ? null : _inOrderLastOfSubtree(left.last);
      }
      // A node immediately precedes its first right child.
      return parentID;
    }

    // Front-left insertion.
    if (siblings.length > 1) {
      // Other left children already exist: [node] sorts immediately before the
      // old first child's subtree, i.e. before that subtree's in-order-first
      // node. (Upstream's predecessorOf(parentID) is wrong here — it points at
      // the in-order-last of the existing left subtree.)
      return _index.predecessorOf(_leftmostDescendant(siblings[1]));
    }
    // Sole left child: it sorts immediately before its parent.
    if (parentID == _rootID) {
      return null;
    }
    return _index.predecessorOf(parentID);
  }
```

- [ ] **Step 6: Run the invariant + reference tests to verify green**

Run: `dart test test/algorithm/fugue/index_consistency_test.dart test/reference_conformance_test.dart test/pathb_commutativity_test.dart`
Expected: PASS — invariant test all green (index == tree walk, sender order `['a','b','r']`), conformance and pathb green.

Run the differential suite (larger, may be slow):
Run: `dart test test/reference_differential_test.dart`
Expected: PASS for all 300 seeds. If a small number fail, capture the seed and the expected-vs-actual string; a failure here most likely indicates a residual `_indexPredecessorFor` case or a `findNextNode` climb mismatch — debug against the specific seed, do not edit the oracle.

- [ ] **Step 6b: Relax the stale diff-contiguity assertion in `handler_test.dart` (required)**

The commutative fix makes sibling order deterministic, which exposes a test in `test/handler/fugue_text/handler_test.dart` ("complex scenario with 3 peers using concurrent change operations") that asserted concurrent `change()` edits stay *contiguous substrings*. That was never a Fugue guarantee — `change()` uses Myers diff, whose concurrent edits reuse shared characters and may interleave while still converging; the old assertion passed only incidentally under the pre-fix application-order ruling. The fork relaxed it in `f26ddc4` to assert per-character survival. Convergence itself is still asserted (the `expect(text1.value, equals(text2.value))` lines just above). Replace lines ~614–618:

```dart
        // All modifications should be present
        final finalValue = text1.value;
        expect(finalValue, contains('Greetings'));
        expect(finalValue, contains('Wow!'));
        expect(finalValue, contains('Completely New Text'));
```

with:

```dart
        // Fugue guarantees convergence (asserted above), NOT that a diff-based
        // change() replacement stays contiguous: concurrent Myers-diff edits
        // reuse shared characters, so their fragments may interleave while
        // still converging. Assert every edit's distinctive characters survive
        // the merge, rather than requiring the phrases to remain contiguous
        // substrings (which the old assertion did — passing only incidentally
        // under the pre-fix application-order ruling).
        final finalValue = text1.value;
        for (final ch in ['G', 'r', 'e', 't', 'i', 'n', 'g', 's', 'W', 'o',
            'w', '!', 'C', 'p', 'l', 'y', 'x']) {
          expect(finalValue, contains(ch),
              reason: 'edit character "$ch" survived the merge');
        }
```

- [ ] **Step 7: Guard against the index-corruption regression directly**

Run the full fugue tree + handler unit tests to confirm no navigation regression:
Run: `dart test test/algorithm/fugue/ test/handler/fugue_text/`
Expected: PASS, including the 3-peer concurrent-`change()` test now that Step 6b relaxed its stale assertion. (tier2 snapshot tests remain red until Task 3 — note them, they are expected.) If any *other* handler test fails, that is a real regression — investigate.

- [ ] **Step 8: Commit**

```bash
git add lib/src/algorithm/fugue/tree.dart test/algorithm/fugue/index_consistency_test.dart test/handler/fugue_text/handler_test.dart
git commit -m "feat(fugue): commutative sender-only sibling ordering + reconcile sqrt index

Ports the fork's non-interleaving tree navigation (ancestry-based insert,
leftmost-descendant findNextNode, sender-sorted siblings) onto upstream's
sqrt-indexed tree. The crux: _indexPredecessorFor now uses the sorted
insertion index (siblings[i-1]) instead of the append-order siblings[len-2],
with a corrected i==0 front-left-insertion branch, so the O(sqrt n) index
stays consistent under non-append insertion. New index_consistency_test pins
the index==tree-walk invariant, including the front-left divergence case."
```

---

### Task 3: Half 2 — faithful snapshot (text handler only)

Serialize/restore the whole tree for the text handler, closing the counter-reuse hazard. Adds one additive public getter to `FugueState`, then overrides the three snapshot hooks in `CRDTFugueTextHandler`. Flips the tier-2 snapshot tests green.

**Files:**
- Modify: `lib/src/handler/fugue/fugue_sequence_handler.dart` — add `FugueState.tree` public getter only (additive).
- Modify: `lib/src/handler/fugue_text/handler.dart` — override `getSnapshotState`, `computeState`, `knownElementIds`; add `dart:convert` import if absent.
- Green target (existing, currently red): `test/tier2_convergence_test.dart`.

**Interfaces:**
- Consumes: `FugueTree.toJson()`, `FugueTree.fromJson(Map)`, `FugueTree.allNodeIds` (Task 1), `FugueTextState(FugueTree<String>)` constructor, `applyToTree(tree, state, op)`, `operations()`, `lastSnapshot()`, `producedElementIds(op)`.
- Produces: `FugueTree<T> get tree` on `FugueState`.

- [ ] **Step 1: Confirm the tier-2 snapshot tests are red**

Run: `dart test test/tier2_convergence_test.dart`
Expected: FAIL (lossy snapshot: tombstones/topology dropped, counter reuse). Note counts.

- [ ] **Step 2: Add the additive `tree` getter to `FugueState`**

In `lib/src/handler/fugue/fugue_sequence_handler.dart`, next to the public `nodes` getter (~line 30), add:

```dart
  /// The underlying Fugue tree (source of truth). Exposed read-only so a
  /// handler in another library can serialize/restore the full topology for a
  /// faithful snapshot.
  FugueTree<T> get tree => _tree;
```

- [ ] **Step 3: Override the three snapshot hooks in the text handler**

In `lib/src/handler/fugue_text/handler.dart`, ensure `import 'dart:convert';` is present (it uses `utf8`/`jsonEncode`/`jsonDecode`). Add these overrides to `CRDTFugueTextHandler` (e.g. after `createEmptyState`):

```dart
  @override
  Uint8List getSnapshotState() {
    // Faithful snapshot: serialize the WHOLE tree (tombstones + parent/side
    // topology), not just the live nodes. T=String is JSON-safe. `utf8.encode`
    // already returns a Uint8List, so no re-wrap is needed.
    final tree = cachedOrComputedState().tree;
    return utf8.encode(jsonEncode(tree.toJson()));
  }

  @override
  FugueTextState computeState() {
    // Restore the tree faithfully from the snapshot (or empty), then replay
    // uncovered operations. FugueTree.fromJson rebuilds the sqrt index.
    final snapshot = lastSnapshot();
    final tree = snapshot == null
        ? FugueTree<String>.empty()
        : FugueTree<String>.fromJson(
            jsonDecode(utf8.decode(snapshot)) as Map<String, dynamic>,
          );
    final state = FugueTextState(tree);
    for (final operation in operations()) {
      applyToTree(tree, state, operation);
    }
    return state;
  }

  @override
  Iterable<FugueElementID> knownElementIds() sync* {
    // Seed the counter from ALL ids in the snapshot tree (tombstones included)
    // so a pruned tombstone's (peerId, counter) is never re-minted, plus every
    // id this peer produced in the uncovered history.
    final snapshot = lastSnapshot();
    if (snapshot != null) {
      final tree = FugueTree<String>.fromJson(
        jsonDecode(utf8.decode(snapshot)) as Map<String, dynamic>,
      );
      yield* tree.allNodeIds;
    }
    for (final op in operations()) {
      yield* producedElementIds(op);
    }
  }
```

> These three overrides fully replace the base's use of the byte-format `_initialState()` for the text handler, so the text snapshot is self-consistently JSON. The base's byte-format `getSnapshotState`/`computeState`/`knownElementIds`/`_initialState` remain in force for the list handler, unchanged. `nextCounter` (in `FugueCache`) filters `!id.isNull`, so yielding the null root id from `allNodeIds` is harmless.

- [ ] **Step 4: Run the tier-2 tests to verify green**

Run: `dart test test/tier2_convergence_test.dart`
Expected: PASS (faithful snapshot + counter fix).

- [ ] **Step 5: Confirm no snapshot round-trip regression**

Run: `dart test test/handler/fugue_text/snapshot_roundtrip_test.dart test/handler/fugue_text/`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lib/src/handler/fugue/fugue_sequence_handler.dart lib/src/handler/fugue_text/handler.dart
git commit -m "feat(fugue): faithful text-handler snapshot (whole-tree JSON + counter from all ids)

getSnapshotState serializes the full FugueTree (tombstones + topology) as
JSON; computeState restores via FugueTree.fromJson; knownElementIds seeds the
counter from allNodeIds so a pruned tombstone's id is never re-minted. Scoped
to the text handler (T=String is JSON-safe); the list handler keeps its
codec-based byte snapshot. Adds an additive FugueState.tree getter."
```

---

### Task 4: Full-suite verification, perf non-regression, triage update

Confirm C1 is complete: every C1-class test green, zero regressions, index/perf intact, analyze clean, sibling packages unaffected. Update the triage record and tag.

**Files:**
- Modify: `docs/superpowers/plans/2026-07-20-phase-b-triage.md` (append a C1-closed section) — or create `docs/superpowers/plans/2026-07-21-c1-results.md`.

- [ ] **Step 1: Full suite**

Run: `dart test`
Expected: The 286 C1-class failures from the Phase B triage are now green. Remaining failures should be exactly the deferred C2 (`test/map_fd_convergence_test.dart`, 3) and the excluded C3 (`test/import_result_test.dart`, not present). Any other failure is a regression — investigate before proceeding.

> Note the perf-results doc flagged pre-existing run-to-run flakiness in `reference_differential_test.dart` tied to the C1 sibling-ordering tie-break. After C1 that flakiness should be *gone* (ordering is now deterministic). If a differential seed still flakes, treat it as a real C1 defect and debug the seed — do not dismiss it as flake.

- [ ] **Step 2: Analyze clean**

Run: `dart analyze lib test`
Expected: zero `error`-level issues; pre-existing lint-only infos unchanged.

- [ ] **Step 3: Perf non-regression (index + materialization still flat)**

Run: `dart run benchmark/src/benchmarks/fugue_history_growth_benchmark.dart`
Expected: avg-insert stays flat across checkpoints (~tens of µs), consistent with `docs/superpowers/plans/2026-07-21-fugue-incremental-materialization-results.md` — sorted insertion is still `O(√n)`/op, not a regression to `O(n)`.

- [ ] **Step 4: Sibling packages still analyze**

Run: `melos exec --scope="crdt_lf_hive,crdt_socket_sync" -- dart analyze`
Expected: no new errors (C1 changed only Fugue internals + an additive getter; the public handler API is unchanged).

- [ ] **Step 5: Record the result and close the triage**

Append to `docs/superpowers/plans/2026-07-20-phase-b-triage.md` (or a new `2026-07-21-c1-results.md`): the before/after failure counts, confirmation that only C2/C3 remain deferred, the perf-flat confirmation, and a one-line note that sender-only ordering is canonical Fugue and thus upstreamable (mergeability).

- [ ] **Step 6: Commit and tag**

```bash
git add docs/superpowers/plans/
git commit -m "docs(fugue): C1 closed — commutative ordering + faithful snapshot green on upstream sqrt index"
git tag c1-commutative-ordering
```

---

## Self-Review

- **Spec coverage:** Half 1 edits 1–5 → Task 1 (`allNodeIds`) + Task 2 (edits 2–5 + Approach A predecessor incl. `i==0` left split). Half 2 (text-scoped snapshot, `FugueState.tree` getter, counter from `allNodeIds`) → Task 3. New invariant test with the mandated non-root front-left case → Task 2 Step 1. Perf/mergeability/sibling-package checks → Task 4. All spec sections mapped.
- **Type consistency:** `_insertSiblingInOrder` returns `int` and is consumed by `_addNodeToTree` → `_indexInsert(node, siblingIndex)` → `_indexPredecessorFor(node, siblingIndex)`; `allNodeIds` (Task 1) consumed by Task 3's `knownElementIds`; `FugueState.tree` (Task 3 Step 2) consumed by Task 3 Step 3's `getSnapshotState`; `FugueTextState(tree)` positional constructor and `applyToTree(tree, state, op)` signatures match the current code read during planning.
- **Placeholder scan:** none — every code step is complete. API forms used in test code (`FugueElementID(PeerId, int)`, `PeerId.parse`, `FugueTree`/`FugueElementID`/`PeerId` all exported from `crdt_lf.dart`) were verified against the codebase during planning.

## Post-review revisions (Sonnet review, 2026-07-21)

The reviewer applied Task 2's crux fix to a scratch tree and empirically confirmed all 300 differential seeds, conformance, and pathb pass, and the index invariant holds. Three findings fixed:

1. **(Blocking)** Test UUIDs were not valid RFC-4122 v4, so `PeerId.parse` would throw before any test ran. Replaced with valid v4 UUIDs (`00000000-0000-4000-8000-00000000000N`) in both new test files; added a note to Task 1.
2. **(Blocking)** The crux fix makes the 3-peer concurrent-`change()` test in `handler_test.dart` fail (~4/5 runs) because it asserted diff contiguity — never a Fugue guarantee, and relaxed by the fork in `f26ddc4`. Added Task 2 Step 6b (exact assertion relaxation), added the file to Task 2's list and commit, and corrected Step 7's expected outcome so it is not misread as a regression.
3. **(Nit)** Removed the redundant `Uint8List.fromList(...)` wrap in Task 3's `getSnapshotState` — `utf8.encode` already returns `Uint8List`.
