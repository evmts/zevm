/**
 * Lightweight deterministic glob matching for repository file paths.
 * Supports `*`, `**`, `?`, and prefix/exact directory matching with zero dependencies.
 */

const cache = new Map();

export function normalizeRelPath(filePath) {
  return String(filePath ?? "")
    .replace(/\\/g, "/")
    .replace(/^\.\//, "")
    .replace(/^\/\//, "")
    .replace(/\/+/g, "/");
}

function compileGlob(pattern) {
  const norm = normalizeRelPath(pattern);
  const existing = cache.get(norm);
  if (existing) return existing;

  let regexStr = "^";
  let i = 0;
  while (i < norm.length) {
    const ch = norm[i];
    if (ch === "*") {
      if (norm[i + 1] === "*") {
        if (norm[i + 2] === "/") {
          regexStr += "(?:.*/)?";
          i += 3;
          continue;
        }
        regexStr += ".*";
        i += 2;
        continue;
      }
      regexStr += "[^/]*";
      i += 1;
      continue;
    }
    if (ch === "?") {
      regexStr += "[^/]";
      i += 1;
      continue;
    }
    if ("\\^$+?.()|[]{}".includes(ch)) {
      regexStr += `\\${ch}`;
    } else {
      regexStr += ch;
    }
    i += 1;
  }
  regexStr += "$";
  const re = new RegExp(regexStr);
  cache.set(norm, re);
  return re;
}

export function matchGlob(filePath, pattern) {
  const rel = normalizeRelPath(filePath);
  const pat = normalizeRelPath(pattern);
  if (!pat) return false;
  if (!pat.includes("*") && !pat.includes("?")) {
    return rel === pat || rel.startsWith(`${pat.replace(/\/$/, "")}/`);
  }
  return compileGlob(pat).test(rel);
}

export function matchAnyGlob(filePath, patterns = []) {
  if (!Array.isArray(patterns) || patterns.length === 0) return false;
  for (const pat of patterns) {
    if (matchGlob(filePath, pat)) return true;
  }
  return false;
}

export function escapeHtml(value) {
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function safeJsonForScript(data) {
  return JSON.stringify(data)
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/&/g, "\\u0026")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}
