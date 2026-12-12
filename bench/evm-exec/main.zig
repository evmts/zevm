const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const crypto = @import("crypto");
const guillotine_mini = @import("guillotine_mini");
const zevm = @import("zevm");
const harness = @import("harness");

fn makeAddress(seed: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    std.mem.writeInt(u64, addr.bytes[12..20], seed, .big);
    return addr;
}

fn defaultBlockCtx() guillotine_mini.BlockContext {
    return .{
        .chain_id = 1,
        .block_number = 22_000_000,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x42,
        .block_coinbase = makeAddress(999),
        .block_gas_limit = 60_000_000,
        .block_base_fee = 1_000_000_000,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };
}

// 1. Fibonacci 200-iteration tight stack/add/jump loop (34 bytes)
const FIB_200_CODE = [_]u8{
    0x60, 0x00, // 00: PUSH1 0 (a)
    0x60, 0x01, // 02: PUSH1 1 (b)
    0x60, 0xc8, // 04: PUSH1 200 (n)
    0x5b, //       06: JUMPDEST
    0x80, //       07: DUP1
    0x15, //       08: ISZERO
    0x60, 0x18, // 09: PUSH1 24
    0x57, //       11: JUMPI
    0x60, 0x01, // 12: PUSH1 1
    0x90, //       14: SWAP1
    0x03, //       15: SUB
    0x91, //       16: SWAP2
    0x81, //       17: DUP2
    0x01, //       18: ADD
    0x90, //       19: SWAP1
    0x91, //       20: SWAP2
    0x60, 0x06, // 21: PUSH1 6
    0x56, //       23: JUMP
    0x5b, //       24: JUMPDEST
    0x50, //       25: POP
    0x60, 0x00, // 26: PUSH1 0
    0x52, //       28: MSTORE
    0x60, 0x20, // 29: PUSH1 32
    0x60, 0x00, // 31: PUSH1 0
    0xf3, //       33: RETURN
};

// 2. Heavy 256-bit arithmetic loop: 128 iterations of MULMOD + ADDMOD + DIV + ADD
const ARITH_MOD_N = [_]u8{
    0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07,
};
const ARITH_INIT_ACC = [_]u8{
    0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0,
    0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf1,
};
const ARITH_LOOP_128_CODE = [_]u8{0x7f} ++ ARITH_MOD_N ++ [_]u8{0x7f} ++ ARITH_INIT_ACC ++ [_]u8{
    0x60, 0x80, // 66: PUSH1 128
    0x5b, //       68 (0x44): JUMPDEST
    0x80, //       69: DUP1
    0x15, //       70: ISZERO
    0x60, 0x5f, // 71: PUSH1 95 (0x5f)
    0x57, //       73: JUMPI
    0x60, 0x01, // 74: PUSH1 1
    0x90, //       76: SWAP1
    0x03, //       77: SUB
    0x90, //       78: SWAP1
    0x82, //       79: DUP3 (N)
    0x81, //       80: DUP2 (acc)
    0x60, 0x07, // 81: PUSH1 7
    0x09, //       83: MULMOD
    0x83, //       84: DUP4 (N)
    0x82, //       85: DUP3 (acc)
    0x82, //       86: DUP3 (r1)
    0x08, //       87: ADDMOD
    0x91, //       88: SWAP2
    0x04, //       89: DIV
    0x01, //       90: ADD
    0x90, //       91: SWAP1
    0x60, 0x44, // 92: PUSH1 68
    0x56, //       94: JUMP
    0x5b, //       95 (0x5f): JUMPDEST
    0x50, //       96: POP
    0x60, 0x00, // 97: PUSH1 0
    0x52, //       99: MSTORE
    0x60, 0x20, // 100: PUSH1 32
    0x60, 0x00, // 102: PUSH1 0
    0xf3, //       104: RETURN
};

