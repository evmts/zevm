//! Minimal EVM assembler with labels, plus the deterministic contract set the
//! parity workload deploys. Each contract exercises one execution area so a
//! divergence names its cause: storage writes and clears, logs, reverts,
//! out-of-gas, precompiles, environment opcodes, CREATE/CREATE2/SELFDESTRUCT,
//! and nested value-bearing calls.
const std = @import("std");

pub const Op = enum(u8) {
    stop = 0x00,
    add = 0x01,
    mul = 0x02,
    sub = 0x03,
    iszero = 0x15,
    keccak256 = 0x20,
    balance = 0x31,
    caller = 0x33,
    callvalue = 0x34,
    calldataload = 0x35,
    calldatasize = 0x36,
    calldatacopy = 0x37,
    codecopy = 0x39,
    gasprice = 0x3a,
    returndatasize = 0x3d,
    coinbase = 0x41,
    timestamp = 0x42,
    number = 0x43,
    prevrandao = 0x44,
    chainid = 0x46,
    selfbalance = 0x47,
    basefee = 0x48,
    blobhash = 0x49,
    blobbasefee = 0x4a,
    pop = 0x50,
    mload = 0x51,
    mstore = 0x52,
    sload = 0x54,
    sstore = 0x55,
    jump = 0x56,
    jumpi = 0x57,
    gas = 0x5a,
    jumpdest = 0x5b,
    tload = 0x5c,
    tstore = 0x5d,
    mcopy = 0x5e,
    push0 = 0x5f,
    push1 = 0x60,
    push2 = 0x61,
    dup1 = 0x80,
    dup2 = 0x81,
    dup4 = 0x83,
    dup6 = 0x85,
    swap1 = 0x90,
    log0 = 0xa0,
    log3 = 0xa3,
    create = 0xf0,
    call = 0xf1,
    @"return" = 0xf3,
    create2 = 0xf5,
    staticcall = 0xfa,
    revert = 0xfd,
    invalid = 0xfe,
    selfdestruct = 0xff,
};

const max_labels: usize = 8;

pub const Asm = struct {
    allocator: std.mem.Allocator,
    code: std.ArrayListUnmanaged(u8) = .empty,
    labels: [max_labels]?u16 = @as([max_labels]?u16, @splat(null)),
    fixups: std.ArrayListUnmanaged(Fixup) = .empty,

    const Fixup = struct { at: usize, label: u8 };

    pub fn init(allocator: std.mem.Allocator) Asm {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Asm) void {
        self.code.deinit(self.allocator);
        self.fixups.deinit(self.allocator);
    }

    pub fn op(self: *Asm, o: Op) !void {
        try self.code.append(self.allocator, @backingInt(o));
    }

    pub fn ops(self: *Asm, list: []const Op) !void {
        for (list) |o| try self.op(o);
    }

    /// Shortest PUSH for `value`; PUSH0 for zero.
    pub fn push(self: *Asm, value: u256) !void {
        if (value == 0) return self.op(.push0);
        const len: usize = (256 - @clz(value) + 7) / 8;
        var be: [32]u8 = undefined;
        std.mem.writeInt(u256, &be, value, .big);
        try self.code.append(self.allocator, @backingInt(Op.push1) + @as(u8, @intCast(len - 1)));
        try self.code.appendSlice(self.allocator, be[32 - len ..]);
    }

    /// Emits JUMPDEST and binds `id` to it.
    pub fn label(self: *Asm, id: u8) !void {
        std.debug.assert(id < max_labels and self.labels[id] == null);
        self.labels[id] = @intCast(self.code.items.len);
        try self.op(.jumpdest);
    }

    /// PUSH2 of label `id`, patched by `finish`.
    pub fn pushLabel(self: *Asm, id: u8) !void {
        std.debug.assert(id < max_labels);
        try self.op(.push2);
        try self.fixups.append(self.allocator, .{ .at = self.code.items.len, .label = id });
        try self.code.appendSlice(self.allocator, &.{ 0, 0 });
    }

    /// Patches label references and returns the bytecode, owned by `allocator`.
    pub fn finish(self: *Asm) ![]u8 {
        for (self.fixups.items) |f| {
            const target = self.labels[f.label] orelse return error.UnboundLabel;
            std.mem.writeInt(u16, self.code.items[f.at..][0..2], target, .big);
        }
        self.fixups.clearRetainingCapacity();
        return self.code.toOwnedSlice(self.allocator);
    }
};

/// Calldata `[base, count, keep]`: for i = count..1 writes
/// `slot(base + i) = (i + NUMBER) * keep`, so `keep = 0` clears slots.
pub fn storageLoop(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.push(0);
    try a.op(.calldataload);
    try a.push(32);
    try a.op(.calldataload);
    try a.label(0);
    try a.ops(&.{ .dup1, .iszero });
    try a.pushLabel(1);
    try a.op(.jumpi);
    try a.ops(&.{ .dup1, .number, .add });
    try a.push(64);
    try a.ops(&.{ .calldataload, .mul, .dup2, .dup4, .add, .sstore });
    try a.push(1);
    try a.ops(&.{ .swap1, .sub });
    try a.pushLabel(0);
    try a.op(.jump);
    try a.label(1);
    try a.op(.stop);
    return a.finish();
}

