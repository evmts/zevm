/**
 * Version control telemetry collector (Jujutsu `jj` first-class, `git` fallback).
 *
 * Extracts:
 * - Resolved base/head revisions and commit history in the changeset range
 * - Complete structured unified diff (files, status, additions, deletions, hunks)
 * - Exact file contents at base and head for before/after static analysis
 * - CodeScene-style historical file churn, author concentration, and temporal co-change coupling
 */

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { normalizeRelPath } from "./glob.mjs";

const MAX_HUNK_LINES_PER_FILE = 240;
const MAX_HUNK_LINES_PROOF_FILE = 95;
const MAX_HUNK_LINES_DATA_FILE = 45;
const MAX_BUFFER = 64 * 1024 * 1024;
const GIT_EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

function isLargeDataOrSnapshotFile(filePath) {
  const lower = String(filePath || "").toLowerCase();
  return (
    lower.endsWith(".json") ||
    lower.endsWith(".lock") ||
    lower.endsWith(".html") ||
    lower.includes("docs/public/") ||
    lower.includes("/results/")
  );
}

function isGeneratedProofFile(filePath) {
  const lower = String(filePath || "").toLowerCase();
  return lower.endsWith(".smt2") || lower.endsWith(".ll") || lower.includes("_fuzz");
}

function runCmd(cmd, args, cwd, { allowFail = false } = {}) {
  try {
    return {
      ok: true,
      stdout: execFileSync(cmd, args, {
        cwd,
        encoding: "utf8",
        maxBuffer: MAX_BUFFER,
        stdio: ["ignore", "pipe", "pipe"],
      }),
      stderr: "",
    };
  } catch (err) {
    if (allowFail) {
      return {
        ok: false,
        stdout: String(err.stdout ?? ""),
        stderr: String(err.stderr ?? err.message ?? ""),
      };
    }
    throw new Error(`${cmd} ${args.join(" ")} failed: ${String(err.stderr || err.message || err)}`);
  }
}

export function detectVcsKind(repoRoot, preferred = "auto") {
  const hasJj = fs.existsSync(path.join(repoRoot, ".jj"));
  const hasGit = fs.existsSync(path.join(repoRoot, ".git"));
  if (preferred === "jj" && hasJj) return "jj";
  if (preferred === "git" && hasGit) return "git";
  if (hasJj) return "jj";
  if (hasGit) return "git";
  throw new Error(`No .jj or .git repository found at ${repoRoot}`);
}

function jjArgs(args, { ignoreWorkingCopy = true } = {}) {
  return ignoreWorkingCopy ? ["--no-pager", "--ignore-working-copy", ...args] : ["--no-pager", ...args];
}

function revReferencesWorkingCopy(expr) {
  return typeof expr === "string" && expr.includes("@");
}

