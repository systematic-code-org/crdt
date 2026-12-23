import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

/// One inserted run is a chain as deep as the run is long, so nothing may walk
/// the tree by recursion.
void main() {
  const length = 100000;
  final long = 'abcdefghij' * (length ~/ 10);

  test('a long run can be read, edited and read again', () {
    final doc = CRDTDocument(peerId: PeerId.generate());
    final text = CRDTFugueTextHandler(doc, 'body')..insert(0, long);
    expect(text.value, long);
    text
      ..insert(length ~/ 2, 'XY')
      ..delete(0, 1);
    expect(
      text.value,
      '${long.substring(1, length ~/ 2)}XY${long.substring(length ~/ 2)}',
    );
  });

  for (final at in [40, length ~/ 2, length - 40, length]) {
    test('a long paste at $at of a long run is quick', () {
      final a = CRDTDocument(peerId: PeerId.generate());
      final b = CRDTDocument(peerId: PeerId.generate());
      final textB = CRDTFugueTextHandler(b, 'body');
      final textA = CRDTFugueTextHandler(a, 'body')..insert(0, long);
      final pasted = 'PASTED....' * (length ~/ 10);
      final expected = long.replaceRange(at, at, pasted);

      final watch = Stopwatch()..start();
      textA.insert(at, pasted);
      expect(textA.value == expected, isTrue);
      // The same path when the change is replayed.
      b.importChanges(a.exportChanges());
      expect(textB.value == expected, isTrue);
      // Minutes when every character climbs through all those before it.
      expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
    });
  }

  test('a long run typed before existing text can be read', () {
    final doc = CRDTDocument(peerId: PeerId.generate());
    final text = CRDTFugueTextHandler(doc, 'body')
      ..insert(0, 'end')
      ..insert(0, long);
    expect(text.value, '${long}end');
  });

  test('another peer reads a long run it received', () {
    final a = CRDTDocument(peerId: PeerId.generate());
    final b = CRDTDocument(peerId: PeerId.generate());
    final textB = CRDTFugueTextHandler(b, 'body');
    CRDTFugueTextHandler(a, 'body').insert(0, long);
    b.importChanges(a.exportChanges());
    expect(textB.value, long);
  });

  test('a long chain survives toJson and fromJson, which rebuilds the index',
      () {
    final peer = PeerId.generate();
    final tree = FugueTree<String>.empty()
      ..iterableInsert(0, [
        for (var i = 0; i < length; i++)
          FugueValueNode(id: FugueElementID(peer, i), value: long[i]),
      ]);
    final copy = FugueTree<String>.fromJson(tree.toJson());
    expect(copy.values().join(), long);
    expect(
      copy.findNodeAtPosition(length - 1),
      FugueElementID(peer, length - 1),
    );
  });
}
