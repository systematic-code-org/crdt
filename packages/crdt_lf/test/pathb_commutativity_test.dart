// Path B — commutative Fugue apply via deterministic sibling ordering.
//
// Proves that ordering same-parent, same-side siblings by their element ID's
// *sender* (replicaID) — the Fugue rule from Weidner et al. "The Art of the
// Fugue" (arXiv:2305.00583), reference impl `fugue-simple`'s
// `Tree.insertIntoSiblings` — makes FugueTree application COMMUTATIVE:
// convergence no longer depends on replay order, snapshot baselines, or any
// stability gate.
//
// The five acceptance checks map to the spike's Step 3:
//   1. Commutativity (no snapshot): apply concurrent ops in multiple orders.
//   2. Head-snapshot control flips to CONVERGE (the money test).
//   3. Non-interleaving preserved (AAA/BBB never interleave).
//   4. update() order-independence.
//   5. (covered by `dart test` on the full suite — see the verdict report.)
import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

const handlerId = 't';

// Fixed peer ids for reproducibility (valid UUID v4).
final pSeed = PeerId.parse('11111111-1111-4111-8111-111111111111');
final pA = PeerId.parse('22222222-2222-4222-8222-222222222222');
final pB = PeerId.parse('33333333-3333-4333-8333-333333333333');
final pC = PeerId.parse('66666666-6666-4666-8666-666666666666');

/// Builds a doc seeded from [seed], returns the changes for a single
/// concurrent op applied on top of the seed (exported as the tail).
List<Change> concurrentOp({
  required PeerId peer,
  required List<Change> seed,
  required void Function(CRDTFugueTextHandler h) edit,
}) {
  final doc = CRDTDocument(peerId: peer);
  final text = CRDTFugueTextHandler(doc, handlerId);
  doc.importChanges(seed);
  final before = doc.version;
  edit(text);
  return doc.exportChanges(from: before);
}

/// Applies [ops] (each a list of changes) in the given [order] on a fresh doc
/// seeded from [seed], returns the resulting text value.
String applyInOrder({
  required List<Change> seed,
  required List<List<Change>> ops,
  required List<int> order,
  PeerId? peer,
}) {
  final doc = CRDTDocument(peerId: peer ?? PeerId.generate());
  final text = CRDTFugueTextHandler(doc, handlerId);
  doc.importChanges(seed);
  for (final i in order) {
    doc.importChanges(ops[i]);
  }
  return text.value;
}

List<Change> seedText(String s) {
  final doc = CRDTDocument(peerId: pSeed);
  CRDTFugueTextHandler(doc, handlerId).insert(0, s);
  return doc.exportChanges();
}

