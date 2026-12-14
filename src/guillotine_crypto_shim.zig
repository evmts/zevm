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

/// Zero-FFI Keccak-256 adapter for Guillotine's `KECCAK256` opcode, `keccak_cache`,
/// and JIT direct-word trampolines.
/// - On ARMv8.2-A with FEAT_SHA3 (Apple Silicon / Graviton), delegates to Voltaire's
///   hardware `eor3`/`rax1`/`xar`/`bcax` `keccak_arm64` implementation.
/// - On x86-64 / portable targets, executes Round-0 specialized 2-round-unrolled
///   Keccak-f[1600] inline for 32B/64B/single-block (<136B) inputs with zero C-FFI
///   crossing, and uses `libcrypto_wrappers`'s assembly `keccak256` for larger buffers.
pub const keccak_fast = struct {
    pub const EMPTY_HASH_WORD: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    pub const EMPTY_HASH_BYTES: [32]u8 = .{
        0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c,
        0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
        0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b,
        0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
    };
    pub const has_direct_word: bool = true;

    const RATE_BYTES: usize = 136;
    const RATE_WORDS: usize = 17;

    const RC: [24]u64 = .{
        0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000,
        0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
        0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    };

    const RHO: [25]u6 = .{
        0,  1,  62, 28, 27,
        36, 44, 6,  55, 20,
        3,  10, 43, 25, 39,
        41, 45, 15, 21, 8,
        18, 2,  61, 56, 14,
    };

    const PI_SRC: [25]usize = blk: {
        var s: [25]usize = undefined;
        for (0..5) |y| {
            for (0..5) |x| {
                s[x + 5 * y] = ((x + 3 * y) % 5) + 5 * x;
            }
        }
        break :blk s;
    };

    const PI_SRC_X: [25]usize = blk: {
        var sx: [25]usize = undefined;
        for (0..5) |y| {
            for (0..5) |x| {
                sx[x + 5 * y] = (x + 3 * y) % 5;
            }
        }
        break :blk sx;
    };

    inline fn loadLe64(bytes: *const [8]u8) u64 {
        return std.mem.littleToNative(u64, @bitCast(bytes.*));
    }

    inline fn words4ToWord(w: [4]u64) u256 {
        const l3: u64 = @byteSwap(w[0]);
        const l2: u64 = @byteSwap(w[1]);
        const l1: u64 = @byteSwap(w[2]);
        const l0: u64 = @byteSwap(w[3]);
        return (@as(u256, l3) << 192) | (@as(u256, l2) << 128) | (@as(u256, l1) << 64) | @as(u256, l0);
    }

    inline fn words4ToBytes(w: [4]u64, out: *[32]u8) void {
        inline for (0..4) |i| {
            out[i * 8 ..][0..8].* = @bitCast(std.mem.nativeToLittle(u64, w[i]));
        }
    }

    inline fn scalarRound(in: *const [25]u64, out: *[25]u64, c_in: [5]u64, rc: u64) [5]u64 {
        var d: [5]u64 = undefined;
        inline for (0..5) |x| {
            d[x] = c_in[(x + 4) % 5] ^ std.math.rotl(u64, c_in[(x + 1) % 5], 1);
        }
        var c_next: [5]u64 = @splat(0);
        inline for (0..5) |y| {
            const row = 5 * y;
            var b: [5]u64 = undefined;
            inline for (0..5) |x| {
                const src = PI_SRC[row + x];
                b[x] = std.math.rotl(u64, in[src] ^ d[PI_SRC_X[row + x]], RHO[src]);
            }
            inline for (0..5) |x| {
                var v = b[x] ^ (~b[(x + 1) % 5] & b[(x + 2) % 5]);
                if (comptime y == 0 and x == 0) v ^= rc;
                out[row + x] = v;
                c_next[x] ^= v;
            }
        }
        return c_next;
    }

    noinline fn permuteScalar(state: *[25]u64) void {
        var tmp: [25]u64 = undefined;
        var c: [5]u64 = undefined;
        inline for (0..5) |x| {
            c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20];
        }
        var r: usize = 0;
        while (r < 24) : (r += 2) {
            c = scalarRound(state, &tmp, c, RC[r]);
            c = scalarRound(&tmp, state, c, RC[r + 1]);
        }
    }

    noinline fn scalarFixedHash(comptime words: usize, input: *const [words * 8]u8) [4]u64 {
        var in_w: [words]u64 = undefined;
        inline for (0..words) |i| in_w[i] = loadLe64(input[i * 8 ..][0..8]);
        var c: [5]u64 = undefined;
        if (words == 4) {
            c = .{ in_w[0], in_w[1] ^ 0x8000_0000_0000_0000, in_w[2], in_w[3], 0x01 };
        } else {
            c = .{
                in_w[0] ^ in_w[5],
                in_w[1] ^ in_w[6] ^ 0x8000_0000_0000_0000,
                in_w[2] ^ in_w[7],
                in_w[3] ^ 0x01,
                in_w[4],
            };
        }
        var d: [5]u64 = undefined;
        inline for (0..5) |x| d[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);
        var a: [25]u64 = undefined;
        var tmp: [25]u64 = undefined;
        var c_next: [5]u64 = @splat(0);
        inline for (0..5) |y| {
            const row = 5 * y;
            var b: [5]u64 = undefined;
            inline for (0..5) |x| {
                const src = PI_SRC[row + x];
                const lane: u64 = if (src < words)
                    in_w[src]
                else if (src == words)
                    0x01
                else if (src == RATE_WORDS - 1)
                    0x8000_0000_0000_0000
                else
                    0;
                b[x] = std.math.rotl(u64, lane ^ d[PI_SRC_X[row + x]], RHO[src]);
            }
            inline for (0..5) |x| {
                var v = b[x] ^ (~b[(x + 1) % 5] & b[(x + 2) % 5]);
                if (comptime y == 0 and x == 0) v ^= RC[0];
                tmp[row + x] = v;
                c_next[x] ^= v;
            }
        }
        c = scalarRound(&tmp, &a, c_next, RC[1]);
        var r: usize = 2;
        while (r < 24) : (r += 2) {
            c = scalarRound(&a, &tmp, c, RC[r]);
            c = scalarRound(&tmp, &a, c, RC[r + 1]);
        }
        return .{ a[0], a[1], a[2], a[3] };
    }

    noinline fn scalarSingleBlock(input: []const u8) [4]u64 {
        std.debug.assert(input.len < RATE_BYTES);
        var block: [RATE_BYTES]u8 align(8) = @splat(0);
        @memcpy(block[0..input.len], input);
        block[input.len] = 0x01;
        block[RATE_BYTES - 1] |= 0x80;
        var state: [25]u64 = @splat(0);
        inline for (0..RATE_WORDS) |i| state[i] = loadLe64(block[i * 8 ..][0..8]);
        permuteScalar(&state);
        return .{ state[0], state[1], state[2], state[3] };
    }

    pub inline fn keccak256Bytes(input: []const u8, out: *[32]u8) void {
        if (input.len == 0) {
            out.* = EMPTY_HASH_BYTES;
            return;
        }
        if (comptime real_crypto.keccak_arm64.has_arm64_sha3) {
            real_crypto.keccak_arm64.hash(input, out);
            return;
        }
        if (input.len == 32) {
            words4ToBytes(scalarFixedHash(4, input[0..32]), out);
            return;
        }
        if (input.len == 64) {
            words4ToBytes(scalarFixedHash(8, input[0..64]), out);
            return;
        }
        if (input.len < RATE_BYTES) {
            words4ToBytes(scalarSingleBlock(input), out);
            return;
        }
        if (comptime !is_wasm) {
            if (keccak256(input.ptr, input.len, out, 32) == 0) return;
        }
        std.crypto.hash.sha3.Keccak256.hash(input, out, .{});
    }

    pub inline fn keccak256Word(input: []const u8) u256 {
        if (input.len == 0) return EMPTY_HASH_WORD;
        if (comptime !real_crypto.keccak_arm64.has_arm64_sha3) {
            if (input.len == 32) return words4ToWord(scalarFixedHash(4, input[0..32]));
            if (input.len == 64) return words4ToWord(scalarFixedHash(8, input[0..64]));
            if (input.len < RATE_BYTES) return words4ToWord(scalarSingleBlock(input));
        }
        var out: [32]u8 = undefined;
        keccak256Bytes(input, &out);
        return std.mem.readInt(u256, &out, .big);
    }

    pub noinline fn keccak256DirectWord64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
        out.* = keccak256Word(input);
        return 0;
    }

    pub noinline fn keccak256DirectWord32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
        out.* = keccak256Word(input);
        return 0;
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
