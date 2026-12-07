//! Compatibility shim adapting ZEVM's shared `crypto` module (from `../voltaire`)
//! to `../guillotine`, adding `keccak_fast` and `kzg_setup.{initPointEval,deinitGeneration}`
//! without duplicating Voltaire's cryptographic primitives.

const std = @import("std");
const builtin = @import("builtin");
const real_crypto = @import("real_crypto");

const is_wasm = builtin.cpu.arch.isWasm();
extern fn keccak256(input: [*]const u8, input_len: usize, output: [*]u8, output_len: usize) c_int;

pub const Crypto = real_crypto.Crypto;
pub const secp256k1 = real_crypto.secp256k1;
pub const constant_time = real_crypto.constant_time;
pub const p256 = real_crypto.p256;
pub const ed25519 = real_crypto.ed25519;
pub const x25519 = real_crypto.x25519;
pub const aes_gcm = real_crypto.aes_gcm;
pub const chacha20_poly1305 = real_crypto.chacha20_poly1305;
pub const keystore = real_crypto.keystore;
pub const signers = real_crypto.signers;
pub const ModExp = real_crypto.ModExp;
pub const Hash = real_crypto.Hash;
pub const HashAlgorithms = real_crypto.HashAlgorithms;
pub const HashUtils = real_crypto.HashUtils;
pub const Blake2 = real_crypto.Blake2;
pub const Ripemd160 = real_crypto.Ripemd160;
pub const Hmac = real_crypto.Hmac;
pub const hmacSha256 = real_crypto.hmacSha256;
pub const hmacSha512 = real_crypto.hmacSha512;
pub const hmacKeccak256 = real_crypto.hmacKeccak256;
pub const Eip712 = real_crypto.Eip712;
pub const CpuFeatures = real_crypto.CpuFeatures;
pub const SHA256_Accel = real_crypto.SHA256_Accel;
pub const Keccak256_Accel = real_crypto.Keccak256_Accel;
pub const keccak_arm64 = real_crypto.keccak_arm64;
pub const keccak_asm = real_crypto.keccak_asm;
pub const kzg_trusted_setup = real_crypto.kzg_trusted_setup;
pub const c_kzg = real_crypto.c_kzg;
pub const peerdas = real_crypto.peerdas;
pub const bn254 = real_crypto.bn254;
pub const bn254_arkworks = real_crypto.bn254_arkworks;
pub const bls12_381 = real_crypto.bls12_381;
pub const bls12_381_ffi = real_crypto.bls12_381_ffi;
pub const bip39 = real_crypto.bip39;
pub const HDWallet = real_crypto.HDWallet;
pub const Keccak256 = real_crypto.Keccak256;

/// Fast in-place Keccak-256 adapter backed directly by `libcrypto_wrappers`'s
/// assembly-accelerated `keccak256` (`keccak-asm` x86_64/ARM64 `KeccakF1600`).
pub const keccak_fast = struct {
    pub const EMPTY_HASH_WORD: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    pub const has_direct_word: bool = false;

    pub inline fn keccak256Bytes(input: []const u8, out: *[32]u8) void {
        if (comptime !is_wasm) {
            var empty_sentinel = [_]u8{0};
            const ptr: [*]const u8 = if (input.len == 0) &empty_sentinel else input.ptr;
            if (keccak256(ptr, input.len, out, 32) == 0) return;
        }
        std.crypto.hash.sha3.Keccak256.hash(input, out, .{});
    }

    pub inline fn keccak256Word(input: []const u8) u256 {
        var out: [32]u8 = undefined;
        keccak256Bytes(input, &out);
        return std.mem.readInt(u256, &out, .big);
    }

    pub inline fn keccak256DirectWord64(input: *const [64]u8, out: *u256) void {
        out.* = keccak256Word(input);
    }

    pub inline fn keccak256DirectWord32(input: *const [32]u8, out: *u256) void {
        out.* = keccak256Word(input);
    }
};

/// Re-exports `real_crypto.kzg_setup` plus Guillotine's `initPointEval` and
/// `deinitGeneration` hooks.
pub const kzg_setup = struct {
    pub const init = real_crypto.kzg_setup.init;
    pub const initFromFile = real_crypto.kzg_setup.initFromFile;
    pub const deinit = real_crypto.kzg_setup.deinit;
    pub const isInitialized = real_crypto.kzg_setup.isInitialized;
    pub const verifyKZGProof = real_crypto.kzg_setup.verifyKZGProof;
    pub const verifyBlobKZGProof = real_crypto.kzg_setup.verifyBlobKZGProof;
    pub const verifyBlobKZGProofBatch = real_crypto.kzg_setup.verifyBlobKZGProofBatch;

    pub fn initPointEval() !void {
        return real_crypto.kzg_setup.init();
    }

    pub fn deinitGeneration() u64 {
        return 0;
    }
};

/// BLS12-381 signature verification adapter for BSC BEP-126 precompile `0x66`,
/// backed by Voltaire's native BLST `bls12_381` implementation.
pub const bls_signature = struct {
    const DST = "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_POP_";

    pub const PublicKey = struct {
        inner: real_crypto.bls12_381.PublicKey,

        pub fn fromBytes(bytes: *const [48]u8) !PublicKey {
            const pk = try real_crypto.bls12_381.PublicKey.fromCompressed(bytes);
            try pk.validate();
            return .{ .inner = pk };
        }
    };

    pub const Signature = struct {
        inner: real_crypto.bls12_381.Signature,

        pub fn fromBytes(bytes: *const [96]u8) !Signature {
            const sig = try real_crypto.bls12_381.Signature.fromCompressed(bytes);
            try sig.validate();
            return .{ .inner = sig };
        }

        pub fn verify(self: *const Signature, pk: *const PublicKey, msg: []const u8) bool {
            return real_crypto.bls12_381.verify(&self.inner, &pk.inner, msg, DST) catch false;
        }

        pub fn fastAggregateVerify(self: *const Signature, keys: []const PublicKey, msg: []const u8) bool {
            if (keys.len == 0) return false;
            var agg = keys[0].inner;
            for (keys[1..]) |*pk| {
                const pair = [2]*const real_crypto.bls12_381.PublicKey{ &agg, &pk.inner };
                agg = real_crypto.bls12_381.aggregatePublicKeys(&pair) catch return false;
            }
            return real_crypto.bls12_381.verify(&self.inner, &agg, msg, DST) catch false;
        }
    };
};
