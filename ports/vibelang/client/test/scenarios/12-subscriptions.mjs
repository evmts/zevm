// eth_subscribe over WebSocket: every message of two connections to each node.
import { A, h, word, STORE, deployer, setCall } from "./common.js"
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms))
export default async function (both, all, { urls, report }) {
  const connect = (url) => new Promise((ok, bad) => { const w = new WebSocket(url.replace("http", "ws")), got = []; w.onmessage = (m) => got.push(m.data); w.onclose = (e) => got.push("closed " + e.code); w.onopen = () => ok({ got, send: (t) => w.send(t), close: (c) => w.close(c) }); w.onerror = () => bad(new Error("no WebSocket at " + url)) })
  // Forks without EIP-155 first: the reference signs with a chain id there.
  for (let i = 0; i < 9; i++) await both("evm_mine", [])
  const pair = async () => Promise.all(urls.map(connect)), one = await pair(), two = await pair()
  /** Waits until neither node has sent anything for a while, then compares. */
  const settle = async (label) => {
    for (const [name, p] of [["one", one], ["two", two]]) {
      for (let n = -1; n !== p[0].got.length + p[1].got.length;) { n = p[0].got.length + p[1].got.length; await sleep(60) }
      report(label + " " + name, p[0].got.splice(0).join("\n"), p[1].got.splice(0).join("\n"))
    }
  }
  let id = 0
  const say = async (p, method, params) => { const t = JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }); p.forEach((w) => w.send(t)); await settle(t.slice(0, 200)) }
  const c = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
  await both("eth_subscribe", ["newHeads"]); await both("eth_unsubscribe", ["0x1"])
  await say(one, "eth_blockNumber", []); await say(one, "eth_unsubscribe", ["0x1"])
  for (const p of [["newHeads"], ["logs"], ["logs", { address: c }], ["logs", { topics: [word(1)] }], ["logs", { topics: [null, [word(1), word(2)]] }], ["newPendingTransactions"], ["newPendingTransactions", true], ["newPendingTransactions", null]]) await say(one, "eth_subscribe", p)
  await say(two, "eth_subscribe", ["newHeads"]); await say(two, "eth_subscribe", ["logs", { address: [c, A[1]] }])
  for (const p of [[], ["x"], ["newHeads", null], ["newHeads", {}], ["logs", 1], ["logs", { fromBlock: "0x0" }], ["logs", { address: "0x1" }], ["logs", { topics: [null, null, null, null, null] }], ["logs", { address: null, topics: null }], ["newPendingTransactions", "x"], ["syncing"], [1], ["logs", {}, 1], {}]) await say(two, "eth_subscribe", p)
  await both("zevm_setTime", ["0x1"])
  const g = await both("eth_getBlockByNumber", ["latest", false]); let t = Number(g.timestamp)
  const act = async (method, params) => { await both("evm_setNextBlockTimestamp", [h(t += 10)]); await both(method, params); await settle(method) }
  await act("eth_sendTransaction", [{ from: A[0], data: deployer(STORE), gas: "0x40000" }])
  for (const [k, v] of [[1, 5], [2, 7], [3, 9]]) await act("eth_sendTransaction", [{ from: A[0], to: c, data: setCall(k, v), gas: "0x20000" }])
  await act("eth_sendTransaction", [{ from: A[1], to: A[2], value: "0x5" }]); await act("evm_mine", [])
  await say(one, "eth_unsubscribe", ["0x2"]); await say(one, "eth_unsubscribe", ["0x2"]); await say(one, "eth_unsubscribe", ["0x9"]); await say(two, "eth_unsubscribe", [1]); await say(two, "eth_unsubscribe", ["0x01"])
  await both("evm_setAutomine", [false])
  for (let i = 0; i < 6; i++) await act("eth_sendTransaction", [{ from: A[0], to: c, data: setCall(i, i + 1), gas: "0x20000" }])
  await act("evm_mine", []); await act("zevm_mine", ["0x5", "0x3"])
  // A transaction sent on the socket itself: its reply and the notices share one connection.
  await both("evm_setAutomine", [true]); await both("evm_setNextBlockTimestamp", [h(t += 40)])
  await say(one, "eth_sendTransaction", [{ from: A[2], to: c, data: setCall(1, 77), gas: "0x20000" }])
  const s = await both("evm_snapshot", []); await act("eth_sendTransaction", [{ from: A[0], to: c, data: setCall(8, 8), gas: "0x20000" }]); await act("evm_revert", [s]); await act("evm_mine", [])
  for (const text of ["{", "[]", '[{"jsonrpc":"2.0","id":1,"method":"eth_chainId"},{"jsonrpc":"2.0","id":2,"method":"eth_subscribe","params":["newHeads"]}]', '{"jsonrpc":"2.0","method":"eth_chainId"}', '{"jsonrpc":"2.0","id":3,"method":"engine_exchangeCapabilities","params":[[]]}']) { two.forEach((w) => w.send(text)); await settle(text) }
  for (let i = 0; i < 62; i++) one.forEach((w) => w.send(JSON.stringify({ jsonrpc: "2.0", id: 1000 + i, method: "eth_subscribe", params: ["newHeads"] })))
  await settle("subscription limit"); await act("evm_mine", [])
  await both("zevm_reset", []); await settle("reset"); await both("evm_setNextBlockTimestamp", [h(Number(g.timestamp) + 500)]); await both("evm_mine", []); await settle("after reset")
  two.forEach((w) => w.send(new Uint8Array([1, 2]))); await settle("binary message")
  one.forEach((w) => w.close(1000)); await settle("close")
}
