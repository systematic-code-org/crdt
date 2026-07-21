// Reference conformance tests for the Path-B Fugue ordering fork.
//
// PURPOSE
// Validate this fork's *sender-only* same-side sibling ordering against the
// AUTHORITATIVE Fugue sources: the paper "The Art of the Fugue: Minimizing
// Interleaving in Collaborative Text Editing" (Weidner, Gentle, Kleppmann,
// arXiv:2305.00583) and the reference implementation mweidner037/fugue
// (`fugue-simple/src/index.ts`).
//
// LICENSING / PROVENANCE
//   * Paper arXiv:2305.00583 — the interleaving *scenarios* (concurrent runs at
//     the same anchor, backward typing, N-author, delete-at-anchor) are facts /
//     algorithm behaviour and are re-derived here as ORIGINAL Dart. No
//     attribution burden.
//   * Reference impl `mweidner037/fugue` — root repo LICENSE is MIT
//     (Copyright (c) 2023 Matthew Weidner and Martin Kleppmann); `fugue-simple`
//     additionally declares Apache-2.0 in its package.json. Both permissive; no
//     copyleft. The EXPECTED OUTPUT STRINGS below were produced by an
//     independent, dependency-free port of `fugue-simple`'s `Tree` +
//     `insertOne`/`deleteOne` (an oracle we ran in Node). Input-scenario +
//     expected-output is factual data; every assertion here is our own Dart.
//   * No verbatim reference *test code* is copied (the reference repo ships no
//     test suite). Nothing GPL/AGPL is involved.
//
// PEER-ID MAPPING (oracle sender  ->  fork PeerId)
// The reference orders same-side siblings ascending by `id.sender` (a raw
// string). This fork orders them ascending by `PeerId.compareTo`, i.e. by the
// UUID string. Only the RELATIVE order of the peers in a scenario affects the
// resulting tree, so we choose UUIDs whose lexicographic order matches the
// oracle's sender order:
//     oracle "A" / base  -> p1  (…0001, smallest)
//     oracle "B"         -> p2  (…0002)
//     oracle "C"         -> p3  (…0003)
//                           p4  (…0004) for the 4th distinct author
// Distinct peers get distinct UUIDs to avoid element-ID (sender,counter)
// collisions across concurrent authors.

import 'dart:math';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

// Ordered peer ids: p1 < p2 < p3 < p4 lexicographically.
final p1 = PeerId.parse('00000000-0000-4000-8000-000000000001');
final p2 = PeerId.parse('00000000-0000-4000-8000-000000000002');
final p3 = PeerId.parse('00000000-0000-4000-8000-000000000003');
final p4 = PeerId.parse('00000000-0000-4000-8000-000000000004');

/// Fully connect every doc: import every doc's changes into every other doc.
/// `importChanges` is idempotent and DAG-ordered, so a single all-to-all pass
/// converges regardless of authoring order.
void syncAll(List<CRDTDocument> docs) {
  final all = <Change>[];
  for (final d in docs) {
    all.addAll(d.exportChanges());
  }
  for (final d in docs) {
    d.importChanges(all);
  }
}

/// Types [str] BACKWARD at [anchor]: each char inserted at the same index so the
/// run reads left-to-right but was authored right-to-left (the classic
/// interleaving stressor). Typing "abc" backward => insert 'c','b','a' at anchor.
void insertBackward(CRDTFugueTextHandler h, int anchor, String str) {
  for (var i = str.length - 1; i >= 0; i--) {
    h.insert(anchor, str[i]);
  }
}

