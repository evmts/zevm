/**
 * Zero-dependency local HTTP preview & JSON API server for Changeset Review artifacts.
 *
 * Endpoints:
 *   GET /                       Interactive HTML artifact
 *   GET /api/telemetry.json     Deterministic changeset-telemetry.v1 JSON
 *   GET /api/narrative.json     Grounded changeset-narrative.v1 JSON
 *   GET /api/review-feed.json   Smithers Factory feed JSON
 *   GET /api/review-comment.md  GitHub PR / Smithers Change Markdown summary
 *   GET /health                 Compact readiness & provenance JSON
 */

import http from "node:http";

export function createReviewHttpServer({ html, telemetry, narrative, markdown, feed }) {
  const telemetryJson = `${JSON.stringify(telemetry, null, 2)}\n`;
  const narrativeJson = `${JSON.stringify(narrative, null, 2)}\n`;
  const feedJson = `${JSON.stringify(feed, null, 2)}\n`;
  const healthJson = `${JSON.stringify({
    ok: true,
    repo: telemetry.repo?.slug || "unknown",
    range: `${telemetry.vcs?.base?.shortSha || ""}..${telemetry.vcs?.head?.shortSha || ""}`,
    riskComposite: telemetry.risk?.composite ?? null,
    verdict: telemetry.risk?.verdict?.code ?? null,
    engine: narrative.engine?.mode ?? "deterministic",
  })}\n`;

  const secHeaders = {
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
  };

  return http.createServer((req, res) => {
    const pathname = new URL(req.url || "/", "http://127.0.0.1").pathname;
    if (req.method !== "GET" && req.method !== "HEAD") {
      res.writeHead(405, { ...secHeaders, "Content-Type": "text/plain; charset=utf-8" });
      res.end("Method Not Allowed\n");
      return;
    }

    if (pathname === "/" || pathname === "/index.html") {
      res.writeHead(200, { ...secHeaders, "Content-Type": "text/html; charset=utf-8" });
      res.end(req.method === "HEAD" ? "" : html);
      return;
    }
    if (pathname === "/api/telemetry.json") {
      res.writeHead(200, { ...secHeaders, "Content-Type": "application/json; charset=utf-8" });
      res.end(req.method === "HEAD" ? "" : telemetryJson);
      return;
    }
    if (pathname === "/api/narrative.json") {
      res.writeHead(200, { ...secHeaders, "Content-Type": "application/json; charset=utf-8" });
      res.end(req.method === "HEAD" ? "" : narrativeJson);
      return;
    }
    if (pathname === "/api/review-feed.json") {
      res.writeHead(200, { ...secHeaders, "Content-Type": "application/json; charset=utf-8" });
      res.end(req.method === "HEAD" ? "" : feedJson);
      return;
    }
    if (pathname === "/api/review-comment.md") {
      res.writeHead(200, { ...secHeaders, "Content-Type": "text/markdown; charset=utf-8" });
      res.end(req.method === "HEAD" ? "" : `${markdown}\n`);
      return;
    }
    if (pathname === "/health") {
      res.writeHead(200, { ...secHeaders, "Content-Type": "application/json; charset=utf-8" });
      res.end(req.method === "HEAD" ? "" : healthJson);
      return;
    }

    res.writeHead(404, { ...secHeaders, "Content-Type": "text/plain; charset=utf-8" });
    res.end("Not Found\n");
  });
}
