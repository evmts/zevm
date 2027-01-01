// Checkpoint compatibility is scoped to the Vibe client. The differential
// reference uses its own directory and its native on-disk format.
import assert from "node:assert/strict"
import { mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { DatabaseSync } from "node:sqlite"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { checkProof } from "./proof.mjs"
import { launch } from "./local-node.mjs"

const [ref, port, base = "21230"] = process.argv.slice(2)
const temp = mkdtempSync(join(tmpdir(), "zevm-disk-"))
const from = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"
const to = "0x00000000000000000000000000000000000000bb"
const word = (n) => "0x" + n.toString(16).padStart(64, "0")
const forks = ["--config", resolve("test/configs/cancun.json")]
const start = (bin, dir) => launch(bin, temp, Number(base), [...forks, "--datadir", dir])
async function transfer(bin, dir, extra) {
  let n = await start(bin, dir)
  try {
    await n.call("evm_setNextBlockTimestamp", [4102444800])
    await n.call("zevm_setBlockTimestampInterval", [10])
    const hash = await n.call("eth_sendTransaction", [{ from, to, value: "0x2a", gas: "0x5208" }])
    await n.call("zevm_mine", ["0x2"])
    const queries = [
      ["eth_getBlockByNumber", ["latest", true]], ["eth_getTransactionByHash", [hash]],
      ["eth_getTransactionReceipt", [hash]], ["eth_getProof", [to, [word(0)], "latest"]],
      ["eth_getBalance", [to, "0x1"]], ["eth_getBlockReceipts", ["0x1"]],
      ["eth_getTransactionCount", [from, "latest"]], ["eth_getLogs", [{ fromBlock: "0x0" }]]
    ]
    const observe = () => Promise.all(queries.map(([m, p]) => n.call(m, p)))
    const expected = await observe()
    assert.equal(expected[0].number, "0x3")
    assert.equal(expected[1].hash, hash)
    assert.equal(expected[2].status, "0x1")
    assert.equal(expected[4], "0x2a")
    await n.stop("SIGKILL")
    n = await start(bin, dir)
    assert.deepEqual(await observe(), expected)
    if (extra) {
      const rejected = await launch(port, temp, Number(base) + 1, ["--datadir", dir], true)
      assert.match(rejected, /cannot open data directory/)
      await n.call("zevm_setStorageAt", [to, word(0), word(55)])
      await n.call("zevm_setCode", [to, "0x60006000f3"])
      await n.call("zevm_setNonce", [from, "0x5"])
      await n.call("evm_setNextBlockTimestamp", [4102444900])
      const id = await n.call("eth_sendTransaction", [{ from, to, value: "0x1", gas: "0x20000" }])
      const committed = await n.call("eth_getProof", [to, [word(0)], "latest"])
      await checkProof(await n.call("eth_getBlockByNumber", ["latest", false]), to, committed)
      const snap = await n.call("evm_snapshot")
      await n.call("zevm_setBalance", [to, "0x19"])
      await n.call("zevm_mine", ["0x3"])
      const orphan = await n.call("eth_getBlockByNumber", ["latest", true])
      assert.equal(await n.call("evm_revert", [snap]), true)
      await n.call("zevm_setBalance", [to, "0x63"])
      await n.stop("SIGKILL")
      n = await start(bin, dir)
      assert.equal(await n.call("eth_blockNumber"), "0x4")
      assert.equal(await n.call("eth_getBlockByHash", [orphan.hash, false]), null)
      assert.equal((await n.call("eth_getTransactionReceipt", [id])).status, "0x1")
      assert.equal(await n.call("eth_getBalance", [to, "latest"]), "0x63")
      assert.equal(await n.call("eth_getCode", [to, "latest"]), "0x60006000f3")
      assert.equal(await n.call("eth_getStorageAt", [to, word(0), "latest"]), word(55))
      assert.equal(await n.call("eth_getTransactionCount", [from, "latest"]), "0x6")
      await n.call("zevm_mine")
      assert.deepEqual(await n.call("eth_getProof", [to, [word(0)], "0x4"]), committed)
      assert.equal(await n.call("eth_getStorageAt", [to, word(0), "0x3"]), word(0))
      assert.equal(await n.call("eth_getBalance", [to, "0x3"]), "0x2a")
      await n.stop()
      n = await start(bin, dir)
      assert.deepEqual(await n.call("eth_getProof", [to, [word(0)], "0x4"]), committed)
      assert.equal(await n.call("eth_getBalance", [to, "latest"]), "0x63")
    }
    return expected
  } finally { await n.stop() }
}
try {
  const dir = join(temp, "port")
  const results = await transfer(port, dir, true)
  for (const flags of [["--chain-id", "100"], ["--initial-balance", "123"], ["--in-memory"], ["--fork-url", "http://127.0.0.1:1"]]) {
    const text = await launch(port, temp, Number(base), ["--datadir", dir, ...flags], true)
    assert.match(text, /chain id or genesis mismatch|--datadir requires a local chain/)
  }
  const db = new DatabaseSync(join(dir, "zevm-vibe-v1.sqlite"))
  db.exec("UPDATE records SET body='{}' WHERE id=3")
  db.close()
  assert.match(await launch(port, temp, Number(base), ["--datadir", dir], true), /invalid record 3/)
  const file = join(temp, "config.json")
  writeFileSync(file, JSON.stringify({ mode: { trusted: { datadir: join(temp, "config-store") } } }))
  const configured = await launch(port, temp, Number(base), ["--config", file])
  try { assert.equal(await configured.call("eth_blockNumber"), "0x0") } finally { await configured.stop() }
  console.log("PASS persistence, concurrent access, overrides, rewinds, identity, corruption, config")
  assert.deepEqual(await transfer(ref, join(temp, "ref"), false), results)
  console.log("PASS Zig and Vibe blocks, receipts, transaction, proof, balance, nonce and logs across SIGKILL")
} finally { rmSync(temp, { recursive: true, force: true }) }
