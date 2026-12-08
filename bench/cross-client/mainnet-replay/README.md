# Mainnet replay on Google Cloud

Use Google Cloud or Cloudflare for this project. The shared Google Cloud builder is `dub-builder` in `plue-prod-1771780303/us-central1-a`. Each run uses a dedicated directory. The benchmark fixture lives under `~/zevm-mainnet-review/inputs` there. Regenerate payloads from public Ethereum APIs when the fixture is unavailable.

## Reusing the December mainnet run

The two scoring series, paired traces, raw k6 samples, CPU recordings, and exact public payload streams are archived on the existing Google Cloud builder under `~/zevm-mainnet-review/dedicated-gce-evidence/real-mainnet-archives/`. The pinned Nethermind snapshot remains the source for rebuilding the large client databases. The temporary replay VM and its boot disk were removed after all round and archive digests verified on the builder. [Archive checksums and teardown receipt](results/mainnet-26032571/archive-receipt.json)

To repeat the timing analysis without restoring any database, select archives from the receipt and check SHA-256 before extraction. The `clean-series.tgz` archive contains the canonical block index. Each stock round archive contains its verified result, settings and raw samples. Extract these archives into the same empty directory, preserving their `rounds/<client>-<trial>/` paths. Run `python3 summarize.py /path/to/evidence/rounds` in the harness directory for the paired stock medians. For all four ZEVM policy series add the baseline, conservative and aggressive round archives and pass `--zevm-policies`.

To reuse the prepared Ethereum inputs for a new replay, extract `expb-inputs.tgz`. It contains both `inputs/` (128 blocks to replay) and `recovery-inputs/` (the preceding 141 blocks used to reach the parent). Each directory contains `payloads.jsonl` and `fcus.jsonl`. Check the four stream digests and place this harness’s pinned `manifest.json` in `inputs/` before starting the driver. [Verified stream counts and digests](results/mainnet-26032571/expb-inputs.json)

## Inputs

