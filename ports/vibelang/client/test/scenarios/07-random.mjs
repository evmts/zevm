// Seeded random programs through eth_call, estimateGas, createAccessList and mined transactions. SEED and ROUNDS select more.
import { A, h, word } from "./common.js"
import { raw, KEYS } from "./tx.js"
import { rng, program } from "./random.js"
const long = (code) => { const n = (code.length / 2 - 1).toString(16).padStart(4, "0"); return "0x61" + n + "80600c6000396000f3" + code.slice(2) }
export default async function (both, all) {
  const r = rng(Number(process.env.SEED ?? 1))
  const targets = [...A, ...Array.from({ length: 11 }, (_, i) => "0x" + (i + 1).toString(16).padStart(40, "0")), "0x00000000000000000000000000000000deadbeef"]
  let nonce = 0
  await both("zevm_setTime", ["0x1"])
  for (let i = 0; i < Number(process.env.ROUNDS ?? 60); i++) {
    const code = program(r, targets, 20 + r.int(80))
    const input = "0x" + r.hexOf(r.int(100))
    const at = "0x" + r.hexOf(20)
    const call = { from: r.pick(A), to: at, data: input, gas: h(r.pick([30000, 100000, 1000000, 10000000])), value: h(r.int(3)) }
    const override = { [at]: { code, balance: h(r.int(1e9)), state: { [word(1)]: word(r.int(9)), [word(2)]: word(5) } } }
    await both("eth_call", [call, "latest", override])
    await both("eth_estimateGas", [call, "latest", override])
    const id = await both("eth_sendRawTransaction", [raw(0, KEYS[0], { chainId: r.pick([0, 0, 31337]), nonce, data: long(code), gas: 3000000, gasPrice: 1e10 })])
    if (id) {
      nonce++
      const receipt = await both("eth_getTransactionReceipt", [id])
      if (receipt?.contractAddress) {
        targets.push(receipt.contractAddress)
        const sent = await both("eth_sendRawTransaction", [raw(0, KEYS[0], { chainId: 0, nonce, to: receipt.contractAddress, data: input, value: r.int(1000), gas: r.pick([60000, 300000, 3000000]), gasPrice: 1e10 })])
        if (sent) { nonce++; await all(["eth_getTransactionReceipt", [sent]], ["eth_getStorageAt", [receipt.contractAddress, "0x1", "latest"]]) }
        await both("eth_createAccessList", [{ from: A[1], to: receipt.contractAddress, data: input, gas: "0x100000" }, "latest"])
      }
      await both("eth_getBlockByNumber", ["latest", false])
    }
  }
}
