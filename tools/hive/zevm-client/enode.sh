#!/usr/bin/env sh
set -eu

rpc_url="${ZEVM_HIVE_RPC_URL:-http://127.0.0.1:8545}"
response="$(curl -fsS -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"admin_nodeInfo","params":[]}' \
  "$rpc_url")"
enode="$(printf '%s' "$response" | jq -er '.result.enode // empty')"
if [ -z "$enode" ]; then
  echo "error: node at $rpc_url did not return an enode (ZEVM does not implement devp2p)" >&2
  exit 1
fi
printf '%s\n' "$enode"
