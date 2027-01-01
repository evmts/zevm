// Shared rules: which documented snippets can run locally, how shell variables
// bind, and what counts as agreeing with a documented response. Used unchanged
// by the page (live.js), the engine worker and the command-line checker.

const LIGHT = "Needs a synced light client, so it does not run in this page.";
const POLICY = [
  { page: /quickstart\/run-light-mode$/, skip: LIGHT },
  { page: /configuration\/light-mode$/, skip: LIGHT },
  { page: /json-rpc\/verified-light-mode-reads$/, skip: LIGHT },
  { page: /release-metadata-runbook$/, skip: LIGHT },
  { page: /quickstart\/run-full-node$/, skip: "Needs a synced full node, so it does not run in this page." },
  { page: /quickstart\/run-trusted-mode$/, heading: /Public Network Preset/i, skip: "Needs --network sepolia, so it does not run in this page." },
  { page: /json-rpc\/dev-controls$/, method: /^zevm_reset$/, skip: "Needs an upstream RPC, and this page makes no upstream requests." },
  { page: /quickstart\/forked-dev-node$/, note: "This chain is not forked, so fork fields and upstream state differ from a forked node." },
];

export function policyFor(page, heading, request) {
  const slug = page.replace(/\/+$/, "");
  for (const rule of POLICY) {
    if (!rule.page.test(slug)) continue;
    if (rule.heading && !rule.heading.test(heading ?? "")) continue;
    if (rule.method && !rule.method.test(request?.method ?? "")) continue;
    return { skip: rule.skip, note: rule.note };
  }
  return {};
}

const isRequest = (v) => Array.isArray(v)
  ? v.length > 0 && v.every(isRequest)
  : !!v && typeof v === "object" && v.jsonrpc === "2.0" && typeof v.method === "string";

const parse = (text) => { try { return JSON.parse(text); } catch { return undefined; } };

// Reads one shell word: adjacent '...' and "..." parts. "$NAME" becomes ${NAME}.
function shellWord(text, start) {
  let at = start, out = "";
  while (at < text.length && !/\s/.test(text[at])) {
    const quote = text[at];
    if (quote !== "'" && quote !== '"') { out += quote; at += 1; continue; }
    const end = text.indexOf(quote, at + 1);
    if (end < 0) return undefined;
    const part = text.slice(at + 1, end);
    out += quote === "'" ? part : part.replace(/\$\{?(\w+)\}?/g, "${$1}");
    at = end + 1;
  }
  return out;
}

// Splits a bash fence into commands: blank lines, comments and newlines without
// a trailing backslash end a command, except inside quotes.
function commands(code) {
  const list = [];
  let current = "", quote = "";
  for (let i = 0; i < code.length; i++) {
    const c = code[i];
    if (!quote && c === "\\" && code[i + 1] === "\n") { current += " "; i += 1; continue; }
    if (!quote && c === "#" && (i === 0 || /\s/.test(code[i - 1]))) {
      while (i + 1 < code.length && code[i + 1] !== "\n") i += 1;
      continue;
    }
    if (!quote && c === "\n") { list.push(current); current = ""; continue; }
    if (quote ? c === quote : c === "'" || c === '"') quote = quote ? "" : c;
    current += c;
  }
  list.push(current);
  return list.map((s) => s.trim()).filter(Boolean);
}

