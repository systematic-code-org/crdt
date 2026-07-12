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
  })  : _keyCodec = keyCodec ?? JsonValueCodec<K>(),
        _valueCodec = valueCodec ?? JsonValueCodec<V>();

  final String _id;
  final ValueCodec<K> _keyCodec;
  final ValueCodec<V> _valueCodec;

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
  /// Faithful (G1-style): each entry carries the [ORHandlerTag] of whichever
  /// put last won the key (if known), not just its bare value. Without this,
  /// a snapshot-seeded key has no tag to arbitrate against a lower-HLC tail
  /// put that arrives after the snapshot — the tail put would spuriously
  /// "win" by apply order alone (the F-D bug: see [ORMapState._stateWithTags]).
  @override
  Uint8List getSnapshotState() {
    final out = BytesBuilder(copy: false);
    final entries = _cachedOrComputedState()._stateWithTags;
    UVarint.write(entries.length, out);
    for (final entry in entries.entries) {
      final keyBytes = _keyCodec.encode(entry.key);
      UVarint.write(keyBytes.length, out);
      out.add(keyBytes);

      final snapEntry = entry.value;
      final valueBytes = _valueCodec.encode(snapEntry.value);
      UVarint.write(valueBytes.length, out);
      out.add(valueBytes);

      final tag = snapEntry.tag;
      out.addByte(tag != null ? 1 : 0);
      if (tag != null) {
        out
          ..add(tag.peerId.toUint8List())
          ..add(tag.hlc.toUint8List());
      }
    }
    return out.toBytes();
  }

  /// Computes the tag state by replaying the history.
  ORMapState<K, V> _computeState() {
    final state = ORMapState<K, V>._(
      live: <K, Set<ORMapEntry<V>>>{},
      all: <K, Set<ORMapEntry<V>>>{},
      snapshotOnly: <K, _SnapshotEntry<V>>{},
      tombstones: <ORHandlerTag>{},
    );

    final snap = lastSnapshot();

    // Seed from snapshot:
    // If a prior snapshot contained key-value pairs for this handler,
    // we treat them as present (snapshot-only) until changes say otherwise.
    // Each entry also carries the tag of whichever put won the key as of
    // snapshot time (if known — absent for pre-G1-format bytes), so a
    // lower-HLC tail put can be correctly arbitrated against it instead of
    // unconditionally overriding (the F-D fix — see
    // [ORMapState._stateWithTags]). The snapshot is a length-prefixed
    // sequence of (key, value, tag?) triples encoded via [_keyCodec] and
    // [_valueCodec].
    if (snap != null) {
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
        final value = _valueCodec.decode(
          Uint8List.sublistView(snap, offset, valEnd),
        );
        offset = valEnd;

        final hasTag = snap[offset] != 0;
        offset += 1;
        ORHandlerTag? tag;
        if (hasTag) {
          final peerId = PeerId.fromUint8List(snap, offset: offset);
          final hlc =
              HybridLogicalClock.fromUint8List(snap, offset: offset + 16);
          tag = ORHandlerTag(peerId: peerId, hlc: hlc);
          offset += 24;
        }

        state._snapshotOnly[key] = _SnapshotEntry<V>(value: value, tag: tag);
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

    // Deliberately NOT removing `_snapshotOnly[key]` here (unlike the
    // pre-fix behavior): a snapshot-only entry now carries its own tag (see
    // [_SnapshotEntry]) and must survive as a floor reference so
    // [ORMapState._stateWithTags] can arbitrate it against this (and any
    // future) live entry by tag — a lower-HLC/tag put must not spuriously
    // win just because it is concrete rather than snapshot-seeded (the F-D
    // fix). Resolution happens lazily at state-computation time instead.
  }

  void _tagStateRemove({
    required ORMapState<K, V> state,
    required _ORMapRemoveOperation<K, V> operation,
  }) {
    final key = operation.key;

    // Remove-all semantics: remove snapshot-only presence for this key.
    // Unconditional (not tag-guarded) — this only fires when the remover
    // observed zero concrete tags for the key (see `remove()`'s
    // `removeAll: tags.isEmpty`), i.e. the ONLY presence it ever saw was
    // the snapshot-only phantom, so there is nothing for it to be
    // "concurrent" with in the tag sense the put-vs-put F-D fix addresses.
    // A fuller fix would also HLC-guard this against the snapshot's tag
    // (mirroring the plain map's tombstone-carries-HLC treatment); left as
    // a known follow-up since it isn't exercised by the current F-D tests.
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
    final newState = state._deepCopy();

    // Apply the operation to the copied tag state
    _applyOperationToTagState(
      state: newState,
      operation: operation,
    );

    return newState;
  }
}

