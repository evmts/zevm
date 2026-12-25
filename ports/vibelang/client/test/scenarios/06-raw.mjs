import { A, X, h, word, STORE, deployer, setCall } from "./common.js"
import { raw, KEYS, N, authorization, bytes, hex, num } from "./tx.js"
import { KZG } from "micro-eth-signer/kzg.js"
import { trustedSetup } from "@paulmillr/trusted-setups/fast-peerdas.js"
import { sha256 } from "@noble/hashes/sha2.js"
export default async function (both, all) {
  const genesis = await both("eth_getBlockByNumber", ["latest", false])
  await both("zevm_setTime", ["0x1"])
  let t = Number(genesis.timestamp) + 100
  const send = async (r) => {
    await both("evm_setNextBlockTimestamp", [h(t += 10)])
    const id = await both("eth_sendRawTransaction", [r])
    if (id) await all(["eth_getTransactionByHash", [id]], ["eth_getTransactionReceipt", [id]], ["debug_getRawTransaction", [id]], ["eth_getBlockByNumber", ["latest", true]], ["debug_getRawReceipts", ["latest"]], ["debug_getRawBlock", ["latest"]], ["eth_feeHistory", ["0x3", "latest", [10, 90]]], ["eth_blobBaseFee", []])
    return id
  }
  const [k0, k1, k2] = KEYS
  await send(raw(0, k0, { nonce: 0, data: deployer(STORE) }))
  const c = "0x5fbdb2315678afecb367f032d93f642f64180aa3"
  await both("eth_getCode", [c, "latest"])
  const al = [{ address: c, storageKeys: [word(1), word(2)] }, { address: A[3], storageKeys: [] }]
  await send(raw(0, k1, { chainId: 0, to: A[2], value: 5, gas: 21000 }))
  await send(raw(1, k0, { nonce: 1, to: c, data: setCall(1, 9), accessList: al }))
  await send(raw(2, k0, { nonce: 2, to: c, data: setCall(2, 9), accessList: al, value: 0 }))
  await send(raw(2, k0, { nonce: 3, data: "0x60006000fd" }))
  await send(raw(2, k0, { nonce: 4, to: c, data: setCall(2, 0), gas: 60000 }))
  // Refusals and boundary encodings.
  const ok = { nonce: 5, to: A[1], gas: 21000, value: 1 }
  for (const r of [raw(2, k0, { ...ok, nonce: 4 }), raw(2, k0, { ...ok, gas: 20999 }), raw(2, k0, { ...ok, chainId: 1 }), raw(0, k0, { ...ok, chainId: 1 }), raw(2, k0, { ...ok, maxFee: 1 , tip: 1 }), raw(2, k0, { ...ok, tip: 4e9 }), raw(2, k0, { ...ok, value: 10n ** 30n }), raw(2, k0, { ...ok, value: 2n ** 256n - 1n }), raw(2, k0, { ...ok, gas: 40000000 }), raw(2, k0, { ...ok, nonce: 2n ** 64n - 1n }), raw(2, k0, { to: null, nonce: 5, data: "0x" + "00".repeat(49153), gas: 5000000 }), raw(2, k0, { ...ok, sig: (s) => ({ v: 1 - s.p, s: N - s.s }) }), raw(2, k0, { ...ok, sig: () => ({ v: 2 }) }), raw(2, k0, { ...ok, sig: () => ({ r: 0n }) }), raw(2, k0, { ...ok, sig: () => ({ s: N }) }), raw(0, k0, { ...ok, sig: () => ({ v: 29 }) }), raw(0, k0, { ...ok, sig: () => ({ v: 0 }) }), raw(2, k0, { ...ok, tail: "00" }), raw(4, k0, { ...ok, gas: 100000, authorizations: [authorization(k1, c, 1)] }), "0x", "0x02", "0x05c0", "0x00c0", "0x7f", "0x80", "0xc0", "0x01c0", "0x03c0", "0x02f8", "0x1", "zz", 5, null, raw(3, k0, { ...ok, blobHashes: [] }), raw(3, k0, { ...ok, blobHashes: ["0x02" + "00".repeat(31)] }), raw(3, k0, { ...ok, blobHashes: Array(7).fill("0x01" + "00".repeat(31)) }), raw(3, k0, { ...ok, to: null, blobHashes: ["0x01" + "00".repeat(31)] })]) await both("eth_sendRawTransaction", [r])
  await both("eth_sendRawTransaction", []); await both("eth_blockNumber", [])
  // Delegations: valid, wrong chain, wrong nonce, self, cleared; and calls through them.
  const auth = (l) => ({ authorizations: l })
  let n0 = 5
  for (const [to, l] of [[A[2], [authorization(k1, c, 1)]], [A[1], [authorization(k1, c, 1, 1), authorization(k2, c, 7), authorization(k2, c, 0, 0)]], [A[2], [authorization(k0, c, 7)]], [A[2], [authorization(k2, "0x" + "00".repeat(20), 1), authorization(k1, A[3], 2)]], [c, []]]) {
    const id = await send(raw(4, k0, { nonce: n0, to, data: setCall(7, n0), gas: 200000, ...auth(l) }))
    if (id) n0 = Number(await both("eth_getTransactionCount", [A[0], "latest"]))
    for (const a of [A[0], A[1], A[2]]) await all(["eth_getCode", [a, "latest"]], ["eth_getTransactionCount", [a, "latest"]], ["eth_getStorageAt", [a, "0x7", "latest"]])
  }
  await both("eth_getBlockReceipts", ["latest"])
  // Blob transactions, bare and in network form.
  const kzg = new KZG(trustedSetup)
  const blob = "0x" + "00".repeat(131072), blob2 = "0x" + ("00" + "11".repeat(31)).repeat(4096)
  const side = [blob, blob2].map((b) => { const cm = kzg.blobToKzgCommitment(b); const v = sha256(bytes(cm)); v[0] = 1; return { b: bytes(b), cm: bytes(cm), p: bytes(kzg.computeBlobProof(b, cm)), v: hex(v) } })
  const blobTx = (nonce, l, x = {}) => raw(3, k0, { ...ok, nonce, blobHashes: l.map((s) => s.v), ...x })
  const wrap = (l) => [l.map((s) => s.b), l.map((s) => s.cm), l.map((s) => s.p)]
  await send(blobTx(n0, [side[0]]))
  await send(blobTx(n0 + 1, side, { wrap: wrap(side) }))
  await send(blobTx(n0 + 2, [side[1]], { wrap: wrap([side[1]]) }))
  for (const x of [{ wrap: wrap(side) }, { wrap: wrap([side[0]]) }, { wrap: [[side[1].b], [side[1].cm], [side[0].p]] }, { wrap: [[side[1].b], [side[1].cm], []] }, { wrap: [[side[1].b], [side[1].cm]] }, { wrap: [num(1), ...wrap([side[1]])] }, { wrap: [[side[1].b], [side[1].cm], [new Uint8Array(48).fill(255)]] }, { maxBlobFee: 0 }]) { await both("eth_sendRawTransaction", [blobTx(n0 + 3, [side[1]], x)]); await both("eth_getBlockByNumber", ["latest", true]); await both("txpool_content", []) }
  for (let i = 0; i < 4; i++) await send(blobTx(n0 + 3 + i, Array(6).fill(side[0])))
  await send(raw(2, k1, { nonce: 1, to: c, data: setCall(3, 1) }))
  // Fee movement across full and empty blocks, and ordering inside one block.
  await both("evm_setAutomine", [false])
  const order = []
  for (const [k, n, tip, max] of [[k0, n0 + 7, 1, 4], [k0, n0 + 8, 3, 5], [k1, 2, 2, 6], [k1, 3, 1, 3], [k2, 0, 2, 4], [k2, 1, 5, 9]]) order.push(await both("eth_sendRawTransaction", [raw(2, k, { nonce: n, to: c, data: setCall(n, tip), tip: tip * 1e9, maxFee: max * 1e9 })]))
  for (const id of order) await both("eth_getTransactionByHash", [id])
  await both("txpool_content", []); await both("txpool_inspect", [])
  await both("evm_setNextBlockTimestamp", [h(t += 10)]); await both("evm_mine", [])
  await all(["eth_getBlockByNumber", ["latest", true]], ["eth_getBlockReceipts", ["latest"]], ["eth_getLogs", [{ fromBlock: "0x0" }]], ["eth_feeHistory", ["0x8", "latest", [0, 10, 33.3, 50, 99, 100]]], ["txpool_status", []])
  for (let i = 0; i < 6; i++) { await both("eth_sendRawTransaction", [raw(2, k2, { nonce: 2 + i, to: c, data: "0x" + "11".repeat(i * 20000), gas: 29000000, maxFee: 1e11 })]); await both("evm_setNextBlockTimestamp", [h(t += 1)]); await both("evm_mine", []); await both("eth_getBlockByNumber", ["latest", false]) }
  // With the clock behind the head, automine takes parent + 1 and the interval only applies to evm_mine.
  await all(["evm_setAutomine", [true]], ["zevm_setTime", ["0x1"]], ["anvil_setBlockTimestampInterval", ["0x64"]])
  for (let i = 0; i < 3; i++) { await both("eth_sendRawTransaction", [raw(2, k2, { nonce: 8 + i, to: c, data: "0x", gas: 100000, maxFee: 1e12 })]); await both("eth_getBlockByNumber", ["latest", false]); await both("evm_mine", []); await both("eth_getBlockByNumber", ["latest", false]) }
  await all(["anvil_removeBlockTimestampInterval", []], ["evm_mine", []], ["eth_getBlockByNumber", ["latest", false]])
  await both("eth_feeHistory", ["0x400", "latest", [50]]); await both("eth_estimateGas", [{ from: A[0], to: X, data: "0x" + "11".repeat(1000) }])
}
