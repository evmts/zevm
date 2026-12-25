// debug_traceCall, debug_traceTransaction and debug_traceBlock* with every tracer, over seeded random programs. SEED and ROUNDS as in 07.
import { A, h, word, STORE, deployer, setCall } from "./common.js"
import { raw, KEYS } from "./tx.js"
import { rng, program } from "./random.js"
const long = (code) => { const n = (code.length / 2 - 1).toString(16).padStart(4, "0"); return "0x61" + n + "80600c6000396000f3" + code.slice(2) }
const on = (k, v = true) => ({ [k]: v })
const STRUCT = [undefined, { enableMemory: true, enableReturnData: true }, { disableStack: true, disableStorage: true }]
const NAMED = [{ tracer: "callTracer" }, { tracer: "callTracer", tracerConfig: { withLog: true } }, { tracer: "callTracer", tracerConfig: { onlyTopCall: true, withLog: true } }, { tracer: "prestateTracer" }, { tracer: "prestateTracer", tracerConfig: { diffMode: true } }, { tracer: "prestateTracer", tracerConfig: { diffMode: true, disableCode: true } }]
const BAD = [[], [1], ["0x"], [word(5)], [word(5), {}], [word(5), null], [word(5), 1], [word(5), {}, {}]]
const BAD_OPTIONS = [on("tracer", 1), on("tracer", "x"), on("tracerConfig", {}), on("tracerConfig", null), on("disableStack", 1), on("nope"), on("disableMemory", false), on("disableMemory"), { disableMemory: true, enableMemory: true }, { tracer: "callTracer", tracerConfig: null }, { tracer: "callTracer", tracerConfig: 1 }, { tracer: "callTracer", tracerConfig: { diffMode: true } }, { tracer: "callTracer", tracerConfig: { withLog: 1 } }, { tracer: "prestateTracer", tracerConfig: { withLog: true } }, { tracer: "callTracer", timeout: "1s" }, [], "x", null, 5]
/** PUSHes `data` into memory and REVERTs with it. */
const reverts = (data) => { let c = "0x"; const d = data.slice(2).padEnd(Math.ceil((data.length - 2) / 64) * 64, "0"); for (let i = 0; i < d.length; i += 64) c += "7f" + d.slice(i, i + 64) + "61" + (i / 2).toString(16).padStart(4, "0") + "52"; return c + "61" + ((data.length - 2) / 2).toString(16).padStart(4, "0") + "6000fd" }
const REASONS = ["0x", "0x08c379a0", "0x08c379a0" + word(32).slice(2) + word(3).slice(2) + "616263".padEnd(64, "0"), "0x08c379a0" + word(32).slice(2) + word(3).slice(2) + "616263", "0x08c379a0" + word(32).slice(2) + word(2).slice(2) + "ff01".padEnd(64, "0"), "0x08c379a0" + word(32).slice(2) + word(0).slice(2), "0x08c379a0" + word(31).slice(2) + word(0).slice(2), "0x08c379a0" + word(64).slice(2) + word(0).slice(2) + word(1).slice(2) + "22".padEnd(64, "0"), ...[0, 1, 17, 18, 33, 34, 49, 50, 65, 81, 99].map((n) => "0x4e487b71" + word(n).slice(2)), "0x4e487b71" + "ff".repeat(32), "0x4e487b71" + "00".repeat(31), "0x4e487b71" + word(1).slice(2) + "00", "0x12345678" + word(1).slice(2)]
export default async function (both, all) {
  const r = rng(Number(process.env.SEED ?? 1) + 500000)
  const targets = [...A, ...Array.from({ length: 11 }, (_, i) => "0x" + (i + 1).toString(16).padStart(40, "0"))]
  let nonce = 0
  await both("zevm_setTime", ["0x1"])
  const ids = []
  const traced = async (id) => { ids.push(id); for (const o of [...STRUCT, ...NAMED]) await both("debug_traceTransaction", o ? [id, o] : [id]) }
  const send = async (o) => { const id = await both("eth_sendRawTransaction", [raw(0, KEYS[0], { chainId: 0, nonce, gasPrice: 1e10, ...o })]); if (id) { nonce++; await traced(id) } return id }
  const made = async (id) => (await both("eth_getTransactionReceipt", [id]))?.contractAddress
  const store = await made(await send({ data: deployer(STORE), gas: 1000000 }))
  await send({ to: A[1], value: 5, gas: 21000 })
  await send({ to: store, data: setCall(1, 7), gas: 200000 })
  await both("hardhat_setStorageAt", [store, "0x1", word(44)])
  await both("hardhat_setBalance", [A[1], "0x77"])
  await send({ to: store, data: setCall(1, 0), gas: 200000 })
  await send({ to: store, data: setCall(1, 0), gas: 24000 })
  for (const p of BAD) for (const m of ["debug_traceTransaction", "debug_traceBlockByHash", "debug_traceBlockByNumber", "debug_traceCall"]) await both(m, p)
  for (const o of BAD_OPTIONS) { await both("debug_traceTransaction", [ids[1], o]); await both("debug_traceBlockByNumber", ["latest", o]); await both("debug_traceCall", [{ to: store, data: setCall(1, 2) }, "latest", o]) }
  for (const s of ["latest", "earliest", "pending", "safe", "finalized", "0x1", "0x2", "0x99", "nope", { blockNumber: "0x1" }]) { await both("debug_traceBlockByNumber", [s, NAMED[1]]); await both("debug_traceCall", [{ to: store }, s]) }
  await both("debug_traceBlockByNumber", ["0x3", NAMED[3]])
  for (const c of [{ from: A[0], to: A[1], value: "0x5" }, { to: store, gas: "0x5208" }, { to: store, data: setCall(1, 2), gas: "0x5300" }, { from: A[2], to: store, value: h(10n ** 30n) }, { from: A[0], data: "0x60ff60005360016000f3" }, { from: A[0], data: "0xef" }, { to: store, gas: h(10n ** 12n) }, { to: "0x" + "00".repeat(19) + "02", data: "0x01" }, { from: A[0], to: store, nonce: "0x0" }]) for (const o of [...STRUCT, ...NAMED]) await both("debug_traceCall", o ? [c, "latest", o] : [c, "latest"])
  for (const x of REASONS) await both("debug_traceCall", [{ data: reverts(x) }, "latest", NAMED[0]])
  for (let i = 0; i < Number(process.env.ROUNDS ?? 25); i++) {
    const code = program(r, targets, 20 + r.int(80))
    const input = "0x" + r.hexOf(r.int(100))
    const at = await made(await send({ data: long(code), gas: 3000000 }))
    if (!at) continue
    targets.push(at)
    await send({ to: at, data: input, value: r.int(1000), gas: r.pick([25000, 40000, 60000, 300000, 3000000]) })
    const call = { from: A[1], to: at, data: input, gas: h(r.pick([26000, 50000, 100000, 0x100000])) }
    for (const o of [...STRUCT, ...NAMED]) await both("debug_traceCall", o ? [call, "latest", o] : [call, "latest"])
    await both("eth_createAccessList", [call, "latest"])
  }
  // Several transactions in one block.
  await both("evm_setAutomine", [false])
  const c = targets.at(-1)
  for (const o of [{ to: store, data: setCall(9, 1), gas: 100000 }, { to: c, gas: 500000 }, { data: program(r, targets, 60), gas: 500000 }, { to: store, data: setCall(9, 0), gas: 100000 }]) await both("eth_sendRawTransaction", [raw(0, KEYS[0], { chainId: 0, nonce: nonce++, gasPrice: 1e10, ...o })])
  await both("evm_mine", [])
  const block = await both("eth_getBlockByNumber", ["latest", false])
  for (const o of [undefined, ...STRUCT.slice(1), ...NAMED.slice(0, 3)]) { const a = o ? [o] : []; await both("debug_traceBlockByNumber", ["latest", ...a]); await both("debug_traceBlockByHash", [block.hash, ...a]) }
  for (const id of block.transactions) for (const o of NAMED) await both("debug_traceTransaction", [id, o])
}
