//! RLPx frame codec: AES-256-CTR stream encryption and the keccak256 ingress/egress MACs.
//! Spec: https://github.com/ethereum/devp2p/blob/master/rlpx.md#framing
const std = @import("std");

/// frame-size is a 24-bit integer.
pub const max_frame_size: usize = (1 << 24) - 1;

/// Session secrets derived from the handshake.
pub const Secrets = struct {
    aes_secret: [32]u8,
    mac_secret: [32]u8,
    egress_mac: std.crypto.hash.sha3.Keccak256,
    ingress_mac: std.crypto.hash.sha3.Keccak256,
    remote_public_key: [64]u8,
};

pub const Error = error{
    FrameTooLarge,
    InvalidHeaderMac,
    InvalidFrameMac,
    InvalidFrameLength,
    NoPendingHeader,
    HeaderPending,
};

const CtrStream = struct {
    cipher: std.crypto.core.aes.AesEncryptCtx(std.crypto.core.aes.Aes256),
    counter: [16]u8,

    fn init(key: [32]u8) CtrStream {
        return .{ .cipher = std.crypto.core.aes.Aes256.initEnc(key), .counter = @as([16]u8, @splat(0)) };
    }

    /// Frames are always 16-byte aligned, so the keystream never splits a block.
    fn apply(self: *CtrStream, dst: []u8, src: []const u8) void {
        std.debug.assert(dst.len == src.len);
        std.debug.assert(src.len % 16 == 0);
        std.crypto.core.modes.ctr(@TypeOf(self.cipher), self.cipher, dst, src, self.counter, .big);
        const value = std.mem.readInt(u128, &self.counter, .big);
        std.mem.writeInt(u128, &self.counter, value +% @as(u128, @intCast(src.len / 16)), .big);
    }
};

const MacState = struct {
    cipher: std.crypto.core.aes.AesEncryptCtx(std.crypto.core.aes.Aes256),
    hash: std.crypto.hash.sha3.Keccak256,

    fn digest(self: *const MacState) [32]u8 {
        var copy = self.hash;
        var out: [32]u8 = undefined;
        copy.final(&out);
        return out;
    }

    fn compute(self: *MacState, sum: [16]u8, seed: [16]u8) [16]u8 {
        var block: [16]u8 = undefined;
        self.cipher.encrypt(&block, &sum);
        for (&block, seed) |*byte, seed_byte| byte.* ^= seed_byte;
        self.hash.update(&block);
        const out = self.digest();
        return out[0..16].*;
    }

    fn header(self: *MacState, header_ciphertext: [16]u8) [16]u8 {
        const sum = self.digest();
        return self.compute(sum[0..16].*, header_ciphertext);
    }

    fn frame(self: *MacState, frame_ciphertext: []const u8) [16]u8 {
        self.hash.update(frame_ciphertext);
        const seed = self.digest();
        return self.compute(seed[0..16].*, seed[0..16].*);
    }
};

fn padded(len: usize) usize {
    return (len + 15) / 16 * 16;
}

