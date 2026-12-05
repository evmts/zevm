import { createHash } from "node:crypto";

const zeros = (size) => `0x${"00".repeat(size)}`;
const hex = (bytes) => `0x${bytes.toString("hex")}`;
const bytes = (value) => Buffer.from(value.slice(2), "hex");
const pair = (a, b) => createHash("sha256").update(a).update(b).digest();
const chunk = (value) => {
  const out = Buffer.alloc(32);
  if (Buffer.isBuffer(value)) value.copy(out);
  else out.writeBigUInt64LE(BigInt(value));
  return out;
};
const merkle = (leaves, count) => {
  let level = [...leaves, ...Array(count - leaves.length).fill(chunk(0))];
  while (level.length > 1) level = level.filter((_, i) => i % 2 === 0).map((x, i) => pair(x, level[2 * i + 1]));
  return level[0];
};
const branch = (root, gindex) => {
  const path = [];
  for (let index = gindex; index > 1; index >>= 1) {
    path.push(zeros(32));
    root = index % 2 === 0 ? pair(root, chunk(0)) : pair(chunk(0), root);
  }
  return { root, path };
};

const genesisTime = 1606824023;
const genesisRoot = "0x4b363db94e286120d76eb905340fdd4e54bfe9f06bf33ff6cf5ad27f511bfe95";
const checkpointSlot = 411392 * 32 + 10; // Mainnet Fulu, within a single committee period.
export const fixtureTime = (genesisTime + (checkpointSlot + 5) * 12) * 1000;
export const emptyTrie = "0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421";

// Synthetic committee with 512 copies of the G1 generator. The aggregate key
// and the Fulu signature were generated with blst using public fixture scalar 512.
const pubkey = "0x97f1d3a73197d7942695638c4fa9ac0fc3688c4f9774b905a14e3a3f171bac586c55e83ff97a1aeffb3af00adb22c6bb";
const aggregate = "0xa9843dc6497bb8028cdbaea5c085b8e8c28bb5182ce691fa9ab5303b6792b2f5af0fc8fe52abb92c07ad5f4cf586c400";
const signature = "0xb7dd75ec5e57a9a54b32dabb11659410c2f53d2a1e00cda8cfa7525875e40980f2e200ff32bd9d72445a28cf0821be0d10ac3f78fcc71f3d801c1c7d53193c447019ed16d053919423d13ef2ba68b9ad9beda97e99d978de8f7f2d56b1010880";
const blsRoot = (key) => pair(key.subarray(0, 32), chunk(key.subarray(32)));
const committeeRoot = pair(merkle(Array(512).fill(blsRoot(bytes(pubkey))), 512), blsRoot(bytes(aggregate)));

function header(slot, stateRoot, blockNumber) {
  const timestamp = genesisTime + slot * 12;
  const gasLimit = 30_000_000;
  const bloomRoot = merkle([], 8);
  const execRoot = merkle([
    chunk(0), chunk(0), bytes(emptyTrie), bytes(emptyTrie), bloomRoot, chunk(0),
    chunk(blockNumber), chunk(gasLimit), chunk(0), chunk(timestamp), pair(chunk(0), chunk(0)),
    chunk(1), chunk(blockNumber), bytes(emptyTrie), chunk(0), chunk(0), chunk(0),
  ], 32);
  const body = branch(execRoot, 25);
  const root = merkle([chunk(slot), chunk(0), chunk(0), stateRoot, body.root], 8);
  const value = {
    beacon: { slot: String(slot), proposer_index: "0", parent_root: zeros(32), state_root: hex(stateRoot), body_root: hex(body.root) },
    execution: {
      parent_hash: zeros(32), fee_recipient: zeros(20), state_root: emptyTrie,
      receipts_root: emptyTrie, logs_bloom: zeros(256), prev_randao: zeros(32),
      block_number: String(blockNumber), gas_limit: String(gasLimit), gas_used: "0",
      timestamp: String(timestamp), extra_data: "0x", base_fee_per_gas: "1",
      block_hash: hex(chunk(blockNumber)), transactions_root: emptyTrie,
      withdrawals_root: zeros(32), blob_gas_used: "0", excess_blob_gas: "0",
    },
    execution_branch: body.path,
  };
  return { root, value };
}

const committeeProof = branch(committeeRoot, 86);
const finalized = header(checkpointSlot, committeeProof.root, 42);
export const checkpoint = hex(finalized.root);
const finalityProof = branch(finalized.root, 169);
const attested = header(checkpointSlot + 2, finalityProof.root, 43);
const update = {
  attested_header: attested.value,
  sync_aggregate: { sync_committee_bits: `0x${"ff".repeat(64)}`, sync_committee_signature: signature },
  signature_slot: String(checkpointSlot + 3),
};

export const beaconResponses = {
  bootstrap: { data: {
    header: finalized.value,
    current_sync_committee: { pubkeys: Array(512).fill(pubkey), aggregate_pubkey: aggregate },
    current_sync_committee_branch: committeeProof.path,
  } },
  genesis: { data: { genesis_time: String(genesisTime), genesis_validators_root: genesisRoot } },
  headers: { data: { root: checkpoint, header: { message: finalized.value.beacon } } },
  updates: [],
  finality_update: { version: "fulu", data: {
    ...update, finalized_header: finalized.value, finality_branch: finalityProof.path,
  } },
  optimistic_update: { version: "fulu", data: update },
};
