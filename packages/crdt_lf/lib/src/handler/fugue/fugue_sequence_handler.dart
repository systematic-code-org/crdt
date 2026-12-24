import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:crdt_lf/src/handler/fugue/fugue_cache.dart';

/// Lazily-resolved state shared by Fugue-based ordered-sequence handlers.
///
/// Wraps a [FugueTree] (the source of truth) and memoizes the two derived
/// projections — the ordered [FugueValueNode]s and the public value — so
/// that a batch of mutations resolves them at most once, on the next read.
///
/// `T` is the element type stored in the tree, `V` is the public value type
/// (`String` for text, `List<T>` for a list). The projection from the tree to
/// the public value is provided at construction time.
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

  /// The underlying Fugue tree (source of truth). Exposed read-only so a
  /// handler in another library can serialize/restore the full topology for a
  /// faithful snapshot.
  FugueTree<T> get tree => _tree;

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
  ///
  /// For one deletion among other edits; a delete of many goes through
  /// [noteAllDeleted].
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

  /// Reports that the nodes with [ids] were just deleted in the tree.
  ///
  /// One pass over the cached list for all of them: a pass for each would
  /// take time growing with the number deleted times the length, which
  /// freezes a large delete.
  void noteAllDeleted(Iterable<FugueElementID> ids) {
    final cached = _cachedNodes;
    if (cached == null) {
      return;
    }
    final deleted = ids.toSet();
    final before = cached.length;
    cached.removeWhere((node) => deleted.contains(node.id));
    if (cached.length != before) {
      _cachedValue = null;
    }
  }
}

