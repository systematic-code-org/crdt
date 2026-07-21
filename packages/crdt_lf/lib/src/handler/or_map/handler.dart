import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:hlc_dart/hlc_dart.dart';

part 'operation.dart';

/// # CRDT OR-Map
///
/// ## Description
/// A CRDTORMap is a map data structure that uses
/// the Observed-Removed Map (OR-Map) algorithm to resolve conflicts.
///
/// ## Algorithm
/// Adding or updating a key-value pair produces a unique tag for the pair.
/// Removing a key consists in tomb-stoning all tags for that key.
/// A key is considered present iff it has at least one tag not tomb-stoned.
///
/// More detail about OR-Set (the foundation) can be found in
/// [this paper](https://inria.hal.science/inria-00555588/en/)
///
/// ## Example
/// ```dart
/// final doc = CRDTDocument();
/// final map = CRDTORMapHandler<String, int>(doc, 'map');
/// map.put('a', 1);
/// map.put('b', 2);
/// map.put('a', 10); // Update value for key 'a'
/// map.remove('b');
/// print(map.value); // Prints {'a': 10}
/// ```
class CRDTORMapHandler<K, V> extends Handler<ORMapState<K, V>> {
  /// Creates a new CRDT OR-MapHandler with the given document and ID
  ///
  /// [keyCodec] and [valueCodec] are optional codecs for encoding/decoding keys and values to bytes.
  /// Default is [JsonValueCodec].
  CRDTORMapHandler(
    super.doc,
    this._id, {
    ValueCodec<K>? keyCodec,
    ValueCodec<V>? valueCodec,
    super.handlerType,
  })  : _keyCodec = keyCodec ?? JsonValueCodec<K>(),
        _valueCodec = valueCodec ?? JsonValueCodec<V>();

  final String _id;
  final ValueCodec<K> _keyCodec;
  final ValueCodec<V> _valueCodec;

  /// Reserved, serializable floor peer for legacy (tagless) snapshot-only
  /// entries. A valid v4 UUID with an all-zero node, so `toUint8List()` works
  /// (unlike `PeerId.empty()`, which throws) and its string sorts before every
  /// generated peer.
  static final PeerId _floorPeer =
      PeerId.parse('00000000-0000-4000-8000-000000000000');

  /// Floor tag: strictly loses to any real tag. `(0,0)` is the global-minimum
  /// HLC. Used as the winning-tag fallback for legacy `_snapshotOnly` keys
  /// so `getSnapshotState` never null-crashes on them.
  static final ORHandlerTag _floorTag = ORHandlerTag(
    hlc: HybridLogicalClock.initialize(),
    peerId: _floorPeer,
  );

  /// Snapshot format marker (new tagged format).
  static const int _snapshotMarker = 0x00;

  /// Snapshot format version.
  static const int _snapshotVersion = 0x01;

  @override
  String get id => _id;

  @override
  late final OperationFactory operationFactory =
      _ORMapOperationFactory<K, V>(this).fromBytes;

  /// Obtains a unique tag for an operation
  ORHandlerTag _tag() {
    doc.prepareMutation();
    return ORHandlerTag(
      peerId: doc.peerId,
      hlc: doc.hlc,
    );
  }

  /// Puts [value] for [key] in the map, producing a unique tag.
  ///
  /// If the key already exists, this creates a new tag for the new value,
  /// effectively updating the key's value. The tag is pseudo-causal,
  /// derived from the current document clock and peer id.
  void put(K key, V value) {
    final operation = _ORMapPutOperation<K, V>.fromHandler(
      this,
      key: key,
      value: value,
      tag: _tag(),
    );
    doc.registerOperation(operation);
  }

  /// Removes [key] from the map by tomb-stoning all observed tags for that key.
  void remove(K key) {
    final state = _cachedOrComputedState();
    final allTagsForKey = state._allTagsForKey(key);

    final operation = _ORMapRemoveOperation<K, V>.fromHandler(
      this,
      key: key,
      tags: allTagsForKey,
    );
    doc.registerOperation(operation);
  }

  /// Returns the current map value computed from changes and snapshot.
  Map<K, V> get value {
    return _cachedOrComputedState()._state;
  }

