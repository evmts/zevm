// Runs the zevm.wasm that already ships inside @evmts/zevm, and treats a whole
// node (state, blocks, receipts, mempool, snapshots) as a value that can be
// copied in memory or written to a file. No FreeBSD-specific binary is loaded.
import { createHash } from "node:crypto";
import { closeSync, existsSync, fsyncSync, openSync, readFileSync, renameSync, writeSync } from "node:fs";
import { dirname, join } from "node:path";
import { gunzipSync, gzipSync } from "node:zlib";

const PAGE = 4096;
const WASM_PAGE = 65536;
const MAGIC = Buffer.from("ZEVMIMG1");
const MAX_IMAGE = 2 ** 31 - 1;
const ZERO = Buffer.alloc(PAGE);
const PENDING = 2;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const sha256 = (bytes) => createHash("sha256").update(bytes).digest();

/** Finds zevm.wasm in the nearest installed @evmts/zevm at or above `from`. */
export function findCore(from = process.cwd()) {
  if (process.env.ZEVM_WASM_PATH) return process.env.ZEVM_WASM_PATH;
  for (let dir = from; ; dir = dirname(dir)) {
    const file = join(dir, "node_modules", "@evmts", "zevm", "src", "zevm.wasm");
    if (existsSync(file)) return file;
    if (dir === dirname(dir)) throw new Error("zevm.wasm not found; install @evmts/zevm or set ZEVM_WASM_PATH");
  }
}

// An image captures linear memory only. That is the complete state only if the
// module's single mutable global is its stack pointer, which is back at its
// initial value whenever no call is running. Any other shape is refused.
export function assertImageable(bytes) {
  let at = 8;
  const u32 = () => {
    let value = 0, shift = 0, byte;
    do { byte = bytes[at++]; value += (byte & 127) * 2 ** shift; shift += 7; } while (byte & 128);
    return value;
  };
  while (at < bytes.length) {
    const id = bytes[at++];
    const size = u32();
    const end = at + size;
    if (id === 8) throw new Error("core has a start section");
    if (id === 6) {
      let mutable = 0;
      for (let count = u32(); count > 0; count--) {
        const type = bytes[at++];
        mutable += bytes[at++];
        if (type !== 0x7f || bytes[at++] !== 0x41) throw new Error("core has an unsupported global");
        while (bytes[at++] & 128);
        if (bytes[at++] !== 0x0b) throw new Error("core has an unsupported global initializer");
      }
      if (mutable !== 1) throw new Error(`core has ${mutable} mutable globals; expected only the stack pointer`);
    }
    at = end;
  }
}

export class Core {
  constructor(bytes) {
    assertImageable(bytes);
    this.id = sha256(bytes).toString("hex");
    this.module = new WebAssembly.Module(bytes);
    this.pristine = Buffer.from(this.instantiate().memory.buffer.slice(0));
  }
  static load(path = findCore()) { return new Core(readFileSync(path)); }

  instantiate() {
    let api;
    const view = () => new DataView(api.memory.buffer);
    const badf = () => 8;
    const wasi = {
      fd_write(fd, vec, count, out) {
        if (fd !== 1 && fd !== 2) return 8;
        let total = 0;
        for (let i = 0; i < count; i++) total += view().getUint32(vec + i * 8 + 4, true);
        view().setUint32(out, total, true);
        return 0;
      },
      clock_time_get(id, _precision, out) {
        if (id > 1) return 28;
        const now = id === 0 ? BigInt(Date.now()) * 1000000n : process.hrtime.bigint();
        view().setBigUint64(out, now, true);
        return 0;
      },
      proc_exit(code) { throw new Error(`core exited with ${code}`); },
    };
    for (const name of ["fd_close", "fd_fdstat_get", "fd_filestat_get", "fd_prestat_get", "fd_prestat_dir_name",
      "fd_pwrite", "fd_read", "fd_seek", "path_open"]) wasi[name] = badf;
    api = new WebAssembly.Instance(this.module, {
      wasi_snapshot_preview1: wasi,
      env: { js_opcode_callback: () => 0, js_precompile_callback: () => 0 },
    }).exports;
    return api;
  }

