// Runs the published ZEVM reactor off the main thread, so a slow call never
// blocks scrolling and a stuck one can be ended by terminating the worker.
import { createWasmBackend } from "./engine/browser.js";
import { createSession } from "./engine.mjs";

async function load() {
  const url = new URL("./engine/zevm.wasm", import.meta.url);
  const response = await fetch(url);
  if (!response.ok) throw new Error(`Engine download failed with HTTP ${response.status}`);
  const streamed = response.headers.get("content-type")?.startsWith("application/wasm");
  const wasm = streamed
    ? await WebAssembly.compileStreaming(response)
    : await WebAssembly.compile(await response.arrayBuffer());
  return createSession(createWasmBackend, wasm);
}

const ready = load();
ready.then(() => postMessage({ ready: true }), () => {});

// Requests share one chain, so they run strictly in the order they arrive.
let tail = Promise.resolve();
onmessage = ({ data: { id, op, args } }) => {
  tail = tail.then(async () => {
    try {
      const session = await ready;
      postMessage({ id, value: await session[op](...args) });
    } catch (error) {
      postMessage({ id, error: error?.message ?? String(error) });
    }
  });
};