export function resolveRange(repoRoot, vcs, { base = null, head = null, rev = null, defaultBase = "main" } = {}) {
  if (vcs === "jj") {
    if (rev) {
      const iwc = !revReferencesWorkingCopy(rev);
      const headInfo = jjCommitMeta(repoRoot, rev, { ignoreWorkingCopy: iwc });
      const baseRev = `${rev}-`;
      const baseInfo = jjCommitMeta(repoRoot, baseRev, { ignoreWorkingCopy: true });
      return { base: baseInfo.commitId, head: headInfo.commitId, baseExpr: baseRev, headExpr: rev, baseInfo, headInfo };
    }
    if (base && head) {
      const iwc = !revReferencesWorkingCopy(base) && !revReferencesWorkingCopy(head);
      const headInfo = jjCommitMeta(repoRoot, head, { ignoreWorkingCopy: iwc });
      const baseInfo = jjCommitMeta(repoRoot, base, { ignoreWorkingCopy: true });
      return { base: baseInfo.commitId, head: headInfo.commitId, baseExpr: base, headExpr: head, baseInfo, headInfo };
    }
    // Snapshot working copy once when inspecting @, then use --ignore-working-copy for all read-only queries.
    const wcEmpty = runCmd("jj", jjArgs(["log", "-r", "@", "--no-graph", "-T", "empty"], { ignoreWorkingCopy: false }), repoRoot, { allowFail: true });
    const isEmpty = wcEmpty.ok && wcEmpty.stdout.trim() === "true";
    const resolvedHeadExpr = head || (isEmpty ? "@-" : "@");
    let resolvedBaseExpr = base;
    if (!resolvedBaseExpr) {
      if (isEmpty) {
        resolvedBaseExpr = "@--";
      } else {
        // Prefer defaultBase if it's an ancestor of head and distinct; otherwise @-
        const probe = runCmd("jj", jjArgs(["log", "-r", `${defaultBase}..${resolvedHeadExpr}`, "--no-graph", "-T", 'commit_id ++ "\\n"'], { ignoreWorkingCopy: true }), repoRoot, { allowFail: true });
        if (probe.ok && probe.stdout.trim().length > 0) {
          resolvedBaseExpr = defaultBase;
        } else {
          resolvedBaseExpr = "@-";
        }
      }
    }
    const baseInfo = jjCommitMeta(repoRoot, resolvedBaseExpr, { ignoreWorkingCopy: true });
    const headInfo = jjCommitMeta(repoRoot, resolvedHeadExpr, { ignoreWorkingCopy: true });
    return {
      base: baseInfo.commitId,
      head: headInfo.commitId,
      baseExpr: resolvedBaseExpr,
      headExpr: resolvedHeadExpr,
      baseInfo,
      headInfo,
    };
  }

  // Git fallback (used only when .jj is unavailable, e.g., bare GitHub Actions checkout).
  if (rev) {
    const headInfo = gitCommitMeta(repoRoot, rev);
    const parentExpr = `${rev}~1`;
    if (gitCommitExists(repoRoot, parentExpr)) {
      const baseInfo = gitCommitMeta(repoRoot, parentExpr);
      return { base: baseInfo.commitId, head: headInfo.commitId, baseExpr: parentExpr, headExpr: rev, baseInfo, headInfo };
    }
    const baseInfo = emptyTreeMeta();
    return { base: baseInfo.commitId, head: headInfo.commitId, baseExpr: GIT_EMPTY_TREE, headExpr: rev, baseInfo, headInfo };
  }
  const headExpr = head || "HEAD";
  const candidateBase = base || `${headExpr}~1`;
  const headInfo = gitCommitMeta(repoRoot, headExpr);
  if (gitCommitExists(repoRoot, candidateBase)) {
    const baseInfo = gitCommitMeta(repoRoot, candidateBase);
    return { base: baseInfo.commitId, head: headInfo.commitId, baseExpr: candidateBase, headExpr, baseInfo, headInfo };
  }
  const baseInfo = emptyTreeMeta();
  return { base: baseInfo.commitId, head: headInfo.commitId, baseExpr: GIT_EMPTY_TREE, headExpr, baseInfo, headInfo };
}

function gitCommitExists(repoRoot, revExpr) {
  return runCmd("git", ["rev-parse", "--verify", "--quiet", `${revExpr}^{commit}`], repoRoot, { allowFail: true }).ok;
}

function emptyTreeMeta() {
  return {
    commitId: GIT_EMPTY_TREE,
    shortSha: GIT_EMPTY_TREE.slice(0, 8),
    changeId: "",
    bookmarks: "",
    author: "root",
    email: "",
    timestamp: new Date(0).toISOString(),
    summary: "(root / shallow base)",
  };
}

