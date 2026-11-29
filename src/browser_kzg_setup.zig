//! Verify-only KZG settings for the browser reactor.
//!
//! c-kzg's `load_trusted_setup` needs all 4096 Lagrange and 4096 monomial G1
//! points (393,216 incompressible bytes, 384 KiB) and builds the FK20 proving tables.
//! The reactor only verifies: blob proofs read `g2_values_monomial[1]`, cell
//! proofs read `g1_values_monomial[0..64]` and `g2_values_monomial[64]`, and
//! both read the roots of unity. This module fills exactly those fields from a
//! 9 KiB subset of Voltaire's embedded ceremony output and leaves the proving
//! fields null. Settings built here must never reach a c-kzg function that
//! commits or proves (`blob_to_kzg_commitment`, `compute_*_proof`,
//! `compute_cells_and_kzg_proofs` with a proofs buffer, `recover_cells_*`).
const std = @import("std");
const crypto = @import("crypto");

const ext_blob_len = 8192;
const lagrange_len = 4096 * 48;
const g2_len = g2_count * 96;

/// Monomial G1 points kept: one cell's worth, the most any verifier reads.
pub const g1_count = 64;
/// The whole monomial G2 setup; it is only 6 KiB.
pub const g2_count = 65;

pub const g2_bytes: [g2_len]u8 = crypto.kzg_trusted_setup.binary_data[lagrange_len..][0..g2_len].*;
pub const g1_bytes: [g1_count * 48]u8 =
    crypto.kzg_trusted_setup.binary_data[lagrange_len + g2_len ..][0 .. g1_count * 48].*;

/// SHA-256 of `g1_bytes ++ g2_bytes`, computed from the public
/// `trusted_setup.txt`: 7415fb570798564907061046167d17af31b139a598527b21e92569539d4d47c0.
/// Checked at compile time, so a build whose embedded subset differs from the
/// ceremony output does not compile.
pub const subset_sha256 = [32]u8{
    0x74, 0x15, 0xfb, 0x57, 0x07, 0x98, 0x56, 0x49, 0x07, 0x06, 0x10, 0x46, 0x16, 0x7d, 0x17, 0xaf,
    0x31, 0xb1, 0x39, 0xa5, 0x98, 0x52, 0x7b, 0x21, 0xe9, 0x25, 0x69, 0x53, 0x9d, 0x4d, 0x47, 0xc0,
};

comptime {
    @setEvalBranchQuota(4_000_000);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&(g1_bytes ++ g2_bytes), &digest, .{});
    if (!std.mem.eql(u8, &digest, &subset_sha256)) {
        @compileError("KZG verify-only subset does not match its pinned SHA-256");
    }
}

/// 7^((r - 1) / 8192) mod r as little-endian 64-bit words: the primitive
/// 8192nd root of unity c-kzg stores in Montgomery form as `ROOT_OF_UNITY`.
const root_of_unity_words = [4]u64{
    0x6fdd00bfc78c8967, 0x146b58bc434906ac, 0x2ccddea2972e89ed, 0x485d512737b1da3d,
};

pub const LoadError = error{ OutOfMemory, InvalidTrustedSetup };

/// Fills `out` for verification. `c` is the caller's `@cImport` of `ckzg.h`,
/// so the settings type matches the one the caller passes to c-kzg.
/// Release with `c.free_trusted_setup`: every array comes from libc `malloc`
/// because c-kzg frees its settings with libc `free`.
pub fn load(comptime c: type, out: *c.KZGSettings) LoadError!void {
    comptime std.debug.assert(c.FIELD_ELEMENTS_PER_CELL == g1_count);
    comptime std.debug.assert(c.FIELD_ELEMENTS_PER_EXT_BLOB == ext_blob_len);
    out.* = std.mem.zeroes(c.KZGSettings);
    errdefer c.free_trusted_setup(out);
    out.roots_of_unity = try allocArray(c.blst_fr, ext_blob_len + 1);
    out.brp_roots_of_unity = try allocArray(c.blst_fr, ext_blob_len);
    out.reverse_roots_of_unity = try allocArray(c.blst_fr, ext_blob_len + 1);
    out.g1_values_monomial = try allocArray(c.blst_p1, g1_count);
    out.g2_values_monomial = try allocArray(c.blst_p2, g2_count);
    try fillRoots(c, out);
    try fillPoints(c, out);
    std.debug.assert(out.g1_values_lagrange_brp == null);
    std.debug.assert(out.x_ext_fft_columns == null and out.tables == null and out.wbits == 0);
}

fn allocArray(comptime T: type, count: usize) error{OutOfMemory}![*]T {
    std.debug.assert(count > 0);
    const raw = std.c.malloc(count * @sizeOf(T)) orelse return error.OutOfMemory;
    return @ptrCast(@alignCast(raw));
}

