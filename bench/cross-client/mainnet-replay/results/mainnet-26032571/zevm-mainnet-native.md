# ZEVM native CPU and storage on Ethereum mainnet

ZEVM spent **77.5% of its sampled user CPU in LSM compaction and reads** while replaying 112 measured mainnet blocks. On the Engine request thread, ordered transaction execution and computing the state root took 34.59 seconds of wall time combined. Three separate 1.46–1.48 second storage maintenance intervals caused the longest individual requests.

![CPU paths across threads and elapsed time on the Engine request thread](../../../../../docs/public/diagrams/replay/zevm-mainnet-native.png)

The diagnostic ran on six vCPUs with 48 GiB of memory. Sixteen warmup blocks preceded blocks 26,032,587–26,032,698. The client verified all 128 canonical headers and reopened its database at the correct tip. The measured interval lasted 41.91 seconds. Its 45,360 user-mode samples represented 90.90 CPU-seconds across threads. Process counters bounded total user and kernel CPU at 110.91–111.69 seconds. Clock conversion residual was at most 12.6 µs, with zero CPU samples within that distance of either measurement boundary. [Diagnostic receipt](zevm-trace.json) · [Attribution and digests](zevm-mainnet-native.json)

## What used CPU

| Stack classification | Sampled user CPU | Share of all measured user CPU |
|---|---:|---:|
| LSM compaction | 37.63 s | 41.4% |
| LSM reads | 32.80 s | 36.1% |
| EVM execution and host, after separate storage and precompile attribution | 7.59 s | 8.4% |
| Other LSM operations | 2.60 s | 2.9% |
| Trie and state commitments after LSM attribution | 2.58 s | 2.8% |
| Transaction sender recovery | 1.55 s | 1.7% |
| Foreground LSM maintenance | 0.75 s | 0.8% |
| EVM precompiles | 0.66 s | 0.7% |

The most frequent compaction stack was the sorted-table merge comparing keys in `MergeIterator.next → lsm.block.order` (9,125 samples sharing its six innermost frames). The leading read stack checked a Bloom filter in `Table.get → lsm.bloom.mayContainHash` (6,389). Across all stack depths, Bloom lookups accounted for 16.20 CPU-seconds and LSM checksum code for 14.34 CPU-seconds. These are subsets of the table above. CRC32C time split across compaction (7.02 s), reads (5.78 s), other LSM operations (1.02 s) and foreground maintenance (0.52 s).

## Where the caller waited

| Native stage | Elapsed | Caller CPU, user and kernel | Sampled user CPU on caller | Sampled user CPU on other threads during stage |
|---|---:|---:|---:|---:|
| Ordered transactions | 19.68 s | 10.66 s | 9.43 s | 47.59 s |
| Compute state root | 14.91 s | 3.33 s | 1.92 s | 20.31 s |
| Stage executed block | 4.92 s | 1.76 s | 1.04 s | 4.42 s |

The ordered transaction caller spent 5.30 sampled CPU-seconds in state reads and 3.09 in EVM execution and host code. Workers simultaneously spent 20.09 sampled CPU-seconds on LSM reads and 17.50 on compaction. Across all measured stages, call stacks identified 14.39 CPU-seconds on other threads in speculative execution or its recording backend, 5.67 in background persistence, and 4.66 in prefetching. An additional 6.05 CPU-seconds came from other-thread stacks whose role could not be identified. Several workers can consume CPU at the same time. Their overlap identifies concurrency and does not establish which worker the caller needed to finish.

The state-root stage had an 11.58-second gap between wall and caller CPU. Workers sampled during this stage consumed 13.45 CPU-seconds on compaction, 4.93 on LSM reads, and 1.82 in trie and commitment code after LSM attribution. The state-root caller registered zero time inside traced `fsync` or `fdatasync` calls. Across all 112 blocks, kernel counters bracketed ZEVM process storage reads at 5.08–5.14 GB and writes at 2.07–2.09 GB. Cgroup-wide full I/O pressure was 7.78–7.86 seconds. The recording cannot split the root-stage gap among reads, worker joins, locks and scheduling. [Per-block clocks, CPU families and process I/O bounds](zevm-mainnet-native.blocks.jsonl.gz)

## The five slowest payloads

| Mainnet block | Diagnostic newPayload | Longest native stage | Stage elapsed / caller CPU |
|---:|---:|---|---:|
| 26,032,612 | 1.846 s | Stage executed block | 1.484 / 0.437 s |
| 26,032,675 | 1.709 s | Stage executed block | 1.488 / 0.438 s |
| 26,032,643 | 1.601 s | Stage executed block | 1.466 / 0.418 s |
| 26,032,598 | 1.352 s | Compute state root | 0.951 / 0.067 s |
| 26,032,589 | 1.003 s | Ordered transactions | 0.529 / 0.281 s |

The three longest requests were also the three longest in stock ZEVM trial 1. Each crossed the 128 MiB memtable threshold on the Engine caller. Each spent **1.004–1.005 seconds waiting for L0 backpressure**, 417–438 ms flushing columns and about 38 ms truncating the WAL. The L0 policy checks for at least 24 files in any column and sleeps for up to 50 iterations of 20 ms while the background compactor works. The caller performed zero foreground compactions. Inside these three maintenance intervals, 258 of 375 caller user-mode samples were CRC32C leaves (68.8%). The three maintenance intervals contributed 4.427 seconds in total. The remaining two slowest blocks spent most of their time in state-root and ordered transaction processing. [Stock comparison](../../README.md#verified-head-to-head-on-ethereum-mainnet) · [Cross-client stage comparison](paired-mainnet-stages.md)

## Reproduce

Run `python3 zevm_native_profile.py --evidence <evidence-directory> --harness <mainnet-replay-directory>` with the original SHA-verified diagnostic inputs. Then run `python3 zevm_native_figure.py --build-data` beside the attributed output. To redraw the chart from the compact figure JSON alone, run `python3 zevm_native_figure.py` beside that JSON. The classifier assigns each sample to one workload family from its inline stack. Its signature counts are inclusive. CPU period is attached to the time when the kernel took the sample. Code executing on the Linux TID recorded by a native stage counts as caller work; other TIDs count as temporal overlap. [Classifier](zevm_native_profile.py) · [Figure input](zevm-mainnet-native-figure.json) · [Figure renderer](zevm_native_figure.py) · [PDF](zevm-mainnet-native.pdf)

