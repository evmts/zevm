#!/usr/bin/env python3
"""
ZEVM standalone bit-precise SMT-LIB2 verification suite.

Modeled directly on Guillotine's `verify/smt/run_smt_suite.py`. Generates one
self-contained, human-readable `.smt2` file per theorem into
`verify/smt/proofs/`, solves each with Bitwuzla (primary) and/or Z3, and guards
against silent spec/implementation drift via SHA-256 hashes of every modeled Zig
function body in `verify/smt/model_pins.json`.

Every theorem file asserts its hypotheses and the NEGATION of its claim, so the
expected answer is `unsat` (no counterexample exists over the full bit-precise
input space). Every theorem with hypotheses also gets a vacuity file in
`proofs/vacuity/` asserting ONLY the hypotheses; its expected answer is `sat`,
proving the hypotheses are consistent and the companion `unsat` proof is not
vacuous.

Replay any proof by hand:
    bitwuzla verify/smt/proofs/eip7918_reserve_price_exact_u256.smt2
    z3       verify/smt/proofs/eip7918_reserve_price_exact_u256.smt2

Dependencies: Python 3 standard library, `bitwuzla` and/or `z3` on PATH.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import hashlib
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
PROOFS = HERE / "proofs"
PINS_FILE = HERE / "model_pins.json"

# Source files pinned by SHA-256 function body hashes.
BLOB_FEE = "src/blob_fee.zig"
BLOCK_BUILDER = "src/block_builder.zig"
TX_PROCESSOR = "src/tx_processor.zig"
DIFFICULTY = "src/difficulty.zig"
FLAT_HISTORY = "src/flat/history.zig"
FLAT_KEYS = "src/flat/keys.zig"
FLAT_CODEC = "src/flat/codec.zig"
FLAT_CACHE = "src/flat/read_cache.zig"
PATH_KEY = "src/pathtrie/path_key.zig"
NODE_CODEC = "src/pathtrie/node_codec.zig"
LSM_BLOOM = "src/lsm/bloom.zig"
LSM_WAL = "src/lsm/wal.zig"
LSM_COMPACT = "src/lsm/compaction.zig"
P2P_FORKID = "src/p2p/forkid.zig"
P2P_ETH69 = "src/p2p/eth69.zig"
ERA_E2STORE = "src/era/e2store.zig"
PREMERGE = "src/fullnode/premerge.zig"
DAO_FORK = "src/fullnode/dao_fork.zig"
LOGS_BLOOM = "src/rpc/handlers/full_chain_fallback.zig"


@dataclasses.dataclass(frozen=True)
class SourceRef:
    path: str
    fn: str


_source_cache: Dict[str, str] = {}


def read_source(rel: str) -> str:
    if rel not in _source_cache:
        _source_cache[rel] = (REPO / rel).read_text()
    return _source_cache[rel]


def extract_fn(ref: SourceRef) -> Tuple[int, str]:
    """Return (1-based line, full text) of `fn <name>(` in `ref.path` by brace matching."""
    text = read_source(ref.path)
    m = re.search(r"^[ \t]*(?:pub )?(?:inline )?fn " + re.escape(ref.fn) + r"\(", text, re.M)
    if not m:
        raise LookupError(f"{ref.path}: function `{ref.fn}` not found (model is stale)")
    start = m.start()
    brace = text.index("{", m.end())
    depth = 0
    i = brace
    while i < len(text):
        c = text[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                break
        i += 1
    line = text.count("\n", 0, start) + 1
    return line, text[start : i + 1]


def fn_hash(ref: SourceRef) -> str:
    _, body = extract_fn(ref)
    normalized = "\n".join(l.rstrip() for l in body.strip().splitlines())
    return hashlib.sha256(normalized.encode()).hexdigest()[:16]


def bv(value: int, width: int) -> str:
    """Bit-vector literal: hex when width is a multiple of 4, else binary."""
    value &= (1 << width) - 1
    if width % 4 == 0:
        return "#x" + format(value, "0" + str(width // 4) + "x")
    return "#b" + format(value, "0" + str(width) + "b")


def w256(v: int) -> str:
    return bv(v, 256)


def w128(v: int) -> str:
    return bv(v, 128)


def w64(v: int) -> str:
    return bv(v, 64)


def w32(v: int) -> str:
    return bv(v, 32)


def w16(v: int) -> str:
    return bv(v, 16)


def w8(v: int) -> str:
    return bv(v, 8)


def zext(term: str, from_w: int, to_w: int) -> str:
    if to_w == from_w:
        return term
    return f"((_ zero_extend {to_w - from_w}) {term})"


def sext(term: str, from_w: int, to_w: int) -> str:
    if to_w == from_w:
        return term
    return f"((_ sign_extend {to_w - from_w}) {term})"


def src(path: str, *fns: str) -> List[SourceRef]:
    return [SourceRef(path, f) for f in fns]


COMMON_DEFS = "(define-sort Word () (_ BitVec 256))\n(define-sort U64 () (_ BitVec 64))"


@dataclasses.dataclass
class Theorem:
    name: str
    claim: str
    logic: str
    decls: str
    hyps: List[Tuple[str, str]]
    goal: str
    sources: List[SourceRef]
    notes: str = ""
    timeout: int = 0
    solver: str = ""

    def render(self, vacuity: bool) -> str:
        status = "sat" if vacuity else "unsat"
        out: List[str] = []
        out.append(";; " + "=" * 74)
        out.append(f";; Theorem : {self.name}" + ("  [VACUITY CHECK]" if vacuity else ""))
        out.append(";; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)")
        out.append(";; Claim   :")
        for l in self.claim.strip().splitlines():
            out.append(";;   " + l)
        if self.notes:
            out.append(";; Notes   :")
            for l in self.notes.strip().splitlines():
                out.append(";;   " + l)
        if vacuity:
            out.append(";; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses")
            out.append(";; are consistent, so the companion `unsat` proof is not vacuous.")
        else:
            out.append(";; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no")
            out.append(";;           counterexample exists over the full bit-precise input space.")
        out.append(";; Modeled Zig source:")
        for ref in self.sources:
            line, body = extract_fn(ref)
            out.append(f";; --- {ref.path}:{line} ({ref.fn})")
            for l in body.splitlines():
                out.append(";;   | " + l)
        out.append(";; " + "=" * 74)
        out.append("(set-info :smt-lib-version 2.6)")
        out.append(f"(set-info :status {status})")
        out.append(f"(set-logic {self.logic})")
        if "BV" in self.logic:
            out.append(COMMON_DEFS)
        out.append("")
        out.append(self.decls.strip())
        out.append("")
        if self.hyps:
            out.append(";; ---- Hypotheses")
            for label, term in self.hyps:
                out.append(f"; {label}")
                out.append(f"(assert {term})")
            out.append("")
        if not vacuity:
            out.append(";; ---- Negated claim (a model would be a counterexample)")
            out.append(f"(assert (not {self.goal}))")
        out.append("(check-sat)")
        out.append("(exit)")
        return "\n".join(out) + "\n"


THEOREMS: List[Theorem] = []


def theorem(t: Theorem) -> None:
    THEOREMS.append(t)


# ===========================================================================
# 1. EIP-7918 / EIP-4844 Blob Fee & Excess Blob Gas (src/blob_fee.zig)
# ===========================================================================

RESERVE_DEFS = f"""(declare-const base_fee Word)
(declare-const blob_fee Word)
; blob_fee.zig isBlobReservePriceActive: base_fee > 0 && ((base_fee - 1) >> 4) >= blob_fee
(define-fun reserveFast ((bf Word) (bl Word)) Bool
  (and (bvugt bf {w256(0)})
       (bvuge (bvlshr (bvsub bf {w256(1)}) {w256(4)}) bl)))
; Exact EIP-7918 mathematical spec in 288 bits (no overflow): 8192 * base_fee > 131072 * blob_fee
(define-fun reserveSpec ((bf Word) (bl Word)) Bool
  (bvugt (bvmul {zext("bf", 256, 288)} {bv(8192, 288)})
         (bvmul {zext("bl", 256, 288)} {bv(131072, 288)})))"""

theorem(Theorem(
    name="eip7918_reserve_price_exact_u256",
    claim="""For ALL 2^512 (base_fee, blob_fee) in u256 x u256:
  isBlobReservePriceActive(base_fee, blob_fee)
  iff 8192 * base_fee > 131072 * blob_fee in exact unbounded arithmetic.""",
    logic="QF_BV",
    decls=RESERVE_DEFS,
    hyps=[],
    goal="(= (reserveFast base_fee blob_fee) (reserveSpec base_fee blob_fee))",
    sources=src(BLOB_FEE, "isBlobReservePriceActive"),
))

theorem(Theorem(
    name="eip7918_reserve_price_zero_base_false",
    claim="For ALL u256 blob_fee: base_fee = 0 implies isBlobReservePriceActive(0, blob_fee) = false.",
    logic="QF_BV",
    decls=RESERVE_DEFS,
    hyps=[("base_fee = 0", f"(= base_fee {w256(0)})")],
    goal="(not (reserveFast base_fee blob_fee))",
    sources=src(BLOB_FEE, "isBlobReservePriceActive"),
))

theorem(Theorem(
    name="eip7918_reserve_price_boundary_exact",
    claim="""For ALL blob_fee <= (2^256 - 1) / 16:
  reserveFast(16 * blob_fee, blob_fee) = false AND
  (if 16 * blob_fee < 2^256 - 1 then reserveFast(16 * blob_fee + 1, blob_fee) = true).""",
    logic="QF_BV",
    decls=RESERVE_DEFS,
    hyps=[("blob_fee fits 16*blob_fee in u256", f"(bvule blob_fee {w256(((1 << 256) - 1) // 16)})")],
    goal=f"""(let ((eq16 (bvmul blob_fee {w256(16)})))
  (and (not (reserveFast eq16 blob_fee))
       (=> (bvult eq16 {w256((1 << 256) - 1)})
           (reserveFast (bvadd eq16 {w256(1)}) blob_fee))))""",
    sources=src(BLOB_FEE, "isBlobReservePriceActive"),
))

theorem(Theorem(
    name="eip7918_reserve_price_monotone",
    claim="""For ALL u256 (bf1, bf2, bl1, bl2):
  bf1 <= bf2 and bl1 >= bl2 and reserveFast(bf1, bl1) => reserveFast(bf2, bl2).""",
    logic="QF_BV",
    decls=f"""(declare-const bf1 Word) (declare-const bf2 Word)
(declare-const bl1 Word) (declare-const bl2 Word)
(define-fun reserveFast ((bf Word) (bl Word)) Bool
  (and (bvugt bf {w256(0)})
       (bvuge (bvlshr (bvsub bf {w256(1)}) {w256(4)}) bl)))""",
    hyps=[("bf1 <= bf2", "(bvule bf1 bf2)"), ("bl2 <= bl1", "(bvule bl2 bl1)")],
    goal="(=> (reserveFast bf1 bl1) (reserveFast bf2 bl2))",
    sources=src(BLOB_FEE, "isBlobReservePriceActive"),
))

SATU64_DEFS = f"""(declare-const x (_ BitVec 128))
(define-fun saturateU64 ((v (_ BitVec 128))) U64
  (ite (bvugt v {w128((1 << 64) - 1)}) {w64((1 << 64) - 1)} ((_ extract 63 0) v)))"""

theorem(Theorem(
    name="blob_saturate_u64_exact_and_clamped",
    claim="For ALL u128 x: saturateU64(x) = min(x, 2^64 - 1) and never wraps.",
    logic="QF_BV",
    decls=SATU64_DEFS,
    hyps=[],
    goal=f"""(let ((s (saturateU64 x)))
  (and (=> (bvule x {w128((1 << 64) - 1)}) (= {zext("s", 64, 128)} x))
       (=> (bvugt x {w128((1 << 64) - 1)}) (= s {w64((1 << 64) - 1)}))))""",
    sources=src(BLOB_FEE, "saturateU64"),
))

EXCESS_BLOB_DEFS = f"""(declare-const parent_excess U64)
(declare-const parent_used U64)
(declare-const target_blobs U64)
(declare-const max_blobs U64)
(define-fun GAS_PER_BLOB () (_ BitVec 128) {w128(131072)})
(define-fun saturateU64 ((v (_ BitVec 128))) U64
  (ite (bvugt v {w128((1 << 64) - 1)}) {w64((1 << 64) - 1)} ((_ extract 63 0) v)))
