const std = @import("std");
const blockchain_mod = @import("blockchain");
const primitives = @import("primitives");
const block_builder = @import("block_builder.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const mining_coordinator = @import("mining_coordinator.zig");
const tx_encoding = @import("transaction_encoding.zig");

/// EIP-7934 maximum RLP-encoded execution block size, enforced from Osaka.
pub const MAX_RLP_BLOCK_SIZE: usize = block_builder.MAX_RLP_BLOCK_SIZE;

pub const ImportOptions = struct {
    /// Activation schedule for fork-dependent block validation. With a
    /// schedule, import rejects Osaka blocks larger than `MAX_RLP_BLOCK_SIZE`
    /// (EIP-7934). Null decodes and stores blocks without fork rules.
    hardfork_config: ?hardfork_schedule.ChainConfig = null,
};

const RlpKind = enum {
    string,
    list,
};

const RlpSpan = struct {
    start: usize,
    end: usize,
    payload_start: usize,
    payload_end: usize,
    kind: RlpKind,
};

pub const ImportStats = struct {
    block_count: usize = 0,
    transaction_count: usize = 0,
    head_block_number: u64 = 0,
    head_hash: [32]u8 = primitives.Hash.ZERO,
};

pub const OwnedBlockBody = struct {
    block_hash: [32]u8 = primitives.Hash.ZERO,
    header_extra_data: ?[]u8 = null,
    tx_slab: ?[]u8 = null,
    transactions: []const primitives.BlockBody.TransactionData = &.{},
    ommers: []const primitives.BlockBody.UncleHeader = &.{},
    withdrawals: ?[]const primitives.BlockBody.Withdrawal = null,
    requests_hash: ?[32]u8 = null,

    pub fn deinit(self: *OwnedBlockBody, allocator: std.mem.Allocator) void {
        if (self.header_extra_data) |bytes| {
            allocator.free(bytes);
            self.header_extra_data = null;
        }

        if (self.tx_slab) |slab| {
            allocator.free(slab);
            self.tx_slab = null;
        } else {
            for (self.transactions) |tx| {
                allocator.free(tx.raw);
            }
        }
        if (self.transactions.len > 0) allocator.free(self.transactions);
        self.transactions = &.{};

        for (self.ommers) |ommer| {
            if (ommer.extra_data.len > 0) allocator.free(ommer.extra_data);
        }
        if (self.ommers.len > 0) allocator.free(self.ommers);
        self.ommers = &.{};

        if (self.withdrawals) |withdrawals| {
            if (withdrawals.len > 0) allocator.free(withdrawals);
            self.withdrawals = null;
        }
    }
};

pub const DecodedBlock = struct {
    block: primitives.Block.Block,
    owned_body: OwnedBlockBody,

    pub fn deinit(self: *DecodedBlock, allocator: std.mem.Allocator) void {
        self.owned_body.deinit(allocator);
    }
};

pub fn importChainFile(
    allocator: std.mem.Allocator,
    blockchain: *blockchain_mod.Blockchain,
    owned_block_bodies: *std.ArrayList(OwnedBlockBody),
    path: []const u8,
) !ImportStats {
    return importChainFileWithOptions(allocator, blockchain, owned_block_bodies, path, .{});
}

pub fn importChainFileWithOptions(
    allocator: std.mem.Allocator,
    blockchain: *blockchain_mod.Blockchain,
    owned_block_bodies: *std.ArrayList(OwnedBlockBody),
    path: []const u8,
    options: ImportOptions,
) !ImportStats {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 512 * 1024 * 1024);
    defer allocator.free(bytes);
    return try importChainBytesWithOptions(allocator, blockchain, owned_block_bodies, bytes, options);
}

