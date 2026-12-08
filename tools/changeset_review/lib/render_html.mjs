/**
 * Editorial HTML shell and CSS design system for Smithers Changeset Review artifacts.
 *
 * Visually aligned with benchmarks.smithers.sh:
 * - Obsidian slate surfaces (#080b11 / #0e131d / #121926)
 * - Instrument Serif display typography + Inter UI + JetBrains Mono tabular-nums
 * - Sticky blurred chapter nav + reading progress bar + audience switcher
 * - Slide-out Methodology & Evidence drawer + instant search modal + hover tooltip
 * - Zero external JS dependencies; graceful offline font fallbacks
 */

import { gzipSync } from "node:zlib";
import { escapeHtml, safeJsonForScript } from "./glob.mjs";
import { buildClientScript } from "./render_client_js.mjs";

const STYLES = `
:root {
  --bg: #080b11;
  --bg-elev: #0e131d;
  --bg-card: #121926;
  --bg-hover: #172032;
  --bg-code: #0b1019;
  --border: rgba(148, 163, 184, 0.14);
  --border-strong: rgba(148, 163, 184, 0.28);
  --text: #eef2f8;
  --text-muted: #94a3b8;
  --text-dim: #7b8ba5;

  --accent: #f97316;
  --accent-soft: rgba(249, 115, 22, 0.14);
  --amber: #facc15;
  --amber-soft: rgba(250, 204, 21, 0.14);
  --purple: #a855f7;
  --purple-soft: rgba(168, 85, 247, 0.14);
  --sky: #38bdf8;
  --sky-soft: rgba(56, 189, 248, 0.14);
  --emerald: #10b981;
  --emerald-soft: rgba(16, 185, 129, 0.14);
  --teal: #14b8a6;
  --teal-soft: rgba(20, 184, 166, 0.14);
  --danger: #f43f5e;
  --danger-soft: rgba(244, 63, 94, 0.14);

  --radius: 12px;
  --radius-sm: 8px;
  --font-sans: "Inter", -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
  --font-serif: "Instrument Serif", Georgia, "Times New Roman", serif;
  --font-mono: "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, monospace;
  --nav-h: 58px;
}

*, *::before, *::after { box-sizing: border-box; }

html {
  scroll-behavior: smooth;
  scroll-padding-top: calc(var(--nav-h) + 22px);
  background: var(--bg);
  color: var(--text);
  font-family: var(--font-sans);
  font-size: 15px;
  line-height: 1.6;
  -webkit-font-smoothing: antialiased;
  overflow-x: clip;
}

body {
  margin: 0;
  background:
    radial-gradient(920px 440px at 12% -4%, rgba(249, 115, 22, 0.085), transparent 60%),
    radial-gradient(820px 380px at 88% 4%, rgba(168, 85, 247, 0.065), transparent 60%),
    var(--bg);
  color: var(--text);
  overflow-x: clip;
}

a { color: #cbd5e1; text-decoration: none; transition: color 0.15s ease; }
a:hover { color: #ffffff; }
code, .mono { font-family: var(--font-mono); font-variant-numeric: tabular-nums; }
p code, li code, .chapter-lead code, .panel-sub code, .inline-code {
  font-size: 0.86em;
  background: rgba(148, 163, 184, 0.1);
  border: 1px solid rgba(148, 163, 184, 0.15);
  padding: 0.08em 0.36em;
  border-radius: 5px;
  color: #e2e8f0;
}
.hidden { display: none !important; }

/* Audience Mode Visibility Helpers */
body[data-audience="maintainer"] .first-time-callout {
  border-left-color: rgba(56, 189, 248, 0.35);
  padding: 10px 14px;
  font-size: 13px;
}
body[data-audience="maintainer"] .first-time-only { display: none; }
body[data-audience="first-time"] .maintainer-highlight { opacity: 0.92; }

/* Progress Bar & Sticky Glassmorphic Header */
.read-progress-track {
  position: fixed;
  top: 0; left: 0; right: 0;
  height: 2px;
  background: rgba(148, 163, 184, 0.1);
  z-index: 200;
}
.read-progress-bar {
  height: 100%;
  width: 0%;
  background: linear-gradient(90deg, var(--accent), var(--purple), var(--sky));
  transition: width 0.08s linear;
}

.site-header {
  position: sticky;
  top: 2px;
  z-index: 150;
  height: var(--nav-h);
  background: rgba(8, 11, 17, 0.86);
  backdrop-filter: blur(14px);
  -webkit-backdrop-filter: blur(14px);
  border-bottom: 1px solid var(--border);
}
.header-inner {
  max-width: 1360px;
  margin: 0 auto;
  height: 100%;
  padding: 0 14px;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}
.brand {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-weight: 600;
  color: var(--text);
  letter-spacing: -0.02em;
  white-space: nowrap;
  flex-shrink: 0;
}
.brand-mark {
  min-width: 34px; height: 26px;
  padding: 0 7px;
  border-radius: 7px;
  display: inline-grid; place-items: center;
  font-family: var(--font-mono);
  font-size: 11px; font-weight: 700;
  letter-spacing: -0.02em;
  background: linear-gradient(135deg, var(--accent), #fb923c);
  color: #090c12;
  box-shadow: 0 2px 10px rgba(249, 115, 22, 0.35);
}
.brand-title { font-size: 12.5px; font-family: var(--font-mono); }
.brand-sub {
  font-size: 11px;
  font-family: var(--font-mono);
  color: var(--text-dim);
  padding: 2px 7px;
  border-radius: 6px;
  background: rgba(148, 163, 184, 0.08);
  border: 1px solid var(--border);
}
@media (max-width: 1440px) {
  .brand-sub { display: none; }
}
@media (max-width: 1360px) {
  .brand-title { max-width: 118px; overflow: hidden; text-overflow: ellipsis; }
}

.chapter-nav {
  display: flex;
  align-items: center;
  gap: 1px;
  overflow-x: auto;
  scrollbar-width: none;
  min-width: 0;
}
.chapter-nav::-webkit-scrollbar { display: none; }
.nav-link {
  font-size: 11.5px;
  font-weight: 500;
  color: var(--text-muted);
  padding: 5px 5.5px;
  border-radius: 7px;
  white-space: nowrap;
  transition: color 0.15s, background 0.15s;
}
.nav-link:hover { color: var(--text); background: rgba(148, 163, 184, 0.08); }
.nav-link.active {
  color: #ffffff;
  background: var(--accent-soft);
  box-shadow: inset 0 0 0 1px rgba(249, 115, 22, 0.3);
}

.header-actions {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-shrink: 0;
}
.audience-switch {
  display: inline-flex;
  padding: 2px;
  border-radius: 8px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
}
.aud-btn {
  border: none;
  background: transparent;
  color: var(--text-muted);
  font-family: var(--font-sans);
  font-size: 11.5px;
  font-weight: 600;
  padding: 4px 9px;
  border-radius: 6px;
  cursor: pointer;
  white-space: nowrap;
  transition: background 0.15s, color 0.15s;
}
.aud-btn:hover { color: #fff; }
.aud-btn.active {
  background: var(--bg-hover);
  color: #fff;
  box-shadow: inset 0 0 0 1px var(--border-strong);
}
.hdr-btn {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 5px 10px;
  border-radius: 8px;
  border: 1px solid var(--border);
  background: var(--bg-elev);
  color: var(--text-muted);
  font-family: var(--font-sans);
  font-size: 12px;
  font-weight: 500;
  cursor: pointer;
  white-space: nowrap;
  transition: all 0.15s;
}
.hdr-btn:hover { color: #fff; border-color: var(--border-strong); background: var(--bg-hover); }
.hdr-kbd {
  font-family: var(--font-mono);
  font-size: 10px;
  padding: 1px 4px;
  border-radius: 4px;
  background: rgba(148, 163, 184, 0.12);
  color: var(--text-dim);
}
.cta-primary {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border-radius: 8px;
  border: none;
  font-family: var(--font-sans);
  font-size: 12.5px;
  font-weight: 600;
  background: var(--accent);
  color: #090c12;
  cursor: pointer;
  box-shadow: 0 2px 12px rgba(249, 115, 22, 0.28);
  white-space: nowrap;
  transition: transform 0.12s, background 0.15s;
}
.cta-primary:hover { background: #fb923c; transform: translateY(-1px); }

/* Editorial Main Container */
.editorial-shell {
  width: 100%;
  max-width: 1180px;
  margin: 0 auto;
  padding: 0 24px 96px;
}

/* Hero Section */
.hero-section {
  padding: 46px 0 38px;
  border-bottom: 1px solid var(--border);
}
.hero-eyebrow {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
  margin-bottom: 16px;
  font-size: 12.5px;
  color: var(--text-muted);
}
.verdict-badge {
  font-size: 11.5px;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  padding: 3px 11px;
  border-radius: 999px;
}
.verdict-emerald { color: #6ee7b7; background: var(--emerald-soft); border: 1px solid rgba(16, 185, 129, 0.35); }
.verdict-amber { color: #fde047; background: var(--amber-soft); border: 1px solid rgba(250, 204, 21, 0.35); }
.verdict-orange { color: #fdba74; background: var(--accent-soft); border: 1px solid rgba(249, 115, 22, 0.38); }
.verdict-danger { color: #fda4af; background: var(--danger-soft); border: 1px solid rgba(244, 63, 94, 0.4); }

.hero-title {
  margin: 0 0 14px;
  font-family: var(--font-serif);
  font-weight: 400;
  font-size: clamp(2.25rem, 4.5vw, 3.6rem);
  line-height: 1.08;
  letter-spacing: -0.02em;
  color: #ffffff;
}
.hero-subtitle {
  margin: 0 0 14px;
  max-width: 880px;
  font-size: 15.5px;
  line-height: 1.65;
  color: var(--text-muted);
}
.hero-subtitle strong { color: var(--text); font-weight: 600; }
.hero-disclosure {
  display: block;
  margin-top: 8px;
  font-size: 12.5px;
  font-family: var(--font-mono);
  color: var(--text-dim);
}
.hero-cta-row {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
  margin: 18px 0 26px;
}
.hero-btn {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  padding: 8px 15px;
  border-radius: 8px;
  font-size: 13px;
  font-weight: 600;
  cursor: pointer;
  border: 1px solid var(--border);
  transition: all 0.15s;
}
.hero-btn-primary {
  background: var(--accent);
  border-color: var(--accent);
  color: #090c12;
  box-shadow: 0 2px 12px rgba(249, 115, 22, 0.3);
}
.hero-btn-primary:hover { background: #fb923c; color: #090c12; transform: translateY(-1px); }
.hero-btn-ghost {
  background: var(--bg-elev);
  color: var(--text);
}
.hero-btn-ghost:hover { background: var(--bg-hover); border-color: var(--border-strong); color: #fff; }

/* 6 Headline KPI Cards */
.kpi-grid {
  display: grid;
  grid-template-columns: repeat(6, minmax(0, 1fr));
  gap: 11px;
  margin-bottom: 18px;
}
.kpi-card {
  display: flex;
  flex-direction: column;
  justify-content: space-between;
  gap: 8px;
  padding: 14px 15px;
  border-radius: var(--radius);
  background: var(--bg-elev);
  border: 1px solid var(--border);
  transition: border-color 0.15s, transform 0.15s, background 0.15s;
  cursor: pointer;
}
.kpi-card:hover {
  border-color: var(--border-strong);
  background: var(--bg-card);
  transform: translateY(-2px);
}
.kpi-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
.kpi-label { font-size: 11.5px; font-weight: 600; color: var(--text-muted); }
.kpi-tag {
  font-size: 10px;
  font-weight: 600;
  padding: 2px 7px;
  border-radius: 999px;
  white-space: nowrap;
  font-family: var(--font-mono);
}
.tag-orange { background: var(--accent-soft); color: #fdba74; }
.tag-emerald { background: var(--emerald-soft); color: #6ee7b7; }
.tag-purple { background: var(--purple-soft); color: #d8b4fe; }
.tag-sky { background: var(--sky-soft); color: #7dd3fc; }
.tag-amber { background: var(--amber-soft); color: #fde047; }
.tag-danger { background: var(--danger-soft); color: #fda4af; }
.kpi-value {
  font-family: var(--font-mono);
  font-size: 1.32rem;
  font-weight: 700;
  letter-spacing: -0.03em;
  color: #ffffff;
  line-height: 1.15;
  display: flex;
  align-items: center;
  gap: 8px;
}
.kpi-sub { font-size: 11.5px; line-height: 1.42; color: var(--text-muted); }
.kpi-sub strong { color: var(--text); font-weight: 600; }

/* Governance / Fairness Strip */
.fairness-strip {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 10px 18px;
  padding: 14px 16px;
  border-radius: var(--radius);
  background: rgba(14, 19, 29, 0.78);
  border: 1px solid var(--border);
  margin-bottom: 14px;
}
.fairness-item {
  display: flex;
  align-items: flex-start;
  gap: 9px;
  font-size: 12.5px;
  color: var(--text-muted);
  line-height: 1.45;
}
.fairness-item strong { color: var(--text); font-weight: 600; }
.fairness-dot { width: 8px; height: 8px; border-radius: 50%; flex-shrink: 0; margin-top: 5px; }
.dot-emerald { background: var(--emerald); }
.dot-orange { background: var(--accent); }
.dot-purple { background: var(--purple); }
.dot-sky { background: var(--sky); }
.dot-danger { background: var(--danger); }
.dot-amber { background: var(--amber); }

/* Chapters */
.chapter {
  padding: 58px 0 24px;
  border-bottom: 1px solid var(--border);
}
.chapter:last-of-type { border-bottom: none; }
.chapter-header { margin-bottom: 22px; max-width: 900px; }
.chapter-kicker {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 9px;
  font-size: 11.5px;
  font-weight: 600;
  letter-spacing: 0.05em;
  text-transform: uppercase;
  color: var(--text-dim);
  margin-bottom: 8px;
}
.chapter-num {
  font-family: var(--font-mono);
  color: var(--accent);
  background: var(--accent-soft);
  padding: 1px 7px;
  border-radius: 5px;
}
.chapter-title-row { display: flex; align-items: center; gap: 10px; margin-bottom: 8px; }
.chapter-header h2 {
  margin: 0;
  font-family: var(--font-serif);
  font-size: clamp(1.75rem, 2.8vw, 2.35rem);
  font-weight: 400;
  letter-spacing: -0.015em;
  color: #ffffff;
  line-height: 1.15;
}
.chapter-lead { margin: 0; font-size: 14.5px; line-height: 1.65; color: var(--text-muted); }
.chapter-lead strong { color: var(--text); }

/* Panels, Grids & Pills */
.panel {
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 20px 22px;
  margin-bottom: 16px;
  min-width: 0;
  max-width: 100%;
}
.panel-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 14px;
  margin-bottom: 15px;
  flex-wrap: wrap;
}
.panel-head h3 {
  margin: 0 0 3px;
  font-size: 15.5px;
  font-weight: 600;
  color: #ffffff;
  letter-spacing: -0.01em;
}
.panel-sub { margin: 0; font-size: 12.5px; color: var(--text-muted); }
.panel-badge-group { display: flex; flex-wrap: wrap; gap: 6px; justify-content: flex-end; }

.two-col-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 16px;
  margin-bottom: 16px;
}
.three-col-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 14px;
  margin-bottom: 16px;
}
.two-col-grid .panel, .three-col-grid .panel { margin-bottom: 0; }
.two-col-grid > *, .three-col-grid > *, .diff-layout > *, .fairness-strip > *, .fairness-item > div { min-width: 0; max-width: 100%; }

.pill {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  font-family: var(--font-mono);
  font-size: 11px;
  font-weight: 600;
  padding: 3px 9px;
  border-radius: 999px;
  white-space: nowrap;
}
.pill-orange { background: var(--accent-soft); color: #fdba74; border: 1px solid rgba(249, 115, 22, 0.28); }
.pill-emerald { background: var(--emerald-soft); color: #6ee7b7; border: 1px solid rgba(16, 185, 129, 0.28); }
.pill-purple { background: var(--purple-soft); color: #d8b4fe; border: 1px solid rgba(168, 85, 247, 0.28); }
.pill-sky { background: var(--sky-soft); color: #7dd3fc; border: 1px solid rgba(56, 189, 248, 0.28); }
.pill-amber { background: var(--amber-soft); color: #fde047; border: 1px solid rgba(250, 204, 21, 0.28); }
.pill-danger { background: var(--danger-soft); color: #fda4af; border: 1px solid rgba(244, 63, 94, 0.32); }
.pill-muted { background: rgba(148, 163, 184, 0.1); color: #cbd5e1; border: 1px solid var(--border); }

.filter-row { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 14px; align-items: center; }
.filter-pill {
  border: 1px solid var(--border);
  background: var(--bg-elev);
  color: var(--text-muted);
  font-family: var(--font-sans);
  font-size: 12px;
  font-weight: 500;
  padding: 5px 11px;
  border-radius: 999px;
  cursor: pointer;
  transition: all 0.15s;
}
.filter-pill:hover { color: #fff; border-color: var(--border-strong); }
.filter-pill.active {
  background: var(--accent-soft);
  border-color: rgba(249, 115, 22, 0.45);
  color: #fdba74;
}

/* First-Time Reader Story & Cards */
.first-time-callout {
  background: linear-gradient(135deg, rgba(249, 115, 22, 0.08), rgba(56, 189, 248, 0.05));
  border: 1px solid rgba(249, 115, 22, 0.24);
  border-left: 3px solid var(--accent);
  border-radius: var(--radius);
  padding: 18px 20px;
  margin-bottom: 16px;
}
.first-time-callout h4 {
  margin: 0 0 8px;
  font-size: 13px;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: #fdba74;
  font-family: var(--font-mono);
}
.first-time-callout p { margin: 0 0 10px; color: #dbe4f0; font-size: 14.5px; line-height: 1.68; }
.first-time-callout p:last-child { margin-bottom: 0; }

.story-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 16px 18px;
}
.story-card-kicker {
  font-family: var(--font-mono);
  font-size: 11px;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  margin-bottom: 8px;
}
.story-card ul { margin: 0; padding-left: 18px; color: var(--text-muted); font-size: 13.5px; }
.story-card li { margin-bottom: 6px; line-height: 1.5; }
.story-card li strong { color: var(--text); }

/* Glossary Grid */
.glossary-grid {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(250px, 1fr));
  gap: 10px;
}
.glossary-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  padding: 12px 14px;
  transition: border-color 0.15s, background 0.15s;
}
.glossary-card:hover { border-color: rgba(249, 115, 22, 0.4); background: var(--bg-hover); }
.glossary-top { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 5px; }
.glossary-term { font-weight: 600; font-size: 13.5px; color: #fff; }
.glossary-cat { font-family: var(--font-mono); font-size: 10px; color: var(--sky); }
.glossary-short { font-size: 12.5px; color: var(--text-muted); line-height: 1.45; margin: 0; }

/* Architecture Layer Inspector */
.arch-detail-bar {
  margin-top: 14px;
  padding: 14px 16px;
  border-radius: var(--radius-sm);
  background: var(--bg-card);
  border: 1px solid var(--border-strong);
  display: flex;
  flex-direction: column;
  gap: 6px;
}

/* Info Button & Tooltip */
.info-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 18px; height: 18px;
  border-radius: 50%;
  border: 1px solid rgba(148, 163, 184, 0.34);
  background: rgba(148, 163, 184, 0.08);
  color: var(--text-muted);
  font-family: var(--font-mono);
  font-size: 10.5px;
  font-weight: 700;
  cursor: pointer;
  padding: 0;
  flex-shrink: 0;
  transition: all 0.15s;
}
.info-btn:hover { background: var(--accent); border-color: var(--accent); color: #090c12; transform: scale(1.08); }

.hover-tooltip {
  position: fixed;
  z-index: 400;
  max-width: 380px;
  padding: 8px 12px;
  border-radius: 8px;
  background: #0b1019;
  border: 1px solid rgba(249, 115, 22, 0.45);
  color: #f1f5f9;
  font-size: 12px;
  line-height: 1.45;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.62);
  pointer-events: none;
  white-space: normal;
}

/* SVG Chart Containers & Legends */
.svg-wrap { width: 100%; overflow-x: auto; }
.svg-wrap svg { display: block; max-width: 100%; height: auto; }
.svg-legend {
  display: flex;
  flex-wrap: wrap;
  gap: 14px;
  margin-top: 10px;
  font-size: 12px;
  color: var(--text-muted);
}
.svg-legend-item { display: inline-flex; align-items: center; gap: 6px; }
.svg-legend-swatch { width: 10px; height: 10px; border-radius: 3px; display: inline-block; }

/* Tables */
.table-wrap { width: 100%; max-width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; }
table.data-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 12.5px;
}
table.data-table th {
  text-align: left;
  padding: 9px 10px;
  font-family: var(--font-mono);
  font-size: 11px;
  font-weight: 600;
  color: var(--text-dim);
  text-transform: uppercase;
  letter-spacing: 0.04em;
  border-bottom: 1px solid var(--border-strong);
  cursor: pointer;
  user-select: none;
  white-space: nowrap;
}
table.data-table th:hover { color: #fff; }
table.data-table td {
  padding: 9px 10px;
  border-bottom: 1px solid var(--border);
  color: var(--text);
  vertical-align: middle;
}
table.data-table tbody tr:hover { background: rgba(148, 163, 184, 0.05); }
.num { font-family: var(--font-mono); font-variant-numeric: tabular-nums; text-align: right; white-space: nowrap; }
.add-num { color: #34d399; font-family: var(--font-mono); }
.del-num { color: #fb7185; font-family: var(--font-mono); }

/* Uphill Gauge Grid */
.gauge-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(136px, 1fr));
  gap: 10px;
  margin-bottom: 16px;
}
.gauge-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  padding: 14px 10px;
  display: flex;
  flex-direction: column;
  align-items: center;
  text-align: center;
  gap: 6px;
}
.gauge-title { font-size: 12px; font-weight: 600; color: var(--text); line-height: 1.25; }
.gauge-delta { font-family: var(--font-mono); font-size: 11px; color: var(--text-muted); }

/* Finding Cards */
.finding-list { display: flex; flex-direction: column; gap: 12px; }
.finding-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-left: 3px solid var(--accent);
  border-radius: var(--radius);
  padding: 16px 18px;
}
.finding-card.sev-blocker { border-left-color: var(--danger); }
.finding-card.sev-high { border-left-color: var(--accent); }
.finding-card.sev-medium { border-left-color: var(--amber); }
.finding-card.sev-low { border-left-color: var(--sky); }
.finding-card.sev-praise { border-left-color: var(--emerald); }
.finding-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 10px;
  flex-wrap: wrap;
  margin-bottom: 8px;
}
.finding-title { margin: 0; font-size: 14.5px; font-weight: 600; color: #fff; }
.finding-meta { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }
.finding-body { font-size: 13.5px; color: #cbd5e1; margin: 0 0 10px; line-height: 1.55; }
.finding-newcomer {
  font-size: 12.5px;
  color: #bae6fd;
  background: rgba(56, 189, 248, 0.07);
  border: 1px solid rgba(56, 189, 248, 0.18);
  border-radius: 7px;
  padding: 8px 11px;
  margin-bottom: 10px;
}
.finding-footer {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding-top: 8px;
  border-top: 1px solid var(--border);
  font-size: 12px;
}
.cmd-chip {
  font-family: var(--font-mono);
  font-size: 11.5px;
  background: var(--bg-code);
  border: 1px solid var(--border);
  color: #e2e8f0;
  padding: 4px 9px;
  border-radius: 6px;
  cursor: pointer;
  max-width: 100%;
  white-space: normal;
  text-align: left;
  word-break: break-word;
}
.cmd-chip:hover { border-color: var(--accent); color: #fff; }

/* Guided Walkthrough Tour */
.tour-stepper {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-bottom: 16px;
}
.tour-step-pill {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border-radius: 9px;
  border: 1px solid var(--border);
  background: var(--bg-elev);
  color: var(--text-muted);
  font-size: 12.5px;
  font-weight: 500;
  cursor: pointer;
  transition: all 0.15s;
}
.tour-step-pill:hover { border-color: var(--border-strong); color: #fff; }
.tour-step-pill.active {
  background: var(--accent-soft);
  border-color: rgba(249, 115, 22, 0.5);
  color: #fff;
}
.tour-step-pill.reviewed { border-color: rgba(16, 185, 129, 0.45); }
.tour-step-num { font-family: var(--font-mono); font-size: 11px; color: var(--accent); }
.tour-step-pill.reviewed .tour-step-num { color: var(--emerald); }

.tour-card {
  background: var(--bg-elev);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius);
  padding: 20px 22px;
}
.tour-nav-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  flex-wrap: wrap;
  margin-top: 16px;
  padding-top: 14px;
  border-top: 1px solid var(--border);
}

/* Diff Explorer */
.diff-layout {
  display: grid;
  grid-template-columns: 280px minmax(0, 1fr);
  gap: 14px;
  align-items: start;
}
.diff-sidebar {
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 12px;
  max-height: 760px;
  overflow-y: auto;
  position: sticky;
  top: calc(var(--nav-h) + 14px);
}
.diff-search-input {
  width: 100%;
  padding: 7px 10px;
  border-radius: 7px;
  border: 1px solid var(--border);
  background: var(--bg-code);
  color: var(--text);
  font-family: var(--font-mono);
  font-size: 12px;
  margin-bottom: 10px;
}
.diff-search-input:focus { outline: none; border-color: var(--accent); }
.diff-file-item {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 6px;
  padding: 6px 8px;
  border-radius: 6px;
  cursor: pointer;
  font-family: var(--font-mono);
  font-size: 11.5px;
  color: var(--text-muted);
  border: 1px solid transparent;
}
.diff-file-item:hover { background: var(--bg-hover); color: #fff; }
.diff-file-item.active { background: var(--accent-soft); border-color: rgba(249, 115, 22, 0.38); color: #fff; }
.diff-file-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }

.diff-viewer-card {
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  overflow: hidden;
  margin-bottom: 14px;
}
.diff-viewer-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  flex-wrap: wrap;
  padding: 11px 15px;
  background: var(--bg-card);
  border-bottom: 1px solid var(--border);
}
.diff-code-table {
  width: 100%;
  border-collapse: collapse;
  font-family: var(--font-mono);
  font-size: 12px;
  line-height: 1.5;
  background: var(--bg-code);
}
.diff-code-table td { padding: 1px 8px; vertical-align: top; }
.diff-ln {
  width: 44px;
  text-align: right;
  color: var(--text-dim);
  user-select: none;
  border-right: 1px solid rgba(148, 163, 184, 0.08);
  font-size: 11px;
}
.diff-code { white-space: pre-wrap; word-break: break-word; color: #dbe4f0; }
.diff-row-add { background: rgba(16, 185, 129, 0.11); }
.diff-row-add .diff-ln { color: #34d399; }
.diff-row-del { background: rgba(244, 63, 94, 0.11); }
.diff-row-del .diff-ln { color: #fb7185; }
.diff-row-hunk { background: rgba(56, 189, 248, 0.08); color: #7dd3fc; font-weight: 600; }
@keyframes diffLinePulse {
  0% { background: rgba(249, 115, 22, 0.42); box-shadow: inset 3px 0 0 #f97316; }
  45% { background: rgba(250, 204, 21, 0.28); box-shadow: inset 3px 0 0 #facc15; }
  100% { background: rgba(249, 115, 22, 0.14); box-shadow: inset 3px 0 0 #f97316; }
}
.diff-row-flash {
  animation: diffLinePulse 1.8s ease-out forwards;
}
.tour-progress-bar-wrap {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  flex-wrap: wrap;
  padding: 10px 14px;
  border-radius: var(--radius-sm);
  background: var(--bg-elev);
  border: 1px solid var(--border);
  margin-bottom: 12px;
  font-size: 12px;
  color: var(--text-muted);
}
.tour-progress-track {
  flex: 1;
  min-width: 140px;
  height: 7px;
  border-radius: 999px;
  background: rgba(148, 163, 184, 0.14);
  overflow: hidden;
}
.tour-progress-fill {
  height: 100%;
  background: linear-gradient(90deg, var(--accent), var(--emerald));
  border-radius: 999px;
  transition: width 0.25s ease;
}
.commit-chip-btn {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 3px 9px;
  border-radius: 999px;
  border: 1px solid var(--border);
  background: var(--bg-elev);
  color: var(--text-muted);
  font-family: var(--font-mono);
  font-size: 11px;
  cursor: pointer;
  transition: all 0.14s ease;
}
.commit-chip-btn:hover { border-color: var(--border-strong); color: #fff; background: var(--bg-hover); }
.commit-chip-btn.active {
  background: var(--accent-soft);
  border-color: rgba(249, 115, 22, 0.55);
  color: #fff;
}
.fairness-notes-box {
  background: rgba(14, 19, 29, 0.9);
  border: 1px solid rgba(56, 189, 248, 0.24);
  border-left: 3px solid var(--sky);
  border-radius: var(--radius);
  padding: 13px 16px;
  margin-bottom: 14px;
  font-size: 12.5px;
  color: var(--text-muted);
}
.fairness-notes-box ul { margin: 6px 0 0; padding-left: 18px; }
.fairness-notes-box li { margin-bottom: 4px; }
.shortcuts-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 8px;
  padding: 14px;
}
.shortcut-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  padding: 8px 11px;
  border-radius: 7px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  font-size: 12.5px;
  color: var(--text-muted);
}
.shortcut-row kbd {
  font-family: var(--font-mono);
  font-size: 11px;
  font-weight: 600;
  color: #fff;
  background: var(--bg-code);
  border: 1px solid var(--border-strong);
  border-radius: 5px;
  padding: 2px 7px;
}
.risk-contrib-bar {
  display: flex;
  height: 11px;
  border-radius: 999px;
  overflow: hidden;
  background: rgba(148, 163, 184, 0.14);
  margin-top: 10px;
  gap: 2px;
}
.risk-contrib-seg {
  height: 100%;
  cursor: pointer;
  transition: opacity 0.14s, transform 0.14s;
  border: none;
  padding: 0;
}
.risk-contrib-seg:hover, .risk-contrib-seg.active { opacity: 1; filter: brightness(1.22); }
.risk-driver-box {
  margin-top: 9px;
  padding: 9px 12px;
  border-radius: 8px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  font-size: 12px;
  color: var(--text-muted);
}
.fn-delta-strip {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  padding: 9px 14px;
  background: rgba(11, 16, 25, 0.85);
  border-bottom: 1px solid var(--border);
  font-size: 11.5px;
}
.fn-chip {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  font-family: var(--font-mono);
  font-size: 11px;
  padding: 2px 8px;
  border-radius: 999px;
  border: 1px solid var(--border);
  background: var(--bg-card);
  color: #e2e8f0;
  cursor: pointer;
}
.fn-chip:hover { border-color: var(--accent); color: #fff; }
.fn-chip-add { border-color: rgba(16, 185, 129, 0.45); color: #6ee7b7; }
.fn-chip-mod { border-color: rgba(250, 204, 21, 0.42); color: #fde047; }
.fn-chip-rem { border-color: rgba(244, 63, 94, 0.45); color: #fda4af; }
.bench-tile-g { cursor: pointer; transition: opacity 0.15s; }
.bench-tile-g:hover { opacity: 0.92; }
.diff-inline-finding {
  background: rgba(249, 115, 22, 0.1);
  border-top: 1px solid rgba(249, 115, 22, 0.35);
  border-bottom: 1px solid rgba(249, 115, 22, 0.35);
  padding: 8px 14px;
  font-family: var(--font-sans);
  font-size: 12.5px;
  color: #fde68a;
}
/* Lightweight Syntax Highlighting */
.tok-kw { color: #c084fc; }
.tok-str { color: #86efac; }
.tok-num { color: #fdba74; }
.tok-cmt { color: #64748b; font-style: italic; }
.tok-type { color: #7dd3fc; }

/* Checklist & Workbench */
.checklist-item {
  display: flex;
  align-items: flex-start;
  gap: 11px;
  padding: 12px 14px;
  border-radius: var(--radius-sm);
  background: var(--bg-card);
  border: 1px solid var(--border);
  margin-bottom: 8px;
}
.checklist-item input[type="checkbox"] {
  margin-top: 3px;
  accent-color: var(--emerald);
  width: 16px; height: 16px;
  cursor: pointer;
}
.checklist-item.checked { opacity: 0.72; border-color: rgba(16, 185, 129, 0.35); }

/* Slide-out Drawer & Search Modal */
.drawer-backdrop {
  position: fixed;
  inset: 0;
  background: rgba(4, 6, 10, 0.72);
  backdrop-filter: blur(4px);
  z-index: 250;
}
.info-drawer {
  position: fixed;
  top: 0; right: 0; bottom: 0;
  width: min(560px, 94vw);
  background: var(--bg-elev);
  border-left: 1px solid var(--border-strong);
  z-index: 260;
  display: flex;
  flex-direction: column;
  box-shadow: -14px 0 40px rgba(0, 0, 0, 0.6);
}
.drawer-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 16px 20px;
  border-bottom: 1px solid var(--border);
}
.drawer-body {
  padding: 18px 20px;
  overflow-y: auto;
  flex: 1;
  font-size: 13.5px;
  color: var(--text-muted);
}
.drawer-body h4 { color: #fff; margin: 16px 0 6px; font-size: 14px; }
table.data-table.compact-matrix {
  table-layout: fixed;
}
.cell-ellipsis {
  display: inline-block;
  max-width: 100%;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  vertical-align: middle;
}
details.mode-fold {
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  margin-bottom: 16px;
}
details.mode-fold > summary {
  cursor: pointer;
  padding: 12px 16px;
  font-size: 13px;
  font-weight: 600;
  color: var(--text-muted);
  list-style: none;
  display: flex;
  align-items: center;
  justify-content: space-between;
}
details.mode-fold > summary::-webkit-details-marker { display: none; }
details.mode-fold > summary:hover { color: #fff; }
details.mode-fold > .mode-fold-body {
  padding: 0 16px 16px;
  border-top: 1px solid var(--border);
}

.drawer-body pre {
  background: var(--bg-code);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 10px 12px;
  overflow-x: auto;
  white-space: pre-wrap;
  word-break: break-word;
  font-family: var(--font-mono);
  font-size: 11.5px;
  color: #cbd5e1;
}

.search-modal {
  position: fixed;
  top: 12vh; left: 50%;
  transform: translateX(-50%);
  width: min(640px, 92vw);
  max-height: 70vh;
  background: var(--bg-elev);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius);
  z-index: 280;
  display: flex;
  flex-direction: column;
  box-shadow: 0 24px 60px rgba(0, 0, 0, 0.7);
  overflow: hidden;
}
.search-results { overflow-y: auto; padding: 8px; max-height: 52vh; }
.search-row {
  display: flex;
  justify-content: space-between;
  gap: 10px;
  padding: 9px 12px;
  border-radius: 8px;
  cursor: pointer;
  font-size: 13px;
}
.search-row:hover { background: var(--bg-hover); }

.toast {
  position: fixed;
  bottom: 22px; right: 22px;
  z-index: 500;
  padding: 10px 16px;
  border-radius: 9px;
  background: #0f172a;
  border: 1px solid rgba(16, 185, 129, 0.45);
  color: #ecfdf5;
  font-size: 13px;
  font-weight: 500;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.55);
}

.glossary-inline {
  border-bottom: 1px dotted rgba(56, 189, 248, 0.72);
  color: #e0f2fe;
  cursor: help;
  padding-bottom: 1px;
  transition: color 0.14s, border-color 0.14s;
}
.glossary-inline:hover {
  color: #ffffff;
  border-bottom-color: var(--accent);
}

.reading-path-strip {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  gap: 10px;
  margin-bottom: 4px;
}
.reading-path-strip.cols-3 {
  grid-template-columns: repeat(3, minmax(0, 1fr));
}
@media (max-width: 1040px) {
  .reading-path-strip, .reading-path-strip.cols-3 { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
@media (max-width: 600px) {
  .reading-path-strip, .reading-path-strip.cols-3 { grid-template-columns: 1fr; }
}
.reading-hop {
  display: flex;
  flex-direction: column;
  gap: 5px;
  padding: 12px 14px;
  border-radius: 10px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  text-align: left;
  cursor: pointer;
  color: var(--text);
  font-family: var(--font-sans);
  transition: border-color 0.15s, transform 0.15s, background 0.15s;
}
.reading-hop:hover {
  border-color: rgba(249, 115, 22, 0.55);
  background: var(--bg-hover);
  transform: translateY(-1px);
}
.reading-hop.done {
  border-color: rgba(16, 185, 129, 0.42);
  background: rgba(16, 185, 129, 0.06);
}
.reading-hop-top {
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 6px;
  font-family: var(--font-mono);
  font-size: 10.5px;
  color: var(--text-dim);
}
.reading-hop-title {
  font-size: 13px;
  font-weight: 600;
  color: #ffffff;
  line-height: 1.3;
}
.reading-hop-sub {
  font-size: 11.5px;
  color: var(--text-muted);
  line-height: 1.35;
}

.blast-detail-bar {
  margin-top: 12px;
  padding: 13px 16px;
  border-radius: 10px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.commit-spark {
  display: inline-flex;
  width: 28px;
  height: 5px;
  border-radius: 99px;
  overflow: hidden;
  background: rgba(148, 163, 184, 0.16);
  vertical-align: middle;
  margin-left: 4px;
}

.diff-group-hdr {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 6px 8px 4px;
  margin-top: 6px;
  font-family: var(--font-mono);
  font-size: 10px;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.05em;
  color: var(--text-dim);
  border-bottom: 1px solid rgba(148, 163, 184, 0.1);
}
.diff-group-hdr:first-child { margin-top: 0; }
.diff-ln[data-perm-line] {
  cursor: pointer;
  transition: color 0.12s, background 0.12s;
}
.diff-ln[data-perm-line]:hover {
  color: #fdba74;
  background: rgba(249, 115, 22, 0.14);
}

.site-footer {
  margin-top: 48px;
  padding: 26px 0 40px;
  border-top: 1px solid var(--border);
  display: flex;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 12px;
  font-size: 12.5px;
  color: var(--text-dim);
}

@media (max-width: 1160px) {
  .chapter-nav { display: none; }
}
@media (max-width: 1080px) {
  .kpi-grid { grid-template-columns: repeat(3, minmax(0, 1fr)); }
  .diff-layout { grid-template-columns: 1fr; }
  .diff-sidebar { position: static; max-height: 280px; }
}
@media (max-width: 860px) {
  .two-col-grid, .three-col-grid, .fairness-strip, .shortcuts-grid { grid-template-columns: 1fr; }
}
@media (max-width: 760px) {
  .editorial-shell { padding: 0 14px 72px; }
  .header-inner { padding: 0 10px; gap: 6px; }
  .header-actions { gap: 5px; }
  .brand-title { display: none; }
  #open-methodology-btn, #open-shortcuts-btn { display: none; }
  .hdr-btn { padding: 5px 7px; font-size: 11.5px; }
  .cta-primary { padding: 5px 9px; font-size: 11.5px; }
  .aud-btn { padding: 4px 7px; font-size: 11px; }
  .kpi-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  table.data-table.compact-matrix { table-layout: auto; min-width: 580px; }
}
@media (max-width: 520px) {
  .hide-xs { display: none; }
  .kpi-grid { grid-template-columns: 1fr; }
  .hero-section { padding: 28px 0 26px; }
  .panel { padding: 14px 13px; }
  .finding-card { padding: 13px 13px; }
  .tour-card { padding: 14px 13px; }
  #open-search-btn span:first-child { display: none; }
}
@media print {
  .site-header, .read-progress-track, .drawer-backdrop, .info-drawer, .search-modal, .toast { display: none !important; }
  body { background: #fff; color: #111; }
}
`;

