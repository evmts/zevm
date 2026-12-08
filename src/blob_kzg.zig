const std = @import("std");
const native_io = @import("platform/native/io.zig");
const builtin = @import("builtin");
const browser_kzg_setup = @import("browser_kzg_setup.zig");
const crypto = @import("crypto");
const transaction_encoding = @import("transaction_encoding.zig");
const ckzg = @import("ckzg");

const KZG_PRECOMPUTE: u64 = 8;
const verify_only_target = builtin.target.cpu.arch.isWasm();

const CELL_INDICES: [ckzg.CELLS_PER_EXT_BLOB]u64 = blk: {
    var indices: [ckzg.CELLS_PER_EXT_BLOB]u64 = undefined;
    for (&indices, 0..) |*index, i| index.* = i;
    break :blk indices;
};

/// Lazily initialized c-kzg verifier backed by Voltaire's embedded Ethereum
/// trusted setup. Owned by `NodeRuntime`; the structural wrapper decoder never
/// initializes cryptography on its own.
pub const Verifier = struct {
    settings: ckzg.KZGSettings = undefined,
    initialized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: native_io.Mutex = .{},
    /// Load only the fields verification reads (see `browser_kzg_setup.zig`).
    /// Always on for WASM, where the full ceremony file is not embedded.
    verify_only: bool = verify_only_target,

    pub fn deinit(self: *Verifier) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.initialized.load(.acquire)) {
            ckzg.free_trusted_setup(&self.settings);
            self.initialized.store(false, .release);
        }
    }

    fn getSettings(self: *Verifier, allocator: std.mem.Allocator) !*const ckzg.KZGSettings {
        if (self.initialized.load(.acquire)) {
            return &self.settings;
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.initialized.load(.monotonic)) {
            self.settings = try loadSettings(allocator, self.verify_only);
            self.initialized.store(true, .release);
        }
        return &self.settings;
    }

    pub fn verify(
        self: *Verifier,
        allocator: std.mem.Allocator,
        sidecars: []const transaction_encoding.BlobSidecar,
    ) !void {
        if (sidecars.len == 0) return;

        // Acquire the mutex only for one-time lazy setup; release before running
        // KZG cryptography so concurrent callers verify in parallel.
        const settings = try self.getSettings(allocator);

        var blob_count: usize = 0;
        var has_cells = false;
        for (sidecars) |*sidecar| {
            switch (sidecar.proofs) {
                .blob => blob_count += 1,
                .cells => has_cells = true,
            }
        }

        if (blob_count == 1) {
            for (sidecars) |*sidecar| {
                switch (sidecar.proofs) {
                    .blob => |*proof| {
                        var ok: bool = false;
                        try check(ckzg.verify_blob_kzg_proof(
                            &ok,
                            @ptrCast(&sidecar.blob),
                            @ptrCast(&sidecar.commitment),
                            @ptrCast(proof),
                            settings,
                        ));
                        if (!ok) return error.InvalidBlobProof;
                        break;
                    },
                    .cells => {},
                }
            }
        } else if (blob_count > 1) {
            const blobs = try allocator.alloc(ckzg.Blob, blob_count);
            defer allocator.free(blobs);
            const commitments = try allocator.alloc(ckzg.Bytes48, blob_count);
            defer allocator.free(commitments);
            const proofs = try allocator.alloc(ckzg.Bytes48, blob_count);
            defer allocator.free(proofs);

            var idx: usize = 0;
            for (sidecars) |*sidecar| {
                switch (sidecar.proofs) {
                    .blob => |*proof| {
                        @memcpy(&blobs[idx].bytes, &sidecar.blob);
                        commitments[idx] = .{ .bytes = sidecar.commitment };
                        proofs[idx] = .{ .bytes = proof.* };
                        idx += 1;
                    },
                    .cells => {},
                }
            }

            var ok: bool = false;
            try check(ckzg.verify_blob_kzg_proof_batch(
                &ok,
                blobs.ptr,
                commitments.ptr,
                proofs.ptr,
                @intCast(blob_count),
                settings,
            ));
            if (!ok) return error.InvalidBlobProof;
        }

        if (has_cells) {
            // Reuse a single 256 KiB cells scratch buffer across all PeerDAS sidecars.
            const cells = try allocator.alloc(ckzg.Cell, ckzg.CELLS_PER_EXT_BLOB);
            defer allocator.free(cells);
            for (sidecars) |*sidecar| {
                switch (sidecar.proofs) {
                    .cells => |*proofs| {
                        var ok: bool = false;
                        try check(ckzg.compute_cells_and_kzg_proofs(cells.ptr, null, @ptrCast(&sidecar.blob), settings));
                        const commitments = @as([ckzg.CELLS_PER_EXT_BLOB]ckzg.Bytes48, @splat(.{ .bytes = sidecar.commitment }));
                        try check(ckzg.verify_cell_kzg_proof_batch(
                            &ok,
                            &commitments,
                            &CELL_INDICES,
                            cells.ptr,
                            @ptrCast(proofs),
                            cells.len,
                            settings,
                        ));
                        if (!ok) return error.InvalidBlobProof;
                    },
                    .blob => {},
                }
            }
        }
    }
};

fn check(result: ckzg.C_KZG_RET) !void {
    return switch (result) {
        ckzg.C_KZG_OK => {},
        ckzg.C_KZG_MALLOC => error.OutOfMemory,
        ckzg.C_KZG_BADARGS => error.InvalidBlobProof,
        else => error.KzgFailure,
    };
}

