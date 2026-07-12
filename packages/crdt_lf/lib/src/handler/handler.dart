import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';

/// A factory function that creates an operation from bytes.
typedef OperationFactory = Operation? Function(
  Uint8List operationBytes,
);

/// Abstract class for CRDT handlers
///
/// A handler is a component that manages the state of a specific
/// data structure in the CRDT system.
abstract class Handler<T>
    with DocumentConsumer, SnapshotProvider, CacheableStateProvider<T> {
  /// Creates a new handler for the given document
  Handler(this.doc) {
    doc.registerHandler(this);
  }

  /// The document that owns this handler
  final BaseCRDTDocument doc;

  /// The factory function that creates an operation from a payload
  OperationFactory get operationFactory;

  /// Cached insert type instances for this handler, used in operations.
  late final OperationType insertType = OperationType.insert(this);

  /// Cached delete type instances for this handler, used in operations.
  late final OperationType deleteType = OperationType.delete(this);

  /// Cached update type instances for this handler, used in operations.
  late final OperationType updateType = OperationType.update(this);

  /// During transaction consecutive operations can be compounded.
  ///
  /// By default, no compaction occurs and operations are returned as-is.
  ///
  /// Override this method to implement a compact algorithm.
  ///
  /// [accumulator] is the previous operation
  /// [current] is the current operation
  ///
  /// If [current] can be compounded with [accumulator],
  /// return the **new compounded** operation (union of the two).
  ///
  /// Otherwise, return `null`.
  Operation? compound(Operation accumulator, Operation current) => null;

  /// Returns the [Operation]s required by this consumer to compute its state.
  ///
  /// The [Operation]s are returned in the order they were applied.
  List<Operation> operations() {
    final changes = doc
        .exportChanges(
          fromVersionVector: snapshotVersionVector(),
        )
        .sorted(inplace: true);

    final operations = <Operation>[];
    for (final change in changes) {
      final operation = operationFactory(change.payloadBytes());
      if (operation != null) {
        // Thread the enclosing Change's HLC into the Operation so
        // HLC-aware handlers (see Operation.hlc) can compare it against
        // the per-key HLC currently recorded for the affected entry. This
        // is what makes snapshot+tail reconstruction convergent even when
        // the snapshot baseline does not carry per-key HLC for the
        // affected key (the F-D fix).
        operation.hlc = change.hlc;
        operation.author = change.author;
        operations.add(operation);
      }
    }

    return operations;
  }
}
