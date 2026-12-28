import { fetchExchange } from "./browser-fetch.js";
import { nodeConfigJson } from "./node-config.js";

// Each backend owns its reactor and linear memory.
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const defaultFetch = (...args) => globalThis.fetch(...args);

// `defaultAsset` is fetched next to this module when the caller passes no `wasm`.
async function instantiate(wasm, fetcher, defaultAsset) {
  if (wasm === undefined) {
    const wasmURL = new URL(defaultAsset, import.meta.url);
    const response = await fetcher(wasmURL);
    if (!response.ok) throw new Error(`Failed to fetch ZEVM wasm (HTTP ${response.status})`);
    wasm = await response.arrayBuffer();
  }

  let api;
  const memory = () => new DataView(api.memory.buffer);
  const wasi = {
    clock_time_get(id, _precision, out) {
      if (id !== 0 && id !== 1) return 28; // EINVAL
      const ns = id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.floor(performance.now() * 1e6));
      memory().setBigUint64(out, ns, true);
      return 0;
    },
    // Browser instances have no open files or preopened directories.
    fd_close: () => 8,
    fd_fdstat_get: () => 8,
    fd_filestat_get: () => 8,
    fd_pwrite: () => 8,
    fd_prestat_get: () => 8,
    fd_prestat_dir_name: () => 8,
    fd_read: () => 8,
    fd_seek: () => 8,
    path_open: () => 8,
    fd_write(fd, vec, count, out) {
      if (fd !== 1 && fd !== 2) return 8;
      const view = memory();
      let total = 0;
      for (let i = 0; i < count; i++) total += view.getUint32(vec + i * 8 + 4, true);
      view.setUint32(out, total, true);
      return 0;
    },
    proc_exit(status) { throw new Error(`ZEVM exited with status ${status}`); },
  };
  // Let the engine recognize precompiled modules even when they come from another window.
  const result = await WebAssembly.instantiate(wasm, {
    wasi_snapshot_preview1: wasi,
    env: { js_opcode_callback: () => 0, js_precompile_callback: () => 0 },
  });
  // Bytes yield { module, instance } while a module yields the instance directly.
  api = (result.instance ?? result).exports;
  api._initialize();
  return api;
}

function reactorMemory(api) {
  const memory = () => new DataView(api.memory.buffer);
  function alloc(length) {
    if (!Number.isSafeInteger(length) || length <= 0 || length > 0x7fffffff) {
      throw new RangeError("Invalid ZEVM allocation length");
    }
    const ptr = api.zevm_alloc(length);
    if (!ptr) throw new Error("ZEVM allocation failed");
    return ptr >>> 0;
  }

  let scratchPtr = 0;
  let scratchCap = 0;
  function ensureScratch(minBytes) {
    if (scratchPtr && minBytes <= scratchCap) return;
    const nextCap = Math.max(4096, minBytes);
    const nextPtr = alloc(nextCap);
    if (scratchPtr) api.zevm_free(scratchPtr, scratchCap);
    scratchPtr = nextPtr;
    scratchCap = nextCap;
  }

  function withBytes(bytes, callback) {
    if (bytes.length === 0) return callback(0, 0);
    const ptr = alloc(bytes.length);
    try {
      new Uint8Array(api.memory.buffer, ptr, bytes.length).set(bytes);
      return callback(ptr, bytes.length);
    } finally {
      api.zevm_free(ptr, bytes.length);
    }
  }

  function withInput(json, callback) {
    // The first two aligned u32s hold the output pointer and length.
    const maxInputBytes = json.length * 3;
    ensureScratch(8 + maxInputBytes);
    const input = scratchPtr + 8;
    const { written } = encoder.encodeInto(json, new Uint8Array(api.memory.buffer, input, maxInputBytes));
    return callback(input, written);
  }

  function invoke(callback) {
    ensureScratch(8);
    memory().setBigUint64(scratchPtr, 0n, true);
    const status = callback(scratchPtr, scratchPtr + 4);
    const view = memory();
    const ptr = view.getUint32(scratchPtr, true);
    const length = view.getUint32(scratchPtr + 4, true);
    if (!ptr) return { status, value: length === 0 ? null : "" };
    try {
      if (length === 0) return { status, value: "" };
      return { status, value: decoder.decode(new Uint8Array(api.memory.buffer, ptr, length)) };
    } finally {
      api.zevm_node_free_response(ptr, length);
    }
  }

  function close() {
    if (scratchPtr) api.zevm_free(scratchPtr, scratchCap);
    scratchPtr = 0;
    scratchCap = 0;
    api = undefined;
  }

  return { withBytes, withInput, invoke, close };
}

