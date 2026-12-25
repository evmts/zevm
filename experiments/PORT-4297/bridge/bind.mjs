#!/usr/bin/env node
// Grafts bridge.dll into a win32-arm64 zevm.node so the result needs neither node.exe
// (by that name) nor VCRUNTIME140.dll. Original code and data bytes stay in place; only
// headers and the import slots of the two removed DLLs change.
//
//   node bind.mjs <zevm.node> <bridge.dll> <out.node>
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const DIR = { EXPORT: 0, IMPORT: 1, EXCEPTION: 3, SECURITY: 4, RELOC: 5, DELAY: 13 };
const REPLACED = new Set(["node.exe", "vcruntime140.dll"]);
const align = (n, a) => Math.ceil(n / a) * a;

export function parse(buf) {
  const pe = buf.readUInt32LE(0x3c);
  if (buf.toString("latin1", pe, pe + 4) !== "PE\0\0") throw new Error("not a PE image");
  if (buf.readUInt16LE(pe + 4) !== 0xaa64) throw new Error("not an ARM64 image");
  const opt = pe + 24;
  if (buf.readUInt16LE(opt) !== 0x20b) throw new Error("not PE32+");
  const table = opt + buf.readUInt16LE(pe + 20);
  const count = buf.readUInt16LE(pe + 6);
  const sections = Array.from({ length: count }, (_, i) => {
    const at = table + i * 40;
    return {
      name: buf.toString("latin1", at, at + 8).replace(/\0+$/, ""),
      vsize: buf.readUInt32LE(at + 8), rva: buf.readUInt32LE(at + 12),
      rawSize: buf.readUInt32LE(at + 16), raw: buf.readUInt32LE(at + 20),
      flags: buf.readUInt32LE(at + 36),
    };
  });
  const dir = (i) => ({ rva: buf.readUInt32LE(opt + 112 + i * 8), size: buf.readUInt32LE(opt + 116 + i * 8) });
  const offset = (rva) => {
    const s = sections.find((x) => rva >= x.rva && rva < x.rva + x.rawSize);
    if (!s) throw new Error(`RVA 0x${rva.toString(16)} has no file data`);
    return s.raw + rva - s.rva;
  };
  const text = (rva) => {
    const at = offset(rva);
    return buf.toString("latin1", at, buf.indexOf(0, at));
  };
  return {
    buf, pe, opt, table, sections, dir, offset, text,
    base: buf.readBigUInt64LE(opt + 24), entry: buf.readUInt32LE(opt + 16),
    sectionAlign: buf.readUInt32LE(opt + 32), fileAlign: buf.readUInt32LE(opt + 36),
    imageSize: buf.readUInt32LE(opt + 56), headerSize: buf.readUInt32LE(opt + 60),
  };
}

export function imports(image) {
  const { buf, offset, text } = image;
  if (!image.dir(DIR.IMPORT).rva) return [];
  const list = [];
  for (let at = offset(image.dir(DIR.IMPORT).rva); buf.readUInt32LE(at + 12); at += 20) {
    const descriptor = buf.subarray(at, at + 20);
    const iat = buf.readUInt32LE(at + 16);
    const lookup = offset(buf.readUInt32LE(at) || iat);
    const symbols = [];
    for (let i = 0; ; i++) {
      const v = buf.readBigUInt64LE(lookup + i * 8);
      if (v === 0n) break;
      symbols.push({ name: v >> 63n ? `#${v & 0xffffn}` : text(Number(v & 0x7fffffffn) + 2), slot: iat + i * 8 });
    }
    list.push({ dll: text(buf.readUInt32LE(at + 12)), descriptor, symbols });
  }
  return list;
}

export function exportsOf(image) {
  const { buf, offset, text } = image;
  const at = offset(image.dir(DIR.EXPORT).rva);
  const [functions, names, ordinals] = [28, 32, 36].map((o) => offset(buf.readUInt32LE(at + o)));
  return new Map(Array.from({ length: buf.readUInt32LE(at + 24) }, (_, i) => [
    text(buf.readUInt32LE(names + i * 4)),
    buf.readUInt32LE(functions + buf.readUInt16LE(ordinals + i * 2) * 4),
  ]));
}