pub const log_topic: u256 = 0xfeedfacecafebeef00000000000000000000000000000000000000000000beef;

/// Calldata `[count]`: emits `count` LOG3(data = i, topics = [log_topic, i,
/// CALLER]) and one empty LOG0.
pub fn logEmitter(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.push(0);
    try a.op(.calldataload);
    try a.label(0);
    try a.ops(&.{ .dup1, .iszero });
    try a.pushLabel(1);
    try a.op(.jumpi);
    try a.op(.dup1);
    try a.push(0);
    try a.ops(&.{ .mstore, .caller, .dup2 });
    try a.push(log_topic);
    try a.push(32);
    try a.push(0);
    try a.op(.log3);
    try a.push(1);
    try a.ops(&.{ .swap1, .sub });
    try a.pushLabel(0);
    try a.op(.jump);
    try a.label(1);
    try a.push(0);
    try a.push(0);
    try a.ops(&.{ .log0, .stop });
    return a.finish();
}

/// Writes slot 1, then REVERTs with 32 bytes of data.
pub fn reverter(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.push(1);
    try a.push(1);
    try a.op(.sstore);
    try a.push(0xdead);
    try a.push(0);
    try a.op(.mstore);
    try a.push(32);
    try a.push(0);
    try a.op(.revert);
    return a.finish();
}

/// Infinite loop: every call runs out of gas.
pub fn gasBurner(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.label(0);
    try a.pushLabel(0);
    try a.op(.jump);
    return a.finish();
}

/// Every precompile address the workload probes: the Prague set (0x01..0x11)
/// plus 0x100, which is an empty account before Osaka.
pub const precompiles = [_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 0x100 };

/// Copies calldata to memory and STATICCALLs each precompile with 60k gas;
/// stores the success flag at `0x1000 + p` and the first output word at `p`.
pub fn precompileCaller(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.op(.calldatasize);
    try a.push(0);
    try a.push(0);
    try a.op(.calldatacopy);
    for (precompiles) |p| {
        try a.push(0);
        try a.push(0x200);
        try a.op(.mstore);
        try a.push(32);
        try a.push(0x200);
        try a.op(.calldatasize);
        try a.push(0);
        try a.push(p);
        try a.push(60_000);
        try a.op(.staticcall);
        try a.push(0x1000 + @as(u256, p));
        try a.op(.sstore);
        try a.push(0x200);
        try a.op(.mload);
        try a.push(p);
        try a.op(.sstore);
    }
    try a.op(.stop);
    return a.finish();
}

/// Stores environment and newer-fork opcode results (TSTORE/TLOAD, BLOBHASH,
/// BLOBBASEFEE, BASEFEE, GASPRICE, SELFBALANCE, CHAINID, PREVRANDAO,
/// TIMESTAMP, CALLER, MCOPY, KECCAK256, BALANCE(COINBASE)) in slots 2..14.
pub fn envProbe(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.op(.callvalue);
    try a.push(7);
    try a.op(.add);
    try a.push(1);
    try a.op(.tstore);
    try a.push(1);
    try a.op(.tload);
    try a.push(2);
    try a.op(.sstore);
    try a.push(0);
    try a.op(.blobhash);
    try a.push(3);
    try a.op(.sstore);
    const simple = [_]Op{ .blobbasefee, .basefee, .gasprice, .selfbalance, .chainid, .prevrandao, .timestamp, .caller };
    for (simple, 4..) |o, slot| {
        try a.op(o);
        try a.push(slot);
        try a.op(.sstore);
    }
    try a.op(.number);
    try a.push(0);
    try a.op(.mstore);
    try a.push(32);
    try a.push(0);
    try a.push(32);
    try a.op(.mcopy);
    try a.push(32);
    try a.op(.mload);
    try a.push(12);
    try a.op(.sstore);
    try a.op(.calldatasize);
    try a.push(0);
    try a.push(0);
    try a.op(.calldatacopy);
    try a.op(.calldatasize);
    try a.push(0);
    try a.op(.keccak256);
    try a.push(13);
    try a.op(.sstore);
    try a.ops(&.{ .coinbase, .balance });
    try a.push(14);
    try a.ops(&.{ .sstore, .stop });
    return a.finish();
}

/// Child init code: stores 0x2a at slot 0, deploys the 1-byte runtime 0x00.
const child_initcode = [_]u8{ 0x60, 0x2a, 0x5f, 0x55, 0x60, 0x01, 0x5f, 0xf3 };
/// Init code that SELFDESTRUCTs to its creator (EIP-6780 same-tx deletion).
const doomed_initcode = [_]u8{ 0x33, 0xff };

