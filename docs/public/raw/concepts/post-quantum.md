ZEVM aligns with Voltaire and Guillotine across Ethereum's post-quantum execution roadmap:

- **Hardfork support (`OSAKA`, `AMSTERDAM`, `BOGOTA`):** `OSAKA` runs on Guillotine. `AMSTERDAM` (Glamsterdam) runs on `guillotine-mini` on every target; see [Amsterdam execution](#amsterdam-execution). `BOGOTA` (Hegotá) resolves to Amsterdam rules with the `EIP-8141` capability flag on. ZEVM does not execute frame transactions (`EIP-8141`), keyed nonces (`EIP-8250`), or proof aggregation (`EIP-8288`) yet.
- **Opt-in PQ precompile compatibility (`0x0203`–`0x0204` native, `0x0200`–`0x0202` via Guillotine):** Mainnet L1 forks keep experimental PQ precompiles off by default. When configured with `enable_pq_precompiles`, `src/precompile_compat.zig` (`executeWithPq`) natively serves `0x0203` (experimental 2-op negacyclic `NTT` over Falcon $q=12289$ and ML-DSA $q=8380417$) and `0x0204` (`LeanSphincs` V2 128-bit Keccak-256) in pure Zig on native and `wasm32` targets, while `0x0200`–`0x0202` (`ML-DSA-44/65/87`) are served by Guillotine's Zig 0.17+ backend.
- **Downstream integration:** `@tevm/node` and `@tevm/effect` expose `hardfork: 'bogota'` and `postQuantum` options directly to ZEVM instances while preserving deterministic fork replay and trusted/light mode guarantees.

## Amsterdam execution

The pinned Guillotine does not implement Amsterdam, so ZEVM runs every Amsterdam transaction, `eth_call`, and trace on `guillotine-mini`. Blocks on this fork execute serially, not in the parallel lane. No public network preset activates Amsterdam; embedded nodes opt in with `hardfork: 'amsterdam'`.

| EIP | Status |
| --- | --- |
| `EIP-7708` transfer logs | Emitted for transactions, calls, creates, and self-destructs |
| `EIP-8024` `DUPN`, `SWAPN`, `EXCHANGE` | Executed |
| `EIP-8037` state gas, `EIP-8038` access costs | Charged by the EVM. ZEVM keeps the `EIP-7825` transaction gas cap, so no state gas reservoir exists |
| `EIP-8246` no self-destruct burn | Executed |
| `EIP-7954` larger code and initcode | Applied to `CREATE` and `CREATE2`. Contract-creation transactions keep the 49,152-byte initcode limit |
| `EIP-7843` `SLOTNUM` | Executed, but always returns 0: ZEVM does not track the slot number |
| `EIP-2780`, `EIP-7976`, `EIP-7981` transaction gas | Not implemented; Osaka intrinsic gas and calldata floor apply |
| `EIP-7778` block gas accounting, `EIP-7928` block access lists | Not implemented |

An Amsterdam node is suitable for testing contracts against the new opcodes, gas costs, and logs. It cannot validate Amsterdam blocks from another client.
