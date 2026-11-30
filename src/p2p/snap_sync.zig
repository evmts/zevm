//! snap/1 client: state-sync state machine over a `snap_fetch.Fetcher`.
//!
//! ```text
//! pivot     pick the block whose state to sync (Fetcher.pivot)
//! accounts  GetAccountRange from the cursor; every reply is range-proven
//!           against the pivot state root before it is stored
//! heal      if ranges came from an older pivot, GetTrieNodes repairs the
//!           account trie until it hashes to the pivot root (snap_heal.zig)
//! storage   per account: GetStorageRanges (proven against the account's
//!           storage root), or healing when stale slots are already present
//! code      GetByteCodes, checked by hash
//! done      state root, every storage root and every code hash verified
//! ```
//!
//! A reply that says "root unavailable" (empty) makes the machine re-pivot
//! and continue: downloaded data is kept and repaired by healing. Progress is
//! written to `Options.progress_path` so a restarted sync resumes.
//!
//! The result is hashed flat state (`snap_store.Store`). zevm's executing
//! `StateManager` is keyed by address and slot preimages, which snap does not
//! carry, so adopting the result as the node's head state needs a hash-keyed
//! state backend; this module stops at the verified store.
const std = @import("std");
const snap_trie = @import("snap_trie.zig");
const snap_store = @import("snap_store.zig");
const snap_account = @import("snap_account.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_heal = @import("snap_heal.zig");
const snap_progress = @import("snap_progress.zig");
const snap_tasks = @import("snap_tasks.zig");

pub const Options = struct {
    response_bytes: u64 = 256 * 1024,
    /// Accounts per GetStorageRanges request.
    storage_batch: usize = 32,
    /// Hashes per GetByteCodes request.
    code_batch: usize = 64,
    /// Consecutive "root unavailable" answers tolerated without a new pivot.
    max_stale_retries: u32 = 20,
    /// Upper bound of state-machine steps (guards against a peer that never converges).
    max_steps: u64 = 10_000_000,
    /// Progress file; null disables persistence.
    progress_path: ?[]const u8 = null,
    /// Save progress every this many requests.
    save_every: u64 = 16,
    /// Stop with `error.Interrupted` after this many requests (resume tests, shutdown).
    request_budget: ?u64 = null,
};

pub const Stats = struct {
    requests: u64 = 0,
    account_ranges: u64 = 0,
    storage_ranges: u64 = 0,
    code_requests: u64 = 0,
    heal: snap_heal.Stats = .{},
    pivots: u64 = 0,
    resumed: bool = false,
    /// An unreadable progress file was ignored and the sync started clean.
    progress_discarded: bool = false,
};

pub const Step = enum { progress, stale, done };

pub const Syncer = struct {
    allocator: std.mem.Allocator,
    fetcher: snap_fetch.Fetcher,
    options: Options,
    store: snap_store.Store = .{},
    progress: snap_progress.Progress = .{},
    stats: Stats = .{},
    /// Accounts below this index have verified storage and code.
    gap_cursor: usize = 0,
    /// Continuation of a storage range that did not fit one reply.
    storage_cursor: ?snap_tasks.StorageCursor = null,
    stale_retries: u32 = 0,
    last_saved_at: u64 = 0,

    /// Creates a syncer, resuming from `options.progress_path` when present.
    pub fn init(allocator: std.mem.Allocator, fetcher: snap_fetch.Fetcher, options: Options) !Syncer {
        var self = Syncer{ .allocator = allocator, .fetcher = fetcher, .options = options };
        if (options.progress_path) |path| {
            // A progress file that cannot be read (corrupt, oversize) is not
            // fatal: the sync starts clean and overwrites it.
            const loaded = snap_progress.load(allocator, path, &self.store) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => blk: {
                    self.store.deinit(allocator);
                    self.stats.progress_discarded = true;
                    break :blk null;
                },
            };
            if (loaded) |progress| {
                self.progress = progress;
                self.stats.resumed = true;
            }
        }
        return self;
    }

    pub fn deinit(self: *Syncer) void {
        self.store.deinit(self.allocator);
    }

    /// Runs to completion and returns the pivot whose state `store` now holds.
    pub fn run(self: *Syncer) !snap_fetch.Pivot {
        if (self.progress.pivot == null) try self.repivot();
        var steps: u64 = 0;
        while (steps < self.options.max_steps) : (steps += 1) {
            switch (try self.step()) {
                .progress => self.stale_retries = 0,
                .stale => try self.repivot(),
                .done => {
                    if (self.options.progress_path) |path| try snap_progress.remove(path);
                    return self.progress.pivot.?;
                },
            }
            try self.maybeSave(false);
        }
        return error.SnapSyncStalled;
    }

    fn maybeSave(self: *Syncer, force: bool) !void {
        const path = self.options.progress_path orelse return;
        if (!force and self.stats.requests - self.last_saved_at < self.options.save_every) return;
        try snap_progress.save(self.allocator, path, self.progress, &self.store);
        self.last_saved_at = self.stats.requests;
    }

    /// Accounts for one request; interrupts (after saving) when the budget is spent.
    fn spend(self: *Syncer) !void {
        if (self.options.request_budget) |budget| {
            if (self.stats.requests >= budget) {
                try self.maybeSave(true);
                return error.Interrupted;
            }
        }
        self.stats.requests += 1;
    }

    fn repivot(self: *Syncer) !void {
        const current = self.progress.pivot;
        const next = (try self.fetcher.pivot(self.fetcher.ctx, self.allocator, current)) orelse return error.NoPivot;
        if (current) |old| {
            if (std.mem.eql(u8, &old.state_root, &next.state_root)) {
                self.stale_retries += 1;
                if (self.stale_retries > self.options.max_stale_retries) return error.PivotUnavailable;
                return;
            }
        }
        self.progress.pivot = next;
        self.stats.pivots += 1;
        self.stale_retries = 0;
        // Everything is re-checked against the new root.
        self.gap_cursor = 0;
        self.storage_cursor = null;
        try self.maybeSave(true);
    }

    fn step(self: *Syncer) !Step {
        const pivot = self.progress.pivot.?;
        if (!self.progress.accounts_done) return self.downloadAccounts(pivot);
        const state_root = try self.store.stateRoot(self.allocator);
        if (!std.mem.eql(u8, &state_root, &pivot.state_root)) return self.healAccounts(pivot);
        return self.fillGaps(pivot);
    }

    fn downloadAccounts(self: *Syncer, pivot: snap_fetch.Pivot) !Step {
        try self.spend();
        self.stats.account_ranges += 1;
        const origin = self.progress.cursor;
        var reply = (try self.fetcher.accountRange(
            self.fetcher.ctx,
            self.allocator,
            pivot.state_root,
            origin,
            self.options.response_bytes,
        )) orelse return error.NoSnapPeer;
        defer reply.deinit(self.allocator);
        if (reply.accounts.len == 0 and reply.proof.len == 0) return .stale;

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const leaves = try arena.alloc(snap_trie.Leaf, reply.accounts.len);
        for (reply.accounts, leaves) |entry, *leaf| {
            const account = snap_account.decodeSlim(entry.body) catch return error.BadAccountRange;
            leaf.* = .{ .key = entry.hash, .value = try snap_account.encodeFull(arena, account) };
        }
        const verified = snap_trie.verifyRange(arena, pivot.state_root, origin, leaves, reply.proof) catch |err| {
            return if (err == error.OutOfMemory) err else error.BadAccountRange;
        };
        const done = try snap_tasks.storeRange(self.allocator, &self.store.accounts, origin, leaves, verified.more);
        if (done) {
            self.progress.accounts_done = true;
        } else {
            self.progress.cursor = snap_tasks.successor(leaves[leaves.len - 1].key).?;
        }
        return .progress;
    }

    fn healAccounts(self: *Syncer, pivot: snap_fetch.Pivot) !Step {
        var healer = snap_heal.Healer{
            .allocator = self.allocator,
            .fetcher = self.fetcher,
            .state_root = pivot.state_root,
            .target = .{ .leaves = &self.store.accounts, .root = pivot.state_root },
            .stats = &self.stats.heal,
        };
        const before = self.stats.heal.requests;
        const outcome = healer.run();
        self.stats.requests += self.stats.heal.requests - before;
        self.gap_cursor = 0;
        self.storage_cursor = null;
        return if (try outcome == .stale) .stale else .progress;
    }

    /// Verifies accounts from `gap_cursor` on and repairs the first gap.
    fn fillGaps(self: *Syncer, pivot: snap_fetch.Pivot) !Step {
        const accounts = self.store.accounts.slice();
        while (self.gap_cursor < accounts.len) {
            const leaf = accounts[self.gap_cursor];
            const account = snap_account.decodeFull(leaf.value) catch return error.CorruptAccount;
            const have_root = try self.store.storageRoot(self.allocator, leaf.key);
            if (!std.mem.eql(u8, &have_root, &account.storage_root)) return self.fixStorage(pivot, leaf.key, account);
            const has_code = std.mem.eql(u8, &account.code_hash, &snap_account.empty_code_hash) or
                self.store.codes.contains(account.code_hash);
            if (!has_code) return self.fetchCodes(self.gap_cursor);
            self.gap_cursor += 1;
        }
        snap_tasks.dropOrphanStorage(self.allocator, &self.store);
        std.debug.assert(try self.store.firstGap(self.allocator) == .none);
        return .done;
    }

    fn fixStorage(self: *Syncer, pivot: snap_fetch.Pivot, account_hash: [32]u8, account: snap_account.Account) !Step {
        if (std.mem.eql(u8, &account.storage_root, &snap_trie.empty_root)) {
            self.store.dropStorage(self.allocator, account_hash);
            return .progress;
        }
        const continuing = self.storage_cursor != null and
            std.mem.eql(u8, &self.storage_cursor.?.account, &account_hash);
        const local_slots = if (self.store.storage.getPtr(account_hash)) |leaves| leaves.slice().len else 0;
        if (local_slots == 0 or continuing) return self.downloadStorage(pivot, account_hash, continuing);

        // Stale slots from an older pivot: repair them in place.
        var healer = snap_heal.Healer{
            .allocator = self.allocator,
            .fetcher = self.fetcher,
            .state_root = pivot.state_root,
            .target = .{
                .leaves = try self.store.storageOf(self.allocator, account_hash),
                .root = account.storage_root,
                .account = account_hash,
            },
            .stats = &self.stats.heal,
        };
        const before = self.stats.heal.requests;
        const outcome = healer.run();
        self.stats.requests += self.stats.heal.requests - before;
        return if (try outcome == .stale) .stale else .progress;
    }

    fn downloadStorage(self: *Syncer, pivot: snap_fetch.Pivot, account_hash: [32]u8, continuing: bool) !Step {
        var batch = std.ArrayListUnmanaged([32]u8).empty;
        defer batch.deinit(self.allocator);
        try batch.append(self.allocator, account_hash);
        const origin: ?[32]u8 = if (continuing) self.storage_cursor.?.next else null;
        if (!continuing) {
            try snap_tasks.collectEmptyStorage(
                self.allocator,
                &self.store,
                self.gap_cursor + 1,
                self.options.storage_batch,
                &batch,
            );
        }
        try self.spend();
        self.stats.storage_ranges += 1;
        var reply = (try self.fetcher.storageRanges(
            self.fetcher.ctx,
            self.allocator,
            pivot.state_root,
            batch.items,
            origin,
            self.options.response_bytes,
        )) orelse return error.NoSnapPeer;
        defer reply.deinit(self.allocator);
        if (reply.slots.len == 0) return .stale;
        if (reply.slots.len > batch.items.len) return error.BadStorageRange;
        self.storage_cursor = try snap_tasks.storeStorageReply(
            self.allocator,
            &self.store,
            batch.items,
            origin,
            reply.slots,
            reply.proof,
        );
        return .progress;
    }

    fn fetchCodes(self: *Syncer, from: usize) !Step {
        var wanted = std.ArrayListUnmanaged([32]u8).empty;
        defer wanted.deinit(self.allocator);
        try snap_tasks.collectMissingCodes(self.allocator, &self.store, from, self.options.code_batch, &wanted);
        std.debug.assert(wanted.items.len > 0);
        try self.spend();
        self.stats.code_requests += 1;
        var reply = (try self.fetcher.byteCodes(
            self.fetcher.ctx,
            self.allocator,
            wanted.items,
            self.options.response_bytes,
        )) orelse return error.NoSnapPeer;
        defer reply.deinit(self.allocator);
        var stored: usize = 0;
        for (reply.items) |code| {
            const hash = snap_trie.hashOf(code);
            const requested = for (wanted.items) |want| {
                if (std.mem.eql(u8, &want, &hash)) break true;
            } else false;
            if (!requested) return error.BadByteCodes;
            _ = try self.store.putCode(self.allocator, code);
            stored += 1;
        }
        if (stored == 0) return error.CodeUnavailable;
        return .progress;
    }
};

test {
    _ = @import("snap_sync_test.zig");
}
