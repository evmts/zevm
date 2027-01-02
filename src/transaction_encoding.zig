const std = @import("std");
const primitives = @import("primitives");
const crypto = @import("crypto");
const fast_keccak = @import("fast_keccak.zig");
const precompiles = @import("precompiles");

pub const CELLS_PER_EXT_BLOB: usize = 128;
pub const MAX_BLOBS_PER_TRANSACTION: usize = 6;
pub const BYTES_PER_COMMITMENT: usize = 48;
pub const BYTES_PER_PROOF: usize = 48;

pub const TransactionEncodingError = error{
    InputTooShort,
    InputTooLong,
    LeadingZeros,
    NonCanonicalSize,
    NonCanonicalInteger,
    InvalidLength,
    UnexpectedInput,
    InvalidRemainder,
    InvalidSignatureV,
    InvalidTransactionType,
    UnsupportedBlobWrapperVersion,
    RlpPayloadTooLarge,
    OutOfMemory,
};

pub const BlobWrapperVersion = enum(u8) {
    v0 = 0,
    v1 = 1,

    pub fn proofsPerBlob(self: BlobWrapperVersion) usize {
        return switch (self) {
            .v0 => 1,
            .v1 => CELLS_PER_EXT_BLOB,
        };
    }

    pub fn activeAt(self: BlobWrapperVersion, fork: primitives.Hardfork) bool {
        if (fork.isBefore(.CANCUN)) return false;
        return switch (self) {
            .v0 => fork.isBefore(.OSAKA),
            .v1 => fork.isAtLeast(.OSAKA),
        };
    }
};

pub const BlobSidecar = struct {
    blob: [primitives.Blob.BYTES_PER_BLOB]u8,
    commitment: [BYTES_PER_COMMITMENT]u8,
    proofs: union(enum) {
        blob: [BYTES_PER_PROOF]u8,
        cells: [CELLS_PER_EXT_BLOB][BYTES_PER_PROOF]u8,
    },
};

/// Zero-copy validated view over a type-3 network wrapper (EIP-4844 v0 or
/// EIP-7594 PeerDAS v1). Slices borrow the input buffer; all structural checks
/// run before any allocation.
pub const BlobNetworkWrapper = struct {
    version: BlobWrapperVersion,
    /// RLP-encoded `[tx_payload]` bytes (without the leading `0x03` type byte).
    tx_payload: []const u8,
    blob_count: usize,
    blobs: []const u8,
    commitments: []const u8,
    proofs: []const u8,

    pub fn canonicalEnvelope(self: BlobNetworkWrapper, allocator: std.mem.Allocator) TransactionEncodingError!CanonicalEnvelope {
        const canonical = try allocator.alloc(u8, self.tx_payload.len + 1);
        canonical[0] = 0x03;
        @memcpy(canonical[1..], self.tx_payload);
        return .{ .bytes = canonical, .owned = canonical };
    }

    pub fn sidecars(self: BlobNetworkWrapper, allocator: std.mem.Allocator) TransactionEncodingError![]BlobSidecar {
        const result = try allocator.alloc(BlobSidecar, self.blob_count);
        errdefer allocator.free(result);
        var bi: usize = 0;
        var ci: usize = 0;
        var pi: usize = 0;
        for (result) |*sidecar| {
            @memcpy(&sidecar.blob, try nextFixedBytes(primitives.Blob.BYTES_PER_BLOB, self.blobs, &bi));
            sidecar.commitment = (try nextFixedBytes(BYTES_PER_COMMITMENT, self.commitments, &ci)).*;
            switch (self.version) {
                .v0 => sidecar.proofs = .{ .blob = (try nextFixedBytes(BYTES_PER_PROOF, self.proofs, &pi)).* },
                .v1 => {
                    sidecar.proofs = .{ .cells = undefined };
                    for (&sidecar.proofs.cells) |*proof| {
                        proof.* = (try nextFixedBytes(BYTES_PER_PROOF, self.proofs, &pi)).*;
                    }
                },
            }
        }
        return result;
    }
};

const RlpItem = union(enum) {
    string: []const u8,
    list: []const u8,
};

pub const DecodedEnvelope = union(enum) {
    legacy: primitives.Transaction.LegacyTransaction,
    eip2930: primitives.Transaction.Eip2930Transaction,
    eip1559: primitives.Transaction.Eip1559Transaction,
    eip4844: primitives.Transaction.Eip4844Transaction,
    eip7702: primitives.Transaction.Eip7702Transaction,

    pub fn deinit(self: DecodedEnvelope, allocator: std.mem.Allocator) void {
        switch (self) {
            .legacy => {},
            .eip2930 => |tx| freeTransactionAccessList(allocator, tx.access_list),
            .eip1559 => |tx| freeTransactionAccessList(allocator, tx.access_list),
            .eip4844 => |tx| {
                freeTransactionAccessList(allocator, tx.access_list);
                allocator.free(tx.blob_versioned_hashes);
            },
            .eip7702 => |tx| {
                freeTransactionAccessList(allocator, tx.access_list);
                allocator.free(tx.authorization_list);
            },
        }
    }
};

/// Reads the gas limit of a canonical transaction envelope from its RLP
/// framing alone, without allocating or validating signatures. Block
/// validation uses it to apply EIP-7825 to envelope-only blocks.
pub fn envelopeGasLimit(raw: []const u8) TransactionEncodingError!u64 {
    if (raw.len == 0) return error.InputTooShort;
    const payload, const gas_index: usize = if (raw[0] >= 0xc0) legacy: {
        var index: usize = 0;
        const top = try parseRlpItem(raw, &index);
        if (index != raw.len) return error.InvalidRemainder;
        break :legacy .{ try rlpItemList(top), 2 };
    } else switch (raw[0]) {
        0x01 => .{ try decodeTypedPayload(raw, 0x01), 3 },
        0x02, 0x03, 0x04 => .{ try decodeTypedPayload(raw, raw[0]), 4 },
        else => return error.InvalidTransactionType,
    };
    std.debug.assert(gas_index <= 4);
    var payload_index: usize = 0;
    var field: RlpItem = undefined;
    for (0..gas_index + 1) |_| field = try parseRlpItem(payload, &payload_index);
    return rlpStringToU64(try rlpItemString(field));
}

pub const CanonicalEnvelope = struct {
    bytes: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(self: CanonicalEnvelope, allocator: std.mem.Allocator) void {
        if (self.owned) |buffer| allocator.free(buffer);
    }
};

pub fn decodeEnvelope(
    allocator: std.mem.Allocator,
    raw: []const u8,
) TransactionEncodingError!DecodedEnvelope {
    if (raw.len == 0) return error.InputTooShort;
    if (raw[0] >= 0xc0) return .{ .legacy = try decodeLegacyEnvelope(raw) };
    if (raw[0] > 0x7f) return error.InvalidTransactionType;

    return switch (raw[0]) {
        0x01 => .{ .eip2930 = try decodeEip2930Envelope(allocator, raw) },
        0x02 => .{ .eip1559 = try decodeEip1559Envelope(allocator, raw) },
        0x03 => .{ .eip4844 = try decodeEip4844Envelope(allocator, raw) },
        0x04 => .{ .eip7702 = try decodeEip7702Envelope(allocator, raw) },
        else => error.InvalidTransactionType,
    };
}

pub fn canonicalTransactionEnvelope(
    allocator: std.mem.Allocator,
    raw: []const u8,
) TransactionEncodingError!CanonicalEnvelope {
    if (raw.len == 0 or raw[0] != 0x03) return .{ .bytes = raw };
    const wrapper = try decodeBlobNetworkWrapper(raw) orelse return .{ .bytes = raw };
    return wrapper.canonicalEnvelope(allocator);
}

/// Decodes and structurally validates a type-3 network wrapper (EIP-4844 v0 or
/// EIP-7594 PeerDAS v1). Returns `null` for a bare canonical type-3 envelope.
pub fn decodeBlobNetworkWrapper(raw: []const u8) TransactionEncodingError!?BlobNetworkWrapper {
    if (raw.len == 0 or raw[0] != 0x03) return null;
    const payload = try decodeTypedPayload(raw, 0x03);
    var index: usize = 0;
    switch (try parseRlpItem(payload, &index)) {
        .string => return null,
        .list => {},
    }
    const tx_payload = payload[0..index];

    var items: [4]RlpItem = undefined;
    var item_count: usize = 0;
    while (index < payload.len) : (item_count += 1) {
        if (item_count == items.len) return error.InvalidLength;
        items[item_count] = try parseRlpItem(payload, &index);
    }

    const version: BlobWrapperVersion, const sections: []const RlpItem = switch (item_count) {
        3 => .{ .v0, items[0..3] },
        4 => blk: {
            const version_bytes = try rlpItemString(items[0]);
            if (version_bytes.len != 1 or version_bytes[0] != @intFromEnum(BlobWrapperVersion.v1)) {
                return error.UnsupportedBlobWrapperVersion;
            }
            break :blk .{ .v1, items[1..4] };
        },
        else => return error.InvalidLength,
    };

    const blobs = try rlpItemList(sections[0]);
    const commitments = try rlpItemList(sections[1]);
    const proofs = try rlpItemList(sections[2]);

    const blob_count = try rlpFixedStringListCount(blobs, primitives.Blob.BYTES_PER_BLOB);
    const commitment_count = try rlpFixedStringListCount(commitments, BYTES_PER_COMMITMENT);
    const proof_count = try rlpFixedStringListCount(proofs, BYTES_PER_PROOF);
    if (blob_count == 0 or commitment_count != blob_count) return error.InvalidLength;
    const expected_proofs = std.math.mul(usize, blob_count, version.proofsPerBlob()) catch return error.InvalidLength;
    if (proof_count != expected_proofs) return error.InvalidLength;

    return .{
        .version = version,
        .tx_payload = tx_payload,
        .blob_count = blob_count,
        .blobs = blobs,
        .commitments = commitments,
        .proofs = proofs,
    };
}

/// Checks that the wrapper carries one commitment per versioned hash and that
/// every commitment hashes to the transaction's corresponding versioned hash.
pub fn validateWrapperCommitments(
    wrapper: BlobNetworkWrapper,
    expected_hashes: []const primitives.Blob.VersionedHash,
) TransactionEncodingError!void {
    if (wrapper.blob_count != expected_hashes.len) return error.InvalidLength;
    var commitment_index: usize = 0;
    for (expected_hashes) |expected| {
        const commitment = try nextFixedBytes(BYTES_PER_COMMITMENT, wrapper.commitments, &commitment_index);
        const versioned_hash = primitives.Blob.commitmentToVersionedHash(commitment.*);
        if (!std.mem.eql(u8, &versioned_hash.bytes, &expected.bytes)) return error.InvalidLength;
    }
}

/// Rejects network-wrapped blob transactions in canonical block bodies and
/// Engine execution payloads. Other bytes pass through: chain import is
/// decode-only and `engine_newPayload*` must answer an undecodable body with
/// an INVALID payload status, not a parameter error.
pub fn requireCanonicalEnvelope(raw: []const u8) TransactionEncodingError!void {
    if (raw.len == 0 or raw[0] != 0x03) return;
    const payload = try decodeTypedPayload(raw, 0x03);
    var index: usize = 0;
    if ((try parseRlpItem(payload, &index)) == .list) return error.UnexpectedInput;
}

