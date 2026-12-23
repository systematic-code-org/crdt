import 'dart:convert';
import 'dart:typed_data';

/// Encodes [text] as UTF-8, keeping half characters.
///
/// Dart strings are UTF-16, where a character outside the basic plane (an
/// emoji, a rare Chinese character) is two units, a surrogate pair. A Fugue
/// text stores one node per unit, so each half is encoded alone. UTF-8 has no
/// form for a half and `utf8.encode` writes U+FFFD, which loses it. Here a
/// half is written with the three bytes UTF-8 would use for its number
/// (known as WTF-8). Text without a lone half gives plain UTF-8.
Uint8List encodeText(String text) {
  if (!_hasLoneHalf(text)) {
    return Uint8List.fromList(utf8.encode(text));
  }
  final out = BytesBuilder(copy: false);
  // `runes` joins pairs and gives a lone half as its own number.
  for (final rune in text.runes) {
    if (_isHalf(rune)) {
      out
        ..addByte(0xE0 | (rune >> 12))
        ..addByte(0x80 | ((rune >> 6) & 0x3F))
        ..addByte(0x80 | (rune & 0x3F));
    } else {
      out.add(utf8.encode(String.fromCharCode(rune)));
    }
  }
  return out.toBytes();
}

/// Decodes what [encodeText] wrote, and any UTF-8.
String decodeText(Uint8List bytes) {
  final out = StringBuffer();
  var start = 0;
  for (var i = 0; i + 2 < bytes.length; i++) {
    // Valid UTF-8 never has 0xED followed by 0xA0 or more.
    if (bytes[i] != 0xED || bytes[i + 1] < 0xA0) {
      continue;
    }
    if (bytes[i + 1] > 0xBF || bytes[i + 2] < 0x80 || bytes[i + 2] > 0xBF) {
      throw const FormatException('Malformed half character');
    }
    out
      ..write(_decodeUtf8(Uint8List.sublistView(bytes, start, i)))
      ..writeCharCode(
        0xD000 | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F),
      );
    start = i + 3;
    i += 2;
  }
  if (start == 0) {
    return _decodeUtf8(bytes);
  }
  out.write(_decodeUtf8(Uint8List.sublistView(bytes, start)));
  return out.toString();
}

/// `utf8.decode` takes a leading U+FEFF for a byte order mark and drops it. In
/// a text it is a character like any other: without it every later offset
/// would be one too small.
String _decodeUtf8(Uint8List bytes) {
  final text = utf8.decode(bytes);
  final hasMark = bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF;
  return hasMark ? '\uFEFF$text' : text;
}

/// Whether [offset] lies between the two halves of one character of [text].
bool splitsCharacter(String text, int offset) =>
    offset > 0 &&
    offset < text.length &&
    _isHigh(text.codeUnitAt(offset - 1)) &&
    _isLow(text.codeUnitAt(offset));

bool _hasLoneHalf(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (!_isHalf(unit)) {
      continue;
    }
    if (_isHigh(unit) && splitsCharacter(text, i + 1)) {
      i++;
    } else {
      return true;
    }
  }
  return false;
}

bool _isHalf(int unit) => unit >= 0xD800 && unit <= 0xDFFF;
bool _isHigh(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
bool _isLow(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
