// No remote access. The shell script sees a local, deterministic jj fixture.
// All owned inputs and linked working trees live in each test's temporary root.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";

const manifest = JSON.parse(readFileSync("native-dependencies.json", "utf8"));
const names = ["voltaire", "guillotine-mini", "guillotine"];
const nested = [
  "voltaire/packages/voltaire-zig/lib/libwally-core",
  "voltaire/packages/voltaire-zig/lib/libwally-core/src/secp256k1",
  "voltaire/vendor/execution-apis",
];
const marker = name => name === "guillotine" ? "src/frame/frame.zig" : "build.zig";

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "zevm native # ")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const file = (...parts) => join(root, ...parts);
  const write = (name, body, mode = 0o644) => {
    mkdirSync(dirname(name), { recursive: true });
    writeFileSync(name, body, { mode });
  };
  const trace = file("calls");
  write(trace, "");
  mkdirSync(file("tools"));
  for (const script of ["checkout-native.sh", "native_deps_digest.mjs"]) {
    copyFileSync(join("tools", script), file("tools", script));
  }
  copyFileSync("native-dependencies.json", file("native-dependencies.json"));
  // Only emulate repository operations. Checkout selection, manifest parsing,
  // dirty checkout detection, markers, symlinks and nested pins use the tools.
  write(file("bin", "jj"), `#!/bin/bash
set -eu
echo "$*" >> "$TRACE"
case " $* " in
  *" git clone "*)
    dst=\${!#}
    mkdir -p "$dst/.jj"
    if [[ "$dst" = ".deps/guillotine" ]]; then
      mkdir -p "$dst/src/frame"
      echo fixture >"$dst/src/frame/frame.zig"
    else
      echo fixture >"$dst/build.zig"
    fi
    ;;
  *" debug tree "*)
    echo 'GitSubmodule(CommitId("eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"))'
    ;;
  *" log -r @- "*) cat "$2/.jj/head" 2>/dev/null || echo unknown ;;
  *" log -r "*) exit 0 ;;
  *" diff --summary "*) if [[ -f "$2/edited" ]]; then echo 'M build.zig'; fi ;;
  *" new --quiet "*) echo "\${!#}" > "$2/.jj/head" ;;
  *) exit 17 ;;
esac
`, 0o755);
  const run = (command, args, status = 0) => {
    const result = spawnSync(command, args, {
      cwd: root, encoding: "utf8", timeout: 10000,
      env: { HOME: root, PATH: file("bin") + ":/usr/bin:/bin", TRACE: trace, ZEVM_NATIVE_URL_BASE: file("mirror") },
    });
    assert.ifError(result.error);
    assert.equal(result.status, status, result.stdout + result.stderr);
    return result.stdout + result.stderr;
  };
  const checkout = (args, status) => run("bash", ["tools/checkout-native.sh", ...args], status);
  const digest = (status) => run(process.execPath, ["tools/native_deps_digest.mjs"], status);
  const calls = () => readFileSync(trace, "utf8").trim().split("\n").filter(Boolean);
  const reset = () => write(trace, "");
  const link = (name, i = 0) => {
    const target = file("maintainer " + i, name);
    write(join(target, marker(name)), "unsaved " + i);
    write(join(target, ".jj", "head"), "a".repeat(40));
    write(join(target, "edited"), "do not touch");
    return ["--link", name + "=" + target];
  };
  return { file, write, calls, checkout, digest, reset, link };
}

test("only required build inputs are checked out, exactly once, at manifest pins", t => {
  const { file, checkout, calls, reset, write } = fixture(t);
  checkout([]);
  const clones = calls().filter(line => line.includes("git clone"));
  assert.deepEqual(clones.map(line => line.split(" ").at(-1)), [
    "voltaire", ...nested, "guillotine-mini", "guillotine",
  ].map(name => ".deps/" + name));
  for (const name of names) {
    const { repository, revision } = manifest[name];
    assert.ok(clones.some(line => line.includes("/mirror/" + repository + ".git ")));
    assert.equal(readFileSync(file(".deps", name, ".jj/head"), "utf8").trim(), revision);
  }
  for (const name of nested) {
    assert.equal(readFileSync(file(".deps", name, ".jj/head"), "utf8").trim(), "e".repeat(40));
  }
  reset();
  checkout([]);
  assert.ok(!calls().some(line => /git (fetch|clone)| new /.test(line)));
  write(file(".deps", "guillotine-mini", ".jj/head"), "c".repeat(40));
  write(file(".deps", "guillotine-mini", "edited"), "uncommitted");
  assert.match(checkout([], 1), /local edits/);
  assert.equal(readFileSync(file(".deps", "guillotine-mini", ".jj/head"), "utf8"), "c".repeat(40));
});

