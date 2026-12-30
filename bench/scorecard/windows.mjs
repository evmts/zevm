// Analyze chain_1000_bench output without hiding startup or late slowdowns.
import assert from 'node:assert/strict';

function sum(rows, key) {
  return rows.reduce((s,r) => s+r[key],0);
}
function summarize(rows) {
  const gas = sum(rows,'gasUsed');
  const seconds = sum(rows,'wallSec');
  return {first:rows[0].fromBlock, last:rows.at(-1).toBlock, gas,
    seconds, mgas_s:gas/1e6/seconds};
}
export function windows({benchmark, chain, clients, config, schemaVersion}) {
  assert.equal(schemaVersion,1);
  const paced = benchmark === 'chain-1000-fixed-arrival';
  assert(paced || benchmark === 'chain-1000-real-workload');
  assert(Array.isArray(clients) && clients.length && Number.isSafeInteger(config.blocks) && config.blocks >= 10);
  assert.equal(config.blocks,chain.headBlockNumber);
  assert.equal(new Set(clients.map(c => c.key)).size,clients.length);
  return clients.map(c => {
    assert(c.key && c.consensus.zeroDiffCheckpoints === '5/5');
    for (const k of ['genesisHash','headStateRoot','headHash']) {
      assert(/^0x[0-9a-f]{64}$/i.test(chain[k]) && chain[k] === c.consensus[k],k);
    }
    assert.equal(c.consensus.headBlockNumber,config.blocks);
    assert.equal(c.blocksExecuted,config.blocks);
    const rows = c.windows;
    const layout = w => [w.fromBlock,w.toBlock,w.gasUsed,w.txCount];
    assert.deepEqual(rows.map(layout),clients[0].windows.map(layout),'different window work');
    assert(rows.length >= 2,'need separate early and late windows');
    let tip = 0;
    for (const w of rows) {
      assert(Number.isSafeInteger(w.blocks) && w.blocks > 0);
      assert.equal(w.fromBlock,tip+1);
      tip += w.blocks;
      assert.equal(w.toBlock,tip);
      assert(Number.isFinite(w.wallSec) && w.wallSec > 0);
      for (const k of ['gasUsed','txCount']) assert(Number.isSafeInteger(w[k]) && w[k] >= 0);
    }
    assert.equal(tip,config.blocks);
    assert.equal(sum(rows,'gasUsed'),chain.totalGasUsed);
    assert.equal(sum(rows,'txCount'),chain.totalTxs);
    assert.equal(c.totalGasUsed,chain.totalGasUsed);
    assert.equal(c.totalTxs,chain.totalTxs);
    const all = summarize(rows);
    assert(Math.abs(all.seconds-c.totalWallClockSec) <= 0.00051*(rows.length+1),'inconsistent wall time');
    assert(all.gas > 0 && Number.isFinite(c.p99MsPerBlock) && c.p99MsPerBlock > 0);
    const last = rows.slice(Math.ceil(rows.length/2));
    const result = {client:c.key, all, first:summarize([rows[0]]), late:summarize(last),
      service_p99_ms:c.p99MsPerBlock, windows:rows.map(w => summarize([w]))};
    if (paced) {
      const a = c.arrival;
      assert(config.arrivalMs > 0 && Number.isFinite(a.arrivalToCompletionMs.p99) && a.arrivalToCompletionMs.p99 > 0);
      assert(Number.isFinite(a.deliveredMgasPerSec) && a.deliveredMgasPerSec > 0);
      assert(Number.isInteger(a.missedDeadlines.count) && a.missedDeadlines.count >= 0 && a.missedDeadlines.count <= tip);
      result.arrival = {p99_ms:a.arrivalToCompletionMs.p99, misses:a.missedDeadlines.count,
        delivered_mgas_s:a.deliveredMgasPerSec};
    }
    return result;
  });
}
