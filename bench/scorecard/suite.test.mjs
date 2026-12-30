import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { recipe, score, workloads } from './suite.mjs';
import { inventory, validateNative } from './native.mjs';
import { windows } from './windows.mjs';

import { example } from './example.mjs';

test('native coverage follows build.zig, including the second EVM target', () => {
  assert(inventory().length >= 23);
  for (const row of workloads.values()) {
    assert.equal(recipe(row.id) === null, row.driver === 'spec');
  }
  assert.match(recipe('crash'), /--crash-recovery/);
  assert.match(recipe('arrivals'), /--arrival-ms/);
  assert.throws(() => recipe('typo'));
});
test('quick rejects empty, duplicate and unrelated results', () => {
  const r = {schemaVersion:'zevm-bench.v1',suite:'rpc',optimize:'ReleaseFast',benchmarks:[]};
  const check = () => validateNative('rpc',r,true);
  assert.throws(check);
  r.benchmarks.push({name:'other',p50_ns:1,p99_ns:2,samples:5});
  assert.throws(check);
  r.benchmarks[0].name = 'rpc/http_eth_call';
  check();
  r.benchmarks.push(r.benchmarks[0]);
  assert.throws(check);
});
test('one guest has one vote and a noisy win stays inconclusive', () => {
  const d = example();
  assert.equal(score(d).status,'candidate');
  d.plan.noisePct = 6;
  assert.equal(score(d).status,'inconclusive');
  d.plan.noisePct = 1;
  d.guests.pop();
  assert.throws(() => score(d));
  d.plan.guestIds.pop();
  assert.equal(score(d).status,'inconclusive');
});
test('a single correctness or resource regression blocks the claim', () => {
  for (const patch of [{errors:1},{correct:false},{complete:false},{oracle:'wrong'},{durable:false},{dropped:1}]) {
    const d = example();
    Object.assign(d.guests[0].pairs[0].B,patch);
    assert.equal(score(d).status,'blocked');
  }
  const d = example();
  d.guests[0].pairs[0].B.cost.p99_ms = 110;
  assert.equal(score(d).status,'blocked');
  const e = example();
  e.guests[1].pairs[1].A.cost.misses = 1;
  assert.equal(score(e).status,'unfit-baseline');
});
test('reject mixed fixtures, mismatched schedules, missing costs, reused artifacts and asymmetric order', () => {
  for (const key of ['hardware','config','fixture','window','schedule','build','value','cost']) {
    const d = example();
    delete d.guests[0].pairs[1].B[key];
    assert.throws(() => score(d));
  }
  const d = example();
  const [one,two] = d.guests[0].pairs;
  two.order = one.order;
  assert.throws(() => score(d));
  two.order = 'BA';
  two.B.artifact = one.A.artifact;
  assert.throws(() => score(d));
});
test('lower latency wins and order bias blocks promotion', () => {
  const d = example();
  d.id = 'slot-latency';
  d.metric = 'p99_ms';
  function sync() { for (const g of d.guests) for (const p of g.pairs) for (const r of [p.A,p.B]) r.cost.p99_ms = r.value; }
  d.plan.limits.p99_ms = 10;
  sync();
  assert.equal(score(d).status,'regression');
  for (const g of d.guests) g.pairs[0].B.value = 400;
  sync();
  assert.equal(score(d).status,'inconclusive');
  for (const g of d.guests) g.pairs[1].B.value = 400;
  sync();
  assert.equal(score(d).status,'candidate');
});
test('read the published 1000-block evidence and reject missing windows and failed checkpoints', () => {
  const file = '../cross-client/results/2026-12-07-77116d32/chain-1000-results.json';
  const d = JSON.parse(readFileSync(new URL(file,import.meta.url)));
  const rows = windows(d);
  assert.equal(rows.length,4);
  assert.equal(rows[0].late.first,501);
  assert.equal(rows[0].all.last,1000);
  const bad = structuredClone(d);
  bad.clients[1].windows[0].gasUsed++;
  bad.clients[1].windows[1].gasUsed--;
  assert.throws(() => windows(bad), /different window work/);
  d.benchmark = 'chain-1000-fixed-arrival';
  d.config.arrivalMs = 20;
  for (const client of d.clients) {
    client.arrival = {arrivalToCompletionMs:{p99:123},deliveredMgasPerSec:300,missedDeadlines:{count:5}};
  }
  assert.equal(windows(d)[0].arrival.p99_ms,123);
  d.clients[0].consensus.zeroDiffCheckpoints = '4/5';
  assert.throws(() => windows(d));
  d.clients[0].consensus.zeroDiffCheckpoints = '5/5';
  d.clients[0].windows.splice(1,1);
  assert.throws(() => windows(d));
});