/// Encodes a signed canonical type-3 envelope with the supplied sidecars into
/// either a v0 (EIP-4844) or v1 (EIP-7594) network wrapper.
pub fn encodeBlobNetworkEnvelope(
    allocator: std.mem.Allocator,
    canonical: []const u8,
    sidecars: []const BlobSidecar,
) TransactionEncodingError![]u8 {
    try requireCanonicalEnvelope(canonical);
    const fields = try decodeTypedPayloadFields(14, canonical, 0x03);
    const hashes = try rlpItemList(fields[10]);
    if (sidecars.len == 0) return error.InvalidLength;
    const is_v1 = sidecars[0].proofs == .cells;

    var hash_index: usize = 0;
    for (sidecars) |*sidecar| {
        if ((sidecar.proofs == .cells) != is_v1) return error.UnexpectedInput;
        const expected = try nextFixedBytes(32, hashes, &hash_index);
        const calculated = primitives.Blob.commitmentToVersionedHash(sidecar.commitment);
        if (!std.mem.eql(u8, expected, &calculated.bytes)) return error.InvalidLength;
    }
    if (hash_index != hashes.len) return error.InvalidLength;

    const blob_item_len = rlpHeaderLen(primitives.Blob.BYTES_PER_BLOB) + primitives.Blob.BYTES_PER_BLOB;
    const commitment_item_len = rlpHeaderLen(BYTES_PER_COMMITMENT) + BYTES_PER_COMMITMENT;
    const proof_item_len = rlpHeaderLen(BYTES_PER_PROOF) + BYTES_PER_PROOF;
    const proofs_per_blob: usize = if (is_v1) CELLS_PER_EXT_BLOB else 1;

    const blobs_payload_len = std.math.mul(usize, sidecars.len, blob_item_len) catch return error.RlpPayloadTooLarge;
    const commitments_payload_len = std.math.mul(usize, sidecars.len, commitment_item_len) catch return error.RlpPayloadTooLarge;
    const total_proofs = std.math.mul(usize, sidecars.len, proofs_per_blob) catch return error.RlpPayloadTooLarge;
    const proofs_payload_len = std.math.mul(usize, total_proofs, proof_item_len) catch return error.RlpPayloadTooLarge;

    const blobs_list_len = rlpHeaderLen(blobs_payload_len) + blobs_payload_len;
    const commitments_list_len = rlpHeaderLen(commitments_payload_len) + commitments_payload_len;
    const proofs_list_len = rlpHeaderLen(proofs_payload_len) + proofs_payload_len;
    const version_len: usize = if (is_v1) 1 else 0;

    var wrapper_payload_len = std.math.add(usize, canonical.len - 1, version_len) catch return error.RlpPayloadTooLarge;
    wrapper_payload_len = std.math.add(usize, wrapper_payload_len, blobs_list_len) catch return error.RlpPayloadTooLarge;
    wrapper_payload_len = std.math.add(usize, wrapper_payload_len, commitments_list_len) catch return error.RlpPayloadTooLarge;
    wrapper_payload_len = std.math.add(usize, wrapper_payload_len, proofs_list_len) catch return error.RlpPayloadTooLarge;

    const total_len = std.math.add(usize, 1 + rlpHeaderLen(wrapper_payload_len), wrapper_payload_len) catch return error.RlpPayloadTooLarge;
    const out = try allocator.alloc(u8, total_len);
    var offset: usize = 0;

    out[0] = 0x03;
    offset = 1;
    writeRlpHeader(out, &offset, 0xc0, wrapper_payload_len);
    @memcpy(out[offset .. offset + canonical.len - 1], canonical[1..]);
    offset += canonical.len - 1;
    if (is_v1) {
        out[offset] = @intFromEnum(BlobWrapperVersion.v1);
        offset += 1;
    }

    writeRlpHeader(out, &offset, 0xc0, blobs_payload_len);
    for (sidecars) |*sidecar| {
        writeRlpBytes(out, &offset, &sidecar.blob);
    }

    writeRlpHeader(out, &offset, 0xc0, commitments_payload_len);
    for (sidecars) |*sidecar| {
        writeRlpBytes(out, &offset, &sidecar.commitment);
    }

    writeRlpHeader(out, &offset, 0xc0, proofs_payload_len);
    for (sidecars) |*sidecar| {
        switch (sidecar.proofs) {
            .blob => |*proof| writeRlpBytes(out, &offset, proof),
            .cells => |*cell_proofs| for (cell_proofs) |*proof| {
                writeRlpBytes(out, &offset, proof);
            },
        }
    }

    std.debug.assert(offset == total_len);
    return out;
}

/// Compatibility reader returning EIP-4844 single-proof sidecars for v0 network
/// wrappers. Returns `null` for bare envelopes and for v1 PeerDAS wrappers
/// (which carry 128 cell proofs per blob; use `BlobNetworkWrapper.sidecars`).
pub fn eip4844BlobSidecars(
    allocator: std.mem.Allocator,
    raw: []const u8,
    expected_hashes: []const primitives.Blob.VersionedHash,
) TransactionEncodingError!?[]const primitives.Blob.BlobSidecar {
    if (raw.len == 0 or raw[0] != 0x03) return null;
    const wrapper = try decodeBlobNetworkWrapper(raw) orelse return null;
    try validateWrapperCommitments(wrapper, expected_hashes);
    if (wrapper.version != .v0) return null;

    const sidecars = try allocator.alloc(primitives.Blob.BlobSidecar, wrapper.blob_count);
    errdefer allocator.free(sidecars);

    var blob_index: usize = 0;
    var commitment_index: usize = 0;
    var proof_index: usize = 0;
    for (sidecars) |*sidecar| {
        @memcpy(sidecar.blob[0..], try nextFixedBytes(primitives.Blob.BYTES_PER_BLOB, wrapper.blobs, &blob_index));
        sidecar.commitment = (try nextFixedBytes(BYTES_PER_COMMITMENT, wrapper.commitments, &commitment_index)).*;
        sidecar.proof = (try nextFixedBytes(BYTES_PER_PROOF, wrapper.proofs, &proof_index)).*;
    }
    return sidecars;
}

fn rlpFixedStringListCount(list_payload: []const u8, item_len: usize) TransactionEncodingError!usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < list_payload.len) : (count += 1) {
        const item = try rlpItemString(try parseRlpItem(list_payload, &index));
        if (item.len != item_len) return error.InvalidLength;
    }
    return count;
}

fn nextFixedBytes(comptime size: usize, payload: []const u8, index: *usize) TransactionEncodingError!*const [size]u8 {
    const bytes = try rlpItemString(try parseRlpItem(payload, index));
    if (bytes.len != size) return error.InvalidLength;
    return bytes[0..size];
}

pub fn envelopeToLegacyLikeTx(decoded: DecodedEnvelope) primitives.Transaction.LegacyTransaction {
    return switch (decoded) {
        .legacy => |tx| tx,
        .eip2930 => |tx| .{
            .nonce = tx.nonce,
            .gas_price = tx.gas_price,
            .gas_limit = tx.gas_limit,
            .to = tx.to,
            .value = tx.value,
            .data = tx.data,
            .v = @as(u64, tx.y_parity) + 27,
            .r = tx.r,
            .s = tx.s,
        },
        .eip1559 => |tx| .{
            .nonce = tx.nonce,
            .gas_price = tx.max_fee_per_gas,
            .gas_limit = tx.gas_limit,
            .to = tx.to,
            .value = tx.value,
            .data = tx.data,
            .v = @as(u64, tx.y_parity) + 27,
            .r = tx.r,
            .s = tx.s,
        },
        .eip4844 => |tx| .{
            .nonce = tx.nonce,
            .gas_price = tx.max_fee_per_gas,
            .gas_limit = tx.gas_limit,
            .to = tx.to,
            .value = tx.value,
            .data = tx.data,
            .v = @as(u64, tx.y_parity) + 27,
            .r = tx.r,
            .s = tx.s,
        },
        .eip7702 => |tx| .{
            .nonce = tx.nonce,
            .gas_price = tx.max_fee_per_gas,
            .gas_limit = tx.gas_limit,
            .to = tx.to,
            .value = tx.value,
            .data = tx.data,
            .v = @as(u64, tx.y_parity) + 27,
            .r = tx.r,
            .s = tx.s,
        },
    };
}

pub fn envelopeReceiptType(decoded: DecodedEnvelope) primitives.Receipt.TransactionType {
    return switch (decoded) {
        .legacy => .legacy,
        .eip2930 => .eip2930,
        .eip1559 => .eip1559,
        .eip4844 => .eip4844,
        .eip7702 => .eip7702,
    };
}

pub fn envelopeChainId(decoded: DecodedEnvelope) ?u64 {
    return switch (decoded) {
        .legacy => |tx| legacyChainId(tx),
        .eip2930 => |tx| tx.chain_id,
        .eip1559 => |tx| tx.chain_id,
        .eip4844 => |tx| tx.chain_id,
        .eip7702 => |tx| tx.chain_id,
    };
}

pub fn envelopeAccessList(decoded: DecodedEnvelope) []const primitives.Transaction.AccessListItem {
    return switch (decoded) {
        .legacy => &.{},
        .eip2930 => |tx| tx.access_list,
        .eip1559 => |tx| tx.access_list,
        .eip4844 => |tx| tx.access_list,
        .eip7702 => |tx| tx.access_list,
    };
}

pub fn envelopeMaxFeePerGas(decoded: DecodedEnvelope) ?u256 {
    return switch (decoded) {
        .legacy, .eip2930 => null,
        .eip1559 => |tx| tx.max_fee_per_gas,
        .eip4844 => |tx| tx.max_fee_per_gas,
        .eip7702 => |tx| tx.max_fee_per_gas,
    };
}

pub fn envelopeMaxPriorityFeePerGas(decoded: DecodedEnvelope) ?u256 {
    return switch (decoded) {
        .legacy, .eip2930 => null,
        .eip1559 => |tx| tx.max_priority_fee_per_gas,
        .eip4844 => |tx| tx.max_priority_fee_per_gas,
        .eip7702 => |tx| tx.max_priority_fee_per_gas,
    };
}

pub fn envelopeBlobGasUsed(decoded: DecodedEnvelope) ?u256 {
    return switch (decoded) {
        .eip4844 => |tx| @as(u256, tx.blob_versioned_hashes.len) * @as(u256, 131_072),
        else => null,
    };
}

pub fn envelopeMaxFeePerBlobGas(decoded: DecodedEnvelope) ?u256 {
    return switch (decoded) {
        .eip4844 => |tx| tx.max_fee_per_blob_gas,
        else => null,
    };
}

pub fn envelopeBlobVersionedHashes(decoded: DecodedEnvelope) ?[]const primitives.Blob.VersionedHash {
    return switch (decoded) {
        .eip4844 => |tx| tx.blob_versioned_hashes,
        else => null,
    };
}

pub fn envelopeBlobVersionedHashBytes(
    allocator: std.mem.Allocator,
    decoded: DecodedEnvelope,
) !?[]const [32]u8 {
    const hashes = envelopeBlobVersionedHashes(decoded) orelse return null;
    const out = try allocator.alloc([32]u8, hashes.len);
    for (hashes, 0..) |hash, index| {
        out[index] = hash.bytes;
    }
    return out;
}

pub fn envelopeAuthorizationList(decoded: DecodedEnvelope) []const primitives.Authorization.Authorization {
    return switch (decoded) {
        .eip7702 => |tx| tx.authorization_list,
        else => &.{},
    };
}

fn rlpLenOfLen(len: usize) usize {
    var tmp = len;
    var n: usize = 0;
    while (tmp > 0) : (tmp >>= 8) n += 1;
    return n;
}

fn rlpHeaderLen(payload_len: usize) usize {
    return if (payload_len < 56) 1 else 1 + rlpLenOfLen(payload_len);
}

fn rlpBytesLen(bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) return 1;
    return rlpHeaderLen(bytes.len) + bytes.len;
}

fn uintByteLen(comptime T: type, value: T) usize {
    if (value == 0) return 0;
    const bits = @bitSizeOf(T) - @clz(value);
    return (bits + 7) / 8;
}

fn rlpUintLen(comptime T: type, value: T) usize {
    if (value == 0) return 1;
    if (value < 0x80) return 1;
    return 1 + uintByteLen(T, value);
}

fn writeRlpHeader(out: []u8, offset: *usize, base: u8, payload_len: usize) void {
    if (payload_len < 56) {
        out[offset.*] = base + @as(u8, @intCast(payload_len));
        offset.* += 1;
    } else {
        const len_bytes = rlpLenOfLen(payload_len);
        out[offset.*] = (base + 55) + @as(u8, @intCast(len_bytes));
        offset.* += 1;
        var shift = (len_bytes - 1) * 8;
        for (0..len_bytes) |_| {
            out[offset.*] = @as(u8, @intCast((payload_len >> @intCast(shift)) & 0xff));
            offset.* += 1;
            if (shift >= 8) shift -= 8;
        }
    }
}

fn writeRlpBytes(out: []u8, offset: *usize, bytes: []const u8) void {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        out[offset.*] = bytes[0];
        offset.* += 1;
        return;
    }
    writeRlpHeader(out, offset, 0x80, bytes.len);
    @memcpy(out[offset.* .. offset.* + bytes.len], bytes);
    offset.* += bytes.len;
}

fn writeRlpUint(comptime T: type, out: []u8, offset: *usize, value: T) void {
    if (value == 0) {
        out[offset.*] = 0x80;
        offset.* += 1;
        return;
    }
    if (value < 0x80) {
        out[offset.*] = @intCast(value);
        offset.* += 1;
        return;
    }
    const byte_len = uintByteLen(T, value);
    out[offset.*] = 0x80 + @as(u8, @intCast(byte_len));
    offset.* += 1;
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .big);
    @memcpy(out[offset.* .. offset.* + byte_len], buf[@sizeOf(T) - byte_len ..]);
    offset.* += byte_len;
}

fn trimLeadingZeros(bytes: []const u8) []const u8 {
    const first_nonzero = std.mem.indexOfNone(u8, bytes, &.{0}) orelse return &.{};
    return bytes[first_nonzero..];
}

