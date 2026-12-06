#!/usr/bin/env node
/**
 * Smithers Changeset Review CLI (`tools/changeset_review/cli.mjs`).
 *
 * Subcommands:
 *   init           Inspect repo and write/print custom .smithers/review.config.json + AI enrichment brief
 *   check-config   Validate a review config file (and optional presets) against the v1 schema
 *   collect        Run deterministic telemetry collection -> changeset-telemetry.json
 *   prompt         Build the structured LLM review & newcomer-explanation prompt pack
 *   synthesize     Synthesize changeset-narrative.json (via LLM, external agent JSON, or deterministic engine)
 *   render         Render interactive HTML artifact, PR Markdown summary, Factory Feed JSON, and bundle
 *   run            End-to-end pipeline (collect -> synthesize -> render)
 */

import fs from "node:fs";
import path from "node:path";
import { collectChangesetTelemetry } from "./lib/collect.mjs";
import {
  buildConfigInitPrompt,
  DEFAULT_CONFIG_REL_PATH,
  generateConfigForRepo,
  loadReviewConfig,
  validateConfig,
} from "./lib/config.mjs";
import { renderChangesetReviewHtml } from "./lib/render_html.mjs";
import { buildFactoryFeedPayload, renderMarkdownSummary } from "./lib/render_outputs.mjs";
import { createReviewHttpServer } from "./lib/server.mjs";
import { buildLlmPrompt, synthesizeNarrative } from "./lib/synthesize.mjs";

function parseArgs(argv) {
  const positionals = [];
  const flags = {};
  const multiFlags = {};
  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (token.startsWith("--")) {
      const key = token.slice(2);
      const next = argv[i + 1];
      if (next && !next.startsWith("--")) {
        flags[key] = next;
        if (!multiFlags[key]) multiFlags[key] = [];
        multiFlags[key].push(next);
        i += 1;
      } else {
        flags[key] = true;
      }
    } else {
      positionals.push(token);
    }
  }
  return { command: positionals[0] || "help", positionals, flags, multiFlags };
}

function parseRelatedLinks(rawList) {
  if (!Array.isArray(rawList)) return [];
  const out = [];
  for (const item of rawList) {
    const s = String(item || "").trim();
    const idx = s.indexOf("|");
    if (idx > 0) {
      const label = s.slice(0, idx).trim();
      const url = s.slice(idx + 1).trim();
      if (label && url) out.push({ label, url });
    }
  }
  return out;
}

function writeFileEnsuringDir(filePath, content) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, content, "utf8");
}

function printHelp() {
  console.log(`Smithers Changeset Review — Editorial, Metric-Driven Review Artifacts

Usage:
  node tools/changeset_review.mjs <command> [options]

Commands:
  run             End-to-end collect -> synthesize -> render pipeline
    --rev <rev>               Single revision to review (compares <rev>- .. <rev>)
    --base <rev>              Base revision (default: main or @-)
    --head <rev>              Head revision (default: @ or @-)
    --config <path>           Config path (default: .smithers/review.config.json)
    --llm <off|auto|claude|codex|claude-rr|codex-rr>  Narrative synthesis mode (default: off)
    --llm-strategy <single|multi-lens>                Single pass or specialist multi-lens + critique pass
    --model <name>            Optional LLM model override
    --narrative <path>        Use agent-authored changeset-narrative.v1 JSON
    --run-uphill              Execute uphill --compact before scoring
    --run-benchmarks          Execute affected incremental benchmark suites
    --trust <auto|controlled-sandbox|maintainer|untrusted|local>
    --out-dir <dir>           Output dir (default: .smithers/reports/changeset-review)
    --out-html <path>         HTML output path
    --out-md <path>           PR Markdown summary output path
    --out-feed <path>         Smithers Factory feed JSON path
    --out-bundle <path>       Full telemetry + narrative bundle JSON path
    --publish-docs <path>     Also publish interactive HTML (e.g. docs/public/review/index.html)
    --artifact-url <url>      Public URL linked from PR Markdown and Factory feed
    --related-link <lbl|url>  Optional cross-showcase link pill (repeatable, e.g. "Guillotine|https://...")

  init            Generate starter .smithers/review.config.json + AI enrichment brief
    --preset <auto|zevm|guillotine|generic>
    --write                   Write .smithers/review.config.json
    --print                   Print generated config JSON to stdout
    --print-prompt            Print the AI enrichment prompt for bespoke repo tuning
    --check                   Verify existing config exists and validates cleanly

  check-config    Validate one or more review config files
    --config <path>           Config path (default: .smithers/review.config.json)
    --all-presets             Also validate bundled presets under tools/changeset_review/presets/

  collect         Emit deterministic changeset-telemetry.v1 JSON
  prompt          Emit the LLM synthesis prompt pack from telemetry
  synthesize      Synthesize changeset-narrative.v1 JSON from telemetry
  render          Render HTML/Markdown/Feed outputs from telemetry + narrative JSON
  serve           Build the interactive artifact and start a local HTTP preview server
    --port <n>                Listen port (default: 4173)
    --host <addr>             Bind host (default: 127.0.0.1)
`);
}

