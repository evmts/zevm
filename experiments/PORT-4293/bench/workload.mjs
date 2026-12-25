// Shared workload: a local chain with contracts, storage, balances, blocks,
// receipts and logs. Timestamps are pinned so every backend must agree.
import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { PortableNode, compileRuntime } from "../src/portable-node.mjs";

export const EPOCH = 1_900_000_000;
export const address = (n) => `0x${n.toString(16).padStart(40, "0")}`;
export const contract = address(0xc0de);
// Increments slot 0, logs the new value, returns it.
const counter = "0x5f546001018060005580602052602060206000a15f5260205ff3".replace("6000a1", "a0");
const word = (n) => `0x${n.toString(16).padStart(64, "0")}`;

export function client(node) {
  let id = 0;
  const call = (method, params = []) => {
    const { result, error } = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params })));
    if (error) throw new Error(`${method}: ${error.message}`);
    return result;
  };
  call.raw = (method, params = []) => node.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }));
  return call;
}

export function warm(call, { accounts, blocks }) {
  call("anvil_setCode", [contract, counter]);
  for (let i = 0; i < accounts; i++) {
    call("anvil_setBalance", [address(0x100000 + i), `0x${(i + 1).toString(16)}`]);
    call("anvil_setStorageAt", [address(0x100000 + i), "0x0", word(i + 7)]);
  }
  const [from] = call("eth_accounts");
  for (let i = 0; i < blocks; i++) send(call, from, EPOCH + i * 12);
  return from;
}

export function send(call, from, timestamp) {
  call("evm_setNextBlockTimestamp", [`0x${timestamp.toString(16)}`]);
  return call("eth_sendTransaction", [{ from, to: contract, gas: "0x186a0" }]);
}

/** One what-if: mutate, execute, read the outcome, undo. */
export function branch(call, from, n) {
  const snapshot = call("evm_snapshot");
  call("anvil_setStorageAt", [contract, "0x0", word(n * 1000)]);
  const receipt = call("eth_getTransactionReceipt", [call("eth_sendTransaction", [{ from, to: contract, gas: "0x186a0" }])]);
  const value = Number(BigInt(receipt.logs[0].data));
  if (call("evm_revert", [snapshot]) !== true) throw new Error("revert failed");
  return value;
}

export const percentile = (list, p) => [...list].sort((a, b) => a - b)[Math.min(list.length - 1, Math.floor(p * list.length))];
export const ms = (n) => Number(n.toFixed(2));

export function openNative(addon) {
  const native = createRequire(import.meta.url)(addon);
  const handle = native.nodeCreate('{"chain_id":31337}');
  return { rpc: (json) => native.nodeRpc(handle, json), close: () => native.nodeDestroy(handle) };
}
export async function openPortable(zevmDir) {
  const runtime = await compileRuntime(readFileSync(join(zevmDir, "src/zevm.wasm")));
  return { runtime, node: new PortableNode(runtime) };
}