fn loadSettings(allocator: std.mem.Allocator, verify_only: bool) !ckzg.KZGSettings {
    _ = allocator;
    // The condition is comptime-true on WASM, so the full loader and the
    // 399,456 byte ceremony file it reads are never compiled into the reactor.
    return if (verify_only_target or verify_only) loadVerifyOnlySettings() else loadFullSettings();
}

fn loadVerifyOnlySettings() !ckzg.KZGSettings {
    var subset: ckzg.KZGSettings = undefined;
    browser_kzg_setup.load(ckzg, &subset) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidTrustedSetup => error.KzgFailure,
    };
    std.debug.assert(subset.g2_values_monomial != null and subset.brp_roots_of_unity != null);
    return subset;
}

fn loadFullSettings() !ckzg.KZGSettings {
    try crypto.kzg_trusted_setup.verifyBinaryIntegrity();
    const bin = crypto.kzg_trusted_setup.binary_data;
    const lagrange_len = 4096 * 48;
    const g2_len = 65 * 96;
    const lagrange = bin[0..lagrange_len];
    const g2 = bin[lagrange_len .. lagrange_len + g2_len];
    const monomial = bin[lagrange_len + g2_len ..];
    var settings: ckzg.KZGSettings = undefined;
    try check(ckzg.load_trusted_setup(
        &settings,
        monomial.ptr,
        monomial.len,
        lagrange.ptr,
        lagrange.len,
        g2.ptr,
        g2.len,
        KZG_PRECOMPUTE,
    ));
    return settings;
}

test "both v0 blob proof and v1 cell proof formats verify the zero polynomial and reject tampering" {
    const allocator = std.testing.allocator;
    const sidecars = try allocator.alloc(transaction_encoding.BlobSidecar, 2);
    defer allocator.free(sidecars);
    const infinity = [_]u8{0xc0} ++ @as([47]u8, @splat(0));
    for (sidecars) |*s| {
        @memset(&s.blob, 0);
        s.commitment = infinity;
    }
    var verifier = Verifier{};
    defer verifier.deinit();
    inline for (.{ false, true }) |cells| {
        for (sidecars) |*s| {
            s.proofs = if (cells)
                .{ .cells = @as([ckzg.CELLS_PER_EXT_BLOB][48]u8, @splat(infinity)) }
            else
                .{ .blob = infinity };
            s.blob[31] = 0;
        }
        // Single sidecar and multi-sidecar batch verification both succeed.
        try verifier.verify(allocator, sidecars[0..1]);
        try verifier.verify(allocator, sidecars);
        // Tampering any sidecar is rejected.
        sidecars[1].blob[31] = 1;
        try std.testing.expectError(error.InvalidBlobProof, verifier.verify(allocator, sidecars));
        sidecars[0].blob[31] = 1;
        try std.testing.expectError(error.InvalidBlobProof, verifier.verify(allocator, sidecars[0..1]));
    }
}

test "verify-only browser KZG setup accepts real blob and cell proofs and rejects tampering" {
    const allocator = std.testing.allocator;
    var prover = try loadSettings(allocator, false);
    defer ckzg.free_trusted_setup(&prover);

    const sidecars = try allocator.alloc(transaction_encoding.BlobSidecar, 2);
    defer allocator.free(sidecars);
    const cells = try allocator.alloc(ckzg.Cell, ckzg.CELLS_PER_EXT_BLOB);
    defer allocator.free(cells);
    var cell_proofs: [2][ckzg.CELLS_PER_EXT_BLOB][48]u8 = undefined;
    var blob_proofs: [2][48]u8 = undefined;
    for (sidecars, 0..) |*sidecar, n| {
        // 4096 distinct canonical field elements: the top byte stays zero.
        @memset(&sidecar.blob, 0);
        for (0..ckzg.FIELD_ELEMENTS_PER_BLOB) |i| {
            const element = @as(u64, i + 1) *% (@as(u64, n) + 3) *% 0x9e3779b97f4a7c15;
            std.mem.writeInt(u64, sidecar.blob[i * 32 + 24 ..][0..8], element, .big);
        }
        try check(ckzg.blob_to_kzg_commitment(@ptrCast(&sidecar.commitment), @ptrCast(&sidecar.blob), &prover));
        try check(ckzg.compute_blob_kzg_proof(
            @ptrCast(&blob_proofs[n]),
            @ptrCast(&sidecar.blob),
            @ptrCast(&sidecar.commitment),
            &prover,
        ));
        const proofs_out: [*]ckzg.KZGProof = @ptrCast(&cell_proofs[n]);
        try check(ckzg.compute_cells_and_kzg_proofs(cells.ptr, proofs_out, @ptrCast(&sidecar.blob), &prover));
    }

    var verifier = Verifier{ .verify_only = true };
    defer verifier.deinit();
    inline for (.{ false, true }) |use_cells| {
        for (sidecars, 0..) |*sidecar, n| {
            sidecar.proofs = if (use_cells) .{ .cells = cell_proofs[n] } else .{ .blob = blob_proofs[n] };
        }
        try verifier.verify(allocator, sidecars[0..1]);
        try verifier.verify(allocator, sidecars);
        // A proof for the other blob is a valid point but the wrong opening.
        sidecars[1].proofs = if (use_cells) .{ .cells = cell_proofs[0] } else .{ .blob = blob_proofs[0] };
        try std.testing.expectError(error.InvalidBlobProof, verifier.verify(allocator, sidecars));
        try std.testing.expectError(error.InvalidBlobProof, verifier.verify(allocator, sidecars[1..2]));
    }
    try std.testing.expect(verifier.settings.g1_values_lagrange_brp == null);
}
