// Isolate historical replay from snapshot rollback. A fresh Zig node is the
// differential oracle for headers, transactions and all reads without overrides.
import assert from "node:assert/strict"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { checkProof } from "./proof.mjs"
import { launch } from "./local-node.mjs"

const [ref, port, base = "21220"] = process.argv.slice(2)
const home = mkdtempSync(join(tmpdir(), "zevm-history-"))
const from = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"
const to = "0x00000000000000000000000000000000000000bb"
async function run(binary, edited, reference) {
  const { call, reply, stop } = await launch(binary, home, Number(base), ["--config", resolve("test/configs/prague.json")])
  try {
    await call("evm_setNextBlockTimestamp", [4102444800])
    await call("zevm_setBlockTimestampInterval", [7])
    await call("zevm_mine", ["0x2"])
    if (edited) await call("zevm_setNonce", [from, "0x5"])
    const tx = await call("eth_sendTransaction", [{ from, to, value: "0x2a", gas: "0x5208" }])
    const h = await call("eth_getBlockByNumber", ["0x3", false])
    assert.deepEqual(h.transactions, [tx])
    await call("zevm_mine", ["0x5"])
    const snapshot = await call("evm_snapshot")
    const observations = []
    for (const after of [false, true]) {
      if (after) {
        await call("zevm_setBalance", [to, "0x3"])
        await call("zevm_mine")
        assert.equal(await call("evm_revert", [snapshot]), true)
      }
      assert.equal(await call("eth_blockNumber"), "0x8")
      for (let i = 0; i <= 8; i++) {
        const at = "0x" + i.toString(16)
        const block = await call("eth_getBlockByNumber", [at, false])
        const balance = await reply("eth_getBalance", [to, at])
        const proof = await reply("eth_getProof", [from, [], { blockHash: block.hash }])
        const missing = Boolean(balance.error || proof.error)
        if (missing) {
          assert.ok(reference && edited && i >= 3 && i < 8, JSON.stringify({ at, balance, proof }))
          assert.equal(balance.error?.code, -32603)
          assert.equal(proof.error?.code, -32603)
        } else {
          assert.equal(balance.result, i < 3 ? "0x0" : "0x2a")
          assert.equal(proof.result.nonce, i < 3 ? "0x0" : edited ? "0x6" : "0x1")
          await checkProof(block, from, proof.result)
        }
        observations.push({ after, at, hash: block.hash, stateRoot: block.stateRoot, missing, balance, proof })
      }
    }
    return observations
  } finally { await stop() }
}
try {
  for (const edited of [false, true]) {
    const a = await run(ref, edited, true), b = await run(port, edited, false)
    for (const [i, x] of a.entries()) {
      assert.equal(x.hash, b[i].hash)
      assert.equal(x.stateRoot, b[i].stateRoot)
      if (!x.missing) assert.deepEqual(x, b[i])
    }
    const failures = (after) => a.filter((x) => x.after === after && x.missing).map((x) => x.at)
    console.log(JSON.stringify({ edited, reads: b.length * 2, zigMissingBefore: failures(false), zigMissingAfter: failures(true), portMissing: b.filter((x) => x.missing).length }))
  }
} finally { rmSync(home, { recursive: true, force: true }) }
