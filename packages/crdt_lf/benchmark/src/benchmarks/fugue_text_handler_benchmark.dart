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
  List<VoidCallback> generateOperations(
    CRDTFugueTextHandler handler,
    int count,
  ) {
    final random = Random(42);
    final operations = <VoidCallback>[];
    const sampleTexts = ['Hello ', 'World! ', 'CRDT ', 'Fugue ', 'Text '];
    final types = ['insert', 'update', 'delete'];

    for (var i = 0; i < count; i++) {
      final type = types[random.nextInt(types.length)];
      final len = handler.length;
      switch (type) {
        case 'insert':
          final idx = len == 0 ? 0 : random.nextInt(len);
          operations.add(
            () => handler.insert(idx, sampleTexts[random.nextInt(5)]),
          );
          break;
        case 'update':
          if (len > 0) {
            final idx = random.nextInt(len);
            operations.add(() => handler.update(idx, 'Z'));
          } else {
            operations.add(() => handler.insert(0, sampleTexts[0]));
          }
          break;
        case 'delete':
          if (len > 0) {
            final idx = random.nextInt(len);
            final count = min(5, len - idx);
            operations.add(() => handler.delete(idx, count > 0 ? count : 1));
          } else {
            operations.add(() => handler.insert(0, sampleTexts[0]));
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