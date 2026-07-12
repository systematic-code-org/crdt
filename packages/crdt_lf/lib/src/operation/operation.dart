import 'dart:typed_data';

import 'package:hlc_dart/hlc_dart.dart';

import 'package:crdt_lf/crdt_lf.dart';

/// Abstract class for operations
abstract class Operation {
  /// Constructor that initializes an operation
  Operation({
    required this.type,
    required this.id,
  });

  /// The type of the operation
  final OperationType type;

  /// The ID of the handler that owns the operation
  final String id;

  /// Per-operation HLC (HLC of the enclosing [Change]).
  ///
  /// Used by HLC-aware handlers to compare against the HLC currently
  /// recorded for the affected key: a write should only be applied if its
  /// HLC dominates the recorded one (same HLC/author tie-break as the
  /// `_hlcCompare` ordering in `change.dart`). This makes snapshot+tail
  /// reconstruction convergent even when the snapshot baseline does not
  /// carry per-key HLC for the affected key (the F-D bug).
  ///
  /// Deliberately mutable (not `final`): [Operation] subclasses use `const`
  /// constructors and are decoded from bytes without any notion of the
  /// enclosing [Change], so the HLC cannot be threaded through a
  /// constructor parameter without touching every concrete subclass's
  /// constructor and wire format. Instead, [Handler.operations] — the sole
  /// place a decoded [Operation] is paired with its originating [Change] —
  /// stamps this field immediately after decode. Code that constructs an
  /// [Operation] directly (e.g. a handler's own `set`/`delete`/`update`
  /// methods, before it becomes a [Change]) leaves this `null`; that is
  /// fine, since those operations are always the local peer's own latest
  /// write and are applied via the incremental cache path, which retains
  /// last-write-wins-by-application-order semantics (adequate on that path
  /// — see [Handler.incrementCachedState] callers).
  HybridLogicalClock? hlc;

  /// Author of the enclosing [Change] (see [hlc] for why this is mutable
  /// and stamped post-decode rather than threaded through a constructor).
  ///
  /// Paired with [hlc] so HLC-aware handlers can apply the exact same
  /// `(hlc, author)` tie-break `Change.sorted()` / `_hlcCompare` uses in
  /// `change.dart` — two concurrent writes with an identical HLC must
  /// still resolve deterministically the same way on every replica.
  PeerId? author;

  /// Whether [hlc] has been set.
  bool get hasHlc => hlc != null;

  /// Encodes the operation as bytes.
  ///
  /// This is the representation used inside [Change] to optimize memory usage.
  Uint8List toBytes() {
    final body = toBodyBytes();
    return OperationEnvelopeCodec.encode(
      handlerType: type.handler,
      handlerId: id,
      kind: type.kind,
      body: body,
    );
  }

  /// Encodes the operation body bytes (without the envelope).
  Uint8List toBodyBytes();

  /// Converts the operation to a payload
  Map<String, dynamic> toPayload() {
    return {
      'id': id,
      if (hlc != null) 'hlc': hlc.toString(),
      if (author != null) 'author': author.toString(),
      'type': type.toPayload(),
    };
  }
}

/// Returns `true` if `(candidateHlc, candidateAuthor)` strictly dominates
/// `(recordedHlc, recordedAuthor)` under the same tie-break
/// `Change.sorted()` / `_hlcCompare` uses in `change.dart` (HLC first, then
/// author as a deterministic tie-break for equal HLCs).
///
/// A tie (identical HLC AND identical author) is NOT a dominance — this
/// only happens when comparing an entry against itself / a re-delivered
/// duplicate, and re-applying the same write is a safe no-op either way, so
/// callers should treat a `false` result as "keep the recorded entry."
bool hlcDominates({
  required HybridLogicalClock candidateHlc,
  required PeerId? candidateAuthor,
  required HybridLogicalClock recordedHlc,
  required PeerId? recordedAuthor,
}) {
  final hlcCompare = candidateHlc.compareTo(recordedHlc);
  if (hlcCompare != 0) {
    return hlcCompare > 0;
  }
  if (candidateAuthor == null || recordedAuthor == null) {
    // No author to break the tie with — treat as non-dominant (keep the
    // recorded entry) rather than risk non-determinism across replicas.
    return false;
  }
  return candidateAuthor.compareTo(recordedAuthor) > 0;
}
