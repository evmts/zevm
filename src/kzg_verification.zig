//! Point evaluation needs the verification fields of the embedded Ethereum
//! setup. Only verify_kzg_proof can borrow the smaller settings. The full
//! Voltaire binding retains exclusive ownership of all proving operations.
const std = @import("std");
const crypto = @import("crypto");
const ckzg = @import("ckzg");

pub const loader = @import("browser_kzg_setup.zig");
pub const verifyKZGProof = verifyKZGProofThreadSafe;
pub const verifyBlobKZGProof = crypto.c_kzg.verifyBlobKZGProof;

/// Lets threads block on a lock. This file belongs to its own module, so it
/// cannot import ZEVM's `platform/native/io.zig`. WebAssembly runs one thread and
/// never waits, so it gets no operating system imports.
fn lockIo() std.Io {
    if (comptime @import("builtin").target.cpu.arch.isWasm()) return .failing;
    return std.Io.Threaded.global_single_threaded.io();
}

var lock: std.Io.RwLock = .init;
var ready = std.atomic.Value(bool).init(false);
var generation = std.atomic.Value(u64).init(0);
var settings: ckzg.KZGSettings = undefined;

pub fn isInitialized() bool {
    return ready.load(.acquire) or crypto.kzg_setup.isInitialized();
}

pub fn deinitGeneration() u64 {
    return generation.load(.acquire);
}

/// Explicit full initialization supersedes the embedded subset. If a
/// custom file fails to load, preserve the previously usable verifier.
pub fn init() !void {
    lock.lockUncancelable(lockIo());
    defer lock.unlock(lockIo());
    try crypto.kzg_setup.init();
    releaseSubsetLocked();
}

pub fn initFromFile(allocator: std.mem.Allocator, path: []const u8) !void {
    lock.lockUncancelable(lockIo());
    defer lock.unlock(lockIo());
    try crypto.kzg_setup.initFromFile(allocator, path);
    releaseSubsetLocked();
}

fn releaseSubsetLocked() void {
    if (!ready.load(.monotonic)) return;
    ready.store(false, .release);
    ckzg.free_trusted_setup(&settings);
}

pub fn initPointEval() !void {
    if (isInitialized()) return;
    lock.lockUncancelable(lockIo());
    defer lock.unlock(lockIo());
    if (isInitialized()) return;
    try loader.load(ckzg, &settings);
    std.debug.assert(settings.g2_values_monomial != null);
    std.debug.assert(settings.x_ext_fft_columns == null and settings.tables == null);
    ready.store(true, .release);
}

/// Wait for outstanding readers before releasing either setup. Guillotine
/// uses this generation to honor an explicit unload on an existing EVM.
pub fn deinit(allocator: std.mem.Allocator) void {
    lock.lockUncancelable(lockIo());
    defer lock.unlock(lockIo());
    // Publish the new generation before an existing EVM can observe
    // unloaded settings and try to reinitialize them.
    _ = generation.fetchAdd(1, .acq_rel);
    releaseSubsetLocked();
    crypto.kzg_setup.deinit(allocator);
}

pub fn verifyKZGProofThreadSafe(
    commitment: *const crypto.c_kzg.KZGCommitment,
    z: *const crypto.c_kzg.Bytes32,
    y: *const crypto.c_kzg.Bytes32,
    proof: *const crypto.c_kzg.KZGProof,
) crypto.c_kzg.KZGError!bool {
    lock.lockSharedUncancelable(lockIo());
    defer lock.unlockShared(lockIo());
    // An explicitly loaded full setup, including a host-supplied file,
    // always takes precedence over the embedded verification subset.
    if (!ready.load(.monotonic) or crypto.kzg_setup.isInitialized()) {
        return crypto.kzg_setup.verifyKZGProofThreadSafe(commitment, z, y, proof);
    }
    comptime {
        std.debug.assert(@sizeOf(ckzg.Bytes32) == @sizeOf(crypto.c_kzg.Bytes32));
        std.debug.assert(@sizeOf(ckzg.Bytes48) == @sizeOf(crypto.c_kzg.KZGCommitment));
        std.debug.assert(@sizeOf(ckzg.Bytes48) == @sizeOf(crypto.c_kzg.KZGProof));
    }
    var valid = false;
    const result = ckzg.verify_kzg_proof(
        &valid,
        @ptrCast(commitment),
        @ptrCast(z),
        @ptrCast(y),
        @ptrCast(proof),
        &settings,
    );
    return switch (result) {
        ckzg.C_KZG_OK => valid,
        ckzg.C_KZG_BADARGS => error.BadArgs,
        ckzg.C_KZG_ERROR => error.InternalError,
        ckzg.C_KZG_MALLOC => error.MallocError,
        else => error.UnknownError,
    };
}

