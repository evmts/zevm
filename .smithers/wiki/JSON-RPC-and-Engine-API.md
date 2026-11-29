---
title: JSON-RPC & Engine API Contract
tags: [rpc, engine-api, hive, console-log]
---

# JSON-RPC & Engine API Contract

See [[Overview]], [[Execution-Engine]], and `docs/specs/json-rpc-contract.md`.

## Transport & Dispatch

- `src/rpc/server.zig` serves HTTP JSON-RPC (`8545`), WebSocket subscriptions, and the Engine API listener (`8551`) with HS256 JWT validation (accepting the Hive test JWT secret in fixture mode).
- `src/rpc/dispatcher.zig` and `src/rpc/dispatch_wiring.zig` route requests across:
  - Core reads (`src/rpc/handlers/eth_read.zig`, `src/rpc/handlers/block_spec.zig`)
  - Block, receipt, and log queries (`src/rpc/block_queries.zig`, `src/rpc/handlers/block_query_handlers.zig`)
  - Simulation & tracing (`src/rpc/handlers/simulation.zig`, `src/rpc/handlers/debug_raw.zig`)
  - Submission & txpool (`src/rpc/handlers/tx_submission.zig`, `src/rpc/handlers/txpool.zig`)
  - Fork & dev controls (`src/rpc/dev_runtime.zig`, `src/rpc/trusted_fork_handlers.zig`, `src/rpc/handlers/dev_erc20.zig`)
  - Fork metadata (`src/rpc/handlers/eth_config.zig`)

## Hardhat `console.log` Capture

`src/console_log.zig` intercepts calls to the canonical Hardhat console address during execution and exposes captured entries via `tevm_drainConsoleLogs`. Internal gas estimates inside `eth_sendTransaction`, `eth_signTransaction`, and `eth_createAccessList` suppress duplicate recording so every log appears exactly once.

## Hive `ethereum/rpc-compat` Parity

`tools/hive_rpc_compat_smoke.js` builds `tools/hive/zevm-client/` and runs the official `lib/execution-apis` `rpc-compat` transcripts against a real ZEVM container. Block responses strictly match the `execution-apis` `Block` schema (omitting extra `totalDifficulty` fields).

## Engine Payload Import Pipeline

`engine_newPayload` executes a block once, and `engine_forkchoiceUpdated` makes it canonical without running it again.

1. `NodeRuntime.importEnginePayloadBlock` (`src/node/runtime.zig`) executes the payload on `engine_import_state`, the post-state of the last valid payload. When the payload's parent is not that state's head, it replays from genesis.
2. Before the block commits, `materializeImportedBlock` reads the block's undo-log entries. `src/state_diff.zig` turns them into a post-state write set: accounts, storage slots, storage maps, code, and cleared-storage marks. The block's receipts and that write set are appended to `engine_pending` (`src/node/engine_pending.zig`), a chain of up to 64 payloads rooted at a canonical block hash.
3. `NodeRuntime.setEngineCanonicalHead` extends the canonical head. If the pending chain starts at the current head and reaches the new one, `promoteEnginePendingBlocks` replays the write sets onto `state` and indexes the stored receipts and logs. It runs no transactions and computes no state roots. In any other case it falls back to re-executing the blocks (`materializeCanonicalExtension`) or, on a reorg, to a full replay (`materializeCanonicalStateAndIndexes`). `engine_fcu_fast_path_blocks` and `engine_fcu_replayed_blocks` count the blocks each path handled.
4. State roots are incremental on every path that keeps a state alive:
   - `block_builder.StorageTrieCache` follows the storage observer of `state` or `engine_import_state`.
   - `src/account_trie_cache.zig` keeps the account-level trie. Every round diffs it against the live state, so a revert, reorg, or `anvil_set*` call cannot leave a stale root.
5. Sender recovery for blocks of 16 or more transactions runs on up to 8 threads (`src/node/sender_recovery.zig`). The calls go to libsecp256k1 (`src/secp256k1_c.zig`), and failures are reported in transaction order.
