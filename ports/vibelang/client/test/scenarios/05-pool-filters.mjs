import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
export default async function (both, all) {
  let t = 10000
  const pin = () => both("evm_setNextBlockTimestamp", [h(t += 10)])
  await pin(); const r = await both("eth_sendTransaction", [{ from: A[0], data: deployer(STORE) }])
  const c = (await both("eth_getTransactionReceipt", [r])).contractAddress
  const fl = [], add = async (m, a) => fl.push(await both(m, a))
  await add("eth_newBlockFilter", []); await add("eth_newPendingTransactionFilter", []); await add("eth_newFilter", [{}]); await add("eth_newFilter", [{ address: c, fromBlock: "0x0" }]); await add("eth_newFilter", [{ topics: [null, [word(1), word(2)]], fromBlock: "0x0", toBlock: "0x4" }]); await add("eth_newFilter", [{ topics: [word(A[2])], fromBlock: "latest" }])
  const poll = async () => { for (const f of fl) await both("eth_getFilterChanges", [f]); for (const f of fl) await both("eth_getFilterLogs", [f]) }
  await poll()
  for (let i = 0; i < 4; i++) { await pin(); await both("eth_sendTransaction", [{ from: A[1 + (i % 2)], to: c, data: setCall(i, i * i + 1) }]); if (i % 2) await poll() }
  await poll(); await poll()
  // Pool with mining off.
  const pool = () => all(["txpool_status", []], ["txpool_content", []], ["txpool_inspect", []], ["txpool_contentFrom", [A[1]]], ["txpool_contentFrom", [X]])
  await both("evm_setAutomine", [false]); await both("eth_mining", [])
  const sent = []
  for (const tx of [{ from: A[0], to: A[1], value: "0x1" }, { from: A[0], to: A[1], value: "0x2" }, { from: A[1], to: c, data: setCall(1, 5), gas: "0x186a0", gasPrice: "0xb2d05e00" }, { from: A[2], to: A[0], nonce: "0x5" }, { from: A[2], to: A[0] }, { from: A[0], to: A[1], value: "0x3", nonce: "0x1" }, { from: A[0], to: A[1], value: "0x3", nonce: "0x1", gasPrice: "0x83215600" }, { from: A[0], to: A[1], value: "0x3", nonce: "0x1", gasPrice: "0x83215601" }, { from: A[0], to: null, data: "0x00", gas: "0x186a0" }, { from: A[3], to: A[1], nonce: "0x40" }, { from: A[3], to: A[1], nonce: "0x41" }]) { sent.push(await both("eth_sendTransaction", [tx])); await pool() }
  await all(["eth_getTransactionByHash", [sent[0]]], ["eth_getTransactionReceipt", [sent[0]]], ["eth_getTransactionCount", [A[0], "pending"]], ["eth_getTransactionCount", [A[0], "latest"]])
  await poll()
  await pin(); await both("evm_mine", []); await pool(); await poll(); await both("eth_getBlockByNumber", ["latest", true]); await both("eth_getBlockReceipts", ["latest"])
  const s = await both("evm_snapshot", [])
  for (let i = 0; i < 3; i++) sent.push(await both("eth_sendTransaction", [{ from: A[3], to: A[i], value: "0x7", gasPrice: h(3e9 + i * 1e9) }]))
  await all(["anvil_dropTransaction", [sent.at(-2)]], ["anvil_dropTransaction", [sent.at(-2)]], ["anvil_removePoolTransactions", [[sent.at(-1), sent[0]]]]); await pool()
  await both("evm_revert", [s]); await pool()
  await both("anvil_dropAllTransactions", []); await pool()
  await both("evm_setAutomine", [true]); await both("eth_mining", []); await both("evm_setIntervalMining", ["0x0"]); await both("anvil_getAutomine", []); await both("evm_setAutomine", [true])
  // Log queries.
  for (const q of [{}, { fromBlock: "0x0" }, { fromBlock: "0x0", toBlock: "latest" }, { fromBlock: "0x0", toBlock: "0xff" }, { fromBlock: "0x5", toBlock: "0x1" }, { fromBlock: "0x0", address: c }, { fromBlock: "0x0", address: [c, A[0]] }, { fromBlock: "0x0", address: [] }, { fromBlock: "0x0", address: A[0] }, { fromBlock: "0x0", topics: [] }, { fromBlock: "0x0", topics: [null] }, { fromBlock: "0x0", topics: [[]] }, { fromBlock: "0x0", topics: [word(A[1])] }, { fromBlock: "0x0", topics: [null, word(1)] }, { fromBlock: "0x0", topics: [null, null, null] }, { fromBlock: "0x0", topics: [null, null, null, null, null] }, { fromBlock: "0x0", topics: ["0x1"] }, { bogus: 1 }, { blockHash: word(1) }, { blockHash: (await both("eth_getBlockByNumber", ["0x2", false])).hash }, { blockHash: (await both("eth_getBlockByNumber", ["0x3", false])).hash, topics: [word(A[1])] }, { blockHash: word(1), fromBlock: "0x0" }, { fromBlock: "safe" }, { fromBlock: "earliest", toBlock: "pending" }, { fromBlock: null }, { address: null }, { topics: null }, null]) await all(["eth_getLogs", [q]])
  const bh = await both("eth_newFilter", [{ blockHash: (await both("eth_getBlockByNumber", ["0x2", false])).hash }])
  await all(["eth_getFilterChanges", [bh]], ["eth_getFilterChanges", [bh]], ["eth_getFilterLogs", [bh]], ["eth_newFilter", []], ["eth_newFilter", [{ bogus: 1 }]], ["eth_getFilterChanges", ["0x99"]], ["eth_getFilterLogs", ["0x99"]], ["eth_getFilterChanges", ["x"]], ["eth_uninstallFilter", [fl[0]]], ["eth_uninstallFilter", [fl[0]]], ["eth_getFilterChanges", [fl[0]]])
  for (let i = 0; i < 252; i++) await both("eth_newBlockFilter", [])
  await all(["eth_newBlockFilter", []], ["eth_newFilter", [{}]], ["eth_newPendingTransactionFilter", []])
}
