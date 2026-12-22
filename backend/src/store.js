'use strict';
const fs = require('node:fs');
const { parse } = require('./hlc');
const { mergeRecord, changedFields } = require('./merge');

const KINDS = new Set(['project', 'task']);

class SyncStore {
  constructor({ dataFile = null } = {}) {
    this.dataFile = dataFile;
    this.seq = 0;
    this.users = new Map(); // id -> { id, name }
    this.projects = new Map(); // projectId -> { ownerId, members:Set }
    this.records = new Map(); // recordId -> { id, kind, projectId, fields, seq }
    this.processed = new Set(); // mutation ids already applied (idempotency)
    this.devices = new Map(); // userId -> Map(deviceId -> apnsToken)
    if (dataFile && fs.existsSync(dataFile)) this.#load();
  }

  upsertUser(name) {
    const id = name.trim().toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
    if (!id) throw httpError(400, 'invalid_name');
    if (!this.users.has(id)) this.users.set(id, { id, name: name.trim() });
    return this.users.get(id);
  }

  isMember(userId, projectId) {
    return this.projects.get(projectId)?.members.has(userId) === true;
  }

  addMember(actorId, projectId, userId) {
    const p = this.projects.get(projectId);
    if (!p || p.ownerId !== actorId) throw httpError(403, 'forbidden');
    if (!this.users.has(userId)) throw httpError(404, 'unknown_user');
    p.members.add(userId);
    this.#persist();
  }

  memberIds(projectId) {
    return [...(this.projects.get(projectId)?.members ?? [])];
  }

  registerDevice(userId, deviceId, token) {
    if (!this.devices.has(userId)) this.devices.set(userId, new Map());
    this.devices.get(userId).set(deviceId, token);
    this.#persist();
  }

  devicesOf(userId) {
    return [...(this.devices.get(userId) ?? new Map())].map(([deviceId, token]) => ({ deviceId, token }));
  }

  // Applies one client mutation. Returns { status, record?, adopted?, changed?, before? }.
  // status: 'applied' | 'noop' | 'duplicate'. Throws httpError on invalid / forbidden.
  apply(userId, m) {
    this.#validate(m);
    if (this.processed.has(m.id)) return { status: 'duplicate' };

    if (m.kind === 'project') {
      if (m.projectId !== m.recordId) throw httpError(422, 'project_id_mismatch');
      if (!this.projects.has(m.recordId)) this.projects.set(m.recordId, { ownerId: userId, members: new Set([userId]) });
    }
    if (!this.isMember(userId, m.projectId)) throw httpError(403, 'forbidden');

    const existing = this.records.get(m.recordId);
    if (existing && (existing.kind !== m.kind || existing.projectId !== m.projectId)) throw httpError(422, 'record_identity_mismatch');

    const { record, adopted } = mergeRecord(existing, { id: m.recordId, kind: m.kind, projectId: m.projectId, fields: m.fields });
    this.processed.add(m.id);
    if (adopted.length === 0) {
      this.#persist();
      return { status: 'noop', record: existing };
    }
    this.seq += 1;
    record.seq = this.seq;
    this.records.set(record.id, record);
    this.#persist();
    return { status: 'applied', record, adopted, changed: changedFields(existing, record, adopted), before: existing };
  }

  pull(userId, since, limit = 500) {
    const rows = [];
    for (const r of this.records.values()) {
      if (r.seq > since && this.isMember(userId, r.projectId)) rows.push(r);
    }
    rows.sort((a, b) => a.seq - b.seq);
    const page = rows.slice(0, limit);
    return {
      records: page,
      cursor: page.length ? page[page.length - 1].seq : since,
      hasMore: rows.length > page.length,
    };
  }

  #validate(m) {
    if (!m || typeof m.id !== 'string' || typeof m.recordId !== 'string' || typeof m.projectId !== 'string') throw httpError(400, 'malformed_mutation');
    if (!KINDS.has(m.kind)) throw httpError(422, 'unknown_kind');
    if (!m.fields || typeof m.fields !== 'object' || Object.keys(m.fields).length === 0) throw httpError(422, 'empty_mutation');
    for (const [name, v] of Object.entries(m.fields)) {
      if (!v || typeof v.stamp !== 'string') throw httpError(422, `bad_field:${name}`);
      try { parse(v.stamp); } catch { throw httpError(422, `bad_stamp:${name}`); }
    }
  }

  #persist() {
    if (!this.dataFile) return;
    const snap = {
      seq: this.seq,
      users: [...this.users.values()],
      projects: [...this.projects].map(([id, p]) => ({ id, ownerId: p.ownerId, members: [...p.members] })),
      records: [...this.records.values()],
      processed: [...this.processed],
      devices: [...this.devices].map(([u, d]) => ({ userId: u, devices: [...d] })),
    };
    fs.writeFileSync(`${this.dataFile}.tmp`, JSON.stringify(snap));
    fs.renameSync(`${this.dataFile}.tmp`, this.dataFile); // atomic replace
  }

  #load() {
    const s = JSON.parse(fs.readFileSync(this.dataFile, 'utf8'));
    this.seq = s.seq;
    s.users.forEach((u) => this.users.set(u.id, u));
    s.projects.forEach((p) => this.projects.set(p.id, { ownerId: p.ownerId, members: new Set(p.members) }));
    s.records.forEach((r) => this.records.set(r.id, r));
    s.processed.forEach((id) => this.processed.add(id));
    s.devices.forEach((d) => this.devices.set(d.userId, new Map(d.devices)));
  }
}

function httpError(status, code) {
  const e = new Error(code);
  e.status = status;
  e.code = code;
  return e;
}

module.exports = { SyncStore, httpError };