fn fillRoots(comptime c: type, out: *c.KZGSettings) error{InvalidTrustedSetup}!void {
    var one: c.blst_fr = undefined;
    c.blst_fr_from_uint64(&one, &[4]u64{ 1, 0, 0, 0 });
    var root: c.blst_fr = undefined;
    c.blst_fr_from_uint64(&root, &root_of_unity_words);

    const roots: [*]c.blst_fr = out.roots_of_unity;
    roots[0] = one;
    for (1..ext_blob_len + 1) |i| c.blst_fr_mul(&roots[i], &roots[i - 1], &root);
    // The order divides 8192; it is exactly 8192 when the halfway power is not one.
    const closes = std.mem.eql(u8, std.mem.asBytes(&roots[ext_blob_len]), std.mem.asBytes(&one));
    const primitive = !std.mem.eql(u8, std.mem.asBytes(&roots[ext_blob_len / 2]), std.mem.asBytes(&one));
    if (!closes or !primitive) return error.InvalidTrustedSetup;

    const brp: [*]c.blst_fr = out.brp_roots_of_unity;
    const reverse: [*]c.blst_fr = out.reverse_roots_of_unity;
    for (0..ext_blob_len) |i| brp[i] = roots[@bitReverse(@as(u13, @intCast(i)))];
    for (0..ext_blob_len + 1) |i| reverse[i] = roots[ext_blob_len - i];
}

fn fillPoints(comptime c: type, out: *c.KZGSettings) error{InvalidTrustedSetup}!void {
    const g1: [*]c.blst_p1 = out.g1_values_monomial;
    for (0..g1_count) |i| {
        var affine: c.blst_p1_affine = undefined;
        if (c.blst_p1_uncompress(&affine, g1_bytes[i * 48 ..].ptr) != c.BLST_SUCCESS) {
            return error.InvalidTrustedSetup;
        }
        c.blst_p1_from_affine(&g1[i], &affine);
    }
    const g2: [*]c.blst_p2 = out.g2_values_monomial;
    for (0..g2_count) |i| {
        var affine: c.blst_p2_affine = undefined;
        if (c.blst_p2_uncompress(&affine, g2_bytes[i * 96 ..].ptr) != c.BLST_SUCCESS) {
            return error.InvalidTrustedSetup;
        }
        c.blst_p2_from_affine(&g2[i], &affine);
    }
}

const test_c = @cImport(@cInclude("ckzg.h"));

fn loadFull(out: *test_c.KZGSettings) !void {
    const bin = crypto.kzg_trusted_setup.binary_data;
    const monomial = bin[lagrange_len + g2_len ..];
    const g2 = bin[lagrange_len..][0..g2_len];
    const status = test_c.load_trusted_setup(out, monomial.ptr, monomial.len, bin, lagrange_len, g2, g2_len, 0);
    try std.testing.expect(status == test_c.C_KZG_OK);
}

test "browser KZG setup matches every verifier field of c-kzg load_trusted_setup" {
    var full: test_c.KZGSettings = undefined;
    try loadFull(&full);
    defer test_c.free_trusted_setup(&full);
    var subset: test_c.KZGSettings = undefined;
    try load(test_c, &subset);
    defer test_c.free_trusted_setup(&subset);

    const fr = @sizeOf(test_c.blst_fr);
    const bytes = struct {
        fn of(ptr: anytype, len: usize) []const u8 {
            return @as([*]const u8, @ptrCast(ptr))[0..len];
        }
    }.of;
    try std.testing.expectEqualSlices(
        u8,
        bytes(full.roots_of_unity, fr * (ext_blob_len + 1)),
        bytes(subset.roots_of_unity, fr * (ext_blob_len + 1)),
    );
    try std.testing.expectEqualSlices(
        u8,
        bytes(full.brp_roots_of_unity, fr * ext_blob_len),
        bytes(subset.brp_roots_of_unity, fr * ext_blob_len),
    );
    try std.testing.expectEqualSlices(
        u8,
        bytes(full.reverse_roots_of_unity, fr * (ext_blob_len + 1)),
        bytes(subset.reverse_roots_of_unity, fr * (ext_blob_len + 1)),
    );
    try std.testing.expectEqualSlices(
        u8,
        bytes(full.g1_values_monomial, @sizeOf(test_c.blst_p1) * g1_count),
        bytes(subset.g1_values_monomial, @sizeOf(test_c.blst_p1) * g1_count),
    );
    try std.testing.expectEqualSlices(
        u8,
        bytes(full.g2_values_monomial, @sizeOf(test_c.blst_p2) * g2_count),
        bytes(subset.g2_values_monomial, @sizeOf(test_c.blst_p2) * g2_count),
    );
    try std.testing.expect(subset.g1_values_lagrange_brp == null);
    try std.testing.expect(subset.tables == null and subset.x_ext_fft_columns == null);
    try std.testing.expectEqual(@as(usize, 0), subset.wbits);
}

test "browser KZG setup embeds 9312 bytes of the 399456 byte ceremony file" {
    try std.testing.expectEqual(@as(usize, 399_456), crypto.kzg_trusted_setup.binary_data.len);
    try std.testing.expectEqual(@as(usize, 9_312), g1_bytes.len + g2_bytes.len);
    try crypto.kzg_trusted_setup.verifyBinaryIntegrity();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&(g1_bytes ++ g2_bytes), &digest, .{});
    try std.testing.expectEqualSlices(u8, &subset_sha256, &digest);
    // Monomial G1[0] and G2[0] are the group generators in compressed form.
    try std.testing.expectEqual(@as(u8, 0x97), g1_bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x93), g2_bytes[0]);
}
