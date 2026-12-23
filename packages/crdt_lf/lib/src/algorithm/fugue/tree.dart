import 'package:crdt_lf/crdt_lf.dart';
import 'package:crdt_lf/src/algorithm/sqrt_decomposition/sqrt_decomposition.dart';

/// Implementation of the Fugue tree for collaborative text editing
///
/// ([The Art of the Fugue: Minimizing Interleaving in Collaborative Text
/// Editing](https://arxiv.org/abs/2305.00583))
class FugueTree<T> {
  FugueTree._({
    required Map<FugueElementID, FugueNodeTriple<T>> nodes,
    required FugueElementID rootID,
  })  : _nodes = nodes,
        _rootID = rootID;

  /// Initializes a new empty Fugue tree
  factory FugueTree.empty() {
    // Initialize the tree with a root node
    final rootID = FugueElementID.nullID();
    final rootNode = FugueNode<T>(
      id: rootID,
      value: null,
      parentID: FugueElementID.nullID(),
      side: FugueSide.left,
    );
    final nodes = {
      rootID: FugueNodeTriple<T>(
        node: rootNode,
        leftChildren: [],
        rightChildren: [],
      ),
    };

    return FugueTree._(
      nodes: nodes,
      rootID: rootID,
    );
  }

  /// Creates a tree from a JSON object
  factory FugueTree.fromJson(
    Map<String, dynamic> json,
  ) {
    // Add nodes from the JSON object
    final nodesJson = json['nodes'] as Map<String, dynamic>;
    final nodes = <FugueElementID, FugueNodeTriple<T>>{};

    for (final entry in nodesJson.entries) {
      final id = FugueElementID.parse(entry.key);
      final triple =
          FugueNodeTriple<T>.fromJson(entry.value as Map<String, dynamic>);
      nodes[id] = triple;
    }

    return FugueTree._(
      nodes: nodes,
      rootID: FugueElementID.nullID(),
    ).._rebuildIndex();
  }

  /// The nodes in the tree, indexed by ID
  final Map<FugueElementID, FugueNodeTriple<T>> _nodes;

  /// Root node ID
  final FugueElementID _rootID;

  /// Positional index over the in-order sequence of all structural nodes
  /// (live nodes and tombstones), answering position↔id queries in `O(√n)`
  /// instead of an `O(n)` traversal.
  ///
  /// Derived accelerator kept in sync by [_addNodeToTree] and [delete]; never
  /// serialized, rebuilt from the tree on deserialization via [_rebuildIndex].
  final SqrtDecomposition<FugueElementID> _index =
      SqrtDecomposition<FugueElementID>();

  /// Returns all non-deleted values in the correct order
  List<T> values() {
    return _traverse(_rootID, (node) => node.value);
  }

  /// Returns all non-deleted nodes in the correct order
  List<FugueValueNode<T>> nodes() {
    return _traverse(_rootID, (node) => node);
  }

  /// All node IDs in the tree, including deleted (tombstoned) nodes and the
  /// null root id. Used to seed the per-peer element counter from the full
  /// history so a pruned tombstone's id is never re-minted.
  Iterable<FugueElementID> get allNodeIds => _nodes.keys;

  /// Collects the non-deleted values (different from `⊥`) of the subtree of
  /// [nodeID], in order.
  List<K> _traverse<K>(
    FugueElementID nodeID,
    K Function(FugueValueNode<T> node) transform,
  ) {
    final result = <K>[];
    _visitInOrder(nodeID, (node) {
      final value = node.value;
      if (value != null) {
        result.add(transform(FugueValueNode(id: node.id, value: value)));
      }
    });
    return result;
  }

  /// Visits the subtree of [start] in order: the left children, then the node
  /// itself, then the right children. Tombstones are visited too.
  ///
  /// Keeps its own stack. A run of inserted text is a chain as deep as the
  /// run is long, so a recursive walk overflows the call stack.
  void _visitInOrder(
    FugueElementID start,
    void Function(FugueNode<T> node) visit,
  ) {
    final ids = <FugueElementID>[start];
    // Beside each id: the left children are done, the node itself is next.
    final expanded = <bool>[false];
    void push(FugueElementID id, {required bool isExpanded}) {
      ids.add(id);
      expanded.add(isExpanded);
    }

    while (ids.isNotEmpty) {
      final id = ids.removeLast();
      final isExpanded = expanded.removeLast();
      final triple = _nodes[id];
      if (triple == null) {
        continue;
      }
      if (!isExpanded && triple.leftChildren.isNotEmpty) {
        push(id, isExpanded: true);
        for (final childID in triple.leftChildren.reversed) {
          push(childID, isExpanded: false);
        }
        continue;
      }
      visit(triple.node);
      for (final childID in triple.rightChildren.reversed) {
        push(childID, isExpanded: false);
      }
    }
  }