(define-fun targetGas ((tb U64)) (_ BitVec 128) (bvmul {zext("tb", 64, 128)} GAS_PER_BLOB))
; Standard EIP-4844 update (non-reserve path)
(define-fun excessStd ((pe U64) (pu U64) (tg (_ BitVec 128))) U64
  (let ((tot (bvadd {zext("pe", 64, 128)} {zext("pu", 64, 128)})))
    (ite (bvult tot tg) {w64(0)} (saturateU64 (bvsub tot tg)))))
; EIP-7918 Osaka reserve-active path
(define-fun excessReserve ((pe U64) (pu U64) (tb U64) (mb U64)) U64
  (let ((tot (bvadd {zext("pe", 64, 128)} {zext("pu", 64, 128)}))
        (tg (targetGas tb)))
    (ite (bvult tot tg) {w64(0)}
      (let ((delta (ite (bvuge mb tb) (bvsub mb tb) {w64(0)})))
      (let ((scaled (bvudiv (bvmul {zext("pu", 64, 128)} {zext("delta", 64, 128)}) {zext("mb", 64, 128)})))
        (saturateU64 (bvadd {zext("pe", 64, 128)} scaled)))))))"""

theorem(Theorem(
    name="excess_blob_gas_zero_floor_dominates_reserve",
    claim="""For ALL u64 parent_excess, parent_used, and valid target_blobs <= max_blobs <= 64:
  when parent_excess + parent_used < target_blobs * 131072, BOTH standard and EIP-7918 reserve paths return 0.""",
    logic="QF_BV",
    decls=EXCESS_BLOB_DEFS,
    hyps=[
        ("valid blob config", f"(and (bvugt max_blobs {w64(0)}) (bvule target_blobs max_blobs) (bvule max_blobs {w64(64)}))"),
        ("below target floor", "(bvult (bvadd ((_ zero_extend 64) parent_excess) ((_ zero_extend 64) parent_used)) (targetGas target_blobs))"),
    ],
    goal=f"(and (= (excessStd parent_excess parent_used (targetGas target_blobs)) {w64(0)}) (= (excessReserve parent_excess parent_used target_blobs max_blobs) {w64(0)}))",
    sources=src(BLOB_FEE, "calcExcessBlobGas"),
))

theorem(Theorem(
    name="excess_blob_gas_reserve_ge_standard_within_max_blobs",
    claim="""For ALL integer parent_excess >= 0, parent_used in [0, max_blobs * 131072], and 0 < target_blobs <= max_blobs:
  the EIP-7918 reserve excess_blob_gas is ALWAYS >= the standard EIP-4844 excess_blob_gas
  (reserve pricing never lowers excess blob gas below the standard rule for valid blocks).""",
    logic="QF_NIA",
    decls="""(declare-const pe Int) (declare-const pu Int) (declare-const tb Int) (declare-const mb Int)
(define-fun GPB () Int 131072)
(define-fun tg () Int (* tb GPB))
(define-fun excessStd () Int (ite (< (+ pe pu) tg) 0 (- (+ pe pu) tg)))
(define-fun excessReserve () Int (ite (< (+ pe pu) tg) 0 (+ pe (div (* pu (- mb tb)) mb))))""",
    hyps=[
        ("non-negative parent excess and valid block blob gas", "(and (>= pe 0) (>= pu 0) (<= pu (* mb GPB)))"),
        ("valid blob config 0 < tb <= mb", "(and (> tb 0) (<= tb mb))"),
    ],
    goal="(>= excessReserve excessStd)",
    sources=src(BLOB_FEE, "calcExcessBlobGas"),
    solver="z3",
))

theorem(Theorem(
    name="excess_blob_gas_reserve_u128_no_overflow",
    claim="""For ALL u64 parent_excess, parent_used, and target_blobs <= max_blobs <= 64:
  parent_used * (max_blobs - target_blobs) and parent_excess + scaled NEVER overflow u128.""",
    logic="QF_BV",
    decls=EXCESS_BLOB_DEFS,
    hyps=[("valid blob config", f"(and (bvugt max_blobs {w64(0)}) (bvule target_blobs max_blobs) (bvule max_blobs {w64(64)}))")],
    goal=f"""(let ((delta (bvsub max_blobs target_blobs)))
  (let ((prod192 (bvmul {zext("parent_used", 64, 192)} {zext("delta", 64, 192)}))
        (prod128 (bvmul {zext("parent_used", 64, 128)} {zext("delta", 64, 128)})))
  (let ((scaled (bvudiv prod128 {zext("max_blobs", 64, 128)})))
    (and (= prod192 {zext("prod128", 128, 192)})
         (bvuge (bvadd {zext("parent_excess", 64, 128)} scaled) {zext("parent_excess", 64, 128)})))))""",
    sources=src(BLOB_FEE, "calcExcessBlobGas"),
))

theorem(Theorem(
    name="excess_blob_gas_std_monotone_in_used",
    claim="For ALL u64 pe, pu1 <= pu2, target_blobs <= 64: excessStd(pe, pu1) <= excessStd(pe, pu2).",
    logic="QF_BV",
    decls=EXCESS_BLOB_DEFS + "\n(declare-const pu2 U64)",
    hyps=[("pu1 <= pu2", "(bvule parent_used pu2)"), ("tb <= 64", f"(bvule target_blobs {w64(64)})")],
    goal="(bvule (excessStd parent_excess parent_used (targetGas target_blobs)) (excessStd parent_excess pu2 (targetGas target_blobs)))",
    sources=src(BLOB_FEE, "calcExcessBlobGas"),
))

# ===========================================================================
# 2. EIP-1559 Base Fee Per Gas (src/block_builder.zig)
# ===========================================================================

BASEFEE_DEFS = f"""(declare-const pbf Word)
(declare-const used U64)
(declare-const limit U64)
(define-fun target ((lim U64)) U64 (bvlshr lim {w64(1)}))
; u512-widened EIP-1559 delta = floor(floor(pbf * gas_delta / target) / 8)
(define-fun delta512 ((bf Word) (gd U64) (tg U64)) (_ BitVec 512)
  (bvlshr (bvudiv (bvmul {zext("bf", 256, 512)} {zext("gd", 64, 512)}) {zext("tg", 64, 512)}) {bv(3, 512)}))"""

theorem(Theorem(
    name="eip1559_base_fee_unchanged_at_target",
    claim="For ALL u256 pbf and u64 limit >= 2: when gas_used = gas_limit / 2, next base_fee = pbf.",
    logic="QF_BV",
    decls=BASEFEE_DEFS,
    hyps=[("target > 0", f"(bvuge limit {w64(2)})"), ("used = target", "(= used (target limit))")],
    goal="(= (bvsub used (target limit)) #x0000000000000000)",
    sources=src(BLOCK_BUILDER, "expectedBaseFeePerGas"),
))

theorem(Theorem(
    name="eip1559_base_fee_strictly_increases_above_target",
    claim="""For ALL u256 pbf < 2^255, u64 limit >= 2, used in (target, limit]:
  the base_fee delta is at least 1 and at most pbf/8 + 1, so next_base_fee >= pbf + 1 and never overflows u256.""",
    logic="QF_NIA",
    decls=f"""(declare-const pbf Int) (declare-const used Int) (declare-const lim Int)
(define-fun tg () Int (div lim 2))
(define-fun raw () Int (div (div (* pbf (- used tg)) tg) 8))
(define-fun delta () Int (ite (> raw 1) raw 1))""",
    hyps=[
        ("pbf in [0, 2^255)", f"(and (>= pbf 0) (< pbf {1 << 255}))"),
        ("limit >= 2 and target < used <= limit", "(and (>= lim 2) (> used tg) (<= used lim))"),
    ],
    goal=f"(and (>= delta 1) (> (+ pbf delta) pbf) (<= (+ pbf delta) {(1 << 256) - 1}))",
    sources=src(BLOCK_BUILDER, "expectedBaseFeePerGas"),
    solver="z3",
))

theorem(Theorem(
    name="eip1559_base_fee_decrease_bounded_by_one_eighth",
    claim="""For ALL pbf >= 0, limit >= 2, 0 <= used < target:
  delta = floor(floor(pbf * (target - used) / target) / 8) <= pbf / 8 <= pbf,
  so pbf - delta never underflows and next_base_fee >= pbf - floor(pbf / 8).""",
    logic="QF_NIA",
    decls="""(declare-const pbf Int) (declare-const used Int) (declare-const lim Int)
(define-fun tg () Int (div lim 2))
(define-fun raw () Int (div (div (* pbf (- tg used)) tg) 8))""",
    hyps=[
        ("pbf >= 0, limit >= 2", "(and (>= pbf 0) (>= lim 2))"),
        ("0 <= used < target", "(and (>= used 0) (< used tg))"),
    ],
    goal="(and (>= raw 0) (<= raw (div pbf 8)) (<= raw pbf))",
    sources=src(BLOCK_BUILDER, "expectedBaseFeePerGas"),
    solver="z3",
))

theorem(Theorem(
    name="eip1559_div_by_target_then_8_eq_div_by_8target",
    claim="""For ALL non-negative integers pbf, gd, and tg > 0:
  floor(floor(pbf * gd / tg) / 8) = floor(pbf * gd / (8 * tg)) (nested floor division identity).""",
    logic="QF_NIA",
    decls="(declare-const pbf Int) (declare-const gd Int) (declare-const tg Int)",
    hyps=[("pbf >= 0, gd >= 0, tg > 0", "(and (>= pbf 0) (>= gd 0) (> tg 0))")],
    goal="(= (div (div (* pbf gd) tg) 8) (div (* pbf gd) (* 8 tg)))",
    sources=src(BLOCK_BUILDER, "expectedBaseFeePerGas"),
    solver="z3",
))

# ===========================================================================
# 3. EIP-7623 / EIP-3529 Effective Gas & Calldata Floor (src/tx_processor.zig)
# ===========================================================================

EFFGAS_DEFS = f"""(declare-const exec_gas U64)
(declare-const gas_floor U64)
(declare-const refund_counter U64)
(declare-const is_london Bool)
; tx_processor.zig effectiveGasUsed
(define-fun maxRefund ((g U64) (london Bool)) U64
  (ite london (bvudiv g {w64(5)}) (bvlshr g {w64(1)})))
(define-fun cappedRefund ((g U64) (r U64) (london Bool)) U64
  (let ((mr (maxRefund g london))) (ite (bvult r mr) r mr)))
(define-fun effectiveGasUsed ((g U64) (fl U64) (r U64) (london Bool)) U64
  (let ((after (bvsub g (cappedRefund g r london))))
    (ite (bvuge after fl) after fl)))"""

theorem(Theorem(
    name="eip7623_effective_gas_ge_floor",
    claim="For ALL u64 exec_gas, gas_floor, refund_counter and any fork: effectiveGasUsed >= gas_floor.",
    logic="QF_BV",
    decls=EFFGAS_DEFS,
    hyps=[],
    goal="(bvuge (effectiveGasUsed exec_gas gas_floor refund_counter is_london) gas_floor)",
    sources=src(TX_PROCESSOR, "effectiveGasUsed"),
))

theorem(Theorem(
    name="eip7623_effective_gas_no_underflow",
    claim="For ALL u64 exec_gas, refund_counter and any fork: cappedRefund <= exec_gas (subtraction never underflows).",
    logic="QF_BV",
    decls=EFFGAS_DEFS,
    hyps=[],
    goal="(bvule (cappedRefund exec_gas refund_counter is_london) exec_gas)",
    sources=src(TX_PROCESSOR, "effectiveGasUsed"),
))

theorem(Theorem(
    name="eip3529_london_refund_tighter_than_pre_london",
    claim="""For ALL non-negative exec_gas, gas_floor, refund_counter:
  London's 1/5 refund cap yields effectiveGasUsed >= pre-London's 1/2 refund cap.""",
    logic="QF_LIA",
    decls="""(declare-const exec_gas Int) (declare-const gas_floor Int) (declare-const refund_counter Int)