function jjCommitMeta(repoRoot, revExpr, { ignoreWorkingCopy = true } = {}) {
  const tpl = [
    'commit_id',
    'change_id',
    'bookmarks',
    'author.name()',
    'author.email()',
    'committer.timestamp().format("%Y-%m-%dT%H:%M:%SZ")',
    'description.first_line()',
  ].join(' ++ "\\x1f" ++ ');
  const res = runCmd("jj", jjArgs(["log", "-r", revExpr, "--no-graph", "--limit", "1", "-T", tpl], { ignoreWorkingCopy }), repoRoot);
  const parts = res.stdout.trim().split("\x1f");
  return {
    commitId: parts[0] || "unknown",
    shortSha: (parts[0] || "unknown").slice(0, 8),
    changeId: (parts[1] || "").slice(0, 8),
    bookmarks: (parts[2] || "").trim(),
    author: parts[3] || "unknown",
    email: parts[4] || "",
    timestamp: parts[5] || new Date().toISOString(),
    summary: parts[6] || "(no description set)",
  };
}

function gitCommitMeta(repoRoot, revExpr) {
  const res = runCmd(
    "git",
    ["show", "-s", "--format=%H%x1f%h%x1f%an%x1f%ae%x1f%aI%x1f%s", revExpr],
    repoRoot,
  );
  const parts = res.stdout.trim().split("\x1f");
  return {
    commitId: parts[0] || "unknown",
    shortSha: parts[1] || (parts[0] || "unknown").slice(0, 8),
    changeId: "",
    bookmarks: "",
    author: parts[2] || "unknown",
    email: parts[3] || "",
    timestamp: parts[4] || new Date().toISOString(),
    summary: parts[5] || "(no description set)",
  };
}

export function listCommitsInRange(repoRoot, vcs, baseExpr, headExpr) {
  if (vcs === "jj") {
    const tpl = [
      'commit_id',
      'change_id',
      'bookmarks',
      'author.name()',
      'committer.timestamp().format("%Y-%m-%dT%H:%M:%SZ")',
      'description.first_line()',
      'diff.stat().total_added()',
      'diff.stat().total_removed()',
      'diff.files().map(|f| f.path()).join("\\n")',
    ].join(' ++ "\\x1f" ++ ') + ' ++ "\\x1e"';
    const res = runCmd(
      "jj",
      jjArgs(["log", "-r", `(${baseExpr}..${headExpr})`, "--no-graph", "--reversed", "-T", tpl]),
      repoRoot,
      { allowFail: true },
    );
    if (!res.ok || !res.stdout.trim()) return [];
    return res.stdout
      .split("\x1e")
      .map((s) => s.trim())
      .filter(Boolean)
      .map((row) => {
        const [commitId, changeId, bookmarks, author, timestamp, summary, addedRaw, removedRaw, filesRaw] = row.split("\x1f");
        const files = (filesRaw || "")
          .split("\n")
          .map((p) => normalizeRelPath(p.trim()))
          .filter(Boolean);
        return {
          commitId: commitId || "",
          shortSha: (commitId || "").slice(0, 8),
          changeId: (changeId || "").slice(0, 8),
          bookmarks: (bookmarks || "").trim(),
          author: author || "unknown",
          timestamp: timestamp || "",
          summary: summary || "(no description set)",
          additions: Number(addedRaw || 0) || 0,
          deletions: Number(removedRaw || 0) || 0,
          files: files.slice(0, 200),
          filesCount: files.length,
        };
      });
  }

  const res = runCmd(
    "git",
    ["log", "--reverse", "--numstat", "--format=COMMIT:%H%x1f%h%x1f%an%x1f%aI%x1f%s", `${baseExpr}..${headExpr}`],
    repoRoot,
    { allowFail: true },
  );
  if (!res.ok || !res.stdout.trim()) return [];
  const commits = [];
  let cur = null;
  for (const rawLine of res.stdout.split("\n")) {
    const line = rawLine.trim();
    if (line.startsWith("COMMIT:")) {
      if (cur) {
        cur.filesCount = cur.files.length;
        cur.files = cur.files.slice(0, 200);
        commits.push(cur);
      }
      const [commitId, shortSha, author, timestamp, summary] = line.slice("COMMIT:".length).split("\x1f");
      cur = {
        commitId: commitId || "",
        shortSha: shortSha || (commitId || "").slice(0, 8),
        changeId: "",
        bookmarks: "",
        author: author || "unknown",
        timestamp: timestamp || "",
        summary: summary || "(no description set)",
        additions: 0,
        deletions: 0,
        files: [],
        filesCount: 0,
      };
    } else if (cur && line) {
      const parts = rawLine.split("\t");
      if (parts.length >= 3) {
        const a = Number(parts[0]);
        const d = Number(parts[1]);
        if (Number.isFinite(a)) cur.additions += a;
        if (Number.isFinite(d)) cur.deletions += d;
        cur.files.push(normalizeRelPath(parts.slice(2).join("\t").trim()));
      } else {
        cur.files.push(normalizeRelPath(line));
      }
    }
  }
  if (cur) {
    cur.filesCount = cur.files.length;
    cur.files = cur.files.slice(0, 200);
    commits.push(cur);
  }
  return commits;
}

