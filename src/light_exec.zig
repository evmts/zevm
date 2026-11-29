//! Request-local execution environment for a consensus-verified light head.
const std = @import("std");
const primitives = @import("primitives");
const evm = @import("guillotine_mini");
const blocks = @import("light_query_block.zig");

pub const LightProofHost = @import("light_exec/cache.zig").LightProofHost;

pub fn blockContext(
    chain_id: u64,
    blob_base_fee: u256,
    header: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) evm.BlockContext {
    return .{
        .chain_id = chain_id,
        .block_number = header.block_number,
        .block_timestamp = header.timestamp,
        .block_coinbase = .{ .bytes = header.fee_recipient },
        .block_prevrandao = std.mem.readInt(u256, &header.prev_randao, .big),
        .block_difficulty = 0,
        .block_gas_limit = header.gas_limit,
        .block_base_fee = header.base_fee_per_gas,
        .blob_base_fee = blob_base_fee,
    };
}

pub const Session = struct {
    cache: *LightProofHost,
    state: *evm.StateOverlayHost,
    fork: evm.Hardfork,
    number: u64,
    header: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    ancestors: [256][32]u8 = undefined,
    ancestor_count: usize = 0,
    hashes: [256][32]u8 = @splat(@splat(0)),

    pub fn hardforkForBlockContext(self: *const Session, _: evm.BlockContext) evm.Hardfork {
        return self.fork;
    }

    pub fn check(self: *const Session) !void {
        if (self.cache.failure) |err| return err;
        if (self.state.err) |err| return err;
    }

    // Resolve only BLOCKHASH operands actually executed. The immediate parent
    // comes from the selected header. Older links are authenticated by hashing
    // the RLP of each intervening header against its known child's parentHash.
    pub fn inspector(self: *Session) evm.Inspector {
        return .{
            .ptr = self,
            .vtable = &.{ .onOpcode = blockHashOpcode },
            .opcode_mask = evm.OpcodeMask.fromOpcodes(&.{0x40}),
        };
    }

    fn blockHashOpcode(ptr: *anyopaque, event: evm.inspector.OpcodeEvent) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        if (event.stack.len == 0 or self.cache.failure != null) return;
        const number = event.stack[event.stack.len - 1];
        if (number >= self.number) return;
        const distance = self.number - number;
        if (distance > 256) return;
        const index: usize = @intCast(256 - distance);
        if (!std.mem.eql(u8, &self.hashes[index], &primitives.Hash.ZERO)) return;
        self.hashes[index] = self.historyHash(number) catch |err| {
            self.cache.fail(err);
            return;
        };
    }

    fn historyHash(self: *Session, number: u256) ![32]u8 {
        if (number == self.header.block_number) return self.header.block_hash;
        if (number > self.header.block_number) return error.ProofVerifyFailed;
        const age = self.header.block_number - number;
        if (age > self.ancestors.len) return error.ProofVerifyFailed;
        std.debug.assert(age >= 1 and age <= 256);
        if (self.ancestor_count == 0) {
            self.ancestors[0] = self.header.parent_hash;
            self.ancestor_count = 1;
        }
        while (self.ancestor_count < age) {
            var scratch = std.heap.ArenaAllocator.init(self.cache.allocator);
            defer scratch.deinit();
            const parent = try blocks.loadHeader(
                scratch.allocator(),
                self.cache.source,
                self.ancestors[self.ancestor_count - 1],
                self.header.block_number - self.ancestor_count,
            );
            self.ancestors[self.ancestor_count] = parent.parent_hash;
            self.ancestor_count += 1;
        }
        return self.ancestors[@intCast(age - 1)];
    }
};

test {
    _ = @import("light_exec/simulation_test.zig");
}