/// EIP-7934: reject an execution block whose RLP encoding exceeds
/// `MAX_RLP_BLOCK_SIZE` when `hardfork` is Osaka or later. Earlier forks have
/// no size rule, so larger historical blocks stay valid.
pub fn validateBlockRlpSize(block_rlp_size: u64, hardfork: primitives.Hardfork) error{BlockRlpSizeExceeded}!void {
    if (hardfork.isAtLeast(.OSAKA) and block_rlp_size > MAX_RLP_BLOCK_SIZE) return error.BlockRlpSizeExceeded;
}

/// Validates an imported block header's blob gas limit and EIP-7918 / EIP-7892
/// excess blob gas against its parent header and chain configuration.
pub fn validateImportedBlobHeader(
    chain_config: hardfork_schedule.ChainConfig,
    parent_header: primitives.BlockHeader.BlockHeader,
    child_header: primitives.BlockHeader.BlockHeader,
) mining_coordinator.HeaderValidationError!void {
    return mining_coordinator.validateBlobGasWithConfig(chain_config, parent_header, child_header);
}

pub fn importChainBytes(
    allocator: std.mem.Allocator,
    blockchain: *blockchain_mod.Blockchain,
    owned_block_bodies: *std.ArrayList(OwnedBlockBody),
    bytes: []const u8,
) !ImportStats {
    return importChainBytesWithOptions(allocator, blockchain, owned_block_bodies, bytes, .{});
}

pub fn importChainBytesWithOptions(
    allocator: std.mem.Allocator,
    blockchain: *blockchain_mod.Blockchain,
    owned_block_bodies: *std.ArrayList(OwnedBlockBody),
    bytes: []const u8,
    options: ImportOptions,
) !ImportStats {
    var stats = ImportStats{};
    var offset: usize = 0;
    while (offset < bytes.len) {
        var decoded = try decodeNextBlockWithConfig(allocator, bytes[offset..], options.hardfork_config);
        var owned = false;
        errdefer if (!owned) decoded.deinit(allocator);
        const block_length = decoded.block.size;

        // A chain stream is one branch: each block must extend the block
        // before it. Checked before the block reaches the store, so a
        // mis-linked block never becomes the canonical head.
        if (stats.block_count > 0) {
            try validateBlockLinkage(decoded.block.header, stats.head_hash, stats.head_block_number);
        } else if (blockchain.getBlockLocal(decoded.block.header.parent_hash)) |parent| {
            // The first block links to whatever the store already holds.
            try validateBlockLinkage(decoded.block.header, parent.hash, parent.header.number);
        } else if (decoded.block.header.number > 0 and blockchain.getHeadBlockNumber() != null) {
            // The store already has a chain and this block's parent is not in
            // it: the stream belongs to another chain or skips blocks. Only
            // an empty store accepts a first block without a parent.
            return error.MissingParentBlock;
        }

        // A stream that opens with its own block 0 must name the genesis the
        // store was configured with. A different block 0 belongs to another
        // chain and must not replace the canonical genesis.
        if (stats.block_count == 0 and decoded.block.header.number == 0) {
            if (try blockchain.getBlockByNumber(0)) |existing_genesis| {
                if (!std.mem.eql(u8, &existing_genesis.hash, &decoded.block.hash)) return error.GenesisHashMismatch;
            }
        }

        stats.transaction_count += decoded.block.body.transactions.len;
        stats.head_block_number = decoded.block.header.number;
        stats.head_hash = decoded.block.hash;

        // Transfer ownership of the decoded body buffers to owned_block_bodies
        // BEFORE inserting the block into the blockchain. putBlock stores the
        // Block (and its slice fields) by value without deep-copying, so if the
        // append failed after putBlock the errdefer would free buffers still
        // referenced by the stored block (use-after-free). Appending first means
        // that once the block is stored, its backing buffers are already owned.
        try owned_block_bodies.append(allocator, decoded.owned_body);
        owned = true;
        try blockchain.putBlock(decoded.block);
        try blockchain.setCanonicalHead(decoded.block.hash);

        offset += @intCast(block_length);
        stats.block_count += 1;
    }
    return stats;
}

