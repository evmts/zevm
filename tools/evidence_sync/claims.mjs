// Finds published evidence counts in authored files and rewrites the stale ones.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { walk } from "./facts.mjs";

// `92+` is a floor and stays true as the count grows, so a trailing `+` never
// matches. Neither does a digit inside a name, such as the 3 in "Z3 SMT".
const N = "(?<![\\w.,/])(?<n>\\d{1,3}(?:,\\d{3})+|\\d+)";
const B = "\\*{0,2}";
const claim = (fact, source, when) => ({ fact, pattern: new RegExp(source, "dg"), when });
// "The RLP module has 3 fuzz targets" counts one module, not the repository.
const NOT_SUBSET = "(?<!(?:\\bmodule|\\bfile|\\bdirectory|\\.zig`?) (?:has|contains|includes) \\*{0,2})";

// Each pattern names the noun it counts. A bare "N theorems" matches only on a
// line that identifies which layer it belongs to.
const CLAIMS = [
  claim("leanSpec", `${N}${B} (?:Lean 4(?:\\.\\d+)* )?\`ZevmSpec\``),
  claim("leanSpec", `${N} (?:zero-sorry|machine-checked) (?:Lean 4 )?theorems`),
  claim("leanSpec", `${N} Lean(?: 4)? \\+ \\d+ SMT`),
  claim("leanSpec", `\\*\\*${N} theorems\\*\\*`, /`spec\/lean\/ZevmSpec\/`/),
  claim("leanTotal", `${N} Lean 4 theorems${B} \\(`),
  claim("zean", `${N}${B} Zean\\b`),
  claim("zean", `\\*\\*${N} declarations \\(`, /ZevmZean/),
  claim("zean", `proves \\*\\*${N} theorems\\*\\*`, /Zig-AIR/),
  claim("smtTheorems", `${N}${B} (?:bit-precise )?SMT-LIB2 theorems`),
  claim("smtTheorems", `${N} (?:Bitwuzla\\+Z3 )?SMT (?:proofs|\\+)`),
  claim("smtTheorems", `\\*\\*${N} theorems\\*\\* \\([^)]*quer`),
  claim("smtTheorems", `= ${N} theorem proofs`),
  claim("smtQueries", `${N}${B} Bitwuzla\\+Z3 quer`),
  claim("smtQueries", `\\(${N} queries`),
  claim("smtQueries", `${N} / [\\d,]+${B} queries`),
  claim("smtQueries", `\\d / ${N}${B} queries`),
  claim("smtVacuity", `${N} vacuity checks`),
  claim("smtPins", `${N}${B} SHA-256 (?:Zig )?(?:source(?:-body)? |SMT )?pins`),
  claim("fuzzTargets", `${NOT_SUBSET}${N}${B} (?:native )?(?:coverage-guided )?(?:Zig )?fuzz targets`),
  claim("fuzzTargets", `fuzz target counts \\(${N}\\)`),
  claim("fuzzTargets", `"${N} Targets"`, /fuzz/i),
  claim("fuzzStd", `${N}\`? \`std\\.testing\\.fuzz\``),
  claim("fuzzLocal", `${N}\`? \`t\\.fuzz\``),
  claim("fuzzSrc", `${N}\` in \`src/\``),
  claim("fuzzTools", `${N}\` in \`tools/\``),
  claim("fuzzListed", `${N}\` entries (?:listed by|in) \`tools/fuzz_ubuntu\\.sh`),
  claim("auditedScopes", `${N}${B} audited memory scopes`),
  claim("ffiSymbols", `${N}${B} FFI boundary symbols`),
];

const FILES = [
  "README.md",
  ".smithers/HOME.mjs",
  ".smithers/prompts/gardening.md",
  ".smithers/review.config.json",
  "tools/changeset_review/presets/zevm.review.config.json",
  "tools/generate_llms_txt.mjs",
];
// Generated copies, dated records, and the page that quotes Guillotine's own counts.
const SKIPPED = [
  "docs/src/",
  "docs/public/",
  "docs/node_modules/",
  "docs/dist/",
  "docs/specs/internal/",
  "docs/specs/qualification/",
  "docs/reference/changeset-review.mdx",
  ".smithers/wiki/Mythical-History.md",
];

export function authoredFiles(root) {
  const pages = ["docs", ".smithers/wiki"]
    .flatMap((dir) => walk(join(root, dir), (path) => /\.mdx?$/.test(path)))
    .map((path) => relative(root, path).split(sep).join("/"));
  return [...FILES.filter((rel) => existsSync(join(root, rel))), ...pages]
    .filter((rel) => !SKIPPED.some((prefix) => rel.startsWith(prefix)))
    .sort();
}

// A report under verify/ describes one commit.
const CITES_REPORT = /verify\/[\w.-]*report[\w.-]*\.json/;

/**
 * Returns every stale claim in `text`. A `bound` claim shares its line with a
 * citation of a commit-bound report: rewriting the number would misquote that
 * report, so it needs a new report, not an edit. Reports do not count fuzz
 * targets, so those claims are never bound.
 */
export function staleClaims(text, facts) {
  const found = [];
  let offset = 0;
  text.split("\n").forEach((line, index) => {
    const seen = new Set();
    for (const { fact, pattern, when } of CLAIMS) {
      if (facts[fact] === undefined || (when && !when.test(line))) continue;
      for (const match of line.matchAll(pattern)) {
        const [start, end] = match.indices.groups.n;
        const claimed = Number(match.groups.n.replaceAll(",", ""));
        if (claimed === facts[fact] || seen.has(start)) continue;
        seen.add(start);
        const bound = !fact.startsWith("fuzz") && CITES_REPORT.test(line);
        found.push({ fact, line: index + 1, claimed, actual: facts[fact], bound, start: offset + start, end: offset + end });
      }
    }
    offset += line.length + 1;
  });
  return found.sort((a, b) => a.start - b.start);
}

export function rewrite(text, claims) {
  let out = text;
  for (const { start, end, actual, bound } of [...claims].reverse()) {
    if (!bound) out = out.slice(0, start) + actual.toLocaleString("en-US") + out.slice(end);
  }
  return out;
}

export function syncClaims(root, facts) {
  const claims = [];
  for (const file of authoredFiles(root)) {
    const path = join(root, file);
    const text = readFileSync(path, "utf8");
    const stale = staleClaims(text, facts);
    // Counting declarations or query files cannot establish that proofs passed.
    for (const claim of stale) {
      claim.manual = /^(lean|zean|smt)/.test(claim.fact);
    }
    const next = rewrite(text, stale.filter((claim) => !claim.manual));
    if (next !== text) writeFileSync(path, next);
    claims.push(...stale.map(({ start: _start, end: _end, ...rest }) => ({ file, ...rest })));
  }
  return claims;
}
