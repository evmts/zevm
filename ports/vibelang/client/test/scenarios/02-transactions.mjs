import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
export default async function (both, all) {
  let t = 1000000
  const views = async (hash) => {
    await all(["eth_getTransactionByHash", [hash]], ["eth_getTransactionReceipt", [hash]], ["debug_getRawTransaction", [hash]], ["eth_getBlockByNumber", ["latest", true]], ["eth_getBlockByNumber", ["latest", false]], ["eth_getBlockReceipts", ["latest"]], ["debug_getRawBlock", ["latest"]], ["debug_getRawHeader", ["latest"]], ["debug_getRawReceipts", ["latest"]], ["eth_getTransactionByBlockNumberAndIndex", ["latest", "0x0"]], ["eth_getTransactionByBlockNumberAndIndex", ["latest", "0x1"]], ["eth_feeHistory", ["0x4", "latest", [0, 25.5, 100]]], ["eth_gasPrice", []], ["eth_blobBaseFee", []])
  }
  const send = async (tx) => { await both("evm_setNextBlockTimestamp", [h(++t)]); const r = await both("eth_sendTransaction", [tx]); if (r) await views(r); return r }
  await send({ from: A[0], to: A[1], value: "0xde0b6b3a7640000" })
  await send({ from: A[1], to: X, value: "0x1", gas: "0x5208", gasPrice: "0x77359400" })
  await send({ from: A[0], data: deployer(STORE) })
  const c = (await both("eth_getTransactionReceipt", [(await both("eth_getBlockByNumber", ["latest", false])).transactions[0]])).contractAddress
  await both("eth_getCode", [c, "latest"])
  await send({ from: A[2], to: c, data: setCall(1, 42) })
  await send({ from: A[2], to: c, input: setCall(2, 7), gas: "0x186a0" })
  await send({ from: A[2], to: c, data: setCall(1, 0) })
  for (let b = 0; b <= 7; b++) await all(["eth_getStorageAt", [c, "0x1", h(b)]], ["eth_getBalance", [A[0], h(b)]], ["eth_getTransactionCount", [A[2], h(b)]], ["eth_getProof", [c, ["0x1", "0x2", word(3)], h(b)]], ["eth_getProof", [A[3], [], h(b)]], ["eth_call", [{ to: c, data: setCall(5, 5) }, h(b)]])
  const latest = await both("eth_getBlockByNumber", ["latest", false])
  await all(["eth_getBlockByHash", [latest.hash, true]], ["eth_getBlockByHash", [latest.parentHash, false]], ["eth_getBlockTransactionCountByHash", [latest.hash]], ["eth_getTransactionByBlockHashAndIndex", [latest.hash, "0x0"]], ["eth_getUncleCountByBlockHash", [latest.hash]], ["eth_getBlockReceipts", [latest.hash]], ["eth_getBalance", [A[0], latest.hash]], ["eth_getBalance", [A[0], { blockHash: latest.hash }]], ["eth_getBalance", [A[0], { blockHash: latest.hash, requireCanonical: true }]], ["eth_getBalance", [A[0], { blockNumber: "0x1" }]], ["eth_getBalance", [A[0], { blockNumber: "0x1", blockHash: latest.hash }]], ["eth_getBalance", [A[0], {}]], ["eth_getStorageValues", [{ [c]: [word(1), word(2)] }, "latest"]])
  // Rejections.
  for (const tx of [{ from: X, to: A[0] }, { from: A[0], to: A[1], nonce: "0x0" }, { from: A[0], to: A[1], value: "0xffffffffffffffffffffffffffff" }, { from: A[0], to: A[1], gas: "0x5207" }, { from: A[0], to: A[1], gasPrice: "0x1" }, { from: A[0], to: A[1], gas: "0x2000000" }, { from: A[0], to: A[1], type: "0x2" }, { from: A[0], bogus: 1 }, { to: A[0] }, { from: A[0], to: A[1], data: "0x1" }, { from: A[0], to: A[1], data: "0x11", input: "0x22" }, { from: A[0], data: "0x" + "00".repeat(49153) }, { from: A[0], data: "0xfe" }, { from: A[0], to: null, data: "0x" }, { from: A[0], to: A[1], nonce: "0xffffffffffffffff" }]) await both("eth_sendTransaction", [tx])
  // The two rejected-looking sends above that pass are mined with a clock timestamp on both nodes; pin it again.
  await both("evm_setNextBlockTimestamp", [h(4000000000)]); await both("evm_mine", [])
  await all(["eth_signTransaction", [{ from: A[0], to: A[1], value: "0x1", gas: "0x5208", nonce: "0x9", gasPrice: "0x77359400" }]], ["eth_signTransaction", [{ from: A[0], to: A[1], nonce: "0x3" }]], ["eth_signTransaction", [{ from: X, to: A[1] }]], ["eth_sign", [A[0], "0xdeadbeef"]], ["eth_sign", [A[0], "0x"]], ["eth_sign", [X, "0x"]], ["eth_sendTransaction", []], ["eth_sendTransaction", [1]])
}
