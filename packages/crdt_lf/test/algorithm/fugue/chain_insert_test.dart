import 'dart:math';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

class _Insert {
  _Insert(this.left, this.right, this.nodes);
  final FugueElementID left;
  final FugueElementID right;
  final List<FugueValueNode<String>> nodes;
}

/// A chain skips the search for descendants after its first new node. It must
/// build the same tree as one [FugueTree.insert] for each node.
void main() {
  void insertOneByOne(
    FugueTree<String> tree,
    FugueElementID leftOrigin,
    FugueElementID rightOrigin,
    List<FugueValueNode<String>> nodes,
  ) {
    var previous = leftOrigin;
    for (final node in nodes) {
      tree.insert(
        newID: node.id,
        value: node.value,
        leftOrigin: previous,
        rightOrigin: rightOrigin,
      );
      previous = node.id;
    }
  }

  for (var seed = 0; seed < 50; seed++) {
    test('a chain builds the same tree as single inserts, seed $seed', () {
      final random = Random(seed);
      final peers = [PeerId.generate(), PeerId.generate()];
      final counters = [0, 0];
      final chained = FugueTree<String>.empty();
      final single = FugueTree<String>.empty();

      for (var round = 0; round < 40; round++) {
        final length = chained.values().length;
        // Both peers insert, often at the same place, from the same state:
        // the origins are taken before either insert is applied.
        final at = random.nextInt(length + 1);
        final inserts = [
          for (var p = 0; p < peers.length; p++)
            () {
              final index = random.nextBool() ? at : random.nextInt(length + 1);
              final left = index == 0
                  ? FugueElementID.nullID()
                  : chained.findNodeAtPosition(index - 1);
              return _Insert(
                left,
                chained.findNextNode(left),
                [
                  for (var i = random.nextInt(8); i >= 0; i--)
                    FugueValueNode(
                      id: FugueElementID(peers[p], counters[p]++),
                      value: '$p.${counters[p]} ',
                    ),
                ],
              );
            }(),
        ];
        for (final insert in inserts) {
          chained.iterableInsertChain(
            leftOrigin: insert.left,
            rightOrigin: insert.right,
            nodes: insert.nodes,
          );
          insertOneByOne(single, insert.left, insert.right, insert.nodes);
        }
        final now = chained.values().length;
        for (var i = random.nextInt(4); i > 0; i--) {
          final id = chained.findNodeAtPosition(random.nextInt(now));
          chained.delete(id);
          single.delete(id);
        }
        expect(chained.values(), single.values());
      }
      expect(chained.toJson(), single.toJson());
      expect(
        [for (final id in chained.allNodeIds) chained.liveIndexOf(id)],
        [for (final id in single.allNodeIds) single.liveIndexOf(id)],
      );
    });
  }

  test('a chain with a deleted node of its own matches single inserts', () {
    final peer = PeerId.generate();
    FugueValueNode<String> node(int i) =>
        FugueValueNode(id: FugueElementID(peer, i), value: '$i');
    FugueTree<String> start() => FugueTree<String>.empty()
      ..iterableInsert(0, [node(0), node(1), node(2)])
      ..delete(FugueElementID(peer, 1));
    final chained = start();
    final single = start();
    final left = FugueElementID(peer, 0);
    final right = FugueElementID(peer, 2);
    chained.iterableInsertChain(
      leftOrigin: left,
      rightOrigin: right,
      nodes: [node(3), node(1), node(4)],
    );
    insertOneByOne(single, left, right, [node(3), node(1), node(4)]);
    expect(chained.toJson(), single.toJson());
  });
}