// 3. Memory + MCOPY + KECCAK256 loop (64 iterations over 256 bytes, 42 bytes)
const MEM_KECCAK_CODE = [_]u8{
    0x60, 0x40, // 00: PUSH1 64
    0x5b, //       02: JUMPDEST
    0x80, //       03: DUP1
    0x15, //       04: ISZERO
    0x60, 0x23, // 05: PUSH1 35 (0x23)
    0x57, //       07: JUMPI
    0x60, 0x01, // 08: PUSH1 1
    0x90, //       10: SWAP1
    0x03, //       11: SUB
    0x80, //       12: DUP1
    0x60, 0x00, // 13: PUSH1 0
    0x52, //       15: MSTORE
    0x60, 0x20, // 16: PUSH1 32
    0x60, 0x00, // 18: PUSH1 0
    0x60, 0x20, // 20: PUSH1 32
    0x5e, //       22: MCOPY
    0x61, 0x01, 0x00, // 23: PUSH2 256
    0x60, 0x00, // 26: PUSH1 0
    0x20, //       28: KECCAK256
    0x60, 0x40, // 29: PUSH1 64
    0x52, //       31: MSTORE
    0x60, 0x02, // 32: PUSH1 2
    0x56, //       34: JUMP
    0x5b, //       35 (0x23): JUMPDEST
    0x50, //       36: POP
    0x60, 0x20, // 37: PUSH1 32
    0x60, 0x40, // 39: PUSH1 64
    0xf3, //       41: RETURN
};

// 4. Realistic ERC-20 transfer(address to, uint256 amount)
// Calldata: 0xa9059cbb (4B) || to (32B) || amount (32B)
// Mapping balances at slot 0: keccak256(abi.encode(addr, 0))
const TRANSFER_TOPIC = [_]u8{
    0xdd, 0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa,
    0x95, 0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef,
};
const ERC20_TRANSFER_CODE = [_]u8{
    // sender_slot = keccak256(caller || 0)
    0x33, //       CALLER
    0x60, 0x00, // PUSH1 0
    0x52, //       MSTORE(0, caller)
    0x5f, //       PUSH0
    0x60, 0x20, // PUSH1 32
    0x52, //       MSTORE(32, 0)
    0x60, 0x40, // PUSH1 64
    0x5f, //       PUSH0
    0x20, //       KECCAK256(0, 64) -> [sender_slot]
    0x80, //       DUP1 -> [sender_slot, sender_slot]
    0x54, //       SLOAD -> [sender_slot, sender_bal]
    0x60, 0x24, // PUSH1 36
    0x35, //       CALLDATALOAD(36) -> [sender_slot, sender_bal, amount]
    0x90, //       SWAP1 -> [sender_slot, amount, sender_bal]
    0x03, //       SUB (sender_bal - amount) -> [sender_slot, new_sender_bal]
    0x90, //       SWAP1 -> [new_sender_bal, sender_slot]
    0x55, //       SSTORE(sender_slot, new_sender_bal) -> []
    // to_slot = keccak256(to || 0)
    0x60, 0x04, // PUSH1 4
    0x35, //       CALLDATALOAD(4) -> [to]
    0x80, //       DUP1 -> [to, to]
    0x5f, //       PUSH0
    0x52, //       MSTORE(0, to) -> [to]
    0x60, 0x40, // PUSH1 64
    0x5f, //       PUSH0
    0x20, //       KECCAK256(0, 64) -> [to, to_slot]
    0x80, //       DUP1 -> [to, to_slot, to_slot]
    0x54, //       SLOAD -> [to, to_slot, to_bal]
    0x60, 0x24, // PUSH1 36
    0x35, //       CALLDATALOAD(36) -> [to, to_slot, to_bal, amount]
    0x80, //       DUP1 -> [to, to_slot, to_bal, amount, amount]
    0x5f, //       PUSH0
    0x52, //       MSTORE(0, amount) -> [to, to_slot, to_bal, amount]
    0x01, //       ADD -> [to, to_slot, new_to_bal]
    0x90, //       SWAP1 -> [to, new_to_bal, to_slot]
    0x55, //       SSTORE -> [to]
    // LOG3(0, 32, TRANSFER_TOPIC, caller, to)
    // Stack for LOG3: [offset, size, topic0, topic1, topic2] (offset on top!)
    0x33, //       CALLER -> [to, caller]
    0x7f, //       PUSH32 TRANSFER_TOPIC
} ++ TRANSFER_TOPIC ++ [_]u8{
    0x60, 0x20, // PUSH1 32 (size)
    0x5f, //       PUSH0 (offset)
    0xa3, //       LOG3
    0x60, 0x01, // PUSH1 1
    0x5f, //       PUSH0
    0x52, //       MSTORE(0, 1)
    0x60, 0x20, // PUSH1 32
    0x5f, //       PUSH0
    0xf3, //       RETURN(0, 32)
};

