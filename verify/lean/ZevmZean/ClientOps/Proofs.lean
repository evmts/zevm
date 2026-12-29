/-
  ZevmZean.ClientOps.Proofs

  Direct Zig-AIR operational semantics proofs in Lean 4.35.0 over OKcontract's
  `Compiler.ZigAir.Scalar` interpreter for ZEVM's production client kernels:
    1. `path_key_encoded_len`: overflow-free, equals `(n + 1) / 2 + 1`, bounded in `[1, 33]`
    2. `logs_bloom_byte_idx`: overflow/underflow-free, equals `255 - ((hi*256 + lo) % 2048) / 8 < 256`
    3. `eth69_range_valid`: exact `earliest ≤ latest` decision across all `2^128` pairs
    4. `premerge_ommer_depth_valid`: underflow-free, exact `ommer < block ∧ block - ommer ≤ 6`
    5. `eip7918_reserve_u64`: underflow-free, exact `8192 * base_fee > 131072 * blob_fee` across all `2^128` pairs!
    6. `history_floor_some`: underflow-free, exact `computeHistoryFloor`, `≥ cf`, and `≤ persisted` when `cf ≤ persisted`

  Zero `sorry`, zero custom axioms (enforced by `ZevmZean.ClientOps.AxiomAudit`).
-/
import ZevmZean.ClientOps.Programs
import Compiler.ZigAir.BitwiseProofs

namespace ZevmZean.ClientOps
open Compiler.ZigAir Compiler.ZigAir.Scalar

private theorem hasType_of_valid {w : Nat} {x : Int} (hv : (Value.int false w x).valid = true) :
    (Value.int false w x).hasType (.int false w) = true := by
  simp only [Value.hasType, Value.type, hv, decide_true, Bool.and_self]

private theorem valid_bool (b : Bool) : (Value.bool b).valid = true := rfl
private theorem hasType_bool (b : Bool) : (Value.bool b).hasType .bool = true := rfl

private theorem integer_unchecked_of_valid {w : Nat} {x : Int}
    (hv : (Value.int false w x).valid = true) :
    integer false w x .unchecked = .ok (.int false w x) := by
  simp only [Value.valid] at hv
  simp only [integer, hv, reduceCtorEq, ↓reduceIte]

private theorem ref_const_eval {v : Value} {env : Env} (hv : v.valid = true) :
    (Ref.constant v).eval env = .ok v := by
  simp only [Ref.eval, hv, ↓reduceIte]

private theorem ref_local_eval {id : Nat} {v : Value} {env : Env}
    (hl : env id = some v) (hv : v.valid = true) :
    (Ref.local id).eval env = .ok v := by
  simp only [Ref.eval, hl, hv, ↓reduceIte]

private theorem arg_eval {i : Nat} {args : List Value} {env : Env} {v : Value}
    (ha : args[i]? = some v) (hv : v.valid = true) :
    (Prim.argument i).eval args env = .ok v := by
  simp only [Prim.eval, ha, hv, ↓reduceIte]

private theorem arith_eval {op : Arithmetic} {mode : Overflow} {left right : Ref}
    {args : List Value} {env : Env} {s : Bool} {w : Nat} {x y : Int} {v : Value}
    (hl : left.eval env = .ok (.int s w x))
    (hr : right.eval env = .ok (.int s w y))
    (hi : integer s w (op.eval x y) mode = .ok v) :
    (Prim.arithmetic op mode left right).eval args env = .ok v := by
  simp [Prim.eval, hl, hr, hi, bind, Except.bind]

private theorem extremum_max_eval {left right : Ref}
    {args : List Value} {env : Env} {s : Bool} {w : Nat} {x y : Int}
    (hl : left.eval env = .ok (.int s w x))
    (hr : right.eval env = .ok (.int s w y)) :
    (Prim.extremum true left right).eval args env = .ok (.int s w (max x y)) := by
  simp [Prim.eval, hl, hr, bind, Except.bind]

private theorem cmp_eval {op : Comparison} {left right : Ref}
    {args : List Value} {env : Env} {s : Bool} {w : Nat} {x y : Int} {b : Bool}
    (hl : left.eval env = .ok (.int s w x))
    (hr : right.eval env = .ok (.int s w y))
    (hb : op.eval x y = b) :
    (Prim.comparison op left right).eval args env = .ok (.bool b) := by
  simp [Prim.eval, hl, hr, hb, bind, Except.bind]

private theorem cast_unchecked_eval {operand : Ref} {args : List Value} {env : Env}
    {s t : Bool} {n m : Nat} {x : Int} {v : Value}
    (ho : operand.eval env = .ok (.int s n x))
    (hi : integer t m x .unchecked = .ok v) :
    (Prim.cast .unchecked (.int t m) operand).eval args env = .ok v := by
  simp [Prim.eval, ho, hi, bind, Except.bind]

private theorem eval_bind_ok {id : Nat} {ty : Ty} {prim : Prim} {next : Code}
    {args : List Value} {env : Env} {v : Value}
    (hp : prim.eval args env = .ok v) (ht : v.hasType ty = true) :
    Control.Code.eval controlSemantics (.bind id ty prim next) args env () =
      Control.Code.eval controlSemantics next args (Control.Env.set env id v) () := by
  simp [Control.Code.eval, controlSemantics, hp, ht]

private theorem eval_ret_ok {ref : Ref} {args : List Value} {env : Env} {v : Value}
    (hr : ref.eval env = .ok v) :
    Control.Code.eval controlSemantics (.ret ref) args env () = .returned v () := by
  simp [Control.Code.eval, controlSemantics, hr]