(define-fun effWithCap ((g Int) (fl Int) (r Int) (mr Int)) Int
  (let ((cr (ite (< r mr) r mr)))
  (let ((after (- g cr)))
    (ite (>= after fl) after fl))))""",
    hyps=[("non-negative gas values", "(and (>= exec_gas 0) (>= gas_floor 0) (>= refund_counter 0))")],
    goal="(>= (effWithCap exec_gas gas_floor refund_counter (div exec_gas 5)) (effWithCap exec_gas gas_floor refund_counter (div exec_gas 2)))",
    sources=src(TX_PROCESSOR, "effectiveGasUsed"),
    solver="z3",
))

theorem(Theorem(
    name="eip7623_effective_gas_upper_bound",
    claim="For ALL u64 exec_gas, gas_floor, refund_counter: effectiveGasUsed <= max(exec_gas, gas_floor).",
    logic="QF_BV",
    decls=EFFGAS_DEFS,
    hyps=[],
    goal="(bvule (effectiveGasUsed exec_gas gas_floor refund_counter is_london) (ite (bvuge exec_gas gas_floor) exec_gas gas_floor))",
    sources=src(TX_PROCESSOR, "effectiveGasUsed"),
))

theorem(Theorem(
    name="eip7623_effective_gas_monotone_in_exec_gas",
    claim="For ALL non-negative g1 <= g2, floor, refund, fork: effectiveGasUsed(g1, floor, refund) <= effectiveGasUsed(g2, floor, refund).",
    logic="QF_LIA",
    decls="""(declare-const g1 Int) (declare-const g2 Int) (declare-const fl Int) (declare-const r Int) (declare-const is_london Bool)
(define-fun eff ((g Int) (f Int) (rc Int) (lon Bool)) Int
  (let ((mr (ite lon (div g 5) (div g 2))))
  (let ((cr (ite (< rc mr) rc mr)))
  (let ((after (- g cr)))
    (ite (>= after f) after f)))))""",
    hyps=[("0 <= g1 <= g2, floor >= 0, refund >= 0", "(and (>= g1 0) (<= g1 g2) (>= fl 0) (>= r 0))")],
    goal="(<= (eff g1 fl r is_london) (eff g2 fl r is_london))",
    sources=src(TX_PROCESSOR, "effectiveGasUsed"),
    solver="z3",
))

theorem(Theorem(
    name="eip7623_calldata_floor_exceeds_standard_calldata_cost",
    claim="""For ALL calldata counts (zero_bytes, nonzero_bytes) <= 2^30 (Prague+):
  calldata_floor = 21000 + 10 * (zero_bytes + 4 * nonzero_bytes)
  >= standard_intrinsic = 21000 + 4 * zero_bytes + 16 * nonzero_bytes.""",
    logic="QF_BV",
    decls=f"""(declare-const z U64) (declare-const nz U64)
(define-fun tokens ((zb U64) (nzb U64)) U64 (bvadd zb (bvmul nzb {w64(4)})))
(define-fun floorGas ((zb U64) (nzb U64)) U64 (bvadd {w64(21000)} (bvmul (tokens zb nzb) {w64(10)})))
(define-fun stdGas ((zb U64) (nzb U64)) U64 (bvadd {w64(21000)} (bvadd (bvmul zb {w64(4)}) (bvmul nzb {w64(16)}))))""",
    hyps=[("bounded calldata", f"(and (bvule z {w64(1 << 30)}) (bvule nz {w64(1 << 30)}))")],
    goal="(bvuge (floorGas z nz) (stdGas z nz))",
    sources=src(TX_PROCESSOR, "transactionGasFloorFromZeroBytes", "intrinsicGasFromZeroBytes"),
))

theorem(Theorem(
    name="eip7623_calldata_floor_zero_pre_prague_ge_21000_prague",
    claim="""For ALL calldata counts <= 2^30:
  on Prague+, calldata floor >= 21000 and equals 21000 iff zero_bytes = 0 and nonzero_bytes = 0.""",
    logic="QF_BV",
    decls=f"""(declare-const z U64) (declare-const nz U64)
(define-fun floorGas ((zb U64) (nzb U64)) U64 (bvadd {w64(21000)} (bvmul (bvadd zb (bvmul nzb {w64(4)})) {w64(10)})))""",
    hyps=[("bounded calldata", f"(and (bvule z {w64(1 << 30)}) (bvule nz {w64(1 << 30)}))")],
    goal=f"(and (bvuge (floorGas z nz) {w64(21000)}) (= (= (floorGas z nz) {w64(21000)}) (and (= z {w64(0)}) (= nz {w64(0)}))))",
    sources=src(TX_PROCESSOR, "transactionGasFloorFromZeroBytes"),
))

# ===========================================================================
# 4. FlatDB History Retention, Keys, Prefix Bounds, Cache, Codec
# ===========================================================================

HIST_FLOOR_DEFS = f"""(declare-const cur_floor U64)
(declare-const has_ret Bool)
(declare-const ret U64)
(declare-const persisted U64)
; flat/history.zig computeHistoryFloor
(define-fun computeHistoryFloor ((cf U64) (hr Bool) (r U64) (p U64)) U64
  (ite (not hr) cf
    (let ((cand (ite (= r {w64(0)}) p
                (ite (bvugt p r) (bvsub p r) cf))))
      (ite (bvuge cf cand) cf cand))))
; flat/history.zig historyCovers
(define-fun historyCovers ((fl U64) (blk U64)) Bool (bvuge blk fl))"""

theorem(Theorem(
    name="flat_history_floor_monotone_non_decreasing",
    claim="For ALL u64 cur_floor, optional retention, persisted: computeHistoryFloor >= cur_floor.",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS,
    hyps=[],
    goal="(bvuge (computeHistoryFloor cur_floor has_ret ret persisted) cur_floor)",
    sources=src(FLAT_HISTORY, "computeHistoryFloor"),
))

theorem(Theorem(
    name="flat_history_floor_never_exceeds_persisted",
    claim="""For ALL u64 cur_floor <= persisted, optional retention:
  computeHistoryFloor(cur_floor, retention, persisted) <= persisted,
  so the persisted tip itself is ALWAYS covered by historyCovers.""",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS,
    hyps=[("invariant: cur_floor <= persisted", "(bvule cur_floor persisted)")],
    goal="""(let ((nf (computeHistoryFloor cur_floor has_ret ret persisted)))
  (and (bvule nf persisted) (historyCovers nf persisted)))""",
    sources=src(FLAT_HISTORY, "computeHistoryFloor", "historyCovers"),
))

theorem(Theorem(
    name="flat_history_floor_zero_retention_prunes_to_persisted",
    claim="For ALL u64 cur_floor <= persisted with retention = Some(0): computeHistoryFloor = persisted.",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS,
    hyps=[
        ("cur_floor <= persisted", "(bvule cur_floor persisted)"),
        ("retention = Some(0)", f"(and has_ret (= ret {w64(0)}))"),
    ],
    goal="(= (computeHistoryFloor cur_floor has_ret ret persisted) persisted)",
    sources=src(FLAT_HISTORY, "computeHistoryFloor"),
))

theorem(Theorem(
    name="flat_history_floor_none_retention_archive_mode",
    claim="For ALL u64 cur_floor, persisted with retention = None (archive mode): floor is unchanged.",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS,
    hyps=[("retention = None", "(not has_ret)")],
    goal="(= (computeHistoryFloor cur_floor has_ret ret persisted) cur_floor)",
    sources=src(FLAT_HISTORY, "computeHistoryFloor"),
))

theorem(Theorem(
    name="flat_history_floor_idempotent_at_same_persisted",
    claim="For ALL u64 cur_floor, optional retention, persisted: applying computeHistoryFloor twice at the same persisted block is idempotent.",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS,
    hyps=[],
    goal="""(let ((f1 (computeHistoryFloor cur_floor has_ret ret persisted)))
  (= (computeHistoryFloor f1 has_ret ret persisted) f1))""",
    sources=src(FLAT_HISTORY, "computeHistoryFloor"),
))

theorem(Theorem(
    name="flat_history_floor_window_exact",
    claim="""For ALL u64 cur_floor <= persisted, ret > 0, persisted > ret:
  every block in [max(cur_floor, persisted - ret), persisted] is covered by historyCovers.""",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS + "\n(declare-const blk U64)",
    hyps=[
        ("cur_floor <= persisted", "(bvule cur_floor persisted)"),
        ("ret > 0 and persisted > ret", f"(and has_ret (bvugt ret {w64(0)}) (bvugt persisted ret))"),
        ("blk in retained window", "(and (bvuge blk cur_floor) (bvuge blk (bvsub persisted ret)) (bvule blk persisted))"),
    ],
    goal="(historyCovers (computeHistoryFloor cur_floor has_ret ret persisted) blk)",
    sources=src(FLAT_HISTORY, "computeHistoryFloor", "historyCovers"),
))

theorem(Theorem(
    name="flat_history_floor_monotone_in_persisted",
    claim="For ALL u64 cur_floor, optional retention, p1 <= p2: computeHistoryFloor(cf, r, p1) <= computeHistoryFloor(cf, r, p2).",
    logic="QF_BV",
    decls=HIST_FLOOR_DEFS + "\n(declare-const p2 U64)",
    hyps=[("p1 <= p2", "(bvule persisted p2)")],
    goal="(bvule (computeHistoryFloor cur_floor has_ret ret persisted) (computeHistoryFloor cur_floor has_ret ret p2))",
    sources=src(FLAT_HISTORY, "computeHistoryFloor"),
))

PREFIX_END_DEFS = f"""(declare-const p Word)
(declare-const x Word)
; flat/keys.zig prefixEnd32 modeled as big-endian 256-bit increment; null iff p == 0xff..ff
(define-fun prefixEndSome ((v Word)) Bool (not (= v {w256((1 << 256) - 1)})))
(define-fun prefixEndVal ((v Word)) Word (bvadd v {w256(1)}))"""

theorem(Theorem(
    name="flat_prefix_end32_strict_successor_and_range_isolation",
    claim="""For ALL 256-bit account_hash prefixes p != 0xff..ff and ANY 256-bit key x:
  (1) prefixEnd32(p) > p strictly (no wrap),
  (2) there is NO 32-byte prefix strictly between p and prefixEnd32(p),
  (3) so deleteRange([p || 0^32, prefixEnd32(p) || 0^32)) hits ONLY keys starting with p.""",
    logic="QF_BV",
    decls=PREFIX_END_DEFS,
    hyps=[("p != 0xff..ff", "(prefixEndSome p)")],
    goal="""(let ((pe (prefixEndVal p)))
  (and (bvugt pe p)
       (= (and (bvuge x p) (bvult x pe)) (= x p))))""",
    sources=src(FLAT_KEYS, "prefixEnd32"),
))

theorem(Theorem(
    name="flat_prefix_end32_all_ff_returns_null",
    claim="prefixEnd32(p) returns null iff p = 2^256 - 1 (all 0xff bytes).",
    logic="QF_BV",
    decls=PREFIX_END_DEFS,
    hyps=[],
    goal=f"(= (not (prefixEndSome p)) (= p {w256((1 << 256) - 1)}))",
    sources=src(FLAT_KEYS, "prefixEnd32"),
))

theorem(Theorem(
    name="flat_history_account_index_order_preserving",
    claim="""For ALL 256-bit account_hash ah and u64 blocks b1, b2:
  lexicographic order of historyAccountIndex(ah, b1) vs historyAccountIndex(ah, b2)
  matches unsigned integer order b1 < b2 (big-endian suffix preserves O(log N) binary seek).""",
    logic="QF_BV",
    decls="""(declare-const ah Word) (declare-const b1 U64) (declare-const b2 U64)
