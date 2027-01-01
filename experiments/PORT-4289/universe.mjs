// Universe images: capture a running ZEVM node (accounts, blocks, receipts,
// logs, pending transactions, snapshots, filters) as one portable byte string
// and reopen it any number of times, on any OS and CPU that runs WebAssembly.
//
// It drives the zevm.wasm already published inside @evmts/zevm, so it needs no
// platform package. A reactor at rest keeps all of its state in linear memory:
// its only mutable global is the stack pointer, which is back at its initial
// value between calls. An image is therefore the set of 4 KiB pages that differ
// from a newly instantiated module.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { setFlagsFromString } from "node:v8";
import { gunzipSync, gzipSync } from "node:zlib";

const PAGE = 4096;
const WASM_PAGE = 65536;
const MAGIC = "ZEVMIMG1";
const PENDING = 2;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

/** Rejects a module whose state could live outside linear memory. */
export function assertCapturable(bytes) {
  let at = 8;
  const leb = () => {
    let value = 0;
    let scale = 1;
    for (;;) {
      const byte = bytes[at++];
      value += (byte & 0x7f) * scale;
      if (byte < 0x80) return value;
      scale *= 128;
    }
  };
  while (at < bytes.length) {
    const id = bytes[at++];
    const size = leb();
    const end = at + size;
    if (id === 6) {
      const count = leb();
      // valtype i32 (0x7f), mutable (0x01): the shadow-stack pointer.
      if (count !== 1 || bytes[at] !== 0x7f || bytes[at + 1] !== 1) {
        throw new Error(`wasm has ${count} globals; an image can only cover the stack pointer`);
      }
    }
    if (id === 8) throw new Error("wasm has a start function; an image cannot be restored over it");
    at = end;
  }
}

/**
 * Compiles the module once. The result can be posted to worker threads.
 * `shortLived` suits a process that runs a few calls and exits: V8 otherwise
 * starts optimizing the interpreter loop and holds process exit until that
 * background job ends. The setting applies to all wasm in the process.
 */
export function loadEngine(wasmPath, { shortLived = false } = {}) {
  if (shortLived && !process.versions.bun) setFlagsFromString("--wasm-tiering-budget=1300000000");
  const bytes = readFileSync(wasmPath);
  assertCapturable(bytes);
  return { module: new WebAssembly.Module(bytes), digest: sha256(bytes) };
}

function instantiate(engine, clockBase) {
  const started = performance.now();
  let api;
  const view = () => new DataView(api.memory.buffer);
  const badDescriptor = () => 8;
  const wasi = {
    clock_time_get(id, _precision, out) {
      if (id > 1) return 28;
      // Monotonic time continues from the captured value, so it never runs
      // backwards when an image moves to a machine with less uptime.
      const ns = id === 0
        ? BigInt(Date.now()) * 1_000_000n
        : BigInt(Math.floor((clockBase + performance.now() - started) * 1e6));
      view().setBigUint64(out, ns, true);
      return 0;
    },
    fd_write(_fd, vectors, count, out) {
      let total = 0;
      for (let i = 0; i < count; i += 1) total += view().getUint32(vectors + 8 * i + 4, true);
      view().setUint32(out, total, true);
      return 0;
    },
    proc_exit(code) { throw new Error(`reactor exited with ${code}`); },
  };
  const imports = {};
  for (const { module, name } of WebAssembly.Module.imports(engine.module)) {
    imports[module] ??= {};
    imports[module][name] = module === "env" ? () => 0 : wasi[name] ?? badDescriptor;
  }
  api = new WebAssembly.Instance(engine.module, imports).exports;
  return { api, now: () => clockBase + performance.now() - started };
}

class Universe {
  #engine;
  #api;
  #now;
  #node;
  #unusable = "";

  constructor(engine, instance, node) {
    this.#engine = engine;
    this.#api = instance.api;
    this.#now = instance.now;
    this.#node = node;
  }

