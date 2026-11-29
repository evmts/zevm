//! The seam between the snap state-sync state machine and the network.
//! Production wires it to connected peers (`snap_client.zig`); tests wire it
//! to an in-memory snapshot.
//!
//! Every request returns the decoded reply (caller calls `deinit`), or null
//! when no peer answered in time.
const std = @import("std");
const snap_messages = @import("snap_messages.zig");

/// The block whose state is being synced.
pub const Pivot = struct {
    number: u64,
    hash: [32]u8,
    state_root: [32]u8,
};

pub const Fetcher = struct {
    ctx: *anyopaque,
    /// Picks the pivot to sync to (normally the best peer head minus a
    /// distance). `current` is the pivot that just went stale, if any; an
    /// implementation may wait a little for a newer one.
    pivot: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, current: ?Pivot) anyerror!?Pivot,
    accountRange: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        origin: [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.AccountRange,
    storageRanges: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        accounts: []const [32]u8,
        origin: ?[32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.StorageRanges,
    byteCodes: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        hashes: []const [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.ByteCodes,
    /// `paths` are snap path sets: `[account_path]` or `[account_hash, slot_path...]`.
    trieNodes: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        paths: []const []const []const u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.TrieNodes,
};
