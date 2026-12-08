#!/usr/bin/env bash
set -euo pipefail
expected=${1:?pass the name of the new dedicated benchmark VM}
test "$(hostname -s)" = "$expected"
test "$(curl -fsS -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/name)" = "$expected"
shopt -s nullglob
devices=(/dev/disk/by-id/google-local-nvme-ssd-*)
test "${#devices[@]}" = 16
for device in "${devices[@]}"; do
  test "$(lsblk -dnbo TYPE,SIZE "$device" | xargs)" = 'disk 402653184000'
  test -z "$(lsblk -nr -o MOUNTPOINTS "$device" | xargs)"
  signature=$(sudo wipefs --no-act --output TYPE --noheadings "$device")
  test -z "$signature"
done
sudo nft -f - <<'RULE'
add table inet expb_budget
add chain inet expb_budget output { type filter hook output priority 0; policy accept; }
add rule inet expb_budget output ip daddr != { 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16 } quota over 68719476736 bytes drop
RULE
sudo mkfs.btrfs -L zevm-expb -d raid0 -m raid1 "${devices[@]}" >/dev/null
sudo mkdir -p /mnt/zevm-expb
sudo mount -o noatime /dev/disk/by-label/zevm-expb /mnt/zevm-expb
sudo chown "$(id -u):$(id -g)" /mnt/zevm-expb
df -h /mnt/zevm-expb
