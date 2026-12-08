//! Head-to-head EVM execution benchmark suite: `guillotine` vs `guillotine-mini`
//! through ZEVM's `evm_backend` seam.
//!
//! Includes `fib_1000`, `keccak_loop_128`, `sload_sstore_64`, `erc20_transfer`
//! (Solidity fixture), and `snailtracer` (Solidity raytracer fixture).

const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const zevm = @import("zevm");
const harness = @import("harness");

const Address = primitives.Address;

fn makeAddress(seed: u64) Address {
    var addr = Address.ZERO;
    std.mem.writeInt(u64, addr.bytes[12..20], seed, .big);
    return addr;
}

fn defaultBlockCtx(gas_limit: u64) guillotine_mini.BlockContext {
    return .{
        .chain_id = 1,
        .block_number = 22_000_000,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x42,
        .block_coinbase = makeAddress(999),
        .block_gas_limit = gas_limit,
        .block_base_fee = 1_000_000_000,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };
}

// Iterative Fibonacci(1000) mod 2^256:
// Stack starts: a=0, b=1, n=1000
//   PUSH1 0, PUSH1 1, PUSH2 0x03e8
// loop (pc=7):
//   JUMPDEST
//   DUP1, ISZERO, PUSH1 0x1b, JUMPI
//   PUSH1 1, SWAP1, SUB     // n = n - 1
//   SWAP2                   // [a, b, n-1] -> [n-1, b, a]
//   DUP2                    // [n-1, b, a, b]
//   ADD                     // [n-1, b, a+b]
//   SWAP1                   // [n-1, a+b, b]
//   SWAP2                   // [b, a+b, n-1]
//   PUSH1 0x07, JUMP
// done (pc=0x1b):
//   JUMPDEST
//   POP, POP, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
// Exact byte offsets:
//  0: 60 00       PUSH1 0
//  2: 60 01       PUSH1 1
//  4: 61 03 e8    PUSH2 1000
//  7: 5b          JUMPDEST
//  8: 80          DUP1
//  9: 15          ISZERO
// 10: 60 1a       PUSH1 26
// 12: 57          JUMPI
// 13: 60 01       PUSH1 1
// 15: 90          SWAP1
// 16: 03          SUB
// 17: 91          SWAP2
// 18: 81          DUP2
// 19: 01          ADD
// 20: 90          SWAP1
// 21: 91          SWAP2
// 22: 60 07       PUSH1 7
// 24: 56          JUMP
// 25: 00          STOP (padding)
// 26: 5b          JUMPDEST
// 27: 50          POP
// 28: 50          POP
// 29: 60 00       PUSH1 0
// 31: 52          MSTORE
// 32: 60 20       PUSH1 32
// 34: 60 00       PUSH1 0
// 36: f3          RETURN
const FIB_1000_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x01, 0x61, 0x03, 0xe8,
    0x5b, 0x80, 0x15, 0x60, 0x1a, 0x57, 0x60,
    0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90,
    0x91, 0x60, 0x07, 0x56, 0x00, 0x5b, 0x50,
    0x50, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60,
    0x00, 0xf3,
};

// 128 iterations of KECCAK256 over 32 bytes in memory.
const KECCAK_LOOP_128_CODE = [_]u8{
    0x60, 0x80, 0x5b, 0x80, 0x15, 0x60, 0x17, 0x57,
    0x60, 0x20, 0x60, 0x00, 0x20, 0x60, 0x00, 0x52,
    0x60, 0x01, 0x90, 0x03, 0x60, 0x02, 0x56, 0x5b,
    0x50, 0x60, 0x20, 0x60, 0x00, 0xf3,
};

// 64 iterations of warm SLOAD + ADD + SSTORE on slots 0..7.
// 0: 60 40       PUSH1 64
// 2: 5b          JUMPDEST
// 3: 80          DUP1
// 4: 15          ISZERO
// 5: 60 1b       PUSH1 27
// 7: 57          JUMPI
// 8: 80          DUP1
// 9: 60 07       PUSH1 7
// 11: 16         AND        (slot = i & 7)
// 12: 80         DUP1
// 13: 54         SLOAD
// 14: 60 01      PUSH1 1
// 16: 01         ADD
// 17: 90         SWAP1
// 18: 55         SSTORE
// 19: 60 01      PUSH1 1
// 21: 90         SWAP1
// 22: 03         SUB
// 23: 60 02      PUSH1 2
// 25: 56         JUMP
// 26: 00         STOP
// 27: 5b         JUMPDEST
// 28: 50         POP
// 29: 00         STOP
const SLOAD_SSTORE_64_CODE = [_]u8{
    0x60, 0x40, 0x5b, 0x80, 0x15, 0x60, 0x1b, 0x57,
    0x80, 0x60, 0x07, 0x16, 0x80, 0x54, 0x60, 0x01,
    0x01, 0x90, 0x55, 0x60, 0x01, 0x90, 0x03, 0x60,
    0x02, 0x56, 0x00, 0x5b, 0x50, 0x00,
};