/// Requires `header` to be the direct child of the block identified by
/// `parent_hash` and `parent_number`.
pub fn validateBlockLinkage(
    header: primitives.BlockHeader.BlockHeader,
    parent_hash: [32]u8,
    parent_number: u64,
) error{ InvalidParentHash, InvalidBlockNumber }!void {
    if (!std.mem.eql(u8, &header.parent_hash, &parent_hash)) return error.InvalidParentHash;
    const expected_number = std.math.add(u64, parent_number, 1) catch return error.InvalidBlockNumber;
    if (header.number != expected_number) return error.InvalidBlockNumber;
}

pub fn decodeNextBlock(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) !DecodedBlock {
    return decodeNextBlockWithConfig(allocator, bytes, null);
}

fn decodeNextBlockWithConfig(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    hardfork_config: ?hardfork_schedule.ChainConfig,
) !DecodedBlock {
    const span = try itemSpan(bytes, 0);
    if (span.kind != .list) return error.InvalidChainRlp;

    const block_bytes = bytes[span.start..span.end];
    var block_fields_buf: [4]RlpSpan = undefined;
    const block_fields = try childSpansFixed(block_bytes, span.payload_start, span.payload_end, &block_fields_buf);
    if (block_fields.len != 3 and block_fields.len != 4) return error.InvalidChainRlp;

    const header_span = block_fields[0];
    if (header_span.kind != .list) return error.InvalidChainRlp;
    var owned_body = OwnedBlockBody{};
    errdefer owned_body.deinit(allocator);

    const header_bytes = block_bytes[header_span.start..header_span.end];
    const decoded_header = try decodeHeaderForImport(header_bytes);
    var header = decoded_header.header;
    // Enforce fork block-size limits (e.g. Osaka EIP-7934 8 MiB cap) before
    // allocating decoded transactions, ommers, and withdrawals.
    if (hardfork_config) |config| {
        const hardfork = hardfork_schedule.resolveHardforkWithConfig(config, header.number, header.timestamp);
        try validateBlockRlpSize(block_bytes.len, hardfork);
    }
    owned_body.requests_hash = decoded_header.requests_hash;
    if (decoded_header.extra_data.len > 0) {
        owned_body.header_extra_data = try allocator.dupe(u8, decoded_header.extra_data);
    }
    header.extra_data = owned_body.header_extra_data orelse &.{};

    owned_body.transactions = try decodeTransactions(allocator, block_bytes, block_fields[1]);
    owned_body.ommers = try decodeOmmers(allocator, block_bytes, block_fields[2]);
    if (block_fields.len == 4) {
        owned_body.withdrawals = try decodeWithdrawals(allocator, block_bytes, block_fields[3]);
    }

    const body = primitives.BlockBody.BlockBody{
        .transactions = owned_body.transactions,
        .ommers = owned_body.ommers,
        .withdrawals = owned_body.withdrawals,
    };

    const block_hash = primitives.Hash.keccak256(header_bytes);
    const block = primitives.Block.Block{
        .header = header,
        .body = body,
        .hash = block_hash,
        .size = @intCast(block_bytes.len),
    };
    owned_body.block_hash = block_hash;
    return .{
        .block = block,
        .owned_body = owned_body,
    };
}

const DecodedHeaderParts = struct {
    header: primitives.BlockHeader.BlockHeader,
    requests_hash: ?[32]u8,
    extra_data: []const u8,
};

fn childSpansFixed(bytes: []const u8, start: usize, end: usize, out: []RlpSpan) ![]RlpSpan {
    var count: usize = 0;
    var offset = start;
    while (offset < end) {
        if (count >= out.len) return error.InvalidChainRlp;
        const child = try itemSpan(bytes, offset);
        if (child.end > end) return error.InvalidChainRlp;
        out[count] = child;
        count += 1;
        offset = child.end;
    }
    return out[0..count];
}

