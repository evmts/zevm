// Verify the wire format independently of whether the clients agree with one another.
import assert from "node:assert/strict"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { RLP } from "@ethereumjs/rlp"
import { launch } from "./local-node.mjs"

const [binary, port = "21265"] = process.argv.slice(2)
if (!binary) throw new Error("expected CLIENT_BINARY [PORT]")
for (const fork of ["frontier", "homestead", "spurious", "prague"]) {
  const home = mkdtempSync(join(tmpdir(), "zevm-signing-"))
  try {
    const { call, stop } = await launch(binary, home, Number(port), ["--config", resolve("test/configs/" + fork + ".json")])
    try {
      const [from] = await call("eth_accounts")
      const to = "0x00000000000000000000000000000000000000bb"
      const tx = { from, to, value: "0x2a", gas: "0x5208", gasPrice: "0x77359400" }
      const raw = await call("eth_signTransaction", [tx])
      const fields = RLP.decode(raw)
      assert.equal(fields.length, 9)
      const v = BigInt("0x" + Buffer.from(fields[6]).toString("hex"))
      const chain = BigInt(await call("eth_chainId"))
      const base = fork === "frontier" || fork === "homestead" ? 27n : 35n + 2n * chain
      assert.ok(v === base || v === base + 1n, fork + " v=" + v)
      const hash = await call("eth_sendTransaction", [tx])
      assert.equal(await call("debug_getRawTransaction", [hash]), raw)
      // Force the subsequent historical read to replay the signed transaction.
      await call("zevm_mine", ["0x2"])
      assert.equal(await call("eth_getBalance", [to, "0x1"]), tx.value)
      assert.equal(await call("eth_getTransactionCount", [from, "0x1"]), "0x1")
      console.log("PASS", fork)
    } finally { await stop() }
  } finally { rmSync(home, { recursive: true, force: true }) }
}