fn decodeHexFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const raw = try std.Io.Dir.cwd().readFileAlloc(harness.io(), path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(raw);
    var hex = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, hex, "0x") or std.mem.startsWith(u8, hex, "0X")) {
        hex = hex[2..];
    }
    if (hex.len % 2 != 0) return error.OddHexLength;
    const out = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(out);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

fn deployFixture(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *zevm.host_adapter.HostAdapter,
    deployer: Address,
    initcode: []const u8,
    block_ctx: guillotine_mini.BlockContext,
) !struct { address: Address, runtime_code: []const u8 } {
    try sm.setBalance(deployer, 1_000_000_000_000_000_000_000);
    const cur_nonce = try sm.getNonce(deployer);
    try sm.setNonce(deployer, cur_nonce + 1);
    var res = try zevm.evm_backend.Backend.execute(.guillotine_mini, allocator, .{
        .host = adapter.hostInterface(),
        .hardfork = .PRAGUE,
        .block_context = block_ctx,
        .caller = deployer,
        .to = null,
        .value = 0,
        .input = initcode,
        .gas = block_ctx.block_gas_limit,
        .gas_price = 1,
    });
    defer res.deinit(allocator);
    if (!res.success) return error.FixtureDeployFailed;
    const addr = res.created_address orelse return error.MissingCreatedAddress;
    const code = try sm.getCode(addr);
    return .{ .address = addr, .runtime_code = try allocator.dupe(u8, code) };
}

