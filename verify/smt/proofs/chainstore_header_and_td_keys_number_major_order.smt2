;; ==========================================================================
;; Theorem : chainstore_header_and_td_keys_number_major_order
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 numbers and 256-bit hashes: the 41-byte headerKey/tdKey (prefix || be64(number) || hash)
;;     orders number-major under byte-wise std.mem.order: a lower number sorts first regardless of hash,
;;     equal numbers order by hash bytes, and keys are injective in (number, hash).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/chainstore/disk_chain_store.zig:319 (headerKey)
;;   | fn headerKey(number: u64, hash: [32]u8) [41]u8 {
;;   |     var out: [41]u8 = undefined;
;;   |     out[0] = 'h';
;;   |     std.mem.writeInt(u64, out[1..9], number, .big);
;;   |     out[9..41].* = hash;
;;   |     return out;
;;   | }
;; --- src/chainstore/disk_chain_store.zig:327 (tdKey)
;;   | fn tdKey(number: u64, hash: [32]u8) [41]u8 {
;;   |     var out: [41]u8 = undefined;
;;   |     out[0] = 't';
;;   |     std.mem.writeInt(u64, out[1..9], number, .big);
;;   |     out[9..41].* = hash;
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const na U64) (declare-const nb U64) (declare-const ha Word) (declare-const hb Word)
(define-fun lex41 ((x (_ BitVec 328)) (y (_ BitVec 328))) Bool
  (ite (= ((_ extract 327 320) x) ((_ extract 327 320) y)) (ite (= ((_ extract 319 312) x) ((_ extract 319 312) y)) (ite (= ((_ extract 311 304) x) ((_ extract 311 304) y)) (ite (= ((_ extract 303 296) x) ((_ extract 303 296) y)) (ite (= ((_ extract 295 288) x) ((_ extract 295 288) y)) (ite (= ((_ extract 287 280) x) ((_ extract 287 280) y)) (ite (= ((_ extract 279 272) x) ((_ extract 279 272) y)) (ite (= ((_ extract 271 264) x) ((_ extract 271 264) y)) (ite (= ((_ extract 263 256) x) ((_ extract 263 256) y)) (ite (= ((_ extract 255 248) x) ((_ extract 255 248) y)) (ite (= ((_ extract 247 240) x) ((_ extract 247 240) y)) (ite (= ((_ extract 239 232) x) ((_ extract 239 232) y)) (ite (= ((_ extract 231 224) x) ((_ extract 231 224) y)) (ite (= ((_ extract 223 216) x) ((_ extract 223 216) y)) (ite (= ((_ extract 215 208) x) ((_ extract 215 208) y)) (ite (= ((_ extract 207 200) x) ((_ extract 207 200) y)) (ite (= ((_ extract 199 192) x) ((_ extract 199 192) y)) (ite (= ((_ extract 191 184) x) ((_ extract 191 184) y)) (ite (= ((_ extract 183 176) x) ((_ extract 183 176) y)) (ite (= ((_ extract 175 168) x) ((_ extract 175 168) y)) (ite (= ((_ extract 167 160) x) ((_ extract 167 160) y)) (ite (= ((_ extract 159 152) x) ((_ extract 159 152) y)) (ite (= ((_ extract 151 144) x) ((_ extract 151 144) y)) (ite (= ((_ extract 143 136) x) ((_ extract 143 136) y)) (ite (= ((_ extract 135 128) x) ((_ extract 135 128) y)) (ite (= ((_ extract 127 120) x) ((_ extract 127 120) y)) (ite (= ((_ extract 119 112) x) ((_ extract 119 112) y)) (ite (= ((_ extract 111 104) x) ((_ extract 111 104) y)) (ite (= ((_ extract 103 96) x) ((_ extract 103 96) y)) (ite (= ((_ extract 95 88) x) ((_ extract 95 88) y)) (ite (= ((_ extract 87 80) x) ((_ extract 87 80) y)) (ite (= ((_ extract 79 72) x) ((_ extract 79 72) y)) (ite (= ((_ extract 71 64) x) ((_ extract 71 64) y)) (ite (= ((_ extract 63 56) x) ((_ extract 63 56) y)) (ite (= ((_ extract 55 48) x) ((_ extract 55 48) y)) (ite (= ((_ extract 47 40) x) ((_ extract 47 40) y)) (ite (= ((_ extract 39 32) x) ((_ extract 39 32) y)) (ite (= ((_ extract 31 24) x) ((_ extract 31 24) y)) (ite (= ((_ extract 23 16) x) ((_ extract 23 16) y)) (ite (= ((_ extract 15 8) x) ((_ extract 15 8) y)) (ite (= ((_ extract 7 0) x) ((_ extract 7 0) y)) false (bvult ((_ extract 7 0) x) ((_ extract 7 0) y))) (bvult ((_ extract 15 8) x) ((_ extract 15 8) y))) (bvult ((_ extract 23 16) x) ((_ extract 23 16) y))) (bvult ((_ extract 31 24) x) ((_ extract 31 24) y))) (bvult ((_ extract 39 32) x) ((_ extract 39 32) y))) (bvult ((_ extract 47 40) x) ((_ extract 47 40) y))) (bvult ((_ extract 55 48) x) ((_ extract 55 48) y))) (bvult ((_ extract 63 56) x) ((_ extract 63 56) y))) (bvult ((_ extract 71 64) x) ((_ extract 71 64) y))) (bvult ((_ extract 79 72) x) ((_ extract 79 72) y))) (bvult ((_ extract 87 80) x) ((_ extract 87 80) y))) (bvult ((_ extract 95 88) x) ((_ extract 95 88) y))) (bvult ((_ extract 103 96) x) ((_ extract 103 96) y))) (bvult ((_ extract 111 104) x) ((_ extract 111 104) y))) (bvult ((_ extract 119 112) x) ((_ extract 119 112) y))) (bvult ((_ extract 127 120) x) ((_ extract 127 120) y))) (bvult ((_ extract 135 128) x) ((_ extract 135 128) y))) (bvult ((_ extract 143 136) x) ((_ extract 143 136) y))) (bvult ((_ extract 151 144) x) ((_ extract 151 144) y))) (bvult ((_ extract 159 152) x) ((_ extract 159 152) y))) (bvult ((_ extract 167 160) x) ((_ extract 167 160) y))) (bvult ((_ extract 175 168) x) ((_ extract 175 168) y))) (bvult ((_ extract 183 176) x) ((_ extract 183 176) y))) (bvult ((_ extract 191 184) x) ((_ extract 191 184) y))) (bvult ((_ extract 199 192) x) ((_ extract 199 192) y))) (bvult ((_ extract 207 200) x) ((_ extract 207 200) y))) (bvult ((_ extract 215 208) x) ((_ extract 215 208) y))) (bvult ((_ extract 223 216) x) ((_ extract 223 216) y))) (bvult ((_ extract 231 224) x) ((_ extract 231 224) y))) (bvult ((_ extract 239 232) x) ((_ extract 239 232) y))) (bvult ((_ extract 247 240) x) ((_ extract 247 240) y))) (bvult ((_ extract 255 248) x) ((_ extract 255 248) y))) (bvult ((_ extract 263 256) x) ((_ extract 263 256) y))) (bvult ((_ extract 271 264) x) ((_ extract 271 264) y))) (bvult ((_ extract 279 272) x) ((_ extract 279 272) y))) (bvult ((_ extract 287 280) x) ((_ extract 287 280) y))) (bvult ((_ extract 295 288) x) ((_ extract 295 288) y))) (bvult ((_ extract 303 296) x) ((_ extract 303 296) y))) (bvult ((_ extract 311 304) x) ((_ extract 311 304) y))) (bvult ((_ extract 319 312) x) ((_ extract 319 312) y))) (bvult ((_ extract 327 320) x) ((_ extract 327 320) y))))
(define-fun hk ((n U64) (h Word)) (_ BitVec 328) (concat #x68 n h))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (bvult na nb) (lex41 (hk na ha) (hk nb hb)))
     (=> (= na nb) (= (lex41 (hk na ha) (hk nb hb)) (bvult ha hb)))
     (= (= (hk na ha) (hk nb hb)) (and (= na nb) (= ha hb))))))
(check-sat)
(exit)
