const std = @import("std");
const primitives = @import("primitives");

/// Filter parameters matching eth_getLogs spec.
pub const LogFilter = struct {
    from_block: ?u64 = null,
    to_block: ?u64 = null,
    block_hash: ?[32]u8 = null,
    addresses: ?[]const primitives.Address.Address = null,
    topics: ?[]const ?[]const [32]u8 = null,
};

pub fn deinitLogFilter(allocator: std.mem.Allocator, filter: *LogFilter) void {
    if (filter.addresses) |addresses| {
        allocator.free(addresses);
        filter.addresses = null;
    }
    if (filter.topics) |topics| {
        for (topics) |maybe_topic_set| {
            if (maybe_topic_set) |topic_set| allocator.free(topic_set);
        }
        allocator.free(topics);
        filter.topics = null;
    }
}

/// An indexed log entry with block_hash stored alongside (EventLog lacks block_hash).
pub const IndexedLog = struct {
    log: primitives.EventLog.EventLog,
    block_hash: [32]u8,
};

const BlockRange = struct {
    start: usize,
    end: usize,
    bloom: [4]u64 = .{ 0, 0, 0, 0 },
    /// Block the range belongs to, so `removeBlocksAbove` can retire the
    /// by-hash entry of a block that carries no logs.
    block_number: u64 = 0,
    block_hash: [32]u8 = @as([32]u8, @splat(0)),
};

