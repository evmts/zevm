//! Durable dev state overrides for the `flat_lsm` engine.
//!
//! No transaction carries an override such as `anvil_setBalance`. The reverse
//! history of a block therefore restores the state its parent committed to,
//! not the overridden state the block ran on. Two kinds of record in the
//! `meta` column close that gap:
//!
//! - `dev_overlay_head` holds the head hash and the overrides made since that
//!   block. Opening the datadir puts them back.
//! - `dev_overlay/<number><hash>` holds the overrides that preceded one block.
//!   A trace of that block applies them to the parent state from history.
//!
//! A record contains only what the overrides changed, never the whole state.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");
const enabled = @import("runtime_full.zig").enabled;

const Address = primitives.Address;
const head_key = "dev_overlay_head";
const block_prefix = "dev_overlay/";
const BlockKey = [block_prefix.len + 8 + 32]u8;

fn blockKey(number: u64, hash: [32]u8) BlockKey {
    var key: BlockKey = undefined;
    key[0..block_prefix.len].* = block_prefix.*;
    std.mem.writeInt(u64, key[block_prefix.len..][0..8], number, .big);
    key[block_prefix.len + 8 ..].* = hash;
    return key;
}

/// Saves the overrides waiting at the head.
pub fn saveHead(rt: *runtime_mod.NodeRuntime) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    var record = std.ArrayList(u8).empty;
    defer record.deinit(rt.allocator);
    try record.appendSlice(rt.allocator, &host.node.head_hash);
    try encode(rt.allocator, &record, &rt.state);
    try host.node.flat.kv.write(&.{.{ .column = .meta, .key = head_key, .value = record.items }}, true);
    rt.flat_override_record = true;
}

/// Call when a forkchoice change or rewind resets the overlay. The overrides are
/// gone from memory, so a later return to the same head must not revive them.
/// That includes a record whose overrides a block already consumed.
pub fn discardHead(rt: *runtime_mod.NodeRuntime) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    rt.historical_prestate_dirty = false;
    rt.flat_overrides_unsaved = false;
    if (!rt.flat_override_record) return;
    // The head has already moved, so this cannot fail the caller. The flag stays
    // set after a failure, and the next head change tries again.
    host.node.flat.kv.write(&.{.{ .column = .meta, .key = head_key, .value = null }}, true) catch |err| {
        log.err(.startup, "dev_overlay_discard_failed error={s}", .{@errorName(err)});
        return;
    };
    rt.flat_override_record = false;
}

/// Puts the saved overrides back. A record for any other head is stale: the
/// block that consumed it has its own record.
pub fn restoreHead(rt: *runtime_mod.NodeRuntime) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    var record = std.ArrayList(u8).empty;
    defer record.deinit(rt.allocator);
    if (!try host.node.flat.kv.get(.meta, head_key, &record, rt.allocator)) return;
    rt.flat_override_record = true;
    if (record.items.len < 32) return error.CorruptDataDir;
    if (!std.mem.eql(u8, record.items[0..32], &host.node.head_hash)) return;
    try apply(record.items[32..], &rt.state);
    rt.historical_prestate_dirty = true;
}

/// Saves the overrides that `block` runs on. Call before committing the block,
/// so a crash between the two leaves the head record in charge.
pub fn saveBlock(rt: *runtime_mod.NodeRuntime, number: u64, hash: [32]u8, overlay: *state_manager.StateManager) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    var record = std.ArrayList(u8).empty;
    defer record.deinit(rt.allocator);
    try encode(rt.allocator, &record, overlay);
    const kv = host.node.flat.kv;
    // A trace needs history at the parent, so older records have no reader.
    const floor = host.node.flat.history_floor;
    const oldest = blockKey(0, @splat(0));
    const kept = blockKey(floor, @splat(0));
    if (floor > 0) try kv.deleteRange(.meta, &oldest, &kept);
    const key = blockKey(number, hash);
    try kv.write(&.{.{ .column = .meta, .key = &key, .value = record.items }}, true);
}