  ORMapState<K, V> _cachedOrComputedState() {
    if (cachedState != null) {
      return cachedState!;
    }

    final tagState = _computeState();
    updateCachedState(tagState);
    return tagState;
  }

  /// Returns whether the map contains [key].
  bool containsKey(K key) => value.containsKey(key);

  /// Returns the value for [key], or null if not present.
  V? operator [](K key) => value[key];

  /// Returns the current keys in the map.
  Iterable<K> get keys => value.keys;

  /// Returns the current values in the map.
  Iterable<V> get values => value.values;

  /// Returns the current entries in the map.
  Iterable<MapEntry<K, V>> get entries => value.entries;

  /// Returns the current state for snapshotting as a binary blob.
  ///
  /// New tagged format: `0x00` marker + `0x01` version + payload, where
  /// payload is `UVarint count` followed by `(UVarint keyLen, key,
  /// UVarint valLen, value, 24-byte ORHandlerTag)` tuples. Each entry's
  /// tag is the winning (max) tag among the live entries for that key.
  /// Legacy format (no `0x00` marker) is still decoded by
  /// [_seedLegacySnapshot] but is not produced by this encoder.
  @override
  Uint8List getSnapshotState() {
    final state = _cachedOrComputedState();
    final out = BytesBuilder(copy: false)
      ..addByte(_snapshotMarker)
      ..addByte(_snapshotVersion);
    final live = state._state; // Map<K,V> of live keys (post-arbitration)
    UVarint.write(live.length, out);
    for (final entry in live.entries) {
      final tag = state._winningTagFor(entry.key, _floorTag);
      final keyBytes = _keyCodec.encode(entry.key);
      UVarint.write(keyBytes.length, out);
      out.add(keyBytes);

      final valueBytes = _valueCodec.encode(entry.value);
      UVarint.write(valueBytes.length, out);
      out
        ..add(valueBytes)
        ..add(tag.peerId.toUint8List())
        ..add(tag.hlc.toUint8List());
    }
    return out.toBytes();
  }

  /// Seeds an [ORMapState] from a new-format (tagged) snapshot blob.
  ///
  /// Each decoded entry is folded into both [_all] and [_live] as a real
  /// [ORMapEntry], so a later `put`/`remove` arbitrates against it like any
  /// other live entry — no `_snapshotOnly` special path after one cycle.
  void _seedTaggedSnapshot(ORMapState<K, V> state, Uint8List snap) {
    var offset = 2; // skip marker + version
    final countRec = UVarint.read(snap, offset: offset);
    offset = countRec.nextOffset;
    for (var i = 0; i < countRec.value; i += 1) {
      final keyLenRec = UVarint.read(snap, offset: offset);
      offset = keyLenRec.nextOffset;
      final keyEnd = offset + keyLenRec.value;
      final key = _keyCodec.decode(
        Uint8List.sublistView(snap, offset, keyEnd),
      );
      offset = keyEnd;

      final valLenRec = UVarint.read(snap, offset: offset);
      offset = valLenRec.nextOffset;
      final valEnd = offset + valLenRec.value;
      final value = _valueCodec.decode(
        Uint8List.sublistView(snap, offset, valEnd),
      );
      offset = valEnd;

      final peerId = PeerId.fromUint8List(snap, offset: offset);
      final hlc = HybridLogicalClock.fromUint8List(
        snap,
        offset: offset + 16,
      );
      offset += 24;
      final entry = ORMapEntry<V>(
        value: value,
        tag: ORHandlerTag(peerId: peerId, hlc: hlc),
      );

      state._all.putIfAbsent(key, () => <ORMapEntry<V>>{}).add(entry);
      state._live.putIfAbsent(key, () => <ORMapEntry<V>>{}).add(entry);
    }
  }