test("all link subsets and status mode preserve local checkouts", t => {
  const observations = [];
  for (let mask = 0; mask < 8; mask++) {
    const { file, checkout, calls, link, reset } = fixture(t);
    const linked = names.filter((_, i) => mask & (1 << i));
    checkout(linked.flatMap(name => link(name, mask)));
    for (const name of linked) {
      const target = readlinkSync(file(".deps", name));
      assert.equal(readFileSync(join(target, marker(name)), "utf8"), "unsaved " + mask);
      assert.equal(readFileSync(join(target, "edited"), "utf8"), "do not touch");
      const reads = calls().filter(line => line.includes("--repository .deps/" + name + " "));
      assert.ok(reads.length > 0);
      assert.ok(reads.every(line => line.includes("--ignore-working-copy") && line.includes(" log ")));
    }
    assert.equal(calls().filter(line => line.includes("git clone")).length,
      3 - linked.length + (linked.includes("voltaire") ? 0 : nested.length));
    const cloned = calls().filter(line => line.includes("git clone")).map(line => line.split(" ").at(-1));
    reset();
    checkout(["--status", "--unlink", "voltaire", ...link("guillotine", 100)]);
    assert.ok(calls().every(line => line.includes("--ignore-working-copy")));
    const destinations = [...names, ...nested];
    const clonedMask = destinations.reduce((bits, name, i) =>
      bits | (cloned.includes(".deps/" + name) ? 1 << i : 0), 0);
    observations.push(`(and (= links (_ bv${mask} 3)) (= clones (_ bv${clonedMask} 6)))`);
    for (const name of names) assert.equal(lstatSync(file(".deps", name)).isSymbolicLink(), linked.includes(name));
  }
  // Prove the exact membership of the cold clone set extracted above.
  // Each Voltaire child is cloned iff its owning parent was cloned.
  const proof = `
    (set-logic QF_BV)
    (declare-const links (_ BitVec 3))
    (declare-const clones (_ BitVec 6))
    (assert (or ${observations.join(" ")}))
    (check-sat)
    (assert (distinct clones
      (concat (ite (= ((_ extract 0 0) links) #b0) #b111 #b000) (bvnot links))))
    (check-sat)
  `;
  const result = spawnSync("z3", ["-in"], { input: proof, encoding: "utf8", timeout: 5000 });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});

test("guillotine-only mode does not provision siblings or overwrite an owned clone", t => {
  const { file, checkout, calls, link } = fixture(t);
  checkout(["--guillotine-only"]);
  assert.equal(calls().filter(line => line.includes("git clone")).length, 1);
  assert.ok(!existsSync(file(".deps/voltaire")));
  assert.match(checkout(["--guillotine-only", ...link("guillotine")], 1), /not overwritten/);
  assert.ok(!lstatSync(file(".deps/guillotine")).isSymbolicLink());
});

test("dependency digest tracks linked build sources in workspaces with spaces and #", t => {
  const { file, write, checkout, digest, link } = fixture(t);
  checkout(names.flatMap(name => link(name)));
  const output = file(".native-deps.digest");
  const read = () => readFileSync(output, "utf8").trim().split("\n");
  digest();
  let previous = read();
  assert.deepEqual(previous.map(line => line.split(" ")[0]), names);
  const before = lstatSync(output, { bigint: true }).mtimeNs;
  for (const name of names) {
    const root = file(".deps", name);
    write(join(root, "docs", "ignore.zig"), "ignored");
    symlinkSync(root, join(root, "cycle"), "dir");
  }
  digest();
  assert.equal(lstatSync(output, { bigint: true }).mtimeNs, before);
  let seed = 0xf731d26;
  for (let i = 0; i < 24; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const index = i < names.length ? i : seed % names.length;
    const name = names[index];
    const path = i < names.length ? marker(name) : "src/é # " + seed + "%.zig";
    write(file(".deps", name, path), "changed " + i);
    digest();
    const next = read();
    assert.deepEqual(next.map((line, i) => line !== previous[i]), names.map(n => n === name));
    previous = next;
  }
});

test("a malformed pin never starts an owned clone", t => {
  const { checkout, file, write, calls } = fixture(t);
  for (const revision of ["", "1".repeat(39), "1".repeat(41), "A".repeat(40), "g".repeat(40), "main"]) {
    const modified = structuredClone(manifest);
    modified.voltaire.revision = revision;
    write(file("native-dependencies.json"), JSON.stringify(modified, null, 2));
    assert.match(checkout([], 1), /invalid voltaire revision/);
  }
  assert.deepEqual(calls(), []);
});
