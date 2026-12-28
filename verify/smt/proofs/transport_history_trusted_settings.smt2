;; ==========================================================================
;; Theorem : transport_history_trusted_settings
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For chain ID and block gas limit, command line values precede
;;   the file and defaults. Explicit zero at the selected level is rejected
;;   even if a lower layer holds a valid setting.
;; Notes   :
;;   One setting at a time on a trusted dev node, after argument parsing.
;;   No network presets. Default assumed nonzero. Other options valid.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/config.zig:593 (resolveTrusted)
;;   | fn resolveTrusted(
;;   |     allocator: std.mem.Allocator,
;;   |     options: cli.Options,
;;   |     file: ?FileTrusted,
;;   | ) LoadError!TrustedConfig {
;;   |     const file_value = file orelse FileTrusted{};
;;   |     const coinbase_index = options.coinbase_index orelse file_value.coinbase_index orelse 0;
;;   |     if (coinbase_index >= node_runtime.DEFAULT_DEV_ACCOUNTS.len) {
;;   |         return error.InvalidConfig;
;;   |     }
;;   |     const preset = try resolvePreset(options, file_value);
;;   | 
;;   |     const fork = try resolveFork(allocator, options, file_value.fork);
;;   |     errdefer freeFork(allocator, fork);
;;   |     const genesis_path_value = options.genesis_alloc_path orelse file_value.genesis_alloc_path;
;;   |     const genesis_alloc_path = try dupeOptional(allocator, genesis_path_value);
;;   |     errdefer if (genesis_alloc_path) |path| allocator.free(path);
;;   |     const chain_rlp_path = try dupeOptional(allocator, options.chain_rlp_path orelse file_value.chain_rlp_path);
;;   |     errdefer if (chain_rlp_path) |path| allocator.free(path);
;;   |     const engine_sync_fallback_url = try dupeOptional(allocator, file_value.engine_sync_fallback_url);
;;   |     errdefer if (engine_sync_fallback_url) |url| allocator.free(url);
;;   |     const execution_fixture_rpc_dir = try dupeOptional(
;;   |         allocator,
;;   |         options.execution_fixture_rpc_dir orelse file_value.execution_fixture_rpc_dir,
;;   |     );
;;   |     errdefer if (execution_fixture_rpc_dir) |path| allocator.free(path);
;;   |     const datadir = try resolveDatadir(allocator, options, file_value, fork != null, preset);
;;   |     errdefer if (datadir) |path| allocator.free(path);
;;   |     const era1_dir = try dupeOptional(allocator, options.era1_dir orelse file_value.era1_dir);
;;   |     errdefer if (era1_dir) |path| allocator.free(path);
;;   |     const cache_mb = options.cache_mb orelse file_value.cache_mb orelse DEFAULT_CACHE_MB;
;;   |     if (cache_mb < MIN_CACHE_MB) return error.InvalidConfig;
;;   |     const sync_mode = options.sync_mode orelse file_value.sync_mode orelse
;;   |         if (preset != null) cli.SyncMode.snap else cli.SyncMode.full;
;;   |     const p2p = try resolveP2p(allocator, options, file_value, preset);
;;   |     errdefer freeP2p(allocator, p2p);
;;   | 
;;   |     const selected_chain: ?chains.ChainId = if (comptime zevm_build_options.light_only_wasm)
;;   |         null
;;   |     else blk: {
;;   |         const raw_chain = options.chain orelse file_value.chain orelse break :blk null;
;;   |         const parsed_chain = chains.fromString(raw_chain) orelse return error.InvalidConfig;
;;   |         if (preset != null and parsed_chain != .ethereum) return error.InvalidConfig;
;;   |         break :blk parsed_chain;
;;   |     };
;;   |     const chain_meta: ?(if (zevm_build_options.light_only_wasm) void else chains.ChainMetadata) = if (comptime zevm_build_options.light_only_wasm)
;;   |         null
;;   |     else if (selected_chain) |cid|
;;   |         chains.metadata(cid)
;;   |     else
;;   |         null;
;;   | 
;;   |     // Zero values are syntactically valid but semantically broken: chain id 0
;;   |     // disables EIP-155 replay protection and a zero gas limit mines nothing.
;;   |     const default_chain_id = if (preset) |value|
;;   |         value.chain_id
;;   |     else if (comptime !zevm_build_options.light_only_wasm)
;;   |         (if (chain_meta) |m| m.chain_id else node_runtime.DEFAULT_CHAIN_ID)
;;   |     else
;;   |         node_runtime.DEFAULT_CHAIN_ID;
;;   |     const chain_id = options.chain_id orelse file_value.chain_id orelse default_chain_id;
;;   |     if (chain_id == 0) return error.InvalidConfig;
;;   |     const default_block_gas_limit = if (comptime !zevm_build_options.light_only_wasm)
;;   |         (if (chain_meta) |m| m.block_gas_limit else DEFAULT_BLOCK_GAS_LIMIT)
;;   |     else
;;   |         DEFAULT_BLOCK_GAS_LIMIT;
;;   |     const block_gas_limit = options.block_gas_limit orelse file_value.block_gas_limit orelse default_block_gas_limit;
;;   |     if (block_gas_limit == 0) return error.InvalidConfig;
;;   |     if (preset) |value| std.debug.assert(chain_id == value.chain_id and genesis_alloc_path == null and fork == null);
;;   | 
;;   |     return .{
;;   |         .gpu_shadow = file_value.gpu_shadow,
;;   |         .gpu_execute = file_value.gpu_execute,
;;   |         .gpu_min_calls = file_value.gpu_min_calls,
;;   |         .chain_id = chain_id,
;;   |         .coinbase_index = coinbase_index,
;;   |         .initial_balance = options.initial_balance orelse file_value.initial_balance orelse node_runtime.DEFAULT_BALANCE,
;;   |         .gas_price = options.gas_price orelse file_value.gas_price orelse node_runtime.DEFAULT_GAS_PRICE,
;;   |         .base_fee = options.base_fee orelse file_value.base_fee orelse node_runtime.DEFAULT_BASE_FEE,
;;   |         .blob_base_fee = options.blob_base_fee orelse file_value.blob_base_fee orelse node_runtime.DEFAULT_BLOB_BASE_FEE,
;;   |         .max_priority_fee_per_gas = options.max_priority_fee_per_gas orelse file_value.max_priority_fee_per_gas orelse node_runtime.DEFAULT_MAX_PRIORITY_FEE,
;;   |         .block_gas_limit = block_gas_limit,
;;   |         .mining_config = try resolveMining(options, file_value.mining_config, preset != null),
;;   |         .hardfork_config = if (preset) |value|
;;   |             value.chain_config
;;   |         else if (file_value.hardfork_config == null and !zevm_build_options.light_only_wasm and chain_meta != null and selected_chain.? != .ethereum)
;;   |             hardfork_schedule.chainConfigForHardfork(chain_meta.?.hardfork)
;;   |         else
;;   |             try resolveHardforkConfig(chain_id, file_value.hardfork_config),
;;   |         .fork = fork,
;;   |         .engine_sync_fallback_url = engine_sync_fallback_url,
;;   |         .genesis_alloc_path = genesis_alloc_path,
;;   |         .chain_rlp_path = chain_rlp_path,
;;   |         .execution_apis = options.execution_apis,
;;   |         .execution_fixture_rpc_dir = execution_fixture_rpc_dir,
;;   |         .datadir = datadir,
;;   |         .storage_engine = options.storage_engine orelse file_value.storage_engine,
;;   |         .sync_mode = sync_mode,
;;   |         .cache_mb = cache_mb,
;;   |         .era1_dir = era1_dir,
;;   |         .history_retention = resolveHistoryRetention(options),
;;   |         .p2p = p2p,
;;   |         .network = if (preset) |value| value.network else null,
;;   |         .chain = selected_chain,
;;   |         .expected_genesis_hash = if (preset) |value| value.genesis_hash else null,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const cli U64) (declare-const file U64) (declare-const fallback U64)
(declare-const hasCli Bool) (declare-const hasFile Bool)
(define-fun selected () U64 (ite hasCli cli (ite hasFile file fallback)))
(define-fun zero () U64 (_ bv0 64))

;; ---- Hypotheses
; valid default
(assert (bvugt fallback zero))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (= selected zero) (or (and hasCli (= cli zero))
                                   (and (not hasCli) hasFile (= file zero))))
 (=> hasCli (= selected cli))
 (=> (and (not hasCli) hasFile) (= selected file))
 (=> (not (or hasCli hasFile)) (= selected fallback)))))
(check-sat)
(exit)
