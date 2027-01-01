// Compare all registry rows, their operator-facing defaults, and aliases.
import { execFileSync } from "node:child_process"
import assert from "node:assert/strict"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { launch } from "./local-node.mjs"

const [ref, port, base = "21280"] = process.argv.slice(2)
const home = mkdtempSync(join(tmpdir(), "zevm-chains-"))
const table = (binary) => execFileSync(binary, ["--list-chains"], { encoding: "utf8" })
const names = table(ref).trim().split("\n").slice(1).map((line) => line.split(/\s+/)[0])
assert.equal(names.length, 35)
assert.equal(new Set(names).size, names.length)
assert.equal(table(port), table(ref))
async function observe(binary, name, extra = []) {
  const { call, stop } = await launch(binary, home, Number(base), ["--chain", name, ...extra])
  try {
    const chain = await call("eth_chainId")
    const root = await call("eth_getBlockByNumber", ["0x0", false])
    await call("evm_setNextBlockTimestamp", [4102444800])
    await call("evm_mine")
    const head = await call("eth_getBlockByNumber", ["latest", false])
    const address = "0x000000000000000000000000000000000000cccc"
    await call("zevm_setCode", [address, "0x6000545061aaaa31505a60005260206000f3"])
    const remaining = await call("eth_call", [{ to: address, gas: "0x186a0" }, "latest"])
    await call("evm_setNextBlockTimestamp", [4102444810])
    const hash = await call("eth_sendTransaction", [{ from: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", to: address, gas: "0x186a0" }])
    const receipt = await call("eth_getTransactionReceipt", [hash])
    assert.equal(receipt.status, "0x1")
    return { chain, root, head, remaining, receipt }
  } finally { await stop() }
}
const failures = []
try {
  for (const name of [...names, "ETH", "optimism", "Arbitrum", "MATIC", "avax", "bnb", "xdai", "hyperliquid", "world_chain"]) {
    const expected = await observe(ref, name), actual = await observe(port, name)
    for (const field of Object.keys(expected)) {
      try { assert.deepEqual(actual[field], expected[field]) }
      catch (e) { failures.push(name + " " + field); console.log(name, field, e.message.slice(0, 380)) }
    }
  }
  const overrides = ["--chain-id", "99", "--block-gas-limit", "43000000"]
  assert.deepEqual(await observe(port, "op_mainnet", overrides), await observe(ref, "op_mainnet", overrides))
  for (const bad of ["not-a-chain", "mainnet-mainnet", "", "x".repeat(49)]) {
    assert.match(await launch(port, home, Number(base), ["--chain", bad], true), /invalid value for --chain/)
  }
  assert.deepEqual(failures, [])
  console.log("PASS 35 chains, 9 aliases, explicit overrides and rejected names")
} finally { rmSync(home, { recursive: true, force: true }) }