  /// Legacy tagless snapshot seed: decode `UVarint count` + `(key, value)`
  /// tuples and place them in [ORMapState._snapshotOnly]. Only used for
  /// blobs whose first byte is NOT 0x00; the new tagged format always
  /// seeds via [_seedTaggedSnapshot] instead. `_snapshotOnly` is therefore
  /// legacy-only (post-2026-07-21 OR-map snapshots always carry tags).
  void _seedLegacySnapshot(ORMapState<K, V> state, Uint8List snap) {
    var offset = 0;
    final countRec = UVarint.read(snap, offset: offset);
    offset = countRec.nextOffset;
    for (var i = 0; i < countRec.value; i += 1) {
      final keyLenRec = UVarint.read(snap, offset: offset);
      offset = keyLenRec.nextOffset;
      final keyEnd = offset + keyLenRec.value;
      final key = _keyCodec.decode(
        Uint8List.sublistView(snap, offset, keyEnd),
      );
      offset = keyEnd;

      final valLenRec = UVarint.read(snap, offset: offset);
      offset = valLenRec.nextOffset;
      final valEnd = offset + valLenRec.value;
      state._snapshotOnly[key] = _valueCodec.decode(
        Uint8List.sublistView(snap, offset, valEnd),
      );
      offset = valEnd;
    }
  }

  /// Computes the tag state by replaying the history.
  ORMapState<K, V> _computeState() {
    final state = ORMapState<K, V>._(
      live: <K, Set<ORMapEntry<V>>>{},
      all: <K, Set<ORMapEntry<V>>>{},
      snapshotOnly: <K, V>{},
      tombstones: <ORHandlerTag>{},
    );

    final snap = lastSnapshot();

    // Seed from snapshot, dispatching on the format marker.
    // New format (0x00 + 0x01 + tagged payload) folds each entry into the
    // normal _live/_all representation; legacy format (no 0x00 prefix, no
    // tags) falls through to _snapshotOnly via _seedLegacySnapshot.
    if (snap != null && snap.isNotEmpty) {
      if (snap[0] == _snapshotMarker && snap.length >= 2) {
        _seedTaggedSnapshot(state, snap);
      } else {
        _seedLegacySnapshot(state, snap);
      }
    }

    for (final operation in operations()) {
      _applyOperationToTagState(
        state: state,
        operation: operation,
      );
    }

    return state;
  }

  /// Applies a single operation to the tag state
  void _applyOperationToTagState({
    required ORMapState<K, V> state,
    required Operation operation,
  }) {
    if (operation is _ORMapPutOperation<K, V>) {
      _tagStatePut(
        state: state,
        operation: operation,
      );
    } else if (operation is _ORMapRemoveOperation<K, V>) {
      _tagStateRemove(
        state: state,
        operation: operation,
      );
    }
  }

  void _tagStatePut({
    required ORMapState<K, V> state,
    required _ORMapPutOperation<K, V> operation,
  }) {
    final key = operation.key;
    final value = operation.value;
    final tag = operation.tag;

    final entry = ORMapEntry<V>(value: value, tag: tag);

    // Register entry in all (seen)
    state._all.putIfAbsent(key, () => <ORMapEntry<V>>{}).add(entry);

    // Add to live if not tomb-stoned yet
    if (!state._tombstones.contains(tag)) {
      state._live.putIfAbsent(key, () => <ORMapEntry<V>>{}).add(entry);
    }

    // A concrete put also clears any legacy tagless snapshot-only entry for
    // this key; tagged snapshot entries already live in _live/_all and are
    // arbitrated by tag-max against this put.
    state._snapshotOnly.remove(key);
  }

  void _tagStateRemove({
    required ORMapState<K, V> state,
    required _ORMapRemoveOperation<K, V> operation,
  }) {
    final key = operation.key;

    // Remove-all semantics: remove snapshot-only presence for this key.
    // `_snapshotOnly` is legacy-only (tagged snapshots fold into _live/_all).
    if (operation.removeAll) {
      state._snapshotOnly.remove(key);
    }

    // Tombstone all provided tags for the key
    state._tombstones.addAll(operation.tags);

    // Remove entries with tomb-stoned tags from live
    final liveForKey = state._live[key];
    if (liveForKey != null) {
      liveForKey.removeWhere((entry) => operation.tags.contains(entry.tag));
      if (liveForKey.isEmpty) {
        state._live.remove(key);
      }
    }
  }

