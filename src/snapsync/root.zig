//! Disk-backed `snap/1` flat-state sync subsystem (pure OS-free Zig).
pub const flat_sink = @import("flat_sink.zig");

pub const AccountLeaf = flat_sink.AccountLeaf;
pub const StorageLeaf = flat_sink.StorageLeaf;
pub const SnapCursor = flat_sink.SnapCursor;
pub const FlatSnapSink = flat_sink.FlatSnapSink;

test {
    _ = @import("flat_sink.zig");
}
