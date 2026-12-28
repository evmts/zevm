//! Gas a transaction pays before execution, and what is left for the EVM.
//!
//! Through Osaka the rules live in `tx_processor`: one intrinsic charge, the
//! EIP-7623 floor, and a single gas budget. Amsterdam changes all three. It
//! reprices the base charge (EIP-2780), the calldata floor (EIP-7976), access
//! lists (EIP-7981, EIP-8038) and authorizations, and it splits the budget into
//! regular gas and a reservoir that only pays for new state (EIP-8037).
//!
//! Admission, block execution, parallel execution, `eth_call` and
//! `eth_estimateGas` all read this module, so a gas limit that one of them
//! accepts means the same thing to the others.
const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const tx_processor = @import("tx_processor.zig");

const Address = primitives.Address;
const Hardfork = guillotine_mini.Hardfork;
const hooks = guillotine_mini.hardfork_hooks;
const GasSchedule = hooks.GasSchedule;

/// EIP-2780: base charge of every Amsterdam transaction.
const AMSTERDAM_BASE_GAS: u64 = 12_000;
/// EIP-2780: added when value moves to an account other than the sender.
const AMSTERDAM_VALUE_TRANSFER_GAS: u64 = 6_000;
/// EIP-7976: floor tokens per calldata byte, zero bytes included.
const AMSTERDAM_FLOOR_TOKENS_PER_BYTE: u64 = 4;
/// EIP-7976: gas per floor token.
const AMSTERDAM_FLOOR_GAS_PER_TOKEN: u64 = 16;
/// EIP-7981: floor tokens per access list address (20 bytes) and key (32 bytes).
const AMSTERDAM_FLOOR_TOKENS_PER_ADDRESS: u64 = 20 * AMSTERDAM_FLOOR_TOKENS_PER_BYTE;
const AMSTERDAM_FLOOR_TOKENS_PER_KEY: u64 = 32 * AMSTERDAM_FLOOR_TOKENS_PER_BYTE;

pub const Error = error{IntrinsicGasExceedsLimit};

/// The fields of a transaction that decide its intrinsic gas.
pub const Shape = struct {
    sender: Address,
    to: ?Address,
    value: u256,
    data: []const u8,
    access_list_addresses: u64 = 0,
    access_list_keys: u64 = 0,
    authorizations: u64 = 0,

    pub fn withAccessList(self: Shape, access_list: primitives.AccessList.AccessList) Shape {
        var shape = self;
        shape.access_list_addresses = access_list.len;
        shape.access_list_keys = 0;
        for (access_list) |entry| shape.access_list_keys += entry.storage_keys.len;
        return shape;
    }
};

/// Gas handed to the EVM. `state` is zero before Amsterdam.
pub const Budget = struct {
    regular: u64,
    state: u64 = 0,

    /// Gas consumed out of this budget. A leftover above the budget is an
    /// unused call stipend and never refunds intrinsic gas.
    pub fn spent(self: Budget, regular_left: u64, state_left: u64) u64 {
        return (self.regular + self.state) -| regular_left -| state_left;
    }

    /// Charges state gas: the reservoir first, then regular gas.
    pub fn chargeState(self: *Budget, amount: u64) bool {
        const from_state = @min(self.state, amount);
        const from_regular = amount - from_state;
        if (from_regular > self.regular) return false;
        self.state -= from_state;
        self.regular -= from_regular;
        return true;
    }

    pub fn chargeRegular(self: *Budget, amount: u64) bool {
        if (amount > self.regular) return false;
        self.regular -= amount;
        return true;
    }
};

