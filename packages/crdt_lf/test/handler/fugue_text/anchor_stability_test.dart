import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  group('CRDTFugueTextHandler.nodes anchor stability', () {
    test('index i of nodes matches visible char i of value', () {
      final doc = CRDTDocument(peerId: PeerId.generate());
      final h = CRDTFugueTextHandler(doc, 'text')..insert(0, 'abcdef');
      final nodes = h.nodes;
      expect(nodes.map((n) => n.value).join(), h.value);
      for (var i = 0; i < h.value.length; i++) {
        expect(nodes[i].value, h.value[i]);
      }
    });

    test('an element ID survives an edit elsewhere in the document', () {
      final doc = CRDTDocument(peerId: PeerId.generate());
      final h = CRDTFugueTextHandler(doc, 'text')..insert(0, 'anchor here');
      final anchorId = h.nodes[7].id; // the 'h' of "here"

      h.insert(0, 'PREFIX '); // shift everything right

      final moved = h.nodes.firstWhere((n) => n.id == anchorId);
      expect(moved.value, 'h', reason: 'the same element keeps its value');
      final newIndex = h.nodes.indexWhere((n) => n.id == anchorId);
      expect(h.value[newIndex], 'h');
    });

    test('anchor IDs agree across two converged peers', () {
      final doc1 = CRDTDocument(peerId: PeerId.generate());
      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final h1 = CRDTFugueTextHandler(doc1, 'text');
      final h2 = CRDTFugueTextHandler(doc2, 'text');
      h1.insert(0, 'shared');
      doc2.importChanges(doc1.exportChanges());

      expect(
        h1.nodes.map((n) => n.id.toString()).toList(),
        h2.nodes.map((n) => n.id.toString()).toList(),
        reason: 'stable IDs must be identical on converged peers',
      );
    });
  });
}