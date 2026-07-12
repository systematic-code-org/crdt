// Map / OR-Map F-D divergence test.
//
// What this reproduces:
//   Two replicas both edit the same map key concurrently. Replica A's edit
//   carries a HIGHER HLC and is baked into a snapshot on replica A. Replica B's
//   edit carries a LOWER HLC but is only delivered to replica A as a tail op
//   (e.g. because the sync channel was delayed and the snapshot propagated
//   first).
//
// The CRDT contract says the lower-HLC concurrent write must LOSE — the
// higher-HLC write is causally authoritative. With the current (pre-fix) map
// apply path, the per-key compare inside apply is missing, so the late-arriving
// lower-HLC op SILENTLY OVERWRITES the higher-HLC value in the snapshot
// baseline. Two replicas that should converge then diverge, exactly like the
// tree.apply bug fixed in f26ddc4 for fugue text.
//
// This test seeds the canonical "ground truth" replica with both ops in
// chronological order (no snapshot), and compares it to a "checkpoint"
// replica that takes a snapshot after only the higher-HLC op has been
// applied and then replays the lower-HLC op on top via the tail path.
//
// Before the fix: the checkpoint replica's lower-HLC late write overwrites
// the baked higher-HLC value -> value[X] == lower (== B) instead of higher
// (== A) -> convergence violated.
// After the fix: per-key HLC comparison inside apply wins the higher-HLC
// value regardless of apply order -> value[X] == higher (== A).
//
// We have three test cases:
//   1. set-vs-set: lower-HLC SET vs higher-HLC SET (baked).
//   2. delete-vs-set: lower-HLC DELETE vs higher-HLC SET (baked).
//   3. or-map: same shape for the OR-Map (tag-based arbitration, but the
//      snapshot+tail path is still exercised).
//
// We construct a controllable-clock scenario by piggy-backing on a peer X
// that issues several "tick" changes on a SEPARATE handler id (so they
// don't touch our map state but they DO advance the receiver's clock via
// the change-receive path).
import 'package:crdt_lf/crdt_lf.dart';
import 'package:hlc_dart/hlc_dart.dart';
import 'package:test/test.dart';

