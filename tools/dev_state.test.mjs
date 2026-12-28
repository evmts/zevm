import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";
import { exportDevState, openDevState } from "../npm/zevm/src/dev-state.js";

const address = "0x" + "ab".repeat(20);
const other = "0x" + "cd".repeat(20);
const word = n => "0x" + n.toString(16).padStart(64, "0");
const slots = [[word(0), word(7)], [word(1n << 255n), word(99)]];
const info = {
  chainId: "0x7a69", hardFork: "cancun",
  postQuantum: { enableEip8141: false, enablePqPrecompiles: false },
  fork: { enabled: false }, mining: { type: "auto" },
};

// accountStorageValue iterates a native hash map. A fresh node can return
// the same slots in a different order after loading the dump.
function node(entries = [], extra) {
  const account = { balance: "0x2a", nonce: "0x1", code: "0x", storage: Object.fromEntries(entries) };
  let state = { version: 1, accounts: { [address]: account } };
  if (extra) state.accounts[other] = { ...account, storage: Object.fromEntries(extra) };
  return {
    rpc(request) {
      const { method, params, id } = JSON.parse(request);
      let result;
      switch (method) {
        case "zevm_nodeInfo": result = info; break;
        case "txpool_status": result = { pending: "0x0", queued: "0x0" }; break;
        case "zevm_dumpState": result = "0x" + Buffer.from(JSON.stringify(state)).toString("hex"); break;
        case "zevm_loadState": {
          state = JSON.parse(Buffer.from(params[0].slice(2), "hex").toString());
          for (const loaded of Object.values(state.accounts)) {
            loaded.storage = Object.fromEntries(Object.entries(loaded.storage).reverse());
          }
          result = true;
          break;
        }
        default: assert.fail(method);
      }
      return JSON.stringify({ jsonrpc: "2.0", id, result });
    },
    close() {},
  };
}

const save = source => exportDevState(source, "0.3.0", 1);
const open = text => openDevState(text, "0.3.0", 1, () => node());

test("equivalent native storage orders produce identical fixture bytes across a restore", () => {
  const saved = save(node(slots));
  assert.deepEqual(Object.entries(JSON.parse(saved).payload.state.accounts[address].storage), slots);
  assert.equal(save(open(saved)), saved);
  assert.equal(save(node(slots.toReversed())), saved);
});

test("v1 fixtures with unsorted slots retain their original checksum check", () => {
  const saved = save(node(slots));
  const { payload } = JSON.parse(saved);
  payload.state.accounts[address].storage = Object.fromEntries(slots.toReversed());
  const checksum = createHash("sha256").update(JSON.stringify(payload)).digest("hex");
  const legacy = JSON.stringify({ payload, checksum });
  assert.notEqual(legacy, saved);
  assert.equal(save(open(legacy)), saved);
  assert.throws(() => open(legacy.replace(word(99), word(98))), /Corrupt ZEVM dev state/);
});

// 4691a117: native storage maps can enumerate independently on every dump.
test("each account keeps its own values and canonical slot order after restore", () => {
  let seed = 0x4691a117;
  function shuffle(entries) {
    const copy = entries.slice();
    for (let i = copy.length - 1; i > 0; i--) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      const j = seed % (i + 1);
      [copy[i], copy[j]] = [copy[j], copy[i]];
    }
    return copy;
  }
  // Adjacent keys above 2^53 must not be compared as JS numbers.
  const keys = [0n, 15n, 16n, 1n << 53n, (1n << 53n) + 1n, 1n << 255n, (1n << 256n) - 1n];
  const second = keys.map((key, i) => [word(key), word(i + 101)]);
  for (const size of [0, 1, keys.length]) {
    const first = keys.slice(0, size).map((key, i) => [word(key), word(i + 1)]);
    const canonical = save(node(first, second));
    const { accounts } = JSON.parse(canonical).payload.state;
    assert.deepEqual(Object.entries(accounts[address].storage), first);
    assert.deepEqual(Object.entries(accounts[other].storage), second);
    for (let i = 0; i < 64; i++) {
      const saved = save(node(shuffle(first), shuffle(second)));
      assert.equal(saved, canonical);
      assert.equal(save(open(saved)), canonical);
    }
  }
});
