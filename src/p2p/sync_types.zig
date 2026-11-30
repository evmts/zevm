//! Public vocabulary of the block download scheduler (`sync_scheduler.zig`):
//! configuration, the local-chain seam, actions for the driver, and the
//! outcomes a session or an import can have.
const sync_peers = @import("sync_peers.zig");

pub const ForkPolicy = enum { extend_only, longest_chain };

pub const Config = struct {
    header_batch: u64 = 128,
    body_batch: usize = 64,
    request_timeout_ms: i64 = 5_000,
    /// Upper bound of blocks per session; bounds scheduler memory.
    max_session_blocks: u64 = 8_192,
    /// When false the scheduler only tracks peer heads and never downloads.
    follow: bool = true,
    fork_policy: ForkPolicy = .extend_only,
    /// Pause before following again after a local import failure.
    local_failure_backoff_ms: i64 = 2_000,
    policy: sync_peers.Policy = .{},
};

/// The local canonical tip, as authorized by local mining or the Engine API.
pub const Tip = struct {
    number: u64,
    /// True once a consensus client drives the head through the Engine API.
    engine_authorized: bool = false,
    /// Highest finalized block number (0 when none).
    finalized: u64 = 0,
};

/// Read access to the local canonical chain.
pub const Chain = struct {
    ctx: *anyopaque,
    tip: *const fn (ctx: *anyopaque) Tip,
    canonicalHash: *const fn (ctx: *anyopaque, number: u64) ?[32]u8,
    /// True when `body` (raw `[txs, uncles, withdrawals?]`) matches `header`.
    bodyMatches: *const fn (ctx: *anyopaque, header: []const u8, body: []const u8) bool,
};

pub const Origin = union(enum) { hash: [32]u8, number: u64 };

pub const Action = union(enum) {
    get_headers: struct { peer: sync_peers.PeerId, request_id: u64, origin: Origin, amount: u64 },
    /// Hashes are `bodyHashes(first, count)`.
    get_bodies: struct { peer: sync_peers.PeerId, request_id: u64, first: usize, count: usize },
    /// Disconnect and ban: the peer sent data that failed verification.
    drop_peer: sync_peers.PeerId,
    /// Disconnect only: the peer stopped answering. It may reconnect at once.
    disconnect_peer: sync_peers.PeerId,
};

pub const RequestKind = union(enum) {
    head_probe: [32]u8,
    ancestor_probe: u64,
    anchor_probe: u64,
    headers: usize,
    bodies: struct { first: usize, count: usize },
};

pub const Request = struct {
    peer: sync_peers.PeerId,
    deadline_ms: i64,
    kind: RequestKind,
};

pub const ImportItem = struct { number: u64, header: []const u8, body: []const u8 };

/// How the driver's import of a block ended.
pub const ImportResult = enum {
    imported,
    /// The block failed validation: the advertised chain is invalid.
    invalid,
    /// The node could not import for its own reasons (memory, storage).
    local_failure,
};

/// How a session ended.
pub const Outcome = enum {
    none,
    /// Every block up to the session target was imported.
    completed,
    /// Data was still needed and no connected peer could serve it.
    unavailable,
    /// The target is on another branch than the local canonical chain.
    diverged,
    /// A block of the advertised chain failed validation.
    invalid_chain,
    /// The local node failed to import; following pauses briefly.
    local_failure,
};
