import assert from "node:assert/strict";
import test from "node:test";
import { nodeConfigJson } from "../npm/zevm/src/node-config.js";

const url = "https://rpc.example/";
const config = options => JSON.parse(nodeConfigJson(Object.freeze(options)));

test("invalid numeric options cannot turn into native defaults or rounded integers", () => {
  for (const value of [NaN, Infinity, -Infinity, -1, 16.5, Number.MAX_SAFE_INTEGER + 1]) {
    for (const options of [
      { fork_url: url, fork_block_number: value }, { fork: { url, blockNumber: value } },
      { cache_mb: value }, { cacheMb: value },
      { history_retention: value }, { historyRetention: value },
    ]) {
      assert.throws(() => nodeConfigJson(options), RangeError, `${Object.keys(options)} = ${value}`);
    }
  }
});

test("cache budgets fit the native u32 in MiB", () => {
  for (const key of ["cacheMb", "cache_mb"]) {
    for (const value of [15, 2 ** 32]) assert.throws(() => config({ [key]: value }), RangeError);
    for (const value of [16, 2 ** 32 - 1]) assert.equal(config({ [key]: value }).cache_mb, value);
  }
});

test("only the effective numeric option is validated, including zero and bigint overrides", () => {
  assert.deepEqual(config({
    fork: { url, blockNumber: 0n }, fork_block_number: NaN,
    cacheMb: 16, cache_mb: Infinity,
    historyRetention: 0n, history_retention: -1,
  }), { chain_id: 31337, fork_url: url, fork_block_number: 0, cache_mb: 16, history_retention: 0 });
  assert.deepEqual(config({
    fork: { url, blockNumber: undefined }, fork_block_number: 42,
    cacheMb: undefined, cache_mb: 32,
    historyRetention: undefined, history_retention: Number.MAX_SAFE_INTEGER,
  }), {
    chain_id: 31337, fork_url: url, fork_block_number: 42,
    cache_mb: 32, history_retention: Number.MAX_SAFE_INTEGER,
  });
  assert.throws(() => config({ fork: { url }, fork_block_number: NaN }), RangeError);
  assert.throws(() => config({ cacheMb: NaN, cache_mb: 32 }), RangeError);
});

test("native optional fields preserve explicit null without relaxing camelCase checks", () => {
  const native = { fork_url: url, fork_block_number: null, cache_mb: null, history_retention: null };
  assert.deepEqual(config(native), { ...native, chain_id: 31337 });
  for (const options of [{ fork: { url, blockNumber: null } }, { cacheMb: null }, { historyRetention: null }]) {
    assert.throws(() => config(options), RangeError);
  }
});
