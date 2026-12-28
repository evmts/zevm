//! Geth `prestateTracer` for debug_traceCall and debug_traceTransaction.
//!
//! The inspector only collects which accounts and slots the transaction
//! touched, using go-ethereum's lookup rules (eth/tracers/native/prestate.go):
//! the sender, recipient, and coinbase; SLOAD/SSTORE slots of the executing
//! account; BALANCE, EXTCODESIZE, EXTCODECOPY, EXTCODEHASH, and SELFDESTRUCT
//! targets; CALL, CALLCODE, DELEGATECALL, and STATICCALL targets; and CREATE
//! and CREATE2 addresses. Lookups in reverted frames still count.
//!
//! Values are read from the state, not from inspector events, because the
//! transaction processor buys gas, bumps the nonce, and pays the coinbase
//! outside the EVM. The caller checkpoints the state before execution;
//! `writeAfterExecution` reads the post-state, reverts that checkpoint, and
//! reads the pre-state.
//!
//! Deviations from geth:
//! - Geth reads an account when the opcode runs. This reads every account
//!   from the pre-transaction state, which differs only when an earlier step
//!   of the same transaction changed an account it had not yet looked up.
//! - CREATE and CREATE2 addresses come from the entered creation frame, so a
//!   creation that fails before entering (depth, balance, nonce) adds none.
//! - An account counts as deleted when it ran SELFDESTRUCT and is empty after
//!   the transaction. Geth records deletions at the opcode and applies the
//!   EIP-6780 same-transaction creation rule.
//! - EIP-7702 authorities are not looked up.
const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const state_manager = @import("state-manager");

pub const Options = struct {
    diff_mode: bool = false,
    disable_code: bool = false,
};

pub fn parseConfig(value: std.json.Value) !Options {
    if (value == .null) return .{};
    if (value != .object) return error.InvalidParams;
    var options: Options = .{};
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        if (field.value_ptr.* != .bool) return error.InvalidParams;
        if (std.mem.eql(u8, field.key_ptr.*, "diffMode")) {
            options.diff_mode = field.value_ptr.bool;
        } else if (std.mem.eql(u8, field.key_ptr.*, "disableCode")) {
            options.disable_code = field.value_ptr.bool;
        } else return error.InvalidParams;
    }
    return options;
}

const Touched = struct {
    slots: std.AutoArrayHashMapUnmanaged(u256, void) = .{},
    selfdestructed: bool = false,
};

pub const Collector = struct {
    allocator: std.mem.Allocator,
    accounts: std.AutoArrayHashMapUnmanaged(primitives.Address, Touched) = .{},
    err: ?anyerror = null,

    const opcodes = [_]u8{ 0x31, 0x3b, 0x3c, 0x3f, 0x54, 0x55, 0xf1, 0xf2, 0xf4, 0xfa, 0xff };

    pub fn init(allocator: std.mem.Allocator) Collector {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Collector) void {
        for (self.accounts.values()) |*touched| touched.slots.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
    }

    pub fn inspector(self: *Collector) guillotine_mini.Inspector {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .opcode_mask = guillotine_mini.OpcodeMask.fromOpcodes(&opcodes),
        };
    }

    /// Add the accounts geth looks up when the transaction starts.
    pub fn touchTransaction(
        self: *Collector,
        from: primitives.Address,
        to: ?primitives.Address,
        coinbase: primitives.Address,
    ) !void {
        if (self.err) |err| return err;
        _ = try self.touch(from);
        if (to) |address| _ = try self.touch(address);
        _ = try self.touch(coinbase);
    }

    fn touch(self: *Collector, address: primitives.Address) !*Touched {
        const entry = try self.accounts.getOrPut(self.allocator, address);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    const vtable: guillotine_mini.Inspector.VTable = .{
        .onOpcode = onOpcode,
        .onEnter = onEnter,
    };

    fn onOpcode(ptr: *anyopaque, event: guillotine_mini.inspector.OpcodeEvent) void {
        const self: *Collector = @ptrCast(@alignCast(ptr));
        if (self.err != null) return;
        self.opcode(event) catch |err| {
            self.err = err;
        };
    }

    fn onEnter(ptr: *anyopaque, event: guillotine_mini.inspector.FrameEnterEvent) void {
        const self: *Collector = @ptrCast(@alignCast(ptr));
        if (self.err != null) return;
        if (event.call_type != .create and event.call_type != .create2) return;
        _ = self.touch(event.to) catch |err| {
            self.err = err;
            return;
        };
    }

    fn opcode(self: *Collector, event: guillotine_mini.inspector.OpcodeEvent) !void {
        const stack = event.stack;
        if (stack.len == 0) return;
        const top = stack[stack.len - 1];
        switch (event.op) {
            0x54, 0x55 => {
                const touched = try self.touch(event.address);
                try touched.slots.put(self.allocator, top, {});
            },
            0x31, 0x3b, 0x3c, 0x3f => _ = try self.touch(primitives.Address.fromU256(top)),
            0xff => {
                _ = try self.touch(primitives.Address.fromU256(top));
                (try self.touch(event.address)).selfdestructed = true;
            },
            0xf1, 0xf2, 0xf4, 0xfa => if (stack.len >= 5) {
                _ = try self.touch(primitives.Address.fromU256(stack[stack.len - 2]));
            },
            else => {},
        }
    }
};

