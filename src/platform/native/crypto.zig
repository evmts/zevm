//! Native cryptographic verification adapters backed by Voltaire's `blst`
//! BLS12-381 and `c-kzg-4844` C/Rust libraries.
const std = @import("std");
const builtin = @import("builtin");
const crypto = @import("crypto");
const blob_kzg = @import("../../blob_kzg.zig");
const consensus_verifier = @import("../../consensus_verifier.zig");
const transaction_encoding = @import("../../transaction_encoding.zig");
const platform_crypto = @import("../crypto.zig");

/// True when Voltaire's native `blst` BLS12-381 bindings are compiled in.
pub const native_bls_available = builtin.target.cpu.arch != .wasm32;

/// Thread-safe native BLS12-381 sync-committee signature verifier with an
/// instance-owned 2-slot key aggregation cache (no global mutex).
pub const NativeBlsVerifier = struct {
    mutex: std.Thread.Mutex = .{},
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