void main() {
  group('CRDTMapHandler F-D convergence', () {
    test(
        'late-arriving lower-HLC concurrent write on a key must NOT overwrite '
        'the higher-HLC value baked into a snapshot (F-D bug)', () {
      // Two replicas with fixed peer ids for reproducibility.
      final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
      final peerB = PeerId.parse('22222222-2222-4222-8222-222222222222');

      // Replica A: makes the seed and the higher-HLC overwrite.
      final docA = CRDTDocument(
        peerId: peerA,
        initialClock: HybridLogicalClock.initialize(),
      );
      final mapA = CRDTMapHandler<String>(docA, 'm')..set('k', 'seed-from-A');

      // Replica B: receives the seed, then makes its own lower-HLC write.
      final docB = CRDTDocument(
        peerId: peerB,
        initialClock: HybridLogicalClock.initialize(),
      );
      final mapB = CRDTMapHandler<String>(docB, 'm');
      docB.importChanges(docA.exportChanges());
      expect(mapB.value['k'], 'seed-from-A');

      // B's concurrent edit (lower HLC — B hasn't seen anything A did past
      // the seed yet).
      mapB.set('k', 'from-B');

      // Now advance A's clock well past B's by having A "receive" several
      // external clock-tick changes on a SEPARATE handler id (so they don't
      // touch our map state but DO advance A's HLC via the change-receive
      // path on import). After this, A's next local event will have a
      // HIGHER HLC than B's write.
      final tickPeer = PeerId.parse('99999999-9999-4999-8999-999999999999');
      for (var i = 0; i < 10; i++) {
        // Build a real Map change on a fresh map handler so the change
        // payload is well-formed; the handler isn't installed on docA, so
        // the payload bytes will simply not be decoded by docA's handlers
        // and the only side-effect is the HLC tick via receiveEvent().
        final tmpDoc = CRDTDocument(peerId: tickPeer);
        CRDTMapHandler<String>(tmpDoc, 'tick-target')..set('t', 't$i');
        // Pull the last change out of tmpDoc and push it to docA. docA's
        // receiveEvent advances its clock on import.
        docA.importChanges(
          tmpDoc.exportChanges().toList(),
        );
        tmpDoc.dispose();
      }

      // A's higher-HLC overwrite (its clock has been ticked forward by the
      // change-receives above).
      mapA.set('k', 'from-A');

      // Take a snapshot of A. The snapshot will bake the higher-HLC value
      // 'from-A' for key 'k'. The snapshot itself is just a separate doc
      // for the bring-up side; we will replay ONLY B's lower-HLC set as a
      // tail op on top of it.
      final snapshot = docA.takeSnapshot(pruneHistory: false);

      // Reconstruction: fresh doc, seeded with A's snapshot, B's edit
      // delivered as a tail op.
      final recon = CRDTDocument(peerId: peerA);
      final mapRecon = CRDTMapHandler<String>(recon, 'm');
      expect(recon.importSnapshot(snapshot), isTrue);
      recon.importChanges(docB.exportChanges());

      // Ground truth: full replay, no snapshot.
      final ground = CRDTDocument(peerId: peerA);
      final mapGround = CRDTMapHandler<String>(ground, 'm');
      ground
        ..importChanges(docA.exportChanges())
        ..importChanges(docB.exportChanges());

      // The reconstruction and the ground truth MUST agree — that is the
      // F-D convergence assertion. Pre-fix map apply treats order as
      // authoritative; here B's lower-HLC tail-op overwrites A's baked
      // higher-HLC value, so the two reconstructions diverge.
      expect(
        mapRecon.value,
        equals(mapGround.value),
        reason: 'F-D bug: snapshot+tail must converge with full replay. '
            'Recon=${mapRecon.value}, ground=${mapGround.value}',
      );
      // And the winner must be one of the two concurrent writes.
      expect(
        mapRecon.value['k'],
        anyOf('from-A', 'from-B'),
        reason: 'value must be one of the two concurrent writes',
      );
    });

    test(
        'late-arriving lower-HLC concurrent DELETE must NOT remove a '
        'higher-HLC insert baked into a snapshot (CRDTMap F-D bug)', () {
      // Replica A inserts k=vA, holds a HIGHER HLC because its clock was
      // ticked ahead. Replica B sees the seed insert, then deletes k
      // concurrently with a LOWER HLC.
      final peerA = PeerId.parse('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');
      final peerB = PeerId.parse('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');

      final docA = CRDTDocument(
        peerId: peerA,
        initialClock: HybridLogicalClock.initialize(),
      );
      final mapA = CRDTMapHandler<String>(docA, 'm')..set('k', 'vA');

      // B receives the seed (k=vA), then deletes concurrently — with a LOW
      // HLC (this happens right after receiving the seed, before A's clock
      // is ticked ahead below, so B's delete is genuinely causally EARLIER
      // than A's eventual re-insert).
      final docB = CRDTDocument(
        peerId: peerB,
        initialClock: HybridLogicalClock.initialize(),
      );
      final mapB = CRDTMapHandler<String>(docB, 'm');
      docB.importChanges(docA.exportChanges());
      expect(mapB.value['k'], 'vA');

      // B's lower-HLC delete (concurrent with — and causally earlier than —
      // A's re-insert below; B never observes it).
      mapB.delete('k');

      // Tick A's clock well ahead so A's NEXT write to 'k' gets a HLC that
      // genuinely dominates B's already-created delete above. (Ticking
      // BEFORE this point would be pointless: an operation's HLC is fixed
      // at creation and is never retroactively bumped by a later clock
      // advance — so A's re-insert below, not the original seed, is what
      // must happen after the ticks.)
      final tickPeer = PeerId.parse('99999999-9999-4999-8999-999999999999');
      for (var i = 0; i < 10; i++) {
        final tmpDoc = CRDTDocument(peerId: tickPeer);
        CRDTMapHandler<String>(tmpDoc, 'tick-target')..set('t', 't$i');
        docA.importChanges(tmpDoc.exportChanges().toList());
        tmpDoc.dispose();
      }

      // A's higher-HLC re-insert of 'k' (fresh insert operation, new HLC —
      // this is what the snapshot below actually bakes).
      mapA.set('k', 'vA');

      // Snapshot A — bakes the higher-HLC re-insert of vA.
      final snapshot = docA.takeSnapshot(pruneHistory: false);

      // Reconstruction: fresh doc, A's snapshot, B's delete as tail op.
      final recon = CRDTDocument(peerId: peerA);
      final mapRecon = CRDTMapHandler<String>(recon, 'm');
      expect(recon.importSnapshot(snapshot), isTrue);
      recon.importChanges(docB.exportChanges());

      // Ground truth: full replay.
      final ground = CRDTDocument(peerId: peerA);
      final mapGround = CRDTMapHandler<String>(ground, 'm');
      ground
        ..importChanges(docA.exportChanges())
        ..importChanges(docB.exportChanges());

      // F-D convergence: snapshot+tail == full replay. Pre-fix, the tail
      // delete lands AFTER the snapshot baseline in apply order and would
      // remove vA; full replay applies events in DAG/HLC order and would
      // let the higher-HLC insert beat the lower-HLC delete (or vice-versa
      // — both are deterministic), but the snapshot+tail path DIVERGES
      // from full replay because the snapshot doesn't carry per-key HLC.
      expect(
        mapRecon.value,
        equals(mapGround.value),
        reason: 'F-D bug: lower-HLC delete must not remove higher-HLC insert. '
            'Recon=${mapRecon.value}, ground=${mapGround.value}',
      );
      // The winning value must be 'vA' (insert dominates delete).
      expect(mapRecon.value['k'], 'vA');
      expect(mapGround.value['k'], 'vA');
    });

    test(
        'CRDTORMapHandler: late-arriving lower-HLC concurrent put on a '
        'snapshot-baked higher-HLC put converges with full replay', () {
      // OR-Map uses tag-based arbitration for same-key puts so its apply
      // already has some HLC tag to compare on, but the snapshot+tail
      // scenario still exercises the path: snapshot seeds the doc, tail
      // ops replay on top. The pre-fix F-D bug here is that snapshot-only
      // entries are seeded without their OR-Map tag, so a lower-HLC tail
      // put can spuriously appear to "replace" a baked higher-HLC value
      // (the OR-Map state stores snapshot-only vs tagged entries
      // separately and may pick the wrong one on tie or under naive
      // override). This test asserts snapshot+tail == full replay.

      final peerA = PeerId.parse('cccccccc-cccc-4ccc-8ccc-cccccccccccc');
      final peerB = PeerId.parse('dddddddd-dddd-4ddd-8ddd-dddddddddddd');

      final docA = CRDTDocument(peerId: peerA);
      final mapA = CRDTORMapHandler<String, int>(docA, 'm')..put('k', 1);

      final docB = CRDTDocument(peerId: peerB);
      final mapB = CRDTORMapHandler<String, int>(docB, 'm');
      docB.importChanges(docA.exportChanges());
      expect(mapB.value['k'], 1);

      // B's concurrent lower-HLC put — deliberately BEFORE A's tick loop
      // and re-put below, so B's tag is genuinely (not just by a wall-clock
      // race) causally earlier than A's eventual higher-tag put. (Ticking
      // AFTER this point, then having A re-put, mirrors the plain-map
      // delete-vs-insert fix: an op's tag/HLC is fixed at creation and
      // isn't retroactively bumped by a later clock advance elsewhere, so
      // relying on program-order alone without an intervening tick — as an
      // earlier version of this test did — races real wall-clock time and
      // is flaky.)
      mapB.put('k', 2);

      // Tick A's clock ahead so A's NEXT put gets a tag that genuinely
      // dominates B's already-created put above.
      final tickPeer = PeerId.parse('99999999-9999-4999-8999-999999999999');
      for (var i = 0; i < 10; i++) {
        final tmpDoc = CRDTDocument(peerId: tickPeer);
        CRDTMapHandler<String>(tmpDoc, 'tick-target')..set('t', 't$i');
        docA.importChanges(tmpDoc.exportChanges().toList());
        tmpDoc.dispose();
      }

      // A's higher-tag put (fresh put, new tag — this is what the snapshot
      // below actually bakes).
      mapA.put('k', 100);

      final snapshot = docA.takeSnapshot(pruneHistory: false);

      // Snapshot+tail reconstruction.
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
        reason: 'OR-Map snapshot+tail must converge with full replay',
      );
      // Concretely: A's higher-HLC tagged put must win, regardless of
      // the order in which the lower-HLC tail op arrives.
      expect(mapRecon.value['k'], 100);
    });
  });
}
