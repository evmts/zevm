#!/usr/bin/env bash
# One-command source build: place the pinned native dependencies in .deps/,
# then run `zig build` with the pinned Zig. Extra arguments go to `zig build`.
#
#   bash tools/build.sh                         build zig-out/bin/zevm
#   bash tools/build.sh test                    run the unit test graph
#   bash tools/build.sh -Doptimize=ReleaseFast  optimized build
set -euo pipefail
cd "$(dirname "$0")/.."

# mise.toml, build.zig.zon (minimum_zig_version) and CI all pin this version.
zig_version=$(sed -n 's/^zig = "\(.*\)"$/\1/p' mise.toml)
[ -n "$zig_version" ] || { echo "build: cannot read the Zig version from mise.toml" >&2; exit 1; }

bash tools/checkout-native.sh

if command -v zig >/dev/null 2>&1 && [ "$(zig version)" = "$zig_version" ]; then
  exec zig build "$@"
fi
if command -v mise >/dev/null 2>&1; then
  exec mise exec "zig@$zig_version" -- zig build "$@"
fi
echo "build: Zig $zig_version is required (found: $(command -v zig >/dev/null 2>&1 && zig version || echo none))." >&2
echo "build: install it from https://ziglang.org/download/ or run \`mise install\`." >&2
exit 1