// 5. Recursive STATICCALL depth contract (depth = CALLDATALOAD(0))
// 00: PUSH0, CALLDATALOAD  -> [depth]
// 02: DUP1, ISZERO, PUSH1 25 (0x19), JUMPI
// 07: PUSH1 1, SWAP1, SUB, PUSH0, MSTORE  -> mem[0..32] = depth - 1
// 13: PUSH1 32 (retSize), PUSH0 (retOff), PUSH1 32 (argSize), PUSH0 (argOff), ADDRESS, GAS, STATICCALL
// 21: POP, PUSH1 32, PUSH0, RETURN
// 26 (0x1a): JUMPDEST, POP, PUSH1 1, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
const NESTED_STATICCALL_CODE = [_]u8{
    0x5f, //       00: PUSH0
    0x35, //       01: CALLDATALOAD
    0x80, //       02: DUP1
    0x15, //       03: ISZERO
    0x60, 0x1a, // 04: PUSH1 26 (0x1a)
    0x57, //       06: JUMPI
    0x60, 0x01, // 07: PUSH1 1
    0x90, //       09: SWAP1
    0x03, //       10: SUB
    0x5f, //       11: PUSH0
    0x52, //       12: MSTORE
    0x60, 0x20, // 13: PUSH1 32 (retSize)
    0x5f, //       15: PUSH0 (retOffset)
    0x60, 0x20, // 16: PUSH1 32 (argsSize)
    0x5f, //       18: PUSH0 (argsOffset)
    0x30, //       19: ADDRESS
    0x5a, //       20: GAS
    0xfa, //       21: STATICCALL
    0x50, //       22: POP
    0x60, 0x20, // 23: PUSH1 32
    0x5f, //       25: PUSH0 -> wait: 25 is 5f, 26 is f3, 27 is 5b!
    0xf3, //       26: RETURN
    0x5b, //       27 (0x1b): JUMPDEST
    0x50, //       28: POP
    0x60, 0x01, // 29: PUSH1 1
    0x5f, //       31: PUSH0
    0x52, //       32: MSTORE
    0x60, 0x20, // 33: PUSH1 32
    0x5f, //       35: PUSH0
    0xf3, //       36: RETURN
};

fn computeMappingSlot(addr: primitives.Address) u256 {
    var buf: [64]u8 = @as([64]u8, @splat(0));
    @memcpy(buf[12..32], &addr.bytes);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&buf, &hash, .{});
    return std.mem.readInt(u256, &hash, .big);
}

// 1b. Fibonacci 1000-iteration pure compute loop (matches long evmone/revm compute benchmarks)
const FIB_1000_CODE = [_]u8{
    0x60, 0x00, // 00: PUSH1 0 (a)
    0x60, 0x01, // 02: PUSH1 1 (b)
    0x61, 0x03, 0xe8, // 04: PUSH2 1000 (n)
    0x5b, //       07: JUMPDEST
    0x80, //       08: DUP1
    0x15, //       09: ISZERO
    0x60, 0x19, // 10: PUSH1 25
    0x57, //       12: JUMPI
    0x60, 0x01, // 13: PUSH1 1
    0x90, //       15: SWAP1
    0x03, //       16: SUB
    0x91, //       17: SWAP2
    0x81, //       18: DUP2
    0x01, //       19: ADD
    0x90, //       20: SWAP1
    0x91, //       21: SWAP2
    0x60, 0x07, // 22: PUSH1 7
    0x56, //       24: JUMP
    0x5b, //       25: JUMPDEST
    0x50, //       26: POP
    0x60, 0x00, // 27: PUSH1 0
    0x52, //       29: MSTORE
    0x60, 0x20, // 30: PUSH1 32
    0x60, 0x00, // 32: PUSH1 0
    0xf3, //       34: RETURN
};

const DirectExecSummary = struct {
    success: bool,
    gas_left: u64,
    output_len: usize,
    output_last_byte: u8,
};

