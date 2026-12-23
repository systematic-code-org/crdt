// Tagged map state + commutative apply + faithful snapshot tests for
// CRDTMapHandler (C2 plan, Task 2 Step 7).
//
// Covers the 6 spec cases for the plain map:
//   1. snapshot bakes a single write + a concurrent earlier-tag tail op
//      converges with full replay.
//   2a. snapshot bakes a fresh insert; later local set must replace it.
//   2b. warm-cache same-key transaction then snapshot converges (B1).
//   3. bare update-on-absent creates the key; late lower-tag insert must NOT
//      overwrite it (tag-max + update-creates-on-absent).
//   4. snapshot-baked delete survives a round-trip with no replay.
//   5. update over a tombstone resurrects when its tag dominates.
//   6. legacy value-only snapshot (no 0x00 marker) decodes to floor-tagged
//      entries; a real tagged write beats the floor; re-snapshot does not
//      crash (the PeerId.empty() guard).
import 'dart:convert';
import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

/// Mirrors the constructor pattern used by `test/document_test.dart` and
/// `test/snapshot/snapshot_test.dart` for raw `Snapshot` construction:
/// `Snapshot(id: ..., versionVector: VersionVector({...}), data: {...})`.
/// The `data` map carries per-handler opaque blobs keyed by handler id.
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
  group('CRDTMapHandler tagged state + snapshot (C2)', () {
    test(
      'case 1: snapshot bakes a single write; concurrent earlier-tag tail op '
      'converges with full replay (F-D)',
      () {
        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final peerB = PeerId.parse('22222222-2222-4222-8222-222222222222');

        final docA = CRDTDocument(peerId: peerA);
        final mapA = CRDTMapHandler<String>(docA, 'm')..set('k', 'seed-from-A');

        final docB = CRDTDocument(peerId: peerB);
        final mapB = CRDTMapHandler<String>(docB, 'm');
        docB.importChanges(docA.exportChanges());

        // B's concurrent edit (lower HLC).
        mapB.set('k', 'from-B');

        // Tick A's clock past B's so A's next write dominates B's.
        _tickDocClock(docA);

        mapA.set('k', 'from-A');

        final snapshot = docA.takeSnapshot(pruneHistory: false);

        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        recon.importChanges(docB.exportChanges());

        final ground = CRDTDocument(peerId: peerA);
        final mapGround = CRDTMapHandler<String>(ground, 'm');
        ground
          ..importChanges(docA.exportChanges())
          ..importChanges(docB.exportChanges());

        expect(
          mapRecon.value,
          equals(mapGround.value),
          reason:
              'F-D: snapshot+tail must converge with full replay. '
              'Recon=${mapRecon.value}, ground=${mapGround.value}',
        );
        // The higher-tag A write must be the visible winner.
        expect(mapRecon.value['k'], 'from-A');
        expect(mapGround.value['k'], 'from-A');
      },
    );

    test(
      'case 2a: snapshot bakes a fresh insert; later local set replaces it',
      () {
        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final docA = CRDTDocument(peerId: peerA);
        CRDTMapHandler<String>(docA, 'm')..set('k', 'first');

        final snapshot = docA.takeSnapshot(pruneHistory: false);

        // A new replica seeded with the snapshot sees 'first'.
        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        expect(mapRecon.value['k'], 'first');

        // A new local set on top replaces it. Importing a snapshot does not
        // move the clock, so a set in the same millisecond could lose to it.
        _tickDocClock(recon);
        mapRecon.set('k', 'second');
        expect(mapRecon.value['k'], 'second');
      },
    );

    test(
      'case 2b: warm-cache same-key transaction then snapshot converges (B1)',
      () {
        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final peerB = PeerId.parse('22222222-2222-4222-8222-222222222222');
        final docA = CRDTDocument(peerId: peerA);
        final mapA = CRDTMapHandler<String>(docA, 'm')..set('k', 'seed');

        final docB = CRDTDocument(peerId: peerB);
        final mapB = CRDTMapHandler<String>(docB, 'm');
        docB.importChanges(docA.exportChanges());
        mapB.set('k', 'from-B'); // lower-HLC concurrent write

        // Advance A's clock past B's.
        _tickDocClock(docA);

        // WARM the cache, then a same-key transaction (triggers compound).
        expect(mapA.value['k'], 'seed');
        docA.runInTransaction(() {
          mapA
            ..set('k', 'A1')
            ..set('k', 'A2');
        });

        final snapshot = docA.takeSnapshot(pruneHistory: false);
        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        recon.importChanges(docB.exportChanges());

        final ground = CRDTDocument(peerId: peerA);
        final mapGround = CRDTMapHandler<String>(ground, 'm');
        ground
          ..importChanges(docA.exportChanges())
          ..importChanges(docB.exportChanges());

        expect(mapRecon.value, equals(mapGround.value));
        expect(mapRecon.value['k'], 'A2'); // A's higher-HLC write wins
      },
    );

    test(
      'case 3: update-on-absent creates the key; late lower-tag insert must '
      'NOT overwrite it (tag-max write semantics)',
      () {
        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final peerB = PeerId.parse('22222222-2222-4222-8222-222222222222');

        // A's first event is the update-creates-on-absent.
        final docA = CRDTDocument(peerId: peerA);
        final mapA = CRDTMapHandler<String>(docA, 'm')..update('missing', 'x');
        // update-creates-on-absent: the key is now present.
        expect(mapA.value['missing'], 'x');

        // B imports A's create and produces a LOWER-tag insert on the same key
        // *before* A ticks its clock.
        final docB = CRDTDocument(peerId: peerB);
        final mapB = CRDTMapHandler<String>(docB, 'm');
        docB.importChanges(docA.exportChanges());

        // B's earlier-tag insert (no key exists locally on B — but the lower
        // tag is fixed at creation and is causally earlier than any future
        // A write).
        mapB.set('missing', 'B-lower');

        // Tick A so the next write's tag dominates.
        _tickDocClock(docA);
        mapA.update('missing', 'A-higher');

        // Recon via snapshot+tail must equal full-replay ground truth.
        final snapshot = docA.takeSnapshot(pruneHistory: false);
        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        recon.importChanges(docB.exportChanges());

        final ground = CRDTDocument(peerId: peerA);
        final mapGround = CRDTMapHandler<String>(ground, 'm');
        ground
          ..importChanges(docA.exportChanges())
          ..importChanges(docB.exportChanges());

        expect(
          mapRecon.value,
          equals(mapGround.value),
          reason: 'tag-max: A-higher must dominate B-lower',
        );
        expect(mapRecon.value['missing'], 'A-higher');
      },
    );

    test(
      'case 4: snapshot-baked tombstone survives a round-trip with no replay',
      () {
        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final docA = CRDTDocument(peerId: peerA);
        final mapA = CRDTMapHandler<String>(docA, 'm')
          ..set('k', 'v')
          ..delete('k');

        expect(mapA.value.containsKey('k'), isFalse);

        final snapshot = docA.takeSnapshot(pruneHistory: false);

        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);

        // No tail ops applied — the tombstone from the snapshot must hold.
        expect(mapRecon.value.containsKey('k'), isFalse);
      },
    );

    test(
      'case 5: update over a tombstone resurrects when its tag dominates',
      () {
        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final docA = CRDTDocument(peerId: peerA);
        final mapA = CRDTMapHandler<String>(docA, 'm')
          ..set('k', 'v')
          ..delete('k');
        // delete beats the set in the warm cache.
        expect(mapA.value.containsKey('k'), isFalse);

        // A higher-tag update (in a fresh transaction) resurrects via the
        // tag-max rule: non-floor beats floor is irrelevant here, but the
        // higher tag dominates the lower tag.
        _tickDocClock(docA);
        mapA.update('k', 'resurrected');
        expect(mapA.value['k'], 'resurrected');

        final snapshot = docA.takeSnapshot(pruneHistory: false);

        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(recon.importSnapshot(snapshot), isTrue);
        expect(mapRecon.value['k'], 'resurrected');
      },
    );

    test(
      'case 6: legacy value-only snapshot: real op beats floor, and '
      're-snapshot works',
      () {
        // Hand-build a legacy blob: UVarint count=1, then keyLen+key,
        // valLen+value. The first byte is the UVarint count (0x01), NOT 0x00,
        // so this exercises the legacy decode branch.
        final out = BytesBuilder(copy: false);
        UVarint.write(1, out); // count (first byte is NOT 0x00)
        final keyBytes = utf8.encode('k');
        UVarint.write(keyBytes.length, out);
        out.add(keyBytes);
        // JsonValueCodec<String> encodes '"legacy"' as JSON.
        final valBytes = utf8.encode('"legacy"');
        UVarint.write(valBytes.length, out);
        out.add(valBytes);
        final legacyBlob = out.toBytes();

        final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
        final recon = CRDTDocument(peerId: peerA);
        final mapRecon = CRDTMapHandler<String>(recon, 'm');
        expect(
          recon.importSnapshot(_snapshotWithHandlerState('m', legacyBlob)),
          isTrue,
        );
        // Floor-tagged legacy entry is still visible until something beats it.
        expect(mapRecon.value['k'], 'legacy');

        // A real tagged write must beat the floor entry.
        mapRecon.set('k', 'real');
        expect(mapRecon.value['k'], 'real');

        // Re-snapshot must NOT throw (this is the PeerId.empty() crash guard:
        // the floor tag must use a serializable peer id).
        expect(() => recon.takeSnapshot(pruneHistory: false), returnsNormally);
      },
    );
  });
}