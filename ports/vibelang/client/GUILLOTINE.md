# Interface with the Guillotine VibeLang port

The built client and the conformance runner both execute `src/interpreter.vibe`.
They do not load the independent Guillotine VibeLang port. Connecting it
requires an adapter implementing `EvmBackend` from `src/evm_interface.vibe`.
The client supplies `EvmHost` through `WorldState` in `src/state.vibe`.
The results in this directory measure the built-in interpreter only.

| Zig | Here |
| --- | --- |
| `src/evm_backend.zig` `Backend`, `ExecutionRequest`, `ExecutionResult` | `EvmBackend`, `EvmRequest`, `EvmResult` |
| `src/host_adapter.zig` `HostAdapter` | `EvmHost` |
| guillotine-mini `inspector.zig` | `EvmTracer`, `EvmStep` |

## To plug a backend in

1. Export a class that implements `EvmBackend`.
2. Construct it where the programs construct `new Interpreter()`: `src/zevm.vibe` and `src/conformance.vibe`.
3. `vibelang aot` merges every module into one scope, so top-level names must be unique across both ports. Prefix them.
4. Preserve the separate simulation backend and the selected execution network.
5. Run `build/conformance` on the same fixture trees, then `test/compare.mjs`,
   `test/chains.mjs`, `test/history.mjs` and `test/disk.mjs`. Compare results
   with [RESULTS.md](RESULTS.md).

## Values

- Addresses, slots, words and balances are non-negative `bigint`s. The client never passes a value out of range, and the backend must not either: reduce modulo 2^256 before a value reaches the host.
- Gas, nonces and block numbers are exact `bigint`s. `refund` and `depth` in `EvmStep` are numbers.
- Byte arrays are borrowed. Neither side may change one it received, or keep one after the call. A backend that returns part of its memory as `output` must copy it if that memory is reused.
- `hf` is the hardfork number from `src/fork.vibe` (`FRONTIER` 0 onwards, in activation order). Compare with `>=`.

## What the client does before and after `execute`

Before: checks the signature, nonce, balance and intrinsic gas; buys gas; increases the sender's nonce; warms the sender, target, coinbase, precompiles and access list; applies EIP-7702 authorizations. `gas` is what remains.

After: applies the refund cap (one half, or one fifth from London), the EIP-7623 floor, the coinbase payment, scheduled deletions and EIP-161 clearing.

## What the backend does

- **Outer frame.** For a call it moves `value` from `caller` to `to` and runs the code of `to`, following one EIP-7702 delegation. For a creation (`to` is null) it runs `input` as init code at `createAddress`; the nonce of the sender is already increased.
- **Undoing.** It takes `host.snapshot()` before each frame and calls `host.revertTo` when the frame fails, the outer frame included. `execute` returns with the state either complete or restored.
- **Never throws.** Every halt is an `EvmResult` with `success` false. `halt` holds the name of an exceptional halt and is empty for success and `REVERT`. All gas of a halted frame is gone.
- **Refund.** `refund` is the total for the transaction, before the cap, and 0 when the outer frame failed.
- **Precompiles.** The backend dispatches them. `src/precompiles.vibe` can be reused; it has no dependency on the interpreter.
- **Access lists.** `accessAddress` and `accessSlot` return true for a cold entry and warm it. With `host.tracksAccess` set the backend also calls them on forks before Berlin and ignores the answer; `eth_createAccessList` depends on that.
- **`movedPrecompiles`.** Present only for `eth_simulateV1`. An address in the map acts as the precompile given; one mapped to null succeeds with no output at no cost.

## Tracer calls

Given a `tracer`, the backend makes these calls in execution order:

| Call | When |
| --- | --- |
| `enter(kind, …)` | before each frame, the outer one and precompile calls included; `kind` is the opcode that opens it (`0xf1` or `0xf0` for the outer frame). A call or creation refused for depth, balance or nonce gets `enter` and then a failed `exit` |
| `step(s)` | before each opcode; `s.stack` has `s.stackSize` live words and may be longer |
| `storage`, `log`, `selfDestruct` | when the effect happens |
| `stepEnd(op, address, cost, error)` | after the opcode and any frame it opened; `cost` includes gas forwarded to that frame |
| `exit(…)` | when the frame ends; `error` is empty on success |

Error names match guillotine-mini, because `debug_trace*` replies contain them and the comparison is on text. A backend without tracing may ignore `tracer`; then scenarios 08 and 09 fail and the others do not.

## State and benchmark checks

A completed transaction must leave the undo journal usable for the next
snapshot and for `--datadir` persistence. The account changes before each
block and those from execution are recorded separately. A restart recalculates
each state root, and independent proof checks cover historical reads, a rewind,
and the next block after reopening.

Run `node bench/import.mjs REFERENCE_BINARY PORT_BINARY 5` after the adapter
passes the same public CLI checks. The harness requires equal Engine responses,
receipts, latest blocks and the final account proof before starting a timed run.