pub fn encodeLegacyTransactionEnvelopeBuf(
    tx: primitives.Transaction.LegacyTransaction,
    buf: []u8,
) ?[]const u8 {
    const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
    const r_bytes = trimLeadingZeros(&tx.r);
    const s_bytes = trimLeadingZeros(&tx.s);

    const payload_len =
        rlpUintLen(u64, tx.nonce) +
        rlpUintLen(u256, tx.gas_price) +
        rlpUintLen(u64, tx.gas_limit) +
        rlpBytesLen(to_slice) +
        rlpUintLen(u256, tx.value) +
        rlpBytesLen(tx.data) +
        rlpUintLen(u64, tx.v) +
        rlpBytesLen(r_bytes) +
        rlpBytesLen(s_bytes);

    const total_len = rlpHeaderLen(payload_len) + payload_len;
    if (total_len > buf.len) return null;
    var offset: usize = 0;

    writeRlpHeader(buf, &offset, 0xc0, payload_len);
    writeRlpUint(u64, buf, &offset, tx.nonce);
    writeRlpUint(u256, buf, &offset, tx.gas_price);
    writeRlpUint(u64, buf, &offset, tx.gas_limit);
    writeRlpBytes(buf, &offset, to_slice);
    writeRlpUint(u256, buf, &offset, tx.value);
    writeRlpBytes(buf, &offset, tx.data);
    writeRlpUint(u64, buf, &offset, tx.v);
    writeRlpBytes(buf, &offset, r_bytes);
    writeRlpBytes(buf, &offset, s_bytes);

    std.debug.assert(offset == total_len);
    return buf[0..total_len];
}

pub fn encodeLegacyTransactionEnvelope(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
) ![]u8 {
    const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
    const r_bytes = trimLeadingZeros(&tx.r);
    const s_bytes = trimLeadingZeros(&tx.s);

    const payload_len =
        rlpUintLen(u64, tx.nonce) +
        rlpUintLen(u256, tx.gas_price) +
        rlpUintLen(u64, tx.gas_limit) +
        rlpBytesLen(to_slice) +
        rlpUintLen(u256, tx.value) +
        rlpBytesLen(tx.data) +
        rlpUintLen(u64, tx.v) +
        rlpBytesLen(r_bytes) +
        rlpBytesLen(s_bytes);

    const total_len = rlpHeaderLen(payload_len) + payload_len;
    const out = try allocator.alloc(u8, total_len);
    var offset: usize = 0;

    writeRlpHeader(out, &offset, 0xc0, payload_len);
    writeRlpUint(u64, out, &offset, tx.nonce);
    writeRlpUint(u256, out, &offset, tx.gas_price);
    writeRlpUint(u64, out, &offset, tx.gas_limit);
    writeRlpBytes(out, &offset, to_slice);
    writeRlpUint(u256, out, &offset, tx.value);
    writeRlpBytes(out, &offset, tx.data);
    writeRlpUint(u64, out, &offset, tx.v);
    writeRlpBytes(out, &offset, r_bytes);
    writeRlpBytes(out, &offset, s_bytes);

    std.debug.assert(offset == total_len);
    return out;
}

pub fn encodeLegacySigningPreimage(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
    chain_id: ?u64,
) ![]u8 {
    const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};

    var payload_len =
        rlpUintLen(u64, tx.nonce) +
        rlpUintLen(u256, tx.gas_price) +
        rlpUintLen(u64, tx.gas_limit) +
        rlpBytesLen(to_slice) +
        rlpUintLen(u256, tx.value) +
        rlpBytesLen(tx.data);
    if (chain_id) |id| {
        payload_len += rlpUintLen(u64, id) + 1 + 1; // id, 0, 0
    }

    const total_len = rlpHeaderLen(payload_len) + payload_len;
    const out = try allocator.alloc(u8, total_len);
    var offset: usize = 0;

    writeRlpHeader(out, &offset, 0xc0, payload_len);
    writeRlpUint(u64, out, &offset, tx.nonce);
    writeRlpUint(u256, out, &offset, tx.gas_price);
    writeRlpUint(u64, out, &offset, tx.gas_limit);
    writeRlpBytes(out, &offset, to_slice);
    writeRlpUint(u256, out, &offset, tx.value);
    writeRlpBytes(out, &offset, tx.data);
    if (chain_id) |id| {
        writeRlpUint(u64, out, &offset, id);
        out[offset] = 0x80;
        offset += 1;
        out[offset] = 0x80;
        offset += 1;
    }

    std.debug.assert(offset == total_len);
    return out;
}

pub fn signLegacyTransaction(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
    private_key: crypto.Crypto.PrivateKey,
    chain_id: u64,
) !primitives.Transaction.LegacyTransaction {
    return signLegacyTransactionForFork(allocator, tx, private_key, chain_id, .SPURIOUS_DRAGON);
}

/// For managed development transactions only. A pre-EIP-155 block cannot
/// replay a chain-ID envelope. The wire decoder enforces that rule separately.
pub fn signLegacyTransactionForFork(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
    private_key: crypto.Crypto.PrivateKey,
    chain_id: u64,
    fork: primitives.Hardfork,
) !primitives.Transaction.LegacyTransaction {
    _ = allocator;
    const protected = fork.isAtLeast(.SPURIOUS_DRAGON);
    const hash = legacySigningHashForChainId(tx, if (protected) chain_id else null);
    const signature = try crypto.Crypto.unaudited_signHash(hash, private_key);

    var signed = tx;
    signed.v = if (protected) try eip155V(chain_id, signature.v - 27) else signature.v;
    std.mem.writeInt(u256, &signed.r, signature.r, .big);
    std.mem.writeInt(u256, &signed.s, signature.s, .big);
    return signed;
}

/// EIP-155 `v = chain_id * 2 + 35 + y_parity`. Returns `error.Overflow` when
/// `v` does not fit a u64, which starts at chain id `(maxInt(u64) - 35) / 2`
/// with `y_parity = 1`.
pub fn eip155V(chain_id: u64, y_parity: u8) error{ Overflow, InvalidSignatureV }!u64 {
    if (y_parity > 1) return error.InvalidSignatureV;
    const doubled = try std.math.mul(u64, chain_id, 2);
    const base = try std.math.add(u64, doubled, 35);
    return std.math.add(u64, base, y_parity);
}

/// Decodes a canonical legacy transaction envelope. The returned `data` slice
/// borrows from `raw`; callers must keep `raw` alive while using the transaction.
pub fn decodeLegacyEnvelope(raw: []const u8) TransactionEncodingError!primitives.Transaction.LegacyTransaction {
    const tx = try decodeLegacyEnvelopeAllowInvalidSignature(raw);
    if (!legacyVIsValid(tx.v)) return error.InvalidSignatureV;
    return tx;
}

pub fn decodeLegacyEnvelopeAllowInvalidSignature(raw: []const u8) TransactionEncodingError!primitives.Transaction.LegacyTransaction {
    var index: usize = 0;
    const top = try parseRlpItem(raw, &index);
    if (index != raw.len) return error.InvalidRemainder;

    const payload = switch (top) {
        .list => |items| items,
        .string => return error.UnexpectedInput,
    };

    var payload_index: usize = 0;
    var fields: [9][]const u8 = undefined;
    inline for (&fields) |*field| {
        const item = try parseRlpItem(payload, &payload_index);
        field.* = switch (item) {
            .string => |bytes| bytes,
            .list => return error.UnexpectedInput,
        };
    }
    if (payload_index != payload.len) return error.InvalidLength;

    const v = try rlpStringToU64(fields[6]);
    return .{
        .nonce = try rlpStringToU64(fields[0]),
        .gas_price = try rlpStringToU256(fields[1]),
        .gas_limit = try rlpStringToU64(fields[2]),
        .to = try rlpStringToOptionalAddress(fields[3]),
        .value = try rlpStringToU256(fields[4]),
        .data = fields[5],
        .v = v,
        .r = try rlpStringToFixed32(fields[7]),
        .s = try rlpStringToFixed32(fields[8]),
    };
}

pub fn decodeEip2930Envelope(
    allocator: std.mem.Allocator,
    raw: []const u8,
) TransactionEncodingError!primitives.Transaction.Eip2930Transaction {
    const fields = try decodeTypedPayloadFields(11, raw, 0x01);
    const access_list = try rlpItemToTransactionAccessList(allocator, fields[7]);
    errdefer freeTransactionAccessList(allocator, access_list);
    const y_parity = try rlpStringToU8(try rlpItemString(fields[8]));
    if (y_parity > 1) return error.InvalidSignatureV;

    return .{
        .chain_id = try rlpStringToU64(try rlpItemString(fields[0])),
        .nonce = try rlpStringToU64(try rlpItemString(fields[1])),
        .gas_price = try rlpStringToU256(try rlpItemString(fields[2])),
        .gas_limit = try rlpStringToU64(try rlpItemString(fields[3])),
        .to = try rlpStringToOptionalAddress(try rlpItemString(fields[4])),
        .value = try rlpStringToU256(try rlpItemString(fields[5])),
        .data = try rlpItemString(fields[6]),
        .access_list = access_list,
        .y_parity = y_parity,
        .r = try rlpStringToFixed32(try rlpItemString(fields[9])),
        .s = try rlpStringToFixed32(try rlpItemString(fields[10])),
    };
}

pub fn decodeEip1559Envelope(
    allocator: std.mem.Allocator,
    raw: []const u8,
) TransactionEncodingError!primitives.Transaction.Eip1559Transaction {
    const fields = try decodeTypedPayloadFields(12, raw, 0x02);
    const access_list = try rlpItemToTransactionAccessList(allocator, fields[8]);
    errdefer freeTransactionAccessList(allocator, access_list);
    const y_parity = try rlpStringToU8(try rlpItemString(fields[9]));
    if (y_parity > 1) return error.InvalidSignatureV;

    return .{
        .chain_id = try rlpStringToU64(try rlpItemString(fields[0])),
        .nonce = try rlpStringToU64(try rlpItemString(fields[1])),
        .max_priority_fee_per_gas = try rlpStringToU256(try rlpItemString(fields[2])),
        .max_fee_per_gas = try rlpStringToU256(try rlpItemString(fields[3])),
        .gas_limit = try rlpStringToU64(try rlpItemString(fields[4])),
        .to = try rlpStringToOptionalAddress(try rlpItemString(fields[5])),
        .value = try rlpStringToU256(try rlpItemString(fields[6])),
        .data = try rlpItemString(fields[7]),
        .access_list = access_list,
        .y_parity = y_parity,
        .r = try rlpStringToFixed32(try rlpItemString(fields[10])),
        .s = try rlpStringToFixed32(try rlpItemString(fields[11])),
    };
}

pub fn decodeEip4844Envelope(
    allocator: std.mem.Allocator,
    raw: []const u8,
) TransactionEncodingError!primitives.Transaction.Eip4844Transaction {
    const wrapper = try decodeBlobNetworkWrapper(raw);
    const fields = if (wrapper) |w| blk: {
        var idx: usize = 0;
        const tx_item = try parseRlpItem(w.tx_payload, &idx);
        break :blk try decodeRlpPayloadFields(14, try rlpItemList(tx_item));
    } else try decodeTypedPayloadFields(14, raw, 0x03);
    const access_list = try rlpItemToTransactionAccessList(allocator, fields[8]);
    errdefer freeTransactionAccessList(allocator, access_list);
    const blob_hashes = try rlpItemToBlobVersionedHashes(allocator, fields[10]);
    errdefer allocator.free(blob_hashes);
    if (wrapper) |w| try validateWrapperCommitments(w, blob_hashes);
    const y_parity = try rlpStringToU8(try rlpItemString(fields[11]));
    if (y_parity > 1) return error.InvalidSignatureV;
    const to = try rlpStringToAddress(try rlpItemString(fields[5]));

    return .{
        .chain_id = try rlpStringToU64(try rlpItemString(fields[0])),
        .nonce = try rlpStringToU64(try rlpItemString(fields[1])),
        .max_priority_fee_per_gas = try rlpStringToU256(try rlpItemString(fields[2])),
        .max_fee_per_gas = try rlpStringToU256(try rlpItemString(fields[3])),
        .gas_limit = try rlpStringToU64(try rlpItemString(fields[4])),
        .to = to,
        .value = try rlpStringToU256(try rlpItemString(fields[6])),
        .data = try rlpItemString(fields[7]),
        .access_list = access_list,
        .max_fee_per_blob_gas = try rlpStringToU256(try rlpItemString(fields[9])),
        .blob_versioned_hashes = blob_hashes,
        .y_parity = y_parity,
        .r = try rlpStringToFixed32(try rlpItemString(fields[12])),
        .s = try rlpStringToFixed32(try rlpItemString(fields[13])),
    };
}

pub fn decodeEip7702Envelope(
    allocator: std.mem.Allocator,
    raw: []const u8,
) TransactionEncodingError!primitives.Transaction.Eip7702Transaction {
    const fields = try decodeTypedPayloadFields(13, raw, 0x04);
    const access_list = try rlpItemToTransactionAccessList(allocator, fields[8]);
    errdefer freeTransactionAccessList(allocator, access_list);
    const authorization_list = try rlpItemToAuthorizationList(allocator, fields[9]);
    errdefer allocator.free(authorization_list);
    const y_parity = try rlpStringToU8(try rlpItemString(fields[10]));
    if (y_parity > 1) return error.InvalidSignatureV;

    return .{
        .chain_id = try rlpStringToU64(try rlpItemString(fields[0])),
        .nonce = try rlpStringToU64(try rlpItemString(fields[1])),
        .max_priority_fee_per_gas = try rlpStringToU256(try rlpItemString(fields[2])),
        .max_fee_per_gas = try rlpStringToU256(try rlpItemString(fields[3])),
        .gas_limit = try rlpStringToU64(try rlpItemString(fields[4])),
        .to = try rlpStringToAddress(try rlpItemString(fields[5])),
        .value = try rlpStringToU256(try rlpItemString(fields[6])),
        .data = try rlpItemString(fields[7]),
        .access_list = access_list,
        .authorization_list = authorization_list,
        .y_parity = y_parity,
        .r = try rlpStringToFixed32(try rlpItemString(fields[11])),
        .s = try rlpStringToFixed32(try rlpItemString(fields[12])),
    };
}

