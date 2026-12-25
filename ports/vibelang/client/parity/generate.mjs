// Writes manifest.json: every tracked Zig file with its size, checksum, group and status.
//   node parity/generate.mjs [ZEVM_ROOT]
// Fails when a file has no group or a pattern matches nothing, so the list cannot fall behind.
import { createHash } from "node:crypto"
import { readFileSync, readdirSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"
const here = dirname(fileURLToPath(import.meta.url)), root = process.argv[2] ?? join(here, "../../../.."), { statusMeaning, groups } = JSON.parse(readFileSync(join(here, "groups.json"), "utf8"))
// Validate the source tree even in an archive with no VCS metadata. Only the
// four source directories and root build file contain Zig at this revision.
const BASE = "c65784dd31e945667f70eb0ef04affbb48b57782"
const inventory = "51768f79be5dc753565514124cfecfd7a8b685bb949498f00bed98e8e9ed759b"
const files = ["build.zig"]
function collect(dir) {
  for (const e of readdirSync(join(root, dir), { withFileTypes: true })) {
    const path = dir + "/" + e.name
    if (e.isDirectory()) collect(path)
    else if (e.isFile() && path.endsWith(".zig")) files.push(path)
  }
}
for (const dir of ["src", "tools", "verify", "bench"]) collect(dir)
files.sort()
const used = new Set()
const matcher = (p) => new RegExp("^" + p.replace(/[.]/g, "\\.").replace(/\*\*/g, "\0").replace(/\*/g, "[^/]*").replace(/\0/g, ".*") + "$")
const patterns = groups.flatMap((g) => g.files.map((p) => ({ p, g, re: matcher(p) }))).sort((a, b) => Number(a.p.includes("*")) - Number(b.p.includes("*")))
const find = (f) => patterns.find((x) => x.re.test(f)), isTest = (f) => /_test\.zig$|^src\/fuzz|safety_rpc_fuzz/.test(f)
const list = files.map((path) => {
  const bytes = readFileSync(join(root, path)), test = isTest(path)
  const hit = test ? find(path.replace(/(_fuzz|_root|_forkchoice_safety|_preview_root)?_test\.zig$/, ".zig")) : find(path)
  if (hit && !test) used.add(hit.p)
  if (!hit && !test) throw new Error("no group for " + path)
  return { path, lines: bytes.toString("latin1").split("\n").length - 1, sha256: createHash("sha256").update(bytes).digest("hex"), group: hit ? hit.g.id : "tests", status: test ? "test" : hit.g.status }
})
for (const { p } of patterns) if (!used.has(p)) throw new Error("pattern matches nothing: " + p)
const digest = createHash("sha256")
for (const f of list) digest.update(f.path + "\0" + f.sha256 + "\n")
if (digest.digest("hex") !== inventory) throw new Error("Zig sources differ from " + BASE)
const totals = {}
for (const f of list) { const t = (totals[f.status] ??= { files: 0, lines: 0 }); t.files++; t.lines += f.lines }
writeFileSync(join(here, "manifest.json"), JSON.stringify({ baseline: BASE, statusMeaning, totals, groups }, null, 1).slice(0, -2) + ',\n "files": [\n' + list.map((f) => "  " + JSON.stringify(f)).join(",\n") + "\n ]\n}\n")
console.log(list.length + " files", JSON.stringify(totals))
