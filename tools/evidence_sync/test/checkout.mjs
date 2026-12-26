import { rewrite, staleClaims } from "../claims.mjs";
import { collectFacts } from "../facts.mjs";
// Builds a small, offline ZEVM-shaped checkout. The ledger, mirror, llms, and
// home generators are the real ones from this repository. wiki_sync and
// changeset_review check the full tree, so they are stand-ins that pass.
import { after } from "node:test";
import { rmSync, cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import { applySync, planSync } from "../plan.mjs";

const REPO = join(dirname(fileURLToPath(import.meta.url)), "../../..");
export const LEDGER_SCOPE = "src/box.zig :: Box.open";

const zig = (alloc) => `const std = @import("std");
pub const Box = struct {
    bytes: []u8,
    pub fn open(allocator: std.mem.Allocator) !Box {
${alloc}
        return .{ .bytes = bytes };
    }
};
test "box" {}
`;
export const ONE_ALLOC = zig("        const bytes = try allocator.alloc(u8, 8);");
export const TWO_ALLOCS = zig("        const bytes = try allocator.alloc(u8, 8);\n        const extra = try allocator.alloc(u8, 8);\n        allocator.free(extra);");

export function write(root, rel, text) {
  mkdirSync(dirname(join(root, rel)), { recursive: true });
  writeFileSync(join(root, rel), text);
}
export const read = (root, rel) => readFileSync(join(root, rel), "utf8");

const temporaryRoots = [];
after(() => { for (const root of temporaryRoots) rmSync(root, { recursive: true, force: true }); });
export function makeCheckout() {
  const root = mkdtempSync(join(tmpdir(), "evidence-fixture-"));
  temporaryRoots.push(root);
  for (const rel of [
    "scripts/check-memory-audit.py",
    "scripts/memory-audit-rows.py",
    "scripts/memory-audit-notes.json",
    "tools/docs_mirror.mjs",
    "tools/generate_llms_txt.mjs",
    "tools/home_projection.mjs",
    ".smithers/HOME.mjs",
    "skills/zevm/SKILL.md",
  ]) {
    mkdirSync(dirname(join(root, rel)), { recursive: true });
    cpSync(join(REPO, rel), join(root, rel));
  }
  for (const rel of ["tools/wiki_sync.mjs", "tools/changeset_review.mjs"]) write(root, rel, "// stand-in: always passes\n");
  write(root, ".smithers/factory.json", JSON.stringify({ github: { maintainers: ["maintainer"] } }));
  write(root, "src/box.zig", ONE_ALLOC);
  write(root, "tools/c_abi_fuzz_test.zig", "");
  write(root, "src/c_bindings.zig", "export fn zevm_version() u32 {\n    return 1;\n}\n");
  write(root, "src/fuzz/box_fuzz_test.zig", 'const box = @import("../box.zig");\ntest "fuzz: box" { try std.testing.fuzz({}, box.f, .{}); }\n');
  write(root, "spec/lean/ZevmSpec/A.lean", "theorem a : True := trivial\n");
  write(root, "verify/lean/ZevmZean/B.lean", "theorem b : True := trivial\n");
  write(root, "verify/smt/model_pins.json", "{}\n");
  write(root, "verify/smt/proofs/a.smt2", "(check-sat)\n");
  write(
    root,
    "scripts/memory-audit-reviewed.json",
    JSON.stringify({
      scopes: { [LEDGER_SCOPE]: "The single allocation is returned to the caller, which owns and frees it." },
      ffi: { "src/c_bindings.zig :: zevm_version": "Returns a constant and touches no memory." },
    }),
  );
  const markers = ["SUMMARY", "REGISTRY", "FFI"].map((name) => `<!-- MEMORY_AUDIT_${name}_START -->\n<!-- MEMORY_AUDIT_${name}_END -->`);
  write(root, "MEMORY.md", `# Memory\n${markers.join("\n")}\n`);
  write(root, "README.md", "# ZEVM\n\nThe suite has 1 fuzz targets.\n");
  write(root, "docs/index.mdx", "---\ntitle: Home\ndescription: Home page\n---\n\nThere are 1 fuzz targets and 1 audited memory scopes.\n");
  for (const command of [
    ["python3", "scripts/memory-audit-rows.py", "--write"],
    ["node", "tools/docs_mirror.mjs", "--write"],
    ["node", "tools/generate_llms_txt.mjs", "--write"],
    ["node", "tools/home_projection.mjs", "--write"],
  ]) {
    const { status, stderr, stdout } = spawnSync(command[0], command.slice(1), { cwd: root, encoding: "utf8", env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" } });
    if (status !== 0) throw new Error(`${command.join(" ")}: ${stdout}${stderr}`);
  }
  // Fixtures use synthetic proof counts, so align their source-only examples explicitly.
  for (const rel of [".smithers/HOME.mjs", "tools/generate_llms_txt.mjs"]) {
    const text = read(root, rel);
    write(root, rel, rewrite(text, staleClaims(text, collectFacts(root).facts)));
  }
  applySync(root, planSync(root).digest);
  return root;
}

/** One new fuzz target: MEMORY.md, README, a doc page, and its mirrors go stale. */
export function addFuzzTarget(root) {
  write(root, "src/fuzz/two_fuzz_test.zig", 'const box = @import("../box.zig");\ntest "fuzz: two" { try std.testing.fuzz({}, box.f, .{}); }\n');
}
