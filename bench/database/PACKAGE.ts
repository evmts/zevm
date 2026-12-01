import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "database",
  summary: "StateManager balance/storage/checkpoint/revert, Contracts store, and Accounts trie sync",
  srcs: [
    "src/database/accounts.zig",
    "src/database/contracts.zig",
    "src/database/database.zig",
    "src/database/disk_codec.zig",
    "src/database/disk_meta.zig",
    "src/database/disk_state_store.zig",
    "src/database/disk_store.zig",
    "src/database/root.zig",
    "src/database/state_store.zig",
    "src/database/wal.zig",
  ],
})

export const Package = suite.Package
