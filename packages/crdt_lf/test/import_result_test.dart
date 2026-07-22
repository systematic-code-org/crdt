import 'dart:typed_data';

import 'package:crdt_lf/crdt_lf.dart';
import 'package:hlc_dart/hlc_dart.dart';
import 'package:test/test.dart';

import 'helpers/handler.dart';

void main() {
  group('ImportResult', () {
    group('importChanges', () {
      test(
          'reports a change with a missing dependency in `deferred` '
          'instead of silently swallowing it', () {
        final author = PeerId.generate();
        final doc = CRDTDocument(peerId: author);
        final handler = TestHandler(doc);
        final operation = TestOperation.fromHandler(handler);

        // A parent peer that owns the missing dependency.
        final remoteAuthor = PeerId.generate();
        final missingDep = OperationId(
          remoteAuthor,
          HybridLogicalClock(l: 1, c: 0),
        );

        // Build a change authored by `author` whose only dependency is a
        // operation id we deliberately do NOT add to the local document.
        final orphan = Change(
          id: OperationId(author, HybridLogicalClock(l: 1, c: 1)),
          operation: operation,
          deps: {missingDep},
          author: author,
        );

        final result = doc.importChanges([orphan]);

        // The batch is not aborted by the missing dependency.
        expect(result.appliedCount, equals(0));

        // The orphan's OperationId is reported in `deferred`, not dropped.
        expect(result.deferred, hasLength(1));
        expect(result.deferred, contains(orphan.id));

        // The same exception that used to be swallowed is exposed in `errors`
        // for inspection, but with operationId set so callers can map it back.
        expect(result.errors, hasLength(1));
        expect(result.errors.first.operationId, equals(orphan.id));
        expect(
          result.errors.first.cause,
          isA<CausallyNotReadyException>(),
        );

        // The document state is unchanged — no operation made it through.
        expect(doc.isEmpty, isTrue);
        expect(doc.exportChanges(), isEmpty);
      });

      test(
          'continues applying other changes after one hit '
          'CausallyNotReadyException', () {
        final author = PeerId.generate();
        final doc = CRDTDocument(peerId: author);
        final handler = TestHandler(doc);
        final operation = TestOperation.fromHandler(handler);

        // Two orphan changes (missing deps) and one self-contained change.
        final orphanA = Change(
          id: OperationId(author, HybridLogicalClock(l: 1, c: 1)),
          operation: operation,
          deps: {
            OperationId(
              PeerId.generate(),
              HybridLogicalClock(l: 1, c: 0),
            ),
          },
          author: author,
        );
        final orphanB = Change(
          id: OperationId(author, HybridLogicalClock(l: 1, c: 2)),
          operation: operation,
          deps: {
            OperationId(
              PeerId.generate(),
              HybridLogicalClock(l: 1, c: 0),
            ),
          },
          author: author,
        );
        final good = Change(
          id: OperationId(author, HybridLogicalClock(l: 1, c: 3)),
          operation: operation,
          deps: const {},
          author: author,
        );

        final result = doc.importChanges([orphanA, orphanB, good]);

        // The good change was applied; the two orphans were deferred.
        expect(result.appliedCount, equals(1));
        expect(result.deferred, containsAll([orphanA.id, orphanB.id]));
        expect(result.deferred, isNot(contains(good.id)));
        expect(result.errors, hasLength(2));
        expect(
          result.errors.every(
            (e) => e.cause is CausallyNotReadyException,
          ),
          isTrue,
        );

        // Only the self-contained change made it into the document.
        expect(doc.exportChanges(), hasLength(1));
        expect(doc.exportChanges().first.id, equals(good.id));
      });
    });

    group('binaryImportChanges', () {
      test(
          'reports a corrupt/garbage payload in `errors` and does not throw',
          () {
        final doc = CRDTDocument(peerId: PeerId.generate());
        TestHandler(doc);

        // Construct bytes that look like a valid framing header but whose
        // body is truncated / garbage so per-change decoding fails.
        // 'CRDTLF' + version(1) + count(1) + len(30) + 4 bytes of payload
        // (less than OperationId.byteLength == 24) → per-blob decoder throws.
        final garbage = Uint8List.fromList(<int>[
          67, 82, 68, 84, 76, 70, // "CRDTLF"
          1, // version
          1, // count = 1 blob
          30, // declared blob length
          0xDE, 0xAD, 0xBE, 0xEF, // truncated payload
        ]);

        late ImportResult result;
        expect(
          () => result = doc.binaryImportChanges(garbage),
          returnsNormally,
        );

        expect(result.appliedCount, equals(0));
        expect(result.deferred, isEmpty);

        // Garbage bytes should be reported, not silently dropped.
        expect(result.errors, isNotEmpty);
        expect(result.errors, hasLength(1));
        expect(result.errors.first.operationId, isNull);

        // The document is still untouched.
        expect(doc.exportChanges(), isEmpty);
      });

      test(
          'wraps framing-level corruption in `errors` with a null id',
          () {
        final doc = CRDTDocument(peerId: PeerId.generate());
        TestHandler(doc);

        // Too short to be valid framing — ChangeCodec.decodeBlobs throws.
        expect(
          () => doc.binaryImportChanges(Uint8List(0)),
          returnsNormally,
        );

        final result = doc.binaryImportChanges(Uint8List.fromList(<int>[
          67, 82, 68, 84, 76, // "CRDTLF" — only 6 bytes total
        ]));

        expect(result.appliedCount, equals(0));
        expect(result.deferred, isEmpty);
        expect(result.errors, isNotEmpty);
        expect(result.errors.first.operationId, isNull);
      });
    });

    group('shape', () {
      test('ImportResult.empty has no applied/deferred/errors', () {
        const empty = ImportResult.empty();
        expect(empty.appliedCount, equals(0));
        expect(empty.deferred, isEmpty);
        expect(empty.errors, isEmpty);
        expect(empty.hasApplied, isFalse);
        expect(empty.hasDeferred, isFalse);
        expect(empty.hasErrors, isFalse);
      });
    });
  });
}
