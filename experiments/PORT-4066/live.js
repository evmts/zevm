// Turns the JSON-RPC examples on a built docs page into live ones. Pages keep
// their full static content: nothing is downloaded until a reader presses Run.
import { bind, documentedResponse, extractRequests, policyFor } from "./snippets.mjs";

const TIMEOUT_MS = 10_000;
const MAX_SHARED_BYTES = 200_000;
const base = new URL("./", import.meta.url);
const page = location.pathname.replace(/^\/docs\//, "").replace(/(index\.html|\/)$/, "");
const history = [];
let worker, pending = new Map(), nextId = 0;

function stopWorker(message) {
  worker?.terminate();
  worker = undefined;
  history.length = 0;
  for (const { reject } of pending.values()) reject(new Error(message));
  pending = new Map();
}

function startWorker() {
  let resolveReady;
  const started = new Worker(new URL("worker.js", base), { type: "module" });
  started.ready = new Promise((resolve) => { resolveReady = resolve; });
  started.onmessage = ({ data }) => {
    if (data.ready) return resolveReady();
    const call = pending.get(data.id);
    pending.delete(data.id);
    // A failed download also settles here, and the next Run starts over.
    if (data.error) { call?.reject(new Error(data.error)); if (!history.length) stopWorker(data.error); }
    else call?.resolve(data.value);
  };
  started.onerror = () => stopWorker("The ZEVM engine could not start in this browser.");
  return started;
}

function call(op, ...args) {
  worker ??= startWorker();
  const active = worker;
  const id = ++nextId;
  return new Promise((resolve, reject) => {
    let timer;
    pending.set(id, {
      resolve: (v) => { clearTimeout(timer); resolve(v); },
      reject: (e) => { clearTimeout(timer); reject(e); },
    });
    // The limit covers execution, not the download on a slow connection.
    active.ready.then(() => {
      if (pending.has(id)) timer = setTimeout(() => stopWorker("The request ran for 10 s and was stopped. The chain was reset."), TIMEOUT_MS);
    });
    active.postMessage({ id, op, args });
  });
}

const el = (tag, props = {}, ...children) => {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children);
  return node;
};
const show = (value) => value === null ? "No response: the request has no id, so it is a notification." : JSON.stringify(value, null, 2);

function remember(text, response) {
  const request = JSON.parse(text);
  if (!Array.isArray(request)) history.push({ method: request.method, result: response?.result });
}

async function execute(text, documented) {
  const value = await call("run", text, documented);
  remember(text, value.response);
  return value;
}

function verdictText(verdict) {
  switch (verdict.status) {
    case "match": return "Matches the documented response.";
    case "match-other-state": return `Matches the documented response on ${verdict.state}. This page's chain has changed since then.`;
    case "differs": return "Differs from the documented response.";
    default: return "";
  }
}

async function pack(value) {
  const stream = new Blob([JSON.stringify(value)]).stream().pipeThrough(new CompressionStream("deflate-raw"));
  const bytes = new Uint8Array(await new Response(stream).arrayBuffer());
  let text = "";
  for (const b of bytes) text += String.fromCharCode(b);
  return btoa(text).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

async function unpack(text) {
  const bytes = Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));
  const reader = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("deflate-raw")).getReader();
  const decoder = new TextDecoder();
  let size = 0, json = "";
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    // Counted while inflating, so a small link cannot expand without limit.
    if ((size += value.length) > MAX_SHARED_BYTES) { await reader.cancel(); throw new Error("too large"); }
    json += decoder.decode(value, { stream: true });
  }
  const shared = JSON.parse(json);
  if (shared?.v !== 1 || !Array.isArray(shared.requests) || !shared.requests.every((r) => typeof r === "string") || typeof shared.expected !== "string") {
    throw new Error("not a session");
  }
  return shared;
}

let engine;
const engineInfo = async () => (engine ??= await (await fetch(new URL("engine/engine.json", base))).json());

