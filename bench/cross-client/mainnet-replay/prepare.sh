#!/usr/bin/env bash
# Regenerate this specific mainnet range using the pinned EXPB generator.
set -euo pipefail
umask 077
here="$(dirname "$(realpath "$0")")"
root="$(realpath -m "${1:?pass a fresh output directory}")"
mkdir "$root"
mkdir "$root/tool" "$root/inputs"
curl --fail --silent --show-error --location \
  https://codeload.github.com/NethermindEth/execution-payloads-benchmarks/tar.gz/880f4dc7523224b011a8d5526b0cc77d259bde94 \
  | tar xz --strip-components=1 -C "$root/tool"
UV_PROJECT_ENVIRONMENT="$root/env" uv sync --project "$root/tool" --frozen --python 3.13 --no-dev
cp "$here/nethermind-snapshot.json" "$root/inputs/"
"$root/env/bin/expb" generate-payloads \
  --rpc-url "${EXECUTION_RPC:-https://ethereum-rpc.publicnode.com}" \
  --beacon-url "${BEACON_API:-https://ethereum-beacon-api.publicnode.com}" \
  --network mainnet --start-block 26032571 --end-block 26032698 \
  --output-dir "$root/inputs" --threads 2
"$root/env/bin/python" "$here/verify-input.py" "$root/inputs" \
  --rpc "${VERIFY_RPC:-https://ethereum-rpc.publicnode.com}" > "$root/inputs/manifest.json"
"$root/env/bin/python" - "$root/inputs/manifest.json" "$here/manifest.json" <<'PY'
import json
import sys
from pathlib import Path
generated, pinned = (json.loads(Path(name).read_text()) for name in sys.argv[1:])
if generated != pinned:
    raise SystemExit("Generated mainnet inputs differ from the pinned manifest")
PY
