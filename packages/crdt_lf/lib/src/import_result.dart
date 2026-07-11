import 'package:crdt_lf/src/operation/id.dart';

/// Describes the outcome of a batch import operation
/// ([CRDTDocument.importChanges] / [CRDTDocument.binaryImportChanges]).
///
/// Each incoming change falls into exactly one of three buckets:
///
/// - **applied** — the change was successfully added to the document;
///   counted in [appliedCount].
/// - **deferred** — the change could not be applied because some of its
///   causal dependencies are not yet present in the document
///   ([CausallyNotReadyException]). These are *retryable*: once the missing
///   dependencies arrive, re-importing the same batch will apply them.
/// - **errors** — the change could not be decoded or otherwise failed for a
///   non-causal reason (corruption, truncated bytes, decode failure, etc.).
///   These are *not* retryable and need to be inspected by the caller.
///
/// The previous behaviour silently swallowed every per-change failure inside a
/// bare `catch` block. Callers can now observe what happened and react
/// accordingly (e.g. request the missing parent change, surface corruption,
/// log the cause).
class ImportResult {
  /// Creates an [ImportResult] with the given counters and lists.
  const ImportResult({
    required this.appliedCount,
    required this.deferred,
    required this.errors,
  });

  /// Creates an empty (all-successful) result. Useful as a default value.
  const ImportResult.empty()
      : appliedCount = 0,
        deferred = const <OperationId>[],
        errors = const <ImportError>[];

  /// Number of changes that were successfully applied to the document.
  final int appliedCount;

  /// [OperationId]s of changes that could not be applied because their
  /// causal dependencies are missing. Re-importing the same batch after the
  /// dependencies arrive will succeed.
  final List<OperationId> deferred;

  /// Non-retryable failures encountered while processing the batch
  /// (decode errors, corruption, etc.). When the underlying [OperationId]
  /// could not even be decoded the corresponding [ImportError.operationId]
  /// is `null`.
  final List<ImportError> errors;

  /// Whether at least one change was applied.
  bool get hasApplied => appliedCount > 0;

  /// Whether at least one change was deferred for a missing dependency.
  bool get hasDeferred => deferred.isNotEmpty;

  /// Whether at least one non-retryable error occurred.
  bool get hasErrors => errors.isNotEmpty;

  @override
  String toString() => 'ImportResult(applied: $appliedCount, '
      'deferred: ${deferred.length}, errors: ${errors.length})';
}

/// A non-retryable failure that occurred while importing a single change.
///
/// [operationId] is `null` when the bytes could not be parsed far enough to
/// recover the change's id (for example, a truncated binary blob).
///
/// [cause] is the original exception or error that was raised.
class ImportError {
  /// Creates an [ImportError] with the given optional [operationId] and
  /// required [cause].
  const ImportError({
    this.operationId,
    required this.cause,
  });

  /// The id of the change that failed, or `null` if it could not be decoded.
  final OperationId? operationId;

  /// The original exception or error that caused the failure.
  final Object cause;

  @override
  String toString() => 'ImportError(operationId: $operationId, cause: $cause)';
}