/// What a transaction pays whatever its execution does.
pub const Charges = struct {
    /// Charged before execution.
    intrinsic: u64,
    /// Lower bound on the billed gas. Zero before Prague.
    floor: u64,

    pub fn init(fork: Hardfork, shape: Shape) Error!Charges {
        if (fork.isAtLeast(.AMSTERDAM)) return amsterdam(fork, shape);

        var intrinsic = tx_processor.intrinsicGasForFork(shape.data, shape.to == null, fork);
        if (intrinsic == std.math.maxInt(u64)) return error.IntrinsicGasExceedsLimit;
        const access = primitives.AccessList;
        intrinsic = try add(intrinsic, try mul(shape.access_list_addresses, access.ACCESS_LIST_ADDRESS_COST));
        intrinsic = try add(intrinsic, try mul(shape.access_list_keys, access.ACCESS_LIST_STORAGE_KEY_COST));
        intrinsic = try add(intrinsic, try mul(shape.authorizations, GasSchedule.prague.per_empty_account.regular));
        return .{ .intrinsic = intrinsic, .floor = try tx_processor.transactionGasFloorForFork(shape.data, fork) };
    }

    /// EELS `calculate_intrinsic_cost` on Amsterdam. Charges that depend on
    /// state (a created or delegated account) belong to execution.
    fn amsterdam(fork: Hardfork, shape: Shape) Error!Charges {
        const schedule = GasSchedule.forFork(fork);
        var base = AMSTERDAM_BASE_GAS;
        if (shape.to) |to| {
            if (!shape.sender.equals(to)) {
                base += schedule.cold_account_access;
                if (shape.value != 0) base += AMSTERDAM_VALUE_TRANSFER_GAS;
            }
        } else base += schedule.create_access;

        // The Osaka schedule still prices calldata and init code words, so
        // take that part from it and drop the Osaka base charge.
        const osaka_base = tx_processor.intrinsicGasForFork(&.{}, shape.to == null, .OSAKA);
        const osaka = tx_processor.intrinsicGasForFork(shape.data, shape.to == null, .OSAKA);
        if (osaka == std.math.maxInt(u64)) return error.IntrinsicGasExceedsLimit;
        var intrinsic = try add(base, osaka - osaka_base);
        intrinsic = try add(intrinsic, try mul(shape.access_list_addresses, schedule.access_list_address));
        intrinsic = try add(intrinsic, try mul(shape.access_list_keys, schedule.access_list_storage_key));
        intrinsic = try add(intrinsic, try mul(shape.authorizations, schedule.per_auth_base.regular));

        // EIP-7981 adds the access list data to both sides of the maximum.
        const list_tokens = try add(
            try mul(shape.access_list_addresses, AMSTERDAM_FLOOR_TOKENS_PER_ADDRESS),
            try mul(shape.access_list_keys, AMSTERDAM_FLOOR_TOKENS_PER_KEY),
        );
        const list_gas = try mul(list_tokens, AMSTERDAM_FLOOR_GAS_PER_TOKEN);
        const data_gas = try mul(shape.data.len, AMSTERDAM_FLOOR_TOKENS_PER_BYTE * AMSTERDAM_FLOOR_GAS_PER_TOKEN);
        return .{
            .intrinsic = try add(intrinsic, list_gas),
            .floor = try add(try add(base, data_gas), list_gas),
        };
    }

    /// The least gas limit admission accepts.
    pub fn minimum(self: Charges) u64 {
        return @max(self.intrinsic, self.floor);
    }

    /// Splits `gas_limit` into the EVM budget. Amsterdam gives the EVM at most
    /// 2^24 of regular gas, intrinsic gas included, and puts the rest in the
    /// reservoir. The caller checks `gas_limit` with
    /// `tx_processor.validateTransactionGasLimit`.
    pub fn budget(self: Charges, fork: Hardfork, gas_limit: u64) Error!Budget {
        const regular_limit = if (fork.isAtLeast(.AMSTERDAM))
            @min(gas_limit, tx_processor.MAX_TRANSACTION_GAS_LIMIT)
        else
            gas_limit;
        if (self.minimum() > regular_limit) return error.IntrinsicGasExceedsLimit;
        return .{ .regular = regular_limit - self.intrinsic, .state = gas_limit - regular_limit };
    }
};

/// EIP-7702 on Amsterdam: the delegate of `code` is loaded, and paid for,
/// before the call is dispatched. `authorities` are the recovered signers of
/// the authorization list. They are warm even when their tuple was skipped.
/// Returns false when `budget` cannot pay. Earlier forks charge nothing here.
pub fn chargeDelegateAccess(
    fork: Hardfork,
    code: []const u8,
    sender: Address,
    recipient: Address,
    coinbase: Address,
    access_list: primitives.AccessList.AccessList,
    authorities: []const Address,
    budget: *Budget,
) bool {
    if (fork.isBefore(.AMSTERDAM)) return true;
    const delegate = guillotine_mini.evm.parseDelegation(code) orelse return true;
    const schedule = GasSchedule.forFork(fork);
    const warm = delegate.equals(sender) or delegate.equals(recipient) or delegate.equals(coinbase) or
        guillotine_mini.evm.isPrecompileAddress(delegate, fork) or
        for (access_list) |entry| {
            if (delegate.equals(entry.address)) break true;
        } else for (authorities) |authority| {
            if (delegate.equals(authority)) break true;
        } else false;
    return budget.chargeRegular(if (warm) schedule.warm_access else schedule.cold_account_access);
}

