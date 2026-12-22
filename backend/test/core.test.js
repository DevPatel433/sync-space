'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { HLClock, format, parse, compare } = require('../src/hlc');
const { between } = require('../src/fractional');
const { mergeRecord } = require('../src/merge');

// Deterministic PRNG so failures are reproducible.
function rng(seed) {
  let s = seed >>> 0;
  return () => {
    s = (s * 1664525 + 1013904223) >>> 0;
    return s / 0x100000000;
  };
}

test('HLC: format/parse round-trip and string order equals causal order', () => {
  const a = format({ wall: 1700000000000, counter: 0, node: 'a' });
  const b = format({ wall: 1700000000000, counter: 1, node: 'a' });
  const c = format({ wall: 1700000000001, counter: 0, node: 'a' });
  assert.deepEqual(parse(a), { wall: 1700000000000, counter: 0, node: 'a' });
  assert.ok(compare(a, b) < 0 && compare(b, c) < 0);
});

test('HLC: tick is strictly monotonic even when the wall clock stalls or goes backwards', () => {
  let t = 1000;
  const clock = new HLClock('n1', () => t);
  const s1 = clock.tick();
  const s2 = clock.tick(); // same ms
  t = 500; // clock moved backwards
  const s3 = clock.tick();
  assert.ok(s1 < s2 && s2 < s3);
});

test('HLC: observe makes later local writes sort after the remote stamp', () => {
  const clock = new HLClock('n1', () => 1000);
  const remote = format({ wall: 5000, counter: 7, node: 'n2' });
  clock.observe(remote);
  assert.ok(clock.tick() > remote);
});

test('fractional index: first/append/prepend/between keep strict order', () => {
  const first = between(null, null);
  const after = between(first, null);
  const before = between(null, first);
  const mid = between(first, after);
  assert.ok(before < first && first < mid && mid < after);
});

test('fractional index: 2000 random insertions stay strictly ordered and never end in 0', () => {
  const rand = rng(42);
  const keys = [];
  for (let i = 0; i < 2000; i += 1) {
    const idx = Math.floor(rand() * (keys.length + 1));
    const lo = idx === 0 ? null : keys[idx - 1];
    const hi = idx === keys.length ? null : keys[idx];
    const k = between(lo, hi);
    keys.splice(idx, 0, k);
    assert.ok(!k.endsWith('0'));
  }
  for (let i = 1; i < keys.length; i += 1) assert.ok(keys[i - 1] < keys[i], `${keys[i - 1]} !< ${keys[i]}`);
});

test('fractional index: repeated insertion at the same spot (worst case) stays valid', () => {
  let lo = between(null, null);
  const hi = between(lo, null);
  for (let i = 0; i < 200; i += 1) {
    const k = between(lo, hi);
    assert.ok(lo < k && k < hi);
    lo = k;
  }
});

test('fractional index: known vectors (the Swift suite asserts the same values)', () => {
  assert.equal(between(null, null), 'V');
  assert.equal(between('a', null), 'n');
  assert.equal(between('a', 'c'), 'b');
  assert.equal(between('a', 'b'), 'aV');
  assert.equal(between(null, 'V'), 'G');
  assert.equal(between('V', 'a'), 'Y');
});

test('fractional index: rejects invalid keys and inverted bounds', () => {
  assert.throws(() => between('b', 'a'));
  assert.throws(() => between('a0', null));
});

const rec = (fields) => ({ id: 't1', kind: 'task', projectId: 'p1', fields });
const f = (value, stamp) => ({ value, stamp });

test('merge: per-field LWW keeps non-conflicting edits from both sides', () => {
  const a = rec({ title: f('Ship', '000000000000010-0000-a'), notes: f('n', '000000000000001-0000-a') });
  const b = rec({ title: f('Old', '000000000000005-0000-b'), notes: f('n2', '000000000000020-0000-b') });
  const { record } = mergeRecord(a, b);
  assert.equal(record.fields.title.value, 'Ship');
  assert.equal(record.fields.notes.value, 'n2');
});

test('merge: equal wall+counter is broken deterministically by node id', () => {
  const x = rec({ title: f('X', '000000000000010-0000-a') });
  const y = rec({ title: f('Y', '000000000000010-0000-b') });
  assert.equal(mergeRecord(x, y).record.fields.title.value, 'Y');
  assert.equal(mergeRecord(y, x).record.fields.title.value, 'Y');
});

test('merge: convergence under shuffled and duplicated delivery (property test)', () => {
  const rand = rng(7);
  const names = ['title', 'notes', 'status', 'assignee', 'position', 'deleted'];
  for (let round = 0; round < 200; round += 1) {
    const updates = [];
    for (let i = 0; i < 12; i += 1) {
      const name = names[Math.floor(rand() * names.length)];
      const stamp = format({ wall: 1000 + Math.floor(rand() * 50), counter: Math.floor(rand() * 3), node: `n${Math.floor(rand() * 4)}` });
      updates.push(rec({ [name]: f(`${name}-${i}`, stamp) }));
    }
    const apply = (order) => order.reduce((acc, u) => mergeRecord(acc, u).record, null);
    const shuffled = [...updates].sort(() => rand() - 0.5);
    const duplicated = [...shuffled, ...shuffled.slice(0, 5)].sort(() => rand() - 0.5);
    // Same stamp can carry different values only if node+wall+counter collide; skip those rare ties.
    const stamps = updates.map((u) => Object.values(u.fields)[0].stamp);
    if (new Set(stamps).size !== stamps.length) continue;
    assert.deepEqual(apply(updates).fields, apply(shuffled).fields);
    assert.deepEqual(apply(updates).fields, apply(duplicated).fields);
  }
});

test('merge: idempotent', () => {
  const a = rec({ title: f('A', '000000000000010-0000-a') });
  const once = mergeRecord(a, a).record;
  assert.deepEqual(mergeRecord(once, a).record, once);
});