function requireSuccess(result, operation) {
  if (result.status !== 0) {
    throw new Error(`ZEVM ${operation} failed: ${result.value ?? `status ${result.status}`}`);
  }
  return result.value;
}

const PENDING = 2;

// Answers each pending upstream request with `fetchExchange` until the
// reactor finishes the operation.
async function drainSteps(api, memory, handle, fetcher, signal, descriptor, label) {
  let value = descriptor;
  while (true) {
    const response = await fetchExchange(fetcher, JSON.parse(value), signal);
    signal.throwIfAborted();
    const headers = encoder.encode(JSON.stringify(response.headers));
    const accepted = memory.withBytes(headers, (hp, hl) => memory.withBytes(response.body, (bp, bl) =>
      api.zevm_node_respond(handle(), response.status, hp, hl, bp, bl)));
    requireSuccess({ status: accepted }, "upstream response transfer");
    const step = memory.invoke((out, size) => api.zevm_node_step(handle(), out, size));
    if (step.status !== PENDING) return requireSuccess(step, label);
    value = step.value;
  }
}

export async function createWasmBackend(options = {}) {
  const { fetch: fetcher = defaultFetch, wasm } = options;
  if (typeof fetcher !== "function") throw new TypeError("fetch must be a function");
  const config = encoder.encode(nodeConfigJson(options) + "\0");
  let api = await instantiate(wasm, fetcher, "./zevm.wasm");
  const memory = reactorMemory(api);
  let handle = memory.withBytes(config, (ptr) => api.zevm_node_create(ptr));
  if (!handle) throw new Error("ZEVM initialization failed");
  // Reactors built before the step ABI only run requests synchronously.
  const stepped = typeof api.zevm_node_begin === "function";
  const lifecycle = new AbortController();
  const current = () => {
    if (!handle) throw new Error("ZEVM backend is closed");
    return handle;
  };
  let inflight = 0;
  let tail = Promise.resolve();

  // Runs requests in order once any request is waiting on upstream fetches.
  function schedule(task) {
    inflight += 1;
    // Settle the count before the caller's await resumes.
    const run = tail.then(task).finally(() => { inflight -= 1; });
    tail = run.catch(() => undefined);
    return run;
  }

  // Returns the response, or the descriptor of the first upstream fetch.
  function start(json) {
    lifecycle.signal.throwIfAborted();
    if (!stepped) {
      return memory.withInput(json, (ptr, length) =>
        memory.invoke((out, size) => api.zevm_node_rpc(current(), ptr, length, out, size)));
    }
    const begun = memory.withInput(json, (ptr, length) => api.zevm_node_begin(current(), ptr, length));
    requireSuccess({ status: begun }, "RPC start");
    return memory.invoke((out, size) => api.zevm_node_step(current(), out, size));
  }

  function finish(step) {
    if (step.status !== PENDING) return requireSuccess(step, "RPC");
    return drainSteps(api, memory, current, fetcher, lifecycle.signal, step.value, "RPC");
  }

  return {
    // Synchronous unless the request needs upstream fork data, or an earlier
    // request is still fetching; then it returns a promise.
    rpc(json) {
      current();
      if (typeof json !== "string") throw new TypeError("rpc expects a JSON string");
      if (inflight > 0) return schedule(() => finish(start(json)));
      const step = start(json);
      if (step.status !== PENDING) return requireSuccess(step, "RPC");
      return schedule(() => finish(step));
    },
    close() {
      if (!handle) return;
      const node = handle;
      handle = 0;
      lifecycle.abort(new Error("ZEVM backend is closed"));
      memory.close();
      api.zevm_node_destroy(node);
      api = undefined;
    },
  };
}

