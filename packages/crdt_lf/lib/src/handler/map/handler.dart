import 'dart:convert';
import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:hlc_dart/hlc_dart.dart';

part 'operation.dart';

/// Internal per-key entry for [CRDTMapHandler]'s state — faithful (G1-style)
/// representation carrying the HLC/author of whichever write last won the
/// key, INCLUDING deletes (a tombstone), so a snapshot can be used as a
/// replay baseline without losing the per-key arbitration information a
/// tail op needs (the "F-D" bug: without this, a late-arriving lower-HLC
/// concurrent write/delete can spuriously beat a higher-HLC value baked
/// into the snapshot, since raw last-write-wins-by-application-order is
/// only correct when every op is replayed in true HLC order — which holds
/// for a full replay, but not for "snapshot (opaque) + tail (HLC-ordered)").
class _MapEntry<T> {
  const _MapEntry({
    required this.hlc,
    required this.author,
    required this.deleted,
    this.value,
  });

  /// HLC of the write (insert/update) or delete that produced this entry.
  /// `null` only for entries applied via the local incremental-cache path
  /// (see [Operation.hlc]), where last-write-wins-by-order is adequate.
  final HybridLogicalClock? hlc;

  /// Author of the write/delete that produced this entry (tie-break twin
  /// of [hlc] — see [Operation.author]).
  final PeerId? author;

  /// Whether this entry represents a tombstone (the key was deleted).
  final bool deleted;

  /// The value, or `null` if [deleted].
  final T? value;
}

/// # CRDT Map
///
/// ## Description
/// A CRDTMap is a map data structure that uses CRDT
/// for conflict-free collaboration.
/// It provides methods for setting, deleting, and accessing key-value pairs.
///
/// ## Algorithm
/// Process operations in clock order.
/// Interleaving is handled just using the HLC.
///
/// ## Example
/// ```dart
/// final doc = CRDTDocument();
/// final map = CRDTMapHandler<String>(doc, 'map');
/// map.set('key1', 'value1');
/// map.set('key2', 'value2');
/// map.delete('key1');
/// map.update('key2', 'value2');
/// print(map.value); // Prints {"key2": "value2"}
/// ```
class CRDTMapHandler<T> extends Handler<Map<String, _MapEntry<T>>> {
  /// Creates a new CRDTMap with the given document and ID
  ///
  /// [valueCodec] is an optional codec for encoding/decoding [T] values to bytes.
  /// Default is [JsonValueCodec].
  CRDTMapHandler(
    super.doc,
    this._id, {
    ValueCodec<T>? valueCodec,
  }) : _valueCodec = valueCodec ?? JsonValueCodec<T>();

  /// The ID of this map in the document
  final String _id;

  final ValueCodec<T> _valueCodec;

  @override
  late final OperationFactory operationFactory =
      _MapOperationFactory<T>(this).fromBytes;

  @override
  String get id => _id;

  /// Sets a key-value pair in the map
  void set(String key, T value) {
    final operation = _MapInsertOperation<T>.fromHandler(
      this,
      key: key,
      value: value,
    );
    doc.registerOperation(operation);
  }

  /// Deletes a key from the map
  void delete(String key) {
    final operation = _MapDeleteOperation<T>.fromHandler(
      this,
      key: key,
    );
    doc.registerOperation(operation);
  }

  /// Updates a key-value pair in the map
  void update(String key, T value) {
    final operation = _MapUpdateOperation<T>.fromHandler(
      this,
      key: key,
      value: value,
    );
    doc.registerOperation(operation);
  }

  /// Gets the current state of the map
  Map<String, T> get value => _publicView(_fullState);

  /// The full internal state (including tombstones), from cache or computed.
  Map<String, _MapEntry<T>> get _fullState {
    if (cachedState != null) {
      return cachedState!;
    }

    final state = _computeState();
    updateCachedState(state);
    return state;
  }

  /// Projects the full internal state (which may include tombstones) down
  /// to the public value map.
  Map<String, T> _publicView(Map<String, _MapEntry<T>> state) {
    final out = <String, T>{};
    for (final entry in state.entries) {
      if (!entry.value.deleted && entry.value.value != null) {
        out[entry.key] = entry.value.value as T;
      }
    }
    return out;
  }

  @override
  Uint8List getSnapshotState() {
    final out = BytesBuilder(copy: false);
    final entries = _fullState;
    UVarint.write(entries.length, out);
    for (final entry in entries.entries) {
      final keyBytes = utf8.encode(entry.key);
      UVarint.write(keyBytes.length, out);
      out.add(keyBytes);

      final mapEntry = entry.value;
      out.addByte(mapEntry.deleted ? 1 : 0);

      final hlc = mapEntry.hlc;
      out.addByte(hlc != null ? 1 : 0);
      if (hlc != null) {
        out.add(hlc.toUint8List());
      }

      final author = mapEntry.author;
      out.addByte(author != null ? 1 : 0);
      if (author != null) {
        out.add(author.toUint8List());
      }

      if (!mapEntry.deleted) {
        final valueBytes = _valueCodec.encode(mapEntry.value as T);
        UVarint.write(valueBytes.length, out);
        out.add(valueBytes);
      }
    }
    return out.toBytes();
  }