/// Base for Fugue-backed handlers whose state is an **ordered sequence** of
/// `T` values: a single [FugueTree] plus a pure projection to the public
/// value `V`. `CRDTFugueTextHandler` and `CRDTFugueListHandler` extend it.
///
/// It owns everything those variants have in common on top of [FugueCache]:
/// history replay, snapshot framing, the [delete] operation and the
/// tree-navigation helpers used to build inserts and updates. The counter and
/// the cache lifecycle come from [FugueCache].
///
/// Subclasses provide the element type `T`, the public value type `V` and the
/// concrete state type `S`, plus the extension points that depend on the
/// concrete operation encoding (see the methods grouped under
/// "Extension points").
///
/// ## When NOT to use this
/// This base assumes the visible order equals the live-node traversal order of
/// the tree (so `findNodeAtPosition` maps a visible index to a node). A handler
/// whose visible order is decoupled from the tree — e.g. a movable list, where
/// an element's position is the result of its latest move — must not extend it;
/// it should mix in [FugueCache] directly and own its own navigation.
///
/// ## Note on `T`
/// The Fugue tree uses a `null` value to mark a deleted element, so `T` must
/// be non-nullable: a stored `null` would be indistinguishable from a
/// deletion.
abstract class FugueSequenceHandler<T, V, S extends FugueState<T, V>>
    extends Handler<S> with FugueCache<S> {
  /// Creates a Fugue sequence handler bound to [doc] with the given [id].
  FugueSequenceHandler(super.doc, String id, {super.handlerType}) : _id = id;

  final String _id;

  @override
  String get id => _id;

  /// Creates an empty state (an empty tree with this handler's projection).
  S createEmptyState();

  /// Applies a single decoded [operation] to [tree], reporting each live-
  /// sequence change to [state] via [FugueState.noteInserted]/[noteDeleted]
  /// immediately after the tree mutation that produced it (see Global
  /// Constraints in the plan this implements: never batch changes and
  /// report them in a separate pass).
  void applyToTree(FugueTree<T> tree, S state, Operation operation);

  /// The element ids produced by this peer in [operation] — insert ids and
  /// update new-node ids — used to seed the counter.
  ///
  /// Returns nothing for operations that do not create nodes (e.g. delete).
  Iterable<FugueElementID> producedElementIds(Operation operation);

  /// Builds the delete operation for the given [nodeIDs].
  Operation buildDeleteOperation(List<FugueElementID> nodeIDs);

  /// Encodes a single element value for the snapshot blob.
  Uint8List encodeValue(T value);

  /// Decodes a single element value from the snapshot blob.
  T decodeValue(Uint8List bytes);

  @override
  Iterable<FugueElementID> knownElementIds() sync* {
    for (final node in _initialState()) {
      yield node.id;
    }
    for (final op in operations()) {
      yield* producedElementIds(op);
    }
  }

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

  @override
  void applyOperation(S state, Operation operation) {
    applyToTree(state._tree, state, operation);
  }

  /// The current value, computed from changes and snapshot.
  V get value => cachedOrComputedState()._value;

  /// Deletes [count] elements starting at [index].
  void delete(int index, int count) {
    final state = cachedOrComputedState();

    // Collect targets first to avoid index drift while deleting.
    final targets = <FugueElementID>[];
    for (var i = 0; i < count; i++) {
      final nodeID = state._tree.findNodeAtPosition(index + i);
      if (!nodeID.isNull) {
        targets.add(nodeID);
      }
    }

    if (targets.isEmpty) {
      return;
    }

    doc.registerOperation(buildDeleteOperation(targets));
  }

  /// The left origin for an insertion at [index]: the root id for index `0`,
  /// otherwise the node currently at `index - 1`.
  FugueElementID originBefore(int index) {
    if (index == 0) {
      return FugueElementID.nullID();
    }
    return cachedOrComputedState()._tree.findNodeAtPosition(index - 1);
  }

  /// The node that follows [id] in traversal order.
  FugueElementID nodeAfter(FugueElementID id) {
    return cachedOrComputedState()._tree.findNextNode(id);
  }

  /// The node currently at [index], or a null id if out of range.
  FugueElementID nodeAt(int index) {
    return cachedOrComputedState()._tree.findNodeAtPosition(index);
  }

  /// A stable anchor for a caret/cursor sitting at [index]: the id of the
  /// element currently at `index - 1` (a null id for the sequence start).
  ///
  /// Resolve it back to a current index with [indexOfStablePosition];
  ///
  /// An [index] past the end anchors to the last element. `O(√n)`.
  FugueElementID stablePositionAt(int index) {
    if (index <= 0) {
      return FugueElementID.nullID();
    }
    final state = cachedOrComputedState();
    final liveCount = state._nodes.length;
    if (liveCount == 0) {
      return FugueElementID.nullID();
    }
    final anchor = index < liveCount ? index - 1 : liveCount - 1;
    return state._tree.findNodeAtPosition(anchor);
  }

  /// The current index of a caret anchored at [position] (obtained from
  /// [stablePositionAt], possibly on another peer): the position right after
  /// the anchored element, wherever it sits now.
  ///
  /// If the element has been deleted the caret resolves to where the element
  /// used to be. Returns `null` for an element unknown to this document
  int? indexOfStablePosition(FugueElementID position) {
    if (position.isNull) {
      return 0;
    }
    return cachedOrComputedState()._tree.liveIndexAfter(position);
  }

  @override
  Uint8List getSnapshotState() {
    final nodes = cachedOrComputedState()._nodes;

    final out = BytesBuilder(copy: false);
    UVarint.write(nodes.length, out);
    for (final node in nodes) {
      final idBytes = node.id.toBytes();
      UVarint.write(idBytes.length, out);
      out.add(idBytes);

      final valueBytes = encodeValue(node.value);
      UVarint.write(valueBytes.length, out);
      out.add(valueBytes);
    }
    return out.toBytes();
  }

  /// Decodes the snapshot nodes for this handler, or an empty list if there
  /// is no snapshot.
  List<FugueValueNode<T>> _initialState() {
    final snapshot = lastSnapshot();
    if (snapshot == null) {
      return [];
    }

    var offset = 0;
    final countRec = UVarint.read(snapshot, offset: offset);
    offset = countRec.nextOffset;
    final nodes = <FugueValueNode<T>>[];
    for (var i = 0; i < countRec.value; i += 1) {
      final idLenRec = UVarint.read(snapshot, offset: offset);
      offset = idLenRec.nextOffset;
      final idEnd = offset + idLenRec.value;
      final id = FugueElementID.fromBytes(
        Uint8List.sublistView(snapshot, offset, idEnd),
      );
      offset = idEnd;

      final valLenRec = UVarint.read(snapshot, offset: offset);
      offset = valLenRec.nextOffset;
      final valEnd = offset + valLenRec.value;
      final value = decodeValue(
        Uint8List.sublistView(snapshot, offset, valEnd),
      );
      offset = valEnd;

      nodes.add(FugueValueNode<T>(id: id, value: value));
    }
    return nodes;
  }
}
