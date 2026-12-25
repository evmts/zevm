// Runs the shared workload on the real arm64 addon under emulate.py and
// requires every response to equal the portable node's, byte for byte.
// usage: compare.mjs <zevmDir> <arm64 zevm.node> <probe> <arm64 glibc root> [pageSize]
// PYTHON and PYTHONPATH select an interpreter that can import unicorn.
import { spawnSync } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { EPOCH, client, contract, openPortable, send, warm } from "../bench/workload.mjs";

const [zevmDir, addon, probe, root, page = "4096"] = process.argv.slice(2);
const { node } = await openPortable(zevmDir);
const requests = [], expected = [];
const call = client({ rpc(json) {
  const response = node.rpc(json);
  requests.push(json); expected.push(`0 ${response}`);
  return response;
} });
const size = { accounts: 40, blocks: 15 };
const from = warm(call, size);
for (let i = 0; i < 5; i++) {
  const hash = send(call, from, EPOCH + (size.blocks + i) * 12);
  call("eth_getTransactionReceipt", [hash]);
  call("debug_traceTransaction", [hash]);
  call("eth_getProof", [contract, ["0x0"], "latest"]);
}
const latest = call("eth_getBlockByNumber", ["latest", true]);

const file = join(mkdtempSync(join(tmpdir(), "zevm-arm64-")), "requests.jsonl");
writeFileSync(file, `${requests.join("\n")}\n`);
const run = spawnSync(process.env.PYTHON ?? "python3", [
  fileURLToPath(new URL("./emulate.py", import.meta.url)), "--page", page, "--root", root, probe, addon, file,
], { encoding: "utf8", maxBuffer: 1 << 28 });
const lines = run.stdout.split("\n");
console.log(lines.slice(0, 2).join(" | "));
const got = lines.slice(2, 2 + expected.length);
const wrong = expected.findIndex((line, i) => line !== got[i]);
if (run.status !== 0 || wrong !== -1) {
  console.log(`MISMATCH exit=${run.status} at request ${wrong}\n${run.stderr}\n${requests[wrong]}\n- ${expected[wrong]}\n+ ${got[wrong]}`);
  process.exit(1);
}
console.log(`${expected.length} responses identical at page size ${page}; head ${Number(latest.number)} ${latest.hash}`);
