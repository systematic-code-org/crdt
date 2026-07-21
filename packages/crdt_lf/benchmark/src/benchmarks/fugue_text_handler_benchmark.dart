import 'dart:math';

import 'package:crdt_lf/crdt_lf.dart';
import '../common/handler_benchmark.dart';

/// [BaseHandlerOperationsBenchmark] for [CRDTFugueTextHandler].
class FugueTextHandlerOperationsBenchmark
    extends BaseHandlerOperationsBenchmark<CRDTFugueTextHandler> {
  FugueTextHandlerOperationsBenchmark({
    required super.useIncrementalCacheUpdate,
    super.operationsCount,
  }) : super(
          handlerName: 'CRDTFugueTextHandler',
          handlerFactory: (document) => CRDTFugueTextHandler(document, 'text'),
        );

  @override
  String getHandlerValue(CRDTFugueTextHandler handler) => handler.value;

  @override
  List<HandlerOperation<CRDTFugueTextHandler>> generateOperations(
    int count,
  ) {
    final random = Random(42);
    final operations = <HandlerOperation<CRDTFugueTextHandler>>[];
    const sampleTexts = ['Hello ', 'World! ', 'CRDT ', 'Fugue ', 'Text '];
    final types = ['insert', 'update', 'delete'];

    // A fresh handler is created for each benchmark run(), and every run
    // replays this same operation list from empty, so the simulated length
    // below tracks what the real handler's length will be at that point in
    // the sequence without needing a handler instance at generation time.
    var simulatedLength = 0;

    for (var i = 0; i < count; i++) {
      final type = types[random.nextInt(types.length)];
      final len = simulatedLength;
      switch (type) {
        case 'insert':
          final idx = len == 0 ? 0 : random.nextInt(len);
          final text = sampleTexts[random.nextInt(5)];
          simulatedLength += text.length;
          operations.add((handler) => handler.insert(idx, text));
          break;
        case 'update':
          if (len > 0) {
            final idx = random.nextInt(len);
            operations.add((handler) => handler.update(idx, 'Z'));
          } else {
            simulatedLength += sampleTexts[0].length;
            operations.add((handler) => handler.insert(0, sampleTexts[0]));
          }
          break;
        case 'delete':
          if (len > 0) {
            final idx = random.nextInt(len);
            final deleteCount = min(5, len - idx);
            final actualCount = deleteCount > 0 ? deleteCount : 1;
            simulatedLength -= actualCount;
            operations.add(
              (handler) => handler.delete(idx, actualCount),
            );
          } else {
            simulatedLength += sampleTexts[0].length;
            operations.add((handler) => handler.insert(0, sampleTexts[0]));
          }
          break;
      }
    }
    return operations;
  }
}

void main() {
  // Deviation from the original 1000-op default: BaseHandlerOperationsBenchmark
  // (report()/measure()) recalibrates by calling run() repeatedly without
  // ever resetting handler state, and Fugue's current (pre-Phase-C) per-op
  // cost is O(current document length) on BOTH cache paths, not just cold.
  // At 1000 ops this was projected to take hours. Reducing to 100 ops does
  // NOT eliminate the unbounded growth (smaller batches just mean more
  // calibration iterations before the harness's time threshold is hit) --
  // it still takes ~70s (incremental) / ~470s (cold) to complete, it's just
  // no longer effectively unbounded. See baseline doc for actual numbers.
  FugueTextHandlerOperationsBenchmark(
    useIncrementalCacheUpdate: true,
    operationsCount: 100,
  ).report();
  FugueTextHandlerOperationsBenchmark(
    useIncrementalCacheUpdate: false,
    operationsCount: 100,
  ).report();
}