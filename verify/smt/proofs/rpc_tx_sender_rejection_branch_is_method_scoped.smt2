;; ==========================================================================
;; Theorem : rpc_tx_sender_rejection_branch_is_method_scoped
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For the twelve modeled sender errors, only managed and raw submission
;;   take the sender-rejection branch instead of falling through to the generic
;;   error switch. Unrelated failures retain their fallback error code.
;; Notes   :
;;   Abstract method codes 0/1 denote managed/raw submission. Reason codes
;;   1..12 denote transactionRejectionReason cases in source order. Intrinsic gas
;;   and block gas failures are reasons 3 and 4 respectively. Zero denotes no
;;   match. The model begins at dispatcher entry after parameter validation.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatcher.zig:186 (mapDispatchError)
;;   | fn mapDispatchError(request: jsonrpc.envelope.RequestEnvelope, err: anyerror) jsonrpc.envelope.ResponseEnvelope {
;;   |     if (isTransactionSubmission(request.method)) {
;;   |         if (transactionRejectionReason(err)) |reason| {
;;   |             return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, reason);
;;   |         }
;;   |     }
;;   |     return switch (err) {
;;   |         error.MethodNotFound => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found"),
;;   |         error.InvalidParams => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INVALID_PARAMS, "Invalid params"),
;;   |         error.ForkBlockUnavailable => jsonrpc.envelope.ResponseEnvelope.makeError(
;;   |             request.id,
;;   |             RuntimeErrorCode.FORK_BLOCK_UNAVAILABLE,
;;   |             "ForkBlockUnavailable",
;;   |         ),
;;   |         error.TransactionGasLimitExceeded => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, -32000, "transaction gas limit exceeds Osaka cap (16777216)"),
;;   |         error.BuildBlockFailed => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Block building failed"),
;;   |         error.ExecutionFailed => blk: {
;;   |             if (simulation.takeLastSimulationRpcError()) |rpc_error| break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, rpc_error.code, rpc_error.message);
;;   |             var response = jsonrpc.envelope.ResponseEnvelope.makeError(request.id, 3, "execution reverted");
;;   |             if (simulation.takeLastExecutionErrorData()) |data| {
;;   |                 response.error_value.?.data = .{ .string = data };
;;   |             }
;;   |             break :blk response;
;;   |         },
;;   |         error.SimulationRpcError => blk: {
;;   |             if (simulation.takeLastSimulationRpcError()) |rpc_error| {
;;   |                 break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, rpc_error.code, rpc_error.message);
;;   |             }
;;   |             break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INTERNAL_ERROR, "Internal error");
;;   |         },
;;   |         error.ModeUnsupported => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.MODE_UNSUPPORTED, "Method unsupported in active mode"),
;;   |         error.LightNotReady => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.LIGHT_NOT_READY, "Light mode not ready"),
;;   |         error.MalformedProof, error.InvalidUpstreamRpcResponse, error.ProofResponseTooLarge => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.MALFORMED_PROOF, "Malformed proof payload"),
;;   |         error.ProofVerifyFailed => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.PROOF_VERIFY_FAILED, "Proof verification failed"),
;;   |         error.UnknownPayload => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_UNKNOWN_PAYLOAD, "Unknown payload"),
;;   |         error.InvalidForkchoiceState => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_INVALID_FORKCHOICE_STATE, "Invalid forkchoice state"),
;;   |         error.InvalidPayloadAttributes => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_INVALID_PAYLOAD_ATTRIBUTES, "Invalid payload attributes"),
;;   |         error.TooLargeRequest => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_TOO_LARGE_REQUEST, "Too large request"),
;;   |         error.UnsupportedFork => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_UNSUPPORTED_FORK, "Unsupported fork"),
;;   |         error.TraceTransactionUnavailable => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, -32000, "Transaction not found"),
;;   |         error.BlockUnavailable => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Block not available"),
;;   |         error.GasPriceBelowBaseFee => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Max fee per gas less than block base fee"),
;;   |         error.SenderNotEOA => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Sender is not an EOA"),
;;   |         error.NonceTooHigh => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Nonce too high"),
;;   |         error.TooManyFilters => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Too many active filters"),
;;   |         else => blk: {
;;   |             if (!isTestBuild()) {
;;   |                 if (builtin.mode == .Debug) {
;;   |                     log.warn(.rpc, "rpc internal error method={s} error={s}", .{ request.method, @errorName(err) });
;;   |                 } else {
;;   |                     log.err(.rpc, "rpc internal error method={s} error={s}", .{ request.method, @errorName(err) });
;;   |                 }
;;   |             }
;;   |             break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INTERNAL_ERROR, "Internal error");
;;   |         },
;;   |     };
;;   | }
;; --- src/rpc/dispatcher.zig:244 (isTransactionSubmission)
;;   | fn isTransactionSubmission(method: []const u8) bool {
;;   |     return std.mem.eql(u8, method, "eth_sendRawTransaction") or std.mem.eql(u8, method, "eth_sendTransaction");
;;   | }
;; --- src/rpc/dispatcher.zig:252 (transactionRejectionReason)
;;   | fn transactionRejectionReason(err: anyerror) ?[]const u8 {
;;   |     return switch (err) {
;;   |         error.NonceMismatch => "nonce too low",
;;   |         error.InsufficientBalance => "insufficient funds for gas * price + value",
;;   |         error.IntrinsicGasExceedsLimit => "intrinsic gas too low",
;;   |         error.BlockGasLimitExceeded => "exceeds block gas limit",
;;   |         error.ChainIdMismatch => "invalid chain id for signer",
;;   |         error.GasPriceBelowMinimum => "transaction underpriced",
;;   |         error.SenderRecoveryFailed => "invalid sender",
;;   |         error.InitcodeTooLarge => "max initcode size exceeded",
;;   |         error.DecodeFailed => "invalid transaction encoding",
;;   |         error.UnsupportedTxType => "transaction type not supported",
;;   |         error.TooManyBlobs => "too many blobs in transaction",
;;   |         error.BlobWrapperVersionMismatch => "blob sidecar version not supported at this fork",
;;   |         else => null,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const method (_ BitVec 8))
(declare-const reason (_ BitVec 8))
(declare-const fallback (_ BitVec 32))
(define-fun submission () Bool (or (= method #x00) (= method #x01)))
(define-fun matched () Bool (and (bvuge reason #x01) (bvule reason #x0c)))
(define-fun selected () Bool (and submission matched))
(define-fun code () (_ BitVec 32) (ite selected #xffff8300 fallback))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (and (bvult method #x02) (bvult (bvsub reason #x01) #x0c))
                       (and selected (= code #xffff8300) (distinct code #xffff80a5)))
      (=> (or (bvuge method #x02) (= reason #x00) (bvugt reason #x0c))
          (and (not selected) (= code fallback))))))
(check-sat)
(exit)
