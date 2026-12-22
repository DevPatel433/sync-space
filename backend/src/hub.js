'use strict';

// Server-Sent Events hub. The event is a cheap "something changed, pull from
// cursor N" hint, not the data itself: clients always converge through the same
// pull path, so a dropped event can never leave a replica diverged.

class EventHub {
  constructor({ heartbeatMs = 15000 } = {}) {
    this.clients = new Set(); // { res, userId, deviceId }
    this.timer = setInterval(() => this.#heartbeat(), heartbeatMs);
    this.timer.unref();
  }

  attach(req, res, { userId, deviceId, cursor }) {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
    });
    res.write(`retry: 2000\n\n`);
    const client = { res, userId, deviceId };
    this.clients.add(client);
    // Tell a (re)connecting client where the server is so it can catch up immediately.
    res.write(`id: ${cursor}\nevent: hello\ndata: ${JSON.stringify({ cursor })}\n\n`);
    req.on('close', () => this.clients.delete(client));
  }

  // Notify every member's open streams except the device that made the change.
  broadcast({ memberIds, cursor, projectId, originDeviceId }) {
    const payload = JSON.stringify({ cursor, projectId });
    for (const c of this.clients) {
      if (!memberIds.includes(c.userId) || c.deviceId === originDeviceId) continue;
      c.res.write(`id: ${cursor}\nevent: changed\ndata: ${payload}\n\n`);
    }
  }

  #heartbeat() {
    for (const c of this.clients) c.res.write(': ping\n\n');
  }

  close() {
    clearInterval(this.timer);
    for (const c of this.clients) c.res.end();
    this.clients.clear();
  }
}

module.exports = { EventHub };
