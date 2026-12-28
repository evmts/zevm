//! Nethermind-inspired FlatDB subsystem (pure OS-free Zig).
pub const keys = @import("keys.zig");
pub const codec = @import("codec.zig");
pub const read_cache = @import("read_cache.zig");
pub const layer = @import("layer.zig");
pub const layer_tree = @import("layer_tree.zig");
pub const history = @import("history.zig");
pub const flat_db = @import("flat_db.zig");

pub const AccountRecord = codec.AccountRecord;
pub const PersistedMarker = codec.PersistedMarker;
pub const BlockLayer = layer.BlockLayer;
pub const LayerTree = layer_tree.LayerTree;
pub const ReadCache = read_cache.ReadCache;
pub const FlatDb = flat_db.FlatDb;

test {
    _ = @import("keys.zig");
    _ = @import("codec.zig");
    _ = @import("read_cache.zig");
    _ = @import("layer.zig");
    _ = @import("layer_tree.zig");
    _ = @import("layer_tree_model_test.zig");
    _ = @import("history.zig");
    _ = @import("flat_db.zig");
}
