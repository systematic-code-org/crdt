import 'dart:convert';
import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:hlc_dart/hlc_dart.dart';

part 'operation.dart';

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
    super.handlerType,
  }) : _valueCodec = valueCodec ?? JsonValueCodec<T>();

  /// Reserved, serializable floor peer for legacy (tagless) entries/ops. A
  /// valid v4 UUID with an all-zero node, so `toUint8List()` works (unlike
  /// `PeerId.empty()`, which throws) and its string sorts before every
  /// generated peer.
  static final PeerId _floorPeer =
      PeerId.parse('00000000-0000-4000-8000-000000000000');

  /// Floor tag: strictly loses to any real tag. `(0,0)` is the global-minimum
  /// HLC. Detected via [_isFloorTag]; arbitration uses the explicit `isFloor`
  /// flag, never this value directly.
  static final ORHandlerTag _floorTag = ORHandlerTag(
    hlc: HybridLogicalClock.initialize(),
    peerId: _floorPeer,
  );

  /// True iff [tag] is a floor tag (legacy / tagless origin).
  static bool _isFloorTag(ORHandlerTag tag) => tag.peerId == _floorPeer;

  /// Produces a fresh causal tag for a local mutation, mirroring
  /// `CRDTORMapHandler._tag()`.
  ORHandlerTag _tag() {
    doc.prepareMutation();
    return ORHandlerTag(peerId: doc.peerId, hlc: doc.hlc);
  }

  /// The ID of this map in the document
  final String _id;

  final ValueCodec<T> _valueCodec;

  @override
  late final OperationFactory operationFactory =
      _MapOperationFactory<T>(this).fromBytes;

  @override
  String get id => _id;

  /// Sets a key-value pair in the map
  ///
  /// Consecutive writes to the **same key** (`set`/`update`/`delete`) performed
  /// inside a [CRDTDocument.runInTransaction] are compacted into a single
  /// operation reflecting the net effect.
  void set(String key, T value) {
    final operation = _MapInsertOperation<T>.fromHandler(
      this,
      key: key,
      value: value,
      tag: _tag(),
    );
    doc.registerOperation(operation);
  }

  /// Deletes a key from the map
  void delete(String key) {
    final operation = _MapDeleteOperation<T>.fromHandler(
      this,
      key: key,
      tag: _tag(),
    );
    doc.registerOperation(operation);
  }

  /// Updates a key-value pair in the map
  void update(String key, T value) {
    final operation = _MapUpdateOperation<T>.fromHandler(
      this,
      key: key,
      value: value,
      tag: _tag(),
    );
    doc.registerOperation(operation);
  }

  /// Gets the current state of the map
  ///
  /// The returned map is the handler's internal state:
  /// treat it as read-only.
  Map<String, T> get value {
    final state = cachedState ?? _computeState();
    if (!identical(state, cachedState)) {
      updateCachedState(state);
    }
    return _project(state);
  }

  /// Projects the internal entry map to the public value map (live entries).
  Map<String, T> _project(Map<String, _MapEntry<T>> state) {
    final out = <String, T>{};
    for (final e in state.entries) {
      if (!e.value.deleted && e.value.hasValue) {
        out[e.key] = e.value.value as T;
      }
    }
    return out;
  }

  /// Gets the value associated with the given key
  T? operator [](String key) => value[key];

  /// Computes the current state of the map from the document's changes.
  Map<String, _MapEntry<T>> _computeState() {
    final state = _initialState();
    for (final operation in operations()) {
      _applyOperationToMap(state, operation);
    }
    return state;
  }

  /// Applies a single operation to the per-key entry map (tag-max arbitration).
  void _applyOperationToMap(
    Map<String, _MapEntry<T>> state,
    Operation operation,
  ) {
    String key;
    T? value;
    var hasValue = false;
    bool deleted;
    ORHandlerTag tag;

    if (operation is _MapInsertOperation<T>) {
      key = operation.key;
      value = operation.value;
      hasValue = true;
      deleted = false;
      tag = operation.tag;
    } else if (operation is _MapUpdateOperation<T>) {
      // update == tagged write (creates on absent; resurrects a dominated
      // tombstone). See spec "Arbitration".
      key = operation.key;
      value = operation.value;
      hasValue = true;
      deleted = false;
      tag = operation.tag;
    } else if (operation is _MapDeleteOperation<T>) {
      key = operation.key;
      deleted = true;
      tag = operation.tag;
    } else {
      return;
    }

    final incomingIsFloor = CRDTMapHandler._isFloorTag(tag);
    final existing = state[key];
    if (existing == null) {
      state[key] = _MapEntry<T>(
        value: value,
        hasValue: hasValue,
        tag: tag,
        deleted: deleted,
        isFloor: incomingIsFloor,
      );
      return;
    }
    if (_dominates(tag, incomingIsFloor, existing)) {
      // Delete carries no value; a tombstone's value bytes fall to
      // hasValue=false (we keep existing.value for re-read on resurrect).
      existing
        ..value = deleted ? existing.value : value
        ..hasValue = deleted ? false : hasValue
        ..tag = tag
        ..deleted = deleted
        ..isFloor = incomingIsFloor;
    }
  }

  /// True iff an incoming op with [tag] (floor-ness [incomingIsFloor]) should
  /// overwrite the stored [entry]. Non-floor beats floor; floor never beats
  /// non-floor; otherwise strict tag-max (equal tags → incoming loses).
  bool _dominates(
    ORHandlerTag tag,
    bool incomingIsFloor,
    _MapEntry<T> entry,
  ) {
    if (incomingIsFloor != entry.isFloor) {
      return entry.isFloor; // incoming wins iff the stored entry is the floor
    }
    return tag.compareTo(entry.tag) > 0;
  }

  @override
  Operation? compound(Operation accumulator, Operation current) {
    final accKey = _keyOf(accumulator);
    final curKey = _keyOf(current);
    if (accKey == null || curKey == null || accKey != curKey) {
      return null;
    }
    // Under commutative tag-max, the net effect of a same-key run is its
    // highest-tag op — always `current` (the local clock is monotonic across
    // the transaction). Returning it keeps the warm-cache tag, the history
    // tag, and the snapshot tag identical.
    return current;
  }

  /// Returns the key targeted by [operation] if it is one of this handler's
  /// operations, or `null` otherwise.
  String? _keyOf(Operation operation) {
    if (operation is _MapInsertOperation<T>) {
      return operation.key;
    }
    if (operation is _MapUpdateOperation<T>) {
      return operation.key;
    }
    if (operation is _MapDeleteOperation<T>) {
      return operation.key;
    }
    return null;
  }

  @override
  Map<String, _MapEntry<T>>? incrementCachedState({
    required Operation operation,
    required Map<String, _MapEntry<T>> state,
  }) {
    // Mutate the cached state in place instead of copying it on
    // every operation.
    try {
      _applyOperationToMap(state, operation);
      return state;
    } catch (_) {
      // The state may be half-mutated: invalidate the cache.
      return null;
    }
  }

  static const int _snapshotMarker = 0x00;
  static const int _snapshotVersion = 0x01;

  @override
  Uint8List getSnapshotState() {
    final state = cachedState ?? _computeState();
    final out = BytesBuilder(copy: false)
      ..addByte(_snapshotMarker)
      ..addByte(_snapshotVersion);
    UVarint.write(state.length, out);
    for (final entry in state.entries) {
      final keyBytes = utf8.encode(entry.key);
      UVarint.write(keyBytes.length, out);
      out
        ..add(keyBytes)
        ..add(entry.value.tag.peerId.toUint8List())
        ..add(entry.value.tag.hlc.toUint8List())
        ..addByte(entry.value.deleted ? 1 : 0)
        ..addByte(entry.value.hasValue ? 1 : 0);
      if (entry.value.hasValue) {
        final valBytes = _valueCodec.encode(entry.value.value as T);
        UVarint.write(valBytes.length, out);
        out.add(valBytes);
      }
    }
    return out.toBytes();
  }

  /// Decodes the initial state from the last snapshot (faithful, versioned).
  Map<String, _MapEntry<T>> _initialState() {
    final snapshot = lastSnapshot();
    if (snapshot == null || snapshot.isEmpty) {
      return <String, _MapEntry<T>>{};
    }
    // New format: 0x00 marker + version + payload (length >= 2).
    if (snapshot[0] == _snapshotMarker && snapshot.length >= 2) {
      return _decodeTaggedSnapshot(snapshot);
    }
    // Legacy empty map is exactly [0x00]; handled by the isEmpty/length checks
    // above (length 1 with 0x00 falls here → count 0 → empty).
    return _decodeLegacySnapshot(snapshot);
  }

  Map<String, _MapEntry<T>> _decodeTaggedSnapshot(Uint8List snapshot) {
    var offset = 2; // skip marker + version
    final countRec = UVarint.read(snapshot, offset: offset);
    offset = countRec.nextOffset;
    final state = <String, _MapEntry<T>>{};
    for (var i = 0; i < countRec.value; i += 1) {
      final keyLenRec = UVarint.read(snapshot, offset: offset);
      offset = keyLenRec.nextOffset;
      final keyEnd = offset + keyLenRec.value;
      final key = utf8.decode(Uint8List.sublistView(snapshot, offset, keyEnd));
      offset = keyEnd;

      final peerId = PeerId.fromUint8List(snapshot, offset: offset);
      final hlc = HybridLogicalClock.fromUint8List(
        snapshot,
        offset: offset + 16,
      );
      offset += 24;
      final tag = ORHandlerTag(peerId: peerId, hlc: hlc);

      final deleted = snapshot[offset] != 0;
      offset += 1;
      final hasValue = snapshot[offset] != 0;
      offset += 1;

      T? value;
      if (hasValue) {
        final valLenRec = UVarint.read(snapshot, offset: offset);
        offset = valLenRec.nextOffset;
        final valEnd = offset + valLenRec.value;
        value = _valueCodec.decode(
          Uint8List.sublistView(snapshot, offset, valEnd),
        );
        offset = valEnd;
      }

      state[key] = _MapEntry<T>(
        value: value,
        hasValue: hasValue,
        tag: tag,
        deleted: deleted,
        isFloor: CRDTMapHandler._isFloorTag(tag),
      );
    }
    return state;
  }

  Map<String, _MapEntry<T>> _decodeLegacySnapshot(Uint8List snapshot) {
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

      final valLenRec = UVarint.read(snapshot, offset: offset);
      offset = valLenRec.nextOffset;
      final valEnd = offset + valLenRec.value;
      final value = _valueCodec.decode(
        Uint8List.sublistView(snapshot, offset, valEnd),
      );
      offset = valEnd;

      state[key] = _MapEntry<T>(
        value: value,
        hasValue: true,
        tag: CRDTMapHandler._floorTag,
        deleted: false,
        isFloor: true,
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

/// Internal per-key entry: the last-writer value plus the causal tag that
/// won the key and whether that winner was a delete (tombstone). [isFloor]
/// marks a legacy/tagless origin that strictly loses arbitration.
class _MapEntry<T> {
  _MapEntry({
    required this.value,
    required this.hasValue,
    required this.tag,
    required this.deleted,
    required this.isFloor,
  });

  T? value;
  bool hasValue;
  ORHandlerTag tag;
  bool deleted;
  bool isFloor;
}
