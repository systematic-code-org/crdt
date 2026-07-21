import 'dart:math';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

/// A deterministic edit script: applied identically to any handler regardless
/// of runtime cache state, so two handlers stay in lockstep.
typedef Edit = void Function(CRDTFugueTextHandler h);

List<Edit> buildScript(int seed, int steps) {
  final rnd = Random(seed);
  const words = ['foo ', 'bar ', 'baz ', 'qux ', 'lorem ', 'ipsum '];
  final script = <Edit>[];
  for (var i = 0; i < steps; i++) {
    final roll = rnd.nextInt(10);
    final word = words[rnd.nextInt(words.length)];
    final posFrac = rnd.nextDouble();
    final delFrac = rnd.nextDouble();
    final delLen = rnd.nextInt(4) + 1;
    if (roll < 6) {
      script.add((h) => h.insert((posFrac * h.length).floor(), word));
    } else if (roll < 8 && seed >= 0) {
      script.add((h) {
        if (h.length == 0) return;
        final idx = (delFrac * h.length).floor().clamp(0, h.length - 1);
        final count = min(delLen, h.length - idx);
        h.delete(idx, count);
      });
    } else {
      script.add((h) {
        if (h.length == 0) return;
        final idx = (posFrac * h.length).floor().clamp(0, h.length - 1);
        h.update(idx, 'Z');
      });
    }
  }
  return script;
}

String runScript(List<Edit> script, {required bool incremental}) {
  final doc = CRDTDocument(peerId: PeerId.generate());
  final h = CRDTFugueTextHandler(doc, 'text')
    ..useIncrementalCacheUpdate = incremental;
  for (final edit in script) {
    edit(h);
  }
  return h.value;
}

void main() {
  group('CRDTFugueTextHandler differential oracle', () {
    test('incremental cache path == cold recompute path (30 seeds)', () {
      for (var seed = 0; seed < 30; seed++) {
        final script = buildScript(seed, 40);
        final warm = runScript(script, incremental: true);
        final cold = runScript(script, incremental: false);
        expect(warm, cold, reason: 'seed $seed: warm/cold cache diverged');
      }
    });

    test('random two-peer sessions converge (30 seeds)', () {
      for (var seed = 0; seed < 30; seed++) {
        final doc1 = CRDTDocument(peerId: PeerId.generate());
        final doc2 = CRDTDocument(peerId: PeerId.generate());
        final h1 = CRDTFugueTextHandler(doc1, 'text');
        final h2 = CRDTFugueTextHandler(doc2, 'text');

        // Common base.
        h1.insert(0, 'seed base ');
        doc2.importChanges(doc1.exportChanges());

        // Divergent concurrent edits from independent scripts.
        for (final edit in buildScript(seed, 20)) {
          edit(h1);
        }
        for (final edit in buildScript(seed + 1000, 20)) {
          edit(h2);
        }

        // Full two-way sync.
        doc2.importChanges(doc1.exportChanges());
        doc1.importChanges(doc2.exportChanges());
        doc2.importChanges(doc1.exportChanges());

        expect(h1.value, h2.value, reason: 'seed $seed: peers diverged');
      }
    });
  });
}
