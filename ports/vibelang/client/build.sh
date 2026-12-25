#!/usr/bin/env bash
# VIBELANG points to the maintenance/0.0.x compiler at 1ac0a844.
# VIBE_TARGET=native explicitly requests native preview, without a Bun fallback.
set -euo pipefail
cd "$(dirname "$0")"
: "${VIBELANG:?set VIBELANG to the pinned vibelang executable}"
[ -d node_modules ] || npm ci --ignore-scripts --no-audit --no-fund
out=build
flags=()
case "${VIBE_TARGET:-bun}" in
  bun) ;;
  native) out=build/native; flags=(--target=native --preview-native) ;;
  *) echo 'VIBE_TARGET must be bun or native' >&2; exit 2 ;;
esac
mkdir -p "$out"
# The AOT cannot embed a file. Keep generated genesis data out of version control.
node tools/alloc-data.mjs ../../../src/network_presets > src/alloc_data.ts
programs=("$@")
[ ${#programs[@]} -gt 0 ] || programs=(conformance zevm vectors light)
for p in "${programs[@]}"; do
  case "$p" in conformance|zevm|vectors|light) ;; *) echo "unknown program: $p" >&2; exit 2 ;; esac
  "$VIBELANG" aot "src/$p.vibe" ${flags[@]+"${flags[@]}"} -o "$out/$p"
done
