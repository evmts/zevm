const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const console_log = @import("console_log.zig");
const telemetry = @import("telemetry.zig");
const state_store = @import("database/state_store.zig");
const zevm_build_options = @import("zevm_build_options");

pub const HostAdapter = struct {
    state: *state_manager.StateManager,
    host_error: ?HostError = null,
    /// True when executing a fork before Spurious Dragon (EIP-161), where an
    /// account with no nonce, balance or code can still be in the state. The
    /// transaction processor and RPC simulation set it from the fork.
    empty_accounts_exist: bool = false,
    balance_change_allocator: ?std.mem.Allocator = null,
    balance_changes: ?*std.ArrayList(BalanceChange) = null,
    /// Node console-log buffer. When set, EVM calls to the Hardhat console
    /// address record their calldata here. Not owned by the adapter.
    console_logs: ?*console_log.ConsoleLogBuffer = null,

    pub const BalanceChange = struct {
        address: primitives.Address,
        before: u256,
        after: u256,
    };

    pub const LoadedAccount = struct {
        balance: u256,
        nonce: u64,
        code: []const u8,
        code_hash: [32]u8,
    };

    pub const HostError = enum {
        state_read_failed,
        state_write_failed,
        missing_key,
        out_of_memory,
        rpc_pending,
        invalid_response,
        invalid_request,
    };

    pub const Error = error{
        StateReadFailed,
        StateWriteFailed,
        MissingKey,
        OutOfMemory,
        RpcPending,
        InvalidResponse,
        InvalidRequest,
    };

    const vtable = guillotine_mini.HostInterface.VTable{
        .getBalance = getBalanceVTable,
        .setBalance = setBalanceVTable,
        .getCode = getCodeVTable,
        .setCode = setCodeVTable,
        .getStorage = getStorageVTable,
        .setStorage = setStorageVTable,
        .getNonce = getNonceVTable,
        .setNonce = setNonceVTable,
        .accountExists = accountExistsVTable,
        .accountHasStorage = accountHasStorageVTable,
        .deleteAccount = deleteAccountVTable,
    };

    pub fn hostInterface(self: *HostAdapter) guillotine_mini.HostInterface {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn fromHostInterface(host_iface: guillotine_mini.HostInterface) ?*HostAdapter {
        if (host_iface.vtable != &vtable) return null;
        return @ptrCast(@alignCast(host_iface.ptr));
    }

    pub fn getHostError(self: *const HostAdapter) ?HostError {
        return self.host_error;
    }

    pub fn clearHostError(self: *HostAdapter) void {
        self.host_error = null;
    }

    pub fn takeHostError(self: *HostAdapter) ?HostError {
        const host_error = self.host_error;
        self.host_error = null;
        return host_error;
    }

    pub fn getBalance(self: *HostAdapter, address: primitives.Address) Error!u256 {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        const val = self.state.getBalance(address) catch |err| return hostErrorToError(mapStateReadError(err));
        if (prof) |p| {
            p.host_account_reads += 1;
            p.host_state_ns +|= telemetry.elapsedNs(t0);
        }
        return val;
    }

    pub fn setBalance(self: *HostAdapter, address: primitives.Address, balance: u256) Error!void {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        const before = if (self.balance_changes != null)
            self.state.getBalance(address) catch |err| return hostErrorToError(mapStateReadError(err))
        else
            0;
        self.state.setBalance(address, balance) catch |err| return hostErrorToError(mapStateWriteError(err));
        self.recordBalanceChange(address, before, balance);
        if (prof) |p| p.host_state_ns +|= telemetry.elapsedNs(t0);
    }

    pub fn getCode(self: *HostAdapter, address: primitives.Address) Error![]const u8 {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        const code = self.state.getCode(address) catch |err| return hostErrorToError(mapStateReadError(err));
        if (prof) |p| {
            p.host_code_reads += 1;
            p.host_state_ns +|= telemetry.elapsedNs(t0);
        }
        return code;
    }

    pub fn setCode(self: *HostAdapter, address: primitives.Address, code: []const u8) Error!void {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        self.state.setCode(address, code) catch |err| return hostErrorToError(mapStateWriteError(err));
        if (prof) |p| p.host_state_ns +|= telemetry.elapsedNs(t0);
    }

    pub fn getStorage(self: *HostAdapter, address: primitives.Address, slot: u256) Error!u256 {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        const val = self.state.getStorage(address, slot) catch |err| return hostErrorToError(mapStateReadError(err));
        if (prof) |p| {
            p.host_sload_count += 1;
            p.host_state_ns +|= telemetry.elapsedNs(t0);
        }
        return val;
    }

    pub fn setStorage(self: *HostAdapter, address: primitives.Address, slot: u256, value: u256) Error!void {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        self.state.setStorage(address, slot, value) catch |err| return hostErrorToError(mapStateWriteError(err));
        if (prof) |p| {
            p.host_sstore_count += 1;
            p.host_state_ns +|= telemetry.elapsedNs(t0);
        }
    }

    pub fn getNonce(self: *HostAdapter, address: primitives.Address) Error!u64 {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        const val = self.state.getNonce(address) catch |err| return hostErrorToError(mapStateReadError(err));
        if (prof) |p| {
            p.host_account_reads += 1;
            p.host_state_ns +|= telemetry.elapsedNs(t0);
        }
        return val;
    }

    pub fn setNonce(self: *HostAdapter, address: primitives.Address, nonce: u64) Error!void {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        self.state.setNonce(address, nonce) catch |err| return hostErrorToError(mapStateWriteError(err));
        if (prof) |p| p.host_state_ns +|= telemetry.elapsedNs(t0);
    }

    /// Removes an account (SELFDESTRUCT and EIP-161 empty-account cleanup).
    ///
    /// Every write goes through the checkpointed caches, so an enclosing
    /// `revert` restores the account in full.
    ///
    /// Local state: the cache entries are dropped, so the account also leaves
    /// the state trie on the next sync. Cache checkpoints are full snapshots,
    /// which makes the removal revertible.
    ///
    /// Forked state: dropping the entries would make the next read fetch the
    /// remote account again and resurrect it. The account is overwritten with
    /// an empty tombstone instead: balance, nonce and code go through the
    /// `StateManager` setters and `markStorageCleared` zeroes cached slots
    /// while suppressing fork fallback for unseen remote storage slots.
    pub fn deleteAccount(self: *HostAdapter, address: primitives.Address) Error!void {
        const before = if (self.balance_changes != null)
            self.state.getBalance(address) catch |err| return hostErrorToError(mapStateReadError(err))
        else
            0;
        var store = state_store.VoltaireStateStore.init(self.state);
        store.deleteAccount(address) catch |err| return hostErrorToError(mapStateWriteError(err));
        self.recordBalanceChange(address, before, 0);
    }

    /// EIP-161 existence: an account exists when it is non-empty, that is
    /// `nonce > 0`, `balance > 0`, or it has code. Bare cache presence is not
    /// existence: reads of a forked account and zero-value writes both create
    /// cache entries for accounts that are not in the state.
    ///
    /// With `empty_accounts_exist`, an empty account in the state also exists.
    /// Without a fork backend the caches are the state, so an entry in any of
    /// them counts. A fork backend cannot tell an empty account from an absent
    /// one, so there the EIP-161 rule still decides.
    pub fn accountExists(self: *HostAdapter, address: primitives.Address) Error!bool {
        if (!zevm_build_options.light_only_wasm and self.state.hasBackend()) {
            const presence = self.state.accountPresence(address) catch |err|
                return hostErrorToError(mapStateReadError(err));
            return presence == .non_empty or (presence == .empty and self.empty_accounts_exist);
        }
        const journal = &self.state.journaled_state;
        if (self.empty_accounts_exist and journal.fork_backend == null) {
            return journal.account_cache.has(address) or
                journal.contract_cache.cache.contains(address) or
                journal.storage_cache.cache.contains(address);
        }
        const account = journal.getAccount(address) catch |err| return hostErrorToError(mapStateReadError(err));
        if (account.nonce != 0 or account.balance != 0) return true;

        // Locally written code is authoritative; `AccountState.code_hash` is
        // only populated for accounts fetched from a fork.
        if (journal.contract_cache.get(address)) |code| return code.len != 0;
        if (journal.fork_backend == null) return false;
        return !std.mem.eql(u8, &account.code_hash, &primitives.State.EMPTY_CODE_HASH) and
            !std.mem.eql(u8, &account.code_hash, &primitives.Hash.ZERO);
    }

    /// EIP-7610: returns true if `address` has any non-zero storage slot
    /// locally, or (when backed by a fork or persistent backend and not
    /// locally cleared) a non-empty storage trie root.
    pub fn accountHasStorage(self: *HostAdapter, address: primitives.Address) bool {
        if (!zevm_build_options.light_only_wasm and self.state.hasBackend()) {
            return self.state.hasStorage(address) catch |err| {
                self.recordError(mapStateReadError(err));
                return false;
            };
        }
        const journal = &self.state.journaled_state;
        if (journal.storage_cache.cache.getPtr(address)) |slots| {
            var it = slots.valueIterator();
            while (it.next()) |value| {
                if (value.* != 0) return true;
            }
        }
        if (self.state.isStorageCleared(address)) return false;
        if (journal.fork_backend != null) {
            const account = self.state.getAccountReadOnly(address) catch |err| {
                self.recordError(mapStateReadError(err));
                return false;
            };
            return !std.mem.eql(u8, &account.storage_root, &primitives.State.EMPTY_TRIE_ROOT) and
                !std.mem.eql(u8, &account.storage_root, &primitives.Hash.ZERO);
        }
        return false;
    }

    pub fn accountIsEmpty(self: *HostAdapter, address: primitives.Address) Error!bool {
        if (!zevm_build_options.light_only_wasm and self.state.hasBackend()) {
            const presence = self.state.accountPresence(address) catch |err|
                return hostErrorToError(mapStateReadError(err));
            return presence != .non_empty;
        }
        const account = self.state.journaled_state.getAccount(address) catch |err|
            return hostErrorToError(mapStateReadError(err));
        if (account.balance != 0 or account.nonce != 0) return false;
        const code = self.state.getCode(address) catch |err| return hostErrorToError(mapStateReadError(err));
        return code.len == 0;
    }

    /// Fetch existence, balance, nonce, bytecode, and cached `code_hash` in a single
    /// `JournaledState` pass instead of four separate `HostInterface` vtable lookups
    /// and a redundant full-bytecode Keccak-256 hash on every transaction.
    pub fn loadAccount(self: *HostAdapter, address: primitives.Address) Error!?LoadedAccount {
        const prof = telemetry.currentBlockProfile();
        const t0 = if (prof != null) telemetry.nowNs() else 0;
        defer if (prof) |p| {
            p.host_account_reads += 1;
            p.host_state_ns +|= telemetry.elapsedNs(t0);
        };

        const journal = &self.state.journaled_state;
        const overlay_code = journal.contract_cache.get(address);
        const account = journal.getAccount(address) catch |err|
            return hostErrorToError(mapStateReadError(err));

        if (overlay_code) |code| {
            if (account.balance == 0 and account.nonce == 0 and code.len == 0) return null;
            if (prof) |p| p.host_code_reads += 1;
            const hash = if (code.len > 0)
                (journal.contract_cache.getCodeHash(address) orelse primitives.Hash.ZERO)
            else
                primitives.Hash.ZERO;
            return .{ .balance = account.balance, .nonce = account.nonce, .code = code, .code_hash = hash };
        }

        const has_hash = !std.mem.eql(u8, &account.code_hash, &primitives.Hash.ZERO) and
            !std.mem.eql(u8, &account.code_hash, &primitives.State.EMPTY_CODE_HASH);
        if (account.balance == 0 and account.nonce == 0 and !has_hash) return null;

        const has_backend = !zevm_build_options.light_only_wasm and self.state.hasBackend();
        const has_backing = has_backend or journal.fork_backend != null;
        const may_have_code = has_hash or (has_backing and journal.account_cache.get(address) != null);
        var code: []const u8 = &.{};
        var code_hash: [32]u8 = primitives.Hash.ZERO;
        if (may_have_code and has_backing) {
            if (prof) |p| p.host_code_reads += 1;
            code = journal.getCode(address) catch |err| return hostErrorToError(mapStateReadError(err));
            if (code.len > 0) {
                code_hash = self.resolveCachedCodeHash(address, account.code_hash, has_hash);
            }
        }
        return .{ .balance = account.balance, .nonce = account.nonce, .code = code, .code_hash = code_hash };
    }

    fn resolveCachedCodeHash(
        self: *HostAdapter,
        address: primitives.Address,
        account_hash: [32]u8,
        has_hash: bool,
    ) [32]u8 {
        if (has_hash) return account_hash;
        if (self.state.journaled_state.contract_cache.getCodeHash(address)) |h| return h;
        if (!zevm_build_options.light_only_wasm and self.state.hasBackend()) {
            if (self.state.journaled_state.read_account_cache.get(address)) |maybe_acc| {
                if (maybe_acc) |acc| return acc.code_hash;
            }
        }
        return primitives.Hash.ZERO;
    }

    fn getBalanceVTable(ptr: *anyopaque, address: primitives.Address) u256 {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        return self.getBalance(address) catch |err| {
            self.recordError(errorToHostError(err));
            return 0;
        };
    }

    fn setBalanceVTable(ptr: *anyopaque, address: primitives.Address, balance: u256) void {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        self.setBalance(address, balance) catch |err| {
            self.recordError(errorToHostError(err));
        };
    }

    fn getCodeVTable(ptr: *anyopaque, address: primitives.Address) []const u8 {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        return self.getCode(address) catch |err| {
            self.recordError(errorToHostError(err));
            return &[_]u8{};
        };
    }

    fn setCodeVTable(ptr: *anyopaque, address: primitives.Address, code: []const u8) void {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        self.setCode(address, code) catch |err| {
            self.recordError(errorToHostError(err));
        };
    }

    fn getStorageVTable(ptr: *anyopaque, address: primitives.Address, slot: u256) u256 {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        return self.getStorage(address, slot) catch |err| {
            self.recordError(errorToHostError(err));
            return 0;
        };
    }

    fn setStorageVTable(ptr: *anyopaque, address: primitives.Address, slot: u256, value: u256) void {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        self.setStorage(address, slot, value) catch |err| {
            self.recordError(errorToHostError(err));
        };
    }

    fn getNonceVTable(ptr: *anyopaque, address: primitives.Address) u64 {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        return self.getNonce(address) catch |err| {
            self.recordError(errorToHostError(err));
            return 0;
        };
    }

    fn setNonceVTable(ptr: *anyopaque, address: primitives.Address, nonce: u64) void {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        self.setNonce(address, nonce) catch |err| {
            self.recordError(errorToHostError(err));
        };
    }

    fn accountExistsVTable(ptr: *anyopaque, address: primitives.Address) bool {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        return self.accountExists(address) catch |err| {
            self.recordError(errorToHostError(err));
            return false;
        };
    }

    fn accountHasStorageVTable(ptr: *anyopaque, address: primitives.Address) bool {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        return self.accountHasStorage(address);
    }

    fn deleteAccountVTable(ptr: *anyopaque, address: primitives.Address) void {
        const self: *HostAdapter = @ptrCast(@alignCast(ptr));
        self.deleteAccount(address) catch |err| {
            self.recordError(errorToHostError(err));
        };
    }

    fn recordError(self: *HostAdapter, host_error: HostError) void {
        if (self.host_error == null) {
            self.host_error = host_error;
        }
    }

    fn recordBalanceChange(self: *HostAdapter, address: primitives.Address, before: u256, after: u256) void {
        if (before == after) return;
        const changes = self.balance_changes orelse return;
        const allocator = self.balance_change_allocator orelse {
            self.recordError(.invalid_request);
            return;
        };
        changes.append(allocator, .{
            .address = address,
            .before = before,
            .after = after,
        }) catch self.recordError(.out_of_memory);
    }

    fn mapStateReadError(err: anyerror) HostError {
        return switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.RpcPending => .rpc_pending,
            error.InvalidResponse => .invalid_response,
            error.InvalidRequest => .invalid_request,
            error.FileNotFound, error.KeyNotFound, error.MissingKey, error.NoEntry, error.NotFound => .missing_key,
            else => .state_read_failed,
        };
    }

    fn mapStateWriteError(err: anyerror) HostError {
        return switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.RpcPending => .rpc_pending,
            error.InvalidResponse => .invalid_response,
            error.InvalidRequest => .invalid_request,
            error.FileNotFound, error.KeyNotFound, error.MissingKey, error.NoEntry, error.NotFound => .missing_key,
            else => .state_write_failed,
        };
    }

    fn errorToHostError(err: Error) HostError {
        return switch (err) {
            error.StateReadFailed => .state_read_failed,
            error.StateWriteFailed => .state_write_failed,
            error.MissingKey => .missing_key,
            error.OutOfMemory => .out_of_memory,
            error.RpcPending => .rpc_pending,
            error.InvalidResponse => .invalid_response,
            error.InvalidRequest => .invalid_request,
        };
    }

    fn hostErrorToError(host_error: HostError) Error {
        return switch (host_error) {
            .state_read_failed => error.StateReadFailed,
            .state_write_failed => error.StateWriteFailed,
            .missing_key => error.MissingKey,
            .out_of_memory => error.OutOfMemory,
            .rpc_pending => error.RpcPending,
            .invalid_response => error.InvalidResponse,
            .invalid_request => error.InvalidRequest,
        };
    }
};
