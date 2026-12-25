// Finds the published engine files the way an installed project sees them.
import { createRequire } from "node:module";
import { join } from "node:path";

// Resolve from the working directory first, so the scripts can be pointed at
// any project without copying them into it.
const requires = [createRequire(join(process.cwd(), "package.json")), createRequire(import.meta.url)];
function find(name) {
  for (const require of requires) {
    try { return require.resolve(name); } catch { /* try the next root */ }
  }
  return undefined;
}

export function locateWasm() {
  const path = process.env.ZEVM_WASM_PATH ?? find("@evmts/zevm/zevm.wasm");
  if (!path) throw new Error("install @evmts/zevm or set ZEVM_WASM_PATH");
  return path;
}

/** The platform addon for this host, or undefined when it is not installed. */
export function locateNative() {
  const suffix = process.platform === "linux"
    ? (process.report.getReport().header.glibcVersionRuntime ? "-gnu" : "-musl")
    : process.platform === "win32" ? "-msvc" : "";
  return process.env.ZEVM_NATIVE_PATH ?? find(`@evmts/zevm-${process.platform}-${process.arch}${suffix}`);
}

export function openNative(path) {
  const addon = createRequire(import.meta.url)(path);
  const handle = addon.nodeCreate('{"chain_id":31337}');
  return { rpc: (request) => addon.nodeRpc(handle, request), close: () => addon.nodeDestroy(handle) };
}