  /** Dispatches one JSON-RPC string synchronously. Notifications return null. */
  rpc(request) {
    this.#check();
    const api = this.#api;
    const input = encoder.encode(request);
    const size = input.length + 8;
    const base = api.zevm_alloc(size) >>> 0;
    if (!base) throw new Error("reactor allocation failed");
    try {
      new Uint8Array(api.memory.buffer, base, 8).fill(0);
      new Uint8Array(api.memory.buffer, base + 8, input.length).set(input);
      if (api.zevm_node_begin(this.#node, base + 8, input.length) !== 0) throw new Error("RPC start failed");
      const status = api.zevm_node_step(this.#node, base, base + 4);
      const out = new DataView(api.memory.buffer, base, 8);
      const at = out.getUint32(0, true);
      const length = out.getUint32(4, true);
      const text = at ? decoder.decode(new Uint8Array(api.memory.buffer, at, length)) : null;
      if (at) api.zevm_node_free_response(at, length);
      if (status === PENDING) throw new Error("request needs upstream fork data, which this experiment does not fetch");
      if (status !== 0) throw new Error(`RPC failed: ${text}`);
      api.zevm_free(base, size);
      return text;
    } catch (error) {
      // A trap or an unfinished step leaves the stack pointer or the request
      // state unknown, so neither further calls nor a capture are safe.
      this.#unusable = error.message;
      throw error;
    }
  }

  /** Copies the state into an in-memory image. This universe keeps running. */
  capture() {
    this.#check();
    const memory = Buffer.from(this.#api.memory.buffer);
    const fresh = Buffer.from(instantiate(this.#engine, 0).api.memory.buffer);
    const zero = Buffer.alloc(PAGE);
    const runs = [];
    for (let at = 0; at < memory.length; at += PAGE) {
      const page = memory.subarray(at, at + PAGE);
      const before = at < fresh.length ? fresh.subarray(at, at + PAGE) : zero;
      if (page.equals(before)) continue;
      const last = runs.at(-1);
      if (last && last[0] + last[1] === at) last[1] += PAGE;
      else runs.push([at, PAGE]);
    }
    const data = new Uint8Array(new SharedArrayBuffer(runs.reduce((sum, run) => sum + run[1], 0)));
    let offset = 0;
    for (const [at, length] of runs) {
      data.set(memory.subarray(at, at + length), offset);
      offset += length;
    }
    return { engine: this.#engine.digest, node: this.#node, size: memory.length, clock: this.#now(), runs, data };
  }

  close() {
    if (this.#api && !this.#unusable) this.#api.zevm_node_destroy(this.#node);
    this.#api = undefined;
  }

  #check() {
    if (!this.#api) throw new Error("universe is closed");
    if (this.#unusable) throw new Error(`universe is unusable after: ${this.#unusable}`);
  }
}

/** Starts a new node. `config` is the `zevm_node_create` JSON object. */
export function createUniverse(engine, config = { chain_id: 31337 }) {
  const instance = instantiate(engine, performance.now());
  const { api } = instance;
  api._initialize();
  const text = encoder.encode(`${JSON.stringify(config)}\0`);
  const at = api.zevm_alloc(text.length) >>> 0;
  new Uint8Array(api.memory.buffer, at, text.length).set(text);
  const node = api.zevm_node_create(at);
  api.zevm_free(at, text.length);
  if (!node) throw new Error("node creation failed");
  return new Universe(engine, instance, node);
}

/** Opens an independent universe from an image. The image is not modified. */
export function openUniverse(engine, image) {
  if (image.engine !== engine.digest) {
    throw new Error(`image was captured by engine ${image.engine.slice(0, 12)}, not ${engine.digest.slice(0, 12)}`);
  }
  const instance = instantiate(engine, image.clock);
  const { memory } = instance.api;
  const missing = image.size - memory.buffer.byteLength;
  if (missing > 0) memory.grow(missing / WASM_PAGE);
  const target = new Uint8Array(memory.buffer);
  let offset = 0;
  for (const [at, length] of image.runs) {
    target.set(image.data.subarray(offset, offset + length), at);
    offset += length;
  }
  return new Universe(engine, instance, image.node);
}

/** Serializes an image for a file: magic, header length, header, gzip pages. */
export function encodeImage(image) {
  const { data, ...fields } = image;
  const header = Buffer.from(JSON.stringify({ ...fields, sha256: sha256(data) }));
  const prefix = Buffer.alloc(12);
  prefix.write(MAGIC, "latin1");
  prefix.writeUInt32LE(header.length, 8);
  return Buffer.concat([prefix, header, gzipSync(data, { level: 6 })]);
}

/** Parses and verifies a file image. Any mismatch throws. */
export function decodeImage(bytes) {
  const file = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (file.length < 12 || file.toString("latin1", 0, 8) !== MAGIC) throw new Error("not a ZEVM image");
  const end = 12 + file.readUInt32LE(8);
  if (end > file.length) throw new Error("image is truncated");
  let fields;
  let raw;
  try {
    fields = JSON.parse(file.toString("utf8", 12, end));
    raw = gunzipSync(file.subarray(end));
  } catch (error) {
    throw new Error(`image is damaged: ${error.message}`);
  }
  const { sha256: expected, ...image } = fields;
  if (sha256(raw) !== expected) throw new Error("image is damaged: page digest mismatch");
  if (!Array.isArray(image.runs) || !Number.isSafeInteger(image.size) || image.size % WASM_PAGE !== 0
    || typeof image.engine !== "string" || !Number.isFinite(image.clock) || !Number.isSafeInteger(image.node)) {
    throw new Error("image is damaged: invalid header");
  }
  let total = 0;
  let previous = 0;
  for (const [at, length] of image.runs) {
    if (!Number.isSafeInteger(at) || !Number.isSafeInteger(length) || at < previous || length <= 0
      || at + length > image.size) throw new Error("image is damaged: invalid page run");
    previous = at + length;
    total += length;
  }
  if (total !== raw.length) throw new Error("image is damaged: page count mismatch");
  const data = new Uint8Array(new SharedArrayBuffer(raw.length));
  data.set(raw);
  return { ...image, data };
}
