//! Keeps a `flat_lsm` datadir with the chain that created it, as
//! `runtime_disk.zig` does for `legacy_disk`.
//!
//! Every datadir stores its genesis as canonical block 0, and a new datadir
//! also stores its chain id. A datadir without a stored chain id was created
//! by an earlier build. Only its genesis can be checked, and the running chain
//! id is not stored for it: that id could be the wrong one, and storing it
//! would lock out the right one. Reopening never writes an identity record.
const std = @import("std");
const genesis_kind = "zevm_genesis_kind";
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");

const flat_keys = if (runtime_full.enabled) @import("../flat/keys.zig") else struct {};

/// Stores the chain id of a datadir that has no genesis yet. The write is not
/// synced: the genesis commit that follows syncs the same log, so a datadir
/// that can be reopened always has the record.
pub fn record(rt: *const runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) !void {
    if (comptime !runtime_full.enabled) return;
    var chain_id: [8]u8 = undefined;
    std.mem.writeInt(u64, &chain_id, rt.chain_id, .big);
    try host.node.kv.write(&.{
        .{ .column = .meta, .key = flat_keys.meta_chain_id, .value = &chain_id },
        .{ .column = .meta, .key = genesis_kind, .value = if (rt.genesis_alloc_path == null) "dev" else "explicit" },
    }, false);
}

/// Fails when the datadir belongs to another chain. Call before any stored
/// state is attached to the runtime. A refused host closes without a flush.
pub fn verify(rt: *runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) !void {
    if (comptime !runtime_full.enabled) return;
    errdefer host.flush_on_close = false;
    try verifyChainId(rt, host);
    try verifyGenesis(rt, host);
}

fn verifyChainId(rt: *const runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) !void {
    var value = std.ArrayList(u8).empty;
    defer value.deinit(rt.allocator);
    if (!try host.node.kv.get(.meta, flat_keys.meta_chain_id, &value, rt.allocator)) {
        log.info(.startup, "fullnode_chain_id_not_stored configured={}", .{rt.chain_id});
        return;
    }
    if (value.items.len != 8) return error.CorruptDataDir;
    const stored = std.mem.readInt(u64, value.items[0..8], .big);
    if (stored == rt.chain_id) return;
    log.warn(.startup, "fullnode_chain_id_mismatch stored={} configured={}", .{ stored, rt.chain_id });
    return error.DataDirChainIdMismatch;
}

fn verifyGenesis(rt: *runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) !void {
    const configured = rt.blockchain.getCanonicalHash(0) orelse return error.MissingGenesisBlock;
    const stored = (try host.node.chain.getCanonicalHash(0)) orelse {
        log.warn(.startup, "fullnode_genesis_not_stored configured=0x{x}", .{configured});
        return;
    };
    if (std.mem.eql(u8, &stored, &configured)) return;
    if (rt.genesis_alloc_path == null and try isDevGenesis(rt, host)) {
        log.warn(.startup, "fullnode_dev_genesis_changed stored=0x{x} configured=0x{x}", .{ stored, configured });
        return;
    }
    log.warn(.startup, "fullnode_genesis_mismatch stored=0x{x} configured=0x{x}", .{ stored, configured });
    return error.DataDirGenesisMismatch;
}

/// Only data directories positively identified as dev may change dev settings.
/// An address in the genesis header does not identify the kind of genesis.
fn isDevGenesis(rt: *const runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) !bool {
    var value = std.ArrayList(u8).empty;
    defer value.deinit(rt.allocator);
    if (!try host.node.kv.get(.meta, genesis_kind, &value, rt.allocator)) return false;
    return std.mem.eql(u8, value.items, "dev");
}
