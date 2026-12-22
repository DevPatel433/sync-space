'use strict';

// Hybrid Logical Clock. Wire format: "<15-digit wall ms>-<4-hex counter>-<nodeId>".
// Fixed-width fields make plain string comparison equal to causal order, so the
// same comparison works in SQL, JSON diffs and Swift's String ordering.

const WALL_WIDTH = 15;
const COUNTER_MAX = 0xffff;

function format({ wall, counter, node }) {
  return `${String(wall).padStart(WALL_WIDTH, '0')}-${counter.toString(16).padStart(4, '0')}-${node}`;
}

function parse(stamp) {
  const m = /^(\d{15})-([0-9a-f]{4})-(.+)$/.exec(stamp);
  if (!m) throw new Error(`Invalid HLC stamp: ${stamp}`);
  return { wall: Number(m[1]), counter: parseInt(m[2], 16), node: m[3] };
}

function compare(a, b) {
  return a < b ? -1 : a > b ? 1 : 0;
}

class HLClock {
  constructor(node, now = Date.now) {
    this.node = node;
    this.now = now;
    this.wall = 0;
    this.counter = 0;
  }

  // Local event: stamp a new write.
  tick() {
    const pt = this.now();
    if (pt > this.wall) {
      this.wall = pt;
      this.counter = 0;
    } else {
      this.counter += 1;
    }
    if (this.counter > COUNTER_MAX) throw new Error('HLC counter overflow');
    return format({ wall: this.wall, counter: this.counter, node: this.node });
  }

  // Receive event: fold a remote stamp so later local writes sort after it.
  observe(remoteStamp) {
    const r = parse(remoteStamp);
    const pt = this.now();
    const wall = Math.max(pt, this.wall, r.wall);
    let counter;
    if (wall === this.wall && wall === r.wall) counter = Math.max(this.counter, r.counter) + 1;
    else if (wall === this.wall) counter = this.counter + 1;
    else if (wall === r.wall) counter = r.counter + 1;
    else counter = 0;
    if (counter > COUNTER_MAX) throw new Error('HLC counter overflow');
    this.wall = wall;
    this.counter = counter;
  }
}

module.exports = { format, parse, compare, HLClock };
