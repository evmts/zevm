const std = @import("std");
const crypto = @import("crypto");
const transaction_encoding = @import("transaction_encoding.zig");
const ckzg = @cImport(@cInclude("ckzg.h"));

const KZG_PRECOMPUTE: u64 = 8;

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
    mutex: std.Thread.Mutex = .{},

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
            self.settings = try loadSettings(allocator);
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
                        const commitments = [_]ckzg.Bytes48{.{ .bytes = sidecar.commitment }} ** ckzg.CELLS_PER_EXT_BLOB;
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

fn loadSettings(allocator: std.mem.Allocator) !ckzg.KZGSettings {
    _ = allocator;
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
    const infinity = [_]u8{0xc0} ++ [_]u8{0} ** 47;
    for (sidecars) |*s| {
        @memset(&s.blob, 0);
        s.commitment = infinity;
    }
    var verifier = Verifier{};
    defer verifier.deinit();
    inline for (.{ false, true }) |cells| {
        for (sidecars) |*s| {
            s.proofs = if (cells)
                .{ .cells = [_][48]u8{infinity} ** ckzg.CELLS_PER_EXT_BLOB }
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