export function getRawUnifiedDiff(repoRoot, vcs, baseExpr, headExpr) {
  if (vcs === "jj") {
    const res = runCmd(
      "jj",
      jjArgs(["diff", "--git", "--from", baseExpr, "--to", headExpr]),
      repoRoot,
    );
    return res.stdout;
  }
  if (baseExpr === GIT_EMPTY_TREE) {
    const res = runCmd("git", ["diff", "--find-renames", GIT_EMPTY_TREE, headExpr], repoRoot);
    return res.stdout;
  }
  const res = runCmd("git", ["diff", "--find-renames", `${baseExpr}..${headExpr}`], repoRoot);
  return res.stdout;
}

export function parseUnifiedDiff(diffText) {
  const files = [];
  if (!diffText || !diffText.trim()) return files;

  const lines = diffText.split("\n");
  let current = null;
  let currentHunk = null;
  let oldLine = 0;
  let newLine = 0;
  let storedLines = 0;

  const flushHunk = () => {
    if (current && currentHunk) {
      current.hunks.push(currentHunk);
      currentHunk = null;
    }
  };
  const flushFile = () => {
    flushHunk();
    if (current) {
      files.push(current);
      current = null;
    }
  };

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    if (line.startsWith("diff --git ")) {
      flushFile();
      const m = line.match(/^diff --git a\/(.+?) b\/(.+)$/);
      const oldPath = m ? normalizeRelPath(m[1]) : "";
      const newPath = m ? normalizeRelPath(m[2]) : "";
      current = {
        path: newPath || oldPath,
        oldPath: oldPath && oldPath !== newPath ? oldPath : null,
        status: "M",
        isBinary: false,
        additions: 0,
        deletions: 0,
        hunks: [],
        hunksTruncated: false,
      };
      storedLines = 0;
      continue;
    }
    if (!current) continue;

    if (line.startsWith("new file mode ")) {
      current.status = "A";
      continue;
    }
    if (line.startsWith("deleted file mode ")) {
      current.status = "D";
      continue;
    }
    if (line.startsWith("rename from ")) {
      current.oldPath = normalizeRelPath(line.slice("rename from ".length).trim());
      current.status = "R";
      continue;
    }
    if (line.startsWith("rename to ")) {
      current.path = normalizeRelPath(line.slice("rename to ".length).trim());
      current.status = "R";
      continue;
    }
    if (line.startsWith("Binary files ") || line === "GIT binary patch") {
      current.isBinary = true;
      continue;
    }
    if (line.startsWith("--- ") || line.startsWith("+++ ") || line.startsWith("index ") || line.startsWith("similarity index ")) {
      continue;
    }

    const hunkMatch = line.match(/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$/);
    if (hunkMatch) {
      flushHunk();
      oldLine = Number(hunkMatch[1]);
      newLine = Number(hunkMatch[3]);
      currentHunk = {
        oldStart: oldLine,
        oldCount: hunkMatch[2] !== undefined ? Number(hunkMatch[2]) : 1,
        newStart: newLine,
        newCount: hunkMatch[4] !== undefined ? Number(hunkMatch[4]) : 1,
        header: (hunkMatch[5] || "").trim(),
        lines: [],
      };
      continue;
    }

    if (!currentHunk) continue;
    if (line.startsWith("\\ No newline at end of file")) continue;

    const fileCap = isLargeDataOrSnapshotFile(current.path)
      ? MAX_HUNK_LINES_DATA_FILE
      : isGeneratedProofFile(current.path)
        ? MAX_HUNK_LINES_PROOF_FILE
        : MAX_HUNK_LINES_PER_FILE;
    if (line.startsWith("+")) {
      current.additions += 1;
      if (storedLines < fileCap) {
        currentHunk.lines.push({ type: "add", oldLine: null, newLine, text: line.slice(1) });
        storedLines += 1;
      } else {
        current.hunksTruncated = true;
      }
      newLine += 1;
    } else if (line.startsWith("-")) {
      current.deletions += 1;
      if (storedLines < fileCap) {
        currentHunk.lines.push({ type: "del", oldLine, newLine: null, text: line.slice(1) });
        storedLines += 1;
      } else {
        current.hunksTruncated = true;
      }
      oldLine += 1;
    } else if (line.startsWith(" ") || line === "") {
      if (line === "" && i === lines.length - 1) continue;
      if (storedLines < fileCap) {
        currentHunk.lines.push({ type: "ctx", oldLine, newLine, text: line.startsWith(" ") ? line.slice(1) : "" });
        storedLines += 1;
      } else {
        current.hunksTruncated = true;
      }
      oldLine += 1;
      newLine += 1;
    }
  }

  flushFile();
  return files;
}

