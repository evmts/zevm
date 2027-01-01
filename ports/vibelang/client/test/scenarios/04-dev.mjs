import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
const p = (name) => ["zevm_" + name, "anvil_" + name]
export default async function (both, all) {
  const look = () => all(["zevm_getAccount", [X]], ["eth_getBalance", [X, "latest"]], ["eth_getProof", [X, ["0x1"], "latest"]], ["eth_getBlockByNumber", ["latest", false]])
  for (const [name, good, bads] of [["setBalance", [X, "0x123456789"], [[X], [X, 5], [X, "0x01"], ["0x", "0x1"], [X, "0x1" + "0".repeat(64)]]], ["addBalance", [X, "0x10"], [[X, "0x" + "f".repeat(64)]]], ["setNonce", [X, "0x7"], [[X, "0x10000000000000000"]]], ["setCode", [X, STORE], [[X, "0x1"], [X, null]]], ["setStorageAt", [X, "0x1", word(99)], [[X, "0x1"], [X, "0x1", 7]]], ["setStorageAt", [X, word(2), "0x8"], []], ["deal", [X, "0x99"], []], ["dealErc20", [X, A[0], "0x64"], [[X, A[0]]]], ["setErc20Allowance", [X, A[0], A[1], "0x65"], [[X, A[0], A[1]]]]])
    for (const m of p(name)) { await both(m, good); await look(); for (const b of bads) await both(m, b) }
  await both("zevm_dumpState", [])
  await both("evm_setNextBlockTimestamp", [h(2000)]); await both("evm_mine", []); await look()
  await all(["eth_getProof", [X, ["0x1", "0x2"], "0x0"]], ["eth_getBalance", [X, "0x0"]], ["anvil_setBalance", [X, "0x5"]], ["eth_getBalance", [X, "latest"]], ["eth_getBalance", [X, "0x1"]])
  // Mining and time.
  for (const [m, a] of [["evm_mine", ["0x2"]], ["evm_mine", ["0x3", "0xa"]], ["anvil_mine", ["0x0"]], ["hardhat_mine", ["0x2711"]], ["evm_mine", [1]], ["evm_mine", ["0x1", "0x1", "0x1"]], ["zevm_mineDetailed", ["0x3", "0x64"]], ["zevm_mineDetailed", ["0x2"]], ["evm_setNextBlockTimestamp", [1]], ["evm_setNextBlockTimestamp", ["0x5000"]], ["evm_setNextBlockTimestamp", [30000]], ["evm_setNextBlockTimestamp", [-1]], ["evm_setNextBlockTimestamp", [1.5]]]) {
    if (m.includes("ine") && a[0] !== "0x0" && typeof a[0] === "string") await both("evm_setNextBlockTimestamp", [h(Number((await both("eth_getBlockByNumber", ["latest", false])).timestamp) + 5)])
    await both(m, a)
    await both("eth_getBlockByNumber", ["latest", false])
  }
  await all(["zevm_mineDetailed", ["0x2"]], ["eth_blockNumber", []], ["anvil_setBlockTimestampInterval", [12]], ["evm_mine", ["0x2"]], ["eth_getBlockByNumber", ["latest", false]], ["evm_mine", []], ["eth_getBlockByNumber", ["latest", false]], ["anvil_setBlockTimestampInterval", ["0x0"]], ["evm_mine", []], ["eth_getBlockByNumber", ["latest", false]], ["anvil_removeBlockTimestampInterval", []], ["anvil_removeBlockTimestampInterval", [1]])
  await all(["anvil_setTime", ["0xffffffff"]], ["anvil_setTime", [5000000000]], ["evm_increaseTime", ["0x" + "f".repeat(17)]])
  // Next-block environment.
  await all(["evm_setNextBlockTimestamp", [6000000000]], ["anvil_setCoinbase", [X]], ["anvil_setBlockGasLimit", ["0x1000000"]], ["anvil_setNextBlockBaseFeePerGas", ["0x5"]], ["anvil_setPrevRandao", [word(77)]], ["eth_coinbase", []], ["eth_feeHistory", ["0x2", "latest"]], ["eth_call", [{ to: X, data: "0x" }]], ["evm_mine", []], ["eth_getBlockByNumber", ["latest", false]], ["evm_setNextBlockTimestamp", [6000000100]], ["evm_mine", ["0x3"]], ["eth_getBlockByNumber", ["latest", false]], ["eth_feeHistory", ["0x5", "latest", [50]]], ["anvil_setMinGasPrice", ["0x3"]], ["eth_gasPrice", []], ["anvil_setChainId", ["0x5"]], ["eth_chainId", []], ["net_version", []], ["eth_config", []], ["anvil_setChainId", ["0x7a69"]], ["anvil_nodeInfo", []])
  // Impersonation.
  for (const [on, off] of [["anvil_impersonateAccount", "anvil_stopImpersonatingAccount"], ["anvil_autoImpersonateAccount", "anvil_autoImpersonateAccount"]]) {
    const arg = on.includes("auto") ? true : X
    await both("anvil_setCode", [X, "0x"]); await both("anvil_setBalance", [X, "0xde0b6b3a7640000"])
    await both("eth_sendTransaction", [{ from: X, to: A[1], value: "0x1" }])
    await both(on, [arg])
    await both("evm_setNextBlockTimestamp", [6100000000 + (arg === true ? 100 : 0)])
    const t = await both("eth_sendTransaction", [{ from: X, to: A[1], value: "0x1", gasPrice: "0x77359400" }])
    await all(["eth_getTransactionByHash", [t]], ["eth_getTransactionReceipt", [t]], ["debug_getRawTransaction", [t]], ["eth_getBlockByNumber", ["latest", true]])
    await both(off, [arg === true ? false : X])
    await both("eth_sendTransaction", [{ from: X, to: A[1], value: "0x1" }])
  }
  // Snapshots, reset, state files.
  const s1 = await both("evm_snapshot", [])
  await all(["anvil_setBalance", [X, "0x1"]], ["evm_setNextBlockTimestamp", [6200000000]], ["eth_sendTransaction", [{ from: A[0], data: deployer(STORE), gasPrice: "0x77359400" }]], ["anvil_setCoinbase", [A[1]]])
  const s2 = await both("evm_snapshot", [])
  await all(["evm_setNextBlockTimestamp", [6300000000]], ["evm_mine", ["0x3"]], ["evm_revert", [s2]], ["eth_blockNumber", []], ["eth_coinbase", []], ["eth_getBlockByNumber", ["latest", false]], ["evm_revert", [s2]], ["evm_revert", [s1]], ["eth_blockNumber", []], ["eth_getBalance", [X, "latest"]], ["eth_getBlockByNumber", ["latest", false]], ["eth_getBlockByNumber", [h(20), false]], ["evm_revert", ["0x99"]], ["evm_revert", []], ["evm_revert", [1]])
  await all(["evm_setNextBlockTimestamp", [6400000000]], ["evm_mine", []], ["eth_getBlockByNumber", ["latest", false]])
  const dump = await both("anvil_dumpState", [])
  await all(["zevm_setAccount", [A[4], { balance: "0x1", nonce: "0x2", code: "0x00", storage: { [word(5)]: word(6), [word(4)]: word(0) } }]])
  await all(["zevm_getAccount", [X]], ["zevm_setAccount", [X, { balance: "0x1", nonce: "0x2", code: "0x00", storage: { [word(5)]: word(6), [word(4)]: word(0) } }]], ["zevm_getAccount", [X]], ["zevm_setAccount", [X, { balance: "0x1" }]], ["zevm_setAccount", [X, { balance: "0x1", nonce: "0x2", code: "0x00", storage: {}, x: 1 }]], ["eth_getProof", [X, ["0x5"], "latest"]], ["zevm_dumpState", []], ["anvil_loadState", [dump]], ["zevm_dumpState", []], ["anvil_loadState", ["0x00"]], ["anvil_loadState", ["0x7b7d"]], ["evm_setNextBlockTimestamp", [6500000000]], ["evm_mine", []], ["eth_getBlockByNumber", ["latest", false]])
  await all(["anvil_reset", []], ["eth_blockNumber", []], ["anvil_nodeInfo", []], ["eth_getBlockByNumber", ["latest", false]], ["hardhat_reset", [null]], ["hardhat_reset", [5]], ["hardhat_reset", [1, 2]], ["hardhat_setLoggingEnabled", [true]], ["hardhat_setLoggingEnabled", [1]], ["anvil_enableTraces", []], ["hardhat_addCompilationResult", ["0.8.0", {}, {}]], ["hardhat_addCompilationResult", ["0.8.0", {}]], ["tevm_drainConsoleLogs", []], ["zevm_dumpState", []])
  void setCall
}
