ZEVM supports **three deployment profiles** controlled via CLI `--mode trusted | light` and full-node flags:

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).
>
> This page is an operational summary. For full-node flags and production tuning, see [Full-Node Configuration](./full-node).

- **Ethereum Full Node** (`--mode trusted` default + `--network`, `--storage-engine flat_lsm`, `--engine-port`, `--p2p-port`): disk-backed execution client with Guillotine EVM, `FlatDB`+`PathTrie`+`NativeFlatKv` LSM, Engine API v1–v5, and devp2p `eth/69`/`eth/68`/`snap/1`
- **Trustless Light Client** (`--mode light`): read-only proof-backed, consensus-anchored client (`--consensus-rpc-url`, `--execution-rpc-url`)
- **Local Dev / Fork Node** (`--mode trusted` default): writable local Ethereum devnet with optional `--fork-url` / `--fork-follow` upstream overlay

Full-node operation and forking are configurations inside `--mode trusted`, not separate `--mode` enum values.

## Current Public Contract

Use canonical scope sources instead of repeating the full checklist:

- product/runtime and transport boundaries: [Canonical Specs](../canonical-specs)
- startup/config behavior and precedence: this page and mode pages in this section
- release/build pins and baked defaults: [Release Metadata Runbook](../release-metadata-runbook)
- deferred-surface promotion and boundary/graduation criteria: [Specs And Process](../specs-and-process#deferred-surface-promotion-and-phase-1-boundary-and-graduation-criteria)

The current contract remains source-first; release artifact jobs may publish CLI/C ABI/npm artifacts, while installer UX, signing/notarization, and byte-identical binary reproducibility guarantees are out of scope.

## Shared CLI Flags

| Flag | Type | Default |
| --- | --- | --- |
| `--config` | JSON file path | none (when provided, config must include exactly one `mode` branch) |
| `--mode` | `trusted` or `light` | `trusted` (effective only when neither `--config` nor explicit `--mode` is supplied) |
| `--host` | bind host | `127.0.0.1` |
| `--port` | TCP port | `8545` |
| `--engine-host` | Engine API bind host | disabled unless `--engine-host`, `--engine-port`, `--authrpc.jwtsecret`, or top-level `engineRpc` is supplied |
| `--engine-port` | Engine API TCP port | `8551` when Engine API is enabled |
| `--authrpc.jwtsecret` | file with a hex-encoded 32-byte Engine JWT secret | `.zevm/jwtsecret`, created (`0600`) on first start |
| `--metrics-host` | observability HTTP bind host (requires `--metrics-port`) | `127.0.0.1` |
| `--metrics-port` | observability HTTP port (`/metrics`, `/healthz`, `/readyz`, `/debug/*`) | disabled |
| `--debug-shadow-rpc` | reference Geth JSON-RPC URL for live fail-fast shadow diff | disabled |
| `--debug-shadow-engine` | reference Geth Engine API URL for live shadow diff (trusted mode only) | disabled |
| `--debug-shadow-dump` | path for mode `0600` redacted JSON divergence artifact | disabled |
| `--debug-shadow-raw-dump` | opt in to unredacted bodies in divergence dumps | `false` |
| `--debug-shadow-no-abort` | log divergences without fail-fast `exit(134)` / `exit(135)` | `false` |
| `-h`, `--help` | print usage and exit | |
| `-V`, `--version` | print the version and exit | |

Subcommands:
- `zevm mcp` starts the built-in Model Context Protocol (MCP `2024-11-05`) JSON-RPC 2.0 server over stdio; see [Native MCP Server & Agent Skill](../../quickstart/mcp-and-agent-skill).

Environment variables:
- `ZEVM_LOG_LEVEL=err|warn|info|debug` sets structured stderr JSON log verbosity (default `info`).
- `ZEVM_PROFILE=1` (or `ZEVM_PROFILE=log` to print per-block 16-stage breakdowns to `stderr`) enables nanosecond execution telemetry and ring-buffered span capture (zero overhead when off).
- `ZEVM_TRACE_FILE=<path>` enables telemetry and atomically flushes Chrome Trace / Perfetto JSON spans to `<path>` on graceful exit and before shadow-diff abort.
- `OTEL_EXPORTER_OTLP_ENDPOINT=<url>` (with optional `OTEL_EXPORTER_OTLP_HEADERS`) enables span capture and periodic 15 s + shutdown/abort OTLP/HTTP JSON span push.
- `ZEVM_SHADOW_DUMP_PATH=<path>` and `ZEVM_SHADOW_RAW_DUMP=1` configure default shadow-diff dump path and unredacted capture.

## RPC Exposure And Hardening

ZEVM serves JSON-RPC over plain HTTP and, on the same port, WebSocket. ZEVM does not provide built-in TLS or authentication on the main JSON-RPC listener; only the optional Engine API listener checks a JWT.
`--host 127.0.0.1` keeps the listener local to the machine.
Binding `--host` to a non-loopback interface (for example, `0.0.0.0`) exposes RPC to any network path that can reach that interface.

The optional Engine API listener is trusted-mode only and is disabled by default. Enable it with CLI `--engine-host` / `--engine-port` / `--authrpc.jwtsecret` or a top-level config `engineRpc` object. Its JWT secret comes from the file named by `--authrpc.jwtsecret` (`engineRpc.jwtSecretFile`); without one, ZEVM loads `.zevm/jwtsecret` or creates it with a random secret and mode `0600`. Enabling the Engine listener, or binding `--host` to a non-loopback address, turns off the `anvil_*`, `hardhat_*`, `evm_*`, `zevm_*`, `testing_*`, and `tevm_*` dev methods on the public listener (`zevm_lightSyncStatus` stays).

Recommended phase-1 operator pattern:

1. keep ZEVM bound to loopback (`--host 127.0.0.1`)
2. place a reverse proxy or gateway in front of ZEVM for TLS termination and authentication
3. enforce source-IP allowlists at ingress and host firewall layers
4. deny direct external access to the ZEVM RPC port

Ingress/IP allowlist recommendations:

- allow HTTPS ingress only from known operator/bastion CIDRs (for example, office/VPN egress ranges)
- if ZEVM is not on loopback, allow ZEVM RPC port ingress only from the proxy host/private subnet
- apply explicit deny-all defaults for all non-allowlisted sources
- do not expose ZEVM RPC directly to the public Internet

Example reverse-proxy configuration (NGINX, TLS + basic auth + source-IP allowlist):

```nginx
server {
  listen 443 ssl;
  server_name zevm-rpc.example.com;

  ssl_certificate     /etc/letsencrypt/live/zevm-rpc.example.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/zevm-rpc.example.com/privkey.pem;

  auth_basic           "ZEVM RPC";
  auth_basic_user_file /etc/nginx/.htpasswd;

  allow 203.0.113.10;      # operator bastion/VPN egress IP
  allow 198.51.100.0/24;   # trusted corporate CIDR
  deny all;

  location / {
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_pass http://127.0.0.1:8545;
  }
}
```

This pattern keeps TLS/auth/IP filtering in the proxy layer while ZEVM remains plain HTTP on local/private transport in phase 1.
For a light-mode operator checklist, see [Light-Mode Configuration -> RPC Exposure And Hardening](./light-mode#rpc-exposure-and-hardening).

Phase-1 transport limits are fixed, not configurable: `64` active TCP connections, `15,000` ms read/write socket timeouts, `8,192` byte HTTP header buffer, and `8,388,608` byte request body limit. Larger request bodies return HTTP `413` without a JSON-RPC body.

## Startup Logging Surfaces

Control structured stderr JSON log verbosity with `ZEVM_LOG_LEVEL=err|warn|info|debug` (default `info`); there is no CLI log-file path flag, so capture process `stderr` in shell redirection or a service manager (`journalctl`).
Explicit `--config` load failures emit one startup error record before exit. The record names the config path and includes a `failureClass` such as `missing-file`, `unreadable-file`, `malformed-json`, `schema`, or `validation`.
For concrete capture examples and failure triage flow, see [Troubleshooting -> Capture Startup Logs](../../quickstart/troubleshooting#capture-startup-logs).

## Config File Schema

`--config` loads one JSON file with shared RPC settings and exactly one mode branch.

### Trusted-mode config shape

```json
{
  "rpc": { "host": "127.0.0.1", "port": 8545 },
  "engineRpc": { "host": "127.0.0.1", "port": 8551 },
  "mode": {
    "trusted": {
      "chainId": 31337,
      "coinbaseIndex": 0,
      "initialBalance": "10000000000000000000000",
      "gasPrice": "2000000000",
      "baseFee": "1000000000",
      "blobBaseFee": "1",
      "maxPriorityFeePerGas": "1000000000",
      "blockGasLimit": 30000000,
      "mining": { "type": "auto" },
      "hardfork": {
        "cancunTimestamp": 0,
        "pragueTimestamp": 9223372036854775807,
        "osakaTimestamp": 9223372036854775807
      },
      "fork": null,
      "genesis": null,
      "chainRlp": null,
      "datadir": null,
      "bootnodes": null
    }
  }
}
```

Trusted hardfork policy is explicit and owned by the runtime. `chainId = 1` defaults to the mainnet activation schedule; any other trusted chain defaults to a dev schedule with Cancun active from genesis and Prague/Osaka inactive. `mode.trusted.hardfork` can override any activation field with decimal `u64` values: `homesteadBlock`, `daoBlock`, `tangerineWhistleBlock`, `spuriousDragonBlock`, `byzantiumBlock`, `constantinopleBlock`, `petersburgBlock`, `istanbulBlock`, `muirGlacierBlock`, `berlinBlock`, `londonBlock`, `arrowGlacierBlock`, `grayGlacierBlock`, `mergeBlock`, `mergeNetsplitBlock` (fork ID only), `shanghaiTimestamp`, `cancunTimestamp`, `pragueTimestamp`, `osakaTimestamp`, and `secondsPerSlot`.

`mode.trusted.hardfork.blobSchedule` declares EIP-7892 blob-parameter-only (BPO) forks. It is an array of objects with four required decimal `u64` fields: `timestamp`, `target`, `max`, and `baseFeeUpdateFraction`. Entries must have strictly increasing timestamps at or after `osakaTimestamp`, `max` greater than zero, `target` at most `max`, and a non-zero `baseFeeUpdateFraction`; the array holds at most 32 entries. From its timestamp on, an entry replaces the blob target, the blob limit, and the blob base fee update fraction of the active hardfork. BPO forks apply only once Osaka is active. When `blobSchedule` is absent, `chainId = 1` defaults to the Ethereum mainnet schedule (BPO1 at `1765290071` with target 10 and max 15, BPO2 at `1767747671` with target 14 and max 21) and dev chains default to no BPO forks; an empty array `[]` explicitly disables BPO forks.

```json
"hardfork": {
  "osakaTimestamp": 0,
  "blobSchedule": [
    { "timestamp": 1765290071, "target": 10, "max": 15, "baseFeeUpdateFraction": 8346193 },
    { "timestamp": 1767747671, "target": 14, "max": 21, "baseFeeUpdateFraction": 11684671 }
  ]
}
```

`mode.trusted.network` or CLI `--network` selects a public-network preset (`mainnet`, `sepolia`, `hoodi`) and is invalid together with `chainId` other than the preset's, `genesis`, `fork`, or `hardfork`; see [Network Presets](./trusted-mode#network-presets).

`mode.trusted.genesis` or CLI `--genesis` points at a genesis JSON file and imports its `alloc` object at startup. Alloc entries may use `balance` or legacy `wei`, plus optional `nonce`, `code`, and `storage`. When a genesis file is supplied, ZEVM seeds state from that allocation instead of pre-funding the deterministic dev accounts; the managed signing accounts remain available through `eth_accounts`.

`mode.trusted.chainRlp` or CLI `--chain-rlp` points at a concatenated RLP block stream. ZEVM imports those blocks after genesis as query-only block history, makes the imported head canonical, and keeps decoded transaction bodies available for block and transaction-by-position reads. It does not execute imported transactions or materialize imported state, receipts, or logs in phase 1.

### Light-mode config shape

```json
{
  "rpc": { "host": "127.0.0.1", "port": 8545 },
  "mode": {
    "light": {
      "network": "mainnet",
      "consensusRpcUrl": "https://beacon.example",
      "executionRpcUrl": "https://execution.example",
      "checkpoint": null,
      "checkpointDir": ".zevm/checkpoints/mainnet",
      "maxCheckpointAgeSeconds": 1209600,
      "strictCheckpointAge": false
    }
  }
}
```

## Mode-branch Rules

- `mode` must contain exactly one of `trusted` or `light`
- config containing both branches is invalid
- config containing neither branch is invalid
- without explicit `--mode`, runtime mode is selected by the config branch when `--config` is provided
- explicit `--mode` with no `--config` selects runtime mode directly
- when both explicit `--mode` and `--config` are provided, explicit `--mode` must match the single config mode branch or startup fails before opening the HTTP listener
- trusted default applies only when no explicit `--mode` is supplied and no `--config` file is loaded

## Config Key Validation

- allowed top-level keys are `rpc`, `engineRpc`, and `mode`; unknown top-level keys are invalid
- unknown keys inside `rpc`, `engineRpc`, `mode`, `mode.trusted`, `mode.light`, and trusted structured objects (`mining`, `hardfork`, `fork`) are invalid
- `rpc` is optional; when omitted, shared defaults apply (`host = 127.0.0.1`, `port = 8545`)
- when `rpc` is present, `host` and `port` default independently if omitted
- `engineRpc` is optional and trusted-mode only; when present, omitted `host` defaults to the main RPC host and omitted `port` defaults to `8551`

## Startup Precedence

For non-checkpoint startup options across modes:

1. explicitly supplied CLI flags
2. config file values
3. defaults for any field still unresolved after CLI/config merge

CLI defaults are not treated as explicit overrides over config values.
Parser-provided defaults are applied only after explicit CLI/config merge and do not count as explicit inputs.
Because of that ordering, parser defaults cannot create a mode-branch conflict with `--config`; only explicitly supplied `--mode` can conflict with the config mode branch.

Structured trusted-setting resolution:

- `mining` resolves as one unit from CLI `--mining` and `--block-time`; if either flag is explicitly supplied, ZEVM builds `mining` from CLI and ignores `mode.trusted.mining`
- `hardfork` has no phase-1 CLI flags; ZEVM starts from the default schedule for the resolved `chainId`, then applies any `mode.trusted.hardfork` field overrides
- `fork` resolves as one unit from CLI `--fork-url` and `--fork-block-number`; if either flag is explicitly supplied, ZEVM builds `fork` from CLI and ignores `mode.trusted.fork`, so `--fork-block-number` without CLI `--fork-url` is invalid even when `mode.trusted.fork.url` is set
- `genesis` resolves by normal field precedence from CLI `--genesis`, then `mode.trusted.genesis`, then absent
- `chainRlp` resolves by normal field precedence from CLI `--chain-rlp`, then `mode.trusted.chainRlp`, then absent
- when no related CLI flags are present for that unit, ZEVM uses config value for that unit, then mode default

## Light-Mode Checkpoint Resolution

Checkpoint resolution applies only to selecting the initial light checkpoint:

1. user-supplied CLI checkpoint (`--checkpoint`), when provided
2. config checkpoint (`mode.light.checkpoint`), when set to a non-null value
3. persisted startup checkpoint input (`checkpointDir/checkpoint`)
4. baked network default checkpoint

`checkpointDir`, `maxCheckpointAgeSeconds`, and `strictCheckpointAge` are non-checkpoint controls.
They resolve by normal startup precedence (explicit CLI flag > config value > default) and are not part of the four-step checkpoint selection order above.
`mode.light.checkpoint` may be omitted or set to `null`; both are treated as absent for checkpoint precedence.
`--strict-checkpoint-age` is a presence flag: present means `true`, omitted means `false`, and assignment forms like `--strict-checkpoint-age=false` are invalid.

When step 1 or step 2 wins, `zevm_lightSyncStatus.checkpointSource` is `explicit` for both CLI-supplied and config-supplied checkpoints.
`checkpointSource` is startup-source metadata and does not change when `lastCheckpoint` advances.
This precedence is strict: CLI checkpoint > config checkpoint > persisted checkpoint file > baked default.
If `checkpointDir` is missing at startup (including missing network-expanded directory), step 3 is treated as absent input and selection falls through by precedence.
If `checkpointDir/checkpoint` is missing, step 3 is treated as absent input and selection falls through by precedence.
If `checkpointDir/checkpoint` exists but is unreadable, startup fails before opening the HTTP listener.
When CLI checkpoint, config checkpoint, and persisted `checkpointDir/checkpoint` are all absent, ZEVM selects the baked network default and `zevm_lightSyncStatus.checkpointSource` reports `default`.
The baked default checkpoint is a startup precedence input, not a frozen public compatibility constant.
Baked default values are bundled per ZEVM release/build and may rotate across releases.
This docs page specifies selection behavior and precedence, not immutable checkpoint constants.
For published release identifiers, release-specific baked defaults are published in `light-default-checkpoints.json`; use [Release Metadata Runbook](../release-metadata-runbook) and [ZEVM release metadata](https://github.com/evmts/zevm/releases) for exact release/build boundaries, provenance, and default-checkpoint audit flow.
If a build has no published `light-default-checkpoints.json`, treat it as an unpublished source-build boundary and provide an explicit checkpoint when deterministic startup selection is required.
Persisted checkpoint contract: `checkpointDir/checkpoint` is startup input and runtime output. ZEVM writes each newly verified finalized checkpoint root to `checkpointDir/checkpoint` with an atomic replace (temporary file, `fsync`, rename), so a restart resumes from the latest verified root. An unverified root is never written.
Operators who want persisted-source startup behavior (`checkpointSource = "persisted"`) must provision and manage `checkpointDir/checkpoint` themselves; ZEVM does not auto-populate it.
ZEVM does not create `checkpointDir` during startup checkpoint selection. The first verified checkpoint write creates it.
Selected startup checkpoint input must match the selected light network; mismatch is startup failure before opening the HTTP listener.

Checkpoint age policy for the selected startup checkpoint:

- `age` is how old the selected startup checkpoint is when ZEVM starts
- `age` is evaluated once during startup, after checkpoint selection and before stale-policy decision
- `age` is measured in whole seconds: `age = max(0, startupTimeSeconds - checkpointTimeSeconds)`
- `startupTimeSeconds` is sampled at age-check time
- `checkpointTimeSeconds` is derived deterministically from the selected startup checkpoint hash on the selected network
- derivation steps: call `GET <consensusRpcUrl>/eth/v1/beacon/genesis` and parse `data.genesis_time`; call `GET <consensusRpcUrl>/eth/v1/beacon/headers/{selectedCheckpointHash}` and parse `data.root` and `data.header.message.slot` (with `data.root` required to equal `selectedCheckpointHash`)
- compute summary: `checkpointTimeSeconds = genesisTimeSeconds + (checkpointSlot * 12)` (integer Unix seconds, with phase-1 `SECONDS_PER_SLOT = 12`)
- this derivation is anchored to the selected startup checkpoint input; filesystem metadata like `checkpointDir/checkpoint` mtime is not used
- `age == maxCheckpointAgeSeconds` is valid
- only `age > maxCheckpointAgeSeconds` is stale
- stale + `strictCheckpointAge = false`: emit one startup/operator warning and continue startup (listener still opens)
- non-strict stale warning channel is operator startup logging surfaces (captured process `stderr` via shell redirection or service manager); it is not a JSON-RPC response
- log verbosity is controlled via `ZEVM_LOG_LEVEL=err|warn|info|debug` (no CLI log-path flag; capture `stderr`)
- non-strict stale warning payload must include: selected checkpoint hash, `checkpointSource`, `checkpointTimeSeconds`, `startupTimeSeconds`, computed `age`, `maxCheckpointAgeSeconds`, and `strictCheckpointAge = false`
- stale + `strictCheckpointAge = true`: startup failure before opening the HTTP listener
- inability to resolve `checkpointTimeSeconds` for the selected startup checkpoint: startup failure before opening the HTTP listener
- stale-checkpoint warnings are startup/operator surfaces (not runtime JSON-RPC method errors)

Precedence interaction summary:

- checkpoint selection precedence decides only which startup checkpoint hash is selected (`explicit`/`persisted`/`default`)
- resolved `checkpointDir` value determines the filesystem path used for step 3 (`checkpointDir/checkpoint`)
- resolved `maxCheckpointAgeSeconds` and `strictCheckpointAge` values are applied after checkpoint selection during startup stale-policy evaluation

## Light-Mode Readiness Contract

In light mode:

- `eth_chainId` is always callable, including while `ready = false`
- while `ready = false`, `eth_blockNumber` fails with `-32011`
- while `ready = false`, proof-backed account/code/storage/nonce reads fail with `-32011`
- phase-1 operator-facing startup inputs are `network`, `consensusRpcUrl`, and `executionRpcUrl`, with optional checkpoint controls (`checkpoint`, `checkpointDir`, `maxCheckpointAgeSeconds`, `strictCheckpointAge`)
- `status = "syncing"` means startup validation passed and listener is live, but readiness gate remains closed
- `status = "synced"` is the only state where `ready = true`; readiness transitions to `true` only after synced state with verified optimistic, safe, and finalized heads
- while `ready = true`, verified heads maintain `finalized <= safe <= latest`
- on any sync-state degradation from ready conditions (including slot coherence no longer holding: `finalizedSlot <= safeSlot <= optimisticSlot`), ZEVM sets `ready = false` immediately before serving readiness-gated calls
- `status = "error"` keeps `ready = false` and recovers automatically with bounded backoff; if it persists, verify `network`, `consensusRpcUrl`, `executionRpcUrl`, and checkpoint inputs

## Startup Failures

ZEVM fails before opening the HTTP listener for invalid startup input, including:

- unknown flags
- missing flag values
- invalid integer or wei values
- invalid mode combinations
- invalid trusted/light flag mixing
- missing required light-mode consensus URL
- light-mode consensus endpoint/network mismatch
- light-mode startup consensus-network handshake failure (`GET /eth/v1/beacon/genesis` request failure, non-`200`, malformed payload, missing/invalid `data.genesis_validators_root`, or root mismatch with selected network)
- selected startup checkpoint/network mismatch
- invalid mining option combinations
- invalid fork option combinations
- invalid `coinbaseIndex`
- stale selected checkpoint when `strictCheckpointAge = true`
- inability to resolve `checkpointTimeSeconds` for the selected startup checkpoint
- malformed checkpoint input or malformed checkpoint file
- `--config` load failure (missing file, unreadable file, or malformed JSON): startup fails before opening the HTTP listener, exits non-zero, reports an operator-facing error naming the config path and failure class, and does not fall back to defaults

Light-mode startup includes a network-validation handshake before listener bind:

1. call `GET <consensusRpcUrl>/eth/v1/beacon/genesis`
2. require HTTP `200` and parse `data.genesis_validators_root` as `Hash32`
3. require root match for selected light `network` using the [canonical chain-id/root mapping](./light-mode#canonical-chain-id-and-genesis-root-mapping)
4. if handshake fails (request failure, non-`200`, malformed payload, missing/invalid `data.genesis_validators_root`, or root mismatch), startup fails before opening the HTTP listener

## Related Pages

- [Full-Node Configuration](./full-node)
- [Trusted-Mode Configuration](./trusted-mode)
- [Light-Mode Configuration](./light-mode)
- [Observability, Tracing & Shadow Diff](../../quickstart/observability-and-shadow-diff)
- [Core Reads](../json-rpc/core-reads)
- [Verified Light-Mode Reads](../json-rpc/verified-light-mode-reads)