  @override
  ORMapState<K, V>? incrementCachedState({
    required Operation operation,
    required ORMapState<K, V> state,
  }) {
    // The cached state is never exposed by this handler, so it can be
    // mutated in place instead of deep-copied on every operation.
    try {
      _applyOperationToTagState(
        state: state,
        operation: operation,
      );
      return state;
    } catch (_) {
      // The state may be half-mutated: invalidate the cache.
      return null;
    }
  }
}

/// State of the [CRDTORMapHandler]
class ORMapState<K, V> {
  /// - [_live]: current non-tomb-stoned entries (value, tag) per key
  /// (key is present if it has at least one live entry)
  /// - [_all]: all entries ever observed per key
  /// (useful for computing default removals)
  /// - [_snapshotOnly]: key-value pairs seeded from snapshot
  /// without any concrete put tags yet (legacy-only after the C2 fix:
  /// tagged snapshots fold into [_live]/[_all] instead)
  /// - [_tombstones]: set of tomb-stoned tags observed
  /// so far while replaying history.
  /// - [_state]: the current state of the OR-Map
  ORMapState._({
    required Map<K, Set<ORMapEntry<V>>> live,
    required Map<K, Set<ORMapEntry<V>>> all,
    required Map<K, V> snapshotOnly,
    required Set<ORHandlerTag> tombstones,
  })  : _tombstones = tombstones,
        _snapshotOnly = snapshotOnly,
        _all = all,
        _live = live;

  /// Returns all tags for a given key (across all entries)
  Set<ORHandlerTag> _allTagsForKey(K key) {
    final allForKey = _all[key];
    if (allForKey == null) {
      return <ORHandlerTag>{};
    }
    return allForKey.map((entry) => entry.tag).toSet();
  }

  /// The winning (max) tag among the live entries for [key], or [floor] when
  /// [key] has no live tagged entry (a legacy tagless `_snapshotOnly` key).
  ///
  /// Used by `getSnapshotState` so a legacy snapshot-only key never causes
  /// a null dereference on the encoder's tag reads; the legacy key is
  /// re-emitted with the floor tag, which any real put (and any
  /// subsequent re-snapshot) will dominate.
  ORHandlerTag _winningTagFor(K key, ORHandlerTag floor) {
    ORMapEntry<V>? best;
    final entries = _live[key];
    if (entries != null) {
      for (final e in entries) {
        if (best == null || e.tag.compareTo(best.tag) > 0) {
          best = e;
        }
      }
    }
    return best?.tag ?? floor;
  }

  /// The live entries per key
  final Map<K, Set<ORMapEntry<V>>> _live;

  /// All entries per key
  final Map<K, Set<ORMapEntry<V>>> _all;

  /// Snapshot-only key-value pairs (legacy tagless snapshots only; tagged
  /// snapshots seed [_live]/[_all] directly via `_seedTaggedSnapshot`).
  final Map<K, V> _snapshotOnly;

  /// The tombstones
  final Set<ORHandlerTag> _tombstones;

  /// The state of the OR-Map.
  /// For each key with live entries, we pick the entry with the
  /// highest tag (by HLC, then PeerId) for deterministic conflict resolution.
  Map<K, V> get _state {
    final result = <K, V>{}
      // Add snapshot-only entries (legacy tagless snapshots only)
      ..addAll(_snapshotOnly);

    // Override with live entries
    for (final keyEntry in _live.entries) {
      final key = keyEntry.key;
      final entries = keyEntry.value;

      // Find the entry with the highest tag (by HLC, then PeerId)
      ORMapEntry<V>? winningEntry;

      for (final entry in entries) {
        if (winningEntry == null || entry.tag.compareTo(winningEntry.tag) > 0) {
          winningEntry = entry;
        }
      }

      if (winningEntry != null) {
        result[key] = winningEntry.value;
      }
    }

    return result;
  }
}

/// Entry in the OR-Map representing a (value, tag) pair
class ORMapEntry<V> {
  /// Creates an OR-Map entry
  ORMapEntry({
    required this.value,
    required this.tag,
  });

  /// The value of this entry
  final V value;

  /// The unique tag for this entry
  final ORHandlerTag tag;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is ORMapEntry<V> && other.value == value && other.tag == tag;
  }

  late final int _hashCode = Object.hash(value, tag);

  @override
  int get hashCode => _hashCode;
}