private theorem eval_branch_true {cond : Ref} {t f : Code} {args : List Value} {env : Env}
    (hc : cond.eval env = .ok (.bool true)) :
    Control.Code.eval controlSemantics (.branch cond t f) args env () =
      Control.Code.eval controlSemantics t args env () := by
  simp [Control.Code.eval, controlSemantics, hc]

private theorem eval_branch_false {cond : Ref} {t f : Code} {args : List Value} {env : Env}
    (hc : cond.eval env = .ok (.bool false)) :
    Control.Code.eval controlSemantics (.branch cond t f) args env () =
      Control.Code.eval controlSemantics f args env () := by
  simp [Control.Code.eval, controlSemantics, hc]

private theorem env_set_self (env : Control.Env Value) (id : Nat) (v : Value) :
    (Control.Env.set env id v) id = some v := by
  simp only [Control.Env.set, ↓reduceIte]

private theorem env_set_ne (env : Control.Env Value) (id q : Nat) (v : Value) (hne : q ≠ id) :
    (Control.Env.set env id v) q = env q :=
  Control.Env.set_ne env id q v hne

private theorem run_of_eval_one {p : Program} {t rt : Ty} {v r : Value}
    (hp : p.parameters = [t]) (hrt : p.returnType = rt) (hv : v.hasType t = true)
    (he : Control.Code.eval controlSemantics p.body [v] (fun _ => none) () = .returned r ())
    (hr : r.hasType rt = true) :
    p.run [v] = .ok r := by
  simp [Program.run, Code.eval, Outcome.ofControl, hp, hrt, hv, he, hr]

private theorem run_of_eval_two {p : Program} {t0 t1 rt : Ty} {v0 v1 r : Value}
    (hp : p.parameters = [t0, t1]) (hrt : p.returnType = rt)
    (h0 : v0.hasType t0 = true) (h1 : v1.hasType t1 = true)
    (he : Control.Code.eval controlSemantics p.body [v0, v1] (fun _ => none) () = .returned r ())
    (hr : r.hasType rt = true) :
    p.run [v0, v1] = .ok r := by
  simp [Program.run, Code.eval, Outcome.ofControl, hp, hrt, h0, h1, he, hr]

private theorem run_of_eval_three {p : Program} {t0 t1 t2 rt : Ty} {v0 v1 v2 r : Value}
    (hp : p.parameters = [t0, t1, t2]) (hrt : p.returnType = rt)
    (h0 : v0.hasType t0 = true) (h1 : v1.hasType t1 = true) (h2 : v2.hasType t2 = true)
    (he : Control.Code.eval controlSemantics p.body [v0, v1, v2] (fun _ => none) () = .returned r ())
    (hr : r.hasType rt = true) :
    p.run [v0, v1, v2] = .ok r := by
  simp [Program.run, Code.eval, Outcome.ofControl, hp, hrt, h0, h1, h2, he, hr]

/-! ## 1. `path_key_encoded_len` (`src/pathtrie/path_key.zig`) -/

/-- Direct Zig-AIR proof: `path_key_encoded_len` never overflows for `n ≤ 64`
    and returns exact `(n + 1) / 2 + 1`. -/
theorem path_key_encoded_len_correct (n : BitVec 8) (hn : n.toNat ≤ 64) :
    Programs.fn_path_key_encoded_len.run [.int false 8 n.toNat] =
      .ok (.int false 8 ↑((n.toNat + 1) / 2 + 1)) := by
  have hv_n : (Value.int false 8 n.toNat).valid = true := unsigned_nat_valid _ 8 (by omega)
  have hv_1 : (Value.int false 8 1).valid = true := unsigned_nat_valid 1 8 (by omega)
  have hv_1_3 : (Value.int false 3 1).valid = true := unsigned_nat_valid 1 3 (by omega)
  have hv_add : (Value.int false 8 ↑(n.toNat + 1)).valid = true := unsigned_nat_valid _ 8 (by omega)
  have hv_shr : (Value.int false 8 ↑((n.toNat + 1) / 2)).valid = true := unsigned_nat_valid _ 8 (by omega)
  have hv_out : (Value.int false 8 ↑((n.toNat + 1) / 2 + 1)).valid = true := unsigned_nat_valid _ 8 (by omega)
  have hi_add : integer false 8 (Arithmetic.add.eval n.toNat 1) .unchecked =
      .ok (.int false 8 ↑(n.toNat + 1)) := by
    change integer false 8 ((n.toNat : Int) + 1) .unchecked = _
    rw [show (n.toNat : Int) + 1 = ↑(n.toNat + 1) by omega]
    exact integer_unchecked_of_valid hv_add
  have hi_out : integer false 8 (Arithmetic.add.eval ↑((n.toNat + 1) / 2) 1) .unchecked =
      .ok (.int false 8 ↑((n.toNat + 1) / 2 + 1)) := by
    change integer false 8 (↑((n.toNat + 1) / 2) + 1) .unchecked = _
    rw [show (↑((n.toNat + 1) / 2) : Int) + 1 = ↑((n.toNat + 1) / 2 + 1) by omega]
    exact integer_unchecked_of_valid hv_out
  refine run_of_eval_one rfl rfl (hasType_of_valid hv_n) ?_ (hasType_of_valid hv_out)
  unfold Programs.fn_path_key_encoded_len; dsimp only
  rw [eval_bind_ok (arg_eval rfl hv_n) (hasType_of_valid hv_n)]
  rw [eval_bind_ok (arith_eval (ref_local_eval (env_set_self ..) hv_n) (ref_const_eval hv_1) hi_add) (hasType_of_valid hv_add)]
  have hsh := shiftRight_eval (.local 1) (.constant (.int false 3 1))
    [.int false 8 n.toNat]
    ((Control.Env.set (fun _ => none) 0 (.int false 8 n.toNat)).set 1 (.int false 8 ↑(n.toNat + 1)))
    (n.toNat + 1) 1 8
    (ref_local_eval (env_set_self ..) hv_add)
    (ref_const_eval hv_1_3)
    (by omega)
  rw [shiftRight_one] at hsh
  rw [eval_bind_ok hsh (hasType_of_valid hv_shr)]
  rw [eval_bind_ok (arith_eval (ref_local_eval (env_set_self ..) hv_shr) (ref_const_eval hv_1) hi_out) (hasType_of_valid hv_out)]
  exact eval_ret_ok (ref_local_eval (env_set_self ..) hv_out)

