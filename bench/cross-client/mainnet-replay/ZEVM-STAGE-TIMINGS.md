# Reading ZEVM's Engine timing records

Run the diagnostic binary with `ZEVM_PROFILE=log` and `ZEVM_LOG_LEVEL=info` for one replay from the sealed parent. Run the throughput comparison separately with the same binary, CPU affinity, database clone and client options, and profiling disabled. The extra clock reads, logging and sampling consume CPU. Use the time difference between repeated instrumented and uninstrumented runs to measure their cost.

The Engine logger writes one JSON event per stage with the **full block hash, block height and method**. On Linux, `start_monotonic_ns` and `wall_ns` locate the interval on the local host's monotonic clock. `thread_cpu_ns` measures user and kernel CPU time on the thread identified by `tid`. A null CPU sample means the thread clock was unavailable. If a worker runs during a caller's stage, its CPU appears in process-wide counters and the worker's samples. The difference between the caller's wall and CPU clocks includes sleeping, lock waits and scheduler delays. Attributing that difference to a specific cause requires a matching storage record or a stack/scheduler trace.

| Engine call | Outer stages, in order | Nested measurements |
| --- | --- | --- |
| `newPayload` | `np_preflight`, `np_parent_state`, `np_materialize`, `np_stage_block` | Materialization records begin during transaction preparation and cover the ordered loop, worker joins, post-execution calls, receipt finalization, state commitment, commitment validation and capture. `np_stage_block` includes staging the validated payload in the client database. |
| `forkchoiceUpdated` | `fc_prepare_head`, `fc_validate_ancestry`, `fc_apply_head`, `fc_finalize` | Inside `fc_finalize`, `fc_write_durable_pointers` includes a requested replay-log durability barrier. `fc_write_pointers` writes pointers without requesting the barrier. `fc_persist_policy` includes executing the persistence decision. `fc_drain_fallback` indicates a failed barrier and a synchronous recovery attempt. |

Use outer intervals for elapsed time per Engine call. Use nested intervals to explain part of a parent. The measured intervals exclude RPC request parsing, response encoding, payload creation requested through forkchoice attributes, and final deferred cleanup. The existing EXPB k6 durations measure the complete RPC. Normalizing by the same block hash lets the remaining time be compared with those outer intervals. Ordinary replay calls defer formatting their stage events until all Engine intervals have closed.

`ordered_transactions` includes speculation acceptance, serial execution of transactions requiring it, validation, preparation and ordered receipt emission. `join_planner_senders` covers the caller's bulk recovery join when a planner requires the complete sender list. `compute_state_root` encompasses storage-trie and account-trie work in the commitment hook. The existing telemetry counters add finer subdivisions. `hostState` is nested inside execution or system calls. The existing Chrome stage export places cumulative durations consecutively. Use native `engine_stage_timing` timestamps to correlate actual intervals.

### Writer stalls

`lsm_writer_wait` records waits of at least one millisecond to acquire the native LSM writer mutex. `lsm_maintenance` records memtable bytes at entry, the configured threshold, foreground compactions performed, and six disjoint wall durations for column flushes, acquiring the version mutex, foreground compaction, manifest publication, WAL truncation, and the final background-compactor signal/backpressure step. A synchronous explicit database flush can also produce this event below the memtable threshold. A maintenance record and another thread's overlapping lock-wait record reveal the owner and waiter independently.

### Retaining evidence

Run the extractor after completion. Pass the same warmup count as k6.

```sh
python3 zevm_stages.py --process-log "$round/process.log" \
  --payloads "$inputs/payloads.jsonl" --warmup 16 \
  --out "$round/zevm-stages.jsonl"
```

The extractor validates the block hash, presence of each mandatory stage, consecutive boundaries on the owning thread, and nesting for every measured block. It omits warmup, preserves only named diagnostic fields, and writes the relevant storage events separately to `zevm-storage-stages.jsonl`. Each storage event lists overlapping Engine intervals and whether it occurred on the same OS thread. A background event between requests can have an empty overlap list. Keep both JSONL files with the fixture and executable digests, settings and verified replay results.
