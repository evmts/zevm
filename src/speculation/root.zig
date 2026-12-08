//! Selective speculative transaction execution for block import.
//!
//! Candidate transactions run early on isolated views of parent state. The
//! ordered import loop accepts a run only after validating its recorded
//! dependencies against the transactions before it, and otherwise executes
//! the transaction itself. Design: `docs/specs/internal/speculative-execution-performance.md`.
pub const policy = @import("policy.zig");
pub const read_set = @import("read_set.zig");
pub const validation = @import("validation.zig");
pub const install = @import("install.zig");
pub const session = @import("session.zig");
pub const commit = @import("commit.zig");
pub const worker = @import("worker.zig");
pub const flat_view = @import("flat_view.zig");
pub const stats = @import("stats.zig");

pub const Options = policy.Options;
pub const Hints = policy.Hints;
pub const Session = session.Session;
pub const BlockStats = stats.BlockStats;
pub const Totals = stats.Totals;

test {
    _ = @import("policy.zig");
    _ = @import("read_set.zig");
    _ = @import("validation.zig");
    _ = @import("install.zig");
    _ = @import("session.zig");
    _ = @import("commit.zig");
    _ = @import("worker.zig");
    _ = @import("flat_view.zig");
    _ = @import("stats.zig");
    _ = @import("commit_test.zig");
    _ = @import("session_test.zig");
    _ = @import("worker_test.zig");
}