fn decodeHeaderForImport(header_bytes: []const u8) !DecodedHeaderParts {
    const header_span = try itemSpan(header_bytes, 0);
    if (header_span.kind != .list or header_span.start != 0 or header_span.end != header_bytes.len) {
        return error.InvalidChainRlp;
    }

    var fields_buf: [21]RlpSpan = undefined;
    const fields = try childSpansFixed(header_bytes, header_span.payload_start, header_span.payload_end, &fields_buf);
    // Each fork appends whole groups of fields: 15 (Frontier), 16 (London
    // base fee), 17 (Shanghai withdrawals root), 20 (Cancun blob gas used,
    // excess blob gas, parent beacon block root), 21 (Prague requests hash).
    // No fork produces an 18- or 19-field header.
    switch (fields.len) {
        15, 16, 17, 20, 21 => {},
        else => return error.InvalidChainRlp,
    }
    if (fields[12].kind != .string) return error.InvalidChainRlp;
    const extra_data = header_bytes[fields[12].payload_start..fields[12].payload_end];
    if (extra_data.len > primitives.BlockHeader.MAX_EXTRA_DATA_SIZE) {
        return error.InvalidChainRlp;
    }

    var header = primitives.BlockHeader.BlockHeader{};
    header.parent_hash = try parseRlpHash(header_bytes, fields[0]);
    header.ommers_hash = try parseRlpHash(header_bytes, fields[1]);
    header.beneficiary = try parseRlpAddress(header_bytes, fields[2]);
    header.state_root = try parseRlpHash(header_bytes, fields[3]);
    header.transactions_root = try parseRlpHash(header_bytes, fields[4]);
    header.receipts_root = try parseRlpHash(header_bytes, fields[5]);
    header.logs_bloom = try parseRlpBloom(header_bytes, fields[6]);
    header.difficulty = try parseRlpU256Field(header_bytes, fields[7]);
    header.number = try parseRlpU64Field(header_bytes, fields[8]);
    header.gas_limit = try parseRlpU64Field(header_bytes, fields[9]);
    header.gas_used = try parseRlpU64Field(header_bytes, fields[10]);
    header.timestamp = try parseRlpU64Field(header_bytes, fields[11]);
    header.extra_data = extra_data;
    header.mix_hash = try parseRlpHash(header_bytes, fields[13]);
    header.nonce = try parseRlpNonce(header_bytes, fields[14]);

    if (fields.len > 15) header.base_fee_per_gas = try parseRlpU256Field(header_bytes, fields[15]);
    if (fields.len > 16) header.withdrawals_root = try parseRlpHash(header_bytes, fields[16]);
    if (fields.len > 17) header.blob_gas_used = try parseRlpU64Field(header_bytes, fields[17]);
    if (fields.len > 18) header.excess_blob_gas = try parseRlpU64Field(header_bytes, fields[18]);
    if (fields.len > 19) header.parent_beacon_block_root = try parseRlpHash(header_bytes, fields[19]);
    const requests_hash: ?[32]u8 = if (fields.len > 20) try parseRlpHash(header_bytes, fields[20]) else null;
    header.requests_hash = requests_hash;

    return .{
        .header = header,
        .requests_hash = requests_hash,
        .extra_data = extra_data,
    };
}

pub fn cloneBlockBody(
    allocator: std.mem.Allocator,
    block: *primitives.Block.Block,
) !OwnedBlockBody {
    var owned = OwnedBlockBody{};
    errdefer owned.deinit(allocator);
    owned.block_hash = block.hash;

    if (block.header.extra_data.len > 0) {
        owned.header_extra_data = try allocator.dupe(u8, block.header.extra_data);
        block.header.extra_data = owned.header_extra_data.?;
    }

    const cloned_txs = try cloneTransactionsSlab(allocator, block.body.transactions);
    owned.tx_slab = cloned_txs.slab;
    owned.transactions = cloned_txs.transactions;
    block.body.transactions = owned.transactions;

    owned.ommers = try cloneOmmers(allocator, block.body.ommers);
    block.body.ommers = owned.ommers;

    if (block.body.withdrawals) |withdrawals| {
        owned.withdrawals = try cloneWithdrawals(allocator, withdrawals);
        block.body.withdrawals = owned.withdrawals;
    }

    return owned;
}

