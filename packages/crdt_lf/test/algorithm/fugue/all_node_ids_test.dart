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
