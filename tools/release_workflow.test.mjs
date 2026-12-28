// Execute the release driver with synthetic artifacts and recording endpoints.
// No credentials, real registry, checkout or compiler are used.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const workflow = fs.readFileSync(path.join(root, ".github/workflows/release.yml"), "utf8");
const manifest = JSON.parse(fs.readFileSync(path.join(root, "npm/zevm/package.json")));
const names = [...Object.keys(manifest.optionalDependencies).sort(), manifest.name];
const matrix = [...workflow.matchAll(/- \{ platform: ([\w-]+), runner: [\w.-]+, zig: ([\w-]+), rust: ([\w-]+)/g)];

function workspace(t) {
  const dir = fs.mkdtempSync(path.join(tmpdir(), "zevm release "));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test("every published platform is built with initialized native C dependencies", () => {
  assert.deepEqual(matrix.map(([, platform]) => "@evmts/zevm-" + platform).sort(), names.slice(0, -1));
  const steps = workflow.split("\n  native:\n")[1].split(/\n  [\w-]+:\n/)[0].split(/\n      - /);
  const checkout = steps.findIndex(step => step.includes("path: zevm/.deps/voltaire"));
  const initialize = steps.findIndex(step =>
    step.includes("working-directory: zevm/.deps/voltaire") &&
    step.includes("git submodule update --init --recursive --depth 1 packages/voltaire-zig/lib/libwally-core"));
  const build = steps.findIndex(step => step.includes("zig build npm-platform-artifacts"));
  assert.ok(checkout >= 0 && checkout < initialize && initialize < build);
});

test("cross-compilation wrappers preserve argv and emit exactly one Zig target", (t) => {
  if (process.platform === "win32") return t.skip("the cross job runs on Ubuntu");
  const dir = workspace(t);
  const step = workflow.split("Configure cross-compiling C/asm toolchain via zig cc\n")[1].split("\n      - ")[0];
  assert.ok(step.includes("endsWith(matrix.platform, '-musl') || startsWith(matrix.platform, 'freebsd-')"));
  const script = step.split("run: |\n")[1].replace(/^ {10}/gm, "");
  const cross = matrix.filter(([, platform]) => platform.endsWith("-musl") || platform.startsWith("freebsd-"));
  assert.equal(cross.length, 4);
  const fixture = path.join(dir, "zig");
  fs.writeFileSync(fixture, '#!/bin/bash\nprintf "%s\\0" "$@"\n', { mode: 0o755 });
  let seed = 0x3082165;
  for (const [, platform, zig, rust] of cross) {
    const out = path.join(dir, "env-" + platform);
    const env = { PATH: dir + ":/usr/bin:/bin", HOME: dir, RUNNER_TEMP: dir, GITHUB_ENV: out };
    const source = script.replaceAll("${{ matrix.zig }}", zig).replaceAll("${{ matrix.rust }}", rust);
    const setup = spawnSync("bash", ["-eu", "-c", source], { cwd: dir, env, encoding: "utf8" });
    assert.equal(setup.status, 0, setup.stderr);
    const config = Object.fromEntries(fs.readFileSync(out, "utf8").trim().split("\n").map(line => line.split("=")));
    const key = rust.replaceAll("-", "_");
    assert.equal(config.ZEVM_ZIG_TARGET, zig);
    function run(name, args) {
      const executable = config[name + "_" + key];
      assert.equal(path.dirname(executable), dir);
      const result = spawnSync(executable, args, { cwd: dir, env: { ...env, ...config }, encoding: "utf8" });
      assert.equal(result.status, 0, result.stderr);
      return result.stdout.split("\0").slice(0, -1);
    }
    assert.deepEqual(run("AR", ["rcs", "an archive.a", "input*.o"]), ["ar", "rcs", "an archive.a", "input*.o"]);
    for (let trial = 0; trial < 16; trial++) {
      const input = [], kept = [];
      const plain = ["-Iincludes here", "-DVALUE=--target=literal", "-target-feature", "source*.c", "", "-O2"];
      for (let i = 0; i < (trial === 15 ? 1024 : 13); i++) {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        if (seed % 8 === 0) input.push("--target=" + rust);
        else if (seed % 8 === 1) input.push("-target", rust);
        else {
          const arg = plain[(seed % 8) - 2];
          kept.push(arg);
          input.push(arg);
        }
      }
      assert.deepEqual(run("CC", input), ["cc", "-target", zig, ...kept], platform);
    }
  }
});

function driver(t, version = manifest.version) {
  const dir = workspace(t);
  const scripts = path.join(dir, "npm/zevm/scripts");
  const tarballs = path.join(dir, "zig-out/tarballs");
  fs.mkdirSync(scripts, { recursive: true });
  fs.mkdirSync(tarballs, { recursive: true });
  fs.writeFileSync(path.join(scripts, "../package.json"), JSON.stringify({ ...manifest, version }));
  const filename = name => name.slice(1).replace("/", "-") + "-" + version + ".tgz";
  for (const name of names) fs.writeFileSync(path.join(tarballs, filename(name)), name);
  const script = path.join(scripts, "release-tarballs.cjs");
  fs.copyFileSync(path.join(root, "npm/zevm/scripts/release-tarballs.cjs"), script);
  const mock = path.join(dir, "capture.cjs");
  // Only the fixture process is patched. Its PATH contains no executables.
  fs.writeFileSync(mock, [
    'const {createHash} = require("node:crypto");',
    'const responses = JSON.parse(process.env.REPLIES);',
    'let lookups = 0;',
    'global.fetch = async url => {',
    '  const [name, wanted] = new URL(url).pathname.split("/").slice(1).map(decodeURIComponent);',
    '  if (wanted !== process.env.VERSION) {',
    '    const current = JSON.parse(process.env.TAGGED)[name + "@" + wanted];',
    '    if (current === "offline") return {ok:false, status:503};',
    '    return current ? {ok:true, status:200, json:async () => ({version:current})} : {status:404};',
    '  }',
    '  const state = responses[lookups++];',
    '  if (state === "missing") return {status:404};',
    '  if (state === "offline") return {ok:false, status:503};',
    '  const integrity = "sha512-" + createHash("sha512").update(state === "same" ? name : "different").digest("base64");',
    '  return {ok:true, status:200, json:async () => ({dist:{integrity}})};',
    '};',
    'require("node:child_process").execFileSync = (bin,args,options) => {',
    '  const env = options.env ?? process.env;',
    '  console.log(JSON.stringify({bin, args, lookups, config: env.NPM_CONFIG_USERCONFIG,',
    '    stripped: !("NODE_AUTH_TOKEN" in env || "NPM_TOKEN" in env ||',
    '      "npm_config_//registry.npmjs.org/:_authToken" in env)}));',
    '};',
  ].join("\n"));
  // `tagged` maps "name@dist-tag" to the version npm serves for it.
  return (responses, token = "", tagged = {}, refused = null) => {
    const result = spawnSync(process.execPath, ["--require", mock, script, "publish"], {
      cwd: dir, encoding: "utf8", timeout: 10_000,
      env: { PATH: dir, HOME: dir, GITHUB_ACTIONS: "true", NODE_AUTH_TOKEN: token,
        NPM_TOKEN: token, "npm_config_//registry.npmjs.org/:_authToken": token,
        NPM_CONFIG_USERCONFIG: "blank-config", REPLIES: JSON.stringify(responses),
        VERSION: version, TAGGED: JSON.stringify(tagged) },
    });
    const uploads = result.stdout.trim().split("\n").filter(Boolean).map(line => JSON.parse(line));
    const failed = refused !== null || responses.some(state => state === "different" || state === "offline");
    assert.equal(result.status, failed ? 1 : 0, result.stderr);
    if (failed) assert.match(result.stderr, refused ?? /already exists with different content|registry lookup returned 503/);
    const expected = failed ? [] : names.filter((_, i) => responses[i] === "missing").map(filename);
    assert.deepEqual(uploads.map(({ args }) => path.basename(args[1])), expected);
    for (const { bin, args, lookups, config, stripped } of uploads) {
      assert.equal(lookups, names.length);
      assert.equal(bin, "npm");
      assert.equal(args[0], "publish");
      assert.ok(args.includes("--provenance"));
      assert.equal(stripped, true);
      assert.equal(config, process.platform === "win32" ? "NUL" : "/dev/null");
    }
  };
}

test("npm publishing requires the trusted environment and OIDC without a token fallback", () => {
  const job = workflow.split("\n  publish:\n")[1].split(/\n  [\w-]+:\n/)[0];
  assert.match(job, /^    environment: npm$/m);
  assert.match(job, /^      id-token: write$/m);
  assert.match(job, /run: node npm\/zevm\/scripts\/release-tarballs\.cjs publish/);
  assert.doesNotMatch(job, /NPM_TOKEN|NODE_AUTH_TOKEN|_authToken/i);
});

test("only the Windows x86 release uses the older Node distribution", () => {
  const rows = workflow.split("\n").filter(line => line.includes("- { platform:"));
  assert.equal(rows.length, 11);
  assert.match(workflow, /node-version: \$\{\{ matrix\.node_version \|\| '26\.15\.1' \}\}/);
  const overrides = rows.filter(line => line.includes("node_version:"));
  assert.equal(overrides.length, 1);
  assert.match(overrides[0], /platform: win32-ia32-msvc, .*node_arch: x86, node_version: "22\.24\.0"/);
});

test("offline publish retries validate the entire set before the first upload and use isolated auth", t => {
  const run = driver(t);
  for (const token of ["", "   ", " synthetic-only "]) run(names.map(() => "missing"), token);
  run(names.map(() => "same"));
  let seed = 0x458b946;
  for (let i = 0; i < 24; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const states = names.map((_, index) => (seed >> index) & 1 ? "missing" : "same");
    run(states);
    states[i % names.length] = i < names.length ? "different" : "offline";
    run(states);
  }
});

test("a publish never moves a dist-tag to a lower version", t => {
  const missing = names.map(() => "missing");
  const onlyMain = names.map(name => name === manifest.name ? "missing" : "same");
  const all = (tag, version) => Object.fromEntries(names.map(name => [name + "@" + tag, version]));
  const lower = /is not newer than/;
  for (const [version, tag, current, refused] of [
    ["0.3.0", "latest", "0.2.0", null],
    ["0.3.1", "latest", "0.3.2", lower],
    ["0.10.0", "latest", "0.9.9", null],
    ["0.9.9", "latest", "0.10.0", lower],
    ["1.0.0-beta.10", "beta", "1.0.0-beta.9", null],
    ["1.0.0-beta.9", "beta", "1.0.0-beta.10", lower],
    ["0.3.0", "latest", "offline", /registry lookup returned 503/],
  ]) {
    const run = driver(t, version);
    run(missing, "", all(tag, current), refused);
    run(onlyMain, "", all(tag, current), refused);
    // One package that npm already serves at a higher version stops the set.
    if (refused) run(missing, "", { [names[0] + "@" + tag]: current }, refused);
  }
  // A prerelease does not compare itself with `latest`, and a finished
  // release has nothing left to upload.
  driver(t, "0.3.0-beta.1")(missing, "", all("latest", "0.3.0"));
  driver(t, "0.3.1")(names.map(() => "same"), "", all("latest", "0.3.2"));
});

test("Windows source extraction uses the selected revision and omits deployment state", (t) => {
  if (process.platform === "win32") return t.skip("requires a POSIX fixture shell");
  const dir = workspace(t);
  const step = workflow.split("Extract Windows-compatible build sources at the release SHA\n")[1].split("\n      - ")[0];
  assert.ok(step.includes("if: runner.os == 'Windows'"));
  const script = step.split("run: |\n")[1].replace(/^ {10}/gm, "");
  fs.mkdirSync(path.join(dir, "bundle/cloudflare"), { recursive: true });
  fs.writeFileSync(path.join(dir, "bundle/build.zig"), "source");
  fs.writeFileSync(path.join(dir, "bundle/cloudflare/deployment"), "generated");
  const tar = spawnSync("tar", ["-czf", "fixture.tgz", "bundle"], { cwd: dir });
  assert.equal(tar.status, 0);
  // Record the exact requested archive path and substitute the local fixture.
  fs.writeFileSync(path.join(dir, "curl"), [
    "#!/bin/bash",
    'printf "%s\\n" "$@" > requested',
    'cp fixture.tgz zevm-source.tgz',
  ].join("\n"), { mode: 0o755 });
  const env = { HOME: dir, PATH: dir + ":/usr/bin:/bin", GITHUB_REPOSITORY: "example/fixture", GITHUB_SHA: "a".repeat(40) };
  const result = spawnSync("bash", ["-eu", "-c", script], { cwd: dir, env, encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  const requested = fs.readFileSync(path.join(dir, "requested"), "utf8").split("\n");
  assert.ok(requested.includes("https://codeload.github.com/example/fixture/tar.gz/" + env.GITHUB_SHA));
  assert.equal(fs.readFileSync(path.join(dir, "zevm/build.zig"), "utf8"), "source");
  assert.ok(!fs.existsSync(path.join(dir, "zevm/cloudflare")));
});

test("Z3 proves retry preflight and target filtering invariants", t => {
  // One bit per package, main at bit 11. Registry outcomes are disjoint.
  // The target parser starts at a token boundary. Each legal argument group
  // has either one plain token, one --target=... token, or a two-token pair.
  const input = `
(set-logic QF_BV)
(define-sort Set12 () (_ BitVec 12))
(declare-const missing Set12)
(declare-const failed Set12)
(declare-const checked Set12)
(define-fun pending () Set12 (bvand checked missing))
(define-fun send () Set12
  (ite (and (= checked #xfff) (= (bvand failed checked) #x000)) pending #x000))
(define-fun retry () Set12 (bvand missing (bvnot send)))
(declare-const group (_ BitVec 2))
(declare-const length (_ BitVec 32))
; 0 = ordinary, 1 = joined target, 2 = target flag, 3 = operand
(define-fun emit ((skip Bool) (token (_ BitVec 2))) Bool
  (and (not skip) (not (= token #b01)) (not (= token #b10))))
(define-fun next ((skip Bool) (token (_ BitVec 2))) Bool (and (not skip) (= token #b10)))
(define-fun second () Bool (= group #b10))
(define-fun after () Bool (ite second (next (next false group) #b11) (next false group)))
(define-fun forwarded () (_ BitVec 32)
  (bvadd length (ite (emit false group) #x00000001 #x00000000)
     (ite (and second (emit (next false group) #b11)) #x00000001 #x00000000)))
(assert (and (= (bvand missing failed) #x000) (distinct group #b11) (bvult length #xffffffff)))
(push)
(assert (and (distinct send #x000) second))
(check-sat)
(pop)
(assert (not (and
  (=> (or (distinct checked #xfff) (distinct failed #x000)) (= send #x000))
  (=> (and (= checked #xfff) (= failed #x000)) (and (= send missing) (= retry #x000)))
  (not after)
  (= (bvsub forwarded length) (ite (= group #b00) #x00000001 #x00000000)))))
(check-sat)`;
  const result = spawnSync("z3", ["-in", "-T:10"], { input, encoding: "utf8" });
  if (result.error?.code === "ENOENT") return t.skip("Z3 unavailable");
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});