pub fn freeTransactions(
    allocator: std.mem.Allocator,
    transactions: []const primitives.BlockBody.TransactionData,
) void {
    for (transactions) |tx| {
        allocator.free(tx.raw);
    }
    if (transactions.len > 0) allocator.free(transactions);
}

fn decodeTransactions(
    allocator: std.mem.Allocator,
    block_bytes: []const u8,
    tx_list_span: RlpSpan,
) ![]const primitives.BlockBody.TransactionData {
    if (tx_list_span.kind != .list) return error.InvalidChainRlp;
    const tx_spans = try childSpans(allocator, block_bytes, tx_list_span.payload_start, tx_list_span.payload_end);
    defer allocator.free(tx_spans);
    if (tx_spans.len == 0) return &.{};

    const transactions = try allocator.alloc(primitives.BlockBody.TransactionData, tx_spans.len);
    var initialized: usize = 0;
    errdefer {
        for (transactions[0..initialized]) |tx| allocator.free(tx.raw);
        allocator.free(transactions);
    }

    for (tx_spans, 0..) |tx_span, index| {
        // EIP-2718: a block body holds a legacy transaction as an RLP list
        // and a typed transaction as an RLP byte string `type || payload`
        // with `type` in [0x01, 0x7f]. A legacy list wrapped in a byte string
        // starts with a list prefix (>= 0xc0) and is a different, invalid
        // encoding of the same fields, not the same transaction.
        const raw = switch (tx_span.kind) {
            .list => block_bytes[tx_span.start..tx_span.end],
            .string => typed: {
                const envelope = block_bytes[tx_span.payload_start..tx_span.payload_end];
                if (envelope.len < 2) return error.InvalidChainRlp;
                if (envelope[0] == 0 or envelope[0] > 0x7f) return error.InvalidChainRlp;
                break :typed envelope;
            },
        };
        try tx_encoding.requireCanonicalEnvelope(raw);
        transactions[index] = .{ .raw = try allocator.dupe(u8, raw) };
        initialized += 1;
    }

    return transactions;
}

fn decodeOmmers(
    allocator: std.mem.Allocator,
    block_bytes: []const u8,
    ommers_span: RlpSpan,
) ![]const primitives.BlockBody.UncleHeader {
    if (ommers_span.kind != .list) return error.InvalidChainRlp;
    const ommer_spans = try childSpans(allocator, block_bytes, ommers_span.payload_start, ommers_span.payload_end);
    defer allocator.free(ommer_spans);
    if (ommer_spans.len == 0) return &.{};

    const ommers = try allocator.alloc(primitives.BlockBody.UncleHeader, ommer_spans.len);
    var initialized: usize = 0;
    errdefer {
        for (ommers[0..initialized]) |ommer| {
            if (ommer.extra_data.len > 0) allocator.free(ommer.extra_data);
        }
        allocator.free(ommers);
    }

    for (ommer_spans, 0..) |ommer_span, index| {
        if (ommer_span.kind != .list) return error.InvalidChainRlp;
        const header_bytes = block_bytes[ommer_span.start..ommer_span.end];
        const header = try primitives.BlockHeader.rlpDecode(allocator, header_bytes);
        // Transfer Voltaire's owned extra_data allocation to the imported body.
        ommers[index] = .{
            .parent_hash = header.parent_hash,
            .ommers_hash = header.ommers_hash,
            .beneficiary = header.beneficiary,
            .state_root = header.state_root,
            .transactions_root = header.transactions_root,
            .receipts_root = header.receipts_root,
            .logs_bloom = header.logs_bloom,
            .difficulty = header.difficulty,
            .number = header.number,
            .gas_limit = header.gas_limit,
            .gas_used = header.gas_used,
            .timestamp = header.timestamp,
            .extra_data = header.extra_data,
            .mix_hash = header.mix_hash,
            .nonce = header.nonce,
        };
        initialized += 1;
    }

    return ommers;
}

