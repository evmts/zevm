import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
export default async function (both, all) {
  await both("evm_setNextBlockTimestamp", [h(5000)])
  const r = await both("eth_sendTransaction", [{ from: A[0], data: deployer(STORE) }])
  const c = (await both("eth_getTransactionReceipt", [r])).contractAddress
  const put = async (code) => { const a = "0x" + (0xc0de00 + ++k).toString(16).padStart(40, "0"); await both("anvil_setCode", [a, code]); return a }
  let k = 0
  // revert with data, invalid, loop forever, environment dump, balance and sload reads, call to other, create inside, blockhash
  const revert = await put("0x6308c379a060e01b600052600460fdfd")
  const revertWord = await put("0x602a60005260206000fd")
  const invalid = await put("0xfe")
  const loop = await put("0x5b600056")
  const ops = [0x30, 0x32, 0x33, 0x34, 0x3a, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x4a, 0x36]
  const env = await put("0x" + ops.map((o, i) => o.toString(16) + "60" + (i * 32 < 256 ? (i * 32).toString(16).padStart(2, "0") + "52" : "")).slice(0, 8).join("") + "6101006000f3")
  const env2 = await put("0x" + ops.slice(8).map((o, i) => o.toString(16) + "60" + (i * 32).toString(16).padStart(2, "0") + "52").join("") + "60e06000f3")
  const toucher = await put("0x73" + c.slice(2) + "315073" + A[3].slice(2) + "3b5060015460005260005460205260406000f3")
  const caller = await put("0x6005600052600660205260006000604060006000" + "73" + c.slice(2) + "5af160005260206000f3")
  const creator = await put("0x600060006000f060005260206000f3")
  const targets = [c, revert, revertWord, invalid, loop, env, env2, toucher, caller, creator, A[1], X, "0x0000000000000000000000000000000000000002", "0x0000000000000000000000000000000000000001"]
  for (const to of targets) for (const extra of [{}, { from: A[0] }, { from: A[0], value: "0x5" }, { gas: "0x186a0" }, { gas: "0x5208" }, { gasPrice: "0x77359400", from: A[0] }, { maxFeePerGas: "0x77359400", maxPriorityFeePerGas: "0x1", from: A[0] }, { data: setCall(9, 9), gas: "0x30d40" }, { accessList: [{ address: c, storageKeys: [word(1), word(9)] }], data: setCall(9, 9), gas: "0x30d40" }])
    await all(["eth_call", [{ to, ...extra }, "latest"]], ["eth_estimateGas", [{ to, ...extra }]], ["eth_createAccessList", [{ to, ...extra }, "latest"]])
  for (const tx of [{ data: deployer(STORE) }, { from: A[0], data: deployer(STORE) }, { data: "0x" }, { data: "0xfe" }, { data: "0x60006000fd" }, { from: A[0], data: deployer(STORE), gas: "0x5208" }, { to: c, gas: "0x1c9c381" }, { to: c, gas: "0x1c9c380" }, { from: X, to: A[0], value: "0x1" }, { from: A[0], to: c, nonce: "0x5" }, { from: A[0], to: c, nonce: "0x1" }, { to: c, bogus: 1 }, { to: c, type: "0x1", chainId: "0x1" }, { to: c, type: "0x100" }, { to: c, chainId: "0x7a69" }, { to: c, gasPrice: "0x1", maxFeePerGas: "0x1" }, { to: c, maxFeePerBlobGas: "0x1", blobVersionedHashes: ["0x01" + "00".repeat(31)] }, { to: c, data: "0x1" }, { to: c, data: "0x12", input: "0x12" }, { to: c, data: "0x12", input: "0x13" }, { to: "0x1" }, { from: null, to: c }, { to: c, authorizationList: [] }, {}, null, 5])
    await all(["eth_call", [tx, "latest"]], ["eth_estimateGas", [tx]], ["eth_estimateGas", [tx, "latest"]], ["eth_createAccessList", [tx, "latest"]])
  for (const o of [{}, { [X]: { balance: "0xffff" } }, { [X]: { code: "0x602a60005260206000f3" } }, { [c]: { state: { [word(1)]: word(7) } } }, { [c]: { stateDiff: { [word(1)]: word(7) } } }, { [c]: { storage: { [word(1)]: word(7) } } }, { [c]: { state: {}, stateDiff: {} } }, { [c]: { nonce: "0x5" } }, { [c]: { bogus: 1 } }, { "0x1": {} }, { [c]: null }, { [c]: { balance: 1 } }, null, []])
    await all(["eth_call", [{ from: X, to: X, value: "0x10" }, "latest", o]], ["eth_call", [{ to: c, data: setCall(1, 3) }, "latest", o]], ["eth_estimateGas", [{ to: c, data: setCall(1, 3) }, "latest", o]])
  await all(["eth_call", []], ["eth_call", [{ to: c }]], ["eth_call", [{ to: c }, "latest", {}, {}, 1]], ["eth_estimateGas", []], ["eth_createAccessList", [{ to: c }]], ["eth_createAccessList", [{ to: c }, "latest", {}]], ["eth_blockNumber", []], ["zevm_dumpState", []])
  for (const v of [0, 1, 1000000]) await all(["eth_estimateGas", [{ from: A[0], to: A[1], value: h(v) }]], ["eth_estimateGas", [{ from: A[0], to: c, data: setCall(v + 20, v) }]])
}
