// Minimal PE32+ reader for the x64 addon. Every offset is checked by Buffer's
// own bounds checks, so a truncated file throws instead of reading garbage.
const align = (n, to) => Math.ceil(n / to) * to;

export class Pe {
  constructor(bytes) {
    this.bytes = bytes;
    if (bytes.toString("latin1", 0, 2) !== "MZ") throw new Error("not a PE file");
    this.pe = bytes.readUInt32LE(0x3c);
    if (bytes.toString("latin1", this.pe, this.pe + 4) !== "PE\0\0") throw new Error("not a PE file");
    if (bytes.readUInt16LE(this.pe + 4) !== 0x8664) throw new Error("not an x64 PE file");
    this.optional = this.pe + 24;
    if (bytes.readUInt16LE(this.optional) !== 0x20b) throw new Error("not a PE32+ file");
    this.table = this.optional + bytes.readUInt16LE(this.pe + 20);
    this.sectionAlignment = bytes.readUInt32LE(this.optional + 32);
    this.fileAlignment = bytes.readUInt32LE(this.optional + 36);
  }

  get sections() {
    return Array.from({ length: this.bytes.readUInt16LE(this.pe + 6) }, (_, i) => {
      const at = this.table + i * 40;
      return {
        name: this.bytes.toString("latin1", at, at + 8).replace(/\0+$/, ""),
        size: this.bytes.readUInt32LE(at + 8),
        rva: this.bytes.readUInt32LE(at + 12),
        rawSize: this.bytes.readUInt32LE(at + 16),
        raw: this.bytes.readUInt32LE(at + 20),
        flags: this.bytes.readUInt32LE(at + 36),
      };
    });
  }

  directory(index) {
    const at = this.optional + 112 + index * 8;
    return { at, rva: this.bytes.readUInt32LE(at), size: this.bytes.readUInt32LE(at + 4) };
  }

  setDirectory(index, rva, size) {
    const { at } = this.directory(index);
    this.bytes.writeUInt32LE(rva, at);
    this.bytes.writeUInt32LE(size, at + 4);
  }

  offset(rva) {
    const section = this.sections.find((s) => rva >= s.rva && rva < s.rva + s.rawSize);
    if (!section) throw new Error(`RVA 0x${rva.toString(16)} is not backed by file data`);
    return section.raw + rva - section.rva;
  }

  u32(rva) { return this.bytes.readUInt32LE(this.offset(rva)); }
  slice(rva, size) { const at = this.offset(rva); return this.bytes.subarray(at, at + size); }
  string(rva) {
    const at = this.offset(rva);
    return this.bytes.toString("latin1", at, this.bytes.indexOf(0, at));
  }

  /** Statically imported modules, in file order. */
  imports() {
    const { rva } = this.directory(1);
    const result = [];
    for (let at = rva; rva && this.u32(at + 12) !== 0; at += 20) {
      const lookup = this.u32(at) || this.u32(at + 16);
      const entries = [];
      for (let i = 0; ; i++) {
        const value = this.bytes.readBigUInt64LE(this.offset(lookup + i * 8));
        if (value === 0n) break;
        const slot = this.u32(at + 16) + i * 8;
        entries.push(value >> 63n
          ? { value, slot, name: `#${value & 0xffffn}` }
          : { value, slot, name: this.string(Number(value) + 2) });
      }
      result.push({ dll: this.string(this.u32(at + 12)), lookup, thunk: this.u32(at + 16), nameRva: this.u32(at + 12), entries });
    }
    return result;
  }

  /** Named exports as { name: { rva, at } }; `at` is the file offset of the RVA. */
  exports() {
    const { rva } = this.directory(0);
    const result = {};
    if (!rva) return result;
    const functions = this.u32(rva + 28), names = this.u32(rva + 32), ordinals = this.u32(rva + 36);
    for (let i = 0; i < this.u32(rva + 24); i++) {
      const ordinal = this.bytes.readUInt16LE(this.offset(ordinals + i * 2));
      const at = this.offset(functions + ordinal * 4);
      result[this.string(this.u32(names + i * 4))] = { rva: this.bytes.readUInt32LE(at), at };
    }
    return result;
  }

  get imageEnd() {
    return Math.max(...this.sections.map((s) => align(s.rva + Math.max(s.size, s.rawSize), this.sectionAlignment)));
  }

  /** Returns a new Pe with `added` ({ name, rva, data, size, flags }) appended. */
  append(added) {
    const { fileAlignment, sectionAlignment } = this;
    const count = this.sections.length;
    const headerEnd = this.table + (count + added.length) * 40;
    const firstRaw = Math.min(...this.sections.filter((s) => s.rawSize).map((s) => s.raw));
    if (headerEnd > firstRaw) throw new Error("no header space for new sections");
    const start = align(this.bytes.length, fileAlignment);
    const parts = [this.bytes, Buffer.alloc(start - this.bytes.length)];
    let raw = start;
    const placed = added.map((s) => {
      const rawSize = align(s.data.length, fileAlignment);
      parts.push(s.data, Buffer.alloc(rawSize - s.data.length));
      const at = { ...s, raw: rawSize ? raw : 0, rawSize };
      raw += rawSize;
      return at;
    });
    const next = new Pe(Buffer.concat(parts));
    placed.forEach((s, i) => {
      const at = this.table + (count + i) * 40;
      next.bytes.fill(0, at, at + 40);
      next.bytes.write(s.name, at, 8, "latin1");
      [s.size, s.rva, s.rawSize, s.raw].forEach((v, j) => next.bytes.writeUInt32LE(v, at + 8 + j * 4));
      next.bytes.writeUInt32LE(s.flags, at + 36);
    });
    next.bytes.writeUInt16LE(count + added.length, this.pe + 6);
    next.bytes.writeUInt32LE(align(next.imageEnd, sectionAlignment), this.optional + 56);
    next.bytes.writeUInt32LE(0, this.optional + 64); // CheckSum: unchecked for user-mode DLLs
    return next;
  }
}
