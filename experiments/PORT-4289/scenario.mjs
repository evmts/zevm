// The developer task: prepare one chain, then run many isolated test cases that
// each start from exactly that chain. Works on any `rpc(string) => string`.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";

// Minimal balance ledger, written for this experiment. Calldata is two words,
// (to, amount). Balances are stored at the slot equal to the holder's address.
// It emits LOG1(amount) with the sender as topic and reverts when short.
const LEDGER = "60203533548181106027570333556020356000355401600035556020356000523360206000a1005b60006000fd";
const DEPLOY = `0x602d600c600039602d6000f3${LEDGER}`;
const START = 1_900_000_000;
const SUPPLY = 10n ** 24n;

const word = (value) => BigInt(value).toString(16).padStart(64, "0");
const hex = (value) => `0x${BigInt(value).toString(16)}`;
export const holder = (index) => `0x${(0x100000 + index).toString(16).padStart(40, "0")}`;

export function client(send) {
  const raw = (method, params = []) => JSON.parse(send(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
  const call = (method, params) => {
    const reply = raw(method, params);
    if (reply.error) throw new Error(`${method}: ${reply.error.message}`);
    return reply.result;
  };
  return { raw, call };
}

/** Deploys the ledger and mines `transfers` funded transfers, one per block. */
export function prepare(send, transfers) {
  const { call } = client(send);
  const [from] = call("eth_accounts");
  call("evm_setNextBlockTimestamp", [hex(START)]);
  const deployed = call("eth_getTransactionReceipt", [call("eth_sendTransaction", [{ from, data: DEPLOY }])]);
  assert.equal(deployed.status, "0x1");
  const ledger = deployed.contractAddress;
  call("anvil_setStorageAt", [ledger, `0x${word(from)}`, `0x${word(SUPPLY)}`]);
  let last;
  for (let i = 0; i < transfers; i += 1) {
    call("evm_setNextBlockTimestamp", [hex(START + i + 1)]);
    last = call("eth_sendTransaction", [{ from, to: ledger, gas: "0x186a0", data: `0x${word(holder(i))}${word(1000 + i)}` }]);
  }
  return { from, ledger, transfers, last };
}

/**
 * One isolated case. It proves the prepared history is present, mutates state,
 * checks both the success and the revert path, and returns a digest of every
 * observable result. Contaminated or incomplete state changes the digest.
 */
export function runCase(send, chain, index) {
  const { call, raw } = client(send);
  const { from, ledger, transfers, last } = chain;
  const who = holder(index % transfers);
  const slot = `0x${word(who)}`;
  const before = BigInt(call("eth_getStorageAt", [ledger, slot, "latest"]));
  assert.equal(before, 1000n + BigInt(index % transfers), "case started from contaminated state");
  assert.equal(call("eth_getTransactionReceipt", [last])?.status, "0x1", "prepared history is missing");
  call("evm_setNextBlockTimestamp", [hex(START + transfers + 10)]);
  const tx = call("eth_sendTransaction", [{ from, to: ledger, gas: "0x186a0", data: `0x${word(who)}${word(index + 1)}` }]);
  const receipt = call("eth_getTransactionReceipt", [tx]);
  assert.equal(receipt.status, "0x1");
  assert.equal(BigInt(call("eth_getStorageAt", [ledger, slot, "latest"])), before + BigInt(index + 1));
  const short = raw("eth_call", [{ from: who, to: ledger, data: `0x${word(from)}${word(SUPPLY)}` }, "latest"]);
  assert.ok(short.error, "transfer above the balance must revert");
  const block = call("eth_getBlockByNumber", ["latest", true]);
  const logs = call("eth_getLogs", [{ address: ledger, fromBlock: "0x0", toBlock: "latest" }]);
  assert.equal(logs.length, transfers + 1);
  return createHash("sha256").update(JSON.stringify([receipt, block, logs, short.error])).digest("hex");
}
