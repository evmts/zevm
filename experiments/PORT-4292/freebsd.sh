#!/bin/sh
# Run on FreeBSD x64: pkg install node22 npm-node22 && sh freebsd.sh
# Installs the published packages in a new directory and runs, in order:
#   1. today's loader with the platform package present
#   2. today's loader with the platform package missing
#   3. the tests, then the benchmark, against the native addon
# It also runs on other supported hosts, where it tests that host's addon.
set -eu
version=${ZEVM_VERSION:-0.2.0}
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(mktemp -d)
mkdir "$root/with" "$root/without"
echo "== $(uname -srm), node $(node --version), @evmts/zevm $version, in $root"
npm install --prefix "$root/with" --ignore-scripts --no-audit --no-fund "@evmts/zevm@$version"
npm install --prefix "$root/without" --ignore-scripts --no-audit --no-fund --omit=optional "@evmts/zevm@$version"
try='import("@evmts/zevm").then(({ NativeNode }) => { const node = new NativeNode();
  console.log("starts:", node.rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\"}")); node.close(); },
  (error) => console.log("fails:", error.message.split("\n")[0]))'
echo "== today, platform package installed"; (cd "$root/with" && node -e "$try")
echo "== today, platform package missing"; (cd "$root/without" && node -e "$try")
export ZEVM_WASM_PATH="$root/without/node_modules/@evmts/zevm/src/zevm.wasm"
for addon in "$root"/with/node_modules/@evmts/zevm-*/zevm.node; do
  if node -e 'require(process.argv[1])' "$addon" 2>/dev/null; then ZEVM_NATIVE_PATH=$addon; export ZEVM_NATIVE_PATH; fi
done
echo "== native addon under test: ${ZEVM_NATIVE_PATH:-none loads}"
node --test "$here/chain-image.test.mjs"
node "$here/bench.mjs"