fn decodeWithdrawals(
    allocator: std.mem.Allocator,
    block_bytes: []const u8,
    withdrawals_span: RlpSpan,
) ![]const primitives.BlockBody.Withdrawal {
    if (withdrawals_span.kind != .list) return error.InvalidChainRlp;
    const withdrawal_spans = try childSpans(
        allocator,
        block_bytes,
        withdrawals_span.payload_start,
        withdrawals_span.payload_end,
    );
    defer allocator.free(withdrawal_spans);
    if (withdrawal_spans.len == 0) return &.{};

    const withdrawals = try allocator.alloc(primitives.BlockBody.Withdrawal, withdrawal_spans.len);
    errdefer allocator.free(withdrawals);

    for (withdrawal_spans, 0..) |withdrawal_span, index| {
        if (withdrawal_span.kind != .list) return error.InvalidChainRlp;
        const fields = try childSpans(
            allocator,
            block_bytes,
            withdrawal_span.payload_start,
            withdrawal_span.payload_end,
        );
        defer allocator.free(fields);
        if (fields.len != 4) return error.InvalidChainRlp;
        for (fields) |field| {
            if (field.kind != .string) return error.InvalidChainRlp;
        }
        const address = block_bytes[fields[2].payload_start..fields[2].payload_end];
        if (address.len != 20) return error.InvalidChainRlp;

        withdrawals[index] = .{
            .index = try parseRlpU64(block_bytes[fields[0].payload_start..fields[0].payload_end]),
            .validator_index = try parseRlpU64(block_bytes[fields[1].payload_start..fields[1].payload_end]),
            .address = .{ .bytes = address[0..20].* },
            .amount = try parseRlpU64(block_bytes[fields[3].payload_start..fields[3].payload_end]),
        };
    }

    return withdrawals;
}

const ClonedTxSlab = struct {
    slab: ?[]u8 = null,
    transactions: []const primitives.BlockBody.TransactionData = &.{},
};

fn cloneTransactionsSlab(
    allocator: std.mem.Allocator,
    transactions: []const primitives.BlockBody.TransactionData,
) !ClonedTxSlab {
    if (transactions.len == 0) return .{};
    var total_bytes: usize = 0;
    for (transactions) |tx| total_bytes += tx.raw.len;
    const cloned = try allocator.alloc(primitives.BlockBody.TransactionData, transactions.len);
    errdefer allocator.free(cloned);
    const slab: ?[]u8 = if (total_bytes > 0) try allocator.alloc(u8, total_bytes) else null;
    var offset: usize = 0;
    for (transactions, 0..) |tx, i| {
        if (tx.raw.len > 0) {
            const dst = slab.?[offset .. offset + tx.raw.len];
            @memcpy(dst, tx.raw);
            cloned[i] = .{ .raw = dst };
            offset += tx.raw.len;
        } else {
            cloned[i] = .{ .raw = &.{} };
        }
    }
    return .{ .slab = slab, .transactions = cloned };
}

fn cloneTransactions(
    allocator: std.mem.Allocator,
    transactions: []const primitives.BlockBody.TransactionData,
) ![]const primitives.BlockBody.TransactionData {
    if (transactions.len == 0) return &.{};

    const cloned = try allocator.alloc(primitives.BlockBody.TransactionData, transactions.len);
    var initialized: usize = 0;
    errdefer {
        for (cloned[0..initialized]) |tx| {
            allocator.free(tx.raw);
        }
        allocator.free(cloned);
    }

    for (transactions, 0..) |tx, i| {
        cloned[i] = .{ .raw = try allocator.dupe(u8, tx.raw) };
        initialized += 1;
    }

    return cloned;
}