function compactTelemetryForHtml(telemetry) {
  const typeCode = { add: "a", del: "d", ctx: "c" };
  return {
    ...telemetry,
    files: (telemetry.files ?? []).map((f) => ({
      ...f,
      hunks: (f.hunks ?? []).map((h) => ({
        oldStart: h.oldStart,
        oldCount: h.oldCount,
        newStart: h.newStart,
        newCount: h.newCount,
        header: h.header,
        lines: (h.lines ?? []).map((ln) => [
          typeCode[ln.type] || "c",
          ln.oldLine ?? null,
          ln.newLine ?? null,
          ln.text ?? "",
        ]),
      })),
    })),
  };
}

function renderReviewScripts(payload) {
  const json = safeJsonForScript(payload);
  const clientScript = buildClientScript();
  if (Buffer.byteLength(json) <= 1024 * 1024) {
    return `<script>window.__REVIEW_DATA__ = ${json};</script>
  <script>${clientScript}</script>`;
  }

  // Keep large reviews self-contained and retain the same data as inline JSON.
  const compressed = gzipSync(json).toString("base64");
  return `<script>
(async () => {
  const bytes = Uint8Array.from(atob("${compressed}"), (char) => char.charCodeAt(0));
  const data = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
  window.__REVIEW_DATA__ = await new Response(data).json();
  ${clientScript}
})().catch((error) => {
  console.error("Could not load the Changeset Review data", error);
  document.getElementById("hero-title").textContent = "Review data could not load";
  document.getElementById("hero-subtitle").textContent = "Open this artifact in a browser with gzip decompression support.";
});
</script>`;
}