/** Requests in one fence: [{ template, vars, defaults }]. */
export function extractRequests(code) {
  const whole = parse(code);
  if (whole !== undefined) return isRequest(whole) ? [{ template: code.trim(), vars: [], defaults: {} }] : [];
  const found = [], defaults = {};
  for (const command of commands(code)) {
    const assigned = /^(\w+)=(\S+)$/.exec(command);
    if (assigned) { defaults[assigned[1]] = assigned[2]; continue; }
    if (!/^curl\s/.test(command)) continue;
    // Only what the JSON-RPC endpoint itself would answer: snippets that show
    // wrong paths, methods or content types are about HTTP, not this engine.
    const url = /https?:\/\/[^\s'"]+/.exec(command)?.[0];
    if (!url || !/^http:\/\/(127\.0\.0\.1|localhost):8545\/?$/.test(url)) continue;
    if (!/-X\s+POST\b/.test(command) || !/content-type:\s*application\/json/i.test(command)) continue;
    const data = /\s(?:--data|-d)\s+/.exec(command);
    const template = data && shellWord(command, data.index + data[0].length);
    if (!template) continue;
    const vars = [...template.matchAll(/\$\{(\w+)\}/g)].map((m) => m[1]);
    if (!isRequest(parse(template))) continue;
    found.push({ template, vars, defaults: { ...defaults } });
  }
  return found;
}

/** A fence that documents a response, or undefined. */
export function documentedResponse(code) {
  const value = parse(code);
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  return value.jsonrpc === "2.0" && ("result" in value || "error" in value) ? value : undefined;
}

const SOURCES = { TX_HASH: /^eth_send(Raw)?Transaction$/, SNAPSHOT_ID: /_snapshot$/ };

/** Fills ${NAME} from session results, then from the snippet's own default. */
export function bind(snippet, history) {
  const missing = [];
  const text = snippet.template.replace(/\$\{(\w+)\}/g, (_, name) => {
    const source = SOURCES[name];
    const from = source && history.findLast((h) => source.test(h.method) && typeof h.result === "string");
    const value = from?.result ?? snippet.defaults[name];
    if (value === undefined || value.includes("...")) { missing.push(name); return ""; }
    return value;
  });
  return missing.length ? { missing } : { text };
}

/** Differences from a documented response. A string holding "..." is a placeholder. */
export function compare(documented, got, path = "", out = { differs: [], undocumented: [] }) {
  const differ = () => out.differs.push({ path: path || "response", documented, got });
  if (typeof documented === "string" && documented.includes("...")) {
    const [head, tail] = [documented.slice(0, documented.indexOf("...")), documented.slice(documented.lastIndexOf("...") + 3)];
    if (typeof got !== "string" || !got.startsWith(head) || !got.endsWith(tail)) differ();
  } else if (Array.isArray(documented)) {
    if (!Array.isArray(got) || got.length !== documented.length) differ();
    else documented.forEach((v, i) => compare(v, got[i], `${path}[${i}]`, out));
  } else if (documented && typeof documented === "object") {
    if (!got || typeof got !== "object" || Array.isArray(got)) { differ(); return out; }
    for (const key of Object.keys(documented)) compare(documented[key], got[key], path ? `${path}.${key}` : key, out);
    for (const key of Object.keys(got)) if (!(key in documented)) out.undocumented.push(path ? `${path}.${key}` : key);
  } else if (documented !== got) differ();
  return out;
}

const MINE = '{"jsonrpc":"2.0","id":1,"method":"zevm_mine","params":[]}';
const PAY = '{"jsonrpc":"2.0","id":1,"method":"eth_sendTransaction","params":[{"from":"0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266","to":"0x70997970C51812dc3A010C7d01b50e0d17dc79C8","value":"0x1"}]}';
export const RETRY_STATES = [
  { name: "a fresh chain", prelude: [] },
  { name: "a fresh chain with one mined block", prelude: [MINE] },
  { name: "a fresh chain with one mined transaction", prelude: [PAY] },
];

/**
 * Judges a response. A mismatch may only mean this session has moved on, so the
 * request is retried on each named clean state before it is called a difference.
 */
export async function judge(text, response, documented, runFresh) {
  if (!documented) return { status: "undocumented" };
  const first = compare(documented, response);
  if (!first.differs.length) return { status: "match", ...first };
  for (const state of RETRY_STATES) {
    const retry = compare(documented, await runFresh(state.prelude, text));
    if (!retry.differs.length) return { status: "match-other-state", state: state.name, ...retry, differs: first.differs };
  }
  return { status: "differs", ...first };
}
