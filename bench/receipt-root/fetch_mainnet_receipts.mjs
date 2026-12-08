#!/usr/bin/env node
// Writes one JSON line per mainnet block with the header's receiptsRoot and
// logsBloom and the block's receipts, for `bench-receipt-root --mainnet`.
//
//   node bench/receipt-root/fetch_mainnet_receipts.mjs <rpc-url> <first> <last> <out.jsonl> [receipts-rpc-url]
//
// Headers come from <rpc-url>. Receipts come from [receipts-rpc-url] when
// given, for providers that prune old receipts; that provider's block hash
// must match the header's.
//
// The bench recomputes every root and aborts on a mismatch with the header,
// so a wrong or tampered receipt cannot produce a result.
import { writeFileSync } from "node:fs"

const [url, first, last, out, receiptsUrl = url] = process.argv.slice(2)
if (!url || !first || !last || !out) {
  console.error("usage: fetch_mainnet_receipts.mjs <rpc-url> <first> <last> <out.jsonl> [receipts-rpc-url]")
  process.exit(2)
}

async function rpc(method, params, endpoint = url) {
  for (let attempt = 0; ; attempt++) {
    try {
      const response = await fetch(endpoint, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
      })
      const body = await response.json()
      if (body.error || body.result == null) throw new Error(JSON.stringify(body.error ?? "null result"))
      return body.result
    } catch (error) {
      if (attempt >= 5) throw error
      await new Promise((resolve) => setTimeout(resolve, 1000 * (attempt + 1)))
    }
  }
}

const lines = []
for (let number = Number(first); number <= Number(last); number++) {
  const tag = "0x" + number.toString(16)
  const header = await rpc("eth_getBlockByNumber", [tag, false])
  const receipts = await rpc("eth_getBlockReceipts", [tag], receiptsUrl)
  if (receipts.length !== header.transactions.length) throw new Error(`block ${number}: receipt count mismatch`)
  if (receipts.some((receipt) => receipt.blockHash !== header.hash)) throw new Error(`block ${number}: block hash mismatch`)
  lines.push(
    JSON.stringify({
      number: String(number),
      hash: header.hash,
      receiptsRoot: header.receiptsRoot,
      logsBloom: header.logsBloom,
      gasUsed: header.gasUsed,
      receipts: receipts.map((receipt) => ({
        type: receipt.type,
        status: receipt.status,
        cumulativeGasUsed: receipt.cumulativeGasUsed,
        logsBloom: receipt.logsBloom,
        logs: receipt.logs.map((log) => ({ address: log.address, topics: log.topics, data: log.data })),
      })),
    }),
  )
}
writeFileSync(out, lines.join("\n") + "\n")
console.log(`wrote ${lines.length} blocks to ${out}`)
