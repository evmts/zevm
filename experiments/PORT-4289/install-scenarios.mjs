// node install-scenarios.mjs [version=0.2.0]
// Installs @evmts/zevm the ways Apple silicon projects end up with it, then
// tries today's entry point and a universe image in each tree. Creates one new
// directory under the current one. Install scripts are disabled.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const version = process.argv[2] ?? "0.2.0";
// Node also searches parent directories, which would hide a missing addon.
for (let at = process.cwd(); ; at = dirname(at)) {
  if (existsSync(join(at, "node_modules", "@evmts"))) throw new Error(`run this elsewhere: ${at} already has @evmts packages`);
  if (at === dirname(at)) break;
}
const root = mkdtempSync(join(process.cwd(), "install-"));
const demo = fileURLToPath(new URL("./demo.mjs", import.meta.url));
const scenarios = {
  "addon matches this host": [],
  "Apple silicon node_modules used on this host (for example a Linux container mount)": ["--os=darwin", "--cpu=arm64"],
  "node_modules installed by x64 Node (Rosetta) and used on this host": ["--os=darwin", "--cpu=x64"],
  "optional dependencies omitted": ["--omit=optional"],
};
const script = "import('@evmts/zevm').then((m)=>{const n=new m.NativeNode();n.rpc('{}');n.close()},(e)=>{console.error(e.message);process.exit(1)})";
const rows = [];
let image;
for (const [name, flags] of Object.entries(scenarios)) {
  const cwd = join(root, String(rows.length));
  mkdirSync(cwd);
  writeFileSync(join(cwd, "package.json"), '{"private":true}');
  const env = { ...process.env };
  delete env.ZEVM_NATIVE_PATH;
  delete env.ZEVM_WASM_PATH;
  const run = (command, args) => spawnSync(command, args, { cwd, env, encoding: "utf8" });
  const install = run("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund", ...flags, `@evmts/zevm@${version}`]);
  if (install.status !== 0) throw new Error(install.stderr);
  if (!image) {
    image = join(root, "chain.zevm");
    run(process.execPath, [demo, "save", image]);
  }
  const today = run(process.execPath, ["-e", script]);
  const candidate = run(process.execPath, [demo, "open", image]);
  rows.push({
    scenario: name,
    today: today.status === 0 ? "works" : today.stderr.trim().split("\n")[0].slice(0, 60),
    image: candidate.status === 0 ? JSON.parse(candidate.stdout).digest.slice(0, 16) : "FAILED",
  });
}
console.log(JSON.stringify({ host: `${process.platform}-${process.arch}`, version, rows }, null, 2));