pub fn legacyChainId(tx: primitives.Transaction.LegacyTransaction) ?u64 {
    if (tx.v >= 35) return (tx.v - 35) / 2;
    return null;
}

/// Stack-buffered Keccak-256 hasher that routes payloads <= 1 KiB (almost all
/// signed transactions) through hardware-accelerated `primitives.Hash.keccak256`
/// (ARM64 SHA3) and falls back seamlessly to streaming Keccak-256 for large txs.
const FastKeccak = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    fallback: ?std.crypto.hash.sha3.Keccak256 = null,

    inline fn update(self: *FastKeccak, data: []const u8) void {
        if (self.fallback) |*fb| {
            fb.update(data);
            return;
        }
        if (self.len + data.len <= self.buf.len) {
            @memcpy(self.buf[self.len .. self.len + data.len], data);
            self.len += data.len;
            return;
        }
        var fb = std.crypto.hash.sha3.Keccak256.init(.{});
        fb.update(self.buf[0..self.len]);
        fb.update(data);
        self.fallback = fb;
    }

    inline fn final(self: *FastKeccak, out: *[32]u8) void {
        if (self.fallback) |*fb| {
            fb.final(out);
            return;
        }
        if (comptime crypto.keccak_arm64.has_arm64_sha3) {
            out.* = primitives.Hash.keccak256(self.buf[0..self.len]);
        } else {
            out.* = fast_keccak.hashScalar(self.buf[0..self.len]);
        }
    }
};

fn hashRlpHeader(hasher: *FastKeccak, base: u8, payload_len: usize) void {
    var buf: [1 + @sizeOf(usize)]u8 = undefined;
    var offset: usize = 0;
    writeRlpHeader(&buf, &offset, base, payload_len);
    hasher.update(buf[0..offset]);
}

fn hashRlpBytes(hasher: *FastKeccak, bytes: []const u8) void {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        hasher.update(bytes);
        return;
    }
    hashRlpHeader(hasher, 0x80, bytes.len);
    hasher.update(bytes);
}

fn hashRlpUint(comptime T: type, hasher: *FastKeccak, value: T) void {
    var buf: [1 + @sizeOf(T)]u8 = undefined;
    var offset: usize = 0;
    writeRlpUint(T, &buf, &offset, value);
    hasher.update(buf[0..offset]);
}

fn rlpAccessListPayloadLen(access_list: []const primitives.Transaction.AccessListItem) usize {
    var payload_len: usize = 0;
    for (access_list) |entry| {
        const keys_payload_len = entry.storage_keys.len * 33;
        const entry_payload_len = 21 + rlpHeaderLen(keys_payload_len) + keys_payload_len;
        payload_len += rlpHeaderLen(entry_payload_len) + entry_payload_len;
    }
    return payload_len;
}

fn hashRlpAccessList(
    hasher: *FastKeccak,
    access_list: []const primitives.Transaction.AccessListItem,
    payload_len: usize,
) void {
    hashRlpHeader(hasher, 0xc0, payload_len);
    for (access_list) |entry| {
        const keys_payload_len = entry.storage_keys.len * 33;
        const entry_payload_len = 21 + rlpHeaderLen(keys_payload_len) + keys_payload_len;
        hashRlpHeader(hasher, 0xc0, entry_payload_len);
        hashRlpBytes(hasher, &entry.address.bytes);
        hashRlpHeader(hasher, 0xc0, keys_payload_len);
        for (entry.storage_keys) |slot_key| {
            hashRlpBytes(hasher, &slot_key);
        }
    }
}

fn rlpAuthorizationTuplePayloadLen(auth: primitives.Authorization.Authorization) usize {
    return rlpUintLen(@TypeOf(auth.chain_id), auth.chain_id) +
        21 +
        rlpUintLen(u64, auth.nonce) +
        rlpUintLen(@TypeOf(auth.v), auth.v) +
        rlpBytesLen(trimLeadingZeros(&auth.r)) +
        rlpBytesLen(trimLeadingZeros(&auth.s));
}

fn rlpAuthorizationListPayloadLen(auth_list: []const primitives.Authorization.Authorization) usize {
    var payload_len: usize = 0;
    for (auth_list) |auth| {
        const tuple_payload_len = rlpAuthorizationTuplePayloadLen(auth);
        payload_len += rlpHeaderLen(tuple_payload_len) + tuple_payload_len;
    }
    return payload_len;
}

fn hashRlpAuthorizationList(
    hasher: *FastKeccak,
    auth_list: []const primitives.Authorization.Authorization,
    payload_len: usize,
) void {
    hashRlpHeader(hasher, 0xc0, payload_len);
    for (auth_list) |auth| {
        const tuple_payload_len = rlpAuthorizationTuplePayloadLen(auth);
        hashRlpHeader(hasher, 0xc0, tuple_payload_len);
        hashRlpUint(@TypeOf(auth.chain_id), hasher, auth.chain_id);
        hashRlpBytes(hasher, &auth.address.bytes);
        hashRlpUint(u64, hasher, auth.nonce);
        hashRlpUint(@TypeOf(auth.v), hasher, auth.v);
        hashRlpBytes(hasher, trimLeadingZeros(&auth.r));
        hashRlpBytes(hasher, trimLeadingZeros(&auth.s));
    }
}

fn legacySigningHashForChainId(
    tx: primitives.Transaction.LegacyTransaction,
    chain_id: ?u64,
) [32]u8 {
    const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
    var payload_len =
        rlpUintLen(u64, tx.nonce) +
        rlpUintLen(u256, tx.gas_price) +
        rlpUintLen(u64, tx.gas_limit) +
        rlpBytesLen(to_slice) +
        rlpUintLen(u256, tx.value) +
        rlpBytesLen(tx.data);
    if (chain_id) |id| {
        payload_len += rlpUintLen(u64, id) + 2;
    }

    var hasher = FastKeccak{};
    hashRlpHeader(&hasher, 0xc0, payload_len);
    hashRlpUint(u64, &hasher, tx.nonce);
    hashRlpUint(u256, &hasher, tx.gas_price);
    hashRlpUint(u64, &hasher, tx.gas_limit);
    hashRlpBytes(&hasher, to_slice);
    hashRlpUint(u256, &hasher, tx.value);
    hashRlpBytes(&hasher, tx.data);
    if (chain_id) |id| {
        hashRlpUint(u64, &hasher, id);
        hasher.update(&.{ 0x80, 0x80 });
    }

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn legacySigningHash(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
) ![32]u8 {
    _ = allocator;
    return legacySigningHashForChainId(tx, legacyChainId(tx));
}

pub fn recoverLegacySender(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
) !primitives.Address {
    return recoverLegacySenderForFork(allocator, tx, .SPURIOUS_DRAGON);
}

/// Fork-aware legacy sender recovery. See `recoverEnvelopeSenderForFork`.
///
/// EIP-155 replay protection (`v >= 35`) activates at Spurious Dragon. Before
/// it only `v == 27` and `v == 28` are valid, so a protected signature is
/// `error.InvalidSignatureV` on Frontier and Homestead.
pub fn recoverLegacySenderForFork(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
    fork: primitives.Hardfork,
) !primitives.Address {
    return recoverEnvelopeSenderForFork(allocator, .{ .legacy = tx }, fork);
}

/// Recovers the sender under Spurious Dragon and later rules: EIP-2 low-s
/// enforcement and EIP-155 protected legacy signatures. Use
/// `recoverEnvelopeSenderForFork` when executing Frontier or Homestead blocks.
pub fn recoverEnvelopeSender(
    allocator: std.mem.Allocator,
    decoded: DecodedEnvelope,
) !primitives.Address {
    return recoverEnvelopeSenderForFork(allocator, decoded, .SPURIOUS_DRAGON);
}

/// Fork-aware sender recovery. From Homestead, EIP-2 rejects signatures with
/// `s > secp256k1n / 2`. Frontier accepted any `s` in `[1, secp256k1n - 1]`,
/// so Frontier transactions with a high `s` must still recover. From Spurious
/// Dragon, EIP-155 legacy signatures (`v >= 35`) are valid; before it they
/// are `error.InvalidSignatureV`.
pub fn recoverEnvelopeSenderForFork(
    allocator: std.mem.Allocator,
    decoded: DecodedEnvelope,
    fork: primitives.Hardfork,
) !primitives.Address {
    _ = allocator;
    const signature = try envelopeSignature(decoded, fork);
    return precompiles.secp256k1_c.recoverAddress(
        &signature.hash,
        &signature.r,
        &signature.s,
        signature.recovery_id,
        signature.allow_high_s,
    );
}

/// The signature that `recoverEnvelopeSenderForFork` recovers, for callers that
/// recover several at once with `secp256k1_c.recoverAddresses`.

pub const SigningPreimage = struct {
    preimage: ?[]const u8,
    fallback_hash: [32]u8 = undefined,
    r: [32]u8,
    s: [32]u8,
    recovery_id: u8,
    allow_high_s: bool,
};

fn buildLegacySigningHasher(tx: primitives.Transaction.LegacyTransaction, chain_id: ?u64) FastKeccak {
    var hasher = FastKeccak{};
    const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
    var payload_len: usize =
        rlpUintLen(u64, tx.nonce) +
        rlpUintLen(u256, tx.gas_price) +
        rlpUintLen(u64, tx.gas_limit) +
        rlpBytesLen(to_slice) +
        rlpUintLen(u256, tx.value) +
        rlpBytesLen(tx.data);
    if (chain_id) |cid| {
        payload_len += rlpUintLen(u64, cid) + 2;
    }
    hashRlpHeader(&hasher, 0xc0, payload_len);
    hashRlpUint(u64, &hasher, tx.nonce);
    hashRlpUint(u256, &hasher, tx.gas_price);
    hashRlpUint(u64, &hasher, tx.gas_limit);
    hashRlpBytes(&hasher, to_slice);
    hashRlpUint(u256, &hasher, tx.value);
    hashRlpBytes(&hasher, tx.data);
    if (chain_id) |cid| {
        hashRlpUint(u64, &hasher, cid);
        hashRlpBytes(&hasher, &.{});
        hashRlpBytes(&hasher, &.{});
    }
    return hasher;
}

fn buildTypedSigningHasher(comptime tx_type: u8, tx: anytype) FastKeccak {
    var hasher = FastKeccak{};
    const type_prefix = [_]u8{tx_type};
    hasher.update(&type_prefix);

    const access_payload_len = rlpAccessListPayloadLen(tx.access_list);
    const access_len = rlpHeaderLen(access_payload_len) + access_payload_len;

    switch (tx_type) {
        0x01 => {
            const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.gas_price) +
                rlpUintLen(u64, tx.gas_limit) +
                rlpBytesLen(to_slice) +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.gas_price);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, to_slice);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
        },
        0x02 => {
            const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.max_priority_fee_per_gas) +
                rlpUintLen(u256, tx.max_fee_per_gas) +
                rlpUintLen(u64, tx.gas_limit) +
                rlpBytesLen(to_slice) +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.max_priority_fee_per_gas);
            hashRlpUint(u256, &hasher, tx.max_fee_per_gas);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, to_slice);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
        },
        0x03 => {
            const hashes_payload_len = tx.blob_versioned_hashes.len * 33;
            const hashes_len = rlpHeaderLen(hashes_payload_len) + hashes_payload_len;
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.max_priority_fee_per_gas) +
                rlpUintLen(u256, tx.max_fee_per_gas) +
                rlpUintLen(u64, tx.gas_limit) +
                21 +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len +
                rlpUintLen(u256, tx.max_fee_per_blob_gas) +
                hashes_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.max_priority_fee_per_gas);
            hashRlpUint(u256, &hasher, tx.max_fee_per_gas);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, &tx.to.bytes);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
            hashRlpUint(u256, &hasher, tx.max_fee_per_blob_gas);
            hashRlpHeader(&hasher, 0xc0, hashes_payload_len);
            for (tx.blob_versioned_hashes) |vh| hashRlpBytes(&hasher, &vh.bytes);
        },
        0x04 => {
            const auth_payload_len = rlpAuthorizationListPayloadLen(tx.authorization_list);
            const auth_len = rlpHeaderLen(auth_payload_len) + auth_payload_len;
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.max_priority_fee_per_gas) +
                rlpUintLen(u256, tx.max_fee_per_gas) +
                rlpUintLen(u64, tx.gas_limit) +
                21 +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len +
                auth_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.max_priority_fee_per_gas);
            hashRlpUint(u256, &hasher, tx.max_fee_per_gas);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, &tx.to.bytes);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
            hashRlpAuthorizationList(&hasher, tx.authorization_list, auth_payload_len);
        },
        else => @compileError("unsupported typed transaction type"),
    }
    return hasher;
}

