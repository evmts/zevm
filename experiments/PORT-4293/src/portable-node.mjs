// An execution node on the WebAssembly reactor already shipped in
// @evmts/zevm, plus whole-node images: freeze a warmed node, then resume it in
// another process, another worker or another CPU architecture.
//
// A reactor's complete state is its linear memory plus one mutable global (the
// shadow stack pointer, at its initial value whenever no call is running).
import { createHash } from "node:crypto";
import { brotliCompressSync, brotliDecompressSync, constants } from "node:zlib";
import { performance } from "node:perf_hooks";

const PAGE = 65536;
const BLOCK = 4096;
const MAGIC = Buffer.from("ZEVMIMG1");
const PENDING = 2;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const digest = (...parts) => {
  const h = createHash("sha256");
  for (const p of parts) h.update(p);
  return h.digest();
};

/** Counts mutable globals and start functions, which images do not capture. */
export function imageabilityProblems(wasm) {
  let at = 8;
  const uleb = () => {
    for (let value = 0, shift = 0; ; shift += 7) {
      const byte = wasm[at++];
      value += (byte & 127) * 2 ** shift;
      if (byte < 128) return value;
    }
  };
  const problems = [];
  while (at < wasm.length) {
    const id = wasm[at++], size = uleb(), end = at + size;
    if (id === 8) problems.push("module has a start function");
    if (id === 6) {
      const count = uleb();
      // Exactly one i32.const-initialized i32: the shadow stack pointer.
      const ok = count === 1 && wasm[at] === 0x7f && wasm[at + 1] === 1 && wasm[at + 2] === 0x41;
      if (!ok) problems.push(`module has ${count} globals beyond a lone stack pointer`);
    }
    at = end;
  }
  return problems;
}

/** Compiles a reactor once; share the result between nodes and workers. */
export async function compileRuntime(wasm) {
  const problems = imageabilityProblems(wasm);
  if (problems.length) throw new Error(`Reactor cannot be imaged: ${problems.join("; ")}`);
  return { module: await WebAssembly.compile(wasm), id: digest(wasm).toString("hex") };
}

function instantiate(module, clockBase) {
  let api;
  const view = () => new DataView(api.memory.buffer);
  const origin = performance.now();
  // Resumed nodes must not see monotonic time run backwards.
  const monotonic = () => clockBase + (performance.now() - origin);
  const closed = () => 8; // EBADF: the reactor has no files.
  const wasi = {
    clock_time_get(id, _precision, out) {
      if (id !== 0 && id !== 1) return 28;
      view().setBigUint64(out, id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.floor(monotonic() * 1e6)), true);
      return 0;
    },
    fd_write(fd, vectors, count, out) {
      if (fd !== 1 && fd !== 2) return 8;
      let total = 0;
      for (let i = 0; i < count; i++) total += view().getUint32(vectors + i * 8 + 4, true);
      view().setUint32(out, total, true);
      return 0;
    },
    proc_exit(status) { throw new Error(`ZEVM exited with status ${status}`); },
  };
  const env = {};
  for (const { module: from, name } of WebAssembly.Module.imports(module)) {
    if (from === "wasi_snapshot_preview1") wasi[name] ??= closed;
    else env[name] = () => 0;
  }
  api = new WebAssembly.Instance(module, { wasi_snapshot_preview1: wasi, env }).exports;
  return { api, view, monotonic };
}

export class PortableNode {
  #runtime; #api; #view; #monotonic; #handle; #scratch = 0; #capacity = 0; #usable = true;

  constructor(runtime, config = {}, image = undefined) {
    this.#runtime = runtime;
    const { api, view, monotonic } = instantiate(runtime.module, image?.clock ?? 0);
    this.#api = api; this.#view = view; this.#monotonic = monotonic;
    if (image) {
      // Clear first: instantiation wrote the module's pristine data segments,
      // and blocks that were zero when frozen are not stored. Grown pages are
      // already zero.
      new Uint8Array(api.memory.buffer).fill(0);
      const missing = image.pages - api.memory.buffer.byteLength / PAGE;
      if (missing > 0) api.memory.grow(missing);
      const memory = new Uint8Array(api.memory.buffer);
      for (const run of image.runs) memory.set(image.bytes.subarray(run.from, run.from + run.length), run.at);
      this.#handle = image.handle; this.#scratch = image.scratch; this.#capacity = image.capacity;
      return;
    }
    api._initialize();
    const bytes = encoder.encode(`${JSON.stringify({ chain_id: 31337, ...config })}\0`);
    const ptr = this.#alloc(bytes.length);
    new Uint8Array(api.memory.buffer, ptr, bytes.length).set(bytes);
    this.#handle = api.zevm_node_create(ptr);
    api.zevm_free(ptr, bytes.length);
    if (!this.#handle) throw new Error("ZEVM rejected the node configuration");
  }

  #alloc(length) {
    const ptr = this.#api.zevm_alloc(length);
    if (!ptr) throw new Error("ZEVM allocation failed");
    return ptr >>> 0;
  }

