// One documentation session: a local ZEVM chain plus the requests that built it.
import { judge } from "./snippets.mjs";

const offline = async () => { throw new Error("Upstream requests are disabled in the docs"); };

export async function createSession(createWasmBackend, wasm) {
  const open = () => createWasmBackend({ wasm, fetch: offline });
  let node = await open();
  let transcript = [];

  const send = async (target, text) => {
    const raw = await target.rpc(text);
    return raw === null ? null : JSON.parse(raw);
  };
  const runFresh = async (prelude, text) => {
    const scratch = await open();
    try {
      for (const step of prelude) await send(scratch, step);
      return await send(scratch, text);
    } finally { scratch.close(); }
  };

  async function run(text, documented) {
    const started = performance.now();
    const response = await send(node, text);
    const ms = performance.now() - started;
    transcript.push(text);
    return { response, ms, steps: transcript.length, verdict: await judge(text, response, documented, runFresh) };
  }
  async function reset() {
    node.close();
    node = await open();
    transcript = [];
  }
  return {
    run,
    reset,
    transcript: () => [...transcript],
    /** Rebuilds a recorded session and says whether its last answer is the same. */
    async replay(requests, expected) {
      await reset();
      let last = null;
      for (const text of requests) last = (await run(text)).response;
      return { response: last, steps: requests.length, identical: JSON.stringify(last) === expected };
    },
    close: () => node.close(),
  };
}