  /// Gets the value associated with the given key
  T? operator [](String key) => value[key];

  /// Computes the current state of the map from the document's changes
  Map<String, _MapEntry<T>> _computeState() {
    final state = _initialState();

    // Get all changes from the document
    for (final operation in operations()) {
      _applyOperationToMap(state, operation);
    }

    return state;
  }

  /// Applies a single operation to a map, guarding by HLC dominance against
  /// whatever is currently recorded for that key (see [_MapEntry]). An
  /// operation with no [Operation.hlc] (the local incremental-cache path —
  /// see [Handler.operations]) is always applied, matching prior
  /// last-write-wins-by-order semantics, which is correct on that path.
  void _applyOperationToMap(
    Map<String, _MapEntry<T>> state,
    Operation operation,
  ) {
    if (operation is _MapInsertOperation<T>) {
      _mapWrite(
        state,
        key: operation.key,
        value: operation.value,
        deleted: false,
        operation: operation,
      );
    } else if (operation is _MapDeleteOperation<T>) {
      _mapWrite(
        state,
        key: operation.key,
        value: null,
        deleted: true,
        operation: operation,
      );
    } else if (operation is _MapUpdateOperation<T>) {
      // Preserve prior semantics: update is a no-op unless the key is
      // currently present (non-tombstoned).
      final existing = state[operation.key];
      if (existing == null || existing.deleted) {
        return;
      }
      _mapWrite(
        state,
        key: operation.key,
        value: operation.value,
        deleted: false,
        operation: operation,
      );
    }
  }

  void _mapWrite(
    Map<String, _MapEntry<T>> state, {
    required String key,
    required T? value,
    required bool deleted,
    required Operation operation,
  }) {
    final existing = state[key];
    final opHlc = operation.hlc;
    if (existing != null && opHlc != null && existing.hlc != null) {
      final dominates = hlcDominates(
        candidateHlc: opHlc,
        candidateAuthor: operation.author,
        recordedHlc: existing.hlc!,
        recordedAuthor: existing.author,
      );
      if (!dominates) {
        // The recorded entry (equal-or-newer) wins; ignore this write.
        return;
      }
    }
    state[key] = _MapEntry<T>(
      hlc: opHlc,
      author: operation.author,
      deleted: deleted,
      value: value,
    );
  }

  @override
  Map<String, _MapEntry<T>>? incrementCachedState({
    required Operation operation,
    required Map<String, _MapEntry<T>> state,
  }) {
    final newState = Map<String, _MapEntry<T>>.from(state);
    _applyOperationToMap(newState, operation);
    return newState;
  }

  /// Gets the initial state of the map from the last snapshot, if any.
  Map<String, _MapEntry<T>> _initialState() {
    final snapshot = lastSnapshot();
    if (snapshot == null) {
      return <String, _MapEntry<T>>{};
    }

    var offset = 0;
    final countRec = UVarint.read(snapshot, offset: offset);
    offset = countRec.nextOffset;
    final state = <String, _MapEntry<T>>{};
    for (var i = 0; i < countRec.value; i += 1) {
      final keyLenRec = UVarint.read(snapshot, offset: offset);
      offset = keyLenRec.nextOffset;
      final keyEnd = offset + keyLenRec.value;
      final key = utf8.decode(Uint8List.sublistView(snapshot, offset, keyEnd));
      offset = keyEnd;

      final deleted = snapshot[offset] != 0;
      offset += 1;

      final hasHlc = snapshot[offset] != 0;
      offset += 1;
      HybridLogicalClock? hlc;
      if (hasHlc) {
        hlc = HybridLogicalClock.fromUint8List(snapshot, offset: offset);
        offset += 8;
      }

      final hasAuthor = snapshot[offset] != 0;
      offset += 1;
      PeerId? author;
      if (hasAuthor) {
        author = PeerId.fromUint8List(snapshot, offset: offset);
        offset += 16;
      }

      T? value;
      if (!deleted) {
        final valLenRec = UVarint.read(snapshot, offset: offset);
        offset = valLenRec.nextOffset;
        final valEnd = offset + valLenRec.value;
        value = _valueCodec.decode(
          Uint8List.sublistView(snapshot, offset, valEnd),
        );
        offset = valEnd;
      }

      state[key] = _MapEntry<T>(
        hlc: hlc,
        author: author,
        deleted: deleted,
        value: value,
      );
    }
    return state;
  }

  /// Returns a string representation of this map
  @override
  String toString() {
    return 'CRDTMapHandler($_id, $value)';
  }
}
