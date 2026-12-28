/**
 * Client-side interactive JavaScript embedded into the self-contained HTML artifact.
 * Renders all Tufte-style SVG charts, interactive architecture & blast-radius maps,
 * syntax-highlighted Unified/Split diffs, Guided Walkthrough Tour, multi-lens findings,
 * slide-out Evidence Drawer, instant search modal, and localStorage sign-off persistence.
 */

export function buildClientScript() {
  return String.raw`
(function () {
  "use strict";

  const DATA = window.__REVIEW_DATA__;
  if (!DATA) return;
  const { telemetry: T, narrative: N, config: C, markdownSummary: MD } = DATA;
  // Hydrate compact tuple-encoded diff lines ([code, oldLine, newLine, text]) back to objects
  const TYPE_MAP = { a: "add", d: "del", c: "ctx" };
  for (const f of T.files || []) {
    for (const h of f.hunks || []) {
      if (Array.isArray(h.lines) && Array.isArray(h.lines[0])) {
        h.lines = h.lines.map((row) => ({ type: TYPE_MAP[row[0]] || "ctx", oldLine: row[1], newLine: row[2], text: row[3] }));
      }
    }
  }
  const STORE_KEY = "smithers-changeset-review:" + (T.vcs.diffDigest || "default");

  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));

  function esc(s) {
    return String(s ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function mdInline(s) {
    return esc(s)
      .replace(/\`([^\`]+)\`/g, '<code class="inline-code">$1</code>')
      .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  }

  const GLOSSARY_STOP = new Set([
    "and", "the", "for", "with", "from", "into", "that", "this", "mode", "rule", "pins", "pin",
    "model", "layer", "layers", "map", "cloud", "trust", "tiers", "tier", "light", "client",
    "fork", "empty", "account", "clearing", "formal", "verification", "proofs", "proof",
    "protocol", "parallel", "execution", "reference", "tracer", "arena", "allocator", "dispatch",
    "register", "passing", "single", "pass", "zero", "crash", "fusions", "parity", "gate", "gas",
    "receipt", "three", "regime", "ultra", "realistic", "benchmark", "benchmarks", "direct",
    "asymmetry", "disclosure", "native", "stack", "backpressure", "lighthouse", "factory",
    "release", "qualification", "round", "abi", "eips", "evm", "api", "mini", "engine", "system",
  ]);

  const GLOSSARY_MATCHERS = (() => {
    const byAlias = new Map();
    const addAlias = (alias, g) => {
      const clean = String(alias || "").trim();
      if (clean.length < 3 || clean.length > 42) return;
      if (/^\d+$/.test(clean)) return;
      const lower = clean.toLowerCase();
      if (GLOSSARY_STOP.has(lower)) return;
      if (!byAlias.has(lower)) {
        const escaped = clean.replace(/[.*+?^\x24{}()|[\]\\]/g, "\\$&");
        byAlias.set(lower, {
          key: g.term,
          alias: clean,
          tip: g.term + " — " + g.short + (g.detail ? " " + g.detail : ""),
          re: new RegExp("(?<![A-Za-z0-9_])(" + escaped + ")(?![A-Za-z0-9_])", "i"),
        });
      }
    };
    for (const g of N.contextualGlossary || []) {
      if (!g || !g.term || !g.short) continue;
      const stripped = g.term.replace(/\([^)]*\)/g, " ").replace(/\s+/g, " ").trim();
      addAlias(g.term, g);
      addAlias(stripped, g);
      for (const part of stripped.split(/\s*(?:&|\/|\+|,|—|–)\s*/)) {
        const p = part.replace(/^\d+\s+/, "").trim();
        addAlias(p, g);
        const words = p.split(/\s+/);
        if (words.length >= 2) {
          addAlias(words.slice(0, 2).join(" "), g);
          for (const w of words) {
            // Distinctive technical identifiers: CamelCase, hyphenated, ALLCAPS>=3, or digit-tagged
            const isDistinct = /[A-Z][a-z]+[A-Z]/.test(w) || /^[A-Z0-9]{3,}$/.test(w) || /-/.test(w) || /\d/.test(w) || w.length >= 8;
            if (isDistinct) addAlias(w, g);
          }
        }
      }
    }
    return [...byAlias.values()].sort((a, b) => b.alias.length - a.alias.length).slice(0, 48);
  })();

  function mdInlineWithGlossary(s) {
    const html = mdInline(s);
    if (!GLOSSARY_MATCHERS.length) return html;
    const seen = new Set();
    const parts = html.split(/(<code[^>]*>.*?<\/code>|<[^>]+>)/g);
    for (let i = 0; i < parts.length; i += 1) {
      const seg = parts[i];
      if (!seg || seg.startsWith("<")) continue;
      let cur = seg;
      for (const gm of GLOSSARY_MATCHERS) {
        if (seen.has(gm.key)) continue;
        if (gm.re.test(cur)) {
          seen.add(gm.key);
          // Only replace in text segments outside any already-injected span tags
          const sub = cur.split(/(<span[^>]*>.*?<\/span>)/g);
          let replaced = false;
          for (let j = 0; j < sub.length; j += 1) {
            if (!sub[j] || sub[j].startsWith("<span") || replaced) continue;
            if (gm.re.test(sub[j])) {
              sub[j] = sub[j].replace(gm.re, '<span class="glossary-inline" data-tip="' + esc(gm.tip) + '">$1</span>');
              replaced = true;
            }
          }
          cur = sub.join("");
        }
      }
      parts[i] = cur;
    }
    return parts.join("");
  }

  function fmtNum(n) {
    if (n == null || !Number.isFinite(Number(n))) return "—";
    return Number(n).toLocaleString("en-US");
  }

  function fmtNs(ns) {
    if (ns == null || !Number.isFinite(Number(ns))) return "—";
    const v = Number(ns);
    if (v >= 1e9) return (v / 1e9).toFixed(2) + " s";
    if (v >= 1e6) return (v / 1e6).toFixed(2) + " ms";
    if (v >= 1e3) return (v / 1e3).toFixed(2) + " µs";
    return v.toFixed(1) + " ns";
  }

  function fmtBytes(b) {
    if (b == null || !Number.isFinite(Number(b))) return "—";
    const v = Number(b);
    if (Math.abs(v) >= 1024 * 1024) return (v / (1024 * 1024)).toFixed(2) + " MiB";
    if (Math.abs(v) >= 1024) return (v / 1024).toFixed(1) + " KiB";
    return v + " B";
  }

  function trunc(s, max) {
    const str = String(s ?? "");
    return str.length <= max ? str : str.slice(0, Math.max(1, max - 1)) + "…";
  }

  function truncMiddle(s, max) {
    const str = String(s ?? "");
    if (str.length <= max) return str;
    const tail = Math.min(7, Math.floor(max * 0.35));
    const head = Math.max(4, max - tail - 1);
    return str.slice(0, head) + "…" + str.slice(-tail);
  }

  function compactBenchLabel(name, suite, max = 25) {
    const raw = String(name || "");
    const pref = String(suite || "").replace(/-/g, "_") + "/";
    const stripped = raw.startsWith(pref) ? raw.slice(pref.length) : raw;
    return truncMiddle(stripped, max);
  }

  function compactSourceLabel(src) {
    const s = String(src || "baseline");
    if (s.startsWith("committed-snapshot:")) return "snap " + s.slice("committed-snapshot:".length, "committed-snapshot:".length + 10);
    if (s.startsWith("evm2-receipt:")) return "evm2 " + s.slice(-10);
    if (s === "baseline-reference" || s === "baseline-only") return "baseline ref";
    if (s === "fresh-measured") return "fresh run";
    return trunc(s, 18);
  }

  function buildShortPathMap(paths) {
    const baseCount = new Map();
    for (const p of paths) {
      const base = String(p).split("/").pop();
      baseCount.set(base, (baseCount.get(base) || 0) + 1);
    }
    const out = new Map();
    for (const p of paths) {
      const parts = String(p).split("/");
      const base = parts[parts.length - 1];
      if ((baseCount.get(base) || 0) > 1 && parts.length >= 2) {
        out.set(p, parts[parts.length - 2] + "/" + base);
      } else {
        out.set(p, base);
      }
    }
    return out;
  }

  function toast(msg) {
    const el = $("#toast");
    if (!el) return;
    el.textContent = msg;
    el.classList.remove("hidden");
    clearTimeout(toast._t);
    toast._t = setTimeout(() => el.classList.add("hidden"), 2400);
  }

  function loadLocalState() {
    try {
      return JSON.parse(localStorage.getItem(STORE_KEY) || "{}");
    } catch {
      return {};
    }
  }

  function saveLocalState(patch) {
    try {
      const next = { ...loadLocalState(), ...patch };
      localStorage.setItem(STORE_KEY, JSON.stringify(next));
      return next;
    } catch {
      return {};
    }
  }

  const persisted = loadLocalState();
  const state = {
    audience: persisted.audience || "first-time",
    selectedLayerId: (T.blastRadius.summary.touchedLayers || [])[0] || (C.onboarding.architectureLayers || [])[0]?.id || null,
    fileCategoryFilter: "all",
    fileSortKey: "changedLines",
    fileSortDir: -1,
    findingSev: "all",
    findingLens: "all",
    tourIdx: 0,
    reviewedSteps: new Set(persisted.reviewedSteps || []),
    reviewedFiles: new Set(persisted.reviewedFiles || []),
    checkedItems: new Set(persisted.checkedItems || []),
    activeDiffFile: (T.files || [])[0]?.path || null,
    activeCommitSha: null,
    activeBenchSuite: null,
    activeRiskAxisId: [...(T.risk.axes || [])].sort((a, b) => b.score * b.weight - a.score * a.weight)[0]?.id || null,
    diffMode: "unified",
    diffGroupMode: "subsystem",
    diffFilter: "",
    activeBlastNode: null,
  };

  function getActiveCommitFileSet() {
    if (!state.activeCommitSha) return null;
    const c = (T.vcs.commits || []).find((x) => x.shortSha === state.activeCommitSha);
    return c && Array.isArray(c.files) && c.files.length > 0 ? new Set(c.files) : null;
  }

  const fileMap = new Map((T.files || []).map((f) => [f.path, f]));
  const findingsByFile = new Map();
  for (const fn of N.findings || []) {
    const list = findingsByFile.get(fn.file) || [];
    list.push(fn);
    findingsByFile.set(fn.file, list);
  }

  /* -----------------------------------------------------------------------
     SYNTAX HIGHLIGHTING (Zig, TS/JS, C, Rust, Lean, JSON, Markdown)
     ----------------------------------------------------------------------- */
  const KW_RE = /\b(const|var|pub|fn|return|if|else|switch|while|for|try|catch|orelse|defer|errdefer|struct|enum|union|error|comptime|inline|export|extern|test|async|await|import|from|default|function|class|let|true|false|null|undefined|void|theorem|lemma|def|where|match|mut|impl|use|mod|struct|static|int|uint64_t|size_t)\b/g;
  const TYPE_RE = /\b(u8|u16|u32|u64|u128|u256|i32|i64|usize|isize|bool|anyerror|void|f64|f32|std|Allocator|ArrayList|HashMap|String|Number|Boolean)\b/g;

  function highlightLine(raw, lang) {
    if (!raw) return "";
    // Split trailing comment cleanly
    let code = raw;
    let comment = "";
    if (["zig", "javascript", "typescript", "c", "rust", "go"].includes(lang)) {
      const idx = raw.indexOf("//");
      if (idx !== -1 && !raw.slice(0, idx).includes("://")) {
        code = raw.slice(0, idx);
        comment = raw.slice(idx);
      }
    } else if (lang === "lean") {
      const idx = raw.indexOf("--");
      if (idx !== -1) {
        code = raw.slice(0, idx);
        comment = raw.slice(idx);
      }
    }

    // Tokenize string literals first to avoid highlighting inside quotes
    const parts = [];
    const strRe = /"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/g;
    let last = 0;
    let m;
    while ((m = strRe.exec(code)) !== null) {
      if (m.index > last) parts.push({ t: "code", v: code.slice(last, m.index) });
      parts.push({ t: "str", v: m[0] });
      last = m.index + m[0].length;
    }
    if (last < code.length) parts.push({ t: "code", v: code.slice(last) });

    let out = parts
      .map((p) => {
        if (p.t === "str") return '<span class="tok-str">' + esc(p.v) + "</span>";
        return esc(p.v)
          .replace(KW_RE, '<span class="tok-kw">$1</span>')
          .replace(TYPE_RE, '<span class="tok-type">$1</span>')
          .replace(/\b(0x[0-9a-fA-F_]+|\d+(?:\.\d+)?)\b/g, '<span class="tok-num">$1</span>');
      })
      .join("");
    if (comment) out += '<span class="tok-cmt">' + esc(comment) + "</span>";
    return out;
  }

  /* -----------------------------------------------------------------------
     HERO, KPI STRIP, GOVERNANCE STRIP & COMMIT STACK
     ----------------------------------------------------------------------- */
  function renderHero() {
    const v = T.risk.verdict;
    const toneClass = "verdict-" + (v.tone || "orange");
    const repoUrl = C.repo.githubUrl || "";
    const headLink = repoUrl
      ? '<a href="' + esc(repoUrl + "/commit/" + T.vcs.head.commitId) + '" target="_blank" rel="noopener"><code>' + esc(T.vcs.head.shortSha) + "</code></a>"
      : "<code>" + esc(T.vcs.head.shortSha) + "</code>";
    const baseLink = repoUrl
      ? '<a href="' + esc(repoUrl + "/commit/" + T.vcs.base.commitId) + '" target="_blank" rel="noopener"><code>' + esc(T.vcs.base.shortSha) + "</code></a>"
      : "<code>" + esc(T.vcs.base.shortSha) + "</code>";

    $("#hero-eyebrow").innerHTML =
      '<span class="verdict-badge ' + toneClass + '">' + esc(v.label) + "</span>" +
      '<span class="pill pill-muted">' + esc(T.trust.label) + "</span>" +
      '<span class="pill pill-purple">' + esc(N.engine.mode === "deterministic" ? "Static + Telemetry Engine" : "LLM: " + N.engine.model) + "</span>" +
      '<span>' + baseLink + " &rarr; " + headLink + " &middot; " + esc(T.vcs.commitCount) + " commit(s) &middot; by <strong>" + esc(T.vcs.head.author) + "</strong></span>" +
      '<button type="button" class="info-btn" data-drawer="provenance" aria-label="Changeset provenance">i</button>';

    $("#hero-title").textContent = N.executive.headline;
    $("#hero-subtitle").innerHTML =
      mdInline(N.executive.tldr) +
      '<span class="hero-disclosure">' + esc(N.executive.disclosure) + "</span>";

    const relLinks = Array.isArray(DATA.relatedLinks) ? DATA.relatedLinks : [];
    $("#hero-cta-row").innerHTML =
      '<a href="#tour" class="hero-btn hero-btn-primary">Start Guided Tour (' + (N.tourSteps || []).length + ' Steps &middot; ~' + T.risk.reviewMinutes + ' min) &darr;</a>' +
      '<a href="#onboarding" class="hero-btn hero-btn-ghost">First-Time Architecture Map</a>' +
      '<a href="#findings" class="hero-btn hero-btn-ghost">Jump to Findings (' + (N.findings || []).length + ")</a>" +
      (C.repo.benchmarksUrl ? '<a href="' + esc(C.repo.benchmarksUrl) + '" target="_blank" rel="noopener" class="hero-btn hero-btn-ghost">benchmarks.smithers.sh &#8599;</a>' : "") +
      relLinks.map((rl) => '<a href="' + esc(rl.url) + '" class="hero-btn hero-btn-ghost">' + esc(rl.label) + " &rarr;</a>").join("");

    // 6 Headline KPI Cards
    const riskColor = T.risk.composite >= 75 ? "#f43f5e" : T.risk.composite >= 50 ? "#f97316" : T.risk.composite >= 25 ? "#facc15" : "#10b981";
    const circ = 2 * Math.PI * 13;
    const riskDash = ((T.risk.composite / 100) * circ).toFixed(1);
    const riskRing =
      '<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">' +
      '<circle cx="16" cy="16" r="13" fill="none" stroke="rgba(148,163,184,0.18)" stroke-width="3.5"/>' +
      '<circle cx="16" cy="16" r="13" fill="none" stroke="' + riskColor + '" stroke-width="3.5" stroke-linecap="round" stroke-dasharray="' + riskDash + " " + circ.toFixed(1) + '" transform="rotate(-90 16 16)"/>' +
      "</svg>";

    const findings = N.findings || [];
    const blockers = findings.filter((f) => f.severity === "blocker").length;
    const highs = findings.filter((f) => f.severity === "high").length;
    const wins = findings.filter((f) => f.severity === "praise").length;
    const smtMod = (T.formal?.smtPinsTouched || []).filter((p) => p.status === "function-modified").length;
    const affBench = T.benchmarks?.affectedSuites?.length || 0;
    const totBench = T.benchmarks?.totalSuites || 0;
    const regCount = (T.benchmarks?.regressions || []).filter((r) => r.affected).length;

    const kpis = [
      {
        href: "#blast-radius",
        label: "Composite Risk",
        tag: T.risk.band.toUpperCase(),
        tagCls: T.risk.band === "critical" ? "tag-danger" : T.risk.band === "elevated" ? "tag-orange" : T.risk.band === "moderate" ? "tag-amber" : "tag-emerald",
        val: riskRing + "<span>" + T.risk.composite + '<span style="font-size:13px;color:var(--text-muted)">/100</span></span>',
        sub: "Top driver: <strong>" + esc([...T.risk.axes].sort((a, b) => b.score - a.score)[0]?.label || "Scope") + "</strong>",
      },
      {
        href: "#diffs",
        label: "Diff Footprint",
        tag: T.diffStats.filesChanged + " files",
        tagCls: "tag-sky",
        val: '<span class="add-num">+' + fmtNum(T.diffStats.additions) + '</span> <span class="del-num" style="font-size:15px">-' + fmtNum(T.diffStats.deletions) + "</span>",
        sub: "<strong>" + (T.diffStats.categories.prod + T.diffStats.categories.abi) + "</strong> prod/ABI &middot; <strong>" + T.diffStats.categories.test + "</strong> test &middot; <strong>" + T.diffStats.categories.bench + "</strong> bench",
      },
      {
        href: "#blast-radius",
        label: "Blast Radius",
        tag: T.blastRadius.summary.subsystems.length + " subsys",
        tagCls: "tag-orange",
        val: fmtNum(T.blastRadius.summary.directCallersCount) + ' <span style="font-size:12.5px;color:var(--text-muted)">callers</span>',
        sub: "<strong>" + fmtNum(T.blastRadius.summary.transitiveDependentsCount) + "</strong> transitive &middot; <strong>" + T.blastRadius.summary.publicSurfaces.length + "</strong> surfaces",
      },
      {
        href: "#performance",
        label: "Benchmarks",
        tag: regCount > 0 ? regCount + " reg" : "0 reg",
        tagCls: regCount > 0 ? "tag-danger" : affBench > 0 ? "tag-amber" : "tag-emerald",
        val: affBench + '<span style="font-size:13px;color:var(--text-muted)">/' + totBench + " suites</span>",
        sub: "<strong>" + (totBench - affBench) + '</strong> cached &middot; <span style="white-space:nowrap">' + esc(compactSourceLabel(T.benchmarks.observationSource)) + "</span>",
      },
      {
        href: "#code-health",
        label: "Health & Formal",
        tag: smtMod > 0 ? smtMod + " SMT pin!" : "Pins OK",
        tagCls: smtMod > 0 ? "tag-orange" : "tag-purple",
        val: T.uphill.available ? T.uphill.overallScore + '<span style="font-size:13px;color:var(--text-muted)">/100</span>' : "Ready",
        sub: (T.formal?.lean ? "<strong>" + T.formal.lean.theoremCount + "</strong> Lean (" + (T.formal.lean.zeroSorry ? "0 sorry" : T.formal.lean.sorryCount + " sorry") + ")" : "Static checks"),
      },
      {
        href: "#findings",
        label: "Findings & Effort",
        tag: "~" + T.risk.reviewMinutes + " min",
        tagCls: blockers > 0 ? "tag-danger" : highs > 0 ? "tag-orange" : "tag-emerald",
        val: blockers + ' <span style="font-size:12px;color:var(--danger)">blk</span> ' + highs + ' <span style="font-size:12px;color:var(--accent)">hi</span>',
        sub: "<strong>" + wins + "</strong> engineering win(s) &middot; " + findings.length + " total notes",
      },
    ];

    $("#kpi-grid").innerHTML = kpis
      .map(
        (k) =>
          '<a href="' + k.href + '" class="kpi-card">' +
          '<div class="kpi-top"><span class="kpi-label">' + esc(k.label) + '</span><span class="kpi-tag ' + k.tagCls + '">' + esc(k.tag) + "</span></div>" +
          '<div class="kpi-value">' + k.val + "</div>" +
          '<div class="kpi-sub">' + k.sub + "</div>" +
          "</a>",
      )
      .join("");

    // Governance & Trust Strip
    const protHits = T.governance.protectedHits || [];
    const pinDiffs = T.governance.nativePinDiffs || [];
    const stripItems = [
      {
        dot: protHits.length > 0 ? "dot-orange" : "dot-emerald",
        text:
          protHits.length > 0
            ? "<strong>Protected Paths (" + protHits.length + "):</strong> " + protHits.slice(0, 4).map((h) => "<code>" + esc(h.file) + "</code>").join(", ") + (protHits.length > 4 ? " +" + (protHits.length - 4) + " more" : "") + (T.governance.personOnlyMerge ? " &mdash; person-only approval required." : " &mdash; independent review required.")
            : "<strong>Protected Paths:</strong> None modified. Repository merge policy still applies.",
      },
      {
        dot: pinDiffs.length > 0 ? "dot-purple" : "dot-sky",
        text:
          pinDiffs.length > 0
            ? "<strong>Native Upstream Pins Updated:</strong> " + pinDiffs.map((p) => "<code>" + esc(p.dependency) + "</code> " + esc((p.before || "none").slice(0, 8)) + "&rarr;" + esc((p.after || "none").slice(0, 8))).join("; ")
            : "<strong>Native Upstream Pins:</strong> Unchanged (upstream dependency pins locked).",
      },
      {
        dot: T.governance.ciSummary.cacheHitRatePct >= 60 ? "dot-emerald" : "dot-amber",
        text: "<strong>Smithers CI Cache:</strong> " + T.governance.ciSummary.cacheHitRatePct + "% warm hit rate (" + T.governance.ciSummary.cached + " cached, " + T.governance.ciSummary.invalidated + " invalidated across " + T.governance.ciSummary.total + " targets).",
      },
      {
        dot: T.trust.gateAuthoritative ? "dot-emerald" : "dot-sky",
        text: "<strong>Trust Boundary:</strong> " + esc(T.trust.summary),
      },
    ];
    $("#governance-strip").innerHTML = stripItems
      .map((it) => '<div class="fairness-item"><span class="fairness-dot ' + it.dot + '"></span><div>' + it.text + "</div></div>")
      .join("");

    // Commit stack pills (interactive stacked-commit filter when >1 commit)
    const commits = T.vcs.commits || [];
    if (commits.length > 0) {
      const multi = commits.length > 1;
      $("#commit-stack-strip").innerHTML =
        '<div style="display:flex;flex-wrap:wrap;gap:6px;align-items:center;font-size:12px;color:var(--text-dim);">' +
        '<span class="mono" style="text-transform:uppercase;font-size:10.5px;">Changeset Stack' + (multi ? " (click to filter):" : ":") + "</span>" +
        (multi
          ? '<button type="button" class="commit-chip-btn ' + (!state.activeCommitSha ? "active" : "") + '" data-commit-filter="all">All ' + commits.length + " commits</button>"
          : "") +
        commits
          .slice(0, 10)
          .map((c) => {
            const cAdd = Number(c.additions || 0);
            const cDel = Number(c.deletions || 0);
            const cTot = cAdd + cDel;
            const addPct = cTot > 0 ? Math.round((cAdd / cTot) * 100) : 50;
            const spark =
              cTot > 0
                ? '<span class="commit-spark" aria-hidden="true"><span style="width:' + addPct + '%;background:var(--emerald)"></span><span style="width:' + (100 - addPct) + '%;background:var(--danger)"></span></span>'
                : "";
            const statTxt = cTot > 0 ? " · +" + fmtNum(cAdd) + "/-" + fmtNum(cDel) : "";
            const tip = c.shortSha + (c.changeId ? " (" + c.changeId + ")" : "") + " · " + c.author + " · " + c.timestamp + (c.filesCount ? " · " + c.filesCount + " file(s)" : "") + statTxt + " — " + c.summary;
            if (multi) {
              return (
                '<button type="button" class="commit-chip-btn ' + (state.activeCommitSha === c.shortSha ? "active" : "") + '" data-commit-filter="' + esc(c.shortSha) + '" data-tip="' + esc(tip) + '">' +
                esc(c.shortSha) + " &middot; " + esc((c.summary || "").slice(0, 34)) + ((c.summary || "").length > 34 ? "…" : "") +
                (c.filesCount ? ' <span style="color:var(--text-dim)">(' + c.filesCount + "f)</span>" : "") +
                spark +
                "</button>"
              );
            }
            return (
              '<span class="pill pill-muted" data-tip="' + esc(tip) + '">' +
              esc(c.shortSha) + " &middot; " + esc((c.summary || "").slice(0, 52)) + ((c.summary || "").length > 52 ? "…" : "") +
              spark +
              "</span>"
            );
          })
          .join("") +
        (commits.length > 10 ? '<span class="pill pill-muted">+' + (commits.length - 10) + " more commits</span>" : "") +
        "</div>";

      if (multi) {
        $$("[data-commit-filter]", $("#commit-stack-strip")).forEach((btn) => {
          btn.addEventListener("click", () => {
            const val = btn.getAttribute("data-commit-filter");
            state.activeCommitSha = val === "all" || state.activeCommitSha === val ? null : val;
            renderHero();
            renderFileMatrix();
            renderDiffExplorer();
            toast(state.activeCommitSha ? "Filtered files & diffs to commit " + state.activeCommitSha : "Showing all " + commits.length + " commits");
          });
        });
      }
    }
  }

  /* -----------------------------------------------------------------------
     CHAPTER 01: FIRST-TIME READER STORY, ARCHITECTURE MAP & GLOSSARY
     ----------------------------------------------------------------------- */
  function renderOnboarding() {
    const paras = String(N.executive.firstTimeReaderStory || "").split(/\n\n+/).filter(Boolean);
    const ftHtml =
      '<div class="first-time-callout">' +
      "<h4>First-Time Reader Briefing &mdash; Plain English <span style=\"font-weight:400;opacity:0.7;text-transform:none;letter-spacing:0;\">(hover dotted domain terms for instant definitions)</span></h4>" +
      paras.map((p) => "<p>" + mdInlineWithGlossary(p) + "</p>").join("") +
      "</div>";
    const maintHtml =
      '<div class="panel maintainer-highlight" style="padding:15px 18px;border-left:3px solid ' + (state.audience === "maintainer" ? "var(--accent)" : "var(--sky)") + ';">' +
      '<div style="font-family:var(--font-mono);font-size:11px;text-transform:uppercase;letter-spacing:0.06em;color:' + (state.audience === "maintainer" ? "#fdba74" : "var(--sky)") + ';margin-bottom:5px;">Maintainer Rapid Brief</div>' +
      '<div style="font-size:13.5px;color:#dbe4f0;">' + mdInlineWithGlossary(N.executive.maintainerBrief) + "</div>" +
      "</div>";

    if (state.audience === "maintainer") {
      $("#story-container").innerHTML =
        maintHtml +
        '<details class="mode-fold"><summary><span>First-Time Reader Briefing &mdash; Plain English Primer</span><span class="pill pill-muted">Click to expand</span></summary><div class="mode-fold-body" style="padding-top:14px;">' +
        paras.map((p) => '<p style="margin:0 0 10px;color:#cbd5e1;font-size:14px;line-height:1.65;">' + mdInlineWithGlossary(p) + "</p>").join("") +
        "</div></details>";
    } else {
      $("#story-container").innerHTML = ftHtml + maintHtml;
    }

    renderReadingPath();

    const cards = N.executive.beforeAfterCards || {};
    const three = [
      { key: "before", accent: "#94a3b8", data: cards.before },
      { key: "after", accent: "#10b981", data: cards.after },
      { key: "tradeoffs", accent: "#f97316", data: cards.tradeoffs },
    ];
    $("#before-after-grid").innerHTML = three
      .map(
        (c) =>
          '<div class="story-card">' +
          '<div class="story-card-kicker" style="color:' + c.accent + '">' + esc(c.data?.title || c.key) + "</div>" +
          "<ul>" + (c.data?.bullets || []).map((b) => "<li>" + mdInlineWithGlossary(b) + "</li>").join("") + "</ul>" +
          "</div>",
      )
      .join("");

    renderPipelineFlowSvg();
    renderArchitectureMap();
    renderGlossary();
  }

  function renderReadingPath() {
    const host = $("#reading-path-host");
    const steps = N.tourSteps || [];
    if (!host || steps.length === 0) return;
    const totalMin = steps.reduce((s, x) => s + (x.estimatedMinutes || 3), 0);
    const doneCount = steps.filter((s) => state.reviewedSteps.has(s.id)).length;
    const gridCls = steps.length <= 3 || steps.length === 5 || steps.length === 6 ? "reading-path-strip cols-3" : "reading-path-strip";
    const cardsHtml =
      '<div class="' + gridCls + '">' +
      steps
        .slice(0, 8)
        .map((st, idx) => {
          const done = state.reviewedSteps.has(st.id);
          return (
            '<button type="button" class="reading-hop ' + (done ? "done" : "") + '" data-hop-idx="' + idx + '">' +
            '<div class="reading-hop-top"><span>' + (done ? "✓ DONE" : "HOP 0" + (idx + 1)) + "</span><span>~" + (st.estimatedMinutes || 3) + "m &middot; " + (st.files || []).length + "f</span></div>" +
            '<div class="reading-hop-title">' + esc(st.title) + "</div>" +
            '<div class="reading-hop-sub">' + esc(trunc(st.firstTimeExplanation || st.technicalWalkthrough || "", 92)) + "</div>" +
            "</button>"
          );
        })
        .join("") +
      "</div>";

    if (state.audience === "maintainer") {
      host.innerHTML =
        '<details class="mode-fold"><summary><span>Recommended Reading Path (' + steps.length + " hops &middot; ~" + totalMin + " min &middot; " + doneCount + "/" + steps.length + ' done)</span><span class="pill pill-muted">Expand path</span></summary><div class="mode-fold-body" style="padding-top:12px;">' +
        cardsHtml + "</div></details>";
    } else {
      host.innerHTML =
        '<div class="panel" style="padding:16px 18px;"><div class="panel-head" style="margin-bottom:10px;"><div><h3>Recommended Reading Path for First-Time Reviewers</h3><p class="panel-sub">Click any hop to jump directly into that step of the comprehension-ordered Guided Walkthrough Tour</p></div><div class="panel-badge-group"><span class="pill pill-orange">~' + totalMin + ' min total</span><span class="pill ' + (doneCount === steps.length ? "pill-emerald" : "pill-muted") + '">' + doneCount + "/" + steps.length + " complete</span></div></div>" +
        cardsHtml + "</div>";
    }

    $$("[data-hop-idx]", host).forEach((btn) => {
      btn.addEventListener("click", () => {
        state.tourIdx = Number(btn.getAttribute("data-hop-idx")) || 0;
        renderTourSection();
        $("#tour")?.scrollIntoView({ behavior: "smooth" });
      });
    });
  }

  function renderPipelineFlowSvg() {
    const flow = N.executionFlow;
    const panel = $("#pipeline-flow-panel");
    const wrap = $("#pipeline-flow-svg");
    if (!flow || !flow.nodes || flow.nodes.length === 0) {
      panel?.classList.add("hidden");
      return;
    }
    $("#pipeline-flow-title").textContent = flow.title || "Execution & Data-Flow Impact Path";
    $("#pipeline-flow-sub").textContent = flow.subtitle || "End-to-end runtime pipeline showing exactly which stages changed";

    const nodes = flow.nodes.slice(0, 7);
    const modCount = nodes.filter((n) => n.status === "modified" || n.status === "added").length;
    $("#pipeline-flow-badges").innerHTML =
      '<span class="pill pill-orange">' + modCount + " changed stage(s)</span>" +
      '<span class="pill pill-muted">' + nodes.length + " stages</span>";

    const W = 1080, padX = 16, gap = 20, boxH = 84, padY = 16;
    const boxW = Math.floor((W - padX * 2 - (nodes.length - 1) * gap) / nodes.length);
    const H = padY * 2 + boxH + 12;

    const wrapTwo = (text, maxC) => {
      const clean = String(text || "").trim();
      if (clean.length <= maxC) return [clean, ""];
      const words = clean.split(/\s+/);
      let l1 = "";
      let idx = 0;
      while (idx < words.length) {
        const next = l1 ? l1 + " " + words[idx] : words[idx];
        if (next.length <= maxC || !l1) {
          l1 = next;
          idx += 1;
        } else {
          break;
        }
      }
      const l2 = words.slice(idx).join(" ");
      return [trunc(l1, maxC), l2 ? trunc(l2, maxC) : ""];
    };

    let arrowsSvg = "";
    let boxesSvg = "";
    nodes.forEach((n, i) => {
      const x = padX + i * (boxW + gap);
      const y = padY;
      const isMod = n.status === "modified";
      const isAdd = n.status === "added";
      const isImp = n.status === "impacted";
      const stroke = isAdd ? "#10b981" : isMod ? "#f97316" : isImp ? "#38bdf8" : "rgba(148,163,184,0.28)";
      const fill = isAdd ? "rgba(16,185,129,0.14)" : isMod ? "rgba(249,115,22,0.15)" : isImp ? "rgba(56,189,248,0.10)" : "#121926";
      const tagCol = isAdd ? "#6ee7b7" : isMod ? "#fdba74" : isImp ? "#7dd3fc" : "#64748b";
      const tagTxt = isAdd ? "NEW" : isMod ? "CHANGED" : isImp ? "IMPACTED" : "STEADY";
      const maxChars = Math.max(12, Math.floor((boxW - 18) / 6.1));
      const [line1, line2] = wrapTwo(n.label, maxChars);
      const tip = n.label + " (" + tagTxt + "): " + (n.sublabel || "");

      boxesSvg +=
        '<g data-tip="' + esc(tip) + '">' +
        '<rect x="' + x + '" y="' + y + '" width="' + boxW + '" height="' + boxH + '" rx="9" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + (isMod || isAdd ? "1.8" : "1.1") + '"/>' +
        '<text x="' + (x + 9) + '" y="' + (y + 17) + '" fill="' + tagCol + '" font-size="9" font-weight="700" font-family="JetBrains Mono, monospace">' + tagTxt + "</text>" +
        '<text x="' + (x + 9) + '" y="' + (y + 34) + '" fill="#f8fafc" font-size="11" font-weight="600">' + esc(line1) + "</text>" +
        (line2 ? '<text x="' + (x + 9) + '" y="' + (y + 48) + '" fill="#f8fafc" font-size="11" font-weight="600">' + esc(line2) + "</text>" : "") +
        '<text x="' + (x + 9) + '" y="' + (y + (line2 ? 68 : 58)) + '" fill="#94a3b8" font-size="9.5">' + esc(trunc(n.sublabel || "", maxChars + 2)) + "</text>" +
        "</g>";

      if (i < nodes.length - 1) {
        const ax1 = x + boxW + 2;
        const ax2 = x + boxW + gap - 4;
        const ay = y + boxH / 2;
        const activeEdge = isMod || isAdd || nodes[i + 1].status === "modified" || nodes[i + 1].status === "added";
        const ecol = activeEdge ? "#f97316" : "rgba(148,163,184,0.35)";
        arrowsSvg +=
          '<line x1="' + ax1 + '" y1="' + ay + '" x2="' + (ax2 - 4) + '" y2="' + ay + '" stroke="' + ecol + '" stroke-width="' + (activeEdge ? "2" : "1.2") + '"/>' +
          '<polygon points="' + ax2 + "," + ay + " " + (ax2 - 6) + "," + (ay - 4) + " " + (ax2 - 6) + "," + (ay + 4) + '" fill="' + ecol + '"/>';
      }
    });

    wrap.innerHTML =
      '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Execution and data-flow impact pipeline">' +
      arrowsSvg + boxesSvg + "</svg>";
  }

  function renderArchitectureMap() {
    const layers = C.onboarding.architectureLayers || [];
    const touchedSet = new Set(T.blastRadius.summary.touchedLayers || []);
    const impactedSet = new Set(T.blastRadius.summary.impactedLayers || []);

    $("#arch-map-badges").innerHTML =
      '<span class="pill pill-orange">' + touchedSet.size + " touched layer(s)</span>" +
      '<span class="pill pill-sky">' + impactedSet.size + " downstream impacted</span>";

    const byRank = new Map();
    for (const l of layers) {
      const r = l.rank ?? 0;
      const arr = byRank.get(r) || [];
      arr.push(l);
      byRank.set(r, arr);
    }
    const ranks = [...byRank.keys()].sort((a, b) => a - b);
    const W = 1080;
    const rowH = 92;
    const padX = 54;
    const padY = 18;
    const H = padY * 2 + ranks.length * rowH;

    const coords = new Map();
    const boxWPad = 20;
    ranks.forEach((rank, rIdx) => {
      const row = byRank.get(rank);
      const y = padY + rIdx * rowH;
      const avail = W - padX * 2 - (row.length - 1) * boxWPad;
      const bw = row.length === 1 ? Math.min(680, avail) : Math.min(475, avail / row.length);
      const totalRowW = row.length * bw + (row.length - 1) * boxWPad;
      const startX = (W - totalRowW) / 2;
      row.forEach((layer, cIdx) => {
        coords.set(layer.id, {
          x: startX + cIdx * (bw + boxWPad),
          y,
          w: bw,
          h: 66,
          rankIdx: rIdx,
          layer,
        });
      });
    });

    // Route adjacent-rank connections directly; route skip-rank connections along the same side as destination without crossing cards
    let leftGutterIdx = 0;
    let rightGutterIdx = 0;
    let edgesSvg = "";
    for (const l of layers) {
      const from = coords.get(l.id);
      if (!from) continue;
      for (const tid of l.connectsTo || []) {
        const to = coords.get(tid);
        if (!to) continue;
        const active = touchedSet.has(l.id) || touchedSet.has(tid);
        const rankDelta = to.rankIdx - from.rankIdx;
        let d;
        if (rankDelta === 1) {
          const x1 = from.x + from.w / 2;
          const y1 = from.y + from.h;
          const x2 = to.x + to.w / 2;
          const y2 = to.y;
          const midY = (y1 + y2) / 2;
          d = "M" + x1.toFixed(1) + "," + y1.toFixed(1) + " C" + x1.toFixed(1) + "," + midY.toFixed(1) + " " + x2.toFixed(1) + "," + midY.toFixed(1) + " " + x2.toFixed(1) + "," + y2.toFixed(1);
        } else {
          const toCenter = to.x + to.w / 2;
          const fromCenter = from.x + from.w / 2;
          const sideRight = Math.abs(toCenter - W / 2) > 20 ? toCenter > W / 2 : fromCenter >= W / 2;
          const gx = sideRight ? W - 16 - (rightGutterIdx++) * 9 : 16 + (leftGutterIdx++) * 9;
          const sx = sideRight ? from.x + from.w : from.x;
          const sy = from.y + from.h / 2;
          const ex = sideRight ? to.x + to.w : to.x;
          const ey = to.y + to.h / 2;
          // If source box does not extend to the chosen side, exit cleanly via the inter-rank horizontal channel first
          const needsChannel = sideRight ? from.x + from.w < W * 0.55 : from.x > W * 0.45;
          if (needsChannel) {
            const cy = from.y + from.h + 11;
            d = "M" + (from.x + from.w / 2).toFixed(1) + "," + (from.y + from.h).toFixed(1) + " L" + (from.x + from.w / 2).toFixed(1) + "," + cy.toFixed(1) + " L" + gx.toFixed(1) + "," + cy.toFixed(1) + " L" + gx.toFixed(1) + "," + ey.toFixed(1) + " L" + ex.toFixed(1) + "," + ey.toFixed(1);
          } else {
            d = "M" + sx.toFixed(1) + "," + sy.toFixed(1) + " L" + gx.toFixed(1) + "," + sy.toFixed(1) + " L" + gx.toFixed(1) + "," + ey.toFixed(1) + " L" + ex.toFixed(1) + "," + ey.toFixed(1);
          }
        }
        edgesSvg +=
          '<path d="' + d + '" fill="none" stroke="' + (active ? "#f97316" : "rgba(148,163,184,0.22)") +
          '" stroke-opacity="' + (active ? (rankDelta === 1 ? "0.78" : "0.45") : "0.28") +
          '" stroke-width="' + (active ? "1.8" : "1.1") + '" stroke-dasharray="' + (rankDelta > 1 || !active ? "4,3" : "") + '"/>';
      }
    }

    let nodesSvg = "";
    for (const [id, box] of coords.entries()) {
      const isTouched = touchedSet.has(id);
      const isImpacted = impactedSet.has(id);
      const isSel = state.selectedLayerId === id;
      const filesInLayer = (T.files || []).filter((f) => f.layerId === id);
      const stroke = isTouched ? "#f97316" : isImpacted ? "#38bdf8" : "rgba(148,163,184,0.25)";
      const fill = isTouched ? "rgba(249,115,22,0.14)" : isImpacted ? "rgba(56,189,248,0.10)" : "#121926";
      const badgeTxt = isTouched ? filesInLayer.length + " changed" : isImpacted ? "1-hop impact" : "unchanged";
      const badgeCol = isTouched ? "#fdba74" : isImpacted ? "#7dd3fc" : "#64748b";
      const maxTitleChars = Math.floor((box.w - 115) / 7.2);
      const maxSubChars = Math.floor((box.w - 30) / 6.1);
      const tip = box.layer.title + " — " + box.layer.summary + " (" + badgeTxt + ")";

      nodesSvg +=
        '<g class="arch-layer-node" data-layer="' + esc(id) + '" data-tip="' + esc(tip) + '" style="cursor:pointer;">' +
        '<rect x="' + box.x.toFixed(1) + '" y="' + box.y.toFixed(1) + '" width="' + box.w.toFixed(1) + '" height="' + box.h +
        '" rx="10" fill="' + fill + '" stroke="' + (isSel ? "#ffffff" : stroke) + '" stroke-width="' + (isSel ? "2.2" : isTouched ? "1.7" : "1.1") + '"/>' +
        '<rect x="' + box.x.toFixed(1) + '" y="' + box.y.toFixed(1) + '" width="5" height="' + box.h + '" rx="2" fill="' + esc(box.layer.color || "#38bdf8") + '"/>' +
        '<text x="' + (box.x + 15).toFixed(1) + '" y="' + (box.y + 26).toFixed(1) + '" fill="#f8fafc" font-size="12.5" font-weight="600">' + esc(trunc(box.layer.title, maxTitleChars)) + "</text>" +
        '<text x="' + (box.x + 15).toFixed(1) + '" y="' + (box.y + 47).toFixed(1) + '" fill="#94a3b8" font-size="11">' + esc(trunc(box.layer.summary, maxSubChars)) + "</text>" +
        '<text x="' + (box.x + box.w - 12).toFixed(1) + '" y="' + (box.y + 26).toFixed(1) + '" text-anchor="end" fill="' + badgeCol + '" font-size="10.5" font-weight="600" font-family="JetBrains Mono, monospace">' + esc(badgeTxt) + "</text>" +
        "</g>";
    }

    $("#arch-map-svg").innerHTML =
      '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Interactive system architecture map">' +
      edgesSvg + nodesSvg + "</svg>";

    $$(".arch-layer-node", $("#arch-map-svg")).forEach((node) => {
      node.addEventListener("click", () => {
        state.selectedLayerId = node.getAttribute("data-layer");
        renderArchitectureMap();
      });
    });

    const selLayer = layers.find((l) => l.id === state.selectedLayerId) || layers[0];
    if (selLayer) {
      const filesInLayer = (T.files || []).filter((f) => f.layerId === selLayer.id);
      $("#arch-detail-bar").innerHTML =
        '<div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;">' +
        '<strong style="color:#fff;font-size:14px;">' + esc(selLayer.title) + "</strong>" +
        '<span class="pill ' + (filesInLayer.length ? "pill-orange" : "pill-muted") + '">' + filesInLayer.length + " changed file(s) in this layer</span>" +
        "</div>" +
        '<div style="font-size:13px;color:#cbd5e1;">' + mdInlineWithGlossary(selLayer.firstTimeExplainer || selLayer.summary) + "</div>" +
        (filesInLayer.length
          ? '<div style="display:flex;flex-wrap:wrap;gap:6px;margin-top:4px;">' +
            filesInLayer
              .slice(0, 10)
              .map((f) => '<button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(f.path) + '">' + esc(f.path) + ' <span class="add-num">+' + f.additions + '</span>/<span class="del-num">-' + f.deletions + "</span></button>")
              .join("") +
            (filesInLayer.length > 10 ? '<span class="pill pill-muted">+' + (filesInLayer.length - 10) + " more</span>" : "") +
            "</div>"
          : '<div style="font-size:12px;color:var(--text-dim);">Key repository files in this layer: ' + (selLayer.keyFiles || []).slice(0, 5).map((k) => "<code>" + esc(k) + "</code>").join(", ") + "</div>");
    }
  }

  function renderGlossary() {
    const terms = N.contextualGlossary || [];
    const cardsHtml =
      '<div class="glossary-grid">' +
      terms
        .map(
          (g) =>
            '<div class="glossary-card" data-tip="' + esc(g.detail) + '">' +
            '<div class="glossary-top"><span class="glossary-term">' + esc(g.term) + '</span><span class="glossary-cat">' + esc(g.category) + "</span></div>" +
            '<p class="glossary-short">' + esc(g.short) + "</p>" +
            "</div>",
        )
        .join("") +
      "</div>";

    const host = $("#glossary-panel-host");
    if (state.audience === "maintainer") {
      host.innerHTML =
        '<details class="mode-fold"><summary><span>Contextual Domain Glossary (' + terms.length + ' terms decoded)</span><span class="pill pill-sky">Expand glossary</span></summary><div class="mode-fold-body" style="padding-top:14px;">' +
        cardsHtml + "</div></details>";
    } else {
      host.innerHTML =
        '<div class="panel"><div class="panel-head"><div><h3>Contextual Domain Glossary for This Changeset</h3><p class="panel-sub">Terms referenced in this diff and touched subsystems — hover or scan to decode repo-specific jargon instantly</p></div><div class="panel-badge-group"><span class="pill pill-sky">' + terms.length + " terms decoded</span></div></div>" +
        cardsHtml + "</div>";
    }
  }

  /* -----------------------------------------------------------------------
     CHAPTER 02: BLAST RADIUS GRAPH, SUBSYSTEM DIFFS, 7-AXIS RADAR & TABLE
     ----------------------------------------------------------------------- */
  function renderBlastRadiusSection() {
    const br = T.blastRadius;
    $("#blast-graph-badges").innerHTML =
      '<span class="pill pill-orange">' + br.summary.modifiedCount + " modified</span>" +
      '<span class="pill pill-sky">' + br.summary.directCallersCount + " direct callers</span>" +
      '<span class="pill pill-purple">' + br.summary.publicSurfaces.length + " surfaces</span>";

    renderBlastGraphSvg();
    renderSubsystemDiffSvg();
    renderRiskRadarSvg();
    renderFileMatrix();
  }

  function renderBlastGraphSvg() {
    const g = T.blastRadius.graph;
    const wrap = $("#blast-graph-svg");
    if (!g || !g.nodes || g.nodes.length === 0) {
      wrap.innerHTML = '<p class="panel-sub">No static source import relationships detected for this changeset.</p>';
      return;
    }

    const cols = [
      { role: "upstream", title: "Upstream Dependencies", x: 30, w: 205, color: "#94a3b8" },
      { role: "modified", title: "Modified Files", x: 285, w: 235, color: "#f97316" },
      { role: "caller", title: "Direct Callers (1-Hop)", x: 575, w: 215, color: "#38bdf8" },
      { role: "surface", title: "Public Surfaces", x: 840, w: 175, color: "#a855f7" },
    ];
    const grouped = new Map(cols.map((c) => [c.role, []]));
    for (const n of g.nodes) {
      if (grouped.has(n.role)) grouped.get(n.role).push(n);
    }

    const maxRows = Math.max(3, ...cols.map((c) => grouped.get(c.role).length));
    const W = 1040;
    const rowH = 34;
    const padT = 34;
    const H = padT + maxRows * rowH + 18;
    const pos = new Map();

    cols.forEach((col) => {
      const list = grouped.get(col.role);
      const totalH = list.length * rowH;
      const startY = padT + Math.max(0, (maxRows * rowH - totalH) / 2);
      list.forEach((n, idx) => {
        pos.set(n.id, { x: col.x, y: startY + idx * rowH, w: col.w, h: 25, col, node: n });
      });
    });

    const activeId = state.activeBlastNode;
    const connected = new Set();
    const activeEdgeIdx = new Set();
    if (activeId) {
      connected.add(activeId);
      // Trace transitive downstream (forward) AND upstream (backward) chains across all 4 columns
      const fwd = new Set([activeId]);
      const bwd = new Set([activeId]);
      let changed = true;
      while (changed) {
        changed = false;
        g.edges.forEach((e, idx) => {
          if (fwd.has(e.from) && !fwd.has(e.to)) {
            fwd.add(e.to);
            connected.add(e.to);
            activeEdgeIdx.add(idx);
            changed = true;
          } else if (fwd.has(e.from) && fwd.has(e.to)) {
            activeEdgeIdx.add(idx);
          }
          if (bwd.has(e.to) && !bwd.has(e.from)) {
            bwd.add(e.from);
            connected.add(e.from);
            activeEdgeIdx.add(idx);
            changed = true;
          } else if (bwd.has(e.to) && bwd.has(e.from)) {
            activeEdgeIdx.add(idx);
          }
        });
      }
    }

    const headersSvg = cols
      .map(
        (c) =>
          '<text x="' + (c.x + c.w / 2) + '" y="18" text-anchor="middle" fill="' + c.color + '" font-size="11" font-weight="600" font-family="JetBrains Mono, monospace">' +
          esc(c.title) + " (" + grouped.get(c.role).length + ")</text>",
      )
      .join("");

    const edgesSvg = g.edges
      .map((e, idx) => {
        const a = pos.get(e.from);
        const b = pos.get(e.to);
        if (!a || !b) return "";
        const x1 = a.x + a.w;
        const y1 = a.y + a.h / 2;
        const x2 = b.x;
        const y2 = b.y + b.h / 2;
        const mx = (x1 + x2) / 2;
        const hi = activeId && activeEdgeIdx.has(idx);
        const dim = activeId && !hi;
        const stroke = e.kind === "impacts" ? "#f97316" : e.kind === "exposes" ? "#a855f7" : "#64748b";
        return (
          '<path d="M' + x1 + "," + y1 + " C" + mx + "," + y1 + " " + mx + "," + y2 + " " + x2 + "," + y2 +
          '" fill="none" stroke="' + stroke + '" stroke-width="' + (hi ? "2.2" : "1.1") +
          '" stroke-opacity="' + (dim ? "0.07" : hi ? "0.95" : "0.35") + '"/>'
        );
      })
      .join("");

    const shortLabels = buildShortPathMap(g.nodes.filter((n) => n.role !== "surface").map((n) => n.id));
    const nodesSvg = [...pos.values()]
      .map((p) => {
        const n = p.node;
        const dim = activeId && !connected.has(n.id);
        const fill = n.role === "modified" ? "rgba(249,115,22,0.16)" : n.role === "surface" ? "rgba(168,85,247,0.14)" : n.role === "caller" ? "rgba(56,189,248,0.12)" : "#121926";
        const stroke = activeId === n.id ? "#ffffff" : p.col.color;
        const displayName = n.role === "surface" ? n.label : (shortLabels.get(n.id) || n.label);
        const maxChars = Math.floor((p.w - 16) / 6.8);
        const tip = n.id.replace(/^surface:/, "Surface: ") + " · " + n.subsystemTitle + (n.callers != null ? " · " + n.callers + " direct callers" : "");
        return (
          '<g class="blast-node" data-node="' + esc(n.id) + '" data-tip="' + esc(tip) + '" opacity="' + (dim ? "0.24" : "1") + '" style="cursor:pointer;">' +
          '<rect x="' + p.x + '" y="' + p.y + '" width="' + p.w + '" height="' + p.h + '" rx="6" fill="' + fill + '" stroke="' + stroke + '" stroke-opacity="0.7" stroke-width="' + (activeId === n.id ? "2.1" : "1") + '"/>' +
          '<text x="' + (p.x + 8) + '" y="' + (p.y + 16) + '" fill="#f1f5f9" font-size="10.5" font-family="JetBrains Mono, monospace">' + esc(trunc(displayName, maxChars)) + "</text>" +
          "</g>"
        );
      })
      .join("");

    wrap.innerHTML =
      '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Dependency and blast radius ripple graph">' +
      headersSvg + edgesSvg + nodesSvg + "</svg>" +
      '<div class="svg-legend">' +
      '<span class="svg-legend-item">Click any node to trace its full multi-hop upstream &rarr; downstream &rarr; public surface chain (click again to reset).</span>' +
      "</div>";

    $$(".blast-node", wrap).forEach((el) => {
      el.addEventListener("click", () => {
        const nid = el.getAttribute("data-node");
        state.activeBlastNode = state.activeBlastNode === nid ? null : nid;
        renderBlastGraphSvg();
      });
    });

    // Interactive Blast Node Detail Bar
    const detailBar = $("#blast-detail-bar");
    if (detailBar) {
      const selNode = activeId ? g.nodes.find((n) => n.id === activeId) : null;
      if (!selNode) {
        const topMod = (grouped.get("modified") || []).slice(0, 4);
        detailBar.innerHTML =
          '<div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;">' +
          '<span style="font-size:12.5px;color:var(--text-muted);">Select any node above to trace its full multi-hop dependency chain, or inspect a top modified hub:</span>' +
          '<div style="display:flex;flex-wrap:wrap;gap:6px;">' +
          topMod
            .map((m) => '<button type="button" class="cmd-chip blast-pick-btn" data-node="' + esc(m.id) + '">' + esc(shortLabels.get(m.id) || m.label) + (m.callers ? " (" + m.callers + " callers)" : "") + "</button>")
            .join("") +
          "</div></div>";
        $$(".blast-pick-btn", detailBar).forEach((b) => {
          b.addEventListener("click", () => {
            state.activeBlastNode = b.getAttribute("data-node");
            renderBlastGraphSvg();
          });
        });
      } else {
        const f = fileMap.get(selNode.id);
        const roleLabel = selNode.role === "modified" ? "MODIFIED FILE" : selNode.role === "caller" ? "DIRECT CALLER" : selNode.role === "surface" ? "PUBLIC SURFACE" : "UPSTREAM IMPORT";
        const rolePill = selNode.role === "modified" ? "pill-orange" : selNode.role === "caller" ? "pill-sky" : selNode.role === "surface" ? "pill-purple" : "pill-muted";
        const chainNodes = [...connected].filter((id) => id !== selNode.id);
        const fnCount = f?.functionChanges?.items?.length || 0;
        detailBar.innerHTML =
          '<div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;">' +
          '<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">' +
          '<span class="pill ' + rolePill + '">' + roleLabel + "</span>" +
          '<code style="font-size:12.5px;color:#fff;word-break:break-all;">' + esc(selNode.id.replace(/^surface:/, "")) + "</code>" +
          '<span class="pill pill-muted">' + esc(selNode.subsystemTitle) + "</span>" +
          (f ? '<span class="pill pill-emerald">+' + f.additions + '</span><span class="pill pill-danger">-' + f.deletions + "</span>" : "") +
          (fnCount ? '<span class="pill pill-sky">' + fnCount + " fn Δ</span>" : "") +
          "</div>" +
          '<div style="display:flex;gap:6px;flex-wrap:wrap;">' +
          (f ? '<button type="button" class="hdr-btn inspect-file-btn" data-file="' + esc(f.path) + '">Inspect Blast &amp; Symbols</button>' : "") +
          (f ? '<button type="button" class="cta-primary jump-diff-btn" data-file="' + esc(f.path) + '">Open Diff &rarr;</button>' : "") +
          '<button type="button" class="hdr-btn" id="reset-blast-node-btn">Reset Graph</button>' +
          "</div></div>" +
          '<div style="font-size:12px;color:var(--text-muted);">Multi-hop connected chain: <strong>' + chainNodes.length + "</strong> visible neighbor(s)" +
          (f?.blast ? " &middot; <strong>" + (f.blast.directCallersCount || 0) + "</strong> direct caller(s) (" + (f.blast.prodCallersCount ?? "—") + " prod/ABI) &middot; <strong>" + (f.blast.transitiveDependentsCount || 0) + "</strong> total transitive dependent(s)" : "") +
          "</div>";
        $("#reset-blast-node-btn")?.addEventListener("click", () => {
          state.activeBlastNode = null;
          renderBlastGraphSvg();
        });
      }
    }
  }

  function renderSubsystemDiffSvg() {
    const subs = T.blastRadius.summary.subsystems || [];
    const wrap = $("#subsystem-diff-svg");
    if (subs.length === 0) {
      wrap.innerHTML = '<p class="panel-sub">No file diffs.</p>';
      return;
    }
    const rows = subs.slice(0, 10);
    const maxSqrt = Math.max(4, ...rows.map((s) => Math.max(Math.sqrt(s.additions), Math.sqrt(s.deletions))));
    const W = 540, rowH = 30, padT = 24, padB = 18;
    const H = padT + rows.length * rowH + padB;
    const midX = 308, span = 142;

    const svgRows = rows
      .map((s, i) => {
        const y = padT + i * rowH;
        const delW = s.deletions > 0 ? Math.max(5, (Math.sqrt(s.deletions) / maxSqrt) * span) : 0;
        const addW = s.additions > 0 ? Math.max(5, (Math.sqrt(s.additions) / maxSqrt) * span) : 0;
        const tip = s.title + ": " + s.files + " file(s), +" + fmtNum(s.additions) + " / -" + fmtNum(s.deletions) + " lines (square-root bar scale)";
        return (
          '<g data-tip="' + esc(tip) + '">' +
          '<text x="158" y="' + (y + 15) + '" text-anchor="end" fill="#e2e8f0" font-size="10.8" font-weight="500">' + esc(trunc(s.title, 23)) + "</text>" +
          (delW ? '<rect x="' + (midX - delW).toFixed(1) + '" y="' + (y + 5) + '" width="' + delW.toFixed(1) + '" height="13" rx="3" fill="#f43f5e" fill-opacity="0.88"/>' : "") +
          (addW ? '<rect x="' + midX + '" y="' + (y + 5) + '" width="' + addW.toFixed(1) + '" height="13" rx="3" fill="#10b981" fill-opacity="0.88"/>' : "") +
          '<text x="' + (W - 4) + '" y="' + (y + 15) + '" text-anchor="end" fill="#94a3b8" font-size="10" font-family="JetBrains Mono, monospace">+' + fmtNum(s.additions) + "/-" + fmtNum(s.deletions) + "</text>" +
          "</g>"
        );
      })
      .join("");

    wrap.innerHTML =
      '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Subsystem additions and deletions chart">' +
      '<text x="' + (midX - 10) + '" y="14" text-anchor="end" fill="#fb7185" font-size="10.5" font-family="JetBrains Mono, monospace">&larr; Deletions</text>' +
      '<text x="' + (midX + 10) + '" y="14" text-anchor="start" fill="#34d399" font-size="10.5" font-family="JetBrains Mono, monospace">Additions &rarr;</text>' +
      '<line x1="' + midX + '" y1="' + (padT - 2) + '" x2="' + midX + '" y2="' + (H - padB) + '" stroke="rgba(148,163,184,0.4)" stroke-dasharray="3,3"/>' +
      svgRows + "</svg>";
  }

  function renderRiskRadarSvg() {
    const axes = T.risk.axes || [];
    $("#radar-badges").innerHTML = '<span class="pill pill-orange">' + T.risk.composite + "/100 (" + T.risk.band.toUpperCase() + ")</span>";
    const W = 500, H = 310, cx = 250, cy = 158, R = 104;
    const n = axes.length;
    const angle = (i) => -Math.PI / 2 + (2 * Math.PI * i) / n;

    let rings = "";
    for (const frac of [0.25, 0.5, 0.75, 1.0]) {
      const pts = axes
        .map((_, i) => (cx + Math.cos(angle(i)) * R * frac).toFixed(1) + "," + (cy + Math.sin(angle(i)) * R * frac).toFixed(1))
        .join(" ");
      rings += '<polygon points="' + pts + '" fill="none" stroke="rgba(148,163,184,0.16)" stroke-width="1"/>';
    }

    const spokes = axes
      .map((a, i) => {
        const x2 = cx + Math.cos(angle(i)) * R;
        const y2 = cy + Math.sin(angle(i)) * R;
        const lx = cx + Math.cos(angle(i)) * (R + 22);
        const ly = cy + Math.sin(angle(i)) * (R + 18);
        const anchor = Math.abs(lx - cx) < 16 ? "middle" : lx > cx ? "start" : "end";
        return (
          '<line x1="' + cx + '" y1="' + cy + '" x2="' + x2.toFixed(1) + '" y2="' + y2.toFixed(1) + '" stroke="rgba(148,163,184,0.18)"/>' +
          '<text x="' + lx.toFixed(1) + '" y="' + (ly + 4).toFixed(1) + '" text-anchor="' + anchor + '" fill="#cbd5e1" font-size="11" font-weight="600" data-tip="' + esc(a.label + " (" + a.score + "/100): " + a.factors.join(" · ")) + '">' +
          esc(a.label) + " (" + a.score + ")</text>"
        );
      })
      .join("");

    const dataPts = axes
      .map((a, i) => {
        const r = Math.max(8, (a.score / 100) * R);
        return (cx + Math.cos(angle(i)) * r).toFixed(1) + "," + (cy + Math.sin(angle(i)) * r).toFixed(1);
      })
      .join(" ");

    const dots = axes
      .map((a, i) => {
        const r = Math.max(8, (a.score / 100) * R);
        const px = cx + Math.cos(angle(i)) * r;
        const py = cy + Math.sin(angle(i)) * r;
        return '<circle cx="' + px.toFixed(1) + '" cy="' + py.toFixed(1) + '" r="4.8" fill="' + esc(a.color) + '" stroke="#080b11" stroke-width="1.5" data-tip="' + esc(a.label + ": " + a.score + "/100 (weight " + Math.round(a.weight * 100) + "%) — " + a.factors.join(" · ")) + '"/>';
      })
      .join("");

    $("#risk-radar-svg").innerHTML =
      '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="7-axis changeset risk radar">' +
      rings + spokes +
      '<polygon points="' + dataPts + '" fill="rgba(249,115,22,0.22)" stroke="#f97316" stroke-width="2.2"/>' +
      dots + "</svg>";

    // Interactive Weighted Contribution Bar + Axis Driver Inspector
    const contribHost = $("#risk-contrib-host");
    if (contribHost && axes.length > 0) {
      const totalPts = Math.max(1, axes.reduce((s, a) => s + a.score * a.weight, 0));
      const activeAxis = axes.find((a) => a.id === state.activeRiskAxisId) || axes[0];
      const segs = axes
        .map((a) => {
          const pts = a.score * a.weight;
          const pct = Math.max(2, (pts / totalPts) * 100);
          const tip = a.label + ": " + a.score + "/100 × " + Math.round(a.weight * 100) + "% = +" + pts.toFixed(1) + " pts";
          return (
            '<button type="button" class="risk-contrib-seg ' + (a.id === activeAxis.id ? "active" : "") + '" data-raxis="' + esc(a.id) + '" data-tip="' + esc(tip) + '" style="width:' + pct.toFixed(1) + "%;background:" + esc(a.color) + ";opacity:" + (a.id === activeAxis.id ? "1" : "0.62") + ';" aria-label="' + esc(tip) + '"></button>'
          );
        })
        .join("");

      const activePts = (activeAxis.score * activeAxis.weight).toFixed(1);
      contribHost.innerHTML =
        '<div class="mono" style="font-size:10.5px;color:var(--text-dim);margin-top:8px;display:flex;justify-content:space-between;"><span>WEIGHTED RISK CONTRIBUTION (CLICK SEGMENT)</span><span>' + T.risk.composite + " / 100 pts</span></div>" +
        '<div class="risk-contrib-bar">' + segs + "</div>" +
        '<div class="risk-driver-box">' +
        '<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;margin-bottom:4px;">' +
        '<strong style="color:#fff;"><span style="display:inline-block;width:8px;height:8px;border-radius:99px;background:' + esc(activeAxis.color) + ';margin-right:6px;"></span>' + esc(activeAxis.label) + "</strong>" +
        '<span class="mono" style="color:' + esc(activeAxis.color) + ';font-weight:600;">' + activeAxis.score + "/100 &times; " + Math.round(activeAxis.weight * 100) + "% = +" + activePts + " pts</span></div>" +
        "<div>" + (activeAxis.factors || []).map((f) => esc(f)).join(" &middot; ") + "</div>" +
        "</div>";

      $$("[data-raxis]", contribHost).forEach((btn) => {
        btn.addEventListener("click", () => {
          state.activeRiskAxisId = btn.getAttribute("data-raxis");
          renderRiskRadarSvg();
        });
      });
    }
  }

  function renderFileMatrix() {
    const cats = ["all", "prod", "abi", "test", "bench", "formal", "ci-config", "tooling", "docs"];
    const counts = { all: (T.files || []).length };
    for (const f of T.files || []) counts[f.category] = (counts[f.category] || 0) + 1;

    $("#file-category-filters").innerHTML = cats
      .filter((c) => c === "all" || (counts[c] || 0) > 0)
      .map(
        (c) =>
          '<button type="button" class="filter-pill ' + (state.fileCategoryFilter === c ? "active" : "") + '" data-cat="' + c + '">' +
          esc(c === "all" ? "All" : c) + " (" + (counts[c] || 0) + ")</button>",
      )
      .join("");

    $$("[data-cat]", $("#file-category-filters")).forEach((btn) => {
      btn.addEventListener("click", () => {
        state.fileCategoryFilter = btn.getAttribute("data-cat");
        renderFileMatrix();
      });
    });

    const commitSet = getActiveCommitFileSet();
    const baseFiles = commitSet ? (T.files || []).filter((f) => commitSet.has(f.path)) : T.files || [];
    const filtered = baseFiles.filter(
      (f) => state.fileCategoryFilter === "all" || f.category === state.fileCategoryFilter,
    );
    $("#file-matrix-badges").innerHTML =
      (state.activeCommitSha ? '<span class="pill pill-orange">commit ' + esc(state.activeCommitSha) + "</span>" : "") +
      '<span class="pill pill-muted">' + filtered.length + " shown</span>";

    const getSortVal = (f, k) => {
      if (k === "path") return f.path;
      if (k === "subsystem") return f.subsystemTitle;
      if (k === "changedLines") return f.changedLines;
      if (k === "callers") return f.blast?.directCallersCount || 0;
      if (k === "complexity") return f.healthDelta?.complexityDelta || 0;
      if (k === "churn") return f.history?.churnCommits || 0;
      return f.changedLines;
    };
    const sorted = [...filtered].sort((a, b) => {
      const av = getSortVal(a, state.fileSortKey);
      const bv = getSortVal(b, state.fileSortKey);
      if (typeof av === "string") return av.localeCompare(bv) * state.fileSortDir;
      return (av - bv) * state.fileSortDir;
    });

    const cols = [
      { k: "path", label: "File", w: "35%" },
      { k: "subsystem", label: "Subsystem", w: "20%" },
      { k: "changedLines", label: "+ / -", w: "11%" },
      { k: "callers", label: "Callers", w: "9%" },
      { k: "complexity", label: "Cplx Δ", w: "8%" },
      { k: "churn", label: "Churn", w: "6%" },
      { k: "tests", label: "Tests", w: "11%" },
    ];

    $("#file-matrix-table").innerHTML =
      '<table class="data-table compact-matrix"><colgroup>' +
      cols.map((c) => '<col style="width:' + c.w + '"/>').join("") +
      "</colgroup><thead><tr>" +
      cols
        .map(
          (c) =>
            '<th data-sort="' + c.k + '">' + esc(c.label) +
            (state.fileSortKey === c.k ? (state.fileSortDir < 0 ? " ▼" : " ▲") : "") + "</th>",
        )
        .join("") +
      "</tr></thead><tbody>" +
      sorted
        .map((f) => {
          const cDelta = f.healthDelta?.complexityDelta ?? null;
          const cStr = cDelta === null ? "—" : (cDelta > 0 ? "+" : "") + cDelta;
          const cCol = cDelta > 8 ? "#fb7185" : cDelta > 0 ? "#fde047" : cDelta < 0 ? "#34d399" : "#94a3b8";
          const tp = f.testPairing;
          let testBadge = '<span style="color:var(--text-dim)">n/a</span>';
          if (tp?.applicable) {
            if (tp.siblingTestModified || (tp.modifiedTestCallers || []).length > 0 || (f.healthDelta?.inlineTestDelta || 0) > 0) {
              testBadge = '<span class="pill pill-emerald">Co-tested</span>';
            } else if (tp.hasSiblingTest || (f.healthDelta?.inlineTestAfter || 0) > 0) {
              testBadge = '<span class="pill pill-sky">Existing</span>';
            } else {
              testBadge = '<span class="pill pill-amber">Untested</span>';
            }
          }
          return (
            "<tr>" +
            '<td><button type="button" class="cmd-chip jump-diff-btn cell-ellipsis" data-file="' + esc(f.path) + '" data-tip="' + esc(f.path) + '" style="text-align:left;max-width:100%;">' +
            '<span style="color:' + (f.status === "A" ? "#34d399" : f.status === "D" ? "#fb7185" : "#fdba74") + ';margin-right:5px;">' + esc(f.status) + "</span>" +
            esc(f.path) + "</button></td>" +
            '<td><span class="pill pill-muted cell-ellipsis" data-tip="' + esc(f.subsystemTitle) + '" style="border-left:3px solid ' + esc(f.color) + ';max-width:100%;">' + esc(trunc(f.subsystemTitle, 22)) + "</span></td>" +
            '<td class="num"><span class="add-num">+' + f.additions + '</span> <span class="del-num">-' + f.deletions + "</span></td>" +
            '<td class="num"><button type="button" class="cmd-chip inspect-file-btn" data-file="' + esc(f.path) + '" data-tip="Inspect upstream imports, direct callers & symbol deltas for ' + esc(f.path) + '" style="padding:2px 6px;font-size:11px;">' + (f.blast?.directCallersCount || 0) + ' <span style="color:var(--text-dim)">(' + (f.blast?.transitiveDependentsCount || 0) + ")</span></button></td>" +
            '<td class="num" style="color:' + cCol + '">' + esc(cStr) + "</td>" +
            '<td class="num">' + (f.history?.churnCommits || 0) + "</td>" +
            "<td>" + testBadge + "</td>" +
            "</tr>"
          );
        })
        .join("") +
      "</tbody></table>";

    $$("th[data-sort]", $("#file-matrix-table")).forEach((th) => {
      th.addEventListener("click", () => {
        const k = th.getAttribute("data-sort");
        if (k === "tests") return;
        if (state.fileSortKey === k) state.fileSortDir *= -1;
        else {
          state.fileSortKey = k;
          state.fileSortDir = -1;
        }
        renderFileMatrix();
      });
    });
  }

  /* -----------------------------------------------------------------------
     CHAPTER 03: PERFORMANCE, BENCHMARKS & ARTIFACT BUDGETS
     ----------------------------------------------------------------------- */
  function renderPerformanceSection() {
    const b = T.benchmarks;
    const allSuites = [...(b.affectedSuites || []), ...(b.cachedSuites || [])].sort((x, y) => x.suite.localeCompare(y.suite));

    $("#bench-matrix-badges").innerHTML =
      '<span class="pill pill-orange">' + (b.affectedSuites || []).length + " invalidated</span>" +
      '<span class="pill pill-emerald">' + (b.cachedSuites || []).length + " cached</span>" +
      (state.activeBenchSuite
        ? '<button type="button" class="commit-chip-btn active" id="clear-bench-suite-btn">suite: ' + esc(state.activeBenchSuite) + " &times;</button>"
        : '<span class="pill pill-muted">source: ' + esc(b.observationSource) + "</span>");

    $("#clear-bench-suite-btn")?.addEventListener("click", () => {
      state.activeBenchSuite = null;
      renderPerformanceSection();
    });

    // Tile matrix SVG (interactive benchmarks.smithers.sh-style click-to-drill-down)
    if (allSuites.length === 0) {
      $("#bench-matrix-svg").innerHTML = '<p class="panel-sub">No incremental benchmark suites declared in this repository.</p>';
    } else {
      const cols = 5, tileW = 192, tileH = 44, gap = 10, pad = 6;
      const rows = Math.ceil(allSuites.length / cols);
      const W = pad * 2 + cols * tileW + (cols - 1) * gap;
      const H = pad * 2 + rows * tileH + (rows - 1) * gap;
      const tiles = allSuites
        .map((s, idx) => {
          const r = Math.floor(idx / cols);
          const c = idx % cols;
          const x = pad + c * (tileW + gap);
          const y = pad + r * (tileH + gap);
          const isInv = s.status === "invalidated";
          const isSel = state.activeBenchSuite === s.suite;
          const dim = state.activeBenchSuite && !isSel ? "0.42" : "1";
          const fill = isSel ? "rgba(56,189,248,0.22)" : isInv ? "rgba(249,115,22,0.16)" : "rgba(16,185,129,0.10)";
          const stroke = isSel ? "#38bdf8" : isInv ? "#f97316" : "rgba(16,185,129,0.42)";
          const tip = s.target + " (" + s.status + "): " + s.summary + (s.triggeredBy?.length ? " | Triggered by: " + s.triggeredBy.slice(0, 4).join(", ") : " | Zero modified transitive inputs — replayed from cache.") + " | Click to filter table & chart.";
          return (
            '<g class="bench-tile-g" data-bsuite="' + esc(s.suite) + '" data-tip="' + esc(tip) + '" opacity="' + dim + '">' +
            '<rect x="' + x + '" y="' + y + '" width="' + tileW + '" height="' + tileH + '" rx="8" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + (isSel ? "2.1" : "1.1") + '"/>' +
            '<text x="' + (x + 11) + '" y="' + (y + 19) + '" fill="#f8fafc" font-size="11.5" font-weight="600" font-family="JetBrains Mono, monospace">' + esc(s.suite) + "</text>" +
            '<text x="' + (x + 11) + '" y="' + (y + 34) + '" fill="' + (isSel ? "#7dd3fc" : isInv ? "#fdba74" : "#6ee7b7") + '" font-size="10" font-family="JetBrains Mono, monospace">' +
            (isInv ? "INVALIDATED (" + s.triggeredBy.length + " src)" : "CACHED · " + s.sourceCount + " srcs") + "</text>" +
            "</g>"
          );
        })
        .join("");
      $("#bench-matrix-svg").innerHTML =
        '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Incremental benchmark suite invalidation matrix">' + tiles + "</svg>";
      $$("[data-bsuite]", $("#bench-matrix-svg")).forEach((g) => {
        g.addEventListener("click", () => {
          const suite = g.getAttribute("data-bsuite");
          state.activeBenchSuite = state.activeBenchSuite === suite ? null : suite;
          renderPerformanceSection();
          toast(state.activeBenchSuite ? "Filtered benchmarks to suite: " + state.activeBenchSuite : "Showing all benchmark suites");
        });
      });
    }

    // Honest Benchmark Methodology & Fairness Disclosures (benchmarks.smithers.sh protocol)
    const fNotes = b.fairnessNotes || [];
    const fHost = $("#bench-fairness-host");
    if (fHost) {
      if (fNotes.length > 0 || b.platformMismatch) {
        const extra = b.platformMismatch
          ? ["Platform Notice: Observed measurements (" + (b.observedMeta?.os || "?") + "/" + (b.observedMeta?.arch || "?") + ") differ from committed baseline (" + (b.baselineMeta?.os || "?") + "/" + (b.baselineMeta?.arch || "?") + "); treat absolute deltas as advisory until verified on matched bare metal."]
          : [];
        fHost.innerHTML =
          '<div class="fairness-notes-box">' +
          '<div class="mono" style="font-size:11px;text-transform:uppercase;letter-spacing:0.06em;color:#7dd3fc;">Methodology &amp; Fairness Disclosures &middot; Observation Source: ' + esc(b.observationSource) + "</div>" +
          "<ul>" + [...extra, ...fNotes].map((n) => "<li>" + mdInline(n) + "</li>").join("") + "</ul>" +
          "</div>";
      } else {
        fHost.innerHTML = "";
      }
    }

    // Benchmark Delta Butterfly Chart OR Log-Scale Measured Latency Lollipop Chart (respects suite filter!)
    const scopedMetrics = state.activeBenchSuite
      ? (b.metrics || []).filter((m) => m.suite === state.activeBenchSuite)
      : b.metrics || [];
    const withDelta = scopedMetrics.filter((m) => m.delta_pct !== null);
    const chartRows = (withDelta.filter((m) => m.affected).length > 0 ? withDelta.filter((m) => m.affected) : withDelta).slice(0, 12);

    if (chartRows.length > 0) {
      $("#bench-delta-badges").innerHTML =
        (b.platformMismatch ? '<span class="pill pill-amber">Cross-arch baseline</span>' : "") +
        '<span class="pill pill-muted">' + chartRows.length + " deltas</span>";
      const maxAbs = Math.max(15, ...chartRows.map((r) => Math.abs(r.delta_pct)));
      const W = 520, rowH = 26, padT = 24, padB = 18;
      const H = padT + chartRows.length * rowH + padB;
      const midX = 310, span = 148;
      const noiseW = Math.max(6, ((b.noiseThresholdPct || 5) / maxAbs) * span);

      const rowsSvg = chartRows
        .map((r, i) => {
          const y = padT + i * rowH;
          const pct = r.delta_pct;
          const len = Math.max(4, (Math.abs(pct) / maxAbs) * span);
          const rx = pct < 0 ? midX - len : midX;
          const col = pct <= -(b.regressionWarnPct || 8) ? "#10b981" : pct >= (b.regressionFailPct || 15) ? "#f43f5e" : pct >= (b.regressionWarnPct || 8) ? "#facc15" : "#64748b";
          const lbl = (pct > 0 ? "+" : "") + pct.toFixed(1) + "%";
          const tip = r.suite + ":" + r.name + " | Current p50: " + fmtNs(r.p50_ns) + " vs Baseline: " + fmtNs(r.baseline_p50_ns) + " (" + lbl + ") | Source: " + r.source;
          return (
            '<g data-tip="' + esc(tip) + '">' +
            '<text x="155" y="' + (y + 14) + '" text-anchor="end" fill="#cbd5e1" font-size="10" font-family="JetBrains Mono, monospace">' + esc(trunc(r.name, 24)) + "</text>" +
            '<rect x="' + rx.toFixed(1) + '" y="' + (y + 4) + '" width="' + len.toFixed(1) + '" height="13" rx="3" fill="' + col + '" fill-opacity="0.9"/>' +
            '<text x="' + (W - 4) + '" y="' + (y + 14) + '" text-anchor="end" fill="' + col + '" font-size="10" font-weight="600" font-family="JetBrains Mono, monospace">' + esc(lbl) + "</text>" +
            "</g>"
          );
        })
        .join("");

      $("#bench-butterfly-svg").innerHTML =
        '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Benchmark p50 percentage delta butterfly chart">' +
        '<rect x="' + (midX - noiseW).toFixed(1) + '" y="' + padT + '" width="' + (noiseW * 2).toFixed(1) + '" height="' + (H - padT - padB) + '" fill="rgba(148,163,184,0.08)"/>' +
        '<line x1="' + midX + '" y1="' + padT + '" x2="' + midX + '" y2="' + (H - padB) + '" stroke="rgba(148,163,184,0.45)" stroke-dasharray="3,3"/>' +
        '<text x="' + (midX - 8) + '" y="14" text-anchor="end" fill="#34d399" font-size="10" font-family="JetBrains Mono, monospace">&larr; Faster</text>' +
        '<text x="' + (midX + 8) + '" y="14" text-anchor="start" fill="#fb7185" font-size="10" font-family="JetBrains Mono, monospace">Slower &rarr;</text>' +
        rowsSvg + "</svg>";
    } else {
      const measured = scopedMetrics.filter((m) => m.p50_ns > 0).slice(0, 10);
      $("#bench-chart-title").textContent = state.activeBenchSuite
        ? "Measured Latency: " + state.activeBenchSuite + " (p50 → p95)"
        : "Measured Subsystem Latency (p50 → p95, Log Scale)";
      $("#bench-chart-sub").textContent = "Lower is faster · Orange dot = median p50 · Sky bar = p50→p95 tail spread · Newly added or baseline reference suites";
      $("#bench-delta-badges").innerHTML = '<span class="pill pill-orange">' + measured.length + " plotted</span>";

      if (measured.length === 0) {
        $("#bench-butterfly-svg").innerHTML = '<p class="panel-sub">No benchmark measurements available yet.</p>';
      } else {
        const vals = measured.flatMap((m) => [m.p50_ns, m.p95_ns || m.p50_ns]).filter((v) => v > 0);
        const minLog = Math.log10(Math.max(1, Math.min(...vals) * 0.5));
        const maxLog = Math.log10(Math.max(...vals) * 2.2);
        const W = 540, padL = 176, padR = 68, padT = 16, padB = 30, rowH = 27;
        const H = padT + measured.length * rowH + padB;
        const plotW = W - padL - padR;
        const xOf = (ns) => padL + ((Math.log10(Math.max(1, ns)) - minLog) / Math.max(0.5, maxLog - minLog)) * plotW;
        const rawTicks = [10, 100, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9].filter((t) => Math.log10(t) >= minLog && Math.log10(t) <= maxLog);
        const fmtTick = (t) => (t >= 1e9 ? t / 1e9 + "s" : t >= 1e6 ? t / 1e6 + "ms" : t >= 1e3 ? t / 1e3 + "µs" : t + "ns");
        const ticks = [];
        let lastTickX = -999;
        for (const t of rawTicks) {
          const tx = xOf(t);
          if (tx - lastTickX >= 52) {
            ticks.push(t);
            lastTickX = tx;
          }
        }

        const gridSvg = ticks
          .map(
            (t) =>
              '<line x1="' + xOf(t).toFixed(1) + '" y1="' + padT + '" x2="' + xOf(t).toFixed(1) + '" y2="' + (H - padB) + '" stroke="rgba(148,163,184,0.14)" stroke-dasharray="2,3"/>' +
              '<text x="' + xOf(t).toFixed(1) + '" y="' + (H - padB + 16) + '" text-anchor="middle" fill="#94a3b8" font-size="9.5" font-family="JetBrains Mono, monospace">' + esc(fmtTick(t)) + "</text>",
          )
          .join("");

        const rowsSvg = measured
          .map((m, i) => {
            const y = padT + i * rowH + rowH / 2;
            const x50 = xOf(m.p50_ns);
            const x95 = xOf(m.p95_ns || m.p50_ns);
            const col = m.source !== "baseline-reference" ? "#f97316" : "#38bdf8";
            const tip = m.suite + ":" + m.name + " | p50: " + fmtNs(m.p50_ns) + " · p95: " + fmtNs(m.p95_ns) + (m.ops_per_sec ? " · " + fmtNum(Math.round(m.ops_per_sec)) + " ops/s" : "") + " | Source: " + m.source;
            return (
              '<g data-tip="' + esc(tip) + '">' +
              '<text x="' + (padL - 8) + '" y="' + (y + 4) + '" text-anchor="end" fill="#cbd5e1" font-size="10" font-family="JetBrains Mono, monospace">' + esc(compactBenchLabel(m.name, m.suite, 25)) + "</text>" +
              '<line x1="' + padL + '" y1="' + y + '" x2="' + x50.toFixed(1) + '" y2="' + y + '" stroke="' + col + '" stroke-opacity="0.32" stroke-width="2"/>' +
              '<line x1="' + x50.toFixed(1) + '" y1="' + y + '" x2="' + Math.max(x50 + 2, x95).toFixed(1) + '" y2="' + y + '" stroke="#38bdf8" stroke-width="3" stroke-linecap="round"/>' +
              '<circle cx="' + x50.toFixed(1) + '" cy="' + y + '" r="4.2" fill="' + col + '"/>' +
              '<text x="' + (W - 4) + '" y="' + (y + 4) + '" text-anchor="end" fill="#e2e8f0" font-size="10" font-weight="600" font-family="JetBrains Mono, monospace">' + esc(fmtNs(m.p50_ns)) + "</text>" +
              "</g>"
            );
          })
          .join("");

        $("#bench-butterfly-svg").innerHTML =
          '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Measured subsystem benchmark latency log-scale chart">' +
          gridSvg + rowsSvg + "</svg>" +
          '<div class="svg-legend"><span class="svg-legend-item"><span class="svg-legend-swatch" style="background:#f97316"></span>New / Measured Snapshot (p50)</span><span class="svg-legend-item"><span class="svg-legend-swatch" style="background:#38bdf8"></span>p50 &rarr; p95 tail</span></div>';
      }
    }

    // Artifacts & Hot-Path Hazards
    const arts = T.artifacts?.items || [];
    const hazards = (T.files || []).flatMap((f) => f.perfHazards || []);
    let boxHtml = "";
    if (arts.length > 0) {
      boxHtml += '<div style="margin-bottom:14px;"><div class="mono" style="font-size:11px;color:var(--text-dim);text-transform:uppercase;margin-bottom:8px;">Binary &amp; WASM Baselines</div>';
      boxHtml += arts
        .slice(0, 5)
        .map(
          (a) =>
            '<div style="display:flex;justify-content:space-between;align-items:center;padding:7px 10px;border-radius:7px;background:var(--bg-card);border:1px solid var(--border);margin-bottom:6px;font-size:12px;">' +
            '<span><strong>' + esc(a.label) + '</strong> <code style="font-size:10.5px;">' + esc(a.path) + "</code></span>" +
            '<span class="mono">' + fmtBytes(a.currentBytes ?? a.baselineBytes) + (a.deltaPct !== null ? ' <span style="color:' + (a.deltaPct > 0 ? "#fb7185" : "#34d399") + '">(' + (a.deltaPct > 0 ? "+" : "") + a.deltaPct + "%)</span>" : ' <span style="color:var(--text-dim)">(baseline)</span>') + "</span>" +
            "</div>",
        )
        .join("");
      boxHtml += "</div>";
    }
    boxHtml += '<div class="mono" style="font-size:11px;color:var(--text-dim);text-transform:uppercase;margin-bottom:8px;">Static Hot-Path Performance Hazards (' + hazards.length + ")</div>";
    if (hazards.length === 0) {
      boxHtml += '<div class="pill pill-emerald">No loop allocations or configured hot-path hazards added</div>';
    } else {
      boxHtml += hazards
        .slice(0, 6)
        .map(
          (h) =>
            '<div style="padding:8px 10px;border-radius:7px;background:var(--bg-card);border:1px solid rgba(250,204,21,0.3);margin-bottom:6px;font-size:12px;">' +
            '<div style="display:flex;justify-content:space-between;gap:8px;"><strong style="color:#fde047">' + esc(h.label) + '</strong><button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(h.file) + '" data-line="' + (h.line || 1) + '">' + esc(h.file) + ":" + h.line + "</button></div>" +
            '<div style="color:var(--text-muted);margin-top:3px;">' + esc(h.explanation) + "</div>" +
            "</div>",
        )
        .join("");
    }
    $("#artifact-and-hazards-box").innerHTML = boxHtml;

    // Cross-Client Reference Context (ZEVM vs Nethermind/Reth/Geth or Guillotine vs evm2/revm)
    const cc = b.crossClientReference;
    const ccPanel = $("#cross-client-panel");
    if (cc && cc.metrics && cc.metrics.length > 0) {
      ccPanel.innerHTML =
        '<div class="panel-head"><div><h3>' + esc(cc.title) + '</h3><p class="panel-sub">' + esc(cc.subtitle || "Reference system performance budgets for reviewers") + '</p></div>' +
        '<div class="panel-badge-group">' + (b.latestCrossClientRun ? '<span class="pill pill-sky">snapshot: ' + esc(b.latestCrossClientRun) + "</span>" : "") + "</div></div>" +
        '<div class="table-wrap"><table class="data-table"><thead><tr><th>Workload / Budget</th><th class="num">' + esc(C.repo.name) + '</th><th class="num">Primary Peer</th><th class="num">Advantage</th><th>Why It Matters</th></tr></thead><tbody>' +
        cc.metrics
          .map(
            (m) =>
              "<tr><td><code>" + esc(m.workload) + '</code></td><td class="num" style="color:#fdba74;font-weight:600">' + esc(m.ours) + '</td><td class="num" style="color:var(--text-muted)">' + esc(m.peer) + '</td><td class="num"><span class="pill pill-emerald">' + esc(m.advantage) + '</span></td><td style="color:var(--text-muted)">' + esc(m.note) + "</td></tr>",
          )
          .join("") +
        "</tbody></table></div>";
    } else {
      ccPanel.classList.add("hidden");
    }

    // Detailed Benchmark Table (respects clicked suite tile!)
    const rows = state.activeBenchSuite
      ? scopedMetrics.slice(0, 40)
      : scopedMetrics.filter((m) => m.affected).slice(0, 28);
    const displayRows = rows.length > 0 ? rows : scopedMetrics.slice(0, 16);
    if (displayRows.length === 0) {
      $("#bench-details-table").innerHTML = '<p class="panel-sub">' + (state.activeBenchSuite ? 'No recorded measurements yet for suite <code>' + esc(state.activeBenchSuite) + "</code> (click tile again to clear filter)." : "No benchmark entries available.") + "</p>";
    } else {
      $("#bench-details-table").innerHTML =
        '<table class="data-table"><thead><tr><th>Suite</th><th>Benchmark</th><th class="num">p50</th><th class="num">p95</th><th class="num">Baseline p50</th><th class="num">Delta</th><th>Source</th></tr></thead><tbody>' +
        displayRows
          .map((m) => {
            const dStr = m.delta_pct !== null ? (m.delta_pct > 0 ? "+" : "") + m.delta_pct.toFixed(1) + "%" : m.status === "new-benchmark" ? "new" : "baseline";
            const dCol = m.delta_pct === null ? (m.status === "new-benchmark" ? "#7dd3fc" : "#64748b") : m.delta_pct <= -8 ? "#34d399" : m.delta_pct >= 8 ? "#fb7185" : "#94a3b8";
            return (
              "<tr>" +
              '<td><span class="pill ' + (m.affected ? "pill-orange" : "pill-muted") + '">' + esc(m.suite) + "</span></td>" +
              "<td><code>" + esc(m.name) + "</code></td>" +
              '<td class="num">' + fmtNs(m.p50_ns) + "</td>" +
              '<td class="num">' + fmtNs(m.p95_ns) + "</td>" +
              '<td class="num" style="color:var(--text-muted)">' + fmtNs(m.baseline_p50_ns) + "</td>" +
              '<td class="num" style="color:' + dCol + ';font-weight:600">' + esc(dStr) + "</td>" +
              '<td style="color:var(--text-dim);font-size:11.5px;">' + esc(m.source) + "</td>" +
              "</tr>"
            );
          })
          .join("") +
        "</tbody></table>";
    }
  }

  /* -----------------------------------------------------------------------
     CHAPTER 04: CODE HEALTH, TIGERSTYLE & UPHILL LIGHTHOUSE
     ----------------------------------------------------------------------- */
  function renderCodeHealthSection() {
    const up = T.uphill;
    if (up && up.available && up.categories.length > 0) {
      $("#uphill-badges").innerHTML =
        '<span class="pill pill-emerald">Overall ' + up.overallScore + "/100</span>" +
        '<span class="pill pill-muted">' + esc(up.source) + "</span>";
      const r = 26, circ = 2 * Math.PI * r;
      $("#uphill-gauges").innerHTML = up.categories
        .map((c) => {
          const col = c.score >= 90 ? "#10b981" : c.score >= 70 ? "#facc15" : "#f43f5e";
          const dash = ((c.score / 100) * circ).toFixed(1);
          const passCount = (c.metrics || []).filter((m) => m.score >= 90).length;
          const totalM = (c.metrics || []).length;
          const deltaTxt =
            c.delta !== null
              ? (c.delta === 0 ? "±0 vs base" : (c.delta > 0 ? "+" : "") + c.delta + " vs base")
              : totalM > 0
                ? passCount + "/" + totalM + " ≥90"
                : c.score >= 90
                  ? "Healthy"
                  : "Watch";
          const tip = c.title + " (" + c.score + "/100 · " + passCount + "/" + totalM + " metrics ≥90): " + c.description;
          return (
            '<div class="gauge-card" data-tip="' + esc(tip) + '">' +
            '<svg width="68" height="68" viewBox="0 0 68 68">' +
            '<circle cx="34" cy="34" r="' + r + '" fill="none" stroke="rgba(148,163,184,0.16)" stroke-width="5"/>' +
            '<circle cx="34" cy="34" r="' + r + '" fill="none" stroke="' + col + '" stroke-width="5" stroke-linecap="round" stroke-dasharray="' + dash + " " + circ.toFixed(1) + '" transform="rotate(-90 34 34)"/>' +
            '<text x="34" y="39" text-anchor="middle" fill="#fff" font-size="15" font-weight="700" font-family="JetBrains Mono, monospace">' + c.score + "</text>" +
            "</svg>" +
            '<div class="gauge-title">' + esc(c.title) + "</div>" +
            '<div class="gauge-delta">' + esc(deltaTxt) + "</div>" +
            "</div>"
          );
        })
        .join("");

      const issues = up.touchedFileIssues || [];
      if (issues.length > 0) {
        $("#uphill-touched-issues").innerHTML =
          '<div class="mono" style="font-size:11px;color:#fde047;text-transform:uppercase;margin:6px 0;">Uphill Flags on Files Touched by This Changeset (' + issues.length + ")</div>" +
          issues
            .slice(0, 6)
            .map((it) => '<div style="font-size:12.5px;color:var(--text-muted);margin-bottom:4px;"><code>' + esc(it.file) + "</code> &middot; <strong>" + esc(it.metric) + "</strong>: " + esc(it.note || String(it.value)) + "</div>")
            .join("");
      }
    } else {
      $("#uphill-badges").innerHTML = '<span class="pill pill-muted">Uphill snapshot unavailable</span>';
      $("#uphill-gauges").innerHTML = '<p class="panel-sub">Run with <code>--run-uphill</code> or <code>uphill --compact</code> to populate live 7-category Lighthouse scores.</p>';
    }

    // Function-Length & Complexity Slope SVG (Log-scale so TigerStyle 70L and large outliers both read crisply)
    const codeFiles = (T.files || [])
      .filter((f) => f.healthDelta && (f.category === "prod" || f.category === "abi"))
      .sort((a, b) => Math.max(b.healthDelta.maxFnLinesAfter, b.healthDelta.complexityAfter) - Math.max(a.healthDelta.maxFnLinesAfter, a.healthDelta.complexityAfter))
      .slice(0, 10);

    const wrap = $("#complexity-slope-svg");
    const limit = C.metrics?.codeHealth?.maxFunctionLines || 70;
    if (codeFiles.length === 0) {
      wrap.innerHTML = '<p class="panel-sub">No production code files modified in this changeset.</p>';
    } else {
      const allLens = codeFiles.flatMap((f) => [f.healthDelta.maxFnLinesBefore, f.healthDelta.maxFnLinesAfter]).filter((v) => v > 0);
      const minLog = Math.log10(Math.max(5, Math.min(20, ...allLens) * 0.7));
      const maxLog = Math.log10(Math.max(limit * 2, ...allLens) * 1.25);
      const W = 540, padL = 178, padR = 54, padT = 22, padB = 30, rowH = 29;
      const H = padT + codeFiles.length * rowH + padB;
      const plotW = W - padL - padR;
      const xOf = (v) => padL + ((Math.log10(Math.max(5, v)) - minLog) / Math.max(0.4, maxLog - minLog)) * plotW;
      const xLim = xOf(limit);
      const ticks = [10, 30, 70, 200, 500].filter((t) => Math.log10(t) >= minLog && Math.log10(t) <= maxLog);

      const gridSvg = ticks
        .map(
          (t) =>
            '<line x1="' + xOf(t).toFixed(1) + '" y1="' + padT + '" x2="' + xOf(t).toFixed(1) + '" y2="' + (H - padB) + '" stroke="' + (t === limit ? "#f43f5e" : "rgba(148,163,184,0.14)") + '" stroke-dasharray="' + (t === limit ? "4,3" : "2,3") + '" stroke-opacity="' + (t === limit ? "0.78" : "1") + '"/>' +
            '<text x="' + xOf(t).toFixed(1) + '" y="' + (H - padB + 16) + '" text-anchor="middle" fill="' + (t === limit ? "#fda4af" : "#94a3b8") + '" font-size="9.5" font-family="JetBrains Mono, monospace">' + t + "L</text>",
        )
        .join("");

      const rowsSvg = codeFiles
        .map((f, i) => {
          const hd = f.healthDelta;
          const y = padT + i * rowH + rowH / 2;
          const x1 = xOf(hd.maxFnLinesBefore || hd.maxFnLinesAfter);
          const x2 = xOf(hd.maxFnLinesAfter);
          const col = hd.maxFnLinesAfter > limit ? "#f97316" : "#10b981";
          const tip = f.path + " | Max fn lines: " + hd.maxFnLinesBefore + " → " + hd.maxFnLinesAfter + " (TigerStyle limit " + limit + "L) | Cognitive complexity: " + hd.complexityBefore + " → " + hd.complexityAfter;
          return (
            '<g data-tip="' + esc(tip) + '">' +
            '<text x="' + (padL - 8) + '" y="' + (y + 4) + '" text-anchor="end" fill="#cbd5e1" font-size="10.2" font-family="JetBrains Mono, monospace">' + esc(trunc(f.basename, 23)) + "</text>" +
            '<line x1="' + x1.toFixed(1) + '" y1="' + y + '" x2="' + x2.toFixed(1) + '" y2="' + y + '" stroke="' + col + '" stroke-width="2.3"/>' +
            '<circle cx="' + x1.toFixed(1) + '" cy="' + y + '" r="3.4" fill="#64748b"/>' +
            '<circle cx="' + x2.toFixed(1) + '" cy="' + y + '" r="4.5" fill="' + col + '"/>' +
            '<text x="' + (W - 4) + '" y="' + (y + 4) + '" text-anchor="end" fill="' + col + '" font-size="10.2" font-family="JetBrains Mono, monospace">' + hd.maxFnLinesAfter + "L</text>" +
            "</g>"
          );
        })
        .join("");

      wrap.innerHTML =
        '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Before and after max function length log-scale chart">' +
        gridSvg +
        '<text x="' + xLim.toFixed(1) + '" y="14" text-anchor="middle" fill="#fda4af" font-size="10" font-weight="600" font-family="JetBrains Mono, monospace">TigerStyle ' + limit + "L</text>" +
        rowsSvg + "</svg>" +
        '<div class="svg-legend"><span class="svg-legend-item"><span class="svg-legend-swatch" style="background:#64748b"></span>Before</span><span class="svg-legend-item"><span class="svg-legend-swatch" style="background:#10b981"></span>After (&le;' + limit + 'L)</span><span class="svg-legend-item"><span class="svg-legend-swatch" style="background:#f97316"></span>After (&gt;' + limit + "L · log scale)</span></div>";
    }

    // Safety & Allocator Scorecard
    const files = T.files || [];
    const sum = (fn) => files.reduce((s, f) => s + fn(f), 0);
    const metrics = [
      { label: "Forbidden Safety Hits Added", val: sum((f) => f.healthDelta?.forbiddenAddedCount || 0), good: (v) => v === 0 },
      { label: "Net Cognitive Complexity Δ", val: sum((f) => f.healthDelta?.complexityDelta || 0), signed: true, good: (v) => v <= 15 },
      { label: "Net Runtime Assertions Δ", val: sum((f) => f.healthDelta?.assertionDelta || 0), signed: true, good: (v) => v >= 0 },
      { label: "Private Import Aliases Added", val: sum((f) => Math.max(0, f.healthDelta?.privateAliasDelta || 0)), good: (v) => v === 0 },
      { label: "Long Lines (>120c) Net Δ", val: sum((f) => f.healthDelta?.longLinesDelta || 0), signed: true, good: (v) => v <= 0 },
      { label: "Allocator Cleanup Warnings", val: files.filter((f) => f.allocatorSignals?.flagged).length, good: (v) => v === 0 },
    ];
    $("#safety-scorecard-box").innerHTML = metrics
      .map((m) => {
        const str = m.signed && m.val > 0 ? "+" + m.val : String(m.val);
        const ok = m.good(m.val);
        return (
          '<div style="display:flex;justify-content:space-between;align-items:center;padding:9px 12px;border-radius:8px;background:var(--bg-card);border:1px solid var(--border);margin-bottom:8px;">' +
          '<span style="font-size:13px;color:var(--text)">' + esc(m.label) + "</span>" +
          '<span class="pill ' + (ok ? "pill-emerald" : "pill-orange") + '">' + esc(str) + "</span>" +
          "</div>"
        );
      })
      .join("");
  }

  /* -----------------------------------------------------------------------
     CHAPTER 05: BEHAVIORAL HOTSPOTS & CO-CHANGE COUPLING
     ----------------------------------------------------------------------- */
  function renderHotspotsSection() {
    const hotspotRaw = (T.files || []).filter((f) => f.healthDelta || f.history?.churnCommits > 0).slice(0, 24);
    const shortMap = buildShortPathMap(hotspotRaw.map((f) => f.path));
    const pts = hotspotRaw.map((f) => ({
      path: f.path,
      label: shortMap.get(f.path) || f.basename,
      churn: f.history?.churnCommits || 0,
      complexity: f.healthDelta?.complexityAfter || Math.round(f.changedLines / 4),
      changed: f.changedLines,
      color: f.color,
      author: f.history?.topAuthor || "new",
    }));

    const wrap = $("#hotspot-quadrant-svg");
    if (pts.length === 0) {
      wrap.innerHTML = '<p class="panel-sub">Insufficient commit history to plot behavioral hotspots.</p>';
    } else {
      const W = 540, H = 300, padL = 52, padR = 26, padT = 26, padB = 40;
      const plotW = W - padL - padR, plotH = H - padT - padB;
      const maxChurn = Math.max(8, ...pts.map((p) => p.churn)) * 1.18;
      const maxComp = Math.max(40, ...pts.map((p) => p.complexity)) * 1.18;
      const xOf = (c) => padL + (c / maxChurn) * plotW;
      const yOf = (k) => padT + plotH - (k / maxComp) * plotH;
      const midX = xOf(maxChurn * 0.45);
      const midY = yOf(maxComp * 0.45);

      // 2D bounding-box collision avoider: label top high-impact points cleanly with zero overlap
      const placedBoxes = [];
      const overlaps = (box) =>
        box.x < padL ||
        box.x + box.w > W - 6 ||
        box.y < padT ||
        box.y + box.h > H - padB ||
        placedBoxes.some((b) => !(box.x + box.w + 4 < b.x || b.x + b.w + 4 < box.x || box.y + box.h + 2 < b.y || b.y + b.h + 2 < box.y));

      const scored = pts
        .map((p) => ({
          ...p,
          cx: xOf(p.churn),
          cy: yOf(p.complexity),
          r: Math.max(5, Math.min(16, 4 + Math.sqrt(p.changed) * 0.58)),
          priority: p.churn * 12 + p.complexity * 1.2 + Math.sqrt(p.changed) * 4,
        }))
        .sort((a, b) => b.priority - a.priority);

      const labelMap = new Map();
      let labelsPlaced = 0;
      for (const p of scored) {
        if (labelsPlaced >= 7) break;
        const txt = trunc(p.label, 18);
        const lw = txt.length * 5.8 + 4;
        const lh = 12;
        const candidates = [
          { x: p.cx + p.r + 5, y: p.cy - 5, anchor: "start", tx: p.cx + p.r + 5, ty: p.cy + 3 },
          { x: p.cx - lw / 2, y: p.cy - p.r - 14, anchor: "middle", tx: p.cx, ty: p.cy - p.r - 4 },
          { x: p.cx - p.r - lw - 5, y: p.cy - 5, anchor: "end", tx: p.cx - p.r - 5, ty: p.cy + 3 },
          { x: p.cx - lw / 2, y: p.cy + p.r + 3, anchor: "middle", tx: p.cx, ty: p.cy + p.r + 12 },
        ];
        for (const c of candidates) {
          const box = { x: c.x, y: c.y, w: lw, h: lh };
          if (!overlaps(box)) {
            placedBoxes.push(box);
            labelMap.set(p.path, { txt, anchor: c.anchor, tx: c.tx, ty: c.ty });
            labelsPlaced += 1;
            break;
          }
        }
      }

      const bubbles = scored
        .reverse()
        .map((p) => {
          const lbl = labelMap.get(p.path);
          const tip = p.path + " | Churn: " + p.churn + " commits | Complexity: " + p.complexity + " | Diff: " + p.changed + " lines | Top owner: " + p.author;
          return (
            '<g data-tip="' + esc(tip) + '" class="jump-diff-btn" data-file="' + esc(p.path) + '" style="cursor:pointer;">' +
            '<circle cx="' + p.cx.toFixed(1) + '" cy="' + p.cy.toFixed(1) + '" r="' + p.r.toFixed(1) + '" fill="' + esc(p.color) + '" fill-opacity="0.68" stroke="#fff" stroke-opacity="0.7" stroke-width="1.2"/>' +
            (lbl ? '<text x="' + lbl.tx.toFixed(1) + '" y="' + lbl.ty.toFixed(1) + '" text-anchor="' + lbl.anchor + '" fill="#e2e8f0" font-size="9.5" font-family="JetBrains Mono, monospace">' + esc(lbl.txt) + "</text>" : "") +
            "</g>"
          );
        })
        .join("");

      wrap.innerHTML =
        '<svg viewBox="0 0 ' + W + " " + H + '" width="100%" role="img" aria-label="Behavioral hotspot quadrant scatter plot">' +
        '<rect x="' + midX.toFixed(1) + '" y="' + padT + '" width="' + (W - padR - midX).toFixed(1) + '" height="' + (midY - padT).toFixed(1) + '" fill="rgba(244,63,94,0.08)" rx="4"/>' +
        '<text x="' + (W - padR - 6) + '" y="' + (padT + 14) + '" text-anchor="end" fill="#fda4af" font-size="10" font-weight="600">HOTSPOT DANGER ZONE</text>' +
        '<line x1="' + padL + '" y1="' + (H - padB) + '" x2="' + (W - padR) + '" y2="' + (H - padB) + '" stroke="rgba(148,163,184,0.35)"/>' +
        '<line x1="' + padL + '" y1="' + padT + '" x2="' + padL + '" y2="' + (H - padB) + '" stroke="rgba(148,163,184,0.35)"/>' +
        '<line x1="' + midX.toFixed(1) + '" y1="' + padT + '" x2="' + midX.toFixed(1) + '" y2="' + (H - padB) + '" stroke="rgba(148,163,184,0.18)" stroke-dasharray="3,3"/>' +
        '<line x1="' + padL + '" y1="' + midY.toFixed(1) + '" x2="' + (W - padR) + '" y2="' + midY.toFixed(1) + '" stroke="rgba(148,163,184,0.18)" stroke-dasharray="3,3"/>' +
        '<text x="' + (padL + plotW / 2) + '" y="' + (H - 8) + '" text-anchor="middle" fill="#94a3b8" font-size="10.5" font-family="JetBrains Mono, monospace">Historical Commit Churn (last ' + T.history.analyzedCommits + ' commits) &rarr;</text>' +
        '<text x="14" y="' + (padT + plotH / 2) + '" text-anchor="middle" fill="#94a3b8" font-size="10.5" font-family="JetBrains Mono, monospace" transform="rotate(-90 14 ' + (padT + plotH / 2) + ')">Complexity &rarr;</text>' +
        bubbles + "</svg>";

      const busHost = $("#hotspot-ownership-strip");
      if (busHost) {
        const withHist = (T.files || []).filter((f) => (f.history?.churnCommits || 0) > 0);
        const singleOwner = withHist.filter((f) => (f.history?.distinctAuthors || 0) <= 1).length;
        const sharedOwner = withHist.length - singleOwner;
        const topHot = scored[0];
        busHost.innerHTML =
          '<div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;font-size:11.5px;color:var(--text-muted);">' +
          '<span class="pill ' + (singleOwner > sharedOwner && withHist.length >= 3 ? "pill-amber" : "pill-sky") + '">Bus-Factor: ' + singleOwner + " single-author / " + sharedOwner + " shared</span>" +
          (topHot ? '<span class="mono">Hottest file: <code>' + esc(topHot.label) + "</code> (" + topHot.churn + " commits, owner: " + esc(topHot.author) + ")</span>" : "") +
          "</div>";
      }
    }

    const missing = T.history.missingCoupledFiles || [];
    const included = T.history.includedCoupledFiles || [];
    $("#coupling-badges").innerHTML =
      '<span class="pill ' + (missing.length ? "pill-amber" : "pill-emerald") + '">' + missing.length + " possibly missed</span>" +
      '<span class="pill pill-sky">' + included.length + " co-updated</span>";

    let cHtml = "";
    if (missing.length > 0) {
      cHtml += '<div class="mono" style="font-size:11px;color:#fde047;text-transform:uppercase;margin-bottom:8px;">Historically Coupled &mdash; Not Updated in This Changeset</div>';
      cHtml += missing
        .slice(0, 6)
        .map(
          (m) =>
            '<div style="padding:8px 11px;border-radius:7px;background:var(--bg-card);border:1px solid rgba(250,204,21,0.28);margin-bottom:7px;font-size:12px;">' +
            '<div style="display:flex;justify-content:space-between;gap:8px;flex-wrap:wrap;"><span><code>' + esc(m.source) + "</code> &harr; <strong><code>" + esc(m.peer) + "</code></strong></span>" +
            '<span class="pill pill-amber">' + Math.round(m.confidence * 100) + "% (" + m.coChangeCount + "/" + m.sourceCommits + ")</span></div></div>",
        )
        .join("");
    }
    if (included.length > 0) {
      cHtml += '<div class="mono" style="font-size:11px;color:#6ee7b7;text-transform:uppercase;margin:10px 0 8px;">Co-Updated Together &check;</div>';
      cHtml += included
        .slice(0, 5)
        .map(
          (m) =>
            '<div style="padding:7px 11px;border-radius:7px;background:var(--bg-card);border:1px solid var(--border);margin-bottom:6px;font-size:12px;display:flex;justify-content:space-between;gap:8px;">' +
            "<span><code>" + esc(m.source) + "</code> + <code>" + esc(m.peer) + "</code></span>" +
            '<span class="pill pill-emerald">' + Math.round(m.confidence * 100) + "%</span></div>",
        )
        .join("");
    }
    if (!cHtml) {
      cHtml = '<p class="panel-sub">No strong temporal co-change coupling pairs (&ge;45% over &ge;3 commits) detected for these files.</p>';
    }
    $("#coupling-panel-body").innerHTML = cHtml;
  }

  /* -----------------------------------------------------------------------
     CHAPTER 06: MULTI-LENS SPECIALIST FINDINGS
     ----------------------------------------------------------------------- */
  function renderFindingsSection() {
    const all = N.findings || [];
    const sevs = ["all", "blocker", "high", "medium", "low", "praise"];
    const sevCounts = { all: all.length };
    const lensCounts = { all: all.length };
    for (const f of all) {
      sevCounts[f.severity] = (sevCounts[f.severity] || 0) + 1;
      lensCounts[f.lens] = (lensCounts[f.lens] || 0) + 1;
    }

    $("#finding-sev-filters").innerHTML =
      '<span class="mono" style="font-size:11px;color:var(--text-dim);margin-right:4px;">SEVERITY:</span>' +
      sevs
        .filter((s) => s === "all" || (sevCounts[s] || 0) > 0)
        .map(
          (s) =>
            '<button type="button" class="filter-pill ' + (state.findingSev === s ? "active" : "") + '" data-fsev="' + s + '">' +
            esc(s === "praise" ? "Wins / Praise" : s.toUpperCase()) + " (" + (sevCounts[s] || 0) + ")</button>",
        )
        .join("");

    const activeLenses = ["all", ...Object.keys(lensCounts).filter((k) => k !== "all")];
    $("#finding-lens-filters").innerHTML =
      '<span class="mono" style="font-size:11px;color:var(--text-dim);margin-right:4px;">LENS:</span>' +
      activeLenses
        .map(
          (l) =>
            '<button type="button" class="filter-pill ' + (state.findingLens === l ? "active" : "") + '" data-flens="' + esc(l) + '">' +
            esc(l === "all" ? "All Lenses" : l) + " (" + (lensCounts[l] || 0) + ")</button>",
        )
        .join("");

    $$("[data-fsev]").forEach((b) =>
      b.addEventListener("click", () => {
        state.findingSev = b.getAttribute("data-fsev");
        renderFindingsSection();
      }),
    );
    $$("[data-flens]").forEach((b) =>
      b.addEventListener("click", () => {
        state.findingLens = b.getAttribute("data-flens");
        renderFindingsSection();
      }),
    );

    const visible = all.filter(
      (f) => (state.findingSev === "all" || f.severity === state.findingSev) && (state.findingLens === "all" || f.lens === state.findingLens),
    );

    if (visible.length === 0) {
      $("#finding-list").innerHTML = '<div class="panel"><p class="panel-sub">No findings match the current filter.</p></div>';
      return;
    }

    const sevPill = (s) =>
      s === "blocker" ? "pill-danger" : s === "high" ? "pill-orange" : s === "medium" ? "pill-amber" : s === "praise" ? "pill-emerald" : "pill-sky";

    $("#finding-list").innerHTML = visible
      .map(
        (f) =>
          '<article class="finding-card sev-' + esc(f.severity) + '">' +
          '<div class="finding-head">' +
          '<h3 class="finding-title">' + mdInline(f.title) + "</h3>" +
          '<div class="finding-meta">' +
          '<span class="pill ' + sevPill(f.severity) + '">' + esc(f.severity === "praise" ? "WIN" : f.severity.toUpperCase()) + "</span>" +
          '<span class="pill pill-purple">' + esc(f.lensTitle || f.lens) + "</span>" +
          '<span class="pill pill-muted">' + esc(f.verifiedBy || "audit") + "</span>" +
          "</div></div>" +
          '<p class="finding-body">' + mdInline(f.explanation) + "</p>" +
          (f.firstTimeContext
            ? '<div class="finding-newcomer first-time-only"><strong>First-Time Context:</strong> ' + mdInline(f.firstTimeContext) + "</div>"
            : "") +
          (f.remediation
            ? '<p class="finding-body" style="color:var(--text-muted);font-size:12.5px;"><strong>Action:</strong> ' + mdInline(f.remediation) + "</p>"
            : "") +
          '<div class="finding-footer">' +
          '<div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;">' +
          (f.file && fileMap.has(f.file)
            ? '<button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(f.file) + '" data-line="' + (f.line || 1) + '">Jump to ' + esc(f.file) + ":" + f.line + " &rarr;</button>"
            : '<span class="mono" style="color:var(--text-dim)">' + esc(f.file || "") + "</span>") +
          (f.grounding === "exact-hunk-line"
            ? '<span class="pill pill-emerald" data-tip="Anchored directly to a verified line inside this diff">diff-grounded</span>'
            : f.grounding === "nearest-hunk-adjusted"
              ? '<span class="pill pill-sky" data-tip="Line snapped to the nearest changed hunk in this file">hunk-anchored</span>'
              : "") +
          "</div>" +
          (f.verificationCommand
            ? '<button type="button" class="cmd-chip copy-cmd-btn" data-cmd="' + esc(f.verificationCommand) + '" title="Copy command">$ ' + esc(f.verificationCommand) + "</button>"
            : "") +
          "</div></article>",
      )
      .join("");
  }

  /* -----------------------------------------------------------------------
     CHAPTER 07: GUIDED CHANGESET WALKTHROUGH TOUR
     ----------------------------------------------------------------------- */
  function renderTourSection() {
    const steps = N.tourSteps || [];
    if (steps.length === 0) {
      $("#tour-stepper").innerHTML = "";
      $("#tour-card").innerHTML = '<p class="panel-sub">No walkthrough steps available.</p>';
      return;
    }
    if (state.tourIdx >= steps.length) state.tourIdx = 0;
    const step = steps[state.tourIdx];
    const isRev = state.reviewedSteps.has(step.id);

    const progWrap = $("#tour-progress-wrap");
    if (progWrap) {
      const pct = steps.length ? Math.round((state.reviewedSteps.size / steps.length) * 100) : 0;
      const totalFiles = (T.files || []).length;
      const totalChks = (N.verificationChecklist || []).length;
      progWrap.innerHTML =
        '<span class="mono" style="color:#fff;font-weight:600;">Review Progress: ' + pct + "%</span>" +
        '<div class="tour-progress-track"><div class="tour-progress-fill" style="width:' + pct + '%;"></div></div>' +
        '<span class="mono">' + state.reviewedSteps.size + "/" + steps.length + " steps &middot; " + state.reviewedFiles.size + "/" + totalFiles + " files &middot; " + state.checkedItems.size + "/" + totalChks + " checks</span>";
    }

    $("#tour-stepper").innerHTML = steps
      .map((s, idx) => {
        const done = state.reviewedSteps.has(s.id);
        return (
          '<button type="button" class="tour-step-pill ' + (idx === state.tourIdx ? "active " : "") + (done ? "reviewed" : "") + '" data-tidx="' + idx + '">' +
          '<span class="tour-step-num">' + (done ? "✓" : String(s.order).padStart(2, "0")) + "</span>" +
          "<span>" + esc(s.title.slice(0, 32)) + "</span>" +
          '<span class="mono" style="font-size:10.5px;color:var(--text-dim)">' + s.files.length + "f</span>" +
          "</button>"
        );
      })
      .join("");

    $$("[data-tidx]", $("#tour-stepper")).forEach((b) =>
      b.addEventListener("click", () => {
        state.tourIdx = Number(b.getAttribute("data-tidx"));
        renderTourSection();
      }),
    );

    const previewDiffs = step.files
      .slice(0, 3)
      .map((fp) => fileMap.get(fp))
      .filter(Boolean)
      .map((f) => renderFileDiffCard(f, { maxHunks: 2, compact: true }))
      .join("");

    $("#tour-card").innerHTML =
      '<div style="display:flex;justify-content:space-between;align-items:flex-start;gap:12px;flex-wrap:wrap;margin-bottom:14px;">' +
      "<div>" +
      '<div class="mono" style="font-size:11px;color:var(--accent);text-transform:uppercase;letter-spacing:0.06em;">Step ' + step.order + " of " + steps.length + " &middot; " + esc(step.stageTitle) + " &middot; ~" + step.estimatedMinutes + " min</div>" +
      '<h3 style="margin:4px 0 0;font-size:19px;color:#fff;">' + esc(step.title) + "</h3>" +
      "</div>" +
      '<div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;">' +
      '<span class="pill ' + (step.importance === "critical" ? "pill-orange" : step.importance === "verification" ? "pill-emerald" : "pill-sky") + '">' + esc(step.importance.toUpperCase()) + "</span>" +
      '<button type="button" class="hdr-btn copy-link-btn" data-perm-step="' + step.order + '" title="Copy shareable link to this walkthrough step">Copy Link</button>' +
      '<button type="button" class="hdr-btn" id="tour-mark-reviewed">' + (isRev ? "✓ Step Reviewed" : "Mark Step Reviewed") + "</button>" +
      "</div></div>" +
      '<div class="first-time-callout" style="margin-bottom:12px;">' +
      "<h4>Why These Files Exist &amp; What Changed</h4>" +
      "<p>" + mdInlineWithGlossary(step.firstTimeExplanation) + "</p>" +
      "</div>" +
      '<p style="font-size:13.5px;color:#cbd5e1;margin:0 0 12px;"><strong>Technical Walkthrough:</strong> ' + mdInlineWithGlossary(step.technicalWalkthrough) + "</p>" +
      (step.watchOutFor?.length
        ? '<div style="padding:11px 14px;border-radius:8px;background:var(--bg-card);border:1px solid var(--border);margin-bottom:14px;"><div class="mono" style="font-size:11px;color:#fde047;text-transform:uppercase;margin-bottom:5px;">Watch Out For</div><ul style="margin:0;padding-left:18px;font-size:13px;color:var(--text-muted);">' +
          step.watchOutFor.map((w) => "<li>" + mdInline(w) + "</li>").join("") + "</ul></div>"
        : "") +
      '<div style="display:flex;flex-wrap:wrap;gap:6px;margin-bottom:14px;">' +
      step.files
        .map((fp) => {
          const fi = fileMap.get(fp);
          return '<button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(fp) + '">' + esc(fp) + (fi ? ' <span class="add-num">+' + fi.additions + '</span>/<span class="del-num">-' + fi.deletions + "</span>" : "") + "</button>";
        })
        .join("") +
      "</div>" +
      previewDiffs +
      '<div class="tour-nav-bar">' +
      '<button type="button" class="hdr-btn" id="tour-prev-btn"' + (state.tourIdx === 0 ? " disabled" : "") + ">&larr; Previous Step (K)</button>" +
      '<span class="mono" style="font-size:12px;color:var(--text-dim);">' + state.reviewedSteps.size + " / " + steps.length + " steps reviewed</span>" +
      '<button type="button" class="cta-primary" id="tour-next-btn">' + (state.tourIdx < steps.length - 1 ? "Next Step (J) &rarr;" : "Proceed to Sign-Off &rarr;") + "</button>" +
      "</div>";

    $("#tour-mark-reviewed")?.addEventListener("click", () => {
      if (state.reviewedSteps.has(step.id)) state.reviewedSteps.delete(step.id);
      else state.reviewedSteps.add(step.id);
      saveLocalState({ reviewedSteps: [...state.reviewedSteps] });
      renderTourSection();
      renderReadingPath();
    });
    $("#tour-prev-btn")?.addEventListener("click", () => {
      if (state.tourIdx > 0) {
        state.tourIdx -= 1;
        renderTourSection();
      }
    });
    $("#tour-next-btn")?.addEventListener("click", () => {
      if (state.tourIdx < steps.length - 1) {
        state.reviewedSteps.add(step.id);
        saveLocalState({ reviewedSteps: [...state.reviewedSteps] });
        state.tourIdx += 1;
        renderTourSection();
        renderReadingPath();
      } else {
        $("#verification")?.scrollIntoView({ behavior: "smooth" });
      }
    });
  }

  /* -----------------------------------------------------------------------
     CHAPTER 08: INTERACTIVE FULL DIFF EXPLORER (UNIFIED & SPLIT)
     ----------------------------------------------------------------------- */
  function renderFileDiffCard(file, { maxHunks = 999, compact = false } = {}) {
    const fileFindings = findingsByFile.get(file.path) || [];
    const byLine = new Map();
    for (const fn of fileFindings) {
      const ln = fn.line || 1;
      const arr = byLine.get(ln) || [];
      arr.push(fn);
      byLine.set(ln, arr);
    }

    const hunks = (file.hunks || []).slice(0, maxHunks);
    let bodyHtml = "";
    if (file.isBinary) {
      bodyHtml = '<div style="padding:16px;color:var(--text-muted);font-size:13px;">Binary file modified.</div>';
    } else if (hunks.length === 0) {
      bodyHtml = '<div style="padding:16px;color:var(--text-muted);font-size:13px;">No textual hunks (mode change, rename, or empty file).</div>';
    } else if (state.diffMode === "split" && !compact) {
      const rows = [];
      for (const h of hunks) {
        rows.push('<tr class="diff-row-hunk"><td colspan="4">@@ -' + h.oldStart + "," + h.oldCount + " +" + h.newStart + "," + h.newCount + " @@ " + esc(h.header) + "</td></tr>");
        const lines = h.lines || [];
        let i = 0;
        while (i < lines.length) {
          const cur = lines[i];
          if (cur.type === "ctx") {
            const hl = highlightLine(cur.text, file.language);
            const permAttr = cur.newLine ? ' data-perm-file="' + esc(file.path) + '" data-perm-line="' + cur.newLine + '" title="Click to copy permalink to L' + cur.newLine + '"' : "";
            rows.push('<tr data-old-line="' + (cur.oldLine ?? "") + '" data-new-line="' + (cur.newLine ?? "") + '"><td class="diff-ln">' + (cur.oldLine ?? "") + '</td><td class="diff-code" style="width:50%">' + hl + '</td><td class="diff-ln"' + permAttr + ">" + (cur.newLine ?? "") + '</td><td class="diff-code" style="width:50%">' + hl + "</td></tr>");
            i += 1;
          } else {
            const dels = [];
            const adds = [];
            while (i < lines.length && lines[i].type === "del") dels.push(lines[i++]);
            while (i < lines.length && lines[i].type === "add") adds.push(lines[i++]);
            const maxLen = Math.max(dels.length, adds.length);
            for (let k = 0; k < maxLen; k += 1) {
              const d = dels[k];
              const a = adds[k];
              const permAttr = a && a.newLine ? ' data-perm-file="' + esc(file.path) + '" data-perm-line="' + a.newLine + '" title="Click to copy permalink to L' + a.newLine + '"' : "";
              rows.push(
                '<tr data-old-line="' + (d ? d.oldLine : "") + '" data-new-line="' + (a ? a.newLine : "") + '">' +
                '<td class="diff-ln ' + (d ? "diff-row-del" : "") + '">' + (d ? d.oldLine : "") + "</td>" +
                '<td class="diff-code ' + (d ? "diff-row-del" : "") + '" style="width:50%">' + (d ? highlightLine(d.text, file.language) : "") + "</td>" +
                '<td class="diff-ln ' + (a ? "diff-row-add" : "") + '"' + permAttr + ">" + (a ? a.newLine : "") + "</td>" +
                '<td class="diff-code ' + (a ? "diff-row-add" : "") + '" style="width:50%">' + (a ? highlightLine(a.text, file.language) : "") + "</td>" +
                "</tr>",
              );
            }
          }
        }
      }
      bodyHtml = '<div class="table-wrap"><table class="diff-code-table"><tbody>' + rows.join("") + "</tbody></table></div>";
    } else {
      const rows = [];
      for (const h of hunks) {
        rows.push('<tr class="diff-row-hunk"><td colspan="3">@@ -' + h.oldStart + "," + h.oldCount + " +" + h.newStart + "," + h.newCount + " @@ " + esc(h.header) + "</td></tr>");
        for (const ln of h.lines || []) {
          const cls = ln.type === "add" ? "diff-row-add" : ln.type === "del" ? "diff-row-del" : "";
          const prefix = ln.type === "add" ? "+" : ln.type === "del" ? "-" : " ";
          const permAttr = ln.newLine ? ' data-perm-file="' + esc(file.path) + '" data-perm-line="' + ln.newLine + '" title="Click to copy permalink to L' + ln.newLine + '"' : "";
          rows.push(
            '<tr class="' + cls + '" data-old-line="' + (ln.oldLine ?? "") + '" data-new-line="' + (ln.newLine ?? "") + '">' +
            '<td class="diff-ln">' + (ln.oldLine ?? "") + "</td>" +
            '<td class="diff-ln"' + permAttr + ">" + (ln.newLine ?? "") + "</td>" +
            '<td class="diff-code">' + prefix + highlightLine(ln.text, file.language) + "</td>" +
            "</tr>",
          );
          if (ln.newLine && byLine.has(ln.newLine)) {
            for (const fn of byLine.get(ln.newLine)) {
              rows.push(
                '<tr><td colspan="3" class="diff-inline-finding"><strong>[' + esc(fn.severity.toUpperCase()) + " · " + esc(fn.lensTitle) + "]</strong> " + mdInline(fn.title) + " &mdash; " + mdInline(fn.explanation) + "</td></tr>",
              );
            }
          }
        }
      }
      bodyHtml = '<div class="table-wrap"><table class="diff-code-table"><tbody>' + rows.join("") + "</tbody></table></div>";
    }

    const truncNote =
      file.hunksTruncated || (file.hunks || []).length > maxHunks
        ? '<div style="padding:8px 14px;background:var(--bg-card);border-top:1px solid var(--border);font-size:12px;color:var(--text-dim);">Showing excerpt (' + hunks.length + "/" + (file.hunks || []).length + ' hunks). <button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(file.path) + '">Open full diff</button></div>'
        : "";

    let fnStripHtml = "";
    const fc = file.functionChanges;
    if (!compact && fc && (fc.items || []).length > 0) {
      const nameCounts = new Map();
      for (const fn of fc.items) nameCounts.set(fn.name, (nameCounts.get(fn.name) || 0) + 1);
      const chips = fc.items
        .slice(0, 10)
        .map((fn) => {
          const cls = fn.status === "added" ? "fn-chip-add" : fn.status === "removed" ? "fn-chip-rem" : "fn-chip-mod";
          const sym = fn.status === "added" ? "+" : fn.status === "removed" ? "-" : "~";
          const dispName = (nameCounts.get(fn.name) || 0) > 1 && fn.startLine ? fn.name + ":L" + fn.startLine : fn.name;
          const lenStr =
            fn.status === "added"
              ? fn.linesAfter + "L"
              : fn.status === "removed"
                ? "-" + fn.linesBefore + "L"
                : fn.linesDelta === 0
                  ? fn.linesAfter + "L"
                  : (fn.linesDelta > 0 ? "+" : "") + fn.linesDelta + "L";
          const tip = fn.name + " (L" + (fn.startLine || 1) + ", " + fn.status + "): " + fn.linesBefore + "L -> " + fn.linesAfter + "L, complexity Δ " + (fn.complexityDelta > 0 ? "+" : "") + fn.complexityDelta + " (click to jump)";
          return (
            '<button type="button" class="fn-chip ' + cls + ' jump-diff-btn" data-file="' + esc(file.path) + '" data-line="' + (fn.startLine || 1) + '" data-tip="' + esc(tip) + '">' +
            sym + esc(dispName) + ' <span style="opacity:0.75">(' + esc(lenStr) + ")</span></button>"
          );
        })
        .join("");
      fnStripHtml =
        '<div class="fn-delta-strip">' +
        '<span class="mono" style="font-size:10.5px;color:var(--text-dim);text-transform:uppercase;">Functions: +' + fc.addedCount + " / ~" + fc.modifiedCount + " / -" + fc.removedCount + "</span>" +
        chips +
        (fc.items.length > 10 ? '<span class="pill pill-muted">+' + (fc.items.length - 10) + " more</span>" : "") +
        "</div>";
    }

    return (
      '<div class="diff-viewer-card">' +
      '<div class="diff-viewer-head">' +
      '<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">' +
      '<span class="pill ' + (file.status === "A" ? "pill-emerald" : file.status === "D" ? "pill-danger" : "pill-orange") + '">' + esc(file.status) + "</span>" +
      '<code style="font-size:12.5px;color:#fff;">' + esc(file.path) + "</code>" +
      '<span class="pill pill-muted">' + esc(file.subsystemTitle) + "</span>" +
      "</div>" +
      '<div style="display:flex;align-items:center;gap:8px;font-family:var(--font-mono);font-size:12px;flex-wrap:wrap;">' +
      '<span class="add-num">+' + file.additions + '</span><span class="del-num">-' + file.deletions + "</span>" +
      '<button type="button" class="cmd-chip copy-link-btn" data-perm-file="' + esc(file.path) + '" title="Copy shareable deep-link URL to this file">Copy link</button>' +
      '<button type="button" class="cmd-chip copy-cmd-btn" data-cmd="' + esc(file.path) + '">Copy path</button>' +
      "</div></div>" +
      fnStripHtml +
      bodyHtml + truncNote + "</div>"
    );
  }

  function getScopedDiffFiles() {
    const q = state.diffFilter.trim().toLowerCase();
    const commitSet = getActiveCommitFileSet();
    const baseFiles = commitSet ? (T.files || []).filter((f) => commitSet.has(f.path)) : T.files || [];
    return baseFiles.filter(
      (f) => !q || f.path.toLowerCase().includes(q) || f.subsystemTitle.toLowerCase().includes(q),
    );
  }

  function renderDiffFileRow(f) {
    const rev = state.reviewedFiles.has(f.path);
    return (
      '<div class="diff-file-item ' + (state.activeDiffFile === f.path ? "active" : "") + '" data-dfile="' + esc(f.path) + '">' +
      '<span class="diff-file-name">' + (rev ? '<span style="color:#34d399">✓ </span>' : "") + esc(f.path) + "</span>" +
      '<span><span class="add-num">+' + f.additions + '</span>/<span class="del-num">-' + f.deletions + "</span></span>" +
      "</div>"
    );
  }

  function renderDiffExplorer() {
    const files = getScopedDiffFiles();
    const revInScope = files.filter((f) => state.reviewedFiles.has(f.path)).length;
    const progEl = $("#diff-sidebar-progress");
    if (progEl) progEl.textContent = revInScope + "/" + files.length + " ✓";

    if (state.diffGroupMode === "subsystem" && files.length > 0) {
      const bySub = new Map();
      for (const f of files) {
        const key = f.subsystemTitle || "Other";
        const arr = bySub.get(key) || [];
        arr.push(f);
        bySub.set(key, arr);
      }
      $("#diff-file-list").innerHTML = [...bySub.entries()]
        .map(([title, list]) => {
          const done = list.filter((x) => state.reviewedFiles.has(x.path)).length;
          return (
            '<div class="diff-group-hdr"><span>' + esc(trunc(title, 24)) + "</span><span>" + done + "/" + list.length + "</span></div>" +
            list.map(renderDiffFileRow).join("")
          );
        })
        .join("");
    } else {
      $("#diff-file-list").innerHTML = files.map(renderDiffFileRow).join("");
    }

    $$("[data-dfile]", $("#diff-file-list")).forEach((el) => {
      el.addEventListener("click", () => {
        state.activeDiffFile = el.getAttribute("data-dfile");
        renderDiffExplorer();
      });
    });

    const active = files.find((f) => f.path === state.activeDiffFile) || files[0] || null;
    if (!active) {
      $("#diff-active-summary").textContent = "No matching files.";
      $("#diff-viewer-host").innerHTML = "";
      return;
    }
    state.activeDiffFile = active.path;
    const rev = state.reviewedFiles.has(active.path);
    const remaining = files.length - revInScope;
    $("#diff-active-summary").textContent =
      active.path + " · " + active.language + " · " + (active.blast?.directCallersCount || 0) + " direct caller(s) · " +
      revInScope + "/" + files.length + (state.activeCommitSha ? " files in " + state.activeCommitSha + " reviewed" : " files reviewed");
    $("#toggle-file-reviewed-btn").textContent = rev ? "✓ File Reviewed" : "Mark File Reviewed";
    const nextBtn = $("#next-unreviewed-file-btn");
    if (nextBtn) {
      nextBtn.textContent = remaining > 0 ? "Next Unreviewed (" + remaining + ")" : "✓ All Reviewed";
      nextBtn.disabled = remaining === 0;
    }
    $("#diff-viewer-host").innerHTML = renderFileDiffCard(active);
  }

  function jumpToNextUnreviewedFile() {
    const files = getScopedDiffFiles();
    if (!files.length) return;
    const curIdx = files.findIndex((f) => f.path === state.activeDiffFile);
    for (let offset = 1; offset <= files.length; offset += 1) {
      const cand = files[(curIdx + offset) % files.length];
      if (!state.reviewedFiles.has(cand.path)) {
        state.activeDiffFile = cand.path;
        renderDiffExplorer();
        $("#diffs")?.scrollIntoView({ behavior: "smooth" });
        toast("Jumped to unreviewed file: " + cand.path.split("/").pop());
        return;
      }
    }
    toast("All " + files.length + " files in scope are marked reviewed!");
  }

  /* -----------------------------------------------------------------------
     CHAPTER 09: FORMAL VERIFICATION, CI CACHE WATERFALL & SIGN-OFF
     ----------------------------------------------------------------------- */
  function renderVerificationSection() {
    const f = T.formal || {};
    const smtPins = f.smtPinsTouched || [];
    const qualHits = f.qualificationHits || [];

    const modPins = smtPins.filter((p) => p.status === "function-modified");
    const pinChips = modPins.length > 0
      ? '<div style="display:flex;flex-wrap:wrap;gap:5px;margin-top:6px;">' +
        modPins.slice(0, 6).map((p) => '<button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(p.file) + '" data-line="' + (p.line || 1) + '">' + esc(p.functionName) + " (" + esc(p.file.split("/").pop()) + ":" + (p.line || 1) + ")</button>").join("") +
        (modPins.length > 6 ? '<span class="pill pill-muted">+' + (modPins.length - 6) + " more pins</span>" : "") +
        "</div>"
      : "";

    const formalRows = [
      {
        title: "Layer 1 — Lean 4 Reference Spec",
        status: f.lean ? (f.lean.zeroSorry ? "PASS (0 SORRY)" : "BLOCKED") : "N/A",
        pill: f.lean ? (f.lean.zeroSorry ? "pill-emerald" : "pill-danger") : "pill-muted",
        detail: f.lean
          ? f.lean.theoremCount + " theorems across " + f.lean.leanFiles + " files (" + f.lean.sorryCount + " sorry)" + ((f.lean.touchedLeanFiles || []).length ? " · updated: " + f.lean.touchedLeanFiles.slice(0, 3).map((x) => x.split("/").pop()).join(", ") : "")
          : "No Lean 4 directory configured",
      },
      {
        title: "Layer 2 — Dual-Solver SMT Model Pins",
        status: modPins.length > 0 ? modPins.length + " PIN(S) MODIFIED" : "CLEAN",
        pill: modPins.length > 0 ? "pill-orange" : "pill-emerald",
        detail: f.smtPinsTotal + " SHA-256 pinned functions" + (f.smtProofFilesTotal ? " across " + f.smtProofFilesTotal + " SMT-LIB2 proofs" : "") + " · " + smtPins.length + " touched (" + modPins.length + " bodies modified)",
        extraHtml: pinChips,
      },
      {
        title: "Layer 3 — ReleaseFast LLVM 22 IR Kernels",
        status: (f.llvmTouched || []).length > 0 ? "RE-VERIFY" : (f.llvmExportCount || 0) > 0 ? "UNCHANGED" : "N/A",
        pill: (f.llvmTouched || []).length > 0 ? "pill-amber" : "pill-emerald",
        detail: (f.llvmExportCount || 0) + " exported verification kernels" + ((f.llvmTouched || []).length ? " · touched: " + f.llvmTouched.join(", ") : ""),
      },
      {
        title: "Layer 4 — Zean Zig-AIR Verification",
        status: (f.zeanUnitsTotal || 0) > 0 ? f.zeanUnitsTotal + " UNITS" : "N/A",
        pill: (f.zeanTouched || []).length > 0 ? "pill-sky" : "pill-emerald",
        detail: (f.zeanUnitsTotal || 0) > 0 ? f.zeanUnitsTotal + " Zig-AIR proof unit(s)" + ((f.zeanTouched || []).length ? " · touched: " + f.zeanTouched.join(", ") : " · zero units modified") : "No verify/zean directory detected",
      },
      {
        title: "Native Coverage-Guided Fuzz Targets",
        status: (f.fuzzTargetsTotal || 0) + " TARGETS",
        pill: "pill-sky",
        detail: (f.touchedFuzzFiles || []).length + " fuzz file(s) touched in this changeset",
      },
    ];
    if ((f.qualificationTotal || 0) > 0) {
      formalRows.push({
        title: "Release Qualification Assertion Map",
        status: f.qualificationCovered + "/" + f.qualificationTotal,
        pill: qualHits.length > 0 ? "pill-amber" : "pill-emerald",
        detail: qualHits.length > 0 ? qualHits.length + " PRD qualification surface(s) touched: " + qualHits.slice(0, 3).map((q) => q.surfaceId).join(", ") : "No qualification surface assertions directly impacted",
      });
    }

    $("#formal-panel-body").innerHTML = formalRows
      .map(
        (r) =>
          '<div style="padding:10px 12px;border-radius:8px;background:var(--bg-card);border:1px solid var(--border);margin-bottom:8px;">' +
          '<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;margin-bottom:3px;"><strong style="font-size:13px;color:#fff">' + esc(r.title) + '</strong><span class="pill ' + r.pill + '">' + esc(r.status) + "</span></div>" +
          '<div style="font-size:12px;color:var(--text-muted)">' + esc(r.detail) + "</div>" + (r.extraHtml || "") + "</div>",
      )
      .join("");

    // CI Cache Waterfall
    const ci = T.governance.ciSummary;
    $("#ci-cache-badges").innerHTML =
      '<span class="pill pill-emerald">' + ci.cacheHitRatePct + "% cached</span>" +
      '<span class="pill pill-orange">' + ci.invalidated + " invalidated</span>";

    const invTargets = (T.governance.ciTargets || []).filter((t) => t.status === "invalidated");
    const cachedTargets = (T.governance.ciTargets || []).filter((t) => t.status === "cached");
    $("#ci-waterfall-body").innerHTML =
      '<div style="height:10px;border-radius:999px;background:rgba(148,163,184,0.14);overflow:hidden;display:flex;margin-bottom:12px;">' +
      '<div style="width:' + ci.cacheHitRatePct + '%;background:var(--emerald);" title="Cached targets"></div>' +
      '<div style="width:' + (100 - ci.cacheHitRatePct) + '%;background:var(--accent);" title="Invalidated targets"></div>' +
      "</div>" +
      '<div class="mono" style="font-size:11px;color:#fdba74;text-transform:uppercase;margin-bottom:6px;">Invalidated Targets (' + invTargets.length + ")</div>" +
      (invTargets.length === 0
        ? '<p class="panel-sub">All declared Smithers CI targets stay cached.</p>'
        : invTargets
            .slice(0, 12)
            .map(
              (t) =>
                '<div style="display:flex;justify-content:space-between;gap:8px;padding:6px 10px;border-radius:6px;background:var(--bg-card);border:1px solid rgba(249,115,22,0.25);margin-bottom:5px;font-size:12px;" data-tip="' + esc(t.summary + " | Triggered by: " + (t.triggeredBy || []).join(", ")) + '">' +
                "<code>" + esc(t.label) + '</code><span class="mono" style="color:var(--text-dim)">' + esc(t.tier) + " &middot; " + t.triggerCount + " src</span></div>",
            )
            .join("")) +
      '<div class="mono" style="font-size:11px;color:#6ee7b7;text-transform:uppercase;margin:10px 0 4px;">Cache-Replayed Targets (' + cachedTargets.length + ")</div>" +
      '<div style="font-size:11.5px;color:var(--text-dim);font-family:var(--font-mono);line-height:1.6;">' +
      cachedTargets.slice(0, 14).map((t) => esc(t.label)).join(" &middot; ") +
      (cachedTargets.length > 14 ? " &middot; +" + (cachedTargets.length - 14) + " more" : "") +
      "</div>";

    // Checklist & Author Questions
    $("#checklist-body").innerHTML = (N.verificationChecklist || [])
      .map((item) => {
        const checked = state.checkedItems.has(item.id);
        return (
          '<label class="checklist-item ' + (checked ? "checked" : "") + '">' +
          '<input type="checkbox" data-chk="' + esc(item.id) + '" ' + (checked ? "checked" : "") + "/>" +
          '<div style="flex:1;">' +
          '<div style="display:flex;justify-content:space-between;gap:6px;flex-wrap:wrap;margin-bottom:3px;"><strong style="font-size:13px;color:#fff">' + esc(item.title) + '</strong><span class="pill ' + (item.priority === "required" ? "pill-orange" : "pill-sky") + '">' + esc(item.priority) + "</span></div>" +
          '<div style="font-size:12px;color:var(--text-muted);margin-bottom:5px;">' + esc(item.detail) + "</div>" +
          (item.command ? '<button type="button" class="cmd-chip copy-cmd-btn" data-cmd="' + esc(item.command) + '">$ ' + esc(item.command) + "</button>" : "") +
          "</div></label>"
        );
      })
      .join("");

    $$("[data-chk]", $("#checklist-body")).forEach((box) => {
      box.addEventListener("change", () => {
        const id = box.getAttribute("data-chk");
        if (box.checked) state.checkedItems.add(id);
        else state.checkedItems.delete(id);
        saveLocalState({ checkedItems: [...state.checkedItems] });
        renderVerificationSection();
        renderTourSection();
      });
    });

    $("#author-questions-body").innerHTML = (N.questionsForAuthor || [])
      .map(
        (q, i) =>
          '<div style="padding:11px 14px;border-radius:8px;background:var(--bg-card);border:1px solid var(--border);margin-bottom:8px;font-size:13px;color:#dbe4f0;">' +
          '<span class="mono" style="color:var(--sky);margin-right:6px;">Q' + (i + 1) + ".</span>" + mdInline(q) + "</div>",
      )
      .join("");
  }

  /* -----------------------------------------------------------------------
     DRAWER, SEARCH MODAL, TOOLTIPS, KEYBOARD SHORTCUTS & GLOBAL ACTIONS
     ----------------------------------------------------------------------- */
  function openDrawer(topic) {
    const body = $("#drawer-body");
    const title = $("#drawer-title");
    const topicLabels = {
      methodology: "Methodology, Provenance & Risk Formulas",
      provenance: "Changeset Provenance & Trust Boundary",
      onboarding: "First-Time Reader Onboarding Protocol",
      blast: "Static Import Graph & Blast Radius",
      performance: "Benchmark Invalidation & Footprint Protocol",
      health: "Uphill Lighthouse & TigerStyle Bounds",
      hotspots: "Behavioral Hotspots & Co-Change Coupling",
      findings: "Multi-Lens Review & False-Positive Policy",
      tour: "Comprehension-Ordered Walkthrough Tour",
      verification: "4-Layer Formal Proofs & Merge Policy",
    };
    const cmdRun = "node tools/changeset_review.mjs run --base " + T.vcs.base.shortSha + " --head " + T.vcs.head.shortSha;
    title.textContent = topicLabels[topic] || "Methodology, Provenance & Formulas";
    const riskRows = T.risk.axes
      .map(
        (a) =>
          '<tr><td style="font-weight:600;color:#fff;">' + esc(a.label) +
          '</td><td class="num" style="color:' + esc(a.color) + ';font-weight:600;">' + a.score + "/100</td>" +
          '<td class="num" style="color:var(--text-dim);">' + Math.round(a.weight * 100) + "%</td>" +
          '<td style="color:var(--text-muted);font-size:12px;">' + esc(a.factors[0]) + "</td></tr>",
      )
      .join("");
    const quickCmds = (C.onboarding?.quickStartCommands || []).slice(0, 2).map((q) => q.command);
    const reproLines = [cmdRun, ...(quickCmds.length ? quickCmds : ["sh .smithers/checks/fast-check.sh", "scripts/smthrs ci '//...'"])];
    const ver = N.verification || null;
    const groundingHtml = ver
      ? "<h4>AI Synthesis &amp; Evidence Grounding Audit</h4>" +
        "<p>Engine: <code>" + esc(N.engine.mode) + "</code> (<code>" + esc(N.engine.model) + "</code>, strategy: <code>" + esc(N.engine.strategy || "single") + "</code>)</p>" +
        "<p>LLM findings in: <strong>" + ver.llmFindingsIn + "</strong> &middot; Exact diff-line verified: <strong style=\"color:#6ee7b7\">" + ver.verifiedExact + "</strong> &middot; Hunk-anchored: <strong>" + ver.adjustedToHunk + "</strong> &middot; Ungrounded pruned: <strong style=\"color:#fde047\">" + ver.prunedUngrounded + "</strong> &middot; Deterministic hard gates merged: <strong>" + ver.staticHardGatesMerged + "</strong></p>"
      : "<h4>Narrative Synthesis Provenance</h4><p>Engine: <code>" + esc(N.engine.mode) + "</code> (<code>" + esc(N.engine.model) + "</code>)" + (N.engine.fallbackReason ? " &mdash; Fallback reason: <code>" + esc(N.engine.fallbackReason) + "</code>" : "") + "</p>";

    body.innerHTML =
      "<h4>Changeset Provenance</h4>" +
      "<p>Repository: <code>" + esc(C.repo.slug) + "</code> &middot; VCS: <code>" + esc(T.vcs.kind) + "</code> &middot; Digest: <code>" + esc(T.vcs.diffDigest) + "</code></p>" +
      "<p>Config source: <code>" + esc(T.configMeta.path || T.configMeta.source) + "</code> (" + esc(T.configMeta.schemaVersion) + ")</p>" +
      "<p>Trust tier: <strong>" + esc(T.trust.label) + "</strong> &mdash; " + esc(T.trust.summary) + "</p>" +
      groundingHtml +
      "<h4>7-Axis Composite Risk Formula (" + T.risk.composite + "/100)</h4>" +
      "<p>" + esc(T.risk.formula) + "</p>" +
      '<div class="table-wrap"><table class="data-table"><thead><tr><th>Axis</th><th class="num">Score</th><th class="num">Wt</th><th>Primary Driver</th></tr></thead><tbody>' + riskRows + "</tbody></table></div>" +
      "<h4>Reproduce Locally</h4>" +
      "<pre>" + esc(reproLines.join("\n")) + "</pre>" +
      "<h4>Honest Measurement Protocol</h4>" +
      "<p>Every metric explicitly distinguishes <strong>fresh-measured</strong> runs from <strong>cached observations</strong> and <strong>committed baselines</strong>. Static findings are deterministically merged and LLM citations are verified against diff hunks so hallucinations are pruned and hard safety/SMT/policy warnings can never be dropped.</p>";

    $("#drawer-backdrop").classList.remove("hidden");
    $("#info-drawer").classList.remove("hidden");
  }

  function openFileInspector(filePath) {
    const f = fileMap.get(filePath);
    if (!f) return;
    const body = $("#drawer-body");
    const title = $("#drawer-title");
    title.textContent = "Blast Radius & Symbol Inspector";

    const b = f.blast || {};
    const hd = f.healthDelta || null;
    const fc = f.functionChanges || null;
    const filePins = (T.formal?.smtPinsTouched || []).filter((p) => p.file === f.path);

    const listPills = (arr, emptyMsg) =>
      arr && arr.length > 0
        ? '<div style="display:flex;flex-wrap:wrap;gap:5px;">' +
          arr.map((p) => '<code style="font-size:11px;padding:3px 7px;border-radius:6px;background:var(--bg-code);border:1px solid var(--border);color:#cbd5e1;">' + esc(p) + "</code>").join("") +
          "</div>"
        : '<p style="margin:0;color:var(--text-dim);font-size:12px;">' + esc(emptyMsg) + "</p>";

    const fnNameCounts = new Map();
    for (const fn of fc?.items || []) fnNameCounts.set(fn.name, (fnNameCounts.get(fn.name) || 0) + 1);
    const fnHtml =
      fc && (fc.items || []).length > 0
        ? '<h4>Changed Functions (+' + fc.addedCount + " added &middot; ~" + fc.modifiedCount + " modified &middot; -" + fc.removedCount + " removed)</h4>" +
          '<div style="display:flex;flex-wrap:wrap;gap:6px;">' +
          fc.items
            .map((fn) => {
              const cls = fn.status === "added" ? "fn-chip-add" : fn.status === "removed" ? "fn-chip-rem" : "fn-chip-mod";
              const sym = fn.status === "added" ? "+" : fn.status === "removed" ? "-" : "~";
              const dispName = (fnNameCounts.get(fn.name) || 0) > 1 && fn.startLine ? fn.name + ":L" + fn.startLine : fn.name;
              return (
                '<button type="button" class="fn-chip ' + cls + ' jump-diff-btn" data-file="' + esc(f.path) + '" data-line="' + (fn.startLine || 1) + '">' +
                sym + esc(dispName) + " (" + fn.linesBefore + "L&rarr;" + fn.linesAfter + "L)</button>"
              );
            })
            .join("") +
          "</div>"
        : "";

    const pinHtml =
      filePins.length > 0
        ? '<h4>SMT Formal Pins in This File (' + filePins.length + ")</h4>" +
          '<div style="display:flex;flex-wrap:wrap;gap:5px;">' +
          filePins
            .map((p) => '<button type="button" class="cmd-chip jump-diff-btn" data-file="' + esc(p.file) + '" data-line="' + (p.line || 1) + '">' + esc(p.functionName) + " [" + esc(p.status) + "]</button>")
            .join("") +
          "</div>"
        : "";

    body.innerHTML =
      '<div style="display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap;margin-bottom:10px;">' +
      '<code style="font-size:13px;color:#fff;word-break:break-all;">' + esc(f.path) + "</code>" +
      '<button type="button" class="cta-primary jump-diff-btn" data-file="' + esc(f.path) + '">Open Diff &rarr;</button>' +
      "</div>" +
      '<div style="display:flex;flex-wrap:wrap;gap:6px;margin-bottom:12px;">' +
      '<span class="pill pill-muted">' + esc(f.subsystemTitle) + "</span>" +
      '<span class="pill pill-emerald">+' + f.additions + "</span>" +
      '<span class="pill pill-danger">-' + f.deletions + "</span>" +
      '<span class="pill pill-sky">' + (f.history?.churnCommits || 0) + " hist commits (" + esc(f.history?.topAuthor || "new") + ")</span>" +
      (hd ? '<span class="pill ' + (hd.complexityDelta > 12 ? "pill-orange" : "pill-muted") + '">Complexity: ' + hd.complexityBefore + "&rarr;" + hd.complexityAfter + " · Max fn: " + hd.maxFnLinesAfter + "L</span>" : "") +
      "</div>" +
      fnHtml +
      pinHtml +
      "<h4>Direct Callers (" + (b.directCallersCount || 0) + (b.prodCallersCount != null ? " &mdash; " + b.prodCallersCount + " prod/ABI, " + (b.testCallersCount || 0) + " test/bench" : "") + ")</h4>" +
      listPills(b.directCallers, "No direct callers detected in the static import graph.") +
      "<h4>Upstream Imports (" + (b.directImportsCount || 0) + ")</h4>" +
      listPills(b.directImports, "No internal repository imports.") +
      "<h4>Transitive Dependents Sample (" + (b.transitiveDependentsCount || 0) + " total)</h4>" +
      listPills(b.transitiveSample, "No transitive dependents beyond direct callers.");

    $("#drawer-backdrop").classList.remove("hidden");
    $("#info-drawer").classList.remove("hidden");
  }

  function closeDrawer() {
    $("#drawer-backdrop").classList.add("hidden");
    $("#info-drawer").classList.add("hidden");
  }

  function openSearch() {
    $("#search-backdrop").classList.remove("hidden");
    $("#search-modal").classList.remove("hidden");
    const inp = $("#global-search-input");
    inp.value = "";
    inp.focus();
    renderSearchResults("");
  }

  function closeSearch() {
    $("#search-backdrop").classList.add("hidden");
    $("#search-modal").classList.add("hidden");
  }

  function renderSearchResults(query) {
    const q = query.trim().toLowerCase();
    const items = [];
    for (const f of T.files || []) {
      if (!q || f.path.toLowerCase().includes(q) || f.subsystemTitle.toLowerCase().includes(q)) {
        items.push({ kind: "File", label: f.path, sub: f.subsystemTitle + " (+" + f.additions + "/-" + f.deletions + ")", action: () => jumpToDiff(f.path) });
      }
      for (const fn of f.functionChanges?.items || []) {
        if (q && (fn.name.toLowerCase().includes(q) || f.path.toLowerCase().includes(q))) {
          const sym = fn.status === "added" ? "+" : fn.status === "removed" ? "-" : "~";
          items.push({
            kind: "Symbol",
            label: sym + fn.name + " (" + f.path.split("/").pop() + ":L" + (fn.startLine || 1) + ")",
            sub: fn.status + " · " + fn.linesBefore + "L→" + fn.linesAfter + "L · complexity Δ " + (fn.complexityDelta > 0 ? "+" : "") + fn.complexityDelta,
            action: () => jumpToDiff(f.path, fn.startLine || 1),
          });
        }
      }
    }
    for (const fn of N.findings || []) {
      if (!q || fn.title.toLowerCase().includes(q) || (fn.file || "").toLowerCase().includes(q)) {
        items.push({ kind: "Finding", label: fn.title, sub: fn.severity.toUpperCase() + " · " + fn.lensTitle, action: () => { $("#findings")?.scrollIntoView({ behavior: "smooth" }); } });
      }
    }
    for (const g of N.contextualGlossary || []) {
      if (!q || g.term.toLowerCase().includes(q) || g.short.toLowerCase().includes(q)) {
        items.push({ kind: "Glossary", label: g.term, sub: g.short, action: () => { $("#onboarding")?.scrollIntoView({ behavior: "smooth" }); } });
      }
    }
    const sliced = items.slice(0, 20);
    const host = $("#global-search-results");
    host.innerHTML = sliced.length
      ? sliced.map((it, idx) => '<div class="search-row" data-sidx="' + idx + '"><div><strong>' + esc(it.label) + '</strong><div style="font-size:11.5px;color:var(--text-muted)">' + esc(it.sub) + '</div></div><span class="pill ' + (it.kind === "Symbol" ? "pill-sky" : "pill-muted") + '">' + esc(it.kind) + "</span></div>").join("")
      : '<div style="padding:14px;color:var(--text-dim);font-size:13px;">No matching files, functions/symbols, findings, or glossary entries.</div>';
    $$("[data-sidx]", host).forEach((row) => {
      row.addEventListener("click", () => {
        const it = sliced[Number(row.getAttribute("data-sidx"))];
        closeSearch();
        it?.action();
      });
    });
  }

  function openShortcuts() {
    $("#shortcuts-backdrop")?.classList.remove("hidden");
    $("#shortcuts-modal")?.classList.remove("hidden");
  }

  function closeShortcuts() {
    $("#shortcuts-backdrop")?.classList.add("hidden");
    $("#shortcuts-modal")?.classList.add("hidden");
  }

  function jumpToDiff(filePath, lineNum = null) {
    if (!filePath || !fileMap.has(filePath)) return;
    if (state.activeCommitSha) {
      const cSet = getActiveCommitFileSet();
      if (cSet && !cSet.has(filePath)) {
        state.activeCommitSha = null;
        renderHero();
        renderFileMatrix();
      }
    }
    state.activeDiffFile = filePath;
    renderDiffExplorer();
    const parsedLine = Number(lineNum);
    if (parsedLine > 0) {
      const host = $("#diff-viewer-host");
      let targetRow = host?.querySelector('tr[data-new-line="' + parsedLine + '"]');
      if (!targetRow && host) {
        let bestDist = 999999;
        for (const tr of $$("tr[data-new-line]", host)) {
          const ln = Number(tr.getAttribute("data-new-line"));
          if (ln > 0 && Math.abs(ln - parsedLine) < bestDist) {
            bestDist = Math.abs(ln - parsedLine);
            targetRow = tr;
          }
        }
      }
      if (targetRow) {
        targetRow.scrollIntoView({ behavior: "smooth", block: "center" });
        targetRow.classList.remove("diff-row-flash");
        void targetRow.offsetWidth;
        targetRow.classList.add("diff-row-flash");
        toast("Jumped to " + filePath.split("/").pop() + ":" + parsedLine);
        return;
      }
    }
    $("#diffs")?.scrollIntoView({ behavior: "smooth" });
  }

  function setAudience(aud) {
    state.audience = aud;
    document.body.setAttribute("data-audience", aud);
    saveLocalState({ audience: aud });
    $$("[data-aud]").forEach((b) => b.classList.toggle("active", b.getAttribute("data-aud") === aud));
    renderOnboarding();
    toast(aud === "first-time" ? "First-Time Reader mode active" : "Maintainer Triage mode active");
  }

  function copyPrReview() {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(MD).then(() => toast("Copied GitHub PR Review Markdown to clipboard"));
    } else {
      toast("Clipboard unavailable in this context");
    }
  }

  function downloadReceipt() {
    const receipt = {
      schemaVersion: "smithers-review-receipt.v1",
      generatedAt: new Date().toISOString(),
      repo: C.repo.slug,
      range: T.vcs.base.shortSha + ".." + T.vcs.head.shortSha,
      diffDigest: T.vcs.diffDigest,
      riskComposite: T.risk.composite,
      verdict: T.risk.verdict.code,
      reviewedTourSteps: [...state.reviewedSteps],
      reviewedFiles: [...state.reviewedFiles],
      checkedChecklistItems: [...state.checkedItems],
    };
    const blob = new Blob([JSON.stringify(receipt, null, 2)], { type: "application/json" });
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = "review-receipt-" + T.vcs.head.shortSha + ".json";
    a.click();
    toast("Downloaded review receipt JSON");
  }

  function bindGlobalEvents() {
    // Reading progress & scroll-spy
    const progressEl = $("#read-progress");
    const navLinks = $$(".nav-link");
    const sections = $$(".chapter-anchor");
    window.addEventListener(
      "scroll",
      () => {
        const docH = document.documentElement.scrollHeight - window.innerHeight;
        if (progressEl && docH > 0) progressEl.style.width = Math.min(100, (window.scrollY / docH) * 100).toFixed(1) + "%";
        let activeId = "overview";
        for (const s of sections) {
          if (s.getBoundingClientRect().top <= 120) activeId = s.id;
        }
        navLinks.forEach((l) => l.classList.toggle("active", l.getAttribute("data-section") === activeId));
      },
      { passive: true },
    );

    // Audience switcher
    document.body.setAttribute("data-audience", state.audience);
    $$("[data-aud]").forEach((b) => {
      b.classList.toggle("active", b.getAttribute("data-aud") === state.audience);
      b.addEventListener("click", () => setAudience(b.getAttribute("data-aud")));
    });

    // Diff mode switcher
    $$("[data-diffmode]").forEach((b) => {
      b.addEventListener("click", () => {
        state.diffMode = b.getAttribute("data-diffmode");
        $$("[data-diffmode]").forEach((x) => x.classList.toggle("active", x.getAttribute("data-diffmode") === state.diffMode));
        renderDiffExplorer();
      });
    });

    // Diff grouping switcher (By Subsystem vs Flat)
    $$("[data-diffgroup]").forEach((b) => {
      b.addEventListener("click", () => {
        state.diffGroupMode = b.getAttribute("data-diffgroup");
        $$("[data-diffgroup]").forEach((x) => x.classList.toggle("active", x.getAttribute("data-diffgroup") === state.diffGroupMode));
        renderDiffExplorer();
      });
    });

    $("#diff-file-search")?.addEventListener("input", (e) => {
      state.diffFilter = e.target.value;
      renderDiffExplorer();
    });

    $("#inspect-active-file-btn")?.addEventListener("click", () => {
      if (state.activeDiffFile) openFileInspector(state.activeDiffFile);
    });
    $("#next-unreviewed-file-btn")?.addEventListener("click", jumpToNextUnreviewedFile);
    $("#toggle-file-reviewed-btn")?.addEventListener("click", () => {
      if (!state.activeDiffFile) return;
      if (state.reviewedFiles.has(state.activeDiffFile)) state.reviewedFiles.delete(state.activeDiffFile);
      else state.reviewedFiles.add(state.activeDiffFile);
      saveLocalState({ reviewedFiles: [...state.reviewedFiles] });
      renderDiffExplorer();
      renderTourSection();
    });

    $("#open-methodology-btn")?.addEventListener("click", () => openDrawer("methodology"));
    $("#close-drawer-btn")?.addEventListener("click", closeDrawer);
    $("#drawer-backdrop")?.addEventListener("click", closeDrawer);
    $("#open-search-btn")?.addEventListener("click", openSearch);
    $("#close-search-btn")?.addEventListener("click", closeSearch);
    $("#search-backdrop")?.addEventListener("click", closeSearch);
    $("#open-shortcuts-btn")?.addEventListener("click", openShortcuts);
    $("#close-shortcuts-btn")?.addEventListener("click", closeShortcuts);
    $("#shortcuts-backdrop")?.addEventListener("click", closeShortcuts);
    $("#global-search-input")?.addEventListener("input", (e) => renderSearchResults(e.target.value));
    $("#copy-pr-review-btn")?.addEventListener("click", copyPrReview);
    $("#copy-pr-review-btn-2")?.addEventListener("click", copyPrReview);
    $("#download-receipt-btn")?.addEventListener("click", downloadReceipt);

    // Event delegation for jump-to-diff, inspect-file, copy-cmd, info-btn
    document.addEventListener("click", (e) => {
      const inspect = e.target.closest(".inspect-file-btn");
      if (inspect) {
        openFileInspector(inspect.getAttribute("data-file"));
        return;
      }
      const jump = e.target.closest(".jump-diff-btn");
      if (jump) {
        closeDrawer();
        jumpToDiff(jump.getAttribute("data-file"), jump.getAttribute("data-line"));
        return;
      }
      const copyLink = e.target.closest(".copy-link-btn");
      if (copyLink) {
        const pf = copyLink.getAttribute("data-perm-file");
        const ps = copyLink.getAttribute("data-perm-step");
        const hash = pf ? "#file=" + encodeURIComponent(pf) : ps ? "#step=" + encodeURIComponent(ps) : "";
        if (hash) {
          try { history.replaceState(null, "", hash); } catch {}
          const fullUrl = location.href.split("#")[0] + hash;
          if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(fullUrl).then(() => toast("Copied deep link: " + hash));
          } else {
            toast("Updated URL hash: " + hash);
          }
        }
        return;
      }
      const permLn = e.target.closest(".diff-ln[data-perm-line]");
      if (permLn) {
        const pf = permLn.getAttribute("data-perm-file");
        const pl = permLn.getAttribute("data-perm-line");
        if (pf && pl) {
          const hash = "#file=" + encodeURIComponent(pf) + "&line=" + encodeURIComponent(pl);
          try { history.replaceState(null, "", hash); } catch {}
          const tr = permLn.closest("tr");
          if (tr) {
            tr.classList.remove("diff-row-flash");
            void tr.offsetWidth;
            tr.classList.add("diff-row-flash");
          }
          const fullUrl = location.href.split("#")[0] + hash;
          if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(fullUrl).then(() => toast("Copied line permalink: " + pf.split("/").pop() + ":L" + pl));
          } else {
            toast("Anchored " + pf.split("/").pop() + ":L" + pl);
          }
        }
        return;
      }
      const copyBtn = e.target.closest(".copy-cmd-btn");
      if (copyBtn) {
        const cmd = copyBtn.getAttribute("data-cmd");
        if (cmd && navigator.clipboard) {
          navigator.clipboard.writeText(cmd).then(() => toast("Copied: " + cmd.slice(0, 60)));
        }
        return;
      }
      const info = e.target.closest(".info-btn");
      if (info) {
        openDrawer(info.getAttribute("data-drawer") || "methodology");
      }
    });

    // Global hover tooltip for [data-tip]
    const tipEl = $("#hover-tooltip");
    let tipSuppressUntil = 0;
    const hideTip = (suppressMs = 0) => {
      if (suppressMs > 0) tipSuppressUntil = Date.now() + suppressMs;
      if (tipEl) tipEl.classList.add("hidden");
    };
    document.addEventListener("mouseover", (e) => {
      if (Date.now() < tipSuppressUntil) return;
      const target = e.target.closest("[data-tip]");
      if (!target || !tipEl) return;
      tipEl.textContent = target.getAttribute("data-tip");
      tipEl.classList.remove("hidden");
      const rect = target.getBoundingClientRect();
      const left = Math.min(window.innerWidth - tipEl.offsetWidth - 14, Math.max(12, rect.left + rect.width / 2 - tipEl.offsetWidth / 2));
      const preferBelow = rect.top < 140 || rect.top <= tipEl.offsetHeight + 18;
      const top = preferBelow ? rect.bottom + 10 : rect.top - tipEl.offsetHeight - 10;
      tipEl.style.left = left + "px";
      tipEl.style.top = Math.min(window.innerHeight - tipEl.offsetHeight - 10, Math.max(10, top)) + "px";
    });
    document.addEventListener("mouseout", (e) => {
      if (e.target.closest("[data-tip]")) hideTip();
    });
    document.addEventListener("click", () => hideTip(280), true);
    window.addEventListener("scroll", () => hideTip(), { passive: true });

    // Keyboard shortcuts (/, ?, j, k, u, s, m, e, Esc)
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape") {
        closeDrawer();
        closeSearch();
        closeShortcuts();
        return;
      }
      if (["INPUT", "TEXTAREA"].includes(document.activeElement?.tagName)) return;
      if (e.key === "/") {
        e.preventDefault();
        openSearch();
      } else if (e.key === "?") {
        e.preventDefault();
        if ($("#shortcuts-modal")?.classList.contains("hidden")) openShortcuts();
        else closeShortcuts();
      } else if (e.key === "j" && state.tourIdx < (N.tourSteps || []).length - 1) {
        state.tourIdx += 1;
        renderTourSection();
      } else if (e.key === "k" && state.tourIdx > 0) {
        state.tourIdx -= 1;
        renderTourSection();
      } else if (e.key === "u") {
        state.diffMode = "unified";
        $$("[data-diffmode]").forEach((x) => x.classList.toggle("active", x.getAttribute("data-diffmode") === "unified"));
        renderDiffExplorer();
        toast("Switched to Unified Diff");
      } else if (e.key === "s") {
        state.diffMode = "split";
        $$("[data-diffmode]").forEach((x) => x.classList.toggle("active", x.getAttribute("data-diffmode") === "split"));
        renderDiffExplorer();
        toast("Switched to Split Diff");
      } else if (e.key === "n") {
        jumpToNextUnreviewedFile();
      } else if (e.key === "m") {
        setAudience(state.audience === "first-time" ? "maintainer" : "first-time");
      } else if (e.key === "e") {
        openDrawer("methodology");
      }
    });
    window.addEventListener("hashchange", handleDeepLinkHash);
  }

  function handleDeepLinkHash() {
    const raw = String(location.hash || "").replace(/^#/, "");
    if (!raw || !raw.includes("=")) return;
    const params = new URLSearchParams(raw);
    const aud = params.get("audience");
    if (aud === "first-time" || aud === "maintainer") setAudience(aud);
    const commit = params.get("commit");
    if (commit && (T.vcs.commits || []).some((c) => c.shortSha === commit)) {
      state.activeCommitSha = commit;
      renderHero();
      renderFileMatrix();
      renderDiffExplorer();
    }
    const stepParam = Number(params.get("step"));
    if (stepParam > 0 && stepParam <= (N.tourSteps || []).length) {
      state.tourIdx = stepParam - 1;
      renderTourSection();
      $("#tour")?.scrollIntoView({ behavior: "smooth" });
      return;
    }
    const fileParam = params.get("file");
    if (fileParam && fileMap.has(fileParam)) {
      const lineParam = Number(params.get("line")) || null;
      jumpToDiff(fileParam, lineParam);
    }
  }

  function init() {
    renderHero();
    renderOnboarding();
    renderBlastRadiusSection();
    renderPerformanceSection();
    renderCodeHealthSection();
    renderHotspotsSection();
    renderFindingsSection();
    renderTourSection();
    renderDiffExplorer();
    renderVerificationSection();
    bindGlobalEvents();
    handleDeepLinkHash();
  }

  init();
})();
`;
}