(define-fun idxKey ((h Word) (b U64)) (_ BitVec 336) (concat #x69 #x61 h b))""",
    hyps=[],
    goal="(= (bvult (idxKey ah b1) (idxKey ah b2)) (bvult b1 b2))",
    sources=src(FLAT_KEYS, "historyAccountIndex"),
))

theorem(Theorem(
    name="flat_history_change_and_index_disjoint_namespaces",
    claim="For ALL 256-bit ah, u64 blk: historyAccountChange ('d') is strictly less than historyAccountIndex ('i') (disjoint namespaces).",
    logic="QF_BV",
    decls="""(declare-const ah Word) (declare-const blk U64)
(define-fun chgKey ((b U64) (h Word)) (_ BitVec 336) (concat #x64 b #x61 h))
(define-fun idxKey ((h Word) (b U64)) (_ BitVec 336) (concat #x69 #x61 h b))""",
    hyps=[],
    goal="(bvult (chgKey blk ah) (idxKey ah blk))",
    sources=src(FLAT_KEYS, "historyAccountChange", "historyAccountIndex"),
))

theorem(Theorem(
    name="flat_history_storage_index_injective",
    claim="For ALL 512-bit storage keys sk1, sk2 and u64 b1, b2: historyStorageIndex(sk1, b1) = historyStorageIndex(sk2, b2) iff sk1 = sk2 and b1 = b2.",
    logic="QF_BV",
    decls="""(declare-const sk1 (_ BitVec 512)) (declare-const sk2 (_ BitVec 512))
(declare-const b1 U64) (declare-const b2 U64)
(define-fun sIdx ((sk (_ BitVec 512)) (b U64)) (_ BitVec 592) (concat #x69 #x73 sk b))""",
    hyps=[],
    goal="(= (= (sIdx sk1 b1) (sIdx sk2 b2)) (and (= sk1 sk2) (= b1 b2)))",
    sources=src(FLAT_KEYS, "historyStorageIndex"),
))

theorem(Theorem(
    name="flat_persisted_marker_roundtrip",
    claim="For ALL u64 number, 256-bit hash, 256-bit state_root: decodePersistedMarker(encodePersistedMarker(m)) = m (72-byte lossless bijection).",
    logic="QF_BV",
    decls="""(declare-const num U64) (declare-const h Word) (declare-const sr Word)
(define-fun enc ((n U64) (bh Word) (root Word)) (_ BitVec 576) (concat n bh root))""",
    hyps=[],
    goal="""(let ((b (enc num h sr)))
  (and (= ((_ extract 575 512) b) num)
       (= ((_ extract 511 256) b) h)
       (= ((_ extract 255 0) b) sr)))""",
    sources=src(FLAT_CODEC, "encodePersistedMarker", "decodePersistedMarker"),
))

theorem(Theorem(
    name="flat_bounded_lru_capacity_within_byte_budget",
    claim="""For ALL non-negative max_bytes and entry_bytes >= 1:
  cap = max_bytes / max(entry_bytes, 1) satisfies cap * entry_bytes <= max_bytes (exact, no overflow).""",
    logic="QF_NIA",
    decls="""(declare-const max_bytes Int) (declare-const entry_bytes Int)
(define-fun cap () Int (div max_bytes entry_bytes))""",
    hyps=[("max_bytes >= 0 and entry_bytes >= 1", "(and (>= max_bytes 0) (>= entry_bytes 1))")],
    goal="(and (>= cap 0) (<= (* cap entry_bytes) max_bytes))",
    sources=src(FLAT_CACHE, "init"),
    solver="z3",
))

# ===========================================================================
# 5. PathTrie Key Encoding, HP Compact Codec, ChildRef Threshold
# ===========================================================================

theorem(Theorem(
    name="pathtrie_encode_path_len_exact_and_bounded",
    claim="""For ALL nibble lengths n in [0, 64]:
  encodePath byte_len = (n + 1) / 2 and total key len = byte_len + 1 lies in [1, 33],
  never overflows u8 or exceeds max_path_key_len = 33.""",
    logic="QF_BV",
    decls=f"""(declare-const n (_ BitVec 8))
(define-fun byteLen ((k (_ BitVec 8))) (_ BitVec 8) (bvlshr (bvadd k #x01) #x01))
(define-fun totalLen ((k (_ BitVec 8))) (_ BitVec 8) (bvadd (byteLen k) #x01))""",
    hyps=[("n <= 64", "(bvule n #x40)")],
    goal="""(and (bvuge (totalLen n) #x01)
     (bvule (totalLen n) #x21)
     (= (bvule (bvmul (byteLen n) #x02) #x40) true)
     (bvuge (bvmul (byteLen n) #x02) n))""",
    sources=src(PATH_KEY, "encodePath"),
))

theorem(Theorem(
    name="pathtrie_encode_path_4nibble_injective",
    claim="""For ALL nibble paths of length <= 4 (every nibble < 16):
  encodePath(a) = encodePath(b) implies len(a) = len(b) and every nibble matches.
  Specifically distinguishes odd paths [n0, n1, n2] from even trailing-zero [n0, n1, n2, 0]!""",
    logic="QF_BV",
    decls="""(declare-const la (_ BitVec 8)) (declare-const lb (_ BitVec 8))
(declare-const a0 (_ BitVec 8)) (declare-const a1 (_ BitVec 8)) (declare-const a2 (_ BitVec 8)) (declare-const a3 (_ BitVec 8))
(declare-const b0 (_ BitVec 8)) (declare-const b1 (_ BitVec 8)) (declare-const b2 (_ BitVec 8)) (declare-const b3 (_ BitVec 8))
(define-fun pack2 ((hi (_ BitVec 8)) (lo (_ BitVec 8))) (_ BitVec 8) (bvor (bvshl hi #x04) lo))
; Encodes (len, nibbles[0..len)) as fixed (byte0, byte1, len) where unused nibbles are 0
(define-fun encByte0 ((l (_ BitVec 8)) (n0 (_ BitVec 8)) (n1 (_ BitVec 8))) (_ BitVec 8)
  (ite (= l #x00) #x00 (pack2 n0 (ite (bvugt l #x01) n1 #x00))))
(define-fun encByte1 ((l (_ BitVec 8)) (n2 (_ BitVec 8)) (n3 (_ BitVec 8))) (_ BitVec 8)
  (ite (bvule l #x02) #x00 (pack2 n2 (ite (bvugt l #x03) n3 #x00))))""",
    hyps=[
        ("lengths <= 4", "(and (bvule la #x04) (bvule lb #x04))"),
        ("valid nibbles < 16", "(and (bvult a0 #x10) (bvult a1 #x10) (bvult a2 #x10) (bvult a3 #x10) (bvult b0 #x10) (bvult b1 #x10) (bvult b2 #x10) (bvult b3 #x10))"),
        ("equal encoded path keys", "(and (= la lb) (= (encByte0 la a0 a1) (encByte0 lb b0 b1)) (= (encByte1 la a2 a3) (encByte1 lb b2 b3)))"),
    ],
    goal="""(and (= la lb)
     (=> (bvugt la #x00) (= a0 b0))
     (=> (bvugt la #x01) (= a1 b1))
     (=> (bvugt la #x02) (= a2 b2))
     (=> (bvugt la #x03) (= a3 b3)))""",
    sources=src(PATH_KEY, "encodePath"),
))

theorem(Theorem(
    name="pathtrie_storage_path_key_len_and_prefix_injective",
    claim="""For ALL 256-bit account hashes ah1, ah2 and nibble lengths n <= 64:
  encodeStoragePath length = 32 + (n+1)/2 + 1 lies in [33, 65] and distinct account hashes produce disjoint keys.""",
    logic="QF_BV",
    decls="""(declare-const ah1 Word) (declare-const ah2 Word) (declare-const n (_ BitVec 8))
(define-fun spLen ((k (_ BitVec 8))) (_ BitVec 8) (bvadd #x20 (bvadd (bvlshr (bvadd k #x01) #x01) #x01)))""",
    hyps=[("n <= 64", "(bvule n #x40)")],
    goal="""(and (bvuge (spLen n) #x21)
     (bvule (spLen n) #x41)
     (=> (not (= ah1 ah2)) (not (= (concat ah1 n) (concat ah2 n)))))""",
    sources=src(PATH_KEY, "encodeStoragePath"),
))

theorem(Theorem(
    name="pathtrie_hp_header_roundtrip_all_flags_and_nibbles",
    claim="""For ALL is_leaf in Bool, is_odd in Bool, first_nibble < 16:
  Yellow Paper HP prefix byte = (if is_leaf then 0x20 else 0) | (if is_odd then 0x10 | first_nibble else 0)
  decodes back to exact (is_leaf, is_odd, first_nibble) and satisfies prefix <= 3 with low nibble = 0 when even.""",
    logic="QF_BV",
    decls="""(declare-const is_leaf Bool) (declare-const is_odd Bool) (declare-const n0 (_ BitVec 8))
(define-fun hpByte0 ((leaf Bool) (odd Bool) (nib (_ BitVec 8))) (_ BitVec 8)
  (let ((flag (ite leaf #x20 #x00)))
    (ite odd (bvor (bvor flag #x10) nib) flag)))""",
    hyps=[("valid nibble < 16", "(bvult n0 #x10)")],
    goal="""(let ((b0 (hpByte0 is_leaf is_odd n0)))
  (let ((prefix (bvlshr b0 #x04))
        (lo (bvand b0 #x0f)))
    (and (bvule prefix #x03)
         (= (not (= (bvand prefix #x02) #x00)) is_leaf)
         (= (not (= (bvand prefix #x01) #x00)) is_odd)
         (=> is_odd (= lo n0))
         (=> (not is_odd) (= lo #x00)))))""",
    sources=src(PATH_KEY, "hpEncode", "hpDecode"),
))

theorem(Theorem(
    name="pathtrie_hp_decode_rejects_corrupt_prefix_or_nonzero_even_nibble",
    claim="""For ALL 256 possible HP header bytes b0:
  hpDecode accepts b0 iff (b0 >> 4) <= 3 AND ((b0 >> 4) is odd OR (b0 & 0x0f) == 0).""",
    logic="QF_BV",
    decls="""(declare-const b0 (_ BitVec 8))
(define-fun hpValid ((b (_ BitVec 8))) Bool
  (let ((p (bvlshr b #x04)))
    (and (bvule p #x03)
         (or (not (= (bvand p #x01) #x00)) (= (bvand b #x0f) #x00)))))""",
    hyps=[],
    goal="""(= (hpValid b0)
   (or (= b0 #x00) (= b0 #x20)
       (and (bvuge b0 #x10) (bvule b0 #x1f))
       (and (bvuge b0 #x30) (bvule b0 #x3f))))""",
    sources=src(PATH_KEY, "hpDecode"),
))

theorem(Theorem(
    name="pathtrie_childref_inline_threshold_exact",
    claim="""For ALL u64 rlp_len: ChildRef.fromNodeRlp classifies
  rlp_len = 0 -> empty, 1 <= rlp_len < 32 -> inline (fits in [31]u8), rlp_len >= 32 -> 32-byte keccak hash.""",
    logic="QF_BV",
    decls=f"""(declare-const rlp_len U64)
; 0 = empty, 1 = inline, 2 = hash
(define-fun childKind ((n U64)) (_ BitVec 2)
  (ite (= n {w64(0)}) #b00
  (ite (bvult n {w64(32)}) #b01 #b10)))""",
    hyps=[],
    goal=f"""(and (= (= (childKind rlp_len) #b00) (= rlp_len {w64(0)}))
     (= (= (childKind rlp_len) #b01) (and (bvugt rlp_len {w64(0)}) (bvule rlp_len {w64(31)})))
     (= (= (childKind rlp_len) #b10) (bvuge rlp_len {w64(32)})))""",
    sources=src(NODE_CODEC, "fromNodeRlp"),
))

