//! Native cryptographic verification adapters backed by Voltaire's `blst`
//! BLS12-381 and `c-kzg-4844` C/Rust libraries.
const std = @import("std");
const native_io = @import("io.zig");
const builtin = @import("builtin");
const crypto = @import("crypto");
const blob_kzg = @import("../../blob_kzg.zig");
const consensus_verifier = @import("../../consensus_verifier.zig");
const transaction_encoding = @import("../../transaction_encoding.zig");
const platform_crypto = @import("../crypto.zig");
const blst = @import("blst");

/// Both supported build profiles link Voltaire's blst archive.
pub const native_bls_available = true;
/// Voltaire's cached Zig point wrappers currently require native c-kzg bindings.
pub const cached_bls_available = builtin.target.cpu.arch != .wasm32;

/// Thread-safe native BLS12-381 sync-committee signature verifier with an
/// instance-owned 2-slot key aggregation cache (no global mutex).
pub const NativeBlsVerifier = struct {
    mutex: native_io.Mutex = .{},
    cache: consensus_verifier.SyncCommitteeKeyCache = .{},

    const vtable = platform_crypto.BlsVerifier.VTable{
        .verifySyncCommitteeSignature = verifyVTable,
    };

    pub fn verifier(self: *NativeBlsVerifier) platform_crypto.BlsVerifier {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn reset(self: *NativeBlsVerifier) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.cache.reset();
    }

    fn verifyVTable(
        ptr: *anyopaque,
        committee_pubkeys: *const [512][48]u8,
        sync_committee_bits: *const [64]u8,
        active_participants: u64,
        signing_root: *const [32]u8,
        signature_bytes: *const [96]u8,
    ) platform_crypto.BlsVerifyError!void {
        const self: *NativeBlsVerifier = @ptrCast(@alignCast(ptr));
        const agg_pubkey = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk self.cache.aggregateParticipating(
                committee_pubkeys,
                sync_committee_bits,
                active_participants,
            ) catch |err| return switch (err) {
                error.InsufficientParticipation => error.InsufficientParticipation,
                else => error.InvalidSignature,
            };
        };

        const signature = crypto.bls12_381.Signature.fromCompressed(signature_bytes) catch {
            return error.InvalidSignature;
        };
        if (signature.isInfinity()) return error.InvalidSignature;

        const valid = crypto.bls12_381.verify(
            &signature,
            &agg_pubkey,
            signing_root[0..],
            crypto.bls12_381.DST.ETH2_SIGNATURE,
        ) catch {
            return error.InvalidSignature;
        };
        if (!valid) return error.InvalidSignature;
    }
};