pub const LogIndex = struct {
    logs: std.ArrayListUnmanaged(IndexedLog),
    block_range: std.AutoHashMapUnmanaged(u64, BlockRange),
    block_hash_range: std.AutoHashMapUnmanaged([32]u8, BlockRange),
    /// Sorted by `block_number` ascending for cache-contiguous range scans with zero hash lookups.
    block_entries: std.ArrayListUnmanaged(BlockRange),
    /// Logs at or past this offset were retired by `removeBlocksAbove`. No
    /// range references them; the next append or `deinit` frees them.
    live_len: usize = 0,
    /// True if an out-of-order append or overwrite broke monotone `range.end`
    /// ordering across `block_entries`.
    has_out_of_order_ranges: bool = false,

    pub fn init() LogIndex {
        return .{
            .logs = .empty,
            .block_range = .{},
            .block_hash_range = .{},
            .block_entries = .empty,
        };
    }

    pub fn deinit(self: *LogIndex, allocator: std.mem.Allocator) void {
        for (self.logs.items) |entry| {
            allocator.free(entry.log.topics);
            allocator.free(entry.log.data);
        }
        self.logs.deinit(allocator);
        self.block_range.deinit(allocator);
        self.block_hash_range.deinit(allocator);
        self.block_entries.deinit(allocator);
    }

    pub fn clone(self: *const LogIndex, allocator: std.mem.Allocator) !LogIndex {
        var cloned = LogIndex.init();
        errdefer cloned.deinit(allocator);

        const live_logs = self.logs.items[0..@min(self.live_len, self.logs.items.len)];
        try cloned.logs.ensureTotalCapacity(allocator, live_logs.len);
        for (live_logs) |entry| {
            const cloned_log = try cloneEventLog(allocator, entry.log);
            var log_owned = false;
            errdefer if (!log_owned) {
                allocator.free(cloned_log.topics);
                allocator.free(cloned_log.data);
            };
            cloned.logs.appendAssumeCapacity(.{
                .log = cloned_log,
                .block_hash = entry.block_hash,
            });
            log_owned = true;
        }
        cloned.live_len = cloned.logs.items.len;
        cloned.has_out_of_order_ranges = self.has_out_of_order_ranges;

        try cloned.block_range.ensureTotalCapacity(allocator, self.block_range.count());
        var range_it = self.block_range.iterator();
        while (range_it.next()) |entry| {
            cloned.block_range.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
        }

        try cloned.block_hash_range.ensureTotalCapacity(allocator, self.block_hash_range.count());
        var hash_it = self.block_hash_range.iterator();
        while (hash_it.next()) |entry| {
            cloned.block_hash_range.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
        }

        try cloned.block_entries.appendSlice(allocator, self.block_entries.items);

        return cloned;
    }

    /// Append all logs from a mined block's receipts. Must be called in ascending block order.
    /// On error the index is unchanged.
    pub fn appendBlockLogs(
        self: *LogIndex,
        allocator: std.mem.Allocator,
        block_number: u64,
        block_hash: [32]u8,
        receipts: []const primitives.Receipt.Receipt,
    ) !void {
        var log_count: usize = 0;
        for (receipts) |receipt| {
            log_count = std.math.add(usize, log_count, receipt.logs.len) catch return error.OutOfMemory;
        }

        // Free logs retired by `removeBlocksAbove`; no range references them.
        self.truncateLogs(allocator, self.live_len);

        // Reserve every container before the first mutation so a failed
        // allocation cannot leave logs without a range or a range without its
        // sorted block entry.
        try self.logs.ensureUnusedCapacity(allocator, log_count);
        try self.block_range.ensureUnusedCapacity(allocator, 1);
        try self.block_hash_range.ensureUnusedCapacity(allocator, 1);
        try self.block_entries.ensureUnusedCapacity(allocator, 1);

        const start = self.logs.items.len;
        var bloom = [_]u64{ 0, 0, 0, 0 };
        errdefer {
            for (self.logs.items[start..]) |entry| {
                allocator.free(entry.log.topics);
                allocator.free(entry.log.data);
            }
            self.logs.shrinkRetainingCapacity(start);
        }

        for (receipts) |receipt| {
            for (receipt.logs) |log| {
                const cloned = try cloneEventLog(allocator, log);
                self.logs.appendAssumeCapacity(.{
                    .log = cloned,
                    .block_hash = block_hash,
                });
                bloomAdd(&bloom, &cloned.address.bytes);
                for (cloned.topics) |topic| {
                    bloomAdd(&bloom, &topic);
                }
            }
        }

        // Infallible from here: capacity is reserved.
        const end = self.logs.items.len;
        self.live_len = end;
        const range = BlockRange{
            .start = start,
            .end = end,
            .bloom = bloom,
            .block_number = block_number,
            .block_hash = block_hash,
        };
        const prev_range = self.block_range.get(block_number);
        if (prev_range) |old_range| {
            if (!std.mem.eql(u8, &old_range.block_hash, &block_hash)) {
                _ = self.block_hash_range.remove(old_range.block_hash);
            }
        }
        self.block_range.putAssumeCapacity(block_number, range);
        self.block_hash_range.putAssumeCapacity(block_hash, range);
        if (prev_range == null) {
            const entries = self.block_entries.items;
            if (entries.len == 0 or entries[entries.len - 1].block_number < block_number) {
                self.block_entries.appendAssumeCapacity(range);
            } else {
                const pos = lowerBoundEntries(self.block_entries.items, block_number);
                self.block_entries.insertAssumeCapacity(pos, range);
                self.has_out_of_order_ranges = true;
            }
        } else {
            const pos = lowerBoundEntries(self.block_entries.items, block_number);
            if (pos < self.block_entries.items.len and self.block_entries.items[pos].block_number == block_number) {
                self.block_entries.items[pos] = range;
                if (pos + 1 < self.block_entries.items.len) {
                    self.has_out_of_order_ranges = true;
                }
            }
        }
    }

    /// Remove every indexed block strictly above `max_block_number` (reorg to
    /// a shorter or different canonical chain). Lookups by number and by hash
    /// for the removed blocks return nothing afterwards.
    ///
    /// Runs in O(removed) time for ascending-order chains by retiring only the
    /// dropped tail `block_entries[keep..]`.
    pub fn removeBlocksAbove(self: *LogIndex, max_block_number: u64) void {
        // `block_entries` is sorted ascending: drop its tail.
        const keep = if (max_block_number == std.math.maxInt(u64))
            self.block_entries.items.len
        else
            lowerBoundEntries(self.block_entries.items, max_block_number + 1);
        if (keep == self.block_entries.items.len) return;

        for (self.block_entries.items[keep..]) |entry| {
            _ = self.block_range.remove(entry.block_number);
            if (self.block_hash_range.get(entry.block_hash)) |mapped| {
                if (mapped.block_number > max_block_number) {
                    _ = self.block_hash_range.remove(entry.block_hash);
                }
            }
        }
        self.block_entries.shrinkRetainingCapacity(keep);

        // Retire the log tail that no surviving range references. Logs below
        // the highest surviving range stay in place so every range keeps its
        // offsets.
        if (keep == 0) {
            self.live_len = 0;
            self.has_out_of_order_ranges = false;
        } else if (!self.has_out_of_order_ranges) {
            self.live_len = @min(self.live_len, self.block_entries.items[keep - 1].end);
        } else {
            var live_end: usize = 0;
            for (self.block_entries.items) |range| live_end = @max(live_end, range.end);
            self.live_len = @min(self.live_len, live_end);
        }
    }

    fn truncateLogs(self: *LogIndex, allocator: std.mem.Allocator, new_len: usize) void {
        if (new_len >= self.logs.items.len) return;
        for (self.logs.items[new_len..]) |entry| {
            allocator.free(entry.log.topics);
            allocator.free(entry.log.data);
        }
        self.logs.shrinkRetainingCapacity(new_len);
    }

    /// Borrow the canonical logs of a block while the caller holds the runtime lock.
    pub fn logsForBlock(self: *const LogIndex, hash: [32]u8) []const IndexedLog {
        const range = self.block_hash_range.get(hash) orelse return &.{};
        return self.logs.items[range.start..range.end];
    }

    /// Execute a filter query. Returns owned slice of matching logs (caller frees).
    pub fn query(
        self: *const LogIndex,
        allocator: std.mem.Allocator,
        filter: LogFilter,
        head_block_number: u64,
    ) ![]IndexedLog {
        return self.queryBounded(allocator, filter, head_block_number, std.math.maxInt(usize));
    }

    /// Execute a filter query returning at most `max_results` matching logs.
    /// Stops scanning early once `max_results` entries have been collected.
    pub fn queryBounded(
        self: *const LogIndex,
        allocator: std.mem.Allocator,
        filter: LogFilter,
        head_block_number: u64,
        max_results: usize,
    ) ![]IndexedLog {
        // Validation
        if (filter.block_hash != null and (filter.from_block != null or filter.to_block != null)) {
            return error.InvalidFilter;
        }
        const from = filter.from_block orelse 0;
        const to = filter.to_block orelse head_block_number;
        if (from > to) {
            return error.InvalidFilter;
        }
        if (to > head_block_number) {
            return error.InvalidFilter;
        }

        if (max_results == 0) return try allocator.alloc(IndexedLog, 0);

        const compiled = CompiledFilter.init(filter);

        // O(1) lookup by blockHash when specified
        if (filter.block_hash) |bh| {
            if (self.block_hash_range.get(bh)) |range| {
                if (range.start < range.end) {
                    if (compiled.is_unfiltered) {
                        const slice = self.logs.items[range.start..range.end];
                        const take = @min(slice.len, max_results);
                        return try allocator.dupe(IndexedLog, slice[0..take]);
                    }
                    if (compiled.mayMatch(range.bloom, filter)) {
                        var results: std.ArrayListUnmanaged(IndexedLog) = .empty;
                        errdefer results.deinit(allocator);
                        for (self.logs.items[range.start..range.end]) |entry| {
                            if (matchesFilter(entry, filter)) {
                                try results.append(allocator, entry);
                                if (results.items.len >= max_results) break;
                            }
                        }
                        return try results.toOwnedSlice(allocator);
                    }
                }
            }
            return try allocator.alloc(IndexedLog, 0);
        }

        var results: std.ArrayListUnmanaged(IndexedLog) = .empty;
        errdefer results.deinit(allocator);

        // Contiguous binary search + linear scan over sorted block_entries (zero HashMap lookups, zero per-block hashing!)
        const start_idx = lowerBoundEntries(self.block_entries.items, from);
        for (self.block_entries.items[start_idx..]) |range| {
            if (range.block_number > to) break;
            if (range.start == range.end) continue;
            if (compiled.is_unfiltered) {
                const remaining = max_results - results.items.len;
                const slice = self.logs.items[range.start..range.end];
                const take = @min(slice.len, remaining);
                try results.appendSlice(allocator, slice[0..take]);
                if (results.items.len >= max_results) break;
                continue;
            }
            if (!compiled.mayMatch(range.bloom, filter)) continue;
            for (self.logs.items[range.start..range.end]) |entry| {
                if (matchesFilter(entry, filter)) {
                    try results.append(allocator, entry);
                    if (results.items.len >= max_results) break;
                }
            }
            if (results.items.len >= max_results) break;
        }

        return try results.toOwnedSlice(allocator);
    }
};