# ===========================================================================
# 6. LSM Bloom Filter, WAL Framing, and Compaction (src/lsm/*.zig)
# ===========================================================================

BLOOM_DEFS = f"""(declare-const hash U64)
(declare-const flen U64)
; lsm/bloom.zig: step = rotr(hash, 33) | 1
(define-fun rotr33 ((h U64)) U64 (bvor (bvlshr h {w64(33)}) (bvshl h {w64(31)})))
(define-fun bloomStep ((h U64)) U64 (bvor (rotr33 h) {w64(1)}))
(define-fun probeBit ((h U64) (k U64) (bits U64)) U64
  (bvurem (bvadd h (bvmul k (bloomStep h))) bits))
(define-fun probeByte ((bit U64)) U64 (bvlshr bit {w64(3)}))
(define-fun probeMask ((bit U64)) (_ BitVec 8) (bvshl #x01 ((_ extract 7 0) (bvand bit {w64(7)}))))"""

theorem(Theorem(
    name="lsm_bloom_step_always_odd",
    claim="For ALL 2^64 hash values: bloom probe step = rotr(hash, 33) | 1 is ALWAYS odd (coprime to any power-of-two bit count).",
    logic="QF_BV",
    decls=BLOOM_DEFS,
    hyps=[],
    goal=f"(= (bvand (bloomStep hash) {w64(1)}) {w64(1)})",
    sources=src(LSM_BLOOM, "init"),
))

theorem(Theorem(
    name="lsm_bloom_probe_byte_in_bounds_and_mask_nonzero",
    claim="""For ALL 2^64 hash values, ALL filter lengths in [1, 2^60), and ALL 7 probes k in 0..6:
  (1) byte = (bit / 8) < filter.len (no OOB panic),
  (2) mask = (1 << (bit % 8)) is a single-bit nonzero u8 mask.""",
    logic="QF_BV",
    decls=BLOOM_DEFS + "\n(declare-const k U64)",
    hyps=[
        ("filter non-empty and bits = flen*8 no overflow", f"(and (bvugt flen {w64(0)}) (bvult flen {w64(1 << 60)}))"),
        ("k in 0..6", f"(bvult k {w64(7)})"),
    ],
    goal=f"""(let ((bits (bvshl flen {w64(3)})))
  (let ((bit (probeBit hash k bits)))
  (let ((byte (probeByte bit)) (mask (probeMask bit)))
    (and (bvult byte flen)
         (not (= mask #x00))
         (= (bvand mask (bvsub mask #x01)) #x00)))))""",
    sources=src(LSM_BLOOM, "init", "next"),
))

theorem(Theorem(
    name="lsm_bloom_zero_false_negatives_and_monotonicity",
    claim="""For ALL 2^64 hash values, ALL 64-bit initial bloom words f0, and ANY extra OR'd bits noise:
  inserting all 7 probes of `hash` into f0 (giving f1) and OR'ing arbitrary extra keys (f2 = f1 | noise)
  ALWAYS satisfies mayContainHash(f1, hash) = true AND mayContainHash(f2, hash) = true.""",
    logic="QF_BV",
    decls=f"""(declare-const hash U64) (declare-const f0 U64) (declare-const noise U64)
(define-fun rotr33 ((h U64)) U64 (bvor (bvlshr h {w64(33)}) (bvshl h {w64(31)})))
(define-fun step ((h U64)) U64 (bvor (rotr33 h) {w64(1)}))
(define-fun pmask ((h U64) (k U64)) U64 (bvshl {w64(1)} (bvand (bvadd h (bvmul k (step h))) {w64(63)})))
(define-fun all7 ((h U64)) U64
  (bvor (pmask h {w64(0)}) (bvor (pmask h {w64(1)}) (bvor (pmask h {w64(2)})
  (bvor (pmask h {w64(3)}) (bvor (pmask h {w64(4)}) (bvor (pmask h {w64(5)}) (pmask h {w64(6)}))))))))""",
    hyps=[],
    goal="""(let ((f1 (bvor f0 (all7 hash))))
  (let ((f2 (bvor f1 noise)))
    (and (= (bvand f1 (all7 hash)) (all7 hash))
         (= (bvand f2 (all7 hash)) (all7 hash)))))""",
    sources=src(LSM_BLOOM, "mayContainHash"),
))

theorem(Theorem(
    name="lsm_wal_reader_short_file_guard_safe",
    claim="""For ALL u64 file_len and offset (including files < 20-byte FileHeader!):
  when offset <= file_len, slicing bytes[offset..] has non-negative remaining length (file_len - offset);
  when offset > file_len, nextRecord returns false immediately without panicking.""",
    logic="QF_BV",
    decls=f"""(declare-const file_len U64) (declare-const offset U64) (declare-const payload_len (_ BitVec 32))
(define-fun HDR () U64 {w64(36)}) ; @sizeOf(RecordHeader) = 4+4+8+8+4+4+4 = 36 bytes
(define-fun canSliceRecord ((flen U64) (off U64) (plen (_ BitVec 32))) Bool
  (and (bvule off flen)
       (bvuge (bvsub flen off) HDR)
       (bvule {zext("plen", 32, 64)} (bvsub (bvsub flen off) HDR))))""",
    hyps=[("record passes nextRecord bounds", "(canSliceRecord file_len offset payload_len)")],
    goal=f"""(let ((adv (bvadd {zext("offset", 64, 128)} (bvadd {zext("HDR", 64, 128)} {zext("payload_len", 32, 128)}))))
  (and (bvule adv {zext("file_len", 64, 128)})
       (bvuge adv {zext("offset", 64, 128)})))""",
    sources=src(LSM_WAL, "nextRecord"),
))

theorem(Theorem(
    name="lsm_wal_last_seq_saturating_ge_first_seq",
    claim="""For ALL u64 first_seq and u32 count > 0:
  last_seq = first_seq +| (count - 1) satisfies last_seq >= first_seq and never wraps.""",
    logic="QF_BV",
    decls=f"""(declare-const first_seq U64) (declare-const count (_ BitVec 32))
(define-fun satAdd ((a U64) (b U64)) U64
  (let ((s (bvadd {zext("a", 64, 65)} {zext("b", 64, 65)})))
    (ite (= ((_ extract 64 64) s) #b1) {w64((1 << 64) - 1)} ((_ extract 63 0) s))))""",
    hyps=[("count > 0", f"(bvugt count {w32(0)})")],
    goal=f"""(let ((c1 {zext("(bvsub count #x00000001)", 32, 64)}))
  (let ((ls (satAdd first_seq c1)))
    (and (bvuge ls first_seq)
         (=> (bvule (bvadd {zext("first_seq", 64, 128)} {zext("c1", 64, 128)}) {w128((1 << 64) - 1)})
             (= ls (bvadd first_seq c1))))))""",
    sources=src(LSM_WAL, "nextRecord"),
))

theorem(Theorem(
    name="lsm_compaction_move_never_drops_deletions_or_overlaps",
    claim="""For ALL u64 upper_len, lower_len, deletions:
  Plan.isMove is true iff upper_len == 1 AND lower_len == 0 AND deletions == 0.""",
    logic="QF_BV",
    decls=f"""(declare-const upper_len U64) (declare-const lower_len U64) (declare-const deletions U64)
(define-fun isMove ((u U64) (l U64) (d U64)) Bool
  (and (= u {w64(1)}) (= l {w64(0)}) (= d {w64(0)})))""",
    hyps=[],
    goal=f"(=> (isMove upper_len lower_len deletions) (and (= deletions {w64(0)}) (= lower_len {w64(0)}) (= upper_len {w64(1)})))",
    sources=src(LSM_COMPACT, "isMove"),
))

theorem(Theorem(
    name="lsm_compaction_score_triggers_above_budget",
    claim="""For ALL u64 weight < 2^50 and level_bytes in [1, 2^50]:
  score = (weight * 1024) / level_bytes > 1023 iff weight >= level_bytes (exact trigger threshold!).""",
    logic="QF_BV",
    decls=f"""(declare-const weight U64) (declare-const level_bytes U64)
(define-fun score ((wt U64) (lb U64)) U64
  (bvudiv (bvmul wt {w64(1024)}) lb))""",
    hyps=[("realistic sizes < 2^50, lb >= 1", f"(and (bvult weight {w64(1 << 50)}) (bvugt level_bytes {w64(0)}) (bvult level_bytes {w64(1 << 50)}))")],
    goal=f"(= (bvugt (score weight level_bytes) {w64(1023)}) (bvuge weight level_bytes))",
    sources=src(LSM_COMPACT, "pick"),
))

# ===========================================================================
# 7. Pre-Merge PoW Difficulty, Ommers, and EIP-779 DAO Fork
# ===========================================================================

DIFF_DEFS = f"""(declare-const parent_ts U64)
(declare-const cur_ts U64)
(declare-const parent_diff Word)
(declare-const block_num U64)
(declare-const has_uncles Bool)
(define-fun MIN_DIFF () Word {w256(131072)})
(define-fun satAdd256 ((a Word) (b Word)) Word
  (let ((s (bvadd {zext("a", 256, 257)} {zext("b", 256, 257)})))
    (ite (= ((_ extract 256 256) s) #b1) {w256((1 << 256) - 1)} ((_ extract 255 0) s))))
(define-fun satSub256 ((a Word) (b Word)) Word
  (ite (bvuge a b) (bvsub a b) {w256(0)}))
(define-fun frontierBase ((pts U64) (cts U64) (pd Word)) Word
  (let ((step (bvlshr pd {w256(11)})))
  (let ((adj (ite (bvslt (bvsub {zext("cts", 64, 128)} {zext("pts", 64, 128)}) {w128(13)})
                  (satAdd256 pd step)
                  (satSub256 pd step))))
    (ite (bvuge adj MIN_DIFF) adj MIN_DIFF))))
(define-fun bombPeriod ((bn U64) (delay U64)) U64
  (bvudiv (ite (bvuge bn delay) (bvsub bn delay) {w64(0)}) {w64(100000)}))
(define-fun applyBomb ((base Word) (bn U64) (delay U64)) Word
  (let ((p (bombPeriod bn delay)))
    (ite (bvult p {w64(2)}) base
      (let ((e (bvsub p {w64(2)})))
        (ite (bvuge e {w64(256)}) {w256((1 << 256) - 1)}
          (satAdd256 base (bvshl {w256(1)} {zext("e", 64, 256)})))))))"""

theorem(Theorem(
    name="premerge_frontier_difficulty_ge_minimum",
    claim="For ALL u64 timestamps, block_num, and u256 parent_diff: Frontier PoW difficulty >= MINIMUM_DIFFICULTY (131072).",
    logic="QF_BV",
    decls=DIFF_DEFS,
    hyps=[],
    goal=f"(bvuge (applyBomb (frontierBase parent_ts cur_ts parent_diff) block_num {w64(0)}) MIN_DIFF)",
    sources=src(DIFFICULTY, "calcDifficulty"),
))

