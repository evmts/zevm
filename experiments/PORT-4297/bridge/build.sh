#!/bin/sh
# usage: sh build.sh <output-dir>    needs clang and lld-link, no Windows SDK
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$1"
clang --target=aarch64-pc-windows-msvc -O2 -ffreestanding -fno-builtin -fno-stack-protector -fasynchronous-unwind-tables \
  -Wall -Wextra -Werror -c "$here/bridge.c" -o "$1/bridge.obj"
lld-link /dll /nodefaultlib /noimplib /entry:zevm_bridge_entry /machine:arm64 /timestamp:0 \
  "/out:$1/bridge.dll" "$1/bridge.obj"