const BloomVec = @Vector(4, u64);

inline fn bloomVecMatches(bloom: BloomVec, mask: BloomVec) bool {
    return @reduce(.And, (bloom & mask) == mask);
}

const OrGroup = struct {
    start: u8,
    len: u8,
};

const CompiledFilter = struct {
    const MAX_INLINE_OR_MASKS = 64;
    const MAX_INLINE_OR_GROUPS = 5;

    /// Combined AND bloom mask for all single-element address and topic constraints.
    required_mask: BloomVec = @splat(0),
    /// Precomputed OR-group bloom masks (eliminates Wyhash inside per-block scan).
    or_masks: [MAX_INLINE_OR_MASKS]BloomVec = undefined,
    or_groups: [MAX_INLINE_OR_GROUPS]OrGroup = undefined,
    or_group_count: u8 = 0,
    /// True only when OR alternatives exceed the inline table capacity.
    overflow_or_groups: bool = false,
    /// True when neither addresses nor effective topics constrain the query.
    is_unfiltered: bool = true,

    fn addOrGroup(self: *CompiledFilter, masks_used: *usize, count: usize) ?usize {
        if (self.or_group_count >= MAX_INLINE_OR_GROUPS or masks_used.* + count > MAX_INLINE_OR_MASKS) {
            self.overflow_or_groups = true;
            return null;
        }
        const start = masks_used.*;
        self.or_groups[self.or_group_count] = .{
            .start = @intCast(start),
            .len = @intCast(count),
        };
        self.or_group_count += 1;
        masks_used.* += count;
        return start;
    }

    fn init(filter: LogFilter) CompiledFilter {
        var out = CompiledFilter{};
        var masks_used: usize = 0;

        if (filter.addresses) |addrs| if (addrs.len != 0) {
            out.is_unfiltered = false;
            if (addrs.len == 1) {
                out.required_mask |= bloomMaskVec(&addrs[0].bytes);
            } else if (out.addOrGroup(&masks_used, addrs.len)) |start| {
                for (addrs, 0..) |addr, idx| {
                    out.or_masks[start + idx] = bloomMaskVec(&addr.bytes);
                }
            }
        };
        if (filter.topics) |raw_topics| {
            // A wildcard position still requires the log to have that topic.
            if (raw_topics.len > 0) out.is_unfiltered = false;
            const topics = effectiveTopics(raw_topics);
            for (topics) |maybe_topic_set| {
                if (maybe_topic_set) |topic_set| {
                    if (topic_set.len == 0) continue;
                    if (topic_set.len == 1) {
                        out.required_mask |= bloomMaskVec(&topic_set[0]);
                    } else if (out.addOrGroup(&masks_used, topic_set.len)) |start| {
                        for (topic_set, 0..) |topic, idx| {
                            out.or_masks[start + idx] = bloomMaskVec(&topic);
                        }
                    }
                }
            }
        }
        return out;
    }

    inline fn mayMatch(self: *const CompiledFilter, bloom_arr: [4]u64, filter: LogFilter) bool {
        const bloom: BloomVec = bloom_arr;
        if (!bloomVecMatches(bloom, self.required_mask)) return false;
        for (self.or_groups[0..self.or_group_count]) |group| {
            var any = false;
            for (self.or_masks[group.start .. group.start + group.len]) |mask| {
                if (bloomVecMatches(bloom, mask)) {
                    any = true;
                    break;
                }
            }
            if (!any) return false;
        }
        if (self.overflow_or_groups) return bloomMayMatchFilter(bloom_arr, filter);
        return true;
    }
};

