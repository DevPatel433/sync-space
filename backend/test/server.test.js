'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createApp } = require('../src/server');
const { format } = require('../src/hlc');

const stamp = (wall, node = 'a', counter = 0) => format({ wall, counter, node });
const F = (value, s) => ({ value, stamp: s });

async function boot(opts = {}) {
  const app = createApp({ heartbeatMs: 60000, debugEndpoints: true, ...opts });
  await new Promise((r) => app.server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${app.server.address().port}`;
  const api = async (method, p, { token, body } = {}) => {
    const res = await fetch(base + p, {
      method,
      headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
      body: body ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    return { status: res.status, json: text ? JSON.parse(text) : null };
  };
  const login = async (name) => (await api('POST', '/v1/auth/login', { body: { name } })).json;
  const close = () => new Promise((r) => { app.server.closeAllConnections(); app.server.close(r); });
  return { ...app, base, api, login, close };
}

const project = (id, name, s = stamp(1000)) => ({ id: `m-${id}`, recordId: id, kind: 'project', projectId: id, fields: { name: F(name, s) } });
const task = (id, projectId, fields, mid = `m-${id}-${Math.random()}`) => ({ id: mid, recordId: id, kind: 'task', projectId, fields });

test('auth: unauthenticated and forged tokens are rejected', async (t) => {
  const s = await boot();
  t.after(s.close);
  assert.equal((await s.api('GET', '/v1/sync/pull?since=0')).status, 401);
  assert.equal((await s.api('GET', '/v1/sync/pull?since=0', { token: 'bm9ib2R5.forged' })).status, 401);
  const alice = await s.login('Alice');
  assert.equal((await s.api('GET', '/v1/sync/pull?since=0', { token: alice.token })).status, 200);
});

test('ACL: non-members cannot read or write a project until invited', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const bob = await s.login('Bob');
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [project('p1', 'Launch')] } });

  assert.deepEqual((await s.api('GET', '/v1/sync/pull?since=0', { token: bob.token })).json.records, []);
  const denied = await s.api('POST', '/v1/sync/push', { token: bob.token, body: { deviceId: 'B', mutations: [task('t1', 'p1', { title: F('x', stamp(2000, 'b')) })] } });
  assert.deepEqual(denied.json.rejected.map((r) => r.reason), ['forbidden']);

  assert.equal((await s.api('POST', '/v1/projects/p1/members', { token: bob.token, body: { userId: 'bob' } })).status, 403);
  assert.equal((await s.api('POST', '/v1/projects/p1/members', { token: alice.token, body: { userId: 'bob' } })).status, 200);
  assert.equal((await s.api('GET', '/v1/sync/pull?since=0', { token: bob.token })).json.records.length, 1);
});

test('push is idempotent: replaying a mutation id does not bump the cursor', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const m = project('p1', 'Launch');
  const first = await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [m] } });
  const replay = await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [m] } });
  assert.deepEqual(replay.json.accepted, [m.id]);
  assert.equal(first.json.cursor, replay.json.cursor);
});

test('conflicts: concurrent edits to different fields both survive; same field resolves by newest stamp in any arrival order', async (t) => {
  for (const order of ['alice-first', 'bob-first']) {
    const s = await boot();
    t.after(s.close);
    const alice = await s.login('Alice');
    const bob = await s.login('Bob');
    await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [project('p1', 'P'), task('t1', 'p1', { title: F('Base', stamp(1000)), notes: F('', stamp(1000)) })] } });
    await s.api('POST', '/v1/projects/p1/members', { token: alice.token, body: { userId: 'bob' } });

    // Both edit offline. Alice retitles (t=3000) and writes notes; Bob retitles later (t=4000) and sets assignee.
    const aliceEdit = { deviceId: 'A', mutations: [task('t1', 'p1', { title: F('Alice title', stamp(3000, 'alice')), notes: F('alice notes', stamp(3000, 'alice', 1)) })] };
    const bobEdit = { deviceId: 'B', mutations: [task('t1', 'p1', { title: F('Bob title', stamp(4000, 'bob')), assignee: F('bob', stamp(4000, 'bob', 1)) })] };
    const [first, second] = order === 'alice-first' ? [[alice, aliceEdit], [bob, bobEdit]] : [[bob, bobEdit], [alice, aliceEdit]];
    await s.api('POST', '/v1/sync/push', { token: first[0].token, body: first[1] });
    await s.api('POST', '/v1/sync/push', { token: second[0].token, body: second[1] });

    const rec = (await s.api('GET', '/v1/sync/pull?since=0', { token: alice.token })).json.records.find((r) => r.id === 't1');
    assert.equal(rec.fields.title.value, 'Bob title', order);
    assert.equal(rec.fields.notes.value, 'alice notes', order);
    assert.equal(rec.fields.assignee.value, 'bob', order);
  }
});

test('pull paginates with a stable cursor', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const muts = [project('p1', 'P'), ...Array.from({ length: 5 }, (_, i) => task(`t${i}`, 'p1', { title: F(`T${i}`, stamp(2000 + i)) }))];
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: muts } });
  const seen = [];
  let cursor = 0;
  for (let guard = 0; guard < 10; guard += 1) {
    const page = (await s.api('GET', `/v1/sync/pull?since=${cursor}&limit=2`, { token: alice.token })).json;
    seen.push(...page.records.map((r) => r.id));
    cursor = page.cursor;
    if (!page.hasMore) break;
  }
  assert.equal(new Set(seen).size, 6);
});

test('validation: a malformed mutation is rejected individually and does not poison the batch', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const bad = task('t1', 'p1', { title: F('x', 'not-a-stamp') }, 'bad');
  const res = await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [project('p1', 'P'), bad] } });
  assert.equal(res.status, 200);
  assert.deepEqual(res.json.rejected, [{ id: 'bad', reason: 'bad_stamp:title' }]);
  assert.equal(res.json.accepted.length, 1);
});

test('push notifications: assignment alerts the assignee; other devices get a silent wake-up; origin device gets nothing', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const bob = await s.login('Bob');
  const carol = await s.login('Carol');
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A1', mutations: [project('p1', 'P')] } });
  for (const u of ['bob', 'carol']) await s.api('POST', '/v1/projects/p1/members', { token: alice.token, body: { userId: u } });
  await s.api('POST', '/v1/devices', { token: alice.token, body: { deviceId: 'A1', apnsToken: 'tok-a1' } });
  await s.api('POST', '/v1/devices', { token: bob.token, body: { deviceId: 'B1', apnsToken: 'tok-b1' } });
  await s.api('POST', '/v1/devices', { token: carol.token, body: { deviceId: 'C1', apnsToken: 'tok-c1' } });

  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A1', mutations: [task('t1', 'p1', { title: F('Write docs', stamp(2000)), assignee: F('bob', stamp(2000, 'alice', 1)) })] } });
  await new Promise((r) => setTimeout(r, 20));

  const sent = (await s.api('GET', '/v1/debug/push', { token: alice.token })).json.sent;
  const byDevice = Object.fromEntries(sent.map((x) => [x.device.deviceId, x.payload]));
  assert.equal(byDevice.B1.aps.alert.title, 'Assigned to you');
  assert.equal(byDevice.B1.aps.alert.body, 'Write docs');
  assert.equal(byDevice.B1.taskId, 't1');
  assert.equal(byDevice.C1.aps['content-available'], 1);
  assert.equal(byDevice.C1.aps.alert, undefined);
  assert.equal(byDevice.A1, undefined);
});

test('realtime: SSE notifies other members, not the originating device', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const bob = await s.login('Bob');
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A1', mutations: [project('p1', 'P')] } });
  await s.api('POST', '/v1/projects/p1/members', { token: alice.token, body: { userId: 'bob' } });

  const listen = async (token, deviceId) => {
    const ac = new AbortController();
    const res = await fetch(`${s.base}/v1/events?deviceId=${deviceId}`, { headers: { Authorization: `Bearer ${token}` }, signal: ac.signal });
    const events = [];
    (async () => {
      const dec = new TextDecoder();
      try {
        for await (const chunk of res.body) {
          for (const block of dec.decode(chunk).split('\n\n')) {
            const ev = /event: (\w+)/.exec(block);
            const data = /data: (.*)/.exec(block);
            if (ev && data) events.push({ event: ev[1], data: JSON.parse(data[1]) });
          }
        }
      } catch { /* aborted */ }
    })();
    return { events, stop: () => ac.abort() };
  };

  const bobStream = await listen(bob.token, 'B1');
  const aliceStream = await listen(alice.token, 'A1');
  await new Promise((r) => setTimeout(r, 50));
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A1', mutations: [task('t1', 'p1', { title: F('Live', stamp(2000)) })] } });
  await new Promise((r) => setTimeout(r, 100));
  bobStream.stop();
  aliceStream.stop();

  assert.ok(bobStream.events.some((e) => e.event === 'hello'));
  const changed = bobStream.events.filter((e) => e.event === 'changed');
  assert.equal(changed.length, 1);
  assert.equal(changed[0].data.projectId, 'p1');
  assert.equal(aliceStream.events.filter((e) => e.event === 'changed').length, 0);
});

test('persistence: state and idempotency survive a restart', async (t) => {
  const dataFile = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'syncspace-')), 'data.json');
  const m = project('p1', 'Durable');
  let s = await boot({ dataFile });
  const alice = await s.login('Alice');
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [m] } });
  await s.close();

  s = await boot({ dataFile });
  t.after(s.close);
  const again = await s.login('Alice');
  const pulled = await s.api('GET', '/v1/sync/pull?since=0', { token: again.token });
  assert.equal(pulled.json.records[0].fields.name.value, 'Durable');
  const replay = await s.api('POST', '/v1/sync/push', { token: again.token, body: { deviceId: 'A', mutations: [m] } });
  assert.equal(replay.json.cursor, pulled.json.cursor); // replay was recognised, no new seq
});

test('limits: oversized batches and invalid JSON are refused cleanly', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const big = Array.from({ length: 201 }, (_, i) => project(`p${i}`, 'x'));
  assert.equal((await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: big } })).status, 413);
  const res = await fetch(`${s.base}/v1/sync/push`, { method: 'POST', headers: { Authorization: `Bearer ${alice.token}` }, body: '{nope' });
  assert.equal(res.status, 400);
});

test('causality metadata: the `prev` stamp on a field survives push and pull unchanged', async (t) => {
  const s = await boot();
  t.after(s.close);
  const alice = await s.login('Alice');
  const prev = stamp(1000, 'alice');
  const edit = task('t1', 'p1', { title: { value: 'Edited', stamp: stamp(2000, 'alice'), prev } });
  await s.api('POST', '/v1/sync/push', { token: alice.token, body: { deviceId: 'A', mutations: [project('p1', 'P'), edit] } });
  const rec = (await s.api('GET', '/v1/sync/pull?since=0', { token: alice.token })).json.records.find((r) => r.id === 't1');
  assert.equal(rec.fields.title.prev, prev);
});
