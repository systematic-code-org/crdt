// Tier-2 convergence spike.
//
// Proves that the two orthogonal snapshot-reconstruction defects are fixed by
// the combination of:
//   * FIX 1 — a FAITHFUL Fugue snapshot (retains tombstones + parent/side
//     topology; `getSnapshotState` now serialises the whole `FugueTree`).
//   * FIX 2 — STABLE-CUT reconstruction discipline: snapshot at a causally
//     stable prefix so that ALL concurrent ops fall in the replayed tail (the
//     ops NOT covered by the snapshot version vector), where full canonical
//     replay (`operations().sorted()`) orders them correctly.
//
// Reconstruction is modelled exactly the way an app does it:
//   fresh CRDTDocument  ->  importSnapshot(S)  ->  importChanges(uncovered tail)
//
// `_internalApplyChange` accepts a change whose deps are absent from the DAG as
// long as they are `_dependenciesCoveredBySnapshot` — so a fresh doc seeded from
// a snapshot can legitimately apply the uncovered tail.
import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

// Fixed peer ids for reproducibility.
final pSeed = PeerId.parse('11111111-1111-4111-8111-111111111111');
final pA = PeerId.parse('22222222-2222-4222-8222-222222222222');
final pB = PeerId.parse('33333333-3333-4333-8333-333333333333');
final pR = PeerId.parse('44444444-4444-4444-8444-444444444444');
final pG = PeerId.parse('55555555-5555-4555-8555-555555555555');
final pC = PeerId.parse('66666666-6666-4666-8666-666666666666');
final pE = PeerId.parse('77777777-7777-4777-8777-777777777777');

const handlerId = 't';