fn effectiveTopics(topics: []const ?[]const [32]u8) []const ?[]const [32]u8 {
    var len = topics.len;
    while (len > 0) {
        const slot = topics[len - 1] orelse {
            len -= 1;
            continue;
        };
        if (slot.len == 0) {
            len -= 1;
            continue;
        }
        break;
    }
    return topics[0..len];
}

fn lowerBoundEntries(sorted: []const BlockRange, target: u64) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid].block_number < target) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

inline fn bloomMask(bytes: []const u8) [4]u64 {
    const h = std.hash.Wyhash.hash(0, bytes);
    const b0: u8 = @truncate(h);
    const b1: u8 = @truncate(h >> 8);
    const b2: u8 = @truncate(h >> 16);
    var mask = [_]u64{ 0, 0, 0, 0 };
    mask[b0 >> 6] |= @as(u64, 1) << @as(u6, @truncate(b0));
    mask[b1 >> 6] |= @as(u64, 1) << @as(u6, @truncate(b1));
    mask[b2 >> 6] |= @as(u64, 1) << @as(u6, @truncate(b2));
    return mask;
}

inline fn bloomMaskVec(bytes: []const u8) BloomVec {
    return bloomMask(bytes);
}

inline fn bloomAdd(bloom: *[4]u64, bytes: []const u8) void {
    const mask: BloomVec = bloomMask(bytes);
    const cur: BloomVec = bloom.*;
    bloom.* = cur | mask;
}

