//! Native multi-column LSM key-value engine behind `platform.KvBackend`.
//! Native hosts only: it uses files, locks and threads.
const native_flat_kv = @import("native_flat_kv.zig");

pub const NativeFlatKv = native_flat_kv.NativeFlatKv;
pub const Options = @import("compaction.zig").Options;
pub const Stats = native_flat_kv.Stats;
pub const bloom = @import("bloom.zig");
pub const compaction = @import("compaction.zig");
pub const sstable = @import("sstable.zig");

test {
    _ = @import("ref_count.zig");
    _ = @import("bloom.zig");
    _ = @import("block.zig");
    _ = @import("block_cache.zig");
    _ = @import("memtable.zig");
    _ = @import("manifest.zig");
    _ = @import("wal.zig");
    _ = @import("sstable.zig");
    _ = @import("version.zig");
    _ = @import("compaction.zig");
    _ = @import("native_flat_kv.zig");
    _ = @import("lsm_test.zig");
}