function endpointList(value, option) {
  // A comma inside a URL can be literal. In a string, split at the start of
  // the next absolute URL. Use an array to delimit URLs explicitly.
  const entries = typeof value === "string" ? value.split(/,\s*(?=[a-z][a-z\d+.-]*:\/\/)/i) : value;
  if (!Array.isArray(entries) || entries.length === 0 || entries.length > 8) {
    throw new TypeError(`${option} must contain one to eight HTTP(S) URLs`);
  }
  return Array.from(entries, (entry) => {
    if (typeof entry !== "string") throw new TypeError(`${option} must contain HTTP(S) URL strings`);
    const url = new URL(entry);
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password || url.href.includes("#")) {
      throw new TypeError(`${option} must contain HTTP(S) URLs without credentials or fragments`);
    }
    if (url.hostname.includes(",")) throw new TypeError(`${option} must contain valid endpoint hostnames`);
    return url.href.replaceAll(",", "%2C");
  }).join(",");
}

export async function createWasmLightClient({
  network = "mainnet",
  consensusRpcUrl,
  executionRpcUrl,
  checkpoint,
  fetch: fetcher = defaultFetch,
  wasm,
} = {}) {
  if (!["mainnet", "sepolia", "holesky", "hoodi"].includes(network)) {
    throw new RangeError("Unsupported ZEVM light-client network");
  }
  if (checkpoint !== undefined && (typeof checkpoint !== "string" || !/^0x[0-9a-f]{64}$/i.test(checkpoint))) {
    throw new TypeError("checkpoint must be a 0x-prefixed 32-byte hash");
  }
  if (typeof fetcher !== "function") throw new TypeError("fetch must be a function");
  const consensus = endpointList(consensusRpcUrl, "consensusRpcUrl");
  const execution = endpointList(executionRpcUrl, "executionRpcUrl");
  const config = encoder.encode(JSON.stringify({
    network,
    consensus_rpc_url: consensus,
    execution_rpc_url: execution,
    checkpoint: checkpoint?.toLowerCase(),
  }) + "\0");

  // zevm-light.wasm carries only light mode; a caller-supplied zevm.wasm also works.
  let api = await instantiate(wasm, fetcher, "./zevm-light.wasm");
  if (typeof api.zevm_light_create !== "function") throw new Error("ZEVM WASM lacks the light-client ABI");
  const memory = reactorMemory(api);
  let handle = memory.withBytes(config, (ptr) => api.zevm_light_create(ptr));
  if (!handle) throw new Error("ZEVM light-client initialization failed");
  const lifecycle = new AbortController();
  let queue = Promise.resolve();

  function status() {
    lifecycle.signal.throwIfAborted();
    const result = memory.invoke((out, size) => api.zevm_light_status_json(handle, out, size));
    const response = JSON.parse(requireSuccess(result, "light-client status"));
    if (response.error) throw new Error(response.error.message);
    return response.result;
  }

  async function run(action, json) {
    lifecycle.signal.throwIfAborted();
    const now = BigInt(Math.floor(Date.now() / 1000));
    const started = memory.withInput(json, (ptr, length) => api.zevm_light_begin(handle, action, now, ptr, length));
    requireSuccess({ status: started }, "light-client operation start");
    while (true) {
      const step = memory.invoke((out, size) => api.zevm_light_step(handle, out, size));
      if (step.status !== 2) {
        const value = requireSuccess(step, action === 1 ? "light sync" : "light RPC");
        return action === 1 ? status() : value;
      }
      const request = JSON.parse(step.value);
      const response = await fetchExchange(fetcher, request, lifecycle.signal);
      lifecycle.signal.throwIfAborted();
      const headers = encoder.encode(JSON.stringify(response.headers));
      const accepted = memory.withBytes(headers, (hp, hl) => memory.withBytes(response.body, (bp, bl) =>
        api.zevm_light_respond(handle, response.status, hp, hl, bp, bl)));
      requireSuccess({ status: accepted }, "upstream response transfer");
    }
  }

  function enqueue(action, json) {
    const next = queue.then(() => run(action, json));
    queue = next.then(() => undefined, () => undefined);
    return next;
  }

  return {
    sync() {
      return enqueue(1, "");
    },
    status,
    async rpc(json) {
      if (typeof json !== "string") throw new TypeError("rpc expects a JSON string");
      return enqueue(2, json);
    },
    close() {
      if (!handle) return;
      const client = handle;
      handle = 0;
      lifecycle.abort(new Error("ZEVM light client is closed"));
      memory.close();
      api.zevm_light_destroy(client);
      api = undefined;
    },
  };
}