/-- Corollary: encoded `PathKey` length always lies in `[1, 33]` (`max_path_key_len`). -/
theorem path_key_encoded_len_bounds (n : BitVec 8) (hn : n.toNat ≤ 64) :
    ∃ out : Nat,
      Programs.fn_path_key_encoded_len.run [.int false 8 n.toNat] = .ok (.int false 8 out) ∧
      1 ≤ out ∧ out ≤ 33 := by
  exact ⟨(n.toNat + 1) / 2 + 1, path_key_encoded_len_correct n hn, by omega, by omega⟩

/-! ## 2. `logs_bloom_byte_idx` (`src/rpc/handlers/full_chain_fallback.zig`) -/

/-- Direct Zig-AIR proof: 2048-bit LogsBloom byte index `255 - (((hi*256 + lo) & 0x7ff) >> 3)`
    never overflows or underflows for ALL `2^16` byte pairs `(d_hi, d_lo)` and returns
    exact Yellow Paper index `255 - ((hi * 256 + lo) % 2048) / 8 < 256`. -/
theorem logs_bloom_byte_idx_correct (hi lo : BitVec 8) :
    Programs.fn_logs_bloom_byte_idx.run [.int false 8 hi.toNat, .int false 8 lo.toNat] =
      .ok (.int false 16 ↑(255 - ((hi.toNat * 256 + lo.toNat) % 2048) / 8)) := by
  have hhi := hi.isLt
  have hlo := lo.isLt
  have hraw : hi.toNat * 256 + lo.toNat < 2 ^ 16 := by omega
  have hand : (hi.toNat * 256 + lo.toNat) &&& 2047 = (hi.toNat * 256 + lo.toNat) % 2048 := by
    have h2047 : (2047 : Nat) = 2 ^ 11 - 1 := rfl
    rw [h2047, Nat.and_two_pow_sub_one_eq_mod]
  have hshr : ((hi.toNat * 256 + lo.toNat) % 2048) >>> 3 =
      ((hi.toNat * 256 + lo.toNat) % 2048) / 8 :=
    Nat.shiftRight_eq_div_pow _ 3
  have hv_hi8 : (Value.int false 8 hi.toNat).valid = true := unsigned_nat_valid _ 8 hhi
  have hv_lo8 : (Value.int false 8 lo.toNat).valid = true := unsigned_nat_valid _ 8 hlo
  have hv_hi16 : (Value.int false 16 hi.toNat).valid = true := unsigned_nat_valid _ 16 (by omega)
  have hv_lo16 : (Value.int false 16 lo.toNat).valid = true := unsigned_nat_valid _ 16 (by omega)
  have hv_256 : (Value.int false 16 256).valid = true := unsigned_nat_valid 256 16 (by omega)
  have hv_mul : (Value.int false 16 ↑(hi.toNat * 256)).valid = true :=
    unsigned_nat_valid (hi.toNat * 256) 16 (Nat.lt_of_le_of_lt (Nat.le_add_right _ lo.toNat) hraw)
  have hv_raw : (Value.int false 16 ↑(hi.toNat * 256 + lo.toNat)).valid = true := unsigned_nat_valid (hi.toNat * 256 + lo.toNat) 16 hraw
  have hv_2047 : (Value.int false 16 2047).valid = true := unsigned_nat_valid 2047 16 (by omega)
  have hv_bit : (Value.int false 16 ↑((hi.toNat * 256 + lo.toNat) % 2048)).valid = true := unsigned_nat_valid ((hi.toNat * 256 + lo.toNat) % 2048) 16 (by omega)
  have hv_3 : (Value.int false 4 3).valid = true := unsigned_nat_valid 3 4 (by omega)
  have hv_div : (Value.int false 16 ↑(((hi.toNat * 256 + lo.toNat) % 2048) / 8)).valid = true := unsigned_nat_valid (((hi.toNat * 256 + lo.toNat) % 2048) / 8) 16 (by omega)
  have hv_255 : (Value.int false 16 255).valid = true := unsigned_nat_valid 255 16 (by omega)
  have hv_out : (Value.int false 16 ↑(255 - ((hi.toNat * 256 + lo.toNat) % 2048) / 8)).valid = true := unsigned_nat_valid (255 - ((hi.toNat * 256 + lo.toNat) % 2048) / 8) 16 (by omega)
  have hi_mul : integer false 16 (Arithmetic.mul.eval hi.toNat 256) .unchecked =
      .ok (.int false 16 ↑(hi.toNat * 256)) := by
    change integer false 16 ((hi.toNat : Int) * 256) .unchecked = _
    rw [show (hi.toNat : Int) * 256 = ↑(hi.toNat * 256) by omega]
    exact integer_unchecked_of_valid hv_mul
  have hi_add : integer false 16 (Arithmetic.add.eval ↑(hi.toNat * 256) lo.toNat) .unchecked =
      .ok (.int false 16 ↑(hi.toNat * 256 + lo.toNat)) := by
    change integer false 16 (↑(hi.toNat * 256) + (lo.toNat : Int)) .unchecked = _
    rw [show (↑(hi.toNat * 256) : Int) + (lo.toNat : Int) = ↑(hi.toNat * 256 + lo.toNat) by omega]
    exact integer_unchecked_of_valid hv_raw
  have hi_sub : integer false 16 (Arithmetic.sub.eval 255 ↑(((hi.toNat * 256 + lo.toNat) % 2048) / 8)) .unchecked =
      .ok (.int false 16 ↑(255 - ((hi.toNat * 256 + lo.toNat) % 2048) / 8)) := by
    change integer false 16 ((255 : Int) - ↑(((hi.toNat * 256 + lo.toNat) % 2048) / 8)) .unchecked = _
    rw [show (255 : Int) - ↑(((hi.toNat * 256 + lo.toNat) % 2048) / 8) =
        ↑(255 - ((hi.toNat * 256 + lo.toNat) % 2048) / 8) by omega]
    exact integer_unchecked_of_valid hv_out
  refine run_of_eval_two rfl rfl (hasType_of_valid hv_hi8) (hasType_of_valid hv_lo8) ?_ (hasType_of_valid hv_out)
  unfold Programs.fn_logs_bloom_byte_idx; dsimp only
  rw [eval_bind_ok (arg_eval rfl hv_hi8) (hasType_of_valid hv_hi8)]
  rw [eval_bind_ok (arg_eval rfl hv_lo8) (hasType_of_valid hv_lo8)]
  rw [eval_bind_ok (cast_unchecked_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_hi8) (integer_unchecked_of_valid hv_hi16)) (hasType_of_valid hv_hi16)]
  rw [eval_bind_ok (cast_unchecked_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_lo8) (integer_unchecked_of_valid hv_lo16)) (hasType_of_valid hv_lo16)]
  rw [eval_bind_ok (arith_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_hi16) (ref_const_eval hv_256) hi_mul) (hasType_of_valid hv_mul)]
  rw [eval_bind_ok (arith_eval (ref_local_eval (env_set_self ..) hv_mul) (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_lo16) hi_add) (hasType_of_valid hv_raw)]
  let env5 : Env := (((((Control.Env.set (fun _ => none) 0 (.int false 8 hi.toNat)).set 1 (.int false 8 lo.toNat)).set 2 (.int false 16 hi.toNat)).set 3 (.int false 16 lo.toNat)).set 4 (.int false 16 ↑(hi.toNat * 256))).set 5 (.int false 16 ↑(hi.toNat * 256 + lo.toNat))
  change Control.Code.eval controlSemantics _ _ env5 () = _
  have hbit := bitAnd_eval (.local 5) (.constant (.int false 16 2047))
    [.int false 8 hi.toNat, .int false 8 lo.toNat] env5 (hi.toNat * 256 + lo.toNat) 2047 16
    (ref_local_eval (env_set_self ..) hv_raw)
    (ref_const_eval hv_2047)
  rw [hand] at hbit
  rw [eval_bind_ok hbit (hasType_of_valid hv_bit)]
  have hsh := shiftRight_eval (.local 6) (.constant (.int false 4 3))
    [.int false 8 hi.toNat, .int false 8 lo.toNat] (env5.set 6 (.int false 16 ↑((hi.toNat * 256 + lo.toNat) % 2048)))
    ((hi.toNat * 256 + lo.toNat) % 2048) 3 16
    (ref_local_eval (env_set_self ..) hv_bit)
    (ref_const_eval hv_3)
    (by omega)
  rw [hshr] at hsh
  rw [eval_bind_ok hsh (hasType_of_valid hv_div)]
  rw [eval_bind_ok (arith_eval (ref_const_eval hv_255) (ref_local_eval (env_set_self ..) hv_div) hi_sub) (hasType_of_valid hv_out)]
  exact eval_ret_ok (ref_local_eval (env_set_self ..) hv_out)

