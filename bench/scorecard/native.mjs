// One inexpensive diagnostic per target. A complete run omits the filter.
import { readFileSync, mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import { cpus, arch, platform } from 'node:os';
import assert from 'node:assert/strict';

export const root = fileURLToPath(new URL('../../', import.meta.url));
export const filters = new Map(Object.entries({
  'tx-encoding': 'tx_encoding/decode_eip1559',
  'tx-processor': 'tx_processor/contract_storage_log_call',
  'evm-exec': 'evm/erc20_transfer_reused',
  'evm-guillotine-vs-mini': 'evm_exec/fib_1000/',
  'host-adapter': 'host_adapter/get_balance_vtable',
  'blob-kzg': 'blob_fee/calc_blob_base_fee',
  'block-builder': 'block_builder/compute_receipts_root_50',
  txpool: 'txpool/get_ready_200',
  database: 'database/state_get_storage_hot',
  'flat-db': 'flat_db/layer_read_depth_32',
  pathtrie: 'pathtrie/apply_100_mutations_over_1k',
  lsm: 'lsm/kv_get_sstable_hit',
  fullnode: 'fullnode/commit_block_64_dirty_accts',
  'mpt-proof': 'mpt_proof/secure_proof_64_keys',
  indexes: 'receipt_index/get_by_tx_hash_2k',
  rpc: 'rpc/http_eth_call',
  'consensus-light': 'consensus_verifier/beacon_header_root',
  'chain-genesis': 'genesis/state_root_100_premine',
  'mining-node': 'node_runtime/snapshot_and_revert',
  'config-cli-log': 'cli/parse_dev_args',
  'c-ffi': 'c_ffi/node_rpc_eth_getBalance',
  microarch: 'cache/flat_read_cache_l1_64',
  parity: null, // This runner times every implementation after its cross-checks.
}));

export function inventory() {
  const zig = readFileSync(join(root, 'build.zig'), 'utf8');
  const targets = [...zig.matchAll(/\.name = "([^"]+)", \.root = "(bench\/[^"]+\.zig)"/g)];
  assert.deepEqual(targets.map(m => m[1]).sort(), [...filters.keys()].sort(), 'update native target coverage');
  const historic = JSON.parse(readFileSync(join(root, 'bench/baseline.json')));
  return targets.map(([, id, path]) => {
    const filter = filters.get(id);
    const source = readFileSync(join(root, path), 'utf8');
    if (filter && id !== 'evm-guillotine-vs-mini') assert(source.includes(filter), id + ' lost ' + filter);
    const old = historic.suites.find(s => s.suite === id);
    return { id, filter, path, historicalCases: old?.benchmarks.length ?? 0 };
  });
}

export function validateNative(id, report, quick) {
  const expected = id === 'evm-guillotine-vs-mini' ? 'evm-exec' : id;
  assert(filters.has(id) && report.schemaVersion === 'zevm-bench.v1');
  assert.equal(report.suite, expected);
  assert.equal(report.optimize, 'ReleaseFast');
  assert(report.benchmarks.length > 0, 'empty result for ' + id);
  const seen = new Set();
  for (const row of report.benchmarks) {
    assert(typeof row.name === 'string' && row.name && !seen.has(row.name));
    seen.add(row.name);
    assert(Number.isFinite(row.p50_ns) && row.p50_ns > 0 && row.samples >= 1);
    assert(Number.isFinite(row.p99_ns) && row.p99_ns >= row.p50_ns);
  }
  if (id === 'parity') {
    assert.equal(report.parity.verdict,'pass');
    assert.equal(report.parity.mismatches,0);
    assert.equal(report.parity.selfCheck.passed,true);
    assert(report.parity.comparisons > 0);
    for (const group of ['evm/','state-root/','kv/']) {
      assert([...seen].some(name => name.startsWith(group)), 'missing ' + group);
    }
  } else if (quick) assert([...seen].every(name => name.includes(filters.get(id))), 'filter did not run');
}

export function native(mode, ids) {
  assert(['quick','full'].includes(mode));
  if (ids.length === 1 && ids[0] === 'all') ids = [...filters.keys()];
  assert(ids.length && new Set(ids).size === ids.length && ids.every(id => filters.has(id)), 'name targets or all');
  inventory();
  const parent = join(root, 'bench/.results');
  mkdirSync(parent, {recursive:true});
  const dir = mkdtempSync(join(parent, 'scorecard-'));
  const capture = (bin,args) => {
    const r = spawnSync(bin,args,{cwd:root,encoding:'utf8',timeout:15000});
    return r.status === 0 ? r.stdout.trim() : null;
  };
  const revision = capture('git',['rev-parse','HEAD']);
  const status = capture('git',['status','--porcelain']);
  const meta = {mode, ids, revision, dirty:status === null ? null : Boolean(status),
    zig:capture('zig',['version']), platform:platform(), arch:arch(), cpu:cpus()[0]?.model,
    started:new Date().toISOString(), completed:[], status:'incomplete'};
  const save = () => writeFileSync(join(dir, 'run.json'), JSON.stringify(meta, null, 2));
  console.log(dir);
  save();
  for (const id of ids) {
    const file = join(dir, id + '.json');
    const args = ['build', 'bench-' + id, '-Doptimize=ReleaseFast', '-j3', '--',
      ...(mode === 'quick' ? ['--quick'] : []),
      ...(mode === 'quick' && filters.get(id) ? ['--filter',filters.get(id)] : []),
      '--json-out', file];
    const start = Date.now();
    meta.current = {id,args,timeoutMs:900000};
    save();
    try {
      const child = spawnSync('zig', args, {cwd:root, stdio:'inherit', timeout:meta.current.timeoutMs});
      if (child.error) throw child.error;
      assert.equal(child.status, 0, 'failed ' + id);
      validateNative(id, JSON.parse(readFileSync(file)), mode === 'quick');
      meta.completed.push({id,args,wallIncludingBuildMs:Date.now()-start});
      delete meta.current;
    } catch (error) {
      meta.failure = error.message;
      save();
      throw error;
    }
    save();
  }
  meta.status = 'diagnostic';
  save();
}
