import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  analyzeCrossClientResult,
  analyzeGenesisContracts,
  writeCrossClientDebugArtifacts,
  writeCrossClientFailureArtifact,
} from "../bench/lib/client_debug.mjs";
import {
  analyzeBytecode,
  diffBytecodes,
  diffExecutionOutputs,
  disassembleBytecode,
} from "../bench/lib/debug_core.mjs";
import {
  buildColdStorageCode,
  buildComputeLoopCode,
  buildErc20Code,
  buildPrecompileLoopCode,
} from "../bench/cross-client/eth_tx.mjs";

test("analyzeGenesisContracts disassembles and fingerprints all 4 ZEVM cross-client contracts", () => {
  const genesis = {
    alloc: {
      "0000000000000000000000000000000000001001": { code: buildComputeLoopCode() },
      "0000000000000000000000000000000000001002": { code: buildErc20Code(), storage: { "0x01": "0x01" } },
      "0000000000000000000000000000000000001003": { code: buildColdStorageCode() },
      "0000000000000000000000000000000000001004": { code: buildPrecompileLoopCode() },
    },
  };
  const contracts = analyzeGenesisContracts(genesis);
  assert.equal(contracts.length, 4);
  for (const c of contracts) {
    assert.ok(c.bytesLen > 0);
    assert.ok(c.totalOps > 0);
    assert.ok(c.disassemblyPreview.length > 0);
  }
  const compute = contracts.find((c) => c.address.endsWith("1001"));
  assert.ok(compute.loopCount >= 1, "compute contract must contain a loop");

  const diff = diffBytecodes(buildComputeLoopCode(), buildErc20Code(), "compute", "erc20");
  assert.equal(diff.identical, false);
  assert.ok(diff.hunks.length > 0);
});

test("analyzeCrossClientResult extracts ZEVM stage attribution, speed diffs, issues, and agent artifacts from real disk-r3.json", () => {
  const resultPath = path.resolve(import.meta.dirname, "../bench/cross-client/results/2026-12-06-fullnode/disk-r3.json");
  const raw = JSON.parse(fs.readFileSync(resultPath, "utf8"));
  const report = analyzeCrossClientResult(raw);

  assert.equal(report.schemaVersion, "zevm-cross-client-debug.v1");
  assert.ok(report.workloads.length >= 6);
  const erc20 = report.workloads.find((w) => w.name === "erc20_500tx");
  assert.ok(erc20);
  assert.ok(erc20.zevmStageBreakdown, "expected ZEVM telemetry stage breakdown");
  assert.ok(erc20.zevmStageBreakdown.stages.length > 0);
  assert.ok(erc20.whyExplanation.length > 20);
  assert.ok(report.issues.length > 0, "expected host load or speed gap issues detected");

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-bench-debug-"));
  try {
    const out = writeCrossClientDebugArtifacts(tmp, report);
    assert.ok(fs.existsSync(out.jsonPath));
    assert.ok(fs.existsSync(out.issuesPath));
    assert.ok(fs.existsSync(out.llmsPath));
    const llms = fs.readFileSync(out.llmsPath, "utf8");
    assert.match(llms, /ZEVM Cross-Client Benchmark Debug/);
    assert.match(llms, /erc20_500tx/);

    const fail = writeCrossClientFailureArtifact(tmp, {
      client: "zevm-flat",
      workload: "erc20_500tx",
      category: "state_root_mismatch",
      reason: "stateRoot diverged after block 2",
      expected: { stateRoot: "0xaaaa" },
      actual: { stateRoot: "0xbbbb" },
    });
    assert.ok(fs.existsSync(fail.jsonPath));
    assert.ok(fs.existsSync(fail.mdPath));
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test("disassembleBytecode + diffExecutionOutputs parity sanity in zevm copy", () => {
  const d = disassembleBytecode("0x60016002015f5260205ff3");
  assert.equal(d.instructions[0].name, "PUSH1");
  assert.equal(d.instructions[2].name, "ADD");
  const outDiff = diffExecutionOutputs({ success: true, gas_used: 25000, output_hex: "0x01" }, { success: true, gas_used: 23000, output_hex: "0x02" });
  assert.equal(outDiff.gasDelta, 2000);
  assert.equal(outDiff.firstDiffByte, 0);
  assert.ok(analyzeBytecode("0x60016002015f5260205ff3").totalOps > 0);
});
