//! Authenticate intermediate execution headers using the EIP-2935 history
//! contract's storage at the latest consensus-verified state root.
const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const proof = @import("light_proof.zig");
const block = @import("light_query_block.zig");
const system_contracts = @import("system_contracts.zig");

pub fn resolve(
    allocator: std.mem.Allocator,
    source: proof.ProofSource,
    anchor: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    hardfork: guillotine_mini.Hardfork,
    number: u64,
    limit: u64,
) !primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields {
    const hash = try resolveHash(allocator, source, anchor, hardfork, number, limit);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const header = try block.loadHeader(scratch.allocator(), source, hash, number);
    return executionFields(&header, hash, hardfork);
}

pub fn resolveByHash(
    allocator: std.mem.Allocator,
    source: proof.ProofSource,
    anchor: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    hardfork: guillotine_mini.Hardfork,
    hash: [32]u8,
    limit: u64,
) !primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const header = try block.loadHeader(scratch.allocator(), source, hash, null);
    const expected = try resolveHash(allocator, source, anchor, hardfork, header.number, limit);
    if (!std.mem.eql(u8, &expected, &hash)) return error.ProofVerifyFailed;
    return executionFields(&header, hash, hardfork);
}

fn resolveHash(
    allocator: std.mem.Allocator,
    source: proof.ProofSource,
    anchor: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    hardfork: guillotine_mini.Hardfork,
    number: u64,
    limit: u64,
) ![32]u8 {
    if (number >= anchor.block_number) return error.ProofVerifyFailed;
    const distance = anchor.block_number - number;
    if (distance > limit or std.mem.allEqual(u8, &anchor.block_hash, 0)) return error.ProofVerifyFailed;
    if (distance == 1) {
        if (std.mem.allEqual(u8, &anchor.parent_hash, 0)) return error.ProofVerifyFailed;
        return anchor.parent_hash;
    }
    if (hardfork.isBefore(.PRAGUE)) return error.ProofVerifyFailed;

    var buffer: [18]u8 = undefined;
    const tag = try std.fmt.bufPrint(&buffer, "0x{x}", .{anchor.block_number});
    const address = system_contracts.HISTORY_STORAGE_ADDRESS;
    const account = try proof.readAccount(allocator, source, anchor.state_root, address, tag);
    const code_hash = primitives.Hash.keccak256(&system_contracts.HISTORY_STORAGE_CODE);
    if (!std.mem.eql(u8, &account.code_hash, &code_hash)) return error.ProofVerifyFailed;

    const v = try proof.readStorage(allocator, source, anchor.state_root, address, number % 8191, tag);
    if (v == 0) return error.ProofVerifyFailed;
    var hash: [32]u8 = undefined;
    std.mem.writeInt(u256, &hash, v, .big);
    return hash;
}

fn executionFields(
    header: *const primitives.BlockHeader.BlockHeader,
    hash: [32]u8,
    hardfork: guillotine_mini.Hardfork,
) primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields {
    std.debug.assert(header.extra_data.len <= 32);
    var extra: [32]u8 = @splat(0);
    @memcpy(extra[0..header.extra_data.len], header.extra_data);
    return .{
        .fork = if (header.requests_hash != null and hardfork.isAtLeast(.PRAGUE))
            .electra
        else if (header.excess_blob_gas != null)
            .deneb
        else if (header.withdrawals_root != null)
            .capella
        else
            .bellatrix,
        .parent_hash = header.parent_hash,
        .fee_recipient = header.beneficiary.bytes,
        .state_root = header.state_root,
        .receipts_root = header.receipts_root,
        .logs_bloom = header.logs_bloom,
        .prev_randao = header.mix_hash,
        .block_number = header.number,
        .gas_limit = header.gas_limit,
        .gas_used = header.gas_used,
        .timestamp = header.timestamp,
        .extra_data = extra,
        .extra_data_len = @intCast(header.extra_data.len),
        .base_fee_per_gas = header.base_fee_per_gas orelse 0,
        .block_hash = hash,
        // SSZ list commitments exist only on Beacon payload headers. The
        // authenticated RLP header commits to the execution-layer tries.
        .transactions_root = primitives.Hash.ZERO,
        .withdrawals_root = primitives.Hash.ZERO,
        .blob_gas_used = header.blob_gas_used orelse 0,
        .excess_blob_gas = header.excess_blob_gas orelse 0,
    };
}

test "a verified header authenticates its immediate parent without an RPC proof" {
    var anchor = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields);
    anchor.block_number = 42;
    anchor.block_hash = @splat(0x42);
    anchor.parent_hash = @splat(0x41);
    const source = proof.ProofSource{ .url = "" };
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(anchor.parent_hash, try resolveHash(allocator, source, &anchor, .CANCUN, 41, 8190));
    try std.testing.expectError(error.ProofVerifyFailed, resolveHash(allocator, source, &anchor, .CANCUN, 40, 8190));
    try std.testing.expectError(error.ProofVerifyFailed, resolveHash(allocator, source, &anchor, .PRAGUE, 42, 8190));
}