export function runCli(argv = process.argv.slice(2), cwd = process.cwd()) {
  const { command, flags, multiFlags } = parseArgs(argv);
  const repoRoot = flags.repo ? path.resolve(cwd, String(flags.repo)) : cwd;

  if (command === "help" || flags.help) {
    printHelp();
    return 0;
  }

  if (command === "init") {
    const preset = typeof flags.preset === "string" ? flags.preset : "auto";
    const targetPath = path.resolve(repoRoot, typeof flags.config === "string" ? flags.config : DEFAULT_CONFIG_REL_PATH);
    if (flags.check) {
      if (!fs.existsSync(targetPath)) {
        console.error(`changeset-review init --check failed: missing ${targetPath}`);
        return 1;
      }
      const loaded = loadReviewConfig(repoRoot, targetPath);
      console.log(`changeset-review config OK: ${loaded.configPath} (${loaded.config.subsystems.length} subsystems, ${loaded.config.lenses.length} lenses, ${loaded.config.onboarding.glossary.length} glossary terms)`);
      return 0;
    }

    const { profile, presetUsed, config } = generateConfigForRepo(repoRoot, { preset });
    if (flags["print-prompt"]) {
      console.log(buildConfigInitPrompt(profile, config));
      return 0;
    }
    if (flags.write) {
      writeFileEnsuringDir(targetPath, `${JSON.stringify(config, null, 2)}\n`);
      console.log(`Wrote ${path.relative(repoRoot, targetPath)} (preset=${presetUsed}, subsystems=${config.subsystems.length}, lenses=${config.lenses.length})`);
    }
    if (flags.print || !flags.write) {
      console.log(JSON.stringify(config, null, 2));
    }
    return 0;
  }

  if (command === "check-config") {
    const targets = [];
    const primary = path.resolve(repoRoot, typeof flags.config === "string" ? flags.config : DEFAULT_CONFIG_REL_PATH);
    targets.push(primary);
    if (flags["all-presets"]) {
      const presetsDir = path.resolve(repoRoot, "tools/changeset_review/presets");
      if (fs.existsSync(presetsDir)) {
        for (const f of fs.readdirSync(presetsDir).filter((x) => x.endsWith(".json")).sort()) {
          targets.push(path.join(presetsDir, f));
        }
      }
    }
    let failed = 0;
    for (const file of targets) {
      if (!fs.existsSync(file)) {
        console.error(`FAIL: missing config ${file}`);
        failed += 1;
        continue;
      }
      let parsed;
      try {
        parsed = JSON.parse(fs.readFileSync(file, "utf8"));
      } catch (err) {
        console.error(`FAIL: invalid JSON in ${file}: ${err.message}`);
        failed += 1;
        continue;
      }
      const res = validateConfig(parsed);
      const rel = path.relative(repoRoot, file);
      if (!res.valid) {
        console.error(`FAIL [${rel}]:\n  - ${res.errors.join("\n  - ")}`);
        failed += 1;
      } else {
        console.log(
          `PASS [${rel}]: ${parsed.repo.slug} (${parsed.onboarding.architectureLayers.length} layers, ${parsed.subsystems.length} subsystems, ${parsed.lenses.length} lenses, ${parsed.onboarding.glossary.length} glossary terms)`,
        );
        for (const w of res.warnings) console.warn(`  WARN [${rel}]: ${w}`);
      }
    }
    return failed > 0 ? 1 : 0;
  }

  const outDir = path.resolve(repoRoot, typeof flags["out-dir"] === "string" ? flags["out-dir"] : ".smithers/reports/changeset-review");

  if (command === "collect") {
    const { telemetry } = collectChangesetTelemetry(repoRoot, {
      base: typeof flags.base === "string" ? flags.base : null,
      head: typeof flags.head === "string" ? flags.head : null,
      rev: typeof flags.rev === "string" ? flags.rev : null,
      configPath: typeof flags.config === "string" ? flags.config : null,
      trustMode: typeof flags.trust === "string" ? flags.trust : "auto",
      runUphill: Boolean(flags["run-uphill"]),
      runBenchmarks: Boolean(flags["run-benchmarks"]),
    });
    const outPath = path.resolve(repoRoot, typeof flags.out === "string" ? flags.out : path.join(outDir, "telemetry.json"));
    writeFileEnsuringDir(outPath, `${JSON.stringify(telemetry, null, 2)}\n`);
    console.log(`Collected telemetry -> ${path.relative(repoRoot, outPath)} (${telemetry.diffStats.filesChanged} files, risk=${telemetry.risk.composite}/100)`);
    return 0;
  }

  if (command === "prompt") {
    let telemetry;
    let config;
    if (typeof flags.telemetry === "string") {
      telemetry = JSON.parse(fs.readFileSync(path.resolve(repoRoot, flags.telemetry), "utf8"));
      config = loadReviewConfig(repoRoot, typeof flags.config === "string" ? flags.config : null).config;
    } else {
      const collected = collectChangesetTelemetry(repoRoot, {
        base: typeof flags.base === "string" ? flags.base : null,
        head: typeof flags.head === "string" ? flags.head : null,
        rev: typeof flags.rev === "string" ? flags.rev : null,
        configPath: typeof flags.config === "string" ? flags.config : null,
      });
      telemetry = collected.telemetry;
      config = collected.config;
    }
    const prompt = buildLlmPrompt(telemetry, config);
    if (typeof flags.out === "string") {
      writeFileEnsuringDir(path.resolve(repoRoot, flags.out), prompt);
      console.log(`Wrote LLM review prompt -> ${flags.out}`);
    } else {
      console.log(prompt);
    }
    return 0;
  }

  if (command === "synthesize") {
    const telemetryPath = path.resolve(repoRoot, typeof flags.telemetry === "string" ? flags.telemetry : path.join(outDir, "telemetry.json"));
    const telemetry = JSON.parse(fs.readFileSync(telemetryPath, "utf8"));
    const { config } = loadReviewConfig(repoRoot, typeof flags.config === "string" ? flags.config : null);
    const narrative = synthesizeNarrative(telemetry, config, {
      llmMode: typeof flags.llm === "string" ? flags.llm : "off",
      llmStrategy: typeof flags["llm-strategy"] === "string" ? flags["llm-strategy"] : "single",
      model: typeof flags.model === "string" ? flags.model : null,
      narrativeFile: typeof flags.narrative === "string" ? path.resolve(repoRoot, flags.narrative) : null,
    });
    const outPath = path.resolve(repoRoot, typeof flags.out === "string" ? flags.out : path.join(outDir, "narrative.json"));
    writeFileEnsuringDir(outPath, `${JSON.stringify(narrative, null, 2)}\n`);
    console.log(`Synthesized narrative (${narrative.engine.mode}:${narrative.engine.model}) -> ${path.relative(repoRoot, outPath)}`);
    return 0;
  }

  if (command === "render" || command === "run" || command === "serve") {
    let telemetry;
    let config;
    let narrative;

    if (command === "render") {
      const telemetryPath = path.resolve(repoRoot, typeof flags.telemetry === "string" ? flags.telemetry : path.join(outDir, "telemetry.json"));
      const narrativePath = path.resolve(repoRoot, typeof flags.narrative === "string" ? flags.narrative : path.join(outDir, "narrative.json"));
      telemetry = JSON.parse(fs.readFileSync(telemetryPath, "utf8"));
      narrative = JSON.parse(fs.readFileSync(narrativePath, "utf8"));
      config = loadReviewConfig(repoRoot, typeof flags.config === "string" ? flags.config : null).config;
    } else {
      const collected = collectChangesetTelemetry(repoRoot, {
        base: typeof flags.base === "string" ? flags.base : null,
        head: typeof flags.head === "string" ? flags.head : null,
        rev: typeof flags.rev === "string" ? flags.rev : null,
        configPath: typeof flags.config === "string" ? flags.config : null,
        trustMode: typeof flags.trust === "string" ? flags.trust : "auto",
        runUphill: Boolean(flags["run-uphill"]),
        runBenchmarks: Boolean(flags["run-benchmarks"]),
      });
      telemetry = collected.telemetry;
      config = collected.config;
      narrative = synthesizeNarrative(telemetry, config, {
        llmMode: typeof flags.llm === "string" ? flags.llm : "off",
        llmStrategy: typeof flags["llm-strategy"] === "string" ? flags["llm-strategy"] : "single",
        model: typeof flags.model === "string" ? flags.model : null,
        narrativeFile: typeof flags.narrative === "string" ? path.resolve(repoRoot, flags.narrative) : null,
      });
    }

    const artifactUrl = typeof flags["artifact-url"] === "string" ? flags["artifact-url"] : null;
    const relatedLinks = parseRelatedLinks(multiFlags["related-link"]);
    const outHtml = path.resolve(repoRoot, typeof flags["out-html"] === "string" ? flags["out-html"] : path.join(outDir, "index.html"));
    const outMd = path.resolve(repoRoot, typeof flags["out-md"] === "string" ? flags["out-md"] : path.join(outDir, "review-comment.md"));
    const outFeed = path.resolve(repoRoot, typeof flags["out-feed"] === "string" ? flags["out-feed"] : path.join(outDir, "review-feed.json"));
    const outBundle = path.resolve(repoRoot, typeof flags["out-bundle"] === "string" ? flags["out-bundle"] : path.join(outDir, "review-bundle.json"));

    const markdown = renderMarkdownSummary(telemetry, narrative, config, { artifactUrl });
    const html = renderChangesetReviewHtml(telemetry, narrative, config, markdown, { relatedLinks });
    const feed = buildFactoryFeedPayload(telemetry, narrative, config, { artifactUrl });

    writeFileEnsuringDir(outHtml, html);
    writeFileEnsuringDir(outMd, `${markdown}\n`);
    writeFileEnsuringDir(outFeed, `${JSON.stringify(feed, null, 2)}\n`);
    writeFileEnsuringDir(outBundle, `${JSON.stringify({ telemetry, narrative }, null, 2)}\n`);

    if (typeof flags["publish-docs"] === "string") {
      const pubPath = path.resolve(repoRoot, flags["publish-docs"]);
      writeFileEnsuringDir(pubPath, html);
      console.log(`Published interactive review artifact -> ${path.relative(repoRoot, pubPath)}`);
    }

    console.log(
      [
        `Changeset Review complete [${telemetry.vcs.base.shortSha}..${telemetry.vcs.head.shortSha}]`,
        `  Verdict : ${telemetry.risk.verdict.label} (Risk ${telemetry.risk.composite}/100 · ${telemetry.risk.band.toUpperCase()} · ~${telemetry.risk.reviewMinutes}m)`,
        `  Scope   : ${telemetry.diffStats.filesChanged} files (+${telemetry.diffStats.additions}/-${telemetry.diffStats.deletions}), ${telemetry.blastRadius.summary.directCallersCount} direct callers, ${telemetry.benchmarks.affectedSuites.length}/${telemetry.benchmarks.totalSuites} bench suites affected`,
        `  Engine  : ${narrative.engine.mode} (${narrative.engine.model}) · Trust: ${telemetry.trust.label}`,
        `  HTML    : ${path.relative(repoRoot, outHtml)} (${Math.round(Buffer.byteLength(html) / 1024)} KiB)`,
        `  Markdown: ${path.relative(repoRoot, outMd)}`,
        `  Feed    : ${path.relative(repoRoot, outFeed)}`,
      ].join("\n"),
    );

    if (command === "serve") {
      const port = Number(flags.port || 4173);
      const host = typeof flags.host === "string" ? flags.host : "127.0.0.1";
      const server = createReviewHttpServer({ html, telemetry, narrative, markdown, feed });
      const shutdown = () => {
        server.close(() => process.exit(0));
      };
      process.once("SIGINT", shutdown);
      process.once("SIGTERM", shutdown);
      server.listen(port, host, () => {
        const addr = server.address();
        const actualPort = typeof addr === "object" && addr ? addr.port : port;
        console.log(`\nServing interactive Changeset Review at http://${host}:${actualPort}/`);
        console.log(`  JSON APIs: /api/telemetry.json  /api/narrative.json  /api/review-feed.json  /api/review-comment.md  /health`);
        console.log("  Press Ctrl+C to stop.");
      });
    }
    return 0;
  }

  console.error(`Unknown command: ${command}`);
  printHelp();
  return 1;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  try {
    const code = runCli();
    if (code !== 0) process.exit(code);
    process.exitCode = 0;
  } catch (err) {
    console.error(`changeset-review error: ${err?.stack || err}`);
    process.exit(1);
  }
}