export function renderChangesetReviewHtml(telemetry, narrative, config, markdownSummary, { relatedLinks = [] } = {}) {
  const payload = {
    telemetry: compactTelemetryForHtml(telemetry),
    narrative,
    config: {
      repo: config.repo,
      onboarding: config.onboarding,
      subsystems: config.subsystems,
      lenses: config.lenses,
      metrics: {
        codeHealth: {
          maxFunctionLines: config.metrics?.codeHealth?.maxFunctionLines ?? 70,
          maxFileLines: config.metrics?.codeHealth?.maxFileLines ?? 500,
          maxLineLength: config.metrics?.codeHealth?.maxLineLength ?? 120,
        },
      },
    },
    relatedLinks: Array.isArray(relatedLinks) ? relatedLinks : [],
    markdownSummary,
  };

  const pageTitle = `${config.repo.name} Changeset Review — ${telemetry.vcs.head.shortSha} · ${narrative.executive.headline}`;

  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${escapeHtml(pageTitle)}</title>
  <meta name="description" content="${escapeHtml(narrative.executive.tldr)}" />
  <meta property="og:type" content="article" />
  <meta property="og:title" content="${escapeHtml(pageTitle)}" />
  <meta property="og:description" content="${escapeHtml(`${telemetry.risk.verdict.label} · Risk ${telemetry.risk.composite}/100 · ${narrative.executive.tldr}`)}" />
  <meta name="twitter:card" content="summary" />
  <meta name="twitter:title" content="${escapeHtml(pageTitle)}" />
  <meta name="twitter:description" content="${escapeHtml(narrative.executive.tldr)}" />
  <link rel="preconnect" href="https://fonts.googleapis.com" />
  <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin />
  <link href="https://fonts.googleapis.com/css2?family=Instrument+Serif:ital@0;1&family=Inter:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500;600;700&display=swap" rel="stylesheet" />
  <style>${STYLES}</style>
</head>
<body data-audience="first-time">
  <div class="read-progress-track" aria-hidden="true">
    <div id="read-progress" class="read-progress-bar"></div>
  </div>

  <header class="site-header" id="top-nav">
    <div class="header-inner">
      <a href="#overview" class="brand" aria-label="${escapeHtml(config.repo.name)} Changeset Review">
        <span class="brand-mark" aria-hidden="true">${escapeHtml((config.repo.name || "CR").split(/\s+/)[0].slice(0, 4).toUpperCase())}</span>
        <span class="brand-title">${escapeHtml(config.repo.slug)}</span>
        <span class="brand-sub">${escapeHtml(telemetry.vcs.base.shortSha)}&rarr;${escapeHtml(telemetry.vcs.head.shortSha)}</span>
      </a>

      <nav class="chapter-nav" id="chapter-nav" aria-label="Review Chapters">
        <a href="#overview" class="nav-link active" data-section="overview">Overview</a>
        <a href="#onboarding" class="nav-link" data-section="onboarding">New Here</a>
        <a href="#blast-radius" class="nav-link" data-section="blast-radius">Blast</a>
        <a href="#performance" class="nav-link" data-section="performance">Perf</a>
        <a href="#code-health" class="nav-link" data-section="code-health">Health</a>
        <a href="#hotspots" class="nav-link" data-section="hotspots">Hotspots</a>
        <a href="#findings" class="nav-link" data-section="findings">Findings</a>
        <a href="#tour" class="nav-link" data-section="tour">Tour</a>
        <a href="#diffs" class="nav-link" data-section="diffs">Diffs</a>
        <a href="#verification" class="nav-link" data-section="verification">Sign-Off</a>
      </nav>

      <div class="header-actions">
        <div class="audience-switch" role="group" aria-label="Audience mode">
          <button type="button" class="aud-btn active" data-aud="first-time" title="Show onboarding primers, glossary, and plain-English context">First-Time</button>
          <button type="button" class="aud-btn" data-aud="maintainer" title="Compact view tuned for rapid maintainer triage">Maintainer</button>
        </div>
        <button type="button" class="hdr-btn" id="open-search-btn" title="Search files, symbols, findings, benchmarks (/)">
          <span>Search</span><span class="hdr-kbd">/</span>
        </button>
        <button type="button" class="hdr-btn" id="open-shortcuts-btn" title="Keyboard shortcuts (?)" aria-label="Keyboard shortcuts">
          <span class="hdr-kbd">?</span>
        </button>
        <button type="button" class="hdr-btn" id="open-methodology-btn" title="Scoring formulas, trust provenance, and reproduction commands (E)">
          <span>Methodology</span>
        </button>
        <button type="button" class="cta-primary" id="copy-pr-review-btn" title="Copy formatted GitHub PR / Smithers Change review Markdown">
          Copy PR<span class="hide-xs"> Review</span>
        </button>
      </div>
    </div>
  </header>

  <main class="editorial-shell">
    <!-- HERO / OVERVIEW -->
    <section id="overview" class="hero-section chapter-anchor">
      <div class="hero-eyebrow" id="hero-eyebrow"></div>
      <h1 class="hero-title" id="hero-title"></h1>
      <p class="hero-subtitle" id="hero-subtitle"></p>
      <div class="hero-cta-row" id="hero-cta-row"></div>
      <div class="kpi-grid" id="kpi-grid"></div>
      <div class="fairness-strip" id="governance-strip"></div>
      <div id="commit-stack-strip"></div>
    </section>

    <!-- CHAPTER 01: FIRST-TIME READER PRIMER & SYSTEM ARCHITECTURE MAP -->
    <section id="onboarding" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">01</span><span>First-Time Reader Orientation &middot; System Context</span></div>
        <div class="chapter-title-row">
          <h2>New to ${escapeHtml(config.repo.name)}? Here Is Where This Change Lives</h2>
          <button type="button" class="info-btn" data-drawer="onboarding" aria-label="About First-Time Reader orientation">i</button>
        </div>
        <p class="chapter-lead">Written so an engineer visiting <strong>${escapeHtml(config.repo.slug)}</strong> for the first time can grasp the architecture, domain vocabulary, and behavioral shift in under 90 seconds.</p>
      </div>
      <div id="story-container"></div>
      <div id="reading-path-host"></div>
      <div class="three-col-grid" id="before-after-grid"></div>
      <div class="panel" id="pipeline-flow-panel">
        <div class="panel-head">
          <div>
            <h3 id="pipeline-flow-title">Execution &amp; Data-Flow Impact Path</h3>
            <p class="panel-sub" id="pipeline-flow-sub">End-to-end runtime pipeline showing exactly which stages changed in this changeset</p>
          </div>
          <div class="panel-badge-group" id="pipeline-flow-badges"></div>
        </div>
        <div class="svg-wrap" id="pipeline-flow-svg"></div>
      </div>
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>Interactive Layered System Architecture Map</h3>
            <p class="panel-sub">Orange layers are modified directly &middot; Sky layers receive 1-hop caller impact &middot; Click any layer to inspect its role and touched files</p>
          </div>
          <div class="panel-badge-group" id="arch-map-badges"></div>
        </div>
        <div class="svg-wrap" id="arch-map-svg"></div>
        <div class="arch-detail-bar" id="arch-detail-bar"></div>
      </div>
      <div id="glossary-panel-host"></div>
    </section>

    <!-- CHAPTER 02: BLAST RADIUS, DEPENDENCY GRAPH & DIFF ANATOMY -->
    <section id="blast-radius" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">02</span><span>Static Import Graph &middot; Ripple &amp; Risk Anatomy</span></div>
        <div class="chapter-title-row">
          <h2>Blast Radius, Callers &amp; 7-Axis Risk Scorecard</h2>
          <button type="button" class="info-btn" data-drawer="blast" aria-label="Blast radius methodology">i</button>
        </div>
        <p class="chapter-lead">Static imports traced across the repository reveal which upstream modules this change relies on, which downstream callers are impacted, and which public interfaces are exposed.</p>
      </div>
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>Dependency &amp; Public-Surface Ripple Graph</h3>
            <p class="panel-sub">Upstream Imports &rarr; Modified Files &rarr; Direct Callers &rarr; Exposed Public Surfaces &middot; Hover any node to trace exact paths</p>
          </div>
          <div class="panel-badge-group" id="blast-graph-badges"></div>
        </div>
        <div class="svg-wrap" id="blast-graph-svg"></div>
        <div class="blast-detail-bar" id="blast-detail-bar"></div>
      </div>
      <div class="two-col-grid">
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Subsystem Diff Footprint</h3>
              <p class="panel-sub">Deletions left (rose) &middot; Additions right (emerald) &middot; &radic;-scaled so small prod subsystems stay legible</p>
            </div>
            <div class="panel-badge-group"><span class="pill pill-muted">&radic; scale</span></div>
          </div>
          <div class="svg-wrap" id="subsystem-diff-svg"></div>
        </div>
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>7-Axis Risk &amp; Impact Radar</h3>
              <p class="panel-sub">Normalized 0&ndash;100 risk per dimension &middot; Hover any axis for exact scoring drivers</p>
            </div>
            <div class="panel-badge-group" id="radar-badges"></div>
          </div>
          <div class="svg-wrap" id="risk-radar-svg"></div>
          <div id="risk-contrib-host"></div>
        </div>
      </div>
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>File Impact Matrix</h3>
            <p class="panel-sub">Click any column header to sort &middot; Click any file path to jump directly to its syntax-highlighted diff</p>
          </div>
          <div class="panel-badge-group" id="file-matrix-badges"></div>
        </div>
        <div class="filter-row" id="file-category-filters"></div>
        <div class="table-wrap" id="file-matrix-table"></div>
      </div>
    </section>

    <!-- CHAPTER 03: PERFORMANCE, BENCHMARKS & FOOTPRINT IMPACT -->
    <section id="performance" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">03</span><span>ReleaseFast Benchmarks &middot; Artifact Budgets &middot; Hot Paths</span></div>
        <div class="chapter-title-row">
          <h2>Performance, Benchmark Invalidation &amp; Footprint Impact</h2>
          <button type="button" class="info-btn" data-drawer="performance" aria-label="Performance benchmark methodology">i</button>
        </div>
        <p class="chapter-lead">Maps modified source files against declared benchmark suites to isolate invalidated suites from cached ones, compares p50/p95 latencies against baseline, discloses fairness regimes openly, and scans hot paths for allocation or footprint regressions.</p>
      </div>
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>Incremental Benchmark Suite Impact Matrix</h3>
            <p class="panel-sub">Orange = invalidated by this changeset &middot; Emerald = untouched and replayed from Smithers cache &middot; Click any tile to drill down into that suite</p>
          </div>
          <div class="panel-badge-group" id="bench-matrix-badges"></div>
        </div>
        <div class="svg-wrap" id="bench-matrix-svg"></div>
      </div>
      <div id="bench-fairness-host"></div>
      <div class="two-col-grid">
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3 id="bench-chart-title">Benchmark p50 Delta vs. Baseline</h3>
              <p class="panel-sub" id="bench-chart-sub">Emerald left = faster &middot; Rose right = slower &middot; Shaded band = &plusmn;${escapeHtml(String(telemetry.benchmarks?.noiseThresholdPct ?? 5))}% noise floor</p>
            </div>
            <div class="panel-badge-group" id="bench-delta-badges"></div>
          </div>
          <div class="svg-wrap" id="bench-butterfly-svg"></div>
        </div>
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Binary / WASM Budgets &amp; Hot-Path Hazards</h3>
              <p class="panel-sub">Size budgets plus static scan for loop allocations and hot-path overhead</p>
            </div>
          </div>
          <div id="artifact-and-hazards-box"></div>
        </div>
      </div>
      <div class="panel" id="cross-client-panel"></div>
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>Affected Benchmark Suite Details</h3>
            <p class="panel-sub">Observed p50, p95, throughput, and delta vs committed baseline (source transparently labeled)</p>
          </div>
        </div>
        <div class="table-wrap" id="bench-details-table"></div>
      </div>
    </section>

    <!-- CHAPTER 04: CODE HEALTH, TIGERSTYLE & UPHILL LIGHTHOUSE -->
    <section id="code-health" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">04</span><span>Uphill Lighthouse Backpressure &middot; TigerStyle Telemetry</span></div>
        <div class="chapter-title-row">
          <h2>Code Health, Complexity Deltas &amp; Uphill Backpressure</h2>
          <button type="button" class="info-btn" data-drawer="health" aria-label="Code health and Uphill methodology">i</button>
        </div>
        <p class="chapter-lead">Tracks 7-category Uphill Lighthouse health alongside exact before-vs-after cognitive complexity, TigerStyle function-length bounds (70 lines), safety patterns, and Zig allocator discipline.</p>
      </div>
      <div class="panel" id="uphill-panel">
        <div class="panel-head">
          <div>
            <h3>Uphill Lighthouse Categories</h3>
            <p class="panel-sub">0&ndash;100 continuous quality gauges compared against repository baseline</p>
          </div>
          <div class="panel-badge-group" id="uphill-badges"></div>
        </div>
        <div class="gauge-grid" id="uphill-gauges"></div>
        <div id="uphill-touched-issues"></div>
      </div>
      <div class="two-col-grid">
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Before &rarr; After Function Length &amp; Complexity Slope</h3>
              <p class="panel-sub">Dashed vertical line marks the ${escapeHtml(String(config.metrics?.codeHealth?.maxFunctionLines ?? 70))}-line TigerStyle bound</p>
            </div>
          </div>
          <div class="svg-wrap" id="complexity-slope-svg"></div>
        </div>
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Safety, Assertions &amp; Allocator Discipline</h3>
              <p class="panel-sub">Net deltas across production files touched by this changeset</p>
            </div>
          </div>
          <div id="safety-scorecard-box"></div>
        </div>
      </div>
    </section>

    <!-- CHAPTER 05: BEHAVIORAL HOTSPOTS & CO-CHANGE COUPLING -->
    <section id="hotspots" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">05</span><span>CodeScene Behavioral Intelligence &middot; Temporal Coupling</span></div>
        <div class="chapter-title-row">
          <h2>Historical Hotspots &amp; Co-Change Coupling</h2>
          <button type="button" class="info-btn" data-drawer="hotspots" aria-label="Behavioral hotspot methodology">i</button>
        </div>
        <p class="chapter-lead">Combines commit churn over the last <strong>${escapeHtml(String(telemetry.history.analyzedCommits))}</strong> revisions with cognitive complexity to flag fragile high-churn hotspots and detect historically coupled companion files that may have been forgotten.</p>
      </div>
      <div class="two-col-grid">
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Hotspot Quadrant (Churn vs. Complexity)</h3>
              <p class="panel-sub">Bubble size = lines changed &middot; Upper-right rose quadrant = high-churn complex hotspots</p>
            </div>
          </div>
          <div class="svg-wrap" id="hotspot-quadrant-svg"></div>
          <div id="hotspot-ownership-strip" style="margin-top:10px;"></div>
        </div>
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Temporal Co-Change Coupling</h3>
              <p class="panel-sub">Files that historically change together &mdash; catches forgotten tests, mirrors, or docs</p>
            </div>
            <div class="panel-badge-group" id="coupling-badges"></div>
          </div>
          <div id="coupling-panel-body"></div>
        </div>
      </div>
    </section>

    <!-- CHAPTER 06: MULTI-LENS SPECIALIST FINDINGS -->
    <section id="findings" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">06</span><span>Multi-Lens Audit &middot; Evidence-Verified Signals &amp; Wins</span></div>
        <div class="chapter-title-row">
          <h2>Specialist Review Findings &amp; Engineering Wins</h2>
          <button type="button" class="info-btn" data-drawer="findings" aria-label="Review lens methodology">i</button>
        </div>
        <p class="chapter-lead">Every finding is tagged with its specialist lens, verification source, first-time reader context, and direct diff jump link — including genuine engineering wins worth calling out.</p>
      </div>
      <div class="filter-row" id="finding-sev-filters"></div>
      <div class="filter-row" id="finding-lens-filters"></div>
      <div class="finding-list" id="finding-list"></div>
    </section>

    <!-- CHAPTER 07: GUIDED CHANGESET WALKTHROUGH TOUR -->
    <section id="tour" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">07</span><span>Comprehension-Ordered Code Tour &middot; Press J / K to Step</span></div>
        <div class="chapter-title-row">
          <h2>Guided Walkthrough Tour</h2>
          <button type="button" class="info-btn" data-drawer="tour" aria-label="About the guided walkthrough tour">i</button>
        </div>
        <p class="chapter-lead">Instead of reading diffs alphabetically, step through this changeset in logical architectural order — contracts and invariants first, core execution next, verification and benchmarks last.</p>
      </div>
      <div class="tour-progress-bar-wrap" id="tour-progress-wrap"></div>
      <div class="tour-stepper" id="tour-stepper"></div>
      <div class="tour-card" id="tour-card"></div>
    </section>

    <!-- CHAPTER 08: INTERACTIVE FULL DIFF EXPLORER -->
    <section id="diffs" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">08</span><span>Syntax-Highlighted Unified &amp; Split Diffs &middot; Inline Findings</span></div>
        <div class="chapter-title-row">
          <h2>Interactive Diff Explorer</h2>
        </div>
        <p class="chapter-lead">Filter files by name or subsystem, switch between unified and side-by-side split views, mark files reviewed, and inspect review findings anchored directly beneath the lines they reference.</p>
      </div>
      <div class="diff-layout">
        <aside class="diff-sidebar">
          <input type="search" id="diff-file-search" class="diff-search-input" placeholder="Filter files..." aria-label="Filter changed files" />
          <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;margin:-4px 0 8px;">
            <div class="audience-switch" role="group" aria-label="File list grouping">
              <button type="button" class="aud-btn active" data-diffgroup="subsystem">By Subsystem</button>
              <button type="button" class="aud-btn" data-diffgroup="flat">Flat</button>
            </div>
            <span id="diff-sidebar-progress" class="mono" style="font-size:10.5px;color:var(--text-dim);"></span>
          </div>
          <div id="diff-file-list"></div>
        </aside>
        <div>
          <div class="panel" style="padding:12px 16px; display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:10px;">
            <div id="diff-active-summary" class="mono" style="font-size:12.5px; color:var(--text-muted);"></div>
            <div style="display:flex; gap:8px; align-items:center; flex-wrap:wrap;">
              <div class="audience-switch" role="group" aria-label="Diff view mode">
                <button type="button" class="aud-btn active" data-diffmode="unified">Unified</button>
                <button type="button" class="aud-btn" data-diffmode="split">Split</button>
              </div>
              <button type="button" class="hdr-btn" id="inspect-active-file-btn" title="Inspect upstream imports, direct callers, transitive dependents, and function deltas">Inspect Blast</button>
              <button type="button" class="hdr-btn" id="next-unreviewed-file-btn" title="Jump to next unreviewed file in scope (N)">Next Unreviewed</button>
              <button type="button" class="hdr-btn" id="toggle-file-reviewed-btn">Mark Reviewed</button>
            </div>
          </div>
          <div id="diff-viewer-host"></div>
        </div>
      </div>
    </section>

    <!-- CHAPTER 09: FORMAL VERIFICATION, CI CACHE WATERFALL & SIGN-OFF -->
    <section id="verification" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker"><span class="chapter-num">09</span><span>4-Layer Formal Proofs &middot; Smithers CI Cache &middot; Person-Only Gate</span></div>
        <div class="chapter-title-row">
          <h2>Formal Verification, CI Impact &amp; Reviewer Sign-Off</h2>
          <button type="button" class="info-btn" data-drawer="verification" aria-label="Formal and CI verification notes">i</button>
        </div>
        <p class="chapter-lead">Confirms SMT pin integrity, Lean 4 zero-sorry status, qualification assertions, exact Smithers CI target cache invalidation, and human merge-gate readiness.</p>
      </div>
      <div class="two-col-grid">
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>Formal Verification &amp; Qualification Coverage</h3>
            <p class="panel-sub">Lean 4 &middot; Dual-Solver SMT Pins &middot; LLVM 20 IR &middot; Zean Zig-AIR &middot; Fuzz Targets</p>
          </div>
        </div>
        <div id="formal-panel-body"></div>
      </div>
        <div class="panel">
          <div class="panel-head">
            <div>
              <h3>Smithers CI Incremental Cache Impact</h3>
              <p class="panel-sub">Exact targets invalidated vs. replayed from shared object store</p>
            </div>
            <div class="panel-badge-group" id="ci-cache-badges"></div>
          </div>
          <div id="ci-waterfall-body"></div>
        </div>
      </div>
      <div class="panel">
        <div class="panel-head">
          <div>
            <h3>Interactive Human Reviewer Sign-Off Workbench</h3>
            <p class="panel-sub">Checklists persist in localStorage per changeset digest &middot; Agents advise, humans approve &amp; merge</p>
          </div>
          <div class="panel-badge-group">
            <button type="button" class="hdr-btn" id="download-receipt-btn">Download Receipt JSON</button>
            <button type="button" class="cta-primary" id="copy-pr-review-btn-2">Copy PR Review Markdown</button>
          </div>
        </div>
        <div class="two-col-grid">
          <div>
            <h4 style="margin:0 0 10px; font-size:13px; text-transform:uppercase; letter-spacing:0.05em; color:var(--text-dim); font-family:var(--font-mono);">Verification Checklist</h4>
            <div id="checklist-body"></div>
          </div>
          <div>
            <h4 style="margin:0 0 10px; font-size:13px; text-transform:uppercase; letter-spacing:0.05em; color:var(--text-dim); font-family:var(--font-mono);">Questions for the Author</h4>
            <div id="author-questions-body"></div>
          </div>
        </div>
      </div>
    </section>

    <footer class="site-footer">
      <div>Generated by <strong>Smithers Changeset Review</strong> (${escapeHtml(telemetry.schemaVersion)}) &middot; Config: <code>${escapeHtml(telemetry.configMeta.path || telemetry.configMeta.source)}</code></div>
      <div class="mono">Digest ${escapeHtml(telemetry.vcs.diffDigest)} &middot; ${escapeHtml(telemetry.generatedAt)}</div>
    </footer>
  </main>

  <!-- Global Hover Tooltip -->
  <div id="hover-tooltip" class="hover-tooltip hidden" role="tooltip"></div>

  <!-- Slide-out Methodology & Evidence Drawer -->
  <div id="drawer-backdrop" class="drawer-backdrop hidden"></div>
  <aside id="info-drawer" class="info-drawer hidden" aria-label="Methodology and Evidence">
    <div class="drawer-head">
      <strong id="drawer-title" style="font-size:15px; color:#fff;">Methodology &amp; Provenance</strong>
      <button type="button" class="hdr-btn" id="close-drawer-btn">Close &times;</button>
    </div>
    <div class="drawer-body" id="drawer-body"></div>
  </aside>

  <!-- Quick Search Modal (/) -->
  <div id="search-backdrop" class="drawer-backdrop hidden"></div>
  <div id="search-modal" class="search-modal hidden" role="dialog" aria-label="Quick Search">
    <div style="padding:12px 14px; border-bottom:1px solid var(--border); display:flex; gap:10px; align-items:center;">
      <input type="search" id="global-search-input" class="diff-search-input" style="margin:0;" placeholder="Search files, functions/symbols, findings, glossary..." />
      <button type="button" class="hdr-btn" id="close-search-btn">Esc</button>
    </div>
    <div class="search-results" id="global-search-results"></div>
  </div>

  <!-- Keyboard Shortcuts Modal (?) -->
  <div id="shortcuts-backdrop" class="drawer-backdrop hidden"></div>
  <div id="shortcuts-modal" class="search-modal hidden" role="dialog" aria-label="Keyboard Shortcuts">
    <div class="drawer-head">
      <strong style="font-size:14.5px; color:#fff;">Keyboard Shortcuts</strong>
      <button type="button" class="hdr-btn" id="close-shortcuts-btn">Esc</button>
    </div>
    <div class="shortcuts-grid">
      <div class="shortcut-row"><span>Global Quick Search</span><kbd>/</kbd></div>
      <div class="shortcut-row"><span>Next Tour Step</span><kbd>J</kbd></div>
      <div class="shortcut-row"><span>Previous Tour Step</span><kbd>K</kbd></div>
      <div class="shortcut-row"><span>Unified Diff View</span><kbd>U</kbd></div>
      <div class="shortcut-row"><span>Side-by-Side Split Diff</span><kbd>S</kbd></div>
      <div class="shortcut-row"><span>Next Unreviewed File</span><kbd>N</kbd></div>
      <div class="shortcut-row"><span>Switch First-Time / Maintainer</span><kbd>M</kbd></div>
      <div class="shortcut-row"><span>Methodology &amp; Evidence Drawer</span><kbd>E</kbd></div>
      <div class="shortcut-row"><span>Close Modals / Drawer</span><kbd>Esc</kbd></div>
    </div>
  </div>

  <!-- Toast -->
  <div id="toast" class="toast hidden" role="status" aria-live="polite"></div>

  ${renderReviewScripts(payload)}
</body>
</html>`;
}
