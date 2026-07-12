// Differential conformance fuzz: replay 300 randomized concurrent-edit scripts
// through this fork and assert its output matches the reference Fugue oracle
// (an independent, dependency-free port of mweidner037/fugue `fugue-simple`,
// MIT / Apache-2.0 — permissive) byte-for-byte after every sync round.
//
// The scripts + expected strings live in `fugue_reference_fixtures.json`,
// produced by scratchpad/oracle/gen_fixture.js. Input-scenario + expected-output
// is factual data; all replay/assertion code here is original. Any mismatch is a
// genuine divergence of the sender-only sibling rule from real Fugue.

import 'dart:convert';
import 'dart:io';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

// Ordered peer ids p1<p2<p3<p4 matching the oracle's ordered senders p1<p2<p3<p4.
final peerIds = <String, PeerId>{
  'p1': PeerId.parse('00000000-0000-4000-8000-000000000001'),
  'p2': PeerId.parse('00000000-0000-4000-8000-000000000002'),
  'p3': PeerId.parse('00000000-0000-4000-8000-000000000003'),
  'p4': PeerId.parse('00000000-0000-4000-8000-000000000004'),
};

File _fixtureFile() {
  // Resolve relative to this test file so it works regardless of cwd.
  final here = File.fromUri(Platform.script).path;
  for (final p in <String>[
    'test/fugue_reference_fixtures.json',
    '${Directory.current.path}/test/fugue_reference_fixtures.json',
    '${File(here).parent.path}/fugue_reference_fixtures.json',
  ]) {
    final f = File(p);
    if (f.existsSync()) return f;
  }
  throw StateError('fixture json not found (cwd=${Directory.current.path})');
}

void main() {
  final data = jsonDecode(_fixtureFile().readAsStringSync())
      as Map<String, dynamic>;
  final peers = (data['peers'] as List).cast<String>();
  final fixtures = (data['fixtures'] as List).cast<Map<String, dynamic>>();

  group('Fugue differential conformance (${fixtures.length} random scripts)',
      () {
    for (final fx in fixtures) {
      final seed = fx['seed'] as int;
      test('seed $seed matches reference oracle every round', () {
        final docs = <String, CRDTDocument>{};
        final handlers = <String, CRDTFugueTextHandler>{};
        for (final p in peers) {
          final d = CRDTDocument(peerId: peerIds[p]!);
          docs[p] = d;
          handlers[p] = CRDTFugueTextHandler(d, 'text');
        }

        final rounds = (fx['rounds'] as List).cast<List<dynamic>>();
        final expected = (fx['expected'] as List).cast<String>();

        for (var rd = 0; rd < rounds.length; rd++) {
          // Apply this round's ops concurrently (each to its own peer's doc).
          for (final opDyn in rounds[rd]) {
            final op = opDyn as Map<String, dynamic>;
            final h = handlers[op['peer'] as String]!;
            switch (op['kind'] as String) {
              case 'insertFwd':
                h.insert(op['anchor'] as int, op['text'] as String);
                break;
              case 'insertBack':
                final anchor = op['anchor'] as int;
                final text = op['text'] as String;
                for (var i = text.length - 1; i >= 0; i--) {
                  h.insert(anchor, text[i]);
                }
                break;
              case 'delete':
                h.delete(op['index'] as int, op['count'] as int);
                break;
              default:
                fail('unknown op kind ${op['kind']}');
            }
          }

          // Global sync (all-to-all), then every peer must equal the oracle.
          final all = <Change>[];
          for (final p in peers) {
            all.addAll(docs[p]!.exportChanges());
          }
          for (final p in peers) {
            docs[p]!.importChanges(all);
          }

          final want = expected[rd];
          for (final p in peers) {
            expect(handlers[p]!.value, equals(want),
                reason: 'seed $seed round $rd peer $p diverged from oracle');
          }
        }
      });
    }
  });
}