fn cloneOmmers(
    allocator: std.mem.Allocator,
    ommers: []const primitives.BlockBody.UncleHeader,
) ![]const primitives.BlockBody.UncleHeader {
    if (ommers.len == 0) return &.{};

    const cloned = try allocator.alloc(primitives.BlockBody.UncleHeader, ommers.len);
    var initialized: usize = 0;
    errdefer {
        for (cloned[0..initialized]) |ommer| {
            if (ommer.extra_data.len > 0) allocator.free(ommer.extra_data);
        }
        allocator.free(cloned);
    }

    for (ommers, 0..) |ommer, i| {
        cloned[i] = ommer;
        if (ommer.extra_data.len > 0) {
            cloned[i].extra_data = try allocator.dupe(u8, ommer.extra_data);
        }
        initialized += 1;
    }

    return cloned;
}

fn cloneWithdrawals(
    allocator: std.mem.Allocator,
    withdrawals: []const primitives.BlockBody.Withdrawal,
) ![]const primitives.BlockBody.Withdrawal {
    if (withdrawals.len == 0) return &.{};
    return try allocator.dupe(primitives.BlockBody.Withdrawal, withdrawals);
}

fn childSpans(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    start: usize,
    end: usize,
) ![]RlpSpan {
    var spans = std.ArrayList(RlpSpan){};
    errdefer spans.deinit(allocator);

    var offset = start;
    while (offset < end) {
        const span = try itemSpan(bytes, offset);
        if (span.end > end) return error.InvalidChainRlp;
        try spans.append(allocator, span);
        offset = span.end;
    }
    if (offset != end) return error.InvalidChainRlp;

    return try spans.toOwnedSlice(allocator);
}

fn itemSpan(bytes: []const u8, start: usize) !RlpSpan {
    if (start >= bytes.len) return error.InvalidChainRlp;
    const prefix = bytes[start];
    if (prefix <= 0x7f) {
        return .{
            .start = start,
            .end = start + 1,
            .payload_start = start,
            .payload_end = start + 1,
            .kind = .string,
        };
    }
    if (prefix <= 0xb7) {
        const len: usize = prefix - 0x80;
        const span = try sizedSpan(bytes, start, 1, len, .string);
        if (len == 1 and bytes[span.payload_start] < 0x80) return error.InvalidChainRlp;
        return span;
    }
    if (prefix <= 0xbf) {
        const len_of_len: usize = prefix - 0xb7;
        const len = try parseLength(bytes, start, len_of_len);
        return sizedSpan(bytes, start, 1 + len_of_len, len, .string);
    }
    if (prefix <= 0xf7) {
        const len: usize = prefix - 0xc0;
        return sizedSpan(bytes, start, 1, len, .list);
    }

    const len_of_len: usize = prefix - 0xf7;
    const len = try parseLength(bytes, start, len_of_len);
    return sizedSpan(bytes, start, 1 + len_of_len, len, .list);
}

fn sizedSpan(
    bytes: []const u8,
    start: usize,
    prefix_len: usize,
    payload_len: usize,
    kind: RlpKind,
) !RlpSpan {
    const payload_start = std.math.add(usize, start, prefix_len) catch return error.InvalidChainRlp;
    const payload_end = std.math.add(usize, payload_start, payload_len) catch return error.InvalidChainRlp;
    if (payload_end > bytes.len) return error.InvalidChainRlp;
    return .{
        .start = start,
        .end = payload_end,
        .payload_start = payload_start,
        .payload_end = payload_end,
        .kind = kind,
    };
}

fn parseLength(bytes: []const u8, start: usize, len_of_len: usize) !usize {
    if (len_of_len == 0 or len_of_len > @sizeOf(usize)) return error.InvalidChainRlp;
    const len_start = start + 1;
    const len_end = std.math.add(usize, len_start, len_of_len) catch return error.InvalidChainRlp;
    if (len_end > bytes.len) return error.InvalidChainRlp;
    if (bytes[len_start] == 0) return error.InvalidChainRlp;

    var len: usize = 0;
    for (bytes[len_start..len_end]) |byte| {
        len = (len << 8) | byte;
    }
    if (len < 56) return error.InvalidChainRlp;
    return len;
}