import { review } from './review.mjs';
test('missing roles, guard regressions, or switched revisions cannot be masked by a primary win', () => {
  const d = {primary:'warm-import',required:['warm-import','rpc-capacity'],cells:[example()]};
  const report = () => review(d,workloads,score);
  assert.deepEqual(report().blockers,['rpc-capacity']);
  const rpc = capacity();
  for (const g of rpc.guests) for (const p of g.pairs) p.B.value = 499;
  d.cells.push(rpc);
  assert.equal(report().status,'reviewable');
  assert.equal(report().rows.find(r => r.id === 'reorg').status,'unmeasured');
  rpc.guests[0].pairs[0].B.value = 399;
  assert.deepEqual(report().blockers,['rpc-capacity']);
  rpc.plan.candidate = 'other';
  assert.throws(report);
});

import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
test('a symlinked CLI still fails on missing evidence', () => {
  const dir = mkdtempSync(join(tmpdir(),'scorecard-'));
  try {
    const path = join(dir,'suite.mjs');
    symlinkSync(fileURLToPath(new URL('./suite.mjs',import.meta.url)),path);
    assert.equal(spawnSync(process.execPath,[path,'score',join(dir,'missing')]).status,1);
    const f = join(dir,'evidence.json');
    const cell = example();
    cell.guests[0].pairs[0].B.correct = false;
    for (const [cmd,input,status] of [
      ['score',cell,'blocked'],
      ['review',{primary:'warm-import',required:['warm-import','import'],cells:[example()]},'hold'],
    ]) {
      writeFileSync(f,JSON.stringify(input));
      const result = spawnSync(process.execPath,[path,cmd,f],{encoding:'utf8'});
      assert.equal(result.status,1);
      assert.equal(JSON.parse(result.stdout).status,status);
    }
    assert.match(spawnSync(process.execPath,[path,'plan','rpc-head'],{encoding:'utf8'}).stdout,/rpc-head/);
  } finally {
    rmSync(dir,{recursive:true,force:true});
  }
});
test('request latency is distinct from capacity and growth uses signed differences', () => {
  assert.equal(workloads.get('rpc-head').primary,'p99_ms');
  assert.equal(workloads.get('rpc-capacity').primary,'good_rps');
  const d = {...example(),id:'peer-soak',metric:'rss_growth_mib_h'};
  d.plan.absolute = {noise:1,minGain:2,limit:8};
  for (const g of d.guests) for (const {A,B} of g.pairs) {
    A.value = 0;
    B.value = -4;
  }
  assert.equal(score(d).gainAbsolute,4);
  assert.equal(score(d).status,'candidate');
  d.guests[1].pairs[1].B.value = 9;
  assert.equal(score(d).status,'blocked');
});
function capacity() {
  const d = {...example(),id:'rpc-capacity',metric:'good_rps'};
  d.plan.referenceRps = 350;
  for (const g of d.guests) for (const {A,B} of g.pairs) A.referenceRps = B.referenceRps = 350;
  return d;
}
test('costs use completed work and reject unequal import work', () => {
  const d = capacity();
  for (const g of d.guests) for (const {A,B} of g.pairs) {
    A.work = 100;
    B.work = 110;
    B.cost.cpu_s = A.cost.cpu_s*1.1;
    B.cost.written_mib = A.cost.written_mib*1.1;
  }
  assert.equal(score(d).status,'candidate');
  d.id = 'import';
  d.metric = 'mgas_s';
  assert.throws(() => score(d));
});
test('single resource spikes do not disappear inside a median', () => {
  const d = example();
  d.plan.pairs = 4;
  for (const g of d.guests) {
    const clones = structuredClone(g.pairs);
    for (const {A,B} of clones) { A.artifact += '-copy'; B.artifact += '-copy'; }
    g.pairs.push(...clones);
  }
  d.guests[0].pairs[0].B.cost.rss_mib *= 2;
  const result = score(d);
  assert.equal(result.status,'blocked');
  assert.deepEqual(result.guests[0].costDeltas.rss_mib,[100,0,0,0]);
  assert.deepEqual(result.plan,d.plan);
});
test('review requires guards in the same hardware class', () => {
  const d = {primary:'warm-import',required:['warm-import'],cells:[example()]};
  assert.throws(() => review(d,workloads,score));
  d.required.push('import');
  d.cells.push({...example(),id:'import'});
  d.cells[1].plan.hardware = 'different';
  assert.throws(() => review(d,workloads,score));
});
test('quick cannot accidentally run unrelated cases', () => {
  const rows = ['rpc/http_eth_call','different'].map(name=>({name,p50_ns:1,p99_ns:2,samples:5}));
  assert.throws(() => validateNative('rpc',{schemaVersion:'zevm-bench.v1',suite:'rpc',
    optimize:'ReleaseFast',benchmarks:rows},true));
});
test('capacity requires a shared latency measurement below both capacities', () => {
  const d = capacity();
  d.guests[0].pairs[0].A.referenceRps++;
  assert.throws(() => score(d), /reference load/);
  d.guests[0].pairs[0].A.referenceRps--;
  d.guests[0].pairs[0].B.value = 340;
  assert.throws(() => score(d), /above capacity/);
});
test('a high minimum gain cannot loosen a growth guard', () => {
  const guard = {...example(),id:'peer-soak',metric:'rss_growth_mib_h'};
  guard.plan.absolute = {noise:0.5,minGain:5,limit:8};
  for (const g of guard.guests) for (const {A,B} of g.pairs) {
    A.value = 1;
    B.value = 2;
  }
  const d = {primary:'warm-import',required:['warm-import','peer-soak'],cells:[example(),guard]};
  assert.deepEqual(review(d,workloads,score).blockers,['peer-soak']);
});
test('the lower bound exposes a weak guest even when the median doubles', () => {
  const d = example();
  for (const g of d.guests) for (const p of g.pairs) p.B.value = 1050;
  for (const p of d.guests[0].pairs) p.B.value = 625;
  assert(score(d).gainPct > 100);
  assert.equal(score(d).medianLower95,25);
  d.plan.guestIds.splice(4);
  d.guests.splice(4);
  assert.equal(score(d).medianLower95,null);
});