const AccountValues = struct {
    balance: u256,
    nonce: u64,
    code: []u8,
    /// Aligned with the collector's slot order for the account.
    slots: []u256,

    fn isEmpty(self: AccountValues) bool {
        return self.balance == 0 and self.nonce == 0 and self.code.len == 0;
    }
};

/// Collected account values read from one state, aligned with the collector.
pub const Snapshot = struct {
    accounts: []AccountValues,

    pub fn read(allocator: std.mem.Allocator, collector: *const Collector, sm: *state_manager.StateManager) !Snapshot {
        const accounts = try allocator.alloc(AccountValues, collector.accounts.count());
        var filled: usize = 0;
        errdefer {
            for (accounts[0..filled]) |values| freeValues(allocator, values);
            allocator.free(accounts);
        }
        for (collector.accounts.keys(), collector.accounts.values(), accounts) |address, touched, *values| {
            values.* = try readAccount(allocator, sm, address, touched.slots.keys());
            filled += 1;
        }
        return .{ .accounts = accounts };
    }

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        for (self.accounts) |values| freeValues(allocator, values);
        allocator.free(self.accounts);
    }
};

fn readAccount(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    address: primitives.Address,
    slot_keys: []const u256,
) !AccountValues {
    const account = try sm.getAccountReadOnly(address);
    const code = try allocator.dupe(u8, try sm.getCodeReadOnly(address));
    errdefer allocator.free(code);
    const slots = try allocator.alloc(u256, slot_keys.len);
    errdefer allocator.free(slots);
    for (slot_keys, slots) |key, *value| value.* = try sm.getStorageReadOnly(address, key);
    return .{ .balance = account.balance, .nonce = account.nonce, .code = code, .slots = slots };
}

fn freeValues(allocator: std.mem.Allocator, values: AccountValues) void {
    allocator.free(values.code);
    allocator.free(values.slots);
}

/// Write the trace for a transaction that just executed on `sm`. `sm` must
/// hold a checkpoint opened before execution; this reverts it.
pub fn writeAfterExecution(
    allocator: std.mem.Allocator,
    collector: *const Collector,
    sm: *state_manager.StateManager,
    options: Options,
    writer: *std.Io.Writer,
) !void {
    var reverted = false;
    errdefer if (!reverted) sm.revert();
    if (collector.err) |err| return err;
    var post = try Snapshot.read(allocator, collector, sm);
    defer post.deinit(allocator);
    sm.revert();
    reverted = true;
    try writeAfterRevert(allocator, collector, sm, post, options, writer);
}

/// The caller already captured the transaction's post-state and reverted its
/// checkpoint. This lets block simulation finish its commitments before rewind.
pub fn writeAfterRevert(
    allocator: std.mem.Allocator,
    collector: *const Collector,
    sm: *state_manager.StateManager,
    post: Snapshot,
    options: Options,
    writer: *std.Io.Writer,
) !void {
    var pre = try Snapshot.read(allocator, collector, sm);
    defer pre.deinit(allocator);
    const view = View{ .allocator = allocator, .collector = collector, .pre = pre.accounts, .post = post.accounts };
    try view.write(options, writer);
}

const Section = enum { prestate, diff_pre, diff_post };

