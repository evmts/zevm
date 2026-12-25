// One call that gives a working local node on every machine: the native addon when
// Windows will load it, otherwise the WebAssembly runtime already inside @evmts/zevm.
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

// The WebAssembly runtime has no files, Engine API or on-disk state, so asking for these
// must fail rather than quietly return a node that forgets its data.
const NATIVE_ONLY = ["datadir", "storageEngine", "cacheMb", "historyRetention", "era1Dir", "genesisAllocPath", "allowEngineMethods"];
const snake = (key) => key.replace(/[A-Z]/g, (c) => `_${c.toLowerCase()}`);

/**
 * @param {object} [options] the @evmts/zevm node options
 * @param {{ engine?: "auto" | "native" | "wasm", from?: string, onFallback?: (error: Error) => void }} [how]
 *   from: directory whose node_modules holds @evmts/zevm (default: the working directory)
 * @returns {Promise<{ engine: "native" | "wasm", fallbackReason?: Error,
 *   rpc(request: string): Promise<string | null>, close(): Promise<void> }>}
 */
export async function openNode(options = {}, { engine = "auto", from = process.cwd(), onFallback } = {}) {
  if (!["auto", "native", "wasm"].includes(engine)) throw new TypeError("engine must be auto, native or wasm");
  const resolve = createRequire(join(from, "noop.js")).resolve;
  let fallbackReason;
  if (engine !== "wasm") {
    let native;
    try {
      native = await import(pathToFileURL(resolve("@evmts/zevm")));
    } catch (error) {
      if (engine === "native") throw error;
      fallbackReason = error;
    }
    // Outside the try: a bad option is the caller's error, never a reason to switch engine.
    if (native) {
      const node = new native.NativeNode(options);
      return serialize("native", (request) => node.rpcAsync(request), () => node.close());
    }
  }
  const needs = NATIVE_ONLY.filter((key) => options[key] !== undefined || options[snake(key)] !== undefined);
  if (needs.length) {
    throw new Error(`${needs.join(", ")} need${needs.length > 1 ? "" : "s"} the native addon, which is not available`, { cause: fallbackReason });
  }
  if (fallbackReason) onFallback?.(fallbackReason);
  const [{ createWasmBackend }, wasm] = await Promise.all([
    import(pathToFileURL(resolve("@evmts/zevm/browser"))),
    readFile(resolve("@evmts/zevm/zevm.wasm")),
  ]);
  const backend = await createWasmBackend({ ...options, wasm });
  return serialize("wasm", (request) => backend.rpc(request), () => backend.close(), fallbackReason);
}

// Both engines take one request at a time; callers should not have to know that.
function serialize(engine, send, shut, fallbackReason) {
  let tail = Promise.resolve(), closed = false;
  const enqueue = (work) => {
    const result = tail.then(work);
    tail = result.catch(() => {});
    return result;
  };
  return {
    engine,
    fallbackReason,
    async rpc(request) {
      if (closed) throw new Error("node is closed");
      if (typeof request !== "string") throw new TypeError("rpc expects a JSON string");
      return enqueue(() => send(request));
    },
    async close() {
      if (closed) return;
      closed = true;
      await enqueue(shut);
    },
  };
}