inline fn bloomContains(bloom: [4]u64, bytes: []const u8) bool {
    return bloomVecMatches(bloom, bloomMask(bytes));
}

fn bloomMayMatchFilter(bloom: [4]u64, filter: LogFilter) bool {
    // An empty address list is no address constraint (matches Geth).
    if (filter.addresses) |addrs| if (addrs.len != 0) {
        var any = false;
        for (addrs) |addr| {
            if (bloomContains(bloom, &addr.bytes)) {
                any = true;
                break;
            }
        }
        if (!any) return false;
    };
    if (filter.topics) |raw_topics| {
        const topics = effectiveTopics(raw_topics);
        for (topics) |maybe_topic_set| {
            if (maybe_topic_set) |topic_set| {
                if (topic_set.len == 0) continue;
                var any = false;
                for (topic_set) |topic| {
                    if (bloomContains(bloom, &topic)) {
                        any = true;
                        break;
                    }
                }
                if (!any) return false;
            }
        }
    }
    return true;
}

pub fn matchesFilter(entry: IndexedLog, filter: LogFilter) bool {
    // Address filter. An empty list is no address constraint (matches Geth).
    if (filter.addresses) |addrs| if (addrs.len != 0) {
        var found = false;
        for (addrs) |addr| {
            if (std.mem.eql(u8, &entry.log.address.bytes, &addr.bytes)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    };

    // Topic filter. Every position, wildcards included, needs a topic in the
    // log: Geth's `filterLogs` skips a log when `len(topics) > len(log.Topics)`.
    if (filter.topics) |topics| {
        if (topics.len > entry.log.topics.len) return false;
        for (topics, 0..) |maybe_topic_set, i| {
            if (maybe_topic_set) |topic_set| {
                if (topic_set.len == 0) continue;
                var topic_match = false;
                for (topic_set) |required_topic| {
                    if (std.mem.eql(u8, &entry.log.topics[i], &required_topic)) {
                        topic_match = true;
                        break;
                    }
                }
                if (!topic_match) return false;
            }
        }
    }

    return true;
}

fn cloneEventLog(
    allocator: std.mem.Allocator,
    log: primitives.EventLog.EventLog,
) !primitives.EventLog.EventLog {
    var cloned = log;
    cloned.topics = try allocator.dupe(primitives.Hash.Hash, log.topics);
    errdefer allocator.free(cloned.topics);
    cloned.data = try allocator.dupe(u8, log.data);
    return cloned;
}
