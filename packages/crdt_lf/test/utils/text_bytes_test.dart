import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:crdt_lf/src/utils/text_bytes.dart';
import 'package:test/test.dart';

/// Characters of two UTF-16 units, and emoji joined from several characters.
const _samples = {
  'emoji': 'a😀b',
  'rare Chinese': '𠮷野家と𩸽',
  'maths': '𝔸𝑥² + 𝛽 = 𝟘',
  'music and old scripts': '𝄞 𓀀 𐍈',
  'family': 'x👨‍👩‍👧‍👦y',
  'flags': '🇯🇵🇫🇷',
  'skin tones': '👍🏽👍🏿',
  'keycap and heart': '1️⃣ ❤️‍🔥',
  'first and last character': '\u{10000}\u{10FFFF}',
  'plain': 'é 中 ﷺ \u{FFFD} \u{E000} \uD7FF',
};

void main() {
  CRDTFugueTextHandler open(CRDTDocument doc) =>
      CRDTFugueTextHandler(doc, 'body');

  /// The text after storing every change as bytes and reading them again.
  String stored(CRDTDocument doc) {
    final copy = CRDTDocument(peerId: PeerId.generate());
    final text = open(copy);
    copy.importChanges([
      for (final change in doc.exportChanges())
        Change.fromBytes(change.toBytes()),
    ]);
    return text.value;
  }

  test('text without a lone half is plain UTF-8', () {
    for (final text in _samples.values) {
      expect(encodeText(text), utf8.encode(text));
      expect(decodeText(encodeText(text)), text);
    }
  });

  test('any units come back, also lone halves', () {
    final random = Random(1);
    const units = [0x41, 0xE9, 0x4E2D, 0xD7FF, 0xD800, 0xD83D, 0xDBFF];
    const more = [0xDC00, 0xDE00, 0xDFFF, 0xE000, 0xFEFF, 0xFFFD, 0xFFFF];
    final all = [...units, ...more];
    for (var i = 0; i < 2000; i++) {
      final text = String.fromCharCodes([
        for (var n = random.nextInt(8); n > 0; n--)
          all[random.nextInt(all.length)],
      ]);
      expect(decodeText(encodeText(text)).codeUnits, text.codeUnits);
    }
  });

  test('U+FEFF is a character, wherever it stands', () {
    for (final text in [
      '\uFEFF',
      '\uFEFF\uFEFF',
      '\uFEFFab',
      'a\uFEFFb',
      '\uD83D\uFEFFb',
      '\uFEFF\uD83D\uFEFF',
    ]) {
      expect(decodeText(encodeText(text)).codeUnits, text.codeUnits);
    }

    final doc = CRDTDocument(peerId: PeerId.generate());
    open(doc).insert(0, 'ab\uFEFFcd😀');
    final copy = CRDTDocument(peerId: PeerId.generate());
    final text = open(copy);
    copy.importChanges([
      for (final change in doc.exportChanges())
        Change.fromBytes(change.toBytes()),
    ]);
    expect(text.length, 7);
    text.insert(4, '|');
    expect(text.value, 'ab\uFEFFc|d😀');
  });

  test('broken bytes are refused', () {
    for (final bytes in [
      [0xED, 0xA0, 0x41],
      [0xED, 0xC0, 0x80],
      [0xED, 0xA0],
      [0xFF],
    ]) {
      expect(
        () => decodeText(Uint8List.fromList(bytes)),
        throwsFormatException,
      );
    }
  });

  _samples.forEach((name, sample) {
    test('$name survives the stored bytes and a snapshot', () {
      final doc = CRDTDocument(peerId: PeerId.generate());
      final text = open(doc)..insert(0, 'start $sample end');
      expect(stored(doc), 'start $sample end');

      // Typed right before and right after it, then changed as a whole text.
      text
        ..insert(6, '<')
        ..insert(7 + sample.length, '>');
      expect(stored(doc), 'start <$sample> end');
      text.change('start <$sample$sample> end');
      expect(stored(doc), 'start <$sample$sample> end');
      text.change('start <> end');
      expect(stored(doc), 'start <> end');
      text.change(sample);

      final copy = CRDTDocument(peerId: PeerId.generate());
      final copied = open(copy);
      copy.importSnapshot(doc.takeSnapshot(pruneHistory: false));
      expect(copied.value, sample);

      final plainDoc = CRDTDocument(peerId: PeerId.generate());
      CRDTTextHandler(plainDoc, 'plain')
        ..insert(0, sample)
        ..change('$sample!');
      final plainCopy = CRDTDocument(peerId: PeerId.generate());
      final plain = CRDTTextHandler(plainCopy, 'plain');
      plainCopy.importChanges([
        for (final change in plainDoc.exportChanges())
          Change.fromBytes(change.toBytes()),
      ]);
      expect(plain.value, '$sample!');
    });
  });

  test('two people change the same emoji: both characters stay whole', () {
    final a = CRDTDocument(peerId: PeerId.generate());
    final b = CRDTDocument(peerId: PeerId.generate());
    final textA = open(a)..insert(0, 'x😀y');
    final textB = open(b);
    b.importChanges(a.exportChanges());
    // These share their first half.
    textA.change('x😁y');
    textB.change('x😂y');
    final fromA = a.exportChanges();
    a.importChanges(b.exportChanges());
    b.importChanges(fromA);
    expect(textA.value, textB.value);
    expect(textA.value, anyOf('x😁😂y', 'x😂😁y'));
  });

  test('a comparison never cuts a character', () {
    final random = Random(2);
    const parts = ['a', 'b', '中', '😀', '😁', '😂', '𠮷', '🇯🇵', '👍🏽', '\n'];
    String make() => [
          for (var n = random.nextInt(14); n > 0; n--)
            parts[random.nextInt(parts.length)],
        ].join();
    for (var i = 0; i < 3000; i++) {
      final before = make();
      final after = make();
      final rebuilt = StringBuffer();
      var oldAt = 0;
      var newAt = 0;
      for (final segment in myersDiff(before, after)) {
        expect(segment.oldStart, oldAt);
        expect(segment.newStart, newAt);
        oldAt = segment.oldEnd;
        newAt = segment.newEnd;
        expect(encodeText(segment.text), utf8.encode(segment.text));
        if (segment.op != DiffOp.insert) {
          expect(before.substring(segment.oldStart, oldAt), segment.text);
        }
        if (segment.op != DiffOp.remove) {
          expect(after.substring(segment.newStart, newAt), segment.text);
          rebuilt.write(segment.text);
        }
      }
      expect(oldAt, before.length);
      expect(rebuilt.toString(), after);
      // A lone half would have become U+FFFD here.
      for (final segment in myersDiff(before, after)) {
        expect(utf8.decode(utf8.encode(segment.text)), segment.text);
      }
    }
  });
}
