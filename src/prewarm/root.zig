//! Parallel state prewarming subsystem (pure OS-free Zig).
pub const prewarmer = @import("prewarmer.zig");

pub const SlotHint = prewarmer.SlotHint;
pub const BlockHints = prewarmer.BlockHints;
pub const OwnedBlockHints = prewarmer.OwnedBlockHints;
pub const extractBlockHints = prewarmer.extractBlockHints;
pub const Prewarmer = prewarmer.Prewarmer;

const evm_backend = @import("../evm_backend.zig");
const guillotine = if (evm_backend.guillotine_supported) @import("guillotine") else struct {};

/// Storage lookahead needs Guillotine's storage plans, so it exists only where
/// the Guillotine backend is compiled in and the pinned Guillotine has them.
/// Against an older Guillotine the feature compiles out and the flag does nothing.
pub const lookahead_supported = evm_backend.guillotine_supported and
    @hasDecl(guillotine, "storage_plan") and @hasDecl(guillotine, "storage_plan_extract");
pub const storage_lookahead = if (lookahead_supported) @import("storage_lookahead.zig") else struct {};
pub const lookahead_stats = if (lookahead_supported) @import("lookahead_stats.zig") else struct {};

test {
    _ = @import("prewarmer.zig");
    if (lookahead_supported) {
        _ = @import("plan_cache.zig");
        _ = @import("hint_table.zig");
        _ = @import("lookahead_stats.zig");
        _ = @import("lookahead_types.zig");
        _ = @import("storage_lookahead.zig");
        _ = @import("storage_lookahead_test.zig");
    }
}
