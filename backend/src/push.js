'use strict';

// Push gateway abstraction. Production would implement `deliver` with APNs
// token-based auth (JWT + HTTP/2 to api.push.apple.com). The recording gateway
// below is what tests and local demos use, and it keeps the exact payloads the
// iOS app must handle: a visible alert for assignments, and a silent
// `content-available` push that wakes the app to run a background sync.

class RecordingPushGateway {
  constructor() {
    this.sent = [];
  }

  async deliver(device, payload) {
    this.sent.push({ device, payload });
  }
}

function alertPayload({ title, body, projectId, taskId }) {
  return {
    aps: { alert: { title, body }, sound: 'default', 'thread-id': projectId, category: 'TASK_ASSIGNED' },
    projectId,
    taskId,
  };
}

function silentPayload({ cursor }) {
  return { aps: { 'content-available': 1 }, cursor };
}

// Decide which pushes a successful mutation should produce.
function pushesFor({ actorId, originDeviceId, result, store }) {
  const out = [];
  const { record, changed = [], before } = result;
  const alertedUsers = new Set();

  if (record.kind === 'task' && changed.includes('assignee')) {
    const assignee = record.fields.assignee?.value;
    if (assignee && assignee !== actorId && store.isMember(assignee, record.projectId)) {
      alertedUsers.add(assignee);
      const title = record.fields.title?.value ?? 'a task';
      for (const device of store.devicesOf(assignee)) {
        out.push({ device, payload: alertPayload({ title: 'Assigned to you', body: String(title), projectId: record.projectId, taskId: record.id }) });
      }
    }
  }

  // Silent wake-up for everyone else's devices so their background sync runs.
  for (const userId of store.memberIds(record.projectId)) {
    if (alertedUsers.has(userId)) continue;
    for (const device of store.devicesOf(userId)) {
      if (device.deviceId === originDeviceId) continue;
      out.push({ device, payload: silentPayload({ cursor: record.seq }) });
    }
  }
  void before;
  return out;
}

module.exports = { RecordingPushGateway, pushesFor };
