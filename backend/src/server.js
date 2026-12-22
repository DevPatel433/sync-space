'use strict';
const http = require('node:http');
const crypto = require('node:crypto');
const { SyncStore, httpError } = require('./store');
const { EventHub } = require('./hub');
const { RecordingPushGateway, pushesFor } = require('./push');

const MAX_BODY = 1024 * 1024;
const MAX_BATCH = 200;

function b64url(buf) {
  return Buffer.from(buf).toString('base64url');
}

function signToken(secret, userId) {
  const body = b64url(userId);
  const sig = crypto.createHmac('sha256', secret).update(body).digest('base64url');
  return `${body}.${sig}`;
}

function verifyToken(secret, token) {
  const [body, sig] = (token || '').split('.');
  if (!body || !sig) return null;
  const expected = crypto.createHmac('sha256', secret).update(body).digest();
  const given = Buffer.from(sig, 'base64url');
  if (given.length !== expected.length || !crypto.timingSafeEqual(given, expected)) return null;
  return Buffer.from(body, 'base64url').toString('utf8');
}

function readJson(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > MAX_BODY) {
        reject(httpError(413, 'payload_too_large'));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => {
      try {
        resolve(chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {});
      } catch {
        reject(httpError(400, 'invalid_json'));
      }
    });
    req.on('error', reject);
  });
}

function send(res, status, body) {
  const json = JSON.stringify(body);
  res.writeHead(status, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(json) });
  res.end(json);
}

function createApp({ secret = 'dev-secret', dataFile = null, push = new RecordingPushGateway(), heartbeatMs, debugEndpoints = false } = {}) {
  const store = new SyncStore({ dataFile });
  const hub = new EventHub({ heartbeatMs });

  function authenticate(req, url) {
    const header = req.headers.authorization || '';
    const token = header.startsWith('Bearer ') ? header.slice(7) : url.searchParams.get('token');
    const userId = verifyToken(secret, token);
    if (!userId || !store.users.has(userId)) throw httpError(401, 'unauthorized');
    return userId;
  }

  async function handlePush(userId, body) {
    const { deviceId, mutations } = body;
    if (typeof deviceId !== 'string' || !Array.isArray(mutations)) throw httpError(400, 'malformed_request');
    if (mutations.length > MAX_BATCH) throw httpError(413, 'batch_too_large');
    const accepted = [];
    const rejected = [];
    const touchedProjects = new Map();
    for (const m of mutations) {
      try {
        const result = store.apply(userId, m);
        accepted.push(m.id);
        if (result.status === 'applied') {
          touchedProjects.set(m.projectId, store.seq);
          for (const p of pushesFor({ actorId: userId, originDeviceId: deviceId, result, store })) {
            push.deliver(p.device, p.payload).catch(() => {});
          }
        }
      } catch (e) {
        if (!e.status) throw e;
        // Permanent rejections are reported per mutation so the client can drop them
        // instead of retrying forever; transient failures surface as non-2xx.
        rejected.push({ id: m?.id ?? null, reason: e.code });
      }
    }
    for (const [projectId, cursor] of touchedProjects) {
      hub.broadcast({ memberIds: store.memberIds(projectId), cursor, projectId, originDeviceId: deviceId });
    }
    return { accepted, rejected, cursor: store.seq };
  }

  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://localhost');
    try {
      if (req.method === 'GET' && url.pathname === '/health') return send(res, 200, { ok: true, seq: store.seq });

      if (req.method === 'POST' && url.pathname === '/v1/auth/login') {
        const { name } = await readJson(req);
        if (typeof name !== 'string') throw httpError(400, 'invalid_name');
        const user = store.upsertUser(name);
        return send(res, 200, { user, token: signToken(secret, user.id) });
      }

      const userId = authenticate(req, url);

      if (req.method === 'GET' && url.pathname === '/v1/users') return send(res, 200, { users: [...store.users.values()] });

      if (req.method === 'POST' && url.pathname === '/v1/devices') {
        const { deviceId, apnsToken } = await readJson(req);
        if (typeof deviceId !== 'string' || typeof apnsToken !== 'string') throw httpError(400, 'malformed_request');
        store.registerDevice(userId, deviceId, apnsToken);
        return send(res, 204, {});
      }

      const members = /^\/v1\/projects\/([^/]+)\/members$/.exec(url.pathname);
      if (req.method === 'POST' && members) {
        const { userId: newMember } = await readJson(req);
        store.addMember(userId, decodeURIComponent(members[1]), newMember);
        return send(res, 200, { members: store.memberIds(decodeURIComponent(members[1])) });
      }

      if (req.method === 'POST' && url.pathname === '/v1/sync/push') return send(res, 200, await handlePush(userId, await readJson(req)));

      if (req.method === 'GET' && url.pathname === '/v1/sync/pull') {
        const since = Number(url.searchParams.get('since') ?? 0);
        const limit = Math.min(Number(url.searchParams.get('limit') ?? 500), 1000);
        if (!Number.isInteger(since) || since < 0 || !Number.isInteger(limit) || limit < 1) throw httpError(400, 'bad_cursor');
        return send(res, 200, store.pull(userId, since, limit));
      }

      if (req.method === 'GET' && url.pathname === '/v1/events') {
        return hub.attach(req, res, { userId, deviceId: url.searchParams.get('deviceId') ?? '', cursor: store.seq });
      }

      // Dev only: exposes every recorded push payload, so it is off unless explicitly enabled.
      if (debugEndpoints && req.method === 'GET' && url.pathname === '/v1/debug/push') return send(res, 200, { sent: push.sent ?? [] });

      throw httpError(404, 'not_found');
    } catch (e) {
      if (e.status) return send(res, e.status, { error: e.code });
      console.error(e);
      return send(res, 500, { error: 'internal' });
    }
  });

  server.on('close', () => hub.close());
  return { server, store, hub, push, secret };
}

module.exports = { createApp, signToken, verifyToken };

if (require.main === module) {
  const { server } = createApp({
    secret: process.env.SYNCSPACE_SECRET || 'dev-secret',
    dataFile: process.env.SYNCSPACE_DATA || './data.json',
    debugEndpoints: process.env.SYNCSPACE_DEBUG === '1',
  });
  const port = Number(process.env.PORT || 8080);
  server.listen(port, () => console.log(`SyncSpace API listening on :${port}`));
}
