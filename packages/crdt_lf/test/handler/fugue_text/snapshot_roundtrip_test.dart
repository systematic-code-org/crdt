import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  group('CRDTFugueTextHandler snapshot round-trip', () {
    test('snapshot restores value on a fresh doc', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text')
        ..insert(0, 'The quick brown fox')
        ..delete(3, 6) // create tombstones
        ..insert(3, 'slow ');
      final expected = h1.value;

      final snapshot = doc1.takeSnapshot(pruneHistory: false);

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h2 = CRDTFugueTextHandler(doc2, 'text');
      expect(doc2.importSnapshot(snapshot), isTrue);

      expect(h2.value, expected, reason: 'snapshot must restore value exactly');
    });

    test('editing continues correctly after snapshot restore', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text')..insert(0, 'base');
      final snapshot = doc1.takeSnapshot(pruneHistory: false);

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h2 = CRDTFugueTextHandler(doc2, 'text');
      doc2.importSnapshot(snapshot);

      h2.insert(4, ' extended');
      expect(h2.value, 'base extended');
    });

    test('snapshot bytes are stable across two takes of equal state', () {
      final doc = CRDTDocument(peerId: PeerId.generate());
      CRDTFugueTextHandler(doc, 'text').insert(0, 'stable');

      final a = doc.takeSnapshot(pruneHistory: false);
      final b = doc.takeSnapshot(pruneHistory: false);
      expect(a.data['text'], equals(b.data['text']),
          reason: 'serialized handler state must be deterministic');
    });
  });
}
