import { A, h } from "./common.js"
export default async function (both, all) {
  for (const m of ["eth_chainId", "net_version", "net_listening", "net_peerCount", "web3_clientVersion", "rpc_modules", "eth_protocolVersion", "eth_syncing", "eth_mining", "eth_hashrate", "eth_getWork", "eth_accounts", "eth_coinbase", "eth_blockNumber", "eth_gasPrice", "eth_maxPriorityFeePerGas", "eth_blobBaseFee", "eth_config", "admin_nodeInfo", "anvil_nodeInfo", "zevm_metadata", "txpool_status", "txpool_content", "txpool_inspect", "debug_getBadBlocks", "zevm_getAutomine", "zevm_getIntervalMining", "eth_unknown", "foo_bar"])
    for (const p of [[], undefined, [1], {}, { a: 1 }]) await both(m, p)
  await all(["web3_sha3", ["0x"]], ["web3_sha3", ["0x68656c6c6f"]], ["web3_sha3", ["0x123"]], ["web3_sha3", ["zz"]], ["web3_sha3", []], ["web3_sha3", [1]],
    ["eth_submitWork", ["0x0000000000000001", "0x" + "11".repeat(32), "0x" + "22".repeat(32)]], ["eth_submitWork", ["0x01", "0x" + "11".repeat(32), "0x" + "22".repeat(32)]],
    ["eth_submitHashrate", ["0x" + "11".repeat(32), "0x" + "22".repeat(32)]], ["eth_submitHashrate", ["0x1", "0x" + "22".repeat(32)]])
  for (const t of ["latest", "earliest", "pending", "safe", "finalized", "0x0", "0x1", "0x01", "0x", "0", 0, null, "0xffffffffffffffff", "0x10000000000000000", "LATEST"]) {
    for (const full of [false, true]) await both("eth_getBlockByNumber", [t, full])
    await all(["eth_getBlockTransactionCountByNumber", [t]], ["eth_getUncleCountByBlockNumber", [t]], ["eth_getBlockReceipts", [t]], ["eth_getTransactionByBlockNumberAndIndex", [t, "0x0"]], ["eth_getUncleByBlockNumberAndIndex", [t, "0x0"]],
      ["eth_getBalance", [A[0], t]], ["eth_getCode", [A[0], t]], ["eth_getTransactionCount", [A[0], t]], ["eth_getStorageAt", [A[0], "0x0", t]], ["eth_getProof", [A[0], [], t]], ["eth_call", [{ to: A[1] }, t]], ["eth_feeHistory", ["0x1", t, []]],
      ["debug_getRawBlock", [t]], ["debug_getRawHeader", [t]], ["debug_getRawReceipts", [t]], ["eth_getBlockAccessList", [t]])
  }
  await all(["eth_getBalance", [A[0]]], ["eth_getBalance", [A[0], "latest", 1]], ["eth_getBalance", ["0x1", "latest"]], ["eth_getBalance", [A[0].toUpperCase().replace("0X", "0x"), "latest"]], ["eth_getBlockByNumber", ["latest"]], ["eth_getBlockByNumber", ["latest", 1]], ["eth_getBlockByHash", ["0x" + "00".repeat(32), false]], ["eth_getBlockByHash", ["0x00", false]])
  // Envelopes.
  for (const t of ['{', '', '[]', '5', 'null', '"x"', '{}', '{"jsonrpc":"1.0","id":1,"method":"eth_chainId"}', '{"jsonrpc":"2.0","method":"eth_chainId"}', '{"jsonrpc":"2.0","id":null,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":"a\\"b","method":"eth_chainId"}', '{"jsonrpc":"2.0","id":1.5,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":-7,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":[1],"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":1,"method":7}', '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":null}', '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":"x"}',
    '[{"jsonrpc":"2.0","id":1,"method":"eth_chainId"},{"jsonrpc":"2.0","method":"eth_chainId"},5,[],{"jsonrpc":"2.0","id":2,"method":"nope_x"}]', '[{"jsonrpc":"2.0","method":"eth_chainId"}]', "[" + Array(256).fill('{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}').join(",") + "]", "[" + Array(257).fill("1").join(",") + "]", "[".repeat(64) + "]".repeat(64), "[".repeat(65) + "]".repeat(65), '{"jsonrpc":"2.0","id":12345678901234567890,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":9007199254740993,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":1,"id":2,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":1e3,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":1,"method":"eth_chainId"} x']) await both(t)
  void h
}
