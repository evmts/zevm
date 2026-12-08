//! Nethermind-inspired FlatDB subsystem (pure OS-free Zig).
pub const keys = @import("keys.zig");
pub const codec = @import("codec.zig");
pub const read_cache = @import("read_cache.zig");
pub const layer = @import("layer.zig");
pub const layer_tree = @import("layer_tree.zig");
pub const history = @import("history.zig");
pub const flat_db = @import("flat_db.zig");
pub const concurrent_reader = @import("concurrent_reader.zig");
pub const flush_job = @import("flush_job.zig");
pub const persist_policy = @import("persist_policy.zig");

pub const AccountRecord = codec.AccountRecord;
pub const PersistedMarker = codec.PersistedMarker;
pub const BlockLayer = layer.BlockLayer;
pub const LayerTree = layer_tree.LayerTree;
pub const ReadCache = read_cache.ReadCache;
pub const FlatDb = flat_db.FlatDb;
pub const ConcurrentReader = concurrent_reader.ConcurrentReader;

test {
    _ = @import("keys.zig");
    _ = @import("codec.zig");
    _ = @import("read_cache.zig");
    _ = @import("layer.zig");
    _ = @import("layer_tree.zig");
    _ = @import("history.zig");
    _ = @import("history_test.zig");
    _ = @import("flat_db.zig");
    _ = @import("concurrent_reader.zig");
    _ = @import("stage_stats.zig");
    _ = @import("flush_job.zig");
    _ = @import("flush_job_test.zig");
    _ = @import("persist_policy.zig");
    _ = @import("persist_policy_test.zig");
}
