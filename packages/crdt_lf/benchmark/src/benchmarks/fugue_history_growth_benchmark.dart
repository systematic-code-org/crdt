import 'package:crdt_lf/crdt_lf.dart';

/// Holds live length ~constant while accumulating edit history, then times a
/// fixed batch of inserts. If per-op cost scales with history (the bug), the
/// measured time grows across checkpoints even though live length does not.
///
/// The current (pre-Phase-C) Fugue implementation has O(history size) cost
/// per op, so building history up to a checkpoint costs roughly O(n^2) in
/// that checkpoint's op count. A wall-clock budget guards against a single
/// large checkpoint (e.g. 50000) consuming tens of minutes: once the budget
/// is spent, remaining checkpoints are skipped and reported as such rather
/// than silently running unbounded.
void main() {
  const checkpoints = [1000, 3000, 10000, 50000];
  const liveTarget = 2000; // chars kept roughly constant
  const timedBatch = 200; // inserts timed at each checkpoint
  const budget = Duration(minutes: 6);

  final budgetClock = Stopwatch()..start();

  print('# Fugue history-growth benchmark');
  print('| prior ops | live length | avg insert (µs) |');
  print('|---|---|---|');

  for (final priorOps in checkpoints) {
    if (budgetClock.elapsed > budget) {
      print('| $priorOps | SKIPPED | budget (${budget.inMinutes}min) exceeded '
          'at ${budgetClock.elapsed} |');
      continue;
    }

    final doc = CRDTDocument(peerId: PeerId.generate());
    final h = CRDTFugueTextHandler(doc, 'text');

    // Seed to the live target.
    h.insert(0, 'x' * liveTarget);

    // Churn: alternately delete then re-insert a chunk to grow history
    // (tombstones accumulate) while keeping live length ~constant.
    var applied = 0;
    var aborted = false;
    while (applied < priorOps) {
      if (applied % 500 == 0 && budgetClock.elapsed > budget) {
        aborted = true;
        break;
      }
      final pos = (applied * 7) % (h.length - 10);
      h.delete(pos, 5);
      h.insert(pos, 'abcde');
      applied += 2;
    }
    if (aborted) {
      print('| $priorOps | ABORTED at $applied ops | budget '
          '(${budget.inMinutes}min) exceeded at ${budgetClock.elapsed} |');
      break;
    }

    // Time a fixed batch of inserts at the current (bloated-history) state.
    final sw = Stopwatch()..start();
    for (var i = 0; i < timedBatch; i++) {
      final pos = (i * 13) % (h.length - 1);
      h.insert(pos, 'q');
    }
    sw.stop();

    final avgMicros = sw.elapsedMicroseconds / timedBatch;
    print('| $priorOps | ${h.length} | ${avgMicros.toStringAsFixed(1)} |');
  }
}
