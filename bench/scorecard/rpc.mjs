// Replay a frozen response corpus on an isolated, stationary loopback node.
import assert from 'node:assert/strict';
import { readFileSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { setTimeout as wait } from 'node:timers/promises';
import { createHash } from 'node:crypto';

const methods = new Set([
  'eth_blockNumber','eth_chainId','eth_getBlockByHash','eth_getBlockByNumber',
  'eth_getBalance','eth_getCode','eth_getTransactionCount','eth_getStorageAt',
  'eth_getTransactionByHash','eth_getTransactionReceipt','eth_getBlockReceipts',
  'eth_gasPrice','eth_feeHistory','eth_maxPriorityFeePerGas','eth_estimateGas',
  'eth_call','eth_getLogs','eth_getProof','debug_traceCall','debug_traceTransaction',
]);
const digest = data => createHash('sha256').update(JSON.stringify(data)).digest('hex');
const p99 = values => [...values].sort((a,b) => a-b)[Math.ceil(0.99*values.length)-1];

// A batch is one offered HTTP request. Verify all members regardless of reply order.
function prepare(entry) {
  const batch = Array.isArray(entry);
  const calls = batch ? entry : [entry];
  assert(calls.length > 0);
  const requests = calls.map(({method,params,result,error},id) => {
    assert(methods.has(method) && Array.isArray(params));
    assert((result === undefined) !== (error === undefined));
    if (error !== undefined) assert(Number.isInteger(error.code) && typeof error.message === 'string');
    return {jsonrpc:'2.0',id,method,params};
  });
  return {
    body:JSON.stringify(batch ? requests : requests[0]),
    verify(reply) {
      assert.equal(Array.isArray(reply),batch);
      const rows = batch ? reply : [reply];
      assert.equal(rows.length,calls.length);
      const seen = new Set();
      for (const row of rows) {
        const {id} = row;
        assert(row.jsonrpc === '2.0' && Number.isSafeInteger(id) && id >= 0 && id < calls.length && !seen.has(id));
        seen.add(id);
        assert.deepEqual(row.result,calls[id].result);
        assert.deepEqual(row.error,calls[id].error);
      }
    },
  };
}

export async function replay({port,rps,count,deadlineMs,timeoutMs,maxPending,corpus,warmup,lagBudgetMs}, beforeDispatch) {
  for (const v of [port,rps,count,deadlineMs,timeoutMs,maxPending]) assert(Number.isSafeInteger(v) && v > 0);
  assert(port <= 65535 && count <= 1e6 && timeoutMs >= deadlineMs && timeoutMs <= 600000);
  assert(Number.isSafeInteger(warmup) && warmup >= 0 && warmup <= 1e6);
  assert(Array.isArray(corpus) && corpus.length && count % corpus.length === 0);
  assert(Number.isSafeInteger(lagBudgetMs) && lagBudgetMs >= 0 && lagBudgetMs <= deadlineMs);
  const requests = corpus.map(prepare);
  const pending = new Set();
  const samples = [];
  let clock = performance.now();
  const elapsed = () => performance.now()-clock;
  async function send(index, due) {
    const start = elapsed();
    const request = requests[index%requests.length];
    const sample = {index,due,start};
    samples.push(sample);
    try {
      const response = await fetch('http://127.0.0.1:' + port, {
        method:'POST', headers:{'content-type':'application/json'}, body:request.body,
        redirect:'error', signal:AbortSignal.timeout(timeoutMs),
      });
      const body = await response.text();
      sample.done = elapsed();
      sample.bytes = Buffer.byteLength(body);
      assert.equal(response.status,200);
      request.verify(JSON.parse(body));
      sample.status = sample.done-due > deadlineMs ? 'late' : 'ok';
    } catch (error) {
      sample.done ??= elapsed();
      sample.status = 'error';
      sample.reason = error.name;
    }
  }
  for (let i=0; i<warmup; i++) {
    await send(i,elapsed());
    assert.notEqual(samples.pop().status,'error','invalid warmup response');
  }
  let maxOutstanding = 0;
  let catchupWaits = 0;
  let catchingUp = false;
  const warmupMs = elapsed();
  clock = performance.now();
  for (let i=0; i<count; i++) {
    const due = 1000*i/rps;
    if (elapsed() < due) catchingUp = false;
    while (elapsed() < due) await wait(Math.max(1,Math.floor(due-elapsed())));
    beforeDispatch?.(i);
    if (elapsed()-due > lagBudgetMs) catchingUp = true;
    // Preserve the original schedule and account for all time spent queued.
    // An on-time arrival at capacity is shed. During generator catch-up allow
    // one completion before dispatch, bounded by the in-flight network timeout.
    if (pending.size >= maxPending && catchingUp && elapsed()-due < deadlineMs) {
      catchupWaits++;
      await Promise.race(pending);
    }
    if (pending.size >= maxPending) {
      samples.push({index:i,due,observed:elapsed(),status:'dropped'});
      continue;
    }
    const task = send(i,due);
    pending.add(task);
    task.then(() => pending.delete(task));
    maxOutstanding = Math.max(maxOutstanding,pending.size);
  }
  await Promise.all(pending);
  const end = elapsed();
  const histogram = {ok:0,late:0,error:0,dropped:0};
  for (const row of samples) histogram[row.status]++;
  const valid = samples.filter(s => s.status === 'ok' || s.status === 'late');
  const intervalMs = 1000*count/rps;
  return {schema:1,corpusSha256:digest(corpus),port,rps,count,deadlineMs,timeoutMs,maxPending,
    warmup,warmupMs,lagBudgetMs,catchupWaits,maxOutstanding,...histogram,complete:histogram.ok===count,drain_ms:Math.max(0,end-intervalMs),
    good_rps:1000*histogram.ok/Math.max(intervalMs,end),
    p99_ms:valid.length ? p99(valid.map(s => s.done-s.due)) : null,
    request_p99_ms:valid.length ? p99(valid.map(s => s.done-s.start)) : null,
    lag_p99_ms:p99(samples.map(s => (s.start ?? s.observed)-s.due)),samples};
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  const report = await replay(JSON.parse(readFileSync(process.argv[2],'utf8')));
  console.log(JSON.stringify(report));
  if (!report.complete) process.exitCode = 1;
}
