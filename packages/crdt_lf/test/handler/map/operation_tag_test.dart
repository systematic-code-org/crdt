import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  group('CRDTMapHandler embeds an ORHandlerTag in every operation', () {
    test('a put value survives an export -> import round-trip', () {
      // Confirms the tagged operation body (key + value + 24-byte tag) decodes
      // end-to-end: if the tag bytes corrupted the layout, the value would not
      // survive re-decoding on a fresh replica.
      final source = CRDTDocument(
        peerId: PeerId.parse('45ee6b65-b393-40b7-9755-8b66dc7d0518'),
      );
      CRDTMapHandler<String>(source, 'm').set('k', 'v');

      final replica = CRDTDocument(
        peerId: PeerId.parse('a90dfced-cbf0-4a49-9c64-f5b7b62fdc18'),
      );
      final replicaMap = CRDTMapHandler<String>(replica, 'm');
      replica.importChanges(source.exportChanges());

      expect(replicaMap.value['k'], 'v');
    });

    test('the embedded tag, not import order, decides the winner', () {
      // Two replicas put different values to the same key concurrently. The
      // embedded tag (HLC, then peerId) — not the order changes happen to be
      // imported — must decide the surviving value, so both import orders
      // converge to the same result. No snapshot is involved here; this
      // isolates the operation-level arbitration from the snapshot path.
      final peerA = PeerId.parse('ffffffff-ffff-4fff-8fff-ffffffffffff');
      final peerB = PeerId.parse('11111111-1111-4111-8111-111111111111');

      final a = CRDTDocument(peerId: peerA);
      CRDTMapHandler<String>(a, 'm').set('k', 'A');
      final changesA = a.exportChanges();

      final b = CRDTDocument(peerId: peerB);
      CRDTMapHandler<String>(b, 'm').set('k', 'B');
      final changesB = b.exportChanges();

      final r1 = CRDTDocument(
        peerId: PeerId.parse('22222222-2222-4222-8222-222222222222'),
      );
      final m1 = CRDTMapHandler<String>(r1, 'm');
      r1
        ..importChanges(changesA)
        ..importChanges(changesB);

      final r2 = CRDTDocument(
        peerId: PeerId.parse('33333333-3333-4333-8333-333333333333'),
      );
      final m2 = CRDTMapHandler<String>(r2, 'm');
      r2
        ..importChanges(changesB)
        ..importChanges(changesA);

      expect(m1.value['k'], m2.value['k']);
    });
  });
}