  #live() {
    if (!this.#handle) throw new Error("node is closed");
    if (!this.#usable) throw new Error("node stopped after a failed request");
    return this.#handle;
  }

  #take(call) {
    this.#view().setBigUint64(this.#scratch, 0n, true);
    const status = call(this.#scratch, this.#scratch + 4);
    const ptr = this.#view().getUint32(this.#scratch, true);
    const length = this.#view().getUint32(this.#scratch + 4, true);
    const value = ptr ? decoder.decode(new Uint8Array(this.#api.memory.buffer, ptr, length)) : null;
    if (ptr) this.#api.zevm_node_free_response(ptr, length);
    return { status, value };
  }

  /** Same contract as NativeNode.rpc for nodes without an upstream fork. */
  rpc(request) {
    const handle = this.#live();
    if (typeof request !== "string") throw new TypeError("rpc expects a JSON string");
    const room = request.length * 3 + 8;
    if (room > this.#capacity) {
      if (this.#scratch) this.#api.zevm_free(this.#scratch, this.#capacity);
      this.#capacity = Math.max(4096, room);
      this.#scratch = this.#alloc(this.#capacity);
    }
    // Any trap or host exception leaves the reactor in an unknown state.
    this.#usable = false;
    const target = new Uint8Array(this.#api.memory.buffer, this.#scratch + 8, this.#capacity - 8);
    const { written } = encoder.encodeInto(request, target);
    if (this.#api.zevm_node_begin(handle, this.#scratch + 8, written) !== 0) throw new Error("ZEVM RPC start failed");
    const { status, value } = this.#take((out, size) => this.#api.zevm_node_step(handle, out, size));
    if (status === PENDING) throw new Error("forked nodes need the asynchronous browser backend");
    if (status !== 0) throw new Error(`ZEVM RPC failed: ${value ?? status}`);
    this.#usable = true;
    return value;
  }

  /**
   * Freezes the whole node: chain, receipts, filters, snapshots, mempool and
   * impersonations. Anything secret inside the node is inside the image.
   */
  freeze() {
    const handle = this.#live();
    const memory = Buffer.from(this.#api.memory.buffer);
    const zero = Buffer.alloc(BLOCK);
    const runs = [];
    for (let at = 0; at < memory.length; at += BLOCK) {
      if (memory.compare(zero, 0, BLOCK, at, at + BLOCK) === 0) continue;
      const last = runs.at(-1);
      if (last && last.at + last.length === at) last.length += BLOCK;
      else runs.push({ at, length: BLOCK });
    }
    let from = 0;
    for (const run of runs) { run.from = from; from += run.length; }
    // A SharedArrayBuffer lets every worker restore from one copy.
    const bytes = Buffer.from(new SharedArrayBuffer(from));
    for (const run of runs) memory.copy(bytes, run.from, run.at, run.at + run.length);
    return {
      runtime: this.#runtime.id, pages: memory.length / PAGE, clock: this.#monotonic(),
      handle, scratch: this.#scratch, capacity: this.#capacity, runs, bytes,
    };
  }

  static thaw(runtime, image) {
    if (image.runtime !== runtime.id) throw new Error("image was frozen by a different ZEVM build");
    return new PortableNode(runtime, undefined, { ...image, bytes: Buffer.from(image.bytes.buffer, image.bytes.byteOffset, image.bytes.byteLength) });
  }

  close() {
    this.#handle = 0;
    this.#api = undefined;
  }
}

/** Image file: magic, sha256 of the rest, header length, JSON header, body. */
export function encodeImage(image) {
  const { bytes, ...meta } = image;
  const header = Buffer.from(JSON.stringify(meta));
  const size = Buffer.alloc(4);
  size.writeUInt32LE(header.length);
  const body = brotliCompressSync(bytes, {
    params: { [constants.BROTLI_PARAM_QUALITY]: 4, [constants.BROTLI_PARAM_SIZE_HINT]: bytes.length },
  });
  return Buffer.concat([MAGIC, digest(size, header, body), size, header, body]);
}

export function decodeImage(file) {
  if (file.length < 44 || !file.subarray(0, 8).equals(MAGIC)) throw new Error("not a ZEVM image");
  if (!digest(file.subarray(40)).equals(file.subarray(8, 40))) throw new Error("ZEVM image is corrupt or truncated");
  const end = 44 + file.readUInt32LE(40);
  const image = JSON.parse(file.toString("utf8", 44, end));
  const last = image.runs.at(-1);
  image.bytes = brotliDecompressSync(file.subarray(end), { maxOutputLength: last ? last.from + last.length : 1 });
  return image;
}