/// Portable blst verifier used by the browser host. Voltaire's Zig signature
/// wrappers are native-only, so this adapter uses the same vendored C ABI.
pub const PortableBlsVerifier = struct {
    context: u8 = 0,

    const vtable = platform_crypto.BlsVerifier.VTable{
        .verifySyncCommitteeSignature = verifySignature,
    };

    pub fn verifier(self: *PortableBlsVerifier) platform_crypto.BlsVerifier {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn verifySignature(
        _: *anyopaque,
        committee_pubkeys: *const [512][48]u8,
        bits: *const [64]u8,
        active_participants: u64,
        signing_root: *const [32]u8,
        signature_bytes: *const [96]u8,
    ) platform_crypto.BlsVerifyError!void {
        var participants: u64 = 0;
        for (bits) |byte| participants += @popCount(byte);
        if (participants == 0 or participants != active_participants) return error.InsufficientParticipation;

        var signature: blst.blst_p2_affine = undefined;
        if (blst.blst_p2_uncompress(&signature, signature_bytes) != blst.BLST_SUCCESS or
            blst.blst_p2_affine_is_inf(&signature) or !blst.blst_p2_affine_in_g2(&signature))
        {
            return error.InvalidSignature;
        }

        var aggregate: blst.blst_p1 = std.mem.zeroes(blst.blst_p1);
        for (committee_pubkeys, 0..) |*compressed, index| {
            const bit: u3 = @truncate(index);
            if (bits[index / 8] & (@as(u8, 1) << bit) == 0) continue;
            var pubkey: blst.blst_p1_affine = undefined;
            if (blst.blst_p1_uncompress(&pubkey, compressed) != blst.BLST_SUCCESS or
                blst.blst_p1_affine_is_inf(&pubkey) or !blst.blst_p1_affine_in_g1(&pubkey))
            {
                return error.InvalidSignature;
            }
            blst.blst_p1_add_or_double_affine(&aggregate, &aggregate, &pubkey);
        }

        var pubkey: blst.blst_p1_affine = undefined;
        blst.blst_p1_to_affine(&pubkey, &aggregate);
        if (blst.blst_p1_affine_is_inf(&pubkey)) return error.InvalidSignature;

        const dst = crypto.bls12_381.DST.ETH2_SIGNATURE;
        const verified = blst.blst_core_verify_pk_in_g1(
            &pubkey,
            &signature,
            true,
            signing_root,
            signing_root.len,
            dst.ptr,
            dst.len,
            null,
            0,
        );
        if (verified != blst.BLST_SUCCESS) return error.InvalidSignature;
    }
};

/// Native KZG verifier wrapping `blob_kzg.Verifier` (c-kzg-4844 + embedded
/// Ethereum trusted setup).
pub const NativeKzgVerifier = struct {
    inner: blob_kzg.Verifier = .{},

    const vtable = platform_crypto.KzgVerifier.VTable{
        .verifyBlobSidecars = verifyVTable,
    };

    pub fn deinit(self: *NativeKzgVerifier) void {
        self.inner.deinit();
    }

    pub fn verifier(self: *NativeKzgVerifier) platform_crypto.KzgVerifier {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn verifyVTable(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        sidecars: []const transaction_encoding.BlobSidecar,
    ) platform_crypto.KzgVerifyError!void {
        const self: *NativeKzgVerifier = @ptrCast(@alignCast(ptr));
        self.inner.verify(allocator, sidecars) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidBlobProof => error.InvalidBlobProof,
            else => error.KzgFailure,
        };
    }
};

test "NativeBlsVerifier and PortableBlsVerifier reject zero participation, mismatch, and infinity sig" {
    const pubkeys: [512][48]u8 = @as([512][48]u8, @splat(@as([48]u8, @splat(0))));
    const zero_bits: [64]u8 = @as([64]u8, @splat(0));
    var one_bit: [64]u8 = @as([64]u8, @splat(0));
    one_bit[0] = 0x01;
    const root: [32]u8 = @as([32]u8, @splat(0xab));
    const zero_sig: [96]u8 = @as([96]u8, @splat(0));

    var native = NativeBlsVerifier{};
    const nv = native.verifier();
    try std.testing.expectError(
        error.InsufficientParticipation,
        nv.verifySyncCommitteeSignature(&pubkeys, &zero_bits, 0, &root, &zero_sig),
    );
    try std.testing.expectError(
        error.InsufficientParticipation,
        nv.verifySyncCommitteeSignature(&pubkeys, &one_bit, 2, &root, &zero_sig),
    );
    try std.testing.expectError(
        error.InvalidSignature,
        nv.verifySyncCommitteeSignature(&pubkeys, &one_bit, 1, &root, &zero_sig),
    );
    native.reset();

    var portable = PortableBlsVerifier{};
    const pv = portable.verifier();
    try std.testing.expectError(
        error.InsufficientParticipation,
        pv.verifySyncCommitteeSignature(&pubkeys, &zero_bits, 0, &root, &zero_sig),
    );
    try std.testing.expectError(
        error.InsufficientParticipation,
        pv.verifySyncCommitteeSignature(&pubkeys, &one_bit, 2, &root, &zero_sig),
    );
    try std.testing.expectError(
        error.InvalidSignature,
        pv.verifySyncCommitteeSignature(&pubkeys, &one_bit, 1, &root, &zero_sig),
    );
}
