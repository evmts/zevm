//! Disk-backed chain store subsystem (pure OS-free Zig).
pub const disk_chain_store = @import("disk_chain_store.zig");

pub const BlockPointer = disk_chain_store.BlockPointer;
pub const TxLocation = disk_chain_store.TxLocation;
pub const BlockBundle = disk_chain_store.BlockBundle;
pub const DiskChainStore = disk_chain_store.DiskChainStore;

test {
    _ = @import("disk_chain_store.zig");
}
