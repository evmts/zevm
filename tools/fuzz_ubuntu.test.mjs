// Exercise the real scheduler in an isolated source tree. No remote host,
// external project, compiler or persistent corpus is needed.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

const runner = "tools/fuzz_ubuntu.sh";

function fixture(t, { realTimeout = false } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "zevm-fuzz-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  for (const p of ["src/fuzz", "tools", "bin"]) mkdirSync(join(dir, p), { recursive: true });
  copyFileSync(runner, join(dir, runner));
  const write = (name, text) => writeFileSync(join(dir, name), text, { mode: 0o755 });
  write("src/fuzz/core.zig", 'test "fuzz: core [a]" {}\n');
  write("tools/c_abi_fuzz_test.zig", 'test "fuzz: ABI" {}\n');
  write("src/safety_rpc_fuzz_test.zig", 'test "fuzz dispatch" {}\n');
  write("src/console_log_fuzz_test.zig", 'test "console fuzz: parse (std.testing.fuzz)" {}\n');
  write("bin/zig", [
    "#!/bin/bash",
    '[[ "$1" == version ]] && { echo 0.15.2; exit 0; }',
    '[[ "$*" == *"__warmup_none__"* ]] && exit 0',
    'echo "$@" >> workers',
    "trap 'echo received >> terminated; exit 0' TERM",
    // A broken timeout still lets the fixture exit by itself.
    'for ((i = 0; i < 80; i++)); do sleep 0.05; done',
  ].join("\n"));
  if (!realTimeout) {
    write("bin/timeout", [
      "#!/bin/bash",
      'echo "$@" >> workers',
      'echo "$OUTPUT"',
      'exit "$RESULT"',
    ].join("\n"));
    write("bin/date", [
      "#!/bin/bash",
      'if [[ -f started ]]; then echo "$NOW"; else touch started; echo 100; fi',
    ].join("\n"));
  }
  return {
    run(args, env = {}) {
      const r = spawnSync("bash", [runner, "--local", "--skip-properties", ...args], {
        cwd: dir, encoding: "utf8", timeout: 15_000,
        env: { HOME: dir, PATH: join(dir, "bin") + ":" + process.env.PATH,
          ZIG_BIN: join(dir, "bin/zig"), NOW: "100", RESULT: "124", OUTPUT: "", ...env },
      });
      if (r.error) throw r.error;
      return r;
    },
    write,
    workers() {
      const path = join(dir, "workers");
      return existsSync(path) ? readFileSync(path, "utf8").trim().split("\n") : [];
    },
    terminated: () => existsSync(join(dir, "terminated")),
  };
}

test("every named native target is discoverable once in its own runner", () => {
  const expected = [];
  function collect(path, step, pattern) {
    const src = readFileSync(path, "utf8");
    for (const [, title] of src.matchAll(/^test "([^"]+)"\s*\{/gm)) {
      if (pattern.test(title)) expected.push("[" + step + "] " + title);
    }
  }
  for (const name of readdirSync("src/fuzz")) {
    if (name.endsWith(".zig")) collect("src/fuzz/" + name, "fuzz", /^fuzz: /);
  }
  collect("tools/c_abi_fuzz_test.zig", "fuzz-c-abi", /^fuzz: /);
  collect("src/safety_rpc_fuzz_test.zig", "test", /^fuzz /);
  collect("src/console_log_fuzz_test.zig", "test", /\(std\.testing\.fuzz\)$/);
  const list = spawnSync("bash", [runner, "--list"], { encoding: "utf8", env: { PATH: process.env.PATH } });
  assert.equal(list.status, 0, list.stderr);
  assert.equal(new Set(expected).size, expected.length);
  assert.ok(expected.length >= 118);
  assert.deepEqual(list.stdout.trim().split("\n").sort(), expected.sort());
});

test("workflow input guards reject empty campaigns before invoking Zig", () => {
  const workflow = readFileSync(".github/workflows/fuzz.yml", "utf8");
  const guards = [...workflow.matchAll(/case "\$SECONDS_INPUT" in[\s\S]*?esac/g)];
  assert.equal(guards.length, 2);
  for (const [guard] of guards) {
    for (const seconds of ["", "0", "00", "08", "-1", "abc", "2", "300"]) {
      const run = spawnSync("bash", ["-c", guard], { env: { SECONDS_INPUT: seconds } });
      assert.equal(run.status, /^[1-9][0-9]*$/.test(seconds) ? 0 : 1, seconds);
    }
  }
});