export function readFileAtRev(repoRoot, vcs, revExpr, relPath) {
  const norm = normalizeRelPath(relPath);
  if (vcs === "jj") {
    const res = runCmd("jj", jjArgs(["file", "show", "-r", revExpr, norm]), repoRoot, { allowFail: true });
    return res.ok ? res.stdout : null;
  }
  const res = runCmd("git", ["show", `${revExpr}:${norm}`], repoRoot, { allowFail: true });
  return res.ok ? res.stdout : null;
}

/**
 * CodeScene-style behavioral analysis:
 * - Per-file commit churn over the last `lookbackCommits` commits
 * - Author bus factor / top owner per touched file
 * - Temporal co-change coupling: files that historically change together with touched files
 */
export function collectBehavioralHistory(
  repoRoot,
  vcs,
  baseExpr,
  touchedPaths,
  { lookbackCommits = 120, coChangeMinCommits = 3, coChangeMinConfidence = 0.45 } = {},
) {
  const touchedSet = new Set(touchedPaths.map(normalizeRelPath));
  const commits = [];

  if (vcs === "jj") {
    const tpl = [
      '"COMMIT:" ++ commit_id.short(8)',
      'author.name()',
      'committer.timestamp().format("%Y-%m-%d")',
      'diff.files().map(|f| f.path()).join("\\n")',
    ].join(' ++ "\\x1f" ++ ') + ' ++ "\\x1e"';
    const res = runCmd(
      "jj",
      jjArgs(["log", "-r", `ancestors(${baseExpr}, ${lookbackCommits})`, "--no-graph", "-T", tpl]),
      repoRoot,
      { allowFail: true },
    );
    if (res.ok && res.stdout) {
      for (const chunk of res.stdout.split("\x1e")) {
        const trimmed = chunk.trim();
        if (!trimmed.startsWith("COMMIT:")) continue;
        const [shaPart, author, date, filesRaw] = trimmed.split("\x1f");
        const fileList = (filesRaw || "")
          .split("\n")
          .map((f) => normalizeRelPath(f.trim()))
          .filter(Boolean);
        // Ignore massive bulk reformat / vendoring commits (>80 files) for co-change signal hygiene
        commits.push({
          sha: shaPart.slice("COMMIT:".length),
          author: author || "unknown",
          date: date || "",
          files: fileList,
        });
      }
    }
  } else {
    const res = runCmd(
      "git",
      ["log", `-n`, String(lookbackCommits), "--name-only", "--format=COMMIT:%h%x1f%an%x1f%ad", "--date=short", baseExpr],
      repoRoot,
      { allowFail: true },
    );
    if (res.ok && res.stdout) {
      let cur = null;
      for (const rawLine of res.stdout.split("\n")) {
        const line = rawLine.trim();
        if (line.startsWith("COMMIT:")) {
          if (cur) commits.push(cur);
          const [shaPart, author, date] = line.split("\x1f");
          cur = { sha: shaPart.slice("COMMIT:".length), author: author || "unknown", date: date || "", files: [] };
        } else if (cur && line) {
          cur.files.push(normalizeRelPath(line));
        }
      }
      if (cur) commits.push(cur);
    }
  }

  const fileChurn = new Map();
  const fileAuthors = new Map();
  const fileLastDate = new Map();
  const pairCounts = new Map();

  for (const c of commits) {
    const uniqueFiles = [...new Set(c.files)];
    for (const f of uniqueFiles) {
      fileChurn.set(f, (fileChurn.get(f) || 0) + 1);
      if (!fileLastDate.has(f) && c.date) fileLastDate.set(f, c.date);
      let authors = fileAuthors.get(f);
      if (!authors) {
        authors = new Map();
        fileAuthors.set(f, authors);
      }
      authors.set(c.author, (authors.get(c.author) || 0) + 1);
    }
    if (uniqueFiles.length >= 2 && uniqueFiles.length <= 45) {
      for (const touched of uniqueFiles) {
        if (!touchedSet.has(touched)) continue;
        for (const peer of uniqueFiles) {
          if (peer === touched) continue;
          const key = `${touched}\x00${peer}`;
          pairCounts.set(key, (pairCounts.get(key) || 0) + 1);
        }
      }
    }
  }

  const perFile = {};
  for (const p of touchedSet) {
    const churn = fileChurn.get(p) || 0;
    const authorsMap = fileAuthors.get(p) || new Map();
    const authorEntries = [...authorsMap.entries()].sort((a, b) => b[1] - a[1]);
    const totalAuthorCommits = authorEntries.reduce((s, [, n]) => s + n, 0) || 1;
    const topAuthor = authorEntries[0] ? authorEntries[0][0] : "new file";
    const topAuthorShare = authorEntries[0] ? Math.round((authorEntries[0][1] / totalAuthorCommits) * 100) : 100;
    perFile[p] = {
      churnCommits: churn,
      distinctAuthors: authorEntries.length,
      topAuthor,
      topAuthorSharePct: topAuthorShare,
      lastTouchedDate: fileLastDate.get(p) || null,
    };
  }

  const coChangePairs = [];
  for (const [key, together] of pairCounts.entries()) {
    if (together < coChangeMinCommits) continue;
    const [source, peer] = key.split("\x00");
    const sourceCommits = fileChurn.get(source) || 1;
    const confidence = together / sourceCommits;
    if (confidence < coChangeMinConfidence) continue;
    coChangePairs.push({
      source,
      peer,
      coChangeCount: together,
      sourceCommits,
      confidence: Number(confidence.toFixed(2)),
      includedInChangeset: touchedSet.has(peer),
      peerExists: fs.existsSync(path.join(repoRoot, peer)),
    });
  }
  coChangePairs.sort((a, b) => {
    if (a.includedInChangeset !== b.includedInChangeset) return a.includedInChangeset ? 1 : -1;
    if (b.confidence !== a.confidence) return b.confidence - a.confidence;
    return b.coChangeCount - a.coChangeCount;
  });

  return {
    analyzedCommits: commits.length,
    perFile,
    coChangePairs: coChangePairs.slice(0, 40),
    missingCoupledFiles: coChangePairs.filter((p) => !p.includedInChangeset && p.peerExists).slice(0, 15),
    includedCoupledFiles: coChangePairs.filter((p) => p.includedInChangeset).slice(0, 15),
  };
}
