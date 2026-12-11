ZEVM provides **EVM execution profiles for 20 chains (35 mainnet and testnet networks)** backed directly by [Guillotine's](https://github.com/evmts/guillotine) comptime `ChainSpec` registry (`src/chains.zig`), mapped onto **8 deduplicated comptime `ExecutionClass` instantiations**. Both CLI operators and Zig library embedders get chain-specific gas schedules, code-size limits, disabled precompiles, and native chain precompile overrides with **zero runtime chain checks on the hot path**.

> **Scope note (v0.3.0):** Multi-chain support covers **EVM execution semantics** (chain IDs, hardfork defaults, bytecode/initcode size limits, cold-access gas schedules, disabled precompiles, and chain precompile overrides). Chain-specific L2 rollup derivation pipelines, non-Ethereum deposit transaction envelopes (e.g. OP Stack `0x7E` deposits), and custom chain consensus/sequencer rules are outside the v0.3.0 execution-profile scope.

## How Zero-Cost Comptime Specialization Works

```
                 ┌───────────────────────────────────────────┐
                 │  Guillotine ChainSpec Registry (20 Chains │
                 │  / 35 Networks, resolved at comptime)     │
                 └─────────────────────┬─────────────────────┘
                                       │
            ┌──────────────────────────┴──────────────────────────┐
            ▼                                                     ▼
   Zig Library Embedder                                    CLI Runtime (`zevm --chain`)
   ChainNode(.monad)                                       MultiChainReusableEvm
   ConfiguredNode(.{ .chain = .polygon }, .{})             8 deduplicated ExecutionClass
   ───────────────────────────────────────────             specializations (lazy-init)
   • Compiles ONLY that chain's Evm(EvmConfig)             • ethereum / op_stack / polygon
   • 0 runtime branches on opcode dispatch                 • monad / bsc / hyperevm
   • Chain limits/costs folded into constants              • tempo / avalanche (~15 MB total)
   • 0 bytes added to zevm-light.wasm                      • 0 overhead on Ethereum Mainnet
```

1. **Zig embedders (`ChainNode(comptime chain)` / `ChainReusableEvm(comptime chain)`)**:
   Every chain execution parameter — `max_bytecode_size`, `max_initcode_size`, `cold_account_access_cost`, `cold_sload_cost`, `forbid_create_in_delegated`, disabled precompiles (e.g., Polygon disabling KZG `0x0A`), and custom chain precompile tables (e.g., HyperEVM's 28 precompiles, Monad's 7, BSC's 6, OP Stack Isthmus/Jovian's 5, Avalanche/Flare's Granite `0x100` P256VERIFY at 6,900 gas on Cancun) — is folded into a single `guillotine.Evm(evmConfigFor(chain, null))` type at compile time.
2. **CLI runtime (`zevm --chain <name>`) — 8 Deduplicated Execution Classes**:
   All 35 networks map onto **8 deduplicated comptime `ExecutionClass` EVM instantiations**, lazy-initialized only when selected, keeping the `ReleaseFast` binary at **~15 MB** with zero overhead for Ethereum Mainnet:
   - `ethereum` (standard L1 EVM rules, distinct `chainId`/block limits/fork defaults): `ethereum`, `base`, `arbitrum-one`, `arbitrum-nova`, `gnosis`, `gnosis-chiado`, `mantle`, `mantle-sepolia`, `cronos`, `cronos-testnet`, `plasma`, `plasma-testnet`, `arc`, `arc-testnet`
   - `op_stack` (5 OP Stack Isthmus/Jovian precompile overrides including `0x100` P256VERIFY at 3,450 gas): `op-mainnet`, `op-sepolia`, `ink`, `ink-sepolia`, `worldchain`, `worldchain-sepolia`, `xlayer`, `xlayer-testnet`
   - `polygon` (32 KiB max bytecode, KZG `0x0A` disabled): `polygon`, `polygon-amoy`
   - `monad` (128 KiB bytecode / 256 KiB initcode, 10,100 cold `BALANCE` / 8,100 cold `SLOAD`, 7 precompile overrides, forbids `CREATE` in EIP-7702): `monad`, `monad-testnet`
   - `bsc` (6 BEP precompile overrides including `0x69` Tendermint secp256k1 recover & BEP-126 BLST): `bsc`, `bsc-chapel`
   - `hyperevm` (28 HyperCore precompile overrides, 5× `ECRECOVER` gas): `hyperevm`, `hyperevm-testnet`
   - `tempo` (Prague/Osaka `MODEXP` pricing + chain precompile override): `tempo`, `tempo-moderato`
   - `avalanche` (Granite `0x100` P256VERIFY at 6,900 gas on Cancun): `avalanche`, `avalanche-fuji`, `flare`
3. **Strict tracing parity**:
   Ethereum-class networks route through `guillotine_backend.ReusableEvm` with dynamic hardfork dispatch and opcode-level inspector tracing (`debug_trace*`). Non-Ethereum specialized execution classes return `error.UnsupportedChainInspector` if an opcode inspector is attached, rather than silently falling back to Ethereum gas or precompile rules.
4. **WASM / 32-bit light-client isolation**:
   On `!evm_backend.guillotine_supported` targets (`wasm32`), `src/chains.zig` compiles only the lightweight `ChainId` enum and verified metadata lookup table (tested for 35/35 parity against comptime `effectiveSpecFor`) — adding **zero bytes** of Guillotine code to `zevm-light.wasm`.

## CLI Usage

List all 35 supported networks with their chain IDs, native symbols, default hardforks, max bytecode sizes, block gas limits, cold access gas costs, and precompile override counts:

```bash
zevm --list-chains
```

Launch ZEVM specialized for any supported chain (case-insensitive, accepts canonical kebab-case, `snake_case`, and common ecosystem aliases like `optimism`, `arbitrum`, `matic`, `bnb`, `avax`, `xdai`, `hyperliquid`):

```bash
# Monad Mainnet (128 KiB bytecode, 256 KiB initcode, 10,100 cold BALANCE / 8,100 cold SLOAD)
zevm --chain monad --port 8545

# Polygon PoS (32 KiB bytecode, EIP-4844 / KZG 0x0A disabled)
zevm --chain polygon --port 8545

# Base / OP Stack / HyperEVM / BSC / Avalanche / Tempo
zevm --chain base --port 8545
zevm --chain hyperevm --port 8545
zevm --chain bsc --port 8545
```

You can also specify `"chain": "monad"` (or any chain name/alias) inside a JSON configuration file passed to `--config`.

## Zig Library Embedding

Parameterize a node at compile time with `zevm.ChainNode(comptime chain)` or `zevm.NodeBuildConfig.forChain(comptime chain)`:

```zig
const std = @import("std");
const zevm = @import("zevm");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    // Compiles ONLY Monad's comptime-specialized Guillotine EVM:
    // 128 KiB max code, 10,100 cold BALANCE, 8,100 cold SLOAD, forbid CREATE in EIP-7702.
    var node = try zevm.ChainNode(.monad).init(gpa.allocator(), .{});
    defer node.deinit();

    const chain_id = node.runtime().chain_id; // 143
    _ = chain_id;
}
```

Or use `zevm.chains.ChainReusableEvm(.polygon)` directly for standalone comptime-specialized EVM execution without starting a full node.

## Supported 20 Chains (35 Networks)

| Chain | Network Names (`--chain`) | Chain ID(s) | Symbol | Default Fork | Notable Comptime Differences |
| --- | --- | --- | --- | --- | --- |
| **Ethereum** | `ethereum` (`eth`, `mainnet`) | `1` | `ETH` | `OSAKA` | Canonical L1 reference (`24 KiB` code, `2600/2100` cold) |
| **Base** | `base` | `8453` | `ETH` | `OSAKA` | OP Stack (`150M` gas limit, `200 ms` blocks) |
| **OP Mainnet** | `op-mainnet`, `op-sepolia` (`op`, `optimism`) | `10`, `11155420` | `ETH` | `PRAGUE` | OP Stack Isthmus precompiles (`P256VERIFY` + BN254/BLS) |
| **Arbitrum One** | `arbitrum-one` (`arb`, `arbitrum`) | `42161` | `ETH` | `PRAGUE` | Arbitrum Orbit Nitro (`250 ms` blocks) |
| **Arbitrum Nova** | `arbitrum-nova` | `42170` | `ETH` | `PRAGUE` | AnyTrust Orbit (`250 ms` blocks) |
| **Polygon PoS** | `polygon`, `polygon-amoy` (`matic`) | `137`, `80002` | `POL` | `OSAKA` | `32 KiB` max bytecode, KZG `0x0A` disabled |
| **Monad** | `monad`, `monad-testnet` | `143`, `10143` | `MON` | `PRAGUE` | `128 KiB` code / `256 KiB` initcode, `10100/8100` cold gas, 7 precompile overrides, forbids `CREATE` in EIP-7702 |
| **BNB Smart Chain** | `bsc`, `bsc-chapel` (`bnb`) | `56`, `97` | `BNB` | `OSAKA` | `140M` gas limit, 6 BEP precompile overrides (incl. BEP-126 BLST `0x66`) |
| **HyperEVM** | `hyperevm`, `hyperevm-testnet` (`hyper`, `hyperliquid`) | `999`, `998` | `HYPE` | `CANCUN` | 28 HyperCore read/write precompile overrides |
| **Avalanche C-Chain** | `avalanche`, `avalanche-fuji` (`avax`, `fuji`) | `43114`, `43113` | `AVAX` | `CANCUN` | Granite `0x100` `P256VERIFY` precompile override |
| **Flare** | `flare` | `14` | `FLR` | `CANCUN` | `0x100` precompile override |
| **Gnosis** | `gnosis`, `gnosis-chiado` (`xdai`) | `100`, `10200` | `xDAI` | `OSAKA` | `17M` gas limit, `5s` blocks |
| **Mantle** | `mantle`, `mantle-sepolia` | `5000`, `5003` | `MNT` | `OSAKA` | High gas-limit OP Stack (`200B` gas limit) |
| **Cronos** | `cronos`, `cronos-testnet` | `25`, `338` | `CRO` | `PRAGUE` | `60M` gas limit |
| **Plasma** | `plasma`, `plasma-testnet` | `9745`, `9746` | `XPL` | `PRAGUE` | `36M` gas limit, `1s` blocks |
| **Arc** | `arc`, `arc-testnet` | `5042`, `5042002` | `USDC` | `OSAKA` | Native `USDC` gas, `500 ms` blocks |
| **Tempo** | `tempo`, `tempo-moderato` | `4217`, `42431` | `USD` | `OSAKA` | `500M` gas limit, 1 chain precompile override |
| **Ink** | `ink`, `ink-sepolia` | `57073`, `763373` | `ETH` | `PRAGUE` | OP Stack Isthmus (5 precompile overrides) |
| **World Chain** | `worldchain`, `worldchain-sepolia` (`world`) | `480`, `4801` | `ETH` | `PRAGUE` | OP Stack Isthmus (`100M` gas limit, 5 precompile overrides) |
| **X Layer** | `xlayer`, `xlayer-testnet` (`x-layer`) | `196`, `1952` | `OKB` | `PRAGUE` | OP Stack Isthmus (`210M` gas limit, 5 precompile overrides) |

## Verification

Unit and live-execution tests in `src/chains.zig`, `src/node/node.zig`, and `src/cli.zig` verify:
- All **35 networks** roundtrip through `fromString`, `fromNumericId`, `canonicalName`, and `metadata`, with `wasmFallbackMetadata` tested for 35/35 exact field parity against comptime `effectiveSpecFor`.
- **All 8 execution classes** run live positive and negative execution probes (plus `MultiChainReusableEvm` differential parity):
  - `ethereum` / `base`: dynamic hardfork dispatch & EIP-170 `24 KiB` limit.
  - `op_stack` (`op-mainnet` / `ink`): `0x100` `P256VERIFY` succeeds at `3,450` gas and OOGs at `3,449` gas (also verified end-to-end through `ChainNode(.op_mainnet)`).
  - `polygon`: deploys `30 KiB` runtime bytecode and disables KZG point evaluation (`0x0A`) at runtime.
  - `monad`: charges exact cold `BALANCE` (`10,100`) and cold `SLOAD` (`8,100`) gas (`+13,500` gas delta vs Ethereum), deploys `30 KiB` runtime bytecode, and rejects opcode inspectors with `error.UnsupportedChainInspector`.
  - `hyperevm`: charges 5× `ECRECOVER` gas (OOGs at `10,000` gas) and rejects invalid HyperCore `0x800` input.
  - `tempo`: enforces Prague `200`-gas vs Osaka `500`-gas `MODEXP` minimum and disabled `0x100`.
  - `avalanche`: executes Granite `0x100` `P256VERIFY` on Cancun at `6,900` gas and OOGs at `6,899` gas.
  - `bsc`: executes `0x69` Tendermint secp256k1 recovery and rejects deprecated `0x64`.
- CLI `--list-chains`, `--chain` presets/aliases, and invalid/missing value handling are covered by unit tests in `src/cli.zig`.
