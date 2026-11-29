#!/usr/bin/env bash
# Checks out the native dependencies pinned in native-dependencies.json.
#
#   bash tools/checkout-native.sh                    voltaire and guillotine-mini siblings
#   bash tools/checkout-native.sh --with-guillotine  also the pinned Guillotine sources
#   bash tools/checkout-native.sh --guillotine-only  only the pinned Guillotine sources
#
# Guillotine is not a sibling checkout: the build reads an owned jj clone at
# .zig-cache/native/guillotine-<revision> whose working-copy parent is the pin,
# so an unpinned ../guillotine working tree can never leak into a ZEVM build.
# ZEVM_GUILLOTINE_SOURCE overrides the clone source (for example a local mirror).
set -euo pipefail
cd "$(dirname "$0")/.."

with_guillotine="${ZEVM_WITH_GUILLOTINE:-0}"
with_siblings=1
for argument in "$@"; do
  case "$argument" in
    --with-guillotine) with_guillotine=1 ;;
    --guillotine-only) with_guillotine=1; with_siblings=0 ;;
    *) echo "Unknown argument: $argument" >&2; exit 2 ;;
  esac
done

pinned() {
  local dependency=$1 field=$2 pattern=$3 value
  value=$(jq -er --arg name "$dependency" --arg field "$field" '.[$name][$field]' native-dependencies.json)
  [[ "$value" =~ $pattern ]] || { echo "Invalid $dependency $field: $value" >&2; exit 1; }
  printf '%s' "$value"
}

siblings=(voltaire guillotine-mini)
[ "$with_siblings" = 1 ] || siblings=()
for dependency in ${siblings[@]+"${siblings[@]}"}; do
  repository=$(pinned "$dependency" repository '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')
  revision=$(pinned "$dependency" revision '^[0-9a-f]{40}$')
  destination="../$dependency"
  if [ ! -e "$destination" ]; then
    git init "$destination"
    git -C "$destination" remote add origin "https://github.com/${repository}.git"
    git -C "$destination" fetch --depth 1 origin "$revision"
    git -C "$destination" checkout --detach FETCH_HEAD
  fi
  if [ "$dependency" = voltaire ]; then
    # Build inputs only; the optional skills submodule requires SSH credentials.
    git -C "$destination" submodule update --init --recursive -- packages/voltaire-zig/lib/libwally-core vendor/execution-apis
  fi
  test "$(git -C "$destination" rev-parse HEAD)" = "$revision"
done

# Checks out `src/` of one pinned commit into an owned jj clone at
# <destination>. The clone is sparse (only `src/`), its working-copy parent is
# the pin, and any local edit makes the check fail, so the tree the build reads
# is exactly the pinned revision.
provision_jj_checkout() {
  local source=$1 revision=$2 destination=$3 staging
  if [ ! -d "$destination/.jj" ]; then
    mkdir -p "$(dirname "$destination")"
    staging=$(mktemp -d "$destination.staging.XXXXXX")
    jj git clone --quiet --no-colocate "$source" "$staging/clone"
    jj --repository "$staging/clone" --quiet sparse set --clear --add src
    jj --repository "$staging/clone" --quiet new "$revision"
    rm -rf "$destination"
    mv "$staging/clone" "$destination"
    rmdir "$staging"
  fi
  test "$(jj --repository "$destination" log -r @- --no-graph -T commit_id)" = "$revision" ||
    { echo "$destination is not at $revision" >&2; return 1; }
  test -z "$(jj --repository "$destination" diff --summary)" ||
    { echo "$destination has local edits; remove it and rerun" >&2; return 1; }
  test -f "$destination/src/evm.zig"
}

if [ "$with_guillotine" = 1 ]; then
  repository=$(pinned guillotine repository '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')
  revision=$(pinned guillotine revision '^[0-9a-f]{40}$')
  provision_jj_checkout \
    "${ZEVM_GUILLOTINE_SOURCE:-https://github.com/${repository}.git}" \
    "$revision" \
    ".zig-cache/native/guillotine-$revision"
  echo "guillotine: $revision at .zig-cache/native/guillotine-$revision"
fi