const View = struct {
    allocator: std.mem.Allocator,
    collector: *const Collector,
    pre: []const AccountValues,
    post: []const AccountValues,

    fn write(self: View, options: Options, writer: *std.Io.Writer) !void {
        const order = try self.allocator.alloc(usize, self.pre.len);
        defer self.allocator.free(order);
        for (order, 0..) |*index, i| index.* = i;
        std.mem.sortUnstable(usize, order, self.collector.accounts.keys(), addressLess);
        var json: std.json.Stringify = .{ .writer = writer };
        if (!options.diff_mode) return self.writeSection(&json, order, .prestate, options);
        try json.beginObject();
        try json.objectField("post");
        try self.writeSection(&json, order, .diff_post, options);
        try json.objectField("pre");
        try self.writeSection(&json, order, .diff_pre, options);
        try json.endObject();
    }

    fn writeSection(
        self: View,
        json: *std.json.Stringify,
        order: []const usize,
        section: Section,
        options: Options,
    ) !void {
        try json.beginObject();
        for (order) |index| {
            const fields = self.sectionFields(index, section) orelse continue;
            var key: [42]u8 = undefined;
            try json.objectField(hexText(&key, &self.collector.accounts.keys()[index].bytes));
            try self.writeAccount(json, index, section, fields, options);
        }
        try json.endObject();
    }

    const Fields = struct { balance: bool, nonce: bool, code: bool, storage: bool };

    /// Fields `section` emits for account `index`; null omits the account.
    fn sectionFields(self: View, index: usize, section: Section) ?Fields {
        const touched = self.collector.accounts.values()[index];
        const pre = self.pre[index];
        const post = self.post[index];
        if (section != .diff_post and pre.isEmpty()) return null;
        const full: Fields = .{ .balance = true, .nonce = true, .code = true, .storage = true };
        if (section == .prestate) return full;
        const deleted = touched.selfdestructed and post.isEmpty();
        if (deleted) return if (section == .diff_pre) full else null;
        const changed: Fields = .{
            .balance = pre.balance != post.balance,
            .nonce = pre.nonce != post.nonce,
            .code = !std.mem.eql(u8, pre.code, post.code),
            .storage = !std.mem.eql(u256, pre.slots, post.slots),
        };
        if (!(changed.balance or changed.nonce or changed.code or changed.storage)) return null;
        // Geth keeps the whole account in `pre` and only the changes in `post`.
        return if (section == .diff_pre) full else changed;
    }

    fn writeAccount(
        self: View,
        json: *std.json.Stringify,
        index: usize,
        section: Section,
        fields: Fields,
        options: Options,
    ) !void {
        const values = if (section == .diff_post) self.post[index] else self.pre[index];
        try json.beginObject();
        // Geth omits a nil balance and an empty code, nonce, or storage.
        if (fields.balance) {
            try json.objectField("balance");
            try writeRaw(json, "\"0x{x}\"", .{values.balance});
        }
        if (fields.code and (values.code.len != 0 or section == .diff_post)) {
            // Geth v1.17.10 emits codeHash for nonempty prestate code and
            // changed post-state code. disableCode only suppresses bytecode.
            const code_hash = primitives.Hash.keccak256(values.code);
            try json.objectField("codeHash");
            try writeRaw(json, "\"0x{x}\"", .{&code_hash});
            if (!options.disable_code) {
                try json.objectField("code");
                try writeRaw(json, "\"0x{x}\"", .{values.code});
            }
        }
        if (fields.nonce and values.nonce != 0) {
            try json.objectField("nonce");
            try json.write(values.nonce);
        }
        if (fields.storage) try self.writeStorage(json, index, section);
        try json.endObject();
    }

    fn writeStorage(self: View, json: *std.json.Stringify, index: usize, section: Section) !void {
        const touched = self.collector.accounts.values()[index];
        const keys = touched.slots.keys();
        const pre = self.pre[index].slots;
        const post = self.post[index].slots;
        const deleted = touched.selfdestructed and self.post[index].isEmpty();
        const order = try self.allocator.alloc(usize, keys.len);
        defer self.allocator.free(order);
        for (order, 0..) |*slot, i| slot.* = i;
        std.mem.sortUnstable(usize, order, keys, slotLess);
        var opened = false;
        for (order) |slot| {
            const include = switch (section) {
                .prestate => true,
                // Geth drops zero and unchanged slots from `pre` and zeroed
                // slots from `post`, except for a deleted account.
                .diff_pre => deleted or (pre[slot] != 0 and pre[slot] != post[slot]),
                .diff_post => post[slot] != 0 and pre[slot] != post[slot],
            };
            if (!include) continue;
            if (!opened) {
                try json.objectField("storage");
                try json.beginObject();
                opened = true;
            }
            try writeSlot(json, keys[slot], if (section == .diff_post) post[slot] else pre[slot]);
        }
        if (opened) try json.endObject();
    }
};

fn slotLess(keys: []const u256, left: usize, right: usize) bool {
    return keys[left] < keys[right];
}

fn writeSlot(json: *std.json.Stringify, key: u256, value: u256) !void {
    var key_bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &key_bytes, key, .big);
    var key_text: [66]u8 = undefined;
    try json.objectField(hexText(&key_text, &key_bytes));
    var value_bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &value_bytes, value, .big);
    var value_text: [66]u8 = undefined;
    try json.write(hexText(&value_text, &value_bytes));
}

fn writeRaw(json: *std.json.Stringify, comptime fmt: []const u8, args: anytype) !void {
    try json.beginWriteRaw();
    try json.writer.print(fmt, args);
    json.endWriteRaw();
}

fn hexText(out: []u8, bytes: []const u8) []const u8 {
    std.debug.assert(out.len == 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[2 + i * 2] = digits[byte >> 4];
        out[3 + i * 2] = digits[byte & 0x0f];
    }
    return out;
}

fn addressLess(addresses: []const primitives.Address, left: usize, right: usize) bool {
    return std.mem.order(u8, &addresses[left].bytes, &addresses[right].bytes) == .lt;
}

test {
    _ = @import("prestate_trace_test.zig");
}
