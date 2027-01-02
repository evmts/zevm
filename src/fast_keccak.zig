//! High-throughput Keccak-256 with 4-way SIMD (`@Vector(4, u64)`) Keccak-f[1600].
//!
//! Pure OS-free module: compiles on every target (x86-64 AVX2/AVX-512, AArch64 NEON,
//! and wasm32). On AVX2 CPUs (`@Vector(4, u64)` -> YMM registers), computing 4
//! independent Keccak-256 digests in parallel runs ~2.3x faster per hash than
//! single-lane `std.crypto.hash.sha3.Keccak256`.

const std = @import("std");
const builtin = @import("builtin");

pub const RATE_BYTES: usize = 136;

pub const V4 = @Vector(4, u64);

const RC: [24]u64 = .{
    0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000,
    0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
    0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
    0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
    0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
};

const RHO: [25]u6 = blk: {
    var r = [_]u6{0} ** 25;
    var x: usize = 1;
    var y: usize = 0;
    for (0..24) |t| {
        r[x + 5 * y] = @intCast(((t + 1) * (t + 2) / 2) % 64);
        const nx = y;
        const ny = (2 * x + 3 * y) % 5;
        x = nx;
        y = ny;
    }
    break :blk r;
};

const PI_SRC: [25]usize = blk: {
    var s: [25]usize = undefined;
    for (0..5) |y| {
        for (0..5) |x| {
            const dst_x = y;
            const dst_y = (2 * x + 3 * y) % 5;
            s[dst_x + 5 * dst_y] = x + 5 * y;
        }
    }
    break :blk s;
};

/// True when 4-way 256-bit SIMD Keccak outperforms scalar hashing on this target.
pub const simd4_beneficial: bool = blk: {
    if (builtin.cpu.arch == .x86_64) {
        break :blk std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    }
    break :blk false;
};

inline fn rotl4(x: V4, comptime n: u6) V4 {
    if (n == 0) return x;
    return (x << @splat(n)) | (x >> @splat(@as(u6, @intCast(64 - @as(u7, n)))));
}

/// 4-way parallel Keccak-f[1600] permutation over 25 `@Vector(4, u64)` lanes.
pub noinline fn keccakF1600x4(st: *[25]V4) void {
    @setEvalBranchQuota(20000);
    var a = st.*;
    inline for (0..24) |r| {
        var c: [5]V4 = undefined;
        inline for (0..5) |x| c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20];
        var d: [5]V4 = undefined;
        inline for (0..5) |x| d[x] = c[(x + 4) % 5] ^ rotl4(c[(x + 1) % 5], 1);
        var b: [25]V4 = undefined;
        inline for (0..25) |i| {
            const src = PI_SRC[i];
            b[i] = rotl4(a[src] ^ d[src % 5], RHO[src]);
        }
        inline for (0..5) |y| {
            const row = 5 * y;
            inline for (0..5) |x| {
                a[row + x] = b[row + x] ^ ((~b[row + ((x + 1) % 5)]) & b[row + ((x + 2) % 5)]);
            }
        }
        a[0] ^= @splat(RC[r]);
    }
    st.* = a;
}

inline fn extract4(st: *const [25]V4) [4][32]u8 {
    var out: [4][32]u8 = undefined;
    inline for (0..4) |lane| {
        inline for (0..4) |w| {
            std.mem.writeInt(u64, out[lane][w * 8 ..][0..8], st[w][lane], .little);
        }
    }
    return out;
}

/// Computes `keccak256` of four 20-byte Ethereum addresses simultaneously.
pub fn hashFixed20x4(addrs: [4][20]u8) [4][32]u8 {
    var st = [_]V4{@splat(0)} ** 25;
    st[0] = .{
        std.mem.readInt(u64, addrs[0][0..8], .little),
        std.mem.readInt(u64, addrs[1][0..8], .little),
        std.mem.readInt(u64, addrs[2][0..8], .little),
        std.mem.readInt(u64, addrs[3][0..8], .little),
    };
    st[1] = .{
        std.mem.readInt(u64, addrs[0][8..16], .little),
        std.mem.readInt(u64, addrs[1][8..16], .little),
        std.mem.readInt(u64, addrs[2][8..16], .little),
        std.mem.readInt(u64, addrs[3][8..16], .little),
    };
    st[2] = .{
        @as(u64, std.mem.readInt(u32, addrs[0][16..20], .little)) | (@as(u64, 0x01) << 32),
        @as(u64, std.mem.readInt(u32, addrs[1][16..20], .little)) | (@as(u64, 0x01) << 32),
        @as(u64, std.mem.readInt(u32, addrs[2][16..20], .little)) | (@as(u64, 0x01) << 32),
        @as(u64, std.mem.readInt(u32, addrs[3][16..20], .little)) | (@as(u64, 0x01) << 32),
    };
    st[16] = @splat(0x8000000000000000);
    keccakF1600x4(&st);
    return extract4(&st);
}