function relocations(image) {
  const { rva, size } = image.dir(DIR.RELOC);
  if (!rva) return [];
  const { buf } = image, start = image.offset(rva), out = [];
  for (let at = start; at < start + size;) {
    const page = buf.readUInt32LE(at), bytes = buf.readUInt32LE(at + 4);
    if (bytes < 8) throw new Error("corrupt relocation block");
    for (let i = 8; i < bytes; i += 2) {
      const entry = buf.readUInt16LE(at + i);
      if (entry >> 12 === 0) continue; // padding
      if (entry >> 12 !== 10) throw new Error(`unsupported relocation type ${entry >> 12}`);
      out.push(page + (entry & 0xfff));
    }
    at += bytes;
  }
  return out;
}

function encodeRelocations(rvas) {
  const pages = new Map();
  for (const rva of [...new Set(rvas)].sort((a, b) => a - b)) {
    const page = rva - (rva % 4096);
    if (!pages.has(page)) pages.set(page, []);
    pages.get(page).push(0xa000 | (rva - page));
  }
  return Buffer.concat([...pages].map(([page, entries]) => {
    if (entries.length % 2) entries.push(0);
    const block = Buffer.alloc(8 + entries.length * 2);
    block.writeUInt32LE(page, 0);
    block.writeUInt32LE(block.length, 4);
    entries.forEach((e, i) => block.writeUInt16LE(e, 8 + i * 2));
    return block;
  }));
}

