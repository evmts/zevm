#!/usr/bin/env bash
set -euo pipefail
cd /mnt/zevm-expb
test "$(findmnt -n -o LABEL -T .)" = zevm-expb
artifact=mainnet-archive-flat-history-26032570.tar.zst
uri=https://mainnet-archive-snapshot.nethermind.dev/mainnet/archive/$artifact
sum=a0b07bcf2b52d08572cb68e9e5809f75cd9ab2f1d34b9a5a685edc0209a3611b
mkdir -p download
date -u '+download-start %FT%TZ' >> milestones
aria2c --no-conf --continue=true --max-connection-per-server=8 --split=8 --min-split-size=128M --file-allocation=none --auto-file-renaming=false --max-tries=5 --retry-wait=10 --connect-timeout=15 --timeout=60 --summary-interval=60 --show-console-readout=false --download-result=full --checksum="sha-256=$sum" --dir="$PWD/download" --out="$artifact" "$uri"
test "$(stat -c '%s' "download/$artifact")" = 1996070612924
date -u '+download-checksum-verified %FT%TZ' >> milestones
btrfs subvolume create "$PWD/nethermind-original"
tar -I zstd --extract --file="download/$artifact" --directory=nethermind-original --strip-components=1 --no-same-owner --no-same-permissions
test -n "$(ls -A nethermind-original)"
date -u '+snapshot-extracted %FT%TZ' >> milestones
