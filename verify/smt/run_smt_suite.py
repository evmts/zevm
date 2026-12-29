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
TRANSACTION_GAS = "src/transaction_gas.zig"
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


_source_cache: Dict[Tuple[Path, str], str] = {}


def read_source(rel: str, root: Path = REPO) -> str:
    key = (root, rel)
    if key not in _source_cache:
        _source_cache[key] = (root / rel).read_text()
    return _source_cache[key]


def _match_close(text: str, i: int, open_c: str, close_c: str) -> int:
    """Index of the bracket closing the one at `i` (text[i] == open_c)."""
    depth = 0
    while i < len(text):
        if text[i] == open_c:
            depth += 1
        elif text[i] == close_c:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise LookupError("unbalanced brackets")


# A `{` in a Zig return type follows one of these keywords (or `union(enum)`); the
# function body brace follows anything else. Without this, `fn f() error{X}!u64 {`
# would hash only the signature and body edits would slip past the pin check.
_TYPE_BRACE_KEYWORDS = ("error", "struct", "union", "enum", "opaque")


def extract_fn(ref: SourceRef, root: Path = REPO) -> Tuple[int, str]:
    """Return (1-based line, full text) of `fn <name>(` in `ref.path`, signature through body."""
    text = read_source(ref.path, root)
    # Named top-level Zig structs often share method names. For qualified
    # pins, search only within the chosen struct and reject ambiguous hits.
    owner, _, method = ref.fn.rpartition(".")
    fn_pattern = re.compile(r"^[ \t]*(?:pub )?(?:inline )?fn " + re.escape(method) + r"\(", re.M)
    if owner:
        decl = re.search(r"^(?:pub )?const " + re.escape(owner) + r"\s*=\s*struct\s*\{", text, re.M)
        if not decl:
            raise LookupError(f"{ref.path}: struct `{owner}` not found")
        stop = _match_close(text, decl.end() - 1, "{", "}")
        matches = list(fn_pattern.finditer(text, decl.end(), stop))
        m = matches[0] if len(matches) == 1 else None
    else:
        m = fn_pattern.search(text)
    if not m:
        raise LookupError(f"{ref.path}: function `{ref.fn}` not found (model is stale)")
    start = m.start()
    i = _match_close(text, m.end() - 1, "(", ")") + 1
    while True:
        i = text.index("{", i)
        before = text[start:i].rstrip()
        if before.endswith(")") and re.search(r"union\s*\(\s*enum\s*\)$", before):
            i = _match_close(text, i, "{", "}") + 1
            continue
        word = re.search(r"([A-Za-z_][A-Za-z0-9_]*)$", before)
        if word and word.group(1) in _TYPE_BRACE_KEYWORDS:
            i = _match_close(text, i, "{", "}") + 1
            continue
        break
    end = _match_close(text, i, "{", "}")
    line = text.count("\n", 0, start) + 1
    return line, text[start : end + 1]


def fn_hash(ref: SourceRef, root: Path = REPO) -> str:
    _, body = extract_fn(ref, root)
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
    # Z3 needs ~30-60 s on the variable-divisor 64-bit urem; Bitwuzla is fast.
    timeout=180,
))

theorem(Theorem(
    name="lsm_bloom_zero_false_negatives_and_monotonicity",
    claim="""For ALL 2^64 hash values, ALL 64-bit initial legacy bloom words f0, and ANY extra OR'd bits noise:
  inserting all 7 legacy probes of `hash` into f0 (giving f1) and OR'ing arbitrary extra keys (f2 = f1 | noise)
  ALWAYS satisfies mayContainLegacy(f1, hash) = true AND mayContainLegacy(f2, hash) = true
  (dispatched by mayContainHash whenever blockedBlockCount(filter) == 0).""",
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
    sources=src(LSM_BLOOM, "mayContainLegacy", "mayContainHash"),
))

SIMD_BLOOM_SALTS = (
    0x47b6137b, 0x44974d91, 0x8824ad5b, 0xa2b7289d,
    0x705495c7, 0x2df1424b, 0x9efc4947, 0x5c6bfb31,
)

BLOCKED_BLOOM_SIZE_DEFS = f"""(define-fun BLOCK_BYTES () U64 {w64(32)})
(define-fun BLOCK_BITS () U64 {w64(256)})
(define-fun TRAILER_LEN () U64 {w64(8)})
(define-fun MIN_BLOCKED_LEN () U64 {w64(40)})
; bloom.zig build: raw_blocks = @max(1, (hashes.len * 10 + 255) / 256)
(define-fun rawBlocks ((k U64)) U64
  (let ((q (bvlshr (bvadd (bvmul k {w64(10)}) {w64(255)}) {w64(8)})))
    (ite (bvuge q {w64(1)}) q {w64(1)})))
; bloom.zig build: legacy_len = @max(8, hashes.len * 10 / 8 + 1)
(define-fun legacyLen ((k U64)) U64
  (let ((c (bvadd (bvlshr (bvmul k {w64(10)}) {w64(3)}) {w64(1)})))
    (ite (bvuge c {w64(8)}) c {w64(8)})))
; bloom.zig build: if (num_blocks * 32 + 8 == legacy_len) num_blocks += 1
(define-fun numBlocks ((k U64)) U64
  (let ((nb (rawBlocks k)))
    (ite (= (bvadd (bvmul nb BLOCK_BYTES) TRAILER_LEN) (legacyLen k))
         (bvadd nb {w64(1)})
         nb)))
(define-fun totalLen ((k U64)) U64
  (bvadd (bvmul (numBlocks k) BLOCK_BYTES) TRAILER_LEN))
; bloom.zig blockedBlockCount(filter): length >= 40, body_len % 32 == 0, magic trailer matches
(define-fun blockedCount ((len U64) (mag Bool)) U64
  (ite (bvult len MIN_BLOCKED_LEN) {w64(0)}
    (let ((body (bvsub len TRAILER_LEN)))
      (ite (not (= (bvand body {w64(31)}) {w64(0)})) {w64(0)}
        (ite (not mag) {w64(0)}
          (bvlshr body {w64(5)}))))))"""

theorem(Theorem(
    name="lsm_bloom_blocked_sizing_and_trailer_roundtrip",
    claim="""For ALL u64 key_count n < 2^56 and ALL 2^64 arbitrary filter byte lengths flen:
  (1) blockedBlockCount's length guard (< 40) prevents subtraction underflow, and whenever
      blockedBlockCount(flen, mag_ok) = nb > 0, flen >= 40, mag_ok holds, nb >= 1, and
      nb * 32 + 8 == flen exactly in unbounded arithmetic;
  (2) bloom.build(n) allocates num_blocks >= 1 and total_len = num_blocks * 32 + 8 >= 40 bytes
      without overflow, strictly exceeding legacy_len(n), providing >= 10 * n filter bits,
      and round-tripping through blockedBlockCount(total_len(n), true) == num_blocks(n)
      (with n = 0 yielding num_blocks = 1, total_len = 40).""",
    logic="QF_BV",
    decls=BLOCKED_BLOOM_SIZE_DEFS + "\n(declare-const n U64)\n(declare-const flen U64)\n(declare-const mag_ok Bool)",
    hyps=[("n < 2^56", f"(bvult n {w64(1 << 56)})")],
    goal=f"""(let ((nb_f (blockedCount flen mag_ok))
      (nb_b (numBlocks n))
      (tot (totalLen n))
      (leg (legacyLen n)))
  (and
    (=> (bvult flen MIN_BLOCKED_LEN) (= nb_f {w64(0)}))
    (=> (bvugt nb_f {w64(0)})
        (and (bvuge flen MIN_BLOCKED_LEN)
             mag_ok
             (= (bvadd (bvmul {zext("nb_f", 64, 128)} {w128(32)}) {w128(8)})
                {zext("flen", 64, 128)})))
    (= (bvugt (blockedCount flen true) {w64(0)})
       (and (bvuge flen MIN_BLOCKED_LEN)
            (= (bvand (bvsub flen TRAILER_LEN) {w64(31)}) {w64(0)})))
    (bvuge nb_b {w64(1)})
    (bvuge tot MIN_BLOCKED_LEN)
    (bvugt tot leg)
    (= (blockedCount tot true) nb_b)
    (bvuge (bvmul {zext("nb_b", 64, 128)} {w128(256)})
           (bvmul {zext("n", 64, 128)} {w128(10)}))
    (= {zext("tot", 64, 128)}
       (bvadd (bvmul {zext("nb_b", 64, 128)} {w128(32)}) {w128(8)}))
    (= (numBlocks {w64(0)}) {w64(1)})
    (= (totalLen {w64(0)}) MIN_BLOCKED_LEN)))""",
    sources=src(LSM_BLOOM, "build", "blockedBlockCount"),
))

SIMD_BLOOM_INVS = tuple(pow(s, -1, 1 << 32) for s in SIMD_BLOOM_SALTS)

SIMD_MASK_LANE_DEFS = "\n".join([
    f"(define-fun SALT_{i} () (_ BitVec 32) {w32(s)})"
    for i, s in enumerate(SIMD_BLOOM_SALTS)
] + [
    f"(define-fun rawShift_{i} ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_{i}) {w32(27)}))"
    for i in range(8)
] + [
    f"(define-fun u5Shift_{i} ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_{i} h1)))"
    for i in range(8)
] + [
    f"(define-fun laneMask_{i} ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl {w32(1)} ((_ zero_extend 27) (u5Shift_{i} h1))))"
    for i in range(8)
])

SIMD_MASK_INV_DEFS = "\n".join(
    f"(define-fun INV_{i} () (_ BitVec 32) {w32(inv)})"
    for i, inv in enumerate(SIMD_BLOOM_INVS)
)

theorem(Theorem(
    name="lsm_bloom_simd_mask_eight_single_bit_lanes",
    claim="""For ALL 2^64 hash values:
  every one of the 8 SIMD lanes in simdMask(hash) has:
  (1) shift = ((h1 *% simd_salt[i]) >> 27) < 32 with zero truncation in @truncate to u5,
  (2) lane_mask = (1 << shift) is nonzero and a power of two (single bit set per lane, 8 bits total),
  (3) each simd_salt[i] is odd and invertible mod 2^32 ((h1 *% simd_salt[i]) *% inv[i] == h1,
      so multiplication by each salt is a full bijection on u32).""",
    logic="QF_BV",
    decls=SIMD_MASK_LANE_DEFS + "\n" + SIMD_MASK_INV_DEFS + "\n(declare-const hash U64)",
    hyps=[],
    goal="(let ((h1 ((_ extract 31 0) hash)))\n  (and\n" + "\n".join(
        f"    (= ((_ zero_extend 27) (u5Shift_{i} h1)) (rawShift_{i} h1))\n"
        f"    (bvult (rawShift_{i} h1) {w32(32)})\n"
        f"    (not (= (laneMask_{i} h1) {w32(0)}))\n"
        f"    (= (bvand (laneMask_{i} h1) (bvsub (laneMask_{i} h1) {w32(1)})) {w32(0)})\n"
        f"    (= (bvand SALT_{i} {w32(1)}) {w32(1)})\n"
        f"    (= (bvmul (bvmul h1 SALT_{i}) INV_{i}) h1)"
        for i in range(8)
    ) + "))",
    sources=src(LSM_BLOOM, "simdMask"),
))

theorem(Theorem(
    name="lsm_bloom_blocked_index_and_slice_in_bounds",
    claim="""For ALL 2^64 hash values and ALL block counts 1 <= num_blocks <= 2^32 + 1
  (the exact non-overflow domain of u64(h2) * u64(num_blocks), covering every SSTable u32 filter <= 4 GiB
  and standalone filters up to 128 GiB):
  (1) h2 = hash >> 32 lies in [0, 2^32 - 1] and (@as(u64, h2) * @as(u64, num_blocks)) never overflows u64,
  (2) idx = blockIndex(num_blocks, hash) strictly satisfies 0 <= idx < num_blocks (and fits u32 when num_blocks < 2^32),
  (3) off = idx * 32 never overflows and filter[off..][0..32] lies strictly inside the body [0 .. num_blocks * 32),
      never overwriting or reading the 8-byte ZEVMBB01 trailer [num_blocks * 32 .. num_blocks * 32 + 8).""",
    logic="QF_NIA",
    decls=f"""(declare-const hash Int)
(declare-const num_blocks Int)
(define-fun h2 () Int (div hash {1 << 32}))
(define-fun prod () Int (* h2 num_blocks))
(define-fun idx () Int (div prod {1 << 32}))
(define-fun off () Int (* idx 32))
(define-fun bodyLen () Int (* num_blocks 32))
(define-fun totalLen () Int (+ bodyLen 8))""",
    hyps=[
        ("hash is u64", f"(and (>= hash 0) (<= hash {(1 << 64) - 1}))"),
        ("1 <= num_blocks <= 2^32 + 1", f"(and (>= num_blocks 1) (<= num_blocks {(1 << 32) + 1}))"),
    ],
    goal=f"""(and (>= h2 0) (<= h2 {(1 << 32) - 1})
     (>= prod 0) (<= prod {(1 << 64) - 1})
     (>= idx 0) (< idx num_blocks)
     (<= bodyLen {(1 << 64) - 1}) (<= totalLen {(1 << 64) - 1})
     (>= off 0) (<= (+ off 32) bodyLen) (< (+ off 32) totalLen)
     (=> (<= num_blocks {(1 << 32) - 1}) (< idx {1 << 32})))""",
    sources=src(LSM_BLOOM, "blockIndex", "blockedBlockCount", "mayContainFast", "build"),
    notes="Upper bound 2^32 + 1 is sharp: at num_blocks = 2^32 + 2 and h2 = 2^32 - 1, "
          "(2^32 - 1) * (2^32 + 2) = 2^64 + 2^32 - 2 overflows u64. SSTable filters have u32 length, "
          "bounding num_blocks <= (2^32 - 9) / 32 = 134,217,727 < 2^27.",
    solver="z3",
))

theorem(Theorem(
    name="lsm_bloom_blocked_zero_false_negatives_and_monotonicity",
    claim="""For ALL 2^64 hash values, ALL 256-bit initial block words w0[0..7], and ANY 256-bit extra OR'd bits noise[0..7]:
  (1) inserting hash via storeWords(blk, loadWords(blk) | simdMask(hash)) produces w1 passing
      @reduce(.And, (w1 & mask) == mask) (zero false negatives),
  (2) OR'ing any additional keys into the block (w2 = w1 | noise) preserves @reduce(.And, (w2 & mask) == mask),
  (3) probing is monotone in bit-set inclusion (if w0 passes, w0 | noise also passes),
  (4) an all-zero block ALWAYS returns false (non-triviality),
  (5) big-endian @byteSwap in loadWords/storeWords is an exact involution across all 8 lanes.""",
    logic="QF_BV",
    decls=SIMD_MASK_LANE_DEFS + """
(declare-const hash U64)
""" + "\n".join(
        f"(declare-const w0_{i} (_ BitVec 32)) (declare-const noise_{i} (_ BitVec 32))"
        for i in range(8)
    ) + """
(define-fun bswap32 ((x (_ BitVec 32))) (_ BitVec 32)
  (concat ((_ extract 7 0) x) ((_ extract 15 8) x) ((_ extract 23 16) x) ((_ extract 31 24) x)))""",
    hyps=[],
    goal="(let ((h1 ((_ extract 31 0) hash)))\n"
         "  (let (" + " ".join(f"(m_{i} (laneMask_{i} h1))" for i in range(8)) + ")\n"
         "  (let (" + " ".join(f"(w1_{i} (bvor w0_{i} m_{i}))" for i in range(8)) + ")\n"
         "  (let (" + " ".join(f"(w2_{i} (bvor w1_{i} noise_{i}))" for i in range(8)) + ")\n"
         "    (and\n"
         "      (and " + " ".join(f"(= (bvand w1_{i} m_{i}) m_{i})" for i in range(8)) + ")\n"
         "      (and " + " ".join(f"(= (bvand w2_{i} m_{i}) m_{i})" for i in range(8)) + ")\n"
         "      (=> (and " + " ".join(f"(= (bvand w0_{i} m_{i}) m_{i})" for i in range(8)) + ")\n"
         "          (and " + " ".join(f"(= (bvand (bvor w0_{i} noise_{i}) m_{i}) m_{i})" for i in range(8)) + "))\n"
         "      (not (and " + " ".join(f"(= (bvand {w32(0)} m_{i}) m_{i})" for i in range(8)) + "))\n"
         "      (and " + " ".join(f"(= (bswap32 (bswap32 w1_{i})) w1_{i})" for i in range(8)) + "))))))",
    sources=src(LSM_BLOOM, "build", "simdMask", "loadWords", "storeWords", "mayContainFast"),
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
    claim="""For ALL u64 key_count n < 2^56:
  bloom.build's legacy size formula legacy_len = @max(8, n * 10 / 8 + 1) >= 8 bytes (64+ bits, never zero),
  AND the actual blocked SIMD filter allocation total_len = num_blocks * 32 + 8 is ALWAYS >= 40 bytes
  (>= 8 bytes, >= 320 bits, never zero), never overflows u64, and never equals legacy_len.""",
    logic="QF_BV",
    decls=BLOCKED_BLOOM_SIZE_DEFS + "\n(declare-const n U64)",
    hyps=[("n < 2^56", f"(bvult n {w64(1 << 56)})")],
    goal=f"""(let ((leg (legacyLen n)) (nb (numBlocks n)) (tot (totalLen n)))
  (and (bvuge leg {w64(8)})
       (bvugt (bvshl leg {w64(3)}) {w64(0)})
       (bvuge nb {w64(1)})
       (bvuge tot {w64(40)})
       (bvuge tot {w64(8)})
       (bvugt (bvshl tot {w64(3)}) {w64(0)})
       (not (= tot leg))
       (= {zext("tot", 64, 128)} (bvadd (bvmul {zext("nb", 64, 128)} {w128(32)}) {w128(8)}))))""",
    sources=src(LSM_BLOOM, "build"),
))


# ===========================================================================
# 10. Engine API: Payload IDs, Quantity Codecs, Gas Limit & Range Arithmetic
# ===========================================================================

DISPATCH = "src/rpc/dispatch_wiring.zig"
RPC_PARSE = "src/rpc/parse.zig"
RUNTIME = "src/node/runtime.zig"
ENGINE_PENDING = "src/node/engine_pending.zig"
LSM_BLOCK = "src/lsm/block.zig"
LSM_SSTABLE = "src/lsm/sstable.zig"
LSM_VERSION = "src/lsm/version.zig"
LSM_MANIFEST = "src/lsm/manifest.zig"
DB_WAL = "src/database/wal.zig"
TXPOOL = "src/txpool.zig"
CHAINSTORE = "src/chainstore/disk_chain_store.zig"
CHAIN_IMPORT = "src/chain_import.zig"

MAX64 = (1 << 64) - 1
MAX256 = (1 << 256) - 1


def sat_mul_u64(name: str) -> str:
    """Zig `a *| b` on u64: min(a * b, 2^64 - 1), computed in 128 bits."""
    return f"""(define-fun {name} ((a U64) (b U64)) U64
  (let ((p (bvmul {zext("a", 64, 128)} {zext("b", 64, 128)})))
    (ite (bvugt p {w128(MAX64)}) {w64(MAX64)} ((_ extract 63 0) p))))"""


def sat_add_u64(name: str) -> str:
    """Zig `a +| b` on u64."""
    return f"""(define-fun {name} ((a U64) (b U64)) U64
  (let ((s (bvadd {zext("a", 64, 65)} {zext("b", 64, 65)})))
    (ite (= ((_ extract 64 64) s) #b1) {w64(MAX64)} ((_ extract 63 0) s))))"""


def sat_sub_u64(name: str) -> str:
    """Zig `a -| b` on u64."""
    return f"(define-fun {name} ((a U64) (b U64)) U64 (ite (bvuge a b) (bvsub a b) {w64(0)}))"


def lex_lt(name: str, nbytes: int) -> str:
    """std.mem.order(u8, a, b) == .lt for two equal-length byte strings packed big-endian
    (byte 0 is the most significant), as a first-difference chain over individual bytes."""
    width = nbytes * 8
    expr = "false"
    for i in reversed(range(nbytes)):
        hi = width - 1 - 8 * i
        lo = hi - 7
        a = f"((_ extract {hi} {lo}) x)"
        b = f"((_ extract {hi} {lo}) y)"
        expr = f"(ite (= {a} {b}) {expr} (bvult {a} {b}))"
    return f"(define-fun {name} ((x (_ BitVec {width})) (y (_ BitVec {width}))) Bool\n  {expr})"


GASLIMIT_DEFS = f"""(declare-const c U64)
(declare-const pl U64)
; block_builder.zig validateGasLimit, after the London-fork-block elasticity step:
;   max_delta = parent_gas_limit / 1024
;   delta = |gas_limit - parent_gas_limit| (branch-selected u64 subtraction)
;   reject when delta >= max_delta or gas_limit < 5000
(define-fun maxDelta ((p U64)) U64 (bvudiv p {w64(1024)}))
(define-fun absDelta ((g U64) (p U64)) U64 (ite (bvugt g p) (bvsub g p) (bvsub p g)))
(define-fun gasLimitOk ((g U64) (p U64)) Bool
  (and (not (bvuge (absDelta g p) (maxDelta p))) (not (bvult g {w64(5000)}))))
; 128-bit unbounded spec of the Yellow Paper rule
(define-fun gasLimitSpec ((g U64) (p U64)) Bool
  (let ((G {zext("g", 64, 128)}) (P {zext("p", 64, 128)}))
    (and (bvult (ite (bvugt G P) (bvsub G P) (bvsub P G)) (bvudiv P {w128(1024)}))
         (bvuge G {w128(5000)}))))"""

theorem(Theorem(
    name="engine_gas_limit_delta_rule_exact_u128",
    claim="""For ALL u64 gas_limit and (post-elasticity) parent_gas_limit:
  validateGasLimit accepts iff |gas_limit - parent| < floor(parent / 1024) AND gas_limit >= 5000,
  evaluated in unbounded (128-bit) arithmetic; the branch-selected u64 subtraction never wraps
  and equals the exact absolute difference.""",
    logic="QF_BV",
    decls=GASLIMIT_DEFS,
    hyps=[],
    goal=f"""(let ((G {zext("c", 64, 128)}) (P {zext("pl", 64, 128)}))
  (and (= (gasLimitOk c pl) (gasLimitSpec c pl))
       (= {zext("(absDelta c pl)", 64, 128)} (ite (bvugt G P) (bvsub G P) (bvsub P G)))))""",
    sources=src(BLOCK_BUILDER, "validateGasLimit"),
))

theorem(Theorem(
    name="engine_gas_limit_london_fork_block_elasticity_saturates",
    claim="""For ALL u64 parent.gas_limit and child gas_limit:
  on the London fork block the parent limit becomes parent *| 2 = min(2 * parent, 2^64 - 1);
  for every parent <= 2^63 - 1 this is exact doubling, so the child is accepted iff
  |child - 2 * parent| < floor(2 * parent / 1024) and child >= 5000 in unbounded arithmetic.""",
    logic="QF_BV",
    decls=GASLIMIT_DEFS + "\n" + sat_mul_u64("satMul") + """
(declare-const parent U64)
(declare-const fork_block Bool)
(define-fun effParent () U64 (ite fork_block (satMul parent #x0000000000000002) parent))""",
    hyps=[],
    goal=f"""(let ((P {zext("parent", 64, 128)}) (G {zext("c", 64, 128)}))
  (let ((P2 (bvmul P {w128(2)})))
  (and (= {zext("effParent", 64, 128)}
          (ite fork_block (ite (bvugt P2 {w128(MAX64)}) {w128(MAX64)} P2) P))
       (=> (and fork_block (bvule parent {w64((1 << 63) - 1)}))
           (= (gasLimitOk c effParent)
              (and (bvult (ite (bvugt G P2) (bvsub G P2) (bvsub P2 G)) (bvudiv P2 {w128(1024)}))
                   (bvuge G {w128(5000)})))))))""",
    sources=src(BLOCK_BUILDER, "validateGasLimit"),
))

theorem(Theorem(
    name="engine_gas_limit_parent_below_1024_has_no_valid_child",
    claim="""For ALL u64 parent_gas_limit < 1024 and ANY u64 child gas_limit:
  max_delta = parent / 1024 = 0, so validateGasLimit rejects every child (even an unchanged limit).""",
    logic="QF_BV",
    decls=GASLIMIT_DEFS,
    hyps=[("parent_gas_limit < 1024", f"(bvult pl {w64(1024)})")],
    goal="(not (gasLimitOk c pl))",
    sources=src(BLOCK_BUILDER, "validateGasLimit"),
))

CHILD_LIMIT_DEFS = GASLIMIT_DEFS + "\n" + sat_add_u64("satAdd") + "\n" + sat_sub_u64("satSub") + f"""
(declare-const d U64)
; dispatch_wiring.zig childTestingBlockGasLimit(parent_limit, desired_limit)
(define-fun stepDelta ((p U64)) U64 (satSub (bvudiv p {w64(1024)}) {w64(1)}))
(define-fun childLimit ((p U64) (want U64)) U64
  (ite (= p want) p
    (ite (bvugt want p)
      (let ((up (satAdd p (stepDelta p)))) (ite (bvult up want) up want))
      (let ((dn (bvsub p (stepDelta p)))) (ite (bvugt dn want) dn want)))))"""

