import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void syncBoth(CRDTDocument a, CRDTDocument b) {
  b.importChanges(a.exportChanges());
  a.importChanges(b.exportChanges());
}

void main() {
  group('CRDTORMapHandler convergence', () {
    test('concurrent writes to the same key resolve by HLC, not order', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final m1 = CRDTORMapHandler<String, String>(doc1, 'map');
      final m2 = CRDTORMapHandler<String, String>(doc2, 'map');

      m1.put('k', 'from-1');
      m2.put('k', 'from-2');
      syncBoth(doc1, doc2);

      expect(m1.value, m2.value, reason: 'peers must converge on same winner');
    });

    test('add/remove of distinct keys converges', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final m1 = CRDTORMapHandler<String, String>(doc1, 'map');
      final m2 = CRDTORMapHandler<String, String>(doc2, 'map');

      m1.put('a', '1');
      m2.put('b', '2');
      syncBoth(doc1, doc2);
      m1.remove('a');
      syncBoth(doc1, doc2);

      expect(m1.value, m2.value);
    });

    test('snapshot round-trip preserves map state', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final m1 = CRDTORMapHandler<String, String>(doc1, 'map')..put('x', '1');
      final expected = m1.value;
      final snap = doc1.takeSnapshot(pruneHistory: false);

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final m2 = CRDTORMapHandler<String, String>(doc2, 'map');
      doc2.importSnapshot(snap);
      expect(m2.value, expected);
    });
  });
}