  /// Inserts a list of nodes into the tree at the specified index.
  ///
  /// Convenience for the local-edit path: derives `leftOrigin`/`rightOrigin`
  /// from [index] and delegates to [iterableInsertChain].
  void iterableInsert(
    int index,
    Iterable<FugueValueNode<T>> nodes,
  ) {
    if (nodes.isEmpty) {
      return;
    }

    final leftOrigin =
        index == 0 ? FugueElementID.nullID() : findNodeAtPosition(index - 1);
    final rightOrigin = findNextNode(leftOrigin);

    iterableInsertChain(
      leftOrigin: leftOrigin,
      rightOrigin: rightOrigin,
      nodes: nodes,
    );
  }

  /// Inserts a chain of nodes between [leftOrigin] and [rightOrigin].
  ///
  /// The first node is inserted with the given origins; each subsequent node
  /// is chained as a right child of the previously-inserted one, with the
  /// same [rightOrigin]. This is the "non-interleaving" Fugue insertion used
  /// when applying a batch insert received from a peer: the origins come
  /// from the operation itself, not from a local index, so this is the
  /// method that handler `applyOperation` paths should call.
  void iterableInsertChain({
    required FugueElementID leftOrigin,
    required FugueElementID rightOrigin,
    required Iterable<FugueValueNode<T>> nodes,
  }) {
    if (nodes.isEmpty) {
      return;
    }

    var previousID = leftOrigin;
    // A node that was not in the tree before has no descendants, so
    // [rightOrigin] cannot be one: no need to climb from it for each node.
    var previousIsNew = false;
    for (final node in nodes) {
      final isNew = !_nodes.containsKey(node.id);
      if (previousIsNew) {
        _addNodeToTree(
          FugueNode<T>(
            id: node.id,
            value: node.value,
            parentID: previousID,
            side: FugueSide.right,
          ),
        );
      } else {
        insert(
          newID: node.id,
          value: node.value,
          leftOrigin: previousID,
          rightOrigin: rightOrigin,
        );
      }
      previousID = node.id;
      previousIsNew = isNew;
    }
  }

  /// Inserts a new [FugueNode] into the tree with [newID] and [value]
  ///
  /// [leftOrigin] is the node at position `index-1`
  ///
  /// [rightOrigin] node after [leftOrigin] in traversal order
  ///
  /// if [leftOrigin] exists and [rightOrigin] is a right child of [leftOrigin],
  /// the new node will be a left child of [rightOrigin]
  /// otherwise if [leftOrigin] exists, the new node will be a right child
  /// of [leftOrigin]
  /// otherwise, the new node will be a left child of [rightOrigin]
  void insert({
    required FugueElementID newID,
    required T value,
    required FugueElementID leftOrigin,
    required FugueElementID rightOrigin,
  }) {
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
  }

  /// Deletes a node from the tree (marks it as deleted, `⊥`)
  void delete(FugueElementID nodeID) {
    if (_nodes.containsKey(nodeID)) {
      _nodes[nodeID]!.node.value = null;
      _index.setLive(nodeID, live: false);
    }
  }

  /// Updates a [FugueNode] by deleting the old value and inserting a new one.
  void update({
    required FugueElementID nodeID,
    required FugueElementID newID,
    required T newValue,
  }) {
    // Check if the node exists and is not already deleted
    if (!_nodes.containsKey(nodeID) || _nodes[nodeID]!.node.isDeleted) {
      return;
    }

    final index = _index.liveRankOf(nodeID);
    if (index == -1) {
      return;
    }

    delete(nodeID);

    iterableInsert(index, [
      FugueValueNode(id: newID, value: newValue),
    ]);
  }

  /// Adds a node to the tree
  void _addNodeToTree(FugueNode<T> node) {
    final parentID = node.parentID;

    if (_nodes.containsKey(node.id)) {
      if (_nodes[node.id]!.node.value != null) {
        throw DuplicateNodeException('Node already exists: ${node.id}');
      }
    }

    // Create a new triple for the node
    final nodeTriple = FugueNodeTriple<T>(
      node: node,
      leftChildren: [],
      rightChildren: [],
    );
    _nodes[node.id] = nodeTriple;

    // Insert into the parent's children list in deterministic sender order,
    // capturing the sorted position so the √n index can find the true in-order
    // predecessor (sorted insertion breaks the old append-order assumption).
    final siblings = node.side == FugueSide.left
        ? _nodes[parentID]!.leftChildren
        : _nodes[parentID]!.rightChildren;
    final siblingIndex = _insertSiblingInOrder(siblings, node.id);

    _indexInsert(node, siblingIndex);
  }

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

  /// The last node visited by an in-order traversal of [id]'s subtree, i.e.
  /// following the right-children spine to its deepest end.
  FugueElementID _inOrderLastOfSubtree(FugueElementID id) {
    var current = id;
    while (_nodes[current]!.rightChildren.isNotEmpty) {
      current = _nodes[current]!.rightChildren.last;
    }
    return current;
  }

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