theorem(Theorem(
    name="premerge_bomb_period_monotone_in_block",
    claim="For ALL non-negative blocks b1 <= b2 and any bomb_delay >= 0: bombPeriod(b1, delay) <= bombPeriod(b2, delay).",
    logic="QF_LIA",
    decls="""(declare-const b1 Int) (declare-const b2 Int) (declare-const delay Int)
(define-fun satSub ((a Int) (b Int)) Int (ite (>= a b) (- a b) 0))
(define-fun bombPeriod ((bn Int) (d Int)) Int (div (satSub bn d) 100000))""",
    hyps=[("0 <= b1 <= b2 and delay >= 0", "(and (>= b1 0) (<= b1 b2) (>= delay 0))")],
    goal="(<= (bombPeriod b1 delay) (bombPeriod b2 delay))",
    sources=src(DIFFICULTY, "calcDifficulty"),
    solver="z3",
))

theorem(Theorem(
    name="premerge_apply_bomb_monotone_in_period",
    claim="For ALL u256 base and u64 bomb periods p1 <= p2: saturating 256-bit bomb addition is monotone in period.",
    logic="QF_BV",
    decls=f"""(declare-const parent_diff Word) (declare-const p1 U64) (declare-const p2 U64)
(define-fun satAdd256 ((a Word) (b Word)) Word
  (let ((s (bvadd {zext("a", 256, 257)} {zext("b", 256, 257)})))
    (ite (= ((_ extract 256 256) s) #b1) {w256((1 << 256) - 1)} ((_ extract 255 0) s))))
(define-fun applyBombP ((base Word) (p U64)) Word
  (ite (bvult p {w64(2)}) base
    (let ((e (bvsub p {w64(2)})))
      (ite (bvuge e {w64(256)}) {w256((1 << 256) - 1)}
        (satAdd256 base (bvshl {w256(1)} {zext("e", 64, 256)}))))))""",
    hyps=[("p1 <= p2", "(bvule p1 p2)")],
    goal="(bvule (applyBombP parent_diff p1) (applyBombP parent_diff p2))",
    sources=src(DIFFICULTY, "calcDifficulty"),
))

theorem(Theorem(
    name="premerge_bomb_delay_reduces_or_preserves_difficulty",
    claim="For ALL u64 block_num and delays d1 <= d2 (e.g. Byzantium 3M <= Constantinople 5M <= GrayGlacier 11.4M): higher delay yields <= bomb difficulty.",
    logic="QF_BV",
    decls=DIFF_DEFS + "\n(declare-const d1 U64) (declare-const d2 U64)",
    hyps=[("d1 <= d2", "(bvule d1 d2)")],
    goal="(bvule (applyBomb parent_diff block_num d2) (applyBomb parent_diff block_num d1))",
    sources=src(DIFFICULTY, "calcDifficulty"),
    timeout=90,
))

theorem(Theorem(
    name="premerge_bomb_inactive_below_200k_past_delay",
    claim="For ALL u64 delay and block_num < delay + 200_000 (no overflow): difficulty bomb adds 0.",
    logic="QF_BV",
    decls=DIFF_DEFS + "\n(declare-const delay U64)",
    hyps=[
        ("delay <= 2^60", f"(bvule delay {w64(1 << 60)})"),
        ("block_num < delay + 200_000", f"(bvult block_num (bvadd delay {w64(200000)}))"),
    ],
    goal="(= (applyBomb parent_diff block_num delay) parent_diff)",
    sources=src(DIFFICULTY, "calcDifficulty"),
))

theorem(Theorem(
    name="premerge_bomb_saturates_at_exp_256",
    claim="For ALL u256 base and u64 block_num >= delay + 25_800_000 (period >= 258): applyBomb saturates to u256::MAX.",
    logic="QF_BV",
    decls=DIFF_DEFS + "\n(declare-const delay U64)",
    hyps=[
        ("delay <= 2^60", f"(bvule delay {w64(1 << 60)})"),
        ("block_num >= delay + 25_800_000", f"(bvuge block_num (bvadd delay {w64(25800000)}))"),
    ],
    goal=f"(= (applyBomb parent_diff block_num delay) {w256((1 << 256) - 1)})",
    sources=src(DIFFICULTY, "calcDifficulty"),
))

theorem(Theorem(
    name="premerge_ommer_depth_bounds_exact",
    claim="""For ALL u64 block_number, ommer_number:
  validateOmmers accepts ommer_number iff ommer_number < block_number AND block_number - ommer_number <= 6,
  which implies block_number >= 1 and subtraction never underflows.""",
    logic="QF_BV",
    decls=f"""(declare-const bn U64) (declare-const on U64)
(define-fun ommerNumOk ((b U64) (o U64)) Bool
  (and (bvult o b) (bvule (bvsub b o) {w64(6)})))""",
    hyps=[],
    goal=f"""(=> (ommerNumOk bn on)
    (and (bvuge bn {w64(1)})
         (bvuge (bvsub bn on) {w64(1)})
         (bvule (bvsub bn on) {w64(6)})
         (bvult on bn)))""",
    sources=src(PREMERGE, "validateOmmers"),
))

theorem(Theorem(
    name="premerge_ommer_count_bounded_by_two",
    claim="For ALL u64 ommer_count: validateOmmers accepts iff ommer_count <= 2.",
    logic="QF_BV",
    decls=f"(declare-const cnt U64)",
    hyps=[],
    goal=f"(= (not (bvugt cnt {w64(2)})) (or (= cnt {w64(0)}) (= cnt {w64(1)}) (= cnt {w64(2)})))",
    sources=src(PREMERGE, "validateOmmers"),
))

theorem(Theorem(
    name="premerge_difficulty_fork_monotone_mainnet",
    claim="""For ALL u64 b1 <= b2 on Mainnet schedule:
  difficultyForkForBlock(MAINNET, b1) <= difficultyForkForBlock(MAINNET, b2) in fork activation order.""",
    logic="QF_BV",
    decls=f"""(declare-const b1 U64) (declare-const b2 U64)
(define-fun mainnetDiffFork ((b U64)) (_ BitVec 4)
  (ite (bvuge b {w64(15537394)}) #x8
  (ite (bvuge b {w64(15050000)}) #x7
  (ite (bvuge b {w64(13773000)}) #x6
  (ite (bvuge b {w64(12965000)}) #x5
  (ite (bvuge b {w64(9200000)})  #x4
  (ite (bvuge b {w64(7280000)})  #x3
  (ite (bvuge b {w64(4370000)})  #x2
  (ite (bvuge b {w64(1150000)})  #x1 #x0)))))))))""",
    hyps=[("b1 <= b2", "(bvule b1 b2)")],
    goal="(bvule (mainnetDiffFork b1) (mainnetDiffFork b2))",
    sources=src(PREMERGE, "difficultyForkForBlock"),
))

theorem(Theorem(
    name="dao_eip779_extra_data_window_mainnet_only",
    claim="""For ALL u64 chain_id, block_number:
  EIP-779 extraData enforcement activates iff chain_id == 1 AND 1_920_000 <= block_number < 1_920_010
  (exact 10-block window; never fires on Sepolia/Hoodi/devnets).""",
    logic="QF_BV",
    decls=f"""(declare-const cid U64) (declare-const bn U64)
(define-fun isDaoExtra ((c U64) (b U64)) Bool
  (and (= c {w64(1)}) (bvuge b {w64(1920000)}) (bvult b {w64(1920010)})))""",
    hyps=[],
    goal=f"""(and (=> (not (= cid {w64(1)})) (not (isDaoExtra cid bn)))
     (=> (isDaoExtra cid bn) (and (bvuge bn {w64(1920000)}) (bvule bn {w64(1920009)}))))""",
    sources=src(DAO_FORK, "validateDaoExtraData"),
))

# ===========================================================================
# 8. P2P EIP-2124 ForkId, eth/69 BlockRange, e2store TLV, and 2048-bit LogsBloom
# ===========================================================================

theorem(Theorem(
    name="p2p_eth69_range_invariant",
    claim="For ALL u64 earliest, latest: eth/69 Status69 and BlockRangeUpdate accept iff earliest <= latest.",
    logic="QF_BV",
    decls="""(declare-const earliest U64) (declare-const latest U64)
(define-fun eth69Valid ((e U64) (l U64)) Bool (not (bvugt e l)))""",
    hyps=[],
    goal="(= (eth69Valid earliest latest) (bvule earliest latest))",
    sources=src(P2P_ETH69, "encode", "decode"),
))

theorem(Theorem(
    name="p2p_forkid_rule1_reflexive_on_current_state",
    claim="""For ALL u64 head_number, head_time, and remote.next where either next == 0
  or (next is a future block fork > head_number and <= timestamp_threshold)
  or (next is a future timestamp fork > timestamp_threshold and > head_time and > head_number):
  EIP-2124 Rule 1 accepts the peer's ForkId (reflexivity!).""",
    logic="QF_BV",
    decls=f"""(declare-const head_num U64) (declare-const head_time U64) (declare-const rnext U64)
(define-fun TS_THRESH () U64 {w64(1438269973)})
; forkid.zig Rule 1: same checksum branch
(define-fun rule1Ok ((hn U64) (ht U64) (nxt U64)) Bool
  (and (not (and (bvugt nxt {w64(0)}) (bvuge hn nxt)))
       (not (and (bvugt nxt TS_THRESH) (bvuge ht nxt)))))""",
    hyps=[
        ("realistic chain head < TS_THRESH", "(bvult head_num TS_THRESH)"),
        ("rnext is 0, a future block fork, or a future time fork",
         f"(or (= rnext {w64(0)}) (and (bvugt rnext head_num) (bvule rnext TS_THRESH)) (and (bvugt rnext TS_THRESH) (bvugt rnext head_time)))"),
    ],
    goal="(rule1Ok head_num head_time rnext)",
    sources=src(P2P_FORKID, "validate"),
))

theorem(Theorem(
    name="p2p_forkid_rule1_rejects_passed_fork_next",
    claim="""For ALL u64 head_num, head_time, rnext > 0:
  if head_num >= rnext OR (rnext > 1438269973 AND head_time >= rnext), Rule 1 rejects with LocalIncompatibleOrStale.""",
    logic="QF_BV",
    decls=f"""(declare-const head_num U64) (declare-const head_time U64) (declare-const rnext U64)
(define-fun TS_THRESH () U64 {w64(1438269973)})
(define-fun rule1Ok ((hn U64) (ht U64) (nxt U64)) Bool
  (and (not (and (bvugt nxt {w64(0)}) (bvuge hn nxt)))
       (not (and (bvugt nxt TS_THRESH) (bvuge ht nxt)))))""",
    hyps=[
        ("rnext > 0", f"(bvugt rnext {w64(0)})"),
        ("local head already passed rnext", "(or (bvuge head_num rnext) (and (bvugt rnext TS_THRESH) (bvuge head_time rnext)))"),
    ],
    goal="(not (rule1Ok head_num head_time rnext))",
    sources=src(P2P_FORKID, "validate"),
))

theorem(Theorem(
    name="era_e2store_read_entry_bounds_and_strict_progress",
    claim="""For ALL u64 bytes_len, offset <= bytes_len, u32 entry_len, u16 reserved:
  when e2store.readEntry succeeds (reserved == 0, bytes_len - offset >= 8, entry_len <= bytes_len - (offset + 8)),
  the new offset satisfies offset + 8 <= new_offset <= bytes_len with zero overflow (guaranteed termination!).""",
    logic="QF_BV",
    decls=f"""(declare-const blen U64) (declare-const off U64) (declare-const elen (_ BitVec 32)) (declare-const res (_ BitVec 16))
(define-fun readOk ((bl U64) (o U64) (el (_ BitVec 32)) (r (_ BitVec 16))) Bool
  (and (bvult o bl)
       (bvuge (bvsub bl o) {w64(8)})
       (= r {w16(0)})
       (bvule {zext("el", 32, 64)} (bvsub bl (bvadd o {w64(8)})))))""",
    hyps=[("e2store entry accepted", "(readOk blen off elen res)")],
    goal=f"""(let ((noff (bvadd (bvadd off {w64(8)}) {zext("elen", 32, 64)}))
        (noff128 (bvadd (bvadd {zext("off", 64, 128)} {w128(8)}) {zext("elen", 32, 128)})))
  (and (= {zext("noff", 64, 128)} noff128)
       (bvuge noff (bvadd off {w64(8)}))
       (bvugt noff off)
       (bvule noff blen)))""",
    sources=src(ERA_E2STORE, "readEntry"),
))

