// Reads the glibc floor and page-size reach of a Linux ELF64 addon without
// loading it, so a compatibility failure can be explained before dlopen.
import { readFileSync } from "node:fs";

const PT_LOAD = 1, PT_DYNAMIC = 2;
const DT = { NEEDED: 1n, STRTAB: 5n, SYMTAB: 6n, VERSYM: 0x6ffffff0n, VERNEED: 0x6ffffffen, VERNEEDNUM: 0x6fffffffn };
const MACHINES = { 62: "x64", 183: "arm64" };

export function compareVersions(a, b) {
  const x = a.split(".").map(Number), y = b.split(".").map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] ?? 0) - (y[i] ?? 0);
    if (d) return Math.sign(d);
  }
  return 0;
}

export function inspectAddon(input) {
  const b = typeof input === "string" ? readFileSync(input) : input;
  if (b.length < 64 || b.readUInt32BE(0) !== 0x7f454c46 || b[4] !== 2 || b[5] !== 1) {
    throw new Error("not a little-endian ELF64 file");
  }
  const u64 = (at) => Number(b.readBigUInt64LE(at));
  const segments = [];
  for (let i = 0, at = u64(32), size = b.readUInt16LE(54); i < b.readUInt16LE(56); i++, at += size) {
    segments.push({ type: b.readUInt32LE(at), offset: u64(at + 8), vaddr: u64(at + 16), filesz: u64(at + 32), align: u64(at + 48) });
  }
  const loads = segments.filter((s) => s.type === PT_LOAD);
  const file = (vaddr) => {
    const s = loads.find((l) => vaddr >= l.vaddr && vaddr < l.vaddr + l.filesz);
    if (!s) throw new Error("ELF address outside file-backed segments");
    return vaddr - s.vaddr + s.offset;
  };
  const dynamic = segments.find((s) => s.type === PT_DYNAMIC);
  if (!dynamic) throw new Error("ELF file has no dynamic section");
  const tags = new Map(), neededAt = [];
  for (let at = dynamic.offset; at < dynamic.offset + dynamic.filesz; at += 16) {
    const tag = b.readBigInt64LE(at);
    if (tag === 0n) break;
    if (tag === DT.NEEDED) neededAt.push(u64(at + 8));
    else tags.set(tag, u64(at + 8));
  }
  const strtab = file(tags.get(DT.STRTAB));
  const str = (offset) => b.toString("latin1", strtab + offset, b.indexOf(0, strtab + offset));

  const requirements = [];
  if (tags.has(DT.VERNEED)) {
    let need = file(tags.get(DT.VERNEED));
    for (let i = 0; i < tags.get(DT.VERNEEDNUM); i++) {
      const library = str(b.readUInt32LE(need + 4));
      let aux = need + b.readUInt32LE(need + 8);
      for (let j = 0; j < b.readUInt16LE(need + 2); j++) {
        requirements.push({
          library, version: str(b.readUInt32LE(aux + 8)), index: b.readUInt16LE(aux + 6) & 0x7fff,
          // VER_FLG_WEAK: ld.so only warns. A weak *symbol* does not set it.
          fatal: (b.readUInt16LE(aux + 4) & 2) === 0, symbols: [],
        });
        aux += b.readUInt32LE(aux + 12);
      }
      need += b.readUInt32LE(need + 12);
    }
  }
  if (requirements.length && tags.has(DT.VERSYM)) {
    // LLD lays .gnu.version straight after .dynsym's contents in file order,
    // so entries are walked until every version index has been resolved.
    const versym = file(tags.get(DT.VERSYM)), symtab = file(tags.get(DT.SYMTAB));
    const count = Math.floor((versym - symtab) / 24);
    const byIndex = new Map(requirements.map((r) => [r.index, r]));
    for (let i = 1; i < count; i++) {
      byIndex.get(b.readUInt16LE(versym + i * 2) & 0x7fff)?.symbols.push(str(b.readUInt32LE(symtab + i * 24)));
    }
  }
  const glibc = requirements.filter((r) => r.fatal && /^GLIBC_\d/.test(r.version)).map((r) => r.version.slice(6));
  return {
    arch: MACHINES[b.readUInt16LE(18)] ?? "unknown",
    needed: neededAt.map(str),
    glibcFloor: glibc.sort(compareVersions).at(-1) ?? null,
    maxPageSize: Math.min(...loads.map((l) => l.align)),
    requirements,
  };
}

/** Reasons this addon cannot be loaded on `host`; empty means none found. */
export function incompatibilities(addon, host) {
  const reasons = [];
  if (addon.arch !== host.arch) reasons.push(`addon is ${addon.arch}, host is ${host.arch}`);
  if (addon.glibcFloor && !host.glibc) reasons.push(`addon needs glibc ${addon.glibcFloor}, host libc is not glibc`);
  else if (addon.glibcFloor && compareVersions(host.glibc, addon.glibcFloor) < 0) {
    const symbols = addon.requirements
      .filter((r) => r.version.startsWith("GLIBC_") && compareVersions(r.version.slice(6), host.glibc) > 0)
      .flatMap((r) => r.symbols);
    reasons.push(`addon needs glibc ${addon.glibcFloor} (${symbols.join(", ")}), host has ${host.glibc}`);
  }
  if (host.pageSize && addon.maxPageSize % host.pageSize) {
    reasons.push(`addon segments align to ${addon.maxPageSize}, host pages are ${host.pageSize}`);
  }
  return reasons;
}

export function currentHost() {
  const header = process.report?.getReport?.().header ?? {};
  return { arch: process.arch, glibc: header.glibcVersionRuntime ?? null };
}
