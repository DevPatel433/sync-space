'use strict';

// Field-level last-writer-wins merge. A record is a bag of fields, each carrying
// the HLC stamp of its last write. Merge is a per-field max by stamp, which makes
// it commutative, associative and idempotent: replicas converge regardless of the
// order, duplication or batching in which updates arrive.

function mergeFields(base, incoming) {
  const fields = { ...base };
  const adopted = []; // fields where the incoming value won
  for (const [name, inc] of Object.entries(incoming)) {
    const cur = fields[name];
    if (!cur || inc.stamp > cur.stamp) {
      fields[name] = inc;
      adopted.push(name);
    }
  }
  return { fields, adopted };
}

function mergeRecord(existing, incoming) {
  if (!existing) {
    return { record: { ...incoming, fields: { ...incoming.fields } }, adopted: Object.keys(incoming.fields) };
  }
  const { fields, adopted } = mergeFields(existing.fields, incoming.fields);
  return { record: { ...existing, fields }, adopted };
}

// Fields whose value really changed (same value with a newer stamp is not a change).
function changedFields(before, after, names) {
  return names.filter((n) => JSON.stringify(before?.fields?.[n]?.value) !== JSON.stringify(after.fields[n].value));
}

module.exports = { mergeFields, mergeRecord, changedFields };