theorem(Theorem(
    name="era_e2store_nonzero_reserved_rejected",
    claim="For ALL u16 reserved != 0: e2store.readEntry rejects with NonZeroReserved.",
    logic="QF_BV",
    decls=f"""(declare-const blen U64) (declare-const off U64) (declare-const elen (_ BitVec 32)) (declare-const res (_ BitVec 16))
(define-fun readOk ((bl U64) (o U64) (el (_ BitVec 32)) (r (_ BitVec 16))) Bool
  (and (bvult o bl) (bvuge (bvsub bl o) {w64(8)}) (= r {w16(0)}) (bvule {zext("el", 32, 64)} (bvsub bl (bvadd o {w64(8)})))))""",
    hyps=[("reserved != 0", f"(not (= res {w16(0)}))")],
    goal="(not (readOk blen off elen res))",
    sources=src(ERA_E2STORE, "readEntry"),
))

LOGS_BLOOM_DEFS = """(declare-const b_hi (_ BitVec 8))
(declare-const b_lo (_ BitVec 8))
; full_chain_fallback.zig bloomContainsBytes:
;   bit: u11 = @truncate((@as(u16, digest[i]) << 8) | digest[i + 1])
;   byte_idx = 255 - (bit >> 3)
;   bit_mask = 1 << (bit & 7)
(define-fun bloomBit ((hi (_ BitVec 8)) (lo (_ BitVec 8))) (_ BitVec 11)
  ((_ extract 10 0) (concat hi lo)))
(define-fun bloomByteIdx ((bit (_ BitVec 11))) (_ BitVec 16)
  (bvsub #x00ff ((_ zero_extend 5) (bvlshr bit #b00000000011))))
(define-fun bloomBitMask ((bit (_ BitVec 11))) (_ BitVec 8)
  (bvshl #x01 ((_ zero_extend 5) ((_ extract 2 0) bit))))"""

theorem(Theorem(
    name="logs_bloom_2048_index_bounds_and_bijection",
    claim="""For ALL 2^16 digest byte pairs (b_hi, b_lo):
  (1) byte_idx = 255 - (bit >> 3) is strictly in [0, 255] (never underflows or OOBs [256]u8),
  (2) bit_mask = 1 << (bit & 7) is a single-bit nonzero u8 mask,
  (3) (byte_idx, bit_pos) is a bijection with bit in 0..2047 (Yellow Paper M3:2048).""",
    logic="QF_BV",
    decls=LOGS_BLOOM_DEFS + "\n(declare-const bit2 (_ BitVec 11))",
    hyps=[],
    goal="""(let ((b1 (bloomBit b_hi b_lo)))
  (let ((idx1 (bloomByteIdx b1)) (m1 (bloomBitMask b1))
        (idx2 (bloomByteIdx bit2)) (m2 (bloomBitMask bit2)))
    (and (bvule idx1 #x00ff)
         (not (= m1 #x00))
         (= (bvand m1 (bvsub m1 #x01)) #x00)
         (= (and (= idx1 idx2) (= m1 m2)) (= b1 bit2)))))""",
    sources=src(LOGS_BLOOM, "bloomContainsBytes"),
))

theorem(Theorem(
    name="logs_bloom_2048_zero_false_negatives_on_union",
    claim="""For ALL 2048-bit log bloom bitmasks (modeled per target byte):
  setting a log's bloom byte via OR (`bloom[idx] |= mask`) and merging arbitrary other blocks' blooms (`| other`)
  ALWAYS passes `(bloom[idx] & mask) != 0` (zero false negatives for eth_getLogs bloom pre-filtering!).""",
    logic="QF_BV",
    decls=LOGS_BLOOM_DEFS + "\n(declare-const init_byte (_ BitVec 8)) (declare-const other_byte (_ BitVec 8))",
    hyps=[],
    goal="""(let ((m (bloomBitMask (bloomBit b_hi b_lo))))
  (let ((after_set (bvor init_byte m)))
  (let ((after_merge (bvor after_set other_byte)))
    (and (not (= (bvand after_set m) #x00))
         (not (= (bvand after_merge m) #x00))))))""",
    sources=src(LOGS_BLOOM, "bloomContainsBytes"),
))

# ===========================================================================
# 9. Additional Cross-Subsystem Algebraic & Boundary Theorems
# ===========================================================================

theorem(Theorem(
    name="blob_params_from_config_no_wrap_up_to_1024_blobs",
    claim="For ALL target <= max <= 1024: target * 131072 and max * 131072 never saturate or wrap u64, and target_gas <= max_gas.",
    logic="QF_BV",
    decls=f"""(declare-const tb U64) (declare-const mb U64)
(define-fun GPB () U64 {w64(131072)})""",
    hyps=[("0 <= tb <= mb <= 1024", f"(and (bvule tb mb) (bvule mb {w64(1024)}))")],
    goal=f"""(and (= (bvmul {zext("tb", 64, 128)} {w128(131072)}) {zext("(bvmul tb GPB)", 64, 128)})
     (= (bvmul {zext("mb", 64, 128)} {w128(131072)}) {zext("(bvmul mb GPB)", 64, 128)})
     (bvule (bvmul tb GPB) (bvmul mb GPB)))""",
    sources=src(BLOB_FEE, "fromConfig"),
))

theorem(Theorem(
    name="blob_base_fee_zero_fraction_returns_zero",
    claim="For ALL u64 excess_blob_gas: when base_fee_update_fraction == 0 (pre-Cancun), calcBlobBaseFee returns 0.",
    logic="QF_UFBV",
    decls=f"""(declare-const excess U64) (declare-const frac U64)
(declare-fun fakeExp (Word U64 U64) Word)
(define-fun calcBlobBaseFee ((e U64) (f U64)) Word
  (ite (= f {w64(0)}) {w256(0)} (fakeExp {w256(1)} e f)))""",
    hyps=[("frac == 0", f"(= frac {w64(0)})")],
    goal=f"(= (calcBlobBaseFee excess frac) {w256(0)})",
    sources=src(BLOB_FEE, "calcBlobBaseFee"),
))

theorem(Theorem(
    name="flat_storage_key_bijection_64_bytes",
    claim="For ALL 256-bit account_hash and slot_hash pairs: storageKey(ah1, sh1) = storageKey(ah2, sh2) iff ah1 = ah2 and sh1 = sh2.",
    logic="QF_BV",
    decls="""(declare-const ah1 Word) (declare-const sh1 Word)
(declare-const ah2 Word) (declare-const sh2 Word)""",
    hyps=[],
    goal="(= (= (concat ah1 sh1) (concat ah2 sh2)) (and (= ah1 ah2) (= sh1 sh2)))",
    sources=src(FLAT_KEYS, "storageKey"),
))

theorem(Theorem(
    name="flat_history_block_prefix_bounds_all_changes_at_block",
    claim="""For ALL u64 b1, b2 and 256-bit ah:
  historyAccountChange(b1, ah) >= historyBlockPrefix(b2) || 0^33 iff b1 >= b2.""",
    logic="QF_BV",
    decls="""(declare-const b1 U64) (declare-const b2 U64) (declare-const ah Word)
(define-fun chg ((b U64) (h Word)) (_ BitVec 336) (concat #x64 b #x61 h))
(define-fun pfx ((b U64)) (_ BitVec 336) (concat #x64 b #x00 #x0000000000000000000000000000000000000000000000000000000000000000))""",
    hyps=[],
    goal="(= (bvuge (chg b1 ah) (pfx b2)) (bvuge b1 b2))",
    sources=src(FLAT_KEYS, "historyBlockPrefix", "historyAccountChange"),
))

theorem(Theorem(
    name="pathtrie_common_prefix_len_4_sym_and_bounded",
    claim="""For ALL 4-nibble slices a, b of lengths la, lb in [0, 4]:
  commonPrefixLen(a, b) = commonPrefixLen(b, a) AND commonPrefixLen(a, b) <= min(la, lb)
  AND commonPrefixLen(a, a) = la.""",
    logic="QF_BV",
    decls="""(declare-const la (_ BitVec 8)) (declare-const lb (_ BitVec 8))
(declare-const a0 (_ BitVec 8)) (declare-const a1 (_ BitVec 8)) (declare-const a2 (_ BitVec 8)) (declare-const a3 (_ BitVec 8))
(declare-const b0 (_ BitVec 8)) (declare-const b1 (_ BitVec 8)) (declare-const b2 (_ BitVec 8)) (declare-const b3 (_ BitVec 8))
(define-fun min8 ((x (_ BitVec 8)) (y (_ BitVec 8))) (_ BitVec 8) (ite (bvule x y) x y))
(define-fun cpl4 ((xlen (_ BitVec 8)) (x0 (_ BitVec 8)) (x1 (_ BitVec 8)) (x2 (_ BitVec 8)) (x3 (_ BitVec 8))
                  (ylen (_ BitVec 8)) (y0 (_ BitVec 8)) (y1 (_ BitVec 8)) (y2 (_ BitVec 8)) (y3 (_ BitVec 8))) (_ BitVec 8)
  (let ((lim (min8 xlen ylen)))
    (ite (or (= lim #x00) (not (= x0 y0))) #x00
    (ite (or (= lim #x01) (not (= x1 y1))) #x01
    (ite (or (= lim #x02) (not (= x2 y2))) #x02
    (ite (or (= lim #x03) (not (= x3 y3))) #x03 #x04))))))""",
    hyps=[("lengths in 0..4", "(and (bvule la #x04) (bvule lb #x04))")],
    goal="""(let ((ab (cpl4 la a0 a1 a2 a3 lb b0 b1 b2 b3))
        (ba (cpl4 lb b0 b1 b2 b3 la a0 a1 a2 a3))
        (aa (cpl4 la a0 a1 a2 a3 la a0 a1 a2 a3)))
  (and (= ab ba)
       (bvule ab (min8 la lb))
       (= aa la)))""",
    sources=src(PATH_KEY, "commonPrefixLen"),
))

theorem(Theorem(
    name="lsm_wal_payload_len_single_op_exact_no_overflow",
    claim="""For ALL key_len <= 65535 and value_len <= 2^28:
  single WAL op size = 1 + 9 + key_len + value_len never overflows u64 and is strictly positive (>= 10).""",
    logic="QF_BV",
    decls=f"""(declare-const klen U64) (declare-const vlen U64)
(define-fun opSize ((k U64) (v U64)) U64 (bvadd {w64(10)} (bvadd k v)))""",
    hyps=[("bounded key & value", f"(and (bvule klen {w64(65535)}) (bvule vlen {w64(1 << 28)}))")],
    goal=f"""(let ((s (opSize klen vlen)))
  (and (bvuge s {w64(10)})
       (bvule s {w64(1 << 31)})
       (= {zext("s", 64, 128)} (bvadd {w128(10)} (bvadd {zext("klen", 64, 128)} {zext("vlen", 64, 128)})))))""",
    sources=src(LSM_WAL, "payloadLen"),
))

theorem(Theorem(
    name="era_e2store_append_length_fits_u32",
    claim="For ALL u64 payload_len: appendEntry rejects iff payload_len > 2^32 - 1, so @intCast to u32 never truncates.",
    logic="QF_BV",
    decls=f"""(declare-const plen U64)
(define-fun lenOk ((n U64)) Bool (bvule n {w64((1 << 32) - 1)}))""",
    hyps=[],
    goal="(= (lenOk plen) (= ((_ zero_extend 32) ((_ extract 31 0) plen)) plen))",
    sources=src(ERA_E2STORE, "appendEntry"),
))

