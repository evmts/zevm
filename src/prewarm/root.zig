//! Parallel state prewarming subsystem (pure OS-free Zig).
pub const prewarmer = @import("prewarmer.zig");

pub const SlotHint = prewarmer.SlotHint;
pub const BlockHints = prewarmer.BlockHints;
pub const OwnedBlockHints = prewarmer.OwnedBlockHints;
pub const extractBlockHints = prewarmer.extractBlockHints;
pub const Prewarmer = prewarmer.Prewarmer;

test {
    _ = @import("prewarmer.zig");
}
