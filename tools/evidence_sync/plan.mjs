// Plans an evidence sync in a disposable copy of the checkout, and applies a
// plan only when its digest was approved. Planning never writes to `root`.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, relative, resolve, sep } from "node:path";
import { syncClaims } from "./claims.mjs";
import { collectFacts, walk } from "./facts.mjs";

const NOT_COPIED = new Set([".git", ".jj", ".deps", ".flows", ".zig-cache", "zig-cache", "zig-out", "node_modules", ".claude"]);
const NOT_COPIED_PATHS = new Set(["lib", "target", ".smithers/cache", ".smithers/reports"]);
const WRITABLE = [
  "MEMORY.md",
  "README.md",
  "docs/",
  ".smithers/HOME.mjs",
  ".smithers/home.json",
  ".smithers/prompts/gardening.md",
  ".smithers/review.config.json",
  ".smithers/wiki/",
  "tools/changeset_review/presets/zevm.review.config.json",
  "tools/generate_llms_txt.mjs",
];
const LEDGER = ["python3", "scripts/memory-audit-rows.py"];
const MIRRORS = [
  ["node", "tools/docs_mirror.mjs", "--write"],
  ["node", "tools/generate_llms_txt.mjs", "--write"],
  ["node", "tools/home_projection.mjs", "--write"],
];
export const CHECKS = [
  ["python3", "scripts/check-memory-audit.py"],
  ["node", "tools/docs_mirror.mjs"],
  ["node", "tools/generate_llms_txt.mjs", "--check"],
  ["node", "tools/home_projection.mjs", "--check"],
  ["node", "tools/wiki_sync.mjs", "--check"],
  ["node", "tools/changeset_review.mjs", "check-config", "--all-presets"],
];

const sha = (data) => createHash("sha256").update(data).digest("hex");
const posix = (root, path) => relative(root, path).split(sep).join("/");
const copied = (root) => (path) => !NOT_COPIED.has(basename(path)) && !NOT_COPIED_PATHS.has(posix(root, path));

function run(cwd, [bin, ...args]) {
  const result = spawnSync(bin, args, {
    cwd,
    encoding: "utf8",
    env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" },
    maxBuffer: 64 * 1024 * 1024,
    timeout: 300_000,
  });
  const output = `${result.stdout ?? ""}${result.stderr ?? ""}${result.error ?? ""}`.trim();
  return { ok: result.status === 0, output, command: [bin, ...args].join(" ") };
}

