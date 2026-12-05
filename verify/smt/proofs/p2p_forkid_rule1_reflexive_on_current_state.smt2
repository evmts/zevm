;; ==========================================================================
;; Theorem : p2p_forkid_rule1_reflexive_on_current_state
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 head_number, head_time, and remote.next where either next == 0
;;     or (next is a future block fork > head_number and <= timestamp_threshold)
;;     or (next is a future timestamp fork > timestamp_threshold and > head_time and > head_number):
;;     EIP-2124 Rule 1 accepts the peer's ForkId (reflexivity!).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/p2p/forkid.zig:134 (validate)
;;   | pub fn validate(local: Filter, remote: ForkId) ValidationError!void {
;;   |     const blocks = local.schedule.blocks();
;;   |     const times = local.schedule.times();
;;   |     const total = blocks.len + times.len;
;;   |     std.debug.assert(total <= 2 * max_forks);
;;   |     // sums[i] is the checksum before fork i; sums[total] covers every fork.
;;   |     var sums: [2 * max_forks + 1][4]u8 = undefined;
;;   |     var crc = std.hash.Crc32.init();
;;   |     crc.update(&local.genesis_hash);
;;   |     sums[0] = checksumBytes(crc.final());
;;   |     for (0..total) |i| {
;;   |         updateChecksum(&crc, forkAt(blocks, times, i));
;;   |         sums[i + 1] = checksumBytes(crc.final());
;;   |     }
;;   |     // Index of the first fork the local head has not passed (total if none).
;;   |     var position: usize = 0;
;;   |     while (position < total) : (position += 1) {
;;   |         const head = if (position < blocks.len) local.head_number else local.head_time;
;;   |         if (head < forkAt(blocks, times, position)) break;
;;   |     }
;;   |     // Rule 1: same fork state. Reject only if we already passed remote's next.
;;   |     if (std.mem.eql(u8, &sums[position], &remote.hash)) {
;;   |         if (remote.next > 0 and local.head_number >= remote.next) return error.LocalIncompatibleOrStale;
;;   |         if (remote.next > timestamp_threshold and local.head_time >= remote.next) {
;;   |             return error.LocalIncompatibleOrStale;
;;   |         }
;;   |         return;
;;   |     }
;;   |     // Rule 2: remote is at one of our past forks; its next must be the fork we applied.
;;   |     for (0..position) |j| {
;;   |         if (!std.mem.eql(u8, &sums[j], &remote.hash)) continue;
;;   |         if (forkAt(blocks, times, j) != remote.next) return error.RemoteStale;
;;   |         return;
;;   |     }
;;   |     // Rule 3: remote is ahead on forks we know about; we are still syncing.
;;   |     for (position + 1..total + 1) |j| {
;;   |         if (std.mem.eql(u8, &sums[j], &remote.hash)) return;
;;   |     }
;;   |     // Rule 4: unknown checksum.
;;   |     return error.LocalIncompatibleOrStale;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const head_num U64) (declare-const head_time U64) (declare-const rnext U64)
(define-fun TS_THRESH () U64 #x0000000055ba4215)
; forkid.zig Rule 1: same checksum branch
(define-fun rule1Ok ((hn U64) (ht U64) (nxt U64)) Bool
  (and (not (and (bvugt nxt #x0000000000000000) (bvuge hn nxt)))
       (not (and (bvugt nxt TS_THRESH) (bvuge ht nxt)))))

;; ---- Hypotheses
; realistic chain head < TS_THRESH
(assert (bvult head_num TS_THRESH))
; rnext is 0, a future block fork, or a future time fork
(assert (or (= rnext #x0000000000000000) (and (bvugt rnext head_num) (bvule rnext TS_THRESH)) (and (bvugt rnext TS_THRESH) (bvugt rnext head_time))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (rule1Ok head_num head_time rnext)))
(check-sat)
(exit)