void main() {
  group('Fugue reference conformance (arXiv:2305.00583 + fugue-simple)', () {
    // ---- S1: classic forward interleaving anomaly, empty base ----
    // Paper §"interleaving anomaly": two replicas concurrently insert a run at
    // the same position; a naive list CRDT interleaves the characters. Fugue
    // must keep each run contiguous. Oracle expected: "abcxyz" (p1 < p2).
    test('S1 concurrent forward runs at same position are not interleaved', () {
      final d1 = CRDTDocument(peerId: p1);
      final d2 = CRDTDocument(peerId: p2);
      final t1 = CRDTFugueTextHandler(d1, 'text');
      final t2 = CRDTFugueTextHandler(d2, 'text');

      t1.insert(0, 'abc'); // p1 forward
      t2.insert(0, 'xyz'); // p2 forward, concurrent

      syncAll([d1, d2]);

      expect(t1.value, equals(t2.value), reason: 'must converge');
      expect(t1.value, equals('abcxyz'), reason: 'oracle ground-truth');
      // Contiguity == non-interleaving (distinct-char runs).
      expect(t1.value, contains('abc'));
      expect(t1.value, contains('xyz'));
    });

    // ---- S1b: forward runs at same anchor inside a shared base ----
    // Oracle expected: "Helloabcxyz".
    test('S1b concurrent forward runs after shared "Hello" not interleaved', () {
      final dBase = CRDTDocument(peerId: p1);
      final tBase = CRDTFugueTextHandler(dBase, 'text')..insert(0, 'Hello');

      final dA = CRDTDocument(peerId: p2);
      final dB = CRDTDocument(peerId: p3);
      final tA = CRDTFugueTextHandler(dA, 'text');
      final tB = CRDTFugueTextHandler(dB, 'text');
      dA.importChanges(dBase.exportChanges());
      dB.importChanges(dBase.exportChanges());
      expect(tA.value, 'Hello');
      expect(tB.value, 'Hello');

      tA.insert(5, 'abc'); // p2 appends
      tB.insert(5, 'xyz'); // p3 appends, concurrent

      syncAll([dBase, dA, dB]);

      expect(tA.value, equals(tB.value));
      expect(tBase.value, equals(tA.value));
      expect(tA.value, equals('Helloabcxyz'), reason: 'oracle ground-truth');
      expect(tA.value, contains('abc'));
      expect(tA.value, contains('xyz'));
    });

    // ---- S2: backward typing vs forward typing ----
    // Backward typing breaks many list CRDTs (LSEQ/Logoot). Fugue keeps the
    // backward-typed run contiguous. Oracle expected: "abcxyz".
    test('S2 backward-typed run stays contiguous vs concurrent forward run', () {
      final d1 = CRDTDocument(peerId: p1);
      final d2 = CRDTDocument(peerId: p2);
      final t1 = CRDTFugueTextHandler(d1, 'text');
      final t2 = CRDTFugueTextHandler(d2, 'text');

      insertBackward(t1, 0, 'abc'); // p1 types right-to-left, reads "abc"
      expect(t1.value, 'abc');
      t2.insert(0, 'xyz'); // p2 forward, concurrent

      syncAll([d1, d2]);

      expect(t1.value, equals(t2.value));
      expect(t1.value, equals('abcxyz'), reason: 'oracle ground-truth');
      expect(t1.value, contains('abc'), reason: 'backward run contiguous');
      expect(t1.value, contains('xyz'));
    });

    // ---- S2b: both runs typed backward ----
    // Oracle expected: "abcxyz".
    test('S2b two concurrent backward-typed runs not interleaved', () {
      final d1 = CRDTDocument(peerId: p1);
      final d2 = CRDTDocument(peerId: p2);
      final t1 = CRDTFugueTextHandler(d1, 'text');
      final t2 = CRDTFugueTextHandler(d2, 'text');

      insertBackward(t1, 0, 'abc');
      insertBackward(t2, 0, 'xyz');
      expect(t1.value, 'abc');
      expect(t2.value, 'xyz');

      syncAll([d1, d2]);

      expect(t1.value, equals(t2.value));
      expect(t1.value, equals('abcxyz'), reason: 'oracle ground-truth');
      expect(t1.value, contains('abc'));
      expect(t1.value, contains('xyz'));
    });

    // ---- S3: three concurrent authors at the same position ----
    // Oracle expected: "Hi-A1--B2--C3-" (runs ordered p2 < p3 < p4).
    test('S3 three concurrent authors at same position, deterministic order',
        () {
      final dBase = CRDTDocument(peerId: p1);
      final tBase = CRDTFugueTextHandler(dBase, 'text')..insert(0, 'Hi');

      final dA = CRDTDocument(peerId: p2);
      final dB = CRDTDocument(peerId: p3);
      final dC = CRDTDocument(peerId: p4);
      final tA = CRDTFugueTextHandler(dA, 'text');
      final tB = CRDTFugueTextHandler(dB, 'text');
      final tC = CRDTFugueTextHandler(dC, 'text');
      for (final d in [dA, dB, dC]) {
        d.importChanges(dBase.exportChanges());
      }

      tA.insert(2, '-A1-');
      tB.insert(2, '-B2-');
      tC.insert(2, '-C3-');

      syncAll([dBase, dA, dB, dC]);

      expect(tA.value, equals(tB.value));
      expect(tB.value, equals(tC.value));
      expect(tBase.value, equals(tA.value));
      expect(tA.value, equals('Hi-A1--B2--C3-'), reason: 'oracle ground-truth');
      expect(tA.value, contains('-A1-'));
      expect(tA.value, contains('-B2-'));
      expect(tA.value, contains('-C3-'));
    });

    // ---- S4: convergence under many random import orders (fixed seeds) ----
    // Oracle expected canonical: "XShared A-edit B-edit"; all orders equal.
    test('S4 converges to oracle string under many random import orders', () {
      // Author the ops on separate docs, collect all changes, then replay in
      // many shuffled orders into fresh docs.
      final dBase = CRDTDocument(peerId: p1);
      CRDTFugueTextHandler(dBase, 'text').insert(0, 'Shared');
      final baseChanges = dBase.exportChanges();

      final dA = CRDTDocument(peerId: p2);
      final dB = CRDTDocument(peerId: p3);
      final dC = CRDTDocument(peerId: p4);
      final tA = CRDTFugueTextHandler(dA, 'text');
      final tB = CRDTFugueTextHandler(dB, 'text');
      final tC = CRDTFugueTextHandler(dC, 'text');
      for (final d in [dA, dB, dC]) {
        d.importChanges(baseChanges);
      }

      tA.insert(6, ' A-edit'); // p2 forward at end
      insertBackward(tB, 6, ' B-edit'); // p3 backward at end
      tC.insert(0, 'X'); // p4 at front

      final allChanges = <Change>[
        ...baseChanges,
        ...dA.exportChanges(),
        ...dB.exportChanges(),
        ...dC.exportChanges(),
      ];

      const expected = 'XShared A-edit B-edit';
      for (final seed in [1, 7, 42, 1337, 2024]) {
        final shuffled = List<Change>.of(allChanges)..shuffle(Random(seed));
        final d = CRDTDocument(peerId: PeerId.generate());
        final t = CRDTFugueTextHandler(d, 'text');
        d.importChanges(shuffled);
        expect(t.value, equals(expected),
            reason: 'seed=$seed must match oracle ground-truth');
      }
    });

    // ---- S5: interleaving with a delete/tombstone at the anchor ----
    // base "aXc"; p2 deletes 'X' then inserts "111" where X was; p3 (still
    // seeing X) inserts "222" at the same index. Oracle expected: "a111222c".
    test('S5 concurrent inserts around a deleted anchor not interleaved', () {
      final dBase = CRDTDocument(peerId: p1);
      final tBase = CRDTFugueTextHandler(dBase, 'text')..insert(0, 'aXc');

      final dA = CRDTDocument(peerId: p2);
      final dB = CRDTDocument(peerId: p3);
      final tA = CRDTFugueTextHandler(dA, 'text');
      final tB = CRDTFugueTextHandler(dB, 'text');
      dA.importChanges(dBase.exportChanges());
      dB.importChanges(dBase.exportChanges());

      tA
        ..delete(1, 1) // delete 'X' -> "ac"
        ..insert(1, '111'); // -> "a111c"
      tB.insert(1, '222'); // p3 still sees "aXc", inserts before X

      syncAll([dBase, dA, dB]);

      expect(tA.value, equals(tB.value));
      expect(tBase.value, equals(tA.value));
      expect(tA.value, equals('a111222c'), reason: 'oracle ground-truth');
      expect(tA.value, contains('111'));
      expect(tA.value, contains('222'));
      expect(tA.value, isNot(contains('X')), reason: 'X tombstoned');
    });
  });
}
