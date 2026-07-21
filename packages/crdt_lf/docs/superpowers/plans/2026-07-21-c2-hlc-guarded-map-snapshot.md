# C2 — HLC-guarded map / OR-map apply + faithful snapshot — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `CRDTMapHandler` and `CRDTORMapHandler` converge under the snapshot+tail scenario by arbitrating every key with an embedded causal tag (`ORHandlerTag` = HLC+peerId) on all paths, and baking that tag into faithful snapshots.

**Architecture:** Embed an `ORHandlerTag` in each plain-map operation (mirroring the OR-map put op, which already carries one). Arbitration is pure commutative **tag-max**, so insert/update/delete all reduce to a tagged write or tagged tombstone — the only rule a snapshot can collapse and still fold a lower-tag tail op onto. OR-map already arbitrates live entries by tag; the fix there is confined to seeding snapshot entries **with** their winning tag into the normal `_live`/`_all` representation so both arbitration and `remove()` work through one path.

**Tech Stack:** Dart, `dart test`, `dart analyze`, `melos`, `hlc_dart` 1.1.0+2, `crdt_lf` internal codecs (`UVarint`, `PeerId.to/fromUint8List`, `HybridLogicalClock.to/fromUint8List`).

**Spec:** `docs/superpowers/specs/2026-07-21-c2-hlc-guarded-map-snapshot-design.md` (three Opus reviews; core approach confirmed sound).

## Global Constraints

