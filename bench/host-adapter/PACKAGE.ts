import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "host-adapter",
  summary: "EVM HostInterface vtable dispatch, balance/code/storage reads and writes",
  srcs: [
    "src/atomic64.zig",
    "src/console_log.zig",
    "src/database/state_store.zig",
    "src/host_adapter.zig",
    "src/platform/clock.zig",
    "src/telemetry.zig",
  ],
})

export const Package = suite.Package
