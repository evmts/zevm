// Unpacks the light-client vectors of ethereum/consensus-spec-tests into one
// JSON file per case for build/light.   node test/light-vectors.mjs TESTS_DIR OUT_DIR
// Kinds without a counterpart in src/consensus_verifier.zig are counted, not hidden.
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import snappy from "snappyjs"
import YAML from "yaml"
const [root, out] = process.argv.slice(2), FORKS = ["genesis", "altair", "bellatrix", "capella", "deneb", "electra", "fulu"], counts = {}
const PRESETS = { minimal: { committee: 32, slotsPerEpoch: 8, epochsPerPeriod: 8 }, mainnet: { committee: 512, slotsPerEpoch: 32, epochsPerPeriod: 256 } }
const list = (d) => readdirSync(d).filter((n) => !n.startsWith("."))
const text = (f) => readFileSync(f, "utf8"), ssz = (f) => Buffer.from(snappy.uncompress(readFileSync(f))).toString("hex")
const field = (config, name) => new RegExp(`^${name}: *'?([^'\\s]+)`, "m").exec(config)?.[1]
const save = (kind, name, value) => { writeFileSync(join(out, name.replaceAll("/", "__") + ".json"), JSON.stringify({ name, kind, ...value })); counts[kind] = (counts[kind] ?? 0) + 1 }
mkdirSync(out, { recursive: true })
for (const preset of list(root)) for (const fork of list(join(root, preset))) for (const kind of list(join(root, preset, fork, "light_client"))) {
  const base = join(root, preset, fork, "light_client", kind)
  for (const suite of list(base)) for (const test of list(join(base, suite))) {
    const dir = join(base, suite, test), name = [preset, fork, kind, test].join("/")
    if (kind === "update_ranking") {
      const n = YAML.parse(text(join(dir, "meta.yaml"))).updates_count
      save("ranking", name, { spec: { ...PRESETS[preset], genesisRoot: "00".repeat(32), forks: [] }, fork: FORKS.indexOf(fork), updates: Array.from({ length: n }, (_, i) => ssz(join(dir, `updates_${i}.ssz_snappy`))) })
    } else if (kind === "sync") {
      const config = text(join(dir, "config.yaml")), raw = text(join(dir, "meta.yaml")), meta = (k) => field(raw, k)
      const forks = FORKS.map((f) => ({ epoch: f === "genesis" ? "0" : field(config, f.toUpperCase() + "_FORK_EPOCH") ?? "18446744073709551615", version: (field(config, f.toUpperCase() + "_FORK_VERSION") ?? "0xffffffff").slice(2) }))
      const steps = YAML.parse(text(join(dir, "steps.yaml")), { intAsBigInt: true }).map((s) => {
        const [type, v] = Object.entries(s)[0], h = (x) => x && { slot: String(x.slot), beaconRoot: x.beacon_root.slice(2), executionRoot: (x.execution_root ?? "").slice(2) }
        return { type, slot: String(v.current_slot ?? 0), digest: (v.update_fork_digest ?? v.store_fork_digest ?? "").slice(2), update: v.update ? ssz(join(dir, v.update + ".ssz_snappy")) : "", finalized: h(v.checks.finalized_header), optimistic: h(v.checks.optimistic_header) }
      })
      save("sync", name, { spec: { ...PRESETS[preset], genesisRoot: meta("genesis_validators_root").slice(2), forks }, trusted: meta("trusted_block_root").slice(2), digest: meta("bootstrap_fork_digest").slice(2), bootstrap: ssz(join(dir, "bootstrap.ssz_snappy")), steps })
    } else counts["not applicable: " + kind] = (counts["not applicable: " + kind] ?? 0) + 1
  }
}
console.log("CASES " + JSON.stringify(counts))
