// Differential fuzz fixture generator.
// Emits randomized concurrent-edit scripts + the reference oracle's expected
// final string after each round, so the Dart fork replays identical scripts and
// asserts byte-for-byte agreement. Any mismatch is a genuine rule divergence.
//
// Script model: a list of ROUNDS. Each round is a list of ops authored on peers
// against their CURRENT LOCAL state (concurrent, no sync inside a round). After
// each round all peers globally sync. Ops carry resolved integer anchors so the
// fork replays them verbatim.

const { Replica } = require("./oracle");

function mulberry32(a) {
  return function () {
    a |= 0; a = (a + 0x6D2B79F5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const PEERS = ["p1", "p2", "p3", "p4"]; // ordered senders -> ordered UUIDs in Dart
const ALPHA = "abcdefghijklmnopqrstuvwxyz".split("");

function buildOne(seed) {
  const r = mulberry32(seed);
  const pick = (arr) => arr[Math.floor(r() * arr.length)];
  const reps = {};
  for (const p of PEERS) reps[p] = new Replica(p);
  const log = [];
  const rounds = [];
  const expected = [];

  const nRounds = 2 + Math.floor(r() * 5); // 2..6
  for (let rd = 0; rd < nRounds; rd++) {
    const ops = [];
    const nOps = 1 + Math.floor(r() * 4); // 1..4 concurrent ops
    for (let k = 0; k < nOps; k++) {
      const peer = pick(PEERS);
      const rep = reps[peer];
      const len = rep.tree.root.size; // this peer's current (last-synced+own) length
      let op, msgs;
      if (len > 0 && r() < 0.25) {
        const index = Math.floor(r() * len);
        const count = 1 + Math.floor(r() * Math.min(3, len - index));
        msgs = rep.genDelete(index, count);
        op = { peer, kind: "delete", index, count };
      } else {
        const anchor = Math.floor(r() * (len + 1));
        let s = "";
        const runLen = 1 + Math.floor(r() * 4);
        for (let i = 0; i < runLen; i++) s += pick(ALPHA);
        if (r() < 0.5) { msgs = rep.genForward(anchor, s); op = { peer, kind: "insertFwd", anchor, text: s }; }
        else { msgs = rep.genBackward(anchor, s); op = { peer, kind: "insertBack", anchor, text: s }; }
      }
      for (const m of msgs) log.push(m);
      ops.push(op);
    }
    rounds.push(ops);
    // global sync
    for (const p of PEERS) {
      let pending = log.slice(); let guard = 0;
      while (pending.length) {
        const next = [];
        for (const m of pending) { try { reps[p].apply(m); } catch (e) { next.push(m); } }
        if (next.length === pending.length) { if (++guard > 5) throw new Error("stuck"); } else guard = 0;
        pending = next;
      }
    }
    const vals = PEERS.map((p) => reps[p].value());
    if (!vals.every((v) => v === vals[0])) throw new Error("oracle diverged: " + JSON.stringify(vals));
    expected.push(vals[0]);
  }
  return { seed, rounds, expected };
}

const N = 300;
const fixtures = [];
for (let seed = 1; seed <= N; seed++) fixtures.push(buildOne(seed));
process.stdout.write(JSON.stringify({ peers: PEERS, fixtures }));
console.error(`generated ${fixtures.length} fixtures`);
