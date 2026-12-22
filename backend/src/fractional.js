'use strict';

// Fractional indexing: ordering keys that always have room "between" two
// neighbours, so reordering a card touches exactly one record (no renumbering).
// Keys are base-62 fractions in ASCII order ('0'-'9' < 'A'-'Z' < 'a'-'z') and
// never end in '0', which keeps a key available between any two distinct keys.

const DIGITS = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
const BASE = DIGITS.length;

function midpoint(a, b) {
  if (b !== null) {
    let n = 0;
    while ((a[n] || '0') === b[n]) n += 1;
    if (n > 0) return b.slice(0, n) + midpoint(a.slice(n), b.slice(n));
  }
  const da = a ? DIGITS.indexOf(a[0]) : 0;
  const db = b !== null ? DIGITS.indexOf(b[0]) : BASE;
  if (db - da > 1) return DIGITS[Math.round(0.5 * (da + db))];
  if (b !== null && b.length > 1) return b.slice(0, 1);
  return DIGITS[da] + midpoint(a.slice(1), null);
}

function validate(key) {
  if (key === null || key === undefined) return;
  if (key === '' || key.endsWith('0') || [...key].some((c) => !DIGITS.includes(c))) {
    throw new Error(`Invalid order key: "${key}"`);
  }
}

// between(null, null) -> first key; between(x, null) -> after x; between(null, y) -> before y.
function between(a, b) {
  validate(a);
  validate(b);
  if (a !== null && b !== null && a >= b) throw new Error(`Order keys out of order: ${a} >= ${b}`);
  return midpoint(a || '', b === undefined ? null : b);
}

module.exports = { between, DIGITS };