export function bind(addonBytes, bridgeBytes) {
  const addon = parse(Buffer.from(addonBytes)), bridge = parse(Buffer.from(bridgeBytes));
  const all = imports(addon);
  const removed = all.filter((d) => REPLACED.has(d.dll.toLowerCase()));
  const kept = all.filter((d) => !removed.includes(d));
  if (!removed.length) throw new Error("nothing to bind: addon has no node.exe or VCRUNTIME140.dll import");
  if (addon.dir(DIR.SECURITY).size) throw new Error("addon is signed; bind before signing");
  if (addon.dir(DIR.DELAY).rva) throw new Error("addon has delay imports; not supported");
  if (imports(bridge).length || relocations(bridge).length) throw new Error("bridge must have no imports or relocations");

  const provided = exportsOf(bridge);
  const missing = removed.flatMap((d) => d.symbols).filter((s) => !provided.has(s.name)).map((s) => s.name);
  if (missing.length) throw new Error(`bridge does not provide: ${missing.join(", ")}`);
  const kernel = kept.find((d) => d.dll.toLowerCase() === "kernel32.dll");
  const kernelSlot = (name) => {
    const s = kernel?.symbols.find((x) => x.name === name);
    if (!s) throw new Error(`addon does not import ${name}`);
    return s.slot;
  };

  const bridgeStart = Math.min(...bridge.sections.map((s) => s.rva));
  const delta = align(addon.imageSize, addon.sectionAlign) - bridgeStart;
  let nextRva = 0;
  const added = [];
  const add = (name, data, flags, vsize = data.length, rva = nextRva) => {
    added.push({ name, data, flags, vsize, rva });
    nextRva = align(rva + vsize, addon.sectionAlign);
    return rva;
  };
  // Relative distances between bridge sections are preserved, so its code needs no fixups.
  for (const s of bridge.sections) {
    const data = Buffer.alloc(s.rawSize);
    bridge.buf.copy(data, 0, s.raw, s.raw + s.rawSize);
    add(`.zb${s.name.slice(1, 6)}`, data, s.flags, s.vsize, s.rva + delta);
  }
  const config = provided.get("zevm_bridge_config");
  const home = bridge.sections.find((s) => config >= s.rva && config < s.rva + s.rawSize);
  if (!home) throw new Error("bridge config is not file-backed");
  const values = [kernelSlot("GetModuleHandleW"), kernelSlot("GetProcAddress"), addon.entry, 0];
  values.forEach((v, i) => added[bridge.sections.indexOf(home)].data.writeUInt32LE(v, config - home.rva + i * 4));

  // The removed DLLs' slots become ordinary relocated pointers. They are therefore valid
  // before any code in the image runs, TLS callbacks included.
  const slots = [];
  for (const s of removed.flatMap((d) => d.symbols)) {
    addon.buf.writeBigUInt64LE(addon.base + BigInt(provided.get(s.name) + delta), addon.offset(s.slot));
    slots.push(s.slot);
  }

  const pdata = addon.dir(DIR.EXCEPTION), extra = bridge.dir(DIR.EXCEPTION);
  const slice = (image, d) => Buffer.from(image.buf.subarray(image.offset(d.rva), image.offset(d.rva) + d.size));
  const extraUnwind = extra.size ? slice(bridge, extra) : Buffer.alloc(0);
  for (let i = 0; i < extraUnwind.length; i += 8) {
    extraUnwind.writeUInt32LE(extraUnwind.readUInt32LE(i) + delta, i);
    const info = extraUnwind.readUInt32LE(i + 4);
    if ((info & 3) === 0) extraUnwind.writeUInt32LE(info + delta, i + 4); // xdata RVA, not packed
  }
  const importTable = Buffer.concat([...kept.map((d) => d.descriptor), Buffer.alloc(20)]);
  const unwind = Buffer.concat([slice(addon, pdata), extraUnwind]);
  const pad = Buffer.alloc(align(importTable.length, 8) - importTable.length);
  const meta = add(".zbmeta", Buffer.concat([importTable, pad, unwind]), 0x40000040);
  const relocs = encodeRelocations([...relocations(addon), ...slots]);
  const relocRva = add(".zbreloc", relocs, 0x42000040);

  const { buf, pe, opt, table, sections } = addon;
  const total = sections.length + added.length;
  if (table + total * 40 > addon.headerSize) throw new Error("no room for section headers");
  if (buf.subarray(table + sections.length * 40, table + total * 40).some(Boolean)) throw new Error("section header slack is in use");
  const chunks = [buf, Buffer.alloc(align(buf.length, addon.fileAlign) - buf.length)];
  let raw = align(buf.length, addon.fileAlign);
  added.forEach((s, i) => {
    const rawSize = align(s.data.length, addon.fileAlign), at = table + (sections.length + i) * 40;
    buf.write(s.name.slice(0, 8), at, "latin1");
    buf.writeUInt32LE(s.vsize, at + 8);
    buf.writeUInt32LE(s.rva, at + 12);
    buf.writeUInt32LE(rawSize, at + 16);
    buf.writeUInt32LE(rawSize ? raw : 0, at + 20);
    buf.writeUInt32LE(s.flags, at + 36);
    chunks.push(s.data, Buffer.alloc(rawSize - s.data.length));
    raw += rawSize;
  });
  const setDir = (i, rva, size) => { buf.writeUInt32LE(rva, opt + 112 + i * 8); buf.writeUInt32LE(size, opt + 116 + i * 8); };
  buf.writeUInt16LE(total, pe + 6);
  buf.writeUInt32LE(provided.get("zevm_bridge_entry") + delta, opt + 16);
  buf.writeUInt32LE(nextRva, opt + 56);
  buf.writeUInt32LE(0, opt + 64); // checksum: unused for user-mode DLLs
  setDir(DIR.IMPORT, meta, importTable.length);
  setDir(DIR.EXCEPTION, meta + importTable.length + pad.length, unwind.length);
  setDir(DIR.RELOC, relocRva, relocs.length);
  return Buffer.concat(chunks);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [addon, bridge, out] = process.argv.slice(2);
  if (!out) throw new Error("usage: bind.mjs <zevm.node> <bridge.dll> <out.node>");
  const before = readFileSync(addon), after = bind(before, readFileSync(bridge));
  writeFileSync(out, after);
  const names = (b) => imports(parse(b)).map((d) => d.dll);
  const left = names(after);
  console.log(`removed: ${names(before).filter((d) => !left.includes(d)).join(", ")}`);
  console.log(`remaining: ${left.join(", ")}`);
  console.log(`size: ${before.length} -> ${after.length} (+${after.length - before.length})`);
}
