// Plans an evidence sync in a disposable copy of the checkout, and applies a
// plan only when its digest was approved. Planning never writes to `root`.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readdirSync, cpSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, relative, resolve, sep } from "node:path";
import { syncClaims } from "./claims.mjs";
import { collectFacts } from "./facts.mjs";

const NOT_COPIED = new Set([".git", ".jj", ".deps", ".flows", ".results", ".zig-cache", "zig-cache", "zig-out", "node_modules", ".claude"]);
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

function filesUnder(root, wanted = (entry) => entry.isFile()) {
  const keep = copied(root);
  const files = [];
  function visit(dir) {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (!keep(path)) continue;
      if (entry.isDirectory()) visit(path);
      else if (wanted(entry)) files.push(path);
    }
  }
  visit(root);
  return files.sort();
}

const linksUnder = (root) => filesUnder(root, (entry) => entry.isSymbolicLink());

/** Fingerprints every file and link that planning can read, before any generator runs. */
function inputDigest(stage) {
  const files = filesUnder(stage).map((path) => [posix(stage, path), sha(readFileSync(path))]);
  const links = linksUnder(stage).map((path) => [posix(stage, path), readlinkSync(path)]);
  return sha(JSON.stringify({ files, links }));
}

/** A write through a link at an evidence path must land in the stage. */
function refuseEscapingLinks(stage) {
  const base = realpathSync(stage) + sep;
  for (const link of linksUnder(stage)) {
    const path = posix(stage, link);
    const evidence = WRITABLE.some((allowed) =>
      path === allowed || (allowed.endsWith("/") && path.startsWith(allowed)) || allowed.startsWith(`${path}/`));
    if (!evidence) continue;
    let target = "";
    try {
      target = realpathSync(link);
    } catch {
      // A dangling link has no target inside the stage either.
    }
    if (!target.startsWith(base)) throw new Error(`refusing a link that does not resolve inside the planning copy: ${path}`);
  }
}

function unifiedDiff(root, stage, files) {
  return files
    .map(({ path, before }) => {
      const args = ["-u", "-L", before ? `a/${path}` : "/dev/null", "-L", `b/${path}`, before ? join(root, path) : "/dev/null", join(stage, path)];
      const diff = spawnSync("diff", args, { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
      if (diff.status !== 1 || !diff.stdout) throw new Error(`cannot render diff for ${path}`);
      return `diff --git a/${path} b/${path}\n${diff.stdout}`;
    })
    .join("");
}

function withStage(root, use) {
  const stage = mkdtempSync(join(tmpdir(), "evidence-sync-"));
  try {
    // Without verbatimSymlinks, relative links would point back into `root`.
    cpSync(root, stage, { recursive: true, filter: copied(root), verbatimSymlinks: true });
    refuseEscapingLinks(stage);
    return use(stage);
  } finally {
    if (process.env.EVIDENCE_SYNC_KEEP_STAGE !== "1") rmSync(stage, { recursive: true, force: true });
  }
}

function planIn(root, stage) {
  const plan = { status: "clean", blockers: [], notes: [], facts: {}, claims: [], ledger: null, files: [], checks: [], digest: "", diff: "" };
  const inputs = inputDigest(stage);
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
  plan.checks = CHECKS.map((step) => run(stage, step)).map(({ ok, output, command }) => ({ command, ok, output: ok ? "" : output }));
  for (const { command, output } of plan.checks.filter(({ ok }) => !ok)) plan.blockers.push(`${command}\n${output}`);
  if (files.length > 0) {
    plan.diff = unifiedDiff(root, stage, files);
    plan.digest = sha(JSON.stringify({ inputs, files, holds: plan.ledger.holds }));
  }
  if (!files.length && plan.claims.some(c => c.manual || c.bound)) {
    plan.blockers.push("Only manual evidence updates remain. Verify the published reports.");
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
    const prepared = [], installed = [];
    const fingerprint = (target) => {
      const stat = lstatSync(target, { throwIfNoEntry: false });
      if (!stat) return null;
      if (!stat.isFile()) throw new Error(`refusing a non-regular target: ${target}`);
      return sha(readFileSync(target));
    };
    try {
      // Prepare all replacements and backups on their destinations' filesystems.
      for (const file of plan.files) {
        const target = join(absolute, file.path);
        mkdirSync(dirname(target), { recursive: true });
        if (fingerprint(target) !== file.before) throw new Error(`changed during apply: ${file.path}`);
        const dir = mkdtempSync(join(dirname(target), ".evidence-write-"));
        const next = join(dir, "next"), backup = join(dir, "original");
        prepared.push({ ...file, dir, target, next, backup });
        if (file.before !== null) {
          cpSync(target, backup);
          if (fingerprint(backup) !== file.before) throw new Error(`changed while backing up: ${file.path}`);
        }
        writeFileSync(next, readFileSync(join(stage, file.path)), {
          flag: "wx", mode: file.before === null ? 0o644 : lstatSync(target).mode,
        });
        if (fingerprint(next) !== file.after) throw new Error(`staged file changed: ${file.path}`);
      }
      for (const item of prepared) {
        if (fingerprint(item.target) !== item.before) throw new Error(`changed during apply: ${item.path}`);
        renameSync(item.next, item.target);
        installed.push(item);
      }
    } catch (error) {
      const recovery = [];
      for (const item of installed.reverse()) {
        try {
          if (fingerprint(item.target) !== item.after) throw new Error("concurrent edit");
          if (item.before === null) rmSync(item.target);
          else renameSync(item.backup, item.target);
        } catch {
          item.keep = true;
          recovery.push(item.dir);
        }
      }
      if (recovery.length) throw new Error(`Rollback requires manual recovery in ${recovery.join(", ")}`, { cause: error });
      throw error;
    } finally {
      for (const item of prepared) if (!item.keep) rmSync(item.dir, { recursive: true, force: true });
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
  for (const { file, line, fact, claimed, actual, bound, manual } of plan.claims) {
    lines.push(`${file}:${line} ${fact} ${claimed} -> ${actual}${bound ? " (line cites a commit-bound report; not edited, regenerate the report)" : manual ? " (verify proof results before updating manually)" : ""}`);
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