test("seeded filter fragments survive discovery literally", (t) => {
  const f = fixture(t);
  const alphabet = "az09[]*? ()$;-+={}#";
  let seed = 0x918d95f;
  const names = Array.from({ length: 128 }, (_, i) => {
    let name = "fuzz: target " + i + " ";
    for (let j = 0; j < 20; j++) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      name += alphabet[seed % alphabet.length];
    }
    return name + ".";
  });
  f.write("src/fuzz/core.zig", names.map(n => 'test "' + n + '" {}\n').join(""));
  for (const fragment of ["*", "?", "[", "()", "$", "#", "0", "-"]) {
    const expected = names.filter(n => n.includes(fragment)).map(n => "[fuzz] " + n);
    const run = f.run(["--list", "--filter", fragment]);
    assert.equal(run.status, 0, run.stderr);
    const lines = run.stdout.split("\n").filter(line => line.startsWith("[fuzz] "));
    assert.deepEqual(lines.sort(), expected.sort());
  }
});

test("zero, overflow and malformed budgets cannot silently skip work", (t) => {
  const f = fixture(t);
  for (const option of ["--jobs", "--seconds"]) {
    for (const value of ["0", "-1", "0.5", "08", "x", "1+2", "9223372036854775808"]) {
      const r = f.run([option, value]);
      assert.equal(r.status, 2, option + " " + value + ": " + r.stdout + r.stderr);
      assert.match(r.stderr, /positive decimal integers/);
    }
  }
  assert.deepEqual(f.workers(), []);
});

test("TERM and kill-after reach every background worker with correct filter and remaining time", (t) => {
  const f = fixture(t);
  const r = f.run(["--seconds", "17", "--jobs", "2"], { NOW: "103" });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /4\/4 targets passed/);
  const workers = f.workers();
  assert.equal(workers.length, 4);
  for (const line of workers) assert.match(line, /^--signal=TERM --kill-after=30s (14|17)s /);
  const expected = ["fuzz -Dfuzz-filter=fuzz: core [a]", "fuzz-c-abi -Dfuzz-filter=fuzz: ABI",
    "test -Dtest-filter=fuzz dispatch", "test -Dtest-filter=console fuzz: parse (std.testing.fuzz)"];
  const actual = workers.map(line => line.slice(line.indexOf(" build ") + 7)
    .replace(" -Doptimize=Debug -Dskip-rust-build=true", "").replace(/ --fuzz$/, ""));
  assert.deepEqual(actual.sort(), expected.sort());
});

test("real timeout can terminate a worker that started as a Bash background job", (t) => {
  const f = fixture(t, { realTimeout: true });
  const r = f.run(["--seconds", "2", "--filter", "core [a]"]);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(f.workers().length, 1);
  assert.ok(f.terminated(), "worker never received TERM");
});

test("worker status and deadline partition, including clock edge and crash output", (t) => {
  const observations = [];
  const codes = [0, 1, 124, 125, 130, 137, 139, 255];
  for (let mask = 0; mask < 32; mask++) {
    const f = fixture(t);
    const now = 100 + (mask & 16 ? 11 : mask % 11);
    const r = f.run(["--seconds", "11", "--filter", "core [a]"], {
      NOW: String(now), RESULT: String(codes[mask & 7]), OUTPUT: mask & 8 ? "panic: test failure" : "",
    });
    assert.ok([0, 1].includes(r.status), r.stdout + r.stderr);
    const workers = f.workers();
    assert.equal(workers.length, now < 111 ? 1 : 0);
    if (workers.length) assert.equal(workers[0].split(" ")[2], (111 - now) + "s");
    observations.push("(and (= mode (_ bv" + mask + " 5)) (= pass " + (r.status === 0) + "))");
  }
  // Measured dispatch table: success iff a worker ran before the deadline,
  // emitted no crash and exited normally or with an accepted timeout status.
  const input = [
    "(set-logic QF_BV)",
    "(declare-const mode (_ BitVec 5))",
    "(declare-const pass Bool)",
    "(assert (or " + observations.join(" ") + "))",
    "(assert (distinct pass (or (= mode #b00000) (= mode #b00010) (= mode #b00100))))",
    "(check-sat)",
  ].join("\n");
  const proof = spawnSync("z3", ["-in"], { input, encoding: "utf8" });
  assert.equal(proof.status, 0, proof.stderr);
  assert.equal(proof.stdout.trim(), "unsat");
});