void main() {
  // ==========================================================================
  // 1. Commutativity (no snapshot anywhere).
  // ==========================================================================
  group('1. commutativity — apply order independence (no snapshot)', () {
    test('single-char concurrent inserts at the same position', () {
      final seed = seedText('seed');
      final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(4, 'A'));
      final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(4, 'B'));
      final opC = concurrentOp(peer: pC, seed: seed, edit: (h) => h.insert(4, 'C'));
      final ops = [opA, opB, opC];

      final orders = [
        [0, 1, 2],
        [2, 1, 0],
        [1, 0, 2],
        [1, 2, 0],
        [2, 0, 1],
        [0, 2, 1],
      ];
      final results = orders.map((o) => applyInOrder(seed: seed, ops: ops, order: o)).toSet();
      // ignore: avoid_print
      print('1a: results across ${orders.length} orders => $results');
      expect(results.length, 1, reason: 'all apply orders converge');
      final v = results.single;
      expect(v.startsWith('seed'), isTrue);
      for (final c in ['A', 'B', 'C']) {
        expect(v, contains(c));
      }
    });

    test('multi-char concurrent runs at the same position', () {
      final seed = seedText('seed');
      final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(4, 'AAA'));
      final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(4, 'BBB'));
      final ops = [opA, opB];
      final orders = [
        [0, 1],
        [1, 0],
      ];
      final results = orders.map((o) => applyInOrder(seed: seed, ops: ops, order: o)).toSet();
      // ignore: avoid_print
      print('1b: results => $results');
      expect(results.length, 1);
    });

    test('concurrent inserts at DIFFERENT positions', () {
      final seed = seedText('abcd');
      final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(0, 'X'));
      final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(2, 'Y'));
      final opC = concurrentOp(peer: pC, seed: seed, edit: (h) => h.insert(4, 'Z'));
      final ops = [opA, opB, opC];
      final orders = [
        [0, 1, 2],
        [2, 1, 0],
        [1, 2, 0],
        [0, 2, 1],
      ];
      final results = orders.map((o) => applyInOrder(seed: seed, ops: ops, order: o)).toSet();
      // ignore: avoid_print
      print('1c: results => $results');
      expect(results.length, 1);
    });

    test('convergence matches full canonical replay (ground truth)', () {
      final seed = seedText('seed');
      final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(4, ' A'));
      final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(4, ' B'));

      final ground = CRDTDocument(peerId: PeerId.generate());
      final tg = CRDTFugueTextHandler(ground, handlerId);
      ground.importChanges([...seed, ...opA, ...opB]);

      final rev = applyInOrder(seed: seed, ops: [opA, opB], order: [1, 0]);
      expect(rev, equals(tg.value));
    });
  });

  // ==========================================================================
  // 2. Head-snapshot control flips to CONVERGE (the money test).
  //    A snapshot baked over one concurrent op; the other appended as the tail.
  //    Under Path B it converges to full replay regardless of which op is baked.
  // ==========================================================================
  test('2. head-snapshot control converges (no stable cut needed)', () {
    final seed = seedText('seed');
    final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(4, ' A'));
    final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(4, ' B'));

    // Ground truth: full replay, no snapshot.
    final ground = CRDTDocument(peerId: PeerId.generate());
    final tg = CRDTFugueTextHandler(ground, handlerId);
    ground.importChanges([...seed, ...opA, ...opB]);
    final groundValue = tg.value;

    // Bake EACH op in turn into a head snapshot, apply the OTHER as the tail.
    for (final baked in [
      ['A', opA, opB],
      ['B', opB, opA],
    ]) {
      final bakedOp = baked[1] as List<Change>;
      final tailOp = baked[2] as List<Change>;

      final headDoc = CRDTDocument(peerId: PeerId.generate());
      CRDTFugueTextHandler(headDoc, handlerId);
      headDoc.importChanges([...seed, ...bakedOp]);
      final sHead = headDoc.takeSnapshot(pruneHistory: false);

      final recon = CRDTDocument(peerId: PeerId.generate());
      final tr = CRDTFugueTextHandler(recon, handlerId);
      expect(recon.importSnapshot(sHead), isTrue);
      recon.importChanges(tailOp);

      // ignore: avoid_print
      print('2: baked=${baked[0]} recon="${tr.value}" ground="$groundValue"');
      expect(tr.value, equals(groundValue),
          reason: 'head-snapshot baseline converges to full replay under Path B');
    }
  });

  // ==========================================================================
  // 3. Non-interleaving preserved (the regression guard).
  // ==========================================================================
  group('3. non-interleaving preserved', () {
    test('AAA / BBB at the same spot never interleave; both replicas agree', () {
      // Two replicas each build on the same seed and insert a run at index 0.
      final seed = seedText('');
      final aOnly = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(0, 'AAA'));
      final bOnly = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(0, 'BBB'));

      final r1 = applyInOrder(seed: seed, ops: [aOnly, bOnly], order: [0, 1]);
      final r2 = applyInOrder(seed: seed, ops: [aOnly, bOnly], order: [1, 0]);
      // ignore: avoid_print
      print('3: r1="$r1" r2="$r2"');
      expect(r1, equals(r2), reason: 'order independent');
      expect(r1 == 'AAABBB' || r1 == 'BBBAAA', isTrue,
          reason: 'contiguous runs, never interleaved: got "$r1"');
    });

    test('three concurrent multi-char runs stay contiguous in every order', () {
      final seed = seedText('X');
      final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.insert(1, 'aaa'));
      final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.insert(1, 'bbb'));
      final opC = concurrentOp(peer: pC, seed: seed, edit: (h) => h.insert(1, 'ccc'));
      final ops = [opA, opB, opC];
      final orders = [
        [0, 1, 2],
        [2, 1, 0],
        [1, 2, 0],
        [2, 0, 1],
      ];
      final results = orders.map((o) => applyInOrder(seed: seed, ops: ops, order: o)).toSet();
      // ignore: avoid_print
      print('3b: results => $results');
      expect(results.length, 1);
      final v = results.single;
      // Each run must appear as a contiguous block.
      for (final run in ['aaa', 'bbb', 'ccc']) {
        expect(v.contains(run), isTrue, reason: '$run contiguous in "$v"');
      }
    });
  });

  // ==========================================================================
  // 4. update() order-independence.
  // ==========================================================================
  test('4. concurrent update() converges regardless of apply order', () {
    final seed = seedText('Hello World');
    final opA = concurrentOp(peer: pA, seed: seed, edit: (h) => h.update(6, 'Brave'));
    final opB = concurrentOp(peer: pB, seed: seed, edit: (h) => h.update(0, 'Howdy'));
    final ops = [opA, opB];
    final orders = [
      [0, 1],
      [1, 0],
    ];
    final results = orders.map((o) => applyInOrder(seed: seed, ops: ops, order: o)).toSet();
    // ignore: avoid_print
    print('4: results => $results');
    expect(results.length, 1, reason: 'concurrent updates converge in any order');
  });
}