  /** Starts an empty chain. */
  boot({ chainId = 31337, hardfork } = {}) {
    const api = this.instantiate();
    api._initialize();
    const node = new Chain(this, api, 0);
    const config = encoder.encode(JSON.stringify({ chain_id: chainId, hardfork }) + "\0");
    node.handle = node.withBytes(config, (ptr) => api.zevm_node_create(ptr));
    if (!node.handle) throw new Error("ZEVM initialization failed: invalid configuration");
    return node;
  }

  /** Starts an independent node from an image. The image can be reused. */
  resume(image) {
    if (image.coreId !== this.id) {
      throw new Error(`image needs core ${image.coreId.slice(0, 12)}, this is ${this.id.slice(0, 12)}`);
    }
    const api = this.instantiate();
    const missing = image.size - api.memory.buffer.byteLength;
    if (missing > 0) api.memory.grow(missing / WASM_PAGE);
    const memory = new Uint8Array(api.memory.buffer);
    // Consecutive pages are copied together.
    const { pages, data } = image;
    for (let i = 0; i < pages.length;) {
      let run = 1;
      while (i + run < pages.length && pages[i + run] === pages[i] + run) run++;
      memory.set(data.subarray(i * PAGE, (i + run) * PAGE), pages[i] * PAGE);
      i += run;
    }
    return new Chain(this, api, image.handle);
  }
}

export class Chain {
  constructor(core, api, handle) {
    this.core = core;
    this.api = api;
    this.handle = handle;
  }
  live() {
    if (!this.api) throw new Error(this.fault ?? "chain is closed");
    return this.api;
  }
  withBytes(bytes, use) {
    const api = this.live();
    const ptr = api.zevm_alloc(bytes.length) >>> 0;
    if (!ptr) throw new Error("ZEVM allocation failed");
    try {
      new Uint8Array(api.memory.buffer, ptr, bytes.length).set(bytes);
      return use(ptr, bytes.length);
    } finally { api.zevm_free(ptr, bytes.length); }
  }
  step() {
    const api = this.api;
    const out = api.zevm_alloc(8) >>> 0;
    if (!out) throw new Error("ZEVM allocation failed");
    try {
      new DataView(api.memory.buffer).setBigUint64(out, 0n, true);
      const status = api.zevm_node_step(this.handle, out, out + 4);
      const view = new DataView(api.memory.buffer);
      const ptr = view.getUint32(out, true);
      const length = view.getUint32(out + 4, true);
      if (!ptr) return { status, value: null };
      const value = decoder.decode(new Uint8Array(api.memory.buffer, ptr, length));
      api.zevm_node_free_response(ptr, length);
      return { status, value };
    } finally { api.zevm_free(out, 8); }
  }

