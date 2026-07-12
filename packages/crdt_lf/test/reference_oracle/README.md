# Fugue reference oracle (dev tool)

Generates `../fugue_reference_fixtures.json` used by `../reference_differential_test.dart`.

`oracle.js` ports the `Tree` + `insertOne`/`deleteOne` logic from the reference
implementation **fugue-simple** (`mweidner037/fugue`, MIT © 2023 Matthew Weidner
& Martin Kleppmann; the `fugue-simple` package is Apache-2.0). It is used only to
produce ground-truth strings; the Dart assertions are original.

Regenerate: `node gen_fixture.js > ../fugue_reference_fixtures.json`
