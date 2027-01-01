// A chain forked from a third node, UPSTREAM (a reference node on the same fork
// schedule). State roots of a forked chain are not comparable: neither client knows
// the whole state, and the reference also counts accounts it has only read. So the
// scenario replaces the state root and the hash of every local block by its number.
import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
const C = "0x5fbdb2315678afecb367f032d93f642f64180aa3", D = "0xe7f1725e7734ce288f8367e1bb143e90bb3f0512", U = "0x00000000000000000000000000000000000a11ce"
// PUSH0-free: returns balance(arg), extcodesize(arg), extcodehash(arg), sload(1), blockhash(number-1) and number.
const PROBE = "0x600035803160005280" + "3b602052" + "3f604052" + "600154606052" + "6001430340608052" + "4360a052" + "60c06000f3"
export default async function (_both, _all, { urls, report, post }) {
  const up = process.env.UPSTREAM; let id = 0
  const ask = async (url, method, params) => (await post(url, JSON.stringify({ jsonrpc: "2.0", id, method, params }))).text
  const seed = async (method, params) => { id++; const r = JSON.parse(await ask(up, method, params)); if (r.error) throw new Error(method + ": " + r.error.message); return r.result }
  const names = [new Map(), new Map()]
  const clean = (i, text) => text.replace(/"stateRoot":"0x[0-9a-f]{64}"/g, '"stateRoot":"-"').replace(/0x[0-9a-f]{64}(?![0-9a-f])/g, (x) => names[i].get(x) ?? x)
    // A BLOCKHASH word inside returned data.
    .replace(/"0x((?:[0-9a-f]{64}){2,})"/g, (_x, d) => '"0x' + d.replace(/.{64}/g, (w) => names[i].get("0x" + w) ?? w) + '"')
  const learn = (i, text) => { const r = JSON.parse(text).result; if (r?.hash && r.parentHash && r.number && r.transactions) names[i].set(r.hash, "block " + r.number) }
  const both = async (method, params) => {
    id++; const got = []
    for (const [i, u] of urls.entries()) { const t = await ask(u, method, params); learn(i, t); got.push(clean(i, t)) }
    report(method + " " + JSON.stringify(params), got[0], got[1])
    return JSON.parse(got[0]).result
  }
  /** Mining replies carry local hashes, so blocks are read before anything that names them. */
  const latest = async () => { const b = await both("eth_getBlockByNumber", ["latest", false]); return b }
  await seed("zevm_reset", []); await seed("evm_setNextBlockTimestamp", [h(4000000000)])
  await seed("eth_sendTransaction", [{ from: A[0], data: deployer(STORE), gas: "0x40000" }])
  await seed("eth_sendTransaction", [{ from: A[0], data: deployer(PROBE), gas: "0x40000" }])
  for (const [k, v] of [[1, 5], [2, 7], [9, 1]]) await seed("eth_sendTransaction", [{ from: A[0], to: C, data: setCall(k, v), gas: "0x20000" }])
  await seed("eth_sendTransaction", [{ from: A[1], to: U, value: "0x1234567" }]); await seed("anvil_setBalance", [X, "0x77"])
  await seed("anvil_setStorageAt", [D, "0x1", word(99)])
  const top = Number(await seed("eth_blockNumber", []))
  for (const [label, source] of [["latest", { url: up }], ["pinned", { forking: { jsonRpcUrl: up, blockNumber: top } }], ["hex", { url: up, blockNumber: h(top) }]]) {
    names.forEach((m) => m.clear())
    await both("zevm_reset", [source]); let t = 4000001000
    for (const m of ["eth_blockNumber", "eth_chainId", "eth_gasPrice", "eth_syncing", "eth_blobBaseFee", "zevm_metadata", "anvil_nodeInfo", "eth_accounts", "eth_config"]) await both(m, [])
    await both("eth_getBlockByNumber", ["latest", true]); await both("eth_getBlockByNumber", ["0x0", false]); await both("eth_getBlockByNumber", ["earliest", false]); await both("eth_getBlockByNumber", [h(top - 1), false]); await both("eth_getBlockReceipts", ["latest"])
    for (const a of [C, D, U, X, A[0], A[1], "0x000f3df6d732807ef1319fb7b8bb8522d0beac02", "0x00000000000000000000000000000000000fffff"]) {
      for (const m of ["eth_getBalance", "eth_getTransactionCount", "eth_getCode"]) await both(m, [a, "latest"])
      await both("eth_getStorageAt", [a, "0x1", "latest"]); await both("eth_getBalance", [a, h(top - 1)])
    }
    for (const a of [U, C, A[2], X, "0x0000000000000000000000000000000000000001"]) { await both("eth_call", [{ from: A[3], to: D, data: word(BigInt(a)) }, "latest"]); await both("eth_estimateGas", [{ from: A[3], to: D, data: word(BigInt(a)) }]) }
    await both("evm_setNextBlockTimestamp", [h(t += 10)]); await both("evm_mine", []); await latest()
    const act = async (tx) => { await both("evm_setNextBlockTimestamp", [h(t += 10)]); const x = await both("eth_sendTransaction", [tx]); await latest(); await both("eth_getTransactionReceipt", [x]); await both("eth_getTransactionByHash", [x]) }
    await act({ from: A[0], to: C, data: setCall(1, 6), gas: "0x20000" }); await act({ from: A[0], to: C, data: setCall(2, 0), gas: "0x20000" }); await act({ from: A[0], to: C, data: setCall(77, 1), gas: "0x20000" })
    await act({ from: A[2], to: U, value: "0x9" }); await act({ from: A[2], data: deployer(PROBE), gas: "0x40000" }); await act({ from: A[2], to: D, data: word(BigInt(U)), gas: "0x40000" })
    for (const k of ["0x1", "0x2", "0x9", "0x4d", "0x5"]) await both("eth_getStorageAt", [C, k, "latest"])
    await both("eth_getBalance", [U, "latest"]); await both("eth_getBalance", [U, h(top)]); await both("eth_getLogs", [{ address: C, fromBlock: h(top), toBlock: "latest" }])
    const snap = await both("evm_snapshot", [])
    await both("anvil_setStorageAt", [C, "0x2", word(3)]); await both("anvil_setBalance", [U, "0x5"]); await both("anvil_setCode", [U, STORE]); await both("anvil_setNonce", [X, "0x4"])
    await both("anvil_impersonateAccount", [U]); await act({ from: U, to: C, data: setCall(9, 0), gas: "0x20000", gasPrice: "0x0" })
    for (const m of ["eth_getBalance", "eth_getTransactionCount", "eth_getCode"]) { await both(m, [U, "latest"]); await both(m, [X, "latest"]) }
    await both("eth_call", [{ to: D, data: word(BigInt(U)) }, "latest", { [D]: { stateDiff: { [word(1)]: word(1234) } }, [U]: { balance: "0x1" } }]); await both("eth_call", [{ to: D, data: word(BigInt(U)) }, "latest", { [D]: { state: {} } }])
    await both("evm_revert", [snap])
    for (const a of [U, X, C]) for (const m of ["eth_getBalance", "eth_getTransactionCount", "eth_getCode"]) await both(m, [a, "latest"])
    for (const k of ["0x1", "0x2", "0x9"]) await both("eth_getStorageAt", [C, k, "latest"])
    await both("eth_createAccessList", [{ from: A[0], to: C, data: setCall(1, 8), gas: "0x20000" }, "latest"])
    await both("zevm_reset", []); await both("eth_blockNumber", []); await both("eth_getStorageAt", [C, "0x1", "latest"]); await both("zevm_metadata", [])
  }
  await both("zevm_setRpcUrl", [up + "x?key=1"]); await both("zevm_metadata", [])
  for (const p of [[], [1], ["ftp://a"], ["http://"], ["http://a b"], ["http://a", 1]]) await both("zevm_setRpcUrl", p)
  for (const p of [[1], [{}], [{ url: 1 }], [{ url: "ws://x" }], [{ url: up, x: 1 }], [{ url: up, blockNumber: 1 }], [{ url: up, blockNumber: "1" }], [{ forking: {} }], [{ forking: { jsonRpcUrl: up }, x: 1 }], [{ forking: { jsonRpcUrl: up, follow: 1 } }], [{ url: up, cacheDir: 1 }], [{ url: up }, 1]]) await both("zevm_reset", p)
  // An upstream node that does not answer.
  await both("zevm_reset", [{ url: "http://127.0.0.1:1/", blockNumber: "0x5" }]); await both("eth_blockNumber", []); await both("eth_getBalance", [U, "latest"]); await both("eth_getBalance", [A[0], "latest"]); await both("eth_getCode", [U, "latest"]); await both("eth_getStorageAt", [U, "0x0", "latest"]); await both("anvil_setBalance", [U, "0x5"]); await both("eth_getBalance", [U, "latest"])
  // The reference reports a revert here; the port says that the read failed.
  id++; report("eth_call without upstream", JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32603, message: "Internal error" } }), await ask(urls[1], "eth_call", [{ to: U }, "latest"]))
  await both("zevm_reset", [null]); await both("zevm_metadata", []); await both("zevm_setRpcUrl", [up]); await both("eth_blockNumber", [])
}
