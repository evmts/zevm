// Run independent client processes for each configured hardfork.
import { mkdtempSync, rmSync } from "node:fs"
import { spawn } from "node:child_process"
import { once } from "node:events"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { launch } from "./local-node.mjs"

const [ref, port, base, ...forks] = process.argv.slice(2)
if (!ref || !port || !Number.isInteger(Number(base))) throw new Error("expected REFERENCE_BINARY PORT_BINARY BASE_PORT [FORK...]")
const schedules = forks.length ? forks : ["frontier", "homestead", "spurious", "byzantium", "petersburg", "istanbul", "berlin", "london", "merge", "shanghai", "cancun", "prague", "osaka", "ladder"]
for (const name of schedules) {
  if (!/^[a-z]+$/.test(name)) throw new Error("bad schedule: " + name)
  const home = mkdtempSync(join(tmpdir(), "zevm-compare-"))
  const nodes = []
  try {
    console.log("FORK " + name)
    for (const binary of [ref, port]) nodes.push(await launch(binary, home, Number(base) + nodes.length, ["--config", resolve("test/configs/" + name + ".json")]))
    const child = spawn(process.execPath, ["test/differential.mjs", ...nodes.map((n) => n.url)], {
      stdio: "inherit", env: { HOME: home, PATH: process.env.PATH }
    })
    const [code] = await once(child, "exit")
    if (code !== 0) process.exitCode = 1
  } finally {
    await Promise.all(nodes.map((n) => n.stop()))
    rmSync(home, { recursive: true, force: true })
  }
}
