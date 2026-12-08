#!/usr/bin/env bash
set -euo pipefail
root=/mnt/zevm-expb
db=$(realpath "${1:?pass the database directory}")
run=$(realpath "${2:?pass an empty node run directory}")
test "$(findmnt -n -o LABEL -T "$db")" = zevm-expb
test "$(findmnt -n -o LABEL -T "$run")" = zevm-expb
test -s "$root/tools/jwt.hex"
cd "$run"
peers=(--Init.PeerManagerEnabled false --Network.MaxActivePeers 0)
if [[ "${EXPB_SERVE_PEER:-0}" == 1 ]]; then
  peers=(--Init.PeerManagerEnabled true --Network.MaxActivePeers 1)
fi
exec "${EXPB_NETHERMIND_BINARY:-$root/tools/nethermind/nethermind}" --config mainnet_archive \
  --data-dir "$run" --Init.BaseDbPath "$db" --FlatDb.Enabled true --FlatDb.HistoryEnabled true \
  --Snapshot.Enabled false --Init.DiscoveryEnabled false --Network.Bootnodes '[]' \
  --Network.LocalIp 127.0.0.1 --Network.ExternalIp 127.0.0.1 --Network.EnableExternalIpResolution false \
  --Network.P2PPort 30304 --Network.DiscoveryPort 30304 "${peers[@]}" \
  --JsonRpc.Enabled true --JsonRpc.Host 127.0.0.1 --JsonRpc.Port 18545 \
  --JsonRpc.EngineHost 127.0.0.1 --JsonRpc.EnginePort 18551 --JsonRpc.JwtSecretFile "$root/tools/jwt.hex" \
  --JsonRpc.EnabledModules '[Eth,Net,Web3,Admin]' --log INFO
