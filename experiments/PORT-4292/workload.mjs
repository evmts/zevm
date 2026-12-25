// Same JSON-RPC setup for every implementation under test.
export const word = (n) => "0x" + BigInt(n).toString(16).padStart(64, "0");
export const address = (n) => "0x" + (0x100000n + BigInt(n)).toString(16).padStart(40, "0");
// Adds calldata word 0 to slot 0, emits it as LOG0, and returns the new total.
export const COUNTER = "0x600035600054018060005560005260206000a060206000f3";
const INIT = "0x" + "6018600c60003960186000f3" + COUNTER.slice(2);
// 60000-iteration countdown loop.
export const LOOP = "0x61ea605b600190038060035700";

export function build(call, { contracts, blocks, accounts }) {
  const [from] = call("eth_accounts");
  const deployed = [];
  for (let i = 0; i < contracts; i++) {
    const hash = call("eth_sendTransaction", [{ from, data: INIT, gas: "0x100000" }]);
    deployed.push(call("eth_getTransactionReceipt", [hash]).contractAddress);
  }
  for (let i = 0; i < accounts; i++) {
    call("anvil_setBalance", [address(i), "0x" + (i + 1).toString(16)]);
    call("anvil_setStorageAt", [address(i), "0x0", word(i + 1)]);
  }
  const hashes = [];
  for (let i = 0; i < blocks; i++) {
    hashes.push(call("eth_sendTransaction", [{ from, to: deployed[i % contracts], data: word(i + 1), gas: "0x100000" }]));
  }
  return { from, deployed, hashes };
}

/** Reads back everything a test could depend on, including history. */
export function observe(call, fixture, { accounts }) {
  const height = Number(call("eth_blockNumber"));
  return {
    height,
    head: call("eth_getBlockByNumber", ["latest", true]),
    middle: call("eth_getBlockByNumber", ["0x" + (height >> 1).toString(16), true]),
    receipts: fixture.hashes.map((hash) => call("eth_getTransactionReceipt", [hash])),
    logs: call("eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]).length,
    totals: fixture.deployed.map((to) => call("eth_getStorageAt", [to, "0x0", "latest"])),
    nonce: call("eth_getTransactionCount", [fixture.from, "latest"]),
    accounts: Array.from({ length: accounts }, (_, i) => call("eth_getBalance", [address(i), "latest"])),
  };
}
