import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

/// Full two-way sync helper: exchange all changes until both docs are equal.
void syncBoth(CRDTDocument a, CRDTDocument b) {
  b.importChanges(a.exportChanges());
  a.importChanges(b.exportChanges());
}

void main() {
  group('CRDTFugueTextHandler convergence', () {
    test('two peers editing different regions converge', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text');
      final h2 = CRDTFugueTextHandler(doc2, 'text');

      h1.insert(0, 'Hello World');
      syncBoth(doc1, doc2);
      expect(h2.value, 'Hello World');

      h1.insert(0, 'A: '); // edit head on peer 1
      h2.insert(11, '!!'); // edit tail on peer 2 (concurrent)
      syncBoth(doc1, doc2);

      expect(h1.value, h2.value, reason: 'peers must converge');
    });

    test('concurrent inserts at the same position do NOT interleave', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text');
      final h2 = CRDTFugueTextHandler(doc2, 'text');

      // Shared base so both carry the same origin at position 0.
      h1.insert(0, 'X');
      syncBoth(doc1, doc2);

      // Both peers type a distinct run at the same caret (after 'X'),
      // concurrently, then merge.
      h1.insert(1, 'AAAA');
      h2.insert(1, 'BBBB');
      syncBoth(doc1, doc2);

      expect(h1.value, h2.value, reason: 'peers must converge');
      // Non-interleaving: each run stays contiguous — result is X+one-run+other.
      expect(
        h1.value == 'XAAAABBBB' || h1.value == 'XBBBBAAAA',
        isTrue,
        reason: 'runs must not interleave, got "${h1.value}"',
      );
    });

    test('concurrent delete + insert converge', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text');
      final h2 = CRDTFugueTextHandler(doc2, 'text');

      h1.insert(0, 'abcdef');
      syncBoth(doc1, doc2);

      h1.delete(2, 2); // remove 'cd' on peer 1
      h2.insert(3, 'ZZ'); // insert inside the soon-deleted region on peer 2
      syncBoth(doc1, doc2);

      expect(h1.value, h2.value);
    });
  });
}