/-
  ZevmZean.ClientOps.Programs

  Executable `Compiler.ZigAir.Scalar.Program` Zig-AIR representations of
  ZEVM's production scalar client kernels (`verify/zean/zevm_client_ops.zig`),
  verified directly under OKcontract's `okcontract/zean` (`Compiler.ZigAir.Scalar`)
  operational semantics.
-/
import Compiler.ZigAir.Scalar

namespace ZevmZean.ClientOps.Programs
open Compiler.ZigAir.Scalar

/-- Zig-AIR program for `src/pathtrie/path_key.zig:encodePath` length `((n + 1) >> 1) + 1`. -/
def fn_path_key_encoded_len : Program :=
{ parameters := [.int false 8], returnType := .int false 8, body :=
  (.bind 0 (.int false 8) (.argument 0)
  (.bind 1 (.int false 8) (.arithmetic .add .unchecked (.local 0) (.constant (.int false 8 1)))
  (.bind 2 (.int false 8) (.shiftRight (.local 1) (.constant (.int false 3 1)))
  (.bind 3 (.int false 8) (.arithmetic .add .unchecked (.local 2) (.constant (.int false 8 1)))
  (.ret (.local 3)))))) }

/-- Zig-AIR program for `src/rpc/handlers/full_chain_fallback.zig:bloomContainsBytes`
    byte index `255 - (((hi * 256 + lo) & 0x07ff) >> 3)`. -/
def fn_logs_bloom_byte_idx : Program :=
{ parameters := [.int false 8, .int false 8], returnType := .int false 16, body :=
  (.bind 0 (.int false 8) (.argument 0)
  (.bind 1 (.int false 8) (.argument 1)
  (.bind 2 (.int false 16) (.cast .unchecked (.int false 16) (.local 0))
  (.bind 3 (.int false 16) (.cast .unchecked (.int false 16) (.local 1))
  (.bind 4 (.int false 16) (.arithmetic .mul .unchecked (.local 2) (.constant (.int false 16 256)))
  (.bind 5 (.int false 16) (.arithmetic .add .unchecked (.local 4) (.local 3))
  (.bind 6 (.int false 16) (.bitAnd (.local 5) (.constant (.int false 16 2047)))
  (.bind 7 (.int false 16) (.shiftRight (.local 6) (.constant (.int false 4 3)))
  (.bind 8 (.int false 16) (.arithmetic .sub .unchecked (.constant (.int false 16 255)) (.local 7))
  (.ret (.local 8))))))))))) }

/-- Zig-AIR program for `src/p2p/eth69.zig` range guard `if (earliest > latest) 0 else 1`. -/
def fn_eth69_range_valid : Program :=
{ parameters := [.int false 64, .int false 64], returnType := .int false 8, body :=
  (.bind 0 (.int false 64) (.argument 0)
  (.bind 1 (.int false 64) (.argument 1)
  (.bind 2 .bool (.comparison .gt (.local 0) (.local 1))
  (.branch (.local 2)
    (.ret (.constant (.int false 8 0)))
    (.ret (.constant (.int false 8 1))))))) }

/-- Zig-AIR program for `src/fullnode/premerge.zig:validateOmmers` ommer depth guard:
    `if (ommer >= block) return 0; if (block - ommer > 6) return 0; return 1;`. -/
def fn_premerge_ommer_depth_valid : Program :=
{ parameters := [.int false 64, .int false 64], returnType := .int false 8, body :=
  (.bind 0 (.int false 64) (.argument 0)
  (.bind 1 (.int false 64) (.argument 1)
  (.bind 2 .bool (.comparison .ge (.local 1) (.local 0))
  (.branch (.local 2)
    (.ret (.constant (.int false 8 0)))
    (.bind 3 (.int false 64) (.arithmetic .sub .unchecked (.local 0) (.local 1))
    (.bind 4 .bool (.comparison .gt (.local 3) (.constant (.int false 64 6)))
    (.branch (.local 4)
      (.ret (.constant (.int false 8 0)))
      (.ret (.constant (.int false 8 1)))))))))) }

/-- Zig-AIR program for `src/blob_fee.zig:isBlobReservePriceActive` on `u64`:
    `if (base_fee == 0) return 0; return if (((base_fee - 1) >> 4) >= blob_fee) 1 else 0;`. -/
def fn_eip7918_reserve_u64 : Program :=
{ parameters := [.int false 64, .int false 64], returnType := .int false 8, body :=
  (.bind 0 (.int false 64) (.argument 0)
  (.bind 1 (.int false 64) (.argument 1)
  (.bind 2 .bool (.comparison .eq (.local 0) (.constant (.int false 64 0)))
  (.branch (.local 2)
    (.ret (.constant (.int false 8 0)))
    (.bind 3 (.int false 64) (.arithmetic .sub .unchecked (.local 0) (.constant (.int false 64 1)))
    (.bind 4 (.int false 64) (.shiftRight (.local 3) (.constant (.int false 6 4)))
    (.bind 5 .bool (.comparison .ge (.local 4) (.local 1))
    (.branch (.local 5)
      (.ret (.constant (.int false 8 1)))
      (.ret (.constant (.int false 8 0))))))))))) }

/-- Zig-AIR program for `src/flat/history.zig:computeHistoryFloor` with `retention != null`. -/
def fn_history_floor_some : Program :=
{ parameters := [.int false 64, .int false 64, .int false 64], returnType := .int false 64, body :=
  (.bind 0 (.int false 64) (.argument 0)
  (.bind 1 (.int false 64) (.argument 1)
  (.bind 2 (.int false 64) (.argument 2)
  (.bind 3 .bool (.comparison .eq (.local 1) (.constant (.int false 64 0)))
  (.branch (.local 3)
    (.bind 4 (.int false 64) (.extremum true (.local 0) (.local 2))
    (.ret (.local 4)))
    (.bind 5 .bool (.comparison .gt (.local 2) (.local 1))
    (.branch (.local 5)
      (.bind 6 (.int false 64) (.arithmetic .sub .unchecked (.local 2) (.local 1))
      (.bind 7 (.int false 64) (.extremum true (.local 0) (.local 6))
      (.ret (.local 7))))
      (.ret (.local 0))))))))) }

end ZevmZean.ClientOps.Programs