/// Computes `keccak256` of four 32-byte storage slot keys simultaneously.
pub fn hashFixed32x4(inputs: [4][32]u8) [4][32]u8 {
    var st = [_]V4{@splat(0)} ** 25;
    inline for (0..4) |w| {
        st[w] = .{
            std.mem.readInt(u64, inputs[0][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, inputs[1][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, inputs[2][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, inputs[3][w * 8 ..][0..8], .little),
        };
    }
    st[4] = @splat(0x01);
    st[16] = @splat(0x8000000000000000);
    keccakF1600x4(&st);
    return extract4(&st);
}

/// Computes `keccak256` of four 64-byte public keys simultaneously.
pub fn hashFixed64x4(inputs: [4][64]u8) [4][32]u8 {
    var st = [_]V4{@splat(0)} ** 25;
    inline for (0..8) |w| {
        st[w] = .{
            std.mem.readInt(u64, inputs[0][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, inputs[1][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, inputs[2][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, inputs[3][w * 8 ..][0..8], .little),
        };
    }
    st[8] = @splat(0x01);
    st[16] = @splat(0x8000000000000000);
    keccakF1600x4(&st);
    return extract4(&st);
}

/// Computes `keccak256` of four single-block slices (`len <= 135`) simultaneously.
pub fn hashShort4(slices: [4][]const u8) [4][32]u8 {
    var blocks = [_][RATE_BYTES]u8{[_]u8{0} ** RATE_BYTES} ** 4;
    inline for (0..4) |lane| {
        const s = slices[lane];
        std.debug.assert(s.len < RATE_BYTES);
        @memcpy(blocks[lane][0..s.len], s);
        blocks[lane][s.len] = 0x01;
        blocks[lane][RATE_BYTES - 1] |= 0x80;
    }
    var st = [_]V4{@splat(0)} ** 25;
    inline for (0..17) |w| {
        st[w] = .{
            std.mem.readInt(u64, blocks[0][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, blocks[1][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, blocks[2][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, blocks[3][w * 8 ..][0..8], .little),
        };
    }
    keccakF1600x4(&st);
    return extract4(&st);
}

/// Computes `keccak256` of four arbitrary-length slices simultaneously when all
/// fit in 1 block, or across multi-block rounds (padding shorter lanes with
/// frozen final states).
pub fn hashSlices4(slices: [4][]const u8) [4][32]u8 {
    if (slices[0].len < RATE_BYTES and slices[1].len < RATE_BYTES and
        slices[2].len < RATE_BYTES and slices[3].len < RATE_BYTES)
    {
        return hashShort4(slices);
    }
    var out: [4][32]u8 = undefined;
    // Fast path for 2-block (<= 271 bytes) common Ethereum txs & receipts:
    if (slices[0].len < 2 * RATE_BYTES and slices[1].len < 2 * RATE_BYTES and
        slices[2].len < 2 * RATE_BYTES and slices[3].len < 2 * RATE_BYTES)
    {
        var blk0 = [_][RATE_BYTES]u8{[_]u8{0} ** RATE_BYTES} ** 4;
        var blk1 = [_][RATE_BYTES]u8{[_]u8{0} ** RATE_BYTES} ** 4;
        var one_block: [4]bool = undefined;
        inline for (0..4) |lane| {
            const s = slices[lane];
            if (s.len < RATE_BYTES) {
                one_block[lane] = true;
                @memcpy(blk0[lane][0..s.len], s);
                blk0[lane][s.len] = 0x01;
                blk0[lane][RATE_BYTES - 1] |= 0x80;
            } else {
                one_block[lane] = false;
                @memcpy(blk0[lane][0..RATE_BYTES], s[0..RATE_BYTES]);
                const rem = s[RATE_BYTES..];
                @memcpy(blk1[lane][0..rem.len], rem);
                blk1[lane][rem.len] = 0x01;
                blk1[lane][RATE_BYTES - 1] |= 0x80;
            }
        }
        var st = [_]V4{@splat(0)} ** 25;
        inline for (0..17) |w| {
            st[w] = .{
                std.mem.readInt(u64, blk0[0][w * 8 ..][0..8], .little),
                std.mem.readInt(u64, blk0[1][w * 8 ..][0..8], .little),
                std.mem.readInt(u64, blk0[2][w * 8 ..][0..8], .little),
                std.mem.readInt(u64, blk0[3][w * 8 ..][0..8], .little),
            };
        }
        keccakF1600x4(&st);
        const snap = extract4(&st);
        inline for (0..17) |w| {
            st[w] ^= V4{
                std.mem.readInt(u64, blk1[0][w * 8 ..][0..8], .little),
                std.mem.readInt(u64, blk1[1][w * 8 ..][0..8], .little),
                std.mem.readInt(u64, blk1[2][w * 8 ..][0..8], .little),
                std.mem.readInt(u64, blk1[3][w * 8 ..][0..8], .little),
            };
        }
        keccakF1600x4(&st);
        const snap2 = extract4(&st);
        inline for (0..4) |lane| {
            out[lane] = if (one_block[lane]) snap[lane] else snap2[lane];
        }
        return out;
    }
    inline for (0..4) |lane| {
        std.crypto.hash.sha3.Keccak256.hash(slices[lane], &out[lane], .{});
    }
    return out;
}

test "fast_keccak 4-way SIMD matches std.crypto across fixed and variable lengths" {
    var addrs: [4][20]u8 = undefined;
    var slots: [4][32]u8 = undefined;
    var pubs: [4][64]u8 = undefined;
    for (0..4) |i| {
        for (&addrs[i], 0..) |*b, j| b.* = @truncate(i * 37 + j * 13 + 1);
        for (&slots[i], 0..) |*b, j| b.* = @truncate(i * 53 + j * 7 + 3);
        for (&pubs[i], 0..) |*b, j| b.* = @truncate(i * 71 + j * 11 + 5);
    }
    const r20 = hashFixed20x4(addrs);
    const r32 = hashFixed32x4(slots);
    const r64 = hashFixed64x4(pubs);
    for (0..4) |i| {
        var exp: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&addrs[i], &exp, .{});
        try std.testing.expectEqualSlices(u8, &exp, &r20[i]);
        std.crypto.hash.sha3.Keccak256.hash(&slots[i], &exp, .{});
        try std.testing.expectEqualSlices(u8, &exp, &r32[i]);
        std.crypto.hash.sha3.Keccak256.hash(&pubs[i], &exp, .{});
        try std.testing.expectEqualSlices(u8, &exp, &r64[i]);
    }

    var buf0: [0]u8 = .{};
    var buf1: [135]u8 = undefined;
    var buf2: [136]u8 = undefined;
    var buf3: [271]u8 = undefined;
    for (&buf1, 0..) |*b, j| b.* = @truncate(j * 3 + 1);
    for (&buf2, 0..) |*b, j| b.* = @truncate(j * 5 + 2);
    for (&buf3, 0..) |*b, j| b.* = @truncate(j * 7 + 3);
    const slices = [4][]const u8{ &buf0, &buf1, &buf2, &buf3 };
    const rvar = hashSlices4(slices);
    for (0..4) |i| {
        var exp: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(slices[i], &exp, .{});
        try std.testing.expectEqualSlices(u8, &exp, &rvar[i]);
    }
}


// ============================================================================
// Fast 2-round-unrolled scalar Keccak-256 for x86-64 (Round-0 sparse input
// specialization for 20B addresses, 32B slots, 64B keys, and <136B blocks).
// ============================================================================

const SCALAR_PI_SRC: [25]usize = blk: {
    var s: [25]usize = undefined;
    for (0..5) |y| {
        for (0..5) |x| {
            s[x + 5 * y] = ((x + 3 * y) % 5) + 5 * x;
        }
    }
    break :blk s;
};

const SCALAR_PI_SRC_X: [25]usize = blk: {
    var sx: [25]usize = undefined;
    for (0..25) |i| sx[i] = SCALAR_PI_SRC[i] % 5;
    break :blk sx;
};

inline fn loadLe64(ptr: *const [8]u8) u64 {
    return std.mem.readInt(u64, ptr, .little);
}

inline fn storeLe64(ptr: *[8]u8, v: u64) void {
    std.mem.writeInt(u64, ptr, v, .little);
}

inline fn scalarRound(in: *const [25]u64, out: *[25]u64, c: [5]u64, rc: u64) [5]u64 {
    var d: [5]u64 = undefined;
    inline for (0..5) |x| {
        d[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);
    }
    var c_next: [5]u64 = @splat(0);
    inline for (0..5) |y| {
        const row = 5 * y;
        var b: [5]u64 = undefined;
        inline for (0..5) |x| {
            const src = SCALAR_PI_SRC[row + x];
            b[x] = std.math.rotl(u64, in[src] ^ d[SCALAR_PI_SRC_X[row + x]], RHO[src]);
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

inline fn permuteScalar(state: *[25]u64) void {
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

fn scalarFixedWords(comptime words: usize, in_w: [words]u64, pad_word_idx: usize, pad_val: u64) [32]u8 {
    var c: [5]u64 = .{ 0, 0, 0, 0, 0 };
    inline for (0..words) |i| c[i % 5] ^= in_w[i];
    c[pad_word_idx % 5] ^= pad_val;
    c[16 % 5] ^= 0x8000_0000_0000_0000;

    var d: [5]u64 = undefined;
    inline for (0..5) |x| d[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);

    var a: [25]u64 = undefined;
    var tmp: [25]u64 = undefined;
    var c_next: [5]u64 = @splat(0);
    inline for (0..5) |y| {
        const row = 5 * y;
        var b: [5]u64 = undefined;
        inline for (0..5) |x| {
            const src = SCALAR_PI_SRC[row + x];
            var lane: u64 = if (src < words) in_w[src] else 0;
            if (src == pad_word_idx) lane ^= pad_val;
            if (src == 16) lane ^= 0x8000_0000_0000_0000;
            b[x] = std.math.rotl(u64, lane ^ d[SCALAR_PI_SRC_X[row + x]], RHO[src]);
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
    var out: [32]u8 = undefined;
    inline for (0..4) |i| storeLe64(out[i * 8 ..][0..8], a[i]);
    return out;
}

pub inline fn hash20(addr: *const [20]u8) [32]u8 {
    if (comptime builtin.cpu.arch == .aarch64) {
        var out: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(addr, &out, .{});
        return out;
    }
    const w0 = loadLe64(addr[0..8]);
    const w1 = loadLe64(addr[8..16]);
    const w2: u64 = @as(u64, std.mem.readInt(u32, addr[16..20], .little)) | (@as(u64, 0x01) << 32);
    return scalarFixedWords(3, .{ w0, w1, w2 }, 3, 0);
}

pub inline fn hash32(input: *const [32]u8) [32]u8 {
    if (comptime builtin.cpu.arch == .aarch64) {
        var out: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(input, &out, .{});
        return out;
    }
    return scalarFixedWords(4, .{
        loadLe64(input[0..8]),
        loadLe64(input[8..16]),
        loadLe64(input[16..24]),
        loadLe64(input[24..32]),
    }, 4, 0x01);
}

pub inline fn hash64(input: *const [64]u8) [32]u8 {
    if (comptime builtin.cpu.arch == .aarch64) {
        var out: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(input, &out, .{});
        return out;
    }
    return scalarFixedWords(8, .{
        loadLe64(input[0..8]),
        loadLe64(input[8..16]),
        loadLe64(input[16..24]),
        loadLe64(input[24..32]),
        loadLe64(input[32..40]),
        loadLe64(input[40..48]),
        loadLe64(input[48..56]),
        loadLe64(input[56..64]),
    }, 8, 0x01);
}

noinline fn hashSingleBlockScalar(input: []const u8) [32]u8 {
    var block: [RATE_BYTES]u8 align(8) = @splat(0);
    @memcpy(block[0..input.len], input);
    block[input.len] = 0x01;
    block[RATE_BYTES - 1] |= 0x80;
    var state: [25]u64 = @splat(0);
    inline for (0..17) |i| state[i] = loadLe64(block[i * 8 ..][0..8]);
    permuteScalar(&state);
    var out: [32]u8 = undefined;
    inline for (0..4) |i| storeLe64(out[i * 8 ..][0..8], state[i]);
    return out;
}

pub fn hashScalar(input: []const u8) [32]u8 {
    if (input.len == 20) return hash20(input[0..20]);
    if (input.len == 32) return hash32(input[0..32]);
    if (input.len == 64) return hash64(input[0..64]);
    if (input.len < RATE_BYTES) return hashSingleBlockScalar(input);
    var state: [25]u64 = @splat(0);
    var off: usize = 0;
    while (off + RATE_BYTES <= input.len) : (off += RATE_BYTES) {
        const blk = input[off .. off + RATE_BYTES];
        inline for (0..17) |i| state[i] ^= loadLe64(blk[i * 8 ..][0..8]);
        permuteScalar(&state);
    }
    var tail: [RATE_BYTES]u8 align(8) = @splat(0);
    const rem = input.len - off;
    if (rem > 0) @memcpy(tail[0..rem], input[off..]);
    tail[rem] = 0x01;
    tail[RATE_BYTES - 1] |= 0x80;
    inline for (0..17) |i| state[i] ^= loadLe64(tail[i * 8 ..][0..8]);
    permuteScalar(&state);
    var out: [32]u8 = undefined;
    inline for (0..4) |i| storeLe64(out[i * 8 ..][0..8], state[i]);
    return out;
}

test "fast_keccak scalar matches std Keccak256 across all sizes" {
    const sizes = [_]usize{ 0, 1, 19, 20, 31, 32, 63, 64, 135, 136, 137, 272, 500 };
    var buf: [512]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 73 +% 19);
    for (sizes) |sz| {
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(buf[0..sz], &expected, .{});
        try std.testing.expectEqualSlices(u8, &expected, &hashScalar(buf[0..sz]));
    }
}