/// Encrypts and authenticates frames in both directions of one connection.
pub const FrameCodec = struct {
    egress_cipher: CtrStream,
    ingress_cipher: CtrStream,
    egress_mac: MacState,
    ingress_mac: MacState,
    pending_size: ?usize = null,

    pub fn init(secrets: Secrets) FrameCodec {
        const mac_cipher = std.crypto.core.aes.Aes256.initEnc(secrets.mac_secret);
        return .{
            .egress_cipher = CtrStream.init(secrets.aes_secret),
            .ingress_cipher = CtrStream.init(secrets.aes_secret),
            .egress_mac = .{ .cipher = mac_cipher, .hash = secrets.egress_mac },
            .ingress_mac = .{ .cipher = mac_cipher, .hash = secrets.ingress_mac },
        };
    }

    /// Returns `header-ciphertext || header-mac || frame-ciphertext || frame-mac`. Caller owns it.
    pub fn writeFrame(self: *FrameCodec, allocator: std.mem.Allocator, frame_data: []const u8) ![]u8 {
        if (frame_data.len > max_frame_size) return error.FrameTooLarge;
        const body_len = padded(frame_data.len);
        const out = try allocator.alloc(u8, 32 + body_len + 16);
        errdefer allocator.free(out);

        var header = @as([16]u8, @splat(0));
        std.mem.writeInt(u24, header[0..3], @intCast(frame_data.len), .big);
        // header-data = [capability-id = 0, context-id = 0]
        header[3] = 0xc2;
        header[4] = 0x80;
        header[5] = 0x80;
        self.egress_cipher.apply(out[0..16], &header);
        const header_mac = self.egress_mac.header(out[0..16].*);
        @memcpy(out[16..32], &header_mac);

        const body = out[32 .. 32 + body_len];
        @memset(body, 0);
        @memcpy(body[0..frame_data.len], frame_data);
        self.egress_cipher.apply(body, body);
        const frame_mac = self.egress_mac.frame(body);
        @memcpy(out[32 + body_len ..], &frame_mac);
        return out;
    }

    /// Authenticates and decrypts a 32-byte header block. Returns the number of
    /// bytes `readBody` needs next: the padded frame ciphertext plus its 16-byte MAC.
    pub fn readHeader(self: *FrameCodec, block: *const [32]u8) Error!usize {
        if (self.pending_size != null) return error.HeaderPending;
        const expected = self.ingress_mac.header(block[0..16].*);
        if (!std.crypto.timing_safe.eql([16]u8, expected, block[16..32].*)) return error.InvalidHeaderMac;
        var header: [16]u8 = undefined;
        self.ingress_cipher.apply(&header, block[0..16]);
        const size: usize = std.mem.readInt(u24, header[0..3], .big);
        self.pending_size = size;
        return padded(size) + 16;
    }

    /// Authenticates and decrypts the frame body announced by `readHeader`. Caller owns the frame-data.
    pub fn readBody(self: *FrameCodec, allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
        const size = self.pending_size orelse return error.NoPendingHeader;
        const body_len = padded(size);
        if (bytes.len != body_len + 16) return error.InvalidFrameLength;
        self.pending_size = null;
        const expected = self.ingress_mac.frame(bytes[0..body_len]);
        if (!std.crypto.timing_safe.eql([16]u8, expected, bytes[body_len..][0..16].*)) return error.InvalidFrameMac;
        const plain = try allocator.alloc(u8, body_len);
        defer allocator.free(plain);
        self.ingress_cipher.apply(plain, bytes[0..body_len]);
        return allocator.dupe(u8, plain[0..size]);
    }

    /// Decodes one complete frame held in memory. Caller owns the frame-data.
    pub fn readFrame(self: *FrameCodec, allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
        if (bytes.len < 32) return error.InvalidFrameLength;
        const rest = try self.readHeader(bytes[0..32]);
        if (bytes.len != 32 + rest) {
            self.pending_size = null;
            return error.InvalidFrameLength;
        }
        return self.readBody(allocator, bytes[32..]);
    }
};

fn testSecrets(swap: bool) Secrets {
    var egress = std.crypto.hash.sha3.Keccak256.init(.{});
    egress.update("egress");
    var ingress = std.crypto.hash.sha3.Keccak256.init(.{});
    ingress.update("ingress");
    return .{
        .aes_secret = @as([32]u8, @splat(0x11)),
        .mac_secret = @as([32]u8, @splat(0x22)),
        .egress_mac = if (swap) ingress else egress,
        .ingress_mac = if (swap) egress else ingress,
        .remote_public_key = @as([64]u8, @splat(0)),
    };
}

test "p2p rlpx frame codec roundtrip across sizes" {
    const allocator = std.testing.allocator;
    var sender = FrameCodec.init(testSecrets(false));
    var receiver = FrameCodec.init(testSecrets(true));
    const sizes = [_]usize{ 0, 1, 15, 16, 17, 255, 4096, 100_000 };
    for (sizes) |size| {
        const data = try allocator.alloc(u8, size);
        defer allocator.free(data);
        for (data, 0..) |*byte, i| byte.* = @truncate(i *% 31);
        const wire = try sender.writeFrame(allocator, data);
        defer allocator.free(wire);
        try std.testing.expectEqual(32 + padded(size) + 16, wire.len);
        const decoded = try receiver.readFrame(allocator, wire);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, data, decoded);
    }
}

test "p2p rlpx frame codec rejects tampered header and body" {
    const allocator = std.testing.allocator;
    var sender = FrameCodec.init(testSecrets(false));
    var receiver = FrameCodec.init(testSecrets(true));
    const wire = try sender.writeFrame(allocator, "ping");
    defer allocator.free(wire);
    var bad_header = wire[0..32].*;
    bad_header[3] ^= 1;
    try std.testing.expectError(error.InvalidHeaderMac, receiver.readHeader(&bad_header));

    var receiver2 = FrameCodec.init(testSecrets(true));
    const next = try receiver2.readHeader(wire[0..32]);
    const body = try allocator.dupe(u8, wire[32..]);
    defer allocator.free(body);
    try std.testing.expectEqual(next, body.len);
    body[0] ^= 1;
    try std.testing.expectError(error.InvalidFrameMac, receiver2.readBody(allocator, body));
    try std.testing.expectError(error.NoPendingHeader, receiver2.readBody(allocator, body));
}
