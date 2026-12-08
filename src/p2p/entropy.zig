const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const enode = @import("enode.zig");

const Generator = std.Random.DefaultCsprng;

pub fn init() !Generator {
    var seed: [Generator.secret_seed_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    try native_io.handle().randomSecure(&seed);
    return .init(seed);
}

pub fn clear(generator: *Generator) void {
    std.crypto.secureZero(u8, std.mem.asBytes(generator));
}

pub fn generateNodeKey() !enode.NodeKey {
    var generator = try init();
    defer clear(&generator);
    return enode.NodeKey.generate(generator.random());
}