/-! ## 3. `eth69_range_valid` (`src/p2p/eth69.zig`) -/

/-- Direct Zig-AIR proof: `eth/69` range guard returns `1` iff `earliest ≤ latest` for ALL `2^128` pairs. -/
theorem eth69_range_valid_correct (earliest latest : BitVec 64) :
    Programs.fn_eth69_range_valid.run [.int false 64 earliest.toNat, .int false 64 latest.toNat] =
      .ok (.int false 8 (if earliest.toNat ≤ latest.toNat then 1 else 0)) := by
  have hv_e : (Value.int false 64 earliest.toNat).valid = true := unsigned_nat_valid _ 64 earliest.isLt
  have hv_l : (Value.int false 64 latest.toNat).valid = true := unsigned_nat_valid _ 64 latest.isLt
  have hv_0 : (Value.int false 8 0).valid = true := unsigned_nat_valid 0 8 (by omega)
  have hv_1 : (Value.int false 8 1).valid = true := unsigned_nat_valid 1 8 (by omega)
  have ht_r : (Value.int false 8 (if earliest.toNat ≤ latest.toNat then 1 else 0)).hasType (.int false 8) = true := by
    split <;> exact hasType_of_valid (by assumption)
  refine run_of_eval_two rfl rfl (hasType_of_valid hv_e) (hasType_of_valid hv_l) ?_ ht_r
  unfold Programs.fn_eth69_range_valid; dsimp only
  rw [eval_bind_ok (arg_eval rfl hv_e) (hasType_of_valid hv_e)]
  rw [eval_bind_ok (arg_eval rfl hv_l) (hasType_of_valid hv_l)]
  by_cases hle : earliest.toNat ≤ latest.toNat
  · simp only [hle, ↓reduceIte]
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_e)
      (ref_local_eval (env_set_self ..) hv_l)
      (show Comparison.gt.eval earliest.toNat latest.toNat = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
    rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
    exact eval_ret_ok (ref_const_eval hv_1)
  · simp only [hle, ↓reduceIte]
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_e)
      (ref_local_eval (env_set_self ..) hv_l)
      (show Comparison.gt.eval earliest.toNat latest.toNat = true by simp [Comparison.eval]; omega)) (hasType_bool true)]
    rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
    exact eval_ret_ok (ref_const_eval hv_0)