import { createServer } from 'node:http';
import { replay } from './rpc.mjs';
test('loopback clock includes queueing and verifies each batch member', async () => {
  const plan = JSON.parse(readFileSync(new URL('./rpc-example.json',import.meta.url)));
  let corrupt = false;
  const server = createServer(async (req,res) => {
    let data = '';
    for await (const chunk of req) data += chunk;
    const rows = JSON.parse(data);
    const reply = ({id,method}) => ({jsonrpc:'2.0',id,result:method === 'eth_blockNumber' ? '0x0' : '0x'});
    const body = Array.isArray(rows) ? rows.map(reply).reverse() : reply(rows);
    if (corrupt && Array.isArray(body)) body[0].id = body[1].id;
    res.end(JSON.stringify(body));
  });
  await new Promise(resolve => server.listen(0,'127.0.0.1',resolve));
  try {
    Object.assign(plan,{port:server.address().port,count:4,warmup:2,deadlineMs:2000});
    const a = await replay(plan);
    assert.equal(a.ok,4);
    assert.equal(a.p99_ms,Math.max(...a.samples.map(s => s.done-s.due)));
    assert.equal(a.warmup,2);
    assert.equal(a.samples.length,4);
    assert.equal(a.request_p99_ms,Math.max(...a.samples.map(s => s.done-s.start)));
    const stalled = await replay({...plan,rps:1000},i => {
      if (i === 1) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,25);
    });
    assert(stalled.lag_p99_ms >= 20);
    assert.equal(stalled.ok,4);
    corrupt = true;
    await assert.rejects(replay(plan), /invalid warmup/);
    plan.warmup = 0;
    assert.equal((await replay(plan)).error,2);
    const overloaded = await replay({...plan,rps:1000000,maxPending:1,lagBudgetMs:1000});
    assert(overloaded.dropped > 0 && !overloaded.complete);
    assert(overloaded.samples.filter(s => s.status === 'dropped').every(s => s.observed >= s.due));
    await assert.rejects(replay({...plan,corpus:[{method:'eth_sendTransaction',params:[],result:null}]}));
  } finally {
    server.close();
  }
});
test('near-zero clock and write jitter needs explicit absolute slack', () => {
  const d = example();
  for (const g of d.guests) for (const {A,B} of g.pairs) {
    A.cost.drain_ms = 0;
    B.cost.drain_ms = 0.1;
    A.cost.written_mib = 0.001;
    B.cost.written_mib = 0.002;
  }
  assert.equal(score(d).status,'blocked');
  d.plan.slack = {drain_ms:0.15,written_mib:0.000002};
  assert.equal(score(d).status,'candidate');
  assert.equal(score(d).guests[0].costDeltas.drain_ms[0],null);
  d.guests[0].pairs[0].B.cost.drain_ms = 0.25;
  assert.equal(score(d).status,'blocked');
  d.plan.slack.misses = 1;
  assert.throws(() => score(d));
});

