// 2e13bfd: verify the public package, including the actual tarball allow-list.
// Run with npm run verify:full-client (requires tar and tsc on PATH).
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const dir = await mkdtemp(join(tmpdir(), "zevm-consumer-"));
try {
  const [tarball] = JSON.parse(execFileSync("npm", [
    "pack", "--offline", "--ignore-scripts", "--json", "--pack-destination", dir,
  ], { cwd: new URL("../", import.meta.url) }));
  const pkg = join(dir, "node_modules", "@evmts", "zevm");
  await mkdir(pkg, { recursive: true });
  execFileSync("tar", ["-xzf", join(dir, tarball.filename), "--strip-components=1", "-C", pkg]);
  const stub = join(dir, "native.cjs");
  await writeFile(stub, `
exports.configs = [];
exports.nodeCreate = json => { exports.configs.push(JSON.parse(json)); return {}; };
exports.nodeRpc = () => null;
exports.nodeDestroy = () => {};
`);
  process.env.ZEVM_NATIVE_PATH = stub;
  await writeFile(join(dir, "consumer.mjs"), 'export { createFullClient } from "@evmts/zevm";\n');
  const { createFullClient } = await import(pathToFileURL(join(dir, "consumer.mjs")));
  const { default: { configs } } = await import(pathToFileURL(stub));

  // Finite model checking by exhaustion on the SDK itself. Four legal states per
  // spelling (absent, own undefined, default, override), including conflicts.
  const absent = Symbol("absent");
  const domains = {
    storageEngine: [absent, undefined, "flat_lsm", "legacy_disk"],
    storage_engine: [absent, undefined, "flat_lsm", "legacy_disk"],
    allowEngineMethods: [absent, undefined, true, false],
    allow_engine_methods: [absent, undefined, true, false],
  };
  const cases = Object.entries(domains).reduce((options, [key, values]) =>
    options.flatMap(option => values.map(value => value === absent ? option : { ...option, [key]: value })), [{}]);
  assert.equal(cases.length, 4 ** 4);
  function check(options) {
    createFullClient(Object.freeze(options)).close();
    assert.equal(configs.length, 1);
    assert.deepEqual(configs.pop(), {
      datadir: options.datadir,
      chain_id: options.chainId ?? 31337,
      storage_engine: options.storageEngine ?? options.storage_engine ?? "flat_lsm",
      allow_engine_methods: options.allowEngineMethods ?? options.allow_engine_methods ?? true,
    }, JSON.stringify(options));
  }
  for (const options of cases) check({ datadir: dir, ...options });

  // Exercise different key orders, paths and chain IDs outside the finite domain.
  let seed = 0x2e13bfd;
  const next = () => (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0);
  for (let i = 0; i < 512; i++) {
    const entries = Object.entries({
      ...cases[next() >>> 24], datadir: join(dir, 'node "雪" ' + next()), chainId: next() + 1,
    });
    for (let j = entries.length - 1; j > 0; j--) {
      const k = next() % (j + 1);
      [entries[j], entries[k]] = [entries[k], entries[j]];
    }
    check(Object.fromEntries(entries));
  }
  console.log("Packed Node client passed all 256 option states and 512 generated configurations");

  if (!process.argv.includes("--runtime-only")) await checkTypes(dir, cases);
} finally {
  await rm(dir, { recursive: true, force: true });
}

async function checkTypes(dir, cases) {
  // Type-check an external ESM consumer against both spellings, including the
  // negative contract. Missing declarations and accidental 'any' both fail.
  const typedCases = cases.map(options => {
    const fields = Object.entries(options).map(([key, value]) => key + ": " + JSON.stringify(value));
    return '{ datadir: "example", ' + fields.join(", ") + ' }';
  });
  await writeFile(join(dir, "consumer.mts"), `
import { createFullClient, type NativeNode, type FullClientOptions } from "@evmts/zevm";
const cases: FullClientOptions[] = [
  ${typedCases.join(",\n  ")}
];
for (const config of cases) {
  const client: NativeNode = createFullClient(config);
  client.close();
}
// @ts-expect-error A full client must have a datadir.
createFullClient({ storageEngine: "flat_lsm" });
// @ts-expect-error Only a boolean can opt out of engine methods.
createFullClient({ datadir: "three", allow_engine_methods: "false" });
`);
  execFileSync("tsc", ["--noEmit", "--strict", "--module", "nodenext", "consumer.mts"],
    { cwd: dir, stdio: "inherit" });
  console.log("Packed client declarations passed strict NodeNext checks");
}