fn add(a: u64, b: u64) Error!u64 {
    return std.math.add(u64, a, b) catch error.IntrinsicGasExceedsLimit;
}

fn mul(a: u64, b: u64) Error!u64 {
    return std.math.mul(u64, a, b) catch error.IntrinsicGasExceedsLimit;
}

const testing = std.testing;

fn testAddress(byte: u8) Address {
    return .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{byte} };
}

test "Amsterdam prices the base, calldata, access list and authorizations" {
    const a = testAddress(1);
    const b = testAddress(2);
    const cases = [_]struct { shape: Shape, want: Charges }{
        // A transfer to oneself pays neither for a recipient nor for value.
        .{ .shape = .{ .sender = a, .to = a, .value = 1, .data = &.{} }, .want = .{ .intrinsic = 12_000, .floor = 12_000 } },
        .{ .shape = .{ .sender = a, .to = b, .value = 0, .data = &.{} }, .want = .{ .intrinsic = 15_000, .floor = 15_000 } },
        .{ .shape = .{ .sender = a, .to = b, .value = 1, .data = &.{} }, .want = .{ .intrinsic = 21_000, .floor = 21_000 } },
        // 12,000 + 12,000 create access + 4 calldata + 2 init code word.
        .{ .shape = .{ .sender = a, .to = null, .value = 0, .data = &.{0} }, .want = .{ .intrinsic = 24_006, .floor = 24_064 } },
        // 20 calldata, 2,900 address, 2,000 key, 3,328 list data, 7,816 authorization.
        .{
            .shape = .{ .sender = a, .to = b, .value = 0, .data = &.{ 0, 1 }, .access_list_addresses = 1, .access_list_keys = 1, .authorizations = 1 },
            .want = .{ .intrinsic = 15_000 + 20 + 2_900 + 2_000 + 3_328 + 7_816, .floor = 15_000 + 128 + 3_328 },
        },
    };
    for (cases) |case| try testing.expectEqual(case.want, try Charges.init(.AMSTERDAM, case.shape));
}

test "Osaka and earlier keep the tx_processor schedule" {
    const shape = Shape{ .sender = testAddress(1), .to = testAddress(2), .value = 1, .data = &.{ 0, 1 }, .access_list_addresses = 1, .access_list_keys = 1, .authorizations = 1 };
    try testing.expectEqual(
        Charges{ .intrinsic = 21_000 + 20 + 2_400 + 1_900 + 25_000, .floor = 21_050 },
        try Charges.init(.OSAKA, shape),
    );
    try testing.expectEqual(@as(u64, 0), (try Charges.init(.CANCUN, shape)).floor);
    const charges = Charges{ .intrinsic = 21_000, .floor = 0 };
    try testing.expectEqual(Budget{ .regular = 29_979_000 }, try charges.budget(.PRAGUE, 30_000_000));
}

test "Amsterdam puts gas above 2^24 in the state reservoir" {
    const charges = Charges{ .intrinsic = 24_006, .floor = 24_064 };
    try testing.expectEqual(Budget{ .regular = 16_777_216 - 24_006, .state = 0 }, try charges.budget(.AMSTERDAM, 16_777_216));
    try testing.expectEqual(Budget{ .regular = 16_777_216 - 24_006, .state = 13_222_784 }, try charges.budget(.AMSTERDAM, 30_000_000));
    // The floor must fit the regular part, however large the reservoir is.
    const floored = Charges{ .intrinsic = 21_000, .floor = 16_777_217 };
    try testing.expectError(error.IntrinsicGasExceedsLimit, floored.budget(.AMSTERDAM, 30_000_000));
}

test "Budget counts a spill once and never pays intrinsic gas back" {
    const budget = Budget{ .regular = 100, .state = 50 };
    var left = budget;
    try testing.expect(left.chargeState(70));
    try testing.expectEqual(Budget{ .regular = 80, .state = 0 }, left);
    try testing.expectEqual(@as(u64, 70), budget.spent(left.regular, left.state));
    try testing.expect(!left.chargeState(81));
    try testing.expectEqual(Budget{ .regular = 80, .state = 0 }, left);
    try testing.expectEqual(@as(u64, 100), budget.spent(0, 50));
    try testing.expectEqual(@as(u64, 0), budget.spent(2_400, 50));
}
