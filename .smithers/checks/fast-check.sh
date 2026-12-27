#!/bin/sh
# Fast local/sandbox tier-1 check for evmts/zevm (completes in a few seconds).
set -eu

node tools/docs_mirror.mjs
node tools/generate_llms_txt.mjs --check
node tools/home_projection.mjs --check
node tools/wiki_sync.mjs --check
node tools/observability_lint.mjs
node tools/bench_deps_check.mjs
node evals/validate-suite.mjs
node tools/changeset_review.mjs check-config --all-presets
node npm/zevm/scripts/verify-release.cjs
node npm/zevm/scripts/index-smoke.mjs
node npm/zevm/scripts/full-client-consumer.mjs --runtime-only
node --test cloudflare/zevm-docs-worker/test/*.test.js
if command -v z3 >/dev/null 2>&1; then
  node cloudflare/zevm-docs-worker/test/prove-redirects.js
  node npm/zevm/scripts/browser-asset-smoke.mjs --prove
else
  node npm/zevm/scripts/browser-asset-smoke.mjs
fi
node --test tools/bench_deps_check.test.mjs tools/verify_release.test.mjs tools/audit_report.test.mjs tools/home_projection.test.mjs tools/wiki_sync.test.mjs tools/sandbox_auth.test.mjs tools/generate_llms_txt.test.mjs tools/devx_tools.test.mjs tools/changeset_review/test/changeset_review.test.mjs .smithers/playground/run.test.mjs
for f in npm/zevm/src/*.js npm/zevm/scripts/*.cjs tools/*.mjs tools/*.js tools/changeset_review/*.mjs tools/changeset_review/lib/*.mjs tools/changeset_review/test/*.mjs; do
  [ -e "$f" ] || continue
  node --check "$f"
done
echo "fast-check: all checks passed"