fn parseRlpHash(bytes: []const u8, span: RlpSpan) !primitives.Hash.Hash {
    if (span.kind != .string) return error.InvalidChainRlp;
    const payload = bytes[span.payload_start..span.payload_end];
    if (payload.len != 32) return error.InvalidChainRlp;
    return payload[0..32].*;
}

fn parseRlpAddress(bytes: []const u8, span: RlpSpan) !primitives.Address {
    if (span.kind != .string) return error.InvalidChainRlp;
    const payload = bytes[span.payload_start..span.payload_end];
    if (payload.len != 20) return error.InvalidChainRlp;
    return .{ .bytes = payload[0..20].* };
}

fn parseRlpBloom(bytes: []const u8, span: RlpSpan) ![primitives.BlockHeader.BLOOM_SIZE]u8 {
    if (span.kind != .string) return error.InvalidChainRlp;
    const payload = bytes[span.payload_start..span.payload_end];
    if (payload.len != primitives.BlockHeader.BLOOM_SIZE) return error.InvalidChainRlp;
    return payload[0..primitives.BlockHeader.BLOOM_SIZE].*;
}

fn parseRlpNonce(bytes: []const u8, span: RlpSpan) ![primitives.BlockHeader.NONCE_SIZE]u8 {
    if (span.kind != .string) return error.InvalidChainRlp;
    const payload = bytes[span.payload_start..span.payload_end];
    if (payload.len != primitives.BlockHeader.NONCE_SIZE) return error.InvalidChainRlp;
    return payload[0..primitives.BlockHeader.NONCE_SIZE].*;
}

fn parseRlpU64Field(bytes: []const u8, span: RlpSpan) !u64 {
    if (span.kind != .string) return error.InvalidChainRlp;
    return parseRlpU64(bytes[span.payload_start..span.payload_end]);
}

fn parseRlpU256Field(bytes: []const u8, span: RlpSpan) !u256 {
    if (span.kind != .string) return error.InvalidChainRlp;
    return parseRlpU256(bytes[span.payload_start..span.payload_end]);
}

fn parseRlpU64(bytes: []const u8) !u64 {
    if (bytes.len > @sizeOf(u64)) return error.InvalidChainRlp;
    if (bytes.len > 0 and bytes[0] == 0) return error.InvalidChainRlp;
    var value: u64 = 0;
    for (bytes) |byte| {
        value = (value << 8) | byte;
    }
    return value;
}

fn parseRlpU256(bytes: []const u8) !u256 {
    if (bytes.len > 32) return error.InvalidChainRlp;
    if (bytes.len > 0 and bytes[0] == 0) return error.InvalidChainRlp;
    var value: u256 = 0;
    for (bytes) |byte| {
        value = (value << 8) | byte;
    }
    return value;
}

test "decodeNextBlock accepts full Hive rpc-compat chain stream" {
    const bytes = try std.fs.cwd().readFileAlloc(std.testing.allocator, "lib/execution-apis/tests/chain.rlp", 1024 * 1024);
    defer std.testing.allocator.free(bytes);

    var offset: usize = 0;
    var count: usize = 0;
    var last_hash = primitives.Hash.ZERO;
    while (offset < bytes.len) {
        var decoded = try decodeNextBlock(std.testing.allocator, bytes[offset..]);
        defer decoded.deinit(std.testing.allocator);
        last_hash = decoded.block.hash;
        offset += @intCast(decoded.block.size);
        count += 1;
    }

    const expected_head = try primitives.Hash.fromHex("0xe27a3e81bd7cfe2aec2cc9e832c73a17c93e7efcf659cf4b39883b96c48708c2");
    try std.testing.expectEqual(@as(usize, 45), count);
    try std.testing.expectEqualSlices(u8, &expected_head, &last_hash);
}
