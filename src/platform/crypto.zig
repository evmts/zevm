//! Platform-agnostic cryptographic verification service interfaces.
//!
//! Decouples core ZEVM types (`NodeRuntime`, `ConsensusSyncEngine`,
//! `tx_submission`) from native C/Rust archives (`c-kzg-4844`, `blst`) and
//! `builtin.target.cpu.arch == .wasm32` checks.
const std = @import("std");
const transaction_encoding = @import("../transaction_encoding.zig");

pub const BlsVerifyError = error{
    InvalidSignature,
    InsufficientParticipation,
    UnsupportedCrypto,
    OutOfMemory,
};

pub const BlsVerifier = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        verifySyncCommitteeSignature: *const fn (
            ptr: *anyopaque,
            committee_pubkeys: *const [512][48]u8,
            sync_committee_bits: *const [64]u8,
            active_participants: u64,
            signing_root: *const [32]u8,
            signature: *const [96]u8,
        ) BlsVerifyError!void,
    };

    pub fn verifySyncCommitteeSignature(
        self: BlsVerifier,
        committee_pubkeys: *const [512][48]u8,
        sync_committee_bits: *const [64]u8,
        active_participants: u64,
        signing_root: *const [32]u8,
        signature: *const [96]u8,
    ) BlsVerifyError!void {
        return self.vtable.verifySyncCommitteeSignature(
            self.ptr,
            committee_pubkeys,
            sync_committee_bits,
            active_participants,
            signing_root,
            signature,
        );
    }
};

pub const KzgVerifyError = error{
    InvalidBlobProof,
    KzgFailure,
    UnsupportedCrypto,
    OutOfMemory,
};

pub const KzgVerifier = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        verifyBlobSidecars: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            sidecars: []const transaction_encoding.BlobSidecar,
        ) KzgVerifyError!void,
    };

    pub fn verifyBlobSidecars(
        self: KzgVerifier,
        allocator: std.mem.Allocator,
        sidecars: []const transaction_encoding.BlobSidecar,
    ) KzgVerifyError!void {
        return self.vtable.verifyBlobSidecars(self.ptr, allocator, sidecars);
    }
};

/// Explicit unsupported BLS implementation for freestanding/WASM hosts without
/// an injected BLS backend.
pub const UnsupportedBlsVerifier = struct {
    var instance: u8 = 0;

    const vtable = BlsVerifier.VTable{
        .verifySyncCommitteeSignature = verify,
    };

    pub fn verifier() BlsVerifier {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn verify(
        _: *anyopaque,
        _: *const [512][48]u8,
        _: *const [64]u8,
        _: u64,
        _: *const [32]u8,
        _: *const [96]u8,
    ) BlsVerifyError!void {
        return error.UnsupportedCrypto;
    }
};

/// Explicit unsupported KZG implementation for freestanding/WASM hosts without
/// an injected KZG backend.
pub const UnsupportedKzgVerifier = struct {
    var instance: u8 = 0;

    const vtable = KzgVerifier.VTable{
        .verifyBlobSidecars = verify,
    };

    pub fn verifier() KzgVerifier {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn verify(
        _: *anyopaque,
        _: std.mem.Allocator,
        sidecars: []const transaction_encoding.BlobSidecar,
    ) KzgVerifyError!void {
        if (sidecars.len == 0) return;
        return error.UnsupportedCrypto;
    }
};

test "Unsupported crypto verifiers return UnsupportedCrypto cleanly" {
    const bls = UnsupportedBlsVerifier.verifier();
    const pubkeys = [_][48]u8{[_]u8{0} ** 48} ** 512;
    const bits = [_]u8{0} ** 64;
    const root = [_]u8{0} ** 32;
    const sig = [_]u8{0} ** 96;
    try std.testing.expectError(
        error.UnsupportedCrypto,
        bls.verifySyncCommitteeSignature(&pubkeys, &bits, 1, &root, &sig),
    );

    const kzg = UnsupportedKzgVerifier.verifier();
    try kzg.verifyBlobSidecars(std.testing.allocator, &.{});
}