fn runWorkloadComparison(
    runner: *harness.Runner,
    allocator: std.mem.Allocator,
    name_allocator: std.mem.Allocator,
    label: []const u8,
    sm_mini: *state_manager.StateManager,
    adapter_mini: *zevm.host_adapter.HostAdapter,
    sm_g: *state_manager.StateManager,
    adapter_g: *zevm.host_adapter.HostAdapter,
    reusable_g: *zevm.guillotine_backend.ReusableEvm,
    caller: Address,
    target: Address,
    code: []const u8,
    input: []const u8,
    gas: u64,
    block_ctx: guillotine_mini.BlockContext,
    warmup: usize,
) !void {
    const req_mini = zevm.evm_backend.ExecutionRequest{
        .host = adapter_mini.hostInterface(),
        .hardfork = .PRAGUE,
        .block_context = block_ctx,
        .caller = caller,
        .to = target,
        .value = 0,
        .input = input,
        .gas = gas,
        .gas_price = 1,
        .code = code,
    };
    var req_g = req_mini;
    req_g.host = adapter_g.hostInterface();

    // Parity verification before timing (inside checkpoint so state is restored).
    try sm_mini.checkpoint();
    var check_mini = try zevm.evm_backend.Backend.execute(.guillotine_mini, allocator, req_mini);
    defer check_mini.deinit(allocator);
    sm_mini.revert();

    try sm_g.checkpoint();
    var check_g = try reusable_g.execute(allocator, req_g);
    defer check_g.deinit(allocator);
    sm_g.revert();

    if (!check_mini.success or !check_g.success) {
        std.debug.print("ERROR [{s}]: success mismatch mini={} (gas_left={}) guillotine={} (gas_left={})\n", .{
            label,
            check_mini.success,
            check_mini.gas_left,
            check_g.success,
            check_g.gas_left,
        });
        return error.WorkloadFailed;
    }
    if (check_mini.gas_left != check_g.gas_left) {
        std.debug.print("ERROR [{s}]: gas_left mismatch mini={} guillotine={}\n", .{ label, check_mini.gas_left, check_g.gas_left });
        return error.GasMismatch;
    }
    if (!std.mem.eql(u8, check_mini.output, check_g.output)) {
        std.debug.print("ERROR [{s}]: output mismatch\n", .{label});
        return error.OutputMismatch;
    }
    const gas_used = gas - check_mini.gas_left;

    const MiniCtx = struct {
        allocator: std.mem.Allocator,
        req: zevm.evm_backend.ExecutionRequest,
        acc: u64 = 0,
    };
    var mini_ctx = MiniCtx{ .allocator = allocator, .req = req_mini };
    const mini_name = try std.fmt.allocPrint(name_allocator, "evm_exec/{s}/guillotine_mini", .{label});
    try runner.run(mini_name, &mini_ctx, struct {
        fn f(c: *MiniCtx) !void {
            var r = try zevm.evm_backend.Backend.execute(.guillotine_mini, c.allocator, c.req);
            c.acc +%= r.gas_left;
            r.deinit(c.allocator);
            std.mem.doNotOptimizeAway(&c.acc);
        }
    }.f, .{ .gas_per_op = gas_used, .warmup_iters = warmup });

    const GuillotineCtx = struct {
        allocator: std.mem.Allocator,
        reusable: *zevm.guillotine_backend.ReusableEvm,
        req: zevm.evm_backend.ExecutionRequest,
        acc: u64 = 0,
    };
    var g_ctx = GuillotineCtx{ .allocator = allocator, .reusable = reusable_g, .req = req_g };
    const g_name = try std.fmt.allocPrint(name_allocator, "evm_exec/{s}/guillotine", .{label});
    try runner.run(g_name, &g_ctx, struct {
        fn f(c: *GuillotineCtx) !void {
            var r = try c.reusable.execute(c.allocator, c.req);
            c.acc +%= r.gas_left;
            r.deinit(c.allocator);
            std.mem.doNotOptimizeAway(&c.acc);
        }
    }.f, .{ .gas_per_op = gas_used, .warmup_iters = warmup });
}

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const cfg = try harness.parseArgs(allocator, init.args, "evm-exec");
    var name_arena = std.heap.ArenaAllocator.init(allocator);
    defer name_arena.deinit();
    const name_allocator = name_arena.allocator();
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    var reusable_g = zevm.guillotine_backend.ReusableEvm.init(allocator);
    defer reusable_g.deinit();

    const caller = makeAddress(0x1001);
    const target = makeAddress(0x1010);

    // 1. fib_1000
    {
        const block_ctx = defaultBlockCtx(30_000_000);
        var sm_mini = try state_manager.StateManager.init(allocator, null);
        defer sm_mini.deinit();
        try sm_mini.setBalance(caller, 1_000_000_000_000_000_000);
        try sm_mini.setCode(target, &FIB_1000_CODE);
        var adapter_mini = zevm.host_adapter.HostAdapter{ .state = &sm_mini };

        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        try sm_g.setBalance(caller, 1_000_000_000_000_000_000);
        try sm_g.setCode(target, &FIB_1000_CODE);
        var adapter_g = zevm.host_adapter.HostAdapter{ .state = &sm_g };

        try runWorkloadComparison(
            &runner,
            allocator,
            name_allocator,
            "fib_1000",
            &sm_mini,
            &adapter_mini,
            &sm_g,
            &adapter_g,
            &reusable_g,
            caller,
            target,
            &FIB_1000_CODE,
            &.{},
            10_000_000,
            block_ctx,
            3,
        );
    }

    // 2. keccak_loop_128
    {
        const block_ctx = defaultBlockCtx(30_000_000);
        var sm_mini = try state_manager.StateManager.init(allocator, null);
        defer sm_mini.deinit();
        try sm_mini.setBalance(caller, 1_000_000_000_000_000_000);
        try sm_mini.setCode(target, &KECCAK_LOOP_128_CODE);
        var adapter_mini = zevm.host_adapter.HostAdapter{ .state = &sm_mini };

        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        try sm_g.setBalance(caller, 1_000_000_000_000_000_000);
        try sm_g.setCode(target, &KECCAK_LOOP_128_CODE);
        var adapter_g = zevm.host_adapter.HostAdapter{ .state = &sm_g };

        try runWorkloadComparison(
            &runner,
            allocator,
            name_allocator,
            "keccak_loop_128",
            &sm_mini,
            &adapter_mini,
            &sm_g,
            &adapter_g,
            &reusable_g,
            caller,
            target,
            &KECCAK_LOOP_128_CODE,
            &.{},
            10_000_000,
            block_ctx,
            3,
        );
    }

    // 3. sload_sstore_64
    {
        const block_ctx = defaultBlockCtx(30_000_000);
        var sm_mini = try state_manager.StateManager.init(allocator, null);
        defer sm_mini.deinit();
        try sm_mini.setBalance(caller, 1_000_000_000_000_000_000);
        try sm_mini.setCode(target, &SLOAD_SSTORE_64_CODE);
        for (0..8) |slot| try sm_mini.setStorage(target, slot, 1);
        var adapter_mini = zevm.host_adapter.HostAdapter{ .state = &sm_mini };

        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        try sm_g.setBalance(caller, 1_000_000_000_000_000_000);
        try sm_g.setCode(target, &SLOAD_SSTORE_64_CODE);
        for (0..8) |slot| try sm_g.setStorage(target, slot, 1);
        var adapter_g = zevm.host_adapter.HostAdapter{ .state = &sm_g };

        try runWorkloadComparison(
            &runner,
            allocator,
            name_allocator,
            "sload_sstore_64",
            &sm_mini,
            &adapter_mini,
            &sm_g,
            &adapter_g,
            &reusable_g,
            caller,
            target,
            &SLOAD_SSTORE_64_CODE,
            &.{},
            10_000_000,
            block_ctx,
            3,
        );
    }

    // 4. erc20_transfer (Solidity fixture from ../guillotine/fixtures/erc20-transfer)
    if (decodeHexFile(allocator, "../guillotine/fixtures/erc20-transfer/bytecode.txt")) |initcode| {
        defer allocator.free(initcode);
        const calldata = try decodeHexFile(allocator, "../guillotine/fixtures/erc20-transfer/calldata.txt");
        defer allocator.free(calldata);

        const block_ctx = defaultBlockCtx(30_000_000);
        var sm_mini = try state_manager.StateManager.init(allocator, null);
        defer sm_mini.deinit();
        var adapter_mini = zevm.host_adapter.HostAdapter{ .state = &sm_mini };
        const deployed_mini = try deployFixture(allocator, &sm_mini, &adapter_mini, caller, initcode, block_ctx);
        defer allocator.free(deployed_mini.runtime_code);

        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        var adapter_g = zevm.host_adapter.HostAdapter{ .state = &sm_g };
        const deployed_g = try deployFixture(allocator, &sm_g, &adapter_g, caller, initcode, block_ctx);
        defer allocator.free(deployed_g.runtime_code);

        try runWorkloadComparison(
            &runner,
            allocator,
            name_allocator,
            "erc20_transfer",
            &sm_mini,
            &adapter_mini,
            &sm_g,
            &adapter_g,
            &reusable_g,
            caller,
            deployed_mini.address,
            deployed_mini.runtime_code,
            calldata,
            30_000_000,
            block_ctx,
            2,
        );
    } else |_| {}

    // 5. snailtracer (Solidity raytracer fixture from ../guillotine/fixtures/snailtracer)
    if (decodeHexFile(allocator, "../guillotine/fixtures/snailtracer/bytecode.txt")) |initcode| {
        defer allocator.free(initcode);
        const calldata = try decodeHexFile(allocator, "../guillotine/fixtures/snailtracer/calldata.txt");
        defer allocator.free(calldata);

        const block_ctx = defaultBlockCtx(300_000_000);
        var sm_mini = try state_manager.StateManager.init(allocator, null);
        defer sm_mini.deinit();
        var adapter_mini = zevm.host_adapter.HostAdapter{ .state = &sm_mini };
        const deployed_mini = try deployFixture(allocator, &sm_mini, &adapter_mini, caller, initcode, block_ctx);
        defer allocator.free(deployed_mini.runtime_code);

        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        var adapter_g = zevm.host_adapter.HostAdapter{ .state = &sm_g };
        const deployed_g = try deployFixture(allocator, &sm_g, &adapter_g, caller, initcode, block_ctx);
        defer allocator.free(deployed_g.runtime_code);

        try runWorkloadComparison(
            &runner,
            allocator,
            name_allocator,
            "snailtracer",
            &sm_mini,
            &adapter_mini,
            &sm_g,
            &adapter_g,
            &reusable_g,
            caller,
            deployed_mini.address,
            deployed_mini.runtime_code,
            calldata,
            300_000_000,
            block_ctx,
            1,
        );
    } else |_| {}

    try runner.finish();
}
