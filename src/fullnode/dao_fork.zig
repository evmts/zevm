//! Ethereum Mainnet DAO irregular state transition (EIP-779, block 1,920,000).
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Composes the
//! canonical 116-address drain list and refund contract from Voltaire's
//! `primitives.Dao` and applies it strictly on `chain_id == 1` so testnets
//! (Sepolia/Hoodi) whose preset sets `dao_block = 0` are never affected.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");

pub const Error = error{
    InvalidDaoExtraData,
    BalanceOverflow,
};

/// Validates EIP-779 `extraData` (`"dao-hard-fork"`) on mainnet blocks 1,920,000..1,920,009.
pub fn validateDaoExtraData(chain_id: u64, block_number: u64, extra_data: []const u8) Error!void {
    if (!primitives.Dao.isDaoExtraBlock(chain_id, block_number)) return;
    if (!std.mem.eql(u8, extra_data, primitives.Dao.DAO_EXTRA_DATA)) {
        return error.InvalidDaoExtraData;
    }
}

/// Applies the EIP-779 balance sweep before transaction 0 of mainnet block 1,920,000.
pub fn applyDaoTransition(sm: *state_manager.StateManager, chain_id: u64, block_number: u64) !void {
    if (chain_id != 1 or block_number != primitives.Dao.MAINNET_DAO_BLOCK) return;
    const refund = primitives.Dao.REFUND_CONTRACT;
    var refund_balance = try sm.getBalance(refund);
    for (primitives.Dao.DRAIN_LIST) |addr| {
        const drained = try sm.getBalance(addr);
        if (drained == 0) continue;
        refund_balance = std.math.add(u256, refund_balance, drained) catch return error.BalanceOverflow;
        try sm.setBalance(addr, 0);
    }
    try sm.setBalance(refund, refund_balance);
}

test "DAO fork sweeps all 116 mainnet drain accounts and enforces extraData on chain_id 1 only" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const the_dao = primitives.Dao.DRAIN_LIST[primitives.Dao.DRAIN_COUNT - 2];
    const extra_bal = primitives.Dao.DRAIN_LIST[primitives.Dao.DRAIN_COUNT - 1];
    try sm.setBalance(the_dao, 1000);
    try sm.setBalance(extra_bal, 250);
    try sm.setBalance(primitives.Dao.REFUND_CONTRACT, 5);

    // Non-mainnet chain_id must be a no-op even at block 1,920,000.
    try applyDaoTransition(&sm, 11_155_111, primitives.Dao.MAINNET_DAO_BLOCK);
    try std.testing.expectEqual(@as(u256, 1000), try sm.getBalance(the_dao));

    // Mainnet block 1,920,000 drains into REFUND_CONTRACT.
    try applyDaoTransition(&sm, 1, primitives.Dao.MAINNET_DAO_BLOCK);
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(the_dao));
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(extra_bal));
    try std.testing.expectEqual(@as(u256, 1255), try sm.getBalance(primitives.Dao.REFUND_CONTRACT));

    try validateDaoExtraData(1, 1_920_000, "dao-hard-fork");
    try validateDaoExtraData(1, 1_920_009, "dao-hard-fork");
    try validateDaoExtraData(1, 1_920_010, "anything");
    try validateDaoExtraData(11_155_111, 1_920_000, "sepolia");
    try std.testing.expectError(error.InvalidDaoExtraData, validateDaoExtraData(1, 1_920_000, "wrong"));
}
