//! Pure OS-free Ethereum `e2store`, Snappy framed codec, and `era1` pre-Merge history reader.
pub const e2store = @import("e2store.zig");
pub const era1 = @import("era1.zig");
pub const snappy_framed = @import("snappy_framed.zig");

pub const Entry = e2store.Entry;
pub const EntryType = e2store.EntryType;
pub const BlockIndex = era1.BlockIndex;
pub const RawBlockTuple = era1.RawBlockTuple;
pub const Era1Reader = era1.Era1Reader;

test {
    _ = @import("e2store.zig");
    _ = @import("era1.zig");
    _ = @import("snappy_framed.zig");
    _ = @import("snappy_framed_test.zig");
}
