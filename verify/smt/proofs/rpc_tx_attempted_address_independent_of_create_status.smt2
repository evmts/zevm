;; ==========================================================================
;; Theorem : rpc_tx_attempted_address_independent_of_create_status
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A failed CREATE with no returned address exposes the same attempted
;;   address as a successful CREATE from the same sender and nonce. An ordinary
;;   call never exposes a contract address. The status bit distinguishes outcomes.
;; Notes   :
;;   Models receipt assembly and projection given a computed attempted
;;   address. Address computation, state rollback and allocations are outside this model.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:547 (processTransactionWithOptions)
;;   | pub fn processTransactionWithOptions(
;;   |     allocator: std.mem.Allocator,
;;   |     sm: *state_manager.StateManager,
;;   |     host_iface: guillotine_mini.HostInterface,
;;   |     caller: primitives.Address,
;;   |     tx: primitives.Transaction.LegacyTransaction,
;;   |     block_ctx: guillotine_mini.BlockContext,
;;   |     options: ProcessTransactionOptions,
;;   | ) TxError!primitives.Receipt.Receipt {
;;   |     const adapter = host_adapter.HostAdapter.fromHostInterface(host_iface);
;;   |     if (adapter) |a| a.clearHostError();
;;   | 
;;   |     const hardfork = options.hardfork_override orelse resolveHardfork(block_ctx);
;;   |     if (adapter) |a| a.empty_accounts_exist = hardfork.isBefore(.SPURIOUS_DRAGON);
;;   |     if (!options.skip_transaction_gas_limit_validation) try validateTransactionGasLimit(tx.gas_limit, hardfork);
;;   |     // Only caller-supplied overrides reach the EVM, plus the Hardhat
;;   |     // console.log sink when the host adapter carries the node buffer. An
;;   |     // override supersedes the native precompile and lets account bytecode at
;;   |     // its address run, so an implicit override for 0x01 would let state
;;   |     // shadow native ECRECOVER. The console.log address is not a precompile.
;;   |     const console_logs = options.console_logs orelse if (adapter) |a| a.console_logs else null;
;;   |     const pq_overrides: []const guillotine_mini.PrecompileOverride =
;;   |         if (options.pq_precompiles) &precompile_compat.pq_precompile_overrides else &.{};
;;   |     var precompile_stack_buf: [8]guillotine_mini.PrecompileOverride = undefined;
;;   |     var owned_precompile_overrides: ?[]guillotine_mini.PrecompileOverride = null;
;;   |     defer if (owned_precompile_overrides) |overrides| allocator.free(overrides);
;;   |     const extra_count = @intFromBool(console_logs != null) + pq_overrides.len;
;;   |     const effective_precompile_overrides: []const guillotine_mini.PrecompileOverride = if (extra_count > 0) blk: {
;;   |         const base = options.precompile_overrides.len;
;;   |         const total = base + extra_count;
;;   |         const overrides: []guillotine_mini.PrecompileOverride = if (total <= precompile_stack_buf.len)
;;   |             precompile_stack_buf[0..total]
;;   |         else heap_blk: {
;;   |             const allocated = allocator.alloc(guillotine_mini.PrecompileOverride, total) catch return TxError.OutOfMemory;
;;   |             owned_precompile_overrides = allocated;
;;   |             break :heap_blk allocated;
;;   |         };
;;   |         @memcpy(overrides[0..base], options.precompile_overrides);
;;   |         @memcpy(overrides[base..][0..pq_overrides.len], pq_overrides);
;;   |         if (console_logs) |buffer| overrides[total - 1] = buffer.precompileOverride();
;;   |         break :blk overrides;
;;   |     } else options.precompile_overrides;
;;   | 
;;   |     if (!transactionTypeSupported(options.receipt_type, hardfork)) return TxError.UnsupportedTransactionType;
;;   |     if (tx.gas_limit > block_ctx.block_gas_limit) return TxError.BlockGasLimitExceeded;
;;   |     if (options.remaining_block_gas) |remaining| {
;;   |         if (tx.gas_limit > remaining) return TxError.BlockGasLimitExceeded;
;;   |     }
;;   | 
;;   |     // Structural validity. These checks read no state and run before the
;;   |     // first state change, so an invalid transaction leaves the state untouched.
;;   |     if (tx.to == null) {
;;   |         // EIP-3860.
;;   |         if (tx.data.len > maxInitcodeSize(hardfork)) return TxError.InitcodeTooLarge;
;;   |         // EIP-4844 and EIP-7702 define `to` as a mandatory address.
;;   |         if (options.receipt_type == .eip4844 or options.receipt_type == .eip7702) return TxError.ContractCreationNotAllowed;
;;   |     }
;;   |     // Non-validating simulations (`skip_fee_validation`) may omit the blob
;;   |     // hashes and authorizations; block execution and admission may not.
;;   |     if (!options.skip_fee_validation and options.receipt_type == .eip7702) {
;;   |         const authorizations = options.authorization_list orelse &.{};
;;   |         if (authorizations.len == 0) return TxError.EmptyAuthorizationList;
;;   |     }
;;   | 
;;   |     if (!options.skip_sender_eoa_check) {
;;   |         const sender_code = sm.getCode(caller) catch |err| return stateError(err);
;;   |         if (sender_code.len != 0 and !(hardfork.isAtLeast(.PRAGUE) and isValidDelegationCode(sender_code))) {
;;   |             return TxError.SenderNotEOA;
;;   |         }
;;   |     }
;;   | 
;;   |     const current_nonce = sm.getNonce(caller) catch |err| return stateError(err);
;;   |     if (!options.skip_nonce_validation and current_nonce != tx.nonce) return TxError.NonceMismatch;
;;   | 
;;   |     const access_list: primitives.AccessList.AccessList = options.access_list orelse &.{};
;;   |     const authorizations: []const primitives.Authorization.Authorization =
;;   |         if (options.receipt_type == .eip7702) options.authorization_list orelse &.{} else &.{};
;;   |     const charges = try transaction_gas.Charges.init(hardfork, (transaction_gas.Shape{
;;   |         .sender = caller,
;;   |         .to = tx.to,
;;   |         .value = tx.value,
;;   |         .data = tx.data,
;;   |         .authorizations = authorizations.len,
;;   |     }).withAccessList(access_list));
;;   |     const budget = try charges.budget(hardfork, tx.gas_limit);
;;   | 
;;   |     const is_dynamic_fee = switch (options.receipt_type) {
;;   |         .eip1559, .eip4844, .eip7702 => true,
;;   |         .legacy, .eip2930 => false,
;;   |     };
;;   | 
;;   |     if (is_dynamic_fee) {
;;   |         const max_fee_per_gas = options.max_fee_per_gas orelse tx.gas_price;
;;   |         const max_priority_fee_per_gas = options.max_priority_fee_per_gas orelse 0;
;;   |         if (!options.skip_fee_validation) {
;;   |             if (max_priority_fee_per_gas > max_fee_per_gas) return TxError.TipExceedsFeeCap;
;;   |             if (max_fee_per_gas < block_ctx.block_base_fee) return TxError.GasPriceBelowBaseFee;
;;   |         }
;;   |     }
;;   | 
;;   |     const blob_hashes: []const [32]u8 = if (options.receipt_type == .eip4844) (options.blob_versioned_hashes orelse &.{}) else &.{};
;;   |     if (options.receipt_type == .eip4844 and hardfork.isAtLeast(.OSAKA) and blob_hashes.len > tx_encoding.MAX_BLOBS_PER_TRANSACTION) {
;;   |         return TxError.TooManyBlobs;
;;   |     }
;;   |     const blob_gas_used: u256 = if (options.receipt_type == .eip4844)
;;   |         options.blob_gas_used orelse (@as(u256, blob_hashes.len) * @as(u256, blob_fee.GAS_PER_BLOB))
;;   |     else
;;   |         0;
;;   |     if (hardfork.isAtLeast(.OSAKA) and blob_gas_used > @as(u256, tx_encoding.MAX_BLOBS_PER_TRANSACTION) * @as(u256, blob_fee.GAS_PER_BLOB)) {
;;   |         return TxError.TooManyBlobs;
;;   |     }
;;   |     if (options.remaining_block_blob_gas) |remaining| {
;;   |         if (blob_gas_used > remaining) return TxError.TooManyBlobs;
;;   |     }
;;   |     if (!options.skip_fee_validation and options.receipt_type == .eip4844) {
;;   |         if (blob_hashes.len == 0) return TxError.EmptyBlobHashes;
;;   |         for (blob_hashes) |hash| {
;;   |             if (hash[0] != BLOB_VERSIONED_HASH_VERSION_KZG) return TxError.InvalidBlobVersionedHash;
;;   |         }
;;   |     }
;;   |     const blob_gas_price: u256 = if (options.receipt_type == .eip4844) options.blob_gas_price orelse block_ctx.blob_base_fee else 0;
;;   |     const max_fee_per_blob_gas: u256 = if (options.receipt_type == .eip4844) options.max_fee_per_blob_gas orelse 0 else 0;
;;   |     if (!options.skip_fee_validation and options.receipt_type == .eip4844 and max_fee_per_blob_gas < blob_gas_price) return TxError.GasPriceBelowBaseFee;
;;   | 
;;   |     // EIP-1559 base-fee floor: non-dynamic-fee txs must pay at least the block base fee.
;;   |     const base_fee: u256 = if (hardfork.isAtLeast(.LONDON)) block_ctx.block_base_fee else 0;
;;   |     if (!options.skip_fee_validation and !is_dynamic_fee and tx.gas_price < base_fee) return TxError.GasPriceBelowBaseFee;
;;   | 
;;   |     const computed_effective_gas_price: u256 = if (is_dynamic_fee) blk: {
;;   |         const max_fee_per_gas = options.max_fee_per_gas orelse tx.gas_price;
;;   |         const max_priority_fee_per_gas = options.max_priority_fee_per_gas orelse 0;
;;   |         // Saturate: `base_fee + max_priority_fee_per_gas` overflows u256 for an
;;   |         // attacker-chosen tip. The result is capped by `max_fee_per_gas`, so
;;   |         // saturation is exact. When `max_fee_per_gas >= base_fee` this equals
;;   |         // `base_fee + @min(max_priority_fee_per_gas, max_fee_per_gas - base_fee)`.
;;   |         break :blk @min(max_fee_per_gas, base_fee +| max_priority_fee_per_gas);
;;   |     } else tx.gas_price;
;;   |     const balance_check_gas_price: u256 = if (is_dynamic_fee)
;;   |         options.max_fee_per_gas orelse tx.gas_price
;;   |     else
;;   |         computed_effective_gas_price;
;;   |     const potential_max_gas_cost = std.math.mul(u256, balance_check_gas_price, @as(u256, tx.gas_limit)) catch return TxError.InsufficientBalance;
;;   |     const potential_max_blob_gas_cost = std.math.mul(u256, max_fee_per_blob_gas, blob_gas_used) catch return TxError.InsufficientBalance;
;;   |     const potential_max_fee_cost = std.math.add(u256, potential_max_gas_cost, potential_max_blob_gas_cost) catch return TxError.InsufficientBalance;
;;   |     const total_cost = std.math.add(u256, tx.value, potential_max_fee_cost) catch return TxError.InsufficientBalance;
;;   |     const balance = sm.getBalance(caller) catch |err| return stateError(err);
;;   |     var charge_fees = true;
;;   |     if (balance < total_cost) {
;;   |         if (!options.skip_fee_balance_check or balance < tx.value) return TxError.InsufficientBalance;
;;   |         charge_fees = false;
;;   |     }
;;   |     const effective_gas_price: u256 = if (charge_fees) computed_effective_gas_price else 0;
;;   |     const effective_blob_gas_price: u256 = if (charge_fees) blob_gas_price else 0;
;;   |     const prepaid_gas_cost = if (charge_fees)
;;   |         std.math.mul(u256, effective_gas_price, @as(u256, tx.gas_limit)) catch return TxError.StateError
;;   |     else
;;   |         0;
;;   |     const prepaid_blob_gas_cost = if (charge_fees)
;;   |         std.math.mul(u256, effective_blob_gas_price, blob_gas_used) catch return TxError.StateError
;;   |     else
;;   |         0;
;;   |     const prepaid_fee_cost = std.math.add(u256, prepaid_gas_cost, prepaid_blob_gas_cost) catch return TxError.StateError;
;;   | 
;;   |     sm.checkpoint() catch |err| return stateError(err);
;;   |     var transaction_checkpoint_open = true;
;;   |     errdefer if (transaction_checkpoint_open) sm.revert();
;;   | 
;;   |     const balance_after_prepay = std.math.sub(u256, balance, prepaid_fee_cost) catch return TxError.InsufficientBalance;
;;   |     sm.setBalance(caller, balance_after_prepay) catch |err| return stateError(err);
;;   |     if (!options.skip_nonce_state_increment) {
;;   |         const next_nonce = if (options.skip_nonce_validation)
;;   |             current_nonce +% 1
;;   |         else
;;   |             std.math.add(u64, tx.nonce, 1) catch return TxError.NonceMismatch;
;;   |         sm.setNonce(caller, next_nonce) catch |err| return stateError(err);
;;   |     }
;;   | 
;;   |     // EIP-7702 step 4: every recovered authority joins `accessed_addresses`,
;;   |     // including the ones whose tuple is later skipped. Intrinsic access-list
;;   |     // gas was billed above from `options.access_list` only, so warming them
;;   |     // adds no intrinsic gas.
;;   |     var warm_authorities: std.ArrayList(primitives.Address) = .empty;
;;   |     defer warm_authorities.deinit(allocator);
;;   |     // Authorities whose tuple was applied. Their code and nonce changes
;;   |     // survive a failed execution, so they stay touched either way.
;;   |     var applied_authorities: std.ArrayList(primitives.Address) = .empty;
;;   |     defer applied_authorities.deinit(allocator);
;;   | 
;;   |     // Amsterdam pays for the authorization list and the delegate out of the
;;   |     // execution budget. If that fails, the whole list is undone and the
;;   |     // transaction is included as an out-of-gas failure.
;;   |     var dispatch = budget;
;;   |     var prepared = true;
;;   |     const metered = hardfork.isAtLeast(.AMSTERDAM) and authorizations.len > 0;
;;   |     if (metered) sm.checkpoint() catch |err| return stateError(err);
;;   |     var preparation_open = metered;
;;   |     errdefer if (preparation_open) sm.revert();
;;   |     var meter = AuthorizationMeter{ .allocator = allocator, .budget = &dispatch, .sender = caller, .to = tx.to, .value = tx.value };
;;   |     defer meter.deinit();
;;   | 
;;   |     const authorization_refund = applySetCodeAuthorizations(
;;   |         allocator,
;;   |         sm,
;;   |         adapter,
;;   |         block_ctx.chain_id,
;;   |         authorizations,
;;   |         &warm_authorities,
;;   |         &applied_authorities,
;;   |         if (metered) &meter else null,
;;   |     ) catch |err| switch (err) {
;;   |         error.AuthorizationOutOfGas => blk: {
;;   |             prepared = false;
;;   |             break :blk 0;
;;   |         },
;;   |         else => return stateError(err),
;;   |     };
;;   | 
;;   |     const target_code: []const u8 = if (tx.to) |to|
;;   |         sm.getCode(to) catch |err| return stateError(err)
;;   |     else
;;   |         &.{};
;;   |     if (prepared) if (tx.to) |to| {
;;   |         prepared = transaction_gas.chargeDelegateAccess(hardfork, target_code, caller, to, block_ctx.block_coinbase, access_list, warm_authorities.items, &dispatch);
;;   |         // The EVM charges this transfer inside its own checkpoint. Check here
;;   |         // that it can, while the authorization list can still be undone.
;;   |         if (prepared and metered and tx.value != 0 and !(accountExists(sm, adapter, to) catch |err| return stateError(err))) {
;;   |             var after_transfer = dispatch;
;;   |             prepared = after_transfer.chargeState(guillotine_mini.hardfork_hooks.GasSchedule.forFork(hardfork).new_account.state);
;;   |         }
;;   |     };
;;   |     if (preparation_open) {
;;   |         if (prepared) sm.commit() else {
;;   |             sm.revert();
;;   |             applied_authorities.clearRetainingCapacity();
;;   |         }
;;   |         preparation_open = false;
;;   |     }
;;   | 
;;   |     // Fast path for plain EOA-to-EOA native ETH transfers on Spurious Dragon+:
;;   |     // skips the inner state checkpoint and full EVM instantiation when `to` has no
;;   |     // code, is not a precompile, and no external backend/precompile override targets `to`.
;;   |     // Both built-in backends (guillotine-mini and Guillotine) produce exactly this
;;   |     // result for such a transfer; only `.external` runners may observe or mock it.
;;   |     // A transfer that emits a log needs the EVM to produce it.
;;   |     const is_fast_eoa_transfer = tx.to != null and
;;   |         !valueTransferEmitsLog(hardfork, tx.value) and
;;   |         target_code.len == 0 and
;;   |         adapter != null and
;;   |         adapter.?.balance_changes == null and
;;   |         options.inspector == null and
;;   |         findPrecompileOverride(effective_precompile_overrides, tx.to.?) == null and
;;   |         options.backend != .external and
;;   |         hardfork.isAtLeast(.SPURIOUS_DRAGON) and
;;   |         !guillotine_mini.evm.isPrecompileAddress(tx.to.?, hardfork);
;;   | 
;;   |     if (!is_fast_eoa_transfer) {
;;   |         sm.checkpoint() catch |err| return stateError(err);
;;   |     }
;;   |     var evm_checkpoint_open = !is_fast_eoa_transfer;
;;   |     errdefer if (evm_checkpoint_open) sm.revert();
;;   | 
;;   |     var result = blk: {
;;   |         if (!prepared) break :blk evm_backend.ExecutionResult{
;;   |             .success = false,
;;   |             .failure = .out_of_gas,
;;   |             .gas_left = 0,
;;   |             .state_gas_left = budget.state,
;;   |             .output = &.{},
;;   |         };
;;   |         if (is_fast_eoa_transfer) {
;;   |             const to = tx.to.?;
;;   |             if (tx.value > 0) {
;;   |                 if (balance_after_prepay < tx.value) return TxError.InsufficientBalance;
;;   |                 if (!caller.equals(to)) {
;;   |                     const target_balance = sm.getBalance(to) catch |err| return stateError(err);
;;   |                     sm.setBalance(caller, balance_after_prepay - tx.value) catch |err| return stateError(err);
;;   |                     sm.setBalance(to, std.math.add(u256, target_balance, tx.value) catch return TxError.StateError) catch |err| return stateError(err);
;;   |                 }
;;   |             } else {
;;   |                 try deleteTouchedEmptyAccount(sm, adapter, to);
;;   |             }
;;   |             break :blk evm_backend.ExecutionResult{
;;   |                 .success = true,
;;   |                 .evaluator = .transfer,
;;   |                 .gas_left = dispatch.regular,
;;   |                 .state_gas_left = dispatch.state,
;;   |                 .output = &.{},
;;   |                 .refund_counter = 0,
;;   |                 .logs = &.{},
;;   |                 .created_address = null,
;;   |             };
;;   |         }
;;   | 
;;   |         if (tx.to) |to| {
;;   |             if (target_code.len == 0 and !valueTransferEmitsLog(hardfork, tx.value)) {
;;   |                 if (findPrecompileOverride(effective_precompile_overrides, to)) |override| {
;;   |                     if (tx.value > 0) {
;;   |                         const caller_balance = sm.getBalance(caller) catch |err| return stateError(err);
;;   |                         if (caller_balance < tx.value) return TxError.InsufficientBalance;
;;   |                         // A self-transfer moves nothing. Writing both sides
;;   |                         // from balances read before either write would mint
;;   |                         // `tx.value`.
;;   |                         if (!caller.equals(to)) {
;;   |                             const target_balance = sm.getBalance(to) catch |err| return stateError(err);
;;   |                             sm.setBalance(caller, caller_balance - tx.value) catch |err| return stateError(err);
;;   |                             sm.setBalance(to, std.math.add(u256, target_balance, tx.value) catch return TxError.StateError) catch |err| return stateError(err);
;;   |                         }
;;   |                     }
;;   |                     var overridden = try executePrecompileOverrideOwned(
;;   |                         allocator,
;;   |                         override,
;;   |                         tx.data,
;;   |                         dispatch.regular,
;;   |                     );
;;   |                     overridden.state_gas_left = dispatch.state;
;;   |                     break :blk overridden;
;;   |                 }
;;   |             }
;;   |         }
;;   | 
;;   |         // A registered top-level override takes precedence over an external
;;   |         // runner. Mini invokes it and journals the Amsterdam transfer log.
;;   |         const backend: evm_backend.Backend = if (options.backend == .external and
;;   |             tx.to != null and target_code.len == 0 and valueTransferEmitsLog(hardfork, tx.value) and
;;   |             findPrecompileOverride(effective_precompile_overrides, tx.to.?) != null)
;;   |             .guillotine_mini
;;   |         else
;;   |             options.backend;
;;   |         break :blk backend.execute(allocator, .{
;;   |             .host = host_iface,
;;   |             .hardfork = hardfork,
;;   |             .block_context = block_ctx,
;;   |             .caller = caller,
;;   |             .to = tx.to,
;;   |             .value = tx.value,
;;   |             .input = tx.data,
;;   |             .gas = dispatch.regular,
;;   |             .state_gas = dispatch.state,
;;   |             .gas_price = effective_gas_price,
;;   |             .code = target_code,
;;   |             .access_list = options.access_list,
;;   |             .warm_addresses = warm_authorities.items,
;;   |             .blob_versioned_hashes = options.blob_versioned_hashes,
;;   |             .precompile_overrides = effective_precompile_overrides,
;;   |             .inspector = options.inspector,
;;   |             .passive_inspector = options.passive_inspector,
;;   |             .reusable_evm = options.reusable_evm,
;;   |             .capture_output = options.capture_output != null,
;;   |             .borrow_reusable_result = options.reusable_evm != null,
;;   |         }) catch |err| return switch (err) {
;;   |             error.OutOfMemory => TxError.OutOfMemory,
;;   |             error.EvmInitError => TxError.EvmInitError,
;;   |             error.UnsupportedChainInspector => TxError.UnsupportedChainInspector,
;;   |         };
;;   |     };
;;   |     defer result.deinit(allocator);
;;   | 
;;   |     try consumeHostError(adapter);
;;   |     // The copy is handed to the caller only once nothing below can fail, so
;;   |     // a failed transaction neither leaks it nor leaves `capture_output`
;;   |     // pointing at freed memory.
;;   |     var captured_output: ?[]u8 = null;
;;   |     errdefer if (captured_output) |bytes| allocator.free(bytes);
;;   |     if (options.capture_output != null) {
;;   |         const captured = if (tx.to == null and result.success) blk: {
;;   |             if (result.created_address) |created| {
;;   |                 break :blk sm.getCode(created) catch |err| return stateError(err);
;;   |             }
;;   |             break :blk result.output;
;;   |         } else result.output;
;;   |         captured_output = allocator.dupe(u8, captured) catch return TxError.OutOfMemory;
;;   |     }
;;   | 
;;   |     if (evm_checkpoint_open) {
;;   |         if (result.success) {
;;   |             sm.commit();
;;   |         } else {
;;   |             sm.revert();
;;   |         }
;;   |         evm_checkpoint_open = false;
;;   |     }
;;   | 
;;   |     const gas_consumed = budget.spent(result.gas_left, result.state_gas_left);
;;   |     // EIP-7623: the refund cap is computed on the non-floored gas
;;   |     // (intrinsic + execution gas), the refund is subtracted from that
;;   |     // non-floored value, and only THEN is the calldata floor applied as a
;;   |     // hard lower bound. Applying the floor first would both inflate the
;;   |     // refund cap and allow the final gas used to drop below the floor.
;;   |     const gas_used_without_floor = charges.intrinsic + gas_consumed;
;;   |     const refund_counter = std.math.add(u64, result.refund_counter, authorization_refund) catch std.math.maxInt(u64);
;;   |     const effective_gas_used = effectiveGasUsed(gas_used_without_floor, charges.floor, refund_counter, hardfork);
;;   |     const effective_gas_used_u256: u256 = @as(u256, effective_gas_used);
;;   | 
;;   |     const charged_gas_wei = std.math.mul(u256, effective_gas_price, effective_gas_used_u256) catch return TxError.StateError;
;;   |     const gas_refund_wei = std.math.sub(u256, prepaid_gas_cost, charged_gas_wei) catch return TxError.StateError;
;;   |     const charged_blob_gas_wei = std.math.mul(u256, effective_blob_gas_price, blob_gas_used) catch return TxError.StateError;
;;   |     const blob_gas_refund_wei = std.math.sub(u256, prepaid_blob_gas_cost, charged_blob_gas_wei) catch return TxError.StateError;
;;   |     const total_refund_wei = std.math.add(u256, gas_refund_wei, blob_gas_refund_wei) catch return TxError.StateError;
;;   |     const caller_balance = sm.getBalance(caller) catch |err| return stateError(err);
;;   |     sm.setBalance(caller, std.math.add(u256, caller_balance, total_refund_wei) catch return TxError.StateError) catch |err| return stateError(err);
;;   | 
;;   |     // EIP-1559 settlement: coinbase only earns the priority tip
;;   |     // (effective_gas_price - base_fee). Base fee is burned (not credited to
;;   |     // anyone). When base_fee == 0 (pre-London or test contexts) this collapses
;;   |     // to the legacy "all of gas_price goes to the miner" behavior.
;;   |     const priority_per_gas: u256 = if (effective_gas_price > base_fee) effective_gas_price - base_fee else 0;
;;   |     const coinbase_payment = std.math.mul(u256, priority_per_gas, effective_gas_used_u256) catch return TxError.StateError;
;;   |     if (coinbase_payment > 0) {
;;   |         const coinbase_balance = sm.getBalance(block_ctx.block_coinbase) catch |err| return stateError(err);
;;   |         sm.setBalance(block_ctx.block_coinbase, std.math.add(u256, coinbase_balance, coinbase_payment) catch return TxError.StateError) catch |err| return stateError(err);
;;   |     } else if (hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
;;   |         // EIP-161: fee settlement touches the beneficiary even when it earns
;;   |         // nothing. A beneficiary that exists and is empty is deleted here, so
;;   |         // every caller gets the rule, not only the block builder.
;;   |         try deleteTouchedEmptyAccount(sm, adapter, block_ctx.block_coinbase);
;;   |     } else {
;;   |         // Pre-Spurious Dragon: zero-fee transactions still touch the block
;;   |         // beneficiary and materialize an empty account in state.
;;   |         const coinbase_balance = sm.getBalance(block_ctx.block_coinbase) catch |err| return stateError(err);
;;   |         sm.setBalance(block_ctx.block_coinbase, coinbase_balance) catch |err| return stateError(err);
;;   |     }
;;   | 
;;   |     if (options.touched_accounts) |touched| {
;;   |         touched.put(caller, {}) catch return TxError.OutOfMemory;
;;   |         touched.put(block_ctx.block_coinbase, {}) catch return TxError.OutOfMemory;
;;   |         for (applied_authorities.items) |authority| {
;;   |             touched.put(authority, {}) catch return TxError.OutOfMemory;
;;   |         }
;;   |         // A failed execution reverts the touch on its recipient.
;;   |         if (result.success) {
;;   |             if (tx.to) |to| touched.put(to, {}) catch return TxError.OutOfMemory;
;;   |         }
;;   |     }
;;   | 
;;   |     const logs = try allocateEventLogs(allocator, result.logs);
;;   |     errdefer {
;;   |         for (logs) |event_log| {
;;   |             allocator.free(event_log.topics);
;;   |             allocator.free(event_log.data);
;;   |         }
;;   |         allocator.free(logs);
;;   |     }
;;   | 
;;   |     const tx_hash: primitives.Hash.Hash = options.canonical_tx_hash orelse try computeLegacyTxHash(allocator, tx);
;;   | 
;;   |     const receipt = primitives.Receipt.Receipt{
;;   |         .transaction_hash = tx_hash,
;;   |         .transaction_index = 0,
;;   |         .block_hash = primitives.Hash.ZERO,
;;   |         .block_number = block_ctx.block_number,
;;   |         .sender = caller,
;;   |         .to = tx.to,
;;   |         .cumulative_gas_used = effective_gas_used_u256,
;;   |         .gas_used = effective_gas_used_u256,
;;   |         // Report the attempted address even if the constructor reverted.
;;   |         .contract_address = if (tx.to == null)
;;   |             result.created_address orelse (primitives.Address.calculateCreateAddress(allocator, caller, tx.nonce) catch return TxError.OutOfMemory)
;;   |         else
;;   |             null,
;;   |         .logs = logs,
;;   |         .logs_bloom = computeLogsBloom(logs),
;;   |         .status = primitives.Receipt.TransactionStatus{ .success = result.success, .gas_used = effective_gas_used_u256 },
;;   |         .root = null,
;;   |         .effective_gas_price = effective_gas_price,
;;   |         .type = options.receipt_type,
;;   |         .blob_gas_used = if (options.receipt_type == .eip4844) blob_gas_used else null,
;;   |         .blob_gas_price = if (options.receipt_type == .eip4844) blob_gas_price else null,
;;   |     };
;;   | 
;;   |     sm.commit();
;;   |     transaction_checkpoint_open = false;
;;   | 
;;   |     if (options.capture_output) |output| output.* = captured_output.?;
;;   |     if (options.capture_execution) |info| {
;;   |         info.* = .{
;;   |             .max_used_gas = @max(gas_used_without_floor, charges.floor),
;;   |             .failure = if (result.success) null else result.failure orelse .other_halt,
;;   |             .evaluator = result.evaluator,
;;   |         };
;;   |         std.debug.assert(info.max_used_gas >= effective_gas_used);
;;   |     }
;;   |     return receipt;
;;   | }
;; --- src/rpc/block_queries.zig:1031 (receiptToResponse)
;;   | pub fn receiptToResponse(
;;   |     allocator: std.mem.Allocator,
;;   |     receipt: primitives.Receipt.Receipt,
;;   | ) !ReceiptResponse {
;;   |     const log_responses = try allocator.alloc(LogResponse, receipt.logs.len);
;;   |     for (receipt.logs, 0..) |log, i| {
;;   |         log_responses[i] = .{
;;   |             .address = log.address,
;;   |             .topics = log.topics,
;;   |             .data = log.data,
;;   |             .blockNumber = log.block_number,
;;   |             .blockHash = receipt.block_hash,
;;   |             .transactionHash = if (log.transaction_hash) |h| h else null,
;;   |             .transactionIndex = log.transaction_index,
;;   |             .logIndex = log.log_index,
;;   |             .removed = log.removed,
;;   |         };
;;   |     }
;;   | 
;;   |     return .{
;;   |         .transactionHash = receipt.transaction_hash,
;;   |         .transactionIndex = receipt.transaction_index,
;;   |         .blockHash = receipt.block_hash,
;;   |         .blockNumber = receipt.block_number,
;;   |         .from = receipt.sender,
;;   |         .to = receipt.to,
;;   |         .cumulativeGasUsed = receipt.cumulative_gas_used,
;;   |         .gasUsed = receipt.gas_used,
;;   |         .contractAddress = receipt.contract_address,
;;   |         .logs = log_responses,
;;   |         .logsBloom = receipt.logs_bloom,
;;   |         .status = if (receipt.status) |s| (if (s.success) @as(u8, 1) else @as(u8, 0)) else null,
;;   |         .root = receipt.root,
;;   |         .effectiveGasPrice = receipt.effective_gas_price,
;;   |         .type_field = txTypeToU8(receipt.type),
;;   |         .blobGasUsed = receipt.blob_gas_used,
;;   |         .blobGasPrice = receipt.blob_gas_price,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const attempted (_ BitVec 160))
(declare-const ignored (_ BitVec 160))
; 161-bit Option address with a high presence tag, including Some(zero).
(define-fun projected ((creation Bool) (returned Bool) (addr (_ BitVec 160)) (success Bool)) (_ BitVec 162)
  (concat (ite success #b1 #b0)
          (ite creation (concat #b1 (ite returned addr attempted)) (_ bv0 161))))
(define-fun failed () (_ BitVec 162) (projected true false ignored false))
(define-fun deployed () (_ BitVec 162) (projected true true attempted true))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ extract 160 0) failed) ((_ extract 160 0) deployed))
      (= ((_ extract 160 0) failed) (concat #b1 attempted))
      (distinct failed deployed)
      (= ((_ extract 160 0) (projected false true ignored true)) (_ bv0 161)))))
(check-sat)
(exit)