/// Serializes the signing RLP preimage into `buf` for 4-way SIMD Keccak batching.
/// Falls back seamlessly to `fallback_hash` for payloads > 1 KiB.
pub fn envelopeSigningPreimage(
    decoded: DecodedEnvelope,
    fork: primitives.Hardfork,
    buf: *[1024]u8,
) !SigningPreimage {
    var hasher: FastKeccak = undefined;
    var recovery_id: u8 = undefined;
    var r: [32]u8 = undefined;
    var s: [32]u8 = undefined;
    switch (decoded) {
        .legacy => |tx| {
            if (!legacyVIsValidForFork(tx.v, fork)) return error.InvalidSignatureV;
            hasher = buildLegacySigningHasher(tx, legacyChainId(tx));
            recovery_id = legacyRecoveryId(tx.v);
            r = tx.r;
            s = tx.s;
        },
        .eip2930 => |tx| {
            hasher = buildTypedSigningHasher(0x01, tx);
            recovery_id = tx.y_parity;
            r = tx.r;
            s = tx.s;
        },
        .eip1559 => |tx| {
            hasher = buildTypedSigningHasher(0x02, tx);
            recovery_id = tx.y_parity;
            r = tx.r;
            s = tx.s;
        },
        .eip4844 => |tx| {
            hasher = buildTypedSigningHasher(0x03, tx);
            recovery_id = tx.y_parity;
            r = tx.r;
            s = tx.s;
        },
        .eip7702 => |tx| {
            hasher = buildTypedSigningHasher(0x04, tx);
            recovery_id = tx.y_parity;
            r = tx.r;
            s = tx.s;
        },
    }
    if (recovery_id > 1) return error.InvalidRecoveryId;
    if (hasher.fallback) |*fb| {
        var fh: [32]u8 = undefined;
        fb.final(&fh);
        return .{
            .preimage = null,
            .fallback_hash = fh,
            .r = r,
            .s = s,
            .recovery_id = recovery_id,
            .allow_high_s = !fork.isAtLeast(.HOMESTEAD),
        };
    }
    @memcpy(buf[0..hasher.len], hasher.buf[0..hasher.len]);
    return .{
        .preimage = buf[0..hasher.len],
        .r = r,
        .s = s,
        .recovery_id = recovery_id,
        .allow_high_s = !fork.isAtLeast(.HOMESTEAD),
    };
}

pub fn envelopeSignature(
    decoded: DecodedEnvelope,
    fork: primitives.Hardfork,
) !precompiles.secp256k1_c.Signature {
    const hash, const recovery_id, const r, const s = switch (decoded) {
        .legacy => |tx| blk: {
            if (!legacyVIsValidForFork(tx.v, fork)) return error.InvalidSignatureV;
            break :blk .{ legacySigningHashForChainId(tx, legacyChainId(tx)), legacyRecoveryId(tx.v), tx.r, tx.s };
        },
        .eip2930 => |tx| .{ try typedSigningHash(0x01, tx), tx.y_parity, tx.r, tx.s },
        .eip1559 => |tx| .{ try typedSigningHash(0x02, tx), tx.y_parity, tx.r, tx.s },
        .eip4844 => |tx| .{ try typedSigningHash(0x03, tx), tx.y_parity, tx.r, tx.s },
        .eip7702 => |tx| .{ try typedSigningHash(0x04, tx), tx.y_parity, tx.r, tx.s },
    };
    if (recovery_id > 1) return error.InvalidRecoveryId;
    // EIP-2 (Homestead): s <= n / 2. Frontier: any r and s in [1, n - 1].
    return .{
        .hash = hash,
        .r = r,
        .s = s,
        .recovery_id = recovery_id,
        .allow_high_s = !fork.isAtLeast(.HOMESTEAD),
    };
}

fn typedSigningHash(
    comptime tx_type: u8,
    tx: anytype,
) ![32]u8 {
    var hasher = FastKeccak{};
    const type_prefix = [_]u8{tx_type};
    hasher.update(&type_prefix);

    const access_payload_len = rlpAccessListPayloadLen(tx.access_list);
    const access_len = rlpHeaderLen(access_payload_len) + access_payload_len;

    switch (tx_type) {
        0x01 => {
            const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.gas_price) +
                rlpUintLen(u64, tx.gas_limit) +
                rlpBytesLen(to_slice) +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.gas_price);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, to_slice);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
        },
        0x02 => {
            const to_slice: []const u8 = if (tx.to) |*to| &to.bytes else &.{};
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.max_priority_fee_per_gas) +
                rlpUintLen(u256, tx.max_fee_per_gas) +
                rlpUintLen(u64, tx.gas_limit) +
                rlpBytesLen(to_slice) +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.max_priority_fee_per_gas);
            hashRlpUint(u256, &hasher, tx.max_fee_per_gas);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, to_slice);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
        },
        0x03 => {
            const hashes_payload_len = tx.blob_versioned_hashes.len * 33;
            const hashes_len = rlpHeaderLen(hashes_payload_len) + hashes_payload_len;
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.max_priority_fee_per_gas) +
                rlpUintLen(u256, tx.max_fee_per_gas) +
                rlpUintLen(u64, tx.gas_limit) +
                21 +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len +
                rlpUintLen(u256, tx.max_fee_per_blob_gas) +
                hashes_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.max_priority_fee_per_gas);
            hashRlpUint(u256, &hasher, tx.max_fee_per_gas);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, &tx.to.bytes);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
            hashRlpUint(u256, &hasher, tx.max_fee_per_blob_gas);
            hashRlpHeader(&hasher, 0xc0, hashes_payload_len);
            for (tx.blob_versioned_hashes) |vh| {
                hashRlpBytes(&hasher, &vh.bytes);
            }
        },
        0x04 => {
            const auth_payload_len = rlpAuthorizationListPayloadLen(tx.authorization_list);
            const auth_len = rlpHeaderLen(auth_payload_len) + auth_payload_len;
            const payload_len =
                rlpUintLen(u64, tx.chain_id) +
                rlpUintLen(u64, tx.nonce) +
                rlpUintLen(u256, tx.max_priority_fee_per_gas) +
                rlpUintLen(u256, tx.max_fee_per_gas) +
                rlpUintLen(u64, tx.gas_limit) +
                21 +
                rlpUintLen(u256, tx.value) +
                rlpBytesLen(tx.data) +
                access_len +
                auth_len;
            hashRlpHeader(&hasher, 0xc0, payload_len);
            hashRlpUint(u64, &hasher, tx.chain_id);
            hashRlpUint(u64, &hasher, tx.nonce);
            hashRlpUint(u256, &hasher, tx.max_priority_fee_per_gas);
            hashRlpUint(u256, &hasher, tx.max_fee_per_gas);
            hashRlpUint(u64, &hasher, tx.gas_limit);
            hashRlpBytes(&hasher, &tx.to.bytes);
            hashRlpUint(u256, &hasher, tx.value);
            hashRlpBytes(&hasher, tx.data);
            hashRlpAccessList(&hasher, tx.access_list, access_payload_len);
            hashRlpAuthorizationList(&hasher, tx.authorization_list, auth_payload_len);
        },
        else => @compileError("unsupported typed transaction type"),
    }

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn transactionHash(raw: []const u8) [32]u8 {
    if (comptime crypto.keccak_arm64.has_arm64_sha3) return primitives.Hash.keccak256(raw);
    return fast_keccak.hashScalar(raw);
}

pub fn bytes32ToU256(bytes: [32]u8) u256 {
    return std.mem.readInt(u256, &bytes, .big);
}

pub fn legacyRecoveryId(v: u64) u8 {
    if (v >= 35) return @intCast((v - 35) % 2);
    if (v == 27 or v == 28) return @intCast(v - 27);
    return @intCast(v % 2);
}

fn legacyVIsValid(v: u64) bool {
    return v == 27 or v == 28 or v >= 35;
}

/// `legacyVIsValid` under `fork`: EIP-155 `v >= 35` needs Spurious Dragon.
fn legacyVIsValidForFork(v: u64, fork: primitives.Hardfork) bool {
    if (v >= 35) return fork.isAtLeast(.SPURIOUS_DRAGON);
    return v == 27 or v == 28;
}

// Keep the single-byte and short-string paths inline in fixed-field decoders.
// Long strings and lists share a helper so unrolling does not duplicate them.
inline fn parseRlpItem(input: []const u8, index: *usize) TransactionEncodingError!RlpItem {
    if (index.* >= input.len) return error.InputTooShort;

    const prefix = input[index.*];
    index.* += 1;

    if (prefix <= 0x7f) {
        return .{ .string = input[index.* - 1 .. index.*] };
    }

    if (prefix <= 0xb7) {
        const len: usize = prefix - 0x80;
        const start = index.*;
        const end = try checkedEnd(input, start, len);
        if (len == 1 and input[start] < 0x80) return error.NonCanonicalSize;
        index.* = end;
        return .{ .string = input[start..end] };
    }

    return parseLongStringOrList(input, index, prefix);
}

fn parseLongStringOrList(input: []const u8, index: *usize, prefix: u8) TransactionEncodingError!RlpItem {
    if (prefix <= 0xbf) {
        const len_of_len: usize = prefix - 0xb7;
        const len = try readLongLength(input, index, len_of_len);
        if (len < 56) return error.NonCanonicalSize;
        const start = index.*;
        const end = try checkedEnd(input, start, len);
        index.* = end;
        return .{ .string = input[start..end] };
    }

    if (prefix <= 0xf7) {
        const len: usize = prefix - 0xc0;
        const start = index.*;
        const end = try checkedEnd(input, start, len);
        index.* = end;
        return .{ .list = input[start..end] };
    }

    const len_of_len: usize = prefix - 0xf7;
    const len = try readLongLength(input, index, len_of_len);
    if (len < 56) return error.NonCanonicalSize;
    const start = index.*;
    const end = try checkedEnd(input, start, len);
    index.* = end;
    return .{ .list = input[start..end] };
}

fn decodeTypedPayloadFields(
    comptime field_count: usize,
    raw: []const u8,
    expected_type: u8,
) TransactionEncodingError![field_count]RlpItem {
    const payload = try decodeTypedPayload(raw, expected_type);

    return decodeRlpPayloadFields(field_count, payload);
}

fn decodeTypedPayload(
    raw: []const u8,
    expected_type: u8,
) TransactionEncodingError![]const u8 {
    if (raw.len < 2) return error.InputTooShort;
    if (raw[0] != expected_type) return error.InvalidTransactionType;

    var index: usize = 1;
    const top = try parseRlpItem(raw, &index);
    if (index != raw.len) return error.InvalidRemainder;
    const payload = switch (top) {
        .list => |items| items,
        .string => return error.UnexpectedInput,
    };
    return payload;
}

fn rlpItemString(item: RlpItem) TransactionEncodingError![]const u8 {
    return switch (item) {
        .string => |bytes| bytes,
        .list => error.UnexpectedInput,
    };
}

fn rlpItemList(item: RlpItem) TransactionEncodingError![]const u8 {
    return switch (item) {
        .list => |payload| payload,
        .string => error.UnexpectedInput,
    };
}

fn rlpItemToTransactionAccessList(
    allocator: std.mem.Allocator,
    item: RlpItem,
) TransactionEncodingError![]primitives.Transaction.AccessListItem {
    const payload = try rlpItemList(item);
    var entries = std.ArrayList(primitives.Transaction.AccessListItem){};
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.storage_keys);
        }
        entries.deinit(allocator);
    }

    var index: usize = 0;
    while (index < payload.len) {
        const entry_payload = try rlpItemList(try parseRlpItem(payload, &index));
        var entry_index: usize = 0;
        const address = try rlpStringToAddress(try rlpItemString(try parseRlpItem(entry_payload, &entry_index)));
        const keys_payload = try rlpItemList(try parseRlpItem(entry_payload, &entry_index));
        if (entry_index != entry_payload.len) return error.InvalidLength;

        const owned_keys = try decodeHashList([32]u8, allocator, keys_payload);
        errdefer allocator.free(owned_keys);
        try entries.append(allocator, .{
            .address = address,
            .storage_keys = owned_keys,
        });
    }

    return entries.toOwnedSlice(allocator);
}

fn freeTransactionAccessList(
    allocator: std.mem.Allocator,
    access_list: []const primitives.Transaction.AccessListItem,
) void {
    for (access_list) |entry| {
        allocator.free(entry.storage_keys);
    }
    allocator.free(access_list);
}

fn rlpItemToBlobVersionedHashes(
    allocator: std.mem.Allocator,
    item: RlpItem,
) TransactionEncodingError![]primitives.Blob.VersionedHash {
    return decodeHashList(primitives.Blob.VersionedHash, allocator, try rlpItemList(item));
}

