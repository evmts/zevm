---
title: "ZEVM Internal Support: Worker Budget And Stage Scheduling"
---

# ZEVM Internal Support: Worker Budget And Stage Scheduling

This page is non-normative support for `docs/specs/prd.md`. It describes how
block-processing stages of the native `flat_lsm` Engine API import share CPU
cores, and the interface a stage uses to join that budget.

## 1. Rule

One budget bounds every thread doing block-processing work, the importing
thread included. Ready work is ordered by what blocks the current payload, not
by arrival.

```
budget = ZEVM_WORKER_BUDGET, else the CPU count        helper threads = budget - 1

importing thread   [ decode | recover | execute transactions ........ | roots | validate ]
helper threads     [        | recover | prewarm, transactions root .. | roots |          ]
                              critical  optional, required              critical
```

`budget = 1` runs every stage on the importing thread. Browsers, Cloudflare
Workers, and single-threaded builds use `InlineExecutor`, which behaves the
same way.

## 2. Classes

| Class | Meaning | Who runs it |
| --- | --- | --- |
| `critical` | A thread is blocked on it now. Fork-join batches and joined jobs. | The blocked thread plus idle helpers. |
| `required` | Must finish before the payload reports `VALID`. Nothing waits yet. | Idle helpers, or the thread that calls `join` or `close`. |
| `optional` | Advisory. May be declined, and cancelled before it starts. | Idle helpers only. |

Helpers pick the most urgent ready task: class first, then the older payload
group, then the lower `distance`, then arrival order.

A thread that joins work runs that work's unclaimed tasks itself. A required
job therefore cannot starve: its owner runs it at `join` or `close` at the
latest. A nested fork-join cannot deadlock for the same reason. A thread
blocked in a join lends its budget slot to a helper.

## 3. Interface

The interface lives in `src/platform/executor.zig` and is additive. The four
original `Executor` entry points keep their contracts.

| Call | Use |
| --- | --- |
| `exec.runBatchStage(stage, tasks)` | Critical fork-join. Returns when every task finished. |
| `exec.spawnAdvisoryStage(stage, distance, task)` | Optional task. An accepted task always runs; `exec.drain()` waits for it. At most 128 are accepted at once. |
| `exec.shouldYield()` | True when critical or required work waits for a worker. Long optional tasks poll it and stop early. |
| `exec.group()` then `group.enter()` / `group.close()` | One payload's lifetime. `close` returns only after every job of the group finished or was cancelled. |
| `group.submit(&job, label, task)` | Required job in a caller-owned `Job`. |
| `group.offer(&job, label, task)` | Optional job in a caller-owned `Job`. Returns false when declined. |
| `group.join(&job)` | Wait for one job. A job still queued runs on the caller. |
| `group.tryRun(&job)` | Run a job on the caller if no worker took it. Never waits. Use it to do the next job while another is running elsewhere. |
| `group.cancelOptional()` / `group.isCancelled()` | Drop unstarted offered jobs and signal running ones. |
| `exec.stats()` | Queue wait, run time, and task counts per stage; time spent at each active-thread count. |

Rules for callers:

1. A `Job` and its `WorkGroup` stay pinned in memory until the job is finished
   and the group is closed. The scheduler stores nothing else, so it never
   allocates.
2. A task may run on a helper thread or on the joining thread. It must use a
   thread-safe allocator, never a per-request arena.
3. A task must not hold a lock its joiner holds.
4. One thread enters and closes a group. Unlabelled `Executor` calls made on
   that thread, and on helpers running the group's jobs, join the group.
5. A result must not depend on which thread ran a task or in what order tasks
   of one batch ran.

## 4. Stages

`Stage` names the owner of a unit of work. Telemetry reports each stage
separately.

| Stage | Class | Owner | Status |
| --- | --- | --- | --- |
| `sender_recovery` | required, `distance` = chunk index (critical in blocking mode) | `src/node/sender_recovery.zig` | implemented |
| `storage_trie`, `account_trie` | critical | `src/pathtrie/parallel.zig` | implemented |
| `transactions_root` | required | `src/node/payload_stages.zig` | implemented |
| `prewarm` | optional | `src/prewarm/prewarmer.zig` | implemented |
| `receipts_root` | required | incremental receipt root | reserved |
| `speculative_execution` | required or optional | selective transaction execution | reserved |
| `storage_lookahead` | optional, `distance` = transactions ahead | storage lookahead | reserved |
| `persistence` | optional | adaptive persistence | reserved |

## 5. Engine import order

`NodeRuntime.importEnginePayloadBlock` opens one group per payload.

```
caller    decode | execute tx 0 .. tx n (joins the chunk a transaction needs) | roots | validate
helpers          | recover chunk 0, 1, 2 .. in transaction order             | roots |
                 | prefetch recipients, then each chunk's senders            |
                 | transactions root (after the last chunk)                  |
```

1. Sender recovery overlaps execution. Chunks of 16 transactions are required
   jobs ordered by transaction index (`sender_recovery.Overlapped`). Before
   each transaction the caller needs that transaction's chunk. It recovers the
   chunk itself when no helper took it. While a helper is recovering it, the
   caller recovers the next unclaimed chunk instead of sleeping, and waits
   only when no chunk is left. With a budget of 1 this is serial recovery,
   one chunk at a time.
2. The transactions root is a required job queued behind the recovery chunks.
   It reads only the payload. `validateBlock` joins it after the state root.
3. Prewarming is optional work. Recipients and access lists are prefetched
   from the decoded transactions at once; each recovery chunk schedules the
   prefetch of its senders when it finishes (`payload_stages.SenderPrewarm`).
   Prewarming stops when the last transaction finishes, before root hashing.
4. Storage tries and the account trie run as critical batches.
5. `close` waits for anything left. No job outlives the payload.

A failed signature is reported when execution reaches that transaction, as
before. An invalid payload sets a stop flag, so unread chunks return without
recovering.

Switches for measurement and fallback:

| Variable | Effect |
| --- | --- |
| `ZEVM_WORKER_BUDGET=N` | Budget of the process-wide executor. |
| `ZEVM_SENDER_RECOVERY_BLOCKING` | Recover the whole block as one critical batch before the first transaction. |
| `ZEVM_TXROOT_SERIAL` | Compute the transactions root on the caller during validation. |
| `ZEVM_TXROOT_BEFORE_RECOVERY` | Queue the transactions root ahead of sender recovery. |

## 6. Sharing cores is not ordering stages

Nethermind separated the two in consecutive changes. Pull request 14182 put
block-processing stages on one worker budget. Pull request 14213 then moved
sender recovery behind the transactions root, because the handler blocks on
that root and it was queueing behind recovery on the shared workers.

ZEVM needs the two results at different times: a sender when execution
reaches its transaction, the transactions root only at validation. Classes
and distance express that directly, so ZEVM does not copy the Nethermind
order. Like Nethermind, ZEVM recovers a sender inline when execution reaches
a transaction whose chunk no helper has taken.

## 7. Limits

- With more than one importing thread, each extra one can add one running
  thread above the budget until helpers finish their current task.
- Snap sync, the LSM compactor, RPC connection threads, and P2P threads are
  outside the budget.
- A running optional task is not preempted. It releases its worker when it
  returns or polls `shouldYield`.
- The process-wide executor keeps its idle helper threads for the process
  lifetime.
