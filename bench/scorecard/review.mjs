// Aggregate independently scored cells without allowing compensation between roles.
import assert from 'node:assert/strict';

export function review({primary, required, cells}, catalog, score) {
  assert(catalog.has(primary), 'unknown primary');
  assert(Array.isArray(required) && required.length >= 2 && required.includes(primary), 'declare primary and guardrails');
  assert.equal(new Set(required).size, required.length);
  assert(required.every(id => catalog.has(id)));
  const results = new Map();
  let builds;
  for (const cell of cells) {
    assert(required.includes(cell.id) && !results.has(cell.id), 'duplicate or undeclared cell');
    const current = [cell.plan.baseline,cell.plan.candidate,cell.plan.hardware,Boolean(cell.synthetic)];
    if (builds) assert.deepEqual(current,builds,'different revisions');
    builds = current;
    results.set(cell.id,score(cell));
  }
  const rows = [...catalog.keys()].map(id => {
    const role = id === primary ? 'primary' : required.includes(id) ? 'guard' : 'outside';
    const r = results.get(id);
    if (!r) return {id,role,status: role === 'outside' ? 'unmeasured' : 'missing'};
    if (role === 'primary' || ['blocked','unfit-baseline'].includes(r.status)) return {role,...r};
    // A neutral guard is acceptable only when all guests stay within 2%,
    // including each ordering. High-noise measurements cannot clear a guard.
    const tolerance = r.floorAbsolute === undefined ? 2 : r.plan.absolute.noise;
    const clear = (r.floorPct === 2 || r.floorAbsolute !== undefined) && r.guests.length >= 6 &&
      r.guests.every(g => Math.min(g.gain,g.AB,g.BA) >= -tolerance-1e-9);
    return {role,...r,status:clear ? 'within-budget' : 'hold'};
  });
  const blockers = rows.filter(r => r.role !== 'outside' &&
    !['candidate','within-budget'].includes(r.status)).map(r => r.id);
  return {status:blockers.length ? 'hold' : 'reviewable', primary, blockers,
    synthetic:cells.some(c => c.synthetic === true), measured:results.size, total:catalog.size, rows};
}
