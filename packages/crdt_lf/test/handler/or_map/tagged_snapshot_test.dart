// Tagged OR-map snapshot + remove reconciliation tests for
// CRDTORMapHandler (C2 plan, Task 3 Step 4).
//
// Covers the 4 spec cases for the OR-map:
//   1. snapshot-only entry retains tag; lower-tag tail put loses
//      (the map_fd_convergence_test.dart OR-map case shape).
//   2. remove() after loading a tagged snapshot-only entry deletes the key.
//   3. remove-vs-concurrent-put across a snapshot converges with full replay.
//   4. legacy tagless snapshot-only entry is overridable, removable, and
//      re-snapshottable without crashing (load-bearing: guards the
//      _winningTagFor floor fallback against the PeerId.empty() crash).
import 'dart:convert';
import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

/// Mirrors the constructor pattern used by `test/document_test.dart` and
/// `test/snapshot/snapshot_test.dart` for raw `Snapshot` construction:
/// `Snapshot(id: ..., versionVector: VersionVector({...}), data: {...})`.
/// The `data` map carries per-handler opaque blobs keyed by handler id.
///
/// (Task 2 added the equivalent private helper in
/// `test/handler/map/tagged_state_test.dart`; we duplicate it here because
/// library-level top-level privates can't be cross-imported.)
Snapshot _snapshotWithHandlerState(
  String handlerId,
  Uint8List handlerState, {
  VersionVector? versionVector,
}) {
  return Snapshot(
    id: 'snapshot-$handlerId',
    versionVector: versionVector ?? VersionVector({}),
    data: {handlerId: handlerState},
  );
}

/// Tick peer used in map_fd_convergence_test.dart to deterministically make
/// "A dominates B" without relying on wall-clock races.
final _tickPeer = PeerId.parse('99999999-9999-4999-8999-999999999999');

void _tickDocClock(CRDTDocument doc, {int times = 10}) {
  for (var i = 0; i < times; i++) {
    final tmp = CRDTDocument(peerId: _tickPeer);
    CRDTMapHandler<String>(tmp, 'tick')..set('t', 't$i');
    doc.importChanges(tmp.exportChanges().toList());
    tmp.dispose();
  }
}

