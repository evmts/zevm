//! On-disk path-addressed Merkle Patricia Trie subsystem (pure OS-free Zig).
pub const path_key = @import("path_key.zig");
pub const node_codec = @import("node_codec.zig");
pub const trie = @import("trie.zig");
pub const proof = @import("proof.zig");
pub const parallel = @import("parallel.zig");
pub const stack_trie = @import("stack_trie.zig");

pub const Nibbles = path_key.Nibbles;
pub const PathKey = path_key.PathKey;
pub const StoragePathKey = path_key.StoragePathKey;
pub const ChildRef = node_codec.ChildRef;
pub const Node = node_codec.Node;
pub const Mutation = trie.Mutation;
pub const Store = trie.Store;
pub const Proof = proof.Proof;
pub const StorageBatch = parallel.StorageBatch;
pub const StackTrie = stack_trie.StackTrie;
pub const applyMutations = trie.applyMutations;
pub const provePath = proof.provePath;
pub const verifyProof = proof.verifyProof;
pub const updateStorageTries = parallel.updateStorageTries;

test {
    _ = @import("path_key.zig");
    _ = @import("node_codec.zig");
    _ = @import("trie.zig");
    _ = @import("proof.zig");
    _ = @import("parallel.zig");
    _ = @import("stack_trie.zig");
}