/// Storage keys and blob hashes are each encoded as 0xa0 and 32 bytes.
/// Check framing before allocation and use the RLP parser for the first
/// malformed item to preserve its exact error, including a truncated tail.
fn decodeHashList(
    comptime T: type,
    allocator: std.mem.Allocator,
    payload: []const u8,
) TransactionEncodingError![]T {
    if (payload.len == 0) return &.{};
    var index: usize = 0;
    while (index < payload.len) : (index += 33) {
        if (payload[index] != 0xa0 or payload.len - index < 33) {
            _ = try rlpItemString(try parseRlpItem(payload, &index));
            return error.InvalidLength;
        }
    }

    const hashes = try allocator.alloc(T, payload.len / 33);
    for (hashes, 0..) |*hash, i| {
        const bytes = payload[i * 33 + 1 ..][0..32].*;
        hash.* = if (T == [32]u8) bytes else .{ .bytes = bytes };
    }
    return hashes;
}

fn rlpItemToAuthorizationList(
    allocator: std.mem.Allocator,
    item: RlpItem,
) TransactionEncodingError![]primitives.Authorization.Authorization {
    const payload = try rlpItemList(item);
    var authorizations = std.ArrayList(primitives.Authorization.Authorization){};
    errdefer authorizations.deinit(allocator);

    var index: usize = 0;
    while (index < payload.len) {
        const auth_payload = try rlpItemList(try parseRlpItem(payload, &index));
        const fields = try decodeRlpPayloadFields(6, auth_payload);
        const y_parity = try rlpStringToU8(try rlpItemString(fields[3]));
        try authorizations.append(allocator, .{
            // EIP-7702 bounds the tuple's chain_id by 2^256, not 2^64. A
            // value this chain cannot match skips the tuple during
            // execution; it does not invalidate the transaction.
            .chain_id = try rlpStringToU256(try rlpItemString(fields[0])),
            .address = try rlpStringToAddress(try rlpItemString(fields[1])),
            .nonce = try rlpStringToU64(try rlpItemString(fields[2])),
            .v = y_parity,
            .r = try rlpStringToFixed32(try rlpItemString(fields[4])),
            .s = try rlpStringToFixed32(try rlpItemString(fields[5])),
        });
    }
    return authorizations.toOwnedSlice(allocator);
}

fn decodeRlpPayloadFields(
    comptime field_count: usize,
    payload: []const u8,
) TransactionEncodingError![field_count]RlpItem {
    var payload_index: usize = 0;
    var fields: [field_count]RlpItem = undefined;
    inline for (&fields) |*field| {
        field.* = try parseRlpItem(payload, &payload_index);
    }
    if (payload_index != payload.len) return error.InvalidLength;
    return fields;
}

fn checkedEnd(input: []const u8, start: usize, len: usize) TransactionEncodingError!usize {
    const end = std.math.add(usize, start, len) catch return error.InputTooLong;
    if (end > input.len) return error.InputTooShort;
    return end;
}

fn readLongLength(
    input: []const u8,
    index: *usize,
    len_of_len: usize,
) TransactionEncodingError!usize {
    if (len_of_len == 0) return error.InvalidLength;
    const start = index.*;
    const end = try checkedEnd(input, start, len_of_len);
    if (input[start] == 0) return error.LeadingZeros;

    var len: usize = 0;
    for (input[start..end]) |byte| {
        len = std.math.mul(usize, len, 256) catch return error.InputTooLong;
        len = std.math.add(usize, len, byte) catch return error.InputTooLong;
    }
    index.* = end;
    return len;
}

fn rlpStringToU64(bytes: []const u8) TransactionEncodingError!u64 {
    if (bytes.len > 8) return error.InvalidLength;
    if (bytes.len == 0) return 0;
    if (bytes[0] == 0) return error.NonCanonicalInteger;
    return std.mem.readVarInt(u64, bytes, .big);
}

fn rlpStringToU8(bytes: []const u8) TransactionEncodingError!u8 {
    const value = try rlpStringToU64(bytes);
    return std.math.cast(u8, value) orelse error.InvalidLength;
}

fn rlpStringToU256(bytes: []const u8) TransactionEncodingError!u256 {
    if (bytes.len <= 8) return try rlpStringToU64(bytes);
    const padded = try rlpStringToFixed32(bytes);
    return std.mem.readInt(u256, &padded, .big);
}

fn rlpStringToFixed32(bytes: []const u8) TransactionEncodingError![32]u8 {
    if (bytes.len > 32) return error.InvalidLength;
    if (bytes.len == 1 and bytes[0] == 0) return error.NonCanonicalInteger;
    if (bytes.len > 1 and bytes[0] == 0) return error.NonCanonicalInteger;
    var out: [32]u8 = [_]u8{0} ** 32;
    @memcpy(out[32 - bytes.len ..], bytes);
    return out;
}

fn rlpStringToOptionalAddress(bytes: []const u8) TransactionEncodingError!?primitives.Address {
    if (bytes.len == 0) return null;
    return try rlpStringToAddress(bytes);
}

fn rlpStringToAddress(bytes: []const u8) TransactionEncodingError!primitives.Address {
    if (bytes.len != 20) return error.InvalidLength;
    return .{ .bytes = bytes[0..20].* };
}

fn encodeRlpListFromEncodedFields(
    allocator: std.mem.Allocator,
    fields: []const []const u8,
) ![]u8 {
    var total_len: usize = 0;
    for (fields) |field| {
        total_len = std.math.add(usize, total_len, field.len) catch return error.RlpPayloadTooLarge;
    }

    var result = std.ArrayList(u8){};
    defer result.deinit(allocator);

    if (total_len < 56) {
        try result.append(allocator, 0xc0 + @as(u8, @intCast(total_len)));
    } else {
        const len_bytes = try primitives.Rlp.encodeLength(allocator, total_len);
        defer allocator.free(len_bytes);
        try result.append(allocator, 0xf7 + @as(u8, @intCast(len_bytes.len)));
        try result.appendSlice(allocator, len_bytes);
    }

    for (fields) |field| {
        try result.appendSlice(allocator, field);
    }

    return try result.toOwnedSlice(allocator);
}

test "fixed RLP fields advance across short and long string and list boundaries" {
    const bytes = [_]u8{0x42} ** 56;
    const payload = "\x7f\x81\x80\xb7" ++ bytes[0..55] ++ "\xb8\x38" ++ bytes ++ "\xf7" ++ bytes[0..55] ++ "\xf8\x38" ++ bytes;
    const fields = try decodeRlpPayloadFields(6, payload);
    try std.testing.expectEqualSlices(u8, "\x7f", try rlpItemString(fields[0]));
    try std.testing.expectEqualSlices(u8, "\x80", try rlpItemString(fields[1]));
    try std.testing.expectEqualSlices(u8, bytes[0..55], try rlpItemString(fields[2]));
    try std.testing.expectEqualSlices(u8, &bytes, try rlpItemString(fields[3]));
    try std.testing.expectEqualSlices(u8, bytes[0..55], try rlpItemList(fields[4]));
    try std.testing.expectEqualSlices(u8, &bytes, try rlpItemList(fields[5]));
    try std.testing.expectError(error.InvalidLength, decodeRlpPayloadFields(5, payload));
    try std.testing.expectError(error.InputTooShort, decodeRlpPayloadFields(6, payload[0 .. payload.len - 1]));
    try std.testing.expectError(error.NonCanonicalSize, decodeRlpPayloadFields(2, "\x01\xb8\x37" ++ bytes[0..55]));
}

test "legacy envelope encodes signature scalars canonically" {
    const data = [_]u8{ 0xaa, 0xbb };
    var r = [_]u8{0} ** 32;
    var s = [_]u8{0} ** 32;
    r[31] = 0x01;
    s[31] = 0x80;

    const tx = primitives.Transaction.LegacyTransaction{
        .nonce = 1,
        .gas_price = 2,
        .gas_limit = 21_000,
        .to = primitives.Address{ .bytes = [_]u8{0x11} ** 20 },
        .value = 3,
        .data = &data,
        .v = 37,
        .r = r,
        .s = s,
    };

    const encoded = try encodeLegacyTransactionEnvelope(std.testing.allocator, tx);
    defer std.testing.allocator.free(encoded);

    const expected = [_]u8{
        0xe2, 0x01, 0x02, 0x82, 0x52, 0x08, 0x94,
        0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
        0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
        0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x03,
        0x82, 0xaa, 0xbb, 0x25, 0x01, 0x81, 0x80,
    };
    try std.testing.expectEqualSlices(u8, &expected, encoded);
}

test "fixed-width RLP hash lists allocate once and retain leading zeros" {
    const first = [_]u8{0} ** 32;
    const second = [_]u8{0xff} ** 32;
    const payload = "\xa0" ++ first ++ "\xa0" ++ second;
    inline for (.{ [32]u8, primitives.Blob.VersionedHash }) |T| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
        const allocator = failing.allocator();
        const empty = try decodeHashList(T, allocator, &.{});
        defer allocator.free(empty);
        try std.testing.expectEqual(@as(usize, 0), empty.len);
        const hashes = try decodeHashList(T, allocator, payload);
        defer allocator.free(hashes);
        try std.testing.expectEqual(@as(usize, 2), hashes.len);
        try std.testing.expectEqual(first, if (T == [32]u8) hashes[0] else hashes[0].bytes);
        try std.testing.expectEqual(second, if (T == [32]u8) hashes[1] else hashes[1].bytes);
        try std.testing.expectEqual(@as(usize, 1), failing.allocations);
    }
}

test "fixed-width RLP hash lists report the first malformed item before allocating" {
    const valid = "\xa0" ++ [_]u8{0x42} ** 32;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const allocator = failing.allocator();
    try std.testing.expectError(error.InputTooShort, decodeHashList([32]u8, allocator, valid ++ "\xa0\x01"));
    try std.testing.expectError(error.NonCanonicalSize, decodeHashList([32]u8, allocator, valid ++ "\x81\x01"));
    try std.testing.expectError(error.UnexpectedInput, decodeHashList([32]u8, allocator, valid ++ "\xc0\xa0"));
    try std.testing.expectError(error.InvalidLength, decodeHashList([32]u8, allocator, valid ++ "\x80" ++ valid));
    try std.testing.expectError(error.OutOfMemory, decodeHashList([32]u8, allocator, valid));
}

