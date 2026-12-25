// Public-network presets: both nodes start with --network NAME --in-memory.
// The genesis block, chain identity, every genesis account (at most 1500, evenly
// spread), and blocks mined on top with a funded account.
import { readFileSync } from "node:fs"
import { RLP } from "@ethereumjs/rlp"
import { A, h, word, STORE, deployer, setCall } from "./common.js"
const hex = (b) => "0x" + Buffer.from(b).toString("hex")
export default async function (both) {
  const id = Number(await both("eth_chainId", [])), name = { 1: "mainnet", 11155111: "sepolia", 560048: "hoodi" }[id]
  if (name === undefined) throw new Error("start both nodes with --network")
  for (const m of ["net_version", "eth_config", "eth_blockNumber", "eth_gasPrice", "eth_syncing", "eth_accounts", "eth_mining", "eth_baseFee", "eth_blobBaseFee", "anvil_nodeInfo", "zevm_getAutomine"]) await both(m, [])
  await both("eth_getBlockByNumber", ["0x0", true]); await both("eth_getBlockByHash", [(await both("eth_getBlockByNumber", ["latest", false])).hash, false])
  for (const m of ["debug_getRawHeader", "debug_getRawBlock"]) await both(m, ["0x0"])
  const list = RLP.decode(readFileSync(new URL(`../../../../../src/network_presets/${name}.alloc.rlp`, import.meta.url))), step = Math.max(1, Math.floor(list.length / 1500))
  for (let i = 0; i < list.length; i += step) {
    const [address, , , code, slots] = list[i], a = hex(address)
    await both("eth_getBalance", [a, "latest"])
    if (i % 50 === 0 || code.length > 0) { await both("eth_getTransactionCount", [a, "latest"]); await both("eth_getCode", [a, "latest"]); await both("eth_getProof", [a, slots.length > 0 ? [hex(slots.subarray(0, 32)), word(77)] : [], "latest"]) }
    for (let s = 0; s < slots.length; s += 64) await both("eth_getStorageAt", [a, hex(slots.subarray(s, s + 32)), "latest"])
  }
  const g = await both("eth_getBlockByNumber", ["latest", false]), from = A[0]; let t = Number(g.timestamp)
  const mine = async () => { await both("evm_setNextBlockTimestamp", [h(t += 12)]); await both("evm_mine", []); await both("eth_getBlockByNumber", ["latest", true]) }
  await both("zevm_setBalance", [from, h(10n ** 20n)])
  await mine()
  for (const tx of [{ from, to: A[1], value: "0x5" }, { from, data: deployer(STORE), gas: "0x40000" }, { from, to: "0x5fbdb2315678afecb367f032d93f642f64180aa3", data: setCall(1, 5), gas: "0x20000" }]) {
    const hash = await both("eth_sendTransaction", [tx]); await mine()
    await both("eth_getTransactionReceipt", [hash]); await both("eth_getTransactionByHash", [hash])
  }
  for (const time of [1742999832, 1761677592, 1762365720, 1762955544, 1765290071, 1767747671]) if (time > t) { t = time - 12; await mine(); await both("eth_config", []) }
  await both("eth_call", [{ to: A[1] }, "latest"]); await both("eth_getProof", [from, [], "latest"])
}
