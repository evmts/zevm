#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for dependency in voltaire guillotine-mini; do
  repository=$(jq -er --arg name "$dependency" '.[$name].repository' native-dependencies.json)
  [[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "Invalid $dependency repository: $repository" >&2; exit 1; }
  revision=$(jq -er --arg name "$dependency" '.[$name].revision' native-dependencies.json)
  [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || { echo "Invalid $dependency revision" >&2; exit 1; }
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