void main() {
  // ==========================================================================
  // Test A — Row C (concurrency) converges from a STABLE-CUT snapshot, while
  // the HEAD-snapshot control still diverges.
  // ==========================================================================
  test('A: stable-cut snapshot converges; head-snapshot control diverges', () {
    // 1. Shared stable base: "seed".
    final seedDoc = CRDTDocument(peerId: pSeed);
    final seedText = CRDTFugueTextHandler(seedDoc, handlerId);
    seedText.insert(0, 'seed');
    final seedChanges = seedDoc.exportChanges();

    // 2. Snapshot at the STABLE "seed" prefix (no concurrency baked in).
    //    pruneHistory:false keeps seedDoc usable; we only need the bytes + VV.
    final sSeed = seedDoc.takeSnapshot(pruneHistory: false);

    // 3. Two CONCURRENT ops, each unaware of the other, both built on "seed".
    final docA = CRDTDocument(peerId: pA);
    final textA = CRDTFugueTextHandler(docA, handlerId);
    docA.importChanges(seedChanges);
    final vBeforeA = docA.version;
    textA.insert(4, ' A'); // append after "seed"
    final chA = docA.exportChanges(from: vBeforeA);

    final docB = CRDTDocument(peerId: pB);
    final textB = CRDTFugueTextHandler(docB, handlerId);
    docB.importChanges(seedChanges);
    final vBeforeB = docB.version;
    textB.insert(4, ' B'); // append after "seed"
    final chB = docB.exportChanges(from: vBeforeB);

    expect(chA.length, 1);
    expect(chB.length, 1);

    // 5. R2 — ground truth: full replay, no snapshot.
    final docR2 = CRDTDocument(peerId: pG);
    final textR2 = CRDTFugueTextHandler(docR2, handlerId);
    docR2.importChanges([...seedChanges, ...chA, ...chB]);
    final r2 = textR2.value;

    // 4. R1 — stable-cut reconstruction: fresh doc, seed snapshot, FULL tail.
    final docR1 = CRDTDocument(peerId: pR);
    final textR1 = CRDTFugueTextHandler(docR1, handlerId);
    expect(docR1.importSnapshot(sSeed), isTrue);
    docR1.importChanges([...chA, ...chB]);
    final r1 = textR1.value;

    // ignore: avoid_print
    print('A: R1(stable-cut)="$r1"  R2(full-replay)="$r2"');

    // 6. CONVERGES — both concurrent ops are in the replayed tail.
    expect(r1, equals(r2),
        reason: 'stable-cut: concurrent ops replayed canonically in the tail');
    expect(r1.contains('A') && r1.contains('B'), isTrue);

    // 7. Head-snapshot control — a HEAD snapshot that BAKES one concurrent op,
    //    then applies the other as the lone tail. Under the OLD append-order
    //    sibling rule this DIVERGED (the frozen baseline froze the baked op's
    //    application-order position, and the tail op appended after it,
    //    contradicting full replay). Under Path B (deterministic sender-ordered
    //    siblings) it now CONVERGES: the tail op lands in its canonical
    //    sender-ordered slot regardless of the baked baseline, so the
    //    stable-cut discipline is no longer required for correctness.
    //    We still bake the canonically-LAST op and apply the canonically-FIRST
    //    as the tail, so the baseline order maximally contradicts full replay.
    final tailSorted = [...chA, ...chB].sorted();
    final firstCh = tailSorted.first; // applied first in full replay
    final lastCh = tailSorted.last; // applied last in full replay
    final lastIsB = lastCh.id.peerId == pB;

    // Build a head doc holding seed + the canonically-LAST op only.
    final headDoc = CRDTDocument(peerId: PeerId.generate());
    CRDTFugueTextHandler(headDoc, handlerId);
    headDoc.importChanges([...seedChanges, if (lastIsB) ...chB else ...chA]);
    final sHead = headDoc.takeSnapshot(pruneHistory: false);

    // Reconstruct R3 from the HEAD snapshot + the canonically-FIRST op tail.
    final docR3 = CRDTDocument(peerId: PeerId.generate());
    final textR3 = CRDTFugueTextHandler(docR3, handlerId);
    expect(docR3.importSnapshot(sHead), isTrue);
    docR3.importChanges([firstCh]);
    final r3 = textR3.value;

    // ignore: avoid_print
    print('A: R3(head-snapshot control)="$r3"  vs R2="$r2"');

    expect(r3, equals(r2),
        reason: 'Path B: deterministic sibling order — head-snapshot baseline '
            'no longer mis-orders the tail op; converges without a stable cut');
  });

  // ==========================================================================
  // Test B — Q2 tombstone-anchor. A tail op references a node that is a
  // TOMBSTONE inside the snapshot baseline. FIX 1 (faithful snapshot) retains
  // the tombstone + topology, so the tail op keeps its origin and no longer
  // teleports to document start. On the PRISTINE lossy snapshot this diverged
  // ("CA" vs ground "AC"); with FIX 1 it converges to "AC".
  // ==========================================================================
  test('B: tombstone-anchored tail op converges via faithful snapshot', () {
    // Stable prefix (causal chain, no concurrency): insert "AB", delete "B".
    final author = CRDTDocument(peerId: pA);
    final tAuthor = CRDTFugueTextHandler(author, handlerId);
    tAuthor.insert(0, 'AB');
    final insertChanges = author.exportChanges(); // creates a, b
    final vAfterInsert = author.version;
    tAuthor.delete(1, 1); // tombstone b ("B")
    final deleteChanges = author.exportChanges(from: vAfterInsert);
    expect(tAuthor.value, 'A');

    // Snapshot at the stable prefix -> baseline CONTAINS tombstone b.
    final sStable = author.takeSnapshot(pruneHistory: false);

    // Concurrent op: replica saw only the insert; inserts "C" after "B".
    // Its leftOrigin is node b (still visible on that replica) -> concurrent
    // with the delete.
    final concurrent = CRDTDocument(peerId: pC);
    final tConcurrent = CRDTFugueTextHandler(concurrent, handlerId);
    concurrent.importChanges(insertChanges);
    final vBeforeC = concurrent.version;
    tConcurrent.insert(2, 'C'); // origin = b
    final chC = concurrent.exportChanges(from: vBeforeC);

    // Ground truth: full replay of all three ops, no snapshot.
    final ground = CRDTDocument(peerId: pG);
    final tGround = CRDTFugueTextHandler(ground, handlerId);
    ground
      ..importChanges(insertChanges)
      ..importChanges(deleteChanges)
      ..importChanges(chC);
    final groundValue = tGround.value;

    // Stable-cut reconstruction: fresh doc -> importSnapshot -> tail op.
    final recon = CRDTDocument(peerId: pR);
    final tRecon = CRDTFugueTextHandler(recon, handlerId);
    expect(recon.importSnapshot(sStable), isTrue);
    recon.importChanges(chC);
    final reconValue = tRecon.value;

    // ignore: avoid_print
    print('B: ground="$groundValue"  recon(faithful snap)="$reconValue"');

    expect(groundValue, 'AC', reason: 'C sits after tombstoned B');
    expect(reconValue, equals(groundValue),
        reason: 'faithful snapshot retains tombstone b -> origin preserved');
    expect(reconValue, 'AC',
        reason: 'no teleport-to-start (pristine lossy snapshot gave "CA")');
  });

  // ==========================================================================
  // Test C — combined: a stable-cut baseline that CONTAINS a tombstone, plus
  // two concurrent tail ops, one of which anchors on the tombstone. Needs BOTH
  // fixes at once (faithful tombstone retention + tail-replayed concurrency).
  // ==========================================================================
  test('C: stable-cut baseline w/ tombstone + concurrent tail ops converge',
      () {
    // Stable prefix (causal chain): insert "AB", delete "B" (tombstone b).
    final author = CRDTDocument(peerId: pA);
    final tAuthor = CRDTFugueTextHandler(author, handlerId);
    tAuthor.insert(0, 'AB');
    final insertChanges = author.exportChanges();
    final vAfterInsert = author.version;
    tAuthor.delete(1, 1); // tombstone b
    final deleteChanges = author.exportChanges(from: vAfterInsert);

    // Snapshot at the stable prefix -> baseline CONTAINS tombstone b.
    final sStable = author.takeSnapshot(pruneHistory: false);

    // Concurrent tail op 1 (replica C): saw only insert; "C" anchored on b.
    final docC = CRDTDocument(peerId: pC);
    final tC = CRDTFugueTextHandler(docC, handlerId);
    docC.importChanges(insertChanges);
    final vBeforeC = docC.version;
    tC.insert(2, 'C'); // origin = tombstone b
    final chC = docC.exportChanges(from: vBeforeC);

    // Concurrent tail op 2 (replica E): saw only insert; "E" at the front.
    final docE = CRDTDocument(peerId: pE);
    final tE = CRDTFugueTextHandler(docE, handlerId);
    docE.importChanges(insertChanges);
    final vBeforeE = docE.version;
    tE.insert(0, 'E'); // origin = null (left-child of root)
    final chE = docE.exportChanges(from: vBeforeE);

    // Ground truth: full replay of everything, no snapshot.
    final ground = CRDTDocument(peerId: pG);
    final tGround = CRDTFugueTextHandler(ground, handlerId);
    ground
      ..importChanges(insertChanges)
      ..importChanges(deleteChanges)
      ..importChanges(chC)
      ..importChanges(chE);
    final groundValue = tGround.value;

    // Stable-cut reconstruction: fresh doc -> importSnapshot -> BOTH tail ops.
    final recon = CRDTDocument(peerId: pR);
    final tRecon = CRDTFugueTextHandler(recon, handlerId);
    expect(recon.importSnapshot(sStable), isTrue);
    recon.importChanges([...chC, ...chE]);
    final reconValue = tRecon.value;

    // ignore: avoid_print
    print('C: ground="$groundValue"  recon(both fixes)="$reconValue"');

    expect(reconValue, equals(groundValue),
        reason: 'faithful tombstone (Fix 1) + tail-replayed concurrency (Fix 2)');
    // Sanity: B is tombstoned; the visible chars are E, A, C.
    expect(groundValue.contains('B'), isFalse);
    expect(reconValue.contains('E'), isTrue);
    expect(reconValue.contains('A'), isTrue);
    expect(reconValue.contains('C'), isTrue);
  });
}
