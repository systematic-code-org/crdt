import 'package:crdt_lf/crdt_lf.dart';
import 'package:test/test.dart';

void main() {
  // Deleting used to take a pass over the text for every character deleted:
  // minutes at this size, against about a second. A test timeout cannot stop
  // a loop that never yields, so the time is measured. The bound is far from
  // both.
  test('a large delete in a warm document finishes promptly', () {
    final text = CRDTFugueTextHandler(CRDTDocument(), 'text')
      ..insert(0, 'a' * 100000)
      ..insert(100000, 'b' * 200000)
      ..insert(300000, 'c' * 100000);
    expect(text.value.length, 400000);

    final watch = Stopwatch()..start();
    text.delete(100000, 200000);

    expect(text.value, '${'a' * 100000}${'c' * 100000}');
    expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
  }, timeout: const Timeout(Duration(minutes: 10)));
}
