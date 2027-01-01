/** Seeded generator (mulberry32) and random EVM programs that keep the stack valid. */
export function rng(seed) {
  let a = seed >>> 0
  const next = () => { a = (a + 0x6d2b79f5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296 }
  const int = (n) => Math.floor(next() * n)
  const pick = (l) => l[int(l.length)]
  const hexOf = (n) => { let s = ""; for (let i = 0; i < n; i++) s += int(256).toString(16).padStart(2, "0"); return s }
  return { next, int, pick, hexOf }
}
const b1 = (n) => n.toString(16).padStart(2, "0")
const EDGE = ["00", "01", "02", "1f", "20", "ff", "0100", "ffff", "7f" + "ff".repeat(31), "80" + "00".repeat(31), "ff".repeat(32), "ff".repeat(31) + "fe", "01" + "00".repeat(16)]
// [opcode, pops, pushes]
const PURE = [[1, 2], [2, 2], [3, 2], [4, 2], [5, 2], [6, 2], [7, 2], [8, 3], [9, 3], [10, 2], [11, 2], [16, 2], [17, 2], [18, 2], [19, 2], [20, 2], [21, 1], [22, 2], [23, 2], [24, 2], [25, 1], [26, 2], [27, 2], [28, 2], [29, 2], [30, 1], [0x31, 1], [0x35, 1], [0x3b, 1], [0x3f, 1], [0x40, 1], [0x47, 0], [0x48, 0], [0x49, 1], [0x4a, 0], [0x54, 1], [0x5c, 1], [0x30, 0], [0x32, 0], [0x33, 0], [0x34, 0], [0x36, 0], [0x38, 0], [0x3a, 0], [0x3d, 0], [0x41, 0], [0x42, 0], [0x43, 0], [0x44, 0], [0x45, 0], [0x46, 0], [0x58, 0], [0x59, 0], [0x5a, 0], [0x5f, 0]]
export function program(r, targets, size) {
  let code = "", depth = 0
  const op = (o) => { code += b1(o) }
  const push = (h) => { code += b1(0x5f + h.length / 2) + h; depth++ }
  const small = () => push(b1(r.int(r.next() < 0.1 ? 256 : 96)))
  const value = () => r.next() < 0.5 ? push(r.pick(EDGE)) : push(r.hexOf(1 + r.int(32)))
  const call = () => {
    const kind = r.pick([0xf1, 0xf1, 0xf2, 0xf4, 0xfa])
    small(); small(); small(); small()
    if (kind === 0xf1 || kind === 0xf2) push(r.next() < 0.7 ? "00" : b1(r.int(4)))
    push(r.pick(targets).slice(2)); r.next() < 0.6 ? op(0x5a) || depth++ : push(r.hexOf(2))
    op(kind); depth -= kind === 0xf1 || kind === 0xf2 ? 6 : 5
  }
  for (let i = 0; i < size; i++) {
    const p = r.next()
    if (depth < 3 || p < 0.12) value()
    else if (p < 0.5) { const [o, pops] = r.pick(PURE); if (depth >= pops) { op(o); depth += 1 - pops } }
    else if (p < 0.56) { op(0x80 + r.int(Math.min(16, depth))); depth++ }
    else if (p < 0.61) op(0x90 + r.int(Math.min(16, depth - 1)))
    else if (p < 0.66) { op(0x50); depth-- }
    else if (p < 0.72) { small(); op(r.pick([0x52, 0x53])); depth -= 2 }
    else if (p < 0.75) { small(); op(0x51) }
    else if (p < 0.78) { small(); small(); op(0x20); depth-- }
    else if (p < 0.83) { push(b1(r.int(5))); op(r.pick([0x55, 0x55, 0x5d])); depth -= 2 }
    else if (p < 0.86) { small(); small(); small(); op(r.pick([0x37, 0x39, 0x5e])); depth -= 3 }
    else if (p < 0.88) { push(b1(r.int(33))); push("00"); small(); op(0x3e); depth -= 3 }
    else if (p < 0.91) { const t = Math.min(depth, r.int(5)); small(); small(); op(0xa0 + t); depth -= 2 + t }
    else if (p < 0.96) call()
    else if (p < 0.98) { small(); small(); push(b1(r.int(2))); op(0xf0); depth -= 2 }
    else { small(); small(); push("00"); op(0xf5); depth -= 2 - 0; if (depth < 0) depth = 0 }
  }
  const keep = Math.min(depth, 6)
  for (let i = 0; i < keep; i++) code += "60" + b1(i * 32) + "52"
  return "0x" + code + "60" + b1(keep * 32) + "6000" + b1(r.pick([0xf3, 0xf3, 0xf3, 0xfd]))
}
