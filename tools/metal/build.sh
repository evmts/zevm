#!/usr/bin/env bash
# Run at the zEVM root. The GPU checkout and toolchain are separate from the CPU pins.
set -euo pipefail
src=${1:?Expected path to the Guillotine checkout}
zig=${GPU_ZIG:-zig}
if [[ $(uname -sm) != "Darwin arm64" || $("$zig" version) != 0.17.1 ]]; then
  echo "Expected Apple silicon and GPU_ZIG pointing to Zig 0.17.1" >&2
  exit 1
fi
out=.deps/metal
mkdir -p "$out"
gpu="$src/tools/gpu-evm"
for name in exec_interp settle; do
  xcrun metal -std=metal3.2 -O2 -Wno-unused-function -I "$gpu/shaders" \
    -c "$gpu/shaders/$name.metal" -o "$out/$name.air"
done
xcrun metallib "$out/exec_interp.air" "$out/settle.air" -o "$out/engine.metallib"
xcrun clang -c -fobjc-arc -O2 "$gpu/metal/bridge.m" -o "$out/metal.o"
"$zig" build-lib -O ReleaseSafe -lc "$out/metal.o" -femit-bin="$out/libzevm_metal.a" \
  --dep gpu --dep abi -Mroot=tools/metal/bridge.zig \
  --dep metallib "-Mgpu=$gpu/gpu.zig" "-Mmetallib=$out/engine.metallib" -Mabi=src/gpu_abi.zig
