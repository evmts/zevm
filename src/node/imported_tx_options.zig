//! Transaction-level `tx_processor` options of an imported transaction.
//!
//! The ordered import loop and speculative runs both build their options
//! here, so the two cannot disagree on a transaction's fields. Each caller
//! then sets the fields that belong to one execution: EVM instance, touch
//! set, block gas totals and tracing.
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const evm_backend = @import("../evm_backend.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const tx_processor = @import("../tx_processor.zig");

pub const Inputs = struct {
    block_ctx: guillotine_mini.BlockContext,
    hardfork: guillotine_mini.Hardfork,
    backend: evm_backend.Backend,
    pq_precompiles: bool,
    access_list: []const primitives.AccessList.AccessListEntry,
    blob_versioned_hashes: ?[]const [32]u8,
    tx_hash: [32]u8,
};

pub fn build(decoded: tx_encoding.DecodedEnvelope, in: Inputs) tx_processor.ProcessTransactionOptions {
    const blob_gas_used = tx_encoding.envelopeBlobGasUsed(decoded);
    return .{
        .backend = in.backend,
        .access_list = in.access_list,
        .receipt_type = tx_encoding.envelopeReceiptType(decoded),
        .max_fee_per_gas = tx_encoding.envelopeMaxFeePerGas(decoded),
        .max_priority_fee_per_gas = tx_encoding.envelopeMaxPriorityFeePerGas(decoded),
        .authorization_list = tx_encoding.envelopeAuthorizationList(decoded),
        .blob_gas_used = blob_gas_used,
        .blob_gas_price = if (blob_gas_used != null) in.block_ctx.blob_base_fee else null,
        .max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(decoded),
        .blob_versioned_hashes = in.blob_versioned_hashes,
        .hardfork_override = in.hardfork,
        .canonical_tx_hash = in.tx_hash,
        .pq_precompiles = in.pq_precompiles,
    };
}

test "imported_tx_options: a legacy envelope keeps its hash, fork and backend and carries no blob fields" {
    const std = @import("std");
    const legacy = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = 7,
        .gas_limit = 21_000,
        .to = null,
        .value = 0,
        .data = &.{},
        .v = 27,
        .r = [_]u8{1} ** 32,
        .s = [_]u8{1} ** 32,
    };
    const options = build(.{ .legacy = legacy }, .{
        .block_ctx = std.mem.zeroInit(guillotine_mini.BlockContext, .{ .blob_base_fee = 5 }),
        .hardfork = .CANCUN,
        .backend = .guillotine_mini,
        .pq_precompiles = true,
        .access_list = &.{},
        .blob_versioned_hashes = null,
        .tx_hash = [_]u8{9} ** 32,
    });
    try std.testing.expectEqual(primitives.Receipt.TransactionType.legacy, options.receipt_type);
    try std.testing.expectEqual(@as(?guillotine_mini.Hardfork, .CANCUN), options.hardfork_override);
    try std.testing.expectEqualSlices(u8, &([_]u8{9} ** 32), &options.canonical_tx_hash.?);
    try std.testing.expect(options.pq_precompiles);
    try std.testing.expect(options.blob_gas_price == null);
    try std.testing.expect(options.remaining_block_gas == null);
}
