//! On-disk path-addressed Merkle Patricia Trie subsystem (pure OS-free Zig).
pub const path_key = @import("path_key.zig");
pub const node_codec = @import("node_codec.zig");
pub const trie = @import("trie.zig");
pub const parallel = @import("parallel.zig");

pub const Nibbles = path_key.Nibbles;
pub const PathKey = path_key.PathKey;
pub const StoragePathKey = path_key.StoragePathKey;
pub const ChildRef = node_codec.ChildRef;
pub const Node = node_codec.Node;
pub const Mutation = trie.Mutation;
pub const Store = trie.Store;
pub const StorageBatch = parallel.StorageBatch;
pub const applyMutations = trie.applyMutations;
pub const updateStorageTries = parallel.updateStorageTries;

test {
    _ = @import("path_key.zig");
    _ = @import("node_codec.zig");
    _ = @import("trie.zig");
    _ = @import("parallel.zig");
}