void main() {
  group('CRDTORMapHandler tagged snapshot + remove (C2)', () {
    test(
      'case 1: snapshot-baked tagged entry keeps its tag; late lower-tag tail '
      'put loses (F-D shape)',
      () {
        // Same shape as the OR-map case in map_fd_convergence_test.dart:
        // A puts first, B puts a concurrent lower-tag value, A ticks clock
        // past B and re-puts with a higher tag, then we snapshot+tail and
        // compare against full-replay ground truth.
        final peerA = PeerId.parse('cccccccc-cccc-4ccc-8ccc-cccccccccccc');
        final peerB = PeerId.parse('dddddddd-dddd-4ddd-8ddd-dddddddddddd');

        final docA = CRDTDocument(peerId: peerA);
        final mapA = CRDTORMapHandler<String, int>(docA, 'm')..put('k', 1);

        final docB = CRDTDocument(peerId: peerB);
        final mapB = CRDTORMapHandler<String, int>(docB, 'm');
        docB.importChanges(docA.exportChanges());
        expect(mapB.value['k'], 1);

        // B's concurrent lower-tag put (deliberately before A's tick).
        mapB.put('k', 2);

        // Tick A's clock so A's next put dominates B's.
        _tickDocClock(docA);

        mapA.put('k', 100); // higher-tag put — what gets baked into snapshot

        final snapshot = docA.takeSnapshot(pruneHistory: false);

        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTORMapHandler<String, int>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        recon.importChanges(docB.exportChanges());

        final ground = CRDTDocument(peerId: peerA);
        final mapGround = CRDTORMapHandler<String, int>(ground, 'm');
        ground
          ..importChanges(docA.exportChanges())
          ..importChanges(docB.exportChanges());

        expect(
          mapRecon.value,
          equals(mapGround.value),
          reason:
              'OR-map tag-max: A-higher must dominate B-lower; '
              'recon=${mapRecon.value} ground=${mapGround.value}',
        );
        // Concretely: the higher-tag put wins.
        expect(mapRecon.value['k'], 100);
      },
    );

    test(
      'case 2: remove() deletes a key loaded from a tagged snapshot',
      () {
        final peerA = PeerId.parse('cccccccc-cccc-4ccc-8ccc-cccccccccccc');
        final docA = CRDTDocument(peerId: peerA);
        CRDTORMapHandler<String, int>(docA, 'm')..put('k', 1);
        final snapshot = docA.takeSnapshot(pruneHistory: false);

        final docB = CRDTDocument(peerId: peerA);
        final mapB = CRDTORMapHandler<String, int>(docB, 'm');
        expect(docB.importSnapshot(snapshot), isTrue);
        expect(mapB.value['k'], 1);
        mapB.remove('k');
        expect(mapB.value.containsKey('k'), isFalse);
      },
    );

    test(
      'case 3: remove-vs-concurrent-put across a snapshot converges',
      () {
        // A: put then remove 'k', then snapshot.
        // B: imports A's put, sees the remove, then does a concurrent put
        //    with a tag that hasn't been observed by A's snapshot yet.
        // Snapshot+tail must equal full-replay ground truth.
        final peerA = PeerId.parse('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');
        final peerB = PeerId.parse('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');

        final docA = CRDTDocument(peerId: peerA);
        CRDTORMapHandler<String, int>(docA, 'm')
          ..put('k', 1)
          ..remove('k');

        // B has observed A's put, but not the remove.
        final docB = CRDTDocument(peerId: peerB);
        final mapB = CRDTORMapHandler<String, int>(docB, 'm');
        // A's history up to and including the put.
        docB.importChanges(docA.exportChanges().take(1).toList());
        expect(mapB.value['k'], 1);

        // B's concurrent put with an unobserved tag.
        mapB.put('k', 99);
        expect(mapB.value['k'], 99);

        final snapshot = docA.takeSnapshot(pruneHistory: false);

        // Recon snapshot+tail: import snapshot, then receive B's tail.
        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTORMapHandler<String, int>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        recon.importChanges(docB.exportChanges());

        // Full-replay ground truth.
        final ground = CRDTDocument(peerId: peerA);
        final mapGround = CRDTORMapHandler<String, int>(ground, 'm');
        ground
          ..importChanges(docA.exportChanges())
          ..importChanges(docB.exportChanges());

        expect(
          mapRecon.value,
          equals(mapGround.value),
          reason:
              'remove-vs-concurrent-put must converge across snapshot: '
              'recon=${mapRecon.value} ground=${mapGround.value}',
        );
        // add-wins on OR-map: B's untombstoned put survives.
        expect(mapRecon.value['k'], 99);
      },
    );

    test(
      'case 4: legacy OR-map snapshot-only entry: override, remove, '
      'and re-snapshot',
      () {
        // Hand-build a legacy value-only OR-map blob (NO 0x00 prefix):
        // UVarint count=1, then keyLen+key, valLen+value (keyCodec/valueCodec
        // = JsonValueCodec, so the keys/values are JSON-encoded strings).
        final out = BytesBuilder(copy: false);
        UVarint.write(1, out);
        final keyBytes = utf8.encode('"k"'); // JsonValueCodec<String>
        UVarint.write(keyBytes.length, out);
        out.add(keyBytes);
        final valBytes = utf8.encode('1'); // JsonValueCodec<int>
        UVarint.write(valBytes.length, out);
        out.add(valBytes);
        final legacyBlob = out.toBytes();

        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final doc = CRDTDocument(peerId: peerA);
        final map = CRDTORMapHandler<String, int>(doc, 'm');
        expect(
          doc.importSnapshot(_snapshotWithHandlerState('m', legacyBlob)),
          isTrue,
        );
        // Legacy tagless snapshot-only entry is visible until something
        // beats it. Its emitted winning tag on the next snapshot is the
        // floor tag (not a real tag), so without this fallback
        // `getSnapshotState` would null-crash when reading best!.tag.
        expect(map.value['k'], 1);

        // Re-snapshot must NOT crash (the _winningTagFor null-crash guard).
        expect(() => doc.takeSnapshot(pruneHistory: false), returnsNormally);

        // A concrete put overrides the legacy entry.
        map.put('k', 2);
        expect(map.value['k'], 2);

        // And remove clears it.
        map.remove('k');
        expect(map.value.containsKey('k'), isFalse);
      },
    );
  });
}
