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