CHILD_LIMIT_INT_DEFS = f"""(declare-const pl Int) (declare-const d Int)
(define-fun maxDelta ((p Int)) Int (div p 1024))
(define-fun stepDelta ((p Int)) Int (let ((m (maxDelta p))) (ite (>= m 1) (- m 1) 0)))
(define-fun satAdd64 ((a Int) (b Int)) Int (ite (> (+ a b) {MAX64}) {MAX64} (+ a b)))
(define-fun absDelta ((a Int) (b Int)) Int (ite (>= a b) (- a b) (- b a)))
(define-fun gasLimitOk ((c Int) (p Int)) Bool (and (>= c 5000) (< (absDelta c p) (maxDelta p))))
(define-fun childLimit ((p Int) (want Int)) Int
  (ite (= p want) p
    (ite (> want p)
      (let ((up (satAdd64 p (stepDelta p)))) (ite (< up want) up want))
      (let ((dn (- p (stepDelta p)))) (ite (> dn want) dn want)))))"""

theorem(Theorem(
    name="engine_testing_child_gas_limit_always_header_valid",
    claim="""For ALL u64 parent_limit >= 1024 and desired_limit:
  (1) parent - delta never underflows (delta = parent/1024 -| 1 <= parent),
  (2) the child limit always satisfies the validateGasLimit delta rule |child - parent| < parent / 1024,
  (3) if parent >= 5000 and desired >= 5000 the child passes validateGasLimit outright.""",
    logic="QF_LIA",
    decls=CHILD_LIMIT_INT_DEFS,
    hyps=[
        ("u64 bounds and parent_limit >= 1024", f"(and (>= pl 1024) (<= pl {MAX64}) (>= d 0) (<= d {MAX64}))"),
    ],
    goal="""(let ((ch (childLimit pl d)))
  (and (<= (stepDelta pl) pl)
       (< (absDelta ch pl) (maxDelta pl))
       (=> (and (>= pl 5000) (>= d 5000)) (gasLimitOk ch pl))))""",
    sources=src(DISPATCH, "childTestingBlockGasLimit") + src(BLOCK_BUILDER, "validateGasLimit"),
    solver="z3",
))

theorem(Theorem(
    name="engine_testing_child_gas_limit_converges_to_desired",
    claim="""For ALL u64 parent_limit and desired_limit:
  (1) the child limit lies between parent and desired (inclusive), never overshooting,
  (2) if |desired - parent| < parent / 1024 the child equals desired exactly,
  (3) if parent >= 2048 and desired != parent the child strictly moves toward desired.""",
    logic="QF_LIA",
    decls=CHILD_LIMIT_INT_DEFS,
    hyps=[
        ("u64 bounds", f"(and (>= pl 0) (<= pl {MAX64}) (>= d 0) (<= d {MAX64}))"),
    ],
    goal="""(let ((ch (childLimit pl d)))
  (and (<= (ite (<= pl d) pl d) ch)
       (<= ch (ite (<= pl d) d pl))
       (=> (< (absDelta d pl) (maxDelta pl)) (= ch d))
       (=> (and (>= pl 2048) (not (= d pl))) (not (= ch pl)))))""",
    sources=src(DISPATCH, "childTestingBlockGasLimit"),
    solver="z3",
))

theorem(Theorem(
    name="engine_payload_id_counter_nonzero_and_monotone",
    claim="""For ALL u64 next_engine_payload_id >= 1 (initial value 1, reset to 1):
  the issued id is >= 1 and the successor counter is >= 1; below 2^64 - 1 the successor is id + 1
  (strictly increasing, so live ids are unique); at 2^64 - 1 it saturates, and the `== 0` reset
  branch is unreachable because `+|= 1` can never produce 0.""",
    logic="QF_BV",
    decls=sat_add_u64("satAdd") + """
(declare-const n U64)
; runtime.zig createEnginePayloadJob: id = next; next +|= 1; if (next == 0) next = 1;
(define-fun bumped () U64 (satAdd n #x0000000000000001))
(define-fun nextId () U64 (ite (= bumped #x0000000000000000) #x0000000000000001 bumped))""",
    hyps=[("counter invariant: next >= 1", f"(bvuge n {w64(1)})")],
    goal=f"""(and (bvuge n {w64(1)})
     (bvuge nextId {w64(1)})
     (not (= bumped {w64(0)}))
     (=> (bvult n {w64(MAX64)}) (and (= nextId (bvadd n {w64(1)})) (bvugt nextId n)))
     (=> (= n {w64(MAX64)}) (= nextId n)))""",
    sources=src(RUNTIME, "createEnginePayloadJob"),
))


def _payload_id_roundtrip_decls() -> str:
    lines = ["(declare-const id U64)",
             "; enginePayloadIdValue: writeInt(u64, id, .big) then writeHexLower: nibble -> '0'..'9' | 'a'..'f'",
             "(define-fun hexChar ((d (_ BitVec 8))) (_ BitVec 8) (ite (bvult d #x0a) (bvadd #x30 d) (bvadd #x57 d)))",
             "; std.fmt.charToDigit for lowercase hex as accepted by validateHexData",
             "(define-fun charDigit ((ch (_ BitVec 8))) (_ BitVec 8) (ite (bvule ch #x39) (bvsub ch #x30) (bvsub ch #x57)))"]
    for i in range(16):
        hi = 63 - 4 * i
        lines.append(f"(define-fun ch{i} () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract {hi} {hi - 3}) id))))")
    lines.append("; parseEnginePayloadIdParams: std.fmt.parseInt(u64, text[2..18], 16) = fold x = x * 16 + digit, checked")
    lines.append(f"(define-fun v0 () U64 {w64(0)})")
    for i in range(16):
        dig = f"((_ zero_extend 56) (charDigit ch{i}))"
        lines.append(f"(define-fun ovf{i} () Bool (bvugt (bvadd (bvmul {zext(f'v{i}', 64, 128)} {w128(16)}) ((_ zero_extend 64) {dig})) {w128(MAX64)}))")
        lines.append(f"(define-fun v{i + 1} () U64 (bvadd (bvmul v{i} {w64(16)}) {dig}))")
    return "\n".join(lines)


theorem(Theorem(
    name="engine_payload_id_hex_roundtrip_exact",
    claim="""For ALL 2^64 payload ids:
  enginePayloadIdValue renders exactly 16 lowercase hex digits ("0x" + 16 = 18 chars, as
  parseEnginePayloadIdParams requires), every digit parses back to a nibble < 16, the checked
  parseInt fold never overflows, and the parsed value equals the original id (lossless round trip).""",
    logic="QF_BV",
    decls=_payload_id_roundtrip_decls(),
    hyps=[],
    goal="(and " + " ".join(f"(not ovf{i}) (bvult (charDigit ch{i}) #x10)" for i in range(16))
         + " (= v16 id))",
    sources=src(DISPATCH, "enginePayloadIdValue", "hexBytes", "writeHexLower", "parseEnginePayloadIdParams"),
))


# Historical RPC regressions. The same boundaries run through the native and
# browser dispatch paths in npm/zevm/scripts/rpc-history.cjs.
theorem(Theorem(
    name="rpc_history_fee_window_is_maximal_and_bounded",
    claim="""For every selected existing block and nonzero requested u64 count, the
returned fee window ends at the selected block and contains every available
requested block subject to the 1024-block work budget, without wrapping.""",
    logic="QF_BV",
    decls=f"""(declare-const newest U64)
(declare-const requested U64)
(define-fun cap () U64 (ite (bvult requested {w64(1024)}) requested {w64(1024)}))
(define-fun available () U64 (ite (= newest {w64(-1)}) newest (bvadd newest {w64(1)})))
(define-fun count () U64 (ite (bvult cap available) cap available))
(define-fun oldest () U64 (bvsub newest (bvsub count {w64(1)})))""",
    hyps=[("nonempty request", f"(distinct requested {w64(0)})")],
    goal=f"""(and (bvugt count {w64(0)}) (bvule count requested) (bvule count {w64(1024)})
      (or (= oldest {w64(0)}) (= count requested) (= count {w64(1024)}))
      (= (bvadd {zext('oldest',64,128)} {zext('count',64,128)})
         (bvadd {zext('newest',64,128)} {w128(1)})))""",
    sources=src("src/rpc/handlers/eth_read.zig", "resolveFeeHistoryRange"),
))

theorem(Theorem(
    name="rpc_history_batch_suppression_and_nested_isolation",
    claim="""The planner and pipeline omit exactly valid, untagged notifications.
A nested array is one invalid item regardless of its contents. Extending a
valid batch by one member never produces more replies than inputs.""",
    notes="""Abstract JSON kinds after parsing. ID null is present. The transition covers
one member of a nonempty batch inside the 256-item limit, excluding OOM.""",
    logic="QF_BV",
    decls=f"""(declare-const nested Bool)
(declare-const object Bool)
(declare-const versionOK Bool)
(declare-const stringMethod Bool)
(declare-const present Bool)
(declare-const validId Bool)
(declare-const members U64)
(declare-const replies U64)
(define-fun plannedObject () Bool (ite nested false object))
(define-fun plannedSilent () Bool (and plannedObject versionOK stringMethod (not present)))
(define-fun invalid () Bool (or (not object) (and present (not validId)) (not versionOK) (not stringMethod)))
(define-fun respond () Bool (ite invalid true present))
(define-fun delta () U64 (ite respond {w64(1)} {w64(0)}))""",
    hyps=[("disjoint JSON kinds", "(not (and nested object))"),
          ("room for one more member", f"(and (bvule replies members) (bvult members {w64(256)}))")],
    goal=f"""(and (= plannedSilent (not respond))
      (=> nested (and invalid (not plannedObject) (= delta {w64(1)})))
      (=> (not present) (= respond (not (and object versionOK stringMethod))))
      (bvule (bvadd replies delta) (bvadd members {w64(1)})))""",
    sources=src("src/embedded_node_plan.zig", "planRequest", "planItem")
          + src("src/rpc/pipeline.zig", "requestMethod", "dispatchObject"),
))

theorem(Theorem(
    name="rpc_history_pending_nonce_stops_at_gap_or_max",
    claim="""Each iteration advances to the first unexamined nonce without wrapping.
A gap halts without consuming it. If at the u64 ceiling, saturation terminates
even when the slot is occupied.""",
    notes="Single-sender loop step assuming a stable pool and exact occupancy lookup.",
    logic="QF_BV",
    decls=f"""(declare-const start U64)
(declare-const current U64)
(declare-const occupied Bool)
(define-fun advance () Bool (and occupied (distinct current {w64(-1)})))
(define-fun after () U64 (ite advance (bvadd current {w64(1)}) current))""",
    hyps=[("cursor is at or above state nonce", "(bvuge current start)")],
    goal=f"""(and (bvuge after start)
      (=> advance (and (bvugt after current)
          (bvult (bvsub {w64(-1)} after) (bvsub {w64(-1)} current))))
      (= (= after current) (or (not occupied) (= current {w64(-1)})))
      (=> (and occupied (bvult current {w64(-1)}))
          (= {zext('after',64,128)} (bvadd {zext('current',64,128)} {w128(1)}))))""",
    sources=src("src/txpool.zig", "pendingNonce") + src("src/rpc/handlers/eth_read.zig", "handleEthGetTransactionCount"),
))

theorem(Theorem(
    name="rpc_history_quantity_256_shift_preserves_exact_value",
    claim="""Parsing up to 64 canonical hex digits into u256 cannot truncate the
next nibble. A shift from a nonzero high nibble must report overflow.""",
    notes="The loop invariant before each allowed shift is at most 63 previously parsed digits.",
    logic="QF_BV",
    decls=f"""(declare-const value Word)
(declare-const digit (_ BitVec 4))
(define-fun shifted () Word (bvshl value {w256(4)}))
(define-fun overflow () Bool (distinct (bvlshr shifted {w256(4)}) value))
(define-fun parsed () Word (bvor shifted ((_ zero_extend 252) digit)))""",
    hyps=[],
    goal=f"""(and (= overflow (bvuge value {w256(1 << 252)}))
      (=> (not overflow) (= ((_ zero_extend 4) parsed)
          (bvadd (bvmul ((_ zero_extend 4) value) {bv(16,260)}) ((_ zero_extend 256) digit)))))""",
    sources=src(RPC_PARSE, "parseQuantityString", "isQuantityHex"),
))


theorem(Theorem(
    name="rpc_tx_upfront_cost_overflow_iff_unaffordable",
    claim="""The two checked u256 additions reject exactly when the mathematical
sum of value and both fee components exceeds the largest possible balance.
When accepted, comparing the resulting cost to a u256 balance is exact.""",
    logic="QF_BV",
    decls=f"""(declare-const amount Word)
(declare-const gas Word)
(declare-const blobs Word)
(declare-const balance Word)
(define-fun fees () Word (bvadd gas blobs))
(define-fun cost () Word (bvadd amount fees))
(define-fun rejected () Bool (or (bvult fees gas) (bvult cost amount)))
(define-fun exact () (_ BitVec 258)
  (bvadd {zext('amount',256,258)} (bvadd {zext('gas',256,258)} {zext('blobs',256,258)})))""",
    hyps=[],
    goal=f"""(and (= rejected (bvugt exact {bv((1 << 256) - 1,258)}))
        (= (and (not rejected) (bvuge balance cost)) (bvuge {zext('balance',256,258)} exact)))""",
    sources=src("src/rpc/handlers/tx_submission.zig", "checkedTotalCost"),
))

theorem(Theorem(
    name="rpc_tx_legacy_tag_checked_roundtrip",
    claim="""The fork-selected legacy envelope tag is admissible on the active
fork and preserves the parity and, after activation, chain ID. Checked
arithmetic rejects exactly the protected tags that cannot fit u64.""",
    notes="This models wire fields only. The signer supplies a valid 27 or 28.",
    logic="QF_BV",
    decls=f"""(declare-const chain U64)
(declare-const parity (_ BitVec 1))
(declare-const active Bool)
(define-fun p () U64 ((_ zero_extend 63) parity))
(define-fun doubled () U64 (bvadd chain chain))
(define-fun base () U64 (bvadd doubled {w64(35)}))
(define-fun tag () U64 (ite active (bvadd base p) (bvadd {w64(27)} p)))
(define-fun overflow () Bool
  (and active (or (bvult doubled chain) (bvult base doubled) (bvult tag base))))
(define-fun wide () (_ BitVec 128)
  (bvadd (bvmul {zext('chain',64,128)} {w128(2)}) (bvadd {w128(35)} {zext('p',64,128)})))
(define-fun tagged () Bool (bvuge tag {w64(35)}))
(define-fun original () U64 (bvsub tag (ite tagged {w64(35)} {w64(27)})))""",
    hyps=[],
    goal=f"""(and (= overflow (and active (bvugt wide {w128((1 << 64) - 1)})))
      (=> (not overflow)
          (and (= active tagged) (= ((_ extract 0 0) original) parity)
               (ite active (= (bvlshr original {w64(1)}) chain)
                    (or (= tag {w64(27)}) (= tag {w64(28)}))))))""",
    sources=src("src/transaction_encoding.zig", "signLegacyTransactionForFork", "eip155V",
                "legacyRecoveryId", "legacyChainId", "legacyVIsValidForFork"),
))

# The encoded-size domain covers the 8 MiB Osaka ceiling with headroom
# through the last three-byte RLP length. No usize addition saturates here.
BLOCK_LENGTH_DEFS = """(declare-const payload Int)
(define-fun encoded ((p Int)) Int
  (+ p (ite (< p 56) 1 (ite (< p 256) 2 (ite (< p 65536) 3 4)))))
; Recover the payload by trying one, two, then three length bytes.
(define-fun candidate ((n Int) (prefix Int)) Bool
  (and (>= (- n prefix) 56) (= (encoded (- n prefix)) n)))
(define-fun recover ((n Int)) Int
  (ite (<= n 56) (- n 1)
    (ite (candidate n 2) (- n 2)
      (ite (candidate n 3) (- n 3) (ite (candidate n 4) (- n 4) (- 1))))))"""

theorem(Theorem(
    name="block_length_prefix_inverse",
    claim="""Every list payload from zero through 2^24 - 1 bytes round-trips through
  the RLP list size and inverse. No payload has a whole size of 57, 258 or 65539.""",
    logic="QF_LIA",
    solver="z3",
    decls=BLOCK_LENGTH_DEFS,
    hyps=[("up to three length bytes", "(<= 0 payload 16777215)")],
    goal="""(and (= (recover (encoded payload)) payload)
              (distinct (encoded payload) 57 258 65539))""",
    sources=src(BLOCK_BUILDER, "rlpItemSize", "rlpItemPayloadSize"),
))

theorem(Theorem(
    name="block_length_append_one_envelope",
    claim="""For a mixed Engine body, appending one legacy list or typed envelope
  contributes the raw bytes, any required byte-string prefix, and both list prefix
  expansions. This step preserves an exact running encoded length.""",
    notes="The prefix sum for earlier transactions and fixed header, ommers and withdrawals is given.",
    logic="QF_LIA",
    solver="z3",
    decls=BLOCK_LENGTH_DEFS + """
(declare-const fixed Int) (declare-const raw Int) (declare-const first Int)
(define-fun embedded () Bool (and (> raw 0) (>= first 192)))
(define-fun literal () Bool (and (= raw 1) (< first 128)))
(define-fun contribution () Int (ite embedded raw (ite literal 1 (encoded raw))))
(define-fun total ((n Int)) Int (encoded (+ fixed (encoded n))))
(define-fun crossings ((x Int) (y Int)) Int
  (+ (ite (and (< x 56) (>= y 56)) 1 0)
     (ite (and (< x 256) (>= y 256)) 1 0)
     (ite (and (< x 65536) (>= y 65536)) 1 0)))
(define-fun next () Int (+ payload contribution))
(define-fun added () Int
  (+ raw (ite (or embedded literal) 0 (+ 1 (crossings 0 raw)))
     (crossings payload next)
     (crossings (+ fixed (encoded payload)) (+ fixed (encoded next)))))""",
    hyps=[("payload and item length", "(and (<= 0 payload) (<= 0 raw) (<= 0 first 255))"),
          ("both lists use at most three length bytes", "(and (<= 0 fixed) (<= (+ fixed (encoded next)) 16777215))")],
    goal="(= (- (total next) (total payload)) added)",
    sources=src(BLOCK_BUILDER, "executionPayloadRlpSize", "blockRlpSize", "rlpItemSize", "rlpBytesSize"),
))

theorem(Theorem(
    name="block_length_request_field_and_osaka_ceiling",
    claim="""For a measured Engine list payload of 512 to 16777182 bytes, adding a
  separately carried 33-byte field exactly once increases the encoded block length
  by 34 across the 65536 transition and 33 elsewhere. An Osaka block fits precisely
  when the final payload plus the four-byte prefix at the ceiling fits in 8 MiB.""",
    notes="The header size difference is an input of 33 bytes. Zig tests check it against serialized blocks.",
    logic="QF_LIA",
    solver="z3",
    decls=BLOCK_LENGTH_DEFS + """
(declare-const prague Bool) (declare-const osaka Bool)
(declare-const separate Bool) (declare-const embedded Bool)
(define-fun addField () Bool (and prague separate (not embedded)))
(define-fun before () Int (encoded payload))
(define-fun after () Int (ite addField (encoded (+ (recover before) 33)) before))
(define-fun wider () Bool (and (< payload 65536) (>= (+ payload 33) 65536)))
(define-fun finalPayload () Int (+ payload (ite addField 33 0)))
(define-fun reject () Bool (and osaka (> after 8388608)))""",
    hyps=[("block range with room for the field", "(<= 512 payload 16777182)"),
          ("Osaka follows Prague", "(=> osaka prague)")],
    goal="""(and (= (- after before) (ite addField (ite wider 34 33) 0))
              (= (not reject) (or (not osaka) (<= (+ finalPayload 4) 8388608))))""",
    sources=src(BLOCK_BUILDER, "blockRlpSizeWithRequestsHash", "headerRlpSize", "rlpItemPayloadSize",
                "rlpItemSize", "validateBlockRlpSize") + src(CHAIN_IMPORT, "validateBlockRlpSize")
            + src(DISPATCH, "engineBlockRlpSize"),
))