fn leftAligned(bytes: []const u8) u256 {
    var word = @as([32]u8, @splat(0));
    @memcpy(word[0..bytes.len], bytes);
    return std.mem.readInt(u256, &word, .big);
}

/// Calldata `[salt]`: CREATE a child (slot 0x100), CREATE2 a child with
/// `salt` (slot 0x101; a reused salt collides and stores 0), CALL the CREATE2
/// child with 1 wei (slot 0x102), and CREATE a self-destructing child with
/// 5 wei (slot 0x103).
pub fn factory(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.push(leftAligned(&child_initcode));
    try a.push(0);
    try a.op(.mstore);
    try a.push(child_initcode.len);
    try a.push(0);
    try a.push(0);
    try a.op(.create);
    try a.push(0x100);
    try a.op(.sstore);
    try a.push(0);
    try a.op(.calldataload);
    try a.push(child_initcode.len);
    try a.push(0);
    try a.push(0);
    try a.ops(&.{ .create2, .dup1 });
    try a.push(0x101);
    try a.op(.sstore);
    for (0..4) |_| try a.push(0);
    try a.push(1);
    try a.ops(&.{ .dup6, .gas, .call });
    try a.push(0x102);
    try a.ops(&.{ .sstore, .pop });
    try a.push(leftAligned(&doomed_initcode));
    try a.push(0);
    try a.op(.mstore);
    try a.push(doomed_initcode.len);
    try a.push(0);
    try a.push(5);
    try a.op(.create);
    try a.push(0x103);
    try a.ops(&.{ .sstore, .stop });
    return a.finish();
}

/// Calldata `[target, payload...]`: CALLs `target` with CALLVALUE and the
/// payload, stores success at slot 0 and RETURNDATASIZE at slot 1.
pub fn router(allocator: std.mem.Allocator) ![]u8 {
    var a = Asm.init(allocator);
    defer a.deinit();
    try a.push(32);
    try a.ops(&.{ .calldatasize, .sub });
    try a.push(32);
    try a.push(0);
    try a.op(.calldatacopy);
    try a.push(0);
    try a.push(0);
    try a.push(32);
    try a.ops(&.{ .calldatasize, .sub });
    try a.push(0);
    try a.op(.callvalue);
    try a.push(0);
    try a.ops(&.{ .calldataload, .gas, .call });
    try a.push(0);
    try a.ops(&.{ .sstore, .returndatasize });
    try a.push(1);
    try a.ops(&.{ .sstore, .stop });
    return a.finish();
}

/// Init code that copies `runtime` from its own tail and returns it.
pub fn deployer(allocator: std.mem.Allocator, runtime: []const u8) ![]u8 {
    const header_len: u16 = 13;
    const len: u16 = @intCast(runtime.len);
    const out = try allocator.alloc(u8, header_len + runtime.len);
    var header: [header_len]u8 = undefined;
    header[0] = 0x61; // PUSH2 len
    std.mem.writeInt(u16, header[1..3], len, .big);
    header[3] = 0x61; // PUSH2 header_len
    std.mem.writeInt(u16, header[4..6], header_len, .big);
    header[6] = 0x5f; // PUSH0
    header[7] = 0x39; // CODECOPY
    header[8] = 0x61; // PUSH2 len
    std.mem.writeInt(u16, header[9..11], len, .big);
    header[11] = 0x5f; // PUSH0
    header[12] = 0xf3; // RETURN
    @memcpy(out[0..header_len], &header);
    @memcpy(out[header_len..], runtime);
    return out;
}

test "push uses the shortest encoding and PUSH0 for zero" {
    var a = Asm.init(std.testing.allocator);
    defer a.deinit();
    try a.push(0);
    try a.push(0x2a);
    try a.push(0x1234);
    const code = try a.finish();
    defer std.testing.allocator.free(code);
    try std.testing.expectEqualSlices(u8, &.{ 0x5f, 0x60, 0x2a, 0x61, 0x12, 0x34 }, code);
}

test "labels patch forward and backward jumps" {
    var a = Asm.init(std.testing.allocator);
    defer a.deinit();
    try a.label(0);
    try a.pushLabel(1);
    try a.op(.jump);
    try a.label(1);
    try a.pushLabel(0);
    try a.op(.jump);
    const code = try a.finish();
    defer std.testing.allocator.free(code);
    try std.testing.expectEqualSlices(u8, &.{ 0x5b, 0x61, 0x00, 0x05, 0x56, 0x5b, 0x61, 0x00, 0x00, 0x56 }, code);
}

test "deployer returns the runtime from its tail" {
    const code = try deployer(std.testing.allocator, &.{ 0xaa, 0xbb });
    defer std.testing.allocator.free(code);
    try std.testing.expectEqual(@as(usize, 15), code.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x61, 0x00, 0x02, 0x61, 0x00, 0x0d }, code[0..6]);
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, code[13..]);
}