/// Applies the overrides that preceded the block, if any, to its parent state.
pub fn applyBlock(rt: *runtime_mod.NodeRuntime, number: u64, hash: [32]u8, parent: *state_manager.StateManager) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    var record = std.ArrayList(u8).empty;
    defer record.deinit(rt.allocator);
    const key = blockKey(number, hash);
    if (!try host.node.flat.kv.get(.meta, &key, &record, rt.allocator)) return;
    try apply(record.items, parent);
}

// A record is a list of tagged entries in the order `apply` replays them.
const Tag = enum(u8) { deleted, cleared, account, code, slot };

/// Appends the overrides in `state` to `out`.
fn encode(allocator: std.mem.Allocator, out: *std.ArrayList(u8), state: *state_manager.StateManager) !void {
    var buffer = std.Io.Writer.Allocating.fromArrayList(allocator, out);
    defer out.* = buffer.toArrayList();
    // Growing the buffer is the only write that can fail.
    writeOverrides(&buffer.writer, state) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
}

fn writeOverrides(writer: *std.Io.Writer, state: *state_manager.StateManager) !void {
    var deleted = state.deletedAccounts();
    while (deleted.next()) |address| try writeEntry(writer, .deleted, address.*);
    var cleared = state.clearedStorageAccounts();
    while (cleared.next()) |address| try writeEntry(writer, .cleared, address.*);
    var accounts = state.dirtyAccounts();
    while (accounts.next()) |entry| {
        try writeEntry(writer, .account, entry.key_ptr.*);
        try writer.writeInt(u64, entry.value_ptr.nonce, .big);
        try writer.writeInt(u256, entry.value_ptr.balance, .big);
        try writer.writeAll(&entry.value_ptr.code_hash);
        try writer.writeAll(&entry.value_ptr.storage_root);
    }
    var code = state.dirtyCode();
    while (code.next()) |entry| {
        try writeEntry(writer, .code, entry.key_ptr.*);
        try writer.writeInt(u32, std.math.cast(u32, entry.value_ptr.len) orelse return error.CodeTooLarge, .big);
        try writer.writeAll(entry.value_ptr.*);
    }
    var slots = state.dirtyStorage();
    while (slots.next()) |entry| {
        try writeEntry(writer, .slot, entry.address);
        try writer.writeInt(u256, entry.slot, .big);
        try writer.writeInt(u256, entry.value, .big);
    }
}

fn writeEntry(writer: *std.Io.Writer, tag: Tag, address: Address) !void {
    try writer.writeByte(@backingInt(tag));
    try writer.writeAll(&address.bytes);
}

fn apply(record: []const u8, state: *state_manager.StateManager) !void {
    var rest = record;
    while (rest.len > 0) {
        const tag = std.enums.fromInt(Tag, (try take(&rest, 1))[0]) orelse return error.CorruptDataDir;
        const address = Address{ .bytes = (try take(&rest, 20))[0..20].* };
        switch (tag) {
            .deleted => try state.deleteAccount(address),
            .cleared => try state.markStorageCleared(address),
            .account => {
                const body = try take(&rest, 8 + 32 + 32 + 32);
                try state.journaled_state.putAccount(address, .{
                    .nonce = std.mem.readInt(u64, body[0..8], .big),
                    .balance = std.mem.readInt(u256, body[8..40], .big),
                    .code_hash = body[40..72].*,
                    .storage_root = body[72..104].*,
                });
            },
            .code => {
                const len = std.mem.readInt(u32, (try take(&rest, 4))[0..4], .big);
                try state.setCode(address, try take(&rest, len));
            },
            .slot => {
                const body = try take(&rest, 64);
                try state.setStorage(address, std.mem.readInt(u256, body[0..32], .big), std.mem.readInt(u256, body[32..64], .big));
            },
        }
    }
}

fn take(rest: *[]const u8, len: usize) ![]const u8 {
    if (rest.len < len) return error.CorruptDataDir;
    defer rest.* = rest.*[len..];
    return rest.*[0..len];
}
