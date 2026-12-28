import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "database",
  summary: "StateManager balance/storage/checkpoint/revert, Contracts store, and Accounts trie sync",
  srcs: [
    "src/database/accounts.zig",
    "src/database/block_record.zig",
    "src/database/contracts.zig",
    "src/database/database.zig",
    "src/database/dirty_tracker.zig",
    "src/database/disk_codec.zig",
    "src/database/disk_legacy.zig",
    "src/database/disk_meta.zig",
    "src/database/disk_state_store.zig",
    "src/database/disk_store.zig",
    "src/database/history_store.zig",
    "src/database/keys.zig",
    "src/database/kv/block.zig",
    "src/database/kv/block_cache.zig",
    "src/database/kv/db.zig",
    "src/database/kv/durable.zig",
    "src/database/kv/manifest.zig",
    "src/database/kv/memtable.zig",
    "src/database/kv/merge_iter.zig",
    "src/database/kv/sstable.zig",
    "src/database/kv/write_batch.zig",
    "src/database/root.zig",
    "src/database/state_store.zig",
    "src/database/wal.zig",
    "src/platform/native/io.zig",
    "src/platform/native/stack_fallback.zig",
  ],
})

export const Package = suite.Package