  /** Dispatches one JSON-RPC string. Notifications return null. */
  rpc(json) {
    if (typeof json !== "string" || json.length === 0) throw new TypeError("rpc expects a non-empty JSON string");
    const api = this.live();
    try {
      const begun = this.withBytes(encoder.encode(json), (ptr, length) => api.zevm_node_begin(this.handle, ptr, length));
      if (begun !== 0) throw new Error(`RPC start failed with status ${begun}`);
      let step = this.step();
      // This slice is offline: every upstream fetch is answered as a failed connection.
      while (step.status === PENDING) {
        const accepted = this.withBytes(encoder.encode("[]"), (ptr, length) =>
          api.zevm_node_respond(this.handle, 0, ptr, length, 0, 0));
        if (accepted !== 0) throw new Error(`upstream reply failed with status ${accepted}`);
        step = this.step();
      }
      if (step.status !== 0) throw new Error(`RPC failed: ${step.value ?? step.status}`);
      return step.value;
    } catch (error) {
      // A trap leaves the stack pointer and heap undefined, so never image it.
      this.api = undefined;
      this.fault = `chain stopped after a core fault: ${error.message}`;
      throw error;
    }
  }
  call(method, params = []) {
    const reply = JSON.parse(this.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
    if (reply.error) throw Object.assign(new Error(reply.error.message), { code: reply.error.code });
    return reply.result;
  }

  /** Copies this node as it is now. Only pages that differ from a fresh core are kept. */
  image() {
    const memory = Buffer.from(this.live().memory.buffer);
    const { pristine } = this.core;
    const pages = [];
    for (let at = 0; at < memory.length; at += PAGE) {
      const same = at < pristine.length
        ? memory.compare(pristine, at, at + PAGE, at, at + PAGE) === 0
        : memory.compare(ZERO, 0, PAGE, at, at + PAGE) === 0;
      if (!same) pages.push(at / PAGE);
    }
    const data = Buffer.allocUnsafeSlow(pages.length * PAGE);
    pages.forEach((page, i) => memory.copy(data, i * PAGE, page * PAGE, (page + 1) * PAGE));
    return { coreId: this.core.id, handle: this.handle, size: memory.length, pages: Uint32Array.from(pages), data };
  }
  close() {
    // Dropping the instance frees everything the node owns.
    this.api = undefined;
  }
}

// File layout: magic, sha256 of the rest, then gzip of
// core id (32) | handle u32 | memory size u32 | page count u32 | page numbers | page data.
// The digest detects damage. It does not authenticate who made the image.
export function encodeImage(image) {
  const head = Buffer.alloc(44 + image.pages.length * 4);
  head.write(image.coreId, 0, "hex");
  head.writeUInt32LE(image.handle, 32);
  head.writeUInt32LE(image.size, 36);
  head.writeUInt32LE(image.pages.length, 40);
  image.pages.forEach((page, i) => head.writeUInt32LE(page, 44 + i * 4));
  const body = gzipSync(Buffer.concat([head, image.data]), { level: 1 });
  return Buffer.concat([MAGIC, sha256(body), body]);
}

export function decodeImage(bytes) {
  if (bytes.length < 40 || !bytes.subarray(0, 8).equals(MAGIC)) throw new Error("not a ZEVM chain image");
  const packed = bytes.subarray(40);
  if (!sha256(packed).equals(bytes.subarray(8, 40))) throw new Error("chain image is damaged");
  const body = gunzipSync(packed, { maxOutputLength: MAX_IMAGE });
  if (body.length < 44) throw new Error("chain image is malformed");
  const size = body.readUInt32LE(36);
  const count = body.readUInt32LE(40);
  const start = 44 + count * 4;
  if (size % WASM_PAGE !== 0 || body.length !== start + count * PAGE) throw new Error("chain image is malformed");
  const pages = new Uint32Array(count);
  for (let i = 0; i < count; i++) {
    pages[i] = body.readUInt32LE(44 + i * 4);
    if ((pages[i] + 1) * PAGE > size || (i > 0 && pages[i] <= pages[i - 1])) throw new Error("chain image is malformed");
  }
  return { coreId: body.toString("hex", 0, 32), handle: body.readUInt32LE(32), size, pages, data: body.subarray(start) };
}

/** Replaces `path` atomically, so a crash leaves the old or the new image. */
export function saveImage(path, image) {
  const temporary = `${path}.${process.pid}.tmp`;
  const bytes = encodeImage(image);
  const fd = openSync(temporary, "w", 0o600);
  try {
    for (let at = 0; at < bytes.length;) at += writeSync(fd, bytes, at);
    fsyncSync(fd);
  } finally { closeSync(fd); }
  renameSync(temporary, path);
  const dir = openSync(dirname(path), "r");
  try { fsyncSync(dir); } finally { closeSync(dir); }
  return bytes.length;
}
export const loadImage = (path) => decodeImage(readFileSync(path));