/-! ## 4. `premerge_ommer_depth_valid` (`src/fullnode/premerge.zig`) -/

/-- Direct Zig-AIR proof: `premerge_ommer_depth_valid` never underflows `block - ommer`
    and returns `1` iff `ommer < block ∧ block - ommer ≤ 6` across all `2^128` pairs. -/
theorem premerge_ommer_depth_valid_correct (blk omm : BitVec 64) :
    Programs.fn_premerge_ommer_depth_valid.run [.int false 64 blk.toNat, .int false 64 omm.toNat] =
      .ok (.int false 8 (if omm.toNat < blk.toNat ∧ blk.toNat - omm.toNat ≤ 6 then 1 else 0)) := by
  have hblk := blk.isLt
  have homm := omm.isLt
  have hv_b : (Value.int false 64 blk.toNat).valid = true := unsigned_nat_valid _ 64 hblk
  have hv_o : (Value.int false 64 omm.toNat).valid = true := unsigned_nat_valid _ 64 homm
  have hv_6 : (Value.int false 64 6).valid = true := unsigned_nat_valid 6 64 (by omega)
  have hv_0 : (Value.int false 8 0).valid = true := unsigned_nat_valid 0 8 (by omega)
  have hv_1 : (Value.int false 8 1).valid = true := unsigned_nat_valid 1 8 (by omega)
  have ht_r : (Value.int false 8 (if omm.toNat < blk.toNat ∧ blk.toNat - omm.toNat ≤ 6 then 1 else 0)).hasType (.int false 8) = true := by
    split <;> exact hasType_of_valid (by assumption)
  refine run_of_eval_two rfl rfl (hasType_of_valid hv_b) (hasType_of_valid hv_o) ?_ ht_r
  unfold Programs.fn_premerge_ommer_depth_valid; dsimp only
  rw [eval_bind_ok (arg_eval rfl hv_b) (hasType_of_valid hv_b)]
  rw [eval_bind_ok (arg_eval rfl hv_o) (hasType_of_valid hv_o)]
  by_cases hge : omm.toNat ≥ blk.toNat
  · have hnot : ¬ (omm.toNat < blk.toNat ∧ blk.toNat - omm.toNat ≤ 6) := by omega
    simp only [hnot, ↓reduceIte]
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (env_set_self ..) hv_o)
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_b)
      (show Comparison.ge.eval omm.toNat blk.toNat = true by simp [Comparison.eval]; omega)) (hasType_bool true)]
    rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
    exact eval_ret_ok (ref_const_eval hv_0)
  · have hv_diff : (Value.int false 64 ↑(blk.toNat - omm.toNat)).valid = true := unsigned_nat_valid _ 64 (by omega)
    have hi_diff : integer false 64 (Arithmetic.sub.eval blk.toNat omm.toNat) .unchecked =
        .ok (.int false 64 ↑(blk.toNat - omm.toNat)) := by
      change integer false 64 ((blk.toNat : Int) - omm.toNat) .unchecked = _
      rw [show (blk.toNat : Int) - omm.toNat = ↑(blk.toNat - omm.toNat) by omega]
      exact integer_unchecked_of_valid hv_diff
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (env_set_self ..) hv_o)
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_b)
      (show Comparison.ge.eval omm.toNat blk.toNat = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
    rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
    rw [eval_bind_ok (arith_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_b)
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_o)
      hi_diff) (hasType_of_valid hv_diff)]
    by_cases hgt : blk.toNat - omm.toNat > 6
    · have hnot : ¬ (omm.toNat < blk.toNat ∧ blk.toNat - omm.toNat ≤ 6) := by omega
      simp only [hnot, ↓reduceIte]
      rw [eval_bind_ok (cmp_eval
        (ref_local_eval (env_set_self ..) hv_diff)
        (ref_const_eval hv_6)
        (show Comparison.gt.eval ↑(blk.toNat - omm.toNat) 6 = true by simp [Comparison.eval]; omega)) (hasType_bool true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
      exact eval_ret_ok (ref_const_eval hv_0)
    · have hok : omm.toNat < blk.toNat ∧ blk.toNat - omm.toNat ≤ 6 := by omega
      simp only [hok, and_self, ↓reduceIte]
      rw [eval_bind_ok (cmp_eval
        (ref_local_eval (env_set_self ..) hv_diff)
        (ref_const_eval hv_6)
        (show Comparison.gt.eval ↑(blk.toNat - omm.toNat) 6 = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
      exact eval_ret_ok (ref_const_eval hv_1)

/-! ## 5. `eip7918_reserve_u64` (`src/blob_fee.zig`) -/

/-- Direct Zig-AIR proof: `eip7918_reserve_u64` never underflows `base_fee - 1`
    and matches the exact EIP-7918 mathematical inequality `8192 * base_fee > 131072 * blob_fee`
    across ALL `2^128` `(base_fee, blob_fee)` pairs! -/
theorem eip7918_reserve_u64_exact (baseFee blobFee : BitVec 64) :
    Programs.fn_eip7918_reserve_u64.run [.int false 64 baseFee.toNat, .int false 64 blobFee.toNat] =
      .ok (.int false 8 (if 8192 * baseFee.toNat > 131072 * blobFee.toNat then 1 else 0)) := by
  have hbf := baseFee.isLt
  have hbl := blobFee.isLt
  have hv_bf : (Value.int false 64 baseFee.toNat).valid = true := unsigned_nat_valid _ 64 hbf
  have hv_bl : (Value.int false 64 blobFee.toNat).valid = true := unsigned_nat_valid _ 64 hbl
  have hv_0_64 : (Value.int false 64 0).valid = true := unsigned_nat_valid 0 64 (by omega)
  have hv_1_64 : (Value.int false 64 1).valid = true := unsigned_nat_valid 1 64 (by omega)
  have hv_4_6 : (Value.int false 6 4).valid = true := unsigned_nat_valid 4 6 (by omega)
  have hv_0 : (Value.int false 8 0).valid = true := unsigned_nat_valid 0 8 (by omega)
  have hv_1 : (Value.int false 8 1).valid = true := unsigned_nat_valid 1 8 (by omega)
  have ht_r : (Value.int false 8 (if 8192 * baseFee.toNat > 131072 * blobFee.toNat then 1 else 0)).hasType (.int false 8) = true := by
    split <;> exact hasType_of_valid (by assumption)
  refine run_of_eval_two rfl rfl (hasType_of_valid hv_bf) (hasType_of_valid hv_bl) ?_ ht_r
  unfold Programs.fn_eip7918_reserve_u64; dsimp only
  rw [eval_bind_ok (arg_eval rfl hv_bf) (hasType_of_valid hv_bf)]
  rw [eval_bind_ok (arg_eval rfl hv_bl) (hasType_of_valid hv_bl)]
  by_cases hz : baseFee.toNat = 0
  · have hnot : ¬ (8192 * baseFee.toNat > 131072 * blobFee.toNat) := by omega
    simp only [hnot, ↓reduceIte]
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_bf)
      (ref_const_eval hv_0_64)
      (show Comparison.eq.eval baseFee.toNat 0 = true by simp [Comparison.eval, hz])) (hasType_bool true)]
    rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
    exact eval_ret_ok (ref_const_eval hv_0)
  · have hv_sub : (Value.int false 64 ↑(baseFee.toNat - 1)).valid = true := unsigned_nat_valid _ 64 (by omega)
    have hv_shr : (Value.int false 64 ↑((baseFee.toNat - 1) / 16)).valid = true := unsigned_nat_valid _ 64 (by omega)
    have hi_sub : integer false 64 (Arithmetic.sub.eval baseFee.toNat 1) .unchecked =
        .ok (.int false 64 ↑(baseFee.toNat - 1)) := by
      change integer false 64 ((baseFee.toNat : Int) - 1) .unchecked = _
      rw [show (baseFee.toNat : Int) - 1 = ↑(baseFee.toNat - 1) by omega]
      exact integer_unchecked_of_valid hv_sub
    have hshr_eq : (baseFee.toNat - 1) >>> 4 = (baseFee.toNat - 1) / 16 :=
      Nat.shiftRight_eq_div_pow _ 4
    have hiff : (baseFee.toNat - 1) / 16 ≥ blobFee.toNat ↔
        8192 * baseFee.toNat > 131072 * blobFee.toNat := by omega
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_bf)
      (ref_const_eval hv_0_64)
      (show Comparison.eq.eval baseFee.toNat 0 = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
    rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
    rw [eval_bind_ok (arith_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_bf)
      (ref_const_eval hv_1_64) hi_sub) (hasType_of_valid hv_sub)]
    let env3 : Env := (((Control.Env.set (fun _ => none) 0 (.int false 64 baseFee.toNat)).set 1 (.int false 64 blobFee.toNat)).set 2 (.bool false)).set 3 (.int false 64 ↑(baseFee.toNat - 1))
    change Control.Code.eval controlSemantics _ _ env3 () = _
    have hsh := shiftRight_eval (.local 3) (.constant (.int false 6 4))
      [.int false 64 baseFee.toNat, .int false 64 blobFee.toNat] env3 (baseFee.toNat - 1) 4 64
      (ref_local_eval (env_set_self ..) hv_sub)
      (ref_const_eval hv_4_6)
      (by omega)
    rw [hshr_eq] at hsh
    rw [eval_bind_ok hsh (hasType_of_valid hv_shr)]
    by_cases hact : 8192 * baseFee.toNat > 131072 * blobFee.toNat
    · simp only [hact, ↓reduceIte]
      have hge : (baseFee.toNat - 1) / 16 ≥ blobFee.toNat := hiff.mpr hact
      rw [eval_bind_ok (cmp_eval
        (ref_local_eval (env_set_self ..) hv_shr)
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env3]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_bl)
        (show Comparison.ge.eval ↑((baseFee.toNat - 1) / 16) blobFee.toNat = true by simp [Comparison.eval]; omega)) (hasType_bool true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
      exact eval_ret_ok (ref_const_eval hv_1)
    · simp only [hact, ↓reduceIte]
      have hlt : ¬ ((baseFee.toNat - 1) / 16 ≥ blobFee.toNat) := fun h => hact (hiff.mp h)
      rw [eval_bind_ok (cmp_eval
        (ref_local_eval (env_set_self ..) hv_shr)
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env3]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_bl)
        (show Comparison.ge.eval ↑((baseFee.toNat - 1) / 16) blobFee.toNat = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
      exact eval_ret_ok (ref_const_eval hv_0)

/-! ## 6. `history_floor_some` (`src/flat/history.zig`) -/

def historyFloorSpec (cf ret persisted : Nat) : Nat :=
  let cand := if ret == 0 then persisted else if persisted > ret then persisted - ret else cf
  Nat.max cf cand

private theorem int_max_nat (a b : Nat) : max (a : Int) (b : Int) = ↑(Nat.max a b) := by
  change (if (a : Int) ≤ (b : Int) then (b : Int) else (a : Int)) = ↑(if a ≤ b then b else a)
  by_cases h : a ≤ b
  · have hi : (a : Int) ≤ (b : Int) := Int.ofNat_le.mpr h
    simp [h, hi]
  · have hi : ¬ ((a : Int) ≤ (b : Int)) := by omega
    simp [h, hi]

/-- Direct Zig-AIR proof: `history_floor_some` never underflows `persisted - retention`
    and equals `historyFloorSpec` across ALL `2^192` `(cf, ret, persisted)` triples! -/
theorem history_floor_some_correct (cf ret persisted : BitVec 64) :
    Programs.fn_history_floor_some.run
        [.int false 64 cf.toNat, .int false 64 ret.toNat, .int false 64 persisted.toNat] =
      .ok (.int false 64 (historyFloorSpec cf.toNat ret.toNat persisted.toNat)) := by
  have hcf := cf.isLt
  have hret := ret.isLt
  have hper := persisted.isLt
  have hv_cf : (Value.int false 64 cf.toNat).valid = true := unsigned_nat_valid _ 64 hcf
  have hv_ret : (Value.int false 64 ret.toNat).valid = true := unsigned_nat_valid _ 64 hret
  have hv_per : (Value.int false 64 persisted.toNat).valid = true := unsigned_nat_valid _ 64 hper
  have hv_0 : (Value.int false 64 0).valid = true := unsigned_nat_valid 0 64 (by omega)
  have hspec_lt : historyFloorSpec cf.toNat ret.toNat persisted.toNat < 2 ^ 64 := by
    unfold historyFloorSpec; dsimp only
    apply Nat.max_lt.mpr
    refine ⟨hcf, ?_⟩
    by_cases h0 : ret.toNat = 0
    · simp [h0, hper]
    · have hne : (ret.toNat == 0) = false := beq_false_of_ne h0
      simp only [hne, Bool.false_eq_true, ↓reduceIte]
      by_cases hgt : persisted.toNat > ret.toNat
      · simp only [hgt, ↓reduceIte]; omega
      · simp only [hgt, ↓reduceIte]; exact hcf
  have hv_out : (Value.int false 64 (historyFloorSpec cf.toNat ret.toNat persisted.toNat)).valid = true :=
    unsigned_nat_valid _ 64 hspec_lt
  refine run_of_eval_three rfl rfl (hasType_of_valid hv_cf) (hasType_of_valid hv_ret) (hasType_of_valid hv_per) ?_ (hasType_of_valid hv_out)
  unfold Programs.fn_history_floor_some historyFloorSpec; dsimp only
  rw [eval_bind_ok (arg_eval rfl hv_cf) (hasType_of_valid hv_cf)]
  rw [eval_bind_ok (arg_eval rfl hv_ret) (hasType_of_valid hv_ret)]
  rw [eval_bind_ok (arg_eval rfl hv_per) (hasType_of_valid hv_per)]
  by_cases hr0 : ret.toNat = 0
  · have hbeq : (ret.toNat == 0) = true := by simp [hr0]
    simp only [hbeq, ↓reduceIte]
    have hmax_int := int_max_nat cf.toNat persisted.toNat
    have hv_m : (Value.int false 64 ↑(Nat.max cf.toNat persisted.toNat)).valid = true :=
      unsigned_nat_valid (Nat.max cf.toNat persisted.toNat) 64 (by simp only [Nat.max_def]; split <;> omega)
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_ret)
      (ref_const_eval hv_0)
      (show Comparison.eq.eval ret.toNat 0 = true by simp [Comparison.eval, hr0])) (hasType_bool true)]
    rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
    let env3t : Env := (((Control.Env.set (fun _ => none) 0 (.int false 64 cf.toNat)).set 1 (.int false 64 ret.toNat)).set 2 (.int false 64 persisted.toNat)).set 3 (.bool true)
    change Control.Code.eval controlSemantics _ _ env3t () = _
    have hm := extremum_max_eval (left := .local 0) (right := .local 2) (env := env3t) (args := [.int false 64 cf.toNat, .int false 64 ret.toNat, .int false 64 persisted.toNat])
      (ref_local_eval (by simp only [env3t]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_cf)
      (ref_local_eval (by simp only [env3t]; rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_per)
    rw [hmax_int] at hm
    rw [eval_bind_ok hm (hasType_of_valid hv_m)]
    exact eval_ret_ok (ref_local_eval (env_set_self ..) hv_m)
  · have hbeq : (ret.toNat == 0) = false := beq_false_of_ne hr0
    simp only [hbeq, Bool.false_eq_true, ↓reduceIte]
    rw [eval_bind_ok (cmp_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_ret)
      (ref_const_eval hv_0)
      (show Comparison.eq.eval ret.toNat 0 = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
    rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
    by_cases hgt : persisted.toNat > ret.toNat
    · simp only [hgt, ↓reduceIte]
      have hv_d : (Value.int false 64 ↑(persisted.toNat - ret.toNat)).valid = true := unsigned_nat_valid (persisted.toNat - ret.toNat) 64 (by omega)
      have hi_d : integer false 64 (Arithmetic.sub.eval persisted.toNat ret.toNat) .unchecked =
          .ok (.int false 64 ↑(persisted.toNat - ret.toNat)) := by
        change integer false 64 ((persisted.toNat : Int) - ret.toNat) .unchecked = _
        rw [show (persisted.toNat : Int) - ret.toNat = ↑(persisted.toNat - ret.toNat) by omega]
        exact integer_unchecked_of_valid hv_d
      have hmax_int := int_max_nat cf.toNat (persisted.toNat - ret.toNat)
      have hv_m : (Value.int false 64 ↑(Nat.max cf.toNat (persisted.toNat - ret.toNat))).valid = true :=
        unsigned_nat_valid (Nat.max cf.toNat (persisted.toNat - ret.toNat)) 64 (by simp only [Nat.max_def]; split <;> omega)
      rw [eval_bind_ok (cmp_eval
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_per)
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_ret)
        (show Comparison.gt.eval persisted.toNat ret.toNat = true by simp [Comparison.eval]; omega)) (hasType_bool true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (valid_bool true))]
      rw [eval_bind_ok (arith_eval
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_per)
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_ret)
        hi_d) (hasType_of_valid hv_d)]
      let env6 : Env := (((((Control.Env.set (fun _ => none) 0 (.int false 64 cf.toNat)).set 1 (.int false 64 ret.toNat)).set 2 (.int false 64 persisted.toNat)).set 3 (.bool false)).set 5 (.bool true)).set 6 (.int false 64 ↑(persisted.toNat - ret.toNat))
      change Control.Code.eval controlSemantics _ _ env6 () = _
      have hm := extremum_max_eval (left := .local 0) (right := .local 6) (env := env6) (args := [.int false 64 cf.toNat, .int false 64 ret.toNat, .int false 64 persisted.toNat])
        (ref_local_eval (by simp only [env6]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_cf)
        (ref_local_eval (env_set_self ..) hv_d)
      rw [hmax_int] at hm
      rw [eval_bind_ok hm (hasType_of_valid hv_m)]
      exact eval_ret_ok (ref_local_eval (env_set_self ..) hv_m)
    · simp only [hgt, ↓reduceIte, Nat.max_self]
      rw [eval_bind_ok (cmp_eval
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) hv_per)
        (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_ret)
        (show Comparison.gt.eval persisted.toNat ret.toNat = false by simp [Comparison.eval]; omega)) (hasType_bool false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (valid_bool false))]
      exact eval_ret_ok (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) hv_cf)

