part of 'handler.dart';

class _MapOperationFactory<T> {
  _MapOperationFactory(this.handler);
  final CRDTMapHandler<T> handler;

  Operation? fromBytes(Uint8List operationBytes) {
    final env = OperationEnvelopeCodec.decode(operationBytes);
    if (env.handlerId != handler.id) {
      return null;
    }

    if (env.handlerType != handler.handlerType) {
      return null;
    }

    final body = Uint8List.sublistView(operationBytes, env.bodyOffset);
    if (env.kind == OperationType.kindInsert) {
      return _MapInsertOperation<T>.fromBodyBytes(handler, body);
    } else if (env.kind == OperationType.kindDelete) {
      return _MapDeleteOperation<T>.fromBodyBytes(handler, body);
    } else if (env.kind == OperationType.kindUpdate) {
      return _MapUpdateOperation<T>.fromBodyBytes(handler, body);
    }

    return null;
  }
}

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

class _MapDeleteOperation<T> extends Operation {
  const _MapDeleteOperation({
    required this.key,
    required this.tag,
    required super.id,
    required super.type,
  });

  factory _MapDeleteOperation.fromHandler(
    CRDTMapHandler<T> handler, {
    required String key,
    required ORHandlerTag tag,
  }) {
    return _MapDeleteOperation<T>(
      id: handler.id,
      type: handler.deleteType,
      key: key,
      tag: tag,
    );
  }

  factory _MapDeleteOperation.fromBodyBytes(
    CRDTMapHandler<T> handler,
    Uint8List body,
  ) {
    var offset = 0;
    final keyLenRec = UVarint.read(body, offset: offset);
    offset = keyLenRec.nextOffset;
    final keyEnd = offset + keyLenRec.value;
    if (keyEnd > body.length) {
      throw const FormatException('Truncated map delete key');
    }
    final key = utf8.decode(Uint8List.sublistView(body, offset, keyEnd));
    final tag = _readTagOrFloor(body, keyEnd);
    return _MapDeleteOperation<T>(
      id: handler.id,
      type: handler.deleteType,
      key: key,
      tag: tag,
    );
  }

  final String key;
  final ORHandlerTag tag;

  @override
  Uint8List toBodyBytes() {
    final out = BytesBuilder(copy: false);
    final keyBytes = utf8.encode(key);
    UVarint.write(keyBytes.length, out);
    out
      ..add(keyBytes)
      ..add(tag.peerId.toUint8List())
      ..add(tag.hlc.toUint8List());
    return out.toBytes();
  }

  @override
  Map<String, dynamic> toPayload() => {
        ...super.toPayload(),
        'key': key,
        'tag': tag.toString(),
      };
}

class _MapUpdateOperation<T> extends Operation {
  const _MapUpdateOperation({
    required this.key,
    required this.value,
    required this.tag,
    required this.valueCodec,
    required super.id,
    required super.type,
  });

  factory _MapUpdateOperation.fromHandler(
    CRDTMapHandler<T> handler, {
    required String key,
    required T value,
    required ORHandlerTag tag,
  }) {
    return _MapUpdateOperation<T>(
      id: handler.id,
      type: handler.updateType,
      key: key,
      value: value,
      tag: tag,
      valueCodec: handler._valueCodec,
    );
  }

  factory _MapUpdateOperation.fromBodyBytes(
    CRDTMapHandler<T> handler,
    Uint8List body,
  ) {
    var offset = 0;
    final keyLenRec = UVarint.read(body, offset: offset);
    offset = keyLenRec.nextOffset;
    final keyEnd = offset + keyLenRec.value;
    if (keyEnd > body.length) {
      throw const FormatException('Truncated map update key');
    }
    final key = utf8.decode(Uint8List.sublistView(body, offset, keyEnd));
    offset = keyEnd;

    final valLenRec = UVarint.read(body, offset: offset);
    offset = valLenRec.nextOffset;
    final valEnd = offset + valLenRec.value;
    if (valEnd > body.length) {
      throw const FormatException('Truncated map update value');
    }
    final value =
        handler._valueCodec.decode(Uint8List.sublistView(body, offset, valEnd));
    offset = valEnd;

    final tag = _readTagOrFloor(body, offset);

    return _MapUpdateOperation<T>(
      id: handler.id,
      type: handler.updateType,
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