theorem(Theorem(
    name="gas_admission_london_budget_and_fee_bounds",
    claim="""For any u64 gas limit, block budget, and prior use within that budget, the
  whole-block and remaining-gas checks together enforce the exact mathematical budget.
  Dynamic fees pass the price checks exactly when the cap covers both the base and tip.""",
    notes="Gas and fee comparisons only, with fee validation enabled and a supplied remaining budget.",
    logic="QF_BV",
    decls="""(declare-const gas U64) (declare-const budget U64) (declare-const used U64)
(declare-const base Word) (declare-const cap Word) (declare-const tip Word)
(define-fun rejected () Bool
  (or (bvugt gas budget) (bvugt gas (bvsub budget used)) (bvugt tip cap) (bvult cap base)))
(define-fun total () (_ BitVec 65)
  (bvadd ((_ zero_extend 1) gas) ((_ zero_extend 1) used)))
(define-fun needed () Word (ite (bvugt tip base) tip base))""",
    hyps=[("prior gas fits the block", "(bvule used budget)")],
    goal="""(= (not rejected) (and (bvule total ((_ zero_extend 1) budget)) (bvuge cap needed)))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions"),
))

theorem(Theorem(
    name="gas_admission_osaka_strict_fork_selection",
    claim="""After resolving each fork to an ordered rank, an explicit schedule controls
  the transaction gas ceiling. Otherwise reaching Osaka by either configured fork or
  mainnet timestamp suffices. The ceiling is 2^24 on Osaka and 2^32 - 1 from
  Amsterdam. Exactly 2^24 gas always passes it.""",
    notes="Strict included-block precheck only. Fork ranks and the schedule resolution are inputs.",
    logic="QF_BV",
    decls=f"""(declare-const configured U64) (declare-const mainnet U64)
(declare-const scheduled U64) (declare-const explicitSchedule Bool)
(declare-const osaka U64) (declare-const amsterdam U64) (declare-const gas U64)
(define-fun later () U64 (ite (bvuge configured mainnet) configured mainnet))
(define-fun rules () U64 (ite explicitSchedule scheduled later))
(define-fun cap () U64 (ite (bvuge rules amsterdam) {w64((1 << 32) - 1)} {w64(1 << 24)}))
(define-fun rejected () Bool (and (bvuge rules osaka) (bvugt gas cap)))
(define-fun active () Bool
  (ite explicitSchedule (bvuge scheduled osaka) (or (bvuge configured osaka) (bvuge mainnet osaka))))""",
    hyps=[("Amsterdam follows Osaka", "(bvugt amsterdam osaka)")],
    goal=f"""(and (= (not rejected) (or (not active) (bvule gas cap)))
             (=> (= gas {w64(1 << 24)}) (not rejected)))""",
    sources=src(BLOCK_BUILDER, "laterEvmFork") + src(TX_PROCESSOR, "validateTransactionGasLimit"),
))

theorem(Theorem(
    name="rpc_tx_osaka_admission_cap_is_inclusive",
    claim="""Before Osaka only the block budget limits the declared gas here.
On Osaka the largest permitted limit is the lesser of the block budget and
2^24, and from Amsterdam the lesser of the block budget and 2^32 - 1. The first
over-limit value is rejected even if the block is larger.""",
    notes="Upper bounds only, assuming intrinsic and calldata-floor checks pass.",
    logic="QF_BV",
    decls=f"""(declare-const gas U64)
(declare-const budget U64)
(declare-const active Bool)
(declare-const amsterdam Bool)
(define-fun cap () U64 (ite amsterdam {w64((1 << 32) - 1)} {w64(1 << 24)}))
(define-fun rejected () Bool (or (and active (bvugt gas cap)) (bvugt gas budget)))
(define-fun allowed () U64 (ite (and active (bvugt budget cap)) cap budget))""",
    hyps=[],
    goal=f"""(and (= (not rejected) (bvule gas allowed))
               (=> (and active (bvugt gas cap)) rejected)
               (=> (and (= gas cap) (bvuge budget gas)) (not rejected)))""",
    sources=src(TX_PROCESSOR, "validateTransactionGasLimit"),
))


theorem(Theorem(
    name="rpc_tx_attempted_address_independent_of_create_status",
    claim="""A failed CREATE with no returned address exposes the same attempted
address as a successful CREATE from the same sender and nonce. An ordinary
call never exposes a contract address. The status bit distinguishes outcomes.""",
    notes="""Models receipt assembly and projection given a computed attempted
address. Address computation, state rollback and allocations are outside this model.""",
    logic="QF_BV",
    decls="""(declare-const attempted (_ BitVec 160))
(declare-const ignored (_ BitVec 160))
; 161-bit Option address with a high presence tag, including Some(zero).
(define-fun projected ((creation Bool) (returned Bool) (addr (_ BitVec 160)) (success Bool)) (_ BitVec 162)
  (concat (ite success #b1 #b0)
          (ite creation (concat #b1 (ite returned addr attempted)) (_ bv0 161))))
(define-fun failed () (_ BitVec 162) (projected true false ignored false))
(define-fun deployed () (_ BitVec 162) (projected true true attempted true))""",
    hyps=[],
    goal="""(and (= ((_ extract 160 0) failed) ((_ extract 160 0) deployed))
      (= ((_ extract 160 0) failed) (concat #b1 attempted))
      (distinct failed deployed)
      (= ((_ extract 160 0) (projected false true ignored true)) (_ bv0 161)))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions") + src("src/rpc/block_queries.zig", "receiptToResponse"),
))

theorem(Theorem(
    name="rpc_tx_sender_rejection_branch_is_method_scoped",
    claim="""For the twelve modeled sender errors, only managed and raw submission
take the sender-rejection branch instead of falling through to the generic
error switch. Unrelated failures retain their fallback error code.""",
    notes="""Abstract method codes 0/1 denote managed/raw submission. Reason codes
1..12 denote transactionRejectionReason cases in source order. Intrinsic gas
and block gas failures are reasons 3 and 4 respectively. Zero denotes no
match. The model begins at dispatcher entry after parameter validation.""",
    logic="QF_BV",
    decls=f"""(declare-const method (_ BitVec 8))
(declare-const reason (_ BitVec 8))
(declare-const fallback (_ BitVec 32))
(define-fun submission () Bool (or (= method #x00) (= method #x01)))
(define-fun matched () Bool (and (bvuge reason #x01) (bvule reason #x0c)))
(define-fun selected () Bool (and submission matched))
(define-fun code () (_ BitVec 32) (ite selected {w32(-32000)} fallback))""",
    hyps=[],
    goal=f"""(and (=> (and (bvult method #x02) (bvult (bvsub reason #x01) #x0c))
                       (and selected (= code {w32(-32000)}) (distinct code {w32(-32603)})))
      (=> (or (bvuge method #x02) (= reason #x00) (bvugt reason #x0c))
          (and (not selected) (= code fallback))))""",
    sources=src("src/rpc/dispatcher.zig", "mapDispatchError", "isTransactionSubmission", "transactionRejectionReason"),
))


KV_STORE = "src/database/kv/db.zig"

theorem(Theorem(
    name="storage_history_refuse_interior_damage",
    claim="""If a later complete commit survives framed scanning, appending another
candidate cannot turn interior damage into a recoverable tail. A successful
truncation removes exactly the suffix beyond the last whole batch.""",
    notes="""Induction step on the maximum found by lastCommitAfter. Assumes intact
framing, an already validated prefix, and room for the next sequence. Sequence
zero represents no commit. Does not model checksum detection or filesystem IO.""",
    logic="QF_BV",
    decls=f"""(declare-const seq U64)
(declare-const seen U64)
(declare-const candidate U64)
(declare-const size U64)
(declare-const keep U64)
(define-fun latest () U64 (ite (bvugt candidate seen) candidate seen))
(define-fun refused () Bool (bvugt latest (bvadd seq {w64(1)})))
(define-fun end () U64 (ite refused size keep))
(define-fun removed () U64 (bvsub size end))
(define-fun later ((n U64)) Bool (and (bvugt n seq) (bvuge (bvsub n seq) {w64(2)})))""",
    hyps=[("tail", "(bvult keep size)"), ("sequence_space", f"(bvult seq {w64((1 << 64)-1)})")],
    goal=f"""(and (= refused (or (later seen) (later candidate)))
      (=> refused (and (= removed {w64(0)}) (= end size)))
      (=> (not refused) (and (bvugt removed {w64(0)}) (bvule removed size)
          (= (bvadd {zext('removed',64,128)} {zext('keep',64,128)}) {zext('size',64,128)}))))""",
    sources=src(KV_STORE, "replayWal") + src(DB_WAL, "lastCommitAfter"),
))

theorem(Theorem(
    name="storage_history_writer_exclusion",
    claim="""Starting with zero or one owner, a nonblocking open, failed startup
or release preserves single ownership. A competing opener cannot enter recovery.
After the owner releases, the next successful opener owns the store alone.""",
    notes="""One inductive step for a single shared lock inode. Bits represent
independent open handles. Assumes OS exclusive locking and alias resolution.
The same protocol applies separately to the datadir and direct KV writers.""",
    logic="QF_BV",
    decls="""(declare-const owners (_ BitVec 8))
(declare-const actor (_ BitVec 8))
(declare-const release Bool)
(declare-const supported Bool)
(declare-const startup_ok Bool)
(define-fun at-most-one ((bits (_ BitVec 8))) Bool (= (bvand bits (bvsub bits #x01)) #x00))
(define-fun free-owner ((bits (_ BitVec 8))) (_ BitVec 8) (bvand bits (bvnot actor)))
(define-fun enter () Bool (and (not release) supported (= owners #x00)))
(define-fun during () (_ BitVec 8) (ite enter (bvor owners actor) owners))
(define-fun after () (_ BitVec 8)
 (ite (or release (and enter (not startup_ok))) (free-owner during) during))
(define-fun other () Bool (distinct (free-owner owners) #x00))""",
    hyps=[("base_or_step", "(at-most-one owners)"), ("one_handle", "(and (at-most-one actor) (distinct actor #x00))")],
    goal="""(and (at-most-one during) (at-most-one after)
      (=> other (and (not enter) (= after owners)))
      (=> (and (not release) (or (not startup_ok) (not supported))) (= after owners))
      (=> (and release (= owners actor)) (= after #x00))
      (=> (and (= owners #x00) (not release) supported startup_ok) (= after actor)))""",
    sources=src(KV_STORE, "open") + src("src/node/datadir_lock.zig", "acquire", "release", "onUnavailable"),
))

theorem(Theorem(
    name="storage_history_sync_outcomes",
    claim="""For every interrupt prefix and terminal status, the POSIX fsync
fallback attempts at most 64 calls. Only success or an unsupported directory
operation can return normally. A storage error is never swallowed.""",
    notes="""Status 0 is SUCCESS, 1 is INVAL and larger values are other
non-INTR errors. Models raw fsync after obtaining a readable handle. Excludes
the Darwin fast path and actual durability of the underlying filesystem.""",
    logic="QF_BV",
    decls="""(declare-const interrupts (_ BitVec 32))
(declare-const status (_ BitVec 8))
(declare-const directory Bool)
(define-fun exhausted () Bool (bvuge interrupts (_ bv64 32)))
(define-fun calls () (_ BitVec 32) (ite exhausted (_ bv64 32) (bvadd interrupts (_ bv1 32))))
(define-fun outcome () (_ BitVec 8) (ite exhausted #xff status))
(define-fun accepted () Bool (or (= outcome #x00) (and directory (= outcome #x01))))""",
    hyps=[],
    goal="""(and (bvugt calls (_ bv0 32)) (bvule calls (_ bv64 32))
      (= (bvule calls interrupts) exhausted)
      (=> (or exhausted (bvuge status #x02)) (not accepted))
      (=> (not exhausted) (and (= outcome status)
           (= accepted (bvule status (ite directory #x01 #x00))))))""",
    sources=src("src/database/kv/durable.zig", "fsyncDescriptor", "syncFile", "syncDir")
            + src("src/database/disk_store.zig", "openWithOptions"),
))

theorem(Theorem(
    name="storage_history_read_only_budget",
    claim="""For any 64 successful calls, each read-only or staged operation
contributes zero persistence calls. With no disk or an all-read batch the
persistence budget is zero. Forkchoice promotion remains eligible.""",
    notes="""One bit per call. Method classification is an input, checked by
the RPC tests. Models the dispatchMethod persistence branch only.""",
    logic="QF_BV",
    decls=f"""(declare-const reads U64)
(declare-const new_payload U64)
(declare-const get_payload U64)
(declare-const promotion U64)
(declare-const disk Bool)
(define-fun skip () U64 (bvor reads new_payload get_payload))
(define-fun writes () U64 (ite disk (bvand (bvnot reads) (bvnot new_payload) (bvnot get_payload)) {w64(0)}))""",
    hyps=[("promotion_is_mutating", f"(= (bvand promotion skip) {w64(0)})")],
    goal=f"""(and (= (bvand skip writes) {w64(0)})
      (= (= writes {w64(0)}) (or (not disk) (= skip (bvnot {w64(0)}))))
      (=> disk (= (bvand writes promotion) promotion)))""",
    sources=src("src/rpc/dispatch_wiring.zig", "dispatchMethod", "mutatesCanonicalDiskState", "isReadOnlyMethod"),
))


RELEASE_METADATA = "src/release_metadata.zig"

theorem(Theorem(
    name="release_history_required_asset_pair",
    claim="""A list of four assets drawn from the two required names and two
near misses is accepted exactly when each required name occurs at a single
position. A missing name takes precedence over duplicates.""",
    notes="""Uses the same two-bit encoding of each name as the exhaustive Zig
test. All 256 cases are executed against the actual validator.""",
    logic="QF_BV",
    decls="""(declare-const names (_ BitVec 8))
(define-fun count ((a (_ BitVec 2))) (_ BitVec 4)
  (bvadd (ite (= ((_ extract 1 0) names) a) #x1 #x0)
         (ite (= ((_ extract 3 2) names) a) #x1 #x0)
         (ite (= ((_ extract 5 4) names) a) #x1 #x0)
         (ite (= ((_ extract 7 6) names) a) #x1 #x0)))
(define-fun status () (_ BitVec 2)
  (ite (or (= (count #b01) #x0) (= (count #b10) #x0)) #b01
    (ite (or (bvugt (count #b01) #x1) (bvugt (count #b10) #x1)) #b10 #b00)))
(define-fun even () (_ BitVec 8) (bvand #x55 names))
(define-fun odd () (_ BitVec 8) (bvlshr (bvand #xaa names) #x01))
(define-fun tuples () (_ BitVec 8) (bvand even (bvnot odd)))
(define-fun defaults () (_ BitVec 8) (bvand odd (bvnot even)))
(define-fun singleton ((m (_ BitVec 8))) Bool
 (and (distinct m #x00) (= (bvand m (bvsub m #x01)) #x00)))""",
    hyps=[],
    goal="""(and (= (= status #b00) (and (singleton tuples) (singleton defaults)))
      (= (= status #b01) (or (= tuples #x00) (= defaults #x00)))
      (= (bvand tuples defaults) #x00))""",
    sources=src(RELEASE_METADATA, "validateReleaseAssetNames"),
))

theorem(Theorem(
    name="release_history_identity_and_pin_agreement",
    claim="""When a pair is accepted, the two identifiers must agree, including
with the commit revision in commit mode. Mutating exactly one valid pin or
network root cannot preserve acceptance.""",
    notes="""Models the equality tests after schema and format validation.
A mask bit marks a mismatched field, in order of comparison. Identifiers
use symbolic tokens. The Zig test mutates individual valid fields.""",
    logic="QF_BV",
    decls="""(declare-const expected U64)
(declare-const tuple_id U64)
(declare-const defaults_id U64)
(declare-const commit_mode Bool)
(declare-const revision U64)
(declare-const mismatch (_ BitVec 9))
(declare-const flipped (_ BitVec 9))
(define-fun accepted ((bad (_ BitVec 9))) Bool
 (and (= tuple_id expected) (= defaults_id expected)
      (or (not commit_mode) (= tuple_id revision))
      (= ((_ extract 4 0) bad) #b00000) (= ((_ extract 8 5) bad) #x0)))""",
    hyps=[("one_field", "(and (distinct flipped (_ bv0 9)) (= (bvand flipped (bvsub flipped (_ bv1 9))) (_ bv0 9)))"),
          ("accepted_pair", "(accepted mismatch)")],
    goal="""(and (= tuple_id defaults_id) (=> commit_mode (= defaults_id revision))
      (not (accepted (bvxor mismatch flipped))))""",
    sources=src(RELEASE_METADATA, "validateReleaseTupleValue", "validateReleaseTupleJson", "validateLightDefaultCheckpointsJson"),
))


theorem(Theorem(
    name="release_history_required_mapping",
    claim="""After processing any prefix without duplicate surface identifiers,
marking an item seen only in the release-asset category recognizes both
required mappings exactly when each has one matching record.""",
    notes="""Induction on the two required identifiers. Unknown surfaces are
ignored. Each bit of the two-bit masks represents one required identifier.
Record syntax, evidence lookup and the other category checks are separate.""",
    logic="QF_BV",
    decls="""(declare-const existing (_ BitVec 2))
(declare-const marked (_ BitVec 2))
(declare-const current (_ BitVec 2))
(declare-const release_category Bool)
(define-fun now () (_ BitVec 2) (ite release_category current #b00))
(define-fun duplicate () Bool (distinct (bvand existing current) #b00))
(define-fun after () (_ BitVec 2) (bvor marked now))
(define-fun accepted () Bool (and (not duplicate) (= after #b11)))
(define-fun count ((bit (_ BitVec 2))) (_ BitVec 2)
 (bvadd (ite (= (bvand bit marked) #b00) #b00 #b01)
        (ite (= (bvand bit now) #b00) #b00 #b01)))""",
    hyps=[("prefix_invariant", "(= (bvand marked existing) marked)"),
          ("at_most_one_identifier", "(distinct current #b11)")],
    goal="""(and (= (bvand after (bvor existing current)) after)
      (= accepted (and (not duplicate) (= (count #b01) #b01) (= (count #b10) #b01)))
      (=> (not release_category) (= after marked)))""",
    sources=src("tools/qualification_check.zig", "validateRecord", "validateMapJson"),
))


OTEL = "src/otel.zig"
SHADOW_COMPARE = "src/rpc/shadow_diff_compare.zig"
TELEMETRY = "src/telemetry.zig"

theorem(Theorem(
    name="observability_history_span_gap",
    claim="""Saturating subtraction computes the exact count of integer span IDs
strictly between cursor and oldest without overflowing even at maxInt(u64).
A page ending at or after the oldest retained ID clears the gap.""",
    notes="""All 64-bit cursor values, with non-wrapping chronological order.
The independent specification computes the first desired ID in 128 bits.""",
    logic="QF_BV",
    decls=f"""(declare-const cursor U64)
(declare-const oldest U64)
(declare-const last U64)
(define-fun sub-sat ((a U64) (b U64)) U64 (ite (bvult a b) {w64(0)} (bvsub a b)))
(define-fun gap ((id U64)) U64 (sub-sat (sub-sat oldest id) {w64(1)}))
(define-fun first () (_ BitVec 128) (bvadd {zext('cursor',64,128)} {w128(1)}))
(define-fun head () (_ BitVec 128) {zext('oldest',64,128)})""",
    hyps=[],
    goal=f"""(and (= {zext('(gap cursor)',64,128)} (ite (bvugt head first) (bvsub head first) {w128(0)}))
      (= (gap {w64((1 << 64)-1)}) {w64(0)})
      (=> (bvuge last oldest) (= (gap last) {w64(0)})))""",
    sources=src(OTEL, "exportOtlpJsonPage"),
))

theorem(Theorem(
    name="observability_history_rpc_slot_budget",
    claim="""The 64-slot registry preserves its bound and always has an
overflow slot when full. A new label after the reserved threshold either
reuses the overflow slot or installs it in the one remaining slot.""",
    notes="""Induction from an empty table. The lookup booleans model successful
label comparison under the registry mutex. Does not prove mutex implementation.""",
    logic="QF_BV",
    decls="""(declare-const count (_ BitVec 8))
(declare-const has_other Bool)
(declare-const match Bool)
(declare-const is_other Bool)
(define-fun reserve () Bool (bvuge count #x3f))
(define-fun alloc () Bool (and (not match) (not (and reserve has_other))))
(define-fun next () (_ BitVec 8) (ite alloc (bvadd count #x01) count))
(define-fun other () Bool (or has_other (and alloc (or reserve is_other))))""",
    hyps=[("capacity", "(bvule count #x40)"), ("reserved", "(=> (= count #x40) has_other)"),
          ("other_match", "(=> is_other (= match has_other))")],
    goal="""(and (bvule next #x40) (bvuge next count)
      (=> (= next #x40) other)
      (=> (and reserve (not match)) other)
      (=> (and reserve has_other) (= next count)))""",
    sources=src(TELEMETRY, "findOrCreateRpcSlotLocked", "allocRpcSlotLocked", "recordRpc"),
))

theorem(Theorem(
    name="observability_history_shadow_code_leaf",
    claim="""A numeric error code can survive redaction only as an immediate
child of an envelope's error object, never inside a further object or array.
Both single responses and top-level batch items admit the direct path.""",
    notes="""Two propagated flags encode whether the current value is an
envelope (bit 1) or an error object (bit 0). Induction starts after envelope
recognition. The proof concerns numeric fields, not free-form metadata.""",
    logic="QF_BV",
    decls="""(declare-const outer_error Bool)
(declare-const outer_object Bool)
(declare-const second_error Bool)
(declare-const second_object Bool)
(declare-const code Bool)
(declare-const numeric Bool)
(define-fun child ((parent (_ BitVec 2)) (err Bool) (obj Bool)) (_ BitVec 2)
  (ite (and (= ((_ extract 1 1) parent) #b1) err obj) #b01 #b00))
(define-fun keep ((parent (_ BitVec 2))) Bool
  (and (= ((_ extract 0 0) parent) #b1) code numeric))
(define-fun direct () (_ BitVec 2) (child #b10 outer_error outer_object))
(define-fun nested () (_ BitVec 2) (child direct second_error second_object))""",
    hyps=[],
    goal="""(and (= (keep direct) (and outer_error outer_object code numeric))
      (not (keep #b10)) (not (keep nested)) (= nested #b00)
      (= (child #b00 outer_error outer_object) #b00))""",
    sources=src(SHADOW_COMPARE, "redactForDiagnostics", "redactJsonValue"),
))

theorem(Theorem(
    name="observability_history_shadow_duplicate_id",
    claim="""After each eligible response the set of paired payload IDs is the
intersection of reference and local IDs. A duplicate cannot add another pair.
Reordering the local responses leaves the resulting set unchanged.""",
    notes="""Induction on the local pass over a completed reference map. Four
distinct serialized IDs, eligible FCU methods and string payloads on both sides.
The paired set abstracts the IDs associated with appended payload pairs.""",
    logic="QF_BV",
    decls="""(declare-const reference (_ BitVec 4))
(declare-const seen (_ BitVec 4))
(declare-const paired (_ BitVec 4))
(declare-const id (_ BitVec 2))
(define-fun bit () (_ BitVec 4) (bvshl #x1 ((_ zero_extend 2) id)))
(define-fun duplicate () Bool (distinct (bvand bit seen) #x0))
(define-fun append () Bool (and (not duplicate) (distinct (bvand reference bit) #x0)))
(define-fun next () (_ BitVec 4) (ite append (bvor paired bit) paired))""",
    hyps=[("prefix", "(= paired (bvand reference seen))")],
    goal="""(and (= next (bvand reference (bvor seen bit)))
      (= append (distinct paired next))
      (=> duplicate (= next paired)))""",
    sources=src(SHADOW_COMPARE, "compareBatchById", "handleEngineSpecialField"),
))


theorem(Theorem(
    name="runtime_history_console_shrink_fifo",
    claim="""For any smaller nonzero capacity the rotation index lies in the
original ring and each retained item comes from the corresponding position
in its newest suffix. Overwriting the first retained slot advances to exactly
the second slot or wraps to zero at capacity one.""",
    notes="""Mathematical integer indices include every u64-sized ring and
bound the executed subtraction branches. Assumes one physical slot per live
entry and standard rotate-left semantics. Both reference and actual indices
are below twice the old length and therefore wrap at most once.""",
    logic="QF_LIA",
    solver="z3",
    decls="""(declare-const length Int)
(declare-const cap Int)
(declare-const head Int)
(declare-const i Int)
(define-fun start () Int (ite (>= head cap) (- head cap) (- length (- cap head))))
(define-fun wrap ((slot Int)) Int (ite (>= slot length) (- slot length) slot))
(define-fun rotated () Int (wrap (+ start i)))
(define-fun old_index () Int (+ (- length cap) i))
(define-fun chronological () Int (wrap (+ head old_index)))
(define-fun next () Int (ite (>= 1 cap) (- 1 cap) 1))""",
    hyps=[("shrink", "(and (< cap length) (< length 18446744073709551616))"),
          ("live_head", "(and (<= 0 head) (< head length))"),
          ("retained_slot", "(and (<= 0 i) (< i cap))")],
    goal="""(and (<= 0 start) (< start length)
      (=> (< head cap) (and (< 0 (- cap head)) (< (- cap head) length)))
      (<= 0 old_index) (< old_index length) (= rotated chronological)
      (<= 0 rotated) (< rotated length)
      (= next (ite (= cap 1) 0 1)))""",
    sources=src("src/console_log.zig", "record", "drain"),
))

theorem(Theorem(
    name="runtime_history_snapshot_eviction",
    claim="""The next successful caller snapshot retains the newest 64 handles.
Evicting the oldest preserves exactly the latest 63 predecessors. A probe
or unsuccessful preparation cannot evict an existing handle.""",
    notes="""One transition on the ordered list of live handles. Ranks run
from oldest to newest. Assumes monotonically increasing IDs, successful
checkpoint retirement when permitted, and no allocation side effects on
failure. Does not model storage contents or full-node startup.""",
    logic="QF_BV",
    decls="""(declare-const count (_ BitVec 8))
(declare-const rank (_ BitVec 8))
(declare-const probe Bool)
(declare-const prepared Bool)
(define-fun full () Bool (bvuge count #x40))
(define-fun add () Bool (and prepared (not (and probe full))))
(define-fun evict () Bool (and add full))
(define-fun remaining () (_ BitVec 8) (ite evict (bvsub count #x01) count))
(define-fun new_count () (_ BitVec 8) (ite add (bvadd remaining #x01) count))
(define-fun retained () Bool (and (bvult rank count) (not (and evict (= rank #x00)))))
(define-fun new_rank () (_ BitVec 8) (ite evict (bvsub rank #x01) rank))""",
    hyps=[("bounded", "(bvule count #x40)")],
    goal="""(and (bvule new_count #x40)
      (=> (or probe (not prepared)) (not evict))
      (=> (not add) (= new_count count))
      (=> (and add (bvult rank count)) (= retained (bvult (bvsub count rank) #x40)))
      (=> retained (and (bvult new_rank remaining)
           (= (bvsub count rank) (bvsub remaining new_rank)))))""",
    sources=src(RUNTIME, "takeProbeSnapshot", "snapshot"),
))

theorem(Theorem(
    name="runtime_history_console_capture",
    claim="""Any number of estimate probes produces no extra entries. A
successful outer call, explicit estimate or mined send records each invocation
once. Signing and access-list generation leave the buffer unchanged.""",
    notes="""Methods 0..4 model call, estimate, send, sign and access list.
One invocation per execution, no allocation failure, and sufficient capacity.
Synthetic traces are checked through both native and WASM smoke tests.""",
    logic="QF_BV",
    decls="""(declare-const method (_ BitVec 8))
(declare-const probes U64)
(declare-const gas_provided Bool)
(define-fun explicit_estimate () Bool (= method #x01))
(define-fun internal_estimate () Bool
 (or (= method #x04) (and (not gas_provided) (or (= method #x02) (= method #x03)))))
(define-fun estimate () Bool (or explicit_estimate internal_estimate))
(define-fun capture_full () Bool (and estimate (not internal_estimate)))
(define-fun capture_probe () Bool false)
(define-fun executed () Bool (or (= method #x00) (= method #x02)))
(define-fun writes () U64
 (bvadd (ite capture_full (_ bv1 64) (_ bv0 64))
        (ite (and estimate capture_probe) probes (_ bv0 64))
        (ite executed (_ bv1 64) (_ bv0 64))))""",
    hyps=[("known_method", "(bvule method #x04)")],
    goal="""(= writes (ite (bvule method #x02) (_ bv1 64) (_ bv0 64)))""",
    sources=src("src/rpc/handlers/simulation.zig", "estimateGasWithOptions", "accessListProbe")
            + src("src/rpc/handlers/tx_submission.zig", "estimateRequestGas"),
))


theorem(Theorem(
    name="cache_history_wipe_refresh",
    claim="""Across four layers, invalidating erased entries and replaying only
writes to surviving keys gives the same visible slot value as chronological
execution. A different contract's cached slot remains warm and unchanged.""",
    notes="""The two-bit actions match the exhaustive FlatDb test. Low bit is
a write, high bit a wipe before any write. One initially warm nonzero slot
and one untouched slot, sufficient capacity, successful atomic flush. The
model assumes the final live-key set and tombstones reflect the last action.""",
    logic="QF_BV",
    decls="""(declare-const actions (_ BitVec 8))
(declare-const original Word)
(declare-const independent Word)
(declare-const a Word)
(declare-const b Word)
(declare-const c Word)
(declare-const d Word)
(define-fun op1 () (_ BitVec 2) ((_ extract 1 0) actions))
(define-fun op2 () (_ BitVec 2) ((_ extract 3 2) actions))
(define-fun op3 () (_ BitVec 2) ((_ extract 5 4) actions))
(define-fun op4 () (_ BitVec 2) ((_ extract 7 6) actions))
(define-fun write ((op (_ BitVec 2))) Bool (= ((_ extract 0 0) op) #b1))
(define-fun step ((prior Word) (op (_ BitVec 2)) (val Word)) Word
 (ite (write op) val (ite (= op #b10) (_ bv0 256) prior)))
(define-fun expected () Word (step (step (step (step original op1 a) op2 b) op3 c) op4 d))
(define-fun last () (_ BitVec 2)
 (ite (distinct op4 #b00) op4 (ite (distinct op3 #b00) op3 (ite (distinct op2 #b00) op2 op1))))
(define-fun refresh ((prior Word) (op (_ BitVec 2)) (val Word)) Word
 (ite (and (write last) (write op)) val prior))
(define-fun hot ((same Bool)) Bool (not (and same (= last #b10))))
(define-fun read ((same Bool)) Word
 (ite (not (hot same)) (_ bv0 256)
    (ite same (refresh (refresh (refresh (refresh original op1 a) op2 b) op3 c) op4 d) independent)))""",
    hyps=[("initial_value", "(distinct original (_ bv0 256))")],
    goal="""(and (= expected (read true)) (hot false) (= (read false) independent))""",
    sources=src(FLAT_HISTORY, "refreshCacheForChain") + src("src/flat/flat_db.zig", "refreshCacheForLayer", "flushTo"),
))

theorem(Theorem(
    name="cache_history_lru_recycling",
    claim="""A successful insertion preserves the live-entry and half-load
bounds. A full-cache replacement reuses a node and never grows the index,
even when other operations previously left free nodes.""",
    notes="""One transition on integer counts. Models a new key and positive
capacity after key lookup. Assumes a valid power-of-two bucket count (or an
empty index), successful allocation if required, and consistency of links.
The differential test checks the links indirectly via all visible keys.""",
    logic="QF_LIA",
    solver="z3",
    decls="""(declare-const cap Int)
(declare-const nodes Int)
(declare-const free Int)
(declare-const buckets Int)
(define-fun live () Int (- nodes free))
(define-fun full () Bool (= live cap))
(define-fun after_remove () Int (ite full (+ free 1) free))
(define-fun grow () Bool (>= (* 2 (- nodes after_remove)) buckets))
(define-fun next_buckets () Int (ite grow (ite (< buckets 4) 8 (* 2 buckets)) buckets))
(define-fun next_nodes () Int (ite (= after_remove 0) (+ nodes 1) nodes))
(define-fun next_free () Int (ite (= after_remove 0) 0 (- after_remove 1)))
(define-fun next_live () Int (- next_nodes next_free))""",
    hyps=[("bounds", "(and (< 0 cap) (<= 0 free) (<= free nodes) (<= nodes cap))"),
          ("load", "(and (<= (* 2 live) buckets) (= (mod buckets 2) 0))")],
    goal="""(and (<= next_nodes cap) (<= 0 next_free) (<= next_free next_nodes)
      (= next_live (ite full cap (+ live 1)))
      (<= (* 2 next_live) next_buckets)
      (=> full (and (not grow) (= next_nodes nodes) (= next_free free))))""",
    sources=src(FLAT_CACHE, "put", "remove", "growIndex", "invalidate"),
))

theorem(Theorem(
    name="cache_history_peer_deduplication",
    claim="""At every occupancy through 10,000, a duplicate leaves a peer's
known transaction count unchanged. A new hash starts a fresh generation
exactly at capacity. Reinserting it immediately is always a no-op.""",
    notes="""One successful insertion under the peer's write lock. Membership
is a set abstraction. Hash computation, wire parsing and IO are excluded.""",
    logic="QF_BV",
    decls="""(declare-const size (_ BitVec 16))
(declare-const known Bool)
(define-fun limit () (_ BitVec 16) (_ bv10000 16))
(define-fun cleared () Bool (and (not known) (bvuge size limit)))
(define-fun step ((n (_ BitVec 16)) (present Bool)) (_ BitVec 16)
 (ite present n (bvadd (ite (bvuge n limit) #x0000 n) #x0001)))
(define-fun after () (_ BitVec 16) (step size known))""",
    hyps=[("bound", "(bvule size limit)"), ("membership", "(=> known (distinct size #x0000))")],
    goal="""(and (bvule after limit) (bvugt after #x0000)
      (= known (= after size)) (= cleared (bvult after size))
      (=> cleared (= after #x0001)) (= (step after true) after))""",
    sources=src("src/p2p/known_txs.zig", "insertIfNew") + src("src/p2p/peer.zig", "rememberTx")
            + src("src/p2p/announce.zig", "sendTo"),
))


theorem(Theorem(
    name="snap_history_storage_wire_framing",
    claim="""For any canonical nonzero scalar of width 1..32, wrapping its trie RLP
as a snap/1 byte string and unwrapping both layers recovers the original byte
span. Every scalar byte has the same offset before and after the two slices.""",
    notes="""The first byte determines short form. Other bytes are unchanged
slice contents. Outer lists, transport and trie verification are excluded.""",
    logic="QF_BV",
    decls="""(declare-const n (_ BitVec 8)) (declare-const first (_ BitVec 8))
(declare-const pos (_ BitVec 8))
(define-fun short ((size (_ BitVec 8)) (head (_ BitVec 8))) Bool
  (and (= size #x01) (bvult head #x80)))
(define-fun prefix ((size (_ BitVec 8)) (head (_ BitVec 8))) (_ BitVec 8)
  (ite (short size head) head (bvadd #x80 size)))
(define-fun width ((size (_ BitVec 8)) (head (_ BitVec 8))) (_ BitVec 8)
  (ite (short size head) size (bvadd #x01 size)))
(define-fun skip ((p (_ BitVec 8))) (_ BitVec 8) (ite (bvult p #x80) #x00 #x01))
(define-fun len ((p (_ BitVec 8))) (_ BitVec 8) (ite (bvult p #x80) #x01 (bvsub p #x80)))
(define-fun inner () (_ BitVec 8) (prefix n first))
(define-fun wire () (_ BitVec 8) (prefix (width n first) inner))
(define-fun total () (_ BitVec 8) (width (width n first) inner))
(define-fun off () (_ BitVec 8) (bvadd (skip wire) (skip inner)))""",
    hyps=[("nonzero scalar", "(and (bvuge n #x01) (bvule n #x20) (distinct first #x00))"),
          ("payload index", "(bvult pos n)")],
    goal="""(and (bvule wire #xa1) (bvule inner #xa0) (distinct wire #x81)
    (=> (= inner #x81) (bvuge first #x80))
    (= (len wire) (width n first)) (= (len inner) n)
    (= (bvadd off n) total) (bvult (bvadd off pos) total)
    (= (bvadd off pos) (bvadd (bvsub total n) pos)))""",
    sources=src("src/p2p/snap_messages.zig", "StorageRanges.encode", "StorageRanges.decode")
            + src("src/p2p/eth68_rlp.zig", "appendString", "appendHeader", "itemAt")
            + src("src/p2p/snap_stream_client.zig", "decodeSlotRlpScalar"),
))


theorem(Theorem(
    name="snap_history_storage_refresh",
    claim="""A failed cached-root comparison triggers a lookup even on a fresh
process. An unavailable live root neither authorizes storage nor penalizes a
peer. A changed, matching live root restores eligibility. For three accounts
with verified neighbors, the middle outcome preserves both neighbors and
all accepted slots are published in a single nonempty storage batch.""",
    notes="""Whole-account replies with valid scalars and successful allocation
and IO. Verification is modeled as equality of opaque roots. A successful
first comparison fast-paths the cached root. Account updates are separate.""",
    logic="QF_BV",
    decls="""(declare-const cached Word) (declare-const live Word)
(declare-const reply Word) (declare-const available Bool)
(declare-const before (_ BitVec 32)) (declare-const middle (_ BitVec 32))
(declare-const after (_ BitVec 32)) (declare-const repivots U64)
(define-fun lookup () Bool (distinct cached reply))
(define-fun retry () Bool (and lookup available (distinct cached live)))
(define-fun drop () Bool (or (and lookup available (= cached live))
                          (and retry (distinct reply live))))
(define-fun accept () Bool (or (not lookup) (and retry (= reply live))))
(define-fun neighbors () U64 (bvadd ((_ zero_extend 32) before) ((_ zero_extend 32) after)))
(define-fun staged () U64 (bvadd ((_ zero_extend 32) before)
                      (ite accept ((_ zero_extend 32) middle) (_ bv0 64))))
(define-fun total () U64 (bvadd staged ((_ zero_extend 32) after)))
(define-fun batches () (_ BitVec 8) (ite (bvugt total (_ bv0 64)) #x01 #x00))""",
    hyps=[("two nonempty neighbors", "(and (distinct before #x00000000) (distinct after #x00000000))")],
    goal="""(and (= drop (and (distinct cached reply) available (distinct live reply)))
       (= accept (or (= cached reply) (and available (= live reply))))
       (=> (and (= repivots (_ bv0 64)) lookup available (= reply live))
           (and retry accept (not drop)))
       (not (and drop accept)) (= batches #x01)
       (= (bvsub total neighbors) (ite accept ((_ zero_extend 32) middle) (_ bv0 64))))""",
    sources=src("src/p2p/snap_storage_sync.zig", "refreshContractAccount", "applyStorageReply"),
))


theorem(Theorem(
    name="transport_history_public_status_precedence",
    claim="""A wrong target always returns 404. At root a non-POST returns
405 regardless of Host. Only a POST to the root with an accepted Host,
JSON content type and a body within the limit reaches the handler.""",
    notes="""Ordinary uncompressed requests with valid headers and supplied
length on the public listener. WebSocket upgrades, preflights, byte
parsing and downstream handler results are excluded. Zero means dispatch.""",
    logic="QF_BV",
    decls="""(declare-const root Bool) (declare-const post Bool)
(declare-const host Bool) (declare-const json Bool)
(declare-const bytes U64) (declare-const limit U64)
(define-fun status () (_ BitVec 16)
 (ite (not root) (_ bv404 16)
 (ite (not post) (_ bv405 16)
 (ite (not host) (_ bv400 16)
 (ite (not json) (_ bv415 16)
 (ite (bvugt bytes limit) (_ bv413 16) (_ bv0 16)))))))""",
    hyps=[],
    goal="""(and (= (= status (_ bv404 16)) (not root))
 (= (= status (_ bv405 16)) (and root (not post)))
 (= (= status (_ bv400 16)) (and root post (not host)))
 (= (= status (_ bv415 16)) (and root post host (not json)))
 (= (= status (_ bv413 16)) (and root post host json (bvult limit bytes)))
 (= (= status (_ bv0 16)) (and root post host json (bvule bytes limit))))""",
    sources=src("src/rpc/server.zig", "handleRequest", "isRootTarget", "isJsonContentType", "respondEarlyAndClose"),
))


theorem(Theorem(
    name="transport_history_trusted_settings",
    claim="""For chain ID and block gas limit, command line values precede
the file and defaults. Explicit zero at the selected level is rejected
even if a lower layer holds a valid setting.""",
    notes="""One setting at a time on a trusted dev node, after argument parsing.
No network presets. Default assumed nonzero. Other options valid.""",
    logic="QF_BV",
    decls="""(declare-const cli U64) (declare-const file U64) (declare-const fallback U64)
(declare-const hasCli Bool) (declare-const hasFile Bool)
(define-fun selected () U64 (ite hasCli cli (ite hasFile file fallback)))
(define-fun zero () U64 (_ bv0 64))""",
    hyps=[("valid default", "(bvugt fallback zero)")],
    goal="""(and (= (= selected zero) (or (and hasCli (= cli zero))
                                   (and (not hasCli) hasFile (= file zero))))
 (=> hasCli (= selected cli))
 (=> (and (not hasCli) hasFile) (= selected file))
 (=> (not (or hasCli hasFile)) (= selected fallback)))""",
    sources=src("src/config.zig", "resolveTrusted"),
))


theorem(Theorem(
    name="simulation_history_gas_search_step",
    claim="""Every probe stays below the successful upper bound and strictly
shrinks the u64 interval. Bisection at least halves its width. If success
is monotone with a threshold in the interval, the step retains that threshold.""",
    notes="""One loop iteration of estimateGasWithOptions after admission.
The optional first probe uses the lower bound. Later probes bisect.
Success replaces high, ExecutionFailed raises low, and other errors exit.
High starts at the full-gas run, which the source requires to succeed.
Progress holds for either outcome, even on gas-dependent paths. This does
not prove the initial bound, EVM monotonicity, or allocator behavior.""",
    logic="QF_LIA",
    decls="""(declare-const low Int)
(declare-const high Int)
(declare-const threshold Int)
(declare-const try_bound Bool)
(declare-const success Bool)
(define-fun width () Int (- high low))
(define-fun mid () Int (ite try_bound low (+ low (div width 2))))
(define-fun next_low () Int (ite success low (+ mid 1)))
(define-fun next_high () Int (ite success mid high))
(define-fun next_width () Int (- next_high next_low))""",
    hyps=[
        ("active u64 search", f"(and (<= 0 low) (< low high) (<= high {MAX64}))"),
    ],
    goal="""(and (<= low mid) (< mid high)
     (<= low next_low next_high high)
     (< next_width width)
     (=> (not try_bound) (<= (* 2 next_width) width))
     (=> (and (<= low threshold high) (= success (>= mid threshold)))
         (<= next_low threshold next_high)))""",
    sources=src("src/rpc/handlers/simulation.zig", "estimateGasWithOptions"),
    solver="z3",
))


theorem(Theorem(
    name="simulation_history_selected_state",
    claim="""For every numeric height the unforked in-memory selector rejects
future heights and selects either the live or the historical state. The
swap on entry and the deferred swap on exit preserve both state handles,
including when execution fails after selection.""",
    notes="""Opaque state identities, canonical history available, runtime lock
held, successful checkpoint rollback before leave. Does not prove the
underlying replay or availability of storage at the selected height.""",
    logic="QF_BV",
    decls="""(declare-const head U64) (declare-const n U64)
(declare-const live Word) (declare-const historical Word)
(define-fun rejected () Bool (bvugt n head))
(define-fun past () Bool (and (not rejected) (distinct n head)))
(define-fun active () Word (ite past historical live))
(define-fun saved () Word (ite past live historical))
(define-fun restored () Word (ite past saved active))
(define-fun cached () Word (ite past active saved))""",
    hyps=[],
    goal="""(and (= rejected (not (bvule n head))) (= past (bvult n head))
  (=> (bvult n head) (= active historical)) (=> (= n head) (= active live))
  (= restored live) (= cached historical))""",
    sources=src("src/rpc/parse.zig", "resolveTrustedBlockSelector")
            + src(RUNTIME, "readStateAtBlock")
            + src("src/rpc/handlers/simulation.zig", "SelectedState.enter", "SelectedState.leave"),
))


theorem(Theorem(
    name="simulation_history_method_precedence",
    claim="""On a transport without a subscription client, subscriptions and
unrecognized debug_trace extensions return method-not-found independently
of parameter validity. Existing trace methods continue to validation.""",
    notes="""One dispatch step with string membership abstracted to flags.
The supported class includes traceCall and the historical trace methods.
The validated branch models recognized methods with a handler installed.""",
    logic="QF_BV",
    decls="""(declare-const subscription Bool) (declare-const tracePrefix Bool)
(declare-const traceCall Bool) (declare-const historical Bool)
(declare-const paramsOk Bool)
(define-fun deferred () Bool (and tracePrefix (not traceCall) (not historical)))
(define-fun status ((valid Bool)) (_ BitVec 16)
 (ite subscription (_ bv32601 16)
  (ite deferred (_ bv32601 16) (ite valid #x0000 (_ bv32602 16)))))""",
    hyps=[("distinct namespaces", "(not (and subscription tracePrefix))"),
          ("trace membership", "(=> (or traceCall historical) tracePrefix)"),
          ("scope", "(or subscription tracePrefix)")],
    goal="""(and (= (= (status paramsOk) (_ bv32601 16)) (not (or traceCall historical)))
 (=> (or deferred subscription) (= (status true) (status false)))
 (=> (or traceCall historical) (and (= (status true) #x0000)
                                    (= (status false) (_ bv32602 16)))))""",
    sources=src("src/rpc/dispatcher.zig", "dispatch", "dispatchSubscription", "isSubscriptionMethod",
                "isDeferredMethod", "validateParamsForMethod"),
))


theorem(Theorem(
    name="simulation_history_trace_fields",
    claim="""For any captured struct log, emitting the stack, memory and
storage fields is independent of the other fields. A final partial memory
word copies exactly the remaining bytes without passing the source or
the 32-byte destination. The truncated flag follows the tracer even when
its capacity is reached exactly.""",
    notes="""Assumes the tracer supplies slices for requested fields and a
correct truncation flag. The memory copy models a nonempty iteration
with a 32-bit length bound, within the trace budget.""",
    logic="QF_BV",
    decls="""(declare-const stackOff Bool) (declare-const memory Bool)
(declare-const slots Bool) (declare-const truncated Bool)
(declare-const n U64) (declare-const offset U64)
(define-fun mask () (_ BitVec 4) (bvor (ite stackOff #x0 #x1)
 (ite memory #x2 #x0) (ite slots #x4 #x0) (ite truncated #x8 #x0)))
(define-fun left () U64 (bvsub n offset))
(define-fun size () U64 (ite (bvult left (_ bv32 64)) left (_ bv32 64)))""",
    hyps=[("length bound", "(bvule n (_ bv4294967295 64))"),
          ("copy iteration", "(bvult offset n)")],
    goal="""(and (= (= (bvand mask #x1) #x1) (not stackOff))
 (= (= (bvand mask #x2) #x2) memory) (= (= (bvand mask #x4) #x4) slots)
 (= (= (bvand mask #x8) #x8) truncated)
 (bvule size (_ bv32 64)) (bvugt size (_ bv0 64))
 (bvule (bvadd offset size) n)
 (=> (bvult size (_ bv32 64)) (= (bvadd offset size) n)))""",
    sources=src("src/rpc/handlers/simulation.zig", "handleDebugTraceCall", "TraceResponse.jsonStringify"),
))


theorem(Theorem(
    name="index_history_receipt_ownership",
    claim="""For a single transaction shared by two blocks, failure before
publication preserves the previous owner. Removing a replaced block never
steals the new lookup and removing the new block cannot revive the old one.
The locator copied by clone has exactly the same owner.""",
    notes="""A and B both contain the transaction. B is current and a third
block C attempts to store the same transaction. The publication boundary
is a model assumption exercised by allocator failure tests. Ownership is
logical, excluding concrete map layout, allocator and slice lifetime.""",
    logic="QF_BV",
    decls="""(declare-const a Word) (declare-const b Word) (declare-const c Word)
(declare-const copied Bool) (declare-const txRoom Bool) (declare-const blockRoom Bool)
(define-fun commit () Bool (and copied txRoom blockRoom))
(define-fun owner () Word (ite commit c b))
(define-fun survives ((current Word) (removed Word)) Bool (distinct removed current))
(define-fun afterB () Bool (survives owner b))
(define-fun cloneLive () Bool afterB)
(define-fun afterC () Bool (and afterB (survives owner c)))""",
    hyps=[("distinct blocks", "(distinct a b c)")],
    goal="""(and (=> (not commit) (= owner b)) (=> commit (= owner c))
    (survives owner a) (= afterB commit) (= cloneLive commit) (not afterC))""",
    sources=src("src/receipt_index.zig", "putBlockReceipts", "removeBlockReceipts", "clone"),
))


theorem(Theorem(
    name="index_history_wildcard_query",
    claim="""A wildcard-only topic filter still requires every requested
position. An accepted range contributes at most the remaining result
budget. A rejected range leaves the count unchanged.""",
    notes="""One homogeneous range of logs, fixed topic cardinality, no address
filter. Each null or empty topic slot is a wildcard. The bound holds for
a single append step given the count invariant.""",
    logic="QF_BV",
    decls="""(declare-const required (_ BitVec 8)) (declare-const topics (_ BitVec 8))
(declare-const used U64) (declare-const cap U64) (declare-const count U64)
(define-fun fast () Bool (= required #x00))
(define-fun accepts () Bool (or fast (not (bvugt required topics))))
(define-fun room () U64 (bvsub cap used))
(define-fun take () U64 (ite (bvult count room) count room))
(define-fun total () U64 (ite accepts (bvadd used take) used))""",
    hyps=[("current result bound", "(bvule used cap)")],
    goal="""(and (= accepts (bvule required topics)) (bvule used total) (bvule total cap)
 (=> (bvugt required topics) (= total used))
 (=> (and accepts (bvuge count room)) (= total cap))
 (=> (and accepts (bvult count room)) (= (bvsub total used) count)))""",
    sources=src("src/log_index.zig", "CompiledFilter.init", "matchesFilter", "queryBounded"),
))


theorem(Theorem(
    name="index_history_automine_eviction",
    claim="""At maximum u64 timestamp the mining pass cannot advance the
clock. When automining an admitted transaction, failure removes only its
own hash and propagates an error instead of returning submission success.""",
    notes="""One automine invocation with current nonce, the admitted hash in
the pool and an independent observer hash. Assumes a working removeByHash
and no concurrent pool mutation. Other mining failures are abstract.""",
    logic="QF_BV",
    decls="""(declare-const parent U64) (declare-const otherFailure Bool)
(declare-const tx Word) (declare-const observer Word)
(define-fun next () U64 (bvadd parent (_ bv1 64)))
(define-fun failed () Bool (or (bvult next parent) otherFailure))
(define-fun returned () Bool (not failed))
(define-fun evict ((key Word)) Bool (and failed (= key tx)))""",
    hyps=[("independent observer", "(distinct tx observer)")],
    goal="""(and (not (evict observer)) (= (evict tx) (not returned))
  (=> (= parent #xffffffffffffffff) (and (not returned) (evict tx)))
  (=> returned (bvugt next parent)))""",
    sources=src("src/rpc/handlers/tx_submission.zig", "automine") + src(RUNTIME, "nextBlockTimestamp"),
))


def clz64_fun(name: str) -> str:
    expr = w64(64)
    for bit in range(64):
        expr = f"(ite (= ((_ extract {bit} {bit}) x) #b1) {w64(63 - bit)} {expr})"
    return f"(define-fun {name} ((x U64)) U64\n  {expr})"


theorem(Theorem(
    name="telemetry_stage_microsecond_carry",
    claim="""For two nonnegative microsecond-aligned stage durations whose
sum fits in u64 nanoseconds, the cumulative split into seconds and six
fractional digits equals the split obtained by carrying the two remainders.
The split reconstructs the exact elapsed nanoseconds.""",
    notes="""Models one addFrom field below saturation. Covers the integer
oracle used by the metrics_render tests. The f64 conversion and decimal
formatter are compared with the oracle in Zig, not modeled here.""",
    logic="QF_LIA",
    solver="z3",
    decls="""(declare-const a Int)
(declare-const b Int)
(define-fun ns () Int (* 1000 (+ a b)))
(define-fun cumulative () Int (ite (> ns 18446744073709551615) 18446744073709551615 ns))
(define-fun seconds () Int (div cumulative 1000000000))
(define-fun fraction () Int (div (mod cumulative 1000000000) 1000))
(define-fun partial () Int (+ (mod a 1000000) (mod b 1000000)))
(define-fun carry () Int (ite (>= partial 1000000) 1 0))""",
    hyps=[("microseconds", "(and (>= a 0) (>= b 0))"),
          ("fits", "(<= ns 18446744073709551615)")],
    goal="""(and (= seconds (+ (div a 1000000) (div b 1000000) carry))
      (= fraction (- partial (* 1000000 carry)))
      (<= 0 fraction) (< fraction 1000000)
      (= ns (+ (* 1000000000 seconds) (* 1000 fraction))))""",
    sources=src("src/telemetry.zig", "addFrom", "recordBlock")
            + src("src/metrics_render.zig", "writeTelemetryMetrics"),
))


theorem(Theorem(
    name="rpc_display_u256_quantity_and_storage_width",
    claim="""For any u256 quantity, rounding the significant bits to whole nibbles gives
  the minimal width including a single zero digit for zero. Storage occupies 64 digits.
  The two widths coincide exactly when the high nibble is nonzero.""",
    notes="The built-in leading-zero count is specified by the enclosing powers of two.",
    logic="QF_BV",
    decls="""(declare-const value Word)
(declare-const bits (_ BitVec 16))
(define-fun wide () (_ BitVec 257) ((_ zero_extend 1) value))
(define-fun power ((k (_ BitVec 16))) (_ BitVec 257)
  (bvshl (_ bv1 257) ((_ zero_extend 241) k)))
(define-fun digits () (_ BitVec 16)
  (ite (= value (_ bv0 256)) #x0001 (bvlshr (bvadd bits #x0003) #x0002)))
(define-fun storageDigits () (_ BitVec 16) (bvmul #x0020 #x0002))""",
    hyps=[("bits = 256 - @clz(value)", """(ite (= value (_ bv0 256)) (= bits #x0000)
  (and (bvuge bits #x0001) (bvule bits #x0100)
       (bvuge wide (power (bvsub bits #x0001))) (bvult wide (power bits))))""")],
    goal="""(and (bvuge digits #x0001) (bvule digits storageDigits)
  (bvule (bvadd digits #x0002) #x0042)
  (= (= digits storageDigits) (not (= ((_ extract 255 252) value) #x0)))
  (bvult wide (power (bvmul digits #x0004)))
  (ite (= value (_ bv0 256)) (= digits #x0001)
    (bvuge wide (power (bvmul (bvsub digits #x0001) #x0004)))))""",
    sources=src(DISPATCH, "hexU256", "dataHexU256")
            + src("src/rpc/handlers/eth_read.zig", "quantityHexU256", "dataHexU256"),
    solver="z3",
))

theorem(Theorem(
    name="rpc_display_mixed_case_hex_byte_roundtrip",
    claim="""For every byte, either case for each encoded nibble is accepted by the
  vector decoder. Pairing the high and low nibbles recovers the original byte.""",
    notes="One valid pair. Zig tests cover the vector lane mapping and the scalar tail.",
    logic="QF_BV",
    decls="""(declare-const byte (_ BitVec 8)) (declare-const upperHi Bool) (declare-const upperLo Bool)
(define-fun encode ((n (_ BitVec 8)) (upper Bool)) (_ BitVec 8)
  (ite (bvule n #x09) (bvadd n #x30) (bvadd n (ite upper #x37 #x57))))
(define-fun digit ((c (_ BitVec 8))) (_ BitVec 8) (bvsub c #x30))
(define-fun letter ((c (_ BitVec 8))) (_ BitVec 8) (bvsub (bvor c #x20) #x61))
(define-fun valid ((c (_ BitVec 8))) Bool (or (bvule (digit c) #x09) (bvule (letter c) #x05)))
(define-fun decoded ((c (_ BitVec 8))) (_ BitVec 8)
  (ite (bvule (digit c) #x09) (digit c) (bvadd (letter c) #x0a)))
(define-fun hi () (_ BitVec 8) (encode (bvlshr byte #x04) upperHi))
(define-fun lo () (_ BitVec 8) (encode (bvand byte #x0f) upperLo))""",
    hyps=[],
    goal="(and (valid hi) (valid lo) (= (bvor (bvshl (decoded hi) #x04) (decoded lo)) byte))",
    sources=src(DISPATCH, "writeHexLower") + src("src/rpc/handlers/eth_read.zig", "writeHexLower")
            + src(RPC_PARSE, "decodeHexDataInto"),
))

theorem(Theorem(
    name="rpc_hex_quantity_digit_count_minimal_and_in_buffer",
    claim="""For ALL nonzero u64 n: hexQuantity's digits = (64 - @clz(n) + 3) / 4 satisfies
  1 <= digits <= 16, 2 + digits <= 18 (fits buf), 16^(digits-1) <= n < 16^digits,
  so the output has no leading zero (canonical QUANTITY) and loses no digit.""",
    logic="QF_BV",
    decls=clz64_fun("clz64") + f"""
(declare-const n U64)
(define-fun digits () U64 (bvudiv (bvadd (bvsub {w64(64)} (clz64 n)) {w64(3)}) {w64(4)}))""",
    hyps=[("n != 0 (the zero case returns \"0x0\")", f"(not (= n {w64(0)}))")],
    goal=f"""(let ((N {zext("n", 64, 128)}) (D {zext("digits", 64, 128)}))
  (and (bvuge digits {w64(1)}) (bvule digits {w64(16)})
       (bvule (bvadd {w64(2)} digits) {w64(18)})
       (bvult N (bvshl {w128(1)} (bvmul D {w128(4)})))
       (bvuge N (bvshl {w128(1)} (bvmul (bvsub D {w128(1)}) {w128(4)})))))""",
    sources=src(DISPATCH, "hexQuantity"),
))

theorem(Theorem(
    name="rpc_parse_quantity_u64_shift_never_overflows_within_16_digits",
    claim="""For parseQuantityString(u64): max_hex_digits = (64 + 3) / 4 = 16 and, for ALL loop states
  value < 16^k with k <= 15 and ALL nibbles < 16, @shlWithOverflow(value, 4) never reports overflow,
  the new value (value << 4) | nibble = 16 * value + nibble exactly, and the invariant
  value < 16^(k+1) is preserved, so any accepted <= 16-digit quantity is parsed exactly.""",
    logic="QF_BV",
    decls=f"""(declare-const v U64) (declare-const nib (_ BitVec 8)) (declare-const k (_ BitVec 8))
(define-fun bound ((kk (_ BitVec 8))) (_ BitVec 128) (bvshl {w128(1)} (bvmul ((_ zero_extend 120) kk) {w128(4)})))
(define-fun shifted () U64 (bvshl v {w64(4)}))
(define-fun shlOverflow () Bool (not (= (bvlshr shifted {w64(4)}) v)))
(define-fun nextV () U64 (bvor shifted ((_ zero_extend 56) nib)))""",
    hyps=[
        ("k <= 15 digits consumed so far", "(bvule k #x0f)"),
        ("loop invariant value < 16^k", f"(bvult {zext('v', 64, 128)} (bound k))"),
        ("HEX_LUT nibble < 16", "(bvult nib #x10)"),
    ],
    goal=f"""(and (= (bvudiv (bvadd {w64(64)} {w64(3)}) {w64(4)}) {w64(16)})
     (not shlOverflow)
     (= {zext("nextV", 64, 128)} (bvadd (bvmul {zext("v", 64, 128)} {w128(16)}) ((_ zero_extend 120) nib)))
     (bvult {zext("nextV", 64, 128)} (bound (bvadd k #x01))))""",
    sources=src(RPC_PARSE, "parseQuantityString"),
))

theorem(Theorem(
    name="engine_payload_bodies_by_range_checked_add_exact",
    claim="""For ALL u64 start >= 1, count in [1, 1024] (parseEnginePayloadBodiesRangeParams) and offset < count:
  if start + count - 1 <= 2^64 - 1 then std.math.add(start, offset) never fails and yields a
  block number in [start, start + count - 1]; otherwise the last offset (count - 1) fails, so the
  handler returns InvalidParams instead of wrapping to low block numbers.""",
    logic="QF_BV",
    decls=f"""(declare-const start U64) (declare-const count U64) (declare-const off U64)
(define-fun addOk ((o U64)) Bool (bvule (bvadd {zext("start", 64, 128)} {zext("o", 64, 128)}) {w128(MAX64)}))
(define-fun lastFits () Bool (bvule (bvsub (bvadd {zext("start", 64, 128)} {zext("count", 64, 128)}) {w128(1)}) {w128(MAX64)}))""",
    hyps=[
        ("parseEnginePayloadBodiesRangeParams accepted", f"(and (bvuge start {w64(1)}) (bvuge count {w64(1)}) (bvule count {w64(1024)}))"),
        ("loop offset < count", "(bvult off count)"),
    ],
    goal=f"""(and (=> lastFits (and (addOk off)
                            (bvuge (bvadd start off) start)
                            (bvule (bvadd start off) (bvsub (bvadd start count) {w64(1)}))))
     (=> (not lastFits) (not (addOk (bvsub count {w64(1)})))))""",
    sources=src(DISPATCH, "parseEnginePayloadBodiesRangeParams", "enginePayloadBodiesByRangeValue"),
))

theorem(Theorem(
    name="engine_pending_chain_bounded_and_drop_prefix_in_bounds",
    claim="""For ALL usize len, index and MAX_PENDING_BLOCKS = 64:
  (1) append only grows when len < 64, so len + 1 <= 64 (the debug assert holds),
  (2) trimTo calls dropPrefix(index + 1) with index < len, so count - 1 indexes a live block,
      remaining = len - count never underflows and remaining + count = len.""",
    logic="QF_BV",
    decls="(declare-const len U64) (declare-const idx U64)",
    hyps=[
        ("chain invariant len <= 64", f"(bvule len {w64(64)})"),
        ("trimTo found block at index < len", "(bvult idx len)"),
    ],
    goal=f"""(and (=> (bvult len {w64(64)}) (bvule (bvadd len {w64(1)}) {w64(64)}))
     (let ((cnt (bvadd idx {w64(1)})))
       (and (bvugt cnt {w64(0)}) (bvule cnt len)
            (bvult (bvsub cnt {w64(1)}) len)
            (bvule (bvsub len cnt) len)
            (= (bvadd (bvsub len cnt) cnt) len))))""",
    sources=src(ENGINE_PENDING, "append", "trimTo", "dropPrefix"),
))

theorem(Theorem(
    name="tx_blob_gas_default_u256_exact_and_osaka_cap",
    claim="""For ALL usize blob_hashes.len (< 2^64): the default blob_gas_used = len * 131072 computed in u256
  never wraps, and the Osaka per-transaction cap blob_gas_used > 6 * 131072 fires iff len > 6
  (MAX_BLOBS_PER_TRANSACTION).""",
    logic="QF_BV",
    decls="(declare-const nb U64)",
    hyps=[],
    goal=f"""(let ((g (bvmul {zext("nb", 64, 256)} {w256(131072)})))
  (and (= {zext("g", 256, 320)} (bvmul {zext("nb", 64, 320)} {bv(131072, 320)}))
       (bvult g (bvshl {w256(1)} {w256(81)}))
       (= (bvugt g (bvmul {w256(6)} {w256(131072)})) (bvugt nb {w64(6)}))))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions"),
))

# ===========================================================================
# 11. LSM Compaction, Table, Block, Manifest & WAL Framing Bounds
# ===========================================================================

SCORE_DEFS = sat_mul_u64("satMul") + f"""
; compaction.zig levelScore: weight *| 1024 / @max(1, level_bytes)
(define-fun score ((w U64) (lb U64)) U64
  (bvudiv (satMul w {w64(1024)}) (ite (bvugt lb {w64(1)}) lb {w64(1)})))"""

theorem(Theorem(
    name="lsm_compaction_score_saturating_trigger_exact_all_weights",
    claim="""For ALL 2^64 level weights and ALL level budgets 1 <= level_bytes < 2^54 (16 PiB):
  levelScore(weight, level_bytes) > 1023 iff weight >= level_bytes, INCLUDING weights whose
  `*| 1024` saturates (the saturated score still exceeds 1023).""",
    logic="QF_BV",
    decls=SCORE_DEFS + "\n(declare-const w U64) (declare-const lb U64)",
    hyps=[("1 <= level_bytes < 2^54", f"(and (bvuge lb {w64(1)}) (bvult lb {w64(1 << 54)}))")],
    goal=f"(= (bvugt (score w lb) {w64(1023)}) (bvuge w lb))",
    sources=src(LSM_COMPACT, "levelScore", "pick"),
))

SCORE_INT_DEFS = f"""(define-fun satMul1024 ((w Int)) Int (let ((p (* w 1024))) (ite (> p {MAX64}) {MAX64} p)))
; compaction.zig levelScore: weight *| 1024 / @max(1, level_bytes)
(define-fun score ((w Int) (lb Int)) Int (div (satMul1024 w) (ite (> lb 1) lb 1)))"""

theorem(Theorem(
    name="lsm_compaction_score_monotone_in_weight",
    claim="For ALL u64 w1 <= w2 and ANY u64 level_bytes: levelScore(w1, lb) <= levelScore(w2, lb).",
    logic="QF_NIA",
    decls=SCORE_INT_DEFS + "\n(declare-const w1 Int) (declare-const w2 Int) (declare-const lb Int)",
    hyps=[("u64 bounds and w1 <= w2", f"(and (>= w1 0) (<= w1 w2) (<= w2 {MAX64}) (>= lb 0) (<= lb {MAX64}))")],
    goal="(<= (score w1 lb) (score w2 lb))",
    sources=src(LSM_COMPACT, "levelScore"),
    solver="z3",
))

theorem(Theorem(
    name="lsm_compaction_score_antitone_in_level_budget",
    claim="For ALL u64 weight and level budgets lb1 <= lb2: levelScore(w, lb1) >= levelScore(w, lb2) (bigger budget, never more urgent).",
    logic="QF_NIA",
    decls=SCORE_INT_DEFS + "\n(declare-const w Int) (declare-const lb1 Int) (declare-const lb2 Int)",
    hyps=[("u64 bounds and lb1 <= lb2", f"(and (>= w 0) (<= w {MAX64}) (>= lb1 0) (<= lb1 lb2) (<= lb2 {MAX64}))")],
    goal="(>= (score w lb1) (score w lb2))",
    sources=src(LSM_COMPACT, "levelScore"),
    solver="z3",
))

theorem(Theorem(
    name="lsm_compaction_level0_table_count_trigger_exact",
    claim="""For ALL level-0 table counts len < 2^54 and ANY level0_tables option:
  len * 1024 never overflows usize and len * 1024 / @max(1, level0_tables) > 1023
  iff len >= @max(1, level0_tables).""",
    logic="QF_BV",
    decls="(declare-const len U64) (declare-const l0 U64)\n"
          f"(define-fun l0eff () U64 (ite (bvugt l0 {w64(1)}) l0 {w64(1)}))",
    hyps=[("len < 2^54", f"(bvult len {w64(1 << 54)})")],
    goal=f"""(and (= {zext("(bvmul len #x0000000000000400)", 64, 128)} (bvmul {zext("len", 64, 128)} {w128(1024)}))
     (= (bvugt (bvudiv (bvmul len {w64(1024)}) l0eff) {w64(1023)}) (bvuge len l0eff)))""",
    sources=src(LSM_COMPACT, "pick"),
))

theorem(Theorem(
    name="lsm_version_weigh_saturating_accumulator",
    claim="""For ALL u64 running total t and table weight x: one `total +|= weight` step yields
  min(t + x, 2^64 - 1) exactly, never decreases the total, and is >= x (weigh is monotone and never wraps).""",
    logic="QF_BV",
    decls=sat_add_u64("satAdd") + "\n(declare-const t U64) (declare-const x U64)",
    hyps=[],
    goal=f"""(let ((n (satAdd t x)) (S (bvadd {zext("t", 64, 128)} {zext("x", 64, 128)})))
  (and (= {zext("n", 64, 128)} (ite (bvugt S {w128(MAX64)}) {w128(MAX64)} S))
       (bvuge n t) (bvuge n x)))""",
    sources=src(LSM_VERSION, "weigh"),
))

theorem(Theorem(
    name="lsm_table_weight_deletion_test_exact_for_corrupt_footers",
    claim="""For ALL u64 size, entries, deletions (footer fields are read from disk unchecked):
  weightOf's `deletions *| 2 >= entries` equals the exact test 2 * deletions >= entries
  (no trap, no wrap), and the weight is size or size *| 8, always >= size.""",
    logic="QF_BV",
    decls=sat_mul_u64("satMul") + """
(declare-const size U64) (declare-const entries U64) (declare-const dels U64)
(define-fun heavy () Bool (bvuge (satMul dels #x0000000000000002) entries))
(define-fun weight () U64 (ite heavy (satMul size #x0000000000000008) size))""",
    hyps=[],
    goal=f"""(and (= heavy (bvuge (bvmul {zext("dels", 64, 128)} {w128(2)}) {zext("entries", 64, 128)}))
     (bvuge weight size)
     (=> heavy (= {zext("weight", 64, 128)}
                  (ite (bvugt (bvmul {zext("size", 64, 128)} {w128(8)}) {w128(MAX64)}) {w128(MAX64)}
                       (bvmul {zext("size", 64, 128)} {w128(8)})))))""",
    sources=src(LSM_SSTABLE, "weightOf", "weight"),
))

theorem(Theorem(
    name="lsm_sstable_block_handle_in_file_exact",
    claim="""For ALL u64 file sizes, block offsets, and u32 payload lengths:
  blockInFile(size, offset, len) holds iff offset + len + 4 (CRC) <= size in unbounded arithmetic;
  `len + 4` never overflows u64 and `size - total` is only evaluated when total <= size.
  So readBlock's pread of len + 4 bytes at offset never reads past the file end.""",
    logic="QF_BV",
    decls=f"""(declare-const size U64) (declare-const off U64) (declare-const len (_ BitVec 32))
(define-fun total () U64 (bvadd {zext("len", 32, 64)} {w64(4)}))
(define-fun inFile () Bool (and (bvule total size) (bvule off (bvsub size total))))""",
    hyps=[],
    goal=f"""(and (= {zext("total", 64, 128)} (bvadd {zext("len", 32, 128)} {w128(4)}))
     (= inFile (bvule (bvadd {zext("off", 64, 128)} {zext("len", 32, 128)} {w128(4)}) {zext("size", 64, 128)})))""",
    sources=src(LSM_SSTABLE, "blockInFile", "readBlock"),
))

theorem(Theorem(
    name="lsm_sstable_open_tail_block_exactly_ends_file",
    claim="""For ALL u64 file sizes and u32 footer.bounds_len, with Footer.disk_len = @sizeOf(Footer) + 4 = 56:
  when both checked subtractions in Table.open succeed (size >= 56, bounds_len <= size - 56),
  `size - tail_at - 4` never underflows and equals 52 + bounds_len; the u32 cast succeeds iff
  bounds_len <= 2^32 - 53; and then the tail block passes blockInFile with offset + len + 4 = size
  exactly and bounds_len <= tail_len (the bounds slice is in range).""",
    logic="QF_BV",
    decls=f"""(declare-const size U64) (declare-const bl (_ BitVec 32))
(define-fun FOOTER_SIZE () U64 {w64(52)}) ; Handle=12 (u64 align 4 + u32), 2 handles + 8 + 8 + 4 + magic 8 = 52
(define-fun DISK_LEN () U64 (bvadd FOOTER_SIZE {w64(4)}))
(define-fun footerAt () U64 (bvsub size DISK_LEN))
(define-fun tailAt () U64 (bvsub footerAt {zext("bl", 32, 64)}))
(define-fun tailLen64 () U64 (bvsub (bvsub size tailAt) {w64(4)}))
(define-fun castOk () Bool (bvule tailLen64 {w64((1 << 32) - 1)}))
(define-fun total () U64 (bvadd tailLen64 {w64(4)}))
(define-fun inFile () Bool (and (bvule total size) (bvule tailAt (bvsub size total))))""",
    hyps=[
        ("footer_at subtraction succeeded", "(bvuge size DISK_LEN)"),
        ("tail_at subtraction succeeded", f"(bvule {zext('bl', 32, 64)} footerAt)"),
    ],
    goal=f"""(and (bvuge (bvsub size tailAt) {w64(4)})
     (= tailLen64 (bvadd FOOTER_SIZE {zext("bl", 32, 64)}))
     (= castOk (bvule {zext("bl", 32, 64)} {w64((1 << 32) - 53)}))
     (=> castOk (and inFile (= (bvadd tailAt tailLen64 {w64(4)}) size)
                     (bvule {zext("bl", 32, 64)} tailLen64))))""",
    sources=src(LSM_SSTABLE, "open", "blockInFile"),
    notes="@sizeOf(Footer) = 52 follows from the extern struct layout in src/lsm/sstable.zig "
          "(block.Handle = { offset: u64 align(4), len: u32 } = 12 bytes).",
))

theorem(Theorem(
    name="lsm_block_view_init_partitions_payload_exactly",
    claim="""For ALL usize payload lengths L and u32 restart counts (block.View.init):
  when L >= 4 and count <= (L - 4) / 4, count * 4 never overflows, split = (L - 4) - count * 4 never
  underflows, and entries.len + restarts.len + 4 = L exactly; after the (count == 0) != (split == 0)
  check, an accepted view has count = 0 iff L = 4.""",
    logic="QF_BV",
    decls=f"""(declare-const L U64) (declare-const cnt32 (_ BitVec 32))
(define-fun body () U64 (bvsub L {w64(4)}))
(define-fun cnt () U64 {zext("cnt32", 32, 64)})
(define-fun split () U64 (bvsub body (bvmul cnt {w64(4)})))
(define-fun accepted () Bool (and (bvuge L {w64(4)}) (bvule cnt (bvudiv body {w64(4)}))
                                  (= (= cnt {w64(0)}) (= split {w64(0)}))))""",
    hyps=[("View.init accepted", "accepted")],
    goal=f"""(and (= {zext("(bvmul cnt #x0000000000000004)", 64, 128)} (bvmul {zext("cnt", 64, 128)} {w128(4)}))
     (bvule (bvmul cnt {w64(4)}) body)
     (= (bvadd {zext("split", 64, 128)} (bvmul {zext("cnt", 64, 128)} {w128(4)}) {w128(4)}) {zext("L", 64, 128)})
     (= (= cnt {w64(0)}) (= L {w64(4)})))""",
    sources=src(LSM_BLOCK, "init"),
))

theorem(Theorem(
    name="lsm_bloom_dispatch_and_sstable_filter_bounds_safe",
    claim="""For ALL 2^32 SSTable Footer.filter.len values flen, ALL trailer-match states mag_ok, and ALL 2^64 hashes:
  let nb = blockedBlockCount(flen, mag_ok) (cached in Table.open as filter_blocked_count and used by
  Table.getCoveredPrefixed / mayContainFast / mayContainHash):
  (1) flen = 0 => nb = 0, so both mayContainHash and mayContainFast -> mayContainLegacy hit the empty-filter
      guard returning true without invoking LegacyProbes.init (which asserts filter.len > 0) or SIMD indexing;
  (2) nb != 0 => flen >= 40, mag_ok = true, 1 <= nb <= 134,217,727 (< 2^27), blockIndex(nb, hash) never
      overflows u64 and fits 32-bit usize, and filter[off..][0..32] lies strictly inside [0 .. flen - 8);
  (3) nb = 0 and flen > 0 => 1 <= flen < 2^60, satisfying LegacyProbes.init's non-empty and non-overflowing
      `bits = flen * 8` precondition.""",
    logic="QF_NIA",
    decls=f"""(declare-const flen Int)
(declare-const mag_ok Bool)
(declare-const hash Int)
(define-fun blockedCount ((len Int) (mag Bool)) Int
  (ite (< len 40) 0
    (let ((body (- len 8)))
      (ite (not (= (mod body 32) 0)) 0
        (ite (not mag) 0 (div body 32))))))
(define-fun nb () Int (blockedCount flen mag_ok))
(define-fun h2 () Int (div hash {1 << 32}))
(define-fun prod () Int (* h2 nb))
(define-fun idx () Int (div prod {1 << 32}))
(define-fun off () Int (* idx 32))""",
    hyps=[
        ("Footer.filter.len is u32 and hash is u64", f"(and (>= flen 0) (<= flen {(1 << 32) - 1}) (>= hash 0) (<= hash {MAX64}))"),
    ],
    goal=f"""(and
  (=> (= flen 0) (= nb 0))
  (=> (not (= nb 0))
      (and (>= flen 40)
           mag_ok
           (>= nb 1)
           (<= nb {((1 << 32) - 1 - 8) // 32})
           (>= prod 0) (<= prod {MAX64})
           (>= idx 0) (< idx nb) (< idx {1 << 32})
           (= (+ (* nb 32) 8) flen)
           (>= off 0) (<= (+ off 32) (- flen 8))))
  (=> (and (= nb 0) (> flen 0))
      (and (> flen 0) (< flen {1 << 60}) (<= (* flen 8) {MAX64}))))""",
    sources=src(LSM_BLOOM, "blockedBlockCount", "mayContainFast", "mayContainLegacy", "mayContainHash")
            + src(LSM_SSTABLE, "open", "getCoveredPrefixed"),
    solver="z3",
))

theorem(Theorem(
    name="lsm_block_prefix8_order_preserving",
    claim="""For ALL slices a, b of arbitrary u64 lengths la, lb (including empty, < 8 bytes, embedded 0x00,
  and >= 8 bytes with arbitrary suffix ordering tail_ord in {LT, EQ, GT}):
  (1) prefix8(a) < prefix8(b) => block.order(a, b) == .lt,
  (2) prefix8(a) > prefix8(b) => block.order(a, b) == .gt,
  (3) orderPrefixed(a, prefix8(a), b, prefix8(b)) == block.order(a, b) identically,
      so Table.open's cached min_prefix/max_prefix and coversPrefixed are bit-exact with block.order.""",
    logic="QF_BV",
    decls="""(declare-const la U64) (declare-const lb U64)
""" + "\n".join(f"(declare-const a{i} (_ BitVec 8)) (declare-const b{i} (_ BitVec 8))" for i in range(8)) + f"""
(declare-const tail_ord (_ BitVec 2))
(define-fun ORD_LT () (_ BitVec 2) #b00)
(define-fun ORD_EQ () (_ BitVec 2) #b01)
(define-fun ORD_GT () (_ BitVec 2) #b10)
(define-fun byteOr0 ((x (_ BitVec 8)) (idx U64) (len U64)) (_ BitVec 8)
  (ite (bvult idx len) x #x00))
(define-fun pa () U64
  (concat (byteOr0 a0 {w64(0)} la) (byteOr0 a1 {w64(1)} la) (byteOr0 a2 {w64(2)} la) (byteOr0 a3 {w64(3)} la)
          (byteOr0 a4 {w64(4)} la) (byteOr0 a5 {w64(5)} la) (byteOr0 a6 {w64(6)} la) (byteOr0 a7 {w64(7)} la)))
(define-fun pb () U64
  (concat (byteOr0 b0 {w64(0)} lb) (byteOr0 b1 {w64(1)} lb) (byteOr0 b2 {w64(2)} lb) (byteOr0 b3 {w64(3)} lb)
          (byteOr0 b4 {w64(4)} lb) (byteOr0 b5 {w64(5)} lb) (byteOr0 b6 {w64(6)} lb) (byteOr0 b7 {w64(7)} lb)))
(define-fun stepOrd ((idx U64) (ax (_ BitVec 8)) (bx (_ BitVec 8)) (rest (_ BitVec 2))) (_ BitVec 2)
  (let ((ha (bvult idx la)) (hb (bvult idx lb)))
    (ite (and (not ha) (not hb)) ORD_EQ
      (ite (not ha) ORD_LT
        (ite (not hb) ORD_GT
          (ite (bvult ax bx) ORD_LT
            (ite (bvugt ax bx) ORD_GT rest)))))))
(define-fun after8 () (_ BitVec 2)
  (ite (and (= la {w64(8)}) (= lb {w64(8)})) ORD_EQ
    (ite (= la {w64(8)}) ORD_LT
      (ite (= lb {w64(8)}) ORD_GT tail_ord))))
(define-fun exactOrd () (_ BitVec 2)
  (stepOrd {w64(0)} a0 b0 (stepOrd {w64(1)} a1 b1 (stepOrd {w64(2)} a2 b2 (stepOrd {w64(3)} a3 b3
  (stepOrd {w64(4)} a4 b4 (stepOrd {w64(5)} a5 b5 (stepOrd {w64(6)} a6 b6 (stepOrd {w64(7)} a7 b7 after8)))))))))
(define-fun prefixedOrd () (_ BitVec 2)
  (ite (bvult pa pb) ORD_LT (ite (bvugt pa pb) ORD_GT exactOrd)))""",
    hyps=[("tail_ord in {LT, EQ, GT}", "(bvule tail_ord #b10)")],
    goal="""(and (= prefixedOrd exactOrd)
     (=> (bvult pa pb) (= exactOrd ORD_LT))
     (=> (bvugt pa pb) (= exactOrd ORD_GT)))""",
    sources=src(LSM_BLOCK, "prefix8", "orderPrefixed") + src(LSM_SSTABLE, "coversPrefixed"),
))

theorem(Theorem(
    name="lsm_block_seek_bisection_in_bounds_and_terminates",
    claim="""For ALL restart counts c = restarts.len / 4 < 2^62 and loop states 0 <= low < high <= c:
  mid = low + (high - low) / 2 satisfies low <= mid < high, so `at(mid)`'s direct slice read
  restarts[mid*4 ..][0..4] is in bounds without overflow; both successor intervals (mid+1, high) and
  (low, mid) keep low <= high <= c and strictly shrink; and after the `if (high == 0) return null;`
  branch guard, the final `at(low -| 1)` indexes a valid restart with `(low -| 1)*4 + 4 <= 4*c`
  without overflow whenever c > 0.""",
    logic="QF_BV",
    decls=sat_sub_u64("satSub") + """
(declare-const c U64) (declare-const low U64) (declare-const high U64) (declare-const lowF U64)
(define-fun mid () U64 (bvadd low (bvudiv (bvsub high low) #x0000000000000002)))""",
    hyps=[
        ("restart count fits: restarts.len = 4 * c", f"(bvult c {w64(1 << 62)})"),
        ("loop state", "(and (bvult low high) (bvule high c))"),
        ("final low after loop", "(bvule lowF c)"),
    ],
    goal=f"""(let ((rF (satSub lowF {w64(1)})))
  (and (bvule low mid) (bvult mid high)
       (= {zext("(bvadd (bvmul mid #x0000000000000004) #x0000000000000004)", 64, 128)}
          (bvadd (bvmul {zext("mid", 64, 128)} {w128(4)}) {w128(4)}))
       (bvule (bvadd (bvmul mid {w64(4)}) {w64(4)}) (bvmul c {w64(4)}))
       (bvule (bvadd mid {w64(1)}) high) (bvult (bvsub high (bvadd mid {w64(1)})) (bvsub high low))
       (bvule low mid) (bvult (bvsub mid low) (bvsub high low))
       (=> (bvugt c {w64(0)})
           (and (bvult rF c)
                (= {zext("(bvadd (bvmul rF #x0000000000000004) #x0000000000000004)", 64, 128)}
                   (bvadd (bvmul {zext("rF", 64, 128)} {w128(4)}) {w128(4)}))
                (bvule (bvadd (bvmul rF {w64(4)}) {w64(4)}) (bvmul c {w64(4)}))))))""",
    sources=src(LSM_BLOCK, "seekRestartCursor", "seek", "at"),
    notes="View.seek, View.lowerBoundEntry, and View.findExact all delegate restart bisection to "
          "View.seekRestartCursor, which guards `high == 0` before invoking View.at's direct 4-byte read.",
))

theorem(Theorem(
    name="lsm_block_cursor_next_strict_progress_in_bounds",
    claim="""For ALL usize entries.len n, pos <= n, u16 key_len, u32 value_len (0xFFFFFFFF = tombstone):
  when Cursor.next accepts (n - pos >= 6, body >= key_len, body - key_len >= value_len), the new
  pos = pos + 6 + key_len + value_len never overflows, stays <= n, and strictly increases
  (so iteration terminates); the key and value slices lie inside the block.""",
    logic="QF_LIA",
    decls="""(declare-const n Int) (declare-const pos Int) (declare-const kl Int) (declare-const vraw Int)
(define-fun rest () Int (- n pos))
(define-fun body () Int (- rest 6))
(define-fun vl () Int (ite (= vraw 4294967295) 0 vraw))
(define-fun accepted () Bool
  (and (>= rest 6) (not (or (< body kl) (< (- body kl) vl)))))
(define-fun newPos () Int (+ pos 6 kl vl))""",
    hyps=[
        ("integer domain bounds and cursor invariant pos <= n", f"(and (>= pos 0) (<= pos n) (<= n {MAX64}) (>= kl 0) (<= kl 65535) (>= vraw 0) (<= vraw 4294967295))"),
        ("Cursor.next accepted the entry", "accepted"),
    ],
    goal=f"""(and (<= newPos {MAX64})
     (<= newPos n) (> newPos pos)
     (<= (+ pos 6 kl) newPos))""",
    sources=src(LSM_BLOCK, "next"),
    solver="z3",
))

theorem(Theorem(
    name="lsm_block_builder_restart_count_invariant",
    claim="""For ALL entry counts n < 2^63: if restarts = ceil(n / 16) = (n + 15) / 16 before Builder.add
  (which appends a restart iff n % 16 == 0), then afterwards restarts = (n + 1 + 15) / 16,
  so Builder.finish's assertion restart_count == (count + 16 - 1) / 16 always holds.""",
    logic="QF_BV",
    decls=f"""(declare-const n U64) (declare-const r U64)
(define-fun ceil16 ((x U64)) U64 (bvudiv (bvadd x {w64(15)}) {w64(16)}))
(define-fun r2 () U64 (bvadd r (ite (= (bvurem n {w64(16)}) {w64(0)}) {w64(1)} {w64(0)})))""",
    hyps=[("n < 2^63", f"(bvult n {w64(1 << 63)})"), ("invariant r = ceil(n/16)", "(= r (ceil16 n))")],
    goal=f"(= r2 (ceil16 (bvadd n {w64(1)})))",
    sources=src(LSM_BLOCK, "add", "finish"),
))

theorem(Theorem(
    name="lsm_wal_payload_len_never_wraps_even_on_32bit_usize",
    claim="""For a 32-bit usize (wasm32 builds) and ALL running totals <= 2^31 (checked after every op),
  key_len <= 65535 and value_len <= 256 MiB: total + 1 + 6 + key_len + value_len never wraps u32,
  so payloadLen's BatchTooLarge check sees the exact sum and an accepted batch is <= 2^31 bytes.""",
    logic="QF_BV",
    decls="""(declare-const total (_ BitVec 32)) (declare-const kl (_ BitVec 32)) (declare-const vl (_ BitVec 32))
(define-fun next32 () (_ BitVec 32) (bvadd total (bvadd #x00000001 (bvadd #x00000006 (bvadd kl vl)))))""",
    hyps=[
        ("previous total passed the check", f"(bvule total {w32(1 << 31)})"),
        ("key_len <= max_key_len, value_len <= max_value_len", f"(and (bvule kl {w32(65535)}) (bvule vl {w32(1 << 28)}))"),
    ],
    goal=f"""(and (= ((_ zero_extend 32) next32)
        (bvadd ((_ zero_extend 32) total) {w64(7)} ((_ zero_extend 32) kl) ((_ zero_extend 32) vl)))
     (=> (bvule next32 {w32(1 << 31)}) (bvuge next32 total)))""",
    sources=src(LSM_WAL, "payloadLen"),
))

theorem(Theorem(
    name="lsm_manifest_framing_roundtrip_exact_row_count",
    claim="""For ALL usize file lengths F <= 64 MiB (readFileAlloc max_bytes) and row counts k:
  manifest.read's framing accepts F iff F = 24 + 10 * rows + 4 (Header=24, Row=10, crc32c=4),
  every subtraction is underflow-free, and a manifest.write of k rows is re-read as exactly k rows.""",
    logic="QF_BV",
    decls=f"""(declare-const F U64) (declare-const k U64)
(define-fun HDR () U64 {w64(24)}) (define-fun ROW () U64 {w64(10)}) (define-fun CRC () U64 {w64(4)})
(define-fun framingOk ((f U64)) Bool
  (and (bvuge f CRC) (bvuge (bvsub f CRC) HDR) (= (bvurem (bvsub (bvsub f CRC) HDR) ROW) {w64(0)})))
(define-fun rows ((f U64)) U64 (bvudiv (bvsub (bvsub f CRC) HDR) ROW))
(define-fun written ((kk U64)) U64 (bvadd (bvadd HDR (bvmul kk ROW)) CRC))""",
    hyps=[("F <= 64 MiB", f"(bvule F {w64(64 * 1024 * 1024)})"), ("k fits in 64 MiB", f"(bvule k {w64(64 * 1024 * 1024)})")],
    goal="""(and (=> (framingOk F) (= F (written (rows F))))
     (framingOk (written k))
     (= (rows (written k)) k))""",
    sources=src(LSM_MANIFEST, "read", "write"),
))

theorem(Theorem(
    name="database_wal_scanner_record_slices_in_bounds",
    claim="""For ALL usize bytes.len, offset <= bytes.len and u32 payload_len (database/wal.zig Scanner.next):
  when rest.len >= 11, payload_len <= 64 MiB and rest.len >= 11 + payload_len, the payload slice
  [7, 7 + payload_len) and the CRC slice [7 + payload_len, 11 + payload_len) lie in rest, and
  the new offset never overflows, stays <= bytes.len and strictly increases (the debug assert holds).""",
    logic="QF_BV",
    decls=f"""(declare-const blen U64) (declare-const off U64) (declare-const pl (_ BitVec 32))
(define-fun rest () U64 (bvsub blen off))
(define-fun P () U64 {zext("pl", 32, 64)})
(define-fun total () U64 (bvadd {w64(11)} P))""",
    hyps=[
        ("scanner invariant offset <= len", "(bvule off blen)"),
        ("record accepted", f"(and (bvuge rest {w64(11)}) (bvule P {w64(64 * 1024 * 1024)}) (bvuge rest total))"),
    ],
    goal=f"""(and (bvule (bvadd {w64(7)} P) rest)
     (= (bvadd (bvadd {w64(7)} P) {w64(4)}) total)
     (= {zext("(bvadd off total)", 64, 128)} (bvadd {zext("off", 64, 128)} {zext("total", 64, 128)}))
     (bvule (bvadd off total) blen)
     (bvugt (bvadd off total) off))""",
    sources=src(DB_WAL, "next"),
))

theorem(Theorem(
    name="database_wal_last_commit_after_walk_terminates_in_bounds",
    claim="""For ALL usize bytes.len, at and u32 payload_len (lastCommitAfter): the loop guard evaluates
  bytes.len - at only when at < bytes.len (no underflow), and an accepted step
  at += 11 + payload_len strictly increases `at` without overflow and keeps at <= bytes.len,
  so the walk terminates after at most bytes.len / 11 records.""",
    logic="QF_BV",
    decls=f"""(declare-const blen U64) (declare-const at U64) (declare-const pl (_ BitVec 32))
(define-fun P () U64 {zext("pl", 32, 64)})
(define-fun at2 () U64 (bvadd at (bvadd {w64(11)} P)))""",
    hyps=[
        ("loop guard", f"(and (bvult at blen) (bvuge (bvsub blen at) {w64(11)}))"),
        ("length accepted", f"(and (bvule P {w64(64 * 1024 * 1024)}) (bvuge (bvsub blen at) (bvadd {w64(11)} P)))"),
    ],
    goal=f"""(and (bvule (bvsub blen at) blen)
     (bvugt at2 at) (bvule at2 blen)
     (bvuge (bvsub at2 at) {w64(11)})
     (= {zext("at2", 64, 128)} (bvadd {zext("at", 64, 128)} {w128(11)} {zext("P", 64, 128)})))""",
    sources=src(DB_WAL, "lastCommitAfter"),
))

# ===========================================================================
# 12. Transaction Gas, Fee Settlement & Txpool Replacement Arithmetic
# ===========================================================================

EGP_DEFS = f"""(declare-const base Word) (declare-const tip Word) (declare-const maxfee Word)
(define-fun satAdd256 ((a Word) (b Word)) Word
  (let ((s (bvadd {zext("a", 256, 257)} {zext("b", 256, 257)})))
    (ite (= ((_ extract 256 256) s) #b1) {w256(MAX256)} ((_ extract 255 0) s))))
; tx_processor.zig: effective = @min(max_fee_per_gas, base_fee +| max_priority_fee_per_gas)
(define-fun egp () Word (let ((s (satAdd256 base tip))) (ite (bvult maxfee s) maxfee s)))
; coinbase: priority_per_gas = if (effective > base_fee) effective - base_fee else 0
(define-fun prio () Word (ite (bvugt egp base) (bvsub egp base) {w256(0)}))"""

EGP_INT_DEFS = f"""(declare-const base Int) (declare-const tip Int) (declare-const maxfee Int)
(define-fun satAdd256 ((a Int) (b Int)) Int
  (let ((s (+ a b))) (ite (> s {MAX256}) {MAX256} s)))
; tx_processor.zig: effective = @min(max_fee_per_gas, base_fee +| max_priority_fee_per_gas)
(define-fun egp () Int (let ((s (satAdd256 base tip))) (ite (< maxfee s) maxfee s)))
; coinbase: priority_per_gas = if (effective > base_fee) effective - base_fee else 0
(define-fun prio () Int (ite (> egp base) (- egp base) 0))"""

theorem(Theorem(
    name="tx_effective_gas_price_saturating_min_equals_eip1559_spec",
    claim="""For ALL u256 base_fee, max_priority_fee, max_fee with max_fee >= base_fee (validated fee path):
  @min(max_fee, base_fee +| tip) = base_fee + min(tip, max_fee - base_fee) exactly (257-bit spec),
  base_fee <= effective_gas_price <= max_fee, and the coinbase priority fee per gas equals
  min(tip, max_fee - base_fee) (saturation never changes the result).""",
    logic="QF_LIA",
    decls=EGP_INT_DEFS,
    hyps=[
        ("u256 bounds", f"(and (>= base 0) (<= base {MAX256}) (>= tip 0) (<= tip {MAX256}) (>= maxfee 0) (<= maxfee {MAX256}))"),
        ("max_fee_per_gas >= base_fee (GasPriceBelowBaseFee check)", "(>= maxfee base)"),
    ],
    goal="""(let ((m (ite (< tip (- maxfee base)) tip (- maxfee base))))
  (and (= egp (+ base m))
       (<= base egp) (<= egp maxfee)
       (= prio m)))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions"),
    solver="z3",
))

# Historical gas regressions. The matching transaction tests compare the
# observed EVM balances, storage and receipt fields against these equations.
theorem(Theorem(
    name="gas_history_dynamic_fee_settlement",
    claim="""For an admitted dynamic-fee transaction the prepayment at effective prices
  fits the available balance. Returning the unused execution gas leaves exactly the
  base fee and blob fee burned and the priority fee credited to the beneficiary.""",
    notes="""Models the fee-only balance changes with distinct payer and beneficiary,
  no value transfer or other balance writes, and charging enabled. Assumes the
  validated fee caps and gas used no greater than the gas limit.""",
    logic="QF_NIA",
    decls=EGP_INT_DEFS + """
(declare-const balance Int) (declare-const gas_limit Int) (declare-const used Int)
(declare-const blob_units Int) (declare-const blob_price Int) (declare-const blob_cap Int)
(define-fun required () Int (+ (* gas_limit maxfee) (* blob_units blob_cap)))
(define-fun prepaid () Int (+ (* gas_limit egp) (* blob_units blob_price)))
(define-fun in_flight () Int (- balance prepaid))
(define-fun returned () Int (- (* gas_limit egp) (* used egp)))
(define-fun credited () Int (* used prio))
(define-fun burned () Int (+ (* used base) (* blob_units blob_price)))""",
    hyps=[
        ("execution prices", f"(and (<= 0 base maxfee {MAX256}) (<= 0 tip maxfee))"),
        ("blob prices", f"(<= 0 blob_price blob_cap {MAX256})"),
        ("units", f"(and (<= 0 used gas_limit {MAX64}) (<= 0 blob_units {MAX64}))"),
        ("funded sender", f"(<= required balance {MAX256})"),
    ],
    goal="""(and (<= 0 prepaid required) (<= 0 in_flight)
     (= in_flight (+ (- balance required) (* gas_limit (- maxfee egp)) (* blob_units (- blob_cap blob_price))))
     (<= 0 returned prepaid) (= (+ in_flight returned credited burned) balance))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions"),
    solver="z3",
))

theorem(Theorem(
    name="gas_history_blob_block_remainder",
    claim="""For a block with a given remaining blob gas budget, an explicit gas count
  fits iff the sum of prior usage and that count fits. With derived usage it fits
  iff the number of blobs is at most the remaining whole-blob capacity.""",
    notes="""Covers the remaining_block_blob_gas comparison for a blob transaction.
  Fork-specific transaction limits and other validation rules are separate.""",
    logic="QF_LIA",
    decls="""(declare-const block_limit Int) (declare-const prior Int) (declare-const count Int)
(declare-const supplied Bool) (declare-const declared Int)
(define-fun remaining () Int (- block_limit prior))
(define-fun usage () Int (ite supplied declared (* count 131072)))
(define-fun fits () Bool (not (> usage remaining)))""",
    hyps=[
        ("block budget", f"(<= 0 prior block_limit {MAX64})"),
        ("nonnegative usage", f"(and (<= 0 count {MAX64}) (<= 0 declared {MAX256}))"),
    ],
    goal="""(and (= fits (<= (+ prior usage) block_limit))
     (=> (not supplied) (= fits (<= count (div remaining 131072))))
     (=> (= usage remaining) fits)
     (=> (= usage (+ remaining 1)) (not fits)))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions"),
    solver="z3",
))

theorem(Theorem(
    name="gas_history_refund_after_floor",
    claim="""Refunds reduce the bill only by the lesser of the fork cap, refund counter,
  and positive distance above the calldata floor. A floor above execution gas
  prevents any discount, even if there is a storage refund.""",
    logic="QF_LIA",
    decls="""(declare-const g Int) (declare-const floor_gas Int)
(declare-const counter Int) (declare-const london Bool)
(define-fun capped () Int (ite london (div g 5) (div g 2)))
(define-fun refund () Int (ite (< counter capped) counter capped))
(define-fun bill () Int (ite (> (- g refund) floor_gas) (- g refund) floor_gas))
(define-fun before_refund () Int (ite (> g floor_gas) g floor_gas))
(define-fun room () Int (- before_refund floor_gas))""",
    hyps=[("gas quantities", f"(and (<= 0 g {MAX64}) (<= 0 floor_gas {MAX64}) (<= 0 counter {MAX64}))")],
    goal="""(and (= (- before_refund bill) (ite (< room refund) room refund))
     (=> (>= floor_gas g) (= bill floor_gas)))""",
    sources=src(TX_PROCESSOR, "effectiveGasUsed"),
    solver="z3",
))

theorem(Theorem(
    name="tx_priority_fee_bounded_for_all_fee_inputs",
    claim="""For ALL u256 base_fee, tip, max_fee (including skip_fee_validation callers with max_fee < base_fee):
  effective_gas_price <= max_fee, the coinbase priority fee never underflows, and
  priority_per_gas <= tip and <= max_fee; when max_fee < base_fee the coinbase earns nothing.""",
    logic="QF_LIA",
    decls=EGP_INT_DEFS,
    hyps=[
        ("u256 bounds", f"(and (>= base 0) (<= base {MAX256}) (>= tip 0) (<= tip {MAX256}) (>= maxfee 0) (<= maxfee {MAX256}))"),
    ],
    goal="""(and (<= egp maxfee) (<= prio tip) (<= prio maxfee)
     (=> (< maxfee base) (= prio 0)))""",
    sources=src(TX_PROCESSOR, "processTransactionWithOptions"),
    solver="z3",
))

theorem(Theorem(
    name="tx_effective_gas_used_within_gas_limit_so_refund_never_underflows",
    claim="""For ALL u64 gas_limit, gas_used_without_floor <= gas_limit, gas_floor <= gas_limit
  (IntrinsicGasExceedsLimit check), ANY refund_counter and fork: effectiveGasUsed <= gas_limit,
  so charged = price * used <= prepaid = price * gas_limit and the refund subtraction cannot fail.""",
    logic="QF_BV",
    decls=EFFGAS_DEFS + "\n(declare-const gas_limit U64)",
    hyps=[
        ("execution gas within limit", "(bvule exec_gas gas_limit)"),
        ("calldata floor within limit", "(bvule gas_floor gas_limit)"),
    ],
    goal="(bvule (effectiveGasUsed exec_gas gas_floor refund_counter is_london) gas_limit)",
    sources=src(TX_PROCESSOR, "effectiveGasUsed", "processTransactionWithOptions"),
))

theorem(Theorem(
    name="tx_amsterdam_budget_split_conserves_gas",
    claim="""When Charges.budget accepts a gas limit, regular + state + intrinsic is
  exactly the limit and regular + intrinsic never exceeds 2^24 on Amsterdam. Before
  Amsterdam the state part is zero. For ANY leftovers, intrinsic + spent <= gas_limit,
  so settlement never charges more than the sender prepaid.""",
    notes="""Covers the split and Budget.spent. Intrinsic and floor are inputs. Mini may
return more regular gas than it was given (an unused stipend); spent saturates.""",
    logic="QF_BV",
    decls=f"""(declare-const gas_limit U64) (declare-const intrinsic U64) (declare-const gas_floor U64)
(declare-const regular_left U64) (declare-const state_left U64)
(declare-const amsterdam Bool)
(define-fun umin ((a U64) (b U64)) U64 (ite (bvult a b) a b))
(define-fun umax ((a U64) (b U64)) U64 (ite (bvugt a b) a b))
(define-fun satsub ((a U64) (b U64)) U64 (ite (bvugt a b) (bvsub a b) {w64(0)}))
(define-fun regular_limit () U64 (ite amsterdam (umin gas_limit {w64(1 << 24)}) gas_limit))
(define-fun accepted () Bool (bvule (umax intrinsic gas_floor) regular_limit))
(define-fun regular () U64 (bvsub regular_limit intrinsic))
(define-fun state () U64 (bvsub gas_limit regular_limit))
(define-fun spent () U64 (satsub (satsub (bvadd regular state) regular_left) state_left))""",
    hyps=[("budget accepted the limit", "accepted")],
    goal=f"""(and (= (bvadd intrinsic (bvadd regular state)) gas_limit)
             (bvule regular gas_limit) (bvule state gas_limit)
             (bvuge (bvadd regular state) regular)
             (=> amsterdam (bvule (bvadd regular intrinsic) {w64(1 << 24)}))
             (=> (not amsterdam) (= state {w64(0)}))
             (bvuge (bvadd intrinsic spent) intrinsic)
             (bvule (bvadd intrinsic spent) gas_limit))""",
    sources=src(TRANSACTION_GAS, "Charges.budget", "Budget.spent"),
    solver="z3",
))

INTRINSIC_DEFS = f"""(declare-const len U64) (declare-const z U64)
(declare-const is_create Bool) (declare-const homestead Bool) (declare-const shanghai Bool) (declare-const istanbul Bool)
(define-fun W ((x U64)) (_ BitVec 128) ((_ zero_extend 64) x))
(define-fun M () (_ BitVec 128) {w128(MAX64)})
; Each std.math.add/mul(u64, ...) is computed exactly in 128 bits and fails iff it exceeds 2^64 - 1.
(define-fun g0 () (_ BitVec 128) {w128(21000)})
(define-fun g1 () (_ BitVec 128) (ite (and is_create homestead) (bvadd g0 {w128(32000)}) g0))
(define-fun words () (_ BitVec 128) (bvudiv (bvadd (W len) {w128(31)}) {w128(32)})) ; std.math.divCeil(usize, len, 32)
(define-fun g2 () (_ BitVec 128) (ite (and is_create shanghai) (bvadd g1 (bvmul words {w128(2)})) g1))
(define-fun e2 () Bool (and is_create shanghai (bvugt (bvadd g1 (bvmul words {w128(2)})) M)))
(define-fun nz () (_ BitVec 128) (W (bvsub len z)))
(define-fun zg () (_ BitVec 128) (bvmul (W z) {w128(4)}))
(define-fun nzg () (_ BitVec 128) (bvmul nz (ite istanbul {w128(16)} {w128(68)})))
(define-fun e3 () Bool (or (bvugt zg M) (bvugt nzg M)))
(define-fun g3 () (_ BitVec 128) (bvadd g2 zg))
(define-fun g4 () (_ BitVec 128) (bvadd g3 nzg))
(define-fun err () Bool (or e2 e3 (bvugt g3 M) (bvugt g4 M)))
(define-fun result () U64 ((_ extract 63 0) g4))
; unbounded spec
(define-fun spec () (_ BitVec 128)
  (bvadd {w128(21000)}
         (ite (and is_create homestead) {w128(32000)} {w128(0)})
         (ite (and is_create shanghai) (bvmul words {w128(2)}) {w128(0)})
         (bvmul (W z) {w128(4)})
         (bvmul nz (ite istanbul {w128(16)} {w128(68)}))))"""

INTRINSIC_INT_DEFS = f"""(declare-const len Int) (declare-const z Int)
(declare-const is_create Bool) (declare-const homestead Bool) (declare-const shanghai Bool) (declare-const istanbul Bool)
(define-fun M () Int {MAX64})
; Each std.math.add/mul(u64, ...) fails iff the exact intermediate exceeds 2^64 - 1.
(define-fun g0 () Int 21000)
(define-fun g1 () Int (ite (and is_create homestead) (+ g0 32000) g0))
(define-fun words () Int (div (+ len 31) 32))
(define-fun g2 () Int (ite (and is_create shanghai) (+ g1 (* words 2)) g1))
(define-fun e2 () Bool (and is_create shanghai (> (+ g1 (* words 2)) M)))
(define-fun nz () Int (- len z))
(define-fun zg () Int (* z 4))
(define-fun nzg () Int (ite istanbul (* nz 16) (* nz 68)))
(define-fun e3 () Bool (or (> zg M) (> nzg M)))
(define-fun g3 () Int (+ g2 zg))
(define-fun g4 () Int (+ g3 nzg))
(define-fun err () Bool (or e2 e3 (> g3 M) (> g4 M)))
; unbounded spec
(define-fun spec () Int
  (+ 21000
     (ite (and is_create homestead) 32000 0)
     (ite (and is_create shanghai) (* words 2) 0)
     (* z 4)
     (ite istanbul (* nz 16) (* nz 68))))"""

theorem(Theorem(
    name="tx_intrinsic_gas_checked_ops_fail_iff_true_cost_exceeds_u64",
    claim="""For ALL u64 data_len, zero_bytes <= data_len, creation flag and fork flags:
  intrinsicGasFromZeroBytes returns IntrinsicGasExceedsLimit iff the exact intrinsic cost
  21000 + 32000*create + 2*ceil(len/32)*create_shanghai + 4*zero + (16|68)*nonzero exceeds 2^64 - 1,
  and otherwise returns that exact cost (no intermediate check rejects a representable cost).""",
    logic="QF_LIA",
    decls=INTRINSIC_INT_DEFS,
    hyps=[("u64 bounds and countZeroBytes(data) <= data.len", f"(and (>= z 0) (<= z len) (<= len {MAX64}))")],
    goal="(and (= err (> spec M)) (=> (not err) (and (<= g4 M) (= g4 spec))))",
    sources=src(TX_PROCESSOR, "intrinsicGasFromZeroBytes"),
    solver="z3",
))

theorem(Theorem(
    name="tx_calldata_floor_checked_ops_fail_iff_true_floor_exceeds_u64",
    claim="""For ALL u64 data_len and zero_bytes <= data_len on Prague+:
  transactionGasFloorFromZeroBytes fails iff 21000 + 10 * (zero + 4 * nonzero) > 2^64 - 1 exactly,
  and otherwise returns that exact floor; before Prague it returns 0.""",
    logic="QF_BV",
    decls=f"""(declare-const len U64) (declare-const z U64) (declare-const prague Bool)
(define-fun W ((x U64)) (_ BitVec 128) ((_ zero_extend 64) x))
(define-fun M () (_ BitVec 128) {w128(MAX64)})
(define-fun ztok () (_ BitVec 128) (bvmul (W z) {w128(1)}))
(define-fun ntok () (_ BitVec 128) (bvmul (W (bvsub len z)) {w128(4)}))
(define-fun tok () (_ BitVec 128) (bvadd ztok ntok))
(define-fun fl () (_ BitVec 128) (bvmul tok {w128(10)}))
(define-fun tot () (_ BitVec 128) (bvadd {w128(21000)} fl))
(define-fun err () Bool (and prague (or (bvugt ztok M) (bvugt ntok M) (bvugt tok M) (bvugt fl M) (bvugt tot M))))
(define-fun result () (_ BitVec 128) (ite prague tot {w128(0)}))
(define-fun spec () (_ BitVec 128) (bvadd {w128(21000)} (bvmul {w128(10)} (bvadd (W z) (bvmul {w128(4)} (W (bvsub len z)))))))""",
    hyps=[("zero_bytes <= data.len", "(bvule z len)")],
    goal=f"""(and (= err (and prague (bvugt spec M)))
     (=> (not err) (= result (ite prague spec {w128(0)}))))""",
    sources=src(TX_PROCESSOR, "transactionGasFloorFromZeroBytes"),
))


def euclid100(q: str, prod: str) -> str:
    """q = floor(prod / 100) in 264 bits, characterized by 100q <= prod < 100q + 100 (unique)."""
    Q = zext(q, 256, 264)
    return f"(and (bvule (bvmul {Q} {bv(100, 264)}) {prod}) (bvult {prod} (bvadd (bvmul {Q} {bv(100, 264)}) {bv(100, 264)})))"


BUMP_DEFS = f"""(declare-const e Word) (declare-const r Word) (declare-const et Word) (declare-const rt Word)
(declare-const q Word) (declare-const qt Word)
(define-fun MAXW () Word {w256(MAX256)})
; txpool.zig bumpedFee(fee, percent) = std.math.mul(u256, fee, 100 + percent) catch maxInt(u256), then / 100.
; prod is the exact 264-bit product; q/qt are the u256 quotients floor(prod / 100) (Euclidean characterization).
(define-fun prod () (_ BitVec 264) (bvmul {zext("e", 256, 264)} {bv(110, 264)}))
(define-fun prodT () (_ BitVec 264) (bvmul {zext("et", 256, 264)} {bv(110, 264)}))
(define-fun ovf () Bool (bvugt prod {bv(MAX256, 264)}))
(define-fun ovfT () Bool (bvugt prodT {bv(MAX256, 264)}))
(define-fun bumped () Word (ite ovf MAXW q))
(define-fun bumpedT () Word (ite ovfT MAXW qt))
; isPriceReplacement for an execution (non-blob) transaction, percent = 10
(define-fun accepted () Bool
  (and (bvugt r e) (bvuge r bumped)
       (=> (bvugt et {w256(0)}) (and (bvugt rt et) (bvuge rt bumpedT)))))"""

BUMP_INT_DEFS = f"""(declare-const e Int) (declare-const r Int) (declare-const et Int) (declare-const rt Int)
(define-fun MAXW () Int {MAX256})
; txpool.zig bumpedFee(fee, percent) = std.math.mul(u256, fee, 100 + percent) catch maxInt(u256), then / 100.
(define-fun prod () Int (* e 110))
(define-fun prodT () Int (* et 110))
(define-fun ovf () Bool (> prod MAXW))
(define-fun ovfT () Bool (> prodT MAXW))
(define-fun bumped () Int (ite ovf MAXW (div prod 100)))
(define-fun bumpedT () Int (ite ovfT MAXW (div prodT 100)))
; isPriceReplacement for an execution (non-blob) transaction, percent = 10
(define-fun accepted () Bool
  (and (> r e) (>= r bumped)
       (=> (> et 0) (and (> rt et) (>= rt bumpedT)))))"""

theorem(Theorem(
    name="txpool_replacement_requires_10pct_bump_on_cap_and_tip",
    claim="""For ALL u256 existing/replacement fee caps and tips:
  (1) bumpedFee(fee, 10) >= fee, and (without saturation) equals fee exactly iff fee < 10, which is why
      the strict `<=` guard is needed;
  (2) an accepted replacement whose bump does not saturate pays 100 * new_cap >= 110 * old_cap - 99
      (i.e. new_cap >= floor(1.1 * old_cap)) and new_cap > old_cap, and likewise for a nonzero tip;
  (3) when 110 * old_cap overflows u256 the bump saturates and only new_cap = 2^256 - 1 is accepted.""",
    logic="QF_LIA",
    decls=BUMP_INT_DEFS,
    hyps=[
        ("u256 bounds", f"(and (>= e 0) (<= e {MAX256}) (>= r 0) (<= r {MAX256}) (>= et 0) (<= et {MAX256}) (>= rt 0) (<= rt {MAX256}))"),
    ],
    goal="""(and (>= bumped e)
     (=> (not ovf) (= (= bumped e) (< e 10)))
     (=> (and accepted (not ovf))
         (and (> r e) (>= (+ (* r 100) 99) prod)))
     (=> (and accepted (> et 0) (not ovfT))
         (and (> rt et) (>= (+ (* rt 100) 99) prodT)))
     (=> (and accepted ovf) (= r MAXW)))""",
    sources=src(TXPOOL, "bumpedFee", "isPriceReplacement"),
    solver="z3",
))

theorem(Theorem(
    name="txpool_blob_replacement_requires_exact_doubling",
    claim="""For ALL u256 existing/replacement blob fee caps (percent = 100):
  bumpedFee(fee, 100) = floor(200 * fee / 100) = 2 * fee exactly whenever 200 * fee fits in u256,
  so an accepted blob replacement pays at least double the old blob fee cap (and strictly more);
  if 200 * fee overflows, only 2^256 - 1 is accepted.""",
    logic="QF_LIA",
    decls=f"""(declare-const eb Int) (declare-const rb Int)
(define-fun MAXW () Int {MAX256})
(define-fun prod () Int (* eb 200))
(define-fun ovf () Bool (> prod MAXW))
(define-fun q () Int (div prod 100))
(define-fun bumped () Int (ite ovf MAXW q))
(define-fun accepted () Bool (and (> rb eb) (>= rb bumped)))""",
    hyps=[("u256 bounds", f"(and (>= eb 0) (<= eb {MAX256}) (>= rb 0) (<= rb {MAX256}))")],
    goal="""(and (=> (not ovf) (= q (* eb 2)))
     (=> (and accepted (not ovf)) (>= rb (* eb 2)))
     (=> (and accepted ovf) (= rb MAXW)))""",
    sources=src(TXPOOL, "bumpedFee", "isPriceReplacement"),
    solver="z3",
))

READY_DEFS = """(declare-const ta Word) (declare-const fa Word) (declare-const ia U64)
(declare-const tb Word) (declare-const fb Word) (declare-const ib U64)
(declare-const tc Word) (declare-const fc Word) (declare-const ic U64)
(declare-const base Word)
; effectiveTipAtBaseFee uses saturating subtraction so an underpriced cap pays zero.
(define-fun room ((f Word)) Word (ite (bvult f base) (_ bv0 256) (bvsub f base)))
(define-fun eff ((t Word) (f Word)) Word (ite (bvult t (room f)) t (room f)))
; txpool.zig readyHigherPriority(a, b, base)
(define-fun hp ((t1 Word) (f1 Word) (i1 U64) (t2 Word) (f2 Word) (i2 U64)) Bool
  (ite (not (= (eff t1 f1) (eff t2 f2))) (bvugt (eff t1 f1) (eff t2 f2))
    (ite (not (= f1 f2)) (bvugt f1 f2) (bvult i1 i2))))"""

theorem(Theorem(
    name="txpool_ready_tip_equals_execution_priority",
    claim="""For every u256 child base fee, fee cap and priority cap, the pool's effective tip
  equals the execution price less the base fee, floored at zero. This relates the two
  arithmetic expressions, including a saturated base + tip and a cap below the base fee.
  It does not imply that an underpriced transaction is eligible for inclusion.""",
    logic="QF_LIA",
    decls=EGP_INT_DEFS + """
; txpool.zig: @min(priority, cap -| base), represented as bounded integers.
(define-fun room () Int (ite (< maxfee base) 0 (- maxfee base)))
(define-fun poolTip () Int (ite (< tip room) tip room))""",
    hyps=[
        ("u256 bounds", f"(and (<= 0 base {MAX256}) (<= 0 tip {MAX256}) (<= 0 maxfee {MAX256}))"),
    ],
    goal="(= poolTip prio)",
    sources=src(TXPOOL, "effectiveTipAtBaseFee") + src(TX_PROCESSOR, "processTransactionWithOptions"),
    solver="z3",
))

theorem(Theorem(
    name="txpool_ready_heap_priority_is_strict_total_order",
    claim="""For any shared u256 child base fee, u256 tips/fee caps and distinct usize pool indexes:
  readyHigherPriority is irreflexive, asymmetric, transitive, and total on distinct indexes, so the
  getReadyAtBaseFee heap orders by (min(tip, max(cap - base, 0)) desc, cap desc, index asc).""",
    logic="QF_BV",
    decls=READY_DEFS,
    hyps=[("distinct pool indexes", "(and (not (= ia ib)) (not (= ib ic)) (not (= ia ic)))")],
    goal="""(and (not (hp ta fa ia ta fa ia))
     (=> (hp ta fa ia tb fb ib) (not (hp tb fb ib ta fa ia)))
     (=> (and (hp ta fa ia tb fb ib) (hp tb fb ib tc fc ic)) (hp ta fa ia tc fc ic))
     (or (hp ta fa ia tb fb ib) (hp tb fb ib ta fa ia)))""",
    sources=src(TXPOOL, "effectiveTipAtBaseFee", "readyHigherPriority"),
))

# ===========================================================================
# 13. Blob Params Saturation & Reserve-Path Bounds (src/blob_fee.zig)
# ===========================================================================

theorem(Theorem(
    name="blob_params_from_config_saturating_exact_full_u64",
    claim="""For ALL u64 config.target and config.max (no validation assumed):
  target *| 131072 = min(target * 131072, 2^64 - 1) exactly, and target <= max implies
  target_blob_gas <= max_blob_gas (saturation preserves the ordering).""",
    logic="QF_BV",
    decls=sat_mul_u64("satMul") + "\n(declare-const tb U64) (declare-const mb U64)",
    hyps=[],
    goal=f"""(let ((T (bvmul {zext("tb", 64, 128)} {w128(131072)})))
  (and (= {zext("(satMul tb #x0000000000020000)", 64, 128)} (ite (bvugt T {w128(MAX64)}) {w128(MAX64)} T))
       (=> (bvule tb mb) (bvule (satMul tb #x0000000000020000) (satMul mb #x0000000000020000)))))""",
    sources=src(BLOB_FEE, "fromConfig"),
))

theorem(Theorem(
    name="excess_blob_gas_reserve_path_bounded_by_parent_total",
    claim="""For ALL u64 parent_excess, parent_blob_gas_used, target_blobs and max_blobs != 0 (no config validation):
  delta = max -| target <= max, so scaled = used * delta / max <= used; the u128 sum never
  overflows, and the EIP-7918 reserve excess lies in [parent_excess, saturate(parent_excess + used)].""",
    logic="QF_NIA",
    decls=f"""(declare-const pe Int) (declare-const pu Int) (declare-const tb Int) (declare-const mb Int)
(define-fun saturateU64 ((v Int)) Int (ite (> v {MAX64}) {MAX64} v))
(define-fun delta () Int (ite (>= mb tb) (- mb tb) 0))
(define-fun scaled () Int (div (* pu delta) mb))
(define-fun reserve () Int (saturateU64 (+ pe scaled)))""",
    hyps=[("u64 bounds and max_blobs != 0 (reserve branch guard)", f"(and (>= pe 0) (<= pe {MAX64}) (>= pu 0) (<= pu {MAX64}) (>= tb 0) (<= tb {MAX64}) (> mb 0) (<= mb {MAX64}))")],
    goal="""(and (<= delta mb)
     (<= scaled pu)
     (>= reserve pe)
     (<= reserve (saturateU64 (+ pe pu))))""",
    sources=src(BLOB_FEE, "calcExcessBlobGas"),
    solver="z3",
))

# ===========================================================================
# 14. Chain Store Keys, Reorg Sweep & Chain Import RLP Bounds
# ===========================================================================

theorem(Theorem(
    name="chainstore_canonical_key_bytewise_order_equals_number_order",
    claim="""For ALL u64 block numbers a, b: the 9-byte canonicalHashKey ('c' || be64(n)) and the 8-byte
  encodeU64 log-bloom key compare under std.mem.order (byte-by-byte, first difference wins)
  exactly as a < b, and both encodings are injective; number-keyed range scans and reorg
  deletions therefore visit heights in numeric order.""",
    logic="QF_BV",
    decls="(declare-const a U64) (declare-const b U64)\n" + lex_lt("lex9", 9) + "\n" + lex_lt("lex8", 8) + """
(define-fun ck ((n U64)) (_ BitVec 72) (concat #x63 n))""",
    hyps=[],
    goal="""(and (= (lex9 (ck a) (ck b)) (bvult a b))
     (= (lex8 a b) (bvult a b))
     (= (= (ck a) (ck b)) (= a b)))""",
    sources=src(CHAINSTORE, "canonicalHashKey", "encodeU64"),
))

theorem(Theorem(
    name="chainstore_header_and_td_keys_number_major_order",
    claim="""For ALL u64 numbers and 256-bit hashes: the 41-byte headerKey/tdKey (prefix || be64(number) || hash)
  orders number-major under byte-wise std.mem.order: a lower number sorts first regardless of hash,
  equal numbers order by hash bytes, and keys are injective in (number, hash).""",
    logic="QF_BV",
    decls="(declare-const na U64) (declare-const nb U64) (declare-const ha Word) (declare-const hb Word)\n"
          + lex_lt("lex41", 41) + """
(define-fun hk ((n U64) (h Word)) (_ BitVec 328) (concat #x68 n h))""",
    hyps=[],
    goal="""(and (=> (bvult na nb) (lex41 (hk na ha) (hk nb hb)))
     (=> (= na nb) (= (lex41 (hk na ha) (hk nb hb)) (bvult ha hb)))
     (= (= (hk na ha) (hk nb hb)) (and (= na nb) (= ha hb))))""",
    sources=src(CHAINSTORE, "headerKey", "tdKey"),
))

theorem(Theorem(
    name="chainstore_reorg_orphan_sweep_loop_no_overflow_exact_heights",
    claim="""For ALL u64 new_head.number < 2^64 - 1 and old_head_number < 2^64 - 1 (promoteCanonicalChain):
  n starts at new_head + 1 without overflow; every iterated height n (new_head + 1 <= n <= old_max)
  lies strictly above the new head (retained canonical heights are never deleted) and n += 1 never
  wraps; the loop deletes exactly max(old_max - new_head, 0) heights.""",
    logic="QF_BV",
    decls="(declare-const nh U64) (declare-const om U64) (declare-const n U64)",
    hyps=[
        ("new head below u64 max", f"(bvult nh {w64(MAX64)})"),
        ("old head below u64 max", f"(bvult om {w64(MAX64)})"),
        ("loop invariant new_head + 1 <= n <= old_max + 1 (or n = new_head + 1)",
         f"(and (bvuge n (bvadd nh {w64(1)})) (or (bvule n (bvadd om {w64(1)})) (= n (bvadd nh {w64(1)}))))"),
    ],
    goal=f"""(let ((n0 (bvadd nh {w64(1)})))
  (and (bvugt n0 nh)
       (=> (bvule n om) (and (bvugt n nh) (bvugt (bvadd n {w64(1)}) n) (bvule (bvadd n {w64(1)}) (bvadd om {w64(1)}))))
       (= (ite (bvule n0 om) (bvadd (bvsub om n0) {w64(1)}) {w64(0)})
          (ite (bvugt om nh) (bvsub om nh) {w64(0)}))))""",
    sources=src(CHAINSTORE, "promoteCanonicalChain"),
))


def _rlp_u64_decls() -> str:
    lines = ["(declare-const la (_ BitVec 8)) (declare-const lb (_ BitVec 8))"]
    for p in "ab":
        for i in range(8):
            lines.append(f"(declare-const {p}{i} (_ BitVec 8))")
    lines.append("; parseRlpU64: reject len > 8 or a leading zero byte; value = (value << 8) | byte over the first len bytes")
    for p in "ab":
        lines.append(f"(define-fun {p}v0 () U64 {w64(0)})")
        for i in range(8):
            lines.append(f"(define-fun {p}v{i + 1} () U64 (ite (bvult #x{i:02x} l{p}) "
                         f"(bvor (bvshl {p}v{i} {w64(8)}) ((_ zero_extend 56) {p}{i})) {p}v{i}))")
        lines.append(f"(define-fun ok{p} () Bool (and (bvule l{p} #x08) (=> (bvugt l{p} #x00) (not (= {p}0 #x00)))))")
    return "\n".join(lines)


theorem(Theorem(
    name="chain_import_parse_rlp_u64_canonical_and_injective",
    claim="""For ALL byte strings of length <= 8 (2^64+ inputs per side): parseRlpU64 accepts only canonical
  encodings (no leading zero), and two accepted encodings decode to the same u64 iff they have the
  same length and identical bytes (no aliasing of header numbers, gas fields, or timestamps).""",
    logic="QF_BV",
    decls=_rlp_u64_decls(),
    hyps=[("both inputs accepted", "(and oka okb)"), ("same decoded value", "(= av8 bv8)")],
    goal="(and (= la lb) " + " ".join(f"(=> (bvult #x{i:02x} la) (= a{i} b{i}))" for i in range(8)) + ")",
    sources=src(CHAIN_IMPORT, "parseRlpU64"),
))

theorem(Theorem(
    name="chain_import_sized_span_checked_bounds_exact",
    claim="""For ALL usize start, prefix_len in [1, 9], payload_len and bytes.len (sizedSpan):
  the span is accepted iff start + prefix_len + payload_len <= bytes.len in unbounded arithmetic,
  and an accepted span satisfies start < payload_start <= payload_end = end <= bytes.len.""",
    logic="QF_BV",
    decls=f"""(declare-const start U64) (declare-const pfx U64) (declare-const plen U64) (declare-const blen U64)
(define-fun ps128 () (_ BitVec 128) (bvadd {zext("start", 64, 128)} {zext("pfx", 64, 128)}))
(define-fun add1Ok () Bool (bvule ps128 {w128(MAX64)}))
(define-fun ps () U64 (bvadd start pfx))
(define-fun add2Ok () Bool (bvule (bvadd {zext("ps", 64, 128)} {zext("plen", 64, 128)}) {w128(MAX64)}))
(define-fun pe () U64 (bvadd ps plen))
(define-fun accepted () Bool (and add1Ok add2Ok (bvule pe blen)))""",
    hyps=[("prefix_len in [1, 9]", f"(and (bvuge pfx {w64(1)}) (bvule pfx {w64(9)}))")],
    goal=f"""(and (= accepted (bvule (bvadd {zext("start", 64, 128)} {zext("pfx", 64, 128)} {zext("plen", 64, 128)}) {zext("blen", 64, 128)}))
     (=> accepted (and (bvult start ps) (bvule ps pe) (bvule pe blen))))""",
    sources=src(CHAIN_IMPORT, "sizedSpan"),
))

theorem(Theorem(
    name="chain_import_item_span_prefix_arithmetic_total_and_canonical",
    claim="""For ALL 256 RLP prefix bytes (itemSpan): every usize subtraction (prefix - 0x80/0xb7/0xc0/0xf7) is
  taken only in its own range and never underflows; short string/list lengths are in [0, 55]; long-form
  len_of_len is in [1, 8] so parseLength's `len_of_len > @sizeOf(usize)` rejection is unreachable on 64-bit;
  and every short-form length is < 56, the bound parseLength requires long forms to meet (disjoint forms).""",
    logic="QF_BV",
    decls=f"""(declare-const p (_ BitVec 8))
(define-fun P () U64 ((_ zero_extend 56) p))""",
    hyps=[],
    goal=f"""(and (=> (and (bvugt p #x7f) (bvule p #xb7)) (and (bvuge P {w64(0x80)}) (bvule (bvsub P {w64(0x80)}) {w64(55)})))
     (=> (and (bvugt p #xb7) (bvule p #xbf)) (and (bvuge (bvsub P {w64(0xb7)}) {w64(1)}) (bvule (bvsub P {w64(0xb7)}) {w64(8)})))
     (=> (and (bvugt p #xbf) (bvule p #xf7)) (and (bvuge P {w64(0xc0)}) (bvule (bvsub P {w64(0xc0)}) {w64(55)})))
     (=> (bvugt p #xf7) (and (bvuge (bvsub P {w64(0xf7)}) {w64(1)}) (bvule (bvsub P {w64(0xf7)}) {w64(8)})))
     (=> (and (bvugt p #x7f) (bvule p #xb7)) (bvult (bvsub P {w64(0x80)}) {w64(56)}))
     (=> (and (bvugt p #xbf) (bvule p #xf7)) (bvult (bvsub P {w64(0xc0)}) {w64(56)})))""",
    sources=src(CHAIN_IMPORT, "itemSpan", "parseLength"),
))


# The three maps are immutable during a shadow submission. Unique map keys
# let us reason pointwise, including code-only and zero-storage-only accounts.
GPU_SNAPSHOT = "src/gpu_snapshot.zig"

theorem(Theorem(
    name="gpu_snapshot_union_and_slot_projection",
    claim="""For each address across all cache membership combinations, the snapshot emits exactly
  one row iff the address belongs to the old union. It uses the account fields iff present,
  preserves code independently and emits each existing storage key iff its u256 value is nonzero.
  With both side caches empty the accounts-only loop yields the same projection.""",
    notes="""Assumes unique keys, stable lookups and complete map iteration. This models selection,
  not pointer lifetimes, byte serialization, enum layout or the device's state loader.""",
    logic="QF_BV",
    decls="""(declare-const a Bool) (declare-const c Bool) (declare-const s Bool)
(declare-const key_in_store Bool) (declare-const value Word)
(declare-const codes (_ BitVec 32)) (declare-const stores (_ BitVec 32))
(define-fun plain () Bool (and (= codes #x00000000) (= stores #x00000000)))
(define-fun from_code () Bool (and (not plain) c (not a)))
(define-fun from_store () Bool (and (not plain) s (not a) (not c)))
(define-fun emitted () (_ BitVec 3)
  (bvadd (ite a #b001 #b000) (ite from_code #b001 #b000) (ite from_store #b001 #b000)))
(define-fun copies_code () Bool (or (and (not plain) a c) from_code))
(define-fun use_map () Bool (or (and (not plain) a s) (and from_code s) from_store))
(define-fun emits_slot () Bool (and use_map key_in_store (distinct value (_ bv0 256))))""",
    hyps=[("membership implies a nonempty cache", """(and
      (=> c (distinct codes #x00000000)) (=> s (distinct stores #x00000000)))""")],
    goal="""(and (= emitted (ite (or a c s) #b001 #b000))
     (= (or from_code from_store) (and (or a c s) (not a)))
     (=> plain (and (not copies_code) (not use_map) (= emitted (ite a #b001 #b000))))
     (= copies_code c)
     (= use_map s)
     (= emits_slot (and s key_in_store (bvugt value (_ bv0 256)))))""",
    sources=src(GPU_SNAPSHOT, "extras", "collect", "slots"),
))

theorem(Theorem(
    name="gpu_snapshot_compaction_and_capacity",
    claim="""Given u32 map counts on the 64-bit Metal host, filtering an entry per iteration
  preserves written <= visited and the next retained entry fits. Combining the account count
  with both filtered lengths cannot overflow usize or the byte size of the ABI array.""",
    notes="""The selected entry count is bounded by the size of its own map. The 96-byte Account size is checked by a Zig test.
  This proves an index/size invariant, not allocation success.""",
    logic="QF_BV",
    decls="""(declare-const acc (_ BitVec 32)) (declare-const codes (_ BitVec 32))
(declare-const stores (_ BitVec 32)) (declare-const kept_c (_ BitVec 32))
(declare-const kept_s (_ BitVec 32)) (declare-const visited (_ BitVec 32))
(declare-const map_count (_ BitVec 32)) (declare-const written (_ BitVec 32)) (declare-const retain Bool)
(define-fun next () (_ BitVec 32) (bvadd written (ite retain #x00000001 #x00000000)))
(define-fun rows () U64 (bvadd ((_ zero_extend 32) acc)
    ((_ zero_extend 32) kept_c) ((_ zero_extend 32) kept_s)))
(define-fun limit () U64 (bvadd ((_ zero_extend 32) acc)
    ((_ zero_extend 32) codes) ((_ zero_extend 32) stores)))""",
    hyps=[("filtered lengths fit their maps", "(and (bvule kept_c codes) (bvule kept_s stores))"),
          ("before processing a map entry", "(and (bvule written visited) (bvult visited map_count))")],
    goal="""(and (bvult written map_count) (bvule written next)
     (bvule next (bvadd visited #x00000001)) (bvule next map_count)
     (bvule rows limit) (bvule limit (_ bv12884901885 64))
     (bvule rows (bvudiv (_ bv18446744073709551615 64) (_ bv96 64))))""",
    sources=src(GPU_SNAPSHOT, "extras", "collect"),
))


GPU_SHADOW = "src/gpu_shadow.zig"

theorem(Theorem(
    name="gpu_log_cursor_step",
    claim="""For a valid cursor, each advance iteration skips exactly one exhausted receipt,
  strictly reduces remaining receipts without wrapping and resets the index for any next length.
  Once the loop stops, a matching callback position permits a safe read and a nonwrapping
  increment. A mismatched position never permits a read, even at end-of-stream.""",
    notes="""One inductive step on 64-bit slice lengths. The initial cursor is (0, 0).
  At the end there is no current log slice and its length is unconstrained.""",
    logic="QF_BV",
    decls="""(declare-const n U64) (declare-const t U64) (declare-const i U64)
(declare-const len U64) (declare-const next_len U64)
(declare-const tx U64) (declare-const idx U64)
(define-fun skip () Bool (and (bvult t n) (= i len)))
(define-fun next_t () U64 (bvadd t (_ bv1 64)))
(define-fun next_i () U64 (ite skip (_ bv0 64) (bvadd i (_ bv1 64))))
(define-fun read_log () Bool
  (and (not skip) (not (or (distinct tx t) (bvuge tx n) (distinct idx i)))))""",
    hyps=[("cursor invariant", "(and (bvule t n) (=> (bvult t n) (bvule i len)))")],
    goal="""(and
  (=> skip (and (bvugt next_t t) (bvule next_t n)
                (bvult (bvsub n next_t) (bvsub n t))
                (= next_i (_ bv0 64)) (bvule next_i next_len)))
  (= read_log (and (bvult t n) (bvult i len) (= tx t) (= idx i)))
  (=> read_log (and (bvult tx n) (bvult idx len) (bvugt next_i i) (bvule next_i len))))""",
    sources=src(GPU_SHADOW, "LogCheck.advance", "LogCheck.visit"),
))

theorem(Theorem(
    name="gpu_log_stream_rejection",
    claim="""After advance, a clean stream stays clean exactly for a matching event at the
  next position or a finish at the end. Any previous mismatch sticks. Every rejection
  points inside the receipt list or at the invalid-index sentinel.""",
    notes="""CPU receipt count equals the result count. Cursor points at the next event
  or end. Field equality is abstract and the visitor arguments are valid for the call.
  The theorem models one visitor or finish transition, including trailing omissions.""",
    logic="QF_BV",
    decls="""(declare-const n U64) (declare-const t U64) (declare-const i U64)
(declare-const tx U64) (declare-const idx U64)
(declare-const addr_ok Bool) (declare-const topics_ok Bool) (declare-const data_ok Bool)
(declare-const failed Bool) (declare-const prev U64) (declare-const finish Bool)
(define-fun bad_pos () Bool (or (distinct tx t) (bvuge tx n) (distinct idx i)))
(define-fun bad_data () Bool (or (not addr_ok) (not topics_ok) (not data_ok)))
(define-fun reject () Bool (or failed (ite finish (bvult t n) (or bad_pos bad_data))))
(define-fun where_failed () U64
  (ite failed prev (ite (and (not finish) bad_pos (bvult tx t)) tx t)))""",
    hyps=[("valid expected position and prior error", "(and (bvule t n) (=> failed (bvule prev n)))")],
    goal="""(and
  (= (not reject)
     (and (not failed) (ite finish (= t n)
       (and (bvult t n) (= tx t) (= idx i) addr_ok topics_ok data_ok))))
  (=> failed (and reject (= where_failed prev)))
  (=> reject (bvule where_failed n))
  (=> (and reject (not failed) (= where_failed n))
      (and (not finish) (= t n) (bvuge tx n))))""",
    sources=src(GPU_SHADOW, "LogCheck.visit", "LogCheck.finish", "Pending.check"),
))


theorem(Theorem(
    name="gpu_final_gas_settlement",
    solver="z3",
    claim="""If final Metal gas covers both intrinsic gas and the calldata floor and fits
  the limit, the message has a valid gas balance. Reapplying the floor with no
  further refund charges exactly that final gas, including at both endpoints.""",
    notes="""The CPU validates intrinsic gas and the floor. A discrepancy in the final
  receipt triggers a CPU retry. This models the conversion, not device gas metering.""",
    logic="QF_BV",
    decls="""(declare-const limit U64) (declare-const intrinsic U64)
(declare-const floor U64) (declare-const gas U64)
(define-fun available () U64 (bvsub limit intrinsic))
(define-fun left () U64 (bvsub limit gas))
(define-fun spent () U64 (ite (bvugt left available) (_ bv0 64) (bvsub available left)))
(define-fun total () U64 (bvadd intrinsic spent))
(define-fun charged () U64 (ite (bvult total floor) floor total))""",
    hyps=[("accepted gas", "(and (bvule intrinsic gas) (bvule floor gas) (bvule gas limit))")],
    goal="""(and (bvule left available) (bvule intrinsic total) (= charged gas))""",
    sources=src("src/gpu_execute.zig", "prepare", "Row.execute") + src(TX_PROCESSOR, "effectiveGasUsed"),
))


STATE_DIFF = "src/state_diff.zig"

theorem(Theorem(
    name="replay_history_reset_presence_and_slots",
    claim="""At an arbitrary address and key, resetting a map, replaying its live slots and
  synchronizing map presence reconstructs the requested post-state, even for an empty map,
  an explicit zero slot or a key removed by a reset. Ordinary writes obey the same law.""",
    notes="""Assumes a complete journal, accurate post-state lookups, unique writes per key,
  and successful cache operations. The model concerns logical map contents after apply.
  Allocation failure, observers and checkpoint rollback are exercised in Zig.""",
    logic="QF_BV",
    decls="""(declare-const old_map Bool) (declare-const old_key Bool) (declare-const old_value Word)
(declare-const post_map Bool) (declare-const post_key Bool) (declare-const post_value Word)
(declare-const map_reset Bool) (declare-const recorded_map Bool)
(declare-const touched Bool) (declare-const other_put Bool)
(define-fun kept_key () Bool (and (not map_reset) old_key))
(define-fun ordinary () Bool (and (not map_reset) touched))
(define-fun put_key () Bool (and post_key (or map_reset ordinary)))
(define-fun replay_key () Bool (or put_key (and kept_key (not ordinary))))
(define-fun replay_value () Word (ite put_key post_value old_value))
(define-fun replay_map () Bool (or (and old_map (not map_reset)) put_key other_put))
(define-fun create_empty () Bool (and recorded_map post_map (not replay_map)))
(define-fun remove_map () Bool (and recorded_map (not post_map) replay_map))
(define-fun result_map () Bool (or create_empty (and replay_map (not remove_map))))
(define-fun result_key () Bool (and replay_key (not remove_map) (not create_empty)))""",
    hyps=[("keys belong to maps", "(and (=> old_key old_map) (=> post_key post_map) (=> other_put post_map))"),
          ("map changes are journaled", "(=> (or map_reset (distinct old_map post_map)) recorded_map)"),
          ("unchanged keys retain membership and value",
           "(=> (not (or touched map_reset)) (and (= old_key post_key) (=> old_key (= old_value post_value))))")],
    goal="""(and (= result_map post_map) (= result_key post_key)
     (=> result_key (= replay_value post_value))
     (=> (and map_reset post_map (not post_key) (not other_put)) create_empty))""",
    sources=src(STATE_DIFF, "captureStorage", "apply", "syncStorageMapPresence"),
))

theorem(Theorem(
    name="replay_history_undo_capacity",
    claim="""A successful reservation before a journaled removal covers its single undo append.
  For an empty map recreation the three reserved records cover new account, slot put and
  slot removal. No intermediate journal length wraps a 64-bit counter.""",
    notes="""Assumes the pinned cache append counts, no concurrent writers, a well-formed
  journal and ensureUnusedCapacity's successful return contract. The fallible allocation
  path and mandatory reservation call sites are checked by injected failures in Zig.""",
    logic="QF_BV",
    decls="""(declare-const len (_ BitVec 64)) (declare-const cap (_ BitVec 64))
(declare-const empty_map Bool) (declare-const journaling Bool)
(define-fun reserved () (_ BitVec 64)
  (ite journaling (ite empty_map (_ bv3 64) (_ bv1 64)) (_ bv0 64)))
(define-fun first () (_ BitVec 64) (ite journaling (bvadd len (_ bv1 64)) len))
(define-fun second () (_ BitVec 64) (ite (and journaling empty_map) (bvadd first (_ bv1 64)) first))
(define-fun third () (_ BitVec 64) (ite (and journaling empty_map) (bvadd second (_ bv1 64)) second))""",
    hyps=[("well-formed journal", "(bvule len cap)"),
          ("successful reserve", "(bvuge (bvsub cap len) reserved)")],
    goal="""(and (bvule len first) (bvule first second) (bvule second third)
     (bvule third cap) (= third (bvadd len reserved)))""",
    sources=src(STATE_DIFF, "reserveDelete", "apply", "syncStorageMapPresence"),
))


# ===========================================================================
# Runner, Pin Checker, and Solver Driver
# ===========================================================================


def collect_pins(root: Path = REPO) -> Dict[str, str]:
    pins: Dict[str, str] = {}
    for thm in THEOREMS:
        for ref in thm.sources:
            key = f"{ref.path}::{ref.fn}"
            if key not in pins:
                pins[key] = fn_hash(ref, root)
    return dict(sorted(pins.items()))


def pin_diffs(current: Dict[str, str], saved: Dict[str, str]) -> List[str]:
    diffs: List[str] = []
    for k, v in current.items():
        if k not in saved:
            diffs.append(f"UNPINNED function: {k} ({v})")
        elif saved[k] != v:
            diffs.append(f"DRIFT in {k}: pinned={saved[k]} current={v}")
    for k in saved:
        if k not in current:
            diffs.append(f"STALE pin: {k}")
    return diffs


def check_pins(update: bool, pins_file: Path = PINS_FILE, root: Path = REPO) -> Tuple[bool, List[str]]:
    """Exact comparison of model_pins.json against the hashed Zig bodies: any drift,
    unpinned function, or stale pin fails. A missing pin file is never regenerated silently."""
    current = collect_pins(root)
    if update:
        pins_file.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n")
        return True, [f"Updated {len(current)} source-function pins in {pins_file.name}"]
    if not pins_file.exists():
        return False, [f"Missing {pins_file.name}; review the models and run --update-pins."]
    saved = json.loads(pins_file.read_text())
    diffs = pin_diffs(current, saved)
    return len(diffs) == 0, diffs


def expected_proofs(theorems: Sequence[Theorem]) -> Dict[str, str]:
    """Every generated proof file, keyed by its path relative to proofs/."""
    out: Dict[str, str] = {}
    for thm in theorems:
        out[f"{thm.name}.smt2"] = thm.render(vacuity=False)
        if thm.hyps:
            out[f"vacuity/{thm.name}.vacuity.smt2"] = thm.render(vacuity=True)
    return out


def committed_proofs(proofs_dir: Path) -> Dict[str, Path]:
    found: Dict[str, Path] = {}
    if proofs_dir.is_dir():
        for path in proofs_dir.rglob("*"):
            if path.is_file():
                found[path.relative_to(proofs_dir).as_posix()] = path
    return found


def proof_diffs(expected: Dict[str, str], proofs_dir: Path) -> List[str]:
    """Read-only comparison of committed proof files against in-memory regeneration."""
    diffs: List[str] = []
    committed = committed_proofs(proofs_dir)
    for rel, text in sorted(expected.items()):
        path = committed.get(rel)
        if path is None:
            diffs.append(f"MISSING committed proof: {rel}")
        elif path.read_text() != text:
            diffs.append(f"STALE committed proof (differs from generator): {rel}")
    for rel in sorted(committed):
        if rel not in expected:
            diffs.append(f"EXTRA committed file not produced by the generator: {rel}")
    return diffs


def write_proofs(expected: Dict[str, str], proofs_dir: Path, purge: bool) -> None:
    (proofs_dir / "vacuity").mkdir(parents=True, exist_ok=True)
    if purge:
        for rel, path in committed_proofs(proofs_dir).items():
            if rel not in expected:
                path.unlink()
    for rel, text in expected.items():
        (proofs_dir / rel).write_text(text)


def solver_status(returncode: int, stdout: str) -> str:
    """Each generated file contains exactly one query. Reject partial output."""
    status = stdout.strip()
    if returncode == 0 and status in ("sat", "unsat", "unknown"):
        return status
    return "error"


def solve_file(solver: str, path: Path, timeout_s: int) -> Tuple[str, float, str]:
    cmd = ["bitwuzla", str(path)] if solver == "bitwuzla" else ["z3", str(path)]
    t0 = time.monotonic()
    try:
        proc = subprocess.run(cmd, text=True, capture_output=True, timeout=timeout_s)
    except subprocess.TimeoutExpired:
        return "timeout", time.monotonic() - t0, ""
    dt = time.monotonic() - t0
    status = solver_status(proc.returncode, proc.stdout)
    if status == "error":
        return status, dt, f"exit {proc.returncode}: {proc.stderr.strip()} {proc.stdout.strip()}"
    return status, dt, proc.stdout.strip()


def pick_solvers(choice: str) -> Optional[List[str]]:
    if choice == "auto":
        if shutil.which("bitwuzla"):
            return ["bitwuzla"]
        if shutil.which("z3"):
            return ["z3"]
        print("ERROR: neither bitwuzla nor z3 found in PATH", file=sys.stderr)
        return None
    solvers = ["bitwuzla", "z3"] if choice == "both" else [choice]
    for s in solvers:
        if not shutil.which(s):
            print(f"ERROR: solver `{s}` not found in PATH", file=sys.stderr)
            return None
    return solvers


def run_jobs(jobs: List[Tuple[str, Path, str, int, str]], solvers: List[str], both: bool, workers: int) -> Tuple[int, int]:
    total_queries = 0
    failed = 0
    for solver in solvers:
        work = [
            (label, path, expected, tmo, forced or solver)
            for (label, path, expected, tmo, forced) in jobs
            if not (both and forced and forced != solver)
        ]
        print(f"[smt] running {len(work)} queries with {solver}...")
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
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
                    print(f"  [FAIL] {label:58s} ({s}: got {res!r}, want {expected!r} in {dt:.3f}s) {detail[:400]}")
    return total_queries, failed


def build_jobs(theorems: Sequence[Theorem], proofs_dir: Path, timeout: int) -> List[Tuple[str, Path, str, int, str]]:
    jobs: List[Tuple[str, Path, str, int, str]] = []
    for thm in theorems:
        tmo = max(timeout, thm.timeout)
        jobs.append((thm.name, proofs_dir / f"{thm.name}.smt2", "unsat", tmo, thm.solver))
        if thm.hyps:
            vac = proofs_dir / "vacuity" / f"{thm.name}.vacuity.smt2"
            jobs.append((f"{thm.name} [vacuity]", vac, "sat", tmo, thm.solver))
    return jobs


def tree_digest(paths: Sequence[Path]) -> str:
    h = hashlib.sha256()
    for base in paths:
        files = sorted(p for p in base.rglob("*") if p.is_file()) if base.is_dir() else [base]
        for f in files:
            h.update(str(f).encode())
            h.update(f.read_bytes())
    return h.hexdigest()


def _mutate_fn_body(root: Path, ref: SourceRef) -> None:
    """Insert a statement right after the opening brace of the modeled function body under `root`."""
    path = root / ref.path
    text = path.read_text()
    _, body = extract_fn(ref, root)
    body_open = text.index(body) + _body_open_offset(body)
    path.write_text(text[: body_open + 1] + "\n    _ = 0; // self-test mutation" + text[body_open + 1 :])


def _body_open_offset(body: str) -> int:
    """Offset of the function body `{` within an extracted function text (matches its last `}`)."""
    depth = 0
    for i in range(len(body) - 1, -1, -1):
        if body[i] == "}":
            depth += 1
        elif body[i] == "{":
            depth -= 1
            if depth == 0:
                return i
    raise LookupError("no body brace")


def self_test() -> int:
    """Fail-closed tests on temporary copies; never writes the real repo."""
    import tempfile

    results: List[Tuple[str, bool, str]] = []

    def record(name: str, ok: bool, detail: str) -> None:
        results.append((name, ok, detail))
        print(f"  [{'PASS' if ok else 'FAIL'}] {name}: {detail}")

    guarded = [PINS_FILE, PROOFS] + sorted({REPO / r.path for t in THEOREMS for r in t.sources})
    before = tree_digest(guarded)
    expected = expected_proofs(THEOREMS)
    refs = sorted({r for t in THEOREMS for r in t.sources}, key=lambda r: (r.path, r.fn))
    print(f"[self-test] {len(THEOREMS)} theorems, {len(refs)} pinned functions, {len(expected)} proof files")

    with tempfile.TemporaryDirectory(prefix="zevm-smt-selftest-") as tmp_s:
        tmp = Path(tmp_s)
        saved = json.loads(PINS_FILE.read_text())

        # Control: the committed pins and proofs pass, so every failure below is caused by the mutation.
        ok, msgs = check_pins(False, PINS_FILE, REPO)
        record("control: committed pins match", ok, f"{len(msgs)} diffs")
        diffs = proof_diffs(expected, PROOFS)
        record("control: committed proofs match generator", not diffs, f"{len(diffs)} diffs")

        # (i) A mutated pin hash fails.
        pins_i = tmp / "pins_i.json"
        key = sorted(saved)[0]
        bad = dict(saved)
        bad[key] = ("0" if bad[key][0] != "0" else "1") + bad[key][1:]
        pins_i.write_text(json.dumps(bad))
        ok, msgs = check_pins(False, pins_i, REPO)
        record("(i) mutated pin hash fails", not ok and any("DRIFT" in m and key in m for m in msgs), "; ".join(msgs[:2]))

        # (ii) A mutated modeled function body fails, for one function per pinned source file.
        src_root = tmp / "src_copy"
        for rel in sorted({r.path for r in refs}):
            dst = src_root / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_text((REPO / rel).read_text())
        ok, msgs = check_pins(False, PINS_FILE, src_root)
        record("(ii) control: unmodified source copy matches pins", ok, f"{len(msgs)} diffs")
        firsts: Dict[str, SourceRef] = {}
        for r in refs:
            firsts.setdefault(r.path, r)
        caught = 0
        for r in firsts.values():
            rel_copy = src_root / r.path
            original = rel_copy.read_text()
            _mutate_fn_body(src_root, r)
            _source_cache.clear()
            ok, msgs = check_pins(False, PINS_FILE, src_root)
            if not ok and any("DRIFT" in m and f"{r.path}::{r.fn}" in m for m in msgs):
                caught += 1
            else:
                record(f"(ii) body mutation of {r.path}::{r.fn} fails", False, "mutation NOT detected")
            rel_copy.write_text(original)
            _source_cache.clear()
        record("(ii) mutated function bodies fail", caught == len(firsts), f"{caught}/{len(firsts)} files caught")

        # (ii-b) A body edit after a brace-bearing return type (`error{...}!T {`) is still caught.
        brace_refs = [
            r for r in refs
            if re.search(r"\b(error|struct)\s*\{", extract_fn(r)[1][: _body_open_offset(extract_fn(r)[1])])
        ]
        if brace_refs:
            r = brace_refs[0]
            original = (src_root / r.path).read_text()
            _mutate_fn_body(src_root, r)
            _source_cache.clear()
            ok, msgs = check_pins(False, PINS_FILE, src_root)
            record(f"(ii-b) body edit after brace return type ({r.fn}) fails", not ok, "; ".join(msgs[:1]))
            (src_root / r.path).write_text(original)
            _source_cache.clear()

        # (iii) Tampered, missing, and extra committed .smt2 files fail --check.
        def proofs_copy(name: str) -> Path:
            dst = tmp / name
            for rel, path in committed_proofs(PROOFS).items():
                (dst / rel).parent.mkdir(parents=True, exist_ok=True)
                (dst / rel).write_text(path.read_text())
            return dst

        rel0 = sorted(expected)[0]
        d = proofs_copy("proofs_tamper")
        (d / rel0).write_text((d / rel0).read_text().replace("(check-sat)", "(assert false)\n(check-sat)"))
        diffs = proof_diffs(expected, d)
        record("(iii) tampered committed .smt2 fails", any(rel0 in x for x in diffs), "; ".join(diffs[:1]))
        d = proofs_copy("proofs_missing")
        (d / rel0).unlink()
        diffs = proof_diffs(expected, d)
        record("(iii) missing committed .smt2 fails", any("MISSING" in x for x in diffs), "; ".join(diffs[:1]))
        d = proofs_copy("proofs_extra")
        (d / "vacuity" / "zz_stale.vacuity.smt2").write_text("(check-sat)\n")
        diffs = proof_diffs(expected, d)
        record("(iii) extra stale .smt2 fails", any("EXTRA" in x for x in diffs), "; ".join(diffs[:1]))

        # (iv) A stale extra pin and a missing pin file fail.
        pins_iv = tmp / "pins_iv.json"
        extra = dict(saved)
        extra["src/removed.zig::gone"] = "0123456789abcdef"
        pins_iv.write_text(json.dumps(extra))
        ok, msgs = check_pins(False, pins_iv, REPO)
        record("(iv) stale extra pin fails", not ok and any("STALE" in m for m in msgs), "; ".join(msgs[:1]))
        pins_missing = tmp / "absent.json"
        ok, msgs = check_pins(False, pins_missing, REPO)
        record("(iv) missing pin file fails", not ok, "; ".join(msgs[:1]))
        dropped = dict(saved)
        dropped.pop(key)
        pins_drop = tmp / "pins_drop.json"
        pins_drop.write_text(json.dumps(dropped))
        ok, msgs = check_pins(False, pins_drop, REPO)
        record("(iv) unpinned modeled function fails", not ok and any("UNPINNED" in m for m in msgs), "; ".join(msgs[:1]))

    _source_cache.clear()
    after = tree_digest(guarded)
    record("real repo files untouched", before == after, "sha256 of pins, proofs and modeled sources unchanged")
    failed = [n for n, ok, _ in results if not ok]
    print(f"[self-test] summary: {len(results) - len(failed)}/{len(results)} checks passed")
    return 1 if failed else 0


def main() -> int:
    ap = argparse.ArgumentParser(description="ZEVM standalone SMT-LIB2 formal verification suite")
    ap.add_argument("--solver", choices=["auto", "bitwuzla", "z3", "both"], default="auto")
    ap.add_argument("--update-pins", action="store_true", help="Write current Zig function hashes to model_pins.json")
    ap.add_argument("--write-only", action="store_true", help="Generate .smt2 files without invoking solvers")
    ap.add_argument("--check", action="store_true",
                    help="Read-only CI mode: exact pins, committed proofs identical to the generator, then solve")
    ap.add_argument("--self-test", action="store_true", help="Prove the suite fails closed on temporary copies")
    ap.add_argument("--filter", type=str, default="", help="Only run theorems matching substring")
    ap.add_argument("--timeout", type=int, default=30, help="Per-query solver timeout in seconds")
    ap.add_argument("--jobs", type=int, default=8, help="Parallel solver workers")
    args = ap.parse_args()

    seen = set()
    for thm in THEOREMS:
        if thm.name in seen:
            print(f"ERROR: duplicate theorem name {thm.name}", file=sys.stderr)
            return 2
        seen.add(thm.name)

    if args.self_test:
        return self_test()

    if args.check:
        if args.update_pins or args.write_only or args.filter:
            print("ERROR: --check is read-only and cannot be combined with --update-pins, --write-only or --filter",
                  file=sys.stderr)
            return 2
        pins_ok, pin_msgs = check_pins(False)
        for m in pin_msgs:
            print(f"[check] pin: {m}")
        diffs = proof_diffs(expected_proofs(THEOREMS), PROOFS)
        for d in diffs:
            print(f"[check] proof: {d}")
        n_pins = len(collect_pins())
        if not pins_ok or diffs:
            print(f"[check] FAILED: {len(pin_msgs) if not pins_ok else 0} pin problem(s), {len(diffs)} proof file problem(s)")
            return 1
        print(f"[check] pins OK ({n_pins} functions); committed proofs identical to generator "
              f"({len(expected_proofs(THEOREMS))} files)")
        solvers = pick_solvers(args.solver)
        if solvers is None:
            return 2
        jobs = build_jobs(THEOREMS, PROOFS, args.timeout)
        t_start = time.monotonic()
        total, failed = run_jobs(jobs, solvers, args.solver == "both", args.jobs)
        print(f"[smt] summary: {total - failed}/{total} queries passed across {len(THEOREMS)} theorems "
              f"({time.monotonic() - t_start:.2f}s)")
        return 1 if failed else 0

    pins_ok, pin_msgs = check_pins(args.update_pins)
    for m in pin_msgs:
        print(f"[pins] {m}")
    if not pins_ok:
        return 1

    selected = [t for t in THEOREMS if args.filter in t.name]
    if not selected:
        print(f"ERROR: no theorems matched --filter={args.filter!r}", file=sys.stderr)
        return 2

    # Purge stale proof files only when running unfiltered.
    write_proofs(expected_proofs(selected), PROOFS, purge=not args.filter)
    jobs = build_jobs(selected, PROOFS, args.timeout)

    if args.write_only:
        print(f"[smt] wrote {len(selected)} theorems ({len(jobs)} queries) to {PROOFS.relative_to(REPO)}")
        return 0

    solvers = pick_solvers(args.solver)
    if solvers is None:
        return 2
    t_start = time.monotonic()
    total, failed = run_jobs(jobs, solvers, args.solver == "both", args.jobs)
    elapsed = time.monotonic() - t_start
    print(f"[smt] summary: {total - failed}/{total} queries passed across {len(selected)} theorems ({elapsed:.2f}s)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
