// Writes "r HEX" / "i HEX" lines for `vectors --eof-names`: every EOFTests container
// and COUNT variants with one to three bytes changed, removed, inserted or doubled.
//   node test/eof-mutations.mjs EOFTESTS_DIR COUNT SEED > FILE
import { readFileSync, readdirSync, statSync } from "node:fs"
const [root, count, seed] = process.argv.slice(2), files = (d) => readdirSync(d).flatMap((f) => statSync(d + "/" + f).isDirectory() ? files(d + "/" + f) : f.endsWith(".json") ? [d + "/" + f] : [])
let x = Number(seed) >>> 0 || 1
const rnd = (n) => { x ^= x << 13; x >>>= 0; x ^= x >>> 17; x ^= x << 5; x >>>= 0; return x % n }
const all = files(root).sort().flatMap((f) => Object.values(JSON.parse(readFileSync(f, "utf8"))).flatMap((t) => Object.values(t.vectors))).map((v) => [v.containerKind === "INITCODE" ? "i" : "r", v.code.slice(2)])
const out = all.map(([k, c]) => k + " " + c), small = all.filter(([, c]) => c.length < 1200), OPS = [0x00, 0x50, 0x5b, 0x5f, 0x60, 0x80, 0x90, 0xd1, 0xe0, 0xe1, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xec, 0xee, 0xf3, 0xfe]
for (let i = 0; i < Number(count); i++) {
  const [k, c] = small[rnd(small.length)]; let b = Buffer.from(c, "hex")
  for (let n = 1 + rnd(3); n > 0 && b.length > 0; n--) {
    const at = rnd(b.length), v = rnd(2) ? OPS[rnd(OPS.length)] : rnd(8) ? b[at] + rnd(3) - 1 : rnd(256), how = rnd(12)
    b = how === 0 ? Buffer.concat([b.subarray(0, at), b.subarray(at + 1)]) : how === 1 ? Buffer.concat([b.subarray(0, at), Buffer.from([v & 255]), b.subarray(at)]) : (b = Buffer.from(b), b[at] = v & 255, b)
  }
  out.push((rnd(6) ? k : k === "r" ? "i" : "r") + " " + b.toString("hex"))
}
console.log(out.join("\n"))
