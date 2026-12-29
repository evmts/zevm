// Exercise recovery and inter-process exclusion through the actual addon.
'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { tmpdir } = require('node:os');

function withDirectory(native, engine, test) {
  const root = fs.mkdtempSync(path.join(tmpdir(), 'zevm-reopen-'));
  const datadir = path.join(root, 'node');
  const config = { datadir, chain_id: 31337, cache_mb: 32, storage_engine: engine };
  function open(run) {
    const handle = native.nodeCreate(JSON.stringify(config));
    try {
      return run((method, ...params) => {
        const request = JSON.stringify({ jsonrpc: '2.0', id: 1, method, params });
        const reply = JSON.parse(native.nodeRpc(handle, request));
        assert.equal(reply.error, undefined, method + ': ' + JSON.stringify(reply.error));
        return reply.result;
      });
    } finally {
      native.nodeDestroy(handle);
    }
  }
  try {
    const log = path.join(datadir, 'kv', engine === 'legacy_disk' ? 'kv.wal' : 'wal.log');
    test({ config, log, open });
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

const address = '0x' + '06'.repeat(20);

function recover(native, engine) {
  withDirectory(native, engine, ({ open, log }) => {
    let seed = 0xea110e8;
    let balance;
    open(rpc => {
      for (let i = 0; i < 6; i++) {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        balance = '0x' + seed.toString(16);
        rpc('anvil_setBalance', address, balance);
        rpc('evm_mine');
      }
      // 3fa1de6: a burst of reads must not rewrite or append the log.
      const fingerprint = () => {
        const { size, mtimeNs } = fs.statSync(log, { bigint: true });
        return [size, mtimeNs];
      };
      const before = fingerprint();
      for (let i = 0; i < 32; i++) {
        assert.equal(rpc('eth_getBalance', address, 'latest'), balance);
        assert.equal(rpc('eth_blockNumber'), '0x6');
        assert.equal(rpc('eth_getTransactionCount', address, 'pending'), '0x0');
      }
      assert.deepEqual(fingerprint(), before);
    });
    if (engine === 'legacy_disk') {
      // Incomplete ZW commit header after a real sequence of acknowledged commits.
      fs.appendFileSync(log, Buffer.from([0x5a, 0x57, 7, 8]));
    }
    for (let i = 0; i < 2; i++) {
      open(rpc => {
        assert.equal(rpc('eth_blockNumber'), '0x6');
        assert.equal(rpc('eth_getBalance', address, 'latest'), balance);
      });
    }
  });
}

// ea110e8: damage the payload of an older batch, preserving all record
// boundaries and a later commit. Failed recovery must leave the bytes intact.
function damagedBatch(native) {
  withDirectory(native, 'legacy_disk', ({ open, log }) => {
    open(rpc => {
      for (let i = 0; i < 4; i++) {
        rpc('anvil_setBalance', address, '0x' + (i + 1));
        rpc('evm_mine');
      }
    });
    const original = fs.readFileSync(log);
    const commits = [];
    let payload = null;
    for (let cursor = 0; cursor < original.length;) {
      assert.equal(original.toString('ascii', cursor, cursor + 2), 'ZW');
      const length = original.readUInt32LE(cursor + 3);
      const tag = original[cursor + 2];
      if (tag === 9 && length && payload === null) payload = cursor + 7;
      if (tag === 7) commits.push(cursor);
      cursor += 11 + length;
      assert.ok(cursor <= original.length);
    }
    assert.ok(payload !== null && commits.filter(c => c > payload).length >= 2);
    const changed = Buffer.from(original);
    changed[payload] ^= 1;
    fs.writeFileSync(log, changed);
    assert.throws(() => open(() => {}), { code: 'ZEVM_INIT_FAILED' });
    assert.deepEqual(fs.readFileSync(log), changed);
    fs.writeFileSync(log, original);
    open(rpc => assert.equal(rpc('eth_getBalance', address, 'latest'), '0x4'));
  });
}

function exclusion(native, addonPath, engine) {
  withDirectory(native, engine, ({ config, log, open }) => {
    open(rpc => {
      rpc('anvil_setBalance', address, '0xcafe');
      rpc('evm_mine');
    });
    // On Windows the owner locks the first WAL byte even against a second
    // handle in this process. Compare the complete log between owner sessions.
    const before = fs.readFileSync(log);
    open(rpc => {
      const alias = path.join(config.datadir, '..', 'alias');
      fs.symlinkSync(config.datadir, alias, 'junction');
      const scratch = path.join(config.datadir, 'kv', 'in-progress.sst.tmp');
      fs.writeFileSync(scratch, 'unfinished');
      const child = spawnSync(process.execPath, [__filename, addonPath, JSON.stringify({ ...config, datadir: alias })],
        { encoding: 'utf8', timeout: 15000 });
      if (child.error) throw child.error;
      assert.equal(child.status, 0, child.stderr);
      assert.equal(fs.readFileSync(scratch, 'utf8'), 'unfinished');
      assert.equal(rpc('eth_getBalance', address, 'latest'), '0xcafe');
    });
    assert.deepEqual(fs.readFileSync(log), before);
    open(rpc => assert.equal(rpc('eth_getBalance', address, 'latest'), '0xcafe'));
  });
}

if (require.main === module) {
  const native = require(process.argv[2]);
  const config = JSON.parse(process.argv[3]);
  for (const engine of ['legacy_disk', 'flat_lsm']) {
    const other = JSON.stringify({ ...config, storage_engine: engine });
    assert.throws(() => native.nodeCreate(other), { code: 'ZEVM_INIT_FAILED' });
  }
}
module.exports = { recover, exclusion, damagedBatch };