export function ledgerRows(text) {
  const rows = new Map();
  for (const match of text.matchAll(/^\| `([^`]+)` \| `([^`]+)` \| `([^`]*)` \| .*?\[ARG\] \| (.*) \|$/gm)) {
    rows.set(`${match[1]} :: ${match[2]}`, { ops: match[3], argument: match[4] });
  }
  return rows;
}

/**
 * Compares two ledgers. `holds` are scopes whose memory operations changed while
 * the argument a reviewer wrote for the old operations was carried over. The
 * generator accepts them, so a person has to re-read them.
 */
export function ledgerChanges(before, after, reviewed) {
  const [old, next] = [ledgerRows(before), ledgerRows(after)];
  const both = [...next.keys()].filter((key) => old.has(key));
  const resigned = both.filter((key) => old.get(key).ops !== next.get(key).ops);
  return {
    added: [...next.keys()].filter((key) => !old.has(key)),
    removed: [...old.keys()].filter((key) => !next.has(key)),
    resigned,
    holds: resigned
      .filter((key) => reviewed.has(key) && old.get(key).argument === next.get(key).argument)
      .map((key) => ({ scope: key, before: old.get(key).ops, after: next.get(key).ops })),
  };
}

function changedFiles(root, stage) {
  const list = (dir) => new Map(filesUnder(dir).map((path) => [posix(dir, path), path]));
  const [before, after] = [list(root), list(stage)];
  const files = [];
  for (const [path, staged] of after) {
    const next = readFileSync(staged);
    const old = before.has(path) ? readFileSync(before.get(path)) : undefined;
    if (!old?.equals(next)) files.push({ path, before: old ? sha(old) : null, after: sha(next) });
  }
  return { files, deleted: [...before.keys()].filter((path) => !after.has(path)) };
}

function filesUnder(root) {
  // Only trees that a generator can write need comparing.
  return ["docs", ".smithers", "tools", "scripts"]
    .flatMap((dir) => walk(join(root, dir), (path) => !posix(root, path).split("/").some((part) => NOT_COPIED.has(part))))
    .concat(["MEMORY.md", "README.md"].map((name) => join(root, name)).filter(existsSync))
    .filter((path) => ![...NOT_COPIED_PATHS].some((prefix) => posix(root, path).startsWith(`${prefix}/`)));
}

function unifiedDiff(root, stage, files) {
  return files
    .map(({ path, before }) => {
      const args = ["-u", "-L", before ? `a/${path}` : "/dev/null", "-L", `b/${path}`, before ? join(root, path) : "/dev/null", join(stage, path)];
      return `diff --git a/${path} b/${path}\n${spawnSync("diff", args, { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 }).stdout}`;
    })
    .join("");
}

function withStage(root, use) {
  const stage = mkdtempSync(join(tmpdir(), "evidence-sync-"));
  try {
    cpSync(root, stage, { recursive: true, filter: copied(root) });
    return use(stage);
  } finally {
    if (process.env.EVIDENCE_SYNC_KEEP_STAGE !== "1") rmSync(stage, { recursive: true, force: true });
  }
}

function planIn(root, stage) {
  const plan = { status: "clean", blockers: [], notes: [], facts: {}, claims: [], ledger: null, files: [], checks: [], digest: "", diff: "" };
  const reviewedPath = join(stage, "scripts/memory-audit-reviewed.json");
  const ledgerPath = join(stage, "MEMORY.md");
  const before = readFileSync(ledgerPath, "utf8");
  const ledger = run(stage, [...LEDGER, "--write"]);
  if (!ledger.ok) return { ...plan, status: "blocked", blockers: [`${ledger.command}\n${ledger.output}`] };
  const reviews = JSON.parse(readFileSync(reviewedPath, "utf8"));
  const reviewed = new Set([...Object.keys(reviews.scopes ?? {}), ...Object.keys(reviews.ffi ?? {})]);
  plan.ledger = ledgerChanges(before, readFileSync(ledgerPath, "utf8"), reviewed);
  Object.assign(plan, collectFacts(stage));
  plan.claims = syncClaims(stage, plan.facts);

  for (const result of MIRRORS.map((step) => run(stage, step))) {
    if (!result.ok) plan.blockers.push(`${result.command}\n${result.output}`);
  }
  const { files, deleted } = changedFiles(root, stage);
  plan.files = files;
  for (const path of deleted) plan.blockers.push(`refusing to delete ${path}`);
  for (const { path } of files) {
    if (!WRITABLE.some((allowed) => path === allowed || (allowed.endsWith("/") && path.startsWith(allowed)))) {
      plan.blockers.push(`refusing to write outside the evidence files: ${path}`);
    }
  }
  if (files.length > 0) {
    plan.checks = CHECKS.map((step) => run(stage, step)).map(({ ok, output, command }) => ({ command, ok, output: ok ? "" : output }));
    for (const { command, output } of plan.checks.filter(({ ok }) => !ok)) plan.blockers.push(`${command}\n${output}`);
    plan.diff = unifiedDiff(root, stage, files);
    plan.digest = sha(JSON.stringify({ files, holds: plan.ledger.holds }));
  }
  plan.status = plan.blockers.length > 0 ? "blocked" : files.length > 0 ? "drift" : "clean";
  return plan;
}

export function planSync(root) {
  const absolute = resolve(root);
  return withStage(absolute, (stage) => planIn(absolute, stage));
}

/** Applies the plan whose digest was approved. Any change to the inputs since then is refused. */
export function applySync(root, digest) {
  const absolute = resolve(root);
  return withStage(absolute, (stage) => {
    const plan = planIn(absolute, stage);
    if (plan.status === "clean") return { applied: [], alreadyCurrent: true };
    if (plan.status === "blocked") throw new Error(`plan is blocked:\n${plan.blockers.join("\n")}`);
    if (plan.digest !== digest) throw new Error(`approved plan ${digest} is out of date; the checkout now plans ${plan.digest}`);
    for (const { path } of plan.files) {
      const target = join(absolute, path);
      if (existsSync(target) && !lstatSync(target).isFile()) throw new Error(`refusing to replace a non-regular file: ${path}`);
    }
    for (const { path } of plan.files) {
      const target = join(absolute, path);
      mkdirSync(dirname(target), { recursive: true });
      const temporary = `${target}.evidence-sync`;
      writeFileSync(temporary, readFileSync(join(stage, path)), { mode: existsSync(target) ? lstatSync(target).mode : 0o644 });
      renameSync(temporary, target);
    }
    return { applied: plan.files.map(({ path }) => path), alreadyCurrent: false };
  });
}

export function describe(plan) {
  const lines = [`evidence-sync: ${plan.status}`];
  if (plan.ledger) {
    const { added, removed, resigned, holds } = plan.ledger;
    lines.push(`MEMORY.md scopes: ${added.length} added, ${removed.length} removed, ${resigned.length} with changed operations`);
    for (const { scope, before, after } of holds) {
      lines.push(`REREAD ${scope}: operations changed from "${before}" to "${after}" but its reviewed argument did not`);
    }
  }
  for (const { file, line, fact, claimed, actual, bound } of plan.claims) {
    lines.push(`${file}:${line} ${fact} ${claimed} -> ${actual}${bound ? " (line cites a commit-bound report; not edited, regenerate the report)" : ""}`);
  }
  for (const note of plan.notes) lines.push(`note: ${note}`);
  for (const blocker of plan.blockers) lines.push(`BLOCKED ${blocker}`);
  if (plan.files.length > 0) {
    lines.push(`${plan.files.length} files to write: ${plan.files.map(({ path }) => path).join(", ")}`);
    lines.push(`checks: ${plan.checks.filter(({ ok }) => ok).length}/${plan.checks.length} passed on the staged copy`);
    lines.push("Proof counts come from committed files. verify.yml runs the solvers and Lean; this tool does not.");
    lines.push(`plan digest: ${plan.digest}`);
  }
  return lines.join("\n");
}
