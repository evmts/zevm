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

// 4691a117. Exercise both spellings together. Compute the expected wire value
// in integer space, before Number conversion or JSON can discard information.
test("seeded numeric alias pairs preserve the winning value or reject before JSON", () => {
  let seed = 0x4691a117;
  function next() {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  }
  const max = 9007199254740991n;
  const values = [undefined, null, NaN, Infinity, -Infinity, -0, "16", false, 16.25];
  for (const edge of [0n, 16n, 4294967295n, max]) {
    for (let offset = -1n; offset <= 1n; offset++) values.push(edge + offset, Number(edge + offset));
  }
  for (let i = 0; i < 64; i++) {
    const n = (BigInt(next()) << 22n) + BigInt(next() >>> 10);
    values.push(n, next(), Number(n), -Number(n));
  }
  for (const [key, camel] of [
    ["cache_mb", v => ({ cacheMb: v })],
    ["history_retention", v => ({ historyRetention: v })],
    ["fork_block_number", v => ({ fork: { url, blockNumber: v } })],
  ]) {
    for (const raw of values) {
      for (const override of [undefined, raw, values[next() % values.length], 16]) {
        const options = { [key]: raw, ...camel(override) };
        const value = override === undefined ? raw : override;
        if (override === undefined && raw == null) {
          const wire = config(options);
          assert.equal(Object.hasOwn(wire, key), raw === null);
          assert.equal(wire[key], raw);
          continue;
        }
        const cache = key === "cache_mb";
        const integer = Number.isInteger(value) || (!cache && typeof value === "bigint");
        if (!integer || BigInt(value) < (cache ? 16n : 0n) || BigInt(value) > (cache ? 4294967295n : max)) {
          assert.throws(() => config(options), RangeError, key + " = " + String(value));
        } else {
          assert.equal(config(options)[key], Number(value) || 0, key);
        }
      }
    }
  }
});
