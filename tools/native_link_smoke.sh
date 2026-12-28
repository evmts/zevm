#!/usr/bin/env bash
# Exercise checkout and digest against real, dirty jj workspaces with no remotes.
set -euo pipefail
cd "$(dirname "$0")/.."
base=$(mktemp -d "${TMPDIR:-/tmp}/zevm native #.XXXXXXXX")
trap 'rm -rf "$base"' EXIT
cp native-dependencies.json "$base/"
mkdir "$base/tools"
cp tools/{checkout-native.sh,native_deps_digest.mjs} "$base/tools/"
cd "$base"
base=$(pwd -P)
export HOME="$base/home" XDG_CONFIG_HOME="$base/config" ZEVM_NATIVE_URL_BASE="$base/offline"
mkdir -p "$HOME" "$XDG_CONFIG_HOME"
names=(voltaire guillotine-mini guillotine)
args=()
for name in "${names[@]}"; do
  jj --no-pager git init --colocate --quiet "$name"
  marker=build.zig
  if [ "$name" = guillotine ]; then
    mkdir -p "$name/src/frame"
    marker=src/frame/frame.zig
  fi
  echo original > "$name/$marker"
  jj --no-pager --config user.name=fixture --config user.email=test@example.invalid --repository "$name" commit --quiet -m fixture
  echo modified > "$name/$marker"
  args+=(--link "$name=$base/$name")
done
working_copies() {
  for name in "${names[@]}"; do
    jj --no-pager --ignore-working-copy --repository "$name" log -r @ --no-graph -T commit_id
  done
}
before=$(working_copies)
bash tools/checkout-native.sh "${args[@]}"
bash tools/checkout-native.sh --status
node tools/native_deps_digest.mjs
test "$(wc -l < .native-deps.digest)" -eq 3
test "$before" = "$(working_copies)"
for name in "${names[@]}"; do
  marker=build.zig
  if [ "$name" = guillotine ]; then marker=src/frame/frame.zig; fi
  test "$(cat "$name/$marker")" = modified
  test -L ".deps/$name"
done
echo 'all 3 linked jj checkouts preserved'
