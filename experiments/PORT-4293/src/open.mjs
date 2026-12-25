// Opens an execution node on whatever this machine can run: the platform
// addon when it is loadable, otherwise the bundled WebAssembly reactor.
import { createRequire } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { currentHost, incompatibilities, inspectAddon } from "./elf-floor.mjs";
import { PortableNode, compileRuntime } from "./portable-node.mjs";

/** `zevmDir`: the installed @evmts/zevm package. */
export async function openNode({ zevmDir, addonPath, config = {}, host = currentHost() }) {
  const require = createRequire(join(zevmDir, "package.json"));
  let addon = addonPath;
  const reasons = [];
  if (!addon) {
    const name = `@evmts/zevm-${process.platform}-${host.arch}-${host.glibc ? "gnu" : "musl"}`;
    try { addon = join(dirname(require.resolve(`${name}/package.json`)), "zevm.node"); }
    catch { reasons.push(`${name} is not installed`); }
  }
  if (addon && !existsSync(addon)) reasons.push(`${addon} does not exist`);
  else if (addon) {
    try { reasons.push(...incompatibilities(inspectAddon(addon), host)); }
    catch (error) { reasons.push(`${addon}: ${error.message}`); }
  }
  if (!reasons.length) {
    try {
      const native = require(addon);
      const handle = native.nodeCreate(JSON.stringify({ chain_id: 31337, ...config }));
      return {
        backend: "native", reasons,
        node: { rpc: (json) => native.nodeRpc(handle, json), close: () => native.nodeDestroy(handle) },
      };
    } catch (error) { reasons.push(error.message); }
  }
  for (const key of ["datadir", "fork_url"]) {
    // Never drop durability or upstream state silently.
    if (config[key] !== undefined) throw new Error(`${key} needs the native addon, which is unavailable: ${reasons.join("; ")}`);
  }
  const runtime = await compileRuntime(readFileSync(join(zevmDir, "src/zevm.wasm")));
  return { backend: "portable", reasons, node: new PortableNode(runtime, config) };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { backend, reasons, node } = await openNode({ zevmDir: process.argv[2], addonPath: process.argv[3] });
  console.log(JSON.stringify({ backend, reasons, chainId: JSON.parse(node.rpc('{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}')).result }));
}
