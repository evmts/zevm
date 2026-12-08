//! Full-node composition root (pure OS-free Zig; comptime-excluded from light WASM).
pub const state_backend = @import("state_backend.zig");
pub const dao_fork = @import("dao_fork.zig");
pub const premerge = @import("premerge.zig");
pub const block_commit = @import("block_commit.zig");
pub const full_node = @import("full_node.zig");
pub const era1_import = @import("era1_import.zig");
pub const persister = @import("persister.zig");

pub const FlatStateBackend = state_backend.FlatStateBackend;
pub const CommitInput = block_commit.CommitInput;
pub const FullNode = full_node.FullNode;
pub const Options = full_node.Options;
pub const Lookahead = full_node.Lookahead;
pub const LookaheadOptions = full_node.LookaheadOptions;

test {
    _ = @import("state_backend.zig");
    _ = @import("dao_fork.zig");
    _ = @import("premerge.zig");
    _ = @import("block_commit.zig");
    _ = @import("full_node.zig");
    _ = @import("era1_import.zig");
    _ = @import("persister.zig");
}
