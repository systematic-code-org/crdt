import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  test('nodes getter is index-aligned with value', () {
    final doc = CRDTDocument();
    final text = CRDTFugueTextHandler(doc, 'text');
    text.insert(0, 'abc');

    final nodes = text.nodes;
    expect(nodes.map((n) => n.value).join(), equals('abc'));
    expect(nodes.length, equals(text.value.length));
  });
}
