import { Smithers as S } from "@smthrs/targets"
import { Package as blobKzg } from "./blob-kzg/PACKAGE.ts"
import { Package as blockBuilder } from "./block-builder/PACKAGE.ts"
import { Package as cFfi } from "./c-ffi/PACKAGE.ts"
import { Package as chainGenesis } from "./chain-genesis/PACKAGE.ts"
import { Package as configCliLog } from "./config-cli-log/PACKAGE.ts"
import { Package as consensusLight } from "./consensus-light/PACKAGE.ts"
import { Package as database } from "./database/PACKAGE.ts"
import { Package as flatDb } from "./flat-db/PACKAGE.ts"
import { Package as pathtrie } from "./pathtrie/PACKAGE.ts"
import { Package as lsm } from "./lsm/PACKAGE.ts"
import { Package as fullnode } from "./fullnode/PACKAGE.ts"
import { Package as microarch } from "./microarch/PACKAGE.ts"
import { Package as evmExec } from "./evm-exec/PACKAGE.ts"
import { Package as hostAdapter } from "./host-adapter/PACKAGE.ts"
import { Package as indexes } from "./indexes/PACKAGE.ts"
import { Package as miningNode } from "./mining-node/PACKAGE.ts"
import { Package as mptProof } from "./mpt-proof/PACKAGE.ts"
import { Package as parity } from "./parity/PACKAGE.ts"
import { Package as rpc } from "./rpc/PACKAGE.ts"
import { Package as txEncoding } from "./tx-encoding/PACKAGE.ts"
import { Package as txProcessor } from "./tx-processor/PACKAGE.ts"
import { Package as txpool } from "./txpool/PACKAGE.ts"

const node = S.Host.bin("node")

const suites = [
  database,
  flatDb,
  pathtrie,
  lsm,
  fullnode,
  microarch,
  hostAdapter,
  txEncoding,
  blobKzg,
  txProcessor,
  evmExec,
  txpool,
  blockBuilder,
  indexes,
  mptProof,
  consensusLight,
  chainGenesis,
  miningNode,
  rpc,
  configCliLog,
  cFfi,
  parity,
] as const
const allSuites = suites.map((suite) => suite.bench)
const zigSources = S.Filegroup({
  srcs: [S.glob("*.zig"), ...suites.map((suite) => suite["zig-sources"])],
})

/**
 * Aggregates every suite's cached or freshly run JSON result, compares against
 * `bench/baseline.json`, prints the full table, and writes report.json/report.md.
 * Because every suite is a separate cached dependency, changing one module only
 * re-runs the affected suites while unchanged suites replay from `.smithers/cache`.
 */
const report = S.Shell.Build({
  summary: "Aggregate all ZEVM benchmark suites and compare against bench/baseline.json",
  bin: node,
  args: [
    "tools/bench_report.mjs",
    "--baseline",
    "bench/baseline.json",
    "--out-json",
    "bench/.results/report.json",
    "--out-md",
    "bench/.results/report.md",
  ],
  outFiles: [".results/report.json", ".results/report.md"],
  data: [
    ...allSuites,
    S.file("//tools/bench_report.mjs"),
    S.file("baseline.json"),
  ],
  sandbox: "none",
  timeout: "2m",
})

/**
 * Soundness guard: verifies every bench/<suite>/PACKAGE.ts declares every
 * transitive local Zig file reachable from bench/<suite>/main.zig.
 */
const depsCheck = S.Shell.Test({
  summary: "Verify every benchmark PACKAGE.ts covers its exact transitive Zig source inputs",
  bin: node,
  args: ["tools/bench_deps_check.mjs"],
  data: [
    S.file("//tools/bench_deps_check.mjs"),
    S.file("//src/root.zig"),
    S.glob("//src/**/*.zig"),
    zigSources,
    ...suites.map((suite) => suite.declaration),
  ],
  sandbox: "none",
  timeout: "1m",
})

const scorecardTest = S.Shell.Test({
  summary: "Verify benchmark inventory, paired comparisons, and sustained windows",
  bin: node,
  args: ["--test", "bench/scorecard/suite.test.mjs"],
  data: [
    S.glob("scorecard/*.mjs"),
    S.file("scorecard/workloads.tsv"),
    S.file("scorecard/rpc-example.json"),
    S.file("baseline.json"),
    S.file("cross-client/results/2026-12-07-77116d32/chain-1000-results.json"),
    S.file("//build.zig"),
    zigSources,
  ],
  sandbox: "none",
  timeout: "1m",
})

const evidenceSources = [
  S.glob("cross-client/*.mjs"),
  S.file("cross-client/results/mainnet-live-proof.json"),
  S.file("cross-client/results/mainnet-live-blocks.jsonl.gz"),
]

/** Unit tests for the release-evidence tooling (proof verifier, execution records, soak plateau rule, replay timing). */
const evidenceToolsTest = S.Shell.Test({
  summary: "Test the Mainnet proof verifier, execution records, memory plateau criteria, and replay timing",
  bin: node,
  args: [
    "--test",
    "bench/cross-client/mainnet_proof_verify.test.mjs",
    "bench/cross-client/mainnet_proof_execution.test.mjs",
    "bench/cross-client/soak_stats.test.mjs",
    "bench/cross-client/arrival_schedule.test.mjs",
  ],
  data: evidenceSources,
  sandbox: "none",
  timeout: "2m",
})

/**
 * Integrity of the committed Mainnet proof bundle: digests, chain, checkpoint
 * headers, provenance. It does not run the release gate, which also needs a
 * proof captured from the binary under release.
 */
const mainnetProofCheck = S.Shell.Test({
  summary: "Verify the committed Mainnet live proof bundle offline",
  bin: node,
  args: ["bench/cross-client/verify_mainnet_proof.mjs"],
  data: evidenceSources,
  sandbox: "none",
  timeout: "2m",
})

/** Manual target to refresh bench/baseline.json from all current suite results. */
const updateBaseline = S.Shell.Run({
  summary: "Update committed bench/baseline.json from current benchmark suite results",
  bin: node,
  args: [
    "tools/bench_report.mjs",
    "--baseline",
    "bench/baseline.json",
    "--update-baseline",
  ],
  data: [
    ...allSuites,
    S.file("//tools/bench_report.mjs"),
  ],
  sandbox: "none",
  manual: true,
  timeout: "2m",
})

export const Package = S.Package({
  targets: {
    "zig-sources": zigSources,
    report,
    "deps-check": depsCheck,
    "scorecard-test": scorecardTest,
    "evidence-tools-test": evidenceToolsTest,
    "mainnet-proof-check": mainnetProofCheck,
    "update-baseline": updateBaseline,
  },
})
