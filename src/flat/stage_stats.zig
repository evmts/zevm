//! Size and coalescing counters of one staged flush batch.
const std = @import("std");

pub const StageStats = struct {
    blocks: u64 = 0,
    /// Account, slot and trie-node writes in the layers before coalescing.
    input_writes: u64 = 0,
    /// Final-state operations left after coalescing (tombstones included).
    final_ops: u64 = 0,
    history_ops: u64 = 0,
    prune_ops: u64 = 0,
    /// Key plus value bytes of the whole batch.
    payload_bytes: u64 = 0,

    pub fn add(self: *StageStats, other: StageStats) void {
        inline for (std.meta.fields(StageStats)) |field| {
            @field(self, field.name) += @field(other, field.name);
        }
    }
};