test "eip4844 blob sidecars decode from network wrapper" {
    const allocator = std.testing.allocator;

    const blob = try allocator.alloc(u8, primitives.Blob.BYTES_PER_BLOB);
    defer allocator.free(blob);
    @memset(blob, 0xab);
    const commitment = [_]u8{0x11} ** 48;
    const proof = [_]u8{0x22} ** 48;
    const versioned_hash = primitives.Blob.commitmentToVersionedHash(commitment);
    const versioned_hashes = [_]primitives.Blob.VersionedHash{versioned_hash};

    const tx = primitives.Transaction.Eip4844Transaction{
        .chain_id = 1,
        .nonce = 0,
        .max_priority_fee_per_gas = 1,
        .max_fee_per_gas = 2,
        .gas_limit = 21_000,
        .to = primitives.Address{ .bytes = [_]u8{0x33} ** 20 },
        .value = 0,
        .data = &.{},
        .access_list = &.{},
        .max_fee_per_blob_gas = 3,
        .blob_versioned_hashes = &versioned_hashes,
        .y_parity = 1,
        .r = [_]u8{0x44} ** 32,
        .s = [_]u8{0x55} ** 32,
    };
    const canonical = try primitives.Transaction.encodeEip4844ForSigning(allocator, tx);
    defer allocator.free(canonical);

    const encoded_blob = try primitives.Rlp.encodeBytes(allocator, blob);
    defer allocator.free(encoded_blob);
    const encoded_commitment = try primitives.Rlp.encodeBytes(allocator, &commitment);
    defer allocator.free(encoded_commitment);
    const encoded_proof = try primitives.Rlp.encodeBytes(allocator, &proof);
    defer allocator.free(encoded_proof);

    const blob_fields = [_][]const u8{encoded_blob};
    const commitment_fields = [_][]const u8{encoded_commitment};
    const proof_fields = [_][]const u8{encoded_proof};
    const blobs = try encodeRlpListFromEncodedFields(allocator, &blob_fields);
    defer allocator.free(blobs);
    const commitments = try encodeRlpListFromEncodedFields(allocator, &commitment_fields);
    defer allocator.free(commitments);
    const proofs = try encodeRlpListFromEncodedFields(allocator, &proof_fields);
    defer allocator.free(proofs);

    const wrapper_fields = [_][]const u8{ canonical[1..], blobs, commitments, proofs };
    const wrapper_payload = try encodeRlpListFromEncodedFields(allocator, &wrapper_fields);
    defer allocator.free(wrapper_payload);
    const raw = try allocator.alloc(u8, wrapper_payload.len + 1);
    defer allocator.free(raw);
    raw[0] = 0x03;
    @memcpy(raw[1..], wrapper_payload);

    const canonical_from_wrapper = try canonicalTransactionEnvelope(allocator, raw);
    defer canonical_from_wrapper.deinit(allocator);
    try std.testing.expectEqualSlices(u8, canonical, canonical_from_wrapper.bytes);

    const wrapper = (try decodeBlobNetworkWrapper(raw)).?;
    try std.testing.expectEqual(BlobWrapperVersion.v0, wrapper.version);
    try std.testing.expect(wrapper.version.activeAt(.PRAGUE));
    try std.testing.expect(!wrapper.version.activeAt(.OSAKA));
    const tagged_sidecars = try wrapper.sidecars(allocator);
    defer allocator.free(tagged_sidecars);
    try std.testing.expectEqual(@as(usize, 1), tagged_sidecars.len);
    try std.testing.expectEqualSlices(u8, blob, tagged_sidecars[0].blob[0..]);
    try std.testing.expectEqualSlices(u8, &commitment, tagged_sidecars[0].commitment[0..]);
    try std.testing.expectEqualSlices(u8, &proof, &tagged_sidecars[0].proofs.blob);
    const reencoded_v0 = try encodeBlobNetworkEnvelope(allocator, canonical, tagged_sidecars);
    defer allocator.free(reencoded_v0);
    try std.testing.expectEqualSlices(u8, raw, reencoded_v0);

    try requireCanonicalEnvelope(canonical);
    try std.testing.expectError(error.UnexpectedInput, requireCanonicalEnvelope(raw));

    const sidecars = (try eip4844BlobSidecars(allocator, raw, &versioned_hashes)).?;
    defer allocator.free(sidecars);
    try std.testing.expectEqual(@as(usize, 1), sidecars.len);
    try std.testing.expectEqualSlices(u8, blob, sidecars[0].blob[0..]);
    try std.testing.expectEqualSlices(u8, &commitment, sidecars[0].commitment[0..]);
    try std.testing.expectEqualSlices(u8, &proof, sidecars[0].proof[0..]);

    // EIP-7594 PeerDAS v1 network wrapper: 5-item list with version=1 and 128 cell proofs/blob.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    var cell_fields = [_][]const u8{encoded_proof} ** CELLS_PER_EXT_BLOB;
    const last_proof = [_]u8{0x88} ** 48;
    cell_fields[127] = try primitives.Rlp.encodeBytes(temp, &last_proof);
    const cells = try encodeRlpListFromEncodedFields(temp, &cell_fields);
    const v1_payload = try encodeRlpListFromEncodedFields(temp, &.{ canonical[1..], &.{1}, blobs, commitments, cells });
    const v1_raw = try std.mem.concat(temp, u8, &.{ &.{0x03}, v1_payload });

    const v1_view = (try decodeBlobNetworkWrapper(v1_raw)).?;
    try std.testing.expectEqual(BlobWrapperVersion.v1, v1_view.version);
    try std.testing.expect(v1_view.version.activeAt(.OSAKA));
    try std.testing.expect(!v1_view.version.activeAt(.PRAGUE));
    try std.testing.expectEqual(@as(?[]const primitives.Blob.BlobSidecar, null), try eip4844BlobSidecars(allocator, v1_raw, &versioned_hashes));
    const v1_sidecars = try v1_view.sidecars(allocator);
    defer allocator.free(v1_sidecars);
    try std.testing.expectEqual(@as(usize, 1), v1_sidecars.len);
    try std.testing.expectEqualSlices(u8, &last_proof, &v1_sidecars[0].proofs.cells[127]);
    const reencoded_v1 = try encodeBlobNetworkEnvelope(allocator, canonical, v1_sidecars);
    defer allocator.free(reencoded_v1);
    try std.testing.expectEqualSlices(u8, v1_raw, reencoded_v1);
    try std.testing.expectError(error.UnexpectedInput, requireCanonicalEnvelope(v1_raw));

    const bare = try canonicalTransactionEnvelope(allocator, v1_raw);
    defer bare.deinit(allocator);
    try std.testing.expectEqualSlices(u8, canonical, bare.bytes);
    try std.testing.expectEqual(transactionHash(canonical), transactionHash(bare.bytes));
    const v1_tx = try decodeEnvelope(allocator, v1_raw);
    defer v1_tx.deinit(allocator);
    try std.testing.expectEqual(tx.nonce, v1_tx.eip4844.nonce);

    // Unsupported version encodings must fail with UnsupportedBlobWrapperVersion (or NonCanonicalSize).
    const bad_versions = [_][]const u8{ &.{0x80}, &.{0x02}, &.{ 0x82, 0x01, 0x01 } };
    for (bad_versions) |bad_ver| {
        const bad_payload = try encodeRlpListFromEncodedFields(temp, &.{ canonical[1..], bad_ver, blobs, commitments, cells });
        const bad_raw = try std.mem.concat(temp, u8, &.{ &.{0x03}, bad_payload });
        try std.testing.expectError(error.UnsupportedBlobWrapperVersion, decodeBlobNetworkWrapper(bad_raw));
    }

    // Malformed wrappers across counts, widths, commitment hash mismatch, and list types.
    const short_cells = try encodeRlpListFromEncodedFields(temp, cell_fields[0..127]);
    const extra_cells = try encodeRlpListFromEncodedFields(temp, &(cell_fields ++ .{encoded_proof}));
    const empty_list: []const u8 = &.{0xc0};
    const wrong_commitment = try encodeRlpListFromEncodedFields(temp, &.{encoded_proof});
    const malformed_cases = [_][]const []const u8{
        &.{ canonical[1..], &.{ 0x81, 1 }, blobs, commitments, cells },
        &.{ canonical[1..], &.{1}, blobs, commitments, short_cells },
        &.{ canonical[1..], &.{1}, blobs, commitments, extra_cells },
        &.{ canonical[1..], &.{1}, commitments, commitments, cells },
        &.{ canonical[1..], &.{1}, empty_list, empty_list, empty_list },
        &.{ canonical[1..], blobs, empty_list, proofs },
        &.{ canonical[1..], blobs, wrong_commitment, proofs },
        &.{ canonical[1..], blobs, commitments, blobs },
        &.{ canonical[1..], blobs, blobs, proofs },
        &.{ canonical[1..], blobs, commitments, cells },
        &.{ canonical[1..], empty_list, commitments, proofs },
        &.{ canonical[1..], blobs, commitments, proofs, empty_list },
        &.{ canonical[1..], &.{1}, blobs, commitments, cells, empty_list },
    };
    for (malformed_cases) |fields| {
        const invalid_payload = try encodeRlpListFromEncodedFields(temp, fields);
        const invalid = try std.mem.concat(temp, u8, &.{ &.{0x03}, invalid_payload });
        if (decodeEnvelope(temp, invalid)) |_| return error.ExpectedMalformedWrapper else |_| {}
    }
}

test "legacy envelope decodes pre-eip155 and eip155 chain ids" {
    var r = [_]u8{0} ** 32;
    var s = [_]u8{0} ** 32;
    r[31] = 1;
    s[31] = 1;

    var tx = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = 1,
        .gas_limit = 21_000,
        .to = null,
        .value = 0,
        .data = &.{},
        .v = 27,
        .r = r,
        .s = s,
    };

    const pre_eip155_raw = try encodeLegacyTransactionEnvelope(std.testing.allocator, tx);
    defer std.testing.allocator.free(pre_eip155_raw);
    const pre_eip155 = try decodeLegacyEnvelope(pre_eip155_raw);
    try std.testing.expectEqual(@as(?u64, null), legacyChainId(pre_eip155));

    tx.v = 37;
    const eip155_raw = try encodeLegacyTransactionEnvelope(std.testing.allocator, tx);
    defer std.testing.allocator.free(eip155_raw);
    const eip155 = try decodeLegacyEnvelope(eip155_raw);
    try std.testing.expectEqual(@as(?u64, 1), legacyChainId(eip155));
}

test "legacy envelope rejects noncanonical rlp and invalid signature v" {
    try std.testing.expectError(error.LeadingZeros, decodeLegacyEnvelope(&[_]u8{ 0xf8, 0x00 }));

    const noncanonical_nonce = [_]u8{
        0xc9,
        0x00,
        0x01,
        0x01,
        0x80,
        0x80,
        0x80,
        0x1b,
        0x01,
        0x01,
    };
    try std.testing.expectError(error.NonCanonicalInteger, decodeLegacyEnvelope(&noncanonical_nonce));

    var r = [_]u8{0} ** 32;
    var s = [_]u8{0} ** 32;
    r[31] = 1;
    s[31] = 1;
    const invalid_v = try encodeLegacyTransactionEnvelope(std.testing.allocator, .{
        .nonce = 0,
        .gas_price = 1,
        .gas_limit = 21_000,
        .to = null,
        .value = 0,
        .data = &.{},
        .v = 29,
        .r = r,
        .s = s,
    });
    defer std.testing.allocator.free(invalid_v);
    try std.testing.expectError(error.InvalidSignatureV, decodeLegacyEnvelope(invalid_v));
}

test "eip155V rejects chain ids whose v does not fit u64" {
    try std.testing.expectEqual(@as(u64, 37), try eip155V(1, 0));
    try std.testing.expectEqual(@as(u64, 38), try eip155V(1, 1));
    // Largest chain id whose v fits for both parities: 2c + 36 <= maxInt(u64).
    const max_chain_id: u64 = (std.math.maxInt(u64) - 36) / 2;
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 2), try eip155V(max_chain_id, 0));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), try eip155V(max_chain_id, 1));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), try eip155V(max_chain_id + 1, 0));
    try std.testing.expectError(error.Overflow, eip155V(max_chain_id + 1, 1));
    try std.testing.expectError(error.Overflow, eip155V(max_chain_id + 2, 0));
    try std.testing.expectError(error.Overflow, eip155V(std.math.maxInt(u64), 1));
    try std.testing.expectError(error.InvalidSignatureV, eip155V(1, 2));

    var private_key = [_]u8{0} ** 32;
    private_key[31] = 1;
    const tx = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = 1,
        .gas_limit = 21_000,
        .to = null,
        .value = 0,
        .data = &.{},
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    try std.testing.expectError(error.Overflow, signLegacyTransaction(std.testing.allocator, tx, private_key, std.math.maxInt(u64)));
    const signed = try signLegacyTransaction(std.testing.allocator, tx, private_key, 1);
    try std.testing.expectEqual(@as(?u64, 1), legacyChainId(signed));
}

test "sender recovery enforces EIP-2 low-s from Homestead and allows high-s on Frontier" {
    var private_key = [_]u8{0} ** 32;
    private_key[31] = 0x2a;
    const signer = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();

    var tx = primitives.Transaction.LegacyTransaction{
        .nonce = 3,
        .gas_price = 50,
        .gas_limit = 21_000,
        .to = primitives.Address.fromU256(0xbeef),
        .value = 7,
        .data = &.{},
        .v = 27,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signing_hash = try legacySigningHash(std.testing.allocator, tx);
    const signature = try crypto.Crypto.unaudited_signHash(signing_hash, private_key);

    // Low-s: accepted on every fork.
    tx.v = signature.v;
    std.mem.writeInt(u256, &tx.r, signature.r, .big);
    std.mem.writeInt(u256, &tx.s, signature.s, .big);
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverLegacySender(std.testing.allocator, tx)).bytes);
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverEnvelopeSenderForFork(std.testing.allocator, .{ .legacy = tx }, .FRONTIER)).bytes);
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverEnvelopeSenderForFork(std.testing.allocator, .{ .legacy = tx }, .CANCUN)).bytes);

    // High-s form of the same signature: (r, n - s, flipped parity).
    tx.v = if (signature.v == 27) 28 else 27;
    std.mem.writeInt(u256, &tx.s, crypto.Crypto.SECP256K1_N - signature.s, .big);
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverEnvelopeSenderForFork(std.testing.allocator, .{ .legacy = tx }, .FRONTIER)).bytes);
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverLegacySenderForFork(std.testing.allocator, tx, .FRONTIER)).bytes);
    if (recoverEnvelopeSenderForFork(std.testing.allocator, .{ .legacy = tx }, .HOMESTEAD)) |_| return error.ExpectedHighSRejection else |_| {}
    if (recoverEnvelopeSender(std.testing.allocator, .{ .legacy = tx })) |_| return error.ExpectedHighSRejection else |_| {}
    if (recoverLegacySender(std.testing.allocator, tx)) |_| return error.ExpectedHighSRejection else |_| {}

    // Frontier still rejects s outside [1, n-1].
    tx.s = [_]u8{0} ** 32;
    if (recoverLegacySenderForFork(std.testing.allocator, tx, .FRONTIER)) |_| return error.ExpectedInvalidSignature else |_| {}
    std.mem.writeInt(u256, &tx.s, crypto.Crypto.SECP256K1_N, .big);
    if (recoverLegacySenderForFork(std.testing.allocator, tx, .FRONTIER)) |_| return error.ExpectedInvalidSignature else |_| {}
}