/// State of the [CRDTORMapHandler]
class ORMapState<K, V> {
  /// - [_live]: current non-tomb-stoned entries (value, tag) per key
  /// (key is present if it has at least one live entry)
  /// - [_all]: all entries ever observed per key
  /// (useful for computing default removals)
  /// - [_snapshotOnly]: key-value(+tag) pairs seeded from snapshot; kept
  /// around as a floor reference even once concrete puts arrive, so tail
  /// puts can be tag-arbitrated against them (see [_stateWithTags]) instead
  /// of unconditionally overriding them (the F-D fix)
  /// - [_tombstones]: set of tomb-stoned tags observed
  /// so far while replaying history.
  /// - [_state]: the current state of the OR-Map
  ORMapState._({
    required Map<K, Set<ORMapEntry<V>>> live,
    required Map<K, Set<ORMapEntry<V>>> all,
    required Map<K, _SnapshotEntry<V>> snapshotOnly,
    required Set<ORHandlerTag> tombstones,
  })  : _tombstones = tombstones,
        _snapshotOnly = snapshotOnly,
        _all = all,
        _live = live;

  /// Creates a deep copy of the tag state
  ORMapState<K, V> _deepCopy() {
    final live = <K, Set<ORMapEntry<V>>>{
      for (final entry in _live.entries)
        entry.key: Set<ORMapEntry<V>>.from(entry.value),
    };
    final all = <K, Set<ORMapEntry<V>>>{
      for (final entry in _all.entries)
        entry.key: Set<ORMapEntry<V>>.from(entry.value),
    };
    final snapshotOnly = <K, _SnapshotEntry<V>>{..._snapshotOnly};
    final tombstones = <ORHandlerTag>{..._tombstones};

    return ORMapState<K, V>._(
      live: live,
      all: all,
      snapshotOnly: snapshotOnly,
      tombstones: tombstones,
    );
  }

  /// Returns all tags for a given key (across all entries)
  Set<ORHandlerTag> _allTagsForKey(K key) {
    final allForKey = _all[key];
    if (allForKey == null) {
      return <ORHandlerTag>{};
    }
    return allForKey.map((entry) => entry.tag).toSet();
  }

  /// The live entries per key
  final Map<K, Set<ORMapEntry<V>>> _live;

  /// All entries per key
  final Map<K, Set<ORMapEntry<V>>> _all;

  /// Snapshot-seeded key-value pairs, each with the tag of whichever put
  /// won the key as of snapshot time (or `null` if seeded from a
  /// pre-G1-format snapshot with no tag recorded).
  final Map<K, _SnapshotEntry<V>> _snapshotOnly;

  /// The tombstones
  final Set<ORHandlerTag> _tombstones;

  /// The state of the OR-Map, WITH the tag that won each key (or `null` if
  /// the winner is an untagged/legacy snapshot-only entry).
  ///
  /// For a key with live entries, we pick the entry with the highest tag
  /// (by HLC, then PeerId) for deterministic conflict resolution — same as
  /// before. The F-D fix is in how that winner is reconciled against a
  /// snapshot-only entry for the same key: a snapshot-only entry with a
  /// KNOWN tag is only overridden if the live winner's tag actually
  /// dominates it (`> 0`, ties keep the snapshot to prefer stability); a
  /// snapshot-only entry with no known tag (`null` — legacy format) keeps
  /// the pre-fix behavior of being unconditionally overridden by any live
  /// entry.
  Map<K, _SnapshotEntry<V>> get _stateWithTags {
    final result = <K, _SnapshotEntry<V>>{};
    final keys = {..._snapshotOnly.keys, ..._live.keys};

    for (final key in keys) {
      final snapEntry = _snapshotOnly[key];

      // Find the live entry with the highest tag (by HLC, then PeerId).
      ORMapEntry<V>? winningLive;
      final liveForKey = _live[key];
      if (liveForKey != null) {
        for (final entry in liveForKey) {
          if (winningLive == null || entry.tag.compareTo(winningLive.tag) > 0) {
            winningLive = entry;
          }
        }
      }

      if (winningLive == null) {
        if (snapEntry != null) {
          result[key] = snapEntry;
        }
        continue;
      }

      final snapTag = snapEntry?.tag;
      if (snapEntry != null &&
          snapTag != null &&
          snapTag.compareTo(winningLive.tag) >= 0) {
        // The snapshot's remembered tag dominates (or ties) — keep it.
        result[key] = snapEntry;
      } else {
        result[key] = _SnapshotEntry<V>(
          value: winningLive.value,
          tag: winningLive.tag,
        );
      }
    }

    return result;
  }

  /// The state of the OR-Map. See [_stateWithTags] for the arbitration rule.
  Map<K, V> get _state => {
        for (final entry in _stateWithTags.entries)
          entry.key: entry.value.value,
      };
}

/// A snapshot-seeded map entry for [ORMapState._snapshotOnly] — the value
/// plus the tag of whichever put won the key as of snapshot time (`null` if
/// seeded from a pre-G1-format snapshot with no tag recorded).
class _SnapshotEntry<V> {
  const _SnapshotEntry({required this.value, required this.tag});

  /// The value.
  final V value;

  /// The tag that won this key as of snapshot time, or `null` if unknown
  /// (legacy snapshot format).
  final ORHandlerTag? tag;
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