function mount(cell, index, cells) {
  const { snippet, documented, figure, note } = cell;
  const method = JSON.parse(snippet.template).method ?? "batch";
  const run = el("button", { type: "button", className: "zl-run", textContent: "Run" });
  run.setAttribute("aria-label", `Run ${method} in this page`);
  const share = el("button", { type: "button", textContent: "Copy link to this session", hidden: true });
  const reset = el("button", { type: "button", textContent: "Reset chain", hidden: true });
  const status = el("p", { className: "zl-status" });
  status.setAttribute("role", "status");
  const output = el("pre", { className: "zl-output", hidden: true, tabIndex: 0 });
  output.setAttribute("aria-label", `${method} response`);
  const diffs = el("ul", { className: "zl-diffs", hidden: true });
  const editor = el("textarea", { value: snippet.template, spellcheck: false, rows: Math.min(14, snippet.template.split("\n").length + 1) });
  editor.setAttribute("aria-label", `${method} request`);
  const edit = el("details", {}, el("summary", { textContent: "Edit request" }), editor);
  const root = el("div", { className: "zl not-content" }, el("div", { className: "zl-bar" }, run, share, reset), edit, status, diffs, output);
  figure.after(root);

  async function perform() {
    const edited = editor.value !== snippet.template;
    let request = bind({ ...snippet, template: editor.value }, history);
    if (request.missing) {
      // The example depends on earlier ones, as a reader following along would run them.
      for (const earlier of cells.slice(0, index)) {
        const step = bind(earlier.snippet, history);
        if (step.text) await execute(step.text);
      }
      request = bind({ ...snippet, template: editor.value }, history);
      if (request.missing) throw new Error(`Set ${request.missing.join(", ")} in the request first.`);
    }
    try { JSON.parse(request.text); } catch (error) { throw new Error(`The request is not valid JSON: ${error.message}`); }
    return { ...(await execute(request.text, edited ? undefined : documented)), edited };
  }

  run.onclick = async () => {
    run.disabled = true;
    diffs.hidden = true;
    status.dataset.state = "";
    status.textContent = worker ? "Running." : "Loading the ZEVM engine.";
    try {
      const { response, ms, steps, verdict } = await perform();
      const { version } = await engineInfo();
      output.textContent = show(response);
      output.hidden = false;
      status.dataset.state = verdict.status;
      status.textContent = [`ZEVM ${version} answered in ${ms < 0.1 ? "under 0.1" : ms.toFixed(1)} ms (request ${steps} on this page's chain).`, verdictText(verdict), note].filter(Boolean).join(" ");
      if (verdict.status === "differs") {
        diffs.replaceChildren(...verdict.differs.map((d) => el("li", {}, el("code", { textContent: d.path }), ` is documented as `, el("code", { textContent: JSON.stringify(d.documented) ?? "absent" }), `, engine returned `, el("code", { textContent: JSON.stringify(d.got) ?? "nothing" }))));
        diffs.hidden = false;
      }
      share.hidden = reset.hidden = false;
      share.onclick = async () => {
        const link = new URL(location.href);
        link.hash = `live=${await pack({ v: 1, engine: (await engineInfo()).sha256, requests: await call("transcript"), expected: JSON.stringify(response) })}`;
        root.dataset.link = link.href;
        try { await navigator.clipboard.writeText(link.href); share.textContent = "Link copied"; }
        catch { status.textContent = link.href; }
      };
    } catch (error) {
      status.dataset.state = "failed";
      status.textContent = error.message;
      output.hidden = true;
    } finally { run.disabled = false; }
  };
  reset.onclick = async () => {
    await call("reset");
    history.length = 0;
    share.hidden = reset.hidden = output.hidden = diffs.hidden = true;
    status.dataset.state = "";
    status.textContent = "The chain is back at block 0.";
    run.focus();
  };
}

async function offerSharedSession(content) {
  const packed = /^#live=([\w-]+)$/.exec(location.hash)?.[1];
  if (!packed) return;
  const status = el("p", { className: "zl-status" });
  status.setAttribute("role", "status");
  const panel = el("section", { className: "zl zl-shared not-content" });
  panel.setAttribute("aria-label", "Shared session");
  content.prepend(panel);
  let shared;
  try { shared = await unpack(packed); } catch {
    status.textContent = "This session link is damaged or too large to open.";
    return panel.append(status);
  }
  const list = el("ol", {}, ...shared.requests.map((r) => el("li", {}, el("code", { textContent: r }))));
  const go = el("button", { type: "button", className: "zl-run", textContent: "Replay" });
  const output = el("pre", { className: "zl-output", hidden: true, tabIndex: 0 });
  panel.append(el("p", { textContent: `Shared session with ${shared.requests.length} request${shared.requests.length === 1 ? "" : "s"}. It runs only in this page.` }), list, go, status, output);
  go.onclick = async () => {
    go.disabled = true;
    status.textContent = "Replaying.";
    try {
      const { response, identical } = await call("replay", shared.requests, shared.expected);
      history.length = 0;
      const sameEngine = (await engineInfo()).sha256 === shared.engine;
      status.dataset.state = identical ? "match" : "differs";
      status.textContent = `${identical ? "Reproduced: the final response is identical." : "Not reproduced: the final response is different."}${sameEngine ? "" : " The link was made with another ZEVM build."}`;
      output.textContent = show(response);
      output.hidden = false;
    } catch (error) { status.dataset.state = "failed"; status.textContent = error.message; }
    finally { go.disabled = false; }
  };
}

function start() {
  const content = document.querySelector(".sl-markdown-content");
  if (!content) return;
  const cells = [];
  let heading = "", open;
  for (const node of content.querySelectorAll("h2, h3, .expressive-code")) {
    if (/^H[23]$/.test(node.tagName)) { heading = node.textContent; open = undefined; continue; }
    // Expressive Code stores newlines as U+007F in its copy button.
    const code = node.querySelector("button[data-code]")?.dataset.code.replaceAll("\u007f", "\n") ?? "";
    const response = documentedResponse(code);
    if (response) { if (open) open.documented = response; open = undefined; continue; }
    open = undefined;
    for (const snippet of extractRequests(code)) {
      const policy = policyFor(page, heading, JSON.parse(snippet.template));
      if (policy.skip) { node.after(el("p", { className: "zl-skip not-content", textContent: policy.skip })); continue; }
      cells.push(open = { snippet, figure: node, note: policy.note });
    }
  }
  if (content.querySelector(".zl-skip") || cells.length || location.hash.startsWith("#live=")) {
    // Added here, not in the page head, so it never delays the first paint.
    document.head.append(el("link", { rel: "stylesheet", href: new URL("live.css", base).href }));
  }
  cells.forEach(mount);
  offerSharedSession(content);
  document.documentElement.dataset.zevmLive = String(cells.length);
}
start();
