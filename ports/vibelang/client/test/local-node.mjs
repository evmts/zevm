// Launch the public CLI in a temporary HOME. Tests must explicitly close it.
import { spawn } from "node:child_process"
import { once } from "node:events"
import { resolve } from "node:path"
import { setTimeout as wait } from "node:timers/promises"
import assert from "node:assert/strict"

export async function launch(binary, home, port, args = [], expectFailure = false) {
  const p = spawn(resolve(binary), ["--host", "127.0.0.1", "--port", String(port), ...args], {
    env: { HOME: home, PATH: process.env.PATH }, cwd: home, stdio: ["ignore", "pipe", "pipe"]
  })
  const url = "http://127.0.0.1:" + port
  const done = once(p, "exit")
  let log = ""
  for (const stream of [p.stdout, p.stderr]) stream.on("data", (chunk) => { log = (log + chunk).slice(-4096) })
  async function stop(signal = "SIGTERM") {
    if (p.exitCode === null && p.signalCode === null) p.kill(signal)
    await done
  }
  async function reply(method, params = []) {
    const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }), signal: AbortSignal.timeout(5000) })
    assert.equal(r.status, 200)
    return r.json()
  }
  async function call(method, params = []) {
    const r = await reply(method, params)
    assert.ok(!r.error, method + " " + JSON.stringify(r.error))
    return r.result
  }
  try {
    for (let i = 0; i < 500; i++) {
      if (p.exitCode !== null || p.signalCode !== null) {
        if (expectFailure && p.exitCode > 0) return log
        throw new Error("node exited: " + log)
      }
      if (!expectFailure) {
        try {
          const id = await call("eth_chainId")
          assert.match(id, /^0x[0-9a-f]+$/)
          return { call, reply, stop, url }
        } catch (e) {
          if (e.cause?.code !== "ECONNREFUSED") throw e
        }
      }
      await wait(15)
    }
    throw new Error((expectFailure ? "expected startup error: " : "node did not start: ") + log)
  } catch (e) { await stop("SIGKILL"); throw e }
}
