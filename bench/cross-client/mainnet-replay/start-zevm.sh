#!/usr/bin/env bash
set -euo pipefail
root=/mnt/zevm-expb
db=$(realpath "${1:?pass the database directory}")
run=$(realpath "${2:?pass the node working directory}")
test "$(findmnt -n -o LABEL -T "$db")" = zevm-expb
test "$(findmnt -n -o LABEL -T "$run")" = zevm-expb
test -s "$root/tools/jwt.hex"
cd "$run"
binary=${EXPB_ZEVM_BINARY:-$root/tools/zevm-reviewed}
chain=(--network mainnet)
if [[ -n "${EXPB_CHAIN_CONFIG:-}" ]]; then chain=(--config "$EXPB_CHAIN_CONFIG"); fi
policy=(--persistence adaptive --storage-lookahead)
if [[ "${EXPB_ZEVM_BASELINE:-0}" == 1 ]]; then policy=(); fi
peers=()
if [[ -n "${EXPB_PEER_ENODE:-}" ]]; then
  peers=(--snap --p2p-port 30305 --max-peers 1 --bootnodes "$EXPB_PEER_ENODE")
fi
export ZEVM_WORKER_BUDGET=${ZEVM_WORKER_BUDGET:-6}
export ZEVM_SPECULATIVE_EXECUTION=${ZEVM_SPECULATIVE_EXECUTION:-1}
exec "$binary" "${chain[@]}" --datadir "$db" --storage-engine flat_lsm --cache-mb 4096 \
  --sync-mode snap "${policy[@]}" "${peers[@]}" \
  --engine-host 127.0.0.1 --engine-port 18552 --authrpc.jwtsecret "$root/tools/jwt.hex" \
  --host 127.0.0.1 --port 18546 --metrics-host 127.0.0.1 --metrics-port 16060
