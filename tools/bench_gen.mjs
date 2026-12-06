#!/usr/bin/env node
/**
 * Deterministic seeded procedural/random ZEVM benchmark workload generator.
 *
 * Generates unseen, reproducible stress workloads across 6 client microarch regimes:
 *   - chaotic-jumpi        (branch predictor pressure on EVM execution)
 *   - polymorphic-dispatch (indirect BTB & I-cache pressure)
 *   - cache-thrash-memory  (L1d/L2/L3 EVM memory arena pressure)
 *   - zipf-flatdb-state    (Zipfian vs Uniform FlatDB/PathTrie state mutations)
 *   - mixed-tx-batch       (random Legacy / EIP-2930 / EIP-1559 tx mix for decoder BTB)
 *   - rpc-batch-storm      (mixed eth_call / eth_getStorageAt / eth_getProof RPC stream)
 */

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

export const FAMILIES = [
  "chaotic-jumpi",
  "polymorphic-dispatch",
  "cache-thrash-memory",
  "zipf-flatdb-state",
  "mixed-tx-batch",
  "rpc-batch-storm",
];

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const randInt = (rng, lo, hi) => lo + Math.floor(rng() * (hi - lo + 1));
const pushU16 = (v) => [0x61, (v >> 8) & 0xff, v & 0xff];
const RETURN_TOP_32 = [0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3];

function genWorkload(family, rng, steps) {
  if (family === "chaotic-jumpi") {
    const code = [0x60, 0x01];
    let taken = 0;
    for (let i = 0; i < steps; i += 1) {
      const take = rng() < 0.5 ? 1 : 0;
      taken += take;
      const takenPc = code.length + 14;
      const joinPc = takenPc + 4;
      code.push(0x60, take, ...pushU16(takenPc), 0x57, 0x60, randInt(rng, 1, 250), 0x01, ...pushU16(joinPc), 0x56, 0x5b, 0x60, randInt(rng, 1, 250), 0x01, 0x5b);
    }
    code.push(...RETURN_TOP_32);
    const hex = "0x" + Buffer.from(code).toString("hex");
    return { family, steps, taken_ratio: Number((taken / Math.max(steps, 1)).toFixed(4)), stress_target: "conditional_branch_predictor", bytecode: hex, bytecode_bytes: code.length };
  }
  if (family === "polymorphic-dispatch") {
    const ops = [0x01, 0x02, 0x03, 0x10, 0x11, 0x14, 0x16, 0x17, 0x18];
    const code = [0x60, randInt(rng, 3, 251), 0x60, randInt(rng, 5, 251)];
    for (let i = 0; i < steps; i += 1) code.push(0x81, ops[randInt(rng, 0, ops.length - 1)]);
    code.push(...RETURN_TOP_32);
    const hex = "0x" + Buffer.from(code).toString("hex");
    return { family, steps, unique_opcodes: ops.length, stress_target: "indirect_btb_and_icache", bytecode: hex, bytecode_bytes: code.length };
  }
  if (family === "cache-thrash-memory") {
    const words = Math.min(2048, Math.max(128, steps * 4));
    const code = [0x60, 0x01];
    for (let i = 0; i < steps; i += 1) {
      code.push(0x60, randInt(rng, 1, 255), ...pushU16(randInt(rng, 0, words - 1) * 32), 0x52);
      code.push(...pushU16(randInt(rng, 0, words - 1) * 32), 0x51, 0x01);
    }
    code.push(...RETURN_TOP_32);
    const hex = "0x" + Buffer.from(code).toString("hex");
    return { family, steps, arena_bytes: words * 32, stress_target: "l1d_l2_dcache_pressure", bytecode: hex, bytecode_bytes: code.length };
  }
  if (family === "zipf-flatdb-state") {
    const mutations = [];
    for (let i = 0; i < steps; i += 1) {
      const acct = rng() < 0.8 ? randInt(rng, 0, 15) : randInt(rng, 16, 4095);
      const slot = rng() < 0.8 ? randInt(rng, 0, 7) : randInt(rng, 8, 1023);
      mutations.push({ account_id: acct, slot_id: slot, value: randInt(rng, 1, 1_000_000) });
    }
    return { family, steps, stress_target: "flatdb_pathtrie_cache_pressure", mutation_count: mutations.length, mutations };
  }
  if (family === "mixed-tx-batch") {
    const types = [0, 1, 2];
    const txs = [];
    for (let i = 0; i < steps; i += 1) {
      txs.push({
        tx_type: types[randInt(rng, 0, 2)],
        nonce: i,
        gas_limit: 21_000 + randInt(rng, 0, 100_000),
        calldata_bytes: randInt(rng, 0, 256),
      });
    }
    return { family, steps, stress_target: "tx_decoder_branch_prediction", tx_count: txs.length, txs };
  }
  // rpc-batch-storm
  const methods = ["eth_blockNumber", "eth_getBalance", "eth_getStorageAt", "eth_call", "eth_getProof", "zevm_telemetry"];
  const requests = Array.from({ length: steps }, (_, id) => ({
    jsonrpc: "2.0",
    id: id + 1,
    method: methods[randInt(rng, 0, methods.length - 1)],
  }));
  return { family, steps, stress_target: "rpc_dispatcher_and_json_parser", request_count: requests.length, requests };
}

export function generateSuite(seed = 42, count = FAMILIES.length, families = FAMILIES, steps = 64) {
  const master = mulberry32(seed);
  const workloads = [];
  for (let i = 0; i < count; i += 1) {
    const fam = families[i % families.length];
    const wSeed = Math.floor(master() * 0x7fffffff);
    const w = genWorkload(fam, mulberry32(wSeed), steps);
    const sha256 = crypto.createHash("sha256").update(JSON.stringify(w)).digest("hex").slice(0, 16);
    workloads.push({ id: `${fam}-${seed}-${String(i).padStart(3, "0")}`, seed: wSeed, sha256, ...w });
  }
  return { schema_version: "zevm-procedural-bench.v1", seed, count: workloads.length, steps, families, workloads };
}

function main() {
  const argv = process.argv.slice(2);
  let seed = 42;
  let count = FAMILIES.length;
  let steps = 64;
  let out = null;
  const fams = [];
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--seed") seed = Number(argv[++i]);
    else if (argv[i] === "--count") count = Number(argv[++i]);
    else if (argv[i] === "--steps") steps = Number(argv[++i]);
    else if (argv[i] === "--family") fams.push(argv[++i]);
    else if (argv[i] === "--out") out = argv[++i];
  }
  const suite = generateSuite(seed, count, fams.length ? fams : FAMILIES, steps);
  const rendered = JSON.stringify(suite, null, 2) + "\n";
  if (out) {
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, rendered);
    console.log(`generated ${suite.count} procedural ZEVM workloads (seed=${seed}, steps=${steps}) -> ${out}`);
  } else {
    process.stdout.write(rendered);
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main();
}
