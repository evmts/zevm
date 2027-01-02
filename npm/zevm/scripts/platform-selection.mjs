// Run via index-smoke.mjs in a dedicated Node process with native addons disabled.
// Add --prove for the resolver trace check (Node with module.registerHooks and Z3).
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import Module, { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const require = createRequire(import.meta.url);
const prefix = "@evmts/zevm-";
const targets = [
  "darwin-arm64",
  "darwin-x64",
  "freebsd-arm64",
  "freebsd-x64",
  "linux-arm64-gnu",
  "linux-arm64-musl",
  "linux-x64-gnu",
  "linux-x64-musl",
  "win32-arm64-msvc",
  "win32-ia32-msvc",
  "win32-x64-msvc",
];
assert.deepEqual(
  Object.keys(require("../package.json").optionalDependencies).sort(),
  targets.map(key => prefix + key),
);

// Each report is paired with its expected ABI independently of the loader.
const header = fields => ({ getReport: () => ({ header: fields }) });
const compiler = { glibcVersionCompiler: "2.36" };
const linux = [
  ["no report", undefined, "-musl"],
  ["no method", {}, "-musl"],
  ["no result", { getReport: () => undefined }, "-musl"],
  ["no header", { getReport: () => ({}) }, "-musl"],
  ["no glibc", header({}), "-musl"],
  ["runtime", header({ glibcVersionRuntime: "2.31" }), "-gnu"],
  ["compiler", header(compiler), "-gnu"],
  ["null runtime", header({ ...compiler, glibcVersionRuntime: null }), "-gnu"],
  ["empty runtime", header({ ...compiler, glibcVersionRuntime: "" }), "-musl"],
];
const forbidden = {
  getReport() {
    assert.fail("unexpected libc detection");
  },
};

function* hosts() {
  for (const platform of ["darwin", "freebsd", "linux", "win32", "aix"]) {
    const reports = platform === "linux" ? linux : [["unused", forbidden, platform === "win32" ? "-msvc" : ""]];
    for (const arch of ["arm64", "x64", "ia32", "riscv64"]) {
      for (const [label, report, suffix] of reports) {
        yield { platform, arch, label, report, key: platform + "-" + arch + suffix };
      }
    }
  }
}

const binding = name => `
exports.nodeCreate = () => ({});
exports.nodeRpc = () => null;
exports.version = () => ${JSON.stringify(name)};
`;

// Separate directories keep Node's positive resolution and module caches valid.
function fixture(name, local) {
  const dir = join(root, name);
  mkdirSync(join(dir, "src"), { recursive: true });
  for (const file of ["package.json", "src/index.js", "src/dev-state.js", "src/node-config.js"]) {
    copyFileSync(new URL("../" + file, import.meta.url), join(dir, file));
  }
  if (local) {
    mkdirSync(join(dir, "native"));
    const path = join(dir, "native", "zevm.node");
    writeFileSync(path, "");
    require.cache[path] = { loaded: true, exports: { nodeCreate() {}, nodeRpc() {}, version: () => "local" } };
  }
  return dir;
}

function install(dir, key, body = binding(key), extra = {}) {
  const name = prefix + key;
  const path = join(dir, "node_modules", name);
  mkdirSync(path, { recursive: true });
  writeFileSync(join(path, "package.json"), JSON.stringify({ name, main: "index.cjs", ...extra }));
  writeFileSync(join(path, "index.cjs"), body);
}

let imports = 0;
function load(dir, host, override) {
  Object.defineProperties(process, {
    platform: { value: host.platform },
    arch: { value: host.arch },
    report: { value: host.report },
  });
  if (override === undefined) delete process.env.ZEVM_NATIVE_PATH;
  else process.env.ZEVM_NATIVE_PATH = override;
  const url = pathToFileURL(join(dir, "src", "index.js"));
  url.searchParams.set("case", ++imports); // Re-evaluate even after a rejected import.
  return import(url);
}

const prove = process.argv.includes("--prove");
const probes = new Set();
if (prove) {
  // Observe real resolution, including failed require.resolve calls.
  assert.equal(typeof Module.registerHooks, "function", "--prove requires Node with module.registerHooks");
  Module.registerHooks({
    resolve(name, context, next) {
      if (name.startsWith(prefix)) probes.add(name.slice(prefix.length).split("/")[0]);
      return next(name, context);
    },
  });
}

async function observe(dir, host, override, expected) {
  const label = [host.key, host.label, dir, override].join(" ");
  probes.clear();
  const sdk = load(dir, host, override);
  if (expected === "missing") {
    await assert.rejects(
      sdk,
      error => {
        const [reason, supported] = error.message.split(". Supported prebuilds: ");
        assert.equal(reason, "No ZEVM native addon found for " + host.key, label);
        assert.deepEqual(supported.split(", ").sort(), targets, label);
        return true;
      },
      label,
    );
    return { result: "missing", probes: [...probes] };
  }
  const result = (await sdk).version();
  assert.equal(result, expected, label);
  return { result, probes: [...probes] };
}

const root = realpathSync(mkdtempSync(join(tmpdir(), "zevm-selection-")));
const overridePath = join(root, "explicit binding.cjs");
try {
  writeFileSync(overridePath, binding("override"));
  const paths = [];
  const selected = new Map();
  for (const local of [false, true]) {
    const empty = fixture("empty-" + local, local);
    const full = fixture("full-" + local, local);
    for (const key of targets) install(full, key);
    for (const host of hosts()) {
      for (const override of [undefined, overridePath]) {
        const fallback = local ? "local" : "missing";
        const published = targets.includes(host.key) ? host.key : fallback;
        const absent = await observe(empty, host, override, override ? "override" : fallback);
        const present = await observe(full, host, override, override ? "override" : published);
        if (targets.includes(present.result) && !selected.has(present.result)) selected.set(present.result, host);
        paths.push({ key: host.key, local, override, observations: [absent, present] });
      }
    }
  }
  assert.deepEqual([...selected.keys()].sort(), targets);
  console.log(`Platform selection passed ${imports} imports across ${selected.size} prebuilds`);
  if (prove) proveSubsets(paths);

  // An empty override leaves normal selection in effect. Cross each supported
  // host with every single-package install, including the wrong libc or CPU.
  const before = imports;
  for (const local of [false, true]) {
    for (const key of targets) {
      const dir = fixture(key + "-" + local, local);
      install(dir, key);
      for (const host of selected.values()) {
        await observe(dir, host, "", host.key === key ? key : local ? "local" : "missing");
      }
    }
  }
  console.log(`Single-package selection passed ${imports - before} imports`);
  await checkFailures();
} finally {
  rmSync(root, { recursive: true, force: true });
}

async function checkFailures() {
  const host = { platform: "linux", arch: "x64", report: header(compiler) };
  const key = "linux-x64-gnu";
  const valid = fixture("valid", true);
  install(valid, key);
  await assert.rejects(load(valid, host, join(root, "absent.cjs")), {
    code: "MODULE_NOT_FOUND",
    message: /absent\.cjs/,
  });
  const incompatible = join(root, "incompatible.cjs");
  writeFileSync(incompatible, "exports.nodeCreate = () => ({});");
  const abi = /does not expose the execution-node ABI/;
  await assert.rejects(load(valid, host, incompatible), abi);

  // A package that resolved but failed to load must never be hidden by a local build.
  const broken = fixture("broken", true);
  install(broken, key, 'require("./missing-binding.node");');
  await assert.rejects(load(broken, host), { code: "MODULE_NOT_FOUND", message: /missing-binding\.node/ });
  const invalid = fixture("invalid", true);
  install(invalid, key, "exports.nodeCreate = true; exports.nodeRpc = () => null;");
  await assert.rejects(load(invalid, host), abi);
  const blocked = fixture("blocked", true);
  install(blocked, key, binding(key), { exports: "./index.cjs" });
  await assert.rejects(load(blocked, host), { code: "ERR_PACKAGE_PATH_NOT_EXPORTED" });
  // The override must bypass even a throwing report and an inaccessible package manifest.
  const explicit = await load(blocked, { ...host, report: forbidden }, overridePath);
  assert.equal(explicit.version(), "override");
  console.log("Override short circuit and five loader failure cases passed");
}

// For each fixed host/override/local combination, an observed trace applies to
// any install set that agrees on every package it probed. Assume deterministic
// lookup, independent working packages, and all package probes going through
// Node's resolver. Prove coverage and correctness of this trace model only.
function proveSubsets(paths) {
  const bit = key => {
    const index = targets.indexOf(key);
    assert.notEqual(index, -1, "unexpected package probe " + key);
    return "p" + index;
  };
  const declarations = targets.map(key => "(declare-const " + bit(key) + " Bool)");
  const violations = new Set();
  let witness;
  for (const { key, local, override, observations } of paths) {
    const fallback = local ? '"local"' : '"missing"';
    const expected = override
      ? '"override"'
      : targets.includes(key)
        ? `(ite ${bit(key)} "${key}" ${fallback})`
        : fallback;
    const guards = observations.map(({ probes, result }, full) => {
      const terms = probes.map(k => (full ? bit(k) : `(not ${bit(k)})`));
      const guard = `(and true ${terms.join(" ")})`;
      violations.add(`(and ${guard} (distinct "${result}" ${expected}))`);
      return guard;
    });
    violations.add(`(not (or ${guards.join(" ")}))`);
    if (!witness && !override && !local && key === "linux-x64-musl") {
      witness = `(and ${guards[0]} (not ${bit(key)}) ${bit("linux-x64-gnu")})`;
    }
  }
  assert.ok(witness);
  const proof = `
${declarations.join("\n")}
; A missing musl trace must be possible even when the GNU build is installed.
(push)
(assert ${witness})
(check-sat)
(pop)
(assert (or ${[...violations].join("\n")}))
(check-sat)`;
  const output = execFileSync("z3", ["-in", "-T:10"], { input: proof, encoding: "utf8" });
  assert.deepEqual(output.trim().split(/\s+/), ["sat", "unsat"]);
  console.log(`Z3 checked ${paths.length} trace pairs over all ${2 ** targets.length} install sets`);
}
