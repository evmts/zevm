//! In-process ABI shared by the two Zig toolchains. Borrowed pointers live for
//! one call only. Words and storage keys use big-endian wire order.
pub const Word = [32]u8;
pub const Address = [20]u8;

pub fn Span(comptime T: type) type {
    return extern struct {
        ptr: [*]const T,
        len: usize,

        pub fn from(items: []const T) @This() {
            return .{ .ptr = items.ptr, .len = items.len };
        }

        pub fn itemsView(self: @This()) []const T {
            return self.ptr[0..self.len];
        }
    };
}

pub const Slot = extern struct { key: Word, value: Word };
pub const Account = extern struct {
    address: Address,
    balance: Word,
    nonce: u64,
    code: Span(u8),
    storage: Span(Slot),
};
pub const Access = extern struct { address: Address, keys: Span(Word) };
pub const Transaction = extern struct {
    kind: u8,
    from: Address,
    to: Address,
    create: bool,
    nonce: u64,
    gas: u64,
    fee: Word,
    tip: Word,
    value: Word,
    data: Span(u8),
    access: Span(Access),
};
pub const Block = extern struct {
    fork: u8,
    number: u64,
    timestamp: u64,
    chain_id: u64,
    limit: u64,
    coinbase: Address,
    base: Word,
    blob: Word,
    randao: Word,
    hashes: Span(Word),
    accounts: Span(Account),
    transactions: Span(Transaction),
};
pub const Result = extern struct { success: bool, gas: u64, logs: usize };

/// Synchronous callback. The visitor must not retain event pointers or reenter the engine.
pub const Log = extern struct {
    address: Address,
    topics: Span(Word),
    data: Span(u8),
};
pub const StorageVisitor = extern struct {
    context: *anyopaque,
    visit: *const fn (*anyopaque, *const Address, *const Word, *const Word) callconv(.c) void,
};

pub const LogVisitor = extern struct {
    context: *anyopaque,
    visit: *const fn (*anyopaque, usize, usize, *const Log) callconv(.c) void,
};