import { Worker } from 'node:worker_threads';
import { once } from 'node:events';
test('a stalled generator drains overdue work at the in-flight cap while a slow client sheds load', async () => {
  const responder = new Worker(`
    const { parentPort } = require('node:worker_threads');
    const server = require('node:http').createServer((req,res) => {
      let body = '';
      req.on('data', b => { body += b; });
      req.on('end', () => {
        const answer = () => res.end(JSON.stringify({jsonrpc:'2.0',id:0,result:'0x0'}));
        if (JSON.parse(body).method === 'eth_chainId') setTimeout(answer,200);
        else answer();
      });
    });
    server.listen(0,'127.0.0.1',() => parentPort.postMessage(server.address().port));
  `,{eval:true});
  try {
    const [port] = await once(responder,'message');
    const plan = {port,count:40,maxPending:8,rps:1000,deadlineMs:1500,timeoutMs:2000,
      warmup:8,lagBudgetMs:5,corpus:[{method:'eth_blockNumber',params:[],result:'0x0'}]};
    const catchup = await replay(plan,i => {
      if (i === 1) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,25);
    });
    assert.equal(catchup.maxOutstanding,8);
    assert(catchup.catchupWaits > 0);
    assert.equal(catchup.ok,40);
    assert.equal(catchup.dropped,0);
    assert(catchup.lag_p99_ms >= 20);
    plan.corpus[0].method = 'eth_chainId';
    const slow = await replay({...plan,count:8,maxPending:2,rps:100,lagBudgetMs:100,warmup:0});
    assert(slow.dropped > 0 && !slow.complete);
  } finally {
    await responder.terminate();
  }
});
test('parity quick requires all groups and a clean self-check instead of a name filter', () => {
  assert.equal(inventory().find(row => row.id === 'parity').filter,null);
  const r = {schemaVersion:'zevm-bench.v1',suite:'parity',optimize:'ReleaseFast',
    parity:{verdict:'pass',mismatches:0,comparisons:10,selfCheck:{passed:true}},
    benchmarks:['evm/warm','state-root/cold','kv/scan'].map(name => ({name,p50_ns:1,p99_ns:2,samples:5}))};
  const check = () => validateNative('parity',r,true);
  check();
  r.parity.selfCheck.passed = false;
  assert.throws(check);
  r.parity.selfCheck.passed = true;
  r.parity.mismatches = 1;
  assert.throws(check);
  r.parity.mismatches = 0;
  r.benchmarks.pop();
  assert.throws(check);
});
