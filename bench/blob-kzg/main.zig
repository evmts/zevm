const std = @import("std");
const zevm = @import("zevm");
const harness = @import("harness");
const ckzg = @import("ckzg");

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;

    const cfg = try harness.parseArgs(allocator, init.args, "blob-kzg");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    const Ctx = struct {
        allocator: std.mem.Allocator,
        acc: u256 = 0,
        ts: u64 = 1_740_000_000,
        numerator: u64 = 33_384_770,
        denominator: u64 = 3_338_477,
        excess_blob_gas: u64 = 25_000_000,
        update_fraction: u64 = 5_007_716,
    };
    var ctx = Ctx{ .allocator = allocator };

    try runner.run("blob_fee/fake_exponential", &ctx, struct {
        fn f(c: *Ctx) !void {
            c.numerator = 16_000_000 + ((c.numerator +% 131_072) & 0x1ff_ffff);
            const v = zevm.blob_fee.fakeExponential(1, c.numerator, c.denominator);
            c.acc +%= v;
            std.mem.doNotOptimizeAway(&c.acc);
        }
    }.f, .{});

    try runner.run("blob_fee/calc_blob_base_fee", &ctx, struct {
        fn f(c: *Ctx) !void {
            c.excess_blob_gas = 10_000_000 + ((c.excess_blob_gas +% 131_072) & 0x1ff_ffff);
            const v = zevm.blob_fee.calcBlobBaseFee(c.excess_blob_gas, c.update_fraction);
            c.acc +%= v;
            std.mem.doNotOptimizeAway(&c.acc);
        }
    }.f, .{});

    try runner.run("blob_fee/resolve_blob_params_mainnet", &ctx, struct {
        fn f(c: *Ctx) !void {
            c.ts +%= 12;
            const p = zevm.blob_fee.resolveBlobParams(zevm.hardfork_schedule.MAINNET_CHAIN_CONFIG, 22_000_000, c.ts);
            c.acc +%= p.max_blobs;
            std.mem.doNotOptimizeAway(&c.acc);
        }
    }.f, .{});

    try runner.run("hardfork_schedule/resolve_mainnet", &ctx, struct {
        fn f(c: *Ctx) !void {
            c.ts +%= 12;
            const fork = zevm.hardfork_schedule.resolveHardfork(22_000_000, c.ts);
            std.mem.doNotOptimizeAway(&fork);
        }
    }.f, .{});

    // KZG verifier (pre-warmed trusted setup, measuring per-blob v0 proof and v1 cell proof
    // verification on a realistic non-zero blob with real commitment and proofs).
    {
        const sidecar = try allocator.create(zevm.transaction_encoding.BlobSidecar);
        defer allocator.destroy(sidecar);
        @memset(&sidecar.blob, 0);
        const infinity = [_]u8{0xc0} ++ @as([47]u8, @splat(0));
        sidecar.commitment = infinity;
        sidecar.proofs = .{ .blob = infinity };

        var verifier = zevm.blob_kzg.Verifier{};
        defer verifier.deinit();
        // Pre-load trusted setup outside timed loop
        try verifier.verify(allocator, sidecar[0..1]);

        // Populate a realistic non-zero blob where every 32-byte BLS field element has
        // leading byte 0x00 (strictly less than BLS_MODULUS).
        for (0..4096) |fe| {
            sidecar.blob[fe * 32] = 0;
            for (1..32) |b| {
                sidecar.blob[fe * 32 + b] = @truncate((fe * 31 + b * 17 + 5) & 0xff);
            }
        }
        const settings: *const ckzg.KZGSettings = @ptrCast(&verifier.settings);
        if (ckzg.blob_to_kzg_commitment(@ptrCast(&sidecar.commitment), @ptrCast(&sidecar.blob), settings) != ckzg.C_KZG_OK) {
            return error.KzgSetupCommitmentFailed;
        }
        var v0_proof: [48]u8 = undefined;
        if (ckzg.compute_blob_kzg_proof(@ptrCast(&v0_proof), @ptrCast(&sidecar.blob), @ptrCast(&sidecar.commitment), settings) != ckzg.C_KZG_OK) {
            return error.KzgSetupProofFailed;
        }
        const cells = try allocator.alloc(ckzg.Cell, ckzg.CELLS_PER_EXT_BLOB);
        defer allocator.free(cells);
        var v1_proofs: [128][48]u8 = undefined;
        if (ckzg.compute_cells_and_kzg_proofs(cells.ptr, @ptrCast(&v1_proofs), @ptrCast(&sidecar.blob), settings) != ckzg.C_KZG_OK) {
            return error.KzgSetupCellProofsFailed;
        }

        sidecar.proofs = .{ .blob = v0_proof };
        try verifier.verify(allocator, sidecar[0..1]);

        const KzgCtx = struct {
            verifier: *zevm.blob_kzg.Verifier,
            allocator: std.mem.Allocator,
            sidecar: *zevm.transaction_encoding.BlobSidecar,
        };
        var kctx = KzgCtx{ .verifier = &verifier, .allocator = allocator, .sidecar = sidecar };

        try runner.run("blob_kzg/verify_v0_blob_proof", &kctx, struct {
            fn f(c: *KzgCtx) !void {
                try c.verifier.verify(c.allocator, c.sidecar[0..1]);
            }
        }.f, .{ .warmup_iters = 2, .bytes_per_op = sidecar.blob.len });

        sidecar.proofs = .{ .cells = v1_proofs };
        try verifier.verify(allocator, sidecar[0..1]);
        try runner.run("blob_kzg/verify_v1_cell_proof_batch", &kctx, struct {
            fn f(c: *KzgCtx) !void {
                try c.verifier.verify(c.allocator, c.sidecar[0..1]);
            }
        }.f, .{ .warmup_iters = 1, .bytes_per_op = sidecar.blob.len });
    }

    try runner.finish();
}
