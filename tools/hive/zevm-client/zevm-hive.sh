#!/usr/bin/env bash
set -euo pipefail

# This adapter starts ZEVM with RPC and Engine API listeners. Hive bootnode
# configuration and discovery v5 are outside the adapter's devp2p support.
if [ "${HIVE_GRAPHQL_ENABLED:-}" = "1" ]; then
  echo "error: ZEVM does not implement Ethereum GraphQL API (HIVE_GRAPHQL_ENABLED=1)" >&2
  exit 1
fi
if [ -n "${HIVE_BOOTNODE:-}" ] || [ -n "${HIVE_DISCV5:-}" ]; then
  echo "error: the ZEVM Hive adapter does not configure bootnodes or discovery v5 (HIVE_BOOTNODE/HIVE_DISCV5 unsupported)" >&2
  exit 1
fi

chain_id="${HIVE_CHAIN_ID:-31337}"
blob_base_fee="${ZEVM_HIVE_BLOB_BASE_FEE:-1}"
zevm_pid=""
proxy_pid=""
proxy_config="$(mktemp)"
config_path="$(mktemp)"
generated_chain_rlp_path=""
jwt_secret_path="$(mktemp)"
# Shared fixture key specified by Hive for authenticated Engine API calls.
printf '%s' '7365637265747365637265747365637265747365637265747365637265747365' > "$jwt_secret_path"
internal_rpc_port="${ZEVM_HIVE_INTERNAL_RPC_PORT:-18545}"
internal_engine_port="${ZEVM_HIVE_INTERNAL_ENGINE_PORT:-18551}"
public_engine_target_port="$internal_engine_port"
public_rpc_target_port="$internal_rpc_port"
block_rlp_files=()
engine_api_mode="false"
if [ "${HIVE_TERMINAL_TOTAL_DIFFICULTY_PASSED:-}" = "1" ]; then
  engine_api_mode="true"
fi
default_shanghai_timestamp="0"
default_cancun_timestamp="0"
if [ "$engine_api_mode" = "true" ]; then
  default_shanghai_timestamp="9223372036854775807"
  default_cancun_timestamp="9223372036854775807"
fi
rpc_url="http://127.0.0.1:${internal_rpc_port}"
engine_sync_fallback_rpc="${ZEVM_ENGINE_SYNC_FALLBACK_RPC:-}"
mining_type="manual"
mining_block_time="0"
if [ -n "${HIVE_CLIQUE_PERIOD:-}" ]; then
  mining_type="interval"
  mining_block_time="${HIVE_CLIQUE_PERIOD}"
fi

cleanup() {
  if [ -n "$proxy_pid" ]; then
    kill "$proxy_pid" >/dev/null 2>&1 || true
  fi
  rm -f "$proxy_config"
  if [ -n "$zevm_pid" ]; then
    kill "$zevm_pid" >/dev/null 2>&1 || true
  fi
  rm -f "$config_path"
  rm -f "$jwt_secret_path"
  if [ -n "$generated_chain_rlp_path" ]; then
    rm -f "$generated_chain_rlp_path"
  fi
}
trap cleanup EXIT INT TERM

wait_for_rpc() {
  local attempts="${ZEVM_HIVE_RPC_WAIT_ATTEMPTS:-2400}"
  local interval="${ZEVM_HIVE_RPC_WAIT_INTERVAL:-0.05}"
  for _ in $(seq 1 "$attempts"); do
    if curl -fsS \
      -H 'content-type: application/json' \
      --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' \
      "$rpc_url" >/dev/null 2>&1; then
      return 0
    fi

    if ! kill -0 "$zevm_pid" >/dev/null 2>&1; then
      echo "zevm exited before RPC became ready" >&2
      return 1
    fi
    sleep "$interval"
  done

  echo "timed out waiting for zevm RPC" >&2
  return 1
}

start_proxies() {
  # The simulator addresses the container by IP. Forward requests directly to
  # ZEVM's loopback RPC and Engine API listeners while preserving credentials.
  cat > "$proxy_config" <<EOF
defaults
  mode http
  timeout connect 5s
  timeout client 60s
  timeout server 60s
listen public-rpc
  bind *:8545
  http-request set-header Host 127.0.0.1:$public_rpc_target_port
  server zevm 127.0.0.1:$public_rpc_target_port
listen engine-rpc
  bind *:8551
  http-request set-header Host 127.0.0.1:$public_engine_target_port
  server engine 127.0.0.1:$public_engine_target_port
EOF
  haproxy -c -f "$proxy_config"
  haproxy -db -f "$proxy_config" &
  proxy_pid="$!"
}

has_genesis=false
genesis_path=""
if [ -f /genesis.json ]; then
  has_genesis=true
  genesis_path="/genesis.json"
