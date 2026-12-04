`zevm.database` combines journaled account state with account and contract-code stores used by block execution. Reach for it when embedding ZEVM execution and you need owned in-memory state or a Merkle account root.

## Working example

This complete Zig program was run with the repository exposed as the `zevm` build module.

```zig
const std = @import("std");
const zevm = @import("zevm");

pub fn main() !void {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var db = try zevm.database.Database.init(allocator, null);
    defer db.deinit(allocator);

    if (db.accounts.stateRoot() != null) return error.ExpectedEmptyDatabase;
    std.debug.print("state_root=null\n", .{});
}
```

```bash
zig build run-database
```

```text
state_root=null
```

## API

The public declarations come from [`database/root.zig`](https://github.com/evmts/zevm/blob/main/src/database/root.zig), [`database.zig`](https://github.com/evmts/zevm/blob/main/src/database/database.zig), [`accounts.zig`](https://github.com/evmts/zevm/blob/main/src/database/accounts.zig), and [`contracts.zig`](https://github.com/evmts/zevm/blob/main/src/database/contracts.zig).

| Type | Members |
| --- | --- |
| `Database` | `init`, `deinit`, `syncAccountToTrie`, `syncCachedAccountsToTrie`, plus `state`, `accounts`, and `contracts` |
| `Accounts` | `init`, `deinit`, `get`, `put`, `remove`, `stateRoot` |
| `Contracts` | `init`, `deinit`, `get`, `put`, `remove` |

`StateManager` is the account-state source of truth. Call a sync method before reading the account trie root after state mutations.

## Disk-Backed Full-Node Storage

For persistent, bounded-RAM full nodes, ZEVM also ships a Nethermind-inspired multi-column storage stack behind the platform-injectable `platform.KvBackend` interface:

- `src/platform/kv.zig` (`KvBackend`, `Column`, pure `MemKv`) and `src/platform/executor.zig` (`Executor`, `InlineExecutor`)
- `src/lsm/` (`NativeFlatKv`: pure-Zig multi-column LSM with 10-bit Bloom filters, restart-point binary-search SSTables, 16-shard thread-safe block cache, shared atomic WAL, and leveled compaction)
- `src/flat/` (`FlatDb`, `LayerTree`, byte-bounded `ReadCache`), `src/pathtrie/` (HalfPath on-disk `PathTrie`), `src/chainstore/` (`DiskChainStore`), and `src/snapsync/` (`FlatSnapSink`)

See [Storage And Sync Architecture](../../concepts/storage-and-sync) and [Run A Full Node](../../quickstart/run-full-node).

## Neighbours

[Execution library](./execution-library) · [Genesis and chain import](./genesis-and-chain-import) · [State, fork, and snapshots](../../concepts/state-fork-and-snapshots)