/-- Corollary: `history_floor_some` never regresses below `cf` and never exceeds `persisted`
    when `cf ≤ persisted`. -/
theorem history_floor_some_bounds (cf ret persisted : BitVec 64) (hle : cf.toNat ≤ persisted.toNat) :
    ∃ out : Nat,
      Programs.fn_history_floor_some.run
          [.int false 64 cf.toNat, .int false 64 ret.toNat, .int false 64 persisted.toNat] =
        .ok (.int false 64 out) ∧
      cf.toNat ≤ out ∧ out ≤ persisted.toNat := by
  refine ⟨historyFloorSpec cf.toNat ret.toNat persisted.toNat,
    history_floor_some_correct cf ret persisted, ?_, ?_⟩
  · unfold historyFloorSpec; dsimp only; exact Nat.le_max_left _ _
  · unfold historyFloorSpec; dsimp only; apply Nat.max_le.mpr; refine ⟨hle, ?_⟩
    by_cases h0 : ret.toNat = 0
    · simp [h0]
    · have hne : (ret.toNat == 0) = false := beq_false_of_ne h0
      simp only [hne, Bool.false_eq_true, ↓reduceIte]
      by_cases hgt : persisted.toNat > ret.toNat
      · simp only [hgt, ↓reduceIte]; omega
      · simp only [hgt, ↓reduceIte]; exact hle

-- Kernel-checked axiom audit (must print ONLY standard Lean axioms; zero `sorryAx`)
#print axioms path_key_encoded_len_correct
#print axioms path_key_encoded_len_bounds
#print axioms logs_bloom_byte_idx_correct
#print axioms eth69_range_valid_correct
#print axioms premerge_ommer_depth_valid_correct
#print axioms eip7918_reserve_u64_exact
#print axioms history_floor_some_correct
#print axioms history_floor_some_bounds

end ZevmZean.ClientOps
