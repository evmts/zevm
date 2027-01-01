// The identical input every engine receives: an ordinary local contract workflow plus
// malformed and failing requests. Prints one JSON-RPC request per line.
import { pathToFileURL } from "node:url";

const A = "0x0000000000000000000000000000000000000123";
const FROM = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"; // first public Anvil dev account
const word = (n) => n.toString(16).padStart(64, "0");
// Runtime: slot0++ ; return slot0
const runtime = "6000546001018060005560005260206000f3";
const deploy = "0x" + `60${(runtime.length / 2).toString(16)}600c60003960${(runtime.length / 2).toString(16)}6000f3` + runtime;
// Runtime: hash memory[0..32] `calldata` times and return the digest
export const HASH_LOOP = "0x6000355b80156018576020600020600052600190036003565b60206000f3";

export function workload() {
  const calls = [
    ["eth_chainId"], ["eth_accounts"], ["evm_setNextBlockTimestamp", ["0x7fffffff"]],
    ["eth_getBalance", [FROM, "latest"]],
    ["eth_sendTransaction", [{ from: FROM, data: deploy }]],
    ["eth_getBlockByNumber", ["0x1", false]],
    ["anvil_setCode", [A, "0x" + runtime]],
    ["eth_sendTransaction", [{ from: FROM, to: A }]],
    ["eth_getStorageAt", [A, "0x0", "latest"]],
    ["eth_call", [{ to: A }, "latest"]],
    ["eth_estimateGas", [{ from: FROM, to: A }]],
    ["debug_traceCall", [{ to: A }, "latest"]],
    ["evm_snapshot"], ["anvil_setBalance", [A, "0x2a"]], ["eth_getBalance", [A, "latest"]],
    ["evm_revert", ["0x1"]], ["eth_getBalance", [A, "latest"]],
    ["anvil_setCode", [A, HASH_LOOP]],
    ["eth_call", [{ to: A, data: "0x" + word(200) }, "latest"]],
    // precompiles: ecrecover (invalid), sha256, ripemd160, identity, modexp, bn254 add, blake2f (bad length)
    ...["02", "03", "04"].map((p) => ["eth_call", [{ to: "0x" + p.padStart(40, "0"), data: "0x" + "ab".repeat(200) }, "latest"]]),
    ["eth_call", [{ to: "0x" + "1".padStart(40, "0"), data: "0x" + "00".repeat(128) }, "latest"]],
    ["eth_call", [{ to: "0x" + "5".padStart(40, "0"), data: "0x" + word(1) + word(2) + word(32) + "03" + "fffd" + "ff".repeat(32) }, "latest"]],
    ["eth_call", [{ to: "0x" + "6".padStart(40, "0"), data: "0x" + [1, 2, 1, 2].map(word).join("") }, "latest"]],
    ["eth_call", [{ to: "0x" + "9".padStart(40, "0"), data: "0x00" }, "latest"]],
    // adverse
    ["anvil_setCode", [A, "0x5b600056"]], ["eth_call", [{ to: A, gas: "0x5300" }, "latest"]],
    ["anvil_setCode", [A, "0xfe"]], ["eth_call", [{ to: A }, "latest"]],
    ["anvil_setStorageAt", [A, "0x0", "-0x1"]], ["missing_method"], ["eth_getBalance", ["0x12", "latest"]],
  ];
  const lines = calls.map(([method, params = []], id) => JSON.stringify({ jsonrpc: "2.0", id, method, params }));
  return [...lines, "{", "[]", '{"jsonrpc":"2.0","method":"anvil_setBalance","params":["' + A + '","0x3"]}'];
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) console.log(workload().join("\n"));