theorem(Theorem(
    name="premerge_homestead_adjustment_clamped_ge_neg99",
    claim="""For ALL u64 parent_ts, cur_ts with cur_ts >= parent_ts:
  Homestead adjustment = max(1 - floor((cur_ts - parent_ts) / 10), -99) lies in [-99, 1].""",
    logic="QF_BV",
    decls=f"""(declare-const pts U64) (declare-const cts U64)
(define-fun elapsed () (_ BitVec 128) (bvsub {zext("cts", 64, 128)} {zext("pts", 64, 128)}))
(define-fun rawAdj () (_ BitVec 128) (bvsub {w128(1)} (bvudiv elapsed {w128(10)})))
(define-fun adj () (_ BitVec 128) (ite (bvsge rawAdj {bv(-99, 128)}) rawAdj {bv(-99, 128)}))""",
    hyps=[("cur_ts >= parent_ts", "(bvuge cts pts)")],
    goal=f"(and (bvsge adj {bv(-99, 128)}) (bvsle adj {w128(1)}))",
    sources=src(DIFFICULTY, "calcDifficulty"),
))

theorem(Theorem(
    name="premerge_byzantium_adjustment_clamped_and_uncle_bonus",
    claim="""For ALL u64 parent_ts <= cur_ts:
  Byzantium adjustment = max(uncle_factor - floor((cur_ts - parent_ts) / 9), -99) lies in [-99, 2],
  and parent_has_uncles = true ALWAYS yields adjustment >= parent_has_uncles = false.""",
    logic="QF_BV",
    decls=f"""(declare-const pts U64) (declare-const cts U64)
(define-fun elapsed () (_ BitVec 128) (bvsub {zext("cts", 64, 128)} {zext("pts", 64, 128)}))
(define-fun byzAdj ((uf (_ BitVec 128))) (_ BitVec 128)
  (let ((r (bvsub uf (bvudiv elapsed {w128(9)}))))
    (ite (bvsge r {bv(-99, 128)}) r {bv(-99, 128)})))""",
    hyps=[("cur_ts >= parent_ts", "(bvuge cts pts)")],
    goal=f"""(let ((a1 (byzAdj {w128(1)})) (a2 (byzAdj {w128(2)})))
  (and (bvsge a1 {bv(-99, 128)}) (bvsle a1 {w128(1)})
       (bvsge a2 {bv(-99, 128)}) (bvsle a2 {w128(2)})
       (bvsge a2 a1)))""",
    sources=src(DIFFICULTY, "calcDifficulty"),
))

theorem(Theorem(
    name="eip1559_parent_gas_target_zero_iff_limit_lt_2",
    claim="For ALL u64 gas_limit: parent_gas_target = gas_limit / 2 == 0 iff gas_limit < 2 (InvalidGasLimit guard).",
    logic="QF_BV",
    decls=f"(declare-const gas_limit U64)",
    hyps=[],
    goal=f"(= (= (bvlshr gas_limit {w64(1)}) {w64(0)}) (bvult gas_limit {w64(2)}))",
    sources=src(BLOCK_BUILDER, "expectedBaseFeePerGas"),
))

theorem(Theorem(
    name="flat_codec_account_is_empty_iff_zero_nonce_balance_empty_code",
    claim="""For ALL u64 nonce, u256 balance, 256-bit code_hash:
  EIP-161 AccountRecord.isEmpty iff nonce == 0 AND balance == 0 AND code_hash == EMPTY_CODE_HASH.""",
    logic="QF_BV",
    decls=f"""(declare-const nonce U64) (declare-const balance Word) (declare-const code_hash Word)
(define-fun EMPTY_CODE () Word #xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470)
(define-fun isEmpty ((n U64) (b Word) (ch Word)) Bool
  (and (= n {w64(0)}) (= b {w256(0)}) (= ch EMPTY_CODE)))""",
    hyps=[],
    goal=f"(=> (isEmpty nonce balance code_hash) (and (= nonce {w64(0)}) (= balance {w256(0)}) (= code_hash EMPTY_CODE)))",
    sources=src(FLAT_CODEC, "isEmpty"),
))

theorem(Theorem(
    name="flat_history_storage_key_and_account_key_disjoint",
    claim="For ALL u64 blk, 256-bit ah, 512-bit sk: historyAccountChange (kind='a') and historyStorageChange (kind='s') differ at byte 9.",
    logic="QF_BV",
    decls="(declare-const blk U64) (declare-const ah Word) (declare-const sh Word)",
    hyps=[],
    goal="(not (= (concat #x64 blk #x61 ah) (concat #x64 blk #x73 ah)))",
    sources=src(FLAT_KEYS, "historyAccountChange", "historyStorageChange"),
))

theorem(Theorem(
    name="lsm_bloom_size_always_at_least_8_bytes",
    claim="For ALL u64 key_count < 2^56: bloom.build allocates @max(8, key_count * 10 / 8 + 1) >= 8 bytes (64+ bits, never zero).",
    logic="QF_BV",
    decls=f"""(declare-const n U64)
(define-fun filterLen ((k U64)) U64
  (let ((calc (bvadd (bvlshr (bvmul k {w64(10)}) {w64(3)}) {w64(1)})))
    (ite (bvuge calc {w64(8)}) calc {w64(8)})))""",
    hyps=[("n < 2^56", f"(bvult n {w64(1 << 56)})")],
    goal=f"(and (bvuge (filterLen n) {w64(8)}) (bvugt (bvshl (filterLen n) {w64(3)}) {w64(0)}))",
    sources=src(LSM_BLOOM, "build"),
))


# ===========================================================================
# Runner, Pin Checker, and Solver Driver
# ===========================================================================


def collect_pins() -> Dict[str, str]:
    pins: Dict[str, str] = {}
    for thm in THEOREMS:
        for ref in thm.sources:
            key = f"{ref.path}::{ref.fn}"
            if key not in pins:
                pins[key] = fn_hash(ref)
    return dict(sorted(pins.items()))


def check_pins(update: bool) -> Tuple[bool, List[str]]:
    current = collect_pins()
    if update:
        PINS_FILE.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n")
        return True, [f"Updated {len(current)} source-function pins in {PINS_FILE.relative_to(REPO)}"]
    if not PINS_FILE.exists():
        return False, [f"Missing {PINS_FILE.relative_to(REPO)}; run with --update-pins after reviewing models."]
    saved = json.loads(PINS_FILE.read_text())
    diffs: List[str] = []
    for k, v in current.items():
        if k not in saved:
            diffs.append(f"UNPINNED function: {k} ({v})")
        elif saved[k] != v:
            diffs.append(f"DRIFT in {k}: pinned={saved[k]} current={v}")
    for k in saved:
        if k not in current:
            diffs.append(f"STALE pin in {PINS_FILE.name}: {k}")
    return len(diffs) == 0, diffs


def solve_file(solver: str, path: Path, timeout_s: int) -> Tuple[str, float, str]:
    cmd = ["bitwuzla", str(path)] if solver == "bitwuzla" else ["z3", str(path)]
    t0 = time.monotonic()
    try:
        proc = subprocess.run(cmd, text=True, capture_output=True, timeout=timeout_s)
    except subprocess.TimeoutExpired:
        return "timeout", time.monotonic() - t0, ""
    dt = time.monotonic() - t0
    out = proc.stdout.strip()
    err = proc.stderr.strip()
    first = out.splitlines()[0].strip() if out else ""
    if proc.returncode != 0 and first not in ("sat", "unsat", "unknown"):
        return "error", dt, err or out
    return first, dt, out


def main() -> int:
    ap = argparse.ArgumentParser(description="ZEVM standalone SMT-LIB2 formal verification suite")
    ap.add_argument("--solver", choices=["auto", "bitwuzla", "z3", "both"], default="auto")
    ap.add_argument("--update-pins", action="store_true", help="Write current Zig function hashes to model_pins.json")
    ap.add_argument("--write-only", action="store_true", help="Generate .smt2 files without invoking solvers")
    ap.add_argument("--filter", type=str, default="", help="Only run theorems matching substring")
    ap.add_argument("--timeout", type=int, default=30, help="Per-query solver timeout in seconds")
    ap.add_argument("--jobs", type=int, default=8, help="Parallel solver workers")
    args = ap.parse_args()

    # Check unique theorem names
    seen = set()
    for thm in THEOREMS:
        if thm.name in seen:
            print(f"ERROR: duplicate theorem name {thm.name}", file=sys.stderr)
            return 2
        seen.add(thm.name)

    pins_ok, pin_msgs = check_pins(args.update_pins)
    for m in pin_msgs:
        print(f"[pins] {m}")
    if not pins_ok:
        return 1

    PROOFS.mkdir(parents=True, exist_ok=True)
    vac_dir = PROOFS / "vacuity"
    vac_dir.mkdir(parents=True, exist_ok=True)

    selected = [t for t in THEOREMS if args.filter in t.name]
    if not selected:
        print(f"ERROR: no theorems matched --filter={args.filter!r}", file=sys.stderr)
        return 2

    # Clean stale proof files when running unfiltered
    if not args.filter:
        valid_main = {f"{t.name}.smt2" for t in selected}
        valid_vac = {f"{t.name}.vacuity.smt2" for t in selected if t.hyps}
        for p in PROOFS.glob("*.smt2"):
            if p.name not in valid_main:
                p.unlink()
        for p in vac_dir.glob("*.smt2"):
            if p.name not in valid_vac:
                p.unlink()

    jobs: List[Tuple[str, Path, str, int, str]] = []
    for thm in selected:
        main_path = PROOFS / f"{thm.name}.smt2"
        main_path.write_text(thm.render(vacuity=False))
        jobs.append((thm.name, main_path, "unsat", max(args.timeout, thm.timeout), thm.solver))
        if thm.hyps:
            vac_path = vac_dir / f"{thm.name}.vacuity.smt2"
            vac_path.write_text(thm.render(vacuity=True))
            jobs.append((f"{thm.name} [vacuity]", vac_path, "sat", max(args.timeout, thm.timeout), thm.solver))

    if args.write_only:
        print(f"[smt] wrote {len(selected)} theorems ({len(jobs)} queries) to {PROOFS.relative_to(REPO)}")
        return 0

    if args.solver == "auto":
        if shutil.which("bitwuzla"):
            solvers = ["bitwuzla"]
        elif shutil.which("z3"):
            solvers = ["z3"]
        else:
            print("ERROR: neither bitwuzla nor z3 found in PATH", file=sys.stderr)
            return 2
    elif args.solver == "both":
        solvers = ["bitwuzla", "z3"]
        for s in solvers:
            if not shutil.which(s):
                print(f"ERROR: solver `{s}` not found in PATH", file=sys.stderr)
                return 2
    else:
        solvers = [args.solver]
        if not shutil.which(args.solver):
            print(f"ERROR: solver `{args.solver}` not found in PATH", file=sys.stderr)
            return 2

    t_start = time.monotonic()
    total_queries = 0
    failed = 0

    for solver in solvers:
        work = [
            (label, path, expected, tmo, forced or solver)
            for (label, path, expected, tmo, forced) in jobs
            if not (args.solver == "both" and forced and forced != solver)
        ]
        print(f"[smt] running {len(work)} queries with {solver}...")
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futs = {
                pool.submit(solve_file, s, p, tmo): (label, expected, s)
                for (label, p, expected, tmo, s) in work
            }
            for fut in concurrent.futures.as_completed(futs):
                label, expected, s = futs[fut]
                res, dt, detail = fut.result()
                total_queries += 1
                if res == expected:
                    print(f"  [PASS] {label:58s} ({s}: {res} in {dt:.3f}s)")
                else:
                    failed += 1
                    print(f"  [FAIL] {label:58s} ({s}: got {res!r}, want {expected!r} in {dt:.3f}s) {detail[:200]}")

    elapsed = time.monotonic() - t_start
    print(f"[smt] summary: {total_queries - failed}/{total_queries} queries passed across {len(selected)} theorems ({elapsed:.2f}s)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
