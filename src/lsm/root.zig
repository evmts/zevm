//! Native multi-column LSM key-value engine behind `platform.KvBackend`.
//! Native hosts only: it uses files, locks and threads.
const native_flat_kv = @import("native_flat_kv.zig");

pub const NativeFlatKv = native_flat_kv.NativeFlatKv;
pub const Options = @import("compaction.zig").Options;
pub const Stats = native_flat_kv.Stats;
pub const bloom = @import("bloom.zig");

test {
    _ = @import("lsm_test.zig");
}