test {
    _ = loader;
}

test "KZG point verification matches full setup on nonconstant data and cannot prove" {
    const allocator = std.testing.allocator;
    const binding = crypto.c_kzg;
    const blob = try allocator.create(binding.Blob);
    defer allocator.destroy(blob);
    @memset(blob, 0);
    blob[31] = 17;
    blob[63] = 27;
    var z = @as([32]u8, @splat(0));
    z[31] = 11;
    try init();
    defer deinit(allocator);
    const commitment = try binding.blobToKZGCommitment(blob);
    const value = try binding.computeKZGProof(blob, &z);
    try std.testing.expect(try verifyKZGProofThreadSafe(&commitment, &z, &value.y, &value.proof));
    deinit(allocator);
    try std.testing.expectError(error.TrustedSetupNotLoaded, verifyKZGProofThreadSafe(&commitment, &z, &value.y, &value.proof));
    try initPointEval();
    try initPointEval();
    try std.testing.expect(ready.load(.acquire));
    try std.testing.expect(!crypto.kzg_setup.isInitialized());
    try std.testing.expectError(error.TrustedSetupNotLoaded, binding.blobToKZGCommitment(blob));
    try std.testing.expectError(error.TrustedSetupNotLoaded, binding.computeKZGProof(blob, &z));
    try std.testing.expect(try verifyKZGProofThreadSafe(&commitment, &z, &value.y, &value.proof));
    z[31] ^= 1;
    try std.testing.expect(!try verifyKZGProofThreadSafe(&commitment, &z, &value.y, &value.proof));
    try std.testing.expectError(error.TrustedSetupLoadFailed, initFromFile(allocator, "missing-test-fixture/setup"));
    try std.testing.expect(ready.load(.acquire));
    try init();
    try std.testing.expect(!ready.load(.acquire));
    try std.testing.expect(crypto.kzg_setup.isInitialized());
    try std.testing.expectEqualSlices(u8, &commitment, &(try binding.blobToKZGCommitment(blob)));
    z[31] ^= 1;
    try std.testing.expect(try verifyKZGProofThreadSafe(&commitment, &z, &value.y, &value.proof));
    const malformed = @as([32]u8, @splat(0xff));
    try std.testing.expectError(error.BadArgs, verifyKZGProofThreadSafe(&commitment, &malformed, &value.y, &value.proof));
}

test "KZG point verification concurrent first use" {
    const Worker = struct {
        fn run(success: *bool) void {
            const infinity = [_]u8{0xc0} ++ @as([47]u8, @splat(0));
            const zero = @as([32]u8, @splat(0));
            initPointEval() catch return;
            success.* = verifyKZGProofThreadSafe(&infinity, &zero, &zero, &infinity) catch return;
        }
    };
    deinit(std.testing.allocator);
    defer deinit(std.testing.allocator);
    var results = @as([8]bool, @splat(false));
    {
        var threads: [results.len]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, &results) |*thread, *result| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{result});
            started += 1;
        }
    }
    for (results) |ok| try std.testing.expect(ok);
    try std.testing.expect(isInitialized());
    try std.testing.expect(!crypto.kzg_setup.isInitialized());
}