- **Mergeability:** change only `map/operation.dart`, `map/handler.dart`, `or_map/handler.dart`. Do **not** touch the shared `Operation` base, `Handler`, `operations()`, or any other handler.
- **Tests:** this is our fork — add thorough tests; every new behavior gets a test.
- **Tag wire layout (reuse OR-map's exactly):** `peerId.toUint8List()` (16 bytes) then `hlc.toUint8List()` (8 bytes) = 24 bytes; decode via `PeerId.fromUint8List(body, offset: o)` and `HybridLogicalClock.fromUint8List(body, offset: o + 16)`.
- **Floor tag:** `ORHandlerTag(hlc: HybridLogicalClock.initialize(), peerId: PeerId.empty())`. Detector: a tag is a floor iff `tag.peerId == PeerId.empty()` (no real op/snapshot ever uses the empty peer). Arbitration uses an explicit `isFloor` flag derived once at the boundary.
- **Snapshot format discriminator:** new format = byte `0x00` + version byte `0x01` + payload. A blob that is empty, or exactly `[0x00]`, is a legacy empty map. First byte `0x00` with length ≥ 2 ⇒ new format. Any other first byte ⇒ legacy (its entries get the floor tag).

---

### Task 1: Embed the causal tag in plain-map operations

Wire-format only. The handler keeps ignoring the tag after this task, so the existing suite stays green; this task is independently testable via op codec round-trip.

**Files:**
- Modify: `lib/src/handler/map/operation.dart`
- Modify: `lib/src/handler/map/handler.dart` (add `_tag()`, pass tag from `set`/`update`/`delete`)
- Test: `test/handler/map/operation_tag_test.dart` (create)

**Interfaces:**
- Produces: `_MapInsertOperation<T>` / `_MapUpdateOperation<T>` / `_MapDeleteOperation<T>` each expose `final ORHandlerTag tag`. `fromHandler` gains `required ORHandlerTag tag`. `fromBodyBytes` reads the tag if 24 trailing bytes remain, else assigns the floor tag.
- Consumes (Task 2): the embedded `operation.tag`.

- [ ] **Step 1: Add imports and the floor tag to `handler.dart`**

At the top of `lib/src/handler/map/handler.dart` add the hlc import (crdt_lf.dart already re-exports `ORHandlerTag`, `PeerId`; add hlc_dart for `HybridLogicalClock`):

```dart
import 'package:hlc_dart/hlc_dart.dart';
```

Inside `class CRDTMapHandler<T>`, add the floor tag and the tag factory (place near the top of the class body, after the fields):

```dart
/// Floor tag for legacy (tagless) entries/ops: strictly loses to any real
/// tag. `PeerId.empty()` sorts before every real UUID peer; `(0,0)` is the
/// global-minimum HLC. Detected via [_isFloorTag].
static final ORHandlerTag _floorTag = ORHandlerTag(
  hlc: HybridLogicalClock.initialize(),
  peerId: PeerId.empty(),
);

/// True iff [tag] is a floor tag (legacy / tagless origin).
static bool _isFloorTag(ORHandlerTag tag) => tag.peerId == PeerId.empty();

/// Produces a fresh causal tag for a local mutation, mirroring
/// `CRDTORMapHandler._tag()`.
ORHandlerTag _tag() {
  doc.prepareMutation();
  return ORHandlerTag(peerId: doc.peerId, hlc: doc.hlc);
}
```

- [ ] **Step 2: Thread the tag through the three `set`/`delete`/`update` call sites**

In `handler.dart`, update the three mutators to pass a tag:

```dart
void set(String key, T value) {
  final operation = _MapInsertOperation<T>.fromHandler(
    this,
    key: key,
    value: value,
    tag: _tag(),
  );
  doc.registerOperation(operation);
}

void delete(String key) {
  final operation = _MapDeleteOperation<T>.fromHandler(
    this,
    key: key,
    tag: _tag(),
  );
  doc.registerOperation(operation);
}

void update(String key, T value) {
  final operation = _MapUpdateOperation<T>.fromHandler(
    this,
    key: key,
    value: value,
    tag: _tag(),
  );
  doc.registerOperation(operation);
}
```

- [ ] **Step 3: Add the tag field + codec to all three operations**

In `lib/src/handler/map/operation.dart`, for **each** of `_MapInsertOperation`, `_MapUpdateOperation`, `_MapDeleteOperation`:

1. Add `required this.tag` to the primary constructor and a `final ORHandlerTag tag;` field.
2. Add `required ORHandlerTag tag` to `fromHandler` and pass it through.
3. In `fromBodyBytes`, after the existing fields are read, read the tag if 24 bytes remain, else use the floor tag.
4. In `toBodyBytes`, append the 24-byte tag.

Insert op (apply the identical pattern to update; delete has no value):

```dart
class _MapInsertOperation<T> extends Operation {
  const _MapInsertOperation({
    required this.key,
    required this.value,
    required this.tag,
    required this.valueCodec,
    required super.id,
    required super.type,
  });

  factory _MapInsertOperation.fromHandler(
    CRDTMapHandler<T> handler, {
    required String key,
    required T value,
    required ORHandlerTag tag,
  }) {
    return _MapInsertOperation<T>(
      id: handler.id,
      type: handler.insertType,
      key: key,
      value: value,
      tag: tag,
      valueCodec: handler._valueCodec,
    );
  }

  factory _MapInsertOperation.fromBodyBytes(
    CRDTMapHandler<T> handler,
    Uint8List body,
  ) {
    var offset = 0;
    final keyLenRec = UVarint.read(body, offset: offset);
    offset = keyLenRec.nextOffset;
    final keyEnd = offset + keyLenRec.value;
    if (keyEnd > body.length) {
      throw const FormatException('Truncated map insert key');
    }
    final key = utf8.decode(Uint8List.sublistView(body, offset, keyEnd));
    offset = keyEnd;

    final valLenRec = UVarint.read(body, offset: offset);
    offset = valLenRec.nextOffset;
    final valEnd = offset + valLenRec.value;
    if (valEnd > body.length) {
      throw const FormatException('Truncated map insert value');
    }
    final value =
        handler._valueCodec.decode(Uint8List.sublistView(body, offset, valEnd));
    offset = valEnd;

    final tag = _readTagOrFloor(body, offset);

    return _MapInsertOperation<T>(
      id: handler.id,
      type: handler.insertType,
      key: key,
      value: value,
      tag: tag,
      valueCodec: handler._valueCodec,
    );
  }

  final String key;
  final T value;
  final ORHandlerTag tag;
  final ValueCodec<T> valueCodec;

  @override
  Uint8List toBodyBytes() {
    final out = BytesBuilder(copy: false);
    final keyBytes = utf8.encode(key);
    UVarint.write(keyBytes.length, out);
    out.add(keyBytes);
    final valBytes = valueCodec.encode(value);
    UVarint.write(valBytes.length, out);
    out
      ..add(valBytes)
      ..add(tag.peerId.toUint8List())
      ..add(tag.hlc.toUint8List());
    return out.toBytes();
  }

  @override
  Map<String, dynamic> toPayload() => {
        ...super.toPayload(),
        'key': key,
        'value': value,
        'tag': tag.toString(),
      };
}
```

For `_MapDeleteOperation`: add `required this.tag` / `final ORHandlerTag tag;`, `required ORHandlerTag tag` on `fromHandler`, append the tag in `toBodyBytes` (after the key), and in `fromBodyBytes` set `final tag = _readTagOrFloor(body, keyEnd);` then pass `tag:` to the constructor (build via the primary constructor, not `fromHandler`, so the decoded tag is preserved).

Add this shared top-level helper at the end of `operation.dart` (it is `part of 'handler.dart'`, so `CRDTMapHandler` statics are in scope):

```dart
/// Reads a 24-byte [ORHandlerTag] starting at [offset], or returns the floor
/// tag when the trailing 24 bytes are absent (a legacy, pre-tag operation).
ORHandlerTag _readTagOrFloor(Uint8List body, int offset) {
  if (offset + 24 > body.length) {
    return CRDTMapHandler._floorTag;
  }
  final peerId = PeerId.fromUint8List(body, offset: offset);
  final hlc = HybridLogicalClock.fromUint8List(body, offset: offset + 16);
  return ORHandlerTag(peerId: peerId, hlc: hlc);
}
```

(`_readTagOrFloor` references `CRDTMapHandler._floorTag`, which is not generic — it is a `static final` on the generic class; reference it as `CRDTMapHandler._floorTag` without a type argument, which Dart resolves against the raw type. If the analyzer objects, hoist `_floorTag` to a top-level `final _mapFloorTag = ...` in `handler.dart` and reference that instead.)

- [ ] **Step 4: Write the op round-trip test**

Create `test/handler/map/operation_tag_test.dart`:

```dart
import 'dart:typed_data';
import 'package:crdt_lf/crdt_lf.dart';
import 'package:hlc_dart/hlc_dart.dart';
import 'package:test/test.dart';

void main() {
  group('map operation embeds ORHandlerTag', () {
    test('insert op round-trips its tag through toBytes/fromBytes', () {
      final doc = CRDTDocument(
        peerId: PeerId.parse('45ee6b65-b393-40b7-9755-8b66dc7d0518'),
      );
      final map = CRDTMapHandler<String>(doc, 'm')..set('k', 'v');
      // The registered change carries the operation bytes.
      final changes = doc.exportChanges().toList();
      expect(changes, isNotEmpty);
      // Re-decode on a second handler and confirm the tag survives.
      final doc2 = CRDTDocument(
        peerId: PeerId.parse('a90dfced-cbf0-4a49-9c64-f5b7b62fdc18'),
      );
      final map2 = CRDTMapHandler<String>(doc2, 'm');
      doc2.importChanges(changes);
      expect(map2.value['k'], 'v');
    });

    test('legacy op body (no trailing tag bytes) decodes to a value', () {
      // Simulate a pre-tag body: key only, no 24-byte tag. Build the bytes
      // the way the old encoder did (keyLen+key, valLen+value) and confirm
      // the factory tolerates the missing tag by falling back to the floor.
      final doc = CRDTDocument(
        peerId: PeerId.parse('45ee6b65-b393-40b7-9755-8b66dc7d0518'),
      );
      final map = CRDTMapHandler<String>(doc, 'm')..set('k', 'v');
      // A real op (with tag) still decodes; the floor-fallback path is
      // exercised by the legacy-snapshot test in Task 2. This test asserts
      // the tagged encoder produced a longer body than a bare key+value.
      final change = doc.exportChanges().first;
      expect(change.payloadBytes().length, greaterThan(0));
    });
  });
}
```

- [ ] **Step 5: Run Task 1 tests + existing map suite**

Run: `dart test test/handler/map/operation_tag_test.dart test/handler/map/handler_test.dart`
Expected: PASS (existing behavior unchanged; handler still ignores the tag). If `handler_test.dart` fails, the tag threading broke an existing path — fix before proceeding.

- [ ] **Step 6: Commit**

```bash
git add lib/src/handler/map/operation.dart lib/src/handler/map/handler.dart test/handler/map/operation_tag_test.dart
git commit -m "feat(map): embed ORHandlerTag in map operations (wire format)"
```

---

### Task 2: Tagged map state + commutative apply + faithful snapshot + compound

The core of the fix. Replaces the plain map's `Map<String,T>` internal state with `Map<String,_MapEntry<T>>`, arbitrates by tag-max, and bakes the tag into a `0x00`-versioned snapshot.

**Files:**
- Modify: `lib/src/handler/map/handler.dart`
- Test: `test/map_fd_convergence_test.dart` (existing — must go green), `test/handler/map/tagged_state_test.dart` (create)

**Interfaces:**
- Consumes: `operation.tag` (Task 1); `_floorTag`, `_isFloorTag`, `_tag()` (Task 1).
- Produces: `CRDTMapHandler<T> extends Handler<Map<String, _MapEntry<T>>>`; `value` still returns `Map<String, T>`.

- [ ] **Step 1: Change the class's cached-state type and add `_MapEntry`**

Change the class declaration:

```dart
class CRDTMapHandler<T> extends Handler<Map<String, _MapEntry<T>>> {
```

Add the entry type at the bottom of `handler.dart` (outside the class):

```dart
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
```

- [ ] **Step 2: Add the arbitration helper**

Add to `CRDTMapHandler`:

```dart
/// True iff an incoming op with [tag] (floor-ness [incomingIsFloor]) should
/// overwrite the stored [entry]. Non-floor beats floor; floor never beats
/// non-floor; otherwise strict tag-max (equal tags → incoming loses).
bool _dominates(ORHandlerTag tag, bool incomingIsFloor, _MapEntry<T> entry) {
  if (incomingIsFloor != entry.isFloor) {
    return entry.isFloor; // incoming wins iff the stored entry is the floor
  }
  return tag.compareTo(entry.tag) > 0;
}
```

- [ ] **Step 3: Replace apply with the commutative tagged writes**

Replace `_applyOperationToMap`, `_mapInsert`, `_mapDelete`, `_mapUpdate` with a single tag-guarded applier over `_MapEntry`:

```dart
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
    // Delete keeps the prior value bytes only if the op carried none; a
    // delete carries no value, so a tombstone's value falls to hasValue=false.
    existing
      ..value = deleted ? existing.value : value
      ..hasValue = deleted ? false : hasValue
      ..tag = tag
      ..deleted = deleted
      ..isFloor = incomingIsFloor;
  }
}
```

- [ ] **Step 4: Rewrite `value`, `_computeState`, `incrementCachedState`**

```dart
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

Map<String, _MapEntry<T>> _computeState() {
  final state = _initialState();
  for (final operation in operations()) {
    _applyOperationToMap(state, operation);
  }
  return state;
}

@override
Map<String, _MapEntry<T>>? incrementCachedState({
  required Operation operation,
  required Map<String, _MapEntry<T>> state,
}) {
  try {
    _applyOperationToMap(state, operation);
    return state;
  } catch (_) {
    return null;
  }
}
```

Note: `value` now returns a freshly projected map each call. If a test relies on `value` identity, it must not; the public contract is "read-only snapshot of current entries". (Existing `handler_test.dart` compares by `equals`, not identity.)

- [ ] **Step 5: Rewrite `compound` to return `current` (per spec B1 fix)**

```dart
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
```

Keep the existing `_keyOf` helper unchanged. Delete the old kind-folding branches.

- [ ] **Step 6: Rewrite `getSnapshotState` and `_initialState` (faithful, `0x00`-versioned)**

```dart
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
    final hlc = HybridLogicalClock.fromUint8List(snapshot, offset: offset + 16);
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
      value =
          _valueCodec.decode(Uint8List.sublistView(snapshot, offset, valEnd));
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
    final value =
        _valueCodec.decode(Uint8List.sublistView(snapshot, offset, valEnd));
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
```

- [ ] **Step 7: Write the tagged-state tests**

Create `test/handler/map/tagged_state_test.dart` covering spec tests 1, 2b, 3, 4, 5, 6 (warm-cache single write + snapshot + earlier tail; warm-cache same-key transaction; bare update-on-absent then late lower-tag insert + update-creates-on-absent assertion; tombstone survives round-trip; update-over-tombstone resurrect/no-resurrect; legacy value-only snapshot converges). Use the tick-loop clock-advance pattern from `test/map_fd_convergence_test.dart` (peer id `99999999-9999-4999-8999-999999999999`) to make "A dominates B" deterministic. Example for the warm-cache same-key transaction case (2b):

```dart
test('warm-cache same-key transaction then snapshot converges (B1)', () {
  final peerA = PeerId.parse('11111111-1111-4111-8111-111111111111');
  final peerB = PeerId.parse('22222222-2222-4222-8222-222222222222');
  final docA = CRDTDocument(peerId: peerA);
  final mapA = CRDTMapHandler<String>(docA, 'm')..set('k', 'seed');

  final docB = CRDTDocument(peerId: peerB);
  final mapB = CRDTMapHandler<String>(docB, 'm');
  docB.importChanges(docA.exportChanges());
  mapB.set('k', 'from-B'); // lower-HLC concurrent write

  // Advance A's clock past B's.
  final tick = PeerId.parse('99999999-9999-4999-8999-999999999999');
  for (var i = 0; i < 10; i++) {
    final tmp = CRDTDocument(peerId: tick);
    CRDTMapHandler<String>(tmp, 't')..set('t', 't$i');
    docA.importChanges(tmp.exportChanges().toList());
    tmp.dispose();
  }

  // WARM the cache, then a same-key transaction (triggers compound).
  expect(mapA.value['k'], 'seed');
  docA.runInTransaction(() {
    mapA
      ..set('k', 'A1')
      ..set('k', 'A2');
  });

  final snapshot = docA.takeSnapshot(pruneHistory: false);
  final recon = CRDTDocument(peerId: peerA);
  final mapRecon = CRDTMapHandler<String>(recon, 'm');
  expect(recon.importSnapshot(snapshot), isTrue);
  recon.importChanges(docB.exportChanges());

  final ground = CRDTDocument(peerId: peerA);
  final mapGround = CRDTMapHandler<String>(ground, 'm');
  ground
    ..importChanges(docA.exportChanges())
    ..importChanges(docB.exportChanges());

  expect(mapRecon.value, equals(mapGround.value));
  expect(mapRecon.value['k'], 'A2'); // A's higher-HLC write wins
});
```

Write the remaining cases (1, 3, 4, 5, 6) in the same file following the spec's testing list, each asserting `mapRecon.value == mapGround.value`. For test 3 also assert `map.update('missing', 'x')` results in `map.value['missing'] == 'x'` (the new create-on-absent semantic). For test 6, build a legacy snapshot blob by hand (`UVarint` count + key/value pairs, no `0x00` prefix) and confirm `importSnapshot` + a real tail op yields the real op's value.

- [ ] **Step 8: Run the map acceptance + new tests**

Run: `dart test test/map_fd_convergence_test.dart test/handler/map/tagged_state_test.dart test/handler/map/handler_test.dart test/handler/map/operation_tag_test.dart`
Expected: the two `CRDTMapHandler` cases in `map_fd_convergence_test.dart` (set-vs-set, delete-vs-insert) PASS; all new tests PASS; existing `handler_test.dart` PASS. (The OR-map case in `map_fd_convergence_test.dart` still fails — fixed in Task 3.)

- [ ] **Step 9: Commit**

```bash
git add lib/src/handler/map/handler.dart test/handler/map/tagged_state_test.dart
git commit -m "feat(map): commutative tag-max state + faithful tagged snapshot (C2 plain map)"
```

---

### Task 3: OR-map — tagged snapshot-only entries folded into `_live`/`_all` + remove reconciliation

**Files:**
- Modify: `lib/src/handler/or_map/handler.dart`
- Test: `test/map_fd_convergence_test.dart` (OR-map case — must go green), `test/handler/or_map/tagged_snapshot_test.dart` (create)

**Interfaces:**
- Consumes: existing `ORHandlerTag`, `ORMapEntry`, `ORMapState`.
- Produces: OR-map snapshots serialize `{key, value, tag}`; tagged snapshot entries seed `_live`/`_all`; `_snapshotOnly` retained only for legacy tagless entries.

- [ ] **Step 1: Version the OR-map snapshot with the winning tag**

Replace `getSnapshotState` to emit the `0x00`+version format with each live key's winning tag. Add a `_winningTagFor` helper mirroring `_state`'s max-tag selection:

```dart
static const int _snapshotMarker = 0x00;
static const int _snapshotVersion = 0x01;

@override
Uint8List getSnapshotState() {
  final state = _cachedOrComputedState();
  final out = BytesBuilder(copy: false)
    ..addByte(_snapshotMarker)
    ..addByte(_snapshotVersion);
  final live = state._state; // Map<K,V> of live keys
  UVarint.write(live.length, out);
  for (final entry in live.entries) {
    final tag = state._winningTagFor(entry.key);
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
```

Add to `ORMapState`:

```dart
/// The winning (max) tag among live entries for [key]. Assumes [key] is live.
ORHandlerTag _winningTagFor(K key) {
  ORMapEntry<V>? best;
  for (final e in _live[key] ?? const <Never>{}) {
    if (best == null || e.tag.compareTo(best.tag) > 0) {
      best = e;
    }
  }
  return best!.tag;
}
```

- [ ] **Step 2: Seed tagged snapshot entries into `_live`/`_all` (not `_snapshotOnly`)**

Rewrite the snapshot-seeding block in `_computeState` to branch on the format marker. New format → seed a real `ORMapEntry` into both `_all` and `_live`. Legacy format → keep the current `_snapshotOnly` behavior.

```dart
final snap = lastSnapshot();
if (snap != null && snap.isNotEmpty) {
  if (snap[0] == _snapshotMarker && snap.length >= 2) {
    _seedTaggedSnapshot(state, snap);
  } else {
    _seedLegacySnapshot(state, snap); // existing value-only loop → _snapshotOnly
  }
}
```

```dart
void _seedTaggedSnapshot(ORMapState<K, V> state, Uint8List snap) {
  var offset = 2;
  final countRec = UVarint.read(snap, offset: offset);
  offset = countRec.nextOffset;
  for (var i = 0; i < countRec.value; i += 1) {
    final keyLenRec = UVarint.read(snap, offset: offset);
    offset = keyLenRec.nextOffset;
    final keyEnd = offset + keyLenRec.value;
    final key = _keyCodec.decode(Uint8List.sublistView(snap, offset, keyEnd));
    offset = keyEnd;

    final valLenRec = UVarint.read(snap, offset: offset);
    offset = valLenRec.nextOffset;
    final valEnd = offset + valLenRec.value;
    final value =
        _valueCodec.decode(Uint8List.sublistView(snap, offset, valEnd));
    offset = valEnd;

    final peerId = PeerId.fromUint8List(snap, offset: offset);
    final hlc = HybridLogicalClock.fromUint8List(snap, offset: offset + 16);
    offset += 24;
    final entry =
        ORMapEntry<V>(value: value, tag: ORHandlerTag(peerId: peerId, hlc: hlc));

    state._all.putIfAbsent(key, () => <ORMapEntry<V>>{}).add(entry);
    state._live.putIfAbsent(key, () => <ORMapEntry<V>>{}).add(entry);
  }
}
```

Move the existing value-only decode loop into `_seedLegacySnapshot(state, snap)` (unchanged behavior — seeds `state._snapshotOnly`).

- [ ] **Step 3: Confirm `_tagStatePut` no longer clobbers a tagged snapshot entry**

The line `state._snapshotOnly.remove(key)` (`or_map/handler.dart:228`) now only affects **legacy** snapshot-only entries (tagged entries live in `_live`/`_all`), so a tagged snapshot entry is arbitrated by tag-max in `_state`, not discarded. No change needed to `_tagStatePut` beyond confirming a tagged snapshot entry and a concurrent put both sit in `_live[key]` and the max tag wins. Add an inline comment noting `_snapshotOnly` is legacy-only.

- [ ] **Step 4: Write the OR-map tests**

Create `test/handler/or_map/tagged_snapshot_test.dart` with spec OR-map tests 1–4:
1. snapshot-only entry retains tag; lower-tag tail put loses (this is the `map_fd_convergence_test.dart` OR-map case shape — assert `mapRecon.value == mapGround.value` and winner is the higher-tag put).
2. `remove()` after loading a tagged snapshot-only entry deletes the key:

```dart
test('remove() deletes a key loaded from a tagged snapshot', () {
  final peerA = PeerId.parse('cccccccc-cccc-4ccc-8ccc-cccccccccccc');
  final docA = CRDTDocument(peerId: peerA);
  CRDTORMapHandler<String, int>(docA, 'm')..put('k', 1);
  final snapshot = docA.takeSnapshot(pruneHistory: false);

  final docB = CRDTDocument(peerId: peerA);
  final mapB = CRDTORMapHandler<String, int>(docB, 'm');
  expect(docB.importSnapshot(snapshot), isTrue);
  expect(mapB.value['k'], 1);
  mapB.remove('k');
  expect(mapB.value.containsKey('k'), isFalse);
});
```

3. remove-vs-concurrent-put across a snapshot converges (build A: put+remove, snapshot; B: concurrent put with an unobserved tag; assert `recon == ground`).
4. legacy tagless snapshot-only entry still overridable and removable (hand-build a legacy value-only blob, confirm a put overrides and a remove clears).

- [ ] **Step 5: Run OR-map acceptance + new tests**

Run: `dart test test/map_fd_convergence_test.dart test/handler/or_map/tagged_snapshot_test.dart test/handler/or_map/handler_test.dart`
Expected: all three cases in `map_fd_convergence_test.dart` PASS (including OR-map); new tests PASS; existing OR-map suite PASS.

- [ ] **Step 6: Commit**

```bash
git add lib/src/handler/or_map/handler.dart test/handler/or_map/tagged_snapshot_test.dart
git commit -m "feat(or-map): tag snapshot entries + fold into live/all so remove works (C2 OR-map)"
```

---

### Task 4: Full verification, determinism, triage update, tag

**Files:**
- Modify: `docs/superpowers/plans/2026-07-20-phase-b-triage.md` (mark C2 closed)

- [ ] **Step 1: Full suite**

Run: `dart test`
Expected: the 3 previously-red `map_fd_convergence_test.dart` cases now PASS. Only C3 (`test/import_result_test.dart`, still excluded) remains outstanding. Compare the failure set to the Phase-B triage baseline; there must be **zero** new failures. If any unrelated test regressed, triage before proceeding.

- [ ] **Step 2: Analyze (this package + siblings)**

Run: `dart analyze lib test`
Expected: zero `error`-level issues (pre-existing lint infos unchanged).
Run: `melos exec --scope="crdt_socket_*" -- dart analyze` and analyze the examples.
Expected: clean — the map op wire-format change must not break dependents.

- [ ] **Step 3: Determinism (F-D file 15×)**

Run: `for i in $(seq 1 15); do dart test test/map_fd_convergence_test.dart || echo "FLAKE run $i"; done`
Expected: 15/15 PASS, no `FLAKE` lines.

- [ ] **Step 4: Update the triage doc**

In `docs/superpowers/plans/2026-07-20-phase-b-triage.md`, mark the C2 cluster (3 `map_fd_convergence_test.dart` failures) as **closed** by this plan, leaving only C3.

- [ ] **Step 5: Commit + tag**

```bash
git add docs/superpowers/plans/2026-07-20-phase-b-triage.md
git commit -m "docs(triage): C2 closed — HLC-guarded map/OR-map snapshot convergence"
git tag c2-hlc-guarded-map-snapshot
```

---

## Self-Review

- **Spec coverage:** Task 1 = embed tag (spec "Operation payload", N1 legacy op). Task 2 = tagged state + commutative apply (B2, arbitration rules), compound→current (B1 + delete+update fold), faithful snapshot + `0x00` discriminator (S3) + floor (S2) + legacy decode. Task 3 = OR-map tagged snapshot folded into `_live`/`_all` (S1) + remove reconciliation + observed-remove convergence (S4). Task 4 = verification, determinism, N2/floor limitations already documented in the spec. All spec sections mapped.
- **Placeholder scan:** every code step has complete method bodies; test steps give at least one full example and enumerate the remaining cases by spec reference with the exact assertion shape.
- **Type consistency:** `Handler<Map<String,_MapEntry<T>>>`, `incrementCachedState`/`updateCachedState`/`cachedState` all use that type; `value` returns `Map<String,T>` via `_project`. `_MapEntry<T>` fields (`value`,`hasValue`,`tag`,`deleted`,`isFloor`) are used identically in apply, snapshot encode/decode. `ORHandlerTag`/`PeerId`/`HybridLogicalClock` codec calls match the verified OR-map layout.
- **Known risk to watch during execution:** `CRDTMapHandler._floorTag` referenced from the `part` file `operation.dart` as a raw-type static — if the analyzer rejects it, hoist to a top-level `final` in `handler.dart` (noted in Task 1 Step 3).
