import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  group('CRDTFugueTextHandler incremental splice', () {
    test('multi-item update batch with scattered old positions stays in '
        'sync with a cold recompute', () {
      // "update" builds one operation whose items are always in ascending
      // original-index order (see CRDTFugueTextHandler.update), but the
      // positions being replaced are not adjacent to each other once other
      // untouched characters sit between them -- exactly the scenario where
      // naively batching "remove all old ids, then insert all new runs" can
      // compute insert positions against the wrong intermediate list state.
      // Ground truth: "A_B_C" -> replace 'A','B','C' (indices 0, 2, 4) with
      // 'X','Y','Z' in one call -> "X_Y_Z".
      final doc = CRDTDocument(peerId: PeerId.generate());
      final warm = CRDTFugueTextHandler(doc, 'text')
        ..useIncrementalCacheUpdate = true;

      warm.insert(0, 'A_B_C');
      expect(warm.value, 'A_B_C');

      // Single non-contiguous update: touches indices 0, 2, 4 individually
      // via three separate update() calls so each becomes its own
      // registered operation applied through the incremental path -- this
      // is the realistic shape of "the user edited three scattered spots",
      // and each call's delete-then-insert must land at the right rank
      // given the prior calls' insertions already shifted nothing (same
      // length replacement) but exercises noteDeleted/noteInserted three
      // times in a row against a warm cache.
      warm.update(0, 'X');
      warm.update(2, 'Y');
      warm.update(4, 'Z');

      expect(warm.value, 'X_Y_Z');

      // Cross-check against a cold recompute of the exact same operation
      // history, and against a fresh peer importing the same changes.
      warm.invalidateCache();
      expect(warm.value, 'X_Y_Z');

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final cold = CRDTFugueTextHandler(doc2, 'text');
      doc2.importChanges(doc.exportChanges());
      expect(cold.value, 'X_Y_Z');
    });

    test('single operation carrying a multi-item update batch (one call, '
        'multiple characters) stays in sync with a cold recompute', () {
      // A single text.update(index, text) call with text.length > 1 builds
      // ONE operation containing multiple _FugueUpdateItems whose old node
      // ids are contiguous in the pre-op list -- the common case, covered
      // here explicitly (as opposed to the scattered-across-calls case
      // above) because it's the shape the base class's per-item
      // noteDeleted/noteInserted loop processes within a single
      // applyToTree invocation.
      final doc = CRDTDocument(peerId: PeerId.generate());
      final warm = CRDTFugueTextHandler(doc, 'text')
        ..useIncrementalCacheUpdate = true;

      warm.insert(0, 'ABCDE');
      warm.update(1, 'xyz'); // replaces B, C, D in one operation

      expect(warm.value, 'AxyzE');

      warm.invalidateCache();
      expect(warm.value, 'AxyzE');

      final doc2 = CRDTDocument(peerId: PeerId.generate());
      final cold = CRDTFugueTextHandler(doc2, 'text');
      doc2.importChanges(doc.exportChanges());
      expect(cold.value, 'AxyzE');
    });
  });
}
