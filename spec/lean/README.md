# Exact gas refunds

`ZevmSpec.effectiveGasUsed_exact_refund` proves how much a refund saves relative to
the zero-refund bill. The savings equal the least of the counter, the fork cap
and the gas above the calldata floor. When the floor exceeds execution gas,
the savings are zero.

Lean uses natural numbers and derives the calldata floor from the fork and byte
counts. The Z3 integer model covers every unsigned 64-bit floor. Its separate existing
`eip7623_effective_gas_no_underflow` bit-vector check covers subtraction at 64 bits.

From the repository root, with the pinned Lean and Zig toolchains, Z3 and Zig
dependencies available, run

```sh
(cd spec/lean && lean ZevmSpec/ConsensusMath.lean)
z3 verify/smt/proofs/gas_history_refund_after_floor.smt2
z3 verify/smt/proofs/vacuity/gas_history_refund_after_floor.vacuity.smt2
zig build fuzz -Dfuzz-filter=effectiveGasUsed
```

Expect `unsat` for the negated claim and `sat` for its premises. The Zig property
compares savings from the real billing function against an independent formula
for Berlin, London, Cancun, Prague and Osaka. It exercises 2,160 boundary tuples
and 5,120 seeded tuples across all three unsigned 64-bit inputs, including
synthetic floors outside valid transactions. Rerun the same filter for seed
`0x7a65_766d_f100_3529`. A failed comparison prints the fork and exact inputs.
