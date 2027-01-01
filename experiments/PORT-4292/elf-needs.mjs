// node elf-needs.mjs <zevm.node>
// Prints what a 64-bit ELF addon needs from its host: libraries, symbol
// versions, and undefined symbols that carry no version (nothing in the file
// says which library provides them).
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

export function elfNeeds(file) {
  if (file.readUInt32BE(0) !== 0x7f454c46 || file[4] !== 2 || file[5] !== 1) throw new Error("not a 64-bit little-endian ELF file");
  const u64 = (at) => Number(file.readBigUInt64LE(at));
  const base = u64(40);
  const sections = Array.from({ length: file.readUInt16LE(60) }, (_, i) => {
    const at = base + i * file.readUInt16LE(58);
    return { type: file.readUInt32LE(at + 4), offset: u64(at + 24), size: u64(at + 32), link: file.readUInt32LE(at + 40) };
  });
  const text = (section, offset) => {
    const at = sections[section.link].offset + offset;
    return file.toString("latin1", at, file.indexOf(0, at));
  };
  const find = (type) => sections.find((section) => section.type === type);
  const libraries = [];
  const dynamic = find(6);
  for (let at = dynamic.offset; at < dynamic.offset + dynamic.size; at += 16) {
    if (u64(at) === 1) libraries.push(text(dynamic, u64(at + 8)));
  }
  const versions = {};
  const need = find(0x6ffffffe);
  for (let at = need?.offset; at !== undefined;) {
    const names = [];
    let aux = at + file.readUInt32LE(at + 8);
    for (let i = file.readUInt16LE(at + 2); i > 0; i--) {
      names.push(text(need, file.readUInt32LE(aux + 8)));
      aux += file.readUInt32LE(aux + 12);
    }
    versions[text(need, file.readUInt32LE(at + 4))] = names.sort();
    const next = file.readUInt32LE(at + 12);
    at = next ? at + next : undefined;
  }
  const symbols = find(11);
  const versym = find(0x6fffffff);
  const unversioned = [];
  for (let i = 1; i < symbols.size / 24; i++) {
    const at = symbols.offset + i * 24;
    if (file.readUInt16LE(at + 6) === 0 && versym && file.readUInt16LE(versym.offset + i * 2) < 2) {
      const name = text(symbols, file.readUInt32LE(at));
      if (!name.startsWith("napi_")) unversioned.push(name);
    }
  }
  return { libraries, versions, unversioned };
}
if (process.argv[1] === fileURLToPath(import.meta.url)) console.log(JSON.stringify(elfNeeds(readFileSync(process.argv[2])), null, 2));
