;; ==========================================================================
;; Theorem : telemetry_stage_microsecond_carry
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For two nonnegative microsecond-aligned stage durations whose
;;   sum fits in u64 nanoseconds, the cumulative split into seconds and six
;;   fractional digits equals the split obtained by carrying the two remainders.
;;   The split reconstructs the exact elapsed nanoseconds.
;; Notes   :
;;   Models one addFrom field below saturation. Covers the integer
;;   oracle used by the metrics_render tests. The f64 conversion and decimal
;;   formatter are compared with the oracle in Zig, not modeled here.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/telemetry.zig:100 (addFrom)
;;   |     pub fn addFrom(self: *BlockStageProfile, other: BlockStageProfile) void {
;;   |         self.tx_count +|= other.tx_count;
;;   |         self.gas_used +|= other.gas_used;
;;   |         self.header_check_ns +|= other.header_check_ns;
;;   |         self.state_replay_ns +|= other.state_replay_ns;
;;   |         self.tx_decode_ns +|= other.tx_decode_ns;
;;   |         self.sig_recovery_ns +|= other.sig_recovery_ns;
;;   |         self.system_calls_pre_ns +|= other.system_calls_pre_ns;
;;   |         self.tx_validate_ns +|= other.tx_validate_ns;
;;   |         self.evm_exec_ns +|= other.evm_exec_ns;
;;   |         self.host_state_ns +|= other.host_state_ns;
;;   |         self.withdrawals_ns +|= other.withdrawals_ns;
;;   |         self.system_calls_post_ns +|= other.system_calls_post_ns;
;;   |         self.prune_empty_ns +|= other.prune_empty_ns;
;;   |         self.txs_root_ns +|= other.txs_root_ns;
;;   |         self.receipts_root_ns +|= other.receipts_root_ns;
;;   |         self.storage_roots_ns +|= other.storage_roots_ns;
;;   |         self.state_root_ns +|= other.state_root_ns;
;;   |         self.persist_ns +|= other.persist_ns;
;;   |         self.total_ns +|= other.total_ns;
;;   |         self.host_sload_count +|= other.host_sload_count;
;;   |         self.host_sstore_count +|= other.host_sstore_count;
;;   |         self.host_account_reads +|= other.host_account_reads;
;;   |         self.host_code_reads +|= other.host_code_reads;
;;   |         self.storage_root_cache_hits +|= other.storage_root_cache_hits;
;;   |         self.storage_root_cache_misses +|= other.storage_root_cache_misses;
;;   |         self.storage_trie_incremental_hits +|= other.storage_trie_incremental_hits;
;;   |         self.account_trie_incremental_updates +|= other.account_trie_incremental_updates;
;;   |         self.code_hash_cache_hits +|= other.code_hash_cache_hits;
;;   |         self.code_hash_cache_misses +|= other.code_hash_cache_misses;
;;   |         self.evm_instances_created +|= other.evm_instances_created;
;;   |         self.evm_instances_reused +|= other.evm_instances_reused;
;;   |     }
;; --- src/telemetry.zig:573 (recordBlock)
;;   | pub fn recordBlock(profile: BlockStageProfile) void {
;;   |     if (!isEnabled()) return;
;;   |     {
;;   |         global_registry.mutex.lock();
;;   |         defer global_registry.mutex.unlock();
;;   |         global_registry.blocks[global_registry.block_head] = profile;
;;   |         global_registry.block_head = (global_registry.block_head + 1) % MAX_RECENT_BLOCKS;
;;   |         if (global_registry.block_count < MAX_RECENT_BLOCKS) {
;;   |             global_registry.block_count += 1;
;;   |         }
;;   |         global_registry.total_blocks_recorded += 1;
;;   |         global_registry.lifetime_stages.addFrom(profile);
;;   |     }
;;   |     if (log_blocks_flag.load(.monotonic) and builtin.os.tag != .wasi and !builtin.target.cpu.arch.isWasm()) {
;;   |         logBlockProfileStderr(profile);
;;   |     }
;;   | }
;; --- src/metrics_render.zig:384 (writeTelemetryMetrics)
;;   | fn writeTelemetryMetrics(w: anytype, t: *const telemetry.PrometheusSnapshot) !void {
;;   |     const last_mgas: f64 = if (t.last_block) |b| b.mgasPerSec() else 0.0;
;;   |     try w.print(
;;   |         "# HELP zevm_telemetry_blocks_total Total blocks profiled since process start.\n" ++
;;   |             "# TYPE zevm_telemetry_blocks_total counter\nzevm_telemetry_blocks_total {d}\n" ++
;;   |             "# HELP zevm_telemetry_last_block_mgas_per_sec Gas throughput of the most recent profiled block.\n" ++
;;   |             "# TYPE zevm_telemetry_last_block_mgas_per_sec gauge\nzevm_telemetry_last_block_mgas_per_sec {d:.3}\n" ++
;;   |             "# HELP zevm_telemetry_stage_seconds_total Cumulative monotonic seconds spent per block stage.\n" ++
;;   |             "# TYPE zevm_telemetry_stage_seconds_total counter\n",
;;   |         .{ t.total_blocks_recorded, last_mgas },
;;   |     );
;;   |     const stages = [_]struct { name: []const u8, ns: u64 }{
;;   |         .{ .name = "header_check", .ns = t.lifetime_stages.header_check_ns },
;;   |         .{ .name = "state_replay", .ns = t.lifetime_stages.state_replay_ns },
;;   |         .{ .name = "tx_decode", .ns = t.lifetime_stages.tx_decode_ns },
;;   |         .{ .name = "sig_recovery", .ns = t.lifetime_stages.sig_recovery_ns },
;;   |         .{ .name = "system_calls_pre", .ns = t.lifetime_stages.system_calls_pre_ns },
;;   |         .{ .name = "tx_validate", .ns = t.lifetime_stages.tx_validate_ns },
;;   |         .{ .name = "evm_exec", .ns = t.lifetime_stages.evm_exec_ns },
;;   |         .{ .name = "host_state", .ns = t.lifetime_stages.host_state_ns },
;;   |         .{ .name = "withdrawals", .ns = t.lifetime_stages.withdrawals_ns },
;;   |         .{ .name = "system_calls_post", .ns = t.lifetime_stages.system_calls_post_ns },
;;   |         .{ .name = "prune_empty", .ns = t.lifetime_stages.prune_empty_ns },
;;   |         .{ .name = "txs_root", .ns = t.lifetime_stages.txs_root_ns },
;;   |         .{ .name = "receipts_root", .ns = t.lifetime_stages.receipts_root_ns },
;;   |         .{ .name = "storage_roots", .ns = t.lifetime_stages.storage_roots_ns },
;;   |         .{ .name = "state_root", .ns = t.lifetime_stages.state_root_ns },
;;   |         .{ .name = "persist", .ns = t.lifetime_stages.persist_ns },
;;   |     };
;;   |     for (stages) |st| {
;;   |         try w.print("zevm_telemetry_stage_seconds_total{{stage=\"{s}\"}} {d:.6}\n", .{
;;   |             st.name,
;;   |             @as(f64, @floatFromInt(st.ns)) / 1e9,
;;   |         });
;;   |     }
;;   |     if (t.rpc_method_count > 0) try writeRpcPrometheusFamilies(w, t.rpc_methods[0..t.rpc_method_count]);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const a Int)
(declare-const b Int)
(define-fun ns () Int (* 1000 (+ a b)))
(define-fun cumulative () Int (ite (> ns 18446744073709551615) 18446744073709551615 ns))
(define-fun seconds () Int (div cumulative 1000000000))
(define-fun fraction () Int (div (mod cumulative 1000000000) 1000))
(define-fun partial () Int (+ (mod a 1000000) (mod b 1000000)))
(define-fun carry () Int (ite (>= partial 1000000) 1 0))

;; ---- Hypotheses
; microseconds
(assert (and (>= a 0) (>= b 0)))
; fits
(assert (<= ns 18446744073709551615))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= seconds (+ (div a 1000000) (div b 1000000) carry))
      (= fraction (- partial (* 1000000 carry)))
      (<= 0 fraction) (< fraction 1000000)
      (= ns (+ (* 1000000000 seconds) (* 1000 fraction))))))
(check-sat)
(exit)