  /// Rebuilds [_index] from the tree in `O(n)`, used after deserialization.
  void _rebuildIndex() {
    final ids = <FugueElementID>[];
    final live = <bool>[];
    // Every structural node except the root, tombstones included.
    _visitInOrder(_rootID, (node) {
      if (node.id != _rootID) {
        ids.add(node.id);
        live.add(node.value != null);
      }
    });
    _index.bulkBuild(ids, live);
  }

  /// Finds the node at the specified [position], or a null id if [position] is
  /// negative or past the last live node.
  ///
  /// Backed by [_index]: `O(√n)` instead of a full in-order traversal.
  FugueElementID findNodeAtPosition(int position) {
    return _index.liveAt(position) ?? FugueElementID.nullID();
  }

  /// The live index of a caret anchored immediately **after** [nodeID]: the
  /// number of live nodes up to and including it — or strictly before it, if
  /// [nodeID] is a tombstone (the caret stays where the element used to be).
  ///
  /// Returns `null` for an id unknown to this tree. Backed by [_index]:
  /// `O(√n)`.
  int? liveIndexAfter(FugueElementID nodeID) {
    final triple = _nodes[nodeID];
    if (triple == null) {
      return null;
    }
    final rank = _index.liveRankOf(nodeID);
    if (rank == -1) {
      return null;
    }
    return triple.node.isDeleted ? rank : rank + 1;
  }

  /// The number of live nodes strictly before [nodeID], or `-1` if [nodeID]
  /// is unknown to the tree. For a live node this is its own rank (the
  /// inverse of [findNodeAtPosition]); for a tombstone it's the rank it
  /// would have if it were still live (matching [liveIndexAfter]'s use of
  /// the same underlying query for caret-anchoring to a deleted node).
  ///
  /// Backed by [_index]: `O(√n)`.
  int liveIndexOf(FugueElementID nodeID) => _index.liveRankOf(nodeID);

  /// Finds the next node after [nodeID] in the traversal
  FugueElementID findNextNode(FugueElementID nodeID) {
    if (!_nodes.containsKey(nodeID)) {
      return FugueElementID.nullID();
    }

    final nodeTriple = _nodes[nodeID]!;

    // 1. If it has right children, the in-order successor is the LEFTMOST
    //    descendant of the first right child (traversal visits a node's left
    //    subtree before the node itself).
    if (nodeTriple.rightChildren.isNotEmpty) {
      return _leftmostDescendant(nodeTriple.rightChildren.first);
    }

    // Fast path: the in-order-last structural node has no successor. The climb
    // below would reach this same conclusion in `O(depth)`; the index answers
    // it in `O(√n)`, which keeps appending at the end (typing) sublinear.
    if (_index.last() == nodeID) {
      return FugueElementID.nullID();
    }

    // 2. Otherwise, climb up the tree until finding a node that is a left child
    // and return its right sibling
    var current = nodeID;
    while (!current.isNull) {
      final currentNode = _nodes[current]!.node;
      if (currentNode.side == FugueSide.left) {
        // Find the right sibling
        final parent = currentNode.parentID;
        if (!_nodes.containsKey(parent)) {
          break;
        }

        final parentTriple = _nodes[parent]!;
        final rightSiblings = parentTriple.rightChildren;
        if (rightSiblings.isNotEmpty) {
          return rightSiblings.first;
        }
      }
      current = currentNode.parentID;
    }

    // 3. If no right sibling is found, return null
    return FugueElementID.nullID();
  }

  /// Serializes the tree to JSON format
  Map<String, dynamic> toJson() {
    final nodesJson = <String, dynamic>{};
    for (final entry in _nodes.entries) {
      nodesJson[entry.key.toString()] = entry.value.toJson();
    }

    return {
      'nodes': nodesJson,
    };
  }

  /// Returns a string representation of the tree for debugging
  @override
  String toString() {
    final buffer = StringBuffer()..writeln('Tree:');
    _buildTreeString(_rootID, 0, buffer);
    return buffer.toString();
  }

  /// Helper to build the string representation of a node and its children
  void _buildTreeString(FugueElementID nodeID, int depth, StringBuffer buffer) {
    if (!_nodes.containsKey(nodeID)) return;

    final nodeTriple = _nodes[nodeID]!;
    final node = nodeTriple.node;
    final leftChildren = nodeTriple.leftChildren;
    final rightChildren = nodeTriple.rightChildren;

    final indent = '  ' * depth;
    buffer
      ..writeln('$indent$node')
      ..writeln('$indent Left children:');
    for (final childID in leftChildren) {
      _buildTreeString(childID, depth + 1, buffer);
    }

    buffer.writeln('$indent Right children:');
    for (final childID in rightChildren) {
      _buildTreeString(childID, depth + 1, buffer);
    }
  }
}
