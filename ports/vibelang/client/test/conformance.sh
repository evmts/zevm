#!/usr/bin/env bash
# Runs build/conformance over fixture trees in parallel shards and sums the result.
#   bash test/conformance.sh LABEL DIR...      SHARDS=4 OUT=build/results
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; shards="${SHARDS:-4}"; out="${OUT:-$here/build/results}"; label="$1"; shift
mkdir -p "$out"; rm -f "$out/$label".*.txt
for ((i = 0; i < shards; i++)); do "$here/build/conformance" --shard="$i/$shards" --verbose "$@" >"$out/$label.$i.txt" 2>&1 & done
wait
node -e '
const fs=require("fs"),[dir,label,n]=process.argv.slice(1);const t={};let shards=0;
for(let i=0;i<n;i++){const s=fs.readFileSync(`${dir}/${label}.${i}.txt`,"utf8").split("\n").find(l=>l.startsWith("SUMMARY "));if(!s)continue;shards++;
for(const[k,v]of Object.entries(JSON.parse(s.slice(8))))t[k]=k==="ms"?Math.max(t[k]||0,v):(t[k]||0)+v}
console.log(label,JSON.stringify(t),`shards ${shards}/${n}`);process.exit(shards==n&&t.tests>0&&t.failed===0?0:1)' "$out" "$label" "$shards"