fn runEvmDirect(
    allocator: std.mem.Allocator,
    host: guillotine_mini.HostInterface,
    block_ctx: guillotine_mini.BlockContext,
    caller: primitives.Address,
    to: primitives.Address,
    code: []const u8,
    input: []const u8,
    gas: u64,
) !DirectExecSummary {
    var evm: zevm.evm_backend.GuillotineMiniEvm = undefined;
    try evm.init(allocator, host, .PRAGUE, block_ctx, caller, 1_000_000_000, null);
    defer evm.deinit();
    evm.setBytecode(code);
    const res = evm.call(.{ .call = .{
        .caller = caller,
        .to = to,
        .value = 0,
        .input = input,
        .gas = gas,
    } });
    // Read output metadata before evm.deinit() frees the execution arena.
    return .{
        .success = res.success,
        .gas_left = res.gas_left,
        .output_len = res.output.len,
        .output_last_byte = if (res.output.len > 0) res.output[res.output.len - 1] else 0,
    };
}

fn runEvmReused(
    evm: *zevm.evm_backend.GuillotineMiniEvm,
    host: guillotine_mini.HostInterface,
    block_ctx: guillotine_mini.BlockContext,
    caller: primitives.Address,
    to: primitives.Address,
    code: []const u8,
    input: []const u8,
    gas: u64,
) guillotine_mini.CallResult {
    evm.reconfigureForTx(host, .PRAGUE, block_ctx, caller, 1_000_000_000, &.{});
    evm.setBytecode(code);
    return evm.call(.{ .call = .{
        .caller = caller,
        .to = to,
        .value = 0,
        .input = input,
        .gas = gas,
    } });
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;

    const cfg = try harness.parseArgs(allocator, init.args, "evm-exec");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    const sender = makeAddress(1);
    const recipient = makeAddress(2);
    const contract_addr = makeAddress(100);
    const block_ctx = defaultBlockCtx();

    // Fix jump target for NESTED_STATICCALL_CODE (0x1b = 27)
    var nested_code = NESTED_STATICCALL_CODE;
    nested_code[5] = 0x1b;

    // 1. EVM Interpreter Benchmarks (direct Evm.call, measuring pure Mgas/s)
    {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        try sm.setBalance(sender, 1_000_000_000_000_000_000_000);
        try sm.setCode(contract_addr, &FIB_200_CODE);
        var adapter = zevm.host_adapter.HostAdapter{ .state = &sm };

        // Measure exact gas consumed once and verify correctness
        const probe_fib = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, contract_addr, &FIB_200_CODE, &.{}, 1_000_000);
        if (!probe_fib.success or probe_fib.output_len != 32) return error.BenchmarkProbeFailed;
        const fib_gas = 1_000_000 - probe_fib.gas_left;

        const EvmCtx = struct {
            allocator: std.mem.Allocator,
            adapter: *zevm.host_adapter.HostAdapter,
            block_ctx: guillotine_mini.BlockContext,
            caller: primitives.Address,
            to: primitives.Address,
            code: []const u8,
            input: []const u8,
            gas: u64,
        };

        var ctx_fib = EvmCtx{
            .allocator = allocator,
            .adapter = &adapter,
            .block_ctx = block_ctx,
            .caller = sender,
            .to = contract_addr,
            .code = &FIB_200_CODE,
            .input = &.{},
            .gas = 1_000_000,
        };
        try runner.run("evm/fib_200_loop", &ctx_fib, struct {
            fn f(c: *EvmCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = fib_gas });

        // Arith loop
        try sm.setCode(contract_addr, &ARITH_LOOP_128_CODE);
        const probe_arith = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, contract_addr, &ARITH_LOOP_128_CODE, &.{}, 1_000_000);
        if (!probe_arith.success or probe_arith.output_len != 32) return error.BenchmarkProbeFailed;
        const arith_gas = 1_000_000 - probe_arith.gas_left;

        var ctx_arith = ctx_fib;
        ctx_arith.code = &ARITH_LOOP_128_CODE;
        try runner.run("evm/arith_div_mulmod_128", &ctx_arith, struct {
            fn f(c: *EvmCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = arith_gas });

        // Memory + MCOPY + KECCAK256
        try sm.setCode(contract_addr, &MEM_KECCAK_CODE);
        const probe_mem = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, contract_addr, &MEM_KECCAK_CODE, &.{}, 1_000_000);
        if (!probe_mem.success or probe_mem.output_len != 32) return error.BenchmarkProbeFailed;
        const mem_gas = 1_000_000 - probe_mem.gas_left;

        var ctx_mem = ctx_fib;
        ctx_mem.code = &MEM_KECCAK_CODE;
        try runner.run("evm/mem_mcopy_keccak_64", &ctx_mem, struct {
            fn f(c: *EvmCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = mem_gas });

        // Nested STATICCALL depth 16
        try sm.setCode(contract_addr, &nested_code);
        var depth_input: [32]u8 = @as([32]u8, @splat(0));
        depth_input[31] = 16;
        const probe_nested = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, contract_addr, &nested_code, &depth_input, 1_000_000);
        if (!probe_nested.success or probe_nested.output_len != 32) return error.BenchmarkProbeFailed;
        const nested_gas = 1_000_000 - probe_nested.gas_left;

        var ctx_nested = ctx_fib;
        ctx_nested.code = &nested_code;
        ctx_nested.input = &depth_input;
        try runner.run("evm/nested_staticcall_depth_16", &ctx_nested, struct {
            fn f(c: *EvmCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = nested_gas });

        // ERC-20 transfer
        try sm.setCode(contract_addr, &ERC20_TRANSFER_CODE);
        try sm.setStorage(contract_addr, computeMappingSlot(sender), 1_000_000_000_000_000_000);
        try sm.setStorage(contract_addr, computeMappingSlot(recipient), 1_000_000);
        var erc20_input: [68]u8 = @as([68]u8, @splat(0));
        @memcpy(erc20_input[0..4], &[_]u8{ 0xa9, 0x05, 0x9c, 0xbb });
        @memcpy(erc20_input[16..36], &recipient.bytes);
        erc20_input[67] = 1; // transfer 1 token per call
        const probe_erc20 = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, contract_addr, &ERC20_TRANSFER_CODE, &erc20_input, 1_000_000);
        if (!probe_erc20.success or probe_erc20.output_len != 32 or probe_erc20.output_last_byte != 1) return error.BenchmarkProbeFailed;
        const erc20_gas = 1_000_000 - probe_erc20.gas_left;

        var ctx_erc20 = ctx_fib;
        ctx_erc20.code = &ERC20_TRANSFER_CODE;
        ctx_erc20.input = &erc20_input;
        try runner.run("evm/erc20_transfer_direct", &ctx_erc20, struct {
            fn f(c: *EvmCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = erc20_gas });

        // 1b. Reused-EVM Pure Interpreter Benchmarks (apples-to-apples vs evmone / revm!)
        var reused_evm: zevm.evm_backend.GuillotineMiniEvm = undefined;
        try reused_evm.init(allocator, adapter.hostInterface(), .PRAGUE, block_ctx, sender, 1_000_000_000, null);
        defer reused_evm.deinit();

        const ReusedCtx = struct {
            evm: *zevm.evm_backend.GuillotineMiniEvm,
            adapter: *zevm.host_adapter.HostAdapter,
            block_ctx: guillotine_mini.BlockContext,
            caller: primitives.Address,
            to: primitives.Address,
            code: []const u8,
            input: []const u8,
            gas: u64,
        };

        try sm.setCode(contract_addr, &FIB_200_CODE);
        var rctx_fib = ReusedCtx{
            .evm = &reused_evm,
            .adapter = &adapter,
            .block_ctx = block_ctx,
            .caller = sender,
            .to = contract_addr,
            .code = &FIB_200_CODE,
            .input = &.{},
            .gas = 1_000_000,
        };
        try runner.run("evm/fib_200_reused", &rctx_fib, struct {
            fn f(c: *ReusedCtx) !void {
                const res = runEvmReused(c.evm, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = fib_gas });

        try sm.setCode(contract_addr, &FIB_1000_CODE);
        const probe_fib1k = runEvmReused(&reused_evm, adapter.hostInterface(), block_ctx, sender, contract_addr, &FIB_1000_CODE, &.{}, 1_000_000);
        if (!probe_fib1k.success or probe_fib1k.output.len != 32) return error.BenchmarkProbeFailed;
        const fib1k_gas = 1_000_000 - probe_fib1k.gas_left;
        var rctx_fib1k = rctx_fib;
        rctx_fib1k.code = &FIB_1000_CODE;
        try runner.run("evm/fib_1000_reused", &rctx_fib1k, struct {
            fn f(c: *ReusedCtx) !void {
                const res = runEvmReused(c.evm, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = fib1k_gas });

        try sm.setCode(contract_addr, &ARITH_LOOP_128_CODE);
        var rctx_arith = rctx_fib;
        rctx_arith.code = &ARITH_LOOP_128_CODE;
        try runner.run("evm/arith_div_mulmod_128_reused", &rctx_arith, struct {
            fn f(c: *ReusedCtx) !void {
                const res = runEvmReused(c.evm, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = arith_gas });

        try sm.setCode(contract_addr, &MEM_KECCAK_CODE);
        var rctx_mem = rctx_fib;
        rctx_mem.code = &MEM_KECCAK_CODE;
        try runner.run("evm/mem_mcopy_keccak_64_reused", &rctx_mem, struct {
            fn f(c: *ReusedCtx) !void {
                const res = runEvmReused(c.evm, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = mem_gas });

        try sm.setCode(contract_addr, &nested_code);
        var rctx_nested = rctx_fib;
        rctx_nested.code = &nested_code;
        rctx_nested.input = &depth_input;
        try runner.run("evm/nested_staticcall_depth_16_reused", &rctx_nested, struct {
            fn f(c: *ReusedCtx) !void {
                const res = runEvmReused(c.evm, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = nested_gas });

        try sm.setCode(contract_addr, &ERC20_TRANSFER_CODE);
        var rctx_erc20 = rctx_fib;
        rctx_erc20.code = &ERC20_TRANSFER_CODE;
        rctx_erc20.input = &erc20_input;
        try runner.run("evm/erc20_transfer_reused", &rctx_erc20, struct {
            fn f(c: *ReusedCtx) !void {
                const res = runEvmReused(c.evm, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, c.code, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = erc20_gas });
    }

    // 2. Precompile Benchmarks (direct Evm.call)
    {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        var adapter = zevm.host_adapter.HostAdapter{ .state = &sm };

        // 0x01 ECRECOVER
        const priv_key = @as([32]u8, @splat(0x22));
        const msg_hash = @as([32]u8, @splat(0x33));
        const sig = try crypto.Crypto.unaudited_signHash(msg_hash, priv_key);
        var ecrecover_in: [128]u8 = @as([128]u8, @splat(0));
        @memcpy(ecrecover_in[0..32], &msg_hash);
        ecrecover_in[63] = sig.v;
        std.mem.writeInt(u256, ecrecover_in[64..96], sig.r, .big);
        std.mem.writeInt(u256, ecrecover_in[96..128], sig.s, .big);

        const PreCtx = struct {
            allocator: std.mem.Allocator,
            adapter: *zevm.host_adapter.HostAdapter,
            block_ctx: guillotine_mini.BlockContext,
            caller: primitives.Address,
            to: primitives.Address,
            input: []const u8,
            gas: u64,
        };

        const p_ec = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, primitives.Address.fromU256(1), &.{}, &ecrecover_in, 100_000);
        if (!p_ec.success or p_ec.output_len != 32) return error.BenchmarkProbeFailed;
        var ctx_ec = PreCtx{ .allocator = allocator, .adapter = &adapter, .block_ctx = block_ctx, .caller = sender, .to = primitives.Address.fromU256(1), .input = &ecrecover_in, .gas = 100_000 };
        try runner.run("precompile/ecrecover_0x01", &ctx_ec, struct {
            fn f(c: *PreCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, &.{}, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = 3000 });

        // 0x02 SHA256 (4 KiB)
        const buf_4k = @as([4096]u8, @splat(0x5a));
        const p_sha = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, primitives.Address.fromU256(2), &.{}, &buf_4k, 100_000);
        if (!p_sha.success or p_sha.output_len != 32) return error.BenchmarkProbeFailed;
        var ctx_sha = PreCtx{ .allocator = allocator, .adapter = &adapter, .block_ctx = block_ctx, .caller = sender, .to = primitives.Address.fromU256(2), .input = &buf_4k, .gas = 100_000 };
        try runner.run("precompile/sha256_4kb_0x02", &ctx_sha, struct {
            fn f(c: *PreCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, &.{}, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .bytes_per_op = 4096 });

        // 0x05 MODEXP (256-bit base/exp/mod)
        var modexp_in: [96 + 96]u8 = @as([(96 + 96)]u8, @splat(0));
        modexp_in[31] = 32; // base_len = 32
        modexp_in[63] = 32; // exp_len = 32
        modexp_in[95] = 32; // mod_len = 32
        @memset(modexp_in[96..128], 0x13); // base
        @memset(modexp_in[128..160], 0x57); // exp
        @memset(modexp_in[160..192], 0xff); // mod
        modexp_in[191] = 0xfd;
        const p_mod = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, primitives.Address.fromU256(5), &.{}, &modexp_in, 500_000);
        if (!p_mod.success or p_mod.output_len != 32) return error.BenchmarkProbeFailed;
        var ctx_mod = PreCtx{ .allocator = allocator, .adapter = &adapter, .block_ctx = block_ctx, .caller = sender, .to = primitives.Address.fromU256(5), .input = &modexp_in, .gas = 500_000 };
        try runner.run("precompile/modexp_256bit_0x05", &ctx_mod, struct {
            fn f(c: *PreCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, &.{}, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = 500_000 - p_mod.gas_left });

        // 0x06 BN254 ecAdd (G1 + G1)
        var bn_add_in: [128]u8 = @as([128]u8, @splat(0));
        bn_add_in[31] = 1;
        bn_add_in[63] = 2;
        bn_add_in[95] = 1;
        bn_add_in[127] = 2;
        const p_bn_add = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, primitives.Address.fromU256(6), &.{}, &bn_add_in, 100_000);
        if (!p_bn_add.success or p_bn_add.output_len != 64) return error.BenchmarkProbeFailed;
        var ctx_bn_add = PreCtx{ .allocator = allocator, .adapter = &adapter, .block_ctx = block_ctx, .caller = sender, .to = primitives.Address.fromU256(6), .input = &bn_add_in, .gas = 100_000 };
        try runner.run("precompile/bn254_add_0x06", &ctx_bn_add, struct {
            fn f(c: *PreCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, &.{}, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = 150 });

        // 0x07 BN254 ecMul (G1 * scalar)
        var bn_mul_in: [96]u8 = @as([96]u8, @splat(0));
        bn_mul_in[31] = 1;
        bn_mul_in[63] = 2;
        @memset(bn_mul_in[64..96], 0x55);
        const p_bn_mul = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, primitives.Address.fromU256(7), &.{}, &bn_mul_in, 100_000);
        if (!p_bn_mul.success or p_bn_mul.output_len != 64) return error.BenchmarkProbeFailed;
        var ctx_bn_mul = PreCtx{ .allocator = allocator, .adapter = &adapter, .block_ctx = block_ctx, .caller = sender, .to = primitives.Address.fromU256(7), .input = &bn_mul_in, .gas = 100_000 };
        try runner.run("precompile/bn254_mul_0x07", &ctx_bn_mul, struct {
            fn f(c: *PreCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, &.{}, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{ .gas_per_op = 6000 });

        // 0x09 BLAKE2f (12 rounds)
        var blake_in: [213]u8 = @as([213]u8, @splat(0));
        blake_in[3] = 12; // 12 rounds big-endian
        blake_in[212] = 1; // final flag
        const p_blake = try runEvmDirect(allocator, adapter.hostInterface(), block_ctx, sender, primitives.Address.fromU256(9), &.{}, &blake_in, 100_000);
        if (!p_blake.success or p_blake.output_len != 64) return error.BenchmarkProbeFailed;
        var ctx_blake = PreCtx{ .allocator = allocator, .adapter = &adapter, .block_ctx = block_ctx, .caller = sender, .to = primitives.Address.fromU256(9), .input = &blake_in, .gas = 100_000 };
        try runner.run("precompile/blake2f_12rounds_0x09", &ctx_blake, struct {
            fn f(c: *PreCtx) !void {
                const res = try runEvmDirect(c.allocator, c.adapter.hostInterface(), c.block_ctx, c.caller, c.to, &.{}, c.input, c.gas);
                std.mem.doNotOptimizeAway(&res.gas_left);
            }
        }.f, .{});
    }

    // 3. Crypto Primitives (Keccak256 std vs asm)
    {
        const buf32 = @as([32]u8, @splat(0xab));
        const buf4k = @as([4096]u8, @splat(0xcd));
        const HashCtx = struct {
            b32: []const u8,
            b4k: []const u8,
            out: [32]u8 = undefined,
        };
        var hctx = HashCtx{ .b32 = &buf32, .b4k = &buf4k };

        try runner.run("crypto/keccak256_std_32b", &hctx, struct {
            fn f(c: *HashCtx) !void {
                std.crypto.hash.sha3.Keccak256.hash(c.b32, &c.out, .{});
                std.mem.doNotOptimizeAway(&c.out);
            }
        }.f, .{ .bytes_per_op = 32 });

        try runner.run("crypto/keccak256_std_4kb", &hctx, struct {
            fn f(c: *HashCtx) !void {
                std.crypto.hash.sha3.Keccak256.hash(c.b4k, &c.out, .{});
                std.mem.doNotOptimizeAway(&c.out);
            }
        }.f, .{ .bytes_per_op = 4096 });

        try runner.run("crypto/keccak256_asm_32b", &hctx, struct {
            fn f(c: *HashCtx) !void {
                try crypto.keccak_asm.keccak256(c.b32, &c.out);
                std.mem.doNotOptimizeAway(&c.out);
            }
        }.f, .{ .bytes_per_op = 32 });

        try runner.run("crypto/keccak256_asm_4kb", &hctx, struct {
            fn f(c: *HashCtx) !void {
                try crypto.keccak_asm.keccak256(c.b4k, &c.out);
                std.mem.doNotOptimizeAway(&c.out);
            }
        }.f, .{ .bytes_per_op = 4096 });
    }

    // 4. State-Scale Benchmarks (500 accounts + storage + contracts!)
    {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        for (0..500) |i| {
            const addr = makeAddress(10_000 + i);
            try sm.setBalance(addr, 1_000_000_000_000_000_000_000);
            if (i < 50) {
                try sm.setCode(addr, &ERC20_TRANSFER_CODE);
                for (0..8) |slot| {
                    try sm.setStorage(addr, slot + 1, (i + 1) * (slot + 1));
                }
            }
        }
        const hot_addr = makeAddress(10_001);
        var adapter = zevm.host_adapter.HostAdapter{ .state = &sm };

        const ScaleCtx = struct {
            allocator: std.mem.Allocator,
            sm: *state_manager.StateManager,
            adapter: *zevm.host_adapter.HostAdapter,
            addr: primitives.Address,
            block_num: u64 = 1,
        };
        var sctx = ScaleCtx{ .allocator = allocator, .sm = &sm, .adapter = &adapter, .addr = hot_addr };

        try runner.run("state_scale/checkpoint_revert_500_accts", &sctx, struct {
            fn f(c: *ScaleCtx) !void {
                try c.sm.checkpoint();
                try c.sm.setBalance(c.addr, 42);
                try c.sm.setStorage(c.addr, 99, 123);
                c.sm.revert();
            }
        }.f, .{ .warmup_iters = 2 });

        var txs: [100]zevm.tx_processor.ExecutionTx = undefined;
        for (0..100) |i| {
            txs[i] = .{
                .caller = makeAddress(10_050 + i),
                .tx = .{
                    .nonce = 0,
                    .gas_price = 2_000_000_000,
                    .gas_limit = 21_000,
                    .to = makeAddress(10_200 + i),
                    .value = 1000,
                    .data = &.{},
                    .v = 27,
                    .r = @as([32]u8, @splat(1)),
                    .s = @as([32]u8, @splat(1)),
                },
            };
        }
        const BlockScaleCtx = struct {
            allocator: std.mem.Allocator,
            sm: *state_manager.StateManager,
            adapter: *zevm.host_adapter.HostAdapter,
            txs: []zevm.tx_processor.ExecutionTx,
            block_num: u64 = 1,
        };
        var bsctx = BlockScaleCtx{
            .allocator = allocator,
            .sm = &sm,
            .adapter = &adapter,
            .txs = &txs,
        };
        try runner.run("state_scale/build_100tx_500_accts", &bsctx, struct {
            fn f(c: *BlockScaleCtx) !void {
                var bctx = defaultBlockCtx();
                bctx.block_number = c.block_num;
                var res = try zevm.block_builder.buildBlock(
                    c.allocator,
                    c.sm,
                    c.adapter.hostInterface(),
                    c.txs,
                    bctx,
                );
                defer res.deinit(c.allocator);
                for (c.txs) |*item| item.tx.nonce += 1;
                c.block_num += 1;
                std.mem.doNotOptimizeAway(&res);
            }
        }.f, .{ .gas_per_op = 100 * 21_000, .warmup_iters = 1 });
    }

    try runner.finish();
}