fi

has_zevm_chain_rlp=false
zevm_chain_rlp_path=""
if [ -f /chain.rlp ]; then
  has_zevm_chain_rlp=true
  zevm_chain_rlp_path="/chain.rlp"
elif [ -d /blocks ]; then
  while IFS= read -r block_file; do
    block_rlp_files+=("$block_file")
  done < <(find /blocks -maxdepth 1 -type f -name '*.rlp' | sort)
  if [ "${#block_rlp_files[@]}" -gt 0 ]; then
    generated_chain_rlp_path="$(mktemp)"
    cat "${block_rlp_files[@]}" > "$generated_chain_rlp_path"
    has_zevm_chain_rlp=true
    zevm_chain_rlp_path="$generated_chain_rlp_path"
  fi
fi

jq -n \
  --argjson chainId "$chain_id" \
  --arg blobBaseFee "$blob_base_fee" \
  --argjson hasGenesis "$has_genesis" \
  --arg genesisPath "$genesis_path" \
  --argjson hasChainRlp "$has_zevm_chain_rlp" \
  --arg chainRlpPath "$zevm_chain_rlp_path" \
  --argjson homestead "${HIVE_FORK_HOMESTEAD:-0}" \
  --argjson tangerine "${HIVE_FORK_TANGERINE:-0}" \
  --argjson spurious "${HIVE_FORK_SPURIOUS:-0}" \
  --argjson byzantium "${HIVE_FORK_BYZANTIUM:-0}" \
  --argjson constantinople "${HIVE_FORK_CONSTANTINOPLE:-0}" \
  --argjson petersburg "${HIVE_FORK_PETERSBURG:-0}" \
  --argjson istanbul "${HIVE_FORK_ISTANBUL:-0}" \
  --argjson muir "${HIVE_FORK_MUIR_GLACIER:-0}" \
  --argjson berlin "${HIVE_FORK_BERLIN:-0}" \
  --argjson london "${HIVE_FORK_LONDON:-0}" \
  --argjson arrow "${HIVE_FORK_ARROW_GLACIER:-0}" \
  --argjson gray "${HIVE_FORK_GRAY_GLACIER:-0}" \
  --argjson merge "${HIVE_MERGE_BLOCK_ID:-0}" \
  --argjson shanghaiTs "${HIVE_SHANGHAI_TIMESTAMP:-$default_shanghai_timestamp}" \
  --argjson cancunTs "${HIVE_CANCUN_TIMESTAMP:-$default_cancun_timestamp}" \
  --argjson pragueTs "${HIVE_PRAGUE_TIMESTAMP:-9223372036854775807}" \
  --arg internalRpcPort "$internal_rpc_port" \
  --arg internalEnginePort "$internal_engine_port" \
  --arg engineSyncFallbackRpc "$engine_sync_fallback_rpc" \
  --arg miningType "$mining_type" \
  --argjson miningBlockTime "$mining_block_time" \
  '{
    rpc: { host: "127.0.0.1", port: ($internalRpcPort | tonumber) },
    engineRpc: { host: "127.0.0.1", port: ($internalEnginePort | tonumber) },
    mode: {
      trusted: {
        chainId: $chainId,
        blobBaseFee: $blobBaseFee,
        engineSyncFallbackRpc: (if $engineSyncFallbackRpc == "" then null else $engineSyncFallbackRpc end),
        mining: (if $miningType == "interval" then { type: "interval", blockTime: $miningBlockTime } else { type: "manual" } end),
        genesis: (if $hasGenesis then $genesisPath else null end),
        chainRlp: (if $hasChainRlp then $chainRlpPath else null end),
        hardfork: {
          homesteadBlock: $homestead,
          tangerineWhistleBlock: $tangerine,
          spuriousDragonBlock: $spurious,
          byzantiumBlock: $byzantium,
          constantinopleBlock: $constantinople,
          petersburgBlock: $petersburg,
          istanbulBlock: $istanbul,
          muirGlacierBlock: $muir,
          berlinBlock: $berlin,
          londonBlock: $london,
          arrowGlacierBlock: $arrow,
          grayGlacierBlock: $gray,
          mergeBlock: $merge,
          shanghaiTimestamp: $shanghaiTs,
          cancunTimestamp: $cancunTs,
          pragueTimestamp: $pragueTs
        }
      }
    }
  }' > "$config_path"

zevm_args=(--config "$config_path" --authrpc.jwtsecret "$jwt_secret_path")
if [ "${ZEVM_HIVE_EXECUTION_APIS:-}" = "1" ]; then
  zevm_args+=(--execution-apis)
fi
/usr/local/bin/zevm "${zevm_args[@]}" &
zevm_pid="$!"

wait_for_rpc
start_proxies

wait "$zevm_pid"
