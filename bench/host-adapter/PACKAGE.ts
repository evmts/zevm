import { benchSuite } from "../suite.ts"

const suite = benchSuite({
  name: "host-adapter",
  summary: "EVM HostInterface vtable dispatch, balance/code/storage reads and writes",
  srcs: [
    "src/console_log.zig",
    "src/database/state_store.zig",
    "src/host_adapter.zig",
    "src/platform/clock.zig",
    "src/platform/native/io.zig",
    "src/platform/native/stack_fallback.zig",
    "src/telemetry.zig",
  ],
})

export const Package = suite.Package