The first payload is mainnet block 26,032,571. The last is 26,032,698. The published Nethermind parent at 26,032,570 has hash `0xd8a3eead3e57449522dff4a2cbb4a9c3a05fff803003bdf16e9dd8e4e591c710`. The checksummed 1,996,070,612,924-byte compressed archive needs 2.99 TB of free space for Nethermind’s streaming restore. Verify checksum `a0b07bcf2b52d08572cb68e9e5809f75cd9ab2f1d34b9a5a685edc0209a3611b`. When the latest pointer advances, keep the pinned archive and height together. [Archive](https://mainnet-archive-snapshot.nethermind.dev/mainnet/archive/mainnet-archive-flat-history-26032570.tar.zst) · [Nethermind restore instructions](https://docs.nethermind.io/fundamentals/archive-snapshots/)

Install EXPB at commit `880f4dc7523224b011a8d5526b0cc77d259bde94` with its frozen uv lockfile and Python 3.13. Use its original generator with the execution and beacon APIs. On Linux with uv, curl, tar and Python available, run `bash bench/cross-client/mainnet-replay/prepare.sh /path/to/new-run` from the repository root. Optional environment variables `EXECUTION_RPC`, `BEACON_API` and `VERIFY_RPC` select the source and verification endpoints. The script uses snapshot metadata archived alongside this guide and compares the complete generated manifest to the pinned copy. Verify the paired payload and forkchoice streams with `verify-input.py`. Record both SHA-256 digests. The generator sets the previous block as finalized on each forkchoice update. Retain this policy for the standard EXPB comparison and label it in reports. A separate persistence experiment should model mainnet finality and identify the source of its checkpoints. [Pinned EXPB generator](https://github.com/NethermindEth/execution-payloads-benchmarks/blob/880f4dc7523224b011a8d5526b0cc77d259bde94/src/expb/payloads/generator.py)

## Rebuild the reviewed ZEVM client

The six-core Google Cloud build uses Zig 0.15.2 and `zig build -Doptimize=ReleaseFast -Dcpu=znver3`. From a clean checkout of the ZEVM review branch, run `bash tools/checkout-native.sh` to materialize all three revisions in `native-dependencies.json`. The manifest pins Guillotine to `fd952c42de6830ce6c5f678114e5460606ed2ebe`, the storage-address plan backport used by the benchmark binaries. Its static checks, build and 884 opcode tests passed on Google Cloud. The original ZEVM baseline at `cde4f9e5d80a789cf6a46a50cdf1bce39efef600` pins Guillotine to `840f87e6`. [Tested Guillotine revision](https://github.com/evmts/guillotine/commit/fd952c42de6830ce6c5f678114e5460606ed2ebe)

The C7 executables include the fix that keeps work spawned by an inline batch in its caller’s group. The corresponding native tests passed (2,681 passed, two skipped), along with both WebAssembly builds and the static checks. A fresh Google Cloud build with the declared dependency pins produced the stock executable below byte for byte. All 137 standard CI targets ran and passed with those same checkouts. [Worker fix and regression test](https://github.com/evmts/zevm/commit/582ad82020d639832819cf8303e9ce72cfa6fe4c) · [Dependency manifest](../../../native-dependencies.json)

| Executable | Worker-group fix (C7) | Earlier benchmark build (C6) |
| --- | --- | --- |
| Reviewed ZEVM, production configuration | `85e6e400aa6de6d8afbf9d31a0e5f35143760030485fb1237bfdce865b94e0af` | `bcf11d21889fdb3d5e6c63963886d2d70584657d1ecc0426b7750ca0fde6797e` |
| Same runtime sources, diagnostic build with symbols and frame pointers | `1485450d7a9404f9bd997aad7f5e0ee916f65ed5c44ddbbca4129eed28cfa8d3` | `a9ac0b469cedc8601f997037a59973da3f48c1163ee933d3715408645edc77c3` |
| Conservative contract JIT | `ba9e36527ce4f819920f963edbbf025237e6d275670ba4dac46368067389f25c` | `072e6bc24c8a9706a202fdbc4dd3f2190e93f98701b742a290de348f99d3fd29` |
| Aggressive contract JIT | `2a7fb5281c703dd3234afad400e826ef19aba89653b1db16deecef11f1e55a52` | `a0aa426e3350fb35e5dd53eeb5bc61c13ea75334c79183db3283c37a05b33588` |
| Conservative contract JIT with compiler CPU recording | `c306707e93b9af6a0abb12094fc1260f8f87ce05afb72f2d8e2c2c422460dc9e` | `3fa2085cb6cdb78b9466e91b19f93efc5a6fe427db80df73ba6a2bd630eaf9d6` |

The workload driver records the SHA-256 of the process that actually owns the listening socket for every round. Older synthetic measurements include binaries from earlier review iterations. Use the per-round record to select the source and instrumentation for comparison. [JIT build procedure](../jit-study/README.md) · [ZEVM engine timings](ZEVM-STAGE-TIMINGS.md)

## Repeat the comparison on a dedicated host

Keep the two read-only parent subvolumes on the same host while trying multiple candidates. Only writable clones are new for each round. Restoring the two parents consumed most of the previous rental's 8 h 26 min lifetime. At the experiment's quoted Google Cloud compute and local-SSD rates that lifetime corresponds to about $11.24, before boot storage, IP, networking or taxes. That is an estimate from runtime, separate from the billing statement.

For the existing download-then-verify restore, select at least the previous host’s roughly 6 TB usable scratch capacity. The compressed archive alone is 2.00 TB. A machine with two 3.84 TB NVMe drives can meet that capacity with a striped data volume and a small boot partition. Mirroring those two entire devices leaves only 3.84 TB. The Linux runner expects a dedicated Btrfs mount labelled `zevm-expb` at `/mnt/zevm-expb`. Its GCE disk initialization script is specific to disposable Google local SSDs. For a rental with a different layout, provision the data mount using that provider’s installer before starting the restore.

For an hourly bare-metal rental, Scaleway lists the EM-B430E-NVMe (16 physical EPYC cores, 64 GB, 2 × 3.84 TB NVMe) at €0.548/hour before tax with no hourly commitment fee. That gives a 24-hour base cost of €13.15. Hetzner’s live auction also lists hardware and hour-by-hour prices. Recheck live stock and the checkout terms before any order. The December 8 inventory included a 128 GB Ryzen 5950X with two 3.84 TB drives at $0.6907/hour before IPv4 and taxes. [Scaleway pricing](https://www.scaleway.com/en/pricing/elastic-metal/) · [Hetzner live auction](https://www.hetzner.com/_resources/app/data/app/live_data_sb.md)

On the host, run `python3 parity.py plan` from this harness. It chooses logical CPUs on eight distinct physical cores of one socket. Pass six to `gce-round.py --cpus` and place the driver itself on the other two with `taskset -c`. With both native parent databases sealed, use the ordinary uninstrumented launchers and the same inputs. Rotate the order of the two clients between pairs. Use a fresh directory of six rounds for each candidate. Run `python3 parity.py score /path/to/rounds /path/to/mainnet-block-index.json` after clean restarts. The score is the ratio of three-run medians, ZEVM divided by Nethermind. It verifies raw timings, canonical roots, the pinned fixture, six physical client cores, two driver cores, actual cgroup memory (48 GiB), machine boot and filesystem identity. The older archived trials retain their original scores and lack the additional host record needed for this new comparison.

### How the host compares with deployed Ethereum hardware

Nethermind identifies an OVHcloud Advance-2 class machine in its GigaGas mainnet replay report. The report gives the server family and more than 2 TB for snapshots, leaving the exact CPU, memory and SSD configuration unspecified. OVH's newer Advance-2 offers an eight-core AMD EPYC 4345P and local NVMe. On a different rental, run both clients again with the same CPU and memory limits and database placement. [Nethermind methodology](https://www.nethermind.io/blog/getting-ethereum-ready-for-gigagas) · [OVH Advance-2 specifications](https://www.ovhcloud.com/en/bare-metal/advance/adv-2-new-gen/)

In the Ethernodes table consulted on December 8, 2026, four explicitly Amazon-labelled rows accounted for 952 of 3,870 synced, hosted execution nodes (24.6%). Hetzner Online GmbH accounted for 777 (20.1%) and OVH SAS for 750 (19.4%). These figures are lower bounds for each provider family. The crawler identifies the network hosting a reachable endpoint. CPU model, physical tenancy and private fleet sizes cannot be inferred from those records. [Ethernodes hosted execution peers](https://ethernodes.org/networkType/el/Hosting?synced=1)

EthStaker's 2025 hardware survey recorded 32 GB RAM for 50% of respondents and 64 GB for 30%. For SSD capacity, 53% reported 4 TB and 34% reported 2 TB. This survey samples independent operators. Lido's Q4 2025 scorecard also documents a roughly even split between public cloud (48%) and bare-metal arrangements in its validator set. Our roughly 6 TB usable scratch requirement covers two clients and restore staging on one host. [EthStaker survey](https://paragraph.com/@ethstaker/staking-survey-2025) · [Lido scorecard](https://lido.fi/scorecard)

## Temporary Google Cloud host

The December replay uses an on-demand `n2d-standard-16` (16 vCPUs, 64 GiB) in `us-central1-a`, a 32 GiB Ubuntu boot disk and sixteen 375 GiB local NVMe disks. The VM lifetime is capped at 20 hours and every disk is set to delete with the instance. At the listed Iowa rates, 20 hours of VM and local SSD time comes to about $26.67 before boot storage, IP and networking. The host limits external IPv4 output to 64 GiB. The two clients communicate over loopback. [Compute pricing](https://cloud.google.com/products/compute/pricing/general-purpose) · [Local SSD pricing](https://cloud.google.com/compute/disks-image-pricing)

The dedicated host used Nethermind 2.3.0+8b187c8c (Linux x64 release zip SHA-256 `be8eb5b61df7f2fa9d8768ce8f412de9c12afb24f3484a44ff824ed9d3c4bfe1`, executable `b19e97ec470930c9328774cb96f0fada477955ac645b9d5ec7026e8a65081478`) and k6 v2.1.0 (`bd3c9bf5022f80ec98c4dd31175d64c6764e34a17af58944a99b055b64f33616`).

The following command uses Bash and gcloud. Supply an unused name and check the current project, regional quota and total spend allowance before creating another host. A future run needs its own budget. The December run used an existing project's default network.

```bash
ssds=()
for i in {1..16}; do ssds+=(--local-ssd=interface=NVME); done
gcloud compute instances create "$instance" --zone=us-central1-a \
  --machine-type=n2d-standard-16 --network=default --subnet=default \
  --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-type=pd-balanced --boot-disk-size=32GB --boot-disk-auto-delete \
  --max-run-duration=20h --instance-termination-action=DELETE \
  --no-restart-on-failure --maintenance-policy=TERMINATE \
  --no-service-account --no-scopes "${ssds[@]}"
```

On the new VM run `bash init-gce-disks.sh "$instance"`. It requires the expected GCE instance name and sixteen blank, unmounted 375 GiB devices with Google local-SSD names. It creates a striped Btrfs filesystem mounted at `/mnt/zevm-expb`. Install `aria2` and `zstd`, then run `bash restore-nethermind.sh` as the benchmark user. The origin returned HTTP 206 with the correct content range. Keep `archive_sha256.py` beside the restore script. The download uses eight parallel requests. The verifier reads ahead from NVMe into a bounded queue, hashes every byte in file order and checks the published SHA-256 before extraction. It logs progress every minute. The restore script records UTC milestones. Check the host's `restore.log` when redirecting output there, and `/mnt/zevm-expb/milestones`. A complete compressed copy and the extracted database coexist during restore. In the December run, the final compressed write arrived at 08:48:24 UTC after a 06:46:35 UTC start. A separate verifier checked all 1,996,070,612,924 bytes in 1,300 seconds at 1.43 GiB/s. Extraction ran from 09:15:09 to 10:40:22 UTC, taking 1 h 25 min 13 s. Stock Nethermind recovered from block 26,032,429 to 26,032,570 and shut down cleanly. The runner sealed the parent at 10:42:12 UTC. It released the compressed download after the first round verified all 128 headers on reopening.

Nethermind 2.3.0 accepts `--Init.BaseDbPath /absolute/database/path` alongside `--config mainnet_archive --FlatDb.Enabled true --FlatDb.HistoryEnabled true`. We verified on a fresh database that it creates the `flat`, `flatHistory`, `headers` and `blocks` directories directly inside that path. The pinned archive has a single top-level `mainnet_archive/` prefix, which the extraction step removes. Keep RPC and peer listeners on loopback. After the last run, retain verification records and samples on the builder and delete the temporary instance. Local SSD contents disappear upon deletion.

## Preparing the two databases

Restore Nethermind in an empty directory using the flags from the pinned snapshot metadata. Its last processed block on disk is 26,032,429. Allow the client to replay to 26,032,570 during startup, outside the timed interval. Keep Engine API and JSON-RPC listeners on loopback. Verify the block number, hash and state root against the manifest before sending any payload. Keep this original database read-only after stopping the node cleanly and use a writable filesystem clone for each run.

ZEVM uses its own flat_lsm format. It needs its own parent database. One candidate is isolated snap sync from the restored Nethermind peer. ZEVM mainnet selects a pivot 16 blocks behind the peer head and needs a trusted forkchoice target. Verify the pivot, complete the catch-up to the exact parent, stop cleanly and verify a cold restart before saving the database. We verified the peer configuration and clean restart on a small disk-backed chain. The full mainnet state copy is a separate qualification. The project estimates 1.5–2 TB for a full mainnet ZEVM datadir. [ZEVM full-node guide](https://zevm.sh/docs/quickstart/run-full-node)

With discovery disabled, set ZEVM’s bootnode to Nethermind’s loopback enode and call `admin_addPeer(zevmLoopbackEnode, true)` on Nethermind. Send the pinned forkchoice target over ZEVM’s authenticated Engine API. In the GCE preflight the static peer negotiated `snap/1`, ZEVM adopted block 16 with 51 accounts and 25 slots, and both clients returned the same block hash, state root and receipts root. After shutting down the peer, a fresh ZEVM process reopened the same roots from disk. Records are in `p2p-trial/matched.json` and `p2p-trial/cold-reopen.json` on the benchmark volume. Durable copies are on the Google Cloud builder under `~/zevm-mainnet-review/dedicated-gce-evidence/p2p-trial/`. A mainnet run also needs to catch up from its selected pivot and verify the pinned mainnet header on restart.

We also exercised the chain-ID-1 SNAP path on a 48-block synthetic chain. ZEVM downloaded 10,070 accounts and 2,064 storage slots from a single loopback peer, adopted the pivot at block 32, replayed the final 16 blocks and reopened at block 48 with the expected roots. A separate wire probe verified one account and 1,490 storage entries at each of three distinct roots (heights 64, 80, and 16) served by a cold-restarted Nethermind flat archive. These checks exercise retention, peer direction and pivot catch-up. The mainnet archive has its own parent hash and independent qualification. During the live seed, run `python3 snap-bootstrap-observe.py --interval 30` to observe per-client CPU and disk rates, SNAP queues, trie-build progress and retry classes. The sampler exports counts and timing fields. [SNAP progress sampler](snap-bootstrap-observe.py)

Account and slot counts start a new series on a SNAP restart or repivot. Track each attempt separately. In the trie-build phase, compare `hashed_accts` with the number of accounts the same attempt fetched and watch the last active shard. A single large contract can dominate the tail. The serving Nethermind peer dispatches SNAP requests through its background scheduler, which defaults to two workers. The sampler reports both clients’ CPU and disk rates so a plateau can be checked on either side. [ZEVM sync phases](../../../src/p2p/snap_stream_sync.zig) · [Nethermind SNAP dispatcher](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Network/P2P/Subprotocols/Snap/V1/Snap1ProtocolHandler.cs#L90) · [Nethermind scheduler default](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Api/InitConfig.cs#L43)

The full-mainnet ZEVM seed selected block 26,032,554. It fetched 420,062,787 accounts in about 25 minutes, then 1,656,306,983 storage slots and 2,752,840 bytecodes in about 2 h 24 min. Trie construction and pivot verification took about 38 minutes. It imported the final 16 blocks and reopened at the pinned parent hash and state root. The native read-only parent was sealed at 14:20:34 UTC, **3 h 28 min 18 s** after the initial sync request. The run used a single loopback peer and recorded zero repivots and zero healed nodes. Five-minute samples of flushed shard cursors tracked the fraction of account-hash space scanned, while node counters tracked verified records. [Read the flushed shard checkpoints](snap-checkpoints/README.md)

## Timing

Run each binary on the same machine with the same allocated cores and memory, on separate writable clones of its parent database. Record binary revisions, dependency pins, storage engine, history policy, image or executable digest, and cache conditions. Use independent rounds and identical untimed warm-up prefixes. Verify every newPayload and forkchoice response reports VALID and the expected latestValidHash. Verify head, state root and receipts root after replay. Stop, drain and reopen each client offline at the claimed durable checkpoint. Keep data preparation and restart verification outside the RPC latency timer. Report p99 newPayload, p99 forkchoice, total replay including drain, MGas/s, RSS, and disk bytes written. Discard samples from mismatched heads or roots. A payload capture alone gives no client performance measurement.

## Running EXPB

The existing Google Cloud fixture contains 128 consecutive mainnet payloads, 36,287 transactions and 3,975,393,316 gas. On the builder the EXPB environment and fixture share the directory below. Provide a fresh output path and the JWT file used by the client. Start only the client under test on the loopback ports you pass. Repeat on a fresh parent clone for the other client.

```sh
r="$HOME/zevm-mainnet-review"
client=zevm  # or nethermind
"$r/env/bin/python" bench/cross-client/mainnet-replay/run.py \
  --client "$client" --inputs "$r/inputs" --out "$r/results/$client-round-1" \
  --rpc http://127.0.0.1:8545 --engine http://127.0.0.1:8551 \
  --jwt "$JWT_FILE" --k6 "$r/bin/k6" --warmup 16
```

On Linux, pass `--client-pid "$pid"` with the process listening on the Engine API port. The runner verifies listener ownership and records user and system CPU across all client threads and kernel-accounted storage read/write bytes in `verified.json`. These totals include warmup, k6 startup and RPC delivery. Per-request latencies use the upstream k6 metrics. Kernel write accounting can precede durable flush. Attribution to native contract compilation needs a compiler counter or matching on-CPU profile. Nethermind’s .NET runtime can also JIT its own client code.

The runner requires the exact starting head, uses the pinned EXPB k6 and payload-server programs, and writes raw k6 samples. It checks the expected latest valid hash for each request and verifies the canonical block, state root and receipts root at every height before writing `verified.json`. For durable-throughput claims, record drain and restart separately.

For a full Google Cloud round, copy `run.py`, `gce-round.py`, the client launchers and the verified inputs to the benchmark volume. The launchers use `/mnt/zevm-expb/tools`. Install the upstream locked Python environment, k6 and each client there, and create `jwt.hex` readable only by the benchmark user. The default ZEVM launcher expects `/mnt/zevm-expb/tools/zevm-reviewed` to point to the qualified executable. A wrapper can set `EXPB_ZEVM_BINARY` to a different build before invoking it.

```bash
r=/mnt/zevm-expb
t="$r/tools"
taskset -c 6,7 "$t/env/bin/python" "$t/gce-round.py" \
  --parent "$r/nethermind-parent" --out "$r/rounds/nethermind-1" \
  --start "$t/start-nethermind.sh" --client nethermind --inputs "$t/inputs" \
  --jwt "$t/jwt.hex" --k6 "$t/bin/k6" --rpc http://127.0.0.1:18545 \
  --engine http://127.0.0.1:18551 --cpus 0-5 --memory 48G --reset-page-cache
```

For ZEVM select `zevm-parent`, a fresh output directory, `start-zevm.sh`, `--client zevm` and ports 18546 and 18552. Each run requires a read-only Btrfs parent. The driver records the kernel, CPU affinity and SHA-256 of the executable actually serving RPC, and waits for the expected head after reopening. The driver makes a writable clone, applies the same CPU and memory limits, and restricts client networking to loopback. On the dedicated EPYC 7B13, CPUs 0–5 are six different physical cores and CPUs 6–7 run k6. When requested, the driver resets the host page cache before starting the node. The first 16 payloads warm the client for the 112 measured payloads. Immediately after k6 exits the driver requests a graceful shutdown, records elapsed time through process exit, reopens the same database, and verifies all canonical headers. The restart latency is reported separately. A successful run writes `expb/verified.json`. We exercised this lifecycle on fresh clones with Nethermind and with both ordinary and JIT-enabled ZEVM.

### Compare ZEVM builds and contract JIT policies

Run `python3 summarize.py /path/to/rounds --zevm-policies` after all twelve uninstrumented ZEVM rounds finish. `zevm-baseline` is the original client before the six review changes. `zevm` is the reviewed production build. Compare the latter with `zevm-jit-conservative` and `zevm-jit-aggressive` to study compiler policy on the same runtime sources. All four series must share a parent, workload and machine limits. The output includes three observations per configuration, binary identities, cold-restart checks and per-series medians. The separate `zevm-jit-profile` round records contract compiler CPU and stays outside the throughput series.

### Effect of the six changes and contract compilation on mainnet

All twelve uninstrumented ZEVM rounds used the same blocks, independently cloned parent, CPU and memory limits, and canonical checks. The original binary predates the six changes. The other three builds share the reviewed runtime and differ in contract JIT policy.

| ZEVM configuration | Median Mgas/s | Median seconds for 112 blocks |
| --- | ---: | ---: |
| Original build | 57.37 | 61.58 |
| Six changes, contract JIT off | **85.79** | **41.18** |
| Six changes, conservative contract JIT | 83.18 | 42.47 |
| Six changes, aggressive contract JIT | 81.82 | 43.18 |

The reviewed production configuration increased throughput by **49.5%** over the original. Its median payload time fell from **53.53 s to 40.32 s** and median forkchoice time from **7.71 s to 0.52 s**. With the same reviewed runtime, conservative compilation reduced measured throughput by **3.0%** and aggressive compilation by **4.6%**, relative to leaving contract compilation off. These figures apply to this range, hardware and fresh-client/warmup policy. [Twelve uninstrumented runs and executable hashes](results/mainnet-26032571/zevm-policy-scores.json)

The instrumented conservative run spent 1.737 of 115.07–115.54 process CPU-seconds inside 1,726 completed x86-64 code-generation calls. The aggressive run spent 6.899 of 124.75–125.72 CPU-seconds inside 8,428 calls. Aggressive admission used **3.97×** the code-generation CPU of conservative admission. The comparison uses the 112 measured blocks. Completed calls include unsuccessful attempts and can include repeated work on the same contract. [Scope and source fingerprints](../jit-study/README.md#comparing-admission-policies-in-the-full-client)

![Cumulative code-generation and total CPU for two JIT admission settings on the measured mainnet blocks](../../../docs/public/diagrams/replay/jit-progress.gif)

[JIT CPU report](results/mainnet-26032571/zevm-mainnet-jit-attribution.md) · [Policy timing and CPU figure](../../../docs/public/diagrams/replay/zevm-mainnet-jit-cpu.png) · [Per-policy CPU and throughput attribution](results/mainnet-26032571/zevm-mainnet-jit-attribution.json) · [Hash-checked policy analysis](results/mainnet-26032571/zevm_jit_policies.py)

To render the animation and final still, run `python3 render_jit_progress.py render results/mainnet-26032571/jit-progress.json /tmp/jit-progress` with Matplotlib and Pillow installed. To extract the table from the archived original runs, use `python3 render_jit_progress.py extract mainnet-block-index.json rounds/zevm-jit-profile rounds/zevm-jit-aggressive-profile /tmp/jit-progress.json`.

## Verified head-to-head on Ethereum mainnet

The same 112 measured blocks took **41.18 seconds on ZEVM and 19.05 seconds on Nethermind** at the median of three uninstrumented runs per client. Median throughput was **85.79 and 185.44 Mgas/s**, a **2.162×** ratio. Each run used six physical cores, a 48 GiB limit, a fresh clone of the client's own verified parent database, a cleared OS page cache, and 16 preceding warmup blocks. All six runs accepted the same payloads and forkchoices and verified every canonical header, state root and receipts root after a clean restart. The upstream driver advanced finality to the parent of each block.

| Pair | ZEVM | Nethermind | Nethermind / ZEVM throughput |
| --- | ---: | ---: | ---: |
| 1 | 85.55 Mgas/s | 175.38 Mgas/s | 2.050× |
| 2 | 86.55 Mgas/s | 186.25 Mgas/s | 2.152× |
| 3 | 85.79 Mgas/s | 185.44 Mgas/s | 2.162× |

Nethermind trial 1 was collected immediately after its parent database was sealed, before ZEVM’s state sync. The next five stock rounds ran in the order ZEVM 1, ZEVM 2, Nethermind 2, Nethermind 3, ZEVM 3. Each pair matches the workload and resource limits. The six rounds ran serially.

The median paired difference in whole-iteration time was **21.85 s**. Payload acceptance accounted for a median **21.70 s** of additional time and forkchoice **0.13 s**. Stage medians are computed independently across pairs. Over the full driver interval including warmup, Nethermind used an average 5.91–5.92 cores and ZEVM 2.35–2.36. The median entire round, through clean shutdown, offline reopen, canonical checks and database cleanup, took about 86 seconds for Nethermind and 163 seconds for ZEVM. [Six verified round summaries](results/mainnet-26032571/clean-series.json) · [Per-block timings, input digests and executable identities](results/mainnet-26032571/paired-mainnet-stock.json)

![Per-block mainnet replay latency across three paired runs and elapsed time by Engine method](../../../docs/public/diagrams/replay/paired-mainnet-stock.png)

To render the graph from the compact data, run `python3 render_mainnet_pair.py results/mainnet-26032571/paired-mainnet-stock.json /tmp/paired-mainnet-stock` from this directory.

### Why three mainnet blocks were slow

The three largest repeatable gaps all coincide with synchronous storage maintenance on ZEVM’s Engine thread. On blocks **26,032,612, 26,032,643 and 26,032,675** it repeatedly slept while the database had too many level-0 tables, spending **1.00 s per block** there and **0.42–0.44 s** flushing columns. The three maintenance windows total **4.43 s**. The remaining difference is distributed across other work. Across the entire diagnostic window ZEVM spent **19.68 s** in ordered transactions and **14.91 s** computing state roots. The calling thread used **10.66 s** and **3.33 s** of CPU in those stages respectively. [Measured intervals, source fingerprints and figure](results/mainnet-26032571/paired-mainnet-stages.md)

### What the CPUs were doing

A diagnostic run of the reviewed ZEVM build recorded 45,360 user-mode CPU samples during the 112 measured blocks. Weighting each sample by its recorded period, **41.4%** of sampled CPU was in LSM compaction and **36.1%** was in the LSM read path. **8.4%** was in EVM execution and host operations after separating storage and precompiles. During ordered transactions alone, the calling thread recorded **5.30 CPU-s** in storage reads and **3.09 CPU-s** in EVM/host work. Other threads concurrently recorded **20.09 CPU-s** in storage reads and **17.50 CPU-s** in compaction. Those worker CPU-seconds can overlap the requesting thread.

Inside the three slow maintenance intervals, 258 of 375 user-mode samples on the calling thread landed directly in CRC32C. The thread spent about a second per interval in level-0 backpressure, which produces no user-mode samples while it sleeps. [Native profiling report](results/mainnet-26032571/zevm-mainnet-native.md) · [Aggregate attribution](results/mainnet-26032571/zevm-mainnet-native.json) · [Per-block period counts and stage ownership](results/mainnet-26032571/zevm-mainnet-native.blocks.jsonl.gz)

![User-mode CPU samples by ZEVM subsystem, thread ownership and Engine wall time](../../../docs/public/diagrams/replay/zevm-mainnet-native.png)

To replot from compact data and check the full attribution, copy the two `zevm-mainnet-native*.json` files and `zevm_native_figure.py` from `results/mainnet-26032571` into an output folder and run `python3 zevm_native_figure.py --folder . --build-data` there. The underlying classifier is [zevm_native_profile.py](results/mainnet-26032571/zevm_native_profile.py).

### How often speculation and storage lookahead helped

The reviewed launch enabled selective execution, storage lookahead and adaptive persistence, with a six-worker budget. The production executable kept native contract compilation off. The diagnostic counters below cover **all 128 imported blocks**, including the 16 warmup blocks.

| Observation | Count |
| --- | ---: |
| Transactions selected for speculative execution | 22,179 |
| Speculative results installed into ordered execution | 14,484 (65.3% of candidates) |
| Results discarded after an earlier transaction changed an account or storage slot they read | 3,732 account conflicts and 2,725 slot conflicts |
| Other speculative outcomes | 1,132 never started and 106 failed or were cancelled |
| Distinct storage slots read by execution, summed per block | 161,228 |
| Slots whose prefetch had completed when execution demanded them | 14,524 (9.0% of demand) |
| Ready slots whose prefetch loaded a previously uncached table block | 2,681 |
| Demand reads with a prefetch still running / with no hint at demand time | 271 / 146,433 |

Lookahead workers issued 46,183 prefetches, of which 6,721 encountered an uncached table block. The planner also issued 902 write-only hints and 25,412 read/write hints. These counts establish which mechanisms actually ran. Quantifying each mechanism’s independent contribution to throughput requires feature-by-feature runs. [Exact counters and source digests](results/mainnet-26032571/zevm-optimization-counters.json)

## Verified Ethereum mainnet reference

Stock Nethermind 2.3.0 ran three times from fresh clones of the sealed mainnet parent. The harness cleared the OS page cache before each process started and sent 16 warmup blocks followed by the same 112 measured blocks. All three runs verified every one of the 128 headers and the corresponding state and receipts roots after a clean restart.

| Run | Payload import | Forkchoice | Measured replay | Throughput |
| --- | ---: | ---: | ---: | ---: |
| 1 | 19.360 s | 0.396 s | 20.143 s | 175.38 Mgas/s |
| 2 | 20.322 s | 0.405 s | 21.124 s | 167.24 Mgas/s |
| 3 | 20.284 s | 0.395 s | 21.075 s | 167.63 Mgas/s |

Block 26,032,598 took the longest in every run, at 407–443 ms. It used 59.89 million gas across 1,125 transactions. The measured window totals 3,532,682,422 gas and 31,812 transactions. Replay elapsed time includes both Engine calls and driver overhead. The per-block file records the verified-result digest and binary identity for each run. [Per-block timings and receipts](nethermind-mainnet-reference.json)

![Latency across three cold-start mainnet replays and the gas used by each measured block](../../../docs/public/diagrams/replay/nethermind-mainnet-reference.png)

To redraw the figure from this directory with Matplotlib and NumPy installed, use `python3 render_mainnet_reference.py nethermind-mainnet-reference.json /tmp/nethermind-mainnet-reference`. It writes a PNG and a vector PDF.

## Verification status

The paired tracing guide shows how to compare the same block hash across clients, inspect native timing windows and correlate file-sync syscalls with each Engine request. A diagnostic round adds `--perf-profile --trace-sync` on Linux. For Nethermind add `--nethermind-diagnostics` to export detailed block timings and loopback Prometheus counters. The optional CLR hook records process-wide JIT, GC and thread-pool counters. The pinned source patch adds `--nethermind-engine-stages` for parallel sender recovery, the validation verdict and head commit. [Nethermind build and collection](nethermind-diagnostics.md) For ZEVM add `--zevm-diagnostics --zevm-stages` with the build containing `engine_stage_timing`. Each flag and the measured binary hash are recorded in the round settings. The separate scorer uses the ordinary client launches. [Tracing guide](paired-tracing.md) · [Three synthetic round pairs and diagnostics](mixed-trace-results.json)

The runner passed on GCE against ZEVM `cde4f9e5` and Nethermind `v2.3.0+8b187c8c` using a synthetic Cancun chain of 16 blocks and 128 signed transactions. The fixture, both verification receipts, and raw samples are under `~/zevm-mainnet-review/smoke-1m8idgoo` on the builder. Mainnet payload capture is complete. The later paired mainnet runs above used independently verified native databases on the dedicated Google Cloud host.

A second synthetic Cancun fixture exercised the five-lane integration build against Nethermind on GCE. It contains 768 signed transactions from 48 accounts in 16 blocks, consuming 20,511,468 gas. Half the senders wrote to the same storage slot. With speculative execution, storage lookahead and adaptive persistence enabled, ZEVM validated every block hash, state root and receipts root with worker budgets of one and four. The ZEVM binary SHA-256 is `0b326dee76167247b63f8b68e611aa5036c3521a3335f96a6be90e091e9ba3d7`. The EXPB samples and verification records are under `~/zevm-mainnet-review/smoke-2vzmw41q`. This fixture tests correctness of the combined changes.

The verified metrics include the p50 and p99 HTTP latency for `newPayload` and `forkchoiceUpdated`, the measured gas total, and MGas/s using the sum of timed k6 iteration durations. This throughput includes the input fetch and both Engine requests. The warmup prefix is excluded from those samples. A single failed k6 check, missing measurement or canonical header mismatch invalidates the run, including an incorrect response during warmup.

On the integrated AMD build `cdaf158b70f7b802c410db3824c0c0d5d432116d01d0c9953813eab43bb8cbdf`, we also read ZEVM’s diagnostic counters immediately after importing the 768 transactions. With six available workers, 752 transactions became speculative candidates. The importer reused 384 results in order and detected 368 storage conflicts. The lookahead planner built two plans, reused them 766 times and generated 400 read/write hints. Its 16 demand reads all had a ready hint. The lookahead recorded zero block-cache misses, so this fixture provides no evidence of disk latency saved. With a budget of one, the node admitted zero speculative candidates. Both runs reopened at Nethermind’s block hash, receipts root and state root. This deliberately conflicting fixture exercises the admission, rejection and ordered commit paths. Its disk state fits in memory. The builder keeps both rounds under `~/zevm-mainnet-review/dedicated-gce-evidence/p2p-trial/integration4/`.

## Restoring and running the pinned comparison

```mermaid
flowchart TD
    A["Nethermind mainnet archive"] --> B["Verify checksum, restore, recover to block 26,032,570"]
    B --> N["Read-only Nethermind parent"]
    N --> S["Serve state to ZEVM over loopback snap/1"]
    S --> Z["Catch up to the same parent, reopen offline, seal ZEVM database"]
    N --> NC["Fresh Nethermind clone"]
    Z --> ZC["Fresh ZEVM clone"]
    NC --> E["Same 16 warmup blocks and 112 timed blocks per client"]
    ZC --> E
    E --> R["Drain and restart, verify 128 block hashes and state and receipts roots"]
```

The same EXPB environment supplies the 141 recovery payloads preceding the timed input. Generate them into a separate directory on the dedicated volume. These inputs let a crash-consistent Nethermind restore and a ZEVM state-sync pivot reach precisely the same parent before the clock starts.

```bash
t=/mnt/zevm-expb/tools
"$t/env/bin/expb" generate-payloads \
  --rpc-url https://ethereum-rpc.publicnode.com \
  --beacon-url https://ethereum-beacon-api.publicnode.com \
  --network mainnet --start-block 26032430 --end-block 26032570 \
  --output-dir "$t/recovery-inputs" --threads 2
```

Copy the Python files and the two client launchers in this directory to `$t`. Start `restore-nethermind.sh` in the `expb-restore` systemd unit. Start `"$t/env/bin/python" "$t/bootstrap-mainnet.py"` in a second unit named `expb-mainnet-bootstrap` as the owner of the mounted volume with passwordless sudo for the transient client services. The bootstrap validates the recovery chain, seals each parent and replays from fresh writable snapshots. It takes three isolated Nethermind reference measurements before the long ZEVM state copy. The paired series includes two later Nethermind rounds to check for an ordering effect. After its first verified round it removes the downloaded archive; the original and sealed database remain on the dedicated volume. Progress goes to `/mnt/zevm-expb/bootstrap.jsonl`. Each block in the 128-block fixture must pass its Engine status checks, including warmup.

The round driver journals the systemd exit result. On SIGINT, Nethermind 2.3.0 prints that shutdown completed and exits with status 130 after disposing its stores. ZEVM returns status zero. The driver requires a second successful exit after reopening and verifying every stored header, then seals the result with the SHA-256 of `expb/verified.json` in `round-complete.json`. For the large mainnet run the driver releases each successful writable database clone and waits for Btrfs cleanup before starting the next client. The read-only parent and measurements remain available. A forced kill, a timeout, a wrong root or an incomplete round leaves an error. Preserve the failed run directory for diagnosis and use a fresh output directory to retry.

```bash
python3 "$t/summarize.py" /mnt/zevm-expb/rounds > /mnt/zevm-expb/summary.json
```

The summary includes the individual rounds and their medians. It checks the input digests, canonical roots, measured block count, kernel, CPU set and memory limit across all rounds. It also checks the executable and parent are identical within each client’s three runs. Archive the manifests, settings, verification records, raw samples and summary before deleting the temporary VM.

For separate CPU attribution runs, build the instrumented ZEVM described in the JIT study and run the GCE driver with `--jit-profile --perf-profile --zevm-diagnostics`. Install Linux perf and binutils on the dedicated VM. The profiler samples user-space CPU for the client PID and its threads at 499 Hz during k6, records lost sample counts and retains exclusive symbol costs and caller stacks. Compiler thread clocks include user and kernel CPU in the measured routine. The diagnostic round also saves `/metrics` and `/debug/storage` before shutdown. Use the ordinary, uninstrumented round for latency and drain results. [JIT build and measurement](../jit-study/README.md)