test "EIP-155 legacy signatures recover from Spurious Dragon and are rejected before it" {
    var private_key = [_]u8{0} ** 32;
    private_key[31] = 0x2a;
    const signer = (try crypto.Crypto.unaudited_getPublicKey(private_key)).toAddress();

    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = 3,
        .gas_price = 50,
        .gas_limit = 21_000,
        .to = primitives.Address.fromU256(0xbeef),
        .value = 7,
        .data = &.{},
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const protected = try signLegacyTransaction(std.testing.allocator, unsigned, private_key, 1);
    try std.testing.expect(protected.v == 37 or protected.v == 38);

    for ([_]primitives.Hardfork{ .FRONTIER, .HOMESTEAD, .DAO, .TANGERINE_WHISTLE }) |fork| {
        const signed = try signLegacyTransactionForFork(std.testing.allocator, unsigned, private_key, 1, fork);
        try std.testing.expect(signed.v == 27 or signed.v == 28);
        const sender = try recoverLegacySenderForFork(std.testing.allocator, signed, fork);
        try std.testing.expectEqualSlices(u8, &signer.bytes, &sender.bytes);
        try std.testing.expectError(error.InvalidSignatureV, recoverLegacySenderForFork(std.testing.allocator, protected, fork));
        try std.testing.expectError(error.InvalidSignatureV, recoverEnvelopeSenderForFork(std.testing.allocator, .{ .legacy = protected }, fork));
    }
    for ([_]primitives.Hardfork{ .SPURIOUS_DRAGON, .BYZANTIUM, .CANCUN }) |fork| {
        const signed = try signLegacyTransactionForFork(std.testing.allocator, unsigned, private_key, 1, fork);
        try std.testing.expectEqualDeep(protected, signed);
        try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverLegacySenderForFork(std.testing.allocator, protected, fork)).bytes);
        try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverEnvelopeSenderForFork(std.testing.allocator, .{ .legacy = protected }, fork)).bytes);
    }
    // The fork-less helpers apply Spurious Dragon and later rules.
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverLegacySender(std.testing.allocator, protected)).bytes);
    try std.testing.expectEqualSlices(u8, &signer.bytes, &(try recoverEnvelopeSender(std.testing.allocator, .{ .legacy = protected })).bytes);

    // A v that is neither 27/28 nor EIP-155 never recovers.
    var bad_v = protected;
    bad_v.v = 29;
    try std.testing.expectError(error.InvalidSignatureV, recoverLegacySenderForFork(std.testing.allocator, bad_v, .CANCUN));
}

test "eip7702 authorization chain ids decode across the full u256 range" {
    const allocator = std.testing.allocator;

    const address_item = [_]u8{0x94} ++ [_]u8{0xaa} ** 20;
    // nonce = 0, y_parity = 0, r = 1, s = 1.
    const tuple_tail = [_]u8{ 0x80, 0x80, 0x01, 0x01 };

    // chain_id = 2^64: nine big-endian bytes.
    const wide_payload = [_]u8{ 0x89, 0x01 } ++ [_]u8{0} ** 8 ++ address_item ++ tuple_tail;
    const wide = [_]u8{0xc0 + wide_payload.len} ++ wide_payload;
    // chain_id = 2^256 - 1: thirty-two 0xff bytes.
    const max_payload = [_]u8{0xa0} ++ [_]u8{0xff} ** 32 ++ address_item ++ tuple_tail;
    const max = [_]u8{ 0xf8, max_payload.len } ++ max_payload;

    const authorization_payload = wide ++ max;
    const authorization_list = [_]u8{ 0xf8, authorization_payload.len } ++ authorization_payload;

    // chain_id = 1, nonce = 0, tip = 1, fee cap = 2, gas = 21000, to, value,
    // data, access list, authorizations, y_parity = 0, r = 1, s = 1.
    const payload = [_]u8{ 0x01, 0x80, 0x01, 0x02, 0x82, 0x52, 0x08 } ++ address_item ++
        [_]u8{ 0x80, 0x80, 0xc0 } ++ authorization_list ++ [_]u8{ 0x80, 0x01, 0x01 };
    const raw = [_]u8{ 0x04, 0xf8, payload.len } ++ payload;

    const decoded = try decodeEnvelope(allocator, &raw);
    defer decoded.deinit(allocator);

    const authorizations = envelopeAuthorizationList(decoded);
    try std.testing.expectEqual(@as(usize, 2), authorizations.len);
    try std.testing.expectEqual(@as(u256, 1) << 64, @as(u256, authorizations[0].chain_id));
    try std.testing.expectEqual(@as(u256, std.math.maxInt(u256)), @as(u256, authorizations[1].chain_id));
    // The transaction's own chain id keeps its u64 bound.
    try std.testing.expectEqual(@as(u64, 1), decoded.eip7702.chain_id);

    // A 33-byte chain id is not a u256 and still fails to decode.
    const oversized_payload = [_]u8{ 0xa1, 0x01 } ++ [_]u8{0} ** 32 ++ address_item ++ tuple_tail;
    const oversized = [_]u8{ 0xf8, oversized_payload.len } ++ oversized_payload;
    const oversized_list = [_]u8{ 0xf8, oversized.len } ++ oversized;
    const oversized_tx_payload = [_]u8{ 0x01, 0x80, 0x01, 0x02, 0x82, 0x52, 0x08 } ++ address_item ++
        [_]u8{ 0x80, 0x80, 0xc0 } ++ oversized_list ++ [_]u8{ 0x80, 0x01, 0x01 };
    const oversized_raw = [_]u8{ 0x04, 0xf8, oversized_tx_payload.len } ++ oversized_tx_payload;
    try std.testing.expectError(error.InvalidLength, decodeEnvelope(allocator, &oversized_raw));
}

test "an authorization with an unusable signature does not invalidate its transaction" {
    const allocator = std.testing.allocator;
    const address_item = [_]u8{0x94} ++ [_]u8{0xaa} ** 20;
    // EIP-7702 only bounds y_parity by 2^8. A tuple that does not recover is
    // skipped during execution. chain_id = 1, nonce = 0, r = 1, s = 1.
    inline for (.{ [_]u8{0x02}, [_]u8{0x1b}, [_]u8{ 0x81, 0xff } }) |y_parity| {
        const tuple = [_]u8{0x01} ++ address_item ++ [_]u8{0x80} ++ y_parity ++ [_]u8{ 0x01, 0x01 };
        const list = [_]u8{ 0xc0 + tuple.len + 1, 0xc0 + tuple.len } ++ tuple;
        // chain_id = 1, nonce = 0, tip = 1, fee cap = 2, gas = 21000, to, value,
        // data, access list, authorizations.
        const fields = [_]u8{ 0x01, 0x80, 0x01, 0x02, 0x82, 0x52, 0x08 } ++ address_item ++ [_]u8{ 0x80, 0x80, 0xc0 } ++ list;
        const signature = [_]u8{ 0x80, 0x01, 0x01 };
        const raw = [_]u8{ 0x04, 0xf8, fields.len + signature.len } ++ fields ++ signature;
        const decoded = try decodeEnvelope(allocator, &raw);
        defer decoded.deinit(allocator);

        const preimage = [_]u8{ 0x04, 0xf8, fields.len } ++ fields;
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&preimage, &expected, .{});
        try std.testing.expectEqual(expected, try typedSigningHash(0x04, decoded.eip7702));
        try std.testing.expect(std.meta.isError(envelopeAuthorizationList(decoded)[0].authority()));
    }
}

test "requireCanonicalEnvelope rejects only network wrappers and streaming signing hashes allocate nothing" {
    // Non-wrapper bytes pass through; full decoding rejects malformed bodies later.
    try requireCanonicalEnvelope(&.{});
    try requireCanonicalEnvelope(&.{ 0xde, 0xad, 0xbe, 0xef });
    try requireCanonicalEnvelope(&.{ 0x02, 0xc0, 0x00 });
    try requireCanonicalEnvelope(&.{0xc0});
    try requireCanonicalEnvelope(&.{ 0x03, 0xc1, 0x80 });
    try std.testing.expectError(error.UnexpectedInput, requireCanonicalEnvelope(&.{ 0x03, 0xc1, 0xc0 }));
    try std.testing.expectError(error.InputTooShort, requireCanonicalEnvelope(&.{0x03}));

    var zero_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const legacy_tx = primitives.Transaction.LegacyTransaction{
        .nonce = 7,
        .gas_price = 10,
        .gas_limit = 21_000,
        .to = primitives.Address{ .bytes = [_]u8{0xab} ** 20 },
        .value = 42,
        .data = &.{ 0xde, 0xad },
        .v = 37,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const expected_preimage = try encodeLegacySigningPreimage(std.testing.allocator, legacy_tx, 1);
    defer std.testing.allocator.free(expected_preimage);
    const actual_legacy_hash = try legacySigningHash(zero_alloc.allocator(), legacy_tx);
    try std.testing.expectEqualSlices(u8, &transactionHash(expected_preimage), &actual_legacy_hash);

    const eip1559_tx = primitives.Transaction.Eip1559Transaction{
        .chain_id = 1,
        .nonce = 2,
        .max_priority_fee_per_gas = 3,
        .max_fee_per_gas = 4,
        .gas_limit = 21_000,
        .to = primitives.Address{ .bytes = [_]u8{0xcd} ** 20 },
        .value = 5,
        .data = &.{ 0x01, 0x02 },
        .access_list = &.{},
        .y_parity = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const ref_1559 = try primitives.Transaction.encodeEip1559ForSigning(std.testing.allocator, eip1559_tx);
    defer std.testing.allocator.free(ref_1559);
    const actual_1559_hash = try typedSigningHash(0x02, eip1559_tx);
    try std.testing.expectEqualSlices(u8, &transactionHash(ref_1559), &actual_1559_hash);
}

test "envelopeGasLimit reads the gas limit from framing without signature checks" {
    const unsigned_legacy = try encodeLegacyTransactionEnvelope(std.testing.allocator, .{
        .nonce = 1,
        .gas_price = 2,
        .gas_limit = 16_777_217,
        .to = null,
        .value = 0,
        .data = &.{},
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    });
    defer std.testing.allocator.free(unsigned_legacy);
    try std.testing.expectError(error.InvalidSignatureV, decodeLegacyEnvelope(unsigned_legacy));
    try std.testing.expectEqual(@as(u64, 16_777_217), try envelopeGasLimit(unsigned_legacy));

    // [chain_id, nonce, gas_price, gas_limit = 0x5208, ...] and
    // [chain_id, nonce, tip, max_fee, gas_limit = 0x5208, ...].
    try std.testing.expectEqual(@as(u64, 21_000), try envelopeGasLimit(&.{ 0x01, 0xc6, 0x01, 0x80, 0x01, 0x82, 0x52, 0x08 }));
    try std.testing.expectEqual(@as(u64, 21_000), try envelopeGasLimit(&.{ 0x02, 0xc7, 0x01, 0x80, 0x01, 0x01, 0x82, 0x52, 0x08 }));
    try std.testing.expectError(error.InputTooShort, envelopeGasLimit(&.{}));
    try std.testing.expectError(error.InvalidTransactionType, envelopeGasLimit(&.{ 0x05, 0xc0 }));
    try std.testing.expectError(error.InputTooShort, envelopeGasLimit(&.{ 0x02, 0xc2, 0x01, 0x80 }));
    try std.testing.expectError(error.InvalidRemainder, envelopeGasLimit(&.{ 0xc0, 0x00 }));
}

test "RLP integer widths decode big endian values and reject noncanonical zero" {
    var input: [33]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @intCast(255 - i);
    for (0..33) |len| {
        var expected: u256 = 0;
        for (input[0..len]) |byte| expected = (expected << 8) | byte;
        try std.testing.expectEqual(expected, try rlpStringToU256(input[0..len]));
        if (len <= 8) {
            try std.testing.expectEqual(@as(u64, @intCast(expected)), try rlpStringToU64(input[0..len]));
        } else {
            try std.testing.expectError(error.InvalidLength, rlpStringToU64(input[0..len]));
        }
    }
    try std.testing.expectError(error.InvalidLength, rlpStringToU256(&input));
    input[0] = 0;
    for (1..33) |len| {
        try std.testing.expectError(error.NonCanonicalInteger, rlpStringToU256(input[0..len]));
        if (len <= 8) {
            try std.testing.expectError(error.NonCanonicalInteger, rlpStringToU64(input[0..len]));
        } else {
            try std.testing.expectError(error.InvalidLength, rlpStringToU64(input[0..len]));
        }
    }
    try std.testing.expectError(error.InvalidLength, rlpStringToU256(&input));
}

test "managed legacy envelope tags preserve chain and parity around each width boundary" {
    for (0..63) |bit| {
        const chain = @as(u64, 1) << @as(u6, @intCast(bit));
        for ([_]u8{ 0, 1 }) |parity| {
            const v = try eip155V(chain, parity);
            try std.testing.expectEqual(parity, legacyRecoveryId(v));
            try std.testing.expectEqual(chain, (v - 35) / 2);
            try std.testing.expect(!legacyVIsValidForFork(v, .TANGERINE_WHISTLE));
            try std.testing.expect(legacyVIsValidForFork(v, .SPURIOUS_DRAGON));
        }
    }
}
