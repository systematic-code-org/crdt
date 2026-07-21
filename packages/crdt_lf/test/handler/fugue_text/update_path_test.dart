import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void syncBoth(CRDTDocument a, CRDTDocument b) {
  b.importChanges(a.exportChanges());
  a.importChanges(b.exportChanges());
}

void main() {
  group('CRDTFugueTextHandler update path', () {
    test('local update replaces characters in place', () {
      final doc = CRDTDocument(peerId: PeerId.generate());
      final h = CRDTFugueTextHandler(doc, 'text')..insert(0, 'Hello World');
      h.update(6, 'W');
      expect(h.value.length, 11);
      expect(h.value.startsWith('Hello '), isTrue);
    });

    test('concurrent updates to the same region converge', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text');
      final h2 = CRDTFugueTextHandler(doc2, 'text');
      h1.insert(0, 'aaaaa');
      syncBoth(doc1, doc2);

      h1.update(1, 'X');
      h2.update(1, 'Y');
      syncBoth(doc1, doc2);

      expect(h1.value, h2.value, reason: 'concurrent updates must converge');
    });

    test('update then concurrent delete of the same index converge', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text');
      final h2 = CRDTFugueTextHandler(doc2, 'text');
      h1.insert(0, 'abcde');
      syncBoth(doc1, doc2);

      h1.update(2, 'C'); // updates 'c'
      h2.delete(2, 1); // deletes 'c'
      syncBoth(doc1, doc2);

      expect(h1.value, h2.value);
    });
  });
}
