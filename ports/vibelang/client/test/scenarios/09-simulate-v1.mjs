// eth_simulateV1: options, overrides, block gaps, refusals, moved precompiles, transfer logs and seeded random programs.
import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
import { raw, KEYS } from "./tx.js"
import { rng, program } from "./random.js"
export default async function (both, all) {
  const r = rng(Number(process.env.SEED ?? 1) + 900000)
  await both("zevm_setTime", ["0x1"])
  const send = (nonce, o) => both("eth_sendRawTransaction", [raw(0, KEYS[0], { chainId: 0, nonce, gasPrice: 1e10, gas: 1000000, ...o })])
  await send(0, { data: deployer(STORE) })
  const store = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
  await send(1, { to: store, data: setCall(1, 7) })
  await send(2, { to: A[1], value: 5 })
  const sim = (blocks, options = {}, ...block) => both("eth_simulateV1", [{ blockStateCalls: blocks, ...options }, ...block])
  const every = async (blocks, ...block) => { for (const o of [{}, { traceTransfers: true }, { validation: true }, { returnFullTransactions: true, traceTransfers: true }]) await sim(blocks, o, ...block) }
  const from = A[1], legacy = (await both("eth_getBlockByNumber", ["latest", false])).baseFeePerGas === undefined
  // Calls are type 2 unless told otherwise, which only London and later accept.
  const call = (o) => ({ from, ...(legacy && !o.maxFeePerGas ? { type: "0x0" } : {}), ...o })
  // Shape errors.
  for (const p of [[], [null], [{}], [{ blockStateCalls: null }], [{ blockStateCalls: {} }], [{ blockStateCalls: [] }], [{ blockStateCalls: [1] }], [{ blockStateCalls: [{}] }, "latest", 1], [{ blockStateCalls: [{ nope: 1 }] }], [{ blockStateCalls: [], nope: 1 }], [{ blockStateCalls: [], validation: 1 }], [{ blockStateCalls: [], validation: null }], [{ blockStateCalls: [{ calls: {} }] }], [{ blockStateCalls: [{ calls: null }] }], [{ blockStateCalls: [{ calls: [1] }] }], [{ blockStateCalls: [{ calls: [{ nope: 1 }] }] }], [{ blockStateCalls: [{ blockOverrides: { nope: 1 } }] }], [{ blockStateCalls: [{ blockOverrides: null }] }], [{ blockStateCalls: [{ stateOverrides: null }] }], [{ blockStateCalls: [{ stateOverrides: { [A[0]]: { nope: 1 } } }] }], [{ blockStateCalls: [{ stateOverrides: { [A[0]]: { state: {}, stateDiff: {} } } }] }], [{ blockStateCalls: Array(257).fill({}) }]]) await both("eth_simulateV1", p)
  for (const b of ["latest", "earliest", "pending", "safe", "finalized", "0x0", "0x1", "0x2", "0x3", "0x4", "0xffff", "x", 1, null, { blockNumber: "0x1" }]) await sim([{ calls: [call({ to: store, data: setCall(1, 9) }), call({ to: A[2], value: "0x1" })] }], { returnFullTransactions: true }, b)
  // Block overrides and gaps.
  const now = Number((await both("eth_getBlockByNumber", ["latest", false])).timestamp)
  for (const o of [{}, { number: "0x9" }, { number: "0x4" }, { number: "0x3" }, { number: "0x2" }, { number: "0x102" }, { number: "0x103" }, { number: "0x104" }, { number: "0xffffffffffffffff" }, { time: h(now) }, { time: h(now + 1) }, { timestamp: h(now + 500) }, { time: h(now + 1), number: "0x5" }, { time: h(now + 100), number: "0x5" }, { gasLimit: "0x0" }, { gasLimit: "0x5208" }, { gasLimit: "0x10000" }, { gasLimit: "0xffffffffffff" }, { feeRecipient: X }, { baseFeePerGas: "0x7" }, { blobBaseFee: "0x9" }, { prevRandao: "0x5" }, { prevRandao: word(77) }, { prevRandao: "0x05" }, { withdrawals: [] }, { withdrawals: 1 }, { time: "0xffffffffffffffff" }]) {
    // Reads NUMBER, TIMESTAMP, COINBASE, PREVRANDAO, GASLIMIT, BASEFEE and two block hashes into memory.
    const probe = "0x43600052426020524160405244606052456080526001430340 60a0526002430340 60c052 60e06000f3".replace(/ /g, "")
    await sim([{ blockOverrides: o, stateOverrides: { [X]: { code: probe } }, calls: [call({ to: X }), call({ to: A[2], value: "0x1" })] }, { calls: [call({ to: X })] }], { validation: false })
  }
  await sim([{ blockOverrides: { number: "0x8" } }, { blockOverrides: { number: "0x8" } }]); await sim([{ blockOverrides: { number: "0x8" } }, { blockOverrides: { number: "0xa" } }])
  // Fees, nonces, types and limits.
  const fee = legacy ? { type: "0x0", gasPrice: "0x77359400" } : { maxFeePerGas: "0x77359400", maxPriorityFeePerGas: "0x1" }
  for (const o of [{}, fee, { gasPrice: "0x77359400" }, { type: "0x0" }, { type: "0x0", chainId: "0x7a69" }, { type: "0x0", chainId: "0x1" }, { type: "0x0", gasPrice: "0x77359400" }, { type: "0x1", gasPrice: "0x77359400", accessList: [{ address: store, storageKeys: [word(1)] }] }, { ...fee, accessList: [{ address: store, storageKeys: [word(1), word(2)] }] }, { type: "0x3" }, { ...fee, blobVersionedHashes: ["0x01" + "00".repeat(31)], maxFeePerBlobGas: "0x10" }, { ...fee, blobVersionedHashes: Array(7).fill("0x01" + "00".repeat(31)), maxFeePerBlobGas: "0x10" }, { ...fee, blobVersionedHashes: ["0x02" + "00".repeat(31)], maxFeePerBlobGas: "0x10" }, { type: "0x4" }, { type: "0x5" }, { type: "0x100" }, { nonce: "0x0" }, { ...fee, nonce: "0x0" }, { ...fee, nonce: "0x5" }, { nonce: "0xffffffffffffffff" }, { ...fee, nonce: "0xffffffffffffffff" }, { gas: "0x5207" }, { ...fee, gas: "0x5300" }, { gas: "0x2faf080" }, { gas: "0x1c9c381" }, { ...fee, maxPriorityFeePerGas: "0x99999999999" }, { ...fee, value: h(10n ** 30n) }, { value: h(10n ** 30n) }, { from: undefined }, { from: store }]) await every([{ calls: [call({ to: store, data: setCall(3, 1), ...o }), call({ to: A[2], value: "0x3", ...fee })] }])
  await sim([{ calls: [call({ to: store, gas: "0x1c9c380" })] }, { calls: [call({ to: store, gas: "0x1c9c380" })] }]); await sim([{ blockOverrides: { gasLimit: "0x5f5e100" }, stateOverrides: { [X]: { code: "0x5b600056" } }, calls: [call({ to: X }), call({ to: X }), call({ to: A[2] })] }])
  await every([{ calls: [call({ data: deployer(STORE) }), call({ data: "0x60006000fd" }), call({ data: "0xfe" }), call({ data: "0xef" })] }, { calls: [call({ to: store, data: setCall(1, 0) })] }])
  // Reverts with and without a reason.
  const error = (len, text, off = 32) => "0x08c379a0" + word(off).slice(2) + word(len).slice(2) + text
  for (const d of ["0x", "0x01", error(3, "616263".padEnd(64, "0")), error(3, "616263"), error(4, "616263"), error(0, ""), error(1, "0a22".padEnd(64, "0"), 31), "0x4e487b71" + word(17).slice(2)]) {
    let code = "0x"; const b = d.slice(2).padEnd(Math.ceil((d.length - 2) / 64) * 64, "0"); for (let i = 0; i < b.length; i += 64) code += "7f" + b.slice(i, i + 64) + "61" + (i / 2).toString(16).padStart(4, "0") + "52"
    await sim([{ stateOverrides: { [X]: { code: code + "61" + ((d.length - 2) / 2).toString(16).padStart(4, "0") + "6000fd" } }, calls: [call({ to: X, value: "0x1" }), call({ to: A[2], value: "0x1" })] }], { traceTransfers: true })
  }
  // Moved precompiles, in simulations and in eth_call.
  const one = "0x" + "00".repeat(19) + "01", two = one.slice(0, -1) + "2", four = one.slice(0, -1) + "4"
  const moves = [{ [two]: { movePrecompileToAddress: X } }, { [two]: { movePrecompileToAddress: two } }, { [X]: { movePrecompileToAddress: two } }, { [two]: { movePrecompileToAddress: four } }, { [two]: { movePrecompileToAddress: X }, [four]: { movePrecompileToAddress: two } }, { [two]: { movePrecompileToAddress: X }, [four]: { movePrecompileToAddress: X } }, { [two]: { movePrecompileToAddress: X, code: "0x60016000526020 6000f3".replace(" ", "") } }, { [two]: { movePrecompileToAddress: 1 } }, { ["0x" + "00".repeat(18) + "0100"]: { movePrecompileToAddress: X } }, { [two]: { movePrecompileToAddress: X }, [X]: { code: "0x60076000526020 6000f3".replace(" ", "") } }, { [two]: { movePrecompileToAddress: X, code: "0xef0100" + store.slice(2) } }, { [two]: { code: "0xef0100" + store.slice(2) } }, { [two]: { code: "0x60016000526020 6000f3".replace(" ", "") } }]
  for (const m of moves) {
    await sim([{ stateOverrides: m, calls: [two, four, X].map((to) => call({ to, data: "0x010203" })) }, { stateOverrides: { [two]: { movePrecompileToAddress: A[3] } }, calls: [two, four, X, A[3]].map((to) => call({ to, data: "0x010203" })) }])
    for (const to of [two, four, X]) { await both("eth_call", [{ to, data: "0x010203", gas: "0x10000" }, "latest", m]); await both("eth_estimateGas", [{ to, data: "0x010203" }, "latest", m]) }
  }
  // Nonce, storage and balance overrides over several blocks.
  await every([{ stateOverrides: { [from]: { nonce: "0x9", balance: "0x56bc75e2d63100000" }, [store]: { state: { [word(5)]: word(6) } } }, calls: [call({ to: store, data: setCall(5, 0), ...fee }), call({ data: "0x5b", ...fee })] }, { stateOverrides: { [from]: { nonce: "0x20" }, [store]: { stateDiff: { [word(5)]: word(6), [word(8)]: word(1) } } }, calls: [call({ to: store, data: setCall(8, 0), ...fee }), call({ data: "0x5b", ...fee })] }])
  // Random programs that move value.
  const targets = [...A, store, "0x00000000000000000000000000000000deadbeef", two, four]
  for (let i = 0; i < Number(process.env.ROUNDS ?? 25); i++) {
    const at = Array.from({ length: 3 }, () => "0x" + r.hexOf(20))
    const all3 = [...targets, ...at]
    const stateOverrides = Object.fromEntries(at.map((a) => [a, { code: program(r, all3, 20 + r.int(60)), balance: h(r.int(1e6)) }]))
    const some = () => Array.from({ length: 1 + r.int(3) }, () => call({ to: r.pick(at), data: "0x" + r.hexOf(r.int(70)), value: h(r.int(9)), gas: h(r.pick([50000, 200000, 2000000])) }))
    await sim([{ stateOverrides, calls: some() }, { calls: [...some(), call({ data: program(r, all3, 40), value: "0x2", gas: "0x80000" })] }], { traceTransfers: true, returnFullTransactions: r.int(2) === 0 }, r.pick(["latest", "0x1", "0x2"]))
  }
  await all(["eth_blockNumber", []], ["eth_getBalance", [A[1], "latest"]], ["eth_getTransactionCount", [A[1], "latest"]], ["eth_getStorageAt", [store, "0x1", "latest"]], ["eth_getBlockByNumber", ["latest", false]])
  await send(3, { to: store, data: setCall(1, 8) }); await both("eth_getBlockByNumber", ["latest", false])
